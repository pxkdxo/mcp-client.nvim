--- Avante adapter: translate this plugin's client/tool/prompt surface --
--- `require("mcp-client.client").get_clients(filter)` plus each client
--- object's `request(rpc_message, callback)` -- into Avante's real
--- `custom_tools` config option and `avante.config`'s live `slash_commands`
--- array.
---
--- This is a thin adapter: it holds no direct server or transport logic of
--- its own. Every tool call it exposes to Avante is, underneath, a standard
--- MCP `tools/list` / `tools/call` JSON-RPC message routed through a client
--- object's `request()` -- the adapter never imports `mcp-client.transport.*`,
--- never touches a `Job` object, and never assumes a client is remote or
--- native.
---
--- Avante's `custom_tools` shape (`avante/llm_tools/init.lua`,
--- `avante/types.lua`):
---
---   require("avante").setup({
---     custom_tools = function() return { <AvanteLLMTool>, ... } end,
---     -- (a plain list table is also accepted; `Config.custom_tools` is
---     -- called as a function only `if type(custom_tools) == "function"`)
---   })
---
--- Each `AvanteLLMTool` needs:
---   name         string
---   description  string
---   param        { type = "table", fields = { { name, description, type,
---                  optional? }, ... } }
---   returns      { { name, description, type, optional? }, ... }
---   func         fun(input: table, opts: AvanteLLMToolFuncOpts):
---                  (boolean|string|nil, string|nil)
---
--- `AvanteLLMToolFuncOpts` carries `on_log(log)` and `on_complete(result,
--- err)`. `process_tool_use` calls `func(input, opts)` and accepts either a
--- synchronous `return result, err`, or (for async work) returning `nil,
--- nil` and calling `opts.on_complete(result, err)` later.
---
--- `func` always reports the result via `opts.on_complete`, whether the
--- request completes synchronously or asynchronously.

local client = require("mcp-client.client")
local rpc = require("mcp-client.rpc")
local common = require("mcp-client.adapters.common")
local policy = require("mcp-client.policy")
local resources = require("mcp-client.resources")
local tool_calls = require("mcp-client.tools")
local activity = require("mcp-client.activity")

local M = {}
local tool_name = common.names("__")

--- Avante's `custom_tools` contract is synchronous: `Config.custom_tools` is
--- called with no callback and its return value used immediately. A remote
--- client's `tools/list` reply always arrives later, so `custom_tools()`
--- returns the most recently known listing for each client synchronously
--- (empty until the first reply arrives) and kicks off a fresh `tools/list`
--- refresh on every call. `is_stopped()` is re-checked against the live
--- registry on every call, so a disconnected client is dropped immediately
--- rather than waiting for its cache entry to expire.
local tools_cache = {} ---@type table<string, table[]>
local tools_inflight = {} ---@type table<string, boolean>

--- Ask one client for its current tool listing via `tools/list`. A client
--- that errors or returns something malformed leaves the previous cache
--- entry (or the initial empty list) in place rather than raising, so one
--- misbehaving client can't take down the whole tool list.
local function refresh_client_tools(mcp_client)
  if tools_inflight[mcp_client.id] then
    return
  end
  tools_inflight[mcp_client.id] = true
  rpc.list_all(mcp_client, "tools/list", "tools", function(err, tools)
    tools_inflight[mcp_client.id] = nil
    if not err then
      tools_cache[mcp_client.id] = tools
    end
  end)
end

