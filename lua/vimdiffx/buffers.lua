-- File contents at a revision: reading them, and buffers showing them.
--
-- A revision ("rev") is:
--   nil           the work tree (the real file buffer)
--   ':0'          the index (stage 0); its buffer is writable, :w stages the text
--   ':1' ':2' ':3' conflict stages: base / ours / theirs
--   'EMPTY'       nothing (the missing side of an added or deleted file)
--   anything else a commit-ish: 'HEAD', 'HEAD~2', a hash, 'stash@{0}', ...
local util = require('vimdiffx.util')

local M = {}

---@class vimdiffx.Content
---@field lines string[]
---@field dos boolean CRLF line endings
---@field eol boolean ends with a newline
---@field missing boolean the file does not exist there
---@field binary boolean

---@class vimdiffx.BufInfo
---@field root string
---@field rev string
---@field path string

---@type table<integer, vimdiffx.BufInfo>
local info_by_buf = {}

--- Revision buffers by `key()`
---@type table<string, integer>
local buf_by_key = {}

--- Split raw file bytes into lines, detecting CRLF and the final newline
---@param data string
---@return vimdiffx.Content
function M.parse(data)
  local binary = data:sub(1, 8000):find('\0', 1, true) ~= nil

  if data == '' then
    return { lines = {}, dos = false, eol = false, missing = false, binary = false }
  end

  local eol = data:sub(-1) == '\n'

  if eol then
    data = data:sub(1, -2)
  end

  local lines = vim.split(data, '\n', { plain = true })

  -- CRLF when every line (the last one may lack a newline) ends in \r
  local dos = true

  for i, line in ipairs(lines) do
    if line:sub(-1) ~= '\r' and (eol or i < #lines) then
      dos = false
      break
    end
  end

  if dos and (#lines > 1 or eol) then
    for i, line in ipairs(lines) do
      lines[i] = line:gsub('\r$', '')
    end
  else
    dos = false
  end

  return { lines = lines, dos = dos, eol = eol, missing = false, binary = binary }
end

--- Bytes of a Content
---@param content vimdiffx.Content
---@return string
function M.serialize(content)
  if #content.lines == 0 then
    return ''
  end

  local nl = content.dos and '\r\n' or '\n'

  return table.concat(content.lines, nl) .. (content.eol and nl or '')
end

---@return vimdiffx.Content
local function missing()
  return { lines = {}, dos = false, eol = false, missing = true, binary = false }
end

--- Contents of a file at a revision (see the top of this file). The work tree comes from the loaded buffer if any.
---@param repo vimdiffx.Repo
---@param rev string?
---@param path string repo-relative
---@return vimdiffx.Content
function M.read(repo, rev, path)
  if rev == 'EMPTY' then
    return missing()
  end

  if rev == nil then
    local abs = repo:abs(path)
    local buf = vim.fn.bufnr(abs)

    if buf ~= -1 and vim.api.nvim_buf_is_loaded(buf) then
      return {
        lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false),
        dos = vim.bo[buf].fileformat == 'dos',
        eol = vim.bo[buf].eol or vim.bo[buf].fixeol,
        missing = false,
        binary = false,
      }
    end

    local f = io.open(abs, 'rb')

    if not f then
      return missing()
    end

    local data = f:read('*a')
    f:close()

    return M.parse(data)
  end

  local res = repo:git({ 'cat-file', 'blob', rev .. ':' .. path }, { raw = true })

  if not res.ok then
    return missing()
  end

  return M.parse(res.stdout)
end

--- Store new contents for a file in the index (stage 0), keeping its mode
---@param repo vimdiffx.Repo
---@param path string
---@param content vimdiffx.Content
---@param opts {filters: boolean?}? filters: run git's clean filters (CRLF conversion); for text taken from the work tree
---@return boolean ok
function M.write_index(repo, path, content, opts)
  opts = opts or {}
  local args = { 'hash-object', '-w', '--stdin' }

  if opts.filters then
    table.insert(args, '--path=' .. path)
  else
    table.insert(args, '--no-filters')
  end

  local hashed = repo:git(args, { stdin = M.serialize(content) })

  if not hashed.ok then
    util.error('Could not write to the index:\n' .. hashed.stderr)
    return false
  end

  local mode = '100644'
  local staged = repo:git({ 'ls-files', '-s', '--', path })
  local existing = staged.stdout:match('^(%d+) ')

  if existing then
    mode = existing
  end

  local res = repo:git({ 'update-index', '--add', '--cacheinfo', mode .. ',' .. vim.trim(hashed.stdout) .. ',' .. path })

  if not res.ok then
    util.error('Could not update the index:\n' .. res.stderr)
    return false
  end

  return true
end

--- Write new contents to a work tree file (through its buffer when loaded, saving it)
---@param repo vimdiffx.Repo
---@param path string
---@param content vimdiffx.Content
function M.write_worktree(repo, path, content)
  local abs = repo:abs(path)
  local buf = vim.fn.bufnr(abs)

  if buf ~= -1 and vim.api.nvim_buf_is_loaded(buf) then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, content.lines)
    vim.api.nvim_buf_call(buf, function()
      vim.cmd('silent noautocmd write')
    end)

    return
  end

  local f = assert(io.open(abs, 'wb'))
  f:write(M.serialize(content))
  f:close()
end

---@param buf integer?
---@return vimdiffx.BufInfo?
function M.info(buf)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end

  return info_by_buf[buf]
end

---@param rev string
---@return string
local function label(rev)
  if rev:match('^%x+$') and #rev >= 40 then
    return rev:sub(1, 8)
  end

  return rev
end

