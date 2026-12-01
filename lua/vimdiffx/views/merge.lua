-- Merge conflicts: conflict markers in any file buffer (highlights, clickable inline actions, keys), and the
-- 3-way conflict view (Ours | Result | Theirs, Base on demand) shown in a tab's diff panes.
local config = require('vimdiffx.config')
local util = require('vimdiffx.util')

local M = {}

M.default_keymaps = {
  -- Any buffer with conflict markers (while markers exist)
  ours = 'co',
  theirs = 'ct',
  both = 'cb',
  base = 'cB',
  none = 'c0',
  next_conflict = ']x',
  prev_conflict = '[x',

  -- Conflict view panes
  put = 'dp',
  get = 'do',
  get_ours = '<leader>1',
  get_theirs = '<leader>3',
  take_ours = 'cO',
  take_theirs = 'cT',
  keep = 'cK',
  delete = 'cD',
  resolved = { '<leader>hs', 's' },
  toggle_base = 'gb',
}

local defaults = {
  markers = true,
  debounce = 200,
}

---@alias vimdiffx.ConflictChoice 'ours'|'theirs'|'both'|'base'|'none'

---@class vimdiffx.Conflict
---@field start integer line of `<<<<<<<` (1-based)
---@field ours integer[] {first, last} lines of our side (last < first when empty)
---@field base integer[]? {first, last} lines of the base (diff3 / zdiff3 style only)
---@field sep integer line of `=======`
---@field theirs integer[] {first, last}
---@field finish integer line of `>>>>>>>`
---@field labels {ours: string, base: string?, theirs: string}

---@class vimdiffx.ConflictState
---@field conflicts vimdiffx.Conflict[]
---@field maps {mode: string, lhs: string}[]
---@field mouse boolean

---@type table<integer, vimdiffx.ConflictState>
local state = {}

local ns = vim.api.nvim_create_namespace('vimdiffx.merge')

---@type {choice: vimdiffx.ConflictChoice, label: string, desc: string}[]
local choices = {
  { choice = 'ours', label = 'Accept Current', desc = 'Keep our side (current change)' },
  { choice = 'theirs', label = 'Accept Incoming', desc = 'Keep their side (incoming change)' },
  { choice = 'both', label = 'Accept Both', desc = 'Keep both sides, ours first' },
  { choice = 'base', label = 'Accept Base', desc = 'Keep the common ancestor' },
  { choice = 'none', label = 'Accept None', desc = 'Drop both sides' },
}

---@param line string
---@param char string
---@return string? label nil when the line is not that marker
local function marker(line, char)
  local m = char:rep(7)

  if line:sub(1, 7) ~= m then
    return nil
  end

  local rest = line:sub(8)

  if rest == '' then
    return ''
  end

  -- Longer runs are not markers of the default size; a label is separated by a space
  if rest:sub(1, 1) == ' ' then
    return vim.trim(rest)
  end

  return nil
end

--- Conflict regions of a file's lines (2-way, diff3 and zdiff3 styles); unterminated regions are ignored
---@param lines string[]
---@return vimdiffx.Conflict[]
function M.parse(lines)
  local conflicts = {}
  local cur

  for i, line in ipairs(lines) do
    local first = line:sub(1, 1)

    if first == '<' and marker(line, '<') then
      -- A new start before the previous one ended: the previous one was not a conflict
      cur = { start = i, labels = { ours = marker(line, '<') } }
    elseif cur then
      if first == '|' and not cur.base_start and not cur.sep and marker(line, '|') then
        cur.base_start = i
        cur.labels.base = marker(line, '|')
      elseif first == '=' and not cur.sep and line == '=======' then
        cur.sep = i
      elseif first == '>' and cur.sep and marker(line, '>') then
        local ours_last = (cur.base_start or cur.sep) - 1

        conflicts[#conflicts + 1] = {
          start = cur.start,
          ours = { cur.start + 1, ours_last },
          base = cur.base_start and { cur.base_start + 1, cur.sep - 1 } or nil,
          sep = cur.sep,
          theirs = { cur.sep + 1, i - 1 },
          finish = i,
          labels = { ours = cur.labels.ours, base = cur.labels.base, theirs = marker(line, '>') },
        }

        cur = nil
      end
    end
  end

  return conflicts
