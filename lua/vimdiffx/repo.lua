local config = require('vimdiffx.config')
local git = require('vimdiffx.git')
local util = require('vimdiffx.util')

---@class vimdiffx.StatusEntry
---@field path string repo-relative, forward slashes
---@field orig string? source path of a rename / copy
---@field x string index status: '.' unchanged, M A D R C T, '?' untracked, U / A / D for conflicts
---@field y string worktree status, same letters
---@field kind 'changed'|'renamed'|'unmerged'|'untracked'
---@field submodule boolean
---@field conflict string? two-letter conflict code: UU AA DD AU UA DU UD

---@class vimdiffx.Branch
---@field oid string? HEAD commit, nil before the first commit
---@field head string? branch name, nil when detached
---@field detached boolean
---@field upstream string?
---@field ahead integer
---@field behind integer

---@class vimdiffx.RepoState
---@field kind 'merge'|'rebase'|'am'|'cherry-pick'|'revert'|'bisect'
---@field head string? commit being merged / picked / reverted
---@field head_name string? branch being rebased
---@field onto string? rebase target commit
---@field step integer? current rebase step
---@field total integer? number of rebase steps
---@field interactive boolean?

---@class vimdiffx.Status
---@field branch vimdiffx.Branch
---@field staged vimdiffx.StatusEntry[]
---@field unstaged vimdiffx.StatusEntry[]
---@field untracked vimdiffx.StatusEntry[]
---@field conflicts vimdiffx.StatusEntry[]
---@field by_path table<string, vimdiffx.StatusEntry>
---@field stash_count integer
---@field state vimdiffx.RepoState?

---@class vimdiffx.Repo
---@field root string worktree root, forward slashes
---@field gitdir string
---@field common_dir string
---@field name string root folder name
---@field status vimdiffx.Status? last refresh result
local Repo = {}
Repo.__index = Repo

local M = { Repo = Repo }

---@type table<string, vimdiffx.Repo>
local by_root = {}

---@type table<string, string|false>
local root_of_dir = {}

