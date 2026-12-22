local M = {}

function M.encode(value)
  return (value:gsub("[^%w%-._~]", function(char)
    return string.format("%%%02X", string.byte(char))
  end))
end

function M.form(params)
  local parts = {}
  for key, value in pairs(params) do
    parts[#parts + 1] = M.encode(key) .. "=" .. M.encode(tostring(value))
  end
  return table.concat(parts, "&")
end

function M.method(opts)
  local method = opts.token_endpoint_auth_method or (opts.client_secret and "client_secret_basic" or "none")
  if method ~= "none" and method ~= "client_secret_basic" and method ~= "client_secret_post" then
    return nil, "unsupported token_endpoint_auth_method"
  end
  if method == "none" then
    if opts.client_secret ~= nil then
      return nil, "client_secret requires a client secret authentication method"
    end
  elseif type(opts.client_secret) ~= "string" or opts.client_secret == "" then
    return nil, "client secret authentication requires client_secret"
  elseif type(opts.client_id) ~= "string" or opts.client_id == "" then
    return nil, "client secret authentication requires a pre-registered client_id"
  end
  return method
end

function M.prepare(params, opts, method)
  local headers = { ["Content-Type"] = "application/x-www-form-urlencoded", ["Accept"] = "application/json" }
  if method == "client_secret_basic" then
    local credentials = M.encode(opts.client_id) .. ":" .. M.encode(opts.client_secret)
    headers.Authorization = "Basic " .. vim.base64.encode(credentials)
  else
    params.client_id = opts.client_id
    if method == "client_secret_post" then
      params.client_secret = opts.client_secret
    end
  end
  return headers, M.form(params)
end

local error_codes = {
  access_denied = true,
  invalid_client = true,
  invalid_client_metadata = true,
  invalid_grant = true,
  invalid_redirect_uri = true,
  invalid_request = true,
  invalid_scope = true,
  invalid_target = true,
  server_error = true,
  temporarily_unavailable = true,
  unauthorized_client = true,
  unsupported_grant_type = true,
  unsupported_response_type = true,
}

function M.error_code(code)
  return type(code) == "string" and error_codes[code] and code or nil
end

return M
