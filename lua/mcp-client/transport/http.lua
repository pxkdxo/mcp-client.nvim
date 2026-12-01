--- Shared asynchronous curl driver for MCP and OAuth.
local util = require("mcp-client.transport.util")

local M = {}
local active_jobs = {}

function M.executable()
  return vim.g.mcp_client_curl_bin_path or "curl"
end

local Job = {}
Job.__index = Job

function Job:shutdown()
  if not self.done and self.process then
    self.cancelled = true
    pcall(self.process.kill, self.process, "sigterm")
  end
end

function Job:add_on_exit_callback(callback)
  if self.done then
    vim.schedule(function()
      callback(self)
    end)
  else
    table.insert(self.exit_callbacks, callback)
  end
end

vim.api.nvim_create_autocmd("VimLeavePre", {
  callback = function()
    for job in pairs(active_jobs) do
      job:shutdown()
    end
  end,
})

local function temporary_file(body)
  local path = vim.fn.tempname()
  local fd = vim.uv.fs_open(path, "wx", 384)
  if not fd then
    return nil
  end
  local written = body and vim.uv.fs_write(fd, body)
  vim.uv.fs_close(fd)
  if body and written ~= #body then
    vim.uv.fs_unlink(path)
    return nil
  end
  return path
end

local function prepare_headers(headers)
  local lines = {}
  for name, value in pairs(headers or {}) do
    value = tostring(value)
    if not util.is_header_name(name) or value:find("[\r\n%z]") then
      return nil
    end
    table.insert(lines, value == "" and (name .. ";") or (name .. ": " .. value))
  end
  return temporary_file(table.concat(lines, "\n"))
end

local function response_metadata(path)
  local status, headers = 0, {}
  local ok, lines = pcall(vim.fn.readfile, path)
  if ok then
    for _, line in ipairs(lines) do
      local code = line:match("^HTTP/%S+%s+(%d%d%d)")
      if code then
        status, headers = tonumber(code), {}
      elseif line ~= "" then
        table.insert(headers, line)
      end
    end
  end
  return status, headers
end

local function request(method, url, opts)
  local job = setmetatable({ exit_callbacks = {} }, Job)
  local header_file, response_file
  local function finish(err, response)
    job.done = true
    active_jobs[job] = nil
    if header_file then
      vim.uv.fs_unlink(header_file)
    end
    if response_file then
      vim.uv.fs_unlink(response_file)
    end
    if err and opts.on_error then
      opts.on_error(err)
    elseif not err and opts.callback then
      opts.callback(response)
    end
    for _, callback in ipairs(job.exit_callbacks) do
      callback(job)
    end
    job.exit_callbacks = {}
  end

  header_file = prepare_headers(opts.headers)
  response_file = header_file and temporary_file()
  if not response_file then
    vim.schedule(function()
      finish({ message = "could not prepare HTTP headers" })
    end)
    return job
  end
  local argv = {
    M.executable(),
    "--disable",
    "--silent",
    "--show-error",
    "--no-buffer",
    "--globoff",
    "--connect-timeout",
    "10",
    "--proto",
    "=http,https",
    "--request",
    method,
    "--header",
    "@" .. header_file,
    "--dump-header",
    response_file,
    "--url",
    url,
  }
  if opts.timeout then
    vim.list_extend(argv, { "--max-time", string.format("%.3f", opts.timeout / 1000) })
  end
  if opts.body ~= nil then
    vim.list_extend(argv, { "--data-binary", "@-" })
  end

  local system_opts = { stdin = opts.body }
  local chunks, partial = {}, ""
  if opts.stream then
    system_opts.stdout = function(_, chunk)
      if not chunk then
        if partial ~= "" then
          opts.stream(nil, partial:gsub("\r$", ""))
        end
        return
      end
      if opts.capture_body ~= false then
        table.insert(chunks, chunk)
      end
      local data, start = partial .. chunk, 1
      while true do
        local newline = data:find("\n", start, true)
        if not newline then
          partial = data:sub(start)
          break
        end
        opts.stream(nil, (data:sub(start, newline - 1):gsub("\r$", "")))
        start = newline + 1
      end
    end
  end

  local ok, process = pcall(
    vim.system,
    argv,
    system_opts,
    vim.schedule_wrap(function(result)
      if job.cancelled or result.code ~= 0 or (result.signal and result.signal ~= 0) then
        local message = job.cancelled and "request cancelled"
          or (result.code == 28 and "request timed out")
          or (result.stderr and vim.trim(result.stderr) ~= "" and vim.trim(result.stderr))
          or "curl exited with code " .. result.code
        return finish({ message = message, exit = result.code })
      end
      local status, headers = response_metadata(response_file)
      local body = opts.stream and table.concat(chunks) or result.stdout
      finish(nil, { status = status, headers = headers, body = body or "" })
    end)
  )
  if ok then
    job.process = process
    active_jobs[job] = true
  else
    vim.schedule(function()
      finish({ message = tostring(process) })
    end)
  end
  return job
end

function M.get(url, opts)
  return request("GET", url, opts)
end

function M.post(url, opts)
  return request("POST", url, opts)
end

function M.delete(url, opts)
  return request("DELETE", url, opts)
end

return M
