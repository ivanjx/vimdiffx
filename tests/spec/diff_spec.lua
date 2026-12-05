local h = require('helpers')
local diff = require('vimdiffx.views.diff')

--- Rows of every section: '[Section ]<status> <path>[ <- orig]'
local function rows(view)
  local out = {}

  for _, sec in ipairs(view.sections) do
    for _, e in ipairs(sec.entries) do
      out[#out + 1] = (sec.title and (sec.title .. ' ') or '') .. e.status .. ' ' .. e.path .. (e.orig and (' <- ' .. e.orig) or '')
    end
  end

  return out
end

local function text(view)
  return table.concat(vim.api.nvim_buf_get_lines(view.panel.buf, 0, -1, false), '\n')
end

local function entry(view, path)
  for _, e in ipairs(view.order) do
    if e.path == path then
      return e
    end
  end
end

local function lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

--- main: README, a.txt, dir/b.txt, then m.txt. feature (from before m.txt): a.txt changed, dir/b.txt renamed to dir/c.txt
local function branches()
  local t = h.repo()
  t.write('a.txt', 'a\n')
  t.write('dir/b.txt', 'line 1\nline 2\nline 3\nline 4\nline 5\n')
  t.git('add', '.')
  t.git('commit', '-q', '-m', 'base')
  t.git('checkout', '-q', '-b', 'feature')
  t.write('a.txt', 'a changed\n')
  t.git('mv', 'dir/b.txt', 'dir/c.txt')
  t.git('commit', '-q', '-am', 'feature work', '-m', 'A body line that explains the change.')
  t.git('checkout', '-q', 'main')
  t.write('m.txt', 'main only\n')
  t.git('add', '.')
  t.git('commit', '-q', '-m', 'main work')

  return t
end

local function rev(t, name)
  return vim.trim(t.git('rev-parse', name))
end

describe('diff args', function()
  it('parses every form', function()
    local base = { merge_base = false, cached = false, paths = {} }
    local function with(extra)
      return vim.tbl_extend('force', base, extra)
    end

    h.eq(with({ mode = 'status', desc = 'Working tree' }), diff.parse_args({}))
    h.eq(with({ mode = 'rev', left = 'HEAD~1', desc = 'HEAD~1 ↔ Working tree' }), diff.parse_args({ 'HEAD~1' }))
    h.eq(with({ mode = 'rev', left = 'main', right = ':0', cached = true, desc = 'main ↔ Index' }), diff.parse_args({ 'main', '--cached' }))
    h.eq(with({ mode = 'rev', left = 'HEAD', right = ':0', cached = true, desc = 'HEAD ↔ Index' }), diff.parse_args({ '--staged' }))
    h.eq(with({ mode = 'range', left = 'a', right = 'b', desc = 'a..b' }), diff.parse_args({ 'a..b' }))
    h.eq(with({ mode = 'range', left = 'a', right = 'b', merge_base = true, desc = 'a...b' }), diff.parse_args({ 'a...b' }))
    h.eq(with({ mode = 'range', left = 'HEAD', right = 'b', desc = 'HEAD..b' }), diff.parse_args({ '..b' }))
    h.eq(with({ mode = 'range', left = 'a', right = 'HEAD', merge_base = true, desc = 'a...HEAD' }), diff.parse_args({ 'a...' }))
    h.eq(with({ mode = 'range', left = 'a', right = 'b', desc = 'a..b' }), diff.parse_args({ 'a', 'b' }))
    h.eq(with({ mode = 'range', left = 'a', right = 'b', desc = 'a..b', paths = { 'x', '-y' } }), diff.parse_args({ 'a..b', '--', 'x', '-y' }))
    h.eq(with({ mode = 'status', desc = 'Working tree', paths = { 'src' } }), diff.parse_args({ '--', 'src' }))

    for _, bad in ipairs({ { '--bogus' }, { 'a..b', '--cached' }, { 'a', 'b', 'c' } }) do
      local parsed, err = diff.parse_args(bad)
      h.eq(nil, parsed)
      h.truthy(type(err) == 'string', 'error message for ' .. table.concat(bad, ' '))
    end
  end)
end)

describe('diff files', function()
  it('lists a..b with renames and deletions', function()
    local t = branches()
    local view = assert(diff.open({ 'main..feature' }, t.repo()))

    h.eq({ 'M a.txt', 'R dir/c.txt <- dir/b.txt', 'D m.txt' }, rows(view))
    h.truthy(text(view):find('main..feature  3 files', 1, true), text(view))
    h.truthy(text(view):find('[Swap]', 1, true) and text(view):find('[Refresh]', 1, true))
    h.truthy(text(view):find('+1 -1', 1, true), 'counts on the a.txt row')
  end)

  it('lists a...b from the merge base', function()
    local t = branches()
    local view = assert(diff.open({ 'main...feature' }, t.repo()))

    h.eq({ 'M a.txt', 'R dir/c.txt <- dir/b.txt' }, rows(view))
    h.truthy(text(view):find('main...feature  2 files', 1, true), text(view))
  end)

  it('lists a revision against the work tree, untracked files included', function()
    local t = branches()
    t.write('README.md', 'changed\n')
    t.write('new.txt', 'new\n')

    local view = assert(diff.open({ 'HEAD~1' }, t.repo()))
    h.eq({ 'M README.md', 'A m.txt', '? new.txt' }, rows(view))
  end)

  it('lists a revision against the index with --cached', function()
    local t = branches()
    t.write('README.md', 'staged\n')
    t.git('add', 'README.md')
    t.write('a.txt', 'unstaged\n')
    t.write('new.txt', 'untracked\n')

    local view = assert(diff.open({ 'HEAD', '--cached' }, t.repo()))
    h.eq({ 'M README.md' }, rows(view))
  end)

  it('lists staged and unstaged changes without arguments, and follows the repo', function()
    local t = branches()
    t.write('README.md', 'staged\n')
    t.git('add', 'README.md')
    t.write('a.txt', 'unstaged\n')
    t.write('new.txt', 'untracked\n')

    local repo = t.repo()
    local view = assert(diff.open({}, repo))
    h.eq({ 'Staged M README.md', 'Changes M a.txt', 'Changes ? new.txt' }, rows(view))

    t.git('add', 'a.txt')
    repo:refresh()
    h.wait(function()
      return vim.deep_equal(rows(view), { 'Staged M README.md', 'Staged M a.txt', 'Changes ? new.txt' })
    end, 5000, 'a.txt moved to Staged')
  end)

  it('restricts the list to paths relative to the cwd', function()
    local t = branches()
    vim.cmd.cd(t.dir .. '/dir')

    local view = assert(diff.open({ 'main..feature', '--', '.' }, t.repo()))
    h.eq({ 'R dir/c.txt <- dir/b.txt' }, rows(view))
    vim.cmd.cd('-')
  end)

  it('refuses unknown revisions and keeps a single diff tab', function()
    local t = branches()
    local repo = t.repo()

    h.eq(nil, diff.open({ 'nope..main' }, repo))
    h.eq(1, #vim.api.nvim_list_tabpages())

    diff.open({ 'main..feature' }, repo)
    diff.open({ 'main...feature' }, repo)

    local count = 0

    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      if vim.t[tab].vimdiffx == 'diff' then
        count = count + 1
      end
    end

    h.eq(1, count)
    h.eq('main...feature', diff.current().desc)
  end)
end)

describe('diff panes', function()
  it('shows the right revisions for renames, deletions and the work tree', function()
    local t = branches()
    local main, feature = rev(t, 'main'), rev(t, 'feature')
    local view = assert(diff.open({ 'main..feature' }, t.repo()))
    local panes = view.tab.panes

    -- The first file is shown on open
    h.eq('a.txt', panes.spec.path)
    h.eq({ { 'a' }, { 'a changed' } }, { lines(panes.bufs[1]), lines(panes.bufs[2]) })

    view:select(entry(view, 'dir/c.txt'))
    h.eq({ main, 'dir/b.txt' }, { panes.spec.sides[1].rev, panes.spec.sides[1].path })
    h.eq({ feature, 'dir/c.txt' }, { panes.spec.sides[2].rev, panes.spec.sides[2].path })
    h.eq('line 1', lines(panes.bufs[2])[1])

    view:select(entry(view, 'm.txt'))
    h.eq({ { 'main only' }, 'EMPTY' }, { lines(panes.bufs[1]), panes.spec.sides[2].rev })

    view:swap()
    h.eq({ 'M a.txt', 'R dir/b.txt <- dir/c.txt', 'A m.txt' }, rows(view))
    h.eq({ 'EMPTY', main }, { panes.spec.sides[1].rev, panes.spec.sides[2].rev })
  end)

  it('shows the index against the real work tree file', function()
    local t = branches()
    t.write('a.txt', 'edited\n')

    local view = assert(diff.open({}, t.repo()))
    local panes = view.tab.panes

    h.eq('a.txt', panes.spec.path)
    h.eq(':0', panes.spec.sides[1].rev)
    h.eq(nil, panes.spec.sides[2].rev)
    h.eq(t.dir .. '/a.txt', require('vimdiffx.util').normalize(vim.api.nvim_buf_get_name(panes.bufs[2])))
    h.eq(true, vim.bo[panes.bufs[2]].modifiable)
  end)

  it('moves to the next file with <C-n> from inside a pane', function()
    local t = branches()
    local c = h.child()

    c.lua([[
      vim.cmd.cd(...)
      local view = require('vimdiffx.views.diff').open({ 'main..feature' })
      vim.api.nvim_set_current_win(view.tab.panes.wins[2])
    ]], t.dir)

    local path = "require('vimdiffx.views.diff').current().tab.panes.spec.path"
    c.wait(path .. " == 'a.txt'")
    c.input('<C-n>')
    c.wait(path .. " == 'dir/c.txt'", 3000, 'next file')
    h.eq(2, c.lua("return require('vimdiffx.views.diff').current().tab.panes:side_of()"))

    c.input('<C-n>')
    c.wait(path .. " == 'm.txt'", 3000, 'third file')
    c.input('<C-p>')
    c.wait(path .. " == 'dir/c.txt'", 3000, 'previous file')
    c.stop()
  end)

  it('binds hunk keys only for Index ↔ Working tree and HEAD ↔ Index', function()
    local t = branches()
    t.write('a.txt', 'edited\n')
    t.write('README.md', 'staged\n')
    t.git('add', 'README.md')
    local repo = t.repo()

    -- { stage, discard, unstage } keys present in the panes
    local function keys(view)
      local found = {}

      for _, m in ipairs(view.tab.panes._maps) do
        found[m.lhs] = true
      end

      return { found['<leader>hs'] or false, found['<leader>hr'] or false, found['<leader>hu'] or false }
    end

    local view = assert(diff.open({}, repo))
    view:select(entry(view, 'a.txt'))
    h.eq({ true, true, false }, keys(view), 'Index | Working tree')
    view:select(entry(view, 'README.md'))
    h.eq({ false, false, true }, keys(view), 'HEAD | Index')
    view:swap()
    h.eq({ false, false, false }, keys(view), 'swapped sides')

    view = assert(diff.open({ 'HEAD', '--cached' }, repo))
    h.eq({ false, false, true }, keys(view), 'HEAD --cached')

    -- Unstaging reverts to HEAD, not to the revision shown
    view = assert(diff.open({ 'HEAD~1', '--cached' }, repo))
    h.eq({ false, false, false }, keys(view), 'HEAD~1 --cached')

    -- An added file shows nothing | Working tree, yet staging would act on Index | Working tree
    view = assert(diff.open({ 'HEAD~1' }, repo))
    view:select(entry(view, 'm.txt'))
    h.eq('EMPTY', view.tab.panes.spec.sides[1].rev)
    h.eq({ false, false, false }, keys(view), 'HEAD~1 against the work tree')
  end)
end)

describe('diff commit', function()
  it('shows the root commit against nothing', function()
    local t = h.repo()
    local view = assert(diff.open_commit(t.repo(), 'HEAD'))

    h.eq({ 'A README.md' }, rows(view))
    h.truthy(text(view):find('(root commit)', 1, true), text(view))
    h.truthy(text(view):find(' initial', 1, true))
    h.eq('EMPTY', view.tab.panes.spec.sides[1].rev)
  end)

  it('shows a commit with its parent, author and message', function()
    local t = branches()
    local feature = rev(t, 'feature')
    local view = assert(diff.open_commit(t.repo(), 'feature', { path = 'dir/c.txt' }))
    local header = text(view)

    h.eq({ 'M a.txt', 'R dir/c.txt <- dir/b.txt' }, rows(view))
    h.truthy(header:find(feature, 1, true), 'full hash')
    h.truthy(header:find('[' .. rev(t, 'feature~1'):sub(1, 8) .. ']', 1, true), 'parent')
    h.truthy(header:find('Test <test@example.com>', 1, true), 'author')
    h.truthy(header:find(' feature work', 1, true), 'subject')
    h.truthy(header:find('A body line that explains', 1, true), 'body')
    h.truthy(header:find('feature', 1, true), 'refs')
    h.eq('dir/c.txt', view.tab.panes.spec.path)
  end)

  it('shows a merge commit against its first parent', function()
    local t = branches()
    t.git('merge', '-q', '--no-ff', 'feature', '-m', 'merge feature')

    local view = assert(diff.open_commit(t.repo(), 'HEAD'))
    local header = text(view)

    h.eq({ 'M a.txt', 'R dir/c.txt <- dir/b.txt' }, rows(view))
    h.truthy(header:find('Parents [' .. rev(t, 'HEAD^1'):sub(1, 8) .. '] [' .. rev(t, 'HEAD^2'):sub(1, 8) .. ']', 1, true), header)
    h.truthy(header:find(' merge feature', 1, true))
  end)

  it('shows a stash', function()
    local t = h.repo()
    t.write('README.md', 'stashed\n')
    t.git('stash', '-q')

    local view = assert(diff.open_commit(t.repo(), 'stash@{0}'))
    h.eq({ 'M README.md' }, rows(view))
  end)
end)

describe('diff line numbers', function()
  local function reset_gutter()
    vim.wo.number = false
    vim.wo.relativenumber = false
    vim.wo.signcolumn = 'auto'
    vim.wo.statuscolumn = ''
  end

  it('keeps line numbers enabled when set globally or locally', function()
    local t = branches()
    local origin = vim.api.nvim_get_current_win()

    -- Local-only number/relativenumber while global scope is false
    vim.wo[origin].number = false
    vim.wo[origin].relativenumber = false
    vim.wo[origin][0].number = true
    vim.wo[origin][0].relativenumber = true

    local view = assert(diff.open({ 'main..feature' }, t.repo()))

    h.eq(false, vim.wo[view.tab:sidebar()].number)
    h.eq(false, vim.wo[view.tab:sidebar()].relativenumber)

    for _, win in ipairs(view.tab.panes.wins) do
      h.eq(true, vim.wo[win].number)
      h.eq(true, vim.wo[win].relativenumber)
    end

    -- Survives clear -> show and recreating closed panes even if sidebar global scope was clobbered
    vim.api.nvim_win_call(view.tab:sidebar(), function()
      vim.wo.number = false
      vim.wo.relativenumber = false
    end)

    view.tab.panes:clear()
    h.eq(false, vim.wo[view.tab.panes.wins[1]].number)

    for _, win in ipairs(view.tab.panes:valid_wins()) do
      vim.api.nvim_win_close(win, true)
    end

    view:select(entry(view, 'a.txt'))

    for _, win in ipairs(view.tab.panes.wins) do
      h.eq(true, vim.wo[win].number)
      h.eq(true, vim.wo[win].relativenumber)
    end

    view.tab:close()
    reset_gutter()
  end)

  it('inherits line numbers from an editor window when opened from a non-file sidebar', function()
    local t = branches()
    local editor = vim.api.nvim_get_current_win()
    vim.wo[editor].number = true
    vim.wo[editor].relativenumber = true
    vim.wo[editor].signcolumn = 'yes'

    local sb_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[sb_buf].buftype = 'nofile'
    local sb_win = vim.api.nvim_open_win(sb_buf, true, { split = 'left', win = editor, width = 30 })
    vim.wo[sb_win].number = false
    vim.wo[sb_win].relativenumber = false
    vim.wo[sb_win].signcolumn = 'no'

    local view = assert(diff.open({ 'main..feature' }, t.repo()))

    for _, win in ipairs(view.tab.panes.wins) do
      h.eq(true, vim.wo[win].number)
      h.eq(true, vim.wo[win].relativenumber)
      h.eq('yes', vim.wo[win].signcolumn)
    end

    -- Sidebar in Tab 1 stayed untouched
    h.eq(false, vim.wo[sb_win].number)
    h.eq('no', vim.wo[sb_win].signcolumn)

    view.tab:close()
    vim.api.nvim_win_close(sb_win, true)
    reset_gutter()
  end)

  it('keeps line numbers off when disabled in the editor', function()
    local t = branches()
    reset_gutter()

    local view = assert(diff.open({ 'main..feature' }, t.repo()))

    for _, win in ipairs(view.tab.panes.wins) do
      h.eq(false, vim.wo[win].number)
      h.eq(false, vim.wo[win].relativenumber)
    end

    view.tab:close()
  end)
end)
