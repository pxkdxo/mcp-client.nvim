local client = require("mcp-client.client")
local commands = require("mcp-client.commands")
local config = require("mcp-client.config")
local float = require("mcp-client.float")
local policy = require("mcp-client.policy")
local rpc = require("mcp-client.rpc")
local tools = require("mcp-client.tools")
local activity = require("mcp-client.activity")

local M = {}
local dashboard
local namespace = vim.api.nvim_create_namespace("mcp-client.dashboard")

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
  if dashboard and vim.api.nvim_win_is_valid(dashboard) then
    vim.api.nvim_set_current_win(dashboard)
    return
  end

  local buf, win = float.open("MCP")
  dashboard = win
  vim.wo[win].cursorline = true
  vim.bo[buf].filetype = "mcp-client"

  local rows, current = {}, {}
  local warning, output, log_server, log_line, output_line
  local function render()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local lines = { "  <Enter> Test    t Toggle    a Approval    l Logs    r Refresh", "" }
    local highlights = { "Comment" }
    local cursor = vim.api.nvim_win_get_cursor(win)
    local selected = rows[cursor[1]]
    local first_render = vim.api.nvim_buf_line_count(buf) == 1
    if warning then
      lines[2] = "  " .. line(warning)
      highlights[2] = "DiagnosticWarn"
      lines[3] = ""
    end
    local first_server = #lines + 1
    local selected_line = first_server
    rows = {}
    for _, server in ipairs(current) do
      local live = server.client
      local status = policy.enabled(server.policy) and (live and live:state() or "not connected") or "disabled"
      lines[#lines + 1] = string.format("  %s  [%s%s]", line(server.name), status, live and "/" .. live.transport or "")
      highlights[#lines] = "Title"
      rows[#lines] = { server = server }
      local keep_selection = selected and selected.server.policy.id == server.policy.id
      if keep_selection then
        selected_line = #lines
      end
      if server.list_error then
        lines[#lines + 1] = "    Could not list tools: " .. line(server.list_error)
        highlights[#lines] = "DiagnosticWarn"
      end
      vim.list_extend(lines, activity.running(server.policy))
      for _, tool in ipairs(server.tools or {}) do
        local visible = policy.visible(server.policy, tool.name)
        local approval = policy.saved_approval(server.policy, tool.name)
        local title = tool.title or tool.description
        lines[#lines + 1] = string.format(
          "    %s  [%s, approval: %s]%s",
          line(tool.name),
          visible and "enabled" or "filtered",
          approval,
          title and ("  " .. line(title)) or ""
        )
        if not visible then
          highlights[#lines] = "Comment"
        end
        rows[#lines] = { server = server, tool = tool }
        if keep_selection and selected.tool and selected.tool.name == tool.name then
          selected_line = #lines
        end
      end
    end
    if #current == 0 then
      lines[#lines + 1] = "  No MCP servers configured."
    end
    local old_output_line, old_log_line = output_line, log_line
    if output then
      output_line = #lines + 2
      vim.list_extend(lines, { "", output.title })
      highlights[output_line] = output.failed and "DiagnosticError" or "Title"
      vim.list_extend(lines, vim.split(output.text, "\n", { plain = true }))
    end
    if log_server then
      local recent = activity.logs(log_server.policy)
      log_line = #lines + 2
      vim.list_extend(lines, { "", "Logs: " .. line(log_server.name) })
      highlights[log_line] = "Title"
      vim.list_extend(lines, #recent > 0 and recent or { "No recent entries." })
    end
    float.set_lines(buf, lines)
    vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
    for row, group in pairs(highlights) do
      vim.api.nvim_buf_set_extmark(buf, namespace, row - 1, 0, { end_col = #lines[row], hl_group = group })
    end

    if selected or first_render then
      cursor[1] = selected_line
    elseif log_server and old_log_line and cursor[1] >= old_log_line then
      cursor[1] = log_line + cursor[1] - old_log_line
    elseif output and old_output_line and cursor[1] >= old_output_line then
      cursor[1] = output_line + cursor[1] - old_output_line
    end
    cursor[1] = math.min(cursor[1], #lines)
    cursor[2] = math.min(cursor[2], #lines[cursor[1]])
    vim.api.nvim_win_set_cursor(win, cursor)
  end

  local function warn(message)
    warning = message
    render()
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

  local function reveal(row)
    vim.api.nvim_win_set_cursor(win, { row, 0 })
    vim.cmd.normal({ "zt", bang = true })
  end

  map("r", function()
    warning = nil
    refresh()
  end)
  map("l", function()
    if log_server then
      local previous = log_server
      log_server = nil
      log_line = nil
      render()
      for row, entry in pairs(rows) do
        if not entry.tool and entry.server.policy.id == previous.policy.id then
          vim.api.nvim_win_set_cursor(win, { row, 0 })
          break
        end
      end
      return
    end
    local row = rows[vim.api.nvim_win_get_cursor(0)[1]]
    if row then
      log_server = row.server
      render()
      reveal(log_line)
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
        local ok, err = commands.set_enabled(server.config_key, not policy.enabled(server.policy), function(connect_err)
          if connect_err then
            warn(string.format("Could not connect %s: %s", server.name, connect_err))
          end
        end)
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
          if not vim.api.nvim_buf_is_valid(buf) then
            return
          end
          local selected = rows[vim.api.nvim_win_get_cursor(win)[1]]
          local failed = err ~= nil or result.is_error
          output = {
            title = string.format(
              "Result: %s / %s  [%s]",
              line(server.name),
              line(tool.name),
              failed and "error" or "ok"
            ),
            text = err or result.text,
            failed = failed,
          }
          render()
          if
            vim.api.nvim_get_current_win() == win
            and selected
            and selected.server.policy.id == server.policy.id
            and selected.tool
            and selected.tool.name == tool.name
          then
            reveal(output_line)
          end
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
      dashboard = nil
      vim.api.nvim_del_augroup_by_id(group)
    end,
  })
  refresh()
end

return M
