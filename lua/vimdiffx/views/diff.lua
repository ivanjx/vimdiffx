-- Diff tab (like :DiffviewOpen): the files changed between two revisions in a sidebar, their diff on the right.
-- Also shows the changes of one commit or stash (open_commit) with its message above the file list.
-- Only one diff tab exists at a time: opening another one replaces it.
local config = require('vimdiffx.config')
local filelist = require('vimdiffx.ui.filelist')
local hunk = require('vimdiffx.actions.hunk')
local layout = require('vimdiffx.ui.layout')
local Panel = require('vimdiffx.ui.panel')
local Panes = require('vimdiffx.ui.diffpanes')
local util = require('vimdiffx.util')

local M = {}

M.default_keymaps = {
  select = '<CR>',
  focus = 'l',
  next_file = '<C-n>',
  prev_file = '<C-p>',
  toggle_fold = { '<Tab>', 'za' },
  toggle_tree = 'gf',
  toggle_layout = 'gl',
  swap = 'gs',
  refresh = 'R',
  open_file = 'o',
  copy_path = 'y',
  close = 'q',
}

---@class vimdiffx.DiffArgs
---@field mode 'status'|'rev'|'range' status: index vs work tree and HEAD vs index; rev: left vs work tree (or index); range: left vs right
---@field left string? left revision as typed
---@field right string? right revision as typed (rev mode: ':0' with --cached, nil = work tree)
---@field merge_base boolean range: compare from the merge base of left and right (a...b)
---@field cached boolean
---@field paths string[]
---@field desc string what is compared, for the header

---@class vimdiffx.DiffSide
---@field rev string? resolved: full hash, 'EMPTY', ':0' or nil (work tree)
---@field label string?

---@class vimdiffx.DiffEntry: vimdiffx.FileEntry
---@field key string panel line key (section key .. path)
---@field section string
---@field added integer?
---@field deleted integer?
---@field binary boolean
---@field conflict boolean
---@field sides vimdiffx.PaneSide[]
---@field hunks 'worktree'|'index'? hunk actions that apply to the shown diff

---@class vimdiffx.DiffSection
---@field key string
---@field title string?
---@field left vimdiffx.DiffSide
---@field right vimdiffx.DiffSide
---@field skip_conflicts boolean?
---@field hunks 'worktree'|'index'? the section is Index ↔ Working tree (stage, discard) or HEAD ↔ Index (unstage)
---@field entries vimdiffx.DiffEntry[]

---@class vimdiffx.CommitInfo
---@field hash string
---@field parents string[]
---@field author string
---@field email string
---@field time integer
---@field refs string
---@field subject string
---@field body string

---@type vimdiffx.DiffView?
local current

