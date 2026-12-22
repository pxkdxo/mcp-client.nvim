--- Client registration, token exchange, and full-flow orchestration for the
--- OAuth 2.1 Authorization Code + PKCE grant.
---
--- Also covers the token-exchange POST and the stage that stitches
--- discovery -> (DCR or configured client_id) -> PKCE -> loopback capture ->
--- token exchange into a single typed result, since both are RFC-defined
--- POSTs to the authorization server and this is the module that turns
--- discovery output into a token.
---
--- Networking: register() and exchange_code_for_token() POST to the
--- authorization server via the curl driver (never raw vim.uv -- these are
--- HTTPS calls and libuv has no TLS). Only the loopback redirect leg uses
--- vim.uv, and that lives in redirect_listener.lua.
---
--- Secrets: the code_verifier, authorization code, access token, and refresh
--- token are never interpolated into a log line or error message here. Error
--- paths report OAuth error *codes* (e.g. "invalid_grant") and endpoints,
--- never token or code values.
local curl = require("mcp-client.transport.http")

local discovery = require("mcp-client.auth.discovery")
local pkce = require("mcp-client.auth.pkce")
local RedirectListener = require("mcp-client.auth.redirect_listener")
local tls = require("mcp-client.transport.tls")
local protocol = require("mcp-client.protocol")
local rpc = require("mcp-client.rpc")
local transport_util = require("mcp-client.transport.util")
local token_request = require("mcp-client.auth.token_request")

local M = {}

local REQUEST_TIMEOUT_MS = 30000
local CLIENT_NAME = "mcp-client"

--- Perform RFC 7591 Dynamic Client Registration.
--- @param opts table
---   registration_endpoint (string, required)
---   redirect_uri          (string, required)
---   client_name           (string|nil)
--- @param callback fun(result: table|nil, err: string|nil)
---   On success, result = { client_id = string, raw = table }
function M.register(opts, callback)
  assert(opts.registration_endpoint, "registration_endpoint is required")
  assert(opts.redirect_uri, "redirect_uri is required")
  if not tls.oauth_url_allowed(opts.registration_endpoint) then
    return callback(nil, "dynamic client registration: invalid endpoint URL")
  end

  local body = vim.json.encode({
    client_name = opts.client_name or CLIENT_NAME,
    redirect_uris = { opts.redirect_uri },
    grant_types = { "authorization_code", "refresh_token" },
    response_types = { "code" },
    token_endpoint_auth_method = "none", -- public client: no secret
  })

  curl.post(opts.registration_endpoint, {
    headers = { ["Content-Type"] = "application/json", ["Accept"] = "application/json" },
    body = body,
    timeout = REQUEST_TIMEOUT_MS,
    callback = vim.schedule_wrap(function(response)
      if not response then
        return callback(nil, "dynamic client registration: no response")
      end
      local ok, decoded = pcall(vim.json.decode, response.body)
      if response.status < 200 or response.status >= 300 then
        local code = ok and type(decoded) == "table" and token_request.error_code(decoded.error)
        return callback(
          nil,
          string.format(
            "dynamic client registration: endpoint returned status %d%s",
            response.status,
            code and (" (" .. code .. ")") or ""
          )
        )
      end
      if not ok or type(decoded) ~= "table" or type(decoded.client_id) ~= "string" then
        return callback(nil, "dynamic client registration: response missing client_id")
      end
      return callback({ client_id = decoded.client_id, raw = decoded }, nil)
    end),
    on_error = vim.schedule_wrap(function(err)
      callback(nil, "dynamic client registration: request failed: " .. (err.message or "unknown error"))
    end),
  })
end

