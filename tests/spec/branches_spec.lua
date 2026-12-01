local h = require('helpers')
local util = require('vimdiffx.util')

-- Scripted answers for confirm / input / select, restored after each test
local answers

local function it_ui(name, fn)
  it(name, function()
    local saved = { confirm = util.confirm, input = vim.ui.input, select = vim.ui.select }
    answers = { confirm = {}, input = {}, select = {} }

    util.confirm = function()
      return table.remove(answers.confirm, 1) ~= false
    end

    vim.ui.input = function(_, cb)
      cb(table.remove(answers.input, 1))
    end

    -- An answer is the label to pick
    vim.ui.select = function(items, opts, cb)
      local want = table.remove(answers.select, 1)

      for i, item in ipairs(items) do
        local label = opts.format_item and opts.format_item(item) or item

        if want and label:find(want, 1, true) then
          return cb(item, i)
        end
      end

      cb(nil, nil)
    end

    local ok, err = xpcall(fn, debug.traceback)
    util.confirm, vim.ui.input, vim.ui.select = saved.confirm, saved.input, saved.select

    if not ok then
      error(err, 0)
    end
  end)
end

--- A bare repository to use as a remote
local function bare()
  local dir = util.normalize(vim.fn.tempname())
  vim.fn.mkdir(dir, 'p')
  vim.system({ 'git', 'init', '-q', '--bare', '-b', 'main', dir }):wait()
  return dir
end

--- A second clone of a remote, to make changes the first repo does not have
local function clone(url)
  local dir = util.normalize(vim.fn.tempname())
  vim.system({ 'git', 'clone', '-q', url, dir }):wait()

  local function git(...)
    local res = vim.system({ 'git', ... }, { cwd = dir }):wait()
    assert(res.code == 0, res.stderr)
    return res.stdout
  end

  git('config', 'user.name', 'Other')
  git('config', 'user.email', 'other@example.com')
  git('config', 'commit.gpgsign', 'false')

  return { dir = dir, git = git }
end

---@param t TestRepo
local function commit(t, file, content, msg)
  t.write(file, content)
  t.git('add', '.')
  t.git('commit', '-q', '-m', msg)
end

local function trim(s)
  return vim.trim(s)
end

local function try(t, ...)
  return vim.system({ 'git', ... }, { cwd = t.dir }):wait()
end

local function buf_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
end

local function panel_text(panel)
  return table.concat(vim.api.nvim_buf_get_lines(panel.buf, 0, -1, false), '\n')
end

local function line_of(panel, pattern)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(panel.buf, 0, -1, false)) do
    if line:find(pattern) then
      return i
    end
  end
end

