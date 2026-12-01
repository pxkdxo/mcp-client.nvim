--- Fail-closed transport-security gate.
---
--- This module does not implement TLS itself; the curl
--- process performs the handshake and certificate verification. Its sole job
--- is a pre-connection policy check: before a connection to a non-localhost
--- server is opened, refuse it outright unless the URL uses https:// AND a
--- credential (bearer token) is configured. A localhost server is exempt.
---
--- The check is a pure function of the URL and a small, non-secret token-status
--- table; it never receives, echoes, or logs any token value.

local M = {}

--- The canonical loopback host identifiers exempt from the gate. Only these
--- exact forms are treated as localhost; any other 127.0.0.0/8 alias (e.g.
--- 127.0.0.2) is a real network address for policy purposes.
local LOCALHOST_HOSTS = {
  ["localhost"] = true,
  ["127.0.0.1"] = true,
  ["[::1]"] = true,
  ["0.0.0.0"] = true,
}

local DEFAULT_PORT = { http = 80, https = 443 }

--- Parse an HTTP origin and keep the request path and query as supplied.
function M.parse_url(url)
  if type(url) ~= "string" or url:find("[%s%c\\#]") then
    return nil
  end
  local scheme, authority, suffix = url:match("^(%a+)://([^/?]+)(.*)$")
  scheme = scheme and scheme:lower()
  local default_port = DEFAULT_PORT[scheme]
  if not default_port then
    return nil
  end

  local host, port
  if authority:sub(1, 1) == "[" then
    host, port = authority:match("^(%[[%x:.]+%])(.*)$")
  else
    host, port = authority:match("^([%w._%-]+)(.*)$")
  end
  if not host or (port ~= "" and not port:match("^:%d+$")) then
    return nil
  end
  port = port == "" and default_port or tonumber(port:sub(2))
  if port < 1 or port > 65535 then
    return nil
  end
  host = host:lower()
  local origin = scheme .. "://" .. host .. (port == default_port and "" or (":" .. port))
  local path, query = suffix:match("^([^?]*)(.*)$")
  return { scheme = scheme, host = host, origin = origin, path = path, query = query }
end

function M.resource_url(url)
  local parts = M.parse_url(url)
  if parts then
    return parts.origin .. (parts.path == "/" and "" or parts.path) .. parts.query
  end
end

--- Resolve the legacy SSE message endpoint within the original HTTP origin.
function M.same_origin_endpoint(stream_url, endpoint)
  local base = M.parse_url(stream_url)
  if not base or type(endpoint) ~= "string" or endpoint == "" then
    return nil
  end
  local resolved = endpoint
  if endpoint:sub(1, 2) == "//" then
    resolved = base.scheme .. ":" .. endpoint
  elseif not endpoint:match("^%a[%w+.-]*:") then
    if endpoint:sub(1, 1) == "/" then
      resolved = base.origin .. endpoint
    elseif endpoint:sub(1, 1) == "?" then
      resolved = base.origin .. base.path .. endpoint
    else
      resolved = base.origin .. (base.path:match("^(.*/)") or "/") .. endpoint
    end
  end
  local target = M.parse_url(resolved)
  return target and target.origin == base.origin and resolved or nil
end

--- Browser and back-channel OAuth endpoints require HTTPS. Explicit loopback
--- HTTP configurations can also use loopback HTTP for local providers.
function M.oauth_url_allowed(url, allow_http)
  local parts = M.parse_url(url)
  return parts ~= nil and (parts.scheme == "https" or (allow_http ~= false and LOCALHOST_HOSTS[parts.host] == true))
end

--- Is this URL's host one of the canonical loopback identifiers?
--- @param url string
--- @return boolean
function M.is_localhost(url)
  local parts = M.parse_url(url)
  return parts ~= nil and LOCALHOST_HOSTS[parts.host] == true
end

--- Decide whether a connection to `url` is allowed.
---
--- localhost: always allowed (no auth/TLS requirement).
--- non-localhost: allowed only if the scheme is https:// AND a token is present.
--- Otherwise refused (fail closed) with a clear, secret-free reason.
---
--- @param url string  the configured server URL
--- @param token_status table|nil  { has_token = boolean }, e.g. token_store:status()
---   Only the `has_token` flag is read; no token value is inspected or echoed.
--- @return boolean allowed, string|nil reason  reason is set iff not allowed
function M.check_connection_allowed(url, token_status)
  if M.is_localhost(url) then
    return true, nil
  end

  local parts = M.parse_url(url)
  local has_tls = parts ~= nil and parts.scheme == "https"
  local has_token = token_status ~= nil and token_status.has_token == true

  if has_tls and has_token then
    return true, nil
  end

  -- Build a reason that names exactly what is missing, never a token value.
  local missing = {}
  if not has_tls then
    table.insert(missing, "TLS (the server URL must use https:// for a non-localhost connection)")
  end
  if not has_token then
    table.insert(missing, "authentication (no bearer token is configured for this non-localhost server)")
  end

  return false,
    "refusing to connect (fail closed): a non-localhost server connection requires "
      .. table.concat(missing, " and ")
      .. "; refusing rather than connecting unauthenticated"
end

return M