--- Build the authorization request URL (RFC 6749 §4.1.1 + PKCE + RFC 8707
--- resource). The redirect_uri and resource are percent-encoded; state and
--- code_challenge come from the pkce module.
--- @param opts table {
---   authorization_endpoint, client_id, redirect_uri, code_challenge,
---   state, resource, scope (optional)
--- }
--- @return string
function M.build_authorization_url(opts)
  local params = vim.tbl_extend("force", opts.authorization_params or {}, {
    response_type = "code",
    client_id = opts.client_id,
    redirect_uri = opts.redirect_uri,
    code_challenge = opts.code_challenge,
    code_challenge_method = "S256",
    state = opts.state,
    resource = opts.resource,
    scope = opts.scope,
  })
  local sep = opts.authorization_endpoint:find("?", 1, true) and "&" or "?"
  return opts.authorization_endpoint .. sep .. token_request.form(params)
end

--- Exchange an authorization code for tokens (RFC 6749 §4.1.3 + PKCE §4.5 +
--- RFC 8707 resource).
--- @param opts table {
---   token_endpoint, code, code_verifier, client_id, redirect_uri, resource
--- }
--- @param callback fun(result: table|nil, err: string|nil)
---   On success, result = {
---     access_token   = string,       -- SECRET
---     refresh_token  = string|nil,   -- SECRET, present iff issued
---     token_type     = string,       -- e.g. "Bearer"
---     expires_at     = number|nil,   -- absolute unix time (os.time-based)
---     scope          = string|nil,
---     -- metadata needed to refresh later, none of it secret:
---     token_endpoint = string,
---     client_id      = string,
---     resource       = string,
---     raw            = table,        -- full decoded token response
---   }
function M.exchange_code_for_token(opts, callback)
  if not tls.oauth_url_allowed(opts.token_endpoint) then
    return callback(nil, "token exchange: invalid endpoint URL")
  end
  local method, auth_err = token_request.method(opts)
  if not method then
    return callback(nil, "token exchange: " .. auth_err)
  end
  local headers, body = token_request.prepare({
    grant_type = "authorization_code",
    code = opts.code,
    redirect_uri = opts.redirect_uri,
    code_verifier = opts.code_verifier,
    resource = opts.resource,
  }, opts, method)

  curl.post(opts.token_endpoint, {
    headers = headers,
    body = body,
    timeout = REQUEST_TIMEOUT_MS,
    callback = vim.schedule_wrap(function(response)
      if not response then
        return callback(nil, "token exchange: no response from token endpoint")
      end
      local ok, decoded = pcall(vim.json.decode, response.body)
      if response.status < 200 or response.status >= 300 then
        local code = ok and type(decoded) == "table" and token_request.error_code(decoded.error)
        return callback(
          nil,
          string.format(
            "token exchange: token endpoint returned status %d%s",
            response.status,
            code and (" (" .. code .. ")") or ""
          )
        )
      end
      if not ok or type(decoded) ~= "table" or type(decoded.access_token) ~= "string" then
        return callback(nil, "token exchange: token endpoint response missing access_token")
      end

      local expires_at
      if type(decoded.expires_in) == "number" then
        expires_at = os.time() + decoded.expires_in
      end

      return callback({
        access_token = decoded.access_token,
        refresh_token = decoded.refresh_token,
        token_type = decoded.token_type or "Bearer",
        expires_at = expires_at,
        scope = decoded.scope,
        token_endpoint = opts.token_endpoint,
        client_id = opts.client_id,
        token_endpoint_auth_method = method ~= "none" and method or nil,
        resource = opts.resource,
        raw = decoded,
      }, nil)
    end),
    on_error = vim.schedule_wrap(function(err)
      callback(nil, "token exchange: request failed" .. (err.exit == 28 and " (timed out)" or ""))
    end),
  })
end

--- Default OS browser-open. Detects the platform's opener and spawns it
--- detached. Returns true if a command was launched, false if none is
--- available (e.g. headless/SSH with no GUI opener on PATH).
--- @param url string
--- @return boolean opened
local function default_open_url(url)
  local candidates
  if vim.fn.has("mac") == 1 then
    candidates = { "open" }
  elseif vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1 then
    candidates = { "start" }
  else
    candidates = { "xdg-open" }
  end

  for _, cmd in ipairs(candidates) do
    if vim.fn.executable(cmd) == 1 then
      -- jobstart detached; we do not care about its output, only that a
      -- launcher exists and was invoked with the URL.
      local ok = pcall(vim.fn.jobstart, { cmd, url }, { detach = true })
      if ok then
        return true
      end
    end
  end
  return false
