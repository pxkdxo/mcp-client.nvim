local tls = require("mcp-client.transport.tls")
local transport = require("mcp-client.transport.util")

local M = {}

local http_types = { http = true, sse = true, ["streamable-http"] = true }
local stdio_fields = { command = true, args = true, env = true, cwd = true }
local http_fields = { url = true, headers = true }

local function object(value)
  return type(value) == "table" and not vim.islist(value)
end

local function string_value(value)
  return type(value) == "string" and not value:find("%z")
end

local function variables(path)
  local workspace = vim.fs.dirname(path)
  if vim.tbl_contains({ ".vscode", ".cursor", ".mcphub" }, vim.fs.basename(workspace)) then
    workspace = vim.fs.dirname(workspace)
  end
  local separator = package.config:sub(1, 1)
  return {
    cwd = vim.fn.getcwd(),
    workspaceFolder = workspace,
    workspaceFolderBasename = vim.fs.basename(workspace),
    userHome = vim.uv.os_homedir(),
    pathSeparator = separator,
    ["/"] = separator,
  }
end

local function decode_servers(text)
  local ok, document = pcall(vim.json.decode, text)
  if not ok then
    error("expected valid JSON", 0)
  end
  if not object(document) or (document.servers ~= nil and document.mcpServers ~= nil) then
    error("expected one top-level mcpServers or servers object", 0)
  end
  local servers = document.mcpServers or document.servers
  if not object(servers) then
    error("expected a top-level mcpServers or servers object", 0)
  end
  return servers
end

local function convert(name, server, builtins)
  local function require_field(valid, field, expected)
    if not valid then
      error(string.format("server %s: %s %s", vim.json.encode(name), field, expected), 0)
    end
  end

  require_field(name:find("%S") and not name:find("%c"), "name", "must be non-empty and contain no control characters")
  require_field(object(server), "entry", "must be an object")

  local kind = server.type
  local stdio = server.command ~= nil
  require_field(stdio ~= (server.url ~= nil), "entry", "requires exactly one of command or url")
  require_field(
    kind == nil or (stdio and kind == "stdio") or (not stdio and http_types[kind]),
    "type",
    "does not match its transport"
  )
  require_field(server.disabled == nil or type(server.disabled) == "boolean", "disabled", "must be a boolean")

  local fields = stdio and stdio_fields or http_fields
  for field in pairs(server) do
    require_field(
      fields[field] or field == "type" or field == "disabled",
      vim.json.encode(field),
      "is not supported by JSON import"
    )
  end

  local function expand(value, field)
    require_field(string_value(value), field, "must be a string")
    require_field(
      not value:gsub("%${[^{}]*}", ""):find("${", 1, true),
      field,
      "contains a malformed variable expression"
    )
    return (
      value:gsub("%${([^{}]*)}", function(key)
        local env = key:match("^env:([A-Za-z_][A-Za-z0-9_]*)$") or key:match("^([A-Za-z_][A-Za-z0-9_]*)$")
        require_field(
          builtins[key] ~= nil or env ~= nil,
          field,
          "uses an unsupported variable " .. vim.json.encode(key)
        )
        local resolved = builtins[key] or vim.env[env]
        require_field(resolved ~= nil, field, "references an unset variable " .. vim.json.encode(key))
        return resolved
      end)
    )
  end

  local result = {}
  if stdio then
    result.command = expand(server.command, "command")
    require_field(result.command:find("%S"), "command", "must be an executable name")
    require_field(server.args == nil or vim.islist(server.args), "args", "must be an array")
    if server.args then
      result.args = vim.tbl_map(function(arg)
        return expand(arg, "args")
      end, server.args)
    end
    require_field(server.env == nil or object(server.env), "env", "must be an object")
    if server.env then
      result.env = {}
      for key, value in pairs(server.env) do
        require_field(key ~= "" and not key:find("[=%z]"), "env", "contains an invalid variable name")
        result.env[key] = expand(value, "env")
      end
    end
    local cwd = server.cwd == nil and builtins.cwd or expand(server.cwd, "cwd")
    require_field(cwd ~= "", "cwd", "must be a path")
    result.cwd = vim.fn.fnamemodify(cwd, ":p")
  else
    result.url = expand(server.url, "url")
    require_field(tls.parse_url(result.url), "url", "must resolve to an HTTP(S) endpoint")
    require_field(server.headers == nil or object(server.headers), "headers", "must be an object")
    if server.headers then
      result.headers = {}
      for key, value in pairs(server.headers) do
        local expanded = expand(value, "headers")
        require_field(
          transport.is_header_name(key) and not expanded:find("[\r\n]"),
          "headers",
          "must contain valid header names and values"
        )
        result.headers[key] = expanded
      end
    end
  end

  if server.disabled then
    result.tool_policy = { enabled = false }
  end
  return result
