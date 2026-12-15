local M = {}
local uv = vim.uv or vim.loop
local match_ns = vim.api.nvim_create_namespace("builtin_fuzzy_select_matches")
local count_ns = vim.api.nvim_create_namespace("builtin_fuzzy_select_count")

local function stopinsert()
  if vim.api.nvim_get_mode().mode == "i" then
    vim.cmd("stopinsert")
  end
end

local function select_opts(title, size)
  local columns = vim.o.columns
  local lines = vim.o.lines
  local width = size and size.width or math.floor(columns * 0.9)
  local height = size and size.height + 2 or math.floor(lines * 0.8)
  local row = math.floor((lines - height) * 0.5)
  local col = math.floor((columns - width) * 0.5)
  local result_height = math.max(1, height - 2)

  return {
    input = {
      relative = "editor",
      style = "minimal",
      row = row,
      col = col,
      width = width,
      height = 1,
      focusable = true,
      border = { "╭", "─", "╮", "│", "┤", "─", "├", "│" },
      title = title,
      title_pos = "center",
    },
    result = {
      relative = "editor",
      style = "minimal",
      row = row + 2,
      col = col,
      width = width,
      height = result_height,
      focusable = true,
      border = { "├", "─", "┤", "│", "╯", "─", "╰", "│" },
    },
  }
end

local function set_scratch_options(buf)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].buflisted = false
  vim.bo[buf].swapfile = false
end

local function set_lines(buf, lines)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

local function set_range_highlight(buf, ns, hl_group, row, start_col, end_col)
  if end_col <= start_col then
    return
  end
  vim.api.nvim_buf_set_extmark(buf, ns, row, start_col, {
    end_col = end_col,
    hl_group = hl_group,
    priority = 100,
  })
end

local function close_window(state, choice)
  if state.closed then
    return
  end
  stopinsert()
  state.closed = true
  if choice == nil and state.on_cancel then
    vim.schedule(state.on_cancel)
  end
  local on_close = state.on_close
  state.on_close = nil
  if on_close then
    pcall(on_close)
  end
  if state.group then
    pcall(vim.api.nvim_del_augroup_by_id, state.group)
  end
  if state.input_win and vim.api.nvim_win_is_valid(state.input_win) then
    pcall(vim.api.nvim_win_close, state.input_win, true)
  end
  if state.result_win and vim.api.nvim_win_is_valid(state.result_win) then
    pcall(vim.api.nvim_win_close, state.result_win, true)
  end
  if state.input_buf and vim.api.nvim_buf_is_valid(state.input_buf) then
    pcall(vim.api.nvim_buf_delete, state.input_buf, { force = true })
  end
  if state.result_buf and vim.api.nvim_buf_is_valid(state.result_buf) then
    pcall(vim.api.nvim_buf_delete, state.result_buf, { force = true })
  end
end

local function state_has_window(state, win)
  return (state.input_win and vim.api.nvim_win_is_valid(state.input_win) and win == state.input_win)
    or (
      state.result_win
      and vim.api.nvim_win_is_valid(state.result_win)
      and win == state.result_win
    )
end

local function close_on_focus_lost(state)
  vim.schedule(function()
    if state.closed then
      return
    end
    if not state_has_window(state, vim.api.nvim_get_current_win()) then
      close_window(state)
    end
  end)
end

local function open_file(filename, open)
  if not filename or filename == "" then
    return
  end
  vim.cmd((open or "edit") .. " " .. vim.fn.fnameescape(filename))
end

---廉价预筛: 按序子序列、全大小写不敏感, 是 matchfuzzy 匹配集的超集,
---只用于把流式新到条目并入候选池, 精确过滤仍由 matchfuzzy 完成
local function fuzzy_superset(item, query_lower)
  local idx = 1
  local item_len = #item
  for i = 1, #query_lower do
    local c = query_lower:byte(i)
    local found = false
    for j = idx, item_len do
      local b = item:byte(j)
      if b == c or (b >= 65 and b <= 90 and b + 32 == c) then
        idx = j + 1
        found = true
        break
      end
    end
    if not found then
      return false
    end
  end
  return true