end

--- Can a buffer hold conflict markers worth handling (a real file buffer)
---@param buf integer
---@return boolean
local function eligible(buf)
  return vim.api.nvim_buf_is_valid(buf)
    and vim.api.nvim_buf_is_loaded(buf)
    and vim.bo[buf].buftype == ''
    and not vim.api.nvim_buf_get_name(buf):match('^vimdiffx://')
end

---@param buf integer
---@return boolean
local function has_marker(buf)
  -- search() runs in C on the buffer itself: no copy of the lines for the common no-conflict case
  return vim.api.nvim_buf_call(buf, function()
    return vim.fn.search([[^<<<<<<<\( \|$\)]], 'nw') > 0
  end)
end

--- Conflict under (or around) a line
---@param conflicts vimdiffx.Conflict[]
---@param lnum integer
---@return vimdiffx.Conflict?
local function conflict_at(conflicts, lnum)
  for _, c in ipairs(conflicts) do
    if lnum >= c.start and lnum <= c.finish then
      return c
    end
  end

  return nil
end

---@param c vimdiffx.Conflict
---@return {choice: vimdiffx.ConflictChoice, label: string, desc: string}[]
local function actions_of(c)
  return vim.tbl_filter(function(a)
    return a.choice ~= 'base' or c.base ~= nil
  end, choices)
end

