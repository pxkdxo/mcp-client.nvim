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
    local complete
    require("mcp-client").setup({
      native_servers = {
        ui_server = {
          tool_policy = { allow = { "read_*" }, deny = { "read_?" } },
          tools = {
            read_file = {
              async = true,
              handler = function(args, done, ctx)
                calls = calls + 1
                ctx.progress(1, 2, "reading document")
                ctx.log("info", "opening document")
                complete = function()
                  done(nil, "read: " .. args.path)
                end
              end,
            },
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
    local editor = vim.api.nvim_get_current_win()
    local layout = vim.fn.winlayout()
    vim.cmd.MCP()
    local win = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_get_current_buf()
    assert.are.equal("editor", vim.api.nvim_win_get_config(win).relative)
    assert.are.same(layout, vim.fn.winlayout())
    vim.api.nvim_set_current_win(editor)
    vim.cmd.MCP()
    assert.are.equal(win, vim.api.nvim_get_current_win())
    local function content()
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    end
    local function select_tool()
      for index, text in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if text:match("read_file.+approval:") then
          vim.api.nvim_win_set_cursor(0, { index, 0 })
          return
        end
      end
      error("read_file is not listed")
    end
    select_tool()
    vim.fn.maparg("<CR>", "n", false, true).callback()
    assert.are.equal(1, calls)
    assert.is_true(vim.wait(500, function()
      return content():find("1/2  reading document", 1, true) ~= nil
    end))
    vim.fn.maparg("l", "n", false, true).callback()
    assert.matches("opening document", content(), 1, true)
    complete()
    assert.matches("read: document.txt", content(), 1, true)
    assert.is_nil(content():find("1/2  reading document", 1, true))

    select_tool()
    vim.fn.maparg("t", "n", false, true).callback()
    assert.are.equal(0, #avante.custom_tools())
    vim.fn.maparg("<Esc>", "n", false, true).callback()
    assert.is_false(vim.api.nvim_buf_is_valid(buf))
    assert.are.equal(editor, vim.api.nvim_get_current_win())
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
