local policy = require("mcp-client.policy")
local rpc = require("mcp-client.rpc")

local M = {}

function M.get(client, prompt, callback)
  local arguments = vim.empty_dict()
  local declared = type(prompt.arguments) == "table" and prompt.arguments or {}
  local function collect(index)
    local field = declared[index]
    if field == nil then
      if not policy.available(client) then
        return callback("MCP server is disabled or unavailable")
      end
      return client:request({
        jsonrpc = "2.0",
        id = rpc.next_id(),
        method = "prompts/get",
        params = { name = prompt.name, arguments = arguments },
      }, function(err, result)
        if err then
          return callback(err)
        end
        local payload = rpc.unwrap_result(result)
        if type(payload) ~= "table" or type(payload.messages) ~= "table" then
          return callback("MCP prompt did not return messages")
        end
        callback(nil, payload.messages)
      end)
    end
    if type(field) ~= "table" or type(field.name) ~= "string" then
      return callback("MCP prompt declared an invalid argument")
    end
    local description = type(field.description) == "string" and (" (" .. field.description .. ")") or ""
    vim.ui.input({ prompt = field.name .. description .. ": " }, function(input)
      if input ~= nil or not field.required then
        arguments[field.name] = input
        collect(index + 1)
      end
    end)
  end
  collect(1)
end

return M
