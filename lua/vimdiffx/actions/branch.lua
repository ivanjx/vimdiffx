-- Branch and tag operations: checkout, create, delete, rename, upstream, tags
local git = require('vimdiffx.git')
local util = require('vimdiffx.util')

local M = {}

---@class vimdiffx.Ref
---@field ref string full refname (refs/heads/main)
---@field name string short name (main, origin/main, v1.0)
---@field kind 'local'|'remote'|'tag'
---@field oid string
---@field upstream string? upstream of a local branch (origin/main)
---@field ahead integer
---@field behind integer
---@field gone boolean the upstream no longer exists
---@field date integer? tip commit (or tag) date, unix time
---@field current boolean
---@field subject string
---@field remote string? remote of a remote branch
---@field branch string? name of a remote branch on its remote

local format = table.concat({
  '%(refname)',
  '%(objectname)',
  '%(upstream:short)',
  '%(upstream:track)',
  '%(creatordate:unix)',
  '%(HEAD)',
  '%(symref)',
  '%(contents:subject)',
}, '%00')

local prefixes = {
  { 'refs/heads/', 'local' },
  { 'refs/remotes/', 'remote' },
  { 'refs/tags/', 'tag' },
}

---@param repo vimdiffx.Repo?
---@return vimdiffx.Repo?
local function resolve(repo)
  return repo or require('vimdiffx.repo').get()
end

