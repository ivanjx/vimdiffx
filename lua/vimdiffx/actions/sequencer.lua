-- Merge, rebase, cherry-pick, revert and their continue / abort / skip.
-- Every operation goes through repo:exec with git's editor routed into this Nvim (merge messages, rebase todo).
-- When one stops on conflicts, the Git tab opens on the first conflicted file.
local config = require('vimdiffx.config')
local util = require('vimdiffx.util')

local M = {}

-- Keys of the interactive rebase todo buffer, while it is open. Alt-letters: no clash with editing the text.
M.default_todo_keymaps = {
  pick = '<M-p>',
  reword = '<M-r>',
  edit = '<M-e>',
  squash = '<M-s>',
  fixup = '<M-f>',
  drop = '<M-d>',
  cycle = '<Tab>',
  cycle_back = '<S-Tab>',
  move_down = '<M-j>',
  move_up = '<M-k>',
}

local commands = { 'pick', 'reword', 'edit', 'squash', 'fixup', 'drop' }

local abbrev = { p = 'pick', r = 'reword', e = 'edit', s = 'squash', f = 'fixup', d = 'drop' }

-- git subcommand of each kind of operation in progress
local subcommand = {
  merge = 'merge',
  rebase = 'rebase',
  ['cherry-pick'] = 'cherry-pick',
  revert = 'revert',
  am = 'am',
}

---@param repo vimdiffx.Repo?
---@return vimdiffx.Repo?
local function resolve_repo(repo)
  return repo or require('vimdiffx.repo').get()
end

---@param n integer
---@param word string
---@return string
local function count(n, word)
  return ('%d %s%s'):format(n, word, n == 1 and '' or 's')
end

--- Did git stop because of conflicts (reported by `after`, so not an error).
--- Pass as `expected` to repo:exec for any command that can stop on conflicts (pull, stash apply, rebase, ...).
---@param res vimdiffx.GitResult
---@return boolean
local function stopped_on_conflicts(res)
  local out = res.stdout .. res.stderr

  return out:find('CONFLICT', 1, true) ~= nil or out:find('could not apply', 1, true) ~= nil
end

M.stopped_on_conflicts = stopped_on_conflicts

