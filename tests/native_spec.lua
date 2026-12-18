local client = require("mcp-client.client")
local native = require("mcp-client.native")

--- A native server is an in-process, Lua-function-backed "client" that
--- registers into the same registry `get_clients()` reads, with the same
--- object shape (`id`, `name`, `is_stopped()`, `request`, `notify`) as a
--- remote server connection, so adapters can't tell native from remote apart.

describe("native (in-process server registration)", function()
  after_each(function()
    client._reset_registry()
  end)

  it("registers a native server's tool callable through request(), visible in get_clients()", function()
    local example = require("tests.fixtures.example_native_server")
    local server = native.register(example)

    assert.is_not_nil(server.id)
    assert.are.equal("example-native", server.name)
    assert.is_function(server.is_stopped)
    assert.is_function(server.request)
    assert.is_function(server.notify)
    assert.is_false(server:is_stopped())

    local all = client.get_clients()
    assert.are.equal(1, #all)
    assert.are.equal(server.id, all[1].id)
    local by_name = client.get_clients({ name = "example-native" })
    assert.are.equal(1, #by_name)

    local got
    server:request({
      jsonrpc = "2.0",
      id = 1,
      method = "tools/call",
      params = { name = "echo", arguments = { text = "hello" } },
    }, function(err, result, response)
      got = { err = err, result = result, response = response }
    end)

    assert.is_not_nil(got)
    assert.is_nil(got.err)
    assert.is_not_nil(got.result)
    assert.are.equal("hello", got.result.text)
  end)

  it("registers with empty capability tables without error, and is inert", function()
    local server = native.register({ name = "empty-native", tools = {}, resources = {}, prompts = {} })

    assert.is_not_nil(server.id)
    assert.is_false(server:is_stopped())
    assert.are.equal(1, #client.get_clients({ name = "empty-native" }))

    local got
    server:request({
      jsonrpc = "2.0",
      id = 1,
      method = "tools/call",
      params = { name = "nonexistent", arguments = {} },
    }, function(err, result, response)
      got = { err = err, result = result, response = response }
    end)

    assert.is_not_nil(got)
    assert.is_not_nil(got.err)
    assert.is_nil(got.result)
  end)

  it("surfaces a Lua error raised inside a tool function via (err, result, context), not a crash", function()
    local example = require("tests.fixtures.example_native_server")
    local server = native.register(example)

    local got
    local ok = pcall(function()
      server:request({
        jsonrpc = "2.0",
        id = 2,
        method = "tools/call",
        params = { name = "boom", arguments = {} },
      }, function(err, result, response)
        got = { err = err, result = result, response = response }
      end)
    end)

    -- request() must never throw; errors surface via the callback.
    assert.is_true(ok)
    assert.is_not_nil(got)
    assert.is_not_nil(got.err)
    assert.is_nil(got.result)
    assert.matches("boom", tostring(got.err))
  end)

  it("notify() does not error even though native servers have nothing to notify", function()
    local server = native.register({ name = "notify-native", tools = {}, resources = {}, prompts = {} })
    assert.has_no.errors(function()
      server:notify({ jsonrpc = "2.0", method = "notifications/initialized", params = {} })
    end)
  end)

  it("answers tools/list with the registered tool names, MCP-shaped", function()
    local example = require("tests.fixtures.example_native_server")
    local server = native.register(example)

    local got
    server:request({
      jsonrpc = "2.0",
      id = 1,
      method = "tools/list",
      params = {},
    }, function(err, result, response)
      got = { err = err, result = result, response = response }
    end)

    assert.is_not_nil(got)
    assert.is_nil(got.err)
    assert.is_not_nil(got.result)
    assert.is_not_nil(got.result.tools)

    local names = {}
    for _, tool in ipairs(got.result.tools) do
      names[tool.name] = true
    end
    assert.is_true(names.echo)
    assert.is_true(names.boom)
  end)

  it("answers tools/list with an empty list for a tool-less native server", function()
    local server = native.register({ name = "empty-list-native", tools = {}, resources = {}, prompts = {} })

    local got
    server:request({
      jsonrpc = "2.0",
      id = 1,
      method = "tools/list",
      params = {},
    }, function(err, result, response)
      got = { err = err, result = result, response = response }
    end)

    assert.is_nil(got.err)
    assert.are.equal(0, #got.result.tools)
  end)

  it("uses a native async deadline and ignores completion after cancellation or timeout", function()
    local callbacks, completions = {}, {}
    local server = native.register({
      name = "async",
      request_timeout = 30,
      tools = {
        wait = {
          async = true,
          handler = function(args, done)
            completions[args.slot] = done
          end,
        },
      },
    })
    for id = 1, 2 do
      server:request(
        { id = id, method = "tools/call", params = { name = "wait", arguments = { slot = id } } },
        function(err)
          callbacks[#callbacks + 1] = err or "success"
        end
      )
    end
    assert.are.equal(0, #callbacks)
    server:notify({ method = "notifications/cancelled", params = { requestId = 1 } })
    completions[1](nil, "too late")
    assert.is_true(vim.wait(500, function()
      return #callbacks >= 2
    end))
    completions[2](nil, "too late")
    assert.are.same({ "native request cancelled", "native request timed out" }, callbacks)
  end)
end)
