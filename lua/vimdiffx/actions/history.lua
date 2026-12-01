-- Rewriting history from the log: reset, fixup and reword of any commit.
-- Fixup and reword of older commits make a fixup! / amend! commit and fold it in with `rebase -i --autosquash`,
-- with the todo list accepted as-is (no editor), so the user only sees what matters: the message.
local sequencer = require('vimdiffx.actions.sequencer')
local util = require('vimdiffx.util')

local M = {}

---@param repo vimdiffx.Repo?
---@return vimdiffx.Repo?
local function resolve_repo(repo)
  return repo or require('vimdiffx.repo').get()
end

---@param repo vimdiffx.Repo
---@param rev string
---@return string? sha
local function resolve(repo, rev)
  local res = repo:git({ 'rev-parse', '--verify', '--quiet', rev .. '^{commit}' })

  if not res.ok then
    util.error('Unknown commit: ' .. rev)
    return nil
  end

  return vim.trim(res.stdout)
end

---@param repo vimdiffx.Repo
---@param sha string
---@return boolean
local function is_root(repo, sha)
  return not repo:git({ 'rev-parse', '--verify', '--quiet', sha .. '^' }).ok
end

---@param repo vimdiffx.Repo
---@param sha string
---@return string
local function describe(repo, sha)
  local subject = vim.trim(repo:git({ 'log', '-1', '--format=%s', sha }).stdout)

  return ('%s "%s"'):format(util.short(sha), subject)
end

---@param repo vimdiffx.Repo
---@param sha string
---@return boolean
local function is_ancestor_of_head(repo, sha)
  return repo:git({ 'merge-base', '--is-ancestor', sha, 'HEAD' }).ok
end

--- Fold fixup! / amend! commits into their targets: `rebase -i --autosquash` from just below `sha`.
--- Stopping on conflicts is reported as a stop and opens the Git tab on them.
---@param repo vimdiffx.Repo
---@param sha string
local function autosquash(repo, sha)
  local args = { '-c', 'sequence.editor=:', 'rebase', '--interactive', '--autosquash', '--autostash' }

  -- Keep merges in between as merges instead of flattening them
  local merges = repo:git({ 'rev-list', '--merges', '--max-count=1', sha .. '..HEAD' })

  if merges.ok and vim.trim(merges.stdout) ~= '' then
    table.insert(args, '--rebase-merges')
  end

  table.insert(args, is_root(repo, sha) and '--root' or (sha .. '^'))

  repo:exec(args, {
    -- An editor from the user's environment would win over sequence.editor
    env = { GIT_SEQUENCE_EDITOR = ':' },
    progress = 'Rebasing',
    notify = false,
    expected = sequencer.stopped_on_conflicts,
    on_done = sequencer.after(repo),
  })
end

local modes = {
  { mode = 'soft', desc = 'keep the changes staged (index and work tree untouched)' },
  { mode = 'mixed', desc = 'keep the changes in the work tree, unstaged' },
  { mode = 'hard', desc = 'discard every change: index and work tree become the commit' },
}

--- Move the current branch (or detached HEAD) to a commit
---@param repo vimdiffx.Repo?
---@param rev string
---@param mode 'soft'|'mixed'|'hard'? nil asks
function M.reset(repo, rev, mode)
  repo = resolve_repo(repo)

  if not repo then
    return
  end

  local sha = resolve(repo, rev)

  if not sha then
    return
  end

  local target = repo:head() or 'HEAD'

  local function run(m)
    if m == 'hard' and not util.confirm(('Reset %s to %s and DISCARD all uncommitted changes?'):format(target, describe(repo, sha))) then
      return
    end

    repo:exec({ 'reset', '--' .. m, sha }, { notify = false })
  end

  if mode then
    run(mode)
    return
  end

  util.select(modes, {
    prompt = ('Reset %s to %s'):format(target, util.short(sha)),
    format_item = function(item)
      return ('%-5s  %s'):format(item.mode, item.desc)
    end,
  }, function(item)
    run(item.mode)
  end)
end

--- Fold the staged changes into a commit: `commit --fixup`, then (if wanted) an autosquash rebase
---@param repo vimdiffx.Repo?
---@param rev string
function M.fixup(repo, rev)
  repo = resolve_repo(repo)

  if not repo then
    return
  end

  local sha = resolve(repo, rev)

  if not sha then
    return
  end

  if repo:git({ 'diff', '--cached', '--quiet' }).ok then
    util.warn('Nothing staged to fix up ' .. util.short(sha) .. ' with')
    return
  end

  if not is_ancestor_of_head(repo, sha) then
    util.warn(util.short(sha) .. ' is not part of the current branch')
    return
  end

  repo:exec({ 'commit', '--no-verify', '--fixup=' .. sha }, {
    notify = false,
    on_done = function(res)
      if not res.ok then
        return
      end

      if util.confirm(('Fixup commit created. Squash it into %s now (rebase)?'):format(describe(repo, sha))) then
        autosquash(repo, sha)
      end
    end,
  })
end

--- Edit a commit message. HEAD: `commit --amend`; older commits: an amend! commit folded in by an autosquash rebase.
---@param repo vimdiffx.Repo?
---@param rev string
function M.reword(repo, rev)
  repo = resolve_repo(repo)

  if not repo then
    return
  end

  local sha = resolve(repo, rev)

  if not sha then
    return
  end

  local head = vim.trim(repo:git({ 'rev-parse', 'HEAD' }).stdout)

  -- --only: the staged changes stay out of the amended commit
  if sha == head then
    repo:exec({ 'commit', '--amend', '--only', '--allow-empty', '--no-verify' }, { editor = true, notify = false })
    return
  end

  if not is_ancestor_of_head(repo, sha) then
    util.warn(util.short(sha) .. ' is not part of the current branch')
    return
  end

  -- The editor opens on the commit's message; the rebase then applies it without asking again.
  -- reword: commits no changes, whatever is staged
  repo:exec({ 'commit', '--allow-empty', '--no-verify', '--fixup=reword:' .. sha }, {
    editor = true,
    notify = false,
    on_done = function(res)
      if res.ok then
        autosquash(repo, sha)
      end
    end,
  })
end

return M
