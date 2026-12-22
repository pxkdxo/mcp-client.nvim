local bridge = require("mcp-client.bridge")

local M = {}
local enabled, allowed, wrapped

local function attach(adapter)
  local defaults = adapter.defaults or {}
  local servers = defaults.mcpServers
  if servers == "inherit_from_config" then
    local config = require("codecompanion.config")
    servers = config.mcp.opts.acp_enabled and require("codecompanion.mcp").transform_to_acp() or {}
  end
  servers = type(servers) == "table" and servers or {}
  for _, entry in ipairs(servers) do
    if entry.name == "mcp-client" then
      return
    end
  end
  local spec, err = bridge.server(allowed)
  if not spec then
    vim.notify_once("mcp-client: could not attach ACP: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  adapter.defaults = vim.tbl_extend("force", defaults, {
    mcpServers = vim.list_extend(vim.list_extend({}, servers), { spec }),
  })
end

function M.setup(opts)
  assert(
    opts == nil or type(opts) == "boolean" or type(opts) == "table",
    "CodeCompanion ACP options must be a boolean or table"
  )
  local selected
  if type(opts) == "table" and opts.servers ~= nil then
    assert(vim.islist(opts.servers), "CodeCompanion ACP servers must be a list")
    selected = {}
    for _, name in ipairs(opts.servers) do
      assert(type(name) == "string" and name ~= "", "CodeCompanion ACP server names must be non-empty strings")
      selected[name] = true
    end
  end
  if enabled and (not opts or not vim.deep_equal(selected, allowed)) then
    bridge.close()
  end
  enabled, allowed = opts, selected
  if not enabled then
    return
  end
  local ok, acp = pcall(require, "codecompanion.adapters.acp")
  if not ok or type(acp.resolve) ~= "function" then
    vim.notify_once(
      "mcp-client: this CodeCompanion version does not expose an ACP adapter resolver",
      vim.log.levels.WARN
    )
    return
  end
  if wrapped == acp then
    return
  end
  local resolve = acp.resolve
  acp.resolve = function(adapter, resolve_opts)
    local resolved = resolve(adapter, resolve_opts)
    if enabled and type(resolved) == "table" and resolved.type == "acp" then
      attach(resolved)
    end
    return resolved
  end
  wrapped = acp
end

return M
