-- The conformance runner supplies the URL of its loopback MCP fixture.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local client = require("mcp-client.client")
local rpc = require("mcp-client.rpc")

local scenario = assert(vim.env.MCP_CONFORMANCE_SCENARIO)
local context = vim.json.decode(vim.env.MCP_CONFORMANCE_CONTEXT or "{}")
local function await(predicate)
  assert(vim.wait(5000, predicate, 5), "MCP client callback timed out")
end

local conn, connect_error, done
client.connect({ url = assert(arg[1]), timeout = 1000, request_timeout = 3000 }, {
  on_connect = function(result, err)
    conn, connect_error, done = result, err, true
  end,
})
await(function()
  return done
end)
assert(conn, connect_error)

local function call(method, params)
  local response
  conn:request({
    jsonrpc = "2.0",
    id = rpc.next_id(),
    method = method,
    params = params or vim.empty_dict(),
  }, function(err, result)
    response = { err = err, result = result }
  end)
  await(function()
    return response ~= nil
  end)
  assert(not response.err, response.err)
  return rpc.unwrap_result(response.result)
end

local ok, err = xpcall(function()
  local listed = call("tools/list")
  if scenario == "tools_call" then
    local result = call("tools/call", { name = "add_numbers", arguments = { a = 2, b = 3 } })
    assert(result.content[1].text:find("5", 1, true))
  elseif scenario == "sse-retry" then
    local result = call("tools/call", { name = "test_reconnection", arguments = vim.empty_dict() })
    assert(result.content[1].text:find("Reconnection", 1, true))
  elseif scenario == "http-custom-headers" then
    for _, invocation in ipairs(context.toolCalls) do
      call("tools/call", { name = invocation.name, arguments = invocation.arguments })
    end
  elseif scenario == "http-standard-headers" then
    call("tools/call", { name = listed.tools[1].name, arguments = vim.empty_dict() })
    local resources = call("resources/list")
    call("resources/read", { uri = resources.resources[1].uri })
    local prompts = call("prompts/list")
    call("prompts/get", { name = prompts.prompts[1].name, arguments = vim.empty_dict() })
  end
end, debug.traceback)
conn:disconnect()
if not ok then
  error(err)
end
