local M = {}

function M.set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

function M.open(title, lines)
  local line_count = lines and #lines
  local function geometry()
    local columns = vim.o.columns
    local rows = vim.o.lines - math.max(1, vim.o.cmdheight)
    local width = math.max(1, math.min(110, math.floor(columns * 0.86), columns - 2))
    local height = math.max(1, math.min(32, math.floor(rows * 0.76), rows - 2))
    if line_count then
      height = math.min(height, math.max(4, line_count))
    end
    return {
      relative = "editor",
      row = math.max(0, math.floor((rows - height - 2) / 2)),
      col = math.max(0, math.floor((columns - width - 2) / 2)),
      width = width,
      height = height,
    }
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  M.set_lines(buf, lines or {})
  local win = vim.api.nvim_open_win(
    buf,
    true,
    vim.tbl_extend("force", geometry(), {
      style = "minimal",
      border = "rounded",
      title = " " .. title .. " ",
      title_pos = "center",
      footer = " q / Esc close ",
      footer_pos = "right",
    })
  )
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true

  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, function()
      vim.api.nvim_win_close(0, true)
    end, { buffer = buf, nowait = true, desc = "Close MCP popup" })
  end

  local resize = vim.api.nvim_create_autocmd("VimResized", {
    callback = function()
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_set_config(win, geometry())
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      vim.api.nvim_del_autocmd(resize)
    end,
  })

  return buf, win
end

return M
