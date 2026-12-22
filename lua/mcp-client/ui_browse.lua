local prompts = require("mcp-client.prompts")
local resources = require("mcp-client.resources")
local rpc = require("mcp-client.rpc")
local tools = require("mcp-client.tools")
local M = {}

function M.pick(live, active, callback)
  local methods = {
    { "resources/list", "resources", "uri" },
    { "resources/templates/list", "resourceTemplates", "uriTemplate" },
    { "prompts/list", "prompts", "name" },
  }
  local pending, choices = #methods, {}
  for _, method in ipairs(methods) do
    rpc.list_all(live, method[1], method[2], function(_, items)
      resources.append_choices(choices, live, items, method[3])
      pending = pending - 1
      if pending ~= 0 or not active() then
        return
      end
      if #choices == 0 then
        return callback(nil, "No resources or prompts could be listed")
      end
      local function label(choice)
        local name = type(choice.item.name) == "string" and choice.item.name or choice.item[choice.field]
        local kind = choice.field == "name" and "Prompt" or choice.field == "uri" and "Resource" or "Template"
        return (kind .. ": " .. name):gsub("%c", " ")
      end
      table.sort(choices, function(a, b)
        return label(a) < label(b)
      end)
      vim.ui.select(choices, { prompt = "Browse " .. live.name, format_item = label }, function(choice)
        if not choice or not active() then
          return
        end
        if choice.field ~= "name" then
          return resources.open(choice, function(err, content, uri)
            callback(label(choice), err, uri and content and (uri .. "\n\n" .. content))
          end)
        end
        prompts.get(live, choice.item, function(err, messages)
          local text = {}
          for _, message in ipairs(messages or {}) do
            if type(message) == "table" then
              local role = type(message.role) == "string" and message.role or "user"
              text[#text + 1] = role .. ":\n" .. tools.result({ content = { message.content } }).text
            end
          end
          callback(label(choice), err, table.concat(text, "\n\n"))
        end)
      end)
    end)
  end
end

return M