end

--- Default manual-entry prompt used when no browser opens. Shows the URL and
--- blocks for the user to paste the code back. Returns the code or nil.
--- @param url string
--- @return string|nil
local function default_prompt_for_code(url)
  vim.notify(
    "mcp-client: could not open a browser automatically.\n"
      .. "Open this URL to authorize, then paste the resulting code:\n"
      .. url,
    vim.log.levels.WARN
  )
  local code = vim.fn.input("Authorization code: ")
  if code == nil or code == "" then
    return nil
  end
  return code
end

--- Run the full discovery-through-token-exchange flow and hand the typed
--- token result to `callback`. Each stage failure surfaces a specific,
--- stage-labeled error.
---
--- @param opts table
--- Accepts the server's `auth` settings plus `server_url`.
--- @param callback fun(result: table|nil, err: string|nil)
---   result is the typed token-exchange result from exchange_code_for_token.
function M.run_flow(opts, callback)
  assert(opts.server_url, "server_url is required")
  if not tls.oauth_url_allowed(opts.server_url) then
    return callback(nil, "discovery: expected an HTTPS MCP server URL or a loopback URL")
  end
  local allow_http = tls.is_localhost(opts.server_url) and tls.parse_url(opts.server_url).scheme == "http"
  if opts.client_metadata_url ~= nil then
    local metadata = tls.parse_url(opts.client_metadata_url)
    if opts.client_id or not metadata or metadata.scheme ~= "https" or metadata.path == "" or metadata.path == "/" then
      return callback(nil, "OAuth config: client_metadata_url requires an HTTPS URL with a path and no client_id")
    end
    opts = vim.tbl_extend("force", opts, { client_id = opts.client_metadata_url })
  end
  if opts.client_id ~= nil and (type(opts.client_id) ~= "string" or opts.client_id == "") then
    return callback(nil, "OAuth config: client_id must be a non-empty string")
  end
  if opts.client_name ~= nil and (type(opts.client_name) ~= "string" or opts.client_name == "") then
    return callback(nil, "OAuth config: client_name must be a non-empty string")
  end
  local method, method_err = token_request.method(opts)
  if not method then
    return callback(nil, "OAuth config: " .. method_err)
  end
  if opts.client_secret and (not opts.issuer or opts.client_metadata_url) then
    return callback(nil, "OAuth config: client_secret requires a pre-registered client_id and an explicit issuer")
  end
  if opts.issuer and not tls.oauth_url_allowed(opts.issuer, allow_http) then
    return callback(nil, "OAuth config: invalid issuer URL")
  end
  if opts.redirect_uri and not RedirectListener.parse_uri(opts.redirect_uri) then
    return callback(nil, "OAuth config: redirect_uri must be an HTTP loopback literal with an explicit port and path")
  end
  if
    opts.redirect_timeout_ms ~= nil
    and (
      type(opts.redirect_timeout_ms) ~= "number"
      or opts.redirect_timeout_ms < 1
      or opts.redirect_timeout_ms > 2147483647
      or opts.redirect_timeout_ms % 1 ~= 0
    )
  then
    return callback(nil, "OAuth config: redirect_timeout_ms must be a positive integer")
  end
  local configured_scope = opts.scope
  if type(configured_scope) == "table" and vim.islist(configured_scope) then
    for _, value in ipairs(configured_scope) do
      if type(value) ~= "string" or value == "" or value:find("[%s%c]") then
        return callback(nil, "OAuth config: each scope must be a non-empty string without whitespace")
      end
    end
    configured_scope = table.concat(configured_scope, " ")
  end
  if configured_scope ~= nil and (type(configured_scope) ~= "string" or configured_scope:find("%c")) then
    return callback(nil, "OAuth config: scope must be a string or a list of scope strings")
  end
  local extras = opts.authorization_params or {}
  if type(extras) ~= "table" then
    return callback(nil, "OAuth config: authorization_params must be a table")
  end
  local reserved = {
    response_type = true,
    client_id = true,
    client_secret = true,
    redirect_uri = true,
    code_challenge = true,
    code_challenge_method = true,
    state = true,
    resource = true,
    scope = true,
  }
  for key, value in pairs(extras) do
    if type(key) ~= "string" or not key:match("^[%w_.%-]+$") or reserved[key] or type(value) ~= "string" then
      return callback(nil, "OAuth config: invalid or reserved authorization parameter")
    end
  end
  local open_url = opts.open_url or default_open_url
  local prompt_for_code = opts.prompt_for_code or default_prompt_for_code

  local done = false
  local function finish(result, err)
    if done then
      return
    end
    done = true
    callback(result, err)
  end

  local function discover(response)
    local challenge = transport_util.find_header(response.headers, "WWW-Authenticate")
    local advertised, scope = discovery.parse_www_authenticate(challenge)
    discovery.fetch_protected_resource_metadata(
      discovery.protected_resource_urls(opts.server_url, advertised),
      function(prm, prm_err)
        if prm_err then
          return finish(nil, prm_err)
        end
        local issuer = opts.issuer or prm.authorization_servers[1]
        if not vim.tbl_contains(prm.authorization_servers, issuer) then
          return finish(nil, "authorization server metadata: configured issuer was not advertised by the resource")
        end
        discovery.fetch_authorization_server_metadata(issuer, function(as_meta, as_err)
          if as_err then
            return finish(nil, as_err)
          end
          local function authorized(token, auth_err)
            if token then
              token.issuer = issuer
              token.server_url = opts.server_url
            end
            finish(token, auth_err)
          end
          local args = vim.tbl_extend("force", opts, {
            as_meta = as_meta,
            resource = prm.resource or opts.server_url,
            scope = configured_scope or scope,
            open_url = open_url,
            prompt_for_code = prompt_for_code,
          })
          if opts.client_id then
            return M._authorize_and_exchange(args, authorized)
          end
          if as_meta.registration_endpoint then
            return M._register_then_authorize(args, authorized)
          end
          finish(
            nil,
            "client registration: authorization server has no registration_endpoint and no client_id was configured"
          )
        end, allow_http)
      end,
      allow_http
    )
  end

  local function network_error(err)
    finish(nil, "discovery: request to server failed: " .. (err.message or "unknown error"))
  end

  local request = protocol.discover_request({}, rpc.next_id())
  curl.post(opts.server_url, {
    headers = {
      ["Content-Type"] = "application/json",
      ["Accept"] = "application/json, text/event-stream",
      ["Mcp-Method"] = request.method,
      ["MCP-Protocol-Version"] = protocol.MODERN_VERSIONS[1],
    },
    body = vim.json.encode(request),
    timeout = REQUEST_TIMEOUT_MS,
    callback = vim.schedule_wrap(function(response)
      local challenge = transport_util.find_header(response.headers, "WWW-Authenticate")
      if challenge or (response.status ~= 404 and response.status ~= 405) then
        return discover(response)
      end
      -- Older HTTP+SSE endpoints may only surface the challenge on GET.
      curl.get(opts.server_url, {
        timeout = REQUEST_TIMEOUT_MS,
        callback = vim.schedule_wrap(discover),
        on_error = vim.schedule_wrap(network_error),
      })
    end),
    on_error = vim.schedule_wrap(network_error),
  })
