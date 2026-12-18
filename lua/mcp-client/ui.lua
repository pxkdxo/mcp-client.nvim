local client = require("mcp-client.client")
local commands = require("mcp-client.commands")
local config = require("mcp-client.config")
local policy = require("mcp-client.policy")
local rpc = require("mcp-client.rpc")
local tools = require("mcp-client.tools")
local activity = require("mcp-client.activity")

local M = {}
local buffer

local function warn(message)
  vim.notify("mcp-client: " .. message, vim.log.levels.WARN)
end

local function line(text)
  return tostring(text):gsub("%c", " ")
end

local function servers()
  local entries = {}
  for key in pairs(config.state().servers) do
    entries[#entries + 1] = {
      name = key,
      config_key = key,
      policy = config._tool_policy(key),
      client = client.get_clients({ config_key = key })[1],
    }
  end
  for _, live in ipairs(client.get_clients()) do
    if live.tool_policy and not live.config_key then
      entries[#entries + 1] = { name = live.name, policy = live.tool_policy, client = live }
    end
  end
  table.sort(entries, function(a, b)
    return a.name < b.name
  end)
  return entries
end

function M.open()
  if buffer and vim.api.nvim_buf_is_valid(buffer) then
    local win = vim.fn.bufwinid(buffer)
    if win ~= -1 then
      vim.api.nvim_set_current_win(win)
    else
      vim.cmd.sbuffer(buffer)
    end
    return
  end

  local buf = vim.api.nvim_create_buf(false, true)
  buffer = buf
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "mcp-client"
  vim.api.nvim_buf_set_name(buf, "[MCP]")
  vim.cmd.sbuffer(buf)

  local rows, current, output, log_server, log_line = {}, {}, nil, nil, nil
  local function render()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local lines = { "MCP  |  <Enter> test  t toggle  a approval  l logs  r refresh  q close", "" }
    local win = vim.fn.bufwinid(buf)
    local selected = win ~= -1 and rows[vim.api.nvim_win_get_cursor(win)[1]]
    local selected_line = 1
    rows = {}
    for _, server in ipairs(current) do
      local live = server.client
      local status = policy.enabled(server.policy) and (live and live:state() or "not connected") or "disabled"
      lines[#lines + 1] = string.format("%s  [%s%s]", line(server.name), status, live and "/" .. live.transport or "")
      rows[#lines] = { server = server }
      local keep_selection = selected and selected.server.policy.id == server.policy.id
      if keep_selection then
        selected_line = #lines
      end
      if server.list_error then
        lines[#lines + 1] = "  Could not list tools: " .. line(server.list_error)
      end
      vim.list_extend(lines, activity.running(server.policy))
      for _, tool in ipairs(server.tools or {}) do
        local visible = policy.visible(server.policy, tool.name)
        local approval = policy.saved_approval(server.policy, tool.name)
        local title = tool.title or tool.description
        lines[#lines + 1] = string.format(
          "  %s  [%s, approval: %s]%s",
          line(tool.name),
          visible and "enabled" or "filtered",
          approval,
          title and ("  " .. line(title)) or ""
        )
        rows[#lines] = { server = server, tool = tool }
        if keep_selection and selected.tool and selected.tool.name == tool.name then
          selected_line = #lines
        end
      end
    end
    if #current == 0 then
      lines[#lines + 1] = "No MCP servers configured."
    end
    if output then
      vim.list_extend(lines, { "", output.title })
      vim.list_extend(lines, vim.split(output.text, "\n", { plain = true }))
    end
    if log_server then
      local recent = activity.logs(log_server.policy)
      log_line = #lines + 2
      vim.list_extend(lines, { "", "Logs: " .. line(log_server.name) })
      vim.list_extend(lines, #recent > 0 and recent or { "No recent entries." })
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    if selected then
      vim.api.nvim_win_set_cursor(win, { selected_line, 0 })
    end
  end

  local function refresh()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local cached = {}
    for _, entry in ipairs(current) do
      if entry.client then
        cached[entry.client] = entry.tools
      end
    end
    current = servers()
    local snapshot = current
    for _, server in ipairs(snapshot) do
      local live = server.client
      if live and policy.available(live) then
        server.tools = cached[live]
        rpc.list_all(live, "tools/list", "tools", function(err, listing)
          if current ~= snapshot then
            return
          end
          server.list_error = err
          server.tools = vim.tbl_filter(function(tool)
            return type(tool) == "table" and type(tool.name) == "string"
          end, listing or {})
          table.sort(server.tools, function(a, b)
            return a.name < b.name
          end)
          render()
        end)
      end
    end
    render()
  end

  local function change(server, setting, tool, value)
    local saved, err = policy.write(server.policy, setting, tool, value)
    if saved then
      policy.changed()
    else
      warn(err)
    end
  end

  local function selection(action)
    return function()
      local row = rows[vim.api.nvim_win_get_cursor(0)[1]]
      if row then
        action(row.server, row.tool)
      end
    end
  end

  local function map(key, callback)
    vim.keymap.set("n", key, callback, { buffer = buf, nowait = true })
  end

  map("q", function()
    vim.api.nvim_buf_delete(buf, {})
  end)
  map("r", refresh)
  map("l", function()
    if log_server then
      log_server = nil
      render()
      return
    end
    local row = rows[vim.api.nvim_win_get_cursor(0)[1]]
    if row then
      log_server = row.server
      render()
      vim.api.nvim_win_set_cursor(0, { log_line, 0 })
    end
  end)
  map(
    "t",
    selection(function(server, tool)
      if tool then
        if not policy.allowed_by_filter(server.policy, tool.name) then
          return warn("tool is filtered by Lua configuration")
        end
        change(server, "filter", tool.name, policy.visible(server.policy, tool.name) and "deny" or "default")
      elseif server.config_key then
        local ok, err = commands.set_enabled(server.config_key, not policy.enabled(server.policy))
        if not ok then
          warn(err)
        end
      elseif server.policy.rules.enabled == false then
        warn("server is disabled in Lua configuration")
      else
        change(server, "server", nil, policy.enabled(server.policy) and "disabled" or "enabled")
      end
    end)
  )
  map(
    "a",
    selection(function(server, tool)
      if tool then
        vim.ui.select({ "default", "ask", "allow", "deny" }, {
          prompt = "Approval for " .. line(server.name) .. " / " .. line(tool.name),
        }, function(choice)
          if choice then
            change(server, "approval", tool.name, choice)
          end
        end)
      end
    end)
  )
  map(
    "<CR>",
    selection(function(server, tool)
      if not tool then
        return
      end
      vim.ui.input({ prompt = "Tool arguments (JSON object): ", default = "{}" }, function(input)
        if not input or not vim.api.nvim_buf_is_valid(buf) then
          return
        end
        local ok, args = pcall(vim.json.decode, input)
        if not ok or type(args) ~= "table" or vim.islist(args) then
          return warn("tool arguments must be a JSON object")
        end
        tools.call(server.client, tool.name, args, ":MCP", function(err, result)
          output = {
            title = string.format(
              "%s / %s  [%s]",
              line(server.name),
              line(tool.name),
              (err or result.is_error) and "error" or "ok"
            ),
            text = err or result.text,
          }
          render()
        end, {
          is_cancelled = function()
            return not vim.api.nvim_buf_is_valid(buf)
          end,
        })
      end)
    end)
  )

  local group = vim.api.nvim_create_augroup("MCPClientView", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "MCPActivity",
    callback = render,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = { "MCPAttach", "MCPDetach", "MCPPolicyChanged", "MCPNotify" },
    callback = function(ev)
      if ev.match ~= "MCPNotify" or (ev.data and ev.data.method == "notifications/tools/list_changed") then
        vim.schedule(refresh)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    once = true,
    callback = function()
      vim.api.nvim_del_augroup_by_id(group)
    end,
  })
  refresh()
end

return M
