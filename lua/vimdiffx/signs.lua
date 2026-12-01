-- Gutter signs for the changes of normal file buffers against the index, and hunk keys in those buffers.
local buffers = require('vimdiffx.buffers')
local config = require('vimdiffx.config')
local hunks = require('vimdiffx.hunks')
local util = require('vimdiffx.util')

local M = {}

M.ns = vim.api.nvim_create_namespace('vimdiffx.signs')

local preview_ns = vim.api.nvim_create_namespace('vimdiffx.signs.preview')

M.defaults = {
  max_lines = 50000,
  max_bytes = 2 * 1024 * 1024,
  debounce = 100,
  priority = 6,
}

M.default_keymaps = {
  next_hunk = ']h',
  prev_hunk = '[h',
  stage_hunk = '<leader>hs',
  reset_hunk = '<leader>hr',
  undo_stage = '<leader>hu',
  stage_file = '<leader>hS',
  reset_file = '<leader>hR',
  preview_hunk = '<leader>hp',
  blame_line = '<leader>hb',
  blame_panel = '<leader>hB',
  status = '<leader>hd',
  history = '<leader>hh',
  select_hunk = 'ih',
}

local sign_hl = {
  add = 'VimdiffxSignAdd',
  change = 'VimdiffxSignChange',
  changedelete = 'VimdiffxSignChange',
  delete = 'VimdiffxSignDelete',
  topdelete = 'VimdiffxSignDelete',
  untracked = 'VimdiffxSignUntracked',
}

---@class vimdiffx.SignState
---@field buf integer
---@field repo vimdiffx.Repo
---@field path string repo-relative
---@field mode 'tracked'|'untracked'|'off'|nil nil until the index text is in; off: ignored, conflicted or binary
---@field index string[] index lines (empty for untracked files)
---@field hunks vimdiffx.Hunk[]
---@field gen integer fetch generation: late answers of older fetches are dropped
---@field timer uv.uv_timer_t
---@field undo vimdiffx.Content[] index contents before each stage made from this buffer
---@field maps {mode: string, lhs: string}[]
---@field preview integer? preview float window

---@type table<integer, vimdiffx.SignState>
local attached = {}

---@type table<string, {unsubscribe: fun(), count: integer}>
local subscriptions = {}

---@param st vimdiffx.SignState
local function place(st)
  local buf = st.buf
  vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)

  if st.mode ~= 'tracked' and st.mode ~= 'untracked' then
    return
  end

  local text = config.options.signs.text
  local priority = config.get('signs', M.defaults).priority
  local count = vim.api.nvim_buf_line_count(buf)

  local function put(lnum, kind)
    local sign = text[kind]

    if lnum >= 1 and lnum <= count and sign and sign ~= '' then
      vim.api.nvim_buf_set_extmark(buf, M.ns, lnum - 1, 0, {
        sign_text = sign,
        sign_hl_group = sign_hl[kind],
        priority = priority,
      })
    end
  end

  for _, h in ipairs(st.hunks) do
    if st.mode == 'untracked' then
      for l = h.new_start, h.new_start + h.new_count - 1 do
        put(l, 'untracked')
      end
    elseif h.kind == 'add' then
      for l = h.new_start, h.new_start + h.new_count - 1 do
        put(l, 'add')
      end
    elseif h.kind == 'delete' then
      if h.new_start == 0 then
        put(1, 'topdelete')
      else
        put(h.new_start, 'delete')
      end
    else
      for i = 0, h.new_count - 1 do
        local kind = i < h.old_count and 'change' or 'add'

        -- More lines went than came: the last changed line also marks the deletion
        if i == h.new_count - 1 and h.old_count > h.new_count then
          kind = 'changedelete'
        end

        put(h.new_start + i, kind)
      end
    end
  end
end

--- Diff the buffer text against the cached index text and redraw the signs
---@param st vimdiffx.SignState
local function update(st)
  st.timer:stop()

  if not vim.api.nvim_buf_is_loaded(st.buf) then
    return
  end

  if st.mode == 'tracked' or st.mode == 'untracked' then
    st.hunks = hunks.diff(st.index, vim.api.nvim_buf_get_lines(st.buf, 0, -1, false))
  else
    st.hunks = {}
  end

  place(st)
end

---@param st vimdiffx.SignState
---@param gen integer
---@return boolean
local function current(st, gen)
  return attached[st.buf] == st and st.gen == gen
