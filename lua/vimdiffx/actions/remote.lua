-- Network operations (push, pull, fetch) and remote management
local sequencer = require('vimdiffx.actions.sequencer')
local util = require('vimdiffx.util')

local M = {}

---@param repo vimdiffx.Repo?
---@return vimdiffx.Repo?
local function resolve(repo)
  return repo or require('vimdiffx.repo').get()
end

---@param repo vimdiffx.Repo
---@return string[]
function M.remotes(repo)
  return util.lines(repo:git({ 'remote' }).stdout)
end

--- Pick a remote: none -> error, one -> it, several -> ask (origin first)
---@param repo vimdiffx.Repo
---@param prompt string
---@param cb fun(remote: string)
function M.pick(repo, prompt, cb)
  local remotes = M.remotes(repo)

  if #remotes == 0 then
    util.error('No remote configured (add one from the branches list)')
    return
  end

  if #remotes == 1 then
    cb(remotes[1])
    return
  end

  table.sort(remotes, function(a, b)
    if (a == 'origin') ~= (b == 'origin') then
      return a == 'origin'
    end

    return a < b
  end)

  util.select(remotes, { prompt = prompt }, cb)
end

--- Remote and remote ref a branch pushes to (nil without an upstream on a remote)
---@param repo vimdiffx.Repo
---@param branch string
---@return {remote: string, ref: string}?
local function upstream_of(repo, branch)
  local res = repo:git({ 'for-each-ref', '--format=%(upstream:remotename)%00%(upstream:remoteref)', 'refs/heads/' .. branch })
  local f = vim.split(vim.trim(res.stdout), '\0', { plain = true })
  local remote, ref = f[1], f[2]

  -- '.' is a local upstream: not somewhere to push
  if not remote or remote == '' or remote == '.' or not ref or ref == '' then
    return nil
  end

  return { remote = remote, ref = ref }
end

---@param stderr string
---@return boolean
local function rejected(stderr)
  return stderr:find('[rejected]', 1, true) ~= nil
    or stderr:find('non-fast-forward', 1, true) ~= nil
    or stderr:find('fetch first', 1, true) ~= nil
end

---@class vimdiffx.PushOpts
---@field args string[]? git push arguments (used as given)
---@field force boolean? --force-with-lease
---@field branch string? push this branch instead of the current one
---@field on_done fun(res: vimdiffx.GitResult)?