--- Parse `git status --porcelain=v2 --branch --show-stash -z`
---@param out string
---@return vimdiffx.Status
function M.parse_status(out)
  ---@type vimdiffx.Status
  local status = {
    branch = { detached = false, ahead = 0, behind = 0 },
    staged = {},
    unstaged = {},
    untracked = {},
    conflicts = {},
    by_path = {},
    stash_count = 0,
  }

  local records = vim.split(out, '\0', { plain = true })
  local i = 1

  local function add(entry)
    status.by_path[entry.path] = entry

    if entry.kind == 'untracked' then
      status.untracked[#status.untracked + 1] = entry
    elseif entry.kind == 'unmerged' then
      status.conflicts[#status.conflicts + 1] = entry
    else
      if entry.x ~= '.' then
        status.staged[#status.staged + 1] = entry
      end

      if entry.y ~= '.' then
        status.unstaged[#status.unstaged + 1] = entry
      end
    end
  end

  while i <= #records do
    local rec = records[i]
    local kind = rec:sub(1, 1)

    if kind == '#' then
      local key, value = rec:match('^# (%S+) (.*)$')

      if key == 'branch.oid' then
        status.branch.oid = value ~= '(initial)' and value or nil
      elseif key == 'branch.head' then
        status.branch.detached = value == '(detached)'
        status.branch.head = not status.branch.detached and value or nil
      elseif key == 'branch.upstream' then
        status.branch.upstream = value
      elseif key == 'branch.ab' then
        local ahead, behind = value:match('^%+(%d+) %-(%d+)$')
        status.branch.ahead = tonumber(ahead) or 0
        status.branch.behind = tonumber(behind) or 0
      elseif key == 'stash' then
        status.stash_count = tonumber(value) or 0
      end
    elseif kind == '1' then
      local xy, sub, path = rec:match('^1 (..) (%S+) %S+ %S+ %S+ %S+ %S+ (.*)$')

      if xy then
        add({ path = path, x = xy:sub(1, 1), y = xy:sub(2, 2), kind = 'changed', submodule = sub:sub(1, 1) == 'S' })
      end
    elseif kind == '2' then
      local xy, sub, path = rec:match('^2 (..) (%S+) %S+ %S+ %S+ %S+ %S+ %S+ (.*)$')
      i = i + 1

      if xy then
        add({
          path = path,
          orig = records[i],
          x = xy:sub(1, 1),
          y = xy:sub(2, 2),
          kind = 'renamed',
          submodule = sub:sub(1, 1) == 'S',
        })
      end
    elseif kind == 'u' then
      local xy, sub, path = rec:match('^u (..) (%S+) %S+ %S+ %S+ %S+ %S+ %S+ %S+ (.*)$')

      if xy then
        add({
          path = path,
          x = xy:sub(1, 1),
          y = xy:sub(2, 2),
          kind = 'unmerged',
          conflict = xy,
          submodule = sub:sub(1, 1) == 'S',
        })
      end
    elseif kind == '?' then
      add({ path = rec:sub(3), x = '?', y = '?', kind = 'untracked', submodule = false })
    end

    i = i + 1
  end

  local function by_path(a, b)
    return a.path < b.path
  end

  table.sort(status.staged, by_path)
  table.sort(status.unstaged, by_path)
  table.sort(status.untracked, by_path)
  table.sort(status.conflicts, by_path)

  return status
end

--- Closest existing folder of a file or folder path (nil when none exists)
---@param path string
---@return string?
local function dir_of(path)
  path = util.normalize(vim.fn.fnamemodify(path, ':p'))

  -- A file, or a path that no longer exists (deleted file): look from the closest existing folder
  while path and vim.fn.isdirectory(path) == 0 do
    local parent = util.normalize(vim.fn.fnamemodify(path, ':h'))
    path = parent ~= path and parent or nil
  end

  return path
end

--- Folder of the current buffer's file, else the cwd
---@return string
local function current_dir()
  local name = vim.api.nvim_buf_get_name(0)

  if name ~= '' and vim.bo.buftype == '' and not name:match('^%a[%w+.-]+://') then
    return vim.fn.fnamemodify(name, ':p:h')
  end

  return vim.fn.getcwd()
end

--- Forget the folders found outside any repo: one may have been initialized since
local function forget_missing()
  for dir, root in pairs(root_of_dir) do
    if root == false then
      root_of_dir[dir] = nil
    end
  end
end

--- The repo containing a file or folder. Without `path`: the current buffer's repo, else the cwd's.
---@param path string?
---@return vimdiffx.Repo?
function M.find(path)
  if not path then
    local info = require('vimdiffx.buffers').info(0)

    if info then
      return by_root[info.root]
    end

    path = current_dir()
  end

  path = dir_of(path)

  if not path then
    return nil
  end

  local root = root_of_dir[path]

  if root == nil then
    local res = git.run({ 'rev-parse', '--path-format=absolute', '--show-toplevel', '--git-dir', '--git-common-dir' }, { cwd = path })
    local lines = util.lines(res.stdout)

    if not res.ok or #lines < 3 then
      root_of_dir[path] = false
      return nil
    end

    root = util.normalize(lines[1])
    root_of_dir[path] = root

    if not by_root[root] then
      by_root[root] = M.new(root, util.normalize(lines[2]), util.normalize(lines[3]))
    end
  end

  return root and by_root[root] or nil
end

--- `git init` a folder; returns its repo
---@param dir string
---@return vimdiffx.Repo?
function M.init(dir)
  dir = util.normalize(vim.fn.fnamemodify(dir, ':p'))

  if vim.fn.isdirectory(dir) == 0 and vim.fn.mkdir(dir, 'p') == 0 then
    util.error('Cannot create ' .. dir)
    return nil
  end

  local res = git.run({ 'init' }, { cwd = dir })

  if not res.ok then
    util.error(git.output(res))
    return nil
  end

  forget_missing()
  util.notify('Initialized a git repository in ' .. dir)

  return M.find(dir)
end

--- Like find, offering to initialize a repo when there is none
---@param path string?
---@return vimdiffx.Repo?
function M.get(path)
  local repo = M.find(path)

  if repo then
    return repo
  end

  -- Cached misses may be stale: the folder could have been initialized outside of vimdiffx
  forget_missing()
  repo = M.find(path)

  if repo then
    return repo
  end

  local dir = dir_of(path or vim.fn.getcwd())

  -- Without `path`, init the cwd unless the current file lives outside of it
  if not path then
    local cwd = util.normalize(vim.fn.getcwd())
    local file_dir = util.normalize(current_dir())

    if file_dir ~= cwd and not vim.startswith(file_dir, cwd .. '/') then
      dir = file_dir
    end
  end

  if dir and util.confirm('Not inside a git repository. Initialize one in ' .. dir .. '?') then
    return M.init(dir)
  end

  return nil
end

---@param root string
---@return vimdiffx.Repo?
function M.by_root(root)
  return by_root[root]
end

---@return vimdiffx.Repo[]
function M.all()
  return vim.tbl_values(by_root)
end

---@param root string
---@param gitdir string
---@param common_dir string
---@return vimdiffx.Repo
function M.new(root, gitdir, common_dir)
  local repo = setmetatable({
    root = root,
    gitdir = gitdir,
    common_dir = common_dir,
    name = vim.fn.fnamemodify(root, ':t'),
    status = nil,
    _subscribers = {},
    _next_sub = 0,
    _waiters = {},
    _refreshing = false,
    _dirty = false,
    _running = 0,
    _refresh_gen = 0,
    _event_gen = 0,
  }, Repo)

  repo:_watch()

  return repo
end

--- Run git in the repo root and wait
---@param args string[]
---@param opts vimdiffx.RunOpts?
---@return vimdiffx.GitResult
function Repo:git(args, opts)
  return git.run(args, vim.tbl_extend('force', opts or {}, { cwd = self.root }))
end

--- Run git in the repo root in the background
---@param args string[]
---@param opts vimdiffx.RunOpts?
---@param cb fun(res: vimdiffx.GitResult)
function Repo:git_async(args, opts, cb)
  git.run_async(args, vim.tbl_extend('force', opts or {}, { cwd = self.root }), cb)
end

--- A user-visible git command (see git.exec); the repo refreshes when it finishes, before `on_done`
---@param args string[]
---@param opts vimdiffx.ExecOpts|{}?
function Repo:exec(args, opts)
  opts = opts or {}
  local on_done = opts.on_done

  -- The watcher leaves refreshing to the command while it runs
  self._running = self._running + 1

  git.exec(args, vim.tbl_extend('force', opts, {
    cwd = self.root,
    on_done = function(res)
      self._running = self._running - 1

      -- git may have rewritten work tree files, whether it succeeded or not
      self:_reload_files()

      self:refresh(function()
        if on_done then
          on_done(res)
        end
      end)
    end,
  }))
end

--- Reload the repo's unmodified file buffers whose files changed on disk, without prompting
function Repo:_reload_files()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' and not vim.bo[buf].modified then
      local name = vim.api.nvim_buf_get_name(buf)

      if name ~= '' and self:rel(name) then
        -- 'autoread' makes checktime reload instead of asking
        local autoread = vim.api.nvim_get_option_value('autoread', { scope = 'local', buf = buf })
        vim.api.nvim_set_option_value('autoread', true, { scope = 'local', buf = buf })

        vim.cmd('silent! checktime ' .. buf)

        if vim.api.nvim_buf_is_valid(buf) then
          vim.api.nvim_set_option_value('autoread', autoread, { scope = 'local', buf = buf })
        end
      end
    end
  end
end

--- Repo-relative path of an absolute path (nil when outside the repo)
---@param path string
---@return string?
function Repo:rel(path)
  path = util.normalize(vim.fn.fnamemodify(path, ':p'))
  local root = self.root .. '/'

  -- Windows paths are case-insensitive
  if util.is_windows then
    if path:sub(1, #root):lower() == root:lower() then
      return path:sub(#root + 1)
    end
  elseif path:sub(1, #root) == root then
    return path:sub(#root + 1)
  end

  return nil
end

---@param rel string
---@return string
function Repo:abs(rel)
  return self.root .. '/' .. rel
end

---@param name string
---@return boolean
local function exists(dir, name)
  return vim.uv.fs_stat(dir .. '/' .. name) ~= nil
end

---@return string?
local function read_line(dir, name)
  local f = io.open(dir .. '/' .. name, 'r')

  if not f then
    return nil
  end

  local line = f:read('*l')
  f:close()

  return line and vim.trim(line) or nil
end

--- Merge / rebase / cherry-pick / revert / bisect in progress
---@return vimdiffx.RepoState?
function Repo:state()
  local dir = self.gitdir

  if exists(dir, 'rebase-merge') then
    return {
      kind = 'rebase',
      interactive = exists(dir, 'rebase-merge/interactive'),
      head_name = (read_line(dir, 'rebase-merge/head-name') or ''):gsub('^refs/heads/', ''),
      onto = read_line(dir, 'rebase-merge/onto'),
      step = tonumber(read_line(dir, 'rebase-merge/msgnum') or ''),
      total = tonumber(read_line(dir, 'rebase-merge/end') or ''),
      head = read_line(dir, 'rebase-merge/stopped-sha'),
    }
  end

  if exists(dir, 'rebase-apply') then
    if exists(dir, 'rebase-apply/applying') then
      return { kind = 'am' }
    end

    return {
      kind = 'rebase',
      interactive = false,
      head_name = (read_line(dir, 'rebase-apply/head-name') or ''):gsub('^refs/heads/', ''),
      onto = read_line(dir, 'rebase-apply/onto'),
      step = tonumber(read_line(dir, 'rebase-apply/next') or ''),
      total = tonumber(read_line(dir, 'rebase-apply/last') or ''),
    }
  end

  if exists(dir, 'MERGE_HEAD') then
    return { kind = 'merge', head = read_line(dir, 'MERGE_HEAD') }
  end

  if exists(dir, 'CHERRY_PICK_HEAD') then
    return { kind = 'cherry-pick', head = read_line(dir, 'CHERRY_PICK_HEAD') }
  end

  if exists(dir, 'REVERT_HEAD') then
    return { kind = 'revert', head = read_line(dir, 'REVERT_HEAD') }
  end

  if exists(dir, 'BISECT_LOG') then
    return { kind = 'bisect' }
  end

  return nil
end

---@return string[]
function Repo:_status_args()
  return {
    'status',
    '--porcelain=v2',
    '--branch',
    '--show-stash',
    '-z',
    '--untracked-files=' .. (config.options.status.untracked or 'all'),
  }
end

function Repo:_notify()
  require('vimdiffx.buffers').reload_moving(self)

  for _, fn in pairs(vim.deepcopy(self._subscribers, true)) do
    local ok, err = pcall(fn, self)

    if not ok then
      util.error('Refresh handler failed: ' .. tostring(err))
    end
  end

  local waiters = self._waiters
  self._waiters = {}

  for _, fn in ipairs(waiters) do
    fn(self)
  end

  vim.api.nvim_exec_autocmds('User', { pattern = 'VimdiffxRefresh', data = { root = self.root }, modeline = false })
end

--- Reload the status in the background; subscribers (and `cb`) run once it is in
---@param cb fun(repo: vimdiffx.Repo)?
function Repo:refresh(cb)
  if cb then
    self._waiters[#self._waiters + 1] = cb
  end

  if self._refreshing then
    self._dirty = true
    return
  end

  self._refreshing = true
  self._refresh_gen = self._refresh_gen + 1

  self:git_async(self:_status_args(), nil, function(res)
    self._refreshing = false

    if res.ok then
      self.status = M.parse_status(res.stdout)
      self.status.state = self:state()
    end

    -- Something changed while git was running: go again before telling anyone
    if self._dirty then
      self._dirty = false
      self:refresh()
      return
    end

    self:_notify()
  end)
end

--- Reload the status and wait for it
---@return vimdiffx.Status?
function Repo:refresh_sync()
  local res = self:git(self:_status_args())
  self._refresh_gen = self._refresh_gen + 1

  if res.ok then
    self.status = M.parse_status(res.stdout)
    self.status.state = self:state()
    self:_notify()
  end

  return self.status
end

--- Call `fn(repo)` after every refresh; returns the function that unsubscribes
---@param fn fun(repo: vimdiffx.Repo)
---@return fun()
function Repo:subscribe(fn)
  self._next_sub = self._next_sub + 1
  local id = self._next_sub
  self._subscribers[id] = fn

  return function()
    self._subscribers[id] = nil
  end
end

---@return boolean
function Repo:watched()
  return next(self._subscribers) ~= nil
end

--- Current branch name, nil when detached
---@return string?
function Repo:head()
  if not self.status then
    self:refresh_sync()
  end

  return self.status and self.status.branch.head
end

-- Refresh when git writes to its folder (index, HEAD, refs, MERGE_HEAD, ...)
function Repo:_watch()
  -- Skipped while a command runs (it refreshes when done) and when a refresh started since the last change
  local trigger = util.debounce(150, function()
    if self:watched() and self._running == 0 and self._refresh_gen == self._event_gen then
      self:refresh()
    end
  end)

  local dirs = { self.gitdir }

  if self.common_dir ~= self.gitdir then
    dirs[#dirs + 1] = self.common_dir
  end

  self._watchers = {}

  for _, dir in ipairs(dirs) do
    local handle = vim.uv.new_fs_event()

    if handle then
      local ok = handle:start(dir, { recursive = true }, function(err, filename)
        if err then
          return
        end

        filename = (filename or ''):gsub('\\', '/')

        if filename:match('^objects/') or filename:match('^logs/') or filename:match('%.lock$') then
          return
        end

        self._event_gen = self._refresh_gen
        trigger()
      end)

      if ok then
        self._watchers[#self._watchers + 1] = handle
      else
        handle:close()
      end
    end
  end
end

-- Roots waiting for the debounced refresh; `true` = every repo
---@type table<string, true>|true
local pending = {}

local flush_watched = util.debounce(100, function()
  local roots = pending
  pending = {}

  for root, repo in pairs(by_root) do
    if repo:watched() and (roots == true or roots[root]) then
      repo:refresh()
    end
  end
end)

--- Refresh a watched repo soon (nil: all of them); calls close together share one refresh
---@param root string?
local function refresh_watched(root)
  if not root then
    pending = true
  elseif pending ~= true then
    pending[root] = true
  end

  flush_watched()
end

local group = vim.api.nvim_create_augroup('vimdiffx.repo', { clear = true })

-- Work tree edits git cannot tell us about
vim.api.nvim_create_autocmd('BufWritePost', {
  group = group,
  callback = function(ev)
    if vim.bo[ev.buf].buftype ~= '' then
      return
    end

    local file = util.normalize(vim.fn.fnamemodify(ev.match, ':p'))

    for root, repo in pairs(by_root) do
      if repo:rel(file) then
        refresh_watched(root)
      end
    end
  end,
})

vim.api.nvim_create_autocmd({ 'FocusGained', 'ShellCmdPost', 'TermLeave', 'TermClose' }, {
  group = group,
  callback = function()
    -- A shell command may have run `git init`
    forget_missing()
    refresh_watched()
  end,
})

return M
