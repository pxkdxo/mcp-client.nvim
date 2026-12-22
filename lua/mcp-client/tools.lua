local policy = require("mcp-client.policy")
local rpc = require("mcp-client.rpc")
local activity = require("mcp-client.activity")

local M = {}
local pending = {}
local prompting = false

local function next_prompt()
  if prompting or #pending == 0 then
    return
  end
  prompting = true
  local prompt = table.remove(pending, 1)
  prompt(function()
    prompting = false
    vim.schedule(next_prompt)
  end)
end

function M.call(client, name, arguments, source, callback, opts)
  opts = opts or {}
  arguments = vim.deepcopy(arguments or vim.empty_dict())
  if next(arguments) == nil then
    arguments = vim.empty_dict()
  end
  local settled, running = false, nil
  local function finish(err, output, payload)
    if not settled then
      settled = true
      if running then
        activity.finish(running)
        if err or output.is_error then
          activity.log(client.tool_policy, "error", name .. ": " .. (err or output.text))
        else
          activity.log(client.tool_policy, "info", name .. ": completed")
        end
      end
      callback(err, output, payload)
    end
  end
  local function decision()
    if opts.is_cancelled and opts.is_cancelled() then
      return "deny", "MCP tool call cancelled"
    end
    return policy.approval(client, name, arguments, source)
  end
  local function dispatch()
    running = activity.start(client.tool_policy, name)
    local ok, err = pcall(client.request, client, {
      jsonrpc = "2.0",
      id = rpc.next_id(),
      method = "tools/call",
      params = { name = name, arguments = arguments },
    }, function(request_err, result)
      if request_err then
        return finish(tostring(request_err))
      end
      local payload = rpc.unwrap_result(result)
      local parsed, output = pcall(M.result, payload)
      if not parsed then
        return finish("Invalid MCP tool result: " .. tostring(output))
      end
      finish(nil, output, payload)
    end, {
      on_progress = function(update)
        activity.update(running, update)
        if opts.on_progress then
          opts.on_progress(update)
        end
      end,
    })
    if not ok then
      finish(tostring(err))
    end
  end

  local initial, reason = decision()
  if initial == "deny" then
    return finish(reason or "MCP tool call denied")
  elseif initial == "allow" then
    return dispatch()
  end

  table.insert(pending, function(done)
    local current, current_reason = decision()
    if current ~= "ask" then
      done()
      if current == "deny" then
        return finish(current_reason or "MCP tool call denied")
      end
      return dispatch()
    end
    local answered = false
    local ok, prompt_err = pcall(function()
      vim.ui.select({ "Deny", "Allow once" }, {
        prompt = string.format(
          "Call MCP tool %q on %q (%s)? %s",
          name,
          client.name,
          source,
          vim.json.encode(arguments)
        ),
      }, function(choice)
        if answered then
          return
        end
        answered = true
        done()
        if choice ~= "Allow once" then
          return finish("MCP tool call declined")
        end
        local approved, denied_reason = decision()
        if approved == "deny" then
          return finish(denied_reason or "MCP tool call denied")
        end
        dispatch()
      end)
    end)
    if not ok and not answered then
      answered = true
      done()
      finish("MCP approval prompt failed: " .. tostring(prompt_err))
    end
  end)
  next_prompt()
end

local function media_label(block)
  return string.format("[MCP %s%s]", block.type, block.mimeType and " " .. block.mimeType or "")
end

local function content_blocks(value)
  if type(value) ~= "table" or not vim.islist(value) then
    return nil
  end
  for _, block in ipairs(value) do
    if type(block) ~= "table" or type(block.type) ~= "string" then
      return nil
    end
  end
  return value
end

function M.result(payload)
  local output = { text = "", images = {}, is_error = false }
  local blocks = type(payload) == "table" and content_blocks(payload.content)
  if type(payload) == "table" and (blocks or payload.structuredContent ~= nil or payload.isError == true) then
    local text = {}
    for _, block in ipairs(blocks or {}) do
      local kind = block.type
      if kind == "text" and type(block.text) == "string" then
        table.insert(text, block.text)
      elseif kind == "image" then
        local label = media_label(block)
        table.insert(text, label)
        if type(block.data) == "string" and type(block.mimeType) == "string" then
          table.insert(output.images, block)
        end
      elseif kind == "resource_link" then
        table.insert(text, string.format("%s: %s", block.title or block.name or "Resource", block.uri or ""))
      elseif kind == "resource" and type(block.resource) == "table" then
        local resource = block.resource
        table.insert(text, string.format("%s\n%s", resource.uri or "Resource", resource.text or media_label(block)))
      else
        table.insert(text, media_label(block))
      end
    end
    if payload.structuredContent ~= nil then
      local structured = vim.json.encode(payload.structuredContent)
      if not vim.tbl_contains(text, structured) then
        table.insert(text, structured)
      end
    end
    output.is_error = payload.isError == true
    output.text = table.concat(text, "\n\n")
    if output.is_error and output.text == "" then
      output.text = "MCP tool execution failed"
    end
  elseif type(payload) == "string" then
    output.text = payload
  elseif payload ~= nil then
    output.text = vim.json.encode(payload)
  end
  return output
end

return M
