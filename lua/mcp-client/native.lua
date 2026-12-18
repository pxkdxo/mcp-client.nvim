--- Native, in-process MCP server registration.
---
--- A native server is a config table: `name` plus `tools`, `resources`,
--- `resource_templates`, and `prompts`. `M.register(config)` wraps it in
--- the exact same client object shape `client.lua` exposes for a remote
--- server connection (`id`, `name`, `is_stopped()`, `request`, `notify`)
--- and adds it to the same registry `get_clients()` reads from (via
--- `client.register_native`), so adapters built against that shape cannot
--- tell a native server from a remote one.
---
--- No concrete native servers ship here -- see
--- `tests/fixtures/example_native_server.lua` for a minimal example.
---
--- Requests dispatch to Lua handlers. A templated read adds decoded URI
--- variables to the resource parameters before invoking the handler.

local client = require("mcp-client.client")
local policy = require("mcp-client.policy")
local activity = require("mcp-client.activity")
local rpc = require("mcp-client.rpc")
local uri_template = require("mcp-client.uri_template")
local DEFAULT_TIMEOUT = require("mcp-client.transport.util").DEFAULT_REQUEST_TIMEOUT_MS

local M = {}

--- Build the MCP-shaped listing for one capability table (`tools`,
--- `resources`, or `prompts`), sorted by name for a deterministic order.
--- Each entry's `meta` sidecar (`entry.tool_meta`/`resource_meta`/
--- `prompt_meta`, keyed by the same name) is merged in when present, so a
--- native server can optionally advertise a `description`/`inputSchema`/etc.
--- alongside the bare name a caller gets for free from the capability
--- table's keys alone.
local function build_listing(capability_table, meta_table, id_field)
  meta_table = meta_table or {}
  local names = {}
  for name in pairs(capability_table) do
    table.insert(names, name)
  end
  table.sort(names)

  local listing = {}
  for _, name in ipairs(names) do
    local entry_meta = meta_table[name] or {}
    local item = vim.tbl_extend("force", {}, entry_meta, { [id_field] = name })
    table.insert(listing, item)
  end
  return listing
end

--- Resolve an MCP method to a handler against a native server's capability
--- tables. Returns handler, args, nil on success or nil, nil, err if the
--- method or key is unsupported/missing. The `*/list` methods return a
--- synthetic zero-argument handler wrapping the listing table, so the call
--- site in `request()` doesn't need a separate code path for them.
local function resolve_handler(entry, method, params)
  params = params or {}
  if method == "tools/call" then
    local name = params.name
    local fn = entry.tools[name]
    if not fn then
      return nil, nil, string.format("native server %q has no tool %q", entry.name, tostring(name))
    end
    return fn, params.arguments or {}, nil
  elseif method == "resources/read" then
    local uri = params.uri
    local fn = entry.resources[uri]
    if fn then
      return fn, params, nil
    end
    if type(uri) == "string" then
      for _, template in ipairs(entry.resource_templates) do
        local variables = template.match(uri)
        if variables then
          return template.handler, vim.tbl_extend("force", params, { variables = variables }), nil
        end
      end
    end
    return nil, nil, string.format("native server %q has no resource %q", entry.name, tostring(uri))
  elseif method == "prompts/get" then
    local name = params.name
    local fn = entry.prompts[name]
    if not fn then
      return nil, nil, string.format("native server %q has no prompt %q", entry.name, tostring(name))
    end
    return fn, params.arguments or {}, nil
  elseif method == "tools/list" then
    local listing = build_listing(entry.tools, entry.tool_meta, "name")
    return function()
      return { tools = listing }
    end, {}, nil
  elseif method == "resources/list" then
    local listing = build_listing(entry.resources, entry.resource_meta, "uri")
    return function()
      return { resources = listing }
    end, {}, nil
  elseif method == "resources/templates/list" then
    local listing = vim.tbl_map(function(template)
      return vim.deepcopy(template.metadata)
    end, entry.resource_templates)
    return function()
      return { resourceTemplates = listing }
    end, {}, nil
  elseif method == "prompts/list" then
    local listing = build_listing(entry.prompts, entry.prompt_meta, "name")
    return function()
      return { prompts = listing }
    end, {}, nil
  end
  return nil, nil, string.format("native server %q does not support method %q", entry.name, tostring(method))
end