--- Cache key of a revision buffer: one per repo root, revision label and path
---@param root string
---@param rev string
---@param path string
---@return string
local function key(root, rev, path)
  return root .. '\0' .. label(rev) .. '\0' .. path
end

---@param a string[]
---@param b string[]
---@return boolean
local function same_lines(a, b)
  if #a ~= #b then
    return false
  end

  for i = 1, #a do
    if a[i] ~= b[i] then
      return false
    end
  end

  return true
end

---@param buf integer
local function load(buf)
  local info = info_by_buf[buf]
  local repo = require('vimdiffx.repo').by_root(info.root)

  if not repo then
    return
  end

  local content = M.read(repo, info.rev, info.path)
  local lines = content.lines

  if content.binary then
    lines = { 'Binary file' }
  elseif #lines == 0 then
    lines = { '' } -- what an empty buffer holds, so it compares equal
  end

  -- Loading is not an edit the user should be able to undo; unchanged text keeps the undo history (index buffers)
  vim.bo[buf].readonly = false
  vim.bo[buf].modifiable = true

  if not same_lines(vim.api.nvim_buf_get_lines(buf, 0, -1, false), lines) then
    local undolevels = vim.bo[buf].undolevels
    vim.bo[buf].undolevels = -1
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].undolevels = undolevels
  end

  vim.bo[buf].fileformat = content.dos and 'dos' or 'unix'
  vim.bo[buf].eol = content.eol or #content.lines == 0
  vim.bo[buf].modified = false
  vim.b[buf].vimdiffx_stale = nil

  local writable = info.rev == ':0' and not content.binary
  vim.bo[buf].modifiable = writable
  vim.bo[buf].readonly = not writable
  vim.bo[buf].buftype = writable and 'acwrite' or 'nowrite'
  vim.b[buf].vimdiffx_missing = content.missing
end

--- Buffer showing a file at a revision. For the work tree it is the file's own buffer.
---@param repo vimdiffx.Repo
---@param rev string?
---@param path string repo-relative
---@return integer buf
function M.get(repo, rev, path)
  if rev == nil then
    local buf = vim.fn.bufadd(repo:abs(path))
    vim.fn.bufload(buf)

    return buf
  end

  local k = key(repo.root, rev, path)
  local buf = buf_by_key[k]

  if buf and vim.api.nvim_buf_is_valid(buf) then
    return buf
  end

  buf = vim.api.nvim_create_buf(false, false)
  buf_by_key[k] = buf
  info_by_buf[buf] = { root = repo.root, rev = rev, path = path }

  -- Readable, and unique per root: repos may share a folder name
  local name = ('vimdiffx://%s-%s/%s/%s'):format(repo.name, vim.fn.sha256(repo.root):sub(1, 6), label(rev), path)

  vim.api.nvim_buf_set_name(buf, name)
  vim.bo[buf].swapfile = false
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].buflisted = false
  vim.bo[buf].undolevels = rev == ':0' and vim.go.undolevels or -1

  load(buf)

  local ft = vim.filetype.match({ filename = path, buf = buf })

  if ft then
    vim.bo[buf].filetype = ft
  end

  return buf
end

--- Reread a revision buffer (no-op on modified index buffers). Hidden buffers are reread when shown again.
---@param buf integer
function M.reload(buf)
  if not info_by_buf[buf] or not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].modified then
    return
  end

  if vim.fn.bufwinid(buf) == -1 then
    vim.b[buf].vimdiffx_stale = true
  else
    load(buf)
  end
end

--- Reread the buffers of a repo whose revision moves: index, conflict stages, symbolic refs
---@param repo vimdiffx.Repo
function M.reload_moving(repo)
  for buf, info in pairs(info_by_buf) do
    if info.root == repo.root and not (info.rev:match('^%x+$') and #info.rev >= 40) then
      M.reload(buf)
    end
  end
end

local group = vim.api.nvim_create_augroup('vimdiffx.buffers', { clear = true })

vim.api.nvim_create_autocmd('BufWinEnter', {
  group = group,
  pattern = 'vimdiffx://*',
  callback = function(ev)
    if info_by_buf[ev.buf] and vim.b[ev.buf].vimdiffx_stale and not vim.bo[ev.buf].modified then
      load(ev.buf)
    end
  end,
})

vim.api.nvim_create_autocmd('BufReadCmd', {
  group = group,
  pattern = 'vimdiffx://*',
  callback = function(ev)
    if info_by_buf[ev.buf] then
      load(ev.buf)
    end
  end,
})

-- :w in an index buffer stages its text
vim.api.nvim_create_autocmd('BufWriteCmd', {
  group = group,
  pattern = 'vimdiffx://*',
  callback = function(ev)
    local info = info_by_buf[ev.buf]

    if not info or info.rev ~= ':0' then
      util.error('This buffer cannot be written')
      return
    end

    local repo = require('vimdiffx.repo').by_root(info.root)

    if not repo then
      return
    end

    local content = {
      lines = vim.api.nvim_buf_get_lines(ev.buf, 0, -1, false),
      dos = vim.bo[ev.buf].fileformat == 'dos',
      eol = vim.bo[ev.buf].eol,
      missing = false,
      binary = false,
    }

    if M.write_index(repo, info.path, content) then
      vim.bo[ev.buf].modified = false
      repo:refresh()
    end
  end,
})

vim.api.nvim_create_autocmd('BufWipeout', {
  group = group,
  pattern = 'vimdiffx://*',
  callback = function(ev)
    local info = info_by_buf[ev.buf]

    if info then
      buf_by_key[key(info.root, info.rev, info.path)] = nil
      info_by_buf[ev.buf] = nil
    end
  end,
})

return M