--- After an operation: on conflicts, say so and open the Git tab on the first one; then `on_done`
---@param repo vimdiffx.Repo
---@param on_done fun(res: vimdiffx.GitResult)?
---@return fun(res: vimdiffx.GitResult)
local function after(repo, on_done)
  return function(res)
    local conflicts = repo.status and repo.status.conflicts or {}

    if #conflicts > 0 then
      util.warn(count(#conflicts, 'conflict') .. ' — resolve them in the Git tab')
      require('vimdiffx.views.status').open(repo, 'changes', { path = conflicts[1].path })
    end

    if on_done then
      on_done(res)
    end
  end
end

M.after = after

--- Local and remote branches other than the current one
---@param repo vimdiffx.Repo
---@return string[]
local function branches(repo)
  local res = repo:git({ 'for-each-ref', '--format=%(refname)', 'refs/heads', 'refs/remotes' })
  local head = repo:head()
  local out = {}

  -- refs/remotes/<remote>/HEAD is a pointer, and its short name would be the bare remote name
  for _, ref in ipairs(util.lines(res.stdout)) do
    local name = ref:gsub('^refs/heads/', ''):gsub('^refs/remotes/', '')

    if name ~= head and not ref:match('/HEAD$') then
      out[#out + 1] = name
    end
  end

  return out
end

--- Ask for a branch when none was given
---@param repo vimdiffx.Repo
---@param rev string?
---@param prompt string
---@param cb fun(rev: string)
local function with_rev(repo, rev, prompt, cb)
  if rev and rev ~= '' then
    cb(rev)
    return
  end

  local items = branches(repo)

  if #items == 0 then
    util.warn('No other branch')
    return
  end

  util.select(items, { prompt = prompt }, cb)
end

--- Merge a branch into the current one
---@param repo vimdiffx.Repo?
---@param rev string? branch / commit; nil asks
---@param opts {args: string[]?}? extra git merge arguments (--no-ff, --squash, ...)
function M.merge(repo, rev, opts)
  repo = resolve_repo(repo)

  if not repo then
    return
  end

  opts = opts or {}

  with_rev(repo, rev, 'Merge into ' .. (repo:head() or 'HEAD'), function(target)
    local args = vim.list_extend({ 'merge' }, opts.args or {})
    table.insert(args, target)

    repo:exec(args, { editor = true, progress = 'Merging ' .. target, expected = stopped_on_conflicts, on_done = after(repo) })
  end)
end

-- Interactive rebase todo ---------------------------------------------------------------------------------------

--- Set (or cycle) the command of todo lines l1..l2
---@param buf integer
---@param l1 integer
---@param l2 integer
---@param cmd string|integer a command, or a step through `commands`
local function set_command(buf, l1, l2, cmd)
  local lines = vim.api.nvim_buf_get_lines(buf, l1 - 1, l2, false)
  local changed = false

  for i, line in ipairs(lines) do
    local indent, word, rest = line:match('^(%s*)(%S+)(.*)$')
    local current = word and (abbrev[word] or word)

    if current and vim.tbl_contains(commands, current) then
      local new = cmd

      if type(cmd) == 'number' then
        local idx = 1

        for k, c in ipairs(commands) do
          if c == current then
            idx = k
          end
        end

        new = commands[(idx - 1 + cmd) % #commands + 1]
      end

      -- `fixup -C <sha>` options only belong to fixup
      if new ~= 'fixup' then
        rest = rest:gsub('^%s+%-[cC]%f[%s]', '')
      end

      lines[i] = indent .. new .. rest
      changed = true
    end
  end

  if changed then
    vim.api.nvim_buf_set_lines(buf, l1 - 1, l2, false, lines)
  end
end

---@return integer, integer, boolean visual
local function line_range()
  local mode = vim.api.nvim_get_mode().mode

  if mode:match('^[vV\22]') then
    local l1, l2 = vim.fn.line('v'), vim.fn.line('.')
    vim.api.nvim_feedkeys(vim.keycode('<Esc>'), 'nx', false)

    return math.min(l1, l2), math.max(l1, l2), true
  end

  return vim.fn.line('.'), vim.fn.line('.'), false
end

--- Keys of the rebase todo buffer (see M.default_todo_keymaps)
---@param buf integer
function M.todo_keymaps(buf)
  local keys = config.keymaps('rebase', M.default_todo_keymaps)

  local function map(action, rhs, desc, modes)
    for _, lhs in ipairs(keys[action] or {}) do
      vim.keymap.set(modes or { 'n', 'x' }, lhs, rhs, { buffer = buf, nowait = true, desc = desc })
    end
  end

  for _, cmd in ipairs(commands) do
    map(cmd, function()
      local l1, l2 = line_range()
      set_command(buf, l1, l2, cmd)
    end, 'Rebase: ' .. cmd)
  end

  map('cycle', function()
    local l1, l2 = line_range()
    set_command(buf, l1, l2, 1)
  end, 'Rebase: next command')

  map('cycle_back', function()
    local l1, l2 = line_range()
    set_command(buf, l1, l2, -1)
  end, 'Rebase: previous command')

  map('move_down', '<Cmd>silent! move +1<CR>', 'Rebase: move line down', 'n')
  map('move_up', '<Cmd>silent! move -2<CR>', 'Rebase: move line up', 'n')
  map('move_down', ":<C-u>silent! '<,'>move '>+1<CR>gv", 'Rebase: move lines down', 'x')
  map('move_up', ":<C-u>silent! '<,'>move '<-2<CR>gv", 'Rebase: move lines up', 'x')

  local function key(action)
    return (keys[action] or { '-' })[1]
  end

  local hint = ('%s/%s/%s/%s/%s/%s pick/reword/edit/squash/fixup/drop · %s cycle · %s/%s move'):format(
    key('pick'), key('reword'), key('edit'), key('squash'), key('fixup'), key('drop'),
    key('cycle'), key('move_down'), key('move_up')
  )

  for _, win in ipairs(util.wins_of(buf)) do
    local bar = vim.wo[win].winbar
    vim.wo[win].winbar = (bar ~= '' and (bar .. ' %#VimdiffxDim#· ') or '%#VimdiffxDim#') .. hint:gsub('%%', '%%%%')
  end
end

--- Rebase the current branch
---@param repo vimdiffx.Repo?
---@param upstream string? nil asks
---@param opts {interactive: boolean?, args: string[]?}?
function M.rebase(repo, upstream, opts)
  repo = resolve_repo(repo)

  if not repo then
    return
  end

  opts = opts or {}

  with_rev(repo, upstream, 'Rebase ' .. (repo:head() or 'HEAD') .. ' onto', function(target)
    local args = { 'rebase' }

    if opts.interactive then
      table.insert(args, '--interactive')
    end

    vim.list_extend(args, opts.args or {})
    table.insert(args, target)

    repo:exec(args, {
      editor = {
        on_open = function(buf)
          if vim.bo[buf].filetype == 'gitrebase' then
            M.todo_keymaps(buf)
          end
        end,
      },
      progress = target == '--root' and 'Rebasing from the root' or ('Rebasing onto ' .. target),
      expected = stopped_on_conflicts,
      on_done = after(repo),
    })
  end)
end

--- Ask for commits when none were given
---@param verb string
---@param revs string[]?
---@param cb fun(revs: string[])
local function with_revs(verb, revs, cb)
  if revs and #revs > 0 then
    cb(revs)
    return
  end

  util.input(verb .. ' commit(s): ', nil, function(value)
    cb(vim.split(value, '%s+', { trimempty = true }))
  end)
end

--- Apply commits on top of the current branch
---@param repo vimdiffx.Repo?
---@param revs string[]
function M.cherry_pick(repo, revs)
  repo = resolve_repo(repo)

  if not repo then
    return
  end

  with_revs('Cherry-pick', revs, function(list)
    repo:exec(vim.list_extend({ 'cherry-pick' }, list), { editor = true, expected = stopped_on_conflicts, on_done = after(repo) })
  end)
end

--- Commit the inverse of commits
---@param repo vimdiffx.Repo?
---@param revs string[]
function M.revert(repo, revs)
  repo = resolve_repo(repo)

  if not repo then
    return
  end

  with_revs('Revert', revs, function(list)
    repo:exec(vim.list_extend({ 'revert' }, list), { editor = true, expected = stopped_on_conflicts, on_done = after(repo) })
  end)
end

---@param repo vimdiffx.Repo
---@return vimdiffx.RepoState?
local function in_progress(repo)
  local state = repo:state()

  if not state then
    util.notify('No merge, rebase, cherry-pick or revert in progress')
  end

  return state
end

--- Continue the operation in progress once conflicts are resolved
---@param repo vimdiffx.Repo?
function M.continue(repo)
  repo = resolve_repo(repo)
  local state = repo and in_progress(repo)

  if not repo or not state then
    return
  end

  local cmd = subcommand[state.kind]

  if not cmd then
    util.warn('A bisect has nothing to continue')
    return
  end

  local status = repo:refresh_sync()
  local left = status and #status.conflicts or 0

  if left > 0 then
    util.warn(('%s still unmerged: resolve and stage %s first'):format(count(left, 'file'), left == 1 and 'it' or 'them'))
    return
  end

  repo:exec({ cmd, '--continue' }, {
    editor = {
      on_open = function(buf)
        if vim.bo[buf].filetype == 'gitrebase' then
          M.todo_keymaps(buf)
        end
      end,
    },
    expected = stopped_on_conflicts,
    on_done = after(repo),
  })
end

--- Abort the operation in progress (asks first)
---@param repo vimdiffx.Repo?
function M.abort(repo)
  repo = resolve_repo(repo)
  local state = repo and in_progress(repo)

  if not repo or not state then
    return
  end

  if not util.confirm(('Abort the %s in progress?'):format(state.kind)) then
    return
  end

  local args = state.kind == 'bisect' and { 'bisect', 'reset' } or { subcommand[state.kind], '--abort' }

  repo:exec(args, {
    on_done = function(res)
      if res.ok then
        util.notify(('%s aborted'):format(state.kind:gsub('^%l', string.upper)))
      end
    end,
  })
end

--- Skip the current commit of a rebase / cherry-pick / revert
---@param repo vimdiffx.Repo?
function M.skip(repo)
  repo = resolve_repo(repo)
  local state = repo and in_progress(repo)

  if not repo or not state then
    return
  end

  if state.kind == 'merge' or state.kind == 'bisect' then
    util.warn(('A %s has no commit to skip'):format(state.kind))
    return
  end

  repo:exec({ subcommand[state.kind], '--skip' }, { editor = true, expected = stopped_on_conflicts, on_done = after(repo) })
end

return M
