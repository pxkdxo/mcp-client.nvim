--- Legacy two-endpoint HTTP+SSE MCP transport (2024-11-05 revision).
---
--- A long-lived GET request opens an SSE stream that first delivers an
--- `endpoint` event naming the URL to POST JSON-RPC messages to; further
--- JSON-RPC responses/notifications arrive asynchronously over that same
--- stream rather than in the POST's own response body. The GET stream is
--- one long-lived curl process with buffering disabled,
--- fed incrementally via the `stream` callback rather than re-invoked per
--- message.
local curl = require("mcp-client.transport.http")
local transport_util = require("mcp-client.transport.util")

local LegacySse = {}
LegacySse.__index = LegacySse

--- Incrementally parses SSE lines matching the HTTP driver's
--- `stream` contract (already split on "\n", "\r" stripped). Feed lines via
--- :feed_line(line); it invokes on_event({event=..., data=...}) once each
--- event's terminating blank line arrives. Shared with the Streamable HTTP
--- transport (transport/util.lua).
local SseParser = transport_util.SseParser

--- @param opts table
---   stream_url (string) the GET endpoint the SSE stream is opened on
---   endpoint   (string) the POST endpoint discovered via the `endpoint` event
---   job        (Job|nil) the already-running curl job serving the SSE stream
---   headers    (table|nil) extra headers merged into every POST
function LegacySse.new(opts)
  return setmetatable({
    stream_url = assert(opts.stream_url, "stream_url is required"),
    endpoint = assert(opts.endpoint, "endpoint is required"),
    headers = opts.headers or {},
    _job = opts.job,
    _pending = {},
    _jobs = {},
    request_timeout = opts.request_timeout or transport_util.DEFAULT_REQUEST_TIMEOUT_MS,
    _closed = false,
    _retry_hint = nil,
  }, LegacySse)
end

--- Handler for every server message that is not a response to one of our
--- requests: notifications and server-to-client requests.
function LegacySse:set_on_message(fn)
  self._on_message = fn
end

--- The most recent SSE `retry:` hint (ms) the server has sent on this
--- stream, or nil if none. The reconnect layer prefers this over its
--- computed backoff for the next attempt.
function LegacySse:get_retry_hint()
  return self._retry_hint
end

--- Route an incoming message: a response (no `method`) resolves the pending
--- request with its id; anything carrying a `method` -- even with an id that
--- happens to equal one of ours -- is a server notification or request.
function LegacySse:_handle_message(decoded)
  if decoded.method ~= nil then
    if self._on_message then
      self._on_message(decoded)
    end
    return
  end
  local callback = decoded.id ~= nil and self._pending[decoded.id]
  if callback then
    self._pending[decoded.id] = nil
    callback(transport_util.rpc_error_message(decoded), decoded, nil)
  end
end

function LegacySse:_on_sse_event(event)
  if event.retry ~= nil then
    self._retry_hint = event.retry
  end
  if event.event == "message" or event.event == nil then
    local ok, decoded = pcall(vim.json.decode, event.data)
    if ok and type(decoded) == "table" then
      self:_handle_message(decoded)
    end
  end
end

--- Attach this transport's stream parser to an already-open curl Job's
--- stdout, so callers that discovered the endpoint via detect.lua can
--- reuse the same long-lived process rather than opening a second one.
function LegacySse:attach_parser()
  self._parser = SseParser.new(function(event)
    self:_on_sse_event(event)
  end)
end

function LegacySse:feed_line(line)
  if self._parser and not self._closed then
    self._parser:feed_line(line)
  end
end

function LegacySse:_post(message, timeout, on_done)
  local job
  job = curl.post(self.endpoint, {
    headers = vim.tbl_extend("force", { ["Content-Type"] = "application/json" }, self.headers),
    body = vim.json.encode(message),
    timeout = timeout,
    callback = vim.schedule_wrap(function(response)
      self._jobs[job] = nil
      if response.status < 200 or response.status >= 300 then
        return on_done(string.format("server returned status %d posting to legacy endpoint", response.status), response)
      end
      on_done(nil, response)
    end),
    on_error = vim.schedule_wrap(function(err)
      self._jobs[job] = nil
      on_done(transport_util.describe_curl_error(err))
    end),
  })
  self._jobs[job] = true
  return job
end

--- The reply normally arrives on the separate SSE stream after POST acceptance.
function LegacySse:request(message, callback)
  if self._closed then
    return callback("transport is closed", nil, nil)
  end

  local timer
  local done = false
  local function finish(err, result, response)
    if done then
      return
    end
    done = true
    transport_util.stop_timer(timer)
    if message.id ~= nil and self._pending[message.id] then
      self._pending[message.id] = nil
    end
    callback(err, result, response)
  end
  if message.id ~= nil then
    self._pending[message.id] = finish
  end
  local job = self:_post(message, self.request_timeout, function(err, response)
    if err then
      return finish(err, nil, response)
    end
    if not done and response.body ~= "" then
      local ok, decoded = pcall(vim.json.decode, response.body)
      if ok and type(decoded) == "table" then
        self:_handle_message(decoded)
      end
    end
  end)
  timer = vim.defer_fn(function()
    job:shutdown()
    finish("request timed out", nil, nil)
  end, self.request_timeout)
end

--- POST a notification or a response to a server request.
function LegacySse:notify(message, on_done)
  on_done = on_done or function() end
  if self._closed then
    return on_done("transport is closed")
  end
  self:_post(message, 30000, function(err)
    on_done(err)
  end)
end

--- Answer a server-to-client request.
function LegacySse:respond(rpc_message)
  self:notify(rpc_message)
end

--- Expose the long-lived curl GET Job serving the SSE stream, so the
--- session/reconnect layer can hook its exit (to detect a dropped stream)
--- and drive the intentional-close mechanism (set
--- `job.user_data.intentional_close` before shutting down the job).
--- Returns nil if no job was handed in (e.g. a unit test constructing the
--- transport without a real stream).
function LegacySse:get_stream_job()
  return self._job
end

function LegacySse:close()
  if self._closed then
    return
  end
  self._closed = true
  if self._job then
    self._job:shutdown()
  end
  for job in pairs(self._jobs) do
    job:shutdown()
  end
  self._jobs = {}
  local pending = self._pending
  self._pending = {}
  for _, callback in pairs(pending) do
    pcall(callback, "transport is closed", nil, nil)
  end
end

LegacySse.SseParser = SseParser

return LegacySse
