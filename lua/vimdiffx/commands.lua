-- :Vdx {subcommand} [args]
local util = require('vimdiffx.util')

local M = {}

---@return vimdiffx.Repo?
local function repo()
  return require('vimdiffx.repo').get()
end

--- Branch, tag and remote branch names for completion
---@return string[]
local function refs()
  local r = require('vimdiffx.repo').find()

  if not r then
    return {}
  end

  local res = r:git({ 'for-each-ref', '--format=%(refname:short)', 'refs/heads', 'refs/remotes', 'refs/tags' })
  local names = util.lines(res.stdout)
  table.insert(names, 1, 'HEAD')

  return names
end

local function complete_refs(lead)
  return vim.tbl_filter(function(name)
    return vim.startswith(name, lead)
  end, refs())
end

local function complete_files(lead)
  return vim.fn.getcompletion(lead, 'file')
end

---@class vimdiffx.Subcommand
---@field run fun(args: string[], cmd: vim.api.keyset.create_user_command.command_args)
---@field complete (fun(lead: string): string[])?
---@field desc string

---@type table<string, vimdiffx.Subcommand>
M.subcommands = {
  status = {
    desc = 'Toggle the Git tab (changes, branches, stashes)',
    run = function()
      require('vimdiffx.views.status').toggle()
    end,
  },

  branches = {
    desc = 'Git tab, branches list',
    run = function()
      require('vimdiffx.views.status').open(nil, 'branches')
    end,
  },

  stash = {
    desc = 'Git tab, stash list',
    run = function()
      require('vimdiffx.views.status').open(nil, 'stashes')
    end,
  },

  init = {
    desc = 'Initialize a git repository [in a folder, default: the cwd] and open the Git tab',
    complete = function(lead)
      return vim.fn.getcompletion(lead, 'dir')
    end,
    run = function(args)
      local r = require('vimdiffx.repo').init(args[1] or vim.fn.getcwd())

      if r then
        require('vimdiffx.views.status').open(r)
      end
    end,
  },

  diff = {
    desc = 'Diff tab: [rev | rev..rev | rev...rev] [--cached] [-- paths]',
    complete = complete_refs,
    run = function(args)
      require('vimdiffx.views.diff').open(args)
    end,
  },

  show = {
    desc = 'Changes of a commit in a diff tab',
    complete = complete_refs,
    run = function(args)
      local r = repo()

      if r then
        require('vimdiffx.views.diff').open_commit(r, args[1] or 'HEAD')
      end
    end,
  },

  log = {
    desc = 'Commit graph (git log arguments allowed)',
    complete = complete_refs,
    run = function(args)
      require('vimdiffx.views.log').open({ args = args })
    end,
  },

  history = {
    desc = 'History of a file (default: the current one) or folder',
    complete = complete_files,
    run = function(args)
      require('vimdiffx.views.log').history(args[1])
    end,
  },

  blame = {
    desc = 'Toggle the blame side panel of the current file',
    run = function()
      require('vimdiffx.views.blame').toggle()
    end,
  },

  conflicts = {
    desc = 'Resolve merge conflicts (a file, or the first conflicted one)',
    complete = complete_files,
    run = function(args)
      require('vimdiffx.views.merge').open(nil, args[1])
    end,
  },

  commit = {
    desc = 'Commit (git commit arguments allowed, e.g. --amend)',
    run = function(args)
      require('vimdiffx.actions.commit').commit(nil, { args = args })
    end,
  },

  push = {
    desc = 'Push (git push arguments allowed)',
    complete = complete_refs,
    run = function(args)
      require('vimdiffx.actions.remote').push(nil, { args = args })
    end,
  },

  pull = {
    desc = 'Pull (git pull arguments allowed)',
    complete = complete_refs,
    run = function(args)
      require('vimdiffx.actions.remote').pull(nil, { args = args })
    end,
  },

  fetch = {
    desc = 'Fetch (git fetch arguments allowed; default: all remotes, prune)',
    run = function(args)
      require('vimdiffx.actions.remote').fetch(nil, { args = args })
    end,
  },

  checkout = {
    desc = 'Switch to a branch / commit (pick one when no argument)',
    complete = complete_refs,
    run = function(args)
      require('vimdiffx.actions.branch').checkout(nil, args[1])
    end,
  },

  branch = {
    desc = 'Create a branch [name] [start point] and switch to it',
    complete = complete_refs,
    run = function(args)
      require('vimdiffx.actions.branch').create(nil, args[1], args[2])
    end,
  },

  merge = {
    desc = 'Merge a branch into the current one (pick one when no argument)',
    complete = complete_refs,
    run = function(args)
      require('vimdiffx.actions.sequencer').merge(nil, args[1], { args = vim.list_slice(args, 2) })
    end,
  },

  rebase = {
    desc = 'Rebase onto a branch [-i for interactive]',
    complete = complete_refs,
    run = function(args)
      local interactive = vim.tbl_contains(args, '-i') or vim.tbl_contains(args, '--interactive')
      local rest = vim.tbl_filter(function(a)
        return a ~= '-i' and a ~= '--interactive'
      end, args)

      require('vimdiffx.actions.sequencer').rebase(nil, rest[1], { interactive = interactive })
    end,
  },

  cherrypick = {
    desc = 'Cherry-pick commits',
    complete = complete_refs,
    run = function(args)
      require('vimdiffx.actions.sequencer').cherry_pick(nil, args)
    end,
  },

  revert = {
    desc = 'Revert commits',
    complete = complete_refs,
    run = function(args)
      require('vimdiffx.actions.sequencer').revert(nil, args)
    end,
  },

  continue = {
    desc = 'Continue the merge / rebase / cherry-pick / revert in progress',
    run = function()
      require('vimdiffx.actions.sequencer').continue(nil)
    end,
  },

  abort = {
    desc = 'Abort the merge / rebase / cherry-pick / revert in progress',
    run = function()
      require('vimdiffx.actions.sequencer').abort(nil)
    end,
  },

  skip = {
    desc = 'Skip the current commit of a rebase / cherry-pick / revert',
    run = function()
      require('vimdiffx.actions.sequencer').skip(nil)
    end,
  },

  stage = {
    desc = 'Stage the current file (or the selected lines)',
    run = function(_, cmd)
      M.file_op('stage', cmd)
    end,
  },

  unstage = {
    desc = 'Unstage the current file (or the selected lines)',
    run = function(_, cmd)
      M.file_op('unstage', cmd)
    end,
  },

  discard = {
    desc = 'Discard the changes of the current file (or the selected lines)',
    run = function(_, cmd)
      M.file_op('discard', cmd)
    end,
  },

  git = {
    desc = 'Run any git command (git uses this Nvim as its editor)',
    complete = function(lead)
      local cmds = { 'add', 'bisect', 'branch', 'checkout', 'cherry-pick', 'clean', 'commit', 'diff', 'fetch', 'log',
        'merge', 'mv', 'pull', 'push', 'rebase', 'reset', 'restore', 'revert', 'rm', 'show', 'stash', 'status', 'switch',
        'tag', 'worktree' }

      return vim.tbl_filter(function(c)
        return vim.startswith(c, lead)
      end, cmds)
    end,
    run = function(args)
      local r = repo()

      if r then
        r:exec(args, { editor = true, progress = 'git ' .. (args[1] or '') })
      end
    end,
  },
}

