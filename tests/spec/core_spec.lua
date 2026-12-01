local h = require('helpers')

describe('status', function()
  it('parses branch, staged, unstaged, untracked, renames and conflicts', function()
    local out = table.concat({
      '# branch.oid 1234567890abcdef1234567890abcdef12345678',
      '# branch.head main',
      '# branch.upstream origin/main',
      '# branch.ab +2 -1',
      '# stash 3',
      '1 M. N... 100644 100644 100644 aaa bbb staged file.txt',
      '1 .M N... 100644 100644 100644 aaa bbb dir/unstaged.txt',
      '2 R. N... 100644 100644 100644 aaa bbb R100 new name.txt',
      'old name.txt',
      'u UU N... 100644 100644 100644 100644 a b c conflict.txt',
      '? new.txt',
      '',
    }, '\0')

    local status = require('vimdiffx.repo').parse_status(out)

    h.eq({ oid = '1234567890abcdef1234567890abcdef12345678', head = 'main', detached = false, upstream = 'origin/main', ahead = 2, behind = 1 }, status.branch)
    h.eq(3, status.stash_count)
    h.eq({ 'new name.txt', 'staged file.txt' }, vim.tbl_map(function(e) return e.path end, status.staged))
    h.eq('old name.txt', status.by_path['new name.txt'].orig)
    h.eq({ 'dir/unstaged.txt' }, vim.tbl_map(function(e) return e.path end, status.unstaged))
    h.eq({ 'new.txt' }, vim.tbl_map(function(e) return e.path end, status.untracked))
    h.eq('UU', status.conflicts[1].conflict)
  end)

  it('reads a real repository and its merge state', function()
    local t = h.repo()
    t.write('README.md', 'changed\n')
    t.write('new.txt', 'x\n')

    local repo = t.repo()
    local status = repo:refresh_sync()

    h.eq('main', status.branch.head)
    h.eq('README.md', status.unstaged[1].path)
    h.eq('new.txt', status.untracked[1].path)
    h.eq(nil, status.state)
  end)

  it('notifies subscribers after an async refresh', function()
    local t = h.repo()
    local repo = t.repo()
    local calls = 0
    local unsubscribe = repo:subscribe(function()
      calls = calls + 1
    end)

    repo:refresh()
    h.wait(function() return calls == 1 end)
    unsubscribe()
  end)
end)

describe('buffers', function()
  it('detects CRLF and the final newline', function()
    local b = require('vimdiffx.buffers')

    h.eq({ lines = { 'a', 'b' }, dos = true, eol = true, missing = false, binary = false }, b.parse('a\r\nb\r\n'))
    h.eq({ lines = { 'a', 'b' }, dos = false, eol = false, missing = false, binary = false }, b.parse('a\nb'))
    h.eq('a\r\nb\r\n', b.serialize(b.parse('a\r\nb\r\n')))
  end)

  it('shows revisions and stages index buffer writes', function()
    local t = h.repo()
    local repo = t.repo()
    local buffers = require('vimdiffx.buffers')

    local head = buffers.get(repo, 'HEAD', 'README.md')
    h.eq({ 'hello' }, vim.api.nvim_buf_get_lines(head, 0, -1, false))
    h.eq(false, vim.bo[head].modifiable)

    local index = buffers.get(repo, ':0', 'README.md')
    vim.api.nvim_set_current_buf(index)
    vim.api.nvim_buf_set_lines(index, 0, -1, false, { 'staged text' })
    vim.cmd('write')

    h.eq('staged text\n', t.git('show', ':README.md'))
    h.eq('hello\n', t.read('README.md'))
  end)
end)