end

--- DCR path: stand up the listener (so we know the redirect_uri), register
--- against it, then run the authorization + exchange.
function M._register_then_authorize(args, finish)
  local pkce_pair = pkce.generate()
  local expired = false
  local listener = RedirectListener.new({
    expected_state = pkce_pair.state,
    expected_issuer = args.as_meta.issuer,
    require_issuer = args.as_meta.authorization_response_iss_parameter_supported,
    timeout_ms = args.redirect_timeout_ms,
    redirect_uri = args.redirect_uri,
    on_result = function(result)
      expired = true
      finish(nil, result.err or "authorization redirect arrived before client registration")
    end,
  })

  local started, start_err = listener:start()
  if not started then
    return finish(nil, "redirect listener: " .. tostring(start_err))
  end
  local redirect_uri = listener.redirect_uri

  M.register({
    registration_endpoint = args.as_meta.registration_endpoint,
    redirect_uri = redirect_uri,
    client_name = args.client_name,
  }, function(reg, reg_err)
    if expired then
      return
    end
    if reg_err then
      listener:close()
      return finish(nil, reg_err)
    end
    M._authorize_and_exchange(
      vim.tbl_extend("force", args, {
        client_id = reg.client_id,
        listener = listener,
        pkce_pair = pkce_pair,
      }),
      finish
    )
  end)
