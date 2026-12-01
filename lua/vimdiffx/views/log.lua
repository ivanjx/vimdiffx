-- Commit graph tab: `git log --graph` in a wide sidebar, commit details and file diffs in the panes.
-- File / folder history is the same tab restricted to a path (a single file follows renames).
local Panel = require('vimdiffx.ui.panel')
local config = require('vimdiffx.config')
local filelist = require('vimdiffx.ui.filelist')
local layout = require('vimdiffx.ui.layout')
local util = require('vimdiffx.util')
local winbar = require('vimdiffx.ui.winbar')

local M = {}

M.default_keymaps = {
  select = '<CR>',
  toggle = { '<Tab>', 'za' },
  next_file = '<C-n>',
  prev_file = '<C-p>',
  open = 'o',
  diff_commit = 'dd',
  compare_worktree = 'dw',
  compare = 'dc',
  mark = 'm',
  checkout = 'C',
  branch = 'B',
  tag = 'T',
  cherry_pick = 'cp',
  revert = 'cv',
  reset = 'X',
  rebase = 'ri',
  fixup = 'cf',
  reword = 'cw',
  yank = 'y',
  layout = 'gl',
  close = 'q',
  refresh = 'R',
  all = 'a',
  args = 'F',
}

require('vimdiffx.hl').define({
  VimdiffxLogHead = 'Keyword',
  VimdiffxLogMarked = 'Visual',
})

local SEP = '\31'
local FORMAT = '--format=%x1f%H%x1f%P%x1f%D%x1f%an%x1f%at%x1f%s'

-- Tips of every ref and where HEAD points: the log only needs reloading when this changes
local SIG_ARGS = { 'log', '--no-walk', '--decorate=full', '--format=%H %D', '--all', 'HEAD' }

---@class vimdiffx.LogRef
---@field kind 'head'|'branch'|'remote'|'tag'|'other'
---@field name string
---@field branch string? HEAD: the branch it points to

---@class vimdiffx.LogCommit
---@field sha string
---@field parents string[]
---@field refs vimdiffx.LogRef[]
---@field author string
---@field time integer
---@field subject string
---@field path string? single file history: the file's path in this commit
---@field orig string? single file history: its path in the first parent, when renamed here
---@field status string? single file history: change letter of the file in this commit (nil: untouched)

---@class vimdiffx.LogRow
---@field graph string git's graph prefix
---@field commit vimdiffx.LogCommit? nil for graph-only lines

---@class vimdiffx.LogFile
---@field path string
---@field orig string?
---@field status string
---@field item table?

---@class vimdiffx.LogState
---@field repo vimdiffx.Repo
---@field tab vimdiffx.Tab
---@field panel vimdiffx.Panel
---@field actions table<string, vimdiffx.PanelAction>
---@field args string[] user log arguments
---@field all boolean
---@field path string? history of this path
---@field file boolean path is a single file
---@field count integer commits requested
---@field rows vimdiffx.LogRow[]
---@field commits vimdiffx.LogCommit[]
---@field index table<string, integer> sha -> position in commits
---@field more boolean there may be more commits than loaded
---@field loading boolean
---@field gen integer
---@field error string?
---@field expanded table<string, boolean>
---@field files table<string, vimdiffx.LogFile[]|false> false while loading
---@field waiting table<string, fun()[]>
---@field marked string?
---@field sig string?
---@field first boolean select the first commit after the next load
---@field after string? after loading more: move to the commit following this one
---@field detail integer? commit details buffer
---@field showing table? token of the latest details request
---@field unsubscribe fun()
---@field group integer

---@type vimdiffx.LogState?
local S

local render, load

---@return integer
local function max_count()
  return config.get('log').max_count or 1000
end