---@param repo vimdiffx.Repo
---@param args string[] arguments after `push` (without the force flag)
---@param opts vimdiffx.PushOpts
---@param pull_args string[]? what to pull when the push is rejected (nil: pulling cannot help)
local function run_push(repo, args, opts, pull_args)
  local cmd = { 'push' }

  if opts.force then
    cmd[#cmd + 1] = '--force-with-lease'
  end

  vim.list_extend(cmd, args)

  repo:exec(cmd, {
    progress = opts.force and 'Force pushing' or 'Pushing',
    -- A rejected push is answered below with the pull / force choice, not reported as a failure
    expected = function(res)
      return not opts.force and rejected(res.stderr)
    end,
    on_done = function(res)
      if res.ok or opts.force or not rejected(res.stderr) then
        if opts.on_done then
          opts.on_done(res)
        end
        return
      end

      local choices = {}

      if pull_args then
        choices[#choices + 1] = {
          label = 'Pull (rebase), then push again',
          run = function()
            M.pull(repo, {
              args = pull_args,
              on_done = function(pulled)
                if pulled.ok then
                  run_push(repo, args, opts, pull_args)
                end
              end,
            })
          end,
        }
      end

      choices[#choices + 1] = {
        label = 'Force push (--force-with-lease)',
        run = function()
          if util.confirm('Force push? Commits on the remote that your branch does not have will be lost.') then
            run_push(repo, args, vim.tbl_extend('force', opts, { force = true }), pull_args)
          end
        end,
      }

      util.select(choices, {
        prompt = 'Push rejected: the remote has changes you do not have',
        format_item = function(c)
          return c.label
        end,
      }, function(c)
        c.run()
      end)
    end,
  })
end

--- Push the current branch (or `opts.branch`). Without an upstream it picks a remote and sets the upstream.
--- A rejected (non-fast-forward) push offers to pull with rebase or to force with lease.
---@param repo vimdiffx.Repo?
---@param opts vimdiffx.PushOpts?
function M.push(repo, opts)
  opts = opts or {}
  repo = resolve(repo)

  if not repo then
    return
  end

  if opts.args and #opts.args > 0 then
    run_push(repo, opts.args, opts, nil)
    return
  end

  local head = repo:head()
  local branch = opts.branch or head

  if not branch then
    util.error('Not on a branch (detached HEAD)')
    return
  end

  local up = upstream_of(repo, branch)

  -- Pulling only helps the checked-out branch
  local function pull_args(remote, ref)
    return branch == head and { '--rebase', remote, ref } or nil
  end

  if up then
    run_push(repo, { up.remote, ('refs/heads/%s:%s'):format(branch, up.ref) }, opts, pull_args(up.remote, up.ref))
    return
  end

  M.pick(repo, ('Push %s to'):format(branch), function(remote)
    local ref = 'refs/heads/' .. branch
    run_push(repo, { '-u', remote, ref .. ':' .. ref }, opts, pull_args(remote, ref))
  end)
end

--- Pull the current branch
---@param repo vimdiffx.Repo?
---@param opts {args: string[]?, on_done: fun(res: vimdiffx.GitResult)?}?
function M.pull(repo, opts)
  opts = opts or {}
  repo = resolve(repo)

  if not repo then
    return
  end

  repo:exec(vim.list_extend({ 'pull' }, opts.args or {}), {
    progress = 'Pulling',
    expected = sequencer.stopped_on_conflicts,
    on_done = sequencer.after(repo, opts.on_done),
  })
end

--- Fetch (default: every remote, pruning deleted branches)
---@param repo vimdiffx.Repo?
---@param opts {args: string[]?, on_done: fun(res: vimdiffx.GitResult)?}?
function M.fetch(repo, opts)
  opts = opts or {}
  repo = resolve(repo)

  if not repo then
    return
  end

  local args = opts.args and #opts.args > 0 and opts.args or { '--all', '--prune' }

  repo:exec(vim.list_extend({ 'fetch' }, args), { progress = 'Fetching', on_done = opts.on_done })
end

--- Push a tag to a remote
---@param repo vimdiffx.Repo?
---@param name string
function M.push_tag(repo, name)
  repo = resolve(repo)

  if not repo then
    return
  end

  M.pick(repo, ('Push tag %s to'):format(name), function(remote)
    repo:exec({ 'push', remote, 'refs/tags/' .. name }, { progress = 'Pushing tag ' .. name })
  end)
end

--- Add a remote (asks for what is missing), then fetch it
---@param repo vimdiffx.Repo?
---@param name string?
---@param url string?
function M.add(repo, name, url)
  repo = resolve(repo)

  if not repo then
    return
  end

  if not name or name == '' then
    util.input('Remote name: ', #M.remotes(repo) == 0 and 'origin' or nil, function(value)
      M.add(repo, value, url)
    end)
    return
  end

  if not url or url == '' then
    util.input(('URL of %s: '):format(name), nil, function(value)
      M.add(repo, name, value)
    end)
    return
  end

  repo:exec({ 'remote', 'add', name, url }, {
    on_done = function(res)
      if res.ok then
        M.fetch(repo, { args = { '--prune', name } })
      end
    end,
  })
end

--- Remove a remote (and its remote branches)
---@param repo vimdiffx.Repo?
---@param name string
function M.remove(repo, name)
  repo = resolve(repo)

  if repo and util.confirm(('Remove remote %s and its remote branches?'):format(name)) then
    repo:exec({ 'remote', 'remove', name })
  end
end

return M