describe('hunks', function()
  local hunks = require('vimdiffx.hunks')

  it('applies and reverts whole and partial hunks', function()
    local old = { 'a', 'b', 'c', 'd' }
    local new = { 'a', 'B', 'c', 'd', 'e', 'f' }
    local hs = hunks.diff(old, new)

    h.eq(2, #hs)
    h.eq(new, hunks.apply(old, new, hs))
    h.eq({ 'a', 'B', 'c', 'd' }, hunks.apply(old, new, hs, { 2, 2 }))
    h.eq({ 'a', 'b', 'c', 'd', 'e' }, hunks.apply(old, new, hs, { 5, 5, partial = true }))
    h.eq(old, hunks.revert(old, new, hs))
    h.eq({ 'a', 'B', 'c', 'd' }, hunks.revert(old, new, hs, { 5, 6 }))
    h.eq({ 'a', 'B', 'c', 'd', 'e' }, hunks.revert(old, new, hs, { 6, 6, partial = true }))
  end)

  it('selects deletions from the lines around them', function()
    local old = { 'a', 'b', 'c' }
    local new = { 'a', 'c' }
    local hs = hunks.diff(old, new)

    h.eq('all', hunks.selection(hs[1], { 1, 1 }, 'new'))
    h.eq('all', hunks.selection(hs[1], { 2, 2 }, 'new'))
    h.eq(old, hunks.revert(old, new, hs, { 2, 2 }))
  end)

  it('stages, unstages and discards in a repository', function()
    local t = h.repo()
    t.write('f.txt', '1\n2\n3\n4\n5\n6\n7\n8\n9\n')
    t.git('add', 'f.txt')
    t.git('commit', '-q', '-m', 'f')
    t.write('f.txt', 'one\n2\n3\n4\n5\n6\n7\n8\nnine\n')

    local repo = t.repo()
    h.truthy(hunks.stage(repo, 'f.txt', { 1, 1 }))
    h.eq('one\n2\n3\n4\n5\n6\n7\n8\n9\n', t.git('show', ':f.txt'))

    h.truthy(hunks.unstage(repo, 'f.txt', { 1, 1 }))
    h.eq('1\n2\n3\n4\n5\n6\n7\n8\n9\n', t.git('show', ':f.txt'))

    h.truthy(hunks.discard(repo, 'f.txt', { 9, 9 }))
    h.eq('one\n2\n3\n4\n5\n6\n7\n8\n9\n', t.read('f.txt'))
  end)

  it('keeps CRLF in the index and stages new files', function()
    local t = h.repo()
    t.write('crlf.txt', 'a\r\nb\r\n')
    t.git('add', 'crlf.txt')
    t.git('commit', '-q', '-m', 'crlf')
    t.write('crlf.txt', 'a\r\nB\r\n')
    t.write('new.txt', 'x\ny\n')

    local repo = t.repo()
    h.truthy(hunks.stage(repo, 'crlf.txt'))
    h.eq('a\r\nB\r\n', t.git('show', ':crlf.txt'))

    h.truthy(hunks.stage(repo, 'new.txt', { 1, 1, partial = true }))
    h.eq('x\n', t.git('show', ':new.txt'))
  end)
end)

describe('panel', function()
  it('maps lines to items and keeps the cursor on its item', function()
    local Panel = require('vimdiffx.ui.panel')
    local picked

    local panel = Panel.new({
      name = 'vimdiffx://test-panel',
      filetype = 'vimdiffx-test',
      view = 'test',
      keymaps = { pick = '<CR>' },
      actions = {
        pick = { function(ctx) picked = ctx.items end, desc = 'Pick' },
      },
    })

    panel:show(vim.api.nvim_get_current_win())
    panel:render({ { { 'header', 'Title' } }, { { 'a' }, item = 'a' }, { { 'b' }, item = 'b' } })
    vim.api.nvim_win_set_cursor(0, { 3, 0 })

    panel:render({ { { 'header' } }, { { 'new' }, item = 'new' }, { { 'a' }, item = 'a' }, { { 'b' }, item = 'b' } })
    h.eq(4, vim.api.nvim_win_get_cursor(0)[1])

    vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'x', false)
    h.eq({ 'b' }, picked)

    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.api.nvim_feedkeys(vim.keycode('Vj<CR>'), 'x', false)
    h.eq({ 'new', 'a' }, picked)
  end)

  it('runs click, double click, segment and right click handlers with the mouse', function()
    local child = h.child()

    child.lua([[
      local Panel = require('vimdiffx.ui.panel')
      _G.clicked = {}

      local panel = Panel.new({
        name = 'vimdiffx://test-click',
        filetype = 'vimdiffx-test',
        view = 'test',
        keymaps = {},
        actions = {},
        on_click = function(ctx) table.insert(_G.clicked, 'line:' .. ctx.item) end,
        on_double = function(ctx) table.insert(_G.clicked, 'double:' .. ctx.item) end,
        menu = function(ctx)
          return { { label = 'Pick ' .. ctx.item, action = function() table.insert(_G.clicked, 'menu:' .. ctx.item) end } }
        end,
      })

      vim.cmd('vsplit')
      panel:show(vim.api.nvim_get_current_win())
      panel:render({
        { { 'one' }, item = 'one' },
        { { 'two ' }, { '[btn]', click = function() table.insert(_G.clicked, 'button') end }, item = 'two' },
      })
      vim.cmd('wincmd l')
    ]])

    -- Panel is the left window, top row 0
    child.click(0, 1)
    child.wait('_G.clicked[1] == "line:one"', 2000, 'line click')
    child.click(1, 6)
    child.wait('_G.clicked[2] == "button"', 2000, 'button click')
    child.click(0, 1, 'left', 2)
    child.wait('vim.tbl_contains(_G.clicked, "double:one")', 2000, 'double click')
    h.eq('n', child.lua('return vim.api.nvim_get_mode().mode'))

    child.click(1, 1, 'right')
    child.wait('vim.bo.filetype == "" and vim.api.nvim_win_get_config(0).relative ~= ""', 2000, 'menu open')
    child.input('<CR>')
    child.wait('vim.tbl_contains(_G.clicked, "menu:two")', 2000, 'menu pick')
    child.stop()
  end)
end)

