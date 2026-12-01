--- Live-server reachability probes for the integration specs that talk to
--- real, externally-running MCP server processes instead of in-repo test
--- doubles. These checks are opt-in: every probe reports unreachable unless
--- MCP_CLIENT_LIVE=1 is set, so the default suite never depends on local
--- server processes. When opted in, the specs still skip -- with a clear
--- reason -- rather than hard-fail if an endpoint is unreachable.
local http = require("mcp-client.transport.http")

local M = {}

--- The two live server endpoints.
M.RAVITEMER_MCP_HUB_URL = "http://localhost:40032/mcp"
M.RAVITEMER_HEALTH_URL = "http://localhost:40032/api/health"
M.SAMANHAPPY_BASE_URL = "http://localhost:3000"

local PROBE_TIMEOUT_MS = 750

--- Returns a status for any HTTP response, including 4xx and 5xx.
local function probe(request, url, opts)
  if vim.env.MCP_CLIENT_LIVE ~= "1" then
    return nil
  end
  local done, status = false, nil
  opts = opts or {}
  opts.timeout = PROBE_TIMEOUT_MS
  opts.callback = function(response)
    status = response.status
    done = true
  end
  opts.on_error = function()
    done = true
  end
  local ok, job = pcall(request, url, opts)
  if not ok then
    return nil
  end
  if not vim.wait(PROBE_TIMEOUT_MS + 250, function()
    return done
  end) then
    job:shutdown()
    return nil
  end
  if type(status) == "number" and status >= 100 then
    return status
  end
end

--- @return boolean
function M.ravitemer_reachable()
  return probe(http.get, M.RAVITEMER_HEALTH_URL) ~= nil
end

--- Probes the dashboard SPA root, not the MCP endpoint itself -- a reachable
--- samanhappy process does not guarantee a reachable MCP endpoint (see
--- samanhappy_mcp_reachable below).
--- @return boolean
function M.samanhappy_reachable()
  return probe(http.get, M.SAMANHAPPY_BASE_URL .. "/") ~= nil
end

--- samanhappy/mcphub only mounts its MCP routes (`/mcp/:group`, `/sse/:group`,
--- `/messages`) after upstream servers finish initializing; if any upstream
--- fails to init, those routes never mount and `/mcp/...` falls through to the
--- SPA catch-all (404 "Cannot POST"). A 200/400/etc from a real handler means
--- the route is mounted; a 404 means it isn't.
--- @return boolean
function M.samanhappy_mcp_reachable()
  if not M.samanhappy_reachable() then
    return false
  end
  local status = probe(http.post, M.SAMANHAPPY_BASE_URL .. "/mcp/$smart", {
    headers = { ["Content-Type"] = "application/json", ["Accept"] = "application/json, text/event-stream" },
    body = vim.json.encode({
      jsonrpc = "2.0",
      id = 1,
      method = "initialize",
      params = vim.empty_dict(),
    }),
  })
  return status ~= nil and status ~= 404
end

return M