end

--- Fetch the index text of the buffer's file in the background, then update the signs
---@param st vimdiffx.SignState
local function fetch(st)
  st.gen = st.gen + 1
  local gen = st.gen

  local function done(mode, lines)
    st.mode = mode
    st.index = lines or {}
    update(st)
  end

  st.repo:git_async({ 'cat-file', 'blob', ':0:' .. st.path }, { raw = true }, function(res)
    if not current(st, gen) then
      return
    end

    if res.ok then
      local content = buffers.parse(res.stdout)
      done(content.binary and 'off' or 'tracked', content.lines)
      return
    end

    -- Not at stage 0: conflicted (stages 1-3), untracked or ignored
    st.repo:git_async({ 'ls-files', '--stage', '--', ':(literal)' .. st.path }, nil, function(ls)
      if not current(st, gen) then
        return
      end

      if ls.ok and vim.trim(ls.stdout) ~= '' then
        done('off')
        return
      end

      st.repo:git_async({ 'check-ignore', '-q', '--', st.path }, nil, function(ci)
        if current(st, gen) then
          done(ci.code == 1 and 'untracked' or 'off')
        end
      end)
    end)
  end)
end

---@param buf integer?
---@return vimdiffx.SignState?
local function state(buf)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end

  local st = attached[buf]

  if st then
    update(st)
  end

  return st
end

---@param repo vimdiffx.Repo
local function subscribe(repo)
  local sub = subscriptions[repo.root]

  if sub then
    sub.count = sub.count + 1
    return
  end

  subscriptions[repo.root] = {
    count = 1,
    unsubscribe = repo:subscribe(function(r)
      for _, st in pairs(attached) do
        if st.repo == r then
          fetch(st)
        end
      end
    end),
  }
end

---@param repo vimdiffx.Repo
local function unsubscribe(repo)
  local sub = subscriptions[repo.root]

  if not sub then
    return
  end

  sub.count = sub.count - 1

  if sub.count <= 0 then
    sub.unsubscribe()
    subscriptions[repo.root] = nil
  end
end

---@param buf integer
local function detach(buf)
  local st = attached[buf]

  if not st then
    return
  end

  attached[buf] = nil
  st.timer:stop()
  st.timer:close()

  if st.preview and vim.api.nvim_win_is_valid(st.preview) then
    pcall(vim.api.nvim_win_close, st.preview, true)
  end

  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)

    for _, m in ipairs(st.maps) do
      pcall(vim.keymap.del, m.mode, m.lhs, { buffer = buf })
    end
  end

  unsubscribe(st.repo)
end

-- Key actions ------------------------------------------------------------------------------------------------------

---@param h vimdiffx.Hunk
---@return integer
local function hunk_start(h)
  return math.max(h.new_start, 1)
end

---@param st vimdiffx.SignState
---@return vimdiffx.Hunk?, integer?
local function hunk_at_cursor(st)
  local h, i = hunks.at(st.hunks, vim.fn.line('.'), 'new')

  if not h then
    util.warn('No hunk under the cursor')
  end

  return h, i
end

--- Selected lines (visual mode, leaving it) as a partial range
---@return vimdiffx.Range
local function visual_range()
  local l1, l2 = vim.fn.line('v'), vim.fn.line('.')
  vim.api.nvim_feedkeys(vim.keycode('<Esc>'), 'nx', false)

  return { math.min(l1, l2), math.max(l1, l2), partial = true }
end