---@param buf integer
---@param conflicts vimdiffx.Conflict[]
local function render(buf, conflicts)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  local function line_hl(first, last, group)
    for l = first, last do
      vim.api.nvim_buf_set_extmark(buf, ns, l - 1, 0, { line_hl_group = group, priority = 50 })
    end
  end

  for _, c in ipairs(conflicts) do
    local virt = { { ' ' } }

    for i, a in ipairs(actions_of(c)) do
      if i > 1 then
        virt[#virt + 1] = { ' | ', 'VimdiffxDim' }
      end

      virt[#virt + 1] = { a.label, 'VimdiffxConflictAction' }
    end

    vim.api.nvim_buf_set_extmark(buf, ns, c.start - 1, 0, {
      line_hl_group = 'VimdiffxConflictMarker',
      virt_text = virt,
      virt_text_pos = 'eol',
      priority = 50,
    })

    line_hl(c.ours[1], c.ours[2], 'VimdiffxConflictOurs')

    if c.base then
      line_hl(c.base[1] - 1, c.base[1] - 1, 'VimdiffxConflictMarker')
      line_hl(c.base[1], c.base[2], 'VimdiffxConflictBase')
    end

    line_hl(c.sep, c.sep, 'VimdiffxConflictMarker')
    line_hl(c.theirs[1], c.theirs[2], 'VimdiffxConflictTheirs')
    line_hl(c.finish, c.finish, 'VimdiffxConflictMarker')
  end
end

local resolve, jump, on_click

---@param buf integer
---@param st vimdiffx.ConflictState
local function map_keys(buf, st)
  if #st.maps > 0 then
    return
  end

  local keys = config.keymaps('merge', M.default_keymaps)

  local function map(action, fn, desc)
    for _, lhs in ipairs(keys[action] or {}) do
      vim.keymap.set('n', lhs, fn, { buffer = buf, desc = desc })
      table.insert(st.maps, { mode = 'n', lhs = lhs })
    end
  end

  for _, a in ipairs(choices) do
    map(a.choice, function()
      M.resolve(buf, a.choice)
    end, 'Conflict: ' .. a.desc)
  end

  map('next_conflict', function()
    jump(buf, 1)
  end, 'Next conflict')

  map('prev_conflict', function()
    jump(buf, -1)
  end, 'Previous conflict')
end

---@param buf integer
---@param st vimdiffx.ConflictState
local function unmap_keys(buf, st)
  for _, m in ipairs(st.maps) do
    pcall(vim.keymap.del, m.mode, m.lhs, { buffer = buf })
  end

  st.maps = {}
end

--- Stage a work tree file (saving its buffer first)
---@param repo vimdiffx.Repo
---@param path string
---@param buf integer?
local function stage(repo, path, buf)
  if buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified then
    vim.api.nvim_buf_call(buf, function()
      vim.cmd('silent write')
    end)
  end

  repo:exec({ 'add', '-A', '--', path }, {
    notify = false,
    on_done = function(res)
      if res.ok then
        util.notify('Marked ' .. path .. ' as resolved')
      end
    end,
  })
end

---@param repo vimdiffx.Repo
---@param path string
---@return boolean
local function unmerged(repo, path)
  local res = repo:git({ 'ls-files', '-u', '--', path })

  return res.ok and vim.trim(res.stdout) ~= ''
end

--- The last markers of a buffer are gone
---@param buf integer
local function all_resolved(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local repo = require('vimdiffx.repo').find(name)
  local path = repo and repo:rel(name)

  util.notify('No conflicts left in ' .. (path or vim.fn.fnamemodify(name, ':t')))

  if not repo or not path or not unmerged(repo, path) or vim.api.nvim_get_mode().mode ~= 'n' then
    return
  end

  require('vimdiffx.ui.menu').open({
    { label = 'Stage ' .. path .. ' (git add)', action = function() stage(repo, path, buf) end },
    { label = 'Not now', action = function() end },
  }, { title = 'No conflicts left', at = 'cursor' })
end

--- Reparse a buffer's markers and update highlights, keys and mouse handling
---@param buf integer
---@param force boolean? handle the buffer even when it is not a plain file buffer
---@return vimdiffx.Conflict[]
local function check(buf, force)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    state[buf] = nil
    return {}
  end

  local st = state[buf]

  if not st and not force and not eligible(buf) then
    return {}
  end

  local had = st ~= nil and #st.conflicts > 0
  local conflicts = {}

  if had or has_marker(buf) then
    conflicts = M.parse(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  end

  if #conflicts > 0 then
    st = st or { conflicts = {}, maps = {}, mouse = false }
    state[buf] = st
    st.conflicts = conflicts
    render(buf, conflicts)
    map_keys(buf, st)

    if not st.mouse then
      st.mouse = true
      require('vimdiffx.ui.mouse').attach(buf, { click = on_click })
    end
  elseif st then
    st.conflicts = {}
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    unmap_keys(buf, st)

    if had then
      all_resolved(buf)
    end
  end

  return conflicts
end

--- Conflicts of a buffer as of now (parsed again)
---@param buf integer?
---@return vimdiffx.Conflict[]
function M.conflicts(buf)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end

  return check(buf, state[buf] ~= nil)
end

--- Handle conflict markers in a buffer even if it is not a plain file buffer
---@param buf integer
---@return vimdiffx.Conflict[]
function M.attach(buf)
  return check(buf, true)
end

--- Replacement text of a conflict for a choice
---@param buf integer
---@param c vimdiffx.Conflict
---@param choice vimdiffx.ConflictChoice
---@return string[]?
local function replacement(buf, c, choice)
  local function section(range)
    return vim.api.nvim_buf_get_lines(buf, range[1] - 1, range[2], false)
  end

  if choice == 'ours' then
    return section(c.ours)
  elseif choice == 'theirs' then
    return section(c.theirs)
  elseif choice == 'both' then
    return vim.list_extend(section(c.ours), section(c.theirs))
  elseif choice == 'base' then
    if not c.base then
      util.warn('This conflict has no base section (git config merge.conflictStyle zdiff3 adds one)')
      return nil
    end

    return section(c.base)
  end

  return {}
end

--- Replace a conflict with one of its sides (a normal, undoable edit)
---@param buf integer
---@param c vimdiffx.Conflict
---@param choice vimdiffx.ConflictChoice
resolve = function(buf, c, choice)
  local lines = replacement(buf, c, choice)

  if not lines then
    return
  end

  vim.api.nvim_buf_set_lines(buf, c.start - 1, c.finish, false, lines)

  local last = math.max(vim.api.nvim_buf_line_count(buf), 1)

  for _, win in ipairs(util.wins_of(buf)) do
    if win == vim.api.nvim_get_current_win() then
      vim.api.nvim_win_set_cursor(win, { math.min(c.start, last), 0 })
    end
  end

  check(buf, true)
end

--- Resolve the conflict under the cursor (or at `lnum`) of a buffer
---@param buf integer?
---@param choice vimdiffx.ConflictChoice
---@param lnum integer?
function M.resolve(buf, choice, lnum)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end

  lnum = lnum or (vim.api.nvim_get_current_buf() == buf and vim.fn.line('.')) or 1
  local c = conflict_at(check(buf, true), lnum)

  if not c then
    util.warn('No conflict under the cursor')
    return
  end

  resolve(buf, c, choice)
end

---@param buf integer
---@param dir 1|-1
jump = function(buf, dir)
  local conflicts = check(buf, true)
  local lnum = vim.fn.line('.')
  local target

  for i = dir == 1 and 1 or #conflicts, dir == 1 and #conflicts or 1, dir do
    local c = conflicts[i]

    if (dir == 1 and c.start > lnum) or (dir == -1 and c.finish < lnum) then
      target = c
      break
    end
  end

  -- Inside a conflict, going back means its own start
  if not target and dir == -1 then
    local c = conflict_at(conflicts, lnum)

    if c and c.start < lnum then
      target = c
    end
  end

  if not target then
    util.notify(dir == 1 and 'No more conflicts below' or 'No more conflicts above')
    return
  end

  vim.cmd("normal! m'")
  vim.api.nvim_win_set_cursor(0, { target.start, 0 })
  vim.cmd('normal! zz')
end

--- The inline action label under a mouse click, found on screen past the end of the line
---@param pos vim.fn.getmousepos.ret
---@param c vimdiffx.Conflict
---@return vimdiffx.ConflictChoice?
local function action_at(pos, c)
  local win = pos.winid
  local wpos = vim.fn.win_screenpos(win)
  local width = vim.api.nvim_win_get_width(win)
  local cells = {}

  for col = wpos[2], wpos[2] + width - 1 do
    local s = vim.fn.screenstring(pos.screenrow, col)
    cells[#cells + 1] = #s == 1 and s or '\1'
  end

  local text = table.concat(cells)
  local buf = vim.api.nvim_win_get_buf(win)
  local line = vim.api.nvim_buf_get_lines(buf, c.start - 1, c.start, false)[1] or ''
  local info = vim.fn.getwininfo(win)[1]
  local leftcol = vim.api.nvim_win_call(win, function()
    return vim.fn.winsaveview().leftcol
  end)

  -- Labels live after the text; the same words inside the line itself do not count (wrapped lines: whole row)
  local text_end = info.textoff + vim.fn.strdisplaywidth(line) - leftcol

  if text_end >= width or text_end < info.textoff then
    text_end = info.textoff
  end

  local clicked = pos.screencol - wpos[2] + 1

  for _, a in ipairs(actions_of(c)) do
    local s, e = text:find(a.label, text_end + 1, true)

    if s and clicked >= s and clicked <= e then
      return a.choice
    end
  end

  return nil
end

---@param pos vim.fn.getmousepos.ret
on_click = function(pos)
  local buf = vim.api.nvim_win_get_buf(pos.winid)
  local st = state[buf]

  if not st or #st.conflicts == 0 then
    return
  end

  for _, c in ipairs(st.conflicts) do
    if c.start == pos.line then
      local choice = action_at(pos, c)

      if choice then
        M.resolve(buf, choice, c.start)
      end

      return
    end
  end
end

--- Stop handling markers in file buffers: autocmds, highlights and keys go (the conflict view attaches on demand)
local function teardown()
  pcall(vim.api.nvim_del_augroup_by_name, 'vimdiffx.merge')

  for buf, st in pairs(state) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
      unmap_keys(buf, st)
    end

    state[buf] = nil
  end
end

--- Conflict marker support in every file buffer, or none with `merge.markers = false` (safe to call again)
function M.setup()
  local opts = config.get('merge', defaults)

  if opts.markers == false then
    teardown()
    return
  end

  local group = vim.api.nvim_create_augroup('vimdiffx.merge', { clear = true })

  vim.api.nvim_create_autocmd({ 'BufReadPost', 'BufWinEnter' }, {
    group = group,
    callback = function(ev)
      check(ev.buf)
    end,
  })

  -- Several buffers may change within one debounce period
  local pending = {}

  local flush = util.debounce(opts.debounce, function()
    local bufs = pending
    pending = {}

    for buf in pairs(bufs) do
      check(buf)
    end
  end)

  vim.api.nvim_create_autocmd({ 'TextChanged', 'InsertLeave' }, {
    group = group,
    callback = function(ev)
      if state[ev.buf] or vim.bo[ev.buf].buftype == '' then
        pending[ev.buf] = true
        flush()
      end
    end,
  })

  vim.api.nvim_create_autocmd({ 'BufUnload', 'BufWipeout' }, {
    group = group,
    callback = function(ev)
      state[ev.buf] = nil
    end,
  })

  -- Buffers opened before setup
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if eligible(buf) then
      check(buf)
    end
  end
end

-- Conflict view ---------------------------------------------------------------------------------------------------

--- Conflict stages present in the index for a path
---@param repo vimdiffx.Repo
---@param path string
---@return table<integer, boolean>
local function stages_of(repo, path)
  local stages = {}
  local res = repo:git({ 'ls-files', '-u', '--', path })

  for _, line in ipairs(util.lines(res.stdout)) do
    local stage = line:match('^%d+ %x+ (%d)\t')

    if stage then
      stages[tonumber(stage)] = true
    end
  end

  return stages
end

---@param repo vimdiffx.Repo
---@param rev string?
---@return string?
local function name_rev(repo, rev)
  if not rev or rev == '' then
    return nil
  end

  local res = repo:git({ 'name-rev', '--name-only', '--no-undefined', '--exclude=refs/tags/*', rev })
  local name = res.ok and vim.trim(res.stdout) or ''

  return name ~= '' and name or util.short(rev)
end

--- Names of our and their side for the panes' labels
---@param repo vimdiffx.Repo
---@return {ours: string?, theirs: string?}
local function side_names(repo)
  local st = repo:state()
  local head = repo:head()

  if not st then
    return { ours = head }
  end

  if st.kind == 'rebase' then
    -- Rebasing replays our branch's commits onto the target: "ours" is the target
    local theirs = st.head_name ~= '' and st.head_name or nil

    if st.head then
      theirs = (theirs and (theirs .. ' ') or '') .. util.short(st.head)
    end

    return { ours = name_rev(repo, st.onto), theirs = theirs }
  end

  if st.kind == 'merge' then
    local f = io.open(repo.gitdir .. '/MERGE_MSG', 'r')
    local first = f and f:read('*l')

    if f then
      f:close()
    end

    local name = first and first:match("^Merge [^']*'([^']+)'")

    return { ours = head, theirs = name or name_rev(repo, st.head) }
  end

  if st.kind == 'cherry-pick' or st.kind == 'revert' then
    local res = repo:git({ 'log', '-1', '--format=%s', st.head or 'HEAD' })
    local subject = res.ok and vim.trim(res.stdout) or ''

    return { ours = head, theirs = util.short(st.head) .. (subject ~= '' and (' ' .. subject) or '') }
  end

  return { ours = head }
end

---@param panes vimdiffx.Panes
---@return string?
local function role_of(panes)
  local side = panes:side_of()
  local data = panes.spec and panes.spec.data

  return side and data and data.roles and data.roles[side] or nil
end

---@param panes vimdiffx.Panes
---@param role string
---@return integer?, integer? buf, win
local function pane_of(panes, role)
  for i, r in ipairs(panes.spec.data.roles) do
    if r == role then
      return panes.bufs[i], panes.wins[i]
    end
  end

  return nil, nil
end

--- Reread the work tree file into its buffer after git changed it
---@param buf integer?
local function reload(buf)
  if buf and vim.api.nvim_buf_is_loaded(buf) then
    vim.api.nvim_buf_call(buf, function()
      vim.cmd('silent! edit!')
    end)

    check(buf, true)
  end
end

local show

---@param panes vimdiffx.Panes
local function toggle_base(panes)
  local spec = panes.spec

  if not spec then
    return
  end

  local _, win = pane_of(panes, 'result')
  local cursor = win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_cursor(win) or nil

  show(panes, spec.repo, spec.path --[[@as string]], { base = not spec.data.base, cursor = cursor })
end

--- Take a whole side (or delete the file when that side deleted it)
---@param panes vimdiffx.Panes
---@param role 'ours'|'theirs'
local function take(panes, role)
  local spec = panes.spec --[[@as vimdiffx.PaneSpec]]
  local repo, path = spec.repo, spec.path --[[@as string]]
  local result = pane_of(panes, 'result')
  local stages = stages_of(repo, path)

  if not stages[role == 'ours' and 2 or 3] then
    if util.confirm(('%s deleted %s. Delete it?'):format(role == 'ours' and 'Ours' or 'Theirs', path)) then
      repo:exec({ 'rm', '--quiet', '--', path }, {
        notify = false,
        on_done = function(res)
          if res.ok then
            reload(result)
          end
        end,
      })
    end

    return
  end

  local unsaved = result and vim.api.nvim_buf_is_loaded(result) and vim.bo[result].modified
  local msg = ('Replace %s with the %s version?%s'):format(path, role, unsaved and ' Unsaved edits are lost.' or '')

  if not util.confirm(msg) then
    return
  end

  repo:exec({ 'checkout', '--' .. role, '--', path }, {
    notify = false,
    on_done = function(res)
      if res.ok then
        reload(result)
      end
    end,
  })
end

---@param panes vimdiffx.Panes
local function mark_resolved(panes)
  local spec = panes.spec --[[@as vimdiffx.PaneSpec]]
  local result = pane_of(panes, 'result')
  local left = result and #check(result, true) or 0

  if left > 0 then
    util.warn(('%s still has %d conflict%s'):format(spec.path, left, left == 1 and '' or 's'))

    if not util.confirm('Mark it as resolved anyway?') then
      return
    end
  end

  stage(spec.repo, spec.path --[[@as string]], result)
end

---@param panes vimdiffx.Panes
local function delete_file(panes)
  local spec = panes.spec --[[@as vimdiffx.PaneSpec]]

  if not util.confirm(('Delete %s to resolve the conflict?'):format(spec.path)) then
    return
  end

  local result = pane_of(panes, 'result')

  spec.repo:exec({ 'rm', '--quiet', '--', spec.path }, {
    notify = false,
    on_done = function(res)
      if res.ok then
        reload(result)
        util.notify('Deleted ' .. spec.path)
      end
    end,
  })
end

--- Line range of `to` that line `lnum` of `from` corresponds to
---@param from string[]
---@param to string[]
---@param lnum integer
---@return integer, integer
local function map_line(from, to, lnum)
  local delta = 0

  for _, h in ipairs(require('vimdiffx.hunks').diff(from, to)) do
    if h.old_count > 0 and lnum >= h.old_start and lnum < h.old_start + h.old_count then
      local first = h.new_count > 0 and h.new_start or h.new_start + 1
      return first, first + math.max(h.new_count, 1) - 1
    end

    local next_old = h.old_count == 0 and h.old_start + 1 or h.old_start + h.old_count

    if lnum < next_old then
      break
    end

    local next_new = h.new_count == 0 and h.new_start + 1 or h.new_start + h.new_count
    delta = next_new - next_old
  end

  return lnum + delta, lnum + delta
end

--- From a side pane: resolve the Result conflict matching the cursor with that side, or :diffput the change
---@param panes vimdiffx.Panes
---@param role string
local function put_from(panes, role)
  local result = pane_of(panes, 'result')

  if not result then
    return
  end

  local src = vim.api.nvim_get_current_buf()
  local from = vim.api.nvim_buf_get_lines(src, 0, -1, false)
  local to = vim.api.nvim_buf_get_lines(result, 0, -1, false)
  local first, last = map_line(from, to, vim.fn.line('.'))

  for _, c in ipairs(check(result, true)) do
    -- The line just below counts too: a side that deleted lines sits right above the conflict
    if c.start <= last + 1 and c.finish >= first then
      resolve(result, c, role --[[@as vimdiffx.ConflictChoice]])
      return
    end
  end

  local ok, err = pcall(vim.cmd, 'diffput ' .. result)

  if not ok then
    util.warn(tostring(err):gsub('^.-:%s*E%d+: ', ''))
  end
end

--- In Result: take the conflict under the cursor from a side, or :diffget the change
---@param panes vimdiffx.Panes
---@param role 'ours'|'theirs'
local function get_from(panes, role)
  local buf = vim.api.nvim_get_current_buf()
  local c = conflict_at(check(buf, true), vim.fn.line('.'))

  if c then
    resolve(buf, c, role)
    return
  end

  local src = pane_of(panes, role)
  local ok, err = pcall(vim.cmd, 'diffget ' .. src)

  if not ok then
    util.warn(tostring(err):gsub('^.-:%s*E%d+: ', ''))
  end
end

--- Clickable buttons on the Result pane's winbar
---@param panes vimdiffx.Panes
---@param win integer
---@param path string
---@param kind 'content'|'presence'
local function result_winbar(panes, win, path, kind)
  local winbar = require('vimdiffx.ui.winbar')
  local owner = 'vimdiffx.merge.' .. win
  winbar.clear(owner)

  local function button(label, fn)
    return winbar.button(owner, '[' .. label .. ']', function()
      if panes.spec and panes.spec.data and panes.spec.data.merge then
        fn()
      end
    end)
  end

  local parts = {
    '%#VimdiffxWinbarLabel# Result %#VimdiffxDim#' .. winbar.escape(path) .. '%* ',
  }

  if kind == 'presence' then
    parts[#parts + 1] = button('Keep file', function() mark_resolved(panes) end)
    parts[#parts + 1] = button('Delete file', function() delete_file(panes) end)
  else
    parts[#parts + 1] = button('Take ours', function() take(panes, 'ours') end)
    parts[#parts + 1] = button('Take theirs', function() take(panes, 'theirs') end)
    parts[#parts + 1] = button('Mark resolved', function() mark_resolved(panes) end)
  end

  parts[#parts + 1] = button(panes.spec.data.base and 'Hide base' or 'Show base', function() toggle_base(panes) end)

  -- Narrow panes cut the trailing buttons rather than the title
  vim.wo[win].winbar = table.concat(parts, ' ') .. '%<'
end

---@class vimdiffx.MergeShowOpts
---@field base boolean? show the Base as a 4th pane
---@field cursor integer[]? cursor of the Result pane (default: first conflict)
---@field enter boolean? focus the Result pane

--- 3-way conflict view in a tab's diff panes: Ours | Result (work tree, editable) | Theirs [| Base]
---@param panes vimdiffx.Panes
---@param repo vimdiffx.Repo
---@param path string
---@param opts vimdiffx.MergeShowOpts?
show = function(panes, repo, path, opts)
  opts = opts or {}

  local stages = stages_of(repo, path)
  local names = side_names(repo)

  local function side(stage, title, name)
    local label = title .. (name and (' (' .. name .. ')') or '')

    if stages[stage] then
      return { rev = ':' .. stage, label = label }
    end

    local why

    if stage == 1 then
      why = 'none: added on both sides'
    elseif stages[1] then
      why = 'deleted'
    else
      why = 'not added'
    end

    return { rev = 'EMPTY', label = title .. ' (' .. why .. ')' }
  end

  local result_exists = vim.uv.fs_stat(repo:abs(path)) ~= nil
  local sides = {
    side(2, 'Ours', names.ours),
    { rev = nil, label = result_exists and 'Result' or 'Result (deleted)' },
    side(3, 'Theirs', names.theirs),
  }
  local roles = { 'ours', 'result', 'theirs' }

  if opts.base then
    sides[4] = side(1, 'Base')
    roles[4] = 'base'
  end

  -- Both sides have the file: a content conflict; otherwise the question is keeping or deleting it
  local kind = (stages[2] and stages[3]) and 'content' or 'presence'

  -- Re-shown after a refresh: the keep/delete hint was already given
  local again = panes.spec and panes.spec.data and panes.spec.data.merge and panes.spec.path == path

  panes:show({
    repo = repo,
    path = path,
    sides = sides,
    focus = 2,
    enter = opts.enter,
    jump = false,
    data = { merge = true, base = opts.base or false, roles = roles, kind = kind },
    -- Also after redraws of the same spec (layout toggle), which reset the winbars to plain labels
    after_show = function(p)
      result_winbar(p, p.wins[2], path, kind)
    end,
  })

  local buf, win = panes.bufs[2], panes.wins[2]
  local conflicts = M.attach(buf)

  vim.api.nvim_win_call(win, function()
    if opts.cursor then
      pcall(vim.api.nvim_win_set_cursor, win, opts.cursor)
    elseif conflicts[1] then
      vim.api.nvim_win_set_cursor(win, { conflicts[1].start, 0 })
      vim.cmd('normal! zz')
    else
      vim.api.nvim_win_set_cursor(win, { 1, 0 })
      pcall(vim.cmd, 'keepjumps normal! ]c')
    end
  end)

  if kind == 'presence' and not opts.cursor and not again then
    local keys = config.keymaps('merge', M.default_keymaps)
    local who = not stages[2] and 'ours' or not stages[3] and 'theirs' or 'both sides'
    local hint = ('%s: %s %s it — keep it (%s) or delete it (%s)'):format(
      path,
      who,
      stages[1] and 'deleted' or 'did not add',
      (keys.keep or { '-' })[1],
      (keys.delete or { '-' })[1]
    )
    util.notify(hint)
  end
end

M.show = show

--- Pane keys of the conflict view (none for other diffs)
---@param panes vimdiffx.Panes
---@return vimdiffx.PaneKeymap[]
function M.keymaps(panes)
  local data = panes.spec and panes.spec.data

  if type(data) ~= 'table' or not data.merge then
    return {}
  end

  local keys = config.keymaps('merge', M.default_keymaps)
  local out = {}

  local function add(action, fn, desc)
    for _, lhs in ipairs(keys[action] or {}) do
      out[#out + 1] = { 'n', lhs, fn, desc = desc }
    end
  end

  add('put', function()
    local role = role_of(panes)

    if role == 'result' or not role then
      util.warn('dp puts a change from Ours / Theirs / Base into Result; here use do')
      return
    end

    put_from(panes, role)
  end, 'Put this change into Result')

  add('get', function()
    if role_of(panes) ~= 'result' then
      util.warn('do takes a change into Result; here use dp')
      return
    end

    local buf = vim.api.nvim_get_current_buf()
    local c = conflict_at(check(buf, true), vim.fn.line('.'))
    local entries = {}

    if c then
      for _, a in ipairs(actions_of(c)) do
        entries[#entries + 1] = {
          label = a.label,
          key = (keys[a.choice] or {})[1],
          action = function() resolve(buf, c, a.choice) end,
        }
      end
    else
      entries = {
        { label = 'Get from Ours', key = (keys.get_ours or {})[1], action = function() get_from(panes, 'ours') end },
        { label = 'Get from Theirs', key = (keys.get_theirs or {})[1], action = function() get_from(panes, 'theirs') end },
      }
    end

    require('vimdiffx.ui.menu').open(entries, { title = c and 'Conflict' or 'Get change', at = 'cursor' })
  end, 'Take a change into Result')

  for _, role in ipairs({ 'ours', 'theirs' }) do
    add('get_' .. role, function()
      local here = role_of(panes)

      if here == 'result' then
        get_from(panes, role)
      elseif here == role then
        put_from(panes, role)
      else
        util.warn('Use this key in the Result pane')
      end
    end, 'Take the change from ' .. (role == 'ours' and 'Ours' or 'Theirs'))

    add('take_' .. role, function()
      take(panes, role)
    end, 'Take the whole file from ' .. (role == 'ours' and 'Ours' or 'Theirs'))
  end

  add('resolved', function()
    mark_resolved(panes)
  end, 'Mark resolved (git add)')

  add('toggle_base', function()
    toggle_base(panes)
  end, 'Show / hide the Base')

  if data.kind == 'presence' then
    add('keep', function()
      mark_resolved(panes)
    end, 'Keep the file')

    add('delete', function()
      delete_file(panes)
    end, 'Delete the file')
  end

  return out
end

--- Git tab on a conflicted file (default: the first one)
---@param repo vimdiffx.Repo?
---@param path string?
function M.open(repo, path)
  repo = repo or require('vimdiffx.repo').get()

  if not repo then
    return
  end

  local status = repo:refresh_sync() or repo.status
  local conflicts = status and status.conflicts or {}

  if path then
    path = (status and status.by_path[path]) and path or repo:rel(path) or path
  elseif #conflicts == 0 then
    util.notify('No conflicts in ' .. repo.name)
    return
  else
    path = conflicts[1].path
  end

  require('vimdiffx.views.status').open(repo, 'changes', { path = path })
end

return M
