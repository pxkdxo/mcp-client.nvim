local tls = require("mcp-client.transport.tls")
local transport = require("mcp-client.transport.util")

local M = {}

local http_types = { http = true, sse = true, ["streamable-http"] = true }
local stdio_fields = { command = true, args = true, env = true, cwd = true }
local http_fields = { url = true, headers = true }

local function object(value)
  return type(value) == "table" and not vim.islist(value)
end

local function literal(value)
  return type(value) == "string" and not value:find("%z") and not value:find("${", 1, true)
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

local function convert(name, server)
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
  local result = {}
  for field, value in pairs(server) do
    if fields[field] then
      result[field] = value
    else
      require_field(field == "type" or field == "disabled", vim.json.encode(field), "is not supported by JSON import")
    end
  end

  if stdio then
    require_field(literal(server.command) and server.command:find("%S"), "command", "must be a literal executable name")
    require_field(server.cwd == nil or (literal(server.cwd) and server.cwd ~= ""), "cwd", "must be a literal path")
    require_field(server.args == nil or vim.islist(server.args), "args", "must be an array")
    for _, arg in ipairs(server.args or {}) do
      require_field(literal(arg), "args", "must contain literal strings")
    end
    require_field(server.env == nil or object(server.env), "env", "must be an object")
    for key, value in pairs(server.env or {}) do
      require_field(
        key ~= "" and not key:find("[=%z]") and literal(value),
        "env",
        "must contain literal strings with valid variable names"
      )
    end
    result.cwd = vim.fn.fnamemodify(server.cwd or vim.fn.getcwd(), ":p")
  else
    require_field(literal(server.url) and tls.parse_url(server.url), "url", "must be a literal HTTP(S) endpoint")
    require_field(server.headers == nil or object(server.headers), "headers", "must be an object")
    for key, value in pairs(server.headers or {}) do
      require_field(
        transport.is_header_name(key) and literal(value) and not value:find("[\r\n]"),
        "headers",
        "must contain literal strings with valid header names and values"
      )
    end
  end

  if server.disabled then
    result.tool_policy = { enabled = false }
  end
  return result
end

function M.load(path)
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
  local ok, servers = pcall(function()
    local entries = decode_servers(text)
    local names = vim.tbl_keys(entries)
    table.sort(names)
    local converted = {}
    for _, name in ipairs(names) do
      converted[name] = convert(name, entries[name])
    end
    return converted
  end)
  if not ok then
    return nil, servers
  end
  return servers
end

function M.preview(path)
  path = vim.fn.fnamemodify(path, ":p")
  local entries, err = M.load(path)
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
        lines[#lines + 1] = "  argv: " .. vim.json.encode(vim.list_extend({ entry.command }, entry.args or {}))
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
          .. endpoint.path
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
