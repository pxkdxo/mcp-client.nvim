local bridge = require("mcp-client.bridge")
local acp = require("mcp-client.adapters.codecompanion_acp")
local client = require("mcp-client.client")

describe("CodeCompanion ACP", function()
  local resolver, select, process, buffer, previous_buffer, lsp_id, state_home, previous_state_home

  before_each(function()
    resolver = package.loaded["codecompanion.adapters.acp"]
    select = vim.ui.select
    previous_buffer = vim.api.nvim_get_current_buf()
    previous_state_home = vim.env.XDG_STATE_HOME
    state_home = vim.fn.tempname()
    vim.env.XDG_STATE_HOME = state_home
  end)

  after_each(function()
    if process then
      process:write(nil)
      process:wait(3000)
      process = nil
    end
    acp.setup(false)
    bridge.close()
    client._reset_registry()
    if lsp_id then
      local lsp = vim.lsp.get_client_by_id(lsp_id)
      if vim.fn.has("nvim-0.11") == 1 then
        lsp:stop()
      else
        lsp.stop()
      end
      lsp_id = nil
    end
    if buffer then
      vim.api.nvim_set_current_buf(previous_buffer)
      vim.api.nvim_buf_delete(buffer, { force = true })
      buffer = nil
    end
    vim.ui.select = select
    vim.env.XDG_STATE_HOME = previous_state_home
    package.loaded["codecompanion.adapters.acp"] = resolver
  end)

  it("extends an ACP adapter and reads an unsaved buffer only after approval", function()
    if vim.fn.has("win32") == 1 then
      pending("requires a Unix socket")
      return
    end
    require("mcp-client").setup({
      builtin_neovim = true,
      native_servers = {
        unrelated = {
          tools = {
            hello = function()
              return "unrelated"
            end,
          },
        },
      },
    })
    buffer = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(buffer)
    vim.api.nvim_buf_set_lines(buffer, 0, -1, true, { "unsaved editor text" })

    local configured_server = { name = "existing", command = "existing", args = {}, env = {} }
    package.loaded["codecompanion.adapters.acp"] = {
      resolve = function()
        return { type = "acp", defaults = { mcpServers = { configured_server } } }
      end,
    }
    acp.setup({ servers = { "neovim" } })
    local adapter = require("codecompanion.adapters.acp").resolve("fixture")
    assert.are.same(configured_server, adapter.defaults.mcpServers[1])
    local spec = adapter.defaults.mcpServers[2]
    assert.are.equal("mcp-client", spec.name)
    local path = spec.args[#spec.args]
    assert.are.equal(448, bit.band(vim.uv.fs_stat(vim.fs.dirname(path)).mode, 511))
    assert.are.equal(384, bit.band(vim.uv.fs_stat(path).mode, 511))

    local replies, notifications = {}, {}
    local partial = ""
    process = vim.system(vim.list_extend({ spec.command }, spec.args), {
      stdin = true,
      stdout = function(_, chunk)
        if chunk then
          partial = partial .. chunk
          while true do
            local newline = partial:find("\n", 1, true)
            if not newline then
              break
            end
            local response = vim.json.decode(partial:sub(1, newline - 1))
            partial = partial:sub(newline + 1)
            if response.id then
              replies[response.id] = response
            else
              notifications[response.method] = response
            end
          end
        end
      end,
    })
    local function send(id, method, params)
      process:write(vim.json.encode({ jsonrpc = "2.0", id = id, method = method, params = params }) .. "\n")
    end
    local function reply(id)
      assert.is_true(
        vim.wait(3000, function()
          return replies[id] ~= nil
        end),
        "missing MCP reply for " .. id
      )
      return replies[id].result
    end

    send(1, "initialize", { protocolVersion = "2025-11-25" })
    assert.is_true(reply(1).capabilities.tools.listChanged)
    send(nil, "notifications/initialized")
    send(2, "tools/list")
    assert.are.same(
      {
        "mcp_neovim__get_buffer",
        "mcp_neovim__get_diagnostics",
        "mcp_neovim__list_buffers",
        "mcp_neovim__lsp_query",
      },
      vim.tbl_map(function(tool)
        return tool.name
      end, reply(2).tools)
    )

    local approve
    vim.ui.select = function(_, opts, callback)
      assert.matches("CodeCompanion ACP", opts.prompt, 1, true)
      approve = callback
    end
    local call = { name = "mcp_neovim__get_buffer", arguments = { buffer = buffer } }
    send(3, "tools/call", call)
    assert.is_true(vim.wait(3000, function()
      return approve ~= nil
    end))
    assert.is_nil(replies[3])
    approve("Deny")
    assert.is_true(reply(3).isError)
    approve = nil
    send(4, "tools/call", call)
    assert.is_true(vim.wait(3000, function()
      return approve ~= nil
    end))
    approve("Allow once")
    assert.are.equal("unsaved editor text", reply(4).structuredContent.text)

    vim.api.nvim_exec_autocmds("User", { pattern = "MCPPolicyChanged" })
    assert.is_true(vim.wait(3000, function()
      return notifications["notifications/tools/list_changed"] ~= nil
    end))
    bridge.close()
    assert.is_nil(vim.uv.fs_stat(path))
  end)

  it("queries an attached language server using its negotiated position encoding", function()
    buffer = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(buffer)
    vim.api.nvim_buf_set_name(buffer, vim.fn.tempname() .. ".lua")
    vim.api.nvim_buf_set_lines(buffer, 0, -1, true, { "𝄞 variable" })
    local position
    lsp_id = assert(vim.lsp.start({
      name = "mcp-test-lsp",
      cmd = function(dispatchers)
        local request_id = 0
        local stopped = false
        return {
          request = function(method, params, callback)
            request_id = request_id + 1
            if method == "initialize" then
              callback(nil, { capabilities = { hoverProvider = true, positionEncoding = "utf-16" } })
            elseif method == "textDocument/hover" then
              position = params.position
              callback(nil, { contents = "hover from attached LSP" })
            elseif method == "shutdown" then
              callback(nil, nil)
            end
            return true, request_id
          end,
          notify = function(method)
            if method == "exit" then
              stopped = true
              dispatchers.on_exit(0, 0)
            end
            return true
          end,
          is_closing = function()
            return stopped
          end,
          terminate = function()
            stopped = true
            dispatchers.on_exit(0, 0)
          end,
        }
      end,
    }, { bufnr = buffer }))

    require("mcp-client").setup({ builtin_neovim = true })
    local live = client.get_clients({ name = "neovim" })[1]
    local result, failure
    live:request({
      method = "tools/call",
      params = { name = "lsp_query", arguments = { query = "hover", buffer = buffer, line = 1, column = 6 } },
    }, function(err, value)
      result, failure = value, err
    end)
    assert.is_true(vim.wait(3000, function()
      return result ~= nil or failure ~= nil
    end))
    assert.is_nil(failure)
    assert.are.same({ line = 0, character = 3 }, position)
    assert.are.equal("hover from attached LSP", result.result.contents)
  end)
end)