---@param s string
---@return vimdiffx.LogRef[]
local function parse_refs(s)
  local refs = {}

  for _, part in ipairs(vim.split(s, ', ', { plain = true, trimempty = true })) do
    local branch = part:match('^HEAD %-> refs/heads/(.+)$')

    if branch or part == 'HEAD' then
      refs[#refs + 1] = { kind = 'head', name = 'HEAD', branch = branch }
    elseif vim.startswith(part, 'tag: refs/tags/') then
      refs[#refs + 1] = { kind = 'tag', name = part:sub(16) }
    elseif vim.startswith(part, 'refs/heads/') then
      refs[#refs + 1] = { kind = 'branch', name = part:sub(12) }
    elseif vim.startswith(part, 'refs/remotes/') then
      refs[#refs + 1] = { kind = 'remote', name = part:sub(14) }
    else
      refs[#refs + 1] = { kind = 'other', name = (part:gsub('^refs/', '')) }
    end
  end

  return refs
end

--- Rows of `git log --graph` output whose commit lines carry SEP-separated fields
---@param out string
---@return vimdiffx.LogRow[] rows
---@return vimdiffx.LogCommit[] commits
local function parse_log(out)
  local rows, commits = {}, {}

  for _, line in ipairs(util.lines(out)) do
    local i = line:find(SEP, 1, true)

    if i then
      local f = vim.split(line:sub(i + 1), SEP, { plain = true })
      local c = {
        sha = f[1],
        parents = vim.split(f[2] or '', ' ', { plain = true, trimempty = true }),
        refs = parse_refs(f[3] or ''),
        author = f[4] or '',
        time = tonumber(f[5]) or 0,
        subject = table.concat(f, SEP, 6),
      }

      commits[#commits + 1] = c
      rows[#rows + 1] = { graph = line:sub(1, i - 1), commit = c }
    elseif line ~= '' then
      rows[#rows + 1] = { graph = line }
    end
  end

  return rows, commits
end

--- `--name-status -z` output (diff-tree, or the part of a log record after the commit)
---@param out string
---@return vimdiffx.LogFile[]
local function parse_name_status(out)
  local tokens = vim.split(out, '\0', { plain = true })
  local entries = {}
  local i = 1

  while i <= #tokens do
    local status = vim.trim(tokens[i])

    if status == '' then
      i = i + 1
    else
      local letter = status:sub(1, 1)

      if (letter == 'R' or letter == 'C') and tokens[i + 2] then
        entries[#entries + 1] = { status = letter, orig = tokens[i + 1], path = tokens[i + 2] }
        i = i + 3
      else
        entries[#entries + 1] = { status = letter, path = tokens[i + 1] or '' }
        i = i + 2
      end
    end
  end

  return entries
end

--- Single file history: the file's path in each commit, from `git log --follow --name-status -z`
---@param s vimdiffx.LogState
---@param out string
local function assign_paths(s, out)
  local found = {}

  for _, chunk in ipairs(vim.split(out, '\30', { plain = true })) do
    local nul = chunk:find('\0', 1, true)

    if nul then
      local entry = parse_name_status(chunk:sub(nul + 1))[1]

      if entry then
        found[chunk:sub(1, nul - 1)] = entry
      end
    end
  end

  -- Newest first: below a rename, older commits know the file by its old name
  local current = s.path

  for _, c in ipairs(s.commits) do
    local entry = found[c.sha]

    if entry then
      c.path, c.orig, c.status = entry.path, entry.orig, entry.status
      current = entry.orig or entry.path
    else
      c.path = current
    end
  end
end

---@param s vimdiffx.LogState
---@return string[]
local function log_args(s)
  local args = { 'log', '--graph', '--date-order', '--decorate=full', FORMAT, '--max-count=' .. s.count }

  if s.file then
    table.insert(args, '--follow')
  end

  if s.all then
    table.insert(args, '--all')
  end

  vim.list_extend(args, s.args)

  if s.path then
    if not vim.tbl_contains(s.args, '--') then
      table.insert(args, '--')
    end

    table.insert(args, s.path)
  end

  return args
end

---@param s vimdiffx.LogState
---@return string[]
local function follow_args(s)
  local args = { 'log', '--follow', '-M', '--name-status', '-z', '--format=%x1e%H', '--max-count=' .. s.count }

  if s.all then
    table.insert(args, '--all')
  end

  vim.list_extend(args, vim.tbl_filter(function(a)
    return a ~= '--'
  end, s.args))
  vim.list_extend(args, { '--', s.path })

  return args
end

-- Rendering

---@param line vimdiffx.PanelLine
---@param graph string
local function add_graph(line, graph)
  local dot = config.options.glyphs.commit

  for i = 1, #graph do
    local ch = graph:sub(i, i)

    if ch == ' ' then
      line[#line + 1] = { ' ' }
    else
      -- git draws a column every 2 cells; edges (/ \ _) take the color of the column they lead to
      line[#line + 1] = { ch == '*' and dot or ch, 'VimdiffxGraph' .. (math.floor(i / 2) % 6 + 1) }
    end
  end
end

--- Graph columns that continue below a commit line, for the file lines under it
---@param graph string
---@param below string graph of the next row
---@return string
local function continuation(graph, below)
  local out = {}

  for i = 1, #graph do
    local ch = graph:sub(i, i)
    local b = below:sub(i, i)
    local linked = (b ~= '' and b ~= ' ') or (i > 1 and below:sub(i - 1, i - 1) == '/') or below:sub(i + 1, i + 1) == '\\'
    out[i] = (ch == '|' or ch == '*') and linked and '|' or ' '
  end

  return table.concat(out)
end

local ref_hl = {
  branch = 'VimdiffxBranch',
  remote = 'VimdiffxRemote',
  tag = 'VimdiffxTag',
  other = 'VimdiffxDim',
}

---@param line vimdiffx.PanelLine
---@param refs vimdiffx.LogRef[]
---@return integer width added
local function add_refs(line, refs)
  if #refs == 0 then
    return 0
  end

  local width = 0

  local function add(text, hl)
    line[#line + 1] = { text, hl }
    width = width + util.width(text)
  end

  add('(', 'VimdiffxDim')

  for i, ref in ipairs(refs) do
    if i > 1 then
      add(', ', 'VimdiffxDim')
    end

    if ref.kind == 'head' then
      add('HEAD', 'VimdiffxLogHead')

      if ref.branch then
        add(' → ', 'VimdiffxDim')
        add(ref.branch, 'VimdiffxBranchCurrent')
      end
    elseif ref.kind == 'tag' then
      add('tag: ', 'VimdiffxDim')
      add(ref.name, 'VimdiffxTag')
    else
      add(ref.name, ref_hl[ref.kind])
    end
  end

  add(') ', 'VimdiffxDim')

  return width
end

---@param s vimdiffx.LogState
---@return integer
local function panel_width(s)
  local win = s.panel:win()

  return win and vim.api.nvim_win_get_width(win) or 80
end

---@param s vimdiffx.LogState
---@param c vimdiffx.LogCommit
local function toggle(s, c)
  if s.expanded[c.sha] then
    s.expanded[c.sha] = nil
    render(s)
  else
    M._expand(s, c)
  end
end

---@param s vimdiffx.LogState
---@param row vimdiffx.LogRow
---@param cols {total: integer, author: integer, date: integer, right: integer}
---@return vimdiffx.PanelLine
local function commit_line(s, row, cols)
  local c = row.commit --[[@as vimdiffx.LogCommit]]
  local glyphs = config.options.glyphs

  local line = {
    {
      (s.expanded[c.sha] and glyphs.fold_open or glyphs.fold_closed) .. ' ',
      'VimdiffxFold',
      click = function()
        toggle(s, c)
      end,
    },
    item = { kind = 'commit', commit = c },
    key = 'c:' .. c.sha,
    hl = s.marked == c.sha and 'VimdiffxLogMarked' or nil,
  }

  add_graph(line, row.graph)

  local hash = util.short(c.sha)
  line[#line + 1] = { hash, 'VimdiffxHash' }
  line[#line + 1] = { ' ' }

  local used = 2 + #row.graph + #hash + 1 + add_refs(line, c.refs)
  local room = math.max(cols.total - used - cols.right, 10)

  if cols.right > 0 then
    line[#line + 1] = { util.fit(c.subject, room), 'VimdiffxSubject' }
  else
    line[#line + 1] = { util.width(c.subject) > room and util.fit(c.subject, room) or c.subject, 'VimdiffxSubject' }
  end

  if cols.author > 0 then
    line[#line + 1] = { '  ' }
    line[#line + 1] = { util.fit(c.author, cols.author), 'VimdiffxAuthor' }
  end

  if cols.date > 0 then
    line[#line + 1] = { ' ' }
    line[#line + 1] = { util.fit(util.reltime(c.time), cols.date), 'VimdiffxDate' }
  end

  return line
end

---@param pre vimdiffx.Segment[]
---@param line vimdiffx.PanelLine
---@return vimdiffx.PanelLine
local function prefixed(pre, line)
  for i = #pre, 1, -1 do
    table.insert(line, 1, pre[i])
  end

  return line
end

---@param s vimdiffx.LogState
---@param c vimdiffx.LogCommit
---@param cont string graph continuation
---@param lines vimdiffx.PanelLine[]
local function file_lines(s, c, cont, lines)
  local pre = { { '  ' } }
  add_graph(pre, cont)

  local files = s.files[c.sha]

  if not files then
    lines[#lines + 1] = prefixed(pre, { { '  Loading…', 'VimdiffxDim' } })
  elseif #files == 0 then
    lines[#lines + 1] = prefixed(pre, { { '  (no changes)', 'VimdiffxDim' } })
  else
    for _, line in ipairs(filelist.render(files, { tree = false, indent = 2, key = 'f:' .. c.sha .. ':' })) do
      lines[#lines + 1] = prefixed(pre, line)
    end
  end
end

---@param s vimdiffx.LogState
local function update_winbar(s)
  local win = s.panel:win()

  if not win then
    return
  end

  winbar.clear('log')

  local title = s.path and ('History: ' .. s.path) or ('Log: ' .. s.repo.name)
  local parts = { winbar.text(' ' .. title .. ' ', 'VimdiffxWinbarLabel') }

  if #s.args > 0 then
    parts[#parts + 1] = winbar.text(table.concat(s.args, ' '), 'VimdiffxDim')
  end

  local function button(label, action, active)
    return winbar.button('log', ' ' .. label .. ' ', function()
      s.actions[action][1](s.panel:ctx())
    end, active and 'VimdiffxButtonActive' or 'VimdiffxButton')
  end

  parts[#parts + 1] = '%='
  parts[#parts + 1] = button('All', 'all', s.all)
  parts[#parts + 1] = button('Args', 'args')
  parts[#parts + 1] = button('Reload', 'refresh')

  vim.wo[win].winbar = table.concat(parts, ' ')
end

---@param s vimdiffx.LogState
render = function(s)
  if not s.panel:valid() then
    return
  end

  local total = panel_width(s)
  local author, date = 0, 0

  for _, c in ipairs(s.commits) do
    author = math.max(author, util.width(c.author))
    date = math.max(date, util.width(util.reltime(c.time)))
  end

  -- Narrow panel: the subject matters more than who and when
  author = total >= 70 and math.min(author, 16) or 0
  date = total >= 45 and date or 0

  local cols = {
    total = total,
    author = author,
    date = date,
    right = (author > 0 and author + 2 or 0) + (date > 0 and date + 1 or 0),
  }

  local lines = {}

  if s.error then
    for _, text in ipairs(util.lines(s.error)) do
      lines[#lines + 1] = { { '  ' .. text, 'VimdiffxError' } }
    end
  elseif #s.rows == 0 then
    lines[1] = { { s.loading and '  Loading…' or '  No commits', 'VimdiffxDim' } }
  end

  for i, row in ipairs(s.rows) do
    if row.commit then
      lines[#lines + 1] = commit_line(s, row, cols)

      if s.expanded[row.commit.sha] then
        local below = s.rows[i + 1] and s.rows[i + 1].graph or ''
        file_lines(s, row.commit, continuation(row.graph, below), lines)
      end
    else
      local line = { { '  ' } }
      add_graph(line, row.graph)
      lines[#lines + 1] = line
    end
  end

  if s.more then
    lines[#lines + 1] = {
      { '  ' },
      {
        '↓ Load more',
        'VimdiffxButton',
        click = function()
          M._load_more(s)
        end,
      },
      item = { kind = 'more' },
      key = 'more',
    }
  end

  s.panel:render(lines)
  update_winbar(s)
end

-- Loading

---@param s vimdiffx.LogState
---@param results table<string, vimdiffx.GitResult>
local function loaded(s, results)
  s.loading = false
  s.sig = results.sig.stdout

  local res = results.log

  if res.ok then
    s.error = nil
    s.rows, s.commits = parse_log(res.stdout)
    s.more = #s.commits >= s.count

    if results.names then
      assign_paths(s, results.names.stdout)
    end
  else
    s.rows, s.commits = {}, {}
    s.more = false
    -- A repository without commits has nothing to show; that is not an error
    s.error = not res.stderr:match('does not have any commits') and vim.trim(res.stderr) or nil
  end

  s.index = {}

  for i, c in ipairs(s.commits) do
    s.index[c.sha] = i
  end

  render(s)

  local win = s.panel:win()

  if s.after then
    local next_commit = s.commits[(s.index[s.after] or #s.commits) + 1]
    local lnum = next_commit and s.panel:find('c:' .. next_commit.sha)
    s.after = nil

    if win and lnum then
      vim.api.nvim_win_set_cursor(win, { lnum, 0 })
    end
  end

  if s.first and s.commits[1] then
    s.first = false

    if s.panel:select('c:' .. s.commits[1].sha) then
      M._select(s, s.panel:item(s.panel:find('c:' .. s.commits[1].sha)), false)
    end
  end
end

---@param s vimdiffx.LogState
load = function(s)
  s.gen = s.gen + 1
  s.loading = true

  local gen = s.gen
  local results = {}
  local pending = 0

  local function run(name, args)
    pending = pending + 1

    s.repo:git_async(args, nil, function(res)
      results[name] = res
      pending = pending - 1

      if pending == 0 and S == s and s.gen == gen then
        loaded(s, results)
      end
    end)
  end

  run('log', log_args(s))
  run('sig', SIG_ARGS)

  if s.file then
    run('names', follow_args(s))
  end

  if #s.rows == 0 then
    render(s)
  end
end

---@param s vimdiffx.LogState
function M._load_more(s)
  if s.loading or not s.more or #s.commits == 0 then
    return
  end

  s.after = s.commits[#s.commits].sha
  s.count = s.count + max_count()
  load(s)
end

--- Show a commit's changed files under it
---@param s vimdiffx.LogState
---@param c vimdiffx.LogCommit
---@param cb fun()? once the files are listed
function M._expand(s, c, cb)
  s.expanded[c.sha] = true

  local files = s.files[c.sha]

  if files then
    render(s)

    if cb then
      cb()
    end

    return
  end

  s.waiting[c.sha] = s.waiting[c.sha] or {}
  table.insert(s.waiting[c.sha], cb)

  if files == false then
    return
  end

  s.files[c.sha] = false
  render(s)

  -- Merges: changes against the first parent
  local args = { 'diff-tree', '-r', '-M', '--name-status', '-z', '--no-commit-id' }

  if c.parents[1] then
    vim.list_extend(args, { c.parents[1], c.sha })
  else
    vim.list_extend(args, { '--root', c.sha })
  end

  if s.path and not s.file then
    vim.list_extend(args, { '--', s.path })
  end

  s.repo:git_async(args, nil, function(res)
    if S ~= s then
      return
    end

    local entries = res.ok and parse_name_status(res.stdout) or {}

    for _, e in ipairs(entries) do
      e.item = { kind = 'file', commit = c, path = e.path, orig = e.orig, status = e.status }
    end

    s.files[c.sha] = entries
    render(s)

    local waiting = s.waiting[c.sha] or {}
    s.waiting[c.sha] = nil

    for _, fn in ipairs(waiting) do
      fn()
    end
  end)
end

-- Showing commits and files in the panes

---@param s vimdiffx.LogState
---@return integer
local function detail_buf(s)
  if not (s.detail and vim.api.nvim_buf_is_valid(s.detail)) then
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = 'hide'
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = 'git'
    vim.bo[buf].modifiable = false
    s.detail = buf
  end

  return s.detail
end

---@param s vimdiffx.LogState
---@param c vimdiffx.LogCommit
---@param path string
---@param orig string?
---@param status string? A / D: that side shows as missing
---@param enter boolean
local function show_file(s, c, path, orig, status, enter)
  s.tab.panes:show({
    repo = s.repo,
    path = path,
    sides = {
      { rev = status ~= 'A' and c.parents[1] or 'EMPTY', path = orig or path },
      { rev = status ~= 'D' and c.sha or 'EMPTY', path = path },
    },
    enter = enter,
    data = { log = c.sha },
  })
end

---@param s vimdiffx.LogState
---@param c vimdiffx.LogCommit
---@param enter boolean
local function show_commit(s, c, enter)
  -- History of one file: the commit's change to that file is what matters
  if s.file and c.path then
    show_file(s, c, c.path, c.orig, c.status, enter)
    return
  end

  local buf = detail_buf(s)
  local token = {}
  s.showing = token

  local width = math.max(80, vim.o.columns - panel_width(s) - 2)
  local args = { 'show', '--stat=' .. width, '--format=fuller', '--diff-merges=first-parent', c.sha, '--' }

  s.repo:git_async(args, nil, function(res)
    if S ~= s or s.showing ~= token or not vim.api.nvim_buf_is_valid(buf) or not s.tab:valid() then
      return
    end

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, util.lines(res.ok and res.stdout or res.stderr))
    vim.bo[buf].modifiable = false

    s.tab.panes:show({
      repo = s.repo,
      sides = { { buf = buf, label = 'Commit ' .. util.short(c.sha) } },
      diff = false,
      enter = enter,
      data = { log = c.sha },
    })
  end)
end

---@param s vimdiffx.LogState
---@param item table?
---@param enter boolean
function M._select(s, item, enter)
  if not item then
    return
  end

  if item.kind == 'commit' then
    show_commit(s, item.commit, enter)
  elseif item.kind == 'file' then
    show_file(s, item.commit, item.path, item.orig, item.status, enter)
  elseif item.kind == 'more' then
    M._load_more(s)
  end
end

--- Next / previous file (single file history: next / previous commit), expanding commits on the way
---@param s vimdiffx.LogState
---@param dir 1|-1
---@param enter boolean
local function step(s, dir, enter)
  local panel = s.panel
  local win = panel:win()

  if not win or S ~= s then
    return
  end

  local want = s.file and 'commit' or 'file'
  local lnum = vim.api.nvim_win_get_cursor(win)[1]
  local here = panel.lines[lnum] and panel.lines[lnum].item

  local function go(l)
    vim.api.nvim_win_set_cursor(win, { l, 0 })
    M._select(s, panel.lines[l].item, enter)
  end

  local function is_file(l)
    local item = panel.lines[l] and panel.lines[l].item
    return item and item.kind == 'file'
  end

  -- From a collapsed commit, its own files come next
  if want == 'file' and dir == 1 and here and here.kind == 'commit' and not s.expanded[here.commit.sha] then
    M._expand(s, here.commit, function()
      step(s, dir, enter)
    end)
    return
  end

  local l = lnum + dir

  while panel.lines[l] do
    local item = panel.lines[l].item

    if item and item.kind == want then
      go(l)
      return
    end

    if want == 'file' and item and item.kind == 'commit' and not s.expanded[item.commit.sha] then
      local c = item.commit

      M._expand(s, c, function()
        local at = vim.api.nvim_win_is_valid(win) and panel:find('c:' .. c.sha)

        if not at then
          return
        end

        local last = at

        while is_file(last + 1) do
          last = last + 1
        end

        if dir == -1 and last > at then
          go(last)
        else
          vim.api.nvim_win_set_cursor(win, { at, 0 })
          step(s, dir, enter)
        end
      end)

      return
    end

    l = l + dir
  end
end

-- Actions

---@param ctx vimdiffx.PanelCtx
---@return vimdiffx.LogCommit[] commits of the selection, top (newest) first
local function selected_commits(ctx)
  local out, seen = {}, {}

  for _, item in ipairs(ctx.items) do
    local c = item.commit

    if c and not seen[c.sha] then
      seen[c.sha] = true
      out[#out + 1] = c
    end
  end

  return out
end

---@param fn fun(c: vimdiffx.LogCommit, ctx: vimdiffx.PanelCtx)
---@return fun(ctx: vimdiffx.PanelCtx)
local function on_commit(fn)
  return function(ctx)
    local c = ctx.item and ctx.item.commit or selected_commits(ctx)[1]

    if c then
      fn(c, ctx)
    end
  end
end

---@param ctx vimdiffx.PanelCtx
---@return string[]
local function shas(ctx)
  return vim.tbl_map(function(c)
    return c.sha
  end, selected_commits(ctx))
end

--- Open a file of the list in a normal editor window (previous tab); files gone from the work tree show at the commit
---@param s vimdiffx.LogState
---@param item table
local function edit_file(s, item)
  local abs = s.repo:abs(item.path)
  local exists = vim.uv.fs_stat(abs) ~= nil
  local buf = not exists and require('vimdiffx.buffers').get(s.repo, item.commit.sha, item.path) or nil

  pcall(vim.cmd, 'tabnext #')

  if vim.api.nvim_get_current_tabpage() == s.tab.tabpage then
    vim.cmd('tabnew')
  end

  if buf then
    vim.api.nvim_set_current_buf(buf)
  else
    vim.cmd('edit ' .. vim.fn.fnameescape(abs))
  end
end

---@param s vimdiffx.LogState
---@param ctx vimdiffx.PanelCtx
local function compare(s, ctx)
  local cs = selected_commits(ctx)
  local old, new

  if #cs >= 2 then
    old, new = cs[#cs].sha, cs[1].sha
  elseif cs[1] and s.marked and s.marked ~= cs[1].sha then
    old, new = s.marked, cs[1].sha

    -- Lower in the list is older
    if (s.index[new] or 0) > (s.index[old] or 0) then
      old, new = new, old
    end
  else
    util.warn(('Select two commits (visual mode), or mark one with %s first'):format(s.panel:key('mark') or 'm'))
    return
  end

  require('vimdiffx.views.diff').open({ old .. '..' .. new }, s.repo)
end

---@param s vimdiffx.LogState
local function edit_args(s)
  vim.ui.input({ prompt = 'git log ', default = table.concat(s.args, ' ') }, function(value)
    if value == nil or S ~= s then
      return
    end

    s.args = vim.split(vim.trim(value), '%s+', { trimempty = true })
    s.count = max_count()
    load(s)
  end)
end

---@param s vimdiffx.LogState
---@return table<string, vimdiffx.PanelAction>
local function make_actions(s)
  local function diff()
    return require('vimdiffx.views.diff')
  end

  local function branch()
    return require('vimdiffx.actions.branch')
  end

  local function sequencer()
    return require('vimdiffx.actions.sequencer')
  end

  local function history()
    return require('vimdiffx.actions.history')
  end

  return {
    select = {
      function(ctx)
        M._select(s, ctx.item, false)
      end,
      desc = 'Show the commit / the file changes',
    },
    toggle = {
      function(ctx)
        local item = ctx.item

        -- On a file line: fold its commit
        if not ctx.visual and item and item.kind == 'file' then
          toggle(s, item.commit)
          s.panel:select('c:' .. item.commit.sha)
          return
        end

        for _, c in ipairs(selected_commits(ctx)) do
          toggle(s, c)
        end
      end,
      desc = 'Expand / collapse changed files',
    },
    next_file = {
      function()
        step(s, 1, false)
      end,
      desc = 'Next file',
    },
    prev_file = {
      function()
        step(s, -1, false)
      end,
      desc = 'Previous file',
    },
    open = {
      function(ctx)
        local item = ctx.item

        if item and item.kind == 'file' then
          edit_file(s, item)
        elseif item and item.kind == 'commit' then
          diff().open_commit(s.repo, item.commit.sha)
        end
      end,
      desc = 'Open the file (previous tab) / the commit in a diff tab',
    },
    diff_commit = {
      on_commit(function(c, ctx)
        local file = ctx.item and ctx.item.kind == 'file' and ctx.item.path or (s.file and c.path) or nil
        diff().open_commit(s.repo, c.sha, file and { path = file } or nil)
      end),
      desc = 'Open the commit in a diff tab',
    },
    compare_worktree = {
      on_commit(function(c)
        diff().open({ c.sha }, s.repo)
      end),
      desc = 'Compare with the working tree',
    },
    compare = {
      function(ctx)
        compare(s, ctx)
      end,
      desc = 'Compare two commits (selection, or marked and current)',
    },
    mark = {
      on_commit(function(c)
        s.marked = s.marked ~= c.sha and c.sha or nil
        render(s)
      end),
      desc = 'Mark / unmark for comparison',
    },
    checkout = {
      on_commit(function(c)
        branch().checkout(s.repo, c.sha)
      end),
      desc = 'Checkout (detached HEAD)',
    },
    branch = {
      on_commit(function(c)
        branch().create(s.repo, nil, c.sha)
      end),
      desc = 'New branch here',
    },
    tag = {
      on_commit(function(c)
        branch().create_tag(s.repo, nil, c.sha)
      end),
      desc = 'New tag here',
    },
    cherry_pick = {
      function(ctx)
        local list = vim.fn.reverse(shas(ctx))

        if #list > 0 then
          sequencer().cherry_pick(s.repo, list)
        end
      end,
      desc = 'Cherry-pick onto the current branch',
    },
    revert = {
      function(ctx)
        local list = shas(ctx)

        if #list > 0 then
          sequencer().revert(s.repo, list)
        end
      end,
      desc = 'Revert',
    },
    reset = {
      on_commit(function(c)
        history().reset(s.repo, c.sha)
      end),
      desc = 'Reset the current branch to here',
    },
    rebase = {
      on_commit(function(c)
        if c.parents[1] then
          sequencer().rebase(s.repo, c.sha .. '^', { interactive = true })
        else
          -- sequencer.rebase asks for an upstream when given none; `--root` stands in for it
          sequencer().rebase(s.repo, '--root', { interactive = true })
        end
      end),
      desc = 'Interactive rebase from here',
    },
    fixup = {
      on_commit(function(c)
        history().fixup(s.repo, c.sha)
      end),
      desc = 'Fix up the staged changes into this commit',
    },
    reword = {
      on_commit(function(c)
        history().reword(s.repo, c.sha)
      end),
      desc = 'Reword the commit message',
    },
    yank = {
      function(ctx)
        local text = table.concat(shas(ctx), ' ')

        if text ~= '' then
          vim.fn.setreg('"', text)
          pcall(vim.fn.setreg, '+', text)
          util.notify('Copied ' .. text)
        end
      end,
      desc = 'Copy the commit hash',
    },
    layout = {
      function()
        s.tab.panes:toggle_layout()
      end,
      desc = 'Toggle side by side / stacked diff',
    },
    close = {
      function()
        s.tab:close()
      end,
      desc = 'Close the tab',
    },
    refresh = {
      function()
        load(s)
      end,
      desc = 'Reload',
    },
    all = {
      function()
        s.all = not s.all
        s.count = max_count()
        load(s)
      end,
      desc = 'Toggle all branches (--all)',
    },
    args = {
      function()
        edit_args(s)
      end,
      desc = 'Edit the git log arguments',
    },
  }
end

---@param s vimdiffx.LogState
---@param ctx vimdiffx.PanelCtx
---@return vimdiffx.MenuEntry[]
local function menu(s, ctx)
  local item = ctx.item

  if not item then
    return {}
  end

  if item.kind == 'more' then
    return { { label = 'Load more', action = function() M._load_more(s) end } }
  end

  local function entry(label, name, disabled)
    return {
      label = label,
      key = s.panel:key(name),
      disabled = disabled,
      action = function()
        s.actions[name][1](ctx)
      end,
    }
  end

  local c = item.commit
  local entries = {}

  if item.kind == 'file' then
    vim.list_extend(entries, {
      entry('Show changes', 'select'),
      entry('Open file', 'open'),
      entry('Open commit at this file in a diff tab', 'diff_commit'),
      '-',
    })
  else
    vim.list_extend(entries, {
      entry('Show commit', 'select'),
      entry(s.expanded[c.sha] and 'Collapse files' or 'Expand files', 'toggle'),
      entry('Open in diff tab', 'diff_commit'),
    })
  end

  local several = #selected_commits(ctx) >= 2
  local marked = s.marked and s.marked ~= c.sha

  vim.list_extend(entries, {
    entry('Compare with working tree', 'compare_worktree'),
    entry(marked and not several and 'Compare with marked commit' or 'Compare selected commits', 'compare', not (several or marked)),
    entry(s.marked == c.sha and 'Unmark' or 'Mark for compare', 'mark'),
    '-',
    entry('Checkout (detached)', 'checkout'),
    entry('New branch here…', 'branch'),
    entry('New tag here…', 'tag'),
    '-',
    entry('Cherry-pick', 'cherry_pick'),
    entry('Revert', 'revert'),
    entry('Reset current branch to here…', 'reset'),
    entry('Interactive rebase from here', 'rebase'),
    entry('Fixup staged changes into this commit', 'fixup'),
    entry('Reword…', 'reword'),
    '-',
    entry('Copy hash', 'yank'),
  })

  return entries
end

--- Refresh when refs or HEAD move (commits, checkouts, fetches, rebases, ...), keeping the cursor on its commit
---@param s vimdiffx.LogState
---@return fun()
local function watch(s)
  return s.repo:subscribe(function()
    if S ~= s or s.sig == nil then
      return
    end

    s.repo:git_async(SIG_ARGS, nil, function(res)
      if S == s and s.sig ~= nil and res.stdout ~= s.sig then
        load(s)
      end
    end)
  end)
end

---@param s vimdiffx.LogState
---@param args string[]
---@param path string?
local function configure(s, args, path)
  s.args = args
  s.path = path
  s.file = path ~= nil and vim.fn.isdirectory(s.repo:abs(path)) == 0
  s.all = false
  s.count = max_count()
  s.rows, s.commits, s.index = {}, {}, {}
  s.more = false
  s.error = nil
  s.expanded, s.files, s.waiting = {}, {}, {}
  s.marked = nil
  s.first = true
  s.after = nil
end

--- Open (or focus) the commit graph tab
---@param opts {args: string[]?, repo: vimdiffx.Repo?, path: string?}?
---@return vimdiffx.Tab?
function M.open(opts)
  opts = opts or {}

  local repo = opts.repo or require('vimdiffx.repo').get()

  if not repo then
    return nil
  end

  local args = opts.args or {}
  local path = opts.path ~= '' and opts.path or nil
  local s = S

  -- The sidebar buffer was wiped from under the tab: start over in a new one
  if s and s.tab:valid() and not s.panel:valid() then
    s.tab:close()
  end

  if s and S == s and s.tab:valid() then
    s.tab:focus_sidebar()

    if s.repo ~= repo or s.path ~= path or not vim.deep_equal(s.args, args) then
      if s.repo ~= repo then
        s.unsubscribe()
        s.repo = repo
        s.sig = nil
        s.unsubscribe = watch(s)
      end

      configure(s, args, path)
      s.tab.panes:clear()
      load(s)
    end

    return s.tab
  end

  s = { repo = repo, gen = 0, loading = false } --[[@as vimdiffx.LogState]]
  configure(s, args, path)
  s.actions = make_actions(s)

  s.panel = Panel.new({
    name = 'vimdiffx://log',
    filetype = 'vimdiffx-log',
    view = 'log',
    keymaps = M.default_keymaps,
    actions = s.actions,
    on_click = function(ctx)
      M._select(s, ctx.item, false)
    end,
    on_double = function(ctx)
      local item = ctx.item

      if item and item.commit then
        s.actions.diff_commit[1](ctx)
      end
    end,
    menu = function(ctx)
      return menu(s, ctx)
    end,
    on_cursor = function(ctx)
      if ctx.item and ctx.item.kind == 'more' then
        M._load_more(s)
      end
    end,
  })

  S = s

  s.tab = layout.open({
    name = 'log',
    panel = s.panel,
    width = config.get('log').width or math.floor(vim.o.columns * 0.55),
    placeholder = { '', '  Select a commit or a file to see its changes' },
    keymaps = function()
      local out = {}

      local function map(name, fn)
        for _, lhs in ipairs(s.panel.keys[name] or {}) do
          out[#out + 1] = { 'n', lhs, fn, desc = s.actions[name].desc }
        end
      end

      map('next_file', function()
        step(s, 1, true)
      end)
      map('prev_file', function()
        step(s, -1, true)
      end)
      map('close', function()
        s.tab:close()
      end)
      map('layout', function()
        s.tab.panes:toggle_layout()
      end)

      return out
    end,
    on_close = function()
      if S == s then
        S = nil
      end

      s.unsubscribe()
      pcall(vim.api.nvim_del_augroup_by_id, s.group)
      winbar.clear('log')
      s.panel:destroy()

      if s.detail and vim.api.nvim_buf_is_valid(s.detail) then
        vim.api.nvim_buf_delete(s.detail, { force = true })
      end
    end,
  })

  s.unsubscribe = watch(s)
  s.group = vim.api.nvim_create_augroup('vimdiffx.log', { clear = true })

  -- The rows are fitted to the panel width
  vim.api.nvim_create_autocmd('WinResized', {
    group = s.group,
    callback = function()
      local win = s.panel:win()

      if win and vim.tbl_contains(vim.v.event.windows or {}, win) then
        render(s)
      end
    end,
  })

  load(s)

  return s.tab
end

--- History of a file or folder in the log tab (nil: the current buffer's file)
---@param path string?
---@param repo vimdiffx.Repo?
---@return vimdiffx.Tab?
function M.history(path, repo)
  local rel

  if not path or path == '' then
    local info = require('vimdiffx.buffers').info(0)

    if info then
      repo = repo or require('vimdiffx.repo').by_root(info.root)
      rel = info.path
    else
      local name = vim.api.nvim_buf_get_name(0)

      if name == '' or vim.bo.buftype ~= '' then
        util.warn('No file to show the history of')
        return nil
      end

      path = name
    end
  end

  if not rel then
    local abs = util.normalize(vim.fn.fnamemodify(path, ':p'))

    -- Paths relative to the repo root work too
    if repo and not vim.uv.fs_stat(abs) and vim.uv.fs_stat(repo:abs(path)) then
      abs = repo:abs(path)
    end

    repo = repo or require('vimdiffx.repo').get(abs)

    if not repo then
      return nil
    end

    if util.is_windows and abs:lower() == repo.root:lower() or abs == repo.root then
      rel = ''
    else
      rel = repo:rel(abs)
    end

    if not rel then
      util.error(('%s is not inside %s'):format(path, repo.root))
      return nil
    end
  end

  return M.open({ repo = repo, path = rel ~= '' and rel or nil })
end

return M
