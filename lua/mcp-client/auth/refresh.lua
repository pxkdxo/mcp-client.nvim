--- OAuth 2.1 refresh-token grant (RFC 6749 §6).
---
--- POSTs grant_type=refresh_token & refresh_token=<stored> & client_id &
--- resource to the token endpoint recorded on the stored token, exchanging an
--- expired access token for a fresh one without a new browser round-trip.
---
--- A revoked/invalid refresh token (or the absence of one) surfaces a
--- distinct "re-authentication required" error so the caller stops and
--- re-runs the full OAuth flow rather than retrying the refresh indefinitely.
---
--- Secrets (access token, refresh token) never appear in a log line or error
--- message; error paths report the token endpoint's OAuth error *code* only.

local curl = require("mcp-client.transport.http")
local tls = require("mcp-client.transport.tls")
local token_request = require("mcp-client.auth.token_request")

local M = {}

local REQUEST_TIMEOUT_MS = 30000

--- Exchange a stored token's refresh_token for a fresh access token.
---
--- @param token table  a stored token result with at least:
---   refresh_token  (string)  -- SECRET; the grant credential
---   token_endpoint (string)  -- where to POST the refresh grant
---   client_id      (string)  -- public client id to re-send
---   resource       (string|nil) -- RFC 8707 resource indicator to re-send
--- @param callback fun(result: table|nil, err: string|nil)
---   On success, result is a fresh typed token result (access_token,
---   refresh_token, token_type, expires_at, scope, token_endpoint, client_id,
---   resource, raw), with the refresh token rotated (or retained) and the
---   refresh metadata carried forward. On a revoked/absent refresh token,
---   result is nil and err is a "re-authentication required" message
---   (secret-free).
function M.refresh(token, callback, auth)
  assert(type(token) == "table", "refresh: token table is required")

  if type(token.refresh_token) ~= "string" or token.refresh_token == "" then
    return callback(nil, "token refresh: re-authentication required (no refresh token available)")
  end
  if type(token.token_endpoint) ~= "string" or token.token_endpoint == "" then
    return callback(nil, "token refresh: re-authentication required (no token endpoint recorded for this token)")
  end
  local server = tls.parse_url(token.server_url)
  local allow_http = not server or (server.scheme == "http" and tls.is_localhost(token.server_url))
  if not tls.oauth_url_allowed(token.token_endpoint, allow_http) then
    return callback(nil, "token refresh: re-authentication required (invalid token endpoint URL)")
  end

  auth = auth or {}
  local recorded_method = token.token_endpoint_auth_method or "none"
  local configured_client = auth.client_metadata_url or auth.client_id
  local credentials = vim.tbl_extend("force", auth, { client_id = token.client_id or "" })
  local method, auth_err = token_request.method(credentials)
  if not method then
    return callback(nil, "token refresh: re-authentication required (" .. auth_err .. ")")
  end
  if
    method ~= recorded_method
    or (configured_client and configured_client ~= token.client_id)
    or (auth.issuer and auth.issuer ~= token.issuer)
    or (method ~= "none" and (not auth.issuer or not configured_client))
  then
    return callback(nil, "token refresh: re-authentication required (OAuth client settings changed)")
  end
  if token.client_id == nil then
    credentials.client_id = nil
  end
  local headers, body = token_request.prepare({
    grant_type = "refresh_token",
    refresh_token = token.refresh_token,
    resource = token.resource,
    scope = token.scope,
  }, credentials, method)

  curl.post(token.token_endpoint, {
    headers = headers,
    body = body,
    timeout = REQUEST_TIMEOUT_MS,
    callback = vim.schedule_wrap(function(response)
      if not response then
        return callback(nil, "token refresh: no response from token endpoint")
      end

      local ok, decoded = pcall(vim.json.decode, response.body)
      if response.status < 200 or response.status >= 300 then
        local code = ok and type(decoded) == "table" and token_request.error_code(decoded.error)
        -- Any error status on the refresh grant is terminal (no retry loop);
        -- surface the OAuth error code, never the token.
        return callback(
          nil,
          string.format(
            "token refresh: re-authentication required (token endpoint returned status %d%s)",
            response.status,
            code and (" " .. code) or ""
          )
        )
      end

      if not ok or type(decoded) ~= "table" or type(decoded.access_token) ~= "string" then
        return callback(nil, "token refresh: token endpoint response missing access_token")
      end

      local expires_at
      if type(decoded.expires_in) == "number" then
        expires_at = os.time() + decoded.expires_in
      end

      return callback({
        access_token = decoded.access_token,
        -- RFC 6749 §6: the AS MAY omit a new refresh_token, in which case the
        -- previously presented one remains valid.
        refresh_token = decoded.refresh_token or token.refresh_token,
        token_type = decoded.token_type or token.token_type or "Bearer",
        expires_at = expires_at,
        scope = decoded.scope or token.scope,
        -- Carry the refresh metadata forward so the *next* refresh works.
        token_endpoint = token.token_endpoint,
        client_id = token.client_id,
        token_endpoint_auth_method = token.token_endpoint_auth_method,
        resource = token.resource,
        issuer = token.issuer,
        server_url = token.server_url,
        raw = decoded,
      }, nil)
    end),
    on_error = vim.schedule_wrap(function(err)
      -- Network failure, not a rejected grant: distinct from re-auth-required
      -- so the caller can retry rather than forcing a full re-authorization.
      callback(nil, "token refresh: request failed" .. (err.exit == 28 and " (timed out)" or ""))
    end),
  })
end

return M