--- MCP's `inputSchema` (JSON Schema-ish) doesn't line up 1:1 with Avante's
--- `param` shape, so translate field-by-field. Unknown/missing schemas
--- degrade to an empty field list rather than erroring -- a tool with no
--- declared schema is still callable, just without argument documentation.
local function schema_to_param(input_schema)
  input_schema = common.schema(input_schema)
  local visiting = {}
  local fields, field
  fields = function(schema)
    local result = {}
    if type(schema) == "table" and type(schema.properties) == "table" then
      local required = type(schema.required) == "table" and schema.required or {}
      local names = vim.tbl_keys(schema.properties)
      table.sort(names)
      for _, name in ipairs(names) do
        table.insert(result, field(name, schema.properties[name], not vim.tbl_contains(required, name)))
      end
    end
    return result
  end
  field = function(name, schema, optional)
    schema = type(schema) == "table" and schema or {}
    local reference = type(schema["$ref"]) == "string" and schema["$ref"]:match("^#(/.*)$")
    if reference then
      local target = input_schema
      for part in reference:gmatch("/([^/]*)") do
        local key = part:gsub("~1", "/"):gsub("~0", "~")
        target = type(target) == "table" and target[key] or nil
      end
      if type(target) == "table" and not visiting[target] then
        visiting[target] = true
        local resolved = field(name, vim.tbl_extend("force", target, schema, { ["$ref"] = false }), optional)
        visiting[target] = nil
        return resolved
      end
    end
    local result = {
      name = name,
      description = schema.description,
      type = schema.type or (schema.properties and "object") or (schema.items and "array") or "string",
      optional = optional,
      choices = schema.enum,
      default = schema.default,
    }
    if result.type == "object" then
      result.fields = fields(schema)
    elseif result.type == "array" and type(schema.items) == "table" then
      result.items = field("item", schema.items, false)
    end
    return result
  end
  return { type = "table", fields = fields(input_schema) }
end

--- Build one Avante `AvanteLLMTool` entry for a single MCP tool exposed by
--- `mcp_client`. Names include the configured server name so equal upstream
--- tool names from different backends remain independently callable.
local function build_tool_spec(mcp_client, tool_info, instructions)
  local description = tool_info.description or ("MCP tool " .. tool_info.name)
  return {
    name = tool_name(mcp_client, tool_info.name),
    description = instructions and (description .. "\n\n" .. instructions) or description,
    param = schema_to_param(tool_info.inputSchema),
    returns = {
      { name = "result", description = "Result of the MCP tool call", type = "string" },
      { name = "error", description = "Error message if the call failed", type = "string", optional = true },
    },
    func = function(input, opts)
      local on_complete = opts and opts.on_complete
      local on_log = opts and opts.on_log

      if on_log then
        on_log("calling " .. tool_info.name .. " on " .. mcp_client.name)
      end

      tool_calls.call(mcp_client, tool_info.name, input, "Avante", function(err, result)
        if on_complete then
          if err or result.is_error then
            return on_complete(nil, err or result.text)
          end
          on_complete(result.text, nil)
        end
      end, {
        is_cancelled = opts and opts.is_cancelled,
        on_progress = on_log and function(update)
          on_log(activity.progress_text(update))
        end,
      })

      -- nil, nil signals "asynchronous; wait for on_complete" -- correct
      -- for both native and remote clients.
      return nil, nil
    end,
  }
end

--- Avante's `custom_tools` integration point. Exposed as a function here so
--- it is always re-evaluated against the current client registry rather
--- than a snapshot frozen at `require()` time -- a client that disconnects
--- between two Avante turns must disappear from the very next
--- `custom_tools()` call.
---
--- Usage:
---   require("avante").setup({
---     custom_tools = require("mcp-client.adapters.avante").custom_tools,
---   })
function M.custom_tools()
  local tools = {}
  local clients = client.get_clients()
  table.sort(clients, function(a, b)
    return (a.config_key or a.name) < (b.config_key or b.name)
  end)
  for _, mcp_client in ipairs(clients) do
    if policy.available(mcp_client) then
      refresh_client_tools(mcp_client)
      local instructions = common.instructions(mcp_client)
      for _, tool_info in ipairs(tools_cache[mcp_client.id] or {}) do
        if
          type(tool_info) == "table"
          and type(tool_info.name) == "string"
          and policy.visible(mcp_client.tool_policy, tool_info.name)
        then
          table.insert(tools, build_tool_spec(mcp_client, tool_info, instructions))
          instructions = nil
        end
      end
    else
      -- A stopped client contributes nothing, and its stale cache
      -- entry (if any) is dropped so a later reconnect under the same
      -- id starts from a clean slate rather than a previous session's
      -- listing.
      tools_cache[mcp_client.id] = nil
      tools_inflight[mcp_client.id] = nil
    end
  end
  return tools