end

---只过滤(不重绘): 计算 state.matches/state.positions
---查询变长时只在上一次匹配集里收窄(模糊匹配单调: 新查询匹配 ⊆ 旧查询匹配), 避免全量重扫
local function refilter(state)
  state.dirty = false
  local query = state.query or ""
  state.applied_query = query
  local n_items = #state.items

  -- UI 选项可能同名，按记录匹配以保留原始索引，不截断可滚动列表。
  if state.entries then
    local entries, positions = state.items, {}
    if query ~= "" then
      local result = vim.fn.matchfuzzypos(entries, query, { key = "text" })
      entries, positions = result[1], result[2]
    end
    state.filtered = entries
    state.matches = {}
    for i, entry in ipairs(entries) do
      state.matches[i] = entry.text
    end
    state.positions = positions
    state.total_matches = #entries
    return
  end

  if query == "" then
    state.match_pool = nil
    state.pool_query = nil
    state.pool_items_n = 0
    state.total_matches = n_items
    state.matches = vim.list_slice(state.items, 1, state.max_results)
    state.positions = {}
    return
  end

  local pool
  if
    state.match_pool
    and state.pool_query
    and state.pool_query ~= ""
    and query:sub(1, #state.pool_query) == state.pool_query
  then
    -- 查询是旧查询的前缀扩展: 只在旧匹配集里继续过滤
    pool = state.match_pool
    -- 流式新到条目: 预筛后并入候选池
    local pool_n = state.pool_items_n or 0
    local query_lower = query:lower()
    for i = pool_n + 1, n_items do
      local item = state.items[i]
      if fuzzy_superset(item, query_lower) then
        pool[#pool + 1] = item
      end
    end
  else
    -- 查询改写/回退: 全量重扫
    pool = state.items
  end

  -- matchfuzzy 只打分排序、不算高亮位置, 比 matchfuzzypos 少建 80 万个位置表
  local all = vim.fn.matchfuzzy(pool, query)
  state.match_pool = all
  state.pool_query = query
  state.pool_items_n = n_items
  state.total_matches = #all

  local top = vim.list_slice(all, 1, state.max_results)
  if #top > 0 then
    -- 只对展示行算高亮位置
    local pos = vim.fn.matchfuzzypos(top, query)
    state.matches = pos[1]
    state.positions = pos[2]
  else
    state.matches = {}
    state.positions = {}
  end
end

---只重绘(不过滤): 按当前 state.matches 画列表、高亮、计数、光标
local function paint(state)
  if state.closed then
    return
  end
  if not state.input_buf or not vim.api.nvim_buf_is_valid(state.input_buf) then
    return
  end
  local matches = state.matches or {}

  vim.api.nvim_buf_clear_namespace(state.input_buf, count_ns, 0, -1)
  vim.api.nvim_buf_set_extmark(state.input_buf, count_ns, 0, 0, {
    virt_text = { { ("  %d/%d"):format(state.total_matches or #matches, #state.items), "Comment" } },
    virt_text_pos = "eol",
    hl_mode = "combine",
    priority = 100,
  })

  if not state.result_buf or not vim.api.nvim_buf_is_valid(state.result_buf) then
    return
  end

  set_lines(state.result_buf, matches)
  vim.api.nvim_buf_clear_namespace(state.result_buf, match_ns, 0, -1)

  for i, pos_list in ipairs(state.positions or {}) do
    for _, pos in ipairs(pos_list or {}) do
      local start = vim.fn.byteidxcomp(matches[i], pos)
      local finish = vim.fn.byteidxcomp(matches[i], pos + 1)
      set_range_highlight(state.result_buf, match_ns, "Search", i - 1, start, finish)
    end
  end

  if state.result_win and vim.api.nvim_win_is_valid(state.result_win) and #matches > 0 then
    pcall(vim.api.nvim_win_set_cursor, state.result_win, { math.min(state.index, #matches), 0 })
  end
end

local function render(state)
  if state.closed then
    return
  end
  state.last_render_at = uv.hrtime() / 1e6
  refilter(state)
  if #state.matches > 0 then
    state.index = math.max(1, math.min(state.index, #state.matches))
  else
    state.index = 1
  end
  paint(state)
end

---统一渲染调度: 查询输入走尾随防抖(40ms), 流式持续到达时最多 200ms 强制渲染一次,
---同一批事件合并为一次渲染(render_gen 让旧定时器失效)
local RENDER_DEBOUNCE_MS = 40
local RENDER_MAX_WAIT_MS = 200

local function request_render(state)
  if state.closed then
    return
  end
  state.dirty = true
  local wait = RENDER_DEBOUNCE_MS
  if uv.hrtime() / 1e6 - (state.last_render_at or 0) >= RENDER_MAX_WAIT_MS then
    wait = 0
  end
  state.render_gen = (state.render_gen or 0) + 1
  local gen = state.render_gen
  vim.defer_fn(function()
    vim.schedule(function()
      if state.closed or gen ~= state.render_gen or not state.dirty then
        return
      end
      render(state)
    end)
  end, wait)
end

local function current_query(state)
  if not state.input_buf or not vim.api.nvim_buf_is_valid(state.input_buf) then
    return ""
  end
  return vim.api.nvim_buf_get_lines(state.input_buf, 0, 1, false)[1] or ""
end

local function refresh_query(state)
  local query = current_query(state)
  if query == state.query then
    return
  end
  state.query = query
  state.index = 1
  request_render(state)
end

local function accept(state)
  -- 输入后立即回车时 TextChangedI 可能尚未刷新查询, 这里兜底避免选到陈旧匹配
  refresh_query(state)
  if state.dirty or state.query ~= state.applied_query then
    render(state)
  end
  local choice = state.matches and state.matches[state.index]
  if state.filtered then
    choice = state.filtered[state.index]
  end
  stopinsert()
  close_window(state, choice)

  if choice and choice ~= "" and state.on_choice then
    vim.schedule(function()
      state.on_choice(choice)
    end)
  end
end

local function move(state, delta)
  refresh_query(state)
  if state.dirty or state.query ~= state.applied_query then
    render(state)
  end
  local count = #(state.matches or {})
  if count == 0 then
    return
  end

  state.index = state.index + delta

  if state.index < 1 then
    state.index = count
  elseif state.index > count then
    state.index = 1
  end

  paint(state)
end

local function run_lines(lines, opts)
  opts = opts or {}
  lines = lines or {}

  stopinsert()

  local title = opts.title or "Select"
  local win_opts = select_opts(title, opts.size)

  local state = {
    items = lines,
    entries = opts.entries,
    on_cancel = opts.on_cancel,
    matches = {},
    query = opts.query or "",
    index = 1,
    max_results = math.max(1, win_opts.result.height),
    on_choice = opts.on_choice,
    closed = false,
    dirty = false,
    applied_query = nil,
    match_pool = nil,
    pool_query = nil,
    pool_items_n = 0,
    total_matches = 0,
    render_gen = 0,
    last_render_at = 0,
  }

  state.input_buf = vim.api.nvim_create_buf(false, true)
  state.result_buf = vim.api.nvim_create_buf(false, true)
  set_scratch_options(state.input_buf)
  set_scratch_options(state.result_buf)
  vim.bo[state.result_buf].modifiable = false

  state.input_win = vim.api.nvim_open_win(state.input_buf, true, win_opts.input)
  state.result_win = vim.api.nvim_open_win(state.result_buf, false, win_opts.result)
  vim.wo[state.input_win].number = false
  vim.wo[state.input_win].relativenumber = false
  vim.wo[state.result_win].number = false
  vim.wo[state.result_win].relativenumber = false
  vim.wo[state.result_win].wrap = false
  vim.wo[state.result_win].cursorline = true

  vim.api.nvim_buf_set_lines(state.input_buf, 0, -1, false, { state.query })
  vim.api.nvim_win_set_cursor(state.input_win, { 1, #state.query })

  local function focus_input(insert)
    if state.input_win and vim.api.nvim_win_is_valid(state.input_win) then
      vim.api.nvim_set_current_win(state.input_win)
      if insert then
        vim.cmd("startinsert!")
      end
    end
  end

  local function map(buf, mode, lhs, rhs)
    vim.keymap.set(mode, lhs, rhs, {
      buffer = buf,
      nowait = true,
      silent = true,
    })
  end

  local function map_result(lhs, rhs)
    map(state.result_buf, "n", lhs, rhs)
  end

  local function map_both(mode, lhs, rhs)
    vim.keymap.set(mode, lhs, rhs, {
      buffer = state.input_buf,
      nowait = true,
      silent = true,
    })
    vim.keymap.set("n", lhs, rhs, {
      buffer = state.result_buf,
      nowait = true,
      silent = true,
    })
  end

  map_both({ "i", "n" }, "<CR>", function()
    accept(state)
  end)

  map_both({ "i", "n" }, "<Esc>", function()
    close_window(state)
  end)

  map_both("n", "q", function()
    close_window(state)
  end)

  map_both({ "i", "n" }, "<C-c>", function()
    close_window(state)
  end)

  map_both("n", "j", function()
    move(state, 1)
  end)

  map_both("n", "k", function()
    move(state, -1)
  end)

  map_both({ "i", "n" }, "<Down>", function()
    move(state, 1)
  end)

  map_both({ "i", "n" }, "<Up>", function()
    move(state, -1)
  end)

  map_both({ "i", "n" }, "<C-n>", function()
    move(state, 1)
  end)

  map_both({ "i", "n" }, "<C-p>", function()
    move(state, -1)
  end)

  map_result("i", function()
    focus_input(true)
  end)

  map_result("/", function()
    focus_input(true)
  end)

  state.group = vim.api.nvim_create_augroup("kide-fzy-" .. state.input_buf, { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = state.group,
    buf = state.input_buf,
    callback = function()
      refresh_query(state)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = state.group,
    buf = state.input_buf,
    callback = function()
      close_window(state)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = state.group,
    buf = state.result_buf,
    callback = function()
      close_window(state)
    end,
  })
  vim.api.nvim_create_autocmd("WinLeave", {
    group = state.group,
    callback = function()
      close_on_focus_lost(state)
    end,
  })

  render(state)
  focus_input(true)
  return state
end

function M.select(lines, opts)
  run_lines(lines, opts or {})
end

---查找文件(默认流式): fd 边扫描边输出, 候选边到达边过滤, 无需等列表收集完成
---@param opts? { query?: string, open?: string, source?: string|string[], title?: string }
function M.files(opts)
  return M.stream_files(opts)
end

local function buffer_lines()
  local lines = {}

  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[bufnr].buflisted then
      local name = vim.api.nvim_buf_get_name(bufnr)

      if name == "" then
        name = "[No Name]"
      else
        name = vim.fn.fnamemodify(name, ":~:.")
      end

      local modified = vim.bo[bufnr].modified and "+" or " "
      table.insert(lines, ("%d\t%s\t%s"):format(bufnr, modified, name))
    end
  end

  return lines
end

function M.buffers(opts)
  opts = opts or {}

  run_lines(buffer_lines(), {
    title = "Buffers",
    query = opts.query,
    on_choice = function(choice)
      local bufnr = tonumber(choice:match("^(%d+)\t"))

      if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
        vim.api.nvim_set_current_buf(bufnr)
      end
    end,
  })
end

local function oldfile_lines()
  local lines = {}
  local seen = {}

  for _, filename in ipairs(vim.v.oldfiles) do
    if not seen[filename] and vim.fn.filereadable(filename) == 1 then
      seen[filename] = true
      table.insert(lines, vim.fn.fnamemodify(filename, ":~:."))
    end
  end

  return lines
end

function M.oldfiles(opts)
  opts = opts or {}

  run_lines(oldfile_lines(), {
    title = "Oldfiles",
    query = opts.query,
    on_choice = function(choice)
      open_file(choice, opts.open)
    end,
  })
end

local function qflist_lines()
  local lines = {}
  local path = require("kide.path")

  for idx, item in ipairs(vim.fn.getqflist()) do
    if item.valid == 1 then
      local filename = item.filename

      if (not filename or filename == "") and item.bufnr and item.bufnr > 0 then
        filename = vim.api.nvim_buf_get_name(item.bufnr)
      end

      if filename and filename ~= "" then
        local text = item.text or ""
        text = text:gsub("%s+", " ")

        table.insert(
          lines,
          ("%d\t%s:%d:%d\t%s"):format(
            idx,
            path.shorten(vim.fn.fnamemodify(filename, ":~:."), 40),
            item.lnum or 1,
            item.col or 1,
            text
          )
        )
      end
    end
  end

  return lines
end

function M.quickfix(opts)
  opts = opts or {}

  run_lines(qflist_lines(), {
    title = "Quickfix",
    query = opts.query,
    on_choice = function(choice)
      local idx = tonumber(choice:match("^(%d+)\t"))

      if idx then
        vim.cmd("cc " .. idx)
      end
    end,
  })
end

local function stream_argv(source)
  if source ~= nil then
    if type(source) == "table" then
      return source
    end
    return { "sh", "-c", source }
  end
  if vim.fn.executable("fd") == 1 then
    return { "fd", "--max-buffer-time", "0", "-t", "f", "-0", "." }
  end
  return { "find", ".", "-type", "f", "-not", "-path", "*/.git/*", "-print0" }
end

---按 NL 切分已到达的文本, 直接追加进 state.items, 返回末尾不完整的片段给下一批。
---jobstart 只按原始 NL 切分 data, NUL 转出的 NL 仍留在元素内部(翻译后与原始 NL 无法区分),
---所以要先拼回文本再统一切分; 有追加才交给 request_render 合并调度
---@param state table
---@param text string
---@return string carry
local function feed_paths(state, text)
  local items = state.items
  local base = #items
  local n = base
  local start = 1
  while true do
    local nl = text:find("\n", start, true)
    if not nl then
      break
    end
    if nl > start then
      n = n + 1
      items[n] = text:sub(start, nl - 1)
    end
    start = nl + 1
  end
  if n > base then
    request_render(state)
  end
  return text:sub(start)
end

---内置流式: fd 边扫描边输出(NUL 分隔), 候选边到达边进入内置浮窗选择器过滤,
---无需等候选列表收集完成, 不依赖外部模糊选择器。
---@param opts table
local function stream_files_native(opts)
  local state = run_lines({}, {
    title = opts.title or "Files",
    query = opts.query,
    on_choice = function(choice)
      open_file(choice, opts.open)
    end,
  })

  local carry = ""
  -- 命令不存在时 jobstart 直接抛 E475, 所以要 pcall 兜住而不是只看返回值
  local ok, job = pcall(vim.fn.jobstart, stream_argv(opts.source), {
    on_stdout = function(_, data, _)
      if state.closed then
        return
      end
      carry = feed_paths(state, carry .. table.concat(data, "\n"))
    end,
    on_exit = function()
      if state.closed or carry == "" then
        return
      end
      -- 退出时补齐末尾没有分隔符的那一项
      carry = feed_paths(state, carry .. "\n")
    end,
  })
  if not ok or job <= 0 then
    close_window(state)
    vim.notify(
      "启动流式文件扫描失败" .. (ok and "" or (": " .. tostring(job))),
      vim.log.levels.ERROR
    )
    return state
  end
  state.on_close = function()
    pcall(vim.fn.jobstop, job)
  end
  return state
end

local function stream_win_opts(title)
  local columns = vim.o.columns
  local lines = vim.o.lines
  local width = math.floor(columns * 0.9)
  local height = math.floor(lines * 0.8)

  return {
    relative = "editor",
    style = "minimal",
    row = math.floor((lines - height) * 0.5),
    col = math.floor((columns - width) * 0.5),
    width = width,
    height = height,
    focusable = true,
    border = { "╭", "─", "╮", "│", "╯", "─", "╰", "│" },
    title = title,
    title_pos = "center",
  }
end

---fd|fzy 终端方案: `fd --max-buffer-time 0 -t f -0 . | fzy -0`
---fd 无缓冲边扫描边输出, fzy 在终端浮窗里边接收边过滤(更快);
---确认选项写入临时文件, 退出后打开文件, Esc/C-c/C-d 取消。
---@param opts table
local function stream_files_fzy(opts)
  local source = opts.source
  if type(source) == "table" then
    source = table.concat(vim.tbl_map(vim.fn.shellescape, source), " ")
  end
  source = source or "fd --max-buffer-time 0 -t f -0 ."
  local query = opts.query or ""
  local sel_file = vim.fn.tempname()
  local win_opts = stream_win_opts(opts.title or "Files")
  -- fzy 默认只画 10 行, 按浮窗高度指定行数铺满窗口(提示行+信息行占 2 行);
  -- -i 在提示行与列表之间加一行 [已筛/总数] 信息行作为间隔
  local fzy_cmd = ("fzy -0 -i -p %s -l %d"):format(
    vim.fn.shellescape("❯ "),
    math.max(1, win_opts.height - 2)
  )
  if query ~= "" then
    fzy_cmd = fzy_cmd .. " -q " .. vim.fn.shellescape(query)
  end
  local pipeline = source .. " | " .. fzy_cmd .. " > " .. vim.fn.shellescape(sel_file)

  local buf = vim.api.nvim_create_buf(false, true)
  set_scratch_options(buf)
  local win = vim.api.nvim_open_win(buf, true, win_opts)
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].wrap = false

  local closed = false
  local function finish(choice)
    if closed then
      return
    end
    closed = true
    pcall(vim.cmd, "stopinsert")
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    pcall(vim.fn.delete, sel_file)
    if choice and choice ~= "" then
      vim.schedule(function()
        open_file(choice, opts.open)
      end)
    end
  end

  local function read_choice()
    local f = io.open(sel_file, "rb")
    if not f then
      return ""
    end
    local data = f:read("*a") or ""
    f:close()
    return (data:gsub("[\r\n]+$", ""))
  end

  local job = vim.fn.jobstart({ "sh", "-c", pipeline }, {
    term = true,
    on_exit = vim.schedule_wrap(function()
      finish(read_choice())
    end),
  })
  if job <= 0 then
    finish("")
    vim.notify("启动 fd | fzy 失败: " .. pipeline, vim.log.levels.ERROR)
    return
  end
  vim.cmd("startinsert!")
end

---流式查找文件: fzy 可用时优先用 fd|fzy 终端方案(fzy 过滤更快), 否则退回内置选择器。
---@param opts? { query?: string, open?: string, source?: string|string[], title?: string, engine?: "fzy"|"native" }
function M.stream_files(opts)
  opts = opts or {}
  local use_fzy = opts.engine == "fzy"
    or (opts.engine ~= "native" and vim.fn.executable("fzy") == 1)
  if use_fzy then
    return stream_files_fzy(opts)
  end
  return stream_files_native(opts)
end

return M