describe('branches view', function()
  it_ui('renders local, remote and tag rows with the current branch and ahead/behind', function()
    local t = h.repo()
    t.git('remote', 'add', 'origin', bare())
    t.git('push', '-q', '-u', 'origin', 'main')
    t.git('branch', 'feature')
    t.git('push', '-q', 'origin', 'feature')
    t.git('tag', 'v1.0')
    commit(t, 'a.txt', 'a\n', 'ahead')

    local view = require('vimdiffx.views.branches').new({ repo = t.repo(), actions = {}, keymaps = {} })
    view.panel:show(vim.api.nvim_get_current_win())
    view:render()
    h.wait(function() return panel_text(view.panel):find('Local') end, 5000, 'branches loaded')

    local text = panel_text(view.panel)
    h.truthy(text:find('Local (2)', 1, true), text)
    h.truthy(text:find('Remotes (1)', 1, true), text)
    h.truthy(text:find('Tags (1)', 1, true), text)
    h.truthy(text:find('● main → origin/main ↑1', 1, true), text)
    h.truthy(text:find('\n    feature', 1, true), text)

    -- Remotes and tags start folded
    h.eq(nil, text:find('v1.0', 1, true))
    h.eq(nil, line_of(view.panel, '^      main'))

    vim.api.nvim_win_set_cursor(0, { line_of(view.panel, 'origin %(2%)'), 0 })
    vim.api.nvim_feedkeys(vim.keycode('<Tab>'), 'x', false)
    vim.api.nvim_win_set_cursor(0, { line_of(view.panel, 'Tags'), 0 })
    vim.api.nvim_feedkeys(vim.keycode('<Tab>'), 'x', false)

    h.truthy(line_of(view.panel, '^      main'), panel_text(view.panel))
    h.truthy(line_of(view.panel, '^      feature'), panel_text(view.panel))
    h.truthy(line_of(view.panel, '^    v1%.0'), panel_text(view.panel))

    -- <CR> checks out the branch under the cursor
    vim.api.nvim_win_set_cursor(0, { line_of(view.panel, '^    feature'), 0 })
    vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'x', false)
    h.wait(function() return trim(t.git('branch', '--show-current')) == 'feature' end, 5000, 'checked out')

    view:render()
    h.wait(function() return line_of(view.panel, '● feature') end, 5000, 'marker moved')
    view:destroy()
  end)

  it('checks out on double click and lists branch actions on right click', function()
    local t = h.repo()
    t.git('branch', 'feature')

    local child = h.child()

    child.lua([[
      local repo = require('vimdiffx.repo').find(...)
      _G.view = require('vimdiffx.views.branches').new({ repo = repo, actions = {}, keymaps = {} })
      vim.cmd('vsplit')
      _G.view.panel:show(vim.api.nvim_get_current_win())
      _G.view:render()
      vim.cmd('wincmd l')
    ]], t.dir)

    child.wait('vim.startswith(vim.api.nvim_buf_get_lines(_G.view.panel.buf, 1, 2, false)[1] or "", "    feature")', 5000, 'rendered')

    -- Rows: 0 "Local", 1 feature, 2 main
    child.click(1, 6, 'left', 2)
    h.wait(function() return trim(t.git('branch', '--show-current')) == 'feature' end, 5000, 'double click checkout')

    child.click(2, 6, 'right')
    child.wait('vim.api.nvim_win_get_config(0).relative ~= ""', 2000, 'menu open')
    local menu = table.concat(child.lua('return vim.api.nvim_buf_get_lines(0, 0, -1, false)'), '\n')
    h.truthy(menu:find('Merge into current branch', 1, true), menu)
    h.truthy(menu:find('Rebase current branch onto main', 1, true), menu)
    child.stop()
  end)
end)

describe('branch actions', function()
  it_ui('creates, renames, deletes and checks out branches', function()
    local t = h.repo()
    local repo = t.repo()
    local branch = require('vimdiffx.actions.branch')

    branch.create(repo, 'topic', nil, { checkout = false })
    h.wait(function() return try(t, 'show-ref', '--verify', 'refs/heads/topic').code == 0 end, 5000, 'topic created')
    h.eq('main', trim(t.git('branch', '--show-current')))

    -- Invalid names are refused before git runs
    branch.create(repo, 'bad..name')
    vim.wait(200)
    h.eq('', t.git('branch', '--list', 'bad*'))

    -- Asked name, switched to by default
    answers.input = { 'work' }
    branch.create(repo)
    h.wait(function() return trim(t.git('branch', '--show-current')) == 'work' end, 5000, 'work checked out')
    commit(t, 'w.txt', 'w\n', 'unmerged work')

    branch.rename(repo, 'topic', 'renamed')
    h.wait(function() return try(t, 'show-ref', '--verify', 'refs/heads/renamed').code == 0 end, 5000, 'renamed')
    h.truthy(try(t, 'show-ref', '--verify', 'refs/heads/topic').code ~= 0, 'topic still exists')

    -- Picker checkout
    answers.select = { 'main' }
    branch.checkout(repo)
    h.wait(function() return trim(t.git('branch', '--show-current')) == 'main' end, 5000, 'main checked out')

    -- Unmerged branch: confirm, refused by git, then forced after the second confirm
    answers.confirm = { true, false }
    branch.delete(repo, 'work')
    h.eq(0, try(t, 'show-ref', '--verify', 'refs/heads/work').code)

    answers.confirm = { true, true }
    branch.delete(repo, 'work')
    h.wait(function() return try(t, 'show-ref', '--verify', 'refs/heads/work').code ~= 0 end, 5000, 'work deleted')

    -- Tags
    branch.create_tag(repo, 'v2', nil, { message = 'release' })
    h.wait(function() return try(t, 'cat-file', '-t', 'v2').stdout == 'tag\n' end, 5000, 'annotated tag')
    branch.delete_tag(repo, 'v2')
    h.wait(function() return try(t, 'show-ref', '--verify', 'refs/tags/v2').code ~= 0 end, 5000, 'tag deleted')

    -- Detached checkout of a commit
    branch.checkout(repo, trim(t.git('rev-parse', 'HEAD')))
    h.wait(function() return trim(t.git('branch', '--show-current')) == '' end, 5000, 'detached')
  end)
end)

