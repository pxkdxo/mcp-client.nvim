local M = {}
local logs, active = {}, {}
local changed = false

local function publish()
  if changed then
    return
  end
  changed = true
  vim.schedule(function()
    changed = false
    vim.api.nvim_exec_autocmds("User", { pattern = "MCPActivity", modeline = false })
  end)
end

local function line(text)
  return tostring(text):sub(1, 2048):gsub("%c", " ")
end

function M.log(policy, level, message)
  if not policy then
    return
  end
  logs[#logs + 1] = {
    server = policy.id,
    text = string.format("%s  [%s] %s", os.date("%H:%M:%S"), line(level), line(message)),
  }
  if #logs > 200 then
    table.remove(logs, 1)
  end
  publish()
end

function M.logs(policy)
  local lines = {}
  for _, entry in ipairs(logs) do
    if entry.server == policy.id then
      lines[#lines + 1] = entry.text
    end
  end
  return lines
end

function M.start(policy, name)
  if not policy then
    return
  end
  local entry = { server = policy.id, name = name }
  active[#active + 1] = entry
  publish()
  return entry
end

function M.update(entry, progress)
  if entry then
    entry.progress = progress
    publish()
  end
end

function M.finish(entry)
  for i, current in ipairs(active) do
    if current == entry then
      table.remove(active, i)
      publish()
      return
    end
  end
end

function M.progress_text(progress)
  if not progress then
    return "running"
  end
  local label = string.format("%g", progress.progress)
  if progress.total then
    label = label .. string.format("/%g", progress.total)
  end
  return progress.message and (label .. "  " .. line(progress.message)) or label
end

function M.running(policy)
  local lines = {}
  for _, entry in ipairs(active) do
    if entry.server == policy.id then
      lines[#lines + 1] = string.format("  %s  [%s]", line(entry.name), M.progress_text(entry.progress))
    end
  end
  return lines
end

return M
