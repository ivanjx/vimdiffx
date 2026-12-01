-- Stash operations
local sequencer = require('vimdiffx.actions.sequencer')
local util = require('vimdiffx.util')

local M = {}

---@param repo vimdiffx.Repo?
---@return vimdiffx.Repo?
local function resolve(repo)
  return repo or require('vimdiffx.repo').get()
end

---@class vimdiffx.StashPushOpts
---@field message string?
---@field include_untracked boolean? also stash untracked files
---@field staged boolean? only staged changes
---@field keep_index boolean? leave staged changes in place
---@field paths string[]? only these paths

--- Stash changes
---@param repo vimdiffx.Repo?
---@param opts vimdiffx.StashPushOpts?
function M.push(repo, opts)
  opts = opts or {}
  repo = resolve(repo)

  if not repo then
    return
  end

  local args = { 'stash', 'push' }

  if opts.include_untracked then
    args[#args + 1] = '--include-untracked'
  end

  if opts.staged then
    args[#args + 1] = '--staged'
  end

  if opts.keep_index then
    args[#args + 1] = '--keep-index'
  end

  if opts.message and opts.message ~= '' then
    vim.list_extend(args, { '-m', opts.message })
  end

  if opts.paths and #opts.paths > 0 then
    args[#args + 1] = '--'
    vim.list_extend(args, opts.paths)
  end

  repo:exec(args)
end

--- Apply a stash and keep it
---@param repo vimdiffx.Repo?
---@param ref string? default stash@{0}
---@param opts {index: boolean?}? index: restore staged changes as staged
function M.apply(repo, ref, opts)
  opts = opts or {}
  repo = resolve(repo)

  if not repo then
    return
  end

  local args = { 'stash', 'apply' }

  if opts.index then
    args[#args + 1] = '--index'
  end

  args[#args + 1] = ref or 'stash@{0}'
  repo:exec(args, { expected = sequencer.stopped_on_conflicts, on_done = sequencer.after(repo) })
end

--- Apply a stash and drop it
---@param repo vimdiffx.Repo?
---@param ref string? default stash@{0}
function M.pop(repo, ref)
  repo = resolve(repo)

  if repo then
    -- On conflicts git keeps the stash
    repo:exec({ 'stash', 'pop', ref or 'stash@{0}' }, { expected = sequencer.stopped_on_conflicts, on_done = sequencer.after(repo) })
  end
end

--- Delete a stash (asks first)
---@param repo vimdiffx.Repo?
---@param ref string? default stash@{0}
function M.drop(repo, ref)
  repo = resolve(repo)
  ref = ref or 'stash@{0}'

  if repo and util.confirm(('Drop %s? Its changes will be lost.'):format(ref)) then
    repo:exec({ 'stash', 'drop', ref })
  end
end

--- Create a branch at the stash's base commit, apply the stash there and drop it
---@param repo vimdiffx.Repo?
---@param ref string? default stash@{0}
---@param name string? nil asks
function M.branch(repo, ref, name)
  repo = resolve(repo)
  ref = ref or 'stash@{0}'

  if not repo then
    return
  end

  if not name or name == '' then
    util.input(('Branch from %s: '):format(ref), nil, function(value)
      M.branch(repo, ref, value)
    end)
    return
  end

  if not repo:git({ 'check-ref-format', '--branch', name }).ok then
    util.error(('Invalid branch name: %s'):format(name))
    return
  end

  repo:exec({ 'stash', 'branch', name, ref })
end

return M