end

local function load(path)
  local stat = vim.uv.fs_stat(path)
  if not stat or stat.type ~= "file" then
    return nil, "expected a readable JSON file: " .. vim.json.encode(path)
  end
  local file, open_err = io.open(path, "rb")
  if not file then
    return nil, open_err
  end
  local text, read_err = file:read("*a")
  file:close()
  if not text then
    return nil, read_err
  end
  local ok, servers, source = pcall(function()
    local entries = decode_servers(text)
    local builtins = variables(path)
    local names = vim.tbl_keys(entries)
    table.sort(names)
    local converted = {}
    for _, name in ipairs(names) do
      converted[name] = convert(name, entries[name], builtins)
    end
    return converted, entries
  end)
  if not ok then
    return nil, servers
  end
  return servers, nil, source
end

function M.load(path)
  local servers, err = load(path)
  return servers, err
end

function M.preview(path)
  path = vim.fn.fnamemodify(path, ":p")
  local entries, err, source = load(path)
  if not entries then
    return vim.notify("mcp-client: " .. err, vim.log.levels.WARN)
  end
  local config = require("mcp-client.config")
  local names = vim.tbl_keys(entries)
  table.sort(names)
  local lines = { "MCP import  |  <Enter> import for this session  q cancel", vim.json.encode(path), "" }
  local imports = {}
  for _, name in ipairs(names) do
    if config._has_server(name) then
      lines[#lines + 1] = vim.json.encode(name) .. "  [already configured; skipped]"
    else
      local entry = entries[name]
      imports[name] = entry
      lines[#lines + 1] = vim.json.encode(name) .. (entry.tool_policy and "  [disabled]" or "")
      if entry.command then
        lines[#lines + 1] = "  argv: " .. vim.json.encode(vim.list_extend({ entry.command }, source[name].args or {}))
        lines[#lines + 1] = "  cwd:  " .. vim.json.encode(entry.cwd)
        if entry.env then
          local keys = vim.tbl_keys(entry.env)
          table.sort(keys)
          lines[#lines + 1] = "  env:  " .. vim.json.encode(keys)
        end
      else
        local endpoint = tls.parse_url(entry.url)
        lines[#lines + 1] = "  URL: "
          .. endpoint.origin
          .. (source[name].url:find("${", 1, true) and "/[expanded path hidden]" or endpoint.path)
          .. (endpoint.query ~= "" and "?[hidden]" or "")
        if entry.headers then
          local keys = vim.tbl_keys(entry.headers)
          table.sort(keys)
          lines[#lines + 1] = "  headers: " .. vim.json.encode(keys)
        end
      end
    end
  end
  if next(imports) == nil then
    lines[#lines + 1] = "No new servers to import."
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.cmd.sbuffer(buf)
  vim.keymap.set("n", "q", function()
    vim.api.nvim_buf_delete(buf, {})
  end, { buffer = buf })
  vim.keymap.set("n", "<CR>", function()
    local count, import_err = config._import_servers(imports)
    if not count then
      return vim.notify("mcp-client: " .. import_err, vim.log.levels.WARN)
    end
    vim.api.nvim_buf_delete(buf, {})
    vim.notify(string.format("mcp-client: imported %d server(s) for this session", count))
  end, { buffer = buf })
end

return M
