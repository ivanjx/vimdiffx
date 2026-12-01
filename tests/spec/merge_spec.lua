local h = require('helpers')

--- A repo where main and feature changed the same line of f.txt
local function diverged()
  local t = h.repo()
  t.write('f.txt', 'a\nb\nc\n')
  t.git('add', '.')
  t.git('commit', '-q', '-m', 'base')
  t.git('checkout', '-q', '-b', 'feature')
  t.write('f.txt', 'a\nfeature\nc\n')
  t.git('commit', '-q', '-am', 'feature change')
  t.git('checkout', '-q', 'main')
  t.write('f.txt', 'a\nmain\nc\n')
  t.git('commit', '-q', '-am', 'main change')

  return t
end

--- git that may fail (conflicts)
local function try_git(t, ...)
  return vim.system({ 'git', ... }, { cwd = t.dir }):wait()
end

--- Accept every git editor buffer that is open (commit messages, rebase todo)
local function accept_editors()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local ft = vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype

    if ft == 'gitcommit' or ft == 'gitrebase' then
      vim.api.nvim_buf_call(buf, function()
        vim.cmd('write | bwipeout')
      end)
    end
  end
end

--- Replace modules / functions for the duration of a test
local function stubs()
  local opened = {}
  local messages = {}
  local util = require('vimdiffx.util')
  local saved = { status = package.loaded['vimdiffx.views.status'], confirm = util.confirm, notify = vim.notify }

  package.loaded['vimdiffx.views.status'] = {
    open = function(_, view, opts)
      table.insert(opened, { view = view, path = opts and opts.path })
    end,
  }
  util.confirm = function()
    return true
  end
  vim.notify = function(msg)
    table.insert(messages, msg)
  end

  local function restore()
    package.loaded['vimdiffx.views.status'] = saved.status
    util.confirm = saved.confirm
    vim.notify = saved.notify
  end

  return opened, messages, restore
end

local function has_message(messages, pattern)
  for _, m in ipairs(messages) do
    if m:find(pattern) then
      return true
    end
  end

  return false
end

