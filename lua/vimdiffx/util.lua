local M = {}

M.is_windows = vim.fn.has('win32') == 1

--- Forward slashes, upper-case drive letter, no trailing slash: the form git prints paths in
---@param path string
---@return string
function M.normalize(path)
  if not path or path == '' then
    return path
  end

  path = path:gsub('\\', '/'):gsub('^(%a):', function(drive)
    return drive:upper() .. ':'
  end)

  if #path > 1 and path:sub(-1) == '/' and not path:match('^%a:/$') then
    path = path:sub(1, -2)
  end

  return path
end

--- Split command output into lines, dropping the final newline
---@param s string?
---@return string[]
function M.lines(s)
  if not s or s == '' then
    return {}
  end

  if s:sub(-1) == '\n' then
    s = s:sub(1, -2)
  end

  return vim.split(s, '\n', { plain = true })
end

---@param msg string
---@param level integer?
function M.notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = 'vimdiffx' })
end

function M.warn(msg)
  M.notify(msg, vim.log.levels.WARN)
end

function M.error(msg)
  M.notify(msg, vim.log.levels.ERROR)
end

--- Yes / No dialog, No being the default
---@param msg string
---@return boolean
function M.confirm(msg)
  return vim.fn.confirm(msg, '&Yes\n&No', 2) == 1
end

--- vim.ui.input that ignores cancel and blank answers
---@param prompt string
---@param default string?
---@param cb fun(value: string)
function M.input(prompt, default, cb)
  vim.ui.input({ prompt = prompt, default = default }, function(value)
    if value and vim.trim(value) ~= '' then
      cb(vim.trim(value))
    end
  end)
end

--- vim.ui.select that ignores cancel
---@generic T
---@param items T[]
---@param opts table
---@param cb fun(item: T, idx: integer)
function M.select(items, opts, cb)
  vim.ui.select(items, opts, function(item, idx)
    if item ~= nil then
      cb(item, idx)
    end
  end)
end

--- Trailing-edge debounce; the wrapped function runs on the main loop
---@param ms integer
---@param fn function
---@return function
function M.debounce(ms, fn)
  local timer = assert(vim.uv.new_timer())
  local args

  return function(...)
    args = { n = select('#', ...), ... }
    timer:stop()
    timer:start(ms, 0, vim.schedule_wrap(function()
      fn(unpack(args, 1, args.n))
    end))
  end
end

--- Short form of a commit hash
---@param sha string?
---@return string
function M.short(sha)
  if not sha then
    return ''
  end

  return sha:match('^%x+$') and #sha >= 40 and sha:sub(1, 8) or sha
end

--- Display width of a string
---@param s string
---@return integer
function M.width(s)
  return vim.api.nvim_strwidth(s)
end

--- Pad / truncate to a display width
---@param s string
---@param width integer
---@return string
function M.fit(s, width)
  local w = M.width(s)

  if w > width then
    if width <= 1 then
      return ('…'):sub(1, width)
    end

    local out = vim.fn.strcharpart(s, 0, width - 1)

    while M.width(out) > width - 1 do
      out = vim.fn.strcharpart(out, 0, vim.fn.strchars(out) - 1)
    end

    return out .. '…'
  end

  return s .. string.rep(' ', width - w)
end

--- Window ids of a tabpage showing a buffer
---@param buf integer
---@param tab integer?
---@return integer[]
function M.wins_of(buf, tab)
  local wins = {}

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab or 0)) do
    if vim.api.nvim_win_get_buf(win) == buf then
      wins[#wins + 1] = win
    end
  end

  return wins
end

--- Relative time like "3 days ago" from a unix timestamp
---@param ts integer
---@return string
function M.reltime(ts)
  local diff = os.time() - ts

  local units = {
    { 365 * 24 * 3600, 'year' },
    { 30 * 24 * 3600, 'month' },
    { 7 * 24 * 3600, 'week' },
    { 24 * 3600, 'day' },
    { 3600, 'hour' },
    { 60, 'minute' },
  }

  for _, unit in ipairs(units) do
    local n = math.floor(diff / unit[1])

    if n >= 1 then
      return ('%d %s%s ago'):format(n, unit[2], n > 1 and 's' or '')
    end
  end

  return 'just now'
end

return M