--- Stage / unstage / discard the current buffer's file, or the lines of a range
---@param op 'stage'|'unstage'|'discard'
---@param cmd vim.api.keyset.create_user_command.command_args
function M.file_op(op, cmd)
  local r = repo()

  if not r then
    return
  end

  local info = require('vimdiffx.buffers').info(0)
  local path = info and info.path or r:rel(vim.api.nvim_buf_get_name(0))

  if not path then
    util.error('The current buffer is not a file of the repository')
    return
  end

  if op == 'discard' and cmd.range == 0 and not util.confirm('Discard all changes to ' .. path .. '?') then
    return
  end

  local range = cmd.range > 0 and { cmd.line1, cmd.line2, partial = true } or nil
  local ok, why = require('vimdiffx.hunks')[op](r, path, range)

  if not ok and why then
    util.warn(('Nothing to %s: %s'):format(op, why))
  end

  r:refresh()
end

---@param cmd vim.api.keyset.create_user_command.command_args
local function run(cmd)
  local name = cmd.fargs[1] or 'status'
  local sub = M.subcommands[name]

  if not sub then
    util.error('Unknown subcommand: ' .. name)
    return
  end

  sub.run(vim.list_slice(cmd.fargs, 2), cmd)
end

---@param lead string
---@param line string
---@return string[]
local function complete(lead, line)
  local words = vim.split(line, '%s+', { trimempty = true })
  local first = #words == 1 or (#words == 2 and lead ~= '')

  if first then
    return vim.tbl_filter(function(name)
      return vim.startswith(name, lead)
    end, vim.tbl_keys(M.subcommands))
  end

  local sub = M.subcommands[words[2]]

  return sub and sub.complete and sub.complete(lead) or {}
end

function M.setup()
  vim.api.nvim_create_user_command('Vdx', run, {
    nargs = '*',
    range = true,
    complete = complete,
    desc = 'vimdiffx: git',
  })
end

return M
