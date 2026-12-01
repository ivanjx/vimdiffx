-- git commit: with a message from the caller, or edited in this Nvim (inside the Git tab when it is the current tab)
local config = require('vimdiffx.config')
local util = require('vimdiffx.util')

local M = {}

-- Options whose value is the next argument (so it is not mistaken for a path)
local takes_value = {
  ['-m'] = true,
  ['-F'] = true,
  ['-C'] = true,
  ['-c'] = true,
  ['-t'] = true,
  ['--message'] = true,
  ['--file'] = true,
  ['--reuse-message'] = true,
  ['--reedit-message'] = true,
  ['--template'] = true,
  ['--author'] = true,
  ['--date'] = true,
  ['--fixup'] = true,
  ['--squash'] = true,
  ['--cleanup'] = true,
  ['--trailer'] = true,
}

-- Options that commit without (or besides) what is staged
local commits_anyway = {
  ['--amend'] = true,
  ['--allow-empty'] = true,
  ['-a'] = true,
  ['--all'] = true,
  ['-o'] = true,
  ['--only'] = true,
  ['-i'] = true,
  ['--include'] = true,
  ['--'] = true,
}

---@param args string[]
---@return boolean
local function needs_staged(args)
  local prev

  for _, arg in ipairs(args) do
    if commits_anyway[arg] or arg:match('^%-%-pathspec%-from%-file') then
      return false
    end

    -- A path: commit those files
    if not arg:match('^%-') and not takes_value[prev] then
      return false
    end

    prev = arg
  end

  return true
end

---@param args string[]
---@param flag string
---@return boolean
local function has(args, flag)
  return vim.tbl_contains(args, flag)
end

--- Open the message file: above the diff panes when the Git tab is the current tab, else a bottom split
---@param file string
---@return integer buf
local function open_message(file)
  local height = math.max(10, math.floor(vim.o.lines * 0.4))
  local tab = require('vimdiffx.views.status').tab()

  if tab and tab.tabpage == vim.api.nvim_get_current_tabpage() then
    -- Full-width split at the top, then the sidebar goes back to the left edge: the message sits above the panes
    vim.cmd(('topleft %dsplit %s'):format(height, vim.fn.fnameescape(file)))

    local win = vim.api.nvim_get_current_win()
    local sidebar = tab:sidebar()

    vim.api.nvim_win_call(sidebar, function()
      vim.cmd('wincmd H')
    end)

    vim.api.nvim_win_set_width(sidebar, tab.width)
    vim.api.nvim_win_set_height(win, height)
    vim.api.nvim_set_current_win(win)
  else
    vim.cmd(('botright %dsplit %s'):format(height, vim.fn.fnameescape(file)))
  end

  return vim.api.nvim_get_current_buf()
end

--- Commit what is staged. Without `opts.message` the message is edited in this Nvim (write + close accepts).
---@param repo vimdiffx.Repo?
---@param opts {args: string[]?, amend: boolean?, message: string?}?
function M.commit(repo, opts)
  repo = repo or require('vimdiffx.repo').get()

  if not repo then
    return
  end

  opts = opts or {}

  local extra = opts.args or {}
  local args = { 'commit' }

  if opts.amend and not has(extra, '--amend') then
    table.insert(args, '--amend')
  end

  vim.list_extend(args, extra)

  local status = repo.status or repo:refresh_sync()

  if status and #status.staged == 0 and #status.conflicts == 0 and needs_staged(args) and not (status.state and status.state.kind == 'merge') then
    if #status.unstaged > 0 then
      local msg = ('Nothing is staged. Stage the %d changed tracked file%s and commit?\n(untracked files are left out)'):format(
        #status.unstaged,
        #status.unstaged == 1 and '' or 's'
      )

      if not util.confirm(msg) then
        return
      end

      table.insert(args, 2, '--all')
    elseif #status.untracked > 0 then
      util.warn('Nothing is staged: stage the files to commit (untracked files are never committed automatically)')
      return
    else
      util.notify('Nothing to commit')
      return
    end
  end

  if opts.message then
    vim.list_extend(args, { '-m', opts.message })
    repo:exec(args)
    return
  end

  if config.options.commit.verbose and not has(args, '-v') and not has(args, '--verbose') then
    table.insert(args, 2, '-v')
  end

  repo:exec(args, { editor = { open = open_message } })
end

return M