describe('diff panes', function()
  it('shows two revisions in diff mode and reuses windows', function()
    local t = h.repo()
    t.write('README.md', 'hello\nworld\n')

    local Panes = require('vimdiffx.ui.diffpanes')
    local repo = t.repo()
    local panes = Panes.new({
      tab = vim.api.nvim_get_current_tabpage(),
      win = vim.api.nvim_get_current_win(),
      create = function() error('should not be needed') end,
    })

    panes:show({ repo = repo, path = 'README.md', sides = { { rev = ':0' }, { rev = nil } } })
    h.eq(2, #panes.wins)
    h.truthy(vim.wo[panes.wins[1]].diff and vim.wo[panes.wins[2]].diff)
    h.eq(repo.root .. '/README.md', require('vimdiffx.util').normalize(vim.api.nvim_buf_get_name(panes.bufs[2])))

    panes:show({ repo = repo, path = 'README.md', sides = { { rev = 'HEAD' }, { rev = ':0' } } })
    h.eq(2, #panes.wins)

    panes:clear()
    h.eq(1, #panes.wins)
    h.eq(false, vim.wo[panes.wins[1]].diff)
    panes:destroy()
  end)
end)

describe('editor', function()
  it('lets git edit a commit message in this Nvim', function()
    local t = h.repo()
    t.write('README.md', 'changed\n')
    t.git('add', '.')

    local repo = t.repo()
    local done
    local buf

    repo:exec({ 'commit' }, {
      editor = {
        open = function(file)
          vim.cmd('split ' .. vim.fn.fnameescape(file))
          buf = vim.api.nvim_get_current_buf()
          return buf
        end,
      },
      notify = false,
      on_done = function(res) done = res end,
    })

    h.wait(function() return buf ~= nil end, 10000, 'editor opened')
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'message from nvim' })
    vim.api.nvim_buf_call(buf, function() vim.cmd('write | bwipeout') end)

    h.wait(function() return done ~= nil end, 10000, 'commit finished')
    h.truthy(done.ok, done.stderr)
    h.eq('message from nvim\n', t.git('log', '-1', '--format=%s'))
  end)

  it('cancels when the buffer is closed without writing', function()
    local t = h.repo()
    t.write('README.md', 'changed\n')
    t.git('add', '.')

    local repo = t.repo()
    local done
    local buf

    repo:exec({ 'commit' }, {
      editor = {
        open = function(file)
          vim.cmd('split ' .. vim.fn.fnameescape(file))
          buf = vim.api.nvim_get_current_buf()
          return buf
        end,
      },
      notify = false,
      on_done = function(res) done = res end,
    })

    h.wait(function() return buf ~= nil end, 10000, 'editor opened')
    vim.api.nvim_buf_call(buf, function() vim.cmd('bwipeout!') end)

    h.wait(function() return done ~= nil end, 10000, 'commit finished')
    h.eq(false, done.ok)
    h.eq('initial\n', t.git('log', '-1', '--format=%s'))
  end)
end)

describe('revision buffers', function()
  --- A repo with one commit in `<temp>/app`, so two of them share a folder name
  ---@param text string README contents
  ---@return string dir
  local function app_repo(text)
    local dir = require('vimdiffx.util').normalize(vim.fn.tempname()) .. '/app'
    vim.fn.mkdir(dir, 'p')

    local function git(...)
      local res = vim.system({ 'git', ... }, { cwd = dir }):wait()
      assert(res.code == 0, res.stderr)
      return res.stdout
    end

    git('init', '-q', '-b', 'main')
    git('config', 'user.name', 'Test')
    git('config', 'user.email', 'test@example.com')
    git('config', 'core.autocrlf', 'false')
    git('config', 'commit.gpgsign', 'false')

    local f = assert(io.open(dir .. '/README.md', 'wb'))
    f:write(text)
    f:close()

    git('add', '.')
    git('commit', '-q', '-m', 'initial')

    return dir
  end

  it('are separate for repos with the same folder name', function()
    local buffers = require('vimdiffx.buffers')
    local repos = require('vimdiffx.repo')
    local one = assert(repos.find(app_repo('one\n')))
    local two = assert(repos.find(app_repo('two\n')))

    local a = buffers.get(one, ':0', 'README.md')
    local b = buffers.get(two, ':0', 'README.md')

    h.truthy(a ~= b, 'distinct buffers')
    h.eq({ 'one' }, vim.api.nvim_buf_get_lines(a, 0, -1, false))
    h.eq({ 'two' }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    h.eq(two.root, buffers.info(b).root)

    vim.api.nvim_set_current_buf(b)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, { 'staged two' })
    vim.cmd('write')

    h.eq('staged two\n', two:git({ 'show', ':README.md' }).stdout)
    h.eq('one\n', one:git({ 'show', ':README.md' }).stdout)
  end)

  it('keep the undo history of an index buffer across :w', function()
    local t = h.repo()
    local repo = t.repo()
    local index = require('vimdiffx.buffers').get(repo, ':0', 'README.md')

    vim.api.nvim_set_current_buf(index)
    vim.api.nvim_buf_set_lines(index, 0, -1, false, { 'staged text' })
    vim.cmd('write')

    local done = false
    repo:refresh(function() done = true end)
    h.wait(function() return done end, 10000, 'refreshed')

    vim.cmd('silent undo')
    h.eq({ 'hello' }, vim.api.nvim_buf_get_lines(index, 0, -1, false))
  end)
end)

describe('repo refresh', function()
  it('reloads buffers of files a command rewrote, without autoread', function()
    local t = h.repo()
    t.write('README.md', 'local edit that checkout drops\n')
    vim.cmd('edit ' .. vim.fn.fnameescape(t.dir .. '/README.md'))
    local buf = vim.api.nvim_get_current_buf()

    local autoread = vim.go.autoread
    vim.go.autoread = false
    local done

    t.repo():exec({ 'checkout', '--', 'README.md' }, {
      notify = false,
      on_done = function(res) done = res end,
    })

    local ok, err = pcall(h.wait, function() return done ~= nil end, 10000, 'checkout finished')
    vim.go.autoread = autoread
    assert(ok, err)

    h.truthy(done.ok, done.stderr)
    h.eq({ 'hello' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    h.eq(nil, vim.api.nvim_get_option_value('autoread', { scope = 'local', buf = buf }))
  end)

  it('refreshes every repo whose files were saved together', function()
    local a, b = h.repo(), h.repo()
    local bufs = {}

    for _, t in ipairs({ a, b }) do
      vim.cmd('edit ' .. vim.fn.fnameescape(t.dir .. '/README.md'))
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'saved' })
      bufs[#bufs + 1] = vim.api.nvim_get_current_buf()
    end

    -- Let refreshes started by opening the files settle first
    vim.wait(300)

    local refreshed = {}
    local unsubscribe_a = a.repo():subscribe(function() refreshed.a = true end)
    local unsubscribe_b = b.repo():subscribe(function() refreshed.b = true end)

    for _, buf in ipairs(bufs) do
      vim.api.nvim_buf_call(buf, function() vim.cmd('silent write') end)
    end

    local ok, err = pcall(h.wait, function() return refreshed.a and refreshed.b end, 3000, 'both repos refreshed')
    unsubscribe_a()
    unsubscribe_b()
    assert(ok, err)
  end)
end)