end

--- Shared authorization-request + redirect-capture + token-exchange stage.
--- Accepts an already-started listener (DCR path) or stands one up itself
--- (fallback-client_id path).
function M._authorize_and_exchange(args, finish)
  local pkce_pair = args.pkce_pair or pkce.generate()
  local listener = args.listener

  local function proceed(redirect_uri)
    local auth_url = M.build_authorization_url({
      authorization_endpoint = args.as_meta.authorization_endpoint,
      client_id = args.client_id,
      redirect_uri = redirect_uri,
      code_challenge = pkce_pair.code_challenge,
      state = pkce_pair.state,
      resource = args.resource,
      scope = args.scope,
      authorization_params = args.authorization_params,
    })

    local function exchange(code)
      M.exchange_code_for_token({
        token_endpoint = args.as_meta.token_endpoint,
        code = code,
        code_verifier = pkce_pair.code_verifier,
        client_id = args.client_id,
        client_secret = args.client_secret,
        token_endpoint_auth_method = args.token_endpoint_auth_method,
        redirect_uri = redirect_uri,
        resource = args.resource,
      }, finish)
    end

    -- Wire up the loopback-callback handler BEFORE opening the browser, so a
    -- fast (or, in tests, synchronous) redirect cannot arrive before we are
    -- ready to consume it. The listener validates state and gates the code.
    local waiting = listener:set_on_result(function(res)
      if res.err then
        return finish(nil, res.err)
      end
      return exchange(res.code)
    end)
    if not waiting then
      return
    end

    local opened = args.open_url(auth_url)
    if opened then
      -- The callback (or timeout) will drive the rest of the flow.
      return
    end

    -- No browser opened: close the listener and fall back to manual entry.
    listener:close()
    if args.as_meta.authorization_response_iss_parameter_supported then
      return finish(nil, "authorization: this provider requires an issuer-validated browser redirect")
    end
    local code = args.prompt_for_code(auth_url)
    if not code then
      return finish(nil, "authorization: no browser opened and no code was entered manually")
    end
    return exchange(code)
  end

  if listener then
    -- DCR path handed us a started listener; its redirect_uri is known.
    return proceed(listener.redirect_uri)
  end

  -- Fallback path: create and start our own listener now.
  listener = RedirectListener.new({
    expected_state = pkce_pair.state,
    expected_issuer = args.as_meta.issuer,
    require_issuer = args.as_meta.authorization_response_iss_parameter_supported,
    timeout_ms = args.redirect_timeout_ms,
    redirect_uri = args.redirect_uri,
    on_result = function() end,
  })
  local started, start_err = listener:start()
  if not started then
    return finish(nil, "redirect listener: " .. tostring(start_err))
  end
  return proceed(listener.redirect_uri)
end

return M
