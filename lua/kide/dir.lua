local M = {}
local api, uv = vim.api, vim.uv
local float, origin

local function warn(message)
  vim.notify(message, vim.log.levels.WARN, { title = "Files" })
end

local function close()
  if float and api.nvim_win_is_valid(float) then
    api.nvim_win_close(float, true)
    if api.nvim_win_is_valid(origin) then
      api.nvim_set_current_win(origin)
    end
  end
  float, origin = nil, nil
end

local function entry()
  local line = api.nvim_get_current_line()
  local name = line:gsub("/$", ""):gsub("%z", "\n")
  if name ~= "" and name ~= "." and name ~= ".." and not name:find("/") then
    return vim.fs.joinpath(api.nvim_buf_get_name(0), name), name
  end
end

local function open(cmd)
  local path = entry()
  if not path then
    return
  end
  if vim.fn.isdirectory(path) == 1 then
    return "<Plug>(nvim-dir-open)"
  end
  close()
  api.nvim_cmd({ cmd = cmd, args = { path }, magic = { file = false, bar = false } }, {})
end

local function change(action)
  local buf = api.nvim_get_current_buf()
  local dir = api.nvim_buf_get_name(buf)
  local path, name = entry()
  if action ~= "New" and not path then
    return
  end

  local function refresh(ok, err)
    if not ok then
      return warn(err)
    end
    -- Let the input/confirmation window return focus before reloading.
    vim.schedule(function()
      if api.nvim_get_current_win() == float and api.nvim_get_current_buf() == buf then
        api.nvim_feedkeys(vim.keycode("<Plug>(nvim-dir-reload)"), "m", false)
      end
    end)
  end

  if action == "Delete" then
    vim.ui.select({ "no", "yes" }, { prompt = "Delete " .. vim.fn.strtrans(name) .. "?" }, function(choice)
      if choice ~= "yes" then
        return
      end
      local stat, err = uv.fs_lstat(path)
      if not stat then
        return warn(err)
      end
      -- Never recurse or follow links to directories.
      local remove = stat.type == "directory" and uv.fs_rmdir or uv.fs_unlink
      refresh(remove(path))
    end)
    return
  end

  local rename = action == "Rename"
  vim.ui.input({ prompt = rename and "Rename: " or "New (end with / for directory): ", default = rename and name or "" }, function(input)
    if not input or input == "" or (rename and input == name) then
      return
    end
    local mkdir = not rename and input:sub(-1) == "/"
    local target = mkdir and input:sub(1, -2) or input
    if target == "" or target == "." or target == ".." or target:find("[/\n%z]") then
      return warn("Enter a single file or directory name")
    end
    local dest = vim.fs.joinpath(dir, target)
    if uv.fs_lstat(dest) then
      return warn("Already exists: " .. target)
    end
    if rename then
      local stat, err = uv.fs_lstat(path)
      if not stat then
        return warn(err)
      end
      if stat.type == "link" then
        return refresh(uv.fs_rename(path, dest))
      end
      -- Keep open file buffers in sync with the renamed path.
      local ok, message = pcall(vim.lsp.util.rename, path, dest)
      refresh(ok, message)
    elseif mkdir then
      refresh(uv.fs_mkdir(dest, 493)) -- 0755
    else
      local fd, err = uv.fs_open(dest, "wx", 420) -- 0644, exclusive
      if not fd then
        return warn(err)
      end
      refresh(uv.fs_close(fd))
    end
  end)
end

function M.icon()
  if vim.v.virtnum ~= 0 then
    return "  "
  end
  local name = vim.fn.getline(vim.v.lnum)
  if name == "" then
    return "  "
  end
  local icon, hl
  if name:sub(-1) == "/" then
    icon, hl = require("kide.icons").Folder, "Directory"
  else
    icon, hl = require("nvim-web-devicons").get_icon(name, nil, { default = true })
  end
  return ("%%#%s#%s%%* "):format(hl, icon)
