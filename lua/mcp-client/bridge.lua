local client = require("mcp-client.client")
local common = require("mcp-client.adapters.common")
local policy = require("mcp-client.policy")
local protocol = require("mcp-client.protocol")
local rpc = require("mcp-client.rpc")
local tools = require("mcp-client.tools")
local uv = vim.uv

local M = {}
local FRAME_LIMIT = 4 * 1024 * 1024
local alias = common.names("__")
local source = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local relay = vim.fs.joinpath(vim.fs.dirname(source), "bridge_relay.lua")
local bridge

local function available(live)
  return live:state() == "connected" and policy.available(live)
end

local function session(pipe, servers, peers)
  local initialized, ready = false, false
  local routes, requests = {}, {}
  local listing, partial = 0, ""

  local function send(message)
    if not pipe:is_closing() then
      local ok, data = pcall(vim.json.encode, message)
      if not ok or #data > FRAME_LIMIT then
        data = vim.json.encode({
          jsonrpc = "2.0",
          id = message.id,
          error = { code = -32603, message = "MCP response is too large or invalid" },
        })
      end
      pipe:write(data .. "\n")
    end
  end

  local function reply(id, result, code, message)
    send({ jsonrpc = "2.0", id = id, result = result, error = code and { code = code, message = message } or nil })
  end

  local function list(id)
    local clients = vim.tbl_filter(function(live)
      return available(live) and (servers == nil or servers[live.config_key or live.name])
    end, client.get_clients())
    table.sort(clients, function(a, b)
      return (a.config_key or a.name) < (b.config_key or b.name)
    end)
    listing = listing + 1
    local generation = listing
    local pending, entries, found = #clients, {}, {}
    local function finish()
      if generation == listing then
        routes = found
      end
      table.sort(entries, function(a, b)
        return a.name < b.name
      end)
      reply(id, { tools = entries })
    end
    if pending == 0 then
      return finish()
    end
    for _, live in ipairs(clients) do
      rpc.list_all(live, "tools/list", "tools", function(_, items)
        for _, tool in ipairs(available(live) and items or {}) do
          if type(tool) == "table" and type(tool.name) == "string" and policy.visible(live.tool_policy, tool.name) then
            local name = alias(live, tool.name)
            if not found[name] then
              found[name] = { client = live, name = tool.name }
              entries[#entries + 1] = {
                name = name,
                title = tool.title,
                description = tool.description,
                annotations = tool.annotations,
                inputSchema = common.schema(tool.inputSchema) or { type = "object" },
                outputSchema = common.schema(tool.outputSchema),
              }
            end
          end
        end
        pending = pending - 1
        if pending == 0 then
          finish()
        end
      end)
    end
  end

  local function call(id, params)
    local route = routes[params.name]
    local args = params.arguments
    if not route or (args ~= nil and (type(args) ~= "table" or vim.islist(args))) then
      return reply(id, nil, -32602, "Unknown MCP tool or invalid arguments")
    end
    if requests[id] then
      return reply(id, nil, -32600, "Duplicate request ID")
    end
    local live = route.client
    local request = {}
    requests[id] = request
    local function cancelled()
      return pipe:is_closing() or requests[id] ~= request or not available(live)
    end
    local meta = type(params._meta) == "table" and params._meta or {}
    local token = meta.progressToken
    tools.call(live, route.name, args, "CodeCompanion ACP", function(err, output, raw)
      if requests[id] ~= request then
        return
      end
      requests[id] = nil
      if err then
        return reply(id, { isError = true, content = { { type = "text", text = err } } })
      end
      if type(raw) == "table" and (type(raw.content) == "table" or raw.structuredContent ~= nil) then
        return reply(id, {
          content = raw.content or {},
          structuredContent = raw.structuredContent,
          isError = raw.isError,
        })
      end
      local result = { content = { { type = "text", text = output.text } }, isError = output.is_error }
      if type(raw) == "table" and not vim.islist(raw) and not output.is_error then
        result.structuredContent = raw
      end
      reply(id, result)
    end, {
      is_cancelled = cancelled,
      on_progress = (type(token) == "number" or type(token) == "string") and function(update)
        if not cancelled() then
          update.progressToken = token
          send({ jsonrpc = "2.0", method = "notifications/progress", params = update })
        end
      end or nil,
    })
  end

  local function receive(line)
    local ok, message = pcall(vim.json.decode, line)
    if not ok then
      return reply(vim.NIL, nil, -32700, "Invalid JSON")
    end
    if type(message) ~= "table" or message.jsonrpc ~= "2.0" or type(message.method) ~= "string" then
      return reply(vim.NIL, nil, -32600, "Invalid request")
    end
    local id, method = message.id, message.method
    local params = type(message.params) == "table" and message.params or {}
    if id == nil then
      if method == "notifications/initialized" and initialized then
        ready = true
      elseif method == "notifications/cancelled" and params.requestId ~= nil then
        requests[params.requestId] = nil
      end
      return
    end
    if type(id) ~= "string" and type(id) ~= "number" then
      return reply(vim.NIL, nil, -32600, "Invalid request ID")
    end
    if method == "initialize" then
      initialized = true
      return reply(id, {
        protocolVersion = protocol.is_legacy_version(params.protocolVersion) and params.protocolVersion
          or protocol.LEGACY_VERSIONS[1],
        serverInfo = protocol.client_info({}),
        capabilities = { tools = { listChanged = true } },
      })
    elseif method == "server/discover" then
      return reply(id, nil, -32601, "Use initialize for this stdio server")
    elseif method == "ping" then
      return reply(id, vim.empty_dict())
    elseif not ready then
      return reply(id, nil, -32002, "MCP session is not initialized")
    elseif method == "tools/list" then
      return list(id)
    elseif method == "tools/call" then
      return call(id, params)
    end
    reply(id, nil, -32601, "Method not found")
  end

  local function close()
    peers[pipe] = nil
    if not pipe:is_closing() then
      pipe:close()
    end
  end

  peers[pipe] = function()
    if ready then
      send({ jsonrpc = "2.0", method = "notifications/tools/list_changed" })
    end
  end
  pipe:read_start(vim.schedule_wrap(function(err, chunk)
    if err or not chunk or pipe:is_closing() then
      return close()
    end
    local data, start = partial .. chunk, 1
    while true do
      local newline = data:find("\n", start, true)
      if (newline or #data + 1) - start > FRAME_LIMIT then
        return close()
      end
      if not newline then
        partial = data:sub(start)
        return
      end
      receive(data:sub(start, newline - 1))
      start = newline + 1
    end
  end))
end

function M.close()
  if bridge then
    vim.api.nvim_del_augroup_by_id(bridge.group)
    bridge.listener:close()
    for pipe in pairs(bridge.peers) do
      pipe:close()
    end
    uv.fs_unlink(bridge.path)
    uv.fs_rmdir(vim.fs.dirname(bridge.path))
    bridge = nil
  end
end

function M.server(servers)
  if vim.fn.has("win32") == 1 then
    return nil, "the ACP bridge requires a private Unix socket"
  end
  if not bridge then
    local dir, err = uv.fs_mkdtemp(vim.fn.tempname() .. ".XXXXXX")
    if not dir then
      return nil, err
    end
    local path = vim.fs.joinpath(dir, "mcp")
    local peers, listener = {}, uv.new_pipe(false)
    local ok, listen_err = pcall(function()
      assert(listener:bind(path))
      assert(uv.fs_chmod(path, 384))
      assert(listener:listen(16, function(event_err)
        if event_err then
          return
        end
        local pipe = uv.new_pipe(false)
        if listener:accept(pipe) then
          session(pipe, servers, peers)
        else
          pipe:close()
        end
      end))
    end)
    if not ok then
      listener:close()
      uv.fs_unlink(path)
      uv.fs_rmdir(dir)
      return nil, listen_err
    end
    local group = vim.api.nvim_create_augroup("MCPClientBridge", { clear = true })
    bridge = { listener = listener, path = path, peers = peers, group = group }
    vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = M.close })
    vim.api.nvim_create_autocmd("User", {
      group = group,
      pattern = { "MCPAttach", "MCPDetach", "MCPPolicyChanged", "MCPNotify" },
      callback = function(ev)
        if ev.match ~= "MCPNotify" or ev.data and ev.data.method == "notifications/tools/list_changed" then
          for _, changed in pairs(peers) do
            changed()
          end
        end
      end,
    })
  end
  return {
    name = "mcp-client",
    command = vim.v.progpath,
    args = { "--headless", "-n", "-u", "NONE", "-i", "NONE", "-l", relay, bridge.path },
    env = {},
  }
end

return M
