--- OAuth 2.1 metadata discovery for MCP servers.
---
--- Two RFCs, two hops:
---   1. RFC 9728 Protected Resource Metadata (PRM): a 401 from a
---      non-localhost server carries a `WWW-Authenticate: Bearer
---      resource_metadata="..."` challenge pointing at the server's PRM
---      document, which lists the `authorization_servers` that guard it.
---   2. RFC 8414 Authorization Server Metadata: for a chosen AS, its
---      `.well-known/oauth-authorization-server` document names the
---      `authorization_endpoint`, `token_endpoint`, and optionally a
---      `registration_endpoint` (RFC 7591 DCR).
---
--- Every network call here goes through the curl driver because these are
--- ordinary HTTPS requests to the server and its authorization server
--- (vim.uv has no TLS). Each failure is surfaced with a stage label
--- ("protected resource metadata", "authorization server metadata") so a
--- caller never sees a generic "auth failed".
local curl = require("mcp-client.transport.http")
local tls = require("mcp-client.transport.tls")

local M = {}

local REQUEST_TIMEOUT_MS = 30000

--- Parse a `WWW-Authenticate` header value for the RFC 9728
--- `resource_metadata` and scope from a Bearer challenge.
--- @param header string|nil
--- @return string|nil, string|nil
function M.parse_www_authenticate(header)
  if type(header) ~= "string" then
    return nil
  end
  -- resource_metadata is a quoted-string parameter of the Bearer challenge.
  local params = header:match("^[Bb][Ee][Aa][Rr][Ee][Rr]%s+(.+)$")
  if params then
    return params:match('resource_metadata%s*=%s*"([^"]+)"'), params:match('scope%s*=%s*"([^"]+)"')
  end
end

--- Derive the default RFC 9728 well-known PRM URL from a server URL, used when
--- the server omits `resource_metadata` from its challenge (or sends no
--- challenge parameters at all). The well-known path is joined to the server's
--- origin.
--- @param server_url string
--- @return string
function M.default_prm_url(server_url)
  return tls.parse_url(server_url).origin .. "/.well-known/oauth-protected-resource"
end

function M.protected_resource_urls(server_url, advertised)
  if advertised then
    return { advertised }
  end
  local base = M.default_prm_url(server_url)
  local path = tls.parse_url(server_url).path
  return (path == "" or path == "/") and { base } or { base .. path, base }
end

--- Shared GET-and-decode-JSON helper. `stage` labels errors so the caller
--- knows which discovery hop failed.
local function get_json(url, stage, callback, allow_http)
  if not tls.oauth_url_allowed(url, allow_http) then
    return callback(nil, stage .. ": expected an HTTPS URL or an allowed loopback URL")
  end
  curl.get(url, {
    headers = { ["Accept"] = "application/json" },
    timeout = REQUEST_TIMEOUT_MS,
    callback = vim.schedule_wrap(function(response)
      if not response then
        return callback(nil, string.format("%s: no response", stage))
      end
      if response.status < 200 or response.status >= 300 then
        return callback(nil, string.format("%s: fetch returned status %d", stage, response.status))
      end
      local ok, decoded = pcall(vim.json.decode, response.body)
      if not ok or type(decoded) ~= "table" then
        return callback(nil, string.format("%s: response was not valid JSON", stage))
      end
      return callback(decoded, nil)
    end),
    on_error = vim.schedule_wrap(function(err)
      callback(nil, string.format("%s: request failed: %s", stage, err.message or "unknown error"))
    end),
  })
end

local function get_metadata(urls, stage, callback, allow_http)
  local index = 0
  local function next_url(doc, err)
    index = index + 1
    if doc or not urls[index] then
      return callback(doc, err)
    end
    get_json(urls[index], stage, next_url, allow_http)
  end
  next_url()
end

--- Fetch and validate the RFC 9728 Protected Resource Metadata document.
--- @param prm_url string|string[]
--- @param callback fun(result: table|nil, err: string|nil)
---   On success, result = {
---     resource             = string|nil,   -- the protected resource identifier
---     authorization_servers = string[],    -- non-empty list of AS issuer URLs
---     raw                  = table,         -- the full decoded document
---   }
function M.fetch_protected_resource_metadata(prm_url, callback, allow_http)
  get_metadata(type(prm_url) == "string" and { prm_url } or prm_url, "protected resource metadata", function(doc, err)
    if err then
      return callback(nil, err)
    end

    local servers = doc.authorization_servers
    if type(servers) ~= "table" or #servers == 0 then
      return callback(nil, "protected resource metadata: document did not list any authorization_servers")
    end

    return callback({
      resource = doc.resource,
      authorization_servers = servers,
      raw = doc,
    }, nil)
  end, allow_http)
end

--- Fetch and validate RFC 8414 Authorization Server Metadata for an issuer.
--- @param issuer string the AS issuer URL (from PRM's authorization_servers)
--- @param callback fun(result: table|nil, err: string|nil)
---   On success, result = {
---     issuer                = string|nil,
---     authorization_endpoint = string,     -- required
---     token_endpoint         = string,     -- required
---     registration_endpoint  = string|nil, -- present iff the AS supports DCR
---     code_challenge_methods_supported = string[]|nil,
---     raw                    = table,       -- the full decoded document
---   }
function M.fetch_authorization_server_metadata(issuer, callback, allow_http)
  local parts = tls.parse_url(issuer)
  if not parts or parts.query ~= "" or not tls.oauth_url_allowed(issuer, allow_http) then
    return callback(nil, "authorization server metadata: invalid issuer URL")
  end
  local path = parts.path:gsub("/$", "")
  local oidc = "/.well-known/openid-configuration"
  local urls = {
    parts.origin .. "/.well-known/oauth-authorization-server" .. path,
    parts.origin .. oidc .. path,
  }
  if path ~= "" then
    table.insert(urls, parts.origin .. path .. oidc)
  end
  get_metadata(urls, "authorization server metadata", function(doc, err)
    if err then
      return callback(nil, err)
    end

    if doc.issuer ~= issuer then
      return callback(nil, "authorization server metadata: issuer does not match the discovered issuer")
    end
    if
      not tls.oauth_url_allowed(doc.authorization_endpoint, allow_http)
      or not tls.oauth_url_allowed(doc.token_endpoint, allow_http)
      or (doc.registration_endpoint ~= nil and not tls.oauth_url_allowed(doc.registration_endpoint, allow_http))
    then
      return callback(nil, "authorization server metadata: missing or invalid OAuth endpoint URL")
    end

    return callback({
      issuer = doc.issuer,
      authorization_endpoint = doc.authorization_endpoint,
      token_endpoint = doc.token_endpoint,
      registration_endpoint = doc.registration_endpoint,
      code_challenge_methods_supported = doc.code_challenge_methods_supported,
      authorization_response_iss_parameter_supported = doc.authorization_response_iss_parameter_supported == true,
      raw = doc,
    }, nil)
  end, allow_http)
end

return M
