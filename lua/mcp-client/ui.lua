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
local servers_tab, logs_tab, results_tab = 1, 2, 3
local tabs = {
  { name = "Servers", key = "s" },
  { name = "Logs", key = "l" },
  { name = "Results", key = "o" },
}
local toolbar = {
  "  Expand (<Space>)  Test (<Enter>)  Toggle (t)",
  "  Approval (a)      Reconnect (r)   Refresh (R)",
  "  Find tool (f)     Browse (b)      Sign in (A)",
}

local function highlight_tabs()
  vim.api.nvim_set_hl(0, "MCPClientTab", { default = true, link = "CursorLine" })
  vim.api.nvim_set_hl(0, "MCPClientTabActive", { default = true, link = "Visual" })
end

local function line(text)
  return tostring(text):gsub("%c", " ")
end

local function tool_arguments(tool)
  local schema = type(tool.inputSchema) == "table" and tool.inputSchema or {}
  local properties = type(schema.properties) == "table" and schema.properties or {}
  local required = type(schema.required) == "table" and schema.required or {}
  local params, defaults = {}, vim.empty_dict()
  local names = vim.tbl_keys(properties)
  table.sort(names)
  for _, name in ipairs(names) do
    local property = properties[name]
    if type(property) == "table" then
      local kind = type(property.type) == "string" and ": " .. property.type or ""
      local marker = vim.tbl_contains(required, name) and "*" or ""
      params[#params + 1] = line(name) .. marker .. kind
      defaults[name] = property.default
    end
  end
  local prompt = "Tool arguments (JSON object): "
  if #params > 0 then
    prompt = table.concat(params, ", ") .. " (* required)\n" .. prompt
  end
  return { prompt = prompt, default = vim.json.encode(defaults) }, required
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
  vim.wo[win].breakindent = true
  vim.wo[win].cursorline = true
  vim.wo[win].scrolloff = 2
  vim.bo[buf].filetype = "mcp-client"

  local rows, current, listings = {}, {}, {}
  local expanded = {}
  local tab, rendered_tab = servers_tab, nil
  local warning, output, server_selection
  local function render_servers(selected)
    local lines = vim.list_extend({}, toolbar)
    local highlights = {}
    if warning then
      lines[#lines + 1] = "  " .. line(warning)
      highlights[#lines] = "DiagnosticWarn"
    end
    lines[#lines + 1] = ""
    local first_server = #lines + 1
    local selected_line = first_server
    rows = {}
    for _, server in ipairs(current) do
      local live = server.client
      local open = expanded[server.policy.id]
      local status = live and live:state() or "not connected"
      if not policy.enabled(server.policy) then
        status = "disabled"
      elseif server.config_key and commands.is_reconnecting(server.config_key) then
        status = "connecting"
      end
      local listing = status == "connected" and listings[live]
      local summary = ""
      if listing then
        if listing.tools then
          local count = #listing.tools
          summary = string.format("  (%d %s)", count, count == 1 and "tool" or "tools")
        end
        if not open then
          if listing.error then
            summary = summary .. "  (list failed)"
          elseif listing.pending then
            summary = summary .. "  (listing tools...)"
          end
        end
      end
      lines[#lines + 1] = string.format(
        "  %s %s  [%s%s]%s",
        open and "▾" or "▸",
        line(server.name),
        status,
        live and "/" .. live.transport or "",
        summary
      )
      highlights[#lines] = "Title"
      rows[#lines] = { server = server }
      local keep_selection = selected and selected.server.policy.id == server.policy.id
      if keep_selection then
        selected_line = #lines
      end
      if open then
        if listing and listing.error then
          lines[#lines + 1] = "    Could not list tools: " .. line(listing.error)
          highlights[#lines] = "DiagnosticWarn"
        else
          local detail
          if status ~= "connected" then
            detail = "Tools are available once the server is connected."
          elseif listing and listing.pending then
            detail = "Listing tools..."
          elseif listing and listing.tools and #listing.tools == 0 then
            detail = "No tools reported."
          end
          if detail then
            lines[#lines + 1] = "    " .. detail
            highlights[#lines] = "Comment"
          end
        end
      end
      vim.list_extend(lines, activity.running(server.policy))
      for _, tool in ipairs(open and listing and listing.tools or {}) do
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
    return lines, highlights, selected_line
  end

  local function render_logs()
    local server = server_selection and server_selection.server or current[1]
    if not server then
      return { "  No MCP servers configured." }, {}
    end
    local lines = { "  Logs: " .. line(server.name), "" }
    local recent = activity.logs(server.policy)
    vim.list_extend(lines, #recent > 0 and recent or { "  No recent entries." })
    return lines, { "Title" }
  end

  local function render_results()
    if not output then
      return { "  No result yet. Press <Enter> on a tool in Servers to test it." }, {}
    end
    local lines = { "  " .. output.title, "" }
    vim.list_extend(lines, vim.split(output.text, "\n", { plain = true }))
    return lines, { output.failed and "DiagnosticError" or "Title" }
  end

  local function render(selection)
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    local cursor = vim.api.nvim_win_get_cursor(win)
    local switching = tab ~= rendered_tab
    local lines, highlights
    if tab == servers_tab then
      local selected = selection or server_selection
      if not switching and not selection then
        selected = rows[cursor[1]]
      end
      local selected_line
      lines, highlights, selected_line = render_servers(selected)
      if selected or switching then
        cursor[1] = selected_line
      end
    elseif tab == logs_tab then
      lines, highlights = render_logs()
    else
      lines, highlights = render_results()
    end

    if switching then
      local bar = { "%#NormalFloat# " }
      for index, entry in ipairs(tabs) do
        local group = index == tab and "MCPClientTabActive" or "MCPClientTab"
        bar[#bar + 1] = string.format("%%#%s# %s (%s) %%#NormalFloat# ", group, entry.name, entry.key)
      end
      vim.wo[win].winbar = table.concat(bar)
      if tab ~= servers_tab then
        cursor = { 1, 0 }
      end
      rendered_tab = tab
    end
    float.set_lines(buf, lines)
    vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
    for row, group in pairs(highlights) do
      vim.api.nvim_buf_set_extmark(buf, namespace, row - 1, 0, { end_col = #lines[row], hl_group = group })
    end
    if tab == servers_tab then
      for row, text in ipairs(toolbar) do
        for start_col, end_col in text:gmatch("()%b()()") do
          vim.api.nvim_buf_set_extmark(buf, namespace, row - 1, start_col - 1, {
            end_col = end_col - 1,
            hl_group = "Special",
          })
        end
      end
    end

    cursor[1] = math.min(cursor[1], #lines)
    cursor[2] = math.min(cursor[2], #lines[cursor[1]])
    vim.api.nvim_win_set_cursor(win, cursor)
  end

  local function warn(message)
    warning = message
    render()
  end

  local function list_tools(live, reload_pending)
    local listing = listings[live]
    if listing and listing.pending then
      listing.reload = listing.reload or reload_pending
      return
    end
    listing = listing or {}
    listings[live] = listing
    listing.pending = true
    listing.error = nil
    rpc.list_all(live, "tools/list", "tools", function(err, tools_list)
      if listings[live] ~= listing or not vim.api.nvim_buf_is_valid(buf) then
        return
      end
      listing.pending = false
      listing.error = err
      if tools_list then
        listing.tools = vim.tbl_filter(function(tool)
          return type(tool) == "table" and type(tool.name) == "string"
        end, tools_list)
        table.sort(listing.tools, function(a, b)
          return a.name < b.name
        end)
      end
      if listing.reload and live:state() == "connected" and policy.available(live) then
        listing.reload = nil
        list_tools(live)
      end
      render()
    end)
  end

  local function refresh(target, reload_pending)
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    for live in pairs(listings) do
      if live:state() ~= "connected" or not policy.available(live) then
        listings[live] = nil
      end
    end
    current = servers()
    for _, server in ipairs(current) do
      local live = server.client
      if
        live
        and live:state() == "connected"
        and policy.available(live)
        and (not listings[live] or target == true or target == live.id)
      then
        list_tools(live, reload_pending)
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
      local row = tab == servers_tab and rows[vim.api.nvim_win_get_cursor(win)[1]]
      if row then
        action(row.server, row.tool)
      end
    end
  end

  local function map(key, callback)
    vim.keymap.set("n", key, callback, { buffer = buf, nowait = true })
  end

  local function select_tab(next_tab)
    if tab == next_tab then
      return
    end
    if tab == servers_tab then
      server_selection = nil
      for row = vim.api.nvim_win_get_cursor(win)[1], 1, -1 do
        if rows[row] then
          server_selection = rows[row]
          break
        end
      end
    end
    tab = next_tab
    render()
  end

  local function selected_row()
    if vim.api.nvim_win_is_valid(win) and tab == servers_tab then
      return rows[vim.api.nvim_win_get_cursor(win)[1]]
    end
  end

  local function show_result(server, tool, label, err, text)
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    local selected = selected_row()
    output = {
      title = string.format("Result: %s / %s  [%s]", line(server.name), line(label), err and "error" or "ok"),
      text = tostring(err or text or ""),
      failed = err ~= nil,
    }
    if
      vim.api.nvim_get_current_win() == win
      and selected
      and selected.server.policy.id == server.policy.id
      and (not tool or selected.tool and selected.tool.name == tool.name)
    then
      select_tab(results_tab)
    elseif tab == results_tab then
      render()
    end
  end

  local function toggle_tools(server)
    warning = nil
    local id = server.policy.id
    if expanded[id] then
      expanded[id] = nil
      return render()
    end
    expanded[id] = true
    local listing = listings[server.client]
    refresh(listing and listing.error and server.client.id or nil)
  end

  local function on_reconnect(name)
    return function(err)
      if err then
        warn(string.format("Could not connect %s: %s", name, err))
      end
    end
  end

  map("R", function()
    warning = nil
    refresh(true)
  end)
  for index, entry in ipairs(tabs) do
    map(entry.key, function()
      select_tab(index)
    end)
  end
  map("<Tab>", function()
    select_tab(tab % #tabs + 1)
  end)
  map("<S-Tab>", function()
    select_tab((tab - 2) % #tabs + 1)
  end)
  map("<Space>", selection(toggle_tools))
  map("f", function()
    if tab ~= servers_tab then
      return
    end
    vim.ui.input({ prompt = "Find MCP tool (name or description): " }, function(query)
      if not query or not vim.api.nvim_win_is_valid(win) or tab ~= servers_tab then
        return
      end
      query = vim.trim(query):lower()
      local choices = {}
      for _, server in ipairs(current) do
        local listing = listings[server.client]
        for _, tool in ipairs(listing and listing.tools or {}) do
          local text =
            table.concat({ server.name, tool.name, line(tool.title or ""), line(tool.description or "") }, " ")
          if text:lower():find(query, 1, true) then
            choices[#choices + 1] = { server = server, tool = tool }
          end
        end
      end
      if #choices == 0 then
        return warn("No listed tools matched the search")
      end
      vim.ui.select(choices, {
        prompt = "MCP tool",
        format_item = function(choice)
          return line(choice.server.name) .. " / " .. line(choice.tool.name)
        end,
      }, function(choice)
        if not choice or not vim.api.nvim_win_is_valid(win) or tab ~= servers_tab then
          return
        end
        expanded[choice.server.policy.id] = true
        warning = nil
        render(choice)
      end)
    end)
  end)
  map(
    "b",
    selection(function(server)
      if not server.client or server.client:state() ~= "connected" or not policy.available(server.client) then
        return warn("Resources and prompts are available once the server is connected")
      end
      require("mcp-client.ui_browse").pick(server.client, function()
        local row = selected_row()
        return row and row.server.client == server.client
      end, function(label, err, text)
        if label then
          show_result(server, nil, label, err, text)
        elseif vim.api.nvim_win_is_valid(win) then
          warn(err)
        end
      end)
    end)
  )
  map(
    "A",
    selection(function(server)
      local configured = server.config_key and config.get_hub(server.config_key)
      if not configured or not configured.token_store or not policy.enabled(server.policy) then
        return warn("Select an enabled server with OAuth configured")
      end
      commands.authenticate(server.config_key)
    end)
  )
  map(
    "t",
    selection(function(server, tool)
      if tool then
        if not policy.allowed_by_filter(server.policy, tool.name) then
          return warn("tool is filtered by Lua configuration")
        end
        change(server, "filter", tool.name, policy.visible(server.policy, tool.name) and "deny" or "default")
      elseif server.config_key then
        warning = nil
        local ok, err =
          commands.set_enabled(server.config_key, not policy.enabled(server.policy), on_reconnect(server.name))
        if not ok then
          warn(err)
        else
          refresh()
        end
      elseif server.policy.rules.enabled == false then
        warn("server is disabled in Lua configuration")
      else
        change(server, "server", nil, policy.enabled(server.policy) and "disabled" or "enabled")
      end
    end)
  )
  map(
    "r",
    selection(function(server)
      if not server.config_key then
        return warn("Native servers run in Neovim and do not reconnect")
      end
      warning = nil
      commands.reconnect_server(server.config_key, on_reconnect(server.name))
      refresh()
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
        return toggle_tools(server)
      end
      local prompt, required = tool_arguments(tool)
      vim.ui.input(prompt, function(input)
        if not input or not vim.api.nvim_buf_is_valid(buf) then
          return
        end
        local ok, args = pcall(vim.json.decode, input)
        if not ok or type(args) ~= "table" or vim.islist(args) then
          return warn("tool arguments must be a JSON object")
        end
        for _, name in ipairs(required) do
          if args[name] == nil then
            return warn("Missing required tool argument: " .. line(name))
          end
        end
        tools.call(server.client, tool.name, args, ":MCP", function(err, result)
          show_result(server, tool, tool.name, err or result.is_error and result.text or nil, result and result.text)
        end, {
          is_cancelled = function()
            return not vim.api.nvim_buf_is_valid(buf)
          end,
        })
      end)
    end)
  )

  local group = vim.api.nvim_create_augroup("MCPClientView", { clear = true })
  highlight_tabs()
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = highlight_tabs })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "MCPActivity",
    callback = function()
      render()
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = { "MCPAttach", "MCPDetach", "MCPPolicyChanged", "MCPNotify" },
    callback = function(ev)
      local list_changed = ev.match == "MCPNotify"
      if list_changed and (not ev.data or ev.data.method ~= "notifications/tools/list_changed") then
        return
      end
      local target = (list_changed or ev.match == "MCPAttach") and ev.data and ev.data.client_id
      vim.schedule(function()
        refresh(target, list_changed)
      end)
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
