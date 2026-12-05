-- Small floating menu (right-click context menus, action pickers); keyboard and mouse driven
local M = {}

---@class vimdiffx.MenuItem
---@field label string
---@field action fun()
---@field key string? hint shown on the right (the view key doing the same thing)
---@field disabled boolean?

---@alias vimdiffx.MenuEntry vimdiffx.MenuItem|'-'

local ns = vim.api.nvim_create_namespace('vimdiffx.menu')

---@class vimdiffx.MenuOpts
---@field title string?
---@field at 'mouse'|'cursor'? where to open (default: mouse when opened by a click, else cursor)

--- Open a menu; picking an entry closes it and runs its action
---@param entries vimdiffx.MenuEntry[]
---@param opts vimdiffx.MenuOpts?
function M.open(entries, opts)
  opts = opts or {}

  local label_w, key_w = 0, 0

  for _, e in ipairs(entries) do
    if e ~= '-' then
      label_w = math.max(label_w, vim.api.nvim_strwidth(e.label))
      key_w = math.max(key_w, e.key and vim.api.nvim_strwidth(e.key) or 0)
    end
  end

  local width = label_w + (key_w > 0 and key_w + 3 or 0) + 2
  local lines = {}

  for _, e in ipairs(entries) do
    if e == '-' then
      lines[#lines + 1] = string.rep('─', width)
    else
      local text = ' ' .. e.label .. string.rep(' ', label_w - vim.api.nvim_strwidth(e.label))

      if key_w > 0 then
        text = text .. '   ' .. string.rep(' ', key_w - vim.api.nvim_strwidth(e.key or '')) .. (e.key or '')
      end

      lines[#lines + 1] = text .. ' '
    end
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = 'wipe'

  for i, e in ipairs(entries) do
    if e == '-' then
      vim.hl.range(buf, ns, 'FloatBorder', { i - 1, 0 }, { i - 1, -1 })
    elseif e.disabled then
      vim.hl.range(buf, ns, 'VimdiffxMenuDisabled', { i - 1, 0 }, { i - 1, -1 })
    elseif e.key then
      local col = #lines[i] - #e.key - 1
      vim.hl.range(buf, ns, 'VimdiffxMenuKey', { i - 1, col }, { i - 1, col + #e.key })
    end
  end

  local at = opts.at or 'cursor'
  local win = vim.api.nvim_open_win(buf, true, {
    relative = at,
    row = 1,
    col = 0,
    width = width,
    height = #lines,
    style = 'minimal',
    border = 'rounded',
    title = opts.title and (' ' .. opts.title .. ' ') or nil,
    zindex = 250,
  })

  vim.wo[win][0].cursorline = true
  vim.wo[win][0].winhighlight = 'CursorLine:PmenuSel,NormalFloat:Pmenu'

  local function selectable(i)
    return entries[i] and entries[i] ~= '-' and not entries[i].disabled
  end

  local closed = false

  local function close()
    if not closed then
      closed = true
      pcall(vim.api.nvim_win_close, win, true)
    end
  end

  local function pick(i)
    if not selectable(i) then
      return
    end

    close()
    vim.schedule(entries[i].action)
  end

  local function move(step)
    local cur = vim.api.nvim_win_get_cursor(win)[1]
    local i = cur

    repeat
      i = (i - 1 + step) % #entries + 1
    until selectable(i) or i == cur

    vim.api.nvim_win_set_cursor(win, { i, 0 })
  end

  for i = 1, #entries do
    if selectable(i) then
      vim.api.nvim_win_set_cursor(win, { i, 0 })
      break
    end
  end

  local function map(lhs, fn)
    vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true })
  end

  for _, lhs in ipairs({ '<CR>', '<Space>', 'l', '<Right>' }) do
    map(lhs, function()
      pick(vim.api.nvim_win_get_cursor(win)[1])
    end)
  end

  for _, lhs in ipairs({ 'j', '<Down>', '<Tab>', '<C-n>' }) do
    map(lhs, function()
      move(1)
    end)
  end

  for _, lhs in ipairs({ 'k', '<Up>', '<S-Tab>', '<C-p>' }) do
    map(lhs, function()
      move(-1)
    end)
  end

  for _, lhs in ipairs({ '<Esc>', 'q', '<C-c>', 'h', '<Left>', '<RightMouse>' }) do
    map(lhs, close)
  end

  map('<LeftMouse>', function()
    local pos = vim.fn.getmousepos()

    if pos.winid == win then
      pick(pos.line)
    else
      -- A click elsewhere closes the menu and still lands
      close()
      vim.api.nvim_feedkeys(vim.keycode('<LeftMouse>'), 'n', false)
    end
  end)

  map('<MouseMove>', function()
    local pos = vim.fn.getmousepos()

    if pos.winid == win and selectable(pos.line) then
      vim.api.nvim_win_set_cursor(win, { pos.line, 0 })
    end
  end)

  vim.api.nvim_create_autocmd('WinLeave', {
    buffer = buf,
    once = true,
    callback = close,
  })
end

return M
