-- Run each spec in a fresh Neovim process to isolate globals and module stubs.
local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local root = vim.fn.fnamemodify(script, ":h:h")
local skip_marker = {}

local function traceback(err)
  return debug.traceback(tostring(err), 2)
end

local function run_case(case)
  local entered, failures = 0, {}
  vim.v.errmsg = ""
  local ok, err = xpcall(function()
    for i, scope in ipairs(case.scopes) do
      entered = i
      for _, hook in ipairs(scope.before) do
        hook()
      end
    end
    case.run()
  end, function(error_value)
    if type(error_value) == "table" and error_value.marker == skip_marker then
      return error_value
    end
    return debug.traceback(tostring(error_value), 2)
  end)
  local skip = not ok and type(err) == "table"
  if not ok and not skip then
    table.insert(failures, err)
  end

  for i = entered, 1, -1 do
    for _, hook in ipairs(case.scopes[i].after) do
      local clean, cleanup_error = xpcall(hook, traceback)
      if not clean then
        table.insert(failures, "after_each: " .. cleanup_error)
      end
    end
  end

  if vim.v.errmsg ~= "" then
    table.insert(failures, vim.v.errmsg)
  end
  if #failures > 0 then
    io.stdout:write("FAIL ", case.name, "\n", table.concat(failures, "\n"), "\n")
    return "failed"
  end
  if skip then
    io.stdout:write("SKIP ", case.name, " (", err.reason, ")\n")
    return "skipped"
  end
  return "passed"
end

local function run_spec(path)
  vim.opt.runtimepath:prepend(root)
  _G.assert = require("luassert")

  local cases = {}
  local scopes = { { before = {}, after = {} } }

  function _G.describe(name, define)
    table.insert(scopes, { name = name, before = {}, after = {} })
    define()
    table.remove(scopes)
  end

  function _G.before_each(fn)
    table.insert(scopes[#scopes].before, fn)
  end

  function _G.after_each(fn)
    table.insert(scopes[#scopes].after, fn)
  end

  function _G.it(name, run)
    for i = #scopes, 2, -1 do
      name = scopes[i].name .. " > " .. name
    end
    table.insert(cases, { name = name, run = run, scopes = vim.list_extend({}, scopes) })
  end

  function _G.pending(reason)
    error({ marker = skip_marker, reason = reason or "pending" }, 0)
  end

  dofile(path)
  assert(#cases > 0, "No tests in " .. path)

  local counts = { passed = 0, failed = 0, skipped = 0 }
  for _, case in ipairs(cases) do
    local outcome = run_case(case)
    counts[outcome] = counts[outcome] + 1
  end
  io.stdout:write(
    string.format("%s: %d passed, %d failed, %d skipped\n", path, counts.passed, counts.failed, counts.skipped)
  )
  if counts.failed > 0 then
    vim.cmd("cquit 1")
  end
end

if arg[1] == "--spec" then
  run_spec(arg[2])
  return
end

local specs = arg
if #specs == 0 then
  specs = vim.fn.globpath(root, "tests/**/*_spec.lua", false, true)
  specs = vim.tbl_map(function(path)
    return path:sub(#root + 2)
  end, specs)
  table.sort(specs)
end
assert(#specs > 0, "No test specs found")

local failed = 0
for _, path in ipairs(specs) do
  local command =
    { vim.v.progpath, "--headless", "--noplugin", "-u", "NONE", "-i", "NONE", "-l", script, "--spec", path }
  local result = vim.system(command, { cwd = root, text = true }):wait(50000)
  io.stdout:write(result.stdout or "")
  io.stdout:flush()
  if result.stderr and result.stderr ~= "" then
    io.stderr:write(vim.trim(result.stderr), "\n")
  end
  if result.code ~= 0 or result.signal ~= 0 then
    failed = failed + 1
    io.stderr:write(string.format("%s: exit %d, signal %d\n", path, result.code, result.signal))
  end
end

io.stdout:write(string.format("%d spec files, %d failed\n", #specs, failed))
if failed > 0 then
  vim.cmd("cquit 1")
end
