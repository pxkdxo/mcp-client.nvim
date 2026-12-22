local api = vim.api

local M = { name = "neovim", tools = {}, request_timeout = 10000 }
local methods = {
  definition = "textDocument/definition",
  document_symbols = "textDocument/documentSymbol",
  hover = "textDocument/hover",
  implementation = "textDocument/implementation",
  references = "textDocument/references",
  type_definition = "textDocument/typeDefinition",
}

local function is_editor_buffer(buf)
  return api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == ""
end

local function editor_window()
  local current = api.nvim_get_current_win()
  if is_editor_buffer(api.nvim_win_get_buf(current)) then
    return current
  end
  local previous = vim.fn.win_getid(vim.fn.winnr("#"))
  if previous ~= 0 and is_editor_buffer(api.nvim_win_get_buf(previous)) then
    return previous
  end
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    if is_editor_buffer(api.nvim_win_get_buf(win)) then
      return win
    end
  end
end

local function positive_integer(value, name)
  if type(value) ~= "number" or value < 1 or value % 1 ~= 0 or value > 2147483647 then
    error(name .. " must be a positive integer", 0)
  end
  return value
end

local function buffer(args)
  local win = editor_window()
  local buf = args.buffer and positive_integer(args.buffer, "buffer") or win and api.nvim_win_get_buf(win)
  if not buf or not is_editor_buffer(buf) then
    error("No loaded editor buffer matches the request. Use list_buffers to choose a buffer.", 0)
  end
  return buf, win
end

local function buffer_info(buf)
  return {
    buffer = buf,
    path = api.nvim_buf_get_name(buf),
    filetype = vim.bo[buf].filetype,
    modified = vim.bo[buf].modified,
    line_count = api.nvim_buf_line_count(buf),
  }
end