--- Remote and branch parts of a remote branch name (origin/feature/x -> origin, feature/x)
---@param name string
---@param remotes string[]
---@return string? remote
---@return string? branch
function M.split_remote(name, remotes)
  local best

  for _, remote in ipairs(remotes) do
    if vim.startswith(name, remote .. '/') and (not best or #remote > #best) then
      best = remote
    end
  end

  if best then
    return best, name:sub(#best + 2)
  end

  return name:match('^([^/]+)/(.+)$')
end

---@param out string for-each-ref output
---@param remotes string[]
---@return vimdiffx.Ref[]
function M.parse_refs(out, remotes)
  local refs = {}

  for _, line in ipairs(util.lines(out)) do
    local f = vim.split(line, '\0', { plain = true })
    local refname, symref = f[1], f[7]
    local kind, name

    for _, p in ipairs(prefixes) do
      if vim.startswith(refname, p[1]) then
        kind, name = p[2], refname:sub(#p[1] + 1)
        break
      end
    end

    -- origin/HEAD is a pointer, not a branch
    if kind and (symref or '') == '' then
      local track = f[4] or ''

      ---@type vimdiffx.Ref
      local ref = {
        ref = refname,
        name = name,
        kind = kind,
        oid = f[2],
        upstream = f[3] ~= '' and f[3] or nil,
        ahead = tonumber(track:match('ahead (%d+)')) or 0,
        behind = tonumber(track:match('behind (%d+)')) or 0,
        gone = track:find('gone', 1, true) ~= nil,
        date = tonumber(f[5]),
        current = f[6] == '*',
        subject = f[8] or '',
      }

      if kind == 'remote' then
        ref.remote, ref.branch = M.split_remote(name, remotes)
      end

      refs[#refs + 1] = ref
    end
  end

  return refs
end

---@return string[]
local function refs_args()
  return { 'for-each-ref', '--format=' .. format, 'refs/heads', 'refs/remotes', 'refs/tags' }
end

--- Branches, remote branches and tags, plus the remote names.
--- With `cb` git runs in the background and the results go to `cb`; without it they are returned.
---@param repo vimdiffx.Repo
---@param cb fun(refs: vimdiffx.Ref[], remotes: string[])?
---@return vimdiffx.Ref[]?
---@return string[]?
function M.refs(repo, cb)
  if not cb then
    local remotes = util.lines(repo:git({ 'remote' }).stdout)
    return M.parse_refs(repo:git(refs_args()).stdout, remotes), remotes
  end

  local out, remotes

  local function done()
    if out and remotes then
      cb(M.parse_refs(out, remotes), remotes)
    end
  end

  repo:git_async(refs_args(), nil, function(res)
    out = res.stdout
    done()
  end)

  repo:git_async({ 'remote' }, nil, function(res)
    remotes = util.lines(res.stdout)
    done()
  end)
end

---@param ref vimdiffx.Ref
---@return string
local function label(ref)
  if ref.kind == 'remote' then
    return ref.name .. '  (remote branch)'
  elseif ref.kind == 'tag' then
    return ref.name .. '  (tag)'
  end

  return ref.name
end

--- Pick a ref of some kinds
---@param repo vimdiffx.Repo
---@param kinds table<string, boolean>
---@param prompt string
---@param cb fun(ref: vimdiffx.Ref)
---@param keep (fun(ref: vimdiffx.Ref): boolean)?
local function pick(repo, kinds, prompt, cb, keep)
  local items = vim.tbl_filter(function(ref)
    return kinds[ref.kind] and (not keep or keep(ref))
  end, (M.refs(repo)))

  if #items == 0 then
    util.warn('Nothing to pick')
    return
  end

  util.select(items, { prompt = prompt, format_item = label }, cb)
end

---@param repo vimdiffx.Repo
---@param ref string full refname
---@return boolean
local function exists(repo, ref)
  return repo:git({ 'show-ref', '--verify', '--quiet', ref }).ok
end

---@param repo vimdiffx.Repo
---@param name string
---@return boolean
local function valid_branch(repo, name)
  if repo:git({ 'check-ref-format', '--branch', name }).ok then
    return true
  end

  util.error(('Invalid branch name: %s'):format(name))
  return false
end

---@param repo vimdiffx.Repo
---@return string?
local function current(repo)
  local head = repo:head()

  if not head then
    util.error('Not on a branch (detached HEAD)')
  end

  return head
end

--- Switch to a branch, remote branch (through a local tracking branch) or any commit (detached)
---@param repo vimdiffx.Repo?
---@param rev string? branch / tag / commit; nil picks one
function M.checkout(repo, rev)
  repo = resolve(repo)

  if not repo then
    return
  end

  if not rev or rev == '' then
    pick(repo, { ['local'] = true, remote = true, tag = true }, 'Checkout', function(ref)
      M.checkout(repo, ref.ref)
    end, function(ref)
      return not ref.current
    end)
    return
  end

  local name = rev:match('^refs/heads/(.+)$') or (exists(repo, 'refs/heads/' .. rev) and rev)

  if name then
    repo:exec({ 'switch', name })
    return
  end

  local remote_branch = rev:match('^refs/remotes/(.+)$') or (exists(repo, 'refs/remotes/' .. rev) and rev)

  if remote_branch then
    local remotes = util.lines(repo:git({ 'remote' }).stdout)
    local _, branch = M.split_remote(remote_branch, remotes)

    if branch and exists(repo, 'refs/heads/' .. branch) then
      util.notify(('Switching to the existing local branch %s'):format(branch))
      repo:exec({ 'switch', branch })
    elseif branch then
      repo:exec({ 'switch', '--track', '-c', branch, remote_branch })
    end

    return
  end

  repo:exec({ 'switch', '--detach', (rev:gsub('^refs/tags/', '')) })
end

--- Create a branch (and switch to it unless `opts.checkout` is false)
---@param repo vimdiffx.Repo?
---@param name string? nil asks
---@param start string? start point (default HEAD)
---@param opts {checkout: boolean?}?
function M.create(repo, name, start, opts)
  opts = opts or {}
  repo = resolve(repo)

  if not repo then
    return
  end

  if not name or name == '' then
    util.input(start and ('New branch from %s: '):format(start) or 'New branch: ', nil, function(value)
      M.create(repo, value, start, opts)
    end)
    return
  end

  if not valid_branch(repo, name) then
    return
  end

  local args = opts.checkout == false and { 'branch', name } or { 'switch', '-c', name }

  if start and start ~= '' then
    args[#args + 1] = start
  end

  repo:exec(args)
end

--- Delete a local branch (unmerged: offers to force), or with `opts.remote` a branch on its remote
---@param repo vimdiffx.Repo?
---@param name string? nil picks one
---@param opts {force: boolean?, remote: boolean?}?
function M.delete(repo, name, opts)
  opts = opts or {}
  repo = resolve(repo)

  if not repo then
    return
  end

  if not name or name == '' then
    pick(repo, opts.remote and { remote = true } or { ['local'] = true }, 'Delete branch', function(ref)
      M.delete(repo, ref.name, opts)
    end, function(ref)
      return not ref.current
    end)
    return
  end

  if opts.remote then
    local remote, branch = M.split_remote(name, util.lines(repo:git({ 'remote' }).stdout))

    if not remote or not branch then
      util.error(('Not a remote branch: %s'):format(name))
      return
    end

    if util.confirm(('Delete branch %s on remote %s?'):format(branch, remote)) then
      repo:exec({ 'push', remote, '--delete', branch }, { progress = 'Deleting ' .. name })
    end

    return
  end

  if not util.confirm(('Delete branch %s?'):format(name)) then
    return
  end

  if opts.force then
    repo:exec({ 'branch', '-D', name })
    return
  end

  -- Run it here rather than through exec: an unmerged branch is a question for the user, not an error
  local res = repo:git({ 'branch', '-d', name })

  if res.ok then
    util.notify(git.output(res))
    repo:refresh()
  elseif res.stderr:find('not fully merged', 1, true) then
    if util.confirm(('Branch %s is not fully merged. Delete it anyway?'):format(name)) then
      repo:exec({ 'branch', '-D', name })
    end
  else
    util.error(git.output(res))
  end
end

--- Rename a branch
---@param repo vimdiffx.Repo?
---@param old string? default: the current branch
---@param new string? nil asks
function M.rename(repo, old, new)
  repo = resolve(repo)
  old = old or (repo and current(repo))

  if not repo or not old then
    return
  end

  if not new or new == '' then
    util.input(('Rename %s to: '):format(old), old, function(value)
      M.rename(repo, old, value)
    end)
    return
  end

  if new ~= old and valid_branch(repo, new) then
    repo:exec({ 'branch', '-m', old, new })
  end
end

--- Set (or pick, or unset) the upstream of a branch
---@param repo vimdiffx.Repo?
---@param branch string? default: the current branch
---@param upstream string|false? remote branch (origin/main); nil picks one; false unsets
function M.set_upstream(repo, branch, upstream)
  repo = resolve(repo)
  branch = branch or (repo and current(repo))

  if not repo or not branch then
    return
  end

  if upstream == false then
    repo:exec({ 'branch', '--unset-upstream', branch })
    return
  end

  if upstream and upstream ~= '' then
    repo:exec({ 'branch', '--set-upstream-to=' .. upstream, branch })
    return
  end

  local refs = M.refs(repo)
  local items = {}
  local has

  for _, ref in ipairs(refs) do
    if ref.kind == 'remote' then
      items[#items + 1] = { label = ref.name, value = ref.name }
    elseif ref.kind == 'local' and ref.name == branch and ref.upstream then
      has = ref.upstream
    end
  end

  if has then
    items[#items + 1] = { label = ('Unset (now %s)'):format(has), value = false }
  end

  if #items == 0 then
    util.warn('No remote branches; push the branch to create its upstream')
    return
  end

  util.select(items, {
    prompt = ('Upstream of %s'):format(branch),
    format_item = function(item)
      return item.label
    end,
  }, function(item)
    M.set_upstream(repo, branch, item.value)
  end)
end

--- Create a tag (annotated when there is a message)
---@param repo vimdiffx.Repo?
---@param name string? nil asks (then asks for an optional message)
---@param rev string? default HEAD
---@param opts {message: string?}?
function M.create_tag(repo, name, rev, opts)
  opts = opts or {}
  repo = resolve(repo)

  if not repo then
    return
  end

  if not name or name == '' then
    util.input(rev and ('New tag on %s: '):format(rev) or 'New tag: ', nil, function(value)
      vim.ui.input({ prompt = 'Tag message (empty: lightweight tag): ' }, function(message)
        if message ~= nil then
          M.create_tag(repo, value, rev, { message = message })
        end
      end)
    end)
    return
  end

  if not repo:git({ 'check-ref-format', 'refs/tags/' .. name }).ok then
    util.error(('Invalid tag name: %s'):format(name))
    return
  end

  local args = { 'tag' }

  if opts.message and opts.message ~= '' then
    vim.list_extend(args, { '-a', '-m', opts.message })
  end

  args[#args + 1] = name

  if rev and rev ~= '' then
    args[#args + 1] = rev
  end

  repo:exec(args)
end

--- Delete a local tag
---@param repo vimdiffx.Repo?
---@param name string? nil picks one
function M.delete_tag(repo, name)
  repo = resolve(repo)

  if not repo then
    return
  end

  if not name or name == '' then
    pick(repo, { tag = true }, 'Delete tag', function(ref)
      M.delete_tag(repo, ref.name)
    end)
    return
  end

  if util.confirm(('Delete tag %s?'):format(name)) then
    repo:exec({ 'tag', '-d', name })
  end
end

return M
