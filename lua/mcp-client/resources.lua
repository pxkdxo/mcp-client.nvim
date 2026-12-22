local policy = require("mcp-client.policy")
local rpc = require("mcp-client.rpc")
local tools = require("mcp-client.tools")
local template = require("mcp-client.uri_template")

local M = {}

function M.read(client, uri, callback)
  if not policy.available(client) then
    return callback("MCP server is disabled or unavailable")
  end
  client:request({
    jsonrpc = "2.0",
    id = rpc.next_id(),
    method = "resources/read",
    params = { uri = uri },
  }, function(err, result)
    if err then
      return callback(err)
    end
    local payload = rpc.unwrap_result(result)
    if type(payload) ~= "table" or type(payload.contents) ~= "table" then
      return callback(nil, tools.result(payload).text)
    end
    local text = {}
    for _, item in ipairs(payload.contents) do
      if type(item) == "table" and type(item.text) == "string" then
        text[#text + 1] = item.text
      end
    end
    if #text == 0 then
      return callback("resource has no textual content")
    end
    callback(nil, table.concat(text, "\n\n"))
  end)
end

function M.append_choices(choices, client, items, field)
  for _, item in ipairs(items or {}) do
    if type(item) == "table" and type(item[field]) == "string" then
      choices[#choices + 1] = { client = client, item = item, field = field }
    end
  end
end

function M.open(choice, callback)
  local function read(uri)
    M.read(choice.client, uri, function(err, content)
      callback(err, content, uri)
    end)
  end
  if choice.field == "uri" then
    return read(choice.item.uri)
  end
  local parsed, err = template.parse(choice.item.uriTemplate)
  if not parsed then
    return callback(err)
  end
  local values = {}
  local function collect(i)
    local name = parsed.variables[i]
    if not name then
      return read(template.expand(parsed, values))
    end
    vim.ui.input({ prompt = name .. ": " }, function(input)
      if input ~= nil then
        if input ~= "" or not parsed.optional[name] then
          values[name] = input
        end
        collect(i + 1)
      end
    end)
  end
  collect(1)
end

function M.pick(choices, callback)
  if #choices == 0 then
    return vim.notify("mcp-client: no resources are available", vim.log.levels.INFO)
  end
  vim.ui.select(choices, {
    prompt = "MCP resource",
    format_item = function(choice)
      return string.format("[%s] %s", choice.client.name, choice.item.name or choice.item[choice.field])
    end,
  }, function(choice)
    if not choice then
      return
    end
    M.open(choice, function(err, content, uri)
      if err then
        return vim.notify("mcp-client: resource read failed: " .. tostring(err), vim.log.levels.WARN)
      end
      callback(string.format("### %s\n%s", uri, content))
    end)
  end)
end

return M
