-- vimdiffx tabs: a sidebar panel on the left and a diff pane region on the right
local Panes = require('vimdiffx.ui.diffpanes')
local config = require('vimdiffx.config')

local M = {}

---@class vimdiffx.TabOpts
---@field name string kind of tab ('status', 'diff', 'log', ...), stored in t:vimdiffx
---@field panel vimdiffx.Panel sidebar
---@field width integer? sidebar width (default: config.sidebar.width)
---@field keymaps (fun(panes: vimdiffx.Panes): vimdiffx.PaneKeymap[])? buffer-local keys of the diff panes
---@field placeholder string[]? text of the diff region when no file is shown
---@field on_close fun()? the tab was closed

---@class vimdiffx.Tab
---@field tabpage integer
---@field name string
---@field panel vimdiffx.Panel
---@field panes vimdiffx.Panes
---@field width integer
---@field opts vimdiffx.TabOpts
local Tab = {}
Tab.__index = Tab

---@type vimdiffx.Tab[]
local tabs = {}

local gutter_opts = { 'number', 'relativenumber', 'signcolumn', 'statuscolumn' }

---@param win integer
---@return boolean
local function is_editor_win(win)
  if vim.api.nvim_win_get_config(win).relative ~= '' or vim.wo[win].winfixbuf then
    return false
  end

  return vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ''
end

---@param win integer
---@return table<string, any>
local function read_gutter(win)
  local out = {}

  for _, opt in ipairs(gutter_opts) do
    out[opt] = vim.wo[win][opt]
  end

  return out
end

--- Gutter options for a new tab's diff panes, taken from a normal editing window so opening vimdiffx from a
--- sidebar/dashboard or with local-only `number` does not drop line numbers
---@return table<string, any>
local function resolve_pane_opts()
  local origin = vim.api.nvim_get_current_win()

  if is_editor_win(origin) then
    return read_gutter(origin)
  end

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if is_editor_win(win) then
      return read_gutter(win)
    end
  end

  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if not vim.t[tab].vimdiffx then
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if is_editor_win(win) then
          return read_gutter(win)
        end
      end
    end
  end

  for _, t in ipairs(tabs) do
    if t:valid() and t._pane_opts then
      return vim.deepcopy(t._pane_opts)
    end
  end

  local out = {}

  for _, opt in ipairs(gutter_opts) do
    out[opt] = vim.api.nvim_get_option_value(opt, { scope = 'global' })
  end

  local fallback = require('vimdiffx')._default_gutter

  if fallback and vim.bo[vim.api.nvim_win_get_buf(origin)].buftype ~= '' and not out.number and not out.relativenumber then
    return vim.deepcopy(fallback)
  end

  return out
end

---@param win integer
---@param pane_opts table<string, any>
local function apply_pane_opts(win, pane_opts)
  vim.api.nvim_win_call(win, function()
    for _, opt in ipairs(gutter_opts) do
      vim.wo[win][opt] = pane_opts[opt]
    end
  end)
end

--- Open a new tab with a sidebar and an empty diff region; focus goes to the sidebar
---@param opts vimdiffx.TabOpts
---@return vimdiffx.Tab
function M.open(opts)
  local pane_opts = resolve_pane_opts()

  vim.cmd('tabnew')

  local scratch = vim.api.nvim_get_current_buf()
  local tabpage = vim.api.nvim_get_current_tabpage()
  local main = vim.api.nvim_get_current_win()
  apply_pane_opts(main, pane_opts)

  local self = setmetatable({
    tabpage = tabpage,
    name = opts.name,
    panel = opts.panel,
    width = opts.width or config.options.sidebar.width,
    opts = opts,
    _pane_opts = pane_opts,
  }, Tab)

  self.panes = Panes.new({
    tab = tabpage,
    win = main,
    keymaps = opts.keymaps,
    placeholder = opts.placeholder,
    create = function()
      local anchor = self:sidebar()
      local win = vim.api.nvim_open_win(self.panes.placeholder, false, { split = 'right', win = anchor })
      apply_pane_opts(win, self._pane_opts)

      return win
    end,
  })

  -- The empty buffer :tabnew made is not needed
  if vim.api.nvim_buf_is_valid(scratch) and scratch ~= self.panes.placeholder and vim.api.nvim_buf_get_name(scratch) == '' then
    pcall(vim.api.nvim_buf_delete, scratch, { force = true })
  end

  self._sidebar = vim.api.nvim_open_win(opts.panel.buf, true, { split = 'left', win = main, width = self.width })
  opts.panel:show(self._sidebar)

  vim.t[tabpage].vimdiffx = opts.name
  table.insert(tabs, self)

  local group = vim.api.nvim_create_augroup('vimdiffx.tab.' .. tabpage, { clear = true })

  vim.api.nvim_create_autocmd('TabClosed', {
    group = group,
    callback = function()
      if not vim.api.nvim_tabpage_is_valid(tabpage) then
        pcall(vim.api.nvim_del_augroup_by_id, group)

        for i, t in ipairs(tabs) do
          if t == self then
            table.remove(tabs, i)
            break
          end
        end

        if opts.on_close then
          opts.on_close()
        end
      end
    end,
  })

  return self
end

---@return boolean
function Tab:valid()
  return vim.api.nvim_tabpage_is_valid(self.tabpage)
end

--- Sidebar window, reopened if it was closed
---@return integer
function Tab:sidebar()
  if self._sidebar and vim.api.nvim_win_is_valid(self._sidebar) and vim.api.nvim_win_get_tabpage(self._sidebar) == self.tabpage then
    return self._sidebar
  end

  local first = vim.api.nvim_tabpage_list_wins(self.tabpage)[1]
  self._sidebar = vim.api.nvim_open_win(self.panel.buf, false, { split = 'left', win = first, width = self.width })
  vim.api.nvim_win_call(self._sidebar, function()
    vim.cmd('wincmd H')
  end)
  vim.api.nvim_win_set_width(self._sidebar, self.width)
  self.panel:show(self._sidebar)

  return self._sidebar
end

--- Put another panel in the sidebar
---@param panel vimdiffx.Panel
function Tab:set_panel(panel)
  self.panel = panel
  panel:show(self:sidebar())
end

function Tab:focus()
  vim.api.nvim_set_current_tabpage(self.tabpage)
end

function Tab:focus_sidebar()
  self:focus()
  vim.api.nvim_set_current_win(self:sidebar())
end

function Tab:close()
  if not self:valid() then
    return
  end

  if #vim.api.nvim_list_tabpages() == 1 then
    local pane_opts = resolve_pane_opts()
    vim.cmd('tabnew')
    apply_pane_opts(vim.api.nvim_get_current_win(), pane_opts)
  end

  vim.cmd(vim.api.nvim_tabpage_get_number(self.tabpage) .. 'tabclose!')
end

--- The vimdiffx tab of a kind (the current one first)
---@param name string
---@return vimdiffx.Tab?
function M.find(name)
  local current = vim.api.nvim_get_current_tabpage()
  local found

  for _, t in ipairs(tabs) do
    if t:valid() and t.name == name then
      if t.tabpage == current then
        return t
      end

      found = found or t
    end
  end

  return found
end

--- The vimdiffx tab that is current, if any
---@return vimdiffx.Tab?
function M.current()
  local current = vim.api.nvim_get_current_tabpage()

  for _, t in ipairs(tabs) do
    if t.tabpage == current then
      return t
    end
  end

  return nil
end

return M
