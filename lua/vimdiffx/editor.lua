-- Lets git use this Nvim as its editor (commit messages, rebase todo lists, merge messages, ...).
--
-- git runs scripts/editor.lua (a headless Nvim) as $GIT_EDITOR; it asks this instance over RPC to open the file
-- and waits until the buffer is closed. Writing then closing accepts; closing without writing cancels.
local util = require('vimdiffx.util')

local M = {}

---@class vimdiffx.EditorOpts
---@field open (fun(file: string): integer)? show the file and return its buffer (default: a split in the current tab)
---@field on_open fun(buf: integer)? called once the buffer is shown

---@class vimdiffx.EditorSession
---@field opts vimdiffx.EditorOpts
---@field aborted boolean

---@type table<integer, vimdiffx.EditorSession>
local sessions = {}
local next_session = 0

---@type table<string, 'pending'|'done'|'abort'>
local files = {}
local next_file = 0

--- Start a session for one git command (one session may open several files, like a rebase with rewords)
---@param opts vimdiffx.EditorOpts
---@return integer
function M.session(opts)
  next_session = next_session + 1
  sessions[next_session] = { opts = opts, aborted = false }

  return next_session
end

---@param id integer
---@return boolean
function M.aborted(id)
  local session = sessions[id]
  sessions[id] = nil

  return session ~= nil and session.aborted
end

local plugin_root = util.normalize(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h'))

--- Environment that makes git call back into this Nvim for editing
---@param id integer
---@return table<string, string>
function M.env(id)
  local server = vim.v.servername

  if server == '' then
    server = vim.fn.serverstart()
  end

  -- git runs the editor through sh, so forward slashes and double quotes
  local cmd = ('"%s" --headless --clean -l "%s"'):format(util.normalize(vim.v.progpath), plugin_root .. '/scripts/editor.lua')

  return {
    GIT_EDITOR = cmd,
    GIT_SEQUENCE_EDITOR = cmd,
    VIMDIFFX_SERVER = server,
    VIMDIFFX_SESSION = tostring(id),
  }
end

---@param file string
---@return integer
local function default_open(file)
  local height = math.max(12, math.floor(vim.o.lines / 2))
  vim.cmd(('botright %dsplit %s'):format(height, vim.fn.fnameescape(file)))

  return vim.api.nvim_get_current_buf()
end

--- Called by scripts/editor.lua over RPC
---@param file string
---@param session_id string
---@return string key to poll with M.state
function M.open(file, session_id)
  next_file = next_file + 1
  local key = tostring(next_file)
  files[key] = 'pending'

  local session = sessions[tonumber(session_id)] or { opts = {}, aborted = false }

  vim.schedule(function()
    local ok, buf = pcall(session.opts.open or default_open, file)

    if not ok or not buf then
      util.error('Could not open ' .. file .. (ok and '' or (': ' .. tostring(buf))))
      files[key] = 'abort'
      session.aborted = true
      return
    end

    local written = false
    vim.bo[buf].bufhidden = 'wipe'
    vim.bo[buf].swapfile = false

    local group = vim.api.nvim_create_augroup('vimdiffx.editor.' .. key, { clear = true })

    vim.api.nvim_create_autocmd('BufWritePost', {
      group = group,
      buffer = buf,
      callback = function()
        written = true
      end,
    })

    vim.api.nvim_create_autocmd({ 'BufWipeout', 'BufUnload' }, {
      group = group,
      buffer = buf,
      once = true,
      callback = function()
        files[key] = written and 'done' or 'abort'
        session.aborted = session.aborted or not written
        pcall(vim.api.nvim_del_augroup_by_id, group)
      end,
    })

    -- Accept: write and close. Cancel: close without writing.
    vim.keymap.set({ 'n', 'i' }, '<C-c><C-c>', '<Cmd>stopinsert | write | bwipeout<CR>', { buffer = buf, desc = 'Accept and close' })
    vim.keymap.set({ 'n', 'i' }, '<C-c><C-k>', '<Cmd>stopinsert | bwipeout!<CR>', { buffer = buf, desc = 'Cancel' })

    local hint = 'Write and close to accept (:wq, Ctrl-C Ctrl-C) · close without writing to cancel (:q!, Ctrl-C Ctrl-K)'

    for _, win in ipairs(util.wins_of(buf)) do
      vim.wo[win].winbar = '%#VimdiffxDim#' .. hint
    end

    if session.opts.on_open then
      session.opts.on_open(buf)
    end

    -- Empty commit message: start typing right away
    if vim.bo[buf].filetype == 'gitcommit' and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == '' then
      vim.cmd('startinsert')
    end
  end)

  return key
end

--- Called by scripts/editor.lua over RPC
---@param key string
---@return 'pending'|'done'|'abort'
function M.state(key)
  local state = files[key] or 'abort'

  if state ~= 'pending' then
    files[key] = nil
  end

  return state
end

return M
