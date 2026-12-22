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
    vim.fn.maparg("<Space>", "n", false, true).callback()
    select_tool()
    vim.fn.maparg("<CR>", "n", false, true).callback()
    assert.are.equal(1, calls)
    assert.is_true(vim.wait(500, function()
      return content():find("1/2  reading document", 1, true) ~= nil
    end))
    vim.fn.maparg("l", "n", false, true).callback()
    assert.matches("Logs: ui_server", content(), 1, true)
    assert.matches("opening document", content(), 1, true)
    assert.is_nil(content():find("approval:", 1, true))
    complete()
    assert.matches("Logs: ui_server", content(), 1, true)
    assert.is_nil(content():find("read: document.txt", 1, true))
    vim.fn.maparg("<Tab>", "n", false, true).callback()
    assert.matches("read: document.txt", content(), 1, true)
    assert.is_nil(content():find("opening document", 1, true))

    vim.fn.maparg("s", "n", false, true).callback()
    assert.matches("read_file.+approval:", vim.api.nvim_get_current_line())
    assert.is_nil(content():find("1/2  reading document", 1, true))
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

    vim.cmd.MCP()
    vim.fn.maparg("t", "n", false, true).callback()
    assert.matches("stdio  [connecting]", vim.api.nvim_get_current_line(), 1, true)
    assert.is_true(vim.wait(5000, function()
      return vim.api.nvim_get_current_line():find("[connected/stdio]  (0 tools)", 1, true) ~= nil
    end))
    assert.is_true(config.state().servers.stdio.enabled)

    local enabled = client.get_clients({ config_key = "stdio" })[1]
    vim.fn.maparg("r", "n", false, true).callback()
    assert.is_true(enabled:is_stopped())
    assert.is_true(vim.wait(5000, function()
      return vim.api.nvim_get_current_line():find("[connected/stdio]  (0 tools)", 1, true) ~= nil
    end))
    vim.cmd.close()
  end)

  it("finds a tool on a collapsed server and previews a prompt from that server", function()
    require("mcp-client").setup({
      native_servers = {
        dashboard_fixture = {
          tool_policy = { approval = "allow" },
          tools = {
            search = function(args)
              return "Limit: " .. args.limit
            end,
          },
          tool_meta = {
            search = {
              description = "Look up a document",
              inputSchema = {
                type = "object",
                required = { "limit" },
                properties = { limit = { type = "integer", default = 3 } },
              },
            },
          },
          prompts = {
            overview = function()
              return { messages = { { role = "user", content = { type = "text", text = "Draft an overview." } } } }
            end,
          },
        },
      },
    })
    vim.cmd.MCP()
    local function press(key)
      vim.fn.maparg(key, "n", false, true).callback()
    end
    local function content()
      return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    end
    vim.ui.select = function(choices, _, callback)
      assert.are.equal(1, #choices)
      callback(choices[1])
    end
    vim.ui.input = function(_, callback)
      callback("DOCUMENT")
    end
    assert.is_nil(content():find("search  [enabled", 1, true))
    press("f")
    assert.matches("search  [enabled", vim.api.nvim_get_current_line(), 1, true)
    vim.ui.input = function(opts, callback)
      assert.matches("limit*: integer", opts.prompt, 1, true)
      callback(opts.default)
    end
    press("<CR>")
    assert.matches("Limit: 3", content(), 1, true)
    press("s")
    press("b")
    assert.matches("Draft an overview.", content(), 1, true)
    vim.cmd.close()
  end)

  it("refreshes counts for collapsed servers and keeps the selection when folding from a tool", function()
    require("mcp-client").setup()
    local function server(name)
      local live = require("mcp-client.native").register({ name = name })
      local replies = {}
      function live:request(message, reply)
        assert.are.equal("tools/list", message.method)
        replies[#replies + 1] = reply
      end
      return live, replies
    end

    local _, first = server("first")
    local second, other = server("other")
    vim.cmd.MCP()
    local function content()
      return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    end

    local first_row = vim.api.nvim_win_get_cursor(0)[1]
    local press_enter = vim.fn.maparg("<CR>", "n", false, true).callback
    local press_space = vim.fn.maparg("<Space>", "n", false, true).callback
    assert.are.equal(1, #first)
    assert.are.equal(1, #other)

    press_enter()
    assert.matches("Listing tools...", content(), 1, true)
    assert.are.equal(1, #first)
    local failure = "server returned status 500: Error handling POST request"
    first[1](failure)
    assert.matches("Could not list tools: " .. failure, content(), 1, true)

    other[1](nil, { tools = {} })
    vim.cmd.normal({ "G", bang = true })
    assert.matches("(0 tools)", vim.api.nvim_get_current_line(), 1, true)
    press_space()
    assert.matches("No tools reported.", content(), 1, true)
    press_space()

    vim.api.nvim_exec_autocmds("User", {
      pattern = "MCPNotify",
      data = { client_id = second.id, method = "notifications/tools/list_changed" },
    })
    assert.is_true(vim.wait(500, function()
      return #other == 2
    end))
    assert.are.equal(1, #first)
    assert.matches("(0 tools)", vim.api.nvim_get_current_line(), 1, true)
    other[2](nil, { tools = { { name = "read_other" } } })
    assert.matches("(1 tool)", vim.api.nvim_get_current_line(), 1, true)
    assert.is_nil(content():find("read_other", 1, true))

    vim.api.nvim_win_set_cursor(0, { first_row, 0 })
    press_enter()
    assert.is_nil(content():find(failure, 1, true))
    press_enter()
    assert.are.equal(2, #first)
    press_space()
    first[2](nil, { tools = { { name = "read" } } })
    assert.is_nil(content():find("read  [enabled", 1, true))
    assert.matches("(1 tool)", vim.api.nvim_get_current_line(), 1, true)

    press_space()
    assert.are.equal(2, #first)
    assert.matches("read  [enabled, approval: default]", content(), 1, true)
    assert.is_nil(content():find(failure, 1, true))
    vim.cmd.normal({ "j", bang = true })
    press_space()
    assert.are.equal(first_row, vim.api.nvim_win_get_cursor(0)[1])
    assert.is_nil(content():find("read  [enabled", 1, true))

    vim.fn.maparg("R", "n", false, true).callback()
    assert.are.equal(3, #first)
    assert.are.equal(3, #other)
    assert.matches("(1 tool)", vim.api.nvim_get_current_line(), 1, true)
    vim.cmd.close()
  end)
end)