describe('remote actions', function()
  it_ui('pushes with upstream, fetches, pulls, resolves rejections and tracks remote branches', function()
    local t = h.repo()
    local url = bare()
    t.git('remote', 'add', 'origin', url)

    local repo = t.repo()
    local remote = require('vimdiffx.actions.remote')
    local branch = require('vimdiffx.actions.branch')

    -- First push sets the upstream
    remote.push(repo)
    h.wait(function() return try(t, 'rev-parse', '--abbrev-ref', 'main@{u}').stdout == 'origin/main\n' end, 10000, 'upstream set')

    -- Someone else pushes; fetch moves origin/main, pull moves main
    local other = clone(url)
    other.git('commit', '-q', '--allow-empty', '-m', 'from other')
    other.git('push', '-q', 'origin', 'main')
    other.git('push', '-q', 'origin', 'main:remote-only')
    local theirs = trim(other.git('rev-parse', 'HEAD'))

    remote.fetch(repo)
    h.wait(function() return trim(t.git('rev-parse', 'origin/main')) == theirs end, 10000, 'fetched')
    h.eq(1, repo:refresh_sync().branch.behind)

    remote.pull(repo)
    h.wait(function() return trim(t.git('rev-parse', 'main')) == theirs end, 10000, 'pulled')

    -- Diverged: the push is rejected, pull with rebase then push again
    other.git('commit', '-q', '--allow-empty', '-m', 'other again')
    other.git('push', '-q', 'origin', 'main')
    commit(t, 'mine.txt', 'mine\n', 'mine')

    answers.select = { 'Pull (rebase)' }
    remote.push(repo)
    h.wait(function()
      local log = try(t, '--git-dir', url, 'log', '--format=%s', 'main').stdout
      return log:find('mine') and log:find('other again')
    end, 15000, 'pushed after rebase')

    -- A remote branch checks out as a tracking branch
    branch.checkout(repo, 'origin/remote-only')
    h.wait(function() return trim(t.git('branch', '--show-current')) == 'remote-only' end, 5000, 'tracking checkout')
    h.eq('origin/remote-only\n', t.git('rev-parse', '--abbrev-ref', 'remote-only@{u}'))

    -- Delete it on the remote
    branch.delete(repo, 'origin/remote-only', { remote = true })
    h.wait(function() return try(t, '--git-dir', url, 'show-ref', '--verify', 'refs/heads/remote-only').code ~= 0 end, 10000, 'remote branch deleted')
  end)
end)