--- Parse `[rev | a..b | a...b | a b] [--cached|--staged] [-- paths...]`
---@param args string[]
---@return vimdiffx.DiffArgs? parsed
---@return string? err
function M.parse_args(args)
  local out = { mode = 'status', merge_base = false, cached = false, paths = {} }
  local revs = {}

  for i, a in ipairs(args) do
    if a == '--' then
      out.paths = vim.list_slice(args, i + 1)
      break
    elseif a == '--cached' or a == '--staged' then
      out.cached = true
    elseif a:sub(1, 1) == '-' then
      return nil, 'Unknown option: ' .. a
    else
      revs[#revs + 1] = a
    end
  end

  if #revs > 2 then
    return nil, 'Too many revisions (paths go after --): ' .. table.concat(revs, ' ')
  end

  if #revs == 0 then
    if out.cached then
      out.mode, out.left, out.right, out.desc = 'rev', 'HEAD', ':0', 'HEAD ↔ Index'
    else
      out.desc = 'Working tree'
    end

    return out
  end

  local a, b, sep

  if #revs == 2 then
    a, b, sep = revs[1], revs[2], '..'
  else
    a, b = revs[1]:match('^(.-)%.%.%.(.*)$')

    if a then
      sep = '...'
    else
      a, b = revs[1]:match('^(.-)%.%.(.*)$')
      sep = a and '..'
    end
  end

  if not sep then
    out.mode, out.left = 'rev', revs[1]
    out.right = out.cached and ':0' or nil
    out.desc = revs[1] .. ' ↔ ' .. (out.cached and 'Index' or 'Working tree')
    return out
  end

  if out.cached then
    return nil, '--cached takes a single revision'
  end

  out.mode = 'range'
  out.left = a ~= '' and a or 'HEAD'
  out.right = b ~= '' and b or 'HEAD'
  out.merge_base = sep == '...'
  out.desc = out.left .. sep .. out.right

  return out
end

--- Full hash of a commit-ish, nil when it does not name a commit
---@param repo vimdiffx.Repo
---@param rev string
---@return string?
local function verify(repo, rev)
  local res = repo:git({ 'rev-parse', '--verify', '--quiet', rev .. '^{commit}' })
  return res.ok and vim.trim(res.stdout) or nil
end

local empty_trees = {}

---@param repo vimdiffx.Repo
---@return string
local function empty_tree(repo)
  if not empty_trees[repo.root] then
    empty_trees[repo.root] = vim.trim(repo:git({ 'hash-object', '-t', 'tree', '--stdin' }, { stdin = '' }).stdout)
  end

  return empty_trees[repo.root]
end

--- Pathspecs typed relative to the cwd, made relative to the repo root (where git runs)
---@param repo vimdiffx.Repo
---@param paths string[]
---@return string[]
local function rel_paths(repo, paths)
  return vim.tbl_map(function(p)
    if p:sub(1, 1) == ':' then
      return p
    end

    local abs = util.normalize(vim.fn.fnamemodify(p, ':p'))

    if abs == repo.root then
      return '.'
    end

    return repo:rel(abs) or p
  end, paths)
end

--- Parse `git diff --name-status -z`
---@param out string
---@return {status: string, path: string, orig: string?}[]
local function parse_name_status(out)
  local recs = vim.split(out, '\0', { plain = true })
  local list = {}
  local i = 1

  while i <= #recs do
    local letter = recs[i]:sub(1, 1)

    if letter == '' then
      i = i + 1
    elseif letter == 'R' or letter == 'C' then
      list[#list + 1] = { status = letter, orig = recs[i + 1], path = recs[i + 2] }
      i = i + 3
    else
      list[#list + 1] = { status = letter, path = recs[i + 1] }
      i = i + 2
    end
  end

  return list
end

--- Parse `git diff --numstat -z` into counts per (new) path
---@param out string
---@return table<string, {added: integer?, deleted: integer?, binary: boolean}>
local function parse_numstat(out)
  local recs = vim.split(out, '\0', { plain = true })
  local stats = {}
  local i = 1

  while i <= #recs do
    local added, deleted, path = recs[i]:match('^(%S+)\t(%S+)\t(.*)$')

    if added then
      -- Renames: empty path, then the old and new paths as their own records
      if path == '' then
        path = recs[i + 2]
        i = i + 3
      else
        i = i + 1
      end

      stats[path] = { added = tonumber(added), deleted = tonumber(deleted), binary = added == '-' }
    else
      i = i + 1
    end
  end

  return stats
end

--- Files changed from `left` to `right` (left: hash, 'EMPTY' or ':0'; right: hash, ':0' or nil = work tree)
---@param repo vimdiffx.Repo
---@param left string
---@param right string?
---@param paths string[]
---@return {status: string, path: string, orig: string?, added: integer?, deleted: integer?, binary: boolean}[]
local function changed_files(repo, left, right, paths)
  local from = left == 'EMPTY' and empty_tree(repo) or left
  local base

  if left == ':0' then
    base = { 'diff' }
  elseif right == ':0' then
    base = { 'diff', '--cached', from }
  elseif right == nil then
    base = { 'diff', from }
  else
    base = { 'diff', from, right }
  end

  local function run(flag)
    local args = vim.list_extend({}, base)
    vim.list_extend(args, { flag, '-z', '-M', '--no-ext-diff', '--' })
    vim.list_extend(args, paths)

    local res = repo:git(args)

    if not res.ok then
      util.error('git diff failed:\n' .. res.stderr)
    end

    return res.stdout
  end

  local files = parse_name_status(run('--name-status'))
  local stats = parse_numstat(run('--numstat'))
  local seen = {}
  local out = {}

  for _, f in ipairs(files) do
    if not seen[f.path] then
      seen[f.path] = true
      local st = stats[f.path] or {}
      f.added, f.deleted, f.binary = st.added, st.deleted, st.binary or false
      out[#out + 1] = f
    end
  end

  if right == nil and config.options.status.untracked ~= 'no' then
    local args = { 'ls-files', '--others', '--exclude-standard', '-z', '--' }
    vim.list_extend(args, paths)

    for _, path in ipairs(vim.split(repo:git(args).stdout, '\0', { plain = true, trimempty = true })) do
      if not seen[path] then
        out[#out + 1] = { status = '?', path = path, binary = false }
      end
    end
  end

  table.sort(out, function(a, b)
    return a.path < b.path
  end)

  return out
end

local swapped_status = { A = 'D', ['?'] = 'D', D = 'A' }

--- A file row of a section, with the pane sides showing it
---@param f table changed_files() record
---@param sec vimdiffx.DiffSection
---@param swapped boolean
---@return vimdiffx.DiffEntry
local function make_entry(f, sec, swapped)
  local left = { rev = sec.left.rev, path = f.orig or f.path, label = sec.left.label }
  local right = { rev = sec.right.rev, path = f.path, label = sec.right.label }

  if f.status == 'A' or f.status == '?' then
    left = { rev = 'EMPTY', path = f.path }
  elseif f.status == 'D' then
    right = { rev = 'EMPTY', path = f.path }
  end

  local entry = {
    path = f.path,
    orig = f.orig,
    status = f.status,
    added = f.added,
    deleted = f.deleted,
    binary = f.binary,
    conflict = f.status == 'U',
    section = sec.key,
    sides = { left, right },
    hunks = sec.hunks,
  }

  if swapped then
    entry.path, entry.orig = f.orig or f.path, f.orig and f.path or nil
    entry.status = swapped_status[f.status] or f.status
    entry.added, entry.deleted = f.deleted, f.added
    entry.sides = { right, left }
    entry.hunks = nil
  end

  entry.key = sec.key .. entry.path

  return entry
end

---@param text string
---@param width integer
---@return string[]
local function wrap(text, width)
  local out = {}

  for _, para in ipairs(vim.split(text, '\n', { plain = true })) do
    local indent = para:match('^%s*')
    local line = ''

    for word in para:gmatch('%S+') do
      if line == '' then
        line = indent .. word
      elseif util.width(line) + 1 + util.width(word) <= width then
        line = line .. ' ' .. word
      else
        out[#out + 1] = line
        line = indent .. word
      end
    end

    out[#out + 1] = line
  end

  return out
end

---@param text string
local function copy(text)
  vim.fn.setreg('"', text)
  pcall(vim.fn.setreg, '+', text)
  util.notify('Copied ' .. text:gsub('\n', ', '))
end

---@class vimdiffx.DiffView
---@field repo vimdiffx.Repo
---@field args vimdiffx.DiffArgs?
---@field rev string? open_commit: the commit as given
---@field commit vimdiffx.CommitInfo?
---@field sections vimdiffx.DiffSection[]
---@field desc string
---@field swapped boolean
---@field tree boolean
---@field collapsed table<string, table<string, boolean>>
---@field order vimdiffx.DiffEntry[] every file in display order (for next / previous)
---@field current string? key of the file shown
---@field shown string? signature of what the panes show
---@field panel vimdiffx.Panel
---@field tab vimdiffx.Tab
---@field prev_tab integer tab to open files in
local View = {}
View.__index = View

---@param repo vimdiffx.Repo
---@return vimdiffx.DiffView
function View.new(repo)
  local tree = config.options.diff.tree

  if tree == nil then
    tree = config.options.status.tree
  end

  return setmetatable({
    repo = repo,
    sections = {},
    swapped = false,
    tree = tree or false,
    collapsed = {},
    order = {},
  }, View)
end

--- Does the comparison involve the work tree or the index (it changes under us)
---@return boolean
function View:live()
  for _, sec in ipairs(self.sections) do
    if sec.left.rev == nil or sec.left.rev == ':0' or sec.right.rev == nil or sec.right.rev == ':0' then
      return true
    end
  end

  return false
end

--- Turn the arguments into sections with resolved revisions
---@return boolean ok
---@return string? err
function View:resolve()
  local repo = self.repo

  if self.rev then
    local hash = verify(repo, self.rev)

    if not hash then
      return false, 'Not a commit: ' .. self.rev
    end

    local res = repo:git({ 'show', '-s', '--format=%H%x00%P%x00%an%x00%ae%x00%at%x00%D%x00%s%x00%b', hash })

    if not res.ok then
      return false, res.stderr
    end

    local f = vim.split(res.stdout, '\0', { plain = true })
    self.commit = {
      hash = f[1],
      parents = vim.split(f[2], ' ', { trimempty = true }),
      author = f[3],
      email = f[4],
      time = tonumber(f[5]) or 0,
      refs = f[6],
      subject = f[7],
      body = vim.trim(f[8] or ''),
    }

    local parent = self.commit.parents[1]
    self.desc = util.short(hash)
    self.sections = {
      {
        key = '',
        left = { rev = parent or 'EMPTY', label = parent and util.short(parent) or nil },
        right = { rev = hash, label = util.short(hash) },
      },
    }

    return true
  end

  local args = self.args --[[@as vimdiffx.DiffArgs]]
  self.desc = args.desc

  if args.mode == 'status' then
    local head = verify(repo, 'HEAD')

    self.sections = {
      {
        key = 'staged:',
        title = 'Staged',
        left = { rev = head or 'EMPTY', label = head and 'HEAD' or nil },
        right = { rev = ':0' },
        skip_conflicts = true,
        hunks = 'index',
      },
      { key = 'changes:', title = 'Changes', left = { rev = ':0' }, right = { rev = nil }, hunks = 'worktree' },
    }

    return true
  end

  local left = verify(repo, args.left)

  if not left then
    return false, 'Unknown revision: ' .. args.left
  end

  local left_label = args.left

  if args.mode == 'rev' then
    -- Only HEAD ↔ Index is what unstaging reverts to
    local hunks = args.cached and left == verify(repo, 'HEAD') and 'index' or nil
    self.sections = { { key = '', left = { rev = left, label = left_label }, right = { rev = args.right }, hunks = hunks } }
    return true
  end

  local right = verify(repo, args.right)

  if not right then
    return false, 'Unknown revision: ' .. args.right
  end

  if args.merge_base then
    local res = repo:git({ 'merge-base', left, right })

    if not res.ok then
      return false, ('No merge base between %s and %s'):format(args.left, args.right)
    end

    left = vim.trim(res.stdout)
    left_label = 'merge-base ' .. util.short(left)
  end

  self.sections = { { key = '', left = { rev = left, label = left_label }, right = { rev = right, label = args.right } } }

  return true
end

--- Fill the sections' file lists
function View:list()
  local paths = self.args and self.args.paths or {}

  for _, sec in ipairs(self.sections) do
    sec.entries = {}

    for _, f in ipairs(changed_files(self.repo, sec.left.rev, sec.right.rev, paths)) do
      if not (sec.skip_conflicts and f.status == 'U') then
        table.insert(sec.entries, make_entry(f, sec, self.swapped))
      end
    end
  end
end

---@param key string?
---@return vimdiffx.DiffEntry?
function View:entry(key)
  for _, sec in ipairs(self.sections) do
    for _, e in ipairs(sec.entries or {}) do
      if e.key == key then
        return e
      end
    end
  end

  return nil
end

---@return integer
function View:width()
  local win = self.tab and self.tab:valid() and self.tab:sidebar()
  return win and vim.api.nvim_win_get_width(win) or config.options.sidebar.width
end

---@param lines vimdiffx.PanelLine[]
function View:_commit_header(lines)
  local c = self.commit --[[@as vimdiffx.CommitInfo]]
  local width = self:width() - 2

  lines[#lines + 1] = { { c.hash, 'VimdiffxHash' }, item = { hash = c.hash }, key = 'hash' }

  local parents = { { #c.parents > 1 and ' Parents ' or ' Parent  ', 'VimdiffxDim' } }

  if #c.parents == 0 then
    table.insert(parents, { '(root commit)', 'VimdiffxDim' })
  end

  for i, p in ipairs(c.parents) do
    if i > 1 then
      table.insert(parents, { ' ' })
    end

    table.insert(parents, {
      '[' .. util.short(p) .. ']',
      'VimdiffxHash',
      click = function()
        M.open_commit(self.repo, p)
      end,
    })
  end

  parents.item = { hash = c.parents[1], parents = c.parents }
  lines[#lines + 1] = parents
  lines[#lines + 1] = { { ' Author  ', 'VimdiffxDim' }, { ('%s <%s>'):format(c.author, c.email), 'VimdiffxAuthor' } }
  lines[#lines + 1] = {
    { ' Date    ', 'VimdiffxDim' },
    { os.date('%Y-%m-%d %H:%M', c.time) .. ' (' .. util.reltime(c.time) .. ')', 'VimdiffxDate' },
  }

  if c.refs ~= '' then
    for i, l in ipairs(wrap(c.refs, width - 8)) do
      lines[#lines + 1] = { { i == 1 and ' Refs    ' or '         ', 'VimdiffxDim' }, { l, 'VimdiffxBranch' } }
    end
  end

  lines[#lines + 1] = { { '' } }

  for _, l in ipairs(wrap(c.subject, width)) do
    lines[#lines + 1] = { { ' ' .. l, 'VimdiffxHeader' } }
  end

  if c.body ~= '' then
    lines[#lines + 1] = { { '' } }

    for _, l in ipairs(wrap(c.body, width)) do
      lines[#lines + 1] = { { ' ' .. l, 'VimdiffxSubject' } }
    end
  end

  lines[#lines + 1] = { { '' } }
end

---@param lines vimdiffx.PanelLine[]
---@param count integer
function View:_header(lines, count)
  local desc = self.desc

  if self.swapped then
    local sec = self.sections[1]
    desc = #self.sections > 1 and desc .. ' (swapped)'
      or (sec.right.label or Panes.label(sec.right.rev)) .. ' ↔ ' .. (sec.left.label or Panes.label(sec.left.rev))
  end

  lines[#lines + 1] = {
    { ' ' .. desc, 'VimdiffxHeader' },
    { ('  %d file%s'):format(count, count == 1 and '' or 's'), 'VimdiffxCount' },
  }

  if self.args and #self.args.paths > 0 then
    lines[#lines + 1] = { { ' -- ' .. table.concat(self.args.paths, ' '), 'VimdiffxDim' } }
  end

  lines[#lines + 1] = {
    { ' ' },
    { '[Swap]', 'VimdiffxButton', click = function() self:swap() end },
    { ' ' },
    { '[Refresh]', 'VimdiffxButton', click = function() self:refresh() end },
  }
  lines[#lines + 1] = { { '' } }
end

function View:render()
  local lines = {}
  local count = 0

  for _, sec in ipairs(self.sections) do
    count = count + #sec.entries
  end

  if self.commit then
    self:_commit_header(lines)
    lines[#lines + 1] = { { (' %d file%s changed'):format(count, count == 1 and '' or 's'), 'VimdiffxCount' } }
  else
    self:_header(lines, count)
  end

  self.order = {}

  for i, sec in ipairs(self.sections) do
    if sec.title then
      if i > 1 then
        lines[#lines + 1] = { { '' } }
      end

      lines[#lines + 1] = { { ' ' .. sec.title, 'VimdiffxSection' }, { (' (%d)'):format(#sec.entries), 'VimdiffxCount' } }
    end

    if #sec.entries == 0 then
      lines[#lines + 1] = { { sec.title and '   No changes' or ' No changes', 'VimdiffxDim' } }
    end

    self.collapsed[sec.key] = self.collapsed[sec.key] or {}

    local rows = filelist.render(sec.entries, {
      tree = self.tree,
      indent = sec.title and 2 or 1,
      collapsed = self.collapsed[sec.key],
      key = sec.key,
      folder_item = function(folder)
        return { folder = folder, section = sec.key }
      end,
    })

    for _, row in ipairs(rows) do
      local item = row.item

      if item.folder then
        row[2].click = function()
          self:toggle_fold(item)
        end
      elseif item.binary then
        table.insert(row, { ' bin', 'VimdiffxDim' })
      else
        if item.added and item.added > 0 then
          table.insert(row, { ' +' .. item.added, 'VimdiffxAdded' })
        end

        if item.deleted and item.deleted > 0 then
          table.insert(row, { ' -' .. item.deleted, 'VimdiffxDeleted' })
        end
      end

      lines[#lines + 1] = row
    end

    -- Next / previous file go through every file in display order, collapsed folders included
    local all = self.tree and filelist.render(sec.entries, { tree = true, key = sec.key }) or nil

    for _, row in ipairs(all or rows) do
      if row.item.sides then
        self.order[#self.order + 1] = row.item
      end
    end
  end

  self.panel:render(lines)
end

---@param entry vimdiffx.DiffEntry
---@return string
local function signature(entry)
  local parts = { entry.status, tostring(entry.binary) }

  for _, s in ipairs(entry.sides) do
    parts[#parts + 1] = tostring(s.rev) .. ':' .. s.path
  end

  return table.concat(parts, '|')
end

--- Show a file in the panes
---@param entry vimdiffx.DiffEntry
---@param opts {enter: boolean?, focus: integer?, jump: boolean?}?
function View:show(entry, opts)
  opts = opts or {}

  local panes = self.tab.panes
  self.current = entry.key
  self.shown = signature(entry)

  if entry.binary then
    panes:clear({ '', '  Binary file: ' .. entry.path })
    return
  end

  if entry.conflict and entry.sides[2].rev == nil then
    local ok, merge = pcall(require, 'vimdiffx.views.merge')

    if ok and type(merge.show) == 'function' then
      merge.show(panes, self.repo, entry.path)

      if opts.enter and panes.wins[#panes.wins] then
        vim.api.nvim_set_current_win(panes.wins[#panes.wins])
      end

      return
    end

    entry.sides[1] = { rev = ':2', path = entry.path }
  end

  panes:show({
    repo = self.repo,
    path = entry.path,
    sides = entry.sides,
    enter = opts.enter,
    focus = opts.focus,
    jump = opts.jump,
    data = { diff = entry.key, hunks = entry.hunks },
  })
end

--- Show the file of a panel line (and select it)
---@param entry vimdiffx.DiffEntry
---@param opts {enter: boolean?, focus: integer?}?
function View:select(entry, opts)
  -- Open the folders hiding it
  local collapsed = self.collapsed[entry.section] or {}
  local changed = false

  for folder in pairs(collapsed) do
    if entry.path:sub(1, #folder + 1) == folder .. '/' then
      collapsed[folder] = nil
      changed = true
    end
  end

  if changed then
    self:render()
  end

  self.panel:select(entry.key)
  self:show(entry, opts)
end

--- Next (1) or previous (-1) file, wrapping around
---@param step integer
function View:move(step)
  local n = #self.order

  if n == 0 then
    return
  end

  local idx

  for i, e in ipairs(self.order) do
    if e.key == self.current then
      idx = i
      break
    end
  end

  if idx then
    idx = (idx - 1 + step) % n + 1
  else
    idx = step > 0 and 1 or n
  end

  -- From inside the panes: stay on the same side
  local side = self.tab.panes:side_of()
  self:select(self.order[idx], { enter = side ~= nil, focus = side })
end

---@param item {folder: string, section: string}
function View:toggle_fold(item)
  local collapsed = self.collapsed[item.section]
  collapsed[item.folder] = not collapsed[item.folder] or nil
  self:render()
end

--- Relist the files; the panes follow when what they show changed
function View:reload()
  local ok, err = self:resolve()

  if not ok then
    util.warn(err or 'Could not refresh the diff')
    return
  end

  self:list()
  self:render()

  if not self.current then
    return
  end

  local entry = self:entry(self.current)

  -- Staged / unstaged entirely: follow the file to the other section
  if not entry then
    local path = self.current:gsub('^[^:]*:', '')

    for _, sec in ipairs(self.sections) do
      entry = entry or self:entry(sec.key .. path)
    end
  end

  if not entry then
    self.current, self.shown = nil, nil
    self.tab.panes:clear({ '', '  Select a file to see its changes' })
  elseif signature(entry) ~= self.shown then
    self.panel:select(entry.key)
    self:show(entry, { jump = false })
  end
end

function View:refresh()
  if self:live() then
    self.repo:refresh()
  else
    self:reload()
  end
end

function View:swap()
  local old = self:entry(self.current)
  self.swapped = not self.swapped

  local ok, err = self:resolve()

  if not ok then
    util.warn(err or 'Could not swap')
    return
  end

  self:list()
  self:render()

  if not old then
    return
  end

  -- The swapped row of a rename has the other path
  local entry = self:entry(old.section .. (old.orig or old.path))

  if entry then
    self.panel:select(entry.key)
    self:show(entry, { jump = false })
  end
end

---@param items any[]
function View:open_files(items)
  local paths = {}

  for _, item in ipairs(items) do
    if item.sides then
      local abs = self.repo:abs(item.path)

      if vim.uv.fs_stat(abs) then
        paths[#paths + 1] = abs
      else
        util.warn(item.path .. ' is not in the work tree')
      end
    end
  end

  if #paths == 0 then
    return
  end

  if self.prev_tab and vim.api.nvim_tabpage_is_valid(self.prev_tab) and self.prev_tab ~= self.tab.tabpage then
    vim.api.nvim_set_current_tabpage(self.prev_tab)
  else
    vim.cmd('tabnew')
  end

  -- A normal editor window of that tab
  local function normal(win)
    local buf = vim.api.nvim_win_get_buf(win)
    return vim.api.nvim_win_get_config(win).relative == '' and vim.bo[buf].buftype == ''
  end

  if not normal(vim.api.nvim_get_current_win()) then
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if normal(win) then
        vim.api.nvim_set_current_win(win)
        break
      end
    end
  end

  for _, path in ipairs(paths) do
    vim.cmd.edit(vim.fn.fnameescape(path))
  end
end

---@param ctx vimdiffx.PanelCtx
function View:copy(ctx)
  local item = ctx.item

  if item and item.hash and not item.sides then
    copy(item.hash)
    return
  end

  local paths = {}

  for _, it in ipairs(ctx.items) do
    if it.sides then
      paths[#paths + 1] = it.path
    end
  end

  if #paths > 0 then
    copy(table.concat(paths, '\n'))
  end
end

---@return table<string, vimdiffx.PanelAction>
function View:actions()
  return {
    select = {
      function(ctx)
        if ctx.item and ctx.item.folder then
          self:toggle_fold(ctx.item)
        elseif ctx.item and ctx.item.sides then
          self:select(ctx.item)
        end
      end,
      desc = 'Show the diff',
    },
    focus = {
      function(ctx)
        if ctx.item and ctx.item.folder then
          self:toggle_fold(ctx.item)
        elseif ctx.item and ctx.item.sides then
          self:select(ctx.item, { enter = true })
        end
      end,
      desc = 'Show the diff and go to it',
    },
    next_file = { function() self:move(1) end, desc = 'Next file' },
    prev_file = { function() self:move(-1) end, desc = 'Previous file' },
    toggle_fold = {
      function(ctx)
        if ctx.item and ctx.item.folder then
          self:toggle_fold(ctx.item)
        end
      end,
      desc = 'Fold / unfold folder',
    },
    toggle_tree = {
      function()
        self.tree = not self.tree
        self:render()
      end,
      desc = 'Tree / flat list',
    },
    toggle_layout = { function() self.tab.panes:toggle_layout() end, desc = 'Side by side / stacked' },
    swap = { function() self:swap() end, desc = 'Swap sides' },
    refresh = { function() self:refresh() end, desc = 'Refresh' },
    open_file = { function(ctx) self:open_files(ctx.items) end, desc = 'Open file' },
    copy_path = { function(ctx) self:copy(ctx) end, desc = 'Copy path (hash on the commit line)' },
    close = { function() self.tab:close() end, desc = 'Close tab' },
  }
end

---@param ctx vimdiffx.PanelCtx
---@return vimdiffx.MenuEntry[]
function View:menu(ctx)
  local panel = self.panel
  local item = ctx.item
  local file = item and item.sides
  local entries = {}

  local function add(label, action, disabled)
    entries[#entries + 1] = {
      label = label,
      key = panel:key(action),
      disabled = disabled,
      action = function()
        panel.actions[action][1](ctx)
      end,
    }
  end

  if item and item.folder then
    add('Fold / unfold folder', 'toggle_fold')
  else
    add('Show diff', 'select', not file)
    add('Show diff and go to it', 'focus', not file)
    add('Open file', 'open_file', not file)
    add('Copy path', 'copy_path', not file)
  end

  if self.commit then
    entries[#entries + 1] = '-'

    if item and item.hash and not file then
      add('Copy hash', 'copy_path')
    end

    for _, p in ipairs(self.commit.parents) do
      entries[#entries + 1] = {
        label = 'Open parent ' .. util.short(p),
        action = function()
          M.open_commit(self.repo, p)
        end,
      }
    end
  end

  entries[#entries + 1] = '-'
  add('Next file', 'next_file')
  add('Previous file', 'prev_file')
  add(self.tree and 'Flat list' or 'Tree list', 'toggle_tree')
  add('Toggle layout', 'toggle_layout')
  add('Swap sides', 'swap')
  add('Refresh', 'refresh')
  entries[#entries + 1] = '-'
  add('Close tab', 'close')

  return entries
end

---@param panes vimdiffx.Panes
---@return vimdiffx.PaneKeymap[]
function View:pane_keymaps(panes)
  local maps = {}

  for _, spec in ipairs({ { 'next_file', 1, 'Next file' }, { 'prev_file', -1, 'Previous file' } }) do
    for _, lhs in ipairs(self.panel.keys[spec[1]] or {}) do
      maps[#maps + 1] = { 'n', lhs, function() self:move(spec[2]) end, desc = spec[3] }
    end
  end

  local data = panes.spec and panes.spec.data

  if type(data) == 'table' and data.merge then
    local ok, merge = pcall(require, 'vimdiffx.views.merge')

    if ok and merge.keymaps then
      vim.list_extend(maps, merge.keymaps(panes))
    end
  else
    vim.list_extend(maps, hunk.keymaps(panes))
  end

  return maps
end

--- Open the tab (replacing any other diff tab) and show the first file (or `path`)
---@param path string?
function View:start(path)
  local old = layout.find('diff')

  if old then
    old:close()
  end

  self.prev_tab = vim.api.nvim_get_current_tabpage()

  self.panel = Panel.new({
    name = 'vimdiffx://diff',
    filetype = 'vimdiffx-diff',
    view = 'diff',
    keymaps = M.default_keymaps,
    actions = self:actions(),
    on_click = function(ctx)
      if ctx.item and ctx.item.folder then
        self:toggle_fold(ctx.item)
      elseif ctx.item and ctx.item.sides then
        self:show(ctx.item)
      end
    end,
    on_double = function(ctx)
      if ctx.item and ctx.item.sides then
        self:show(ctx.item, { enter = true })
      end
    end,
    menu = function(ctx)
      return self:menu(ctx)
    end,
  })

  local unsubscribe

  self.tab = layout.open({
    name = 'diff',
    panel = self.panel,
    keymaps = function(panes)
      return self:pane_keymaps(panes)
    end,
    on_close = function()
      if unsubscribe then
        unsubscribe()
      end

      pcall(vim.api.nvim_del_augroup_by_name, 'vimdiffx.diff.' .. self.panel.buf)
      self.panel:destroy()

      if current == self then
        current = nil
      end
    end,
  })

  current = self

  if self:live() then
    unsubscribe = self.repo:subscribe(function()
      if self.tab:valid() then
        self:reload()
      end
    end)
  end

  -- The commit message is wrapped to the sidebar width
  if self.commit then
    local width = self:width()

    vim.api.nvim_create_autocmd('WinResized', {
      group = vim.api.nvim_create_augroup('vimdiffx.diff.' .. self.panel.buf, { clear = true }),
      callback = function()
        if self.tab:valid() and self:width() ~= width then
          width = self:width()
          self:render()
        end
      end,
    })
  end

  self:render()

  local first = self.order[1]

  if path then
    for _, e in ipairs(self.order) do
      if e.path == path or e.orig == path then
        first = e
        break
      end
    end
  end

  if first then
    self:select(first)
  end
end

--- Diff tab like :DiffviewOpen: `[rev | a..b | a...b] [--cached|--staged] [-- paths]`
---@param args string[]?
---@param repo vimdiffx.Repo?
---@return vimdiffx.DiffView?
function M.open(args, repo)
  repo = repo or require('vimdiffx.repo').get()

  if not repo then
    return nil
  end

  local parsed, err = M.parse_args(args or {})

  if not parsed then
    util.error(err --[[@as string]])
    return nil
  end

  parsed.paths = rel_paths(repo, parsed.paths)

  local view = View.new(repo)
  view.args = parsed

  local ok, why = view:resolve()

  if not ok then
    util.error(why --[[@as string]])
    return nil
  end

  view:list()
  view:start()

  return view
end

--- Changes of one commit (or stash) against its first parent, its message above the files
---@param repo vimdiffx.Repo?
---@param rev string
---@param opts {path: string?}?
---@return vimdiffx.DiffView?
function M.open_commit(repo, rev, opts)
  repo = repo or require('vimdiffx.repo').get()

  if not repo then
    return nil
  end

  local view = View.new(repo)
  view.rev = rev

  local ok, why = view:resolve()

  if not ok then
    util.error(why --[[@as string]])
    return nil
  end

  -- Keep the commit when the name moves (HEAD, stash@{0})
  view.rev = view.commit.hash
  view:list()
  view:start(opts and opts.path)

  return view
end

--- The open diff view, if any
---@return vimdiffx.DiffView?
function M.current()
  if current and current.tab:valid() then
    return current
  end

  return nil
end

return M
