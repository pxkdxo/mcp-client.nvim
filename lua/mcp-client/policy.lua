local M = {}

local decisions = { allow = true, ask = true, deny = true }

local function check_rule(rule)
  assert(
    rule == nil or type(rule) == "function" or decisions[rule],
    "tool approval must be allow, ask, deny, or a function"
  )
end

function M.new(key, config, defaults)
  local rules = vim.tbl_deep_extend("force", defaults or {}, config.tool_policy or {})
  assert(rules.enabled == nil or type(rules.enabled) == "boolean", "tool_policy.enabled must be a boolean")
  for _, setting in ipairs({ "allow", "deny" }) do
    local patterns = rules[setting]
    assert(patterns == nil or vim.islist(patterns), "tool_policy." .. setting .. " must be a list of globs")
    for _, pattern in ipairs(patterns or {}) do
      assert(type(pattern) == "string", "tool filter globs must be strings")
    end
  end
  check_rule(rules.approval)
  assert(
    rules.tools == nil or type(rules.tools) == "table",
    "tool_policy.tools must be a map of tool names to approvals"
  )
  for name, rule in pairs(rules.tools or {}) do
    assert(type(name) == "string", "tool approval keys must be original tool names")
    check_rule(rule)
  end

  local identity = config.url and { "http", config.url }
    or config.command and { "stdio", config.command, config.args or {}, config.cwd or "" }
    or { "native" }
  vim.list_extend(identity, { key, config.name or key })
  return { id = vim.fn.sha256(vim.json.encode(identity)), rules = rules }
end

local function path(policy, setting, tool)
  if not policy or not policy.id then
    return
  end
  local file = tool and setting .. "-" .. vim.fn.sha256(tool) or setting
  return vim.fs.joinpath(vim.fn.stdpath("state"), "mcp-client", "policy", policy.id, file)
end

local function read(policy, setting, tool)
  local file = path(policy, setting, tool)
  if not file then
    return
  end
  local fd, _, code = vim.uv.fs_open(file, "r", 0)
  if not fd then
    return code ~= "ENOENT" and "deny" or nil
  end
  local value = vim.uv.fs_read(fd, 16, 0)
  vim.uv.fs_close(fd)
  return value or "deny"
end

function M.write(policy, setting, tool, value)
  local file = assert(path(policy, setting, tool), "server is not configurable")
  local dir = vim.fs.dirname(file)
  local made, mkdir_err = pcall(vim.fn.mkdir, dir, "p", 448)
  if not made then
    return nil, mkdir_err
  end
  local fd, temp = vim.uv.fs_mkstemp(file .. ".XXXXXX")
  if not fd then
    return nil, temp
  end
  local written, write_err = vim.uv.fs_write(fd, value, 0)
  local closed, close_err = vim.uv.fs_close(fd)
  local renamed, rename_err
  if written == #value and closed then
    renamed, rename_err = vim.uv.fs_rename(temp, file)
  end
  if not renamed then
    vim.uv.fs_unlink(temp)
    return nil, write_err or close_err or rename_err or "could not save MCP policy"
  end
  return true
end

local function matches(patterns, name)
  for _, pattern in ipairs(patterns or {}) do
    local lua_pattern = vim.pesc(pattern):gsub("%%[*]", ".*"):gsub("%%[?]", ".")
    if name:match("^" .. lua_pattern .. "$") then
      return true
    end
  end
  return false
end

function M.enabled(policy)
  local rules = policy and policy.rules or {}
  local saved = read(policy, "server")
  return rules.enabled ~= false and (saved == nil or saved == "enabled")
end

function M.allowed_by_filter(policy, name)
  local rules = policy and policy.rules or {}
  return (rules.allow == nil or matches(rules.allow, name)) and not matches(rules.deny, name)
end

function M.visible(policy, name)
  return M.enabled(policy) and M.allowed_by_filter(policy, name) and read(policy, "filter", name) ~= "deny"
end

function M.available(client)
  return not client:is_stopped() and M.enabled(client.tool_policy)
end

function M.saved_approval(policy, tool)
  return read(policy, "approval", tool) or "default"
end

local function evaluate(rule, context)
  if type(rule) == "function" then
    local ok, value, reason = pcall(rule, vim.deepcopy(context))
    if not ok then
      return "deny", "MCP approval hook failed"
    end
    return value, reason
  end
  return rule
end

function M.approval(client, name, arguments, source)
  local policy = client.tool_policy
  if not M.available(client) or not M.visible(policy, name) then
    return "deny", "MCP tool is disabled or unavailable"
  end
  local rules = policy and policy.rules or {}
  local context = { server = client.name, tool = name, arguments = arguments, source = source }
  local server_rule, server_reason = evaluate(rules.approval, context)
  local tool_rule, tool_reason = evaluate((rules.tools or {})[name], context)
  if
    server_rule == "deny"
    or tool_rule == "deny"
    or (server_rule ~= nil and not decisions[server_rule])
    or (tool_rule ~= nil and not decisions[tool_rule])
  then
    return "deny", tool_reason or server_reason or "MCP tool denied by configuration"
  end
  local saved = M.saved_approval(policy, name)
  if decisions[saved] then
    return saved
  end
  return tool_rule or server_rule or "ask"
end

function M.changed()
  vim.schedule(function()
    vim.api.nvim_exec_autocmds("User", { pattern = "MCPPolicyChanged", modeline = false })
  end)
end

return M
