-- A read-only list buffer: rendered lines map back to items; actions run from keys, clicks and menus.
local config = require('vimdiffx.config')
local menu = require('vimdiffx.ui.menu')
local mouse = require('vimdiffx.ui.mouse')

---@class vimdiffx.Segment
---@field [1] string text
---@field [2] string? highlight group
---@field click fun(ctx: vimdiffx.PanelCtx)? clicking this text runs it (instead of the panel's on_click)

---@class vimdiffx.PanelLine
---@field [integer] vimdiffx.Segment
---@field item any? what the line stands for (nil: not actionable, like blank lines)
---@field key string? stable identity: the cursor stays on the line with the same key across renders
---@field hl string? highlight for the whole line

---@class vimdiffx.PanelCtx
---@field panel vimdiffx.Panel
---@field item any? item under the cursor (or clicked)
---@field items any[] items of the visual selection, else { item } (empty when there is no item)
---@field lnum integer
---@field visual boolean
---@field pos vim.fn.getmousepos.ret? set for mouse actions

---@class vimdiffx.PanelAction
---@field [1] fun(ctx: vimdiffx.PanelCtx)
---@field desc string shown in the help (g?) and menus

---@class vimdiffx.PanelOpts
---@field name string buffer name, made unique
---@field filetype string
---@field view string section of config.keymaps holding user overrides
---@field keymaps table<string, string|string[]|false> default keys per action name
---@field actions table<string, vimdiffx.PanelAction> every action a key can name; 'help' is built in
---@field on_click fun(ctx: vimdiffx.PanelCtx)? left click on a line
---@field on_double fun(ctx: vimdiffx.PanelCtx)? double click on a line
---@field menu (fun(ctx: vimdiffx.PanelCtx): vimdiffx.MenuEntry[])? right-click menu (also the 'menu' action)
---@field on_cursor fun(ctx: vimdiffx.PanelCtx)? the cursor moved onto another item
---@field win_opts table<string, any>? window options while showing the panel

---@class vimdiffx.Panel
---@field buf integer
---@field opts vimdiffx.PanelOpts
---@field lines vimdiffx.PanelLine[]
---@field keys table<string, string[]> resolved keys per action
local Panel = {}
Panel.__index = Panel

local ns = vim.api.nvim_create_namespace('vimdiffx.panel')
local names = {}

local default_win_opts = {
  number = false,
  relativenumber = false,
  signcolumn = 'no',
  foldcolumn = '0',
  statuscolumn = '',
  cursorline = true,
  wrap = false,
  list = false,
  spell = false,
  winfixwidth = true,
  foldenable = false,
}

---@param opts vimdiffx.PanelOpts
---@return vimdiffx.Panel
function Panel.new(opts)
  local self = setmetatable({ opts = opts, lines = {} }, Panel)

  self.buf = vim.api.nvim_create_buf(false, true)
  vim.bo[self.buf].bufhidden = 'hide'
  vim.bo[self.buf].swapfile = false
  vim.bo[self.buf].modifiable = false
  vim.bo[self.buf].filetype = opts.filetype

  local name = opts.name
  names[name] = (names[name] or 0) + 1

  if names[name] > 1 then
    name = name .. ' (' .. names[name] .. ')'
  end

  vim.api.nvim_buf_set_name(self.buf, name)

  self.keys = config.keymaps(opts.view, vim.tbl_extend('keep', opts.keymaps, { help = 'g?', menu = '.' }))
  self:_map()

  mouse.attach(self.buf, {
    click = function(pos)
      self:_click(pos)
    end,
    double = function(pos)
      if opts.on_double then
        opts.on_double(self:ctx(pos.line, nil, pos))
      end
    end,
    right = function(pos)
      self:open_menu(self:ctx(pos.line, nil, pos), 'mouse')
    end,
  })

  if opts.on_cursor then
    local last

    vim.api.nvim_create_autocmd('CursorMoved', {
      buffer = self.buf,
      callback = function()
        local lnum = vim.api.nvim_win_get_cursor(0)[1]
        local line = self.lines[lnum]
        local key = line and (line.key or line.item)

        if key ~= nil and key ~= last then
          last = key
          opts.on_cursor(self:ctx(lnum))
        end
      end,
    })
  end

  return self
end

--- Context for an action at a line (default: the cursor line); `items` covers a visual range
---@param lnum integer?
---@param range integer[]?
---@param pos vim.fn.getmousepos.ret?
---@return vimdiffx.PanelCtx
function Panel:ctx(lnum, range, pos)
  if not lnum then
    local win = self:win()
    lnum = win and vim.api.nvim_win_get_cursor(win)[1] or 1
  end

  local line = self.lines[lnum]
  local item = line and line.item
  local items = {}

  if range then
    for i = math.min(range[1], range[2]), math.max(range[1], range[2]) do
      local it = self.lines[i] and self.lines[i].item

      if it ~= nil then
        items[#items + 1] = it
      end
    end
  elseif item ~= nil then
    items = { item }
  end

  return { panel = self, item = item, items = items, lnum = lnum, visual = range ~= nil, pos = pos }
end

function Panel:_map()
  local actions = vim.tbl_extend('keep', self.opts.actions, {
    help = {
      function()
        self:help()
      end,
      desc = 'Show keys',
    },
    menu = {
      function(ctx)
        self:open_menu(ctx, 'cursor')
      end,
      desc = 'Actions menu',
    },
  })

  self.actions = actions

  for name, keys in pairs(self.keys) do
    local action = actions[name]

    if action then
      for _, lhs in ipairs(keys) do
        vim.keymap.set('n', lhs, function()
          action[1](self:ctx())
        end, { buffer = self.buf, nowait = true, desc = action.desc })

        vim.keymap.set('x', lhs, function()
          local range = { vim.fn.line('v'), vim.fn.line('.') }
          vim.api.nvim_feedkeys(vim.keycode('<Esc>'), 'nx', false)
          action[1](self:ctx(range[2], range))
        end, { buffer = self.buf, nowait = true, desc = action.desc })
      end
    end
  end
end

---@param pos vim.fn.getmousepos.ret
function Panel:_click(pos)
  local line = self.lines[pos.line]

  if not line then
    return
  end

  local ctx = self:ctx(pos.line, nil, pos)
  local col = 0

  for _, seg in ipairs(line) do
    local len = #seg[1]

    if seg.click and pos.column > col and pos.column <= col + len then
      seg.click(ctx)
      return
    end

    col = col + len
  end

  if self.opts.on_click then
    self.opts.on_click(ctx)
  end
end

--- Key hint for an action, for menus ('' when unmapped)
---@param action string
---@return string?
function Panel:key(action)
  local keys = self.keys[action]
  return keys and keys[1] or nil
end

---@param ctx vimdiffx.PanelCtx
---@param at 'mouse'|'cursor'
function Panel:open_menu(ctx, at)
  if not self.opts.menu then
    return
  end

  local entries = self.opts.menu(ctx)

  if entries and #entries > 0 then
    menu.open(entries, { at = at })
  end
end

--- Replace the contents; the cursor stays on the item it was on
---@param lines vimdiffx.PanelLine[]
function Panel:render(lines)
  local wins = vim.fn.win_findbuf(self.buf)
  local keep = {}

  for _, win in ipairs(wins) do
    local cursor = vim.api.nvim_win_get_cursor(win)
    local old = self.lines[cursor[1]]
    keep[win] = { key = old and (old.key or (type(old.item) ~= 'table' and old.item or nil)), lnum = cursor[1] }
  end

  self.lines = lines

  local text = {}

  for i, line in ipairs(lines) do
    local parts = {}

    for j, seg in ipairs(line) do
      parts[j] = seg[1]
    end

    text[i] = table.concat(parts)
  end

  vim.bo[self.buf].modifiable = true
  vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, text)
  vim.bo[self.buf].modifiable = false
  vim.bo[self.buf].modified = false

  vim.api.nvim_buf_clear_namespace(self.buf, ns, 0, -1)

  for i, line in ipairs(lines) do
    if line.hl then
      vim.api.nvim_buf_set_extmark(self.buf, ns, i - 1, 0, { line_hl_group = line.hl })
    end

    local col = 0

    for _, seg in ipairs(line) do
      local len = #seg[1]

      if seg[2] and len > 0 then
        vim.api.nvim_buf_set_extmark(self.buf, ns, i - 1, col, { end_col = col + len, hl_group = seg[2] })
      end

      col = col + len
    end
  end

  for win, k in pairs(keep) do
    local lnum = k.key ~= nil and self:find(k.key) or math.min(k.lnum, math.max(#lines, 1))
    pcall(vim.api.nvim_win_set_cursor, win, { lnum, 0 })
  end
end

--- Line of the item with a key
---@param key any
---@return integer?
function Panel:find(key)
  for i, line in ipairs(self.lines) do
    if (line.key or line.item) == key then
      return i
    end
  end

  return nil
end

--- Put the cursor on the line with a key
---@param key any
---@return boolean found
function Panel:select(key)
  local lnum = self:find(key)
  local win = self:win()

  if lnum and win then
    vim.api.nvim_win_set_cursor(win, { lnum, 0 })
  end

  return lnum ~= nil
end

---@param lnum integer?
---@return any
function Panel:item(lnum)
  return self:ctx(lnum).item
end

--- Show the panel in a window
---@param win integer
function Panel:show(win)
  vim.wo[win][0].winfixbuf = false
  vim.api.nvim_win_set_buf(win, self.buf)

  for opt, value in pairs(vim.tbl_extend('force', default_win_opts, self.opts.win_opts or {})) do
    vim.wo[win][0][opt] = value
  end

  vim.wo[win][0].winfixbuf = true
end

--- A window of the current tabpage showing the panel
---@return integer?
function Panel:win()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(win) == self.buf then
      return win
    end
  end

  return vim.fn.win_findbuf(self.buf)[1]
end

function Panel:focus()
  local win = self:win()

  if win then
    vim.api.nvim_set_current_win(win)
  end
end

function Panel:valid()
  return vim.api.nvim_buf_is_valid(self.buf)
end

function Panel:destroy()
  if self:valid() then
    vim.api.nvim_buf_delete(self.buf, { force = true })
  end
end

--- Float listing the keys of every action
function Panel:help()
  local rows = {}

  for name, keys in pairs(self.keys) do
    local action = self.actions[name]

    if action then
      rows[#rows + 1] = { table.concat(keys, ' '), action.desc or name }
    end
  end

  table.sort(rows, function(a, b)
    return a[2] < b[2]
  end)

  local key_w = 0

  for _, row in ipairs(rows) do
    key_w = math.max(key_w, vim.api.nvim_strwidth(row[1]))
  end

  local lines = {}

  for i, row in ipairs(rows) do
    lines[i] = ' ' .. row[1] .. string.rep(' ', key_w - vim.api.nvim_strwidth(row[1])) .. '  ' .. row[2] .. ' '
  end

  lines[#lines + 1] = ''
  lines[#lines + 1] = ' Mouse: click selects · double click opens · right click shows actions '

  local width = 0

  for _, l in ipairs(lines) do
    width = math.max(width, vim.api.nvim_strwidth(l))
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = 'wipe'

  for i = 1, #rows do
    vim.hl.range(buf, ns, 'VimdiffxMenuKey', { i - 1, 1 }, { i - 1, 1 + key_w })
  end

  local height = math.min(#lines, vim.o.lines - 6)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    style = 'minimal',
    border = 'rounded',
    title = ' Keys ',
  })

  for _, lhs in ipairs({ 'q', '<Esc>', 'g?' }) do
    vim.keymap.set('n', lhs, function()
      pcall(vim.api.nvim_win_close, win, true)
    end, { buffer = buf, nowait = true })
  end

  vim.api.nvim_create_autocmd('WinLeave', {
    buffer = buf,
    once = true,
    callback = function()
      pcall(vim.api.nvim_win_close, win, true)
    end,
  })
end

return Panel
