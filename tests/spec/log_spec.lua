local h = require('helpers')

---@param t TestRepo
local function merge_repo(t)
  t.git('checkout', '-q', '-b', 'feat')
  t.write('feat.txt', 'feat\n')
  t.git('add', '.')
  t.git('commit', '-q', '-m', 'feature work')
  t.git('checkout', '-q', 'main')
  t.write('main.txt', 'main\n')
  t.git('add', '.')
  t.git('commit', '-q', '-m', 'main work')
  t.git('merge', '-q', '--no-ff', 'feat', '-m', 'merge feat')
  t.git('tag', 'v1')
end

--- Open the log and wait until its commits are listed
---@return vimdiffx.Tab
local function open_log(opts)
  local log = require('vimdiffx.views.log')
  local tab = assert(log.open(opts))

  h.wait(function()
    for _, line in ipairs(tab.panel.lines) do
      if line.item and line.item.kind == 'commit' then
        return true
      end
    end
  end, 5000, 'log loaded')

  return tab
end

---@param tab vimdiffx.Tab
---@return string[]
local function text(tab)
  return vim.api.nvim_buf_get_lines(tab.panel.buf, 0, -1, false)
end

---@param tab vimdiffx.Tab
---@param subject string
---@return integer lnum
local function commit_lnum(tab, subject)
  for i, line in ipairs(tab.panel.lines) do
    if line.item and line.item.kind == 'commit' and line.item.commit.subject == subject then
      return i
    end
  end

  error('no commit ' .. subject)
end

---@param tab vimdiffx.Tab
---@param action string
---@param lnum integer
local function run(tab, action, lnum)
  vim.api.nvim_win_set_cursor(tab.panel:win(), { lnum, 0 })
  tab.panel.actions[action][1](tab.panel:ctx(lnum))
end

