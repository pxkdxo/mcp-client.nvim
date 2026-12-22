local uv = vim.uv
local input, output, socket = uv.new_pipe(false), uv.new_pipe(false), uv.new_pipe(false)
assert(input:open(0))
assert(output:open(1))

local exit_code
local function finish(code)
  if exit_code ~= nil then
    return
  end
  exit_code = code
  input:close()
  socket:close()
end

socket:connect(arg[1], function(err)
  if err then
    io.stderr:write("mcp-client: could not connect to the Neovim MCP bridge\n")
    return finish(1)
  end
  socket:read_start(function(read_err, chunk)
    if read_err or not chunk then
      return finish(read_err and 1 or 0)
    end
    output:write(chunk, function(write_err)
      if write_err then
        finish(1)
      end
    end)
  end)
  input:read_start(function(read_err, chunk)
    if read_err or not chunk then
      return finish(read_err and 1 or 0)
    end
    socket:write(chunk, function(write_err)
      if write_err then
        finish(1)
      end
    end)
  end)
end)

while exit_code == nil do
  vim.wait(60000, function()
    return exit_code ~= nil
  end)
end
local drained = false
output:shutdown(function()
  output:close()
  drained = true
end)
vim.wait(1000, function()
  return drained
end)
os.exit(exit_code)