describe('conflict markers', function()
  local merge = require('vimdiffx.views.merge')

  it('parses 2-way and diff3 conflicts with their labels', function()
    local conflicts = merge.parse({
      'top',
      '<<<<<<< HEAD',
      'ours',
      '=======',
      'theirs 1',
      'theirs 2',
      '>>>>>>> feature',
      'middle',
      '<<<<<<< HEAD',
      '||||||| merged common ancestors',
      'base',
      '=======',
      '>>>>>>> other',
      '<<<<<<< unterminated',
      '=======',
    })

    h.eq({
      {
        start = 2,
        ours = { 3, 3 },
        sep = 4,
        theirs = { 5, 6 },
        finish = 7,
        labels = { ours = 'HEAD', theirs = 'feature' },
      },
      {
        start = 9,
        ours = { 10, 9 },
        base = { 11, 11 },
        sep = 12,
        theirs = { 13, 12 },
        finish = 13,
        labels = { ours = 'HEAD', base = 'merged common ancestors', theirs = 'other' },
      },
    }, conflicts)
  end)

  it('resolves with co / ct / cb / cB / c0, as undoable edits', function()
    local c = h.child()
    local file = vim.fn.tempname() .. '.txt'
    local lines = {}

    for i = 1, 5 do
      vim.list_extend(lines, {
        'keep ' .. i,
        '<<<<<<< HEAD',
        'ours ' .. i,
        '||||||| base',
        'base ' .. i,
        '=======',
        'theirs ' .. i,
        '>>>>>>> feature',
      })
    end

    vim.fn.writefile(lines, file)
    c.lua('vim.cmd.edit(...)', file)
    c.wait('#require("vimdiffx.views.merge").conflicts(0) == 5', 2000, 'markers found')

    for i, key in ipairs({ 'co', 'ct', 'cb', 'cB', 'c0' }) do
      c.lua('vim.api.nvim_win_set_cursor(0, { require("vimdiffx.views.merge").conflicts(0)[1].start + 1, 0 })')
      c.input(key)
      c.wait(('#require("vimdiffx.views.merge").conflicts(0) == %d'):format(5 - i), 2000, key)
    end

    h.eq({
      'keep 1', 'ours 1',
      'keep 2', 'theirs 2',
      'keep 3', 'ours 3', 'theirs 3',
      'keep 4', 'base 4',
      'keep 5',
    }, c.lua('return vim.api.nvim_buf_get_lines(0, 0, -1, false)'))

    -- Keys and highlights go away with the last conflict
    h.eq('', c.lua('return vim.fn.maparg("co", "n")'))
    h.eq(0, c.lua('return #vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces()["vimdiffx.merge"], 0, -1, {})'))

    -- Undo brings the conflict back, and its keys with it
    c.input('u')
    c.wait('vim.fn.maparg("co", "n") ~= ""', 2000, 'keys back after undo')
    h.eq('<<<<<<< HEAD', c.lua('return vim.api.nvim_buf_get_lines(0, 10, 11, false)[1]'))
    c.stop()
  end)

  it('resolves a conflict by clicking its inline action', function()
    local c = h.child()
    local file = vim.fn.tempname() .. '.txt'
    vim.fn.writefile({ '<<<<<<< HEAD', 'mine', '=======', 'yours', '>>>>>>> feature', 'after' }, file)

    c.lua('vim.cmd.edit(...)', file)
    c.wait('#require("vimdiffx.views.merge").conflicts(0) == 1', 2000, 'markers found')
    c.lua('vim.cmd.redraw()')

    local row = c.lua([[
      local s = ''
      for col = 1, vim.o.columns do s = s .. vim.fn.screenstring(1, col) end
      return s
    ]])

    h.truthy(not row:find('Accept Base', 1, true), 'no base action without a base section')

    local col = row:find('Accept Incoming', 1, true)
    h.truthy(col and col > #'<<<<<<< HEAD', 'label after the line: ' .. row)

    -- 0-based screen cell, middle of the label
    c.click(0, col - 1 + 4)
    c.wait('vim.api.nvim_buf_line_count(0) == 2', 2000, 'conflict resolved')
    h.eq({ 'yours', 'after' }, c.lua('return vim.api.nvim_buf_get_lines(0, 0, -1, false)'))
    c.stop()
  end)

  it('turns marker handling off and on again with setup()', function()
    local config = require('vimdiffx.config')
    local ns = vim.api.nvim_create_namespace('vimdiffx.merge')
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '<<<<<<< HEAD', 'mine', '=======', 'yours', '>>>>>>> feature' })
    h.eq(1, #merge.conflicts(buf))

    -- { conflict keys mapped, highlights drawn }
    local function handled()
      local mapped = false

      for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, 'n')) do
        mapped = mapped or m.lhs == 'co'
      end

      return { mapped, #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}) > 0 }
    end

    local before = handled()
    config.options.merge.markers = false
    merge.setup()
    local off, group = handled(), pcall(vim.api.nvim_get_autocmds, { group = 'vimdiffx.merge' })
    config.options.merge.markers = nil
    merge.setup()
    local on = handled()
    vim.api.nvim_buf_delete(buf, { force = true })

    h.eq({ true, true }, before)
    h.eq({ false, false }, off, 'markers off')
    h.eq(false, group, 'autocmds removed')
    h.eq({ true, true }, on, 'markers on again')
  end)
end)