describe('log', function()
  it('renders the graph of a merge with refs and subjects', function()
    local t = h.repo()
    merge_repo(t)

    local tab = open_log({ repo = t.repo() })
    local lines = text(tab)

    h.eq('log', vim.t.vimdiffx)

    -- Commit rows: fold glyph, graph, hash, refs, subject; graph-only rows between them
    local merge = lines[commit_lnum(tab, 'merge feat')]
    h.truthy(merge:match('^▸ ●%s+%x+ %(HEAD → main, tag: v1%) merge feat'), merge)

    local feature = lines[commit_lnum(tab, 'feature work')]
    h.truthy(feature:match('^▸ | ● %x+ %(feat%) feature work') or feature:match('^▸ ● | %x+ %(feat%) feature work'), feature)
    h.truthy(lines[commit_lnum(tab, 'merge feat') + 1]:match('^  |\\'), 'merge edge row')
    h.truthy(lines[commit_lnum(tab, 'initial')]:match('^▸ ● %x+ initial'), 'root row')

    local subjects = {}

    for _, line in ipairs(tab.panel.lines) do
      if line.item and line.item.kind == 'commit' then
        subjects[#subjects + 1] = line.item.commit.subject
      end
    end

    h.eq(4, #subjects)
    h.eq('merge feat', subjects[1])
    h.eq('initial', subjects[4])

    -- Columns get their own colors
    local marks = vim.api.nvim_buf_get_extmarks(tab.panel.buf, -1, { commit_lnum(tab, 'feature work') - 1, 0 }, { commit_lnum(tab, 'feature work') - 1, -1 }, { details = true })
    local groups = {}

    for _, m in ipairs(marks) do
      groups[m[4].hl_group or ''] = true
    end

    h.truthy(groups.VimdiffxGraph1 and groups.VimdiffxGraph2, vim.inspect(groups))
    h.truthy(groups.VimdiffxBranch and groups.VimdiffxHash, vim.inspect(groups))

    -- Reopening reuses the tab
    require('vimdiffx.views.log').open({ repo = t.repo() })
    h.eq(2, #vim.api.nvim_list_tabpages())

    -- A new commit (refs moved) reloads the graph, the cursor staying on its commit
    vim.api.nvim_win_set_cursor(tab.panel:win(), { commit_lnum(tab, 'main work'), 0 })
    t.write('later.txt', 'x\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'later')
    t.repo():refresh()
    h.wait(function()
      return pcall(commit_lnum, tab, 'later')
    end, 5000, 'reloaded')
    h.eq('main work', tab.panel:item().commit.subject)
  end)

  it('expands a commit into its files and shows a file as rev^ vs rev', function()
    local t = h.repo()
    merge_repo(t)
    t.write('README.md', 'hello\nworld\n')
    t.write('new.txt', 'new\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'two files')

    local repo = t.repo()
    local tab = open_log({ repo = repo })
    local lnum = commit_lnum(tab, 'two files')

    run(tab, 'toggle', lnum)
    h.wait(function()
      local next_line = tab.panel.lines[lnum + 1]
      return next_line and next_line.item and next_line.item.kind == 'file'
    end, 5000, 'files listed')

    local files = {}

    for i = lnum + 1, lnum + 2 do
      local item = tab.panel.lines[i].item
      files[#files + 1] = item.status .. ' ' .. item.path
    end

    table.sort(files)
    h.eq({ 'A new.txt', 'M README.md' }, files)

    -- The merge lists its changes against the first parent
    local merge = commit_lnum(tab, 'merge feat')
    run(tab, 'toggle', merge)
    h.wait(function()
      local next_line = tab.panel.lines[merge + 1]
      return next_line and next_line.item and next_line.item.kind == 'file'
    end, 5000, 'merge files listed')
    h.eq('feat.txt', tab.panel.lines[merge + 1].item.path)

    local readme = lnum + 1

    while tab.panel.lines[readme].item.path ~= 'README.md' do
      readme = readme + 1
    end

    run(tab, 'select', readme)

    local spec = tab.panes.spec
    local head = vim.trim(t.git('rev-parse', 'HEAD'))
    h.eq(vim.trim(t.git('rev-parse', 'HEAD^')), spec.sides[1].rev)
    h.eq(head, spec.sides[2].rev)
    h.eq({ 'hello' }, vim.api.nvim_buf_get_lines(tab.panes.bufs[1], 0, -1, false))
    h.eq({ 'hello', 'world' }, vim.api.nvim_buf_get_lines(tab.panes.bufs[2], 0, -1, false))
    h.truthy(vim.wo[tab.panes.wins[1]].diff)

    -- A commit row shows its details, git show style
    run(tab, 'select', commit_lnum(tab, 'two files'))
    h.wait(function()
      return tab.panes.spec and tab.panes.spec.diff == false
    end, 5000, 'details shown')
    local details = table.concat(vim.api.nvim_buf_get_lines(tab.panes.bufs[1], 0, -1, false), '\n')
    h.truthy(details:find('commit ' .. head, 1, true) and details:find('CommitDate:', 1, true), details)
    h.eq('git', vim.bo[tab.panes.bufs[1]].filetype)
  end)

  it('follows a renamed file through its history', function()
    local t = h.repo()
    t.write('old.txt', 'one\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'add old')
    t.write('old.txt', 'one\ntwo\n')
    t.git('commit', '-q', '-am', 'edit old')
    t.git('mv', 'old.txt', 'new.txt')
    t.git('commit', '-q', '-m', 'rename')
    t.write('new.txt', 'one\ntwo\nthree\n')
    t.git('commit', '-q', '-am', 'edit new')

    local repo = t.repo()
    local tab = open_log({ repo = repo })
    tab = assert(require('vimdiffx.views.log').history(repo:abs('new.txt'), repo))

    h.wait(function()
      return pcall(commit_lnum, tab, 'add old')
    end, 5000, 'history loaded')

    local subjects = {}

    for _, line in ipairs(tab.panel.lines) do
      if line.item and line.item.kind == 'commit' then
        subjects[#subjects + 1] = line.item.commit.subject
      end
    end

    h.eq({ 'edit new', 'rename', 'edit old', 'add old' }, subjects)

    run(tab, 'select', commit_lnum(tab, 'rename'))
    h.eq('old.txt', tab.panes.spec.sides[1].path)
    h.eq('new.txt', tab.panes.spec.sides[2].path)

    run(tab, 'select', commit_lnum(tab, 'edit old'))
    h.eq('old.txt', tab.panes.spec.sides[2].path)
    h.eq({ 'one', 'two' }, vim.api.nvim_buf_get_lines(tab.panes.bufs[2], 0, -1, false))

    run(tab, 'select', commit_lnum(tab, 'add old'))
    h.eq('EMPTY', tab.panes.spec.sides[1].rev)
  end)

  it('expands with a click on the fold glyph and loads more commits', function()
    local t = h.repo()

    for i = 1, 4 do
      t.write('f.txt', i .. '\n')
      t.git('add', '.')
      t.git('commit', '-q', '-m', 'commit ' .. i)
    end

    local c = h.child()
    c.lua([[
      require('vimdiffx.config').options.log.max_count = 2
      vim.cmd.cd(...)
      _G.log = require('vimdiffx.views.log')
      _G.tab = _G.log.open()
    ]], t.dir)
    c.wait('#_G.tab.panel.lines == 3', 5000, 'two commits and Load more')
    h.eq('↓ Load more', c.lua('return vim.trim(vim.api.nvim_buf_get_lines(_G.tab.panel.buf, 2, 3, false)[1])'))

    -- Fold glyph of the first row
    local pos = c.lua([[
      local win = _G.tab.panel:win()
      return vim.fn.screenpos(win, 1, 1)
    ]])
    c.click(pos.row - 1, pos.col - 1)
    c.wait('not not (_G.tab.panel.lines[2].item and _G.tab.panel.lines[2].item.kind == "file")', 5000, 'files after click')
    h.eq('f.txt', c.lua('return _G.tab.panel.lines[2].item.path'))

    -- Reaching the last row loads the next page
    c.input('G')
    c.wait('#vim.tbl_filter(function(l) return l.item and l.item.kind == "commit" end, _G.tab.panel.lines) == 4', 5000, 'more loaded')
    h.eq('commit 2', c.lua('return _G.tab.panel:item().commit.subject'))
    c.stop()
  end)
end)

describe('history actions', function()
  local util = require('vimdiffx.util')
  local confirm = util.confirm

  local function stub_confirm(answer)
    util.confirm = function()
      return answer
    end
  end

  it('resets soft, mixed and hard', function()
    local t = h.repo()
    t.write('README.md', 'second\n')
    t.git('commit', '-q', '-am', 'second')
    t.write('README.md', 'third\n')
    t.git('commit', '-q', '-am', 'third')

    local repo = t.repo()
    local history = require('vimdiffx.actions.history')
    local first = vim.trim(t.git('rev-parse', 'HEAD~2'))
    local second = vim.trim(t.git('rev-parse', 'HEAD~1'))

    local function head()
      return vim.trim(t.git('rev-parse', 'HEAD'))
    end

    history.reset(repo, second, 'soft')
    h.wait(function() return head() == second end, 5000, 'soft reset')
    h.eq('third\n', t.git('show', ':README.md'))
    h.eq('third\n', t.read('README.md'))

    history.reset(repo, first, 'mixed')
    h.wait(function() return head() == first end, 5000, 'mixed reset')
    h.eq('hello\n', t.git('show', ':README.md'))
    h.eq('third\n', t.read('README.md'))

    stub_confirm(false)
    history.reset(repo, second, 'hard')
    vim.wait(300)
    h.eq(first, head())

    stub_confirm(true)
    history.reset(repo, second, 'hard')
    h.wait(function() return head() == second end, 5000, 'hard reset')
    h.eq('second\n', t.read('README.md'))
    h.eq('', t.git('status', '--porcelain'))
    util.confirm = confirm
  end)

  it('fixes staged changes up into an older commit', function()
    local t = h.repo()
    t.write('a.txt', 'a\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'add a')
    t.write('b.txt', 'b\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'add b')

    t.write('a.txt', 'a fixed\n')
    t.git('add', 'a.txt')
    t.write('b.txt', 'b unstaged\n')

    local repo = t.repo()
    local target = vim.trim(t.git('rev-parse', 'HEAD~1'))

    stub_confirm(true)
    require('vimdiffx.actions.history').fixup(repo, target)

    h.wait(function()
      return t.git('log', '--format=%s') == 'add b\nadd a\ninitial\n'
        and t.git('show', 'HEAD~1:a.txt') == 'a fixed\n'
        and not vim.uv.fs_stat(repo.gitdir .. '/rebase-merge')
    end, 10000, 'fixup folded')
    util.confirm = confirm

    h.eq('a fixed\n', t.git('show', 'HEAD~1:a.txt'))
    h.eq('a fixed\n', t.git('show', 'HEAD:a.txt'))
    h.eq('b\n', t.git('show', 'HEAD:b.txt'))

    -- The unstaged change survived the rebase (autostash)
    h.eq('b unstaged\n', t.read('b.txt'))
  end)

  it('rewords an older commit through the editor', function()
    local t = h.repo()
    t.write('a.txt', 'a\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'add a')
    t.write('b.txt', 'b\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'add b')

    local repo = t.repo()
    require('vimdiffx.actions.history').reword(repo, vim.trim(t.git('rev-parse', 'HEAD~1')))

    local buf
    h.wait(function()
      buf = vim.bo.filetype == 'gitcommit' and vim.api.nvim_get_current_buf() or nil
      return buf
    end, 10000, 'editor opened')

    -- The amend! commit message: its first line names the target, the rest becomes the new message
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    h.eq('amend! add a', lines[1])
    vim.api.nvim_buf_set_lines(buf, 2, 3, false, { 'add a, reworded' })
    vim.cmd('stopinsert')
    vim.api.nvim_buf_call(buf, function() vim.cmd('write | bwipeout') end)

    h.wait(function()
      return t.git('log', '--format=%s') == 'add b\nadd a, reworded\ninitial\n' and not vim.uv.fs_stat(repo.gitdir .. '/rebase-merge')
    end, 10000, 'reworded')
    h.eq('b\n', t.git('show', 'HEAD:b.txt'))
  end)
end)
