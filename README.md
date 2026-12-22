# mcp-client.nvim

[![Tests](https://github.com/pxkdxo/mcp-client.nvim/actions/workflows/test.yml/badge.svg)](https://github.com/pxkdxo/mcp-client.nvim/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A [Model Context Protocol (MCP)][mcp] client for Neovim. Manage MCP servers
with `:MCP` and use their tools, resources, and prompts in [Avante][avante] or
[CodeCompanion][codecompanion].

[Installation](#installation) · [Usage](#usage) · [Configuration](#configuration) ·
[Integrations](#integrations) · [Help](doc/mcp-client.txt)

## Features

- Floating dashboard for server status, tool approvals, test calls, and logs.
- Stdio, Streamable HTTP, and legacy HTTP+SSE transports, plus in-process Lua servers.
- MCP 2026-07-28 with fallback to handshake-based revisions through 2024-11-05.
- OAuth sign-in and token refresh for remote servers, with per-tool approval rules.
- JSON config import from `mcpServers` or VS Code `servers` files.

## Requirements

- Neovim 0.10 or newer.
- [curl][curl] 7.55 or newer for HTTP servers and OAuth. To use a custom binary,
  set `vim.g.mcp_client_curl_bin_path` before setup.

## Installation

### [lazy.nvim][lazy]

```lua
{
  "pxkdxo/mcp-client.nvim",
  opts = {
    servers = {
      local_mcp = { url = "http://localhost:3000/mcp" },
    },
  },
}
```

Replace the example URL with your server's endpoint. For another plugin
manager, install the plugin and pass the same `opts` table to
`require("mcp-client").setup(opts)`.

## Usage

Run `:MCP` to open the dashboard. Navigate with `j` and `k`; press `q` or
`Esc` to return to the editor. Use `Tab` and `Shift-Tab` to cycle between
Servers, Logs, and Results. The server list starts collapsed and loads tools
as you expand each server.

| Key | Action |
| --- | --- |
| `t` | Toggle the server or tool under the cursor. |
| `a` | Set a tool's approval rule. |
| `<Enter>` | Expand or collapse a server, or test a tool with JSON arguments. |
| `<Space>` | Expand or collapse the selected server, including from one of its tool rows. |
| `s` | Return to the server and tool list. |
| `l` | Open Logs for the selected server or tool's server. |
| `o` | Open Results for the most recent test call. |
| `r` | Refresh all tool lists. |
| `R` | Reconnect the selected configured server. |

### Commands

| Command | Action |
| --- | --- |
| `:MCP` | Open the server and tool dashboard. |
| `:MCPStatus` | Show connection, protocol, process, and auth details in a popup. |
| `:MCPImport <file>` | Preview a JSON file in a popup. Press `<Enter>` to import for this session. |
| `:MCPReconnect [server]` | Reconnect the named server, or all configured servers. |
| `:MCPAuth [server]` | Sign in with OAuth. The name may be omitted when exactly one server needs sign-in. |
| `:MCPLogout <server>` | Delete the server's stored token and disconnect it. |

## Configuration

Use `servers` for a map of named servers or `server` for one server named
`default`. Each entry takes either a `url` for HTTP or a `command` with optional
`args`, `env`, and `cwd` for stdio. For example:

```lua
require("mcp-client").setup({
  servers = {
    local_mcp = { url = "http://localhost:3000/mcp" },
    remote_mcp = { url = "https://your-server.example.com/mcp" },
    stdio_mcp = { command = "your-mcp-server", args = { "--stdio" } },
  },
})
```

For remote HTTP servers, use HTTPS and either run `:MCPAuth <server>` or
provide a bearer token through `headers.Authorization`. OAuth tokens are kept
in the macOS keychain when available, or in a private file.

To load a trusted JSON file on every startup:

```lua
local mcp = require("mcp-client")
mcp.setup({ servers = assert(mcp.load_servers("~/.config/mcp/servers.json")) })
```

Tool calls from `:MCP` and the chat adapters ask for approval by default. Set
`tool_policy` to customize filters and approvals. Only register
`native_servers` whose Lua code you trust; they run inside Neovim with full
privileges.

See `:help mcp-client-config` for server options, `:help mcp-client-import` for
JSON import, and `:help mcp-client-tool-access` for policy examples.

## Integrations

Configure the MCP client first, then add the adapter to your chat plugin's setup.

### [Avante][avante]

```lua
local adapter = require("mcp-client.adapters.avante")
require("avante").setup({ custom_tools = adapter.custom_tools })
adapter.refresh()
```

Use `/mcp:resources` to attach MCP resources.

### [CodeCompanion][codecompanion]

```lua
require("codecompanion").setup({
  extensions = {
    ["mcp-client"] = {
      callback = require("mcp-client.adapters.codecompanion"),
    },
  },
})
```

Use `/mcp_resources` to attach MCP resources. For adapter refresh on connection
or list changes, see `:help mcp-client-events`.

## Troubleshooting

- `:checkhealth mcp-client` checks dependencies, connections, and auth.
- `:MCPStatus` shows the negotiated protocol and the last stderr line from stdio.
- Press `l` over a server in `:MCP` to open its Logs tab.

See `:help mcp-client.txt` for the full [help reference](doc/mcp-client.txt).

## Development

- `make test` runs the headless Neovim suite.
- `make test SPEC=tests/protocol_spec.lua` runs a single spec.
- `MCP_CLIENT_LIVE=1 make test` enables checks against locally running hubs.
- `make lint` checks formatting with StyLua.
- `make conformance` runs the selected MCP conformance scenarios with Node.js and npm.

## License

[MIT](LICENSE)

[mcp]: https://modelcontextprotocol.io/
[avante]: https://github.com/yetone/avante.nvim
[codecompanion]: https://github.com/olimorris/codecompanion.nvim
[curl]: https://curl.se/
[lazy]: https://github.com/folke/lazy.nvim