describe('conflict view', function()
  it('shows ours | work tree | theirs of a real merge conflict, and base on demand', function()
    local t = diverged()
    h.eq(false, try_git(t, 'merge', 'feature').code == 0)

    local repo = t.repo()
    repo:refresh_sync()

    local Panes = require('vimdiffx.ui.diffpanes')
    local merge = require('vimdiffx.views.merge')
    local panes = Panes.new({
      tab = vim.api.nvim_get_current_tabpage(),
      win = vim.api.nvim_get_current_win(),
      create = function() error('should not be needed') end,
    })

    merge.show(panes, repo, 'f.txt')

    h.eq(3, #panes.wins)
    h.eq(true, panes.spec.data.merge)
    h.eq({ 'a', 'main', 'c' }, vim.api.nvim_buf_get_lines(panes.bufs[1], 0, -1, false))
    h.eq(repo.root .. '/f.txt', require('vimdiffx.util').normalize(vim.api.nvim_buf_get_name(panes.bufs[2])))
    h.eq({ 'a', 'feature', 'c' }, vim.api.nvim_buf_get_lines(panes.bufs[3], 0, -1, false))
    h.truthy(vim.wo[panes.wins[1]].winbar:find('Ours (main)', 1, true), vim.wo[panes.wins[1]].winbar)
    h.truthy(vim.wo[panes.wins[3]].winbar:find('Theirs (feature)', 1, true), vim.wo[panes.wins[3]].winbar)
    h.eq(2, vim.api.nvim_win_get_cursor(panes.wins[2])[1], 'cursor on the first conflict')

    local function key(lhs)
      for _, km in ipairs(merge.keymaps(panes)) do
        if km[2] == lhs then
          return km[3]
        end
      end
    end

    key('gb')()
    h.eq(4, #panes.wins)
    h.eq({ 'a', 'b', 'c' }, vim.api.nvim_buf_get_lines(panes.bufs[4], 0, -1, false))

    -- dp in Theirs on the conflicting line resolves the Result conflict with their side
    vim.api.nvim_set_current_win(panes.wins[3])
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    key('dp')()
    h.eq({ 'a', 'feature', 'c' }, vim.api.nvim_buf_get_lines(panes.bufs[2], 0, -1, false))

    -- Marking it resolved saves and stages the Result
    local _, _, restore = stubs()
    key('s')()
    h.wait(function() return t.git('ls-files', '-u') == '' end, 5000, 'staged')
    restore()
    h.eq('a\nfeature\nc\n', t.git('show', ':f.txt'))
    panes:destroy()
  end)

  it('works in the Diff tab: merge keys, buttons after a layout toggle, next file from Theirs', function()
    local t = diverged()
    t.write('z.txt', 'z\n')
    t.git('add', 'z.txt')
    t.git('commit', '-q', '-m', 'z')
    h.eq(false, try_git(t, 'merge', 'feature').code == 0)
    t.write('z.txt', 'changed\n')

    local view = assert(require('vimdiffx.views.diff').open({}, t.repo()))
    local panes = view.tab.panes

    local function mapped(lhs)
      for _, m in ipairs(panes._maps) do
        if m.lhs == lhs then
          return true
        end
      end

      return false
    end

    h.eq('f.txt', panes.spec.path)
    h.eq(3, #panes.wins)
    h.truthy(mapped('cO') and mapped('gb') and mapped('dp'), 'merge keys in the conflict view')
    h.eq(false, mapped('<leader>hr'), 'no hunk keys')

    panes:toggle_layout()
    local bar = vim.wo[panes.wins[2]].winbar
    h.truthy(bar:find('[Take ours]', 1, true), bar)

    -- From the 3rd pane to a file with 2
    vim.api.nvim_set_current_win(panes.wins[3])
    view:move(1)
    h.eq('z.txt', panes.spec.path)
    h.eq(2, #panes.wins)
    h.eq(panes.wins[2], vim.api.nvim_get_current_win())
    h.truthy(mapped('<leader>hr') and not mapped('cO'), 'hunk keys for the work tree diff')
  end)
end)

describe('sequencer', function()
  local seq = require('vimdiffx.actions.sequencer')

  it('merges a conflicting branch, then aborts', function()
    local t = diverged()
    local repo = t.repo()
    local opened, messages, restore = stubs()

    seq.merge(repo, 'feature')
    h.wait(function() return #opened > 0 end, 10000, 'git tab opened on the conflict')
    h.eq({ view = 'changes', path = 'f.txt' }, opened[1])
    h.truthy(has_message(messages, '1 conflict — resolve them in the Git tab'), vim.inspect(messages))
    h.eq('merge', repo:state().kind)

    seq.abort(repo)
    h.wait(function() return repo:state() == nil end, 10000, 'merge aborted')
    restore()

    h.eq('a\nmain\nc\n', t.read('f.txt'))
    h.eq('', t.git('status', '--porcelain'))
  end)

  it('refuses to continue with unmerged files, then completes the merge', function()
    local t = diverged()
    local repo = t.repo()
    try_git(t, 'merge', 'feature')
    local _, messages, restore = stubs()

    seq.continue(repo)
    h.truthy(has_message(messages, '1 file still unmerged'), vim.inspect(messages))

    t.write('f.txt', 'a\nboth\nc\n')
    t.git('add', 'f.txt')
    seq.continue(repo)

    h.wait(function()
      accept_editors()
      return repo:state() == nil
    end, 15000, 'merge committed')
    restore()

    h.eq(2, #vim.split(vim.trim(t.git('log', '-1', '--format=%P')), ' '))
    h.eq('a\nboth\nc\n', t.git('show', 'HEAD:f.txt'))
  end)

  it('rebases onto a conflicting branch and continues after resolving', function()
    local t = diverged()
    local repo = t.repo()
    t.git('checkout', '-q', 'feature')
    local opened, _, restore = stubs()

    seq.rebase(repo, 'main')
    h.wait(function() return #opened > 0 end, 10000, 'conflict reported')
    h.eq('rebase', repo:state().kind)

    t.write('f.txt', 'a\nrebased\nc\n')
    t.git('add', 'f.txt')
    seq.continue(repo)

    h.wait(function()
      accept_editors()
      return repo:state() == nil
    end, 15000, 'rebase finished')
    restore()

    h.eq('feature change\nmain change\nbase\ninitial\n', t.git('log', '--format=%s'))
    h.eq('a\nrebased\nc\n', t.git('show', 'HEAD:f.txt'))
  end)

  it('edits the interactive rebase todo with its keys', function()
    local t = h.repo()

    for i = 1, 3 do
      t.write('f' .. i .. '.txt', i .. '\n')
      t.git('add', '.')
      t.git('commit', '-q', '-m', 'c' .. i)
    end

    local repo = t.repo()
    local _, _, restore = stubs()
    seq.rebase(repo, 'HEAD~3', { interactive = true })

    local todo

    h.wait(function()
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == 'gitrebase' then
          todo = buf
        end
      end

      return todo
    end, 10000, 'todo opened')

    -- Drop c1, move c3 above c2
    vim.api.nvim_set_current_buf(todo)
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_feedkeys(vim.keycode('<M-d>'), 'x', false)
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.api.nvim_feedkeys(vim.keycode('<M-k>'), 'x', false)

    local lines = vim.api.nvim_buf_get_lines(todo, 0, 3, false)
    h.truthy(lines[1]:match('^drop %x+ .*c1$'), lines[1])
    h.truthy(lines[2]:match('^pick %x+ .*c3$'), lines[2])

    accept_editors()
    h.wait(function() return repo:state() == nil and t.git('log', '-1', '--format=%s') == 'c2\n' end, 15000, 'rebased')
    restore()

    h.eq('c2\nc3\ninitial\n', t.git('log', '--format=%s'))
  end)

  it('cherry-picks a conflicting commit and skips it', function()
    local t = diverged()
    local repo = t.repo()
    local head = t.git('rev-parse', 'HEAD')
    local opened, _, restore = stubs()

    seq.cherry_pick(repo, { 'feature' })
    h.wait(function() return #opened > 0 end, 10000, 'conflict reported')
    h.eq('cherry-pick', repo:state().kind)

    seq.skip(repo)
    h.wait(function() return repo:state() == nil end, 10000, 'skipped')
    restore()

    h.eq(head, t.git('rev-parse', 'HEAD'))
    h.eq('', t.git('status', '--porcelain'))
  end)
end)