describe('stash', function()
  it_ui('pushes (with untracked), applies, pops, drops and branches', function()
    local t = h.repo()
    local repo = t.repo()
    local stash = require('vimdiffx.actions.stash')

    local function count()
      return #util.lines(try(t, 'stash', 'list').stdout)
    end

    local function reset()
      t.git('reset', '-q', '--hard')
      t.git('clean', '-fdq')
    end

    t.write('README.md', 'changed\n')
    t.write('new.txt', 'new\n')
    stash.push(repo, { message = 'wip', include_untracked = true })
    h.wait(function() return count() == 1 end, 5000, 'stashed')
    h.eq('hello\n', t.read('README.md'))
    h.eq(0, vim.fn.filereadable(t.dir .. '/new.txt'))
    h.truthy(t.git('stash', 'list'):find('wip', 1, true))

    stash.apply(repo, 'stash@{0}')
    h.wait(function() return vim.fn.filereadable(t.dir .. '/new.txt') == 1 end, 5000, 'applied')
    h.eq('changed\n', t.read('README.md'))
    h.eq(1, count())
    reset()

    stash.pop(repo, 'stash@{0}')
    h.wait(function() return count() == 0 end, 5000, 'popped')
    h.eq('changed\n', t.read('README.md'))
    reset()

    -- Staged only: the unstaged change stays
    commit(t, 'other.txt', 'x\n', 'other')
    t.write('README.md', 'staged\n')
    t.git('add', 'README.md')
    t.write('other.txt', 'unstaged\n')
    stash.push(repo, { staged = true, message = 'staged only' })
    h.wait(function() return count() == 1 end, 5000, 'staged stash')
    h.eq('hello\n', t.read('README.md'))
    h.eq('unstaged\n', t.read('other.txt'))
    reset()

    t.write('README.md', 'second\n')
    stash.push(repo, { message = 'second' })
    h.wait(function() return count() == 2 end, 5000, 'second stash')

    answers.confirm = { true }
    stash.drop(repo, 'stash@{1}')
    h.wait(function() return count() == 1 end, 5000, 'dropped')
    h.truthy(t.git('stash', 'list'):find('second', 1, true))

    answers.input = { 'from-stash' }
    stash.branch(repo, 'stash@{0}')
    h.wait(function() return count() == 0 end, 5000, 'branched')
    h.eq('from-stash', trim(t.git('branch', '--show-current')))
    h.eq('second\n', t.read('README.md'))
  end)

  it_ui('lists stashes and their files and shows a file in the panes', function()
    local t = h.repo()
    commit(t, 'gone.txt', 'gone\n', 'add gone')
    t.write('README.md', 'changed\n')
    t.write('new.txt', 'untracked\n')
    vim.fn.delete(t.dir .. '/gone.txt')
    t.git('stash', 'push', '-q', '-u', '-m', 'first')

    local ctx = { repo = t.repo(), actions = {}, keymaps = {} }
    local view = require('vimdiffx.views.stash').new(ctx)
    ctx.tab = require('vimdiffx.ui.layout').open({ name = 'stash-test', panel = view.panel })

    view:render()
    h.wait(function() return line_of(view.panel, 'stash@{0}') end, 5000, 'stash listed')
    h.truthy(panel_text(view.panel):find('On main: first', 1, true), panel_text(view.panel))

    vim.api.nvim_win_set_cursor(0, { line_of(view.panel, 'stash@{0}'), 0 })
    vim.api.nvim_feedkeys(vim.keycode('<Tab>'), 'x', false)
    h.wait(function() return line_of(view.panel, 'new%.txt') end, 5000, 'files listed')

    h.truthy(line_of(view.panel, '^    M README%.md'), panel_text(view.panel))
    h.truthy(line_of(view.panel, '^    D gone%.txt'), panel_text(view.panel))
    h.truthy(line_of(view.panel, '^    U new%.txt'), panel_text(view.panel))

    local panes = ctx.tab.panes

    view.panel.opts.on_click(view.panel:ctx(line_of(view.panel, 'README%.md')))
    h.eq(2, #panes.bufs)
    h.eq('hello', buf_text(panes.bufs[1]))
    h.eq('changed', buf_text(panes.bufs[2]))

    view.panel.opts.on_click(view.panel:ctx(line_of(view.panel, 'new%.txt')))
    h.eq('', buf_text(panes.bufs[1]))
    h.eq('untracked', buf_text(panes.bufs[2]))

    view.panel.opts.on_click(view.panel:ctx(line_of(view.panel, 'gone%.txt')))
    h.eq('gone', buf_text(panes.bufs[1]))
    h.eq('', buf_text(panes.bufs[2]))

    -- The list follows the repository
    t.git('stash', 'drop', '-q')
    view:render()
    h.wait(function() return line_of(view.panel, 'No stashes') end, 5000, 'emptied')
    view:destroy()
  end)

  it_ui('reports a pop that stops on conflicts as a stop, not an error', function()
    local t = h.repo()
    local repo = t.repo()

    t.write('README.md', 'stashed\n')
    t.git('stash', 'push', '-q')
    commit(t, 'README.md', 'committed\n', 'conflicting')

    local notify = vim.notify
    local errors, warnings = {}, {}

    vim.notify = function(msg, level)
      if level == vim.log.levels.ERROR then
        errors[#errors + 1] = msg
      elseif level == vim.log.levels.WARN then
        warnings[#warnings + 1] = msg
      end
    end

    local ok, err = pcall(function()
      require('vimdiffx.actions.stash').pop(repo, 'stash@{0}')
      h.wait(function() return #warnings > 0 end, 5000, 'conflict reported')
    end)
    vim.notify = notify

    if not ok then
      error(err, 0)
    end

    h.eq({}, errors)
    h.truthy(warnings[1]:find('1 conflict', 1, true), warnings[1])
    h.eq(1, #repo.status.conflicts)
    h.eq(1, #util.lines(try(t, 'stash', 'list').stdout), 'git keeps the stash')
  end)
end)
