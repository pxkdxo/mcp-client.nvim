--- Shared helpers for transport modules.
local M = {}

M.DEFAULT_REQUEST_TIMEOUT_MS = 120000

function M.stop_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

--- HTTP field-name token characters (RFC 9110 tchar).
function M.is_header_name(name)
  return type(name) == "string" and name:match("^[%w!#$%%&'*+%-.^_`|~]+$") ~= nil
end

--- The HTTP driver returns headers as an array of raw "Key: Value" lines
--- (not a table), since curl dumps them verbatim. Find a header by name,
--- case-insensitively, returning its value with surrounding whitespace
--- trimmed, or nil if absent.
function M.find_header(headers, name)
  if not headers then
    return nil
  end
  local lowered_name = name:lower()
  for _, line in ipairs(headers) do
    local key, value = line:match("^([^:]+):%s*(.*)$")
    if key and key:lower() == lowered_name then
      return (value:gsub("%s+$", ""))
    end
  end
  return nil
end

--- Incrementally parse Server-Sent Events delivered one line at a time --
--- matching the HTTP driver's `stream` callback, which
--- already splits on "\n" and strips "\r" before invoking the callback.
--- Feed each line via :feed_line(line); it calls
--- on_event({event=..., data=...}) for each complete event as soon as its
--- terminating blank line arrives. Shared by the legacy SSE transport's
--- long-lived stream and the Streamable HTTP transport's single-shot
--- SSE-framed response bodies.
local SseParser = {}
SseParser.__index = SseParser

function SseParser.new(on_event)
  return setmetatable({ _event_name = nil, _data_lines = {}, _retry = nil, _on_event = on_event }, SseParser)
end

function SseParser:feed_line(line)
  if line == "" then
    if #self._data_lines > 0 or self._event_name or self._retry ~= nil or self._id ~= nil then
      self._on_event({
        event = self._event_name,
        data = table.concat(self._data_lines, "\n"),
        retry = self._retry,
        id = self._id,
      })
    end
    self._event_name = nil
    self._data_lines = {}
    self._retry = nil
    self._id = nil
    return
  end

  local field, value = line:match("^(%a+): ?(.*)$")
  if field == "event" then
    self._event_name = value
  elseif field == "data" then
    table.insert(self._data_lines, value)
  elseif field == "id" and not value:find("%z") then
    self._id = value
  elseif field == "retry" and value:match("^%d+$") then
    local ms = tonumber(value)
    if ms < math.huge then
      self._retry = ms
    end
  end
  -- Comments and extension fields carry no event data.
end

M.SseParser = SseParser

--- Every JSON-RPC message in a complete response body: the body itself when
--- it is a JSON object, else the data of each SSE event.
--- @param body string|nil
--- @return table[] messages
function M.decode_messages(body)
  if body == nil or body == "" then
    return {}
  end
  local ok, decoded = pcall(vim.json.decode, body)
  if ok and type(decoded) == "table" then
    return { decoded }
  end
  local messages = {}
  local parser = SseParser.new(function(event)
    local event_ok, message = pcall(vim.json.decode, event.data)
    if event_ok and type(message) == "table" then
      table.insert(messages, message)
    end
  end)
  for line in (body .. "\n\n"):gmatch("([^\n]*)\n") do
    parser:feed_line((line:gsub("\r$", "")))
  end
  return messages
end

--- The message text of a JSON-RPC error envelope, or nil.
function M.rpc_error_message(decoded)
  if type(decoded) == "table" and type(decoded.error) == "table" then
    return tostring(decoded.error.message or vim.inspect(decoded.error))
  end
  return nil
end

--- A readable error for a curl invocation that failed outright.
function M.describe_curl_error(curl_err)
  local message = type(curl_err) == "table" and (curl_err.message or vim.inspect(curl_err)) or tostring(curl_err)
  if message:find("Failed to connect", 1, true) or message:find("Connection refused", 1, true) then
    return "could not connect to server: " .. message
  end
  return "request to server failed: " .. message
end

--- Encode a value for an `Mcp-Name` / `Mcp-Param-*` header: verbatim when it
--- is plain visible ASCII without surrounding whitespace, else the
--- `=?base64?...?=` sentinel form. A plain value that itself looks like the
--- sentinel is encoded too, so the two forms can never be confused.
function M.encode_header_value(value)
  local text = tostring(value)
  local plain = text:match("^[\33-\126][\32-\126]*$") ~= nil and text:match("%s$") == nil
  local looks_encoded = text:sub(1, 9) == "=?base64?" and text:sub(-2) == "?="
  if plain and not looks_encoded then
    return text
  end
  return "=?base64?" .. vim.base64.encode(text) .. "?="
end

--- Decode a JSON-RPC message from a complete (non-streaming) SSE-framed
--- response body -- the Streamable HTTP spec's other sanctioned response
--- mode: a server may answer a POST with a direct `application/json` body
--- OR by opening a single-event `text/event-stream` response carrying the
--- JSON-RPC message in its `data:` field. Returns the decoded first event's
--- data as JSON, or nil plus an error string if the body has no complete
--- SSE event or its data isn't valid JSON.
--- @param body string
--- @return table|nil decoded
--- @return string|nil err
function M.decode_json_from_sse_body(body)
  local data
  local parser = SseParser.new(function(evt)
    data = data or evt.data
  end)
  for line in (body .. "\n"):gmatch("([^\n]*)\n") do
    parser:feed_line((line:gsub("\r$", "")))
  end
  if not data then
    return nil, "no complete SSE event found in response body"
  end
  local ok, decoded = pcall(vim.json.decode, data)
  if not ok then
    return nil, "invalid JSON in SSE event data: " .. tostring(decoded)
  end
  return decoded, nil
end

return M
