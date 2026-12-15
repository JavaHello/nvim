local M = {}
local api = vim.api
local builtin_input = vim.ui.input

local function title_for(prompt)
  return " " .. vim.trim(prompt):gsub("[\r\n]+", " ") .. " "
end

local function dialog_width(title, content_width)
  local width = math.max(44, vim.fn.strdisplaywidth(title) + 2, content_width + 2)
  return math.min(width, math.max(1, vim.o.columns - 4))
end

local function input_dialog(prompt, default, callback)
  local title = title_for(prompt)
  local width = dialog_width(title, vim.fn.strdisplaywidth(default))
  local height = 1
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  api.nvim_buf_set_lines(buf, 0, -1, false, { default })
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "center",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height - 2) / 3)),
    col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
    zindex = 60,
  })
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = false

  -- 确认、失焦和外部关闭可能连续触发，只回调一次。
  local done = false
  local function finish(value)
    if done then
      return
    end
    done = true
    if api.nvim_get_current_win() == win then
      vim.cmd.stopinsert()
    end
    vim.schedule(function()
      if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
        api.nvim_win_close(win, true)
      end
      callback(value)
    end)
  end
  local function cancel()
    finish(nil)
  end
  api.nvim_create_autocmd({ "BufLeave", "WinLeave", "BufWipeout" }, {
    buffer = buf,
    callback = cancel,
  })
  local function map(key, action)
    vim.keymap.set({ "i", "n" }, key, action, { buffer = buf, silent = true, nowait = true })
  end
  map("<Esc>", cancel)
  map("<C-c>", cancel)
  map("<CR>", function()
    finish(api.nvim_get_current_line())
  end)
  vim.cmd("startinsert!")
end

function M.select(items, opts, on_choice)
  opts = opts or {}
  if #items == 0 then
    on_choice(nil, nil)
    return
  end
  local format = opts.format_item or tostring
  local entries, width = {}, 0
  for i, item in ipairs(items) do
    local text = format(item):gsub("[\r\n]+", " ")
    entries[i] = { text = text, index = i }
    width = math.max(width, vim.fn.strdisplaywidth(text))
  end
  local title = title_for(opts.prompt or "Select one of:")
  require("kide.fzy").select(entries, {
    title = title,
    entries = true,
    size = {
      width = dialog_width(title, width),
      height = math.min(#items, math.max(1, math.floor(vim.o.lines * 0.5))),
    },
    on_choice = function(entry)
      on_choice(items[entry.index], entry.index)
    end,
    on_cancel = function()
      on_choice(nil, nil)
    end,
  })
end

function M.input(opts, on_confirm)
  opts = opts or {}
  local default = opts.default or ""
  -- 保留命令行补全和自定义高亮的原生行为。
  if opts.completion or opts.highlight or default:find("\n") then
    return builtin_input(opts, on_confirm)
  end
  input_dialog(opts.prompt or "Input:", default, on_confirm)
end

function M.setup()
  vim.ui.select = M.select
  vim.ui.input = M.input
end

return M