end

--- Prompt/slash-command bridging. Avante's `slash_commands` mechanism:
---
---   require("avante").setup({
---     -- your own manually-configured slash commands, if any, e.g.:
---     -- slash_commands = { { name = "my-command", ... } },
---   })
---   -- MCP-derived commands are wired separately -- see M.refresh() below,
---   -- not through setup()'s `opts`.
---
--- Unlike `custom_tools` (either a table or a function Avante calls fresh
--- each time), `Config.slash_commands` is typed `AvanteSlashCommand[]`
--- only: a plain array, with no function form. It is read fresh on every
--- `avante.utils.get_commands()` call, but `Config.slash_commands` itself is
--- never re-invoked, so the live view must be kept current by mutating a
--- table's *contents* in place.
---
--- `vim.tbl_deep_extend` (used internally by `setup()`/`override()` to merge
--- `opts`) deep-copies nested table values rather than preserving reference
--- identity, so a table handed into `setup()`'s `opts.slash_commands` is not
--- the same table `Config.slash_commands` ends up holding -- mutating the
--- original afterward has no effect. The working mechanism instead requires
--- `avante.config` fresh (after `setup()` has already run) and mutates its
--- live `slash_commands` array directly -- the same approach Avante's own
--- ACP integration (`llm.lua`'s `available_commands_update`) uses to
--- register commands post-setup. `M.custom_slash_commands()` (also callable
--- as `M.refresh()`, any time -- e.g. from an `MCPAttach`/`MCPDetach`
--- autocmd) requires `avante.config` fresh each time -- mirroring how
--- `adapters/codecompanion.lua`'s `refresh()` lazily requires
--- `codecompanion.mcp`/`codecompanion.config` inside the function that needs
--- them, so this file keeps loading fine even when avante.nvim is not
--- installed -- and clears+refills only the `mcp:`-prefixed entries it
--- owns, leaving any entry a user configured directly untouched.

--- Cache of prompt metadata per client id, refreshed on every
--- `M.custom_slash_commands()` call -- same shape and staleness handling as
--- `tools_cache`/`refresh_client_tools` above.
local prompts_cache = {} ---@type table<string, table[]>
local prompt_requests = {}
local publish_scheduled = false

--- Ask one client for its current prompt listing via `prompts/list`.
--- Mirrors `refresh_client_tools`.
local function refresh_client_prompts(mcp_client)
  local id = mcp_client.id
  local request = {}
  prompt_requests[id] = request
  rpc.list_all(mcp_client, "prompts/list", "prompts", function(err, prompts)
    if prompt_requests[id] ~= request then
      return
    end
    prompt_requests[id] = nil
    if err or not policy.available(mcp_client) then
      return
    end
    prompts_cache[id] = prompts
    local config = package.loaded["avante.config"]
    if not config or publish_scheduled then
      return
    end
    publish_scheduled = true
    vim.schedule(function()
      publish_scheduled = false
      if package.loaded["avante.config"] == config then
        M.custom_slash_commands(true)
      end
    end)
  end)
end

--- Render a `prompts/get` result as chat message tables suitable for
--- `Sidebar:add_chat_history` (each `{ role, content }` where `content` is a
--- string or the first element of a content-part list). A native handler
--- returns whatever the prompt function returns verbatim, so a real prompt
--- is free to return the full MCP `GetPromptResult` shape (`{ description?,
--- messages: [{role, content: {type, text}}] }`) or something simpler; this
--- handles both without erroring on an unexpected shape.
local function render_prompt_result(payload)
  if type(payload) == "table" and type(payload.messages) == "table" then
    local messages = {}
    for _, message in ipairs(payload.messages) do
      local content = message.content
      local text
      if type(content) == "table" then
        text = content.text
      elseif type(content) == "string" then
        text = content
      end
      table.insert(messages, { role = message.role or "user", content = text or "" })
    end
    return messages
  elseif type(payload) == "string" then
    return { { role = "user", content = payload } }
  elseif payload ~= nil then
    return { { role = "user", content = vim.json.encode(payload) } }
  end
  return { { role = "user", content = "" } }
end

--- Map Avante's single raw `args` string onto MCP's `prompts/get`
--- `arguments` shape (a flat `{[string]: string}` object). Avante's
--- slash-command input is one opaque string, not per-argument fields, so the
--- one non-lossy mapping available is binding that whole string to the
--- first declared argument's name. A prompt with no declared arguments gets
--- an empty object -- still callable, just with the typed text discarded.
local function build_prompt_arguments(prompt_info, args)
  local declared = prompt_info.arguments
  if type(declared) ~= "table" or #declared == 0 then
    return vim.empty_dict()
  end
  local first_name = declared[1] and declared[1].name
  if type(first_name) ~= "string" or first_name == "" then
    return vim.empty_dict()
  end
  if args == nil or args == "" then
    return vim.empty_dict()
  end
  return { [first_name] = args }
end

--- Build one Avante `AvanteSlashCommand` entry for a single MCP prompt
--- exposed by `mcp_client`. Namespaced as `mcp:<client name>:<prompt name>`
--- so same-named prompts from two different clients cannot collide, and so
--- a `mcp:`-prefixed name can be recognized and pruned on refresh without
--- disturbing any other slash command sharing `Config.slash_commands`.
local function build_prompt_command(mcp_client, prompt_info)
  return {
    name = string.format("mcp:%s:%s", mcp_client.name, prompt_info.name),
    description = prompt_info.description or ("MCP prompt " .. prompt_info.name),
    details = prompt_info.description or ("MCP prompt " .. prompt_info.name),
    --- Avante invokes this as `callback(sidebar, args)` with no generic
    --- path for a `cb`-mediated return into the normal LLM turn --
    --- rendering is entirely this callback's own responsibility.
    callback = function(sidebar, args)
      if not policy.available(mcp_client) then
        return vim.notify("mcp-client: server is disabled or unavailable", vim.log.levels.WARN)
      end
      local arguments = build_prompt_arguments(prompt_info, args)
      local ok, call_err = pcall(function()
        mcp_client:request({
          jsonrpc = "2.0",
          id = rpc.next_id(),
          method = "prompts/get",
          params = { name = prompt_info.name, arguments = arguments },
        }, function(err, result, _response)
          if err then
            vim.notify("mcp-client: prompt failed: " .. tostring(err), vim.log.levels.ERROR)
            return
          end
          local payload = rpc.unwrap_result(result)
          local messages = render_prompt_result(payload)
          if sidebar and sidebar.add_chat_history then
            sidebar:add_chat_history(messages, { visible = true })
          end
        end)
      end)
      if not ok then
        vim.notify("mcp-client: prompt failed: " .. tostring(call_err), vim.log.levels.ERROR)
      end
    end,
  }
end

--- Names this adapter mints for its own MCP-derived slash commands all
--- start with this prefix. Used below to recognize and prune only the
--- entries this adapter owns out of the live `Config.slash_commands` array,
--- without touching any entry a user configured directly.
local MCP_PREFIX = "mcp:"

local function resource_clients()
  return vim.tbl_filter(function(mcp_client)
    return policy.available(mcp_client) and (mcp_client.server_capabilities or {}).resources ~= nil
  end, client.get_clients())
end

local resource_command = {
  name = "mcp:resources",
  description = "Add an MCP resource to the chat",
  callback = function(sidebar)
    local clients = resource_clients()
    local choices, pending = {}, #clients * 2
    local function pick()
      resources.pick(choices, function(attachment)
        sidebar:add_chat_history({ { role = "user", content = attachment } }, { visible = true })
      end)
    end
    if pending == 0 then
      return pick()
    end
    for _, mcp_client in ipairs(clients) do
      for method, fields in pairs({
        ["resources/list"] = { "resources", "uri" },
        ["resources/templates/list"] = { "resourceTemplates", "uriTemplate" },
      }) do
        rpc.list_all(mcp_client, method, fields[1], function(err, items)
          if not err and policy.available(mcp_client) then
            resources.append_choices(choices, mcp_client, items, fields[2])
          end
          pending = pending - 1
          if pending == 0 then
            pick()
          end
        end)
      end
    end
  end,
}

--- Lazily require Avante's real config module -- never at file load time --
--- so this file keeps loading fine even when avante.nvim is not installed.
--- Returns `nil` (rather than raising) if `avante.config` is not on the
--- runtimepath, so a caller with no Avante installed can still safely call
--- `M.custom_slash_commands()`.
local function avante_config()
  local ok, config = pcall(require, "avante.config")
  if ok then
    return config
  end
  return nil
end

--- Avante's `slash_commands` integration point. Directly mutates
--- `require("avante.config")`'s own, already-live `slash_commands` array --
--- the same way Avante's own ACP integration registers commands post-setup.
---
--- Only `mcp:`-prefixed entries (this adapter's own naming convention) are
--- cleared and refilled; any other entry already present in
--- `Config.slash_commands` is left untouched. A client that disconnects
--- between two calls has its commands dropped by the very next call,
--- mirroring `custom_tools()`'s "always re-evaluated against the current
--- client registry" guarantee.
---
--- Also returns the freshly-built list directly, for callers (tests
--- included) that just want the current listing without needing a real or
--- fake `avante.config` module in `package.loaded`.
---
--- Usage: call this (or `M.refresh()`) once after `require("avante").setup()`
--- and again from an `MCPAttach`/`MCPDetach` autocmd to keep the live
--- `Config.slash_commands` array current as clients connect and disconnect.
function M.custom_slash_commands(cached_only)
  local commands = {}
  local live = {}
  for _, mcp_client in ipairs(client.get_clients()) do
    if policy.available(mcp_client) then
      live[mcp_client.id] = true
      if not cached_only then
        refresh_client_prompts(mcp_client)
      end
      for _, prompt_info in ipairs(prompts_cache[mcp_client.id] or {}) do
        table.insert(commands, build_prompt_command(mcp_client, prompt_info))
      end
    end
  end
  for id in pairs(prompts_cache) do
    if not live[id] then
      prompts_cache[id] = nil
    end
  end
  for id in pairs(prompt_requests) do
    if not live[id] then
      prompt_requests[id] = nil
    end
  end
  if #resource_clients() > 0 then
    commands[#commands + 1] = resource_command
  end

  local config = avante_config()
  if config and type(config.slash_commands) == "table" then
    -- Remove only the entries this adapter owns (mcp:-prefixed),
    -- iterating backwards so removal-by-index doesn't skip elements --
    -- any other entry (built-in, user-defined, or from another
    -- producer like Avante's own ACP integration) is left in place.
    for i = #config.slash_commands, 1, -1 do
      local entry = config.slash_commands[i]
      if type(entry) == "table" and type(entry.name) == "string" and entry.name:sub(1, #MCP_PREFIX) == MCP_PREFIX then
        table.remove(config.slash_commands, i)
      end
    end
    for _, command in ipairs(commands) do
      table.insert(config.slash_commands, command)
    end
  end

  return commands
end

--- Convenience alias for `M.custom_slash_commands()`, matching the
--- `refresh()` convention `adapters/codecompanion.lua` already established
--- for "re-query the live client registry and re-publish everything
--- downstream" -- callable from an `MCPAttach`/`MCPDetach` autocmd exactly
--- like that sibling adapter's own `refresh()`.
function M.refresh()
  vim.api.nvim_create_autocmd("User", {
    group = vim.api.nvim_create_augroup("MCPClientAvante", { clear = true }),
    pattern = "MCPPolicyChanged",
    callback = function()
      M.custom_slash_commands()
    end,
  })
  return M.custom_slash_commands()
end

return M