--- Replace the buffer text with `new`, touching only the lines that differ (one undoable edit)
---@param buf integer
---@param old string[]
---@param new string[]
local function replace(buf, old, new)
  local pre = 0

  while pre < #old and pre < #new and old[pre + 1] == new[pre + 1] do
    pre = pre + 1
  end

  local suf = 0

  while suf < #old - pre and suf < #new - pre and old[#old - suf] == new[#new - suf] do
    suf = suf + 1
  end

  vim.api.nvim_buf_set_lines(buf, pre, #old - suf, false, vim.list_slice(new, pre + 1, #new - suf))
end

---@param st vimdiffx.SignState
local function index_changed(st)
  fetch(st)
  st.repo:refresh()
end

---@param st vimdiffx.SignState
---@param dir 1|-1
local function nav(st, dir)
  local count = vim.v.count1

  if #st.hunks == 0 then
    if vim.wo.diff then
      vim.cmd('normal! ' .. count .. (dir > 0 and ']c' or '[c'))
    else
      util.notify('No hunks')
    end

    return
  end

  local lnum = vim.fn.line('.')

  for _ = 1, count do
    local target

    if dir > 0 then
      for _, h in ipairs(st.hunks) do
        if hunk_start(h) > lnum then
          target = hunk_start(h)
          break
        end
      end

      target = target or hunk_start(st.hunks[1])
    else
      for i = #st.hunks, 1, -1 do
        if hunk_start(st.hunks[i]) < lnum then
          target = hunk_start(st.hunks[i])
          break
        end
      end

      target = target or hunk_start(st.hunks[#st.hunks])
    end

    lnum = target
  end

  vim.cmd("normal! m'")
  vim.api.nvim_win_set_cursor(0, { lnum, 0 })
  vim.cmd('normal! ^')
end

---@param st vimdiffx.SignState
---@param visual boolean
local function stage_hunk(st, visual)
  local range

  if visual then
    range = visual_range()
  else
    local h = hunk_at_cursor(st)

    if not h then
      return
    end

    local s, e = hunks.span(h, 'new')
    range = { s, e }
  end

  local before = buffers.read(st.repo, ':0', st.path)
  local ok, why = hunks.stage(st.repo, st.path, range)

  if not ok then
    if why then
      util.warn('Nothing to stage: ' .. why)
    end

    return
  end

  table.insert(st.undo, before)
  index_changed(st)
end

---@param st vimdiffx.SignState
local function stage_file(st)
  local before = buffers.read(st.repo, ':0', st.path)
  local ok, why = hunks.stage(st.repo, st.path, nil)

  if not ok then
    if why then
      util.warn('Nothing to stage: ' .. why)
    end

    return
  end

  table.insert(st.undo, before)
  index_changed(st)
end

---@param st vimdiffx.SignState
local function undo_stage(st)
  local before = table.remove(st.undo)

  if not before then
    util.notify('Nothing staged from this buffer to undo')
    return
  end

  if before.missing then
    -- The file was not in the index before: take it out again
    local res = st.repo:git({ 'update-index', '--force-remove', '--', st.path })

    if not res.ok then
      util.error('Could not undo the stage:\n' .. res.stderr)
      return
    end
  elseif not buffers.write_index(st.repo, st.path, before) then
    return
  end

  index_changed(st)
end

--- The index text when the buffer can be reset to it (read now: resetting must not use a stale cache)
---@param st vimdiffx.SignState
---@return string[]?
local function reset_base(st)
  local index = buffers.read(st.repo, ':0', st.path)

  if index.missing then
    util.warn('Not in the index: nothing to reset to')
    return nil
  end

  if index.binary then
    util.warn('Binary file')
    return nil
  end

  return index.lines
end

---@param st vimdiffx.SignState
---@param visual boolean
local function reset_hunk(st, visual)
  local range

  if visual then
    range = visual_range()
  end

  local base = reset_base(st)

  if not base then
    return
  end

  local lines = vim.api.nvim_buf_get_lines(st.buf, 0, -1, false)
  local list = hunks.diff(base, lines)

  if not range then
    local h = hunks.at(list, vim.fn.line('.'), 'new')

    if not h then
      util.warn('No hunk under the cursor')
      return
    end

    local s, e = hunks.span(h, 'new')
    range = { s, e }
  end

  replace(st.buf, lines, hunks.revert(base, lines, list, range))
  update(st)
end

---@param st vimdiffx.SignState
local function reset_file(st)
  local base = reset_base(st)

  if not base or not util.confirm('Reset ' .. st.path .. ' to the index? (undo brings the changes back)') then
    return
  end

  replace(st.buf, vim.api.nvim_buf_get_lines(st.buf, 0, -1, false), base)
  update(st)
end

---@param st vimdiffx.SignState
local function preview_hunk(st)
  local h, idx = hunk_at_cursor(st)

  if not h or not idx then
    return
  end

  if st.preview and vim.api.nvim_win_is_valid(st.preview) then
    vim.api.nvim_win_close(st.preview, true)
  end

  local lines, kinds = {}, {}

  for i = h.old_start, h.old_start + h.old_count - 1 do
    lines[#lines + 1] = '-' .. (st.index[i] or '')
    kinds[#lines] = 'VimdiffxDeleted'
  end

  for _, l in ipairs(vim.api.nvim_buf_get_lines(st.buf, h.new_start - 1, h.new_start - 1 + h.new_count, false)) do
    lines[#lines + 1] = '+' .. l
    kinds[#lines] = 'VimdiffxAdded'
  end

  local pbuf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, lines)
  vim.bo[pbuf].modifiable = false
  vim.bo[pbuf].bufhidden = 'wipe'

  for i, group in pairs(kinds) do
    vim.api.nvim_buf_set_extmark(pbuf, preview_ns, i - 1, 0, { line_hl_group = group })
  end

  local width = 1

  for _, l in ipairs(lines) do
    width = math.max(width, vim.api.nvim_strwidth(l))
  end

  local win = vim.api.nvim_open_win(pbuf, false, {
    relative = 'cursor',
    row = 1,
    col = 0,
    width = math.min(width + 1, math.max(vim.o.columns - 4, 1)),
    height = math.max(math.min(#lines, math.floor(vim.o.lines / 2)), 1),
    style = 'minimal',
    border = 'rounded',
    title = (' Hunk %d/%d '):format(idx, #st.hunks),
    focusable = false,
  })

  st.preview = win

  local group = vim.api.nvim_create_augroup('vimdiffx.signs.preview', { clear = true })
  local cursor = vim.api.nvim_win_get_cursor(0)

  local function close()
    pcall(vim.api.nvim_win_close, win, true)
    pcall(vim.api.nvim_del_augroup_by_id, group)
  end

  -- A CursorMoved still pending from the keys before this one must not close it
  vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI' }, {
    group = group,
    buffer = st.buf,
    callback = function()
      if not vim.deep_equal(vim.api.nvim_win_get_cursor(0), cursor) then
        close()
      end
    end,
  })

  vim.api.nvim_create_autocmd({ 'InsertEnter', 'BufLeave', 'WinLeave' }, {
    group = group,
    buffer = st.buf,
    callback = close,
  })
end

---@param st vimdiffx.SignState
local function select_hunk(st)
  local h = hunks.at(st.hunks, vim.fn.line('.'), 'new')

  if not h or h.new_count == 0 then
    return
  end

  if vim.fn.mode():match('^[vV\22]') then
    vim.cmd('normal! \27')
  end

  vim.cmd(('normal! %dGV%dG'):format(h.new_start, h.new_start + h.new_count - 1))
end

---@type table<string, {modes: string[], desc: string, fn: fun(st: vimdiffx.SignState, visual: boolean)}>
local actions = {
  next_hunk = { modes = { 'n', 'x' }, desc = 'Next hunk', fn = function(st) nav(st, 1) end },
  prev_hunk = { modes = { 'n', 'x' }, desc = 'Previous hunk', fn = function(st) nav(st, -1) end },
  stage_hunk = { modes = { 'n', 'x' }, desc = 'Stage hunk / selected lines', fn = stage_hunk },
  reset_hunk = { modes = { 'n', 'x' }, desc = 'Reset hunk / selected lines to the index', fn = reset_hunk },
  undo_stage = { modes = { 'n' }, desc = 'Undo the last stage from this buffer', fn = undo_stage },
  stage_file = { modes = { 'n' }, desc = 'Stage the file', fn = stage_file },
  reset_file = { modes = { 'n' }, desc = 'Reset the file to the index', fn = reset_file },
  preview_hunk = { modes = { 'n' }, desc = 'Preview hunk', fn = preview_hunk },
  blame_line = {
    modes = { 'n' },
    desc = 'Blame the current line',
    fn = function()
      require('vimdiffx.views.blame').line()
    end,
  },
  blame_panel = {
    modes = { 'n' },
    desc = 'Toggle the blame panel',
    fn = function()
      require('vimdiffx.views.blame').toggle()
    end,
  },
  status = {
    modes = { 'n' },
    desc = 'Show this file in the Git tab',
    fn = function(st)
      require('vimdiffx.views.status').open(st.repo, 'changes', { path = st.path })
    end,
  },
  history = {
    modes = { 'n' },
    desc = 'File history',
    fn = function()
      require('vimdiffx.views.log').history()
    end,
  },
  select_hunk = { modes = { 'o', 'x' }, desc = 'Hunk text object', fn = select_hunk },
}

---@param st vimdiffx.SignState
local function map(st)
  for name, keys in pairs(config.keymaps('signs', M.default_keymaps)) do
    local action = actions[name]

    if action then
      for _, mode in ipairs(action.modes) do
        for _, lhs in ipairs(keys) do
          vim.keymap.set(mode, lhs, function()
            local s = state(st.buf)

            if s then
              action.fn(s, mode == 'x' and name ~= 'select_hunk' and name ~= 'next_hunk' and name ~= 'prev_hunk')
            end
          end, { buffer = st.buf, desc = 'vimdiffx: ' .. action.desc })

          table.insert(st.maps, { mode = mode, lhs = lhs })
        end
      end
    end
  end
end

-- Attaching --------------------------------------------------------------------------------------------------------

---@param buf integer
---@return vimdiffx.Repo?, string?
local function target(buf)
  if not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= '' then
    return nil
  end

  local name = vim.api.nvim_buf_get_name(buf)

  if name == '' or name:match('^%a[%w+.-]+://') or vim.fn.isdirectory(name) == 1 then
    return nil
  end

  local opts = config.get('signs', M.defaults)

  if vim.fn.getfsize(name) > opts.max_bytes or vim.api.nvim_buf_line_count(buf) > opts.max_lines then
    return nil
  end

  local repo = require('vimdiffx.repo').find(vim.fn.fnamemodify(name, ':p'))
  local rel = repo and repo:rel(name)

  if not rel or rel == '' or rel:match('^%.git/') then
    return nil
  end

  return repo, rel
end

---@param buf integer
local function attach(buf)
  if attached[buf] then
    return
  end

  local repo, rel = target(buf)

  if not repo or not rel then
    return
  end

  ---@type vimdiffx.SignState
  local st = {
    buf = buf,
    repo = repo,
    path = rel,
    index = {},
    hunks = {},
    gen = 0,
    timer = assert(vim.uv.new_timer()),
    undo = {},
    maps = {},
  }

  attached[buf] = st
  subscribe(repo)
  map(st)

  local delay = config.get('signs', M.defaults).debounce
  local schedule_update = vim.schedule_wrap(function()
    if attached[buf] == st then
      update(st)
    end
  end)

  -- on_lines sees every change (typing, undo, API edits by other plugins), unlike TextChanged
  vim.api.nvim_buf_attach(buf, false, {
    on_lines = function()
      if attached[buf] ~= st then
        return true
      end

      st.timer:stop()
      st.timer:start(delay, 0, schedule_update)
    end,
    on_reload = function()
      if attached[buf] == st then
        schedule_update()
      end
    end,
  })

  fetch(st)
end

--- Hunks of a buffer's changes against the index (empty when it has no signs)
---@param buf integer?
---@return vimdiffx.Hunk[]
function M.hunks(buf)
  local st = state(buf)
  return st and st.hunks or {}
end

--- Reread the index text of a buffer's file and redraw its signs
---@param buf integer?
function M.refresh(buf)
  local st = attached[(not buf or buf == 0) and vim.api.nvim_get_current_buf() or buf]

  if st then
    fetch(st)
  end
end

function M.setup()
  local group = vim.api.nvim_create_augroup('vimdiffx.signs', { clear = true })

  if not config.options.signs.enabled then
    for buf in pairs(attached) do
      detach(buf)
    end

    return
  end

  vim.api.nvim_create_autocmd({ 'BufReadPost', 'BufNewFile', 'BufWinEnter' }, {
    group = group,
    callback = function(ev)
      local st = attached[ev.buf]

      if not st then
        attach(ev.buf)
      elseif vim.bo[ev.buf].buftype ~= '' then
        detach(ev.buf)
      elseif ev.event == 'BufReadPost' then
        fetch(st)
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufFilePost', {
    group = group,
    callback = function(ev)
      detach(ev.buf)
      attach(ev.buf)
    end,
  })

  vim.api.nvim_create_autocmd({ 'BufUnload', 'BufWipeout' }, {
    group = group,
    callback = function(ev)
      detach(ev.buf)
    end,
  })

  vim.api.nvim_create_autocmd('BufWritePost', {
    group = group,
    callback = function(ev)
      local st = attached[ev.buf]

      if st then
        update(st)
      end
    end,
  })

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    attach(buf)
  end
end

return M
