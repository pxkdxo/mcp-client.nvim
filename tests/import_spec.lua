local mcp = require("mcp-client")
local client = require("mcp-client.client")
local config = require("mcp-client.config")

describe("JSON server import", function()
  local path, calls, connect, original_buf, notify

  local function write(document)
    assert.are.equal(0, vim.fn.writefile({ vim.json.encode(document) }, path))
  end

  local function preview()
    vim.cmd.MCPImport(vim.fn.fnameescape(path))
    local buf = vim.api.nvim_get_current_buf()
    assert.are_not.equal(original_buf, buf)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end

  local function press(key)
    vim.fn.maparg(key, "n", false, true).callback()
  end

  before_each(function()
    path = vim.fn.tempname() .. " servers.json"
    original_buf = vim.api.nvim_get_current_buf()
    connect, notify = client.connect, vim.notify
    calls = {}
    client.connect = function(server)
      calls[#calls + 1] = server
    end
  end)

  after_each(function()
    client.connect, vim.notify = connect, notify
    if vim.api.nvim_get_current_buf() ~= original_buf then
      vim.api.nvim_buf_delete(vim.api.nvim_get_current_buf(), { force = true })
    end
    config._reset()
    client._reset_registry()
    vim.fn.delete(path)
  end)

  it("loads VS Code's servers object without connecting and rejects unexpanded placeholders", function()
    write({
      servers = {
        remote = {
          type = "http",
          url = "https://example.test/mcp",
          headers = { Authorization = "Bearer sample" },
        },
      },
    })
    local servers = assert(mcp.load_servers(path))
    assert.are.same({
      remote = { url = "https://example.test/mcp", headers = { Authorization = "Bearer sample" } },
    }, servers)
    assert.are.equal(0, #calls)

    write({ mcpServers = { bad = { command = "mcp", env = { TOKEN = "${env:API_TOKEN}" } } } })
    local invalid, err = mcp.load_servers(path)
    assert.is_nil(invalid)
    assert.matches('server "bad": env must contain literal strings', err, 1, true)
  end)

  it("only applies the reviewed snapshot and keeps configured servers and disabled entries intact", function()
    local handler = function()
      return {}
    end
    mcp.setup({
      handlers = { roots = handler },
      servers = { old = { url = "http://localhost:9999/mcp" } },
    })
    write({
      mcpServers = {
        old = { command = "replace" },
        off = { command = "off", disabled = true },
        new = { command = "mcp", args = { "--stdio" }, env = { TOKEN = "preview-secret" } },
      },
    })

    local text = preview()
    assert.matches("%[already configured; skipped%]", text)
    assert.matches('"off"  [disabled]', text, 1, true)
    assert.matches('["mcp","--stdio"]', text, 1, true)
    assert.is_nil(text:find("preview-secret", 1, true))
    press("q")
    assert.are.equal(1, #calls)

    preview()
    write({ mcpServers = { new = { command = "changed-after-review" } } })
    press("<CR>")
    assert.are.equal(2, #calls)
    assert.are.equal("mcp", calls[2].command)
    assert.are.equal("preview-secret", calls[2].env.TOKEN)
    assert.are.equal(handler, calls[2].handlers.roots)
    assert.are.equal("http://localhost:9999/mcp", config.state().servers.old.url)
    assert.is_false(config.state().servers.off.enabled)
  end)

  it("refuses a name claimed after a preview opens", function()
    mcp.setup()
    write({ mcpServers = { duplicate = { command = "mcp" }, fresh = { command = "mcp" } } })
    preview()
    mcp.setup({ servers = { duplicate = { url = "http://localhost:9999/mcp" } } })
    local message
    vim.notify = function(text)
      message = text
    end
    press("<CR>")
    assert.matches("was added while this preview was open", message, 1, true)
    assert.are.equal(1, #calls)
    assert.is_nil(config.state().servers.fresh)
  end)
end)