end

local function setup_view(ev)
  local buf = ev.buf
  if float ~= api.nvim_get_current_win() or api.nvim_get_current_buf() ~= buf or vim.bo[buf].filetype ~= "directory" then
    return
  end
  vim.bo[buf].buflisted = false
  local path, cwd = api.nvim_buf_get_name(buf), vim.fn.getcwd()
  local title = cwd ~= "/" and vim.fs.relpath(cwd, path) and vim.fs.relpath(vim.fs.dirname(cwd), path)
    or vim.fn.fnamemodify(path, ":~")
  api.nvim_win_set_config(float, { title = " " .. title .. " " })
  local opts = vim.wo[float][0] -- :setlocal for this directory buffer only
  opts.number, opts.relativenumber, opts.signcolumn = false, false, "yes"
  opts.cursorline = true
  require("nvim-web-devicons") -- Load before statuscolumn redraw.
  opts.statuscolumn = "%{%v:lua.require'kide.dir'.icon()%}"

  -- dir installs its own <CR> after reading the listing. Only defer mappings.
  vim.schedule(function()
    if float == api.nvim_get_current_win() and api.nvim_get_current_buf() == buf then
      M.setup_maps(buf)
    end
  end)
end

function M.setup_maps(buf)
  -- Directory buffers can also be displayed in regular windows.
  local function map(key, desc, fn, fallback)
    vim.keymap.set("n", key, function()
      if float ~= api.nvim_get_current_win() then
        return fallback or key
      end
      vim.schedule(function()
        if api.nvim_get_current_buf() == buf and api.nvim_get_current_win() == float then
          local plug = fn()
          if plug then
            api.nvim_feedkeys(vim.keycode(plug), "m", false)
          end
        end
      end)
      return ""
    end, { buffer = buf, expr = true, desc = desc })
  end
  map("<CR>", "Open", function() return open("edit") end, "<Plug>(nvim-dir-open)")
  map("o", "Open", function() return open("edit") end, "<Plug>(nvim-dir-split)")
  map("a", "New file or directory", function() change("New") end, "<Plug>(nvim-dir-vsplit)")
  map("<C-v>", "Vertical split", function() return open("vsplit") end)
  map("<C-x>", "Horizontal split", function() return open("split") end)
  map("r", "Rename", function() change("Rename") end)
  map("d", "Delete", function() change("Delete") end)
  map("q", "Close", close)
  map("<Esc>", "Close", close)
end

function M.toggle()
  if float and api.nvim_win_is_valid(float) then
    return close()
  end
  origin = api.nvim_get_current_win()
  local cwd = vim.fn.getcwd()
  local path = api.nvim_buf_get_name(0)
  if vim.bo.buftype == "" and path ~= "" then
    local dir = vim.fs.dirname(path)
    if dir and vim.fn.isdirectory(dir) == 1 then
      cwd = dir
    end
  end
  local width, height = math.floor(vim.o.columns * 0.8), math.floor(vim.o.lines * 0.75)
  float = api.nvim_open_win(api.nvim_create_buf(false, true), true, {
    relative = "editor", border = "rounded", style = "minimal",
    width = width, height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2) - 1,
  })
  vim.bo.bufhidden = "wipe"
  api.nvim_cmd({ cmd = "edit", args = { cwd }, magic = { file = false, bar = false } }, {})
end

-- dir sets buflisted on every render, including refreshes without BufWinEnter.
api.nvim_create_autocmd("User", {
  pattern = "DirReadPost",
  callback = function(ev)
    if float == api.nvim_get_current_win() and ev.buf == api.nvim_get_current_buf() then
      vim.bo[ev.buf].buflisted = false
    end
  end,
})

-- New directories get their filetype after BufWinEnter; jumps reuse existing buffers.
api.nvim_create_autocmd("FileType", { pattern = "directory", callback = setup_view })
api.nvim_create_autocmd("BufWinEnter", { callback = setup_view })

return M
