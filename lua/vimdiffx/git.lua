local config = require('vimdiffx.config')
local util = require('vimdiffx.util')

local M = {}

---@class vimdiffx.GitResult
---@field code integer
---@field ok boolean
---@field stdout string
---@field stderr string
---@field cmd string[]

---@class vimdiffx.RunOpts
---@field cwd string?
---@field stdin string?
---@field env table<string, string>?
---@field raw boolean? keep output bytes as-is (file contents); otherwise CRLF becomes LF

-- Applied to every command: stable output whatever the user's git config says
local base_args = {
  '--no-pager',
  '-c', 'core.quotepath=false',
  '-c', 'color.ui=never',
  '-c', 'advice.detachedHead=false',
  '-c', 'advice.statusHints=false',
}

local base_env = {
  GIT_TERMINAL_PROMPT = '0', -- fail instead of waiting on a prompt nobody can answer
  GIT_OPTIONAL_LOCKS = '0',  -- status / diff never take index.lock behind the user's back
  LC_ALL = 'C',              -- untranslated messages, parsed in places
}

---@param args string[]
---@return string[]
local function build_cmd(args)
  local cmd = { config.options.git_cmd }
  vim.list_extend(cmd, base_args)
  vim.list_extend(cmd, args)

  return cmd
end

---@param opts vimdiffx.RunOpts
local function system_opts(opts)
  return {
    cwd = opts.cwd,
    stdin = opts.stdin,
    env = vim.tbl_extend('force', base_env, opts.env or {}),
    text = not opts.raw,
  }
end

---@param cmd string[]
---@param obj vim.SystemCompleted
---@return vimdiffx.GitResult
local function result(cmd, obj)
  return {
    code = obj.code,
    ok = obj.code == 0,
    stdout = obj.stdout or '',
    stderr = obj.stderr or '',
    cmd = cmd,
  }
end

--- Run git and wait for it
---@param args string[]
---@param opts vimdiffx.RunOpts?
---@return vimdiffx.GitResult
function M.run(args, opts)
  opts = opts or {}
  local cmd = build_cmd(args)
  local ok, proc = pcall(vim.system, cmd, system_opts(opts))

  if not ok then
    return { code = -1, ok = false, stdout = '', stderr = tostring(proc), cmd = cmd }
  end

  return result(cmd, proc:wait())
end

--- Run git in the background; `cb` runs on the main loop
---@param args string[]
---@param opts vimdiffx.RunOpts?
---@param cb fun(res: vimdiffx.GitResult)
function M.run_async(args, opts, cb)
  opts = opts or {}
  local cmd = build_cmd(args)

  local ok, err = pcall(vim.system, cmd, system_opts(opts), function(obj)
    vim.schedule(function()
      cb(result(cmd, obj))
    end)
  end)

  if not ok then
    vim.schedule(function()
      cb({ code = -1, ok = false, stdout = '', stderr = tostring(err), cmd = cmd })
    end)
  end
end

---@param res vimdiffx.GitResult
---@return string
function M.output(res)
  return vim.trim(vim.trim(res.stdout) .. '\n' .. vim.trim(res.stderr))
end

--- The git subcommand of `args`, past leading global options (`-c name=value`, `--no-pager`, ...)
---@param args string[]
---@return string
local function subcommand(args)
  local i = 1

  while args[i] and args[i]:sub(1, 1) == '-' do
    i = i + ((args[i] == '-c' or args[i] == '-C') and 2 or 1)
  end

  return args[i] or ''
end

local progress_id = 0

---@class vimdiffx.ExecOpts
---@field cwd string
---@field stdin string?
---@field env table<string, string>?
---@field editor boolean|vimdiffx.EditorOpts? let git open COMMIT_EDITMSG / rebase todo / ... in this Nvim
---@field progress string? title of a progress message shown while git runs ('Pushing', 'Fetching', ...)
---@field notify boolean? false: never report output on success (default: report it when there is some)
---@field expected (fun(res: vimdiffx.GitResult): boolean)? true for a failure the caller reports itself (not shown as an error)
---@field on_done fun(res: vimdiffx.GitResult)?

--- Run a user-visible git command: failures are reported, output shown, progress tracked.
--- Callers refresh their repo in `on_done` (repo:exec does that for them).
---@param args string[]
---@param opts vimdiffx.ExecOpts
function M.exec(args, opts)
  local cmd = build_cmd(args)
  local env = vim.tbl_extend('force', base_env, opts.env or {})
  local session

  if opts.editor then
    local editor = require('vimdiffx.editor')
    session = editor.session(type(opts.editor) == 'table' and opts.editor or {})
    env = vim.tbl_extend('force', env, editor.env(session))
  end

  local echo_id
  local title = opts.progress

  local function progress(msg, status, percent)
    if not title then
      return
    end

    local ok, id = pcall(vim.api.nvim_echo, { { msg } }, status ~= 'running', {
      id = echo_id,
      kind = 'progress',
      title = 'git',
      status = status,
      percent = percent,
      source = 'vimdiffx',
    })

    if ok then
      echo_id = id
    end
  end

  if title then
    progress_id = progress_id + 1
    echo_id = 'vimdiffx.progress.' .. progress_id
    progress(title .. '…', 'running')
  end

  -- git reports progress on stderr as "Receiving objects:  45% (..)\r"
  local stderr_chunks = {}

  local function on_stderr(_, data)
    if not data then
      return
    end

    stderr_chunks[#stderr_chunks + 1] = data

    if title then
      local last = data:match('([^\r\n]*)[\r\n]*$')
      local percent = last and last:match('(%d+)%%')

      if percent then
        vim.schedule(function()
          progress(title .. ': ' .. vim.trim(last:gsub('%(.*$', '')), 'running', tonumber(percent))
        end)
      end
    end
  end

  local function finish(obj)
    local res = result(cmd, obj)

    -- Without chunks, keep obj.stderr: the reason vim.system could not start git
    if #stderr_chunks > 0 then
      res.stderr = table.concat(stderr_chunks)
    end

    -- Drop progress noise (carriage-return updated lines) from what gets reported
    res.stderr = res.stderr:gsub('[^\r\n]*\r([^\n])', '%1')

    local aborted = session and require('vimdiffx.editor').aborted(session)

    local expected = not res.ok and not aborted and opts.expected ~= nil and opts.expected(res)

    if title then
      local outcome = res.ok and ' done' or aborted and ' cancelled' or expected and ' stopped' or ' failed'
      progress(title .. outcome, res.ok and 'success' or 'failed')
    end

    if aborted then
      util.notify('Cancelled')
    elseif not res.ok and not expected then
      local out = M.output(res)
      util.error(('git %s failed%s'):format(subcommand(args), out ~= '' and (':\n' .. out) or ''))
    elseif res.ok and opts.notify ~= false then
      local out = M.output(res)

      if out ~= '' then
        util.notify(out)
      end
    end

    if opts.on_done then
      opts.on_done(res)
    end
  end

  local ok, err = pcall(vim.system, cmd, {
    cwd = opts.cwd,
    stdin = opts.stdin,
    env = env,
    text = true,
    stderr = on_stderr,
  }, function(obj)
    vim.schedule(function()
      finish(obj)
    end)
  end)

  if not ok then
    finish({ code = -1, stdout = '', stderr = tostring(err), signal = 0 })
  end
end

return M
