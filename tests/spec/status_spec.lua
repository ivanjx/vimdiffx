local h = require('helpers')

-- File rows of the Changes view as 'section:path'
local ROWS = [[
  local tab = require('vimdiffx.views.status').tab()
  local out = {}

  for _, line in ipairs(tab.panel.lines) do
    if line.item and line.item.kind == 'file' then
      table.insert(out, line.item.section .. ':' .. line.item.path)
    end
  end

  return out
]]

local OPEN = [[
  require('vimdiffx.views.status').open(require('vimdiffx.repo').find(...))
]]

-- Put the sidebar cursor on a row
local CURSOR = [[
  local tab = require('vimdiffx.views.status').tab()
  vim.api.nvim_set_current_win(tab:sidebar())
  vim.api.nvim_win_set_cursor(0, { assert(tab.panel:find(...)), 0 })
]]

-- 0-based screen cell of a row of the sidebar
local SCREENPOS = [[
  local tab = require('vimdiffx.views.status').tab()
  local win = tab:sidebar()
  local pos = vim.fn.screenpos(win, assert(tab.panel:find(...)), 1)
  return { pos.row - 1, pos.col - 1 }
]]

local function has_row(child, row)
  return ('vim.tbl_contains((function() %s end)(), %q)'):format(ROWS, row)
end

-- staged / unstaged / deleted / untracked files and a merge conflict on README.md
local function busy_repo()
  local t = h.repo()
  t.write('tracked.txt', 'one\n')
  t.write('gone.txt', 'bye\n')
  t.git('add', '.')
  t.git('commit', '-q', '-m', 'files')

  t.git('checkout', '-q', '-b', 'feature')
  t.write('README.md', 'feature\n')
  t.git('commit', '-q', '-am', 'feature')
  t.git('checkout', '-q', 'main')
  t.write('README.md', 'main\n')
  t.git('commit', '-q', '-am', 'main')
  vim.system({ 'git', 'merge', 'feature' }, { cwd = t.dir }):wait()

  t.write('staged.txt', 'new\n')
  t.git('add', 'staged.txt')
  t.write('tracked.txt', 'two\n')
  os.remove(t.dir .. '/gone.txt')
  t.write('dir/new.txt', 'x\n')

  return t
end

