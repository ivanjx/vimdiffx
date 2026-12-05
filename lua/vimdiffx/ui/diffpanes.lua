-- The diff region of a vimdiffx tab: 1-4 windows showing file versions side by side (or stacked) in diff mode.
-- Windows are reused between files, so moving through a file list does not flicker.
local buffers = require('vimdiffx.buffers')
local config = require('vimdiffx.config')

---@class vimdiffx.PaneSide
---@field rev string? see buffers.lua: nil = work tree, ':0' index, ':1'-':3' conflict stages, 'EMPTY', or a commit
---@field path string? repo-relative path (default: the spec's path)
---@field buf integer? show this buffer instead of a revision
---@field label string? winbar label (default: derived from rev)

---@class vimdiffx.PaneSpec
---@field repo vimdiffx.Repo
---@field path string?
---@field sides vimdiffx.PaneSide[] left to right (top to bottom when stacked)
---@field focus integer? side the cursor goes to (default: the last one)
---@field enter boolean? move focus into the panes (default: stay in the current window)
---@field diff boolean? false: show the sides without diff mode
---@field layout 'vertical'|'horizontal'? override the panes' layout
---@field jump boolean? false: do not move to the first change
---@field data any? caller data, available as panes.spec.data
---@field after_show fun(panes: vimdiffx.Panes)? called after every show of this spec (also redraws such as a layout toggle)

---@class vimdiffx.PaneKeymap
---@field [1] string|string[] mode(s)
---@field [2] string lhs
---@field [3] fun() rhs
---@field desc string?

---@class vimdiffx.PanesOpts
---@field tab integer tabpage
---@field win integer initial window of the region
---@field create fun(): integer opens a new window for the region when all of its windows are gone
---@field keymaps (fun(panes: vimdiffx.Panes): vimdiffx.PaneKeymap[])? buffer-local keys while a buffer is shown
---@field placeholder string[]? text shown when no file is selected

---@class vimdiffx.Panes
---@field tab integer
---@field wins integer[]
---@field bufs integer[]
---@field spec vimdiffx.PaneSpec?
---@field layout 'vertical'|'horizontal'
---@field opts vimdiffx.PanesOpts
local Panes = {}
Panes.__index = Panes

local labels = {
  [':0'] = 'Index',
  [':1'] = 'Base',
  [':2'] = 'Ours',
  [':3'] = 'Theirs',
  EMPTY = '(none)',
}

--- Winbar label of a revision
---@param rev string?
---@return string
function Panes.label(rev)
  if rev == nil then
    return 'Working tree'
  end

  if labels[rev] then
    return labels[rev]
  end

  if rev:match('^%x+$') and #rev >= 40 then
    return rev:sub(1, 8)
  end

  return rev
end

---@param opts vimdiffx.PanesOpts
---@return vimdiffx.Panes
function Panes.new(opts)
  local self = setmetatable({
    tab = opts.tab,
    wins = { opts.win },
    bufs = {},
    layout = config.options.diff.layout,
    opts = opts,
    _maps = {},
    _attached = false,
  }, Panes)

  self.placeholder = vim.api.nvim_create_buf(false, true)
  vim.bo[self.placeholder].bufhidden = 'hide'
  self:set_placeholder(opts.placeholder or { '', '  Select a file to see its changes' })

  local group = vim.api.nvim_create_augroup('vimdiffx.panes.' .. self.placeholder, { clear = true })
  self._group = group

  -- Keys only exist while this tab is the current one, so they never leak into normal editing elsewhere
  vim.api.nvim_create_autocmd('TabEnter', {
    group = group,
    callback = function()
      if vim.api.nvim_get_current_tabpage() == self.tab then
        self:_attach()
      end
    end,
  })

  vim.api.nvim_create_autocmd('TabLeave', {
    group = group,
    callback = function()
      if vim.api.nvim_get_current_tabpage() == self.tab then
        self:_detach()
      end
    end,
  })

  vim.api.nvim_create_autocmd('TabClosed', {
    group = group,
    callback = function()
      if not vim.api.nvim_tabpage_is_valid(self.tab) then
        self:destroy()
      end
    end,
  })

  self:clear()

  return self
end

---@param lines string[]
function Panes:set_placeholder(lines)
  vim.bo[self.placeholder].modifiable = true
  vim.api.nvim_buf_set_lines(self.placeholder, 0, -1, false, lines)
  vim.bo[self.placeholder].modifiable = false
end

--- Valid windows of the region, in order
---@return integer[]
function Panes:valid_wins()
  local wins = {}

  for _, win in ipairs(self.wins) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == self.tab then
      wins[#wins + 1] = win
    end
  end

  self.wins = wins

  return wins
end

---@param win integer
local function diffoff(win)
  if vim.wo[win].diff then
    vim.api.nvim_win_call(win, function()
      vim.cmd('diffoff')
    end)
  end
end

-- LSP extras hidden in the buffers the panes show in diff mode: diff mode does not count the virtual lines of code
-- lenses, so the sides drift apart while scrolling; inlay hints shift text between the sides
local extras = { 'codelens', 'inlay_hint' }

--- Buffers whose extras are hidden: the panes showing them, and which extras were enabled before
---@type table<integer, {owners: table<vimdiffx.Panes, true>, enabled: table<string, boolean>, pending: boolean?}>
local hidden = {}

---@param buf integer
---@return boolean
local function extras_enabled(buf)
  for _, name in ipairs(extras) do
    if vim.lsp[name].is_enabled({ bufnr = buf }) then
      return true
    end
  end

  return false
end

---@param buf integer
local function disable_extras(buf)
  for _, name in ipairs(extras) do
    if vim.lsp[name].is_enabled({ bufnr = buf }) then
      vim.lsp[name].enable(false, { bufnr = buf })
    end
  end
end

-- Language servers and plugins enable the extras again (on attach, BufEnter, ...): hide them before they show up
vim.api.nvim_set_decoration_provider(vim.api.nvim_create_namespace('vimdiffx.panes'), {
  on_win = function(_, _, buf)
    local h = hidden[buf]

    if h and not h.pending and extras_enabled(buf) then
      h.pending = true

      vim.schedule(function()
        h.pending = nil

        if hidden[buf] == h and vim.api.nvim_buf_is_valid(buf) then
          disable_extras(buf)
        end
      end)
    end

    return false
  end,
})

--- Hide the extras of the buffers the panes now show in diff mode, and give back those of the buffers they no longer show
---@param bufs integer[]
function Panes:_hide_extras(bufs)
  local shown = {}

  for _, buf in ipairs(bufs) do
    shown[buf] = true

    if not hidden[buf] then
      local enabled = {}

      for _, name in ipairs(extras) do
        enabled[name] = vim.lsp[name].is_enabled({ bufnr = buf })
      end

      hidden[buf] = { owners = {}, enabled = enabled }
      disable_extras(buf)
    end

    hidden[buf].owners[self] = true
  end

  for buf, h in pairs(hidden) do
    if h.owners[self] and not shown[buf] then
      h.owners[self] = nil

      if next(h.owners) == nil then
        hidden[buf] = nil

        if vim.api.nvim_buf_is_valid(buf) then
          for name, enabled in pairs(h.enabled) do
            if enabled then
              vim.lsp[name].enable(true, { bufnr = buf })
            end
          end
        end
      end
    end
  end
end

--- Make the region exactly `n` windows in the given layout
---@param n integer
---@param layout 'vertical'|'horizontal'
---@return integer[]
function Panes:_ensure(n, layout)
  local wins = self:valid_wins()

  if #wins == 0 then
    wins = { self.opts.create() }
  end

  -- Changing direction: start over from the first window
  if layout ~= self._current_layout then
    for i = #wins, 2, -1 do
      pcall(vim.api.nvim_win_close, wins[i], true)
      wins[i] = nil
    end
  end

  self._current_layout = layout

  for i = #wins, n + 1, -1 do
    pcall(vim.api.nvim_win_close, wins[i], true)
    wins[i] = nil
  end

  while #wins < n do
    wins[#wins + 1] = vim.api.nvim_open_win(self.placeholder, false, {
      split = layout == 'vertical' and 'right' or 'below',
      win = wins[#wins],
    })
  end

  self.wins = wins

  return wins
end

--- Share the region's space evenly between its windows
function Panes:equalize()
  local wins = self:valid_wins()

  if #wins < 2 then
    return
  end

  if self._current_layout == 'vertical' then
    local total = #wins - 1

    for _, win in ipairs(wins) do
      total = total + vim.api.nvim_win_get_width(win)
    end

    local each = math.floor((total - (#wins - 1)) / #wins)

    for i = 1, #wins - 1 do
      vim.api.nvim_win_set_width(wins[i], each)
    end
  else
    local total = #wins - 1

    for _, win in ipairs(wins) do
      total = total + vim.api.nvim_win_get_height(win)
    end

    local each = math.floor((total - (#wins - 1)) / #wins)

    for i = 1, #wins - 1 do
      vim.api.nvim_win_set_height(wins[i], each)
    end
  end
end

--- Show file versions
---@param spec vimdiffx.PaneSpec
function Panes:show(spec)
  local bufs = {}

  for i, side in ipairs(spec.sides) do
    bufs[i] = side.buf or buffers.get(spec.repo, side.rev, side.path or spec.path)
  end

  self:_detach()

  for _, win in ipairs(self:valid_wins()) do
    diffoff(win)
  end

  local layout = spec.layout or self.layout
  local wins = self:_ensure(#bufs, layout)
  local diff = spec.diff ~= false and #bufs > 1

  for i, win in ipairs(wins) do
    local side = spec.sides[i]
    vim.wo[win][0].winfixbuf = false
    vim.api.nvim_win_set_buf(win, bufs[i])

    local label = (side.label or Panes.label(side.rev)):gsub('%%', '%%%%')
    local path = (side.path or spec.path or ''):gsub('%%', '%%%%')
    vim.wo[win].winbar = ('%%#VimdiffxWinbarLabel# %s %%#VimdiffxDim#%%<%s'):format(label, path)
  end

  if diff then
    for _, win in ipairs(wins) do
      vim.api.nvim_win_call(win, function()
        vim.cmd('diffthis')
      end)

      vim.wo[win][0].foldlevel = config.options.diff.foldlevel
    end
  end

  self:_hide_extras(diff and bufs or {})

  self.spec = spec
  self.bufs = bufs
  self:equalize()

  if spec.after_show then
    spec.after_show(self)
  end

  -- A side kept from the previous file may not exist in this one
  local focus = wins[math.min(spec.focus or #wins, #wins)]

  if diff and spec.jump ~= false then
    vim.api.nvim_win_call(focus, function()
      vim.cmd('diffupdate')
      vim.api.nvim_win_set_cursor(0, { 1, 0 })

      if vim.fn.diff_hlID(1, 1) == 0 then
        pcall(vim.cmd, 'keepjumps normal! ]c')
      end

      vim.cmd('normal! zz')
      vim.cmd('syncbind')
    end)
  end

  if spec.enter then
    vim.api.nvim_set_current_win(focus)
  end

  if vim.api.nvim_get_current_tabpage() == self.tab then
    self:_attach()
  end
end

--- Show the placeholder in a single window
---@param lines string[]?
function Panes:clear(lines)
  if lines then
    self:set_placeholder(lines)
  end

  self:_detach()

  for _, win in ipairs(self:valid_wins()) do
    diffoff(win)
  end

  local wins = self:_ensure(1, self._current_layout or self.layout)
  vim.wo[wins[1]][0].winfixbuf = false
  vim.api.nvim_win_set_buf(wins[1], self.placeholder)
  vim.wo[wins[1]].winbar = ''
  vim.wo[wins[1]][0].number = false
  vim.wo[wins[1]][0].relativenumber = false
  self:_hide_extras({})

  self.spec = nil
  self.bufs = {}
end

--- Switch between side by side and stacked, and redraw
function Panes:toggle_layout()
  self.layout = self.layout == 'vertical' and 'horizontal' or 'vertical'

  if self.spec then
    local spec = vim.tbl_extend('force', self.spec, { layout = self.layout, jump = false })
    self:show(spec)
  end
end

--- Index of the side a window shows (default: current window)
---@param win integer?
---@return integer?
function Panes:side_of(win)
  win = win or vim.api.nvim_get_current_win()

  for i, w in ipairs(self.wins) do
    if w == win then
      return i
    end
  end

  return nil
end

--- Is a window part of the region
---@param win integer?
---@return boolean
function Panes:owns(win)
  return self:side_of(win) ~= nil
end

function Panes:_attach()
  if self._attached or not self.opts.keymaps or #self.bufs == 0 then
    return
  end

  self._attached = true

  for _, buf in ipairs(self.bufs) do
    if vim.api.nvim_buf_is_valid(buf) then
      for _, km in ipairs(self.opts.keymaps(self)) do
        local modes = type(km[1]) == 'table' and km[1] or { km[1] }

        for _, mode in ipairs(modes) do
          -- Remember a buffer-local mapping this one shadows
          local saved = vim.api.nvim_buf_call(buf, function()
            return vim.fn.maparg(km[2], mode, false, true)
          end)

          if saved and saved.buffer ~= 1 then
            saved = nil
          end

          vim.keymap.set(mode, km[2], km[3], { buffer = buf, nowait = true, desc = km.desc })
          table.insert(self._maps, { buf = buf, mode = mode, lhs = km[2], saved = saved })
        end
      end
    end
  end
end

function Panes:_detach()
  for _, m in ipairs(self._maps) do
    if vim.api.nvim_buf_is_valid(m.buf) then
      pcall(vim.keymap.del, m.mode, m.lhs, { buffer = m.buf })

      if m.saved and not vim.tbl_isempty(m.saved) then
        vim.api.nvim_buf_call(m.buf, function()
          vim.fn.mapset(m.mode, false, m.saved)
        end)
      end
    end
  end

  self._maps = {}
  self._attached = false
end

function Panes:destroy()
  self:_detach()
  self:_hide_extras({})
  pcall(vim.api.nvim_del_augroup_by_id, self._group)

  if vim.api.nvim_buf_is_valid(self.placeholder) then
    vim.api.nvim_buf_delete(self.placeholder, { force = true })
  end
end

return Panes