local function register_templates(config)
  local templates = {}
  local names = vim.tbl_keys(config)
  table.sort(names)
  for _, name in ipairs(names) do
    local item = config[name]
    assert(
      type(item) == "table"
        and type(item.handler) == "function"
        and (item.async == nil or type(item.async) == "boolean"),
      "invalid native resource template " .. name
    )
    local parsed, err = uri_template.parse(name)
    assert(parsed, err)
    assert(#parsed.variables > 0, "native resource template needs a variable: " .. name)
    local match, match_err = uri_template.matcher(parsed)
    assert(match, match_err)
    local metadata = vim.tbl_extend("force", { name = name }, item, { uriTemplate = name })
    metadata.handler, metadata.async = nil, nil
    templates[#templates + 1] = {
      handler = item.async and item or item.handler,
      match = match,
      metadata = metadata,
    }
  end
  return templates
end

--- Register a native server config and return the client object.
--- @param config table
---   name          (string) the server's name, as reported through `get_clients()`
---   tools, resources, prompts (table|nil) maps of names or URIs to synchronous
---     functions or { async = true, handler = fun(params, done, ctx) } entries
---   resource_templates (table|nil) maps URI templates to handler and metadata tables
---   tool_meta     (table|nil) map of tool name -> { description, inputSchema, ... },
---     merged into that tool's `tools/list` entry (e.g. for an adapter that
---     needs a description/param schema per tool, not just its name)
---   resource_meta (table|nil) same shape as `tool_meta`, for `resources/list`
---   prompt_meta   (table|nil) same shape as `tool_meta`, for `prompts/list`
--- @return table client object: id, name, is_stopped(), request(), notify()
function M.register(config, tool_policy)
  assert(type(config) == "table", "config table is required")
  assert(type(config.name) == "string" and config.name ~= "", "config.name is required")
  local request_timeout = config.request_timeout or DEFAULT_TIMEOUT
  assert(
    type(request_timeout) == "number" and request_timeout >= 1 and request_timeout < math.huge,
    "config.request_timeout must be a positive number of milliseconds"
  )

  local entry = {
    name = config.name,
    tools = config.tools or {},
    resources = config.resources or {},
    resource_templates = register_templates(config.resource_templates or {}),
    prompts = config.prompts or {},
    tool_meta = config.tool_meta or {},
    resource_meta = config.resource_meta or {},
    prompt_meta = config.prompt_meta or {},
    _stopped = false,
  }

  local obj = {
    name = entry.name,
    config = config,
    transport = "native",
    server_capabilities = (next(entry.resources) or #entry.resource_templates > 0) and { resources = {} } or {},
    tool_policy = tool_policy or policy.new(config.name, config),
    instructions = config.instructions,
  }

  function obj:is_stopped()
    return entry._stopped
  end

  function obj:state()
    return entry._stopped and "disconnected" or "connected"
  end

  function obj:resource_is_sync(uri)
    return type(entry.resources[uri]) == "function"
  end

  local pending = {}

  function obj:request(rpc_message, callback, opts)
    assert(type(callback) == "function", "callback is required")
    rpc_message = rpc_message or {}

    if entry._stopped then
      return callback("native server is stopped", nil, nil)
    end

    local handler, args, resolve_err = resolve_handler(entry, rpc_message.method, rpc_message.params)
    if resolve_err then
      return callback(resolve_err, nil, nil)
    end

    if type(handler) == "function" then
      local ok, result = pcall(handler, args)
      if not ok then
        return callback(result, nil, nil)
      end
      return callback(nil, result, nil)
    end

    if type(handler) ~= "table" or handler.async ~= true or type(handler.handler) ~= "function" then
      return callback("invalid native handler", nil, nil)
    end
    local id = rpc_message.id or {}
    if pending[id] then
      return callback("duplicate native request id", nil, nil)
    end
    local settled = false
    local timer
    local function finish(err, result)
      if vim.in_fast_event() then
        return vim.schedule(function()
          finish(err, result)
        end)
      end
      if settled then
        return
      end
      settled = true
      pending[id] = nil
      if timer and not timer:is_closing() then
        timer:stop()
        timer:close()
      end
      callback(err, result, nil)
    end
    pending[id] = finish
    timer = vim.defer_fn(function()
      finish("native request timed out")
    end, request_timeout)
    local on_progress = opts and opts.on_progress and rpc.progress_listener(opts.on_progress)
    local ctx = {
      server = entry.name,
      is_finished = function()
        return settled
      end,
      progress = function(progress, total, message)
        local function emit()
          if not settled and on_progress then
            on_progress({ progress = progress, total = total, message = message })
          end
        end
        if vim.in_fast_event() then
          vim.schedule(emit)
        else
          emit()
        end
      end,
      log = function(level, message)
        if vim.in_fast_event() then
          vim.schedule(function()
            activity.log(obj.tool_policy, level, message)
          end)
        else
          activity.log(obj.tool_policy, level, message)
        end
      end,
    }
    local ok, err = pcall(handler.handler, args, finish, ctx)
    if not ok then
      finish(err)
    end
  end

  function obj:notify(message)
    if message and message.method == "notifications/cancelled" and message.params then
      local finish = pending[message.params.requestId]
      if finish then
        finish("native request cancelled")
      end
    end
  end

  --- Mark the native server inert. Idempotent.
  function obj:disconnect()
    entry._stopped = true
    for _, finish in pairs(pending) do
      pcall(finish, "native server is stopped")
    end
  end

  return client.register_native(obj)
end

return M
