-- The Git tab (VS Code's Source Control): a sidebar with Changes / Branches / Stashes views, diff panes on the right
local Panel = require('vimdiffx.ui.panel')
local config = require('vimdiffx.config')
local filelist = require('vimdiffx.ui.filelist')
local hl = require('vimdiffx.hl')
local layout = require('vimdiffx.ui.layout')
local util = require('vimdiffx.util')
local winbar = require('vimdiffx.ui.winbar')

local M = {}

hl.define({
  VimdiffxStatusSelected = 'Visual',
  VimdiffxStatusBanner = 'WarningMsg',
})

--- Keys every sidebar view of the Git tab has (branches / stash views merge them in through ctx.keymaps)
M.common_keymaps = {
  close = 'q',
  refresh = 'R',
  next_view = ']v',
  prev_view = '[v',
  log = 'L',
}

--- Keys of the Changes view
M.default_keymaps = {
  select = '<CR>',
  focus_diff = 'l',
  open_file = 'o',
  toggle_fold = { '<Tab>', 'za' },
  stage = 's',
  unstage = 'u',
  toggle_stage = '-',
  discard = 'X',
  stage_all = 'S',
  unstage_all = 'U',
  commit = 'cc',
  amend = 'ca',
  commit_message = 'cm',
  amend_no_edit = 'ce',
  push = 'P',
  pull = 'p',
  fetch = 'f',
  ignore = 'I',
  copy_path = 'y',
  toggle_tree = 'gf',
  toggle_layout = 'gl',
  next_file = '<C-n>',
  prev_file = '<C-p>',
}

local owner = 'vimdiffx.status'

local view_order = { 'changes', 'branches', 'stashes' }
local view_titles = { changes = 'Changes', branches = 'Branches', stashes = 'Stashes' }
local view_modules = { branches = 'vimdiffx.views.branches', stashes = 'vimdiffx.views.stash' }

---@alias vimdiffx.StatusSection 'conflicts'|'staged'|'unstaged'|'untracked'

local sections = {
  { name = 'conflicts', title = 'Merge Conflicts' },
  { name = 'staged', title = 'Staged Changes' },
  { name = 'unstaged', title = 'Changes' },
  { name = 'untracked', title = 'Untracked' },
}

-- Where a file that left its section is looked for
local search_order = { 'conflicts', 'unstaged', 'staged', 'untracked' }

---@class vimdiffx.StatusItem
---@field kind 'file'|'folder'|'section'
---@field section vimdiffx.StatusSection
---@field entry vimdiffx.StatusEntry? file
---@field path string? file
---@field folder string? folder

---@class vimdiffx.StatusShown
---@field section vimdiffx.StatusSection
---@field path string
---@field sig string
---@field spec vimdiffx.PaneSpec?
---@field data any

---@class vimdiffx.StatusSession
---@field repo vimdiffx.Repo
---@field tab vimdiffx.Tab
---@field panel vimdiffx.Panel Changes view
---@field view string current sidebar view
---@field views table<string, table> branches / stashes views, created when first shown
---@field folded table<string, boolean> folded sections
---@field collapsed table<string, table<string, boolean>> collapsed folders per section
---@field tree boolean
---@field shown vimdiffx.StatusShown? file shown in the panes
---@field common_actions table<string, vimdiffx.PanelAction>
---@field unsubscribe fun()?
---@field dead boolean?

---@type vimdiffx.StatusSession?
local S

---@type table<string, string>
local rev_names = {}

---@param entry vimdiffx.StatusEntry
---@return string
local function sig(entry)
  return entry.kind .. entry.x .. entry.y .. (entry.orig or '')
end

---@param section vimdiffx.StatusSection
---@param entry vimdiffx.StatusEntry
---@return string
local function letter(section, entry)
  if section == 'conflicts' then
    return 'U'
  elseif section == 'untracked' then
    return '?'
  elseif section == 'staged' then
    return entry.x
  end

  return entry.y
end

---@param section vimdiffx.StatusSection
---@param entry vimdiffx.StatusEntry
---@return vimdiffx.StatusItem
local function file_item(section, entry)
  return { kind = 'file', section = section, entry = entry, path = entry.path }
end

---@param s vimdiffx.StatusSession
---@param section vimdiffx.StatusSection
---@param path string
---@return vimdiffx.StatusItem?
local function find_file(s, section, path)
  for _, e in ipairs(s.repo.status and s.repo.status[section] or {}) do
    if e.path == path then
      return file_item(section, e)
    end
  end

  return nil
end

--- Files of a selection, per section (folders and section headers stand for all of their files)
---@param s vimdiffx.StatusSession
---@param items vimdiffx.StatusItem[]
---@return table<vimdiffx.StatusSection, vimdiffx.StatusEntry[]>
local function expand(s, items)
  local out = { conflicts = {}, staged = {}, unstaged = {}, untracked = {} }
  local seen = {}
  local status = s.repo.status

  if not status then
    return out
  end

  local function add(section, entry)
    local key = section .. '\0' .. entry.path

    if not seen[key] then
      seen[key] = true
      table.insert(out[section], entry)
    end
  end

  for _, item in ipairs(items) do
    if item.kind == 'file' then
      add(item.section, item.entry)
    else
      local prefix = item.folder and (item.folder .. '/')

      for _, e in ipairs(status[item.section]) do
        if not prefix or e.path:sub(1, #prefix) == prefix then
          add(item.section, e)
        end
      end
    end
  end

  return out
end

---@param repo vimdiffx.Repo
---@param sha string?
---@return string
local function rev_name(repo, sha)
  if not sha then
    return '?'
  end

  if not rev_names[sha] then
    local res = repo:git({ 'name-rev', '--name-only', '--no-undefined', sha })
    rev_names[sha] = res.ok and vim.trim(res.stdout) ~= '' and vim.trim(res.stdout) or util.short(sha)
  end

  return rev_names[sha]
end

-- Forward declarations: these functions call each other
local render, show, switch

---@param s vimdiffx.StatusSession
local function update_winbar(s)
  if s.dead or not s.tab or not s.tab:valid() then
    return
  end

  local status = s.repo.status
  local counts = {}

  if status then
    counts.changes = #status.conflicts + #status.staged + #status.unstaged + #status.untracked
    counts.stashes = status.stash_count
  end

  winbar.clear(owner)

  local parts = {}

  for _, name in ipairs(view_order) do
    local label = ' ' .. view_titles[name] .. ((counts[name] or 0) > 0 and (' ' .. counts[name]) or '') .. ' '
    parts[#parts + 1] = winbar.button(owner, label, function()
      if S == s then
        switch(s, name)
      end
    end, name == s.view and 'VimdiffxButtonActive' or 'VimdiffxButton')
  end

  vim.wo[s.tab:sidebar()].winbar = table.concat(parts, winbar.text('│', 'VimdiffxDim'))
end

---@param s vimdiffx.StatusSession
---@return vimdiffx.PanelLine[]
local function header(s)
  local status = s.repo.status --[[@as vimdiffx.Status]]
  local b = status.branch
  local first = { { ' ' } }

  if b.detached then
    vim.list_extend(first, { { 'HEAD', 'VimdiffxBranchCurrent' }, { ' detached at ', 'VimdiffxDim' }, { util.short(b.oid), 'VimdiffxHash' } })
  else
    table.insert(first, { b.head or 'HEAD', 'VimdiffxBranchCurrent' })
  end

  if not b.oid then
    table.insert(first, { ' (no commits yet)', 'VimdiffxDim' })
  end

  if b.upstream then
    table.insert(first, { ' → ', 'VimdiffxDim' })
    table.insert(first, { b.upstream, 'VimdiffxRemote' })

    if b.ahead > 0 then
      table.insert(first, { ' ↑' .. b.ahead, 'VimdiffxAdded' })
    end

    if b.behind > 0 then
      table.insert(first, { ' ↓' .. b.behind, 'VimdiffxDeleted' })
    end
  elseif not b.detached then
    table.insert(first, { ' (no upstream)', 'VimdiffxDim' })
  end

  local repo = s.repo
  local toolbar = { { ' ' } }

  local buttons = {
    { 'Commit', function() require('vimdiffx.actions.commit').commit(repo) end },
    { 'Push', function() require('vimdiffx.actions.remote').push(repo) end },
    { 'Pull', function() require('vimdiffx.actions.remote').pull(repo) end },
    { 'Fetch', function() require('vimdiffx.actions.remote').fetch(repo) end },
    { 'Log', function() require('vimdiffx.views.log').open({ repo = repo }) end },
  }

  for i, btn in ipairs(buttons) do
    if i > 1 then
      table.insert(toolbar, { ' ' })
    end

    table.insert(toolbar, { '[' .. btn[1] .. ']', 'VimdiffxButton', click = btn[2] })
  end

  local lines = { first, toolbar }
  local state = status.state

  if state then
    local text

    if state.kind == 'merge' then
      text = ('MERGING %s into %s'):format(rev_name(repo, state.head), b.head or 'HEAD')
    elseif state.kind == 'rebase' then
      local name = state.head_name and state.head_name ~= '' and state.head_name or 'HEAD'
      text = 'REBASING ' .. name

      if state.onto then
        text = text .. ' onto ' .. rev_name(repo, state.onto)
      end

      if state.step and state.total then
        text = text .. (' %d/%d'):format(state.step, state.total)
      end
    elseif state.kind == 'cherry-pick' then
      text = 'CHERRY-PICKING ' .. rev_name(repo, state.head)
    elseif state.kind == 'revert' then
      text = 'REVERTING ' .. rev_name(repo, state.head)
    elseif state.kind == 'am' then
      text = 'APPLYING PATCHES'
    else
      text = 'BISECTING'
    end

    table.insert(lines, { { ' ' .. text, 'VimdiffxStatusBanner' } })

    if state.kind ~= 'bisect' then
      local seq = { { ' ' } }
      local ops = { { 'Continue', 'continue' }, { 'Abort', 'abort' } }

      if state.kind == 'rebase' or state.kind == 'cherry-pick' or state.kind == 'revert' then
        table.insert(ops, { 'Skip', 'skip' })
      end

      for i, op in ipairs(ops) do
        if i > 1 then
          table.insert(seq, { ' ' })
        end

        table.insert(seq, {
          '[' .. op[1] .. ']',
          'VimdiffxButton',
          click = function()
            require('vimdiffx.actions.sequencer')[op[2]](repo)
          end,
        })
      end

      table.insert(lines, seq)
    end
  end

  table.insert(lines, {})

  return lines
end

--- Redraw the Changes view
---@param s vimdiffx.StatusSession
function render(s)
  if s.dead or not s.panel:valid() or not s.repo.status then
    return
  end

  local status = s.repo.status --[[@as vimdiffx.Status]]
  local glyphs = config.options.glyphs
  local lines = header(s)
  local any = false

  for _, sec in ipairs(sections) do
    local entries = status[sec.name]

    if #entries > 0 then
      any = true

      local name = sec.name
      local folded = s.folded[name]
      local line = {
        { (folded and glyphs.fold_closed or glyphs.fold_open) .. ' ', 'VimdiffxFold' },
        { sec.title, 'VimdiffxSection' },
        { ' ' .. #entries, 'VimdiffxCount' },
        item = { kind = 'section', section = name },
        key = 'section:' .. name,
      }

      local action = name == 'staged' and 'unstage' or 'stage'
      local label = name == 'staged' and '[-]' or '[+]'

      table.insert(line, { ' ' })
      table.insert(line, {
        label,
        'VimdiffxButton',
        click = function(ctx)
          s.panel.actions[action][1](ctx)
        end,
      })

      table.insert(lines, line)

      if not folded then
        local files = {}

        for i, e in ipairs(entries) do
          files[i] = {
            path = e.path,
            orig = name == 'staged' and e.orig or nil,
            status = letter(name, e),
            item = file_item(name, e),
          }
        end

        local rows = filelist.render(files, {
          tree = s.tree,
          indent = 2,
          collapsed = s.collapsed[name],
          key = name .. ':',
          folder_item = function(folder)
            return { kind = 'folder', section = name, folder = folder }
          end,
        })

        local shown = s.shown

        for _, row in ipairs(rows) do
          local item = row.item

          if shown and item.kind == 'file' and item.section == shown.section and item.path == shown.path then
            row.hl = 'VimdiffxStatusSelected'
          end

          table.insert(lines, row)
        end
      end
    end
  end

  if not any then
    table.insert(lines, { { ' No changes', 'VimdiffxDim' } })
  end

  s.panel:render(lines)
end

---@param s vimdiffx.StatusSession
---@param item vimdiffx.StatusItem
---@return vimdiffx.PaneSide[]
local function sides_of(s, item)
  local e = item.entry --[[@as vimdiffx.StatusEntry]]

  if item.section == 'staged' then
    local new = e.x == 'A' or not s.repo.status.branch.oid
    return { new and { rev = 'EMPTY' } or { rev = 'HEAD', path = e.orig or e.path }, { rev = ':0' } }
  elseif item.section == 'unstaged' then
    return { { rev = ':0' }, e.y == 'D' and { rev = 'EMPTY' } or {} }
  end

  return { { rev = 'EMPTY' }, {} }
end

--- Show a file of the list in the diff panes
---@param s vimdiffx.StatusSession
---@param item vimdiffx.StatusItem
---@param opts {enter: boolean?, jump: boolean?}?
function show(s, item, opts)
  opts = opts or {}

  local panes = s.tab.panes
  local win = vim.api.nvim_get_current_win()

  if item.section == 'conflicts' then
    local ok, merge = pcall(require, 'vimdiffx.views.merge')

    if ok and merge.show then
      merge.show(panes, s.repo, item.path)
    else
      panes:show({
        repo = s.repo,
        path = item.path,
        sides = { { rev = ':2' }, {}, { rev = ':3' } },
        focus = 2,
        data = { status = true },
      })
    end
  else
    panes:show({
      repo = s.repo,
      path = item.path,
      sides = sides_of(s, item),
      jump = opts.jump,
      -- Staged: HEAD | Index (unstage); unstaged and untracked: Index | Working tree (stage, discard)
      data = { status = true, hunks = item.section == 'staged' and 'index' or 'worktree' },
    })
  end

  local spec = panes.spec

  if opts.enter then
    local wins = panes:valid_wins()
    local target = wins[spec and spec.focus or #wins]

    if target then
      vim.api.nvim_set_current_win(target)
    end
  elseif vim.api.nvim_win_is_valid(win) and vim.api.nvim_get_current_win() ~= win then
    vim.api.nvim_set_current_win(win)
  end

  s.shown = { section = item.section, path = item.path, sig = sig(item.entry), spec = spec, data = spec and spec.data }
  render(s)
end

--- Do the panes still show the file the list showed there
---@param s vimdiffx.StatusSession
---@return boolean
local function owns_panes(s)
  local shown = s.shown
  local spec = s.tab.panes.spec

  if not shown or not spec then
    return false
  end

  if spec == shown.spec or (shown.data ~= nil and spec.data == shown.data) then
    return true
  end

  -- The conflict view may redraw itself
  return shown.section == 'conflicts' and spec.path == shown.path and type(spec.data) == 'table' and spec.data.merge == true
end

---@param s vimdiffx.StatusSession
local function on_refresh(s)
  if s.dead then
    return
  end

  if not s.tab:valid() then
    return
  end

  local shown = s.shown

  if shown and not owns_panes(s) then
    s.shown = nil
    shown = nil
  end

  local reshow

  if shown then
    local item = find_file(s, shown.section, shown.path)

    if not item or sig(item.entry) ~= shown.sig then
      if not item then
        for _, section in ipairs(search_order) do
          item = find_file(s, section, shown.path)

          if item then
            break
          end
        end
      end

      if item then
        reshow = item
      else
        s.shown = nil
        s.tab.panes:clear()
      end
    end
  end

  if reshow then
    show(s, reshow, { jump = false })
  else
    render(s)
  end

  for name, view in pairs(s.views) do
    local ok, err = pcall(view.render, view)

    if not ok then
      util.error(('%s view: %s'):format(view_titles[name], tostring(err)))
    end
  end

  update_winbar(s)
end

---@param s vimdiffx.StatusSession
---@param name string
---@return table?
local function get_view(s, name)
  if s.views[name] then
    return s.views[name]
  end

  local ok, view = pcall(function()
    return require(view_modules[name]).new({
      repo = s.repo,
      tab = s.tab,
      actions = s.common_actions,
      keymaps = M.common_keymaps,
      close = M.close,
      switch = function(to)
        switch(s, to)
      end,
    })
  end)

  if not ok then
    util.error(('Cannot open the %s view: %s'):format(view_titles[name], tostring(view)))
    return nil
  end

  s.views[name] = view

  return view
end

--- Show another view in the sidebar
---@param s vimdiffx.StatusSession
---@param name string
function switch(s, name)
  if s.dead or not view_titles[name] then
    return
  end

  local panel = s.panel
  local view

  if name ~= 'changes' then
    view = get_view(s, name)

    if not view then
      return
    end

    panel = view.panel
  end

  s.view = name
  s.tab:set_panel(panel)

  if view then
    view:render()
  else
    render(s)
  end

  update_winbar(s)
end

---@param s vimdiffx.StatusSession
---@param delta integer
local function cycle(s, delta)
  for i, name in ipairs(view_order) do
    if name == s.view then
      switch(s, view_order[(i - 1 + delta) % #view_order + 1])
      return
    end
  end
end

---@param s vimdiffx.StatusSession
---@param item vimdiffx.StatusItem
local function toggle_fold(s, item)
  if item.kind == 'folder' then
    local collapsed = s.collapsed[item.section]
    collapsed[item.folder] = not collapsed[item.folder] or nil
  else
    s.folded[item.section] = not s.folded[item.section] or nil

    if item.kind == 'file' then
      s.panel:select('section:' .. item.section)
    end
  end

  render(s)
end

--- Click / <CR> / l on a line
---@param s vimdiffx.StatusSession
---@param item vimdiffx.StatusItem?
---@param enter boolean
local function activate(s, item, enter)
  if not item then
    return
  end

  if item.kind == 'file' then
    show(s, item, { enter = enter })
  else
    toggle_fold(s, item)
  end
end

--- Next / previous file of the list
---@param s vimdiffx.StatusSession
---@param delta integer
---@param enter boolean
local function step(s, delta, enter)
  local files = {}
  local current

  for lnum, line in ipairs(s.panel.lines) do
    local item = line.item

    if item and item.kind == 'file' then
      table.insert(files, line)

      if s.shown and item.section == s.shown.section and item.path == s.shown.path then
        current = #files
      end
    end
  end

  if #files == 0 then
    return
  end

  local idx

  if current then
    idx = (current - 1 + delta) % #files + 1
  else
    idx = delta > 0 and 1 or #files
  end

  local line = files[idx]
  s.panel:select(line.key)
  show(s, line.item, { enter = enter })
end

--- Run git commands that take path lists (NUL-separated on stdin: no command-line length limit, no pathspec magic)
---@param repo vimdiffx.Repo
---@param steps {[1]: string[], [2]: string[]}[] args and paths
---@param on_done fun()?
local function run_steps(repo, steps, on_done)
  local i = 0

  local function next_step(res)
    if res and not res.ok then
      return
    end

    i = i + 1
    local st = steps[i]

    if not st then
      if on_done then
        on_done()
      end

      return
    end

    local args = vim.list_extend(vim.deepcopy(st[1]), { '--pathspec-from-file=-', '--pathspec-file-nul' })

    repo:exec(args, {
      stdin = table.concat(st[2], '\0'),
      env = { GIT_LITERAL_PATHSPECS = '1' },
      notify = false,
      on_done = next_step,
    })
  end

  next_step()
end

---@param entries vimdiffx.StatusEntry[]
---@param with_orig boolean?
---@return string[]
local function paths_of(entries, with_orig)
  local out = {}

  for _, e in ipairs(entries) do
    table.insert(out, e.path)

    if with_orig and e.orig then
      table.insert(out, e.orig)
    end
  end

  return out
end

---@param repo vimdiffx.Repo
---@param path string
---@return boolean
local function has_markers(repo, path)
  local f = io.open(repo:abs(path), 'rb')

  if not f then
    return false
  end

  local data = '\n' .. (f:read('*a') or '')
  f:close()

  return data:find('\n<<<<<<<[ \r\n]') ~= nil or data:find('\n>>>>>>>[ \r\n]') ~= nil
end

---@param s vimdiffx.StatusSession
---@param sel table<vimdiffx.StatusSection, vimdiffx.StatusEntry[]>
---@return {[1]: string[], [2]: string[]}?
local function stage_step(s, sel)
  local entries = vim.list_extend(vim.list_extend({}, sel.unstaged), sel.untracked)
  local marked = {}

  for _, e in ipairs(sel.conflicts) do
    if has_markers(s.repo, e.path) then
      table.insert(marked, e.path)
    end
  end

  if #marked > 0 then
    local msg = ('%s still %s conflict markers. Mark %s resolved anyway?'):format(
      #marked == 1 and marked[1] or (#marked .. ' files'),
      #marked == 1 and 'has' or 'have',
      #marked == 1 and 'it' or 'them'
    )

    if util.confirm(msg) then
      vim.list_extend(entries, sel.conflicts)
    else
      for _, e in ipairs(sel.conflicts) do
        if not vim.tbl_contains(marked, e.path) then
          table.insert(entries, e)
        end
      end
    end
  else
    vim.list_extend(entries, sel.conflicts)
  end

  if #entries == 0 then
    return nil
  end

  return { { 'add', '-A' }, paths_of(entries) }
end

---@param s vimdiffx.StatusSession
---@param entries vimdiffx.StatusEntry[]
---@return {[1]: string[], [2]: string[]}?
local function unstage_step(s, entries)
  if #entries == 0 then
    return nil
  end

  if not s.repo.status.branch.oid then
    return { { 'rm', '--cached', '-r', '-q' }, paths_of(entries) }
  end

  return { { 'restore', '--staged' }, paths_of(entries, true) }
end

---@param s vimdiffx.StatusSession
---@param items vimdiffx.StatusItem[]
local function stage(s, items)
  local st = stage_step(s, expand(s, items))

  if not st then
    util.warn('Nothing to stage')
    return
  end

  run_steps(s.repo, { st })
end

---@param s vimdiffx.StatusSession
---@param items vimdiffx.StatusItem[]
local function unstage(s, items)
  local st = unstage_step(s, expand(s, items).staged)

  if not st then
    util.warn('Nothing to unstage')
    return
  end

  run_steps(s.repo, { st })
end

---@param s vimdiffx.StatusSession
---@param items vimdiffx.StatusItem[]
local function toggle_stage(s, items)
  local sel = expand(s, items)
  local steps = {}

  -- Unstage first: staging must not be undone by it when a file is in both sections
  local un = unstage_step(s, sel.staged)
  local st = stage_step(s, { unstaged = {}, untracked = sel.untracked, conflicts = sel.conflicts })

  -- Files only in Changes (not also staged) are staged
  local staged_paths = {}

  for _, e in ipairs(sel.staged) do
    staged_paths[e.path] = true
  end

  local only_unstaged = vim.tbl_filter(function(e)
    return not staged_paths[e.path]
  end, sel.unstaged)

  if #only_unstaged > 0 then
    st = st or { { 'add', '-A' }, {} }
    vim.list_extend(st[2], paths_of(only_unstaged))
  end

  table.insert(steps, un)
  table.insert(steps, st)

  if #steps == 0 then
    util.warn('Nothing to stage or unstage')
    return
  end

  run_steps(s.repo, steps)
end

---@param root string
---@param path string repo-relative file
local function delete_file(root, path)
  vim.fn.delete(root .. '/' .. path)

  -- Remove folders the deletion left empty
  local dir = vim.fs.dirname(path)

  while dir and dir ~= '.' and dir ~= '' do
    if vim.fn.delete(root .. '/' .. dir, 'd') ~= 0 then
      break
    end

    dir = vim.fs.dirname(dir)
  end
end

---@param s vimdiffx.StatusSession
---@param items vimdiffx.StatusItem[]
local function discard(s, items)
  local sel = expand(s, items)
  local repo = s.repo
  local has_head = repo.status.branch.oid ~= nil

  if #sel.conflicts > 0 then
    util.warn('Conflicted files are not discarded: resolve them or abort the operation')
  end

  local restore, from_head, remove = {}, {}, {}

  for _, e in ipairs(sel.unstaged) do
    table.insert(restore, e.path)
  end

  -- Discarding a staged change drops it from both the index and the work tree
  for _, e in ipairs(sel.staged) do
    if e.x == 'A' or not has_head then
      table.insert(remove, e.path)
    elseif e.orig and e.x == 'R' then
      table.insert(remove, e.path)
      table.insert(from_head, e.orig)
    else
      table.insert(from_head, e.path)
    end
  end

  local untracked = paths_of(sel.untracked)
  local total = #restore + #from_head + #remove + #untracked

  if total == 0 then
    if #sel.conflicts == 0 then
      util.warn('Nothing to discard')
    end

    return
  end

  local names = {}

  for _, list in ipairs({ restore, from_head, remove, untracked }) do
    vim.list_extend(names, list)
  end

  names = vim.fn.uniq(vim.fn.sort(names))

  local shown = vim.list_slice(names, 1, 8)

  if #names > 8 then
    table.insert(shown, ('… and %d more'):format(#names - 8))
  end

  local what = #untracked > 0 and #untracked == total and 'Delete' or 'Discard changes in'
  local msg = ('%s %s? This cannot be undone.\n\n%s'):format(
    what,
    #names == 1 and names[1] or (#names .. ' files'),
    table.concat(shown, '\n')
  )

  if not util.confirm(msg) then
    return
  end

  for _, path in ipairs(untracked) do
    delete_file(repo.root, path)
  end

  local steps = {}

  if #restore > 0 then
    table.insert(steps, { { 'restore', '--worktree' }, restore })
  end

  if #from_head > 0 then
    table.insert(steps, { { 'restore', '--source=HEAD', '--staged', '--worktree' }, from_head })
  end

  if #remove > 0 then
    table.insert(steps, { { 'rm', '-f', '-q', '-r' }, remove })
  end

  run_steps(repo, steps, function()
    vim.cmd('silent! checktime')
    repo:refresh()
  end)
end

---@param s vimdiffx.StatusSession
local function stage_all(s)
  local status = s.repo.status --[[@as vimdiffx.Status]]
  local st = stage_step(s, { unstaged = status.unstaged, untracked = status.untracked, conflicts = {} })

  if not st then
    util.warn('Nothing to stage')
    return
  end

  run_steps(s.repo, { st })
end

---@param s vimdiffx.StatusSession
local function unstage_all(s)
  local st = unstage_step(s, s.repo.status.staged)

  if not st then
    util.warn('Nothing to unstage')
    return
  end

  run_steps(s.repo, { st })
end

---@param s vimdiffx.StatusSession
---@param items vimdiffx.StatusItem[]
local function ignore(s, items)
  local rules = {}

  for _, item in ipairs(items) do
    if item.section ~= 'untracked' then
      util.warn('Only untracked files can be ignored here')
      return
    end

    if item.kind == 'file' then
      table.insert(rules, '/' .. item.path)
    elseif item.kind == 'folder' then
      table.insert(rules, '/' .. item.folder .. '/')
    else
      vim.list_extend(rules, vim.tbl_map(function(e)
        return '/' .. e.path
      end, s.repo.status.untracked))
    end
  end

  if #rules == 0 then
    return
  end

  local file = s.repo.root .. '/.gitignore'
  local f = io.open(file, 'rb')
  local old = f and f:read('*a') or ''

  if f then
    f:close()
  end

  local out = assert(io.open(file, 'ab'))
  out:write(((old ~= '' and not old:match('\n$')) and '\n' or '') .. table.concat(rules, '\n') .. '\n')
  out:close()

  util.notify('Added to .gitignore: ' .. table.concat(rules, ', '))
  s.repo:refresh()
end

---@param s vimdiffx.StatusSession
---@param items vimdiffx.StatusItem[]
local function copy_path(s, items)
  local paths = {}

  for _, item in ipairs(items) do
    if item.kind ~= 'section' then
      table.insert(paths, item.path or item.folder)
    end
  end

  if #paths == 0 then
    return
  end

  local text = table.concat(paths, '\n')
  vim.fn.setreg('"', text)
  pcall(vim.fn.setreg, '+', text)
  util.notify('Copied ' .. (#paths == 1 and paths[1] or (#paths .. ' paths')))
end

--- Open a file in a normal window of the previous tab
---@param s vimdiffx.StatusSession
---@param item vimdiffx.StatusItem?
local function open_file(s, item)
  if not item or item.kind ~= 'file' then
    return
  end

  local abs = s.repo:abs(item.path)

  if not vim.uv.fs_stat(abs) then
    util.warn(item.path .. ' does not exist in the work tree')
    return
  end

  local current = vim.fn.tabpagenr()
  local target = vim.fn.tabpagenr('#')

  if target == 0 or target == current then
    target = current > 1 and current - 1 or (vim.fn.tabpagenr('$') > 1 and current + 1 or 0)
  end

  if target == 0 then
    vim.cmd('-tabnew')
  else
    vim.cmd(target .. 'tabnext')
  end

  local function normal(win)
    local buf = vim.api.nvim_win_get_buf(win)
    return vim.api.nvim_win_get_config(win).relative == '' and vim.bo[buf].buftype == '' and not vim.wo[win].winfixbuf
  end

  local win = vim.api.nvim_get_current_win()

  if not normal(win) then
    win = nil

    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if normal(w) then
        win = w
        break
      end
    end
  end

  if win then
    vim.api.nvim_set_current_win(win)
    vim.cmd('edit ' .. vim.fn.fnameescape(abs))
  else
    vim.cmd('botright vsplit ' .. vim.fn.fnameescape(abs))
  end
end

---@param s vimdiffx.StatusSession
local function toggle_layout(s)
  local panes = s.tab.panes
  local owned = owns_panes(s)
  panes:toggle_layout()

  if owned then
    s.shown.spec = panes.spec
    s.shown.data = panes.spec and panes.spec.data
  end
end

---@param s vimdiffx.StatusSession
---@return table<string, vimdiffx.PanelAction>
local function common_actions(s)
  return {
    close = { function() M.close() end, desc = 'Close the Git tab' },
    refresh = { function() s.repo:refresh() end, desc = 'Refresh' },
    next_view = { function() cycle(s, 1) end, desc = 'Next view (Changes / Branches / Stashes)' },
    prev_view = { function() cycle(s, -1) end, desc = 'Previous view' },
    log = { function() require('vimdiffx.views.log').open({ repo = s.repo }) end, desc = 'Log' },
  }
end

---@param s vimdiffx.StatusSession
---@return table<string, vimdiffx.PanelAction>
local function changes_actions(s)
  local repo = s.repo

  local function commit(opts)
    require('vimdiffx.actions.commit').commit(repo, opts)
  end

  return vim.tbl_extend('force', s.common_actions, {
    select = { function(ctx) activate(s, ctx.item, false) end, desc = 'Show the diff / fold' },
    focus_diff = { function(ctx) activate(s, ctx.item, true) end, desc = 'Show the diff and go there' },
    open_file = { function(ctx) open_file(s, ctx.item) end, desc = 'Open the file (previous tab)' },
    toggle_fold = {
      function(ctx)
        if ctx.item then
          toggle_fold(s, ctx.item)
        end
      end,
      desc = 'Fold / unfold',
    },
    stage = { function(ctx) stage(s, ctx.items) end, desc = 'Stage (conflicts: mark resolved)' },
    unstage = { function(ctx) unstage(s, ctx.items) end, desc = 'Unstage' },
    toggle_stage = { function(ctx) toggle_stage(s, ctx.items) end, desc = 'Stage / unstage' },
    discard = { function(ctx) discard(s, ctx.items) end, desc = 'Discard changes' },
    stage_all = { function() stage_all(s) end, desc = 'Stage all changes' },
    unstage_all = { function() unstage_all(s) end, desc = 'Unstage all' },
    commit = { function() commit() end, desc = 'Commit' },
    amend = { function() commit({ amend = true }) end, desc = 'Amend the last commit' },
    commit_message = {
      function()
        util.input('Commit message: ', nil, function(msg)
          commit({ message = msg })
        end)
      end,
      desc = 'Commit with a one-line message',
    },
    amend_no_edit = { function() commit({ amend = true, args = { '--no-edit' } }) end, desc = 'Amend without editing the message' },
    push = { function() require('vimdiffx.actions.remote').push(repo) end, desc = 'Push' },
    pull = { function() require('vimdiffx.actions.remote').pull(repo) end, desc = 'Pull' },
    fetch = { function() require('vimdiffx.actions.remote').fetch(repo) end, desc = 'Fetch' },
    ignore = { function(ctx) ignore(s, ctx.items) end, desc = 'Add to .gitignore' },
    copy_path = { function(ctx) copy_path(s, ctx.items) end, desc = 'Copy path' },
    toggle_tree = {
      function()
        s.tree = not s.tree
        render(s)
      end,
      desc = 'Tree / flat list',
    },
    toggle_layout = { function() toggle_layout(s) end, desc = 'Diff side by side / stacked' },
    next_file = { function() step(s, 1, false) end, desc = 'Next file' },
    prev_file = { function() step(s, -1, false) end, desc = 'Previous file' },
  })
end

---@param s vimdiffx.StatusSession
---@param ctx vimdiffx.PanelCtx
---@return vimdiffx.MenuEntry[]
local function changes_menu(s, ctx)
  local panel = ctx.panel
  local entries = {}

  local function add(label, name, disabled)
    table.insert(entries, {
      label = label,
      key = panel:key(name),
      disabled = disabled,
      action = function()
        panel.actions[name][1](ctx)
      end,
    })
  end

  local function sep()
    if #entries > 0 and entries[#entries] ~= '-' then
      table.insert(entries, '-')
    end
  end

  local item = ctx.item

  if item then
    local sel = expand(s, ctx.items)
    local stageable = #sel.unstaged + #sel.untracked
    local all_untracked = true

    for _, it in ipairs(ctx.items) do
      all_untracked = all_untracked and it.section == 'untracked'
    end

    if item.kind == 'file' then
      add('Show diff', 'select')
      add('Show diff and go there', 'focus_diff')
      add('Open file', 'open_file')
    else
      add(s.folded[item.section] and item.kind == 'section' and 'Expand' or 'Fold / unfold', 'toggle_fold')
    end

    sep()

    if stageable > 0 then
      add('Stage', 'stage')
    end

    if #sel.conflicts > 0 then
      add('Mark resolved (stage)', 'stage')
    end

    if #sel.staged > 0 then
      add('Unstage', 'unstage')
    end

    if stageable + #sel.staged > 0 then
      add(#sel.untracked > 0 and #sel.untracked == stageable + #sel.staged and 'Delete' or 'Discard changes', 'discard')
    end

    if all_untracked then
      add('Add to .gitignore', 'ignore')
    end

    if item.kind ~= 'section' then
      add('Copy path', 'copy_path')
    end
  end

  local status = s.repo.status --[[@as vimdiffx.Status]]

  sep()
  add('Stage all changes', 'stage_all', #status.unstaged + #status.untracked == 0)
  add('Unstage all', 'unstage_all', #status.staged == 0)
  sep()
  add('Commit', 'commit')
  add('Commit with message…', 'commit_message')
  add('Amend', 'amend')
  add('Amend without editing', 'amend_no_edit')
  sep()
  add('Push', 'push')
  add('Pull', 'pull')
  add('Fetch', 'fetch')
  add('Log', 'log')

  local state = status.state

  if state and state.kind ~= 'bisect' then
    sep()

    local ops = { { 'Continue ' .. state.kind, 'continue' }, { 'Abort ' .. state.kind, 'abort' } }

    if state.kind == 'rebase' or state.kind == 'cherry-pick' or state.kind == 'revert' then
      table.insert(ops, { 'Skip this commit', 'skip' })
    end

    for _, op in ipairs(ops) do
      table.insert(entries, {
        label = op[1],
        action = function()
          require('vimdiffx.actions.sequencer')[op[2]](s.repo)
        end,
      })
    end
  end

  sep()
  add(s.tree and 'Flat list' or 'Folder tree', 'toggle_tree')
  add('Toggle diff layout', 'toggle_layout')
  add('Refresh', 'refresh')

  return entries
end

---@param s vimdiffx.StatusSession
---@param panes vimdiffx.Panes
---@return vimdiffx.PaneKeymap[]
local function pane_keymaps(s, panes)
  local maps = {}
  local data = panes.spec and panes.spec.data

  if type(data) == 'table' and data.merge then
    local ok, merge = pcall(require, 'vimdiffx.views.merge')

    if ok and merge.keymaps then
      vim.list_extend(maps, merge.keymaps(panes))
    end
  else
    vim.list_extend(maps, require('vimdiffx.actions.hunk').keymaps(panes))
  end

  local function add(name, fn, desc)
    for _, lhs in ipairs(s.panel.keys[name] or {}) do
      table.insert(maps, { 'n', lhs, fn, desc = desc })
    end
  end

  add('close', function() M.close() end, 'Close the Git tab')

  -- Next / previous file walk the Changes list: only for diffs it showed (not a stash's or a branch's files)
  if type(data) == 'table' and (data.status or data.merge) then
    add('next_file', function() step(s, 1, true) end, 'Next file')
    add('prev_file', function() step(s, -1, true) end, 'Previous file')
  end

  add('toggle_layout', function() toggle_layout(s) end, 'Diff side by side / stacked')

  return maps
end

---@param s vimdiffx.StatusSession
local function teardown(s)
  if s.dead then
    return
  end

  s.dead = true

  if s.unsubscribe then
    s.unsubscribe()
  end

  for _, view in pairs(s.views) do
    pcall(view.destroy, view)
  end

  s.panel:destroy()

  if S == s then
    S = nil
    winbar.clear(owner)
  end
end

---@param repo vimdiffx.Repo
---@return vimdiffx.StatusSession
local function create(repo)
  ---@type vimdiffx.StatusSession
  local s = {
    repo = repo,
    view = 'changes',
    views = {},
    folded = {},
    collapsed = { conflicts = {}, staged = {}, unstaged = {}, untracked = {} },
    tree = config.options.status.tree,
  } --[[@as vimdiffx.StatusSession]]

  s.common_actions = common_actions(s)

  s.panel = Panel.new({
    name = 'vimdiffx://git/' .. repo.name,
    filetype = 'vimdiffx-status',
    view = 'status',
    keymaps = vim.tbl_extend('force', M.common_keymaps, M.default_keymaps),
    actions = changes_actions(s),
    on_click = function(ctx)
      activate(s, ctx.item, false)
    end,
    on_double = function(ctx)
      if ctx.item and ctx.item.kind == 'file' then
        show(s, ctx.item, { enter = true })
      end
    end,
    menu = function(ctx)
      return changes_menu(s, ctx)
    end,
  })

  if not repo.status then
    repo:refresh_sync()
  end

  render(s)

  s.tab = layout.open({
    name = 'status',
    panel = s.panel,
    keymaps = function(panes)
      return pane_keymaps(s, panes)
    end,
    placeholder = { '', '  Select a file to see its changes', '', '  g? lists the keys' },
    on_close = function()
      teardown(s)
    end,
  })

  s.unsubscribe = repo:subscribe(function()
    on_refresh(s)
  end)

  update_winbar(s)
  repo:refresh()

  return s
end

--- Select a file (or the first file of a folder) in any section and show it
---@param s vimdiffx.StatusSession
---@param path string
local function reveal(s, path)
  local repo = s.repo

  if vim.fn.isabsolutepath(path) == 1 then
    local rel = repo:rel(path)

    if not rel then
      util.warn(path .. ' is not in ' .. repo.root)
      return
    end

    path = rel
  end

  path = path:gsub('\\', '/'):gsub('/$', '')

  if not repo.status then
    repo:refresh_sync()
  end

  local item

  for _, section in ipairs(search_order) do
    item = find_file(s, section, path)

    if item then
      break
    end
  end

  if not item then
    local prefix = path == '' and '' or (path .. '/')

    for _, section in ipairs(search_order) do
      for _, e in ipairs(repo.status[section]) do
        if e.path:sub(1, #prefix) == prefix then
          item = file_item(section, e)
          break
        end
      end

      if item then
        break
      end
    end
  end

  if not item then
    util.notify(('%s: no changes'):format(path ~= '' and path or repo.name))
    return
  end

  if s.view ~= 'changes' then
    switch(s, 'changes')
  end

  -- Make the row visible
  s.folded[item.section] = nil

  local collapsed = s.collapsed[item.section]
  local dir = vim.fs.dirname(item.path)

  while dir and dir ~= '.' and dir ~= '' do
    for folder in pairs(collapsed) do
      if folder == dir then
        collapsed[folder] = nil
      end
    end

    dir = vim.fs.dirname(dir)
  end

  render(s)
  s.panel:select(item.section .. ':' .. item.path)
  show(s, item)
end

--- Open the Git tab, or focus it (a tab of another repo is rebuilt for this one)
---@param repo vimdiffx.Repo?
---@param view ('changes'|'branches'|'stashes')?
---@param opts {path: string?}?
function M.open(repo, view, opts)
  opts = opts or {}

  if not repo then
    local path = opts.path and vim.fn.isabsolutepath(opts.path) == 1 and opts.path or nil
    repo = require('vimdiffx.repo').get(path)

    if not repo then
      return
    end
  end

  if S and not S.tab:valid() then
    teardown(S)
  end

  if S and S.repo ~= repo then
    local old = S
    old.tab:close()
    teardown(old)
  end

  if S then
    S.tab:focus_sidebar()
  else
    S = create(repo)
  end

  local s = S --[[@as vimdiffx.StatusSession]]

  if view and view ~= s.view then
    switch(s, view)
  end

  if opts.path then
    reveal(s, opts.path)
  end
end

--- Close the Git tab when it is the current tab, else open it
---@param repo vimdiffx.Repo?
function M.toggle(repo)
  local tab = M.tab()

  if tab and layout.current() == tab then
    M.close()
  else
    M.open(repo)
  end
end

function M.close()
  local tab = M.tab()

  if tab then
    tab:close()
  end
end

--- The Git tab, if open
---@return vimdiffx.Tab?
function M.tab()
  if S and not S.dead and S.tab:valid() then
    return S.tab
  end

  return nil
end

return M