describe('status view', function()
  it('lists conflicts, staged, unstaged and untracked files with a merge banner', function()
    local t = busy_repo()
    local child = h.child()
    child.lua(OPEN, t.dir)

    h.eq({
      'conflicts:README.md',
      'staged:staged.txt',
      'unstaged:gone.txt',
      'unstaged:tracked.txt',
      'untracked:dir/new.txt',
    }, child.lua(ROWS))

    local text = table.concat(child.lua('return vim.api.nvim_buf_get_lines(require("vimdiffx.views.status").tab().panel.buf, 0, -1, false)'), '\n')
    h.truthy(text:find('MERGING feature into main', 1, true), text)
    h.truthy(text:find('[Continue] [Abort]', 1, true), text)
    h.truthy(text:find('Merge Conflicts 1', 1, true), text)
    h.truthy(text:find('Staged Changes 1', 1, true), text)
    h.truthy(text:find('▾ Changes 2', 1, true), text)
    h.truthy(text:find('Untracked 1', 1, true), text)
    child.stop()
  end)

  it('stages, unstages and discards the file under the cursor', function()
    local t = h.repo()
    t.write('tracked.txt', 'one\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'files')
    t.write('tracked.txt', 'two\n')
    t.write('dir/new.txt', 'x\n')

    local child = h.child()
    child.lua(OPEN, t.dir)
    child.lua('require("vimdiffx.util").confirm = function() return true end')

    child.lua(CURSOR, 'untracked:dir/new.txt')
    child.input('s')
    child.wait(has_row(child, 'staged:dir/new.txt'), 5000, 'staged row')
    h.eq('dir/new.txt\n', t.git('diff', '--cached', '--name-only'))

    child.lua(CURSOR, 'staged:dir/new.txt')
    child.input('u')
    child.wait(has_row(child, 'untracked:dir/new.txt'), 5000, 'untracked row')
    h.eq('', t.git('diff', '--cached', '--name-only'))

    child.lua(CURSOR, 'unstaged:tracked.txt')
    child.input('X')
    child.wait('not ' .. has_row(child, 'unstaged:tracked.txt'), 5000, 'discarded row')
    h.eq('one\n', t.read('tracked.txt'))
    h.eq({ 'untracked:dir/new.txt' }, child.lua(ROWS))
    child.stop()
  end)

  it('shows the two revisions of a clicked row and keeps focus in the sidebar', function()
    local t = h.repo()
    t.write('a.txt', 'a\n')
    t.write('b.txt', 'b\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'files')
    t.write('a.txt', 'A\n')
    t.git('add', 'a.txt')
    t.write('b.txt', 'B\n')

    local child = h.child()
    child.lua(OPEN, t.dir)

    local function click_row(key)
      local pos = child.lua(SCREENPOS, key)
      child.click(pos[1], pos[2] + 3)
    end

    local SIDES = [[
      local tab = require('vimdiffx.views.status').tab()
      local spec = tab.panes.spec
      if not spec then return nil end
      return {
        path = spec.path,
        revs = { spec.sides[1].rev or 'WORKTREE', spec.sides[2].rev or 'WORKTREE' },
        sidebar = vim.api.nvim_get_current_win() == tab:sidebar(),
      }
    ]]

    click_row('staged:a.txt')
    child.wait('(require("vimdiffx.views.status").tab().panes.spec or {}).path == "a.txt"', 5000, 'staged diff')
    h.eq({ path = 'a.txt', revs = { 'HEAD', ':0' }, sidebar = true }, child.lua(SIDES))

    click_row('unstaged:b.txt')
    child.wait('(require("vimdiffx.views.status").tab().panes.spec or {}).path == "b.txt"', 5000, 'unstaged diff')
    h.eq({ path = 'b.txt', revs = { ':0', 'WORKTREE' }, sidebar = true }, child.lua(SIDES))
    child.stop()
  end)

  it('switches sidebar views from the winbar and with ]v', function()
    local t = h.repo()
    local child = h.child()

    child.lua([[
      local function stub(name, text)
        package.loaded['vimdiffx.views.' .. name] = {
          new = function(ctx)
            local Panel = require('vimdiffx.ui.panel')
            local panel = Panel.new({
              name = 'vimdiffx://stub-' .. name,
              filetype = 'vimdiffx-stub',
              view = name,
              keymaps = ctx.keymaps,
              actions = ctx.actions,
            })
            return {
              panel = panel,
              render = function() panel:render({ { { text } } }) end,
              destroy = function() panel:destroy() end,
            }
          end,
        }
      end

      stub('branches', 'BRANCHES STUB')
      stub('stash', 'STASH STUB')
    ]])

    child.lua(OPEN, t.dir)

    local pos = child.lua([[
      local tab = require('vimdiffx.views.status').tab()
      local win = tab:sidebar()
      local bar = vim.api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true }).str
      local at = assert(bar:find('Branches', 1, true))
      local top = vim.fn.win_screenpos(win)
      return { top[1] - 1, top[2] - 1 + vim.fn.strdisplaywidth(bar:sub(1, at - 1)) + 1 }
    ]])

    child.click(pos[1], pos[2])

    local FIRST = 'vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(require("vimdiffx.views.status").tab():sidebar()), 0, 1, false)[1]'
    child.wait(FIRST .. ' == "BRANCHES STUB"', 5000, 'branches view')

    child.lua('vim.api.nvim_set_current_win(require("vimdiffx.views.status").tab():sidebar())')
    child.input(']v')
    child.wait(FIRST .. ' == "STASH STUB"', 5000, 'stash view')

    child.input(']v')
    child.wait(FIRST .. ':find("main") ~= nil', 5000, 'changes view')

    child.input('q')
    child.wait('require("vimdiffx.views.status").tab() == nil', 5000, 'tab closed')
    child.stop()
  end)

  it('selects and shows the file given to open()', function()
    local t = h.repo()
    t.write('README.md', 'changed\n')

    local repo = t.repo()
    local status = require('vimdiffx.views.status')
    status.open(repo, nil, { path = t.dir .. '/README.md' })

    local tab = assert(status.tab())
    h.eq('README.md', tab.panes.spec.path)
    h.eq(':0', tab.panes.spec.sides[1].rev)
    h.eq('unstaged:README.md', tab.panel.lines[vim.api.nvim_win_get_cursor(tab:sidebar())[1]].key)

    status.toggle()
    h.eq(nil, status.tab())
  end)

  it('binds hunk keys for the diff shown, and next / previous file only for its own diffs', function()
    local t = h.repo()
    t.write('a.txt', 'a\n')
    t.write('b.txt', 'b\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'files')
    t.write('a.txt', 'A\n')
    t.git('add', 'a.txt')
    t.write('b.txt', 'B\n')

    local repo = t.repo()
    local status = require('vimdiffx.views.status')
    status.open(repo, nil, { path = t.dir .. '/b.txt' })
    local panes = assert(status.tab()).panes

    -- { stage, discard, unstage, next file }
    local function keys()
      local found = {}

      for _, m in ipairs(panes._maps) do
        found[m.lhs] = true
      end

      return { found['<leader>hs'] or false, found['<leader>hr'] or false, found['<leader>hu'] or false, found['<C-n>'] or false }
    end

    h.eq('b.txt', panes.spec.path)
    h.eq({ true, true, false, true }, keys(), 'unstaged')

    status.open(repo, nil, { path = t.dir .. '/a.txt' })
    h.eq('a.txt', panes.spec.path)
    h.eq({ false, false, true, true }, keys(), 'staged')

    -- Another sidebar view's diff (as the Stashes view shows one): not the Changes list's to step through
    panes:show({ repo = repo, path = 'b.txt', sides = { { rev = ':0' }, {} }, data = { stash_file = 'x' } })
    h.eq({ false, false, false, false }, keys(), 'stash file')

    status.toggle()
  end)
end)

describe('commit', function()
  it('commits with a given message', function()
    local t = h.repo()
    t.write('README.md', 'changed\n')
    t.git('add', '.')

    require('vimdiffx.actions.commit').commit(t.repo(), { message = 'from opts' })
    h.wait(function() return t.git('log', '-1', '--format=%s') == 'from opts\n' end, 10000, 'commit')
  end)

  it('edits the message above the diff panes of the Git tab and commits on write + close', function()
    local t = h.repo()
    t.write('README.md', 'changed\n')
    t.git('add', '.')

    local repo = t.repo()
    local status = require('vimdiffx.views.status')
    status.open(repo)
    local tab = assert(status.tab())

    require('vimdiffx.actions.commit').commit(repo)

    local buf

    h.wait(function()
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_get_name(b):match('COMMIT_EDITMSG$') and vim.api.nvim_buf_is_loaded(b) then
          buf = b
          return true
        end
      end
    end, 10000, 'message buffer')

    local win = vim.fn.bufwinid(buf)
    h.eq(tab.tabpage, vim.api.nvim_win_get_tabpage(win))

    -- The sidebar keeps the full height on the left
    local tree = vim.fn.winlayout()
    h.eq('row', tree[1])
    h.eq({ 'leaf', tab:sidebar() }, tree[2][1])

    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'edited in nvim' })
    vim.api.nvim_buf_call(buf, function() vim.cmd('stopinsert | write | bwipeout') end)

    h.wait(function() return t.git('log', '-1', '--format=%s') == 'edited in nvim\n' end, 10000, 'commit')
  end)
end)
