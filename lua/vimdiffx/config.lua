local M = {}

---@class vimdiffx.Config
M.defaults = {
  git_cmd = 'git',

  -- Plain glyphs by default: they render in every font (no Nerd Font needed)
  glyphs = {
    fold_open = '▾',
    fold_closed = '▸',
    file = '',
    folder = '',
    current = '●',
    commit = '●',
  },

  sidebar = {
    width = 40,
  },

  diff = {
    layout = 'vertical',   -- 'vertical' = side by side, 'horizontal' = stacked
    foldlevel = 99,        -- 99 shows whole files, 0 folds unchanged lines away
    algorithm = 'histogram',
    tree = false,          -- Diff tab file list as a folder tree instead of flat paths
  },

  status = {
    untracked = 'all',     -- 'all' | 'normal' | 'no' (passed to --untracked-files)
    tree = false,          -- list files as a folder tree instead of flat paths
  },

  commit = {
    verbose = true,        -- show the staged diff below the message (git commit -v)
  },

  log = {
    max_count = 1000,
  },

  signs = {
    enabled = true,
    text = {
      add = '│',
      change = '│',
      delete = '_',
      topdelete = '‾',
      changedelete = '~',
      untracked = '┆',
    },
  },

  blame = {},
  merge = {},
  branches = {},
  stash = {},

  mouse = {
    enabled = true,
    -- The wheel scrolls the window under the pointer without focusing it, and 'scrollbind' only follows the
    -- focused window: focus scroll-bound windows before scrolling them so both sides of a diff move together
    focus_on_scroll = true,
  },

  -- Per view: action name -> key (string), keys (list) or false to disable.
  -- Views declare their own defaults; these tables only hold user overrides.
  keymaps = {},
}

---@type vimdiffx.Config
M.options = vim.deepcopy(M.defaults)

---@param opts table?
function M.setup(opts)
  M.options = vim.tbl_deep_extend('force', vim.deepcopy(M.defaults), opts or {})
end

--- A view's options: the user's table merged over the view's own defaults
---@param name string
---@param defaults table?
---@return table
function M.get(name, defaults)
  return vim.tbl_deep_extend('force', defaults or {}, M.options[name] or {})
end

--- A view's keymaps: user overrides merged over the view's defaults, every value a list of keys
---@param view string
---@param defaults table<string, string|string[]|false>
---@return table<string, string[]>
function M.keymaps(view, defaults)
  local merged = vim.tbl_extend('force', defaults, M.options.keymaps[view] or {})
  local out = {}

  for action, keys in pairs(merged) do
    if keys then
      out[action] = type(keys) == 'table' and keys or { keys }
    end
  end

  return out
end

return M