function M.tools.list_buffers()
  local buffers = {}
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if is_editor_buffer(buf) and vim.bo[buf].buflisted then
      buffers[#buffers + 1] = buffer_info(buf)
    end
  end
  local win = editor_window()
  local cursor = win and api.nvim_win_get_cursor(win)
  return {
    buffers = buffers,
    current = win and api.nvim_win_get_buf(win),
    cursor = cursor and { line = cursor[1], column = cursor[2] + 1 },
  }
end

function M.tools.get_buffer(args)
  local buf = buffer(args)
  local result = buffer_info(buf)
  local first = positive_integer(args.start_line or 1, "start_line")
  local last = positive_integer(args.end_line or result.line_count, "end_line")
  if last < first or first > result.line_count then
    error("Line range is outside the buffer", 0)
  end
  local lines, size = {}, 0
  local requested_end = math.min(last, result.line_count)
  for _, text in ipairs(api.nvim_buf_get_lines(buf, first - 1, math.min(requested_end, first + 499), true)) do
    if size + #text > 65536 then
      break
    end
    lines[#lines + 1] = text
    size = size + #text + 1
  end
  result.text = table.concat(lines, "\n")
  result.start_line = first
  result.end_line = first + #lines - 1
  result.truncated = result.end_line < requested_end
  return result
end

function M.tools.get_diagnostics(args)
  local buf = buffer(args)
  local diagnostics = vim.diagnostic.get(buf)
  table.sort(diagnostics, function(a, b)
    if a.lnum ~= b.lnum then
      return a.lnum < b.lnum
    end
    return a.col < b.col
  end)
  local result = { buffer = buf, total = #diagnostics, diagnostics = {} }
  for i = 1, math.min(#diagnostics, 100) do
    local item = diagnostics[i]
    result.diagnostics[i] = {
      line = item.lnum + 1,
      column = item.col + 1,
      severity = vim.diagnostic.severity[item.severity],
      message = item.message,
      source = item.source,
      code = item.code,
    }
  end
  return result
end

M.tools.lsp_query = {
  async = true,
  handler = function(args, done, ctx)
    local buf, win = buffer(args)
    local method = methods[args.query]
    if not method then
      return done("Unknown LSP query")
    end
    local clients = vim.lsp.get_clients({ bufnr = buf, method = method, name = args.client })
    table.sort(clients, function(a, b)
      return a.id < b.id
    end)
    local lsp = clients[1]
    if not lsp then
      return done("No attached language server supports " .. args.query)
    end
    local params = { textDocument = { uri = vim.uri_from_bufnr(buf) } }
    local modern = vim.fn.has("nvim-0.11") == 1
    if args.query ~= "document_symbols" then
      local cursor = win and api.nvim_win_get_buf(win) == buf and api.nvim_win_get_cursor(win)
      local row = positive_integer(args.line or cursor and cursor[1], "line")
      local column = positive_integer(args.column or cursor and (cursor[2] + 1), "column")
      local text = api.nvim_buf_get_lines(buf, row - 1, row, false)[1]
      local byte = text and text:byte(column)
      if not text or column > #text + 1 or (byte and byte >= 128 and byte < 192) then
        return done("Position is outside the buffer or splits a UTF-8 character")
      end
      local encoding = lsp.offset_encoding
      local character = column - 1
      if encoding ~= "utf-8" then
        if modern then
          character = vim.str_utfindex(text, encoding, character)
        else
          local utf32, utf16 = vim.str_utfindex(text, character)
          character = encoding == "utf-16" and utf16 or utf32
        end
      end
      params.position = { line = row - 1, character = character }
      if args.query == "references" then
        params.context = { includeDeclaration = true }
      end
    end

    local timeout
    local function on_result(err, result)
      if timeout and not timeout:is_closing() then
        timeout:stop()
        timeout:close()
      end
      if ctx.is_finished() then
        return
      end
      if err then
        return done(err.message)
      end
      if result ~= nil and #vim.json.encode(result) > 65536 then
        return done("Language server result is too large")
      end
      done(nil, { client = lsp.name, encoding = lsp.offset_encoding, result = result or vim.NIL })
    end
    local accepted, id
    if modern then
      accepted, id = lsp:request(method, params, on_result, buf)
    else
      accepted, id = lsp.request(method, params, on_result, buf)
    end
    if not accepted then
      return done("Language server stopped before accepting the request")
    end
    if id and not ctx.is_finished() then
      timeout = vim.defer_fn(function()
        done("Language server request timed out")
        if modern then
          lsp:cancel_request(id)
        else
          lsp.cancel_request(id)
        end
      end, 8000)
    end
  end,
}

local function schema(description, properties, required)
  return {
    description = description,
    inputSchema = { type = "object", properties = properties or vim.empty_dict(), required = required },
    annotations = { readOnlyHint = true, openWorldHint = false },
  }
end

local buffer_property =
  { type = "integer", minimum = 1, description = "Loaded buffer ID; defaults to the editor buffer" }
M.tool_meta = {
  list_buffers = schema("List loaded editor buffers, their modified state, and the active editor cursor"),
  get_buffer = schema("Read live buffer text including unsaved changes, up to 500 lines or 64 KiB", {
    buffer = buffer_property,
    start_line = { type = "integer", minimum = 1, default = 1 },
    end_line = { type = "integer", minimum = 1 },
  }),
  get_diagnostics = schema("Read the first 100 current diagnostics in a buffer", { buffer = buffer_property }),
  lsp_query = schema("Query an attached language server. Input lines and byte columns are one-based.", {
    query = { type = "string", enum = vim.fn.sort(vim.tbl_keys(methods)) },
    buffer = buffer_property,
    line = { type = "integer", minimum = 1, description = "Defaults to the cursor line for the active editor buffer" },
    column = { type = "integer", minimum = 1, description = "Defaults to the cursor byte column" },
    client = { type = "string", description = "Optional language server name" },
  }, { "query" }),
}

return M
