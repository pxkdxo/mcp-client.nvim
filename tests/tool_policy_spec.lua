local client = require("mcp-client.client")
local policy = require("mcp-client.policy")
local tools = require("mcp-client.tools")
local avante = require("mcp-client.adapters.avante")

describe("MCP tool permissions", function()
  local state_home, original_home
  local select, input = vim.ui.select, vim.ui.input

  before_each(function()
    original_home = vim.env.XDG_STATE_HOME
    state_home = vim.fn.tempname()
    vim.env.XDG_STATE_HOME = state_home
  end)

  after_each(function()
    vim.ui.select, vim.ui.input = select, input
    vim.env.XDG_STATE_HOME = original_home
    client._reset_registry()
    vim.fn.delete(state_home, "rf")
  end)

  it(
    "rechecks a cached tool after approval and gives the configured denial precedence over a saved approval",
    function()
      local issued = 0
      local live = require("mcp-client.native").register({
        name = "policy_server",
        tools = {
          read = function()
            issued = issued + 1
            return "ok"
          end,
        },
        tool_policy = {
          approval = function(ctx)
            assert.are.equal("read", ctx.tool)
            return ctx.arguments.blocked and "deny" or "ask", "blocked in Lua"
          end,
        },
      })
      local answer, result, err
      vim.ui.select = function(_, _, callback)
        answer = callback
      end
      local cached = avante.custom_tools()[1]
      cached.func({}, {
        on_complete = function(value, failure)
          result, err = value, failure
        end,
      })
      assert.is_function(answer)
      assert(policy.write(live.tool_policy, "filter", "read", "deny"))
      answer("Allow once")
      assert.is_nil(result)
      assert.matches("disabled", err)
      assert.are.equal(0, issued)
      assert.are.equal(0, #avante.custom_tools())

      assert(policy.write(live.tool_policy, "filter", "read", "default"))
      assert(policy.write(live.tool_policy, "approval", "read", "allow"))
      tools.call(live, "read", { blocked = true }, ":MCP", function(failure)
        err = failure
      end)
      assert.are.equal("blocked in Lua", err)
      assert.are.equal(0, issued)
    end
  )

  it("uses glob filters and the same approval path for a :MCP test call and chat calls", function()
    local calls = 0
    require("mcp-client").setup({
      native_servers = {
        ui_server = {
          tool_policy = { allow = { "read_*" }, deny = { "read_?" } },
          tools = {
            read_file = function(args)
              calls = calls + 1
              return "read: " .. args.path
            end,
            read_x = error,
            write_file = error,
          },
        },
      },
    })
    local listed = avante.custom_tools()
    assert.are.equal(1, #listed)
    assert.are.equal("mcp_ui_server__read_file", listed[1].name)

    vim.ui.input = function(_, callback)
      callback('{"path":"document.txt"}')
    end
    vim.ui.select = function(_, opts, callback)
      assert.matches("document.txt", opts.prompt, 1, true)
      callback("Allow once")
    end
    vim.cmd.MCP()
    local buf = vim.api.nvim_get_current_buf()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local row
    for index, text in ipairs(lines) do
      if text:match("read_file") then
        row = index
      end
    end
    assert.is_number(row)
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    vim.fn.maparg("<CR>", "n", false, true).callback()
    assert.are.equal(1, calls)
    assert.matches("read: document.txt", table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"), 1, true)

    vim.fn.maparg("t", "n", false, true).callback()
    assert.are.equal(0, #avante.custom_tools())
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("stops a disabled stdio server and restores it only after it is re-enabled", function()
    local setup = require("mcp-client").setup
    local commands = require("mcp-client.commands")
    local config = require("mcp-client.config")
    local opts = {
      servers = {
        stdio = {
          command = vim.v.progpath,
          args = { "--clean", "-l", vim.fn.fnamemodify("tests/fixtures/stdio_server.lua", ":p"), "modern" },
        },
      },
    }
    setup(opts)
    assert.is_true(vim.wait(5000, function()
      return #client.get_clients({ config_key = "stdio" }) == 1
    end))
    local live = client.get_clients({ config_key = "stdio" })[1]
    assert(commands.set_enabled("stdio", false))
    assert.is_true(live:is_stopped())

    local connect = client.connect
    local attempted = false
    client.connect = function(...)
      attempted = true
      return connect(...)
    end
    local ok, err = pcall(setup, opts)
    client.connect = connect
    assert.is_true(ok, err)
    assert.is_false(attempted)
    assert.is_false(config.state().servers.stdio.enabled)
    assert.are.equal(0, #client.get_clients({ config_key = "stdio" }))

    assert(commands.set_enabled("stdio", true))
    assert.is_true(vim.wait(5000, function()
      return #client.get_clients({ config_key = "stdio" }) == 1
    end))
    assert.is_true(config.state().servers.stdio.enabled)
  end)
end)
