-- Hunk actions inside diff panes, for the diffs a view marks with `spec.data.hunks`:
--   'worktree': Index (or nothing) | Working tree  -> stage / discard work tree changes
--   'index':    HEAD (or nothing)  | Index         -> unstage index changes
-- They act on the hunk under the cursor, or on the selected lines (visual mode), from either pane.
local buffers = require('vimdiffx.buffers')
local config = require('vimdiffx.config')
local hunks = require('vimdiffx.hunks')
local util = require('vimdiffx.util')

local M = {}

M.default_keymaps = {
  stage = '<leader>hs',
  unstage = '<leader>hu',
  discard = '<leader>hr',
}

---@param panes vimdiffx.Panes
---@return 'worktree'|'index'|nil kind of the right side, nil when hunk actions do not apply
local function target(panes)
  local spec = panes.spec
  local kind = spec and type(spec.data) == 'table' and spec.data.hunks

  if not kind or #spec.sides ~= 2 or spec.diff == false then
    return nil
  end

  local left, right = spec.sides[1], spec.sides[2]

  if left.buf or right.buf then
    return nil
  end

  -- The right side must be what the actions change (a deleted file shows EMPTY there)
  if (kind == 'worktree' and right.rev == nil) or (kind == 'index' and right.rev == ':0') then
    return kind
  end

  return nil
end

--- Range in right-pane line numbers for the cursor / selection of the current pane
---@param panes vimdiffx.Panes
---@param visual boolean
---@return vimdiffx.Range?
local function range(panes, visual)
  local l1, l2 = vim.fn.line('.'), vim.fn.line('.')

  if visual then
    l1, l2 = vim.fn.line('v'), vim.fn.line('.')

    if l1 > l2 then
      l1, l2 = l2, l1
    end
  end

  local side = panes:side_of()

  if side == 2 then
    return { l1, l2, partial = visual }
  end

  -- Left pane: the hunks touching these lines, as right-side lines
  local left = vim.api.nvim_buf_get_lines(panes.bufs[1], 0, -1, false)
  local right = vim.api.nvim_buf_get_lines(panes.bufs[2], 0, -1, false)
  local first, last

  for _, h in ipairs(hunks.diff(left, right)) do
    if hunks.selection(h, { l1, l2 }, 'old') ~= 'none' then
      local s, e = hunks.span(h, 'new')
      first = first and math.min(first, s) or s
      last = last and math.max(last, e) or e
    end
  end

  return first and { first, last } or nil
end

---@param panes vimdiffx.Panes
---@param op 'stage'|'unstage'|'discard'
---@param visual boolean
local function run(panes, op, visual)
  local kind = target(panes)
  local wanted = op == 'unstage' and 'index' or 'worktree'

  if kind ~= wanted then
    util.warn(op == 'unstage' and 'Unstage works on Index changes (HEAD | Index)' or ('To %s, show the Working tree against the Index'):format(op))
    return
  end

  local r = range(panes, visual)

  if visual then
    vim.api.nvim_feedkeys(vim.keycode('<Esc>'), 'nx', false)
  end

  if not r then
    util.warn('No change under the cursor')
    return
  end

  local spec = panes.spec --[[@as vimdiffx.PaneSpec]]
  local path = spec.sides[2].path or spec.path --[[@as string]]

  -- The work tree buffer may have unsaved edits: stage what is on screen
  local ok, why = hunks[op](spec.repo, path, r)

  if not ok then
    if why then
      util.warn(('Nothing to %s: %s'):format(op, why))
    end

    return
  end

  for _, buf in ipairs(panes.bufs) do
    buffers.reload(buf)
  end

  spec.repo:refresh()
end

--- Stage the hunk under the cursor / the selected lines
---@param panes vimdiffx.Panes
---@param visual boolean?
function M.stage(panes, visual)
  run(panes, 'stage', visual or false)
end

--- Unstage the hunk under the cursor / the selected lines
---@param panes vimdiffx.Panes
---@param visual boolean?
function M.unstage(panes, visual)
  run(panes, 'unstage', visual or false)
end

--- Discard the hunk under the cursor / the selected lines (undo in the work tree buffer brings it back)
---@param panes vimdiffx.Panes
---@param visual boolean?
function M.discard(panes, visual)
  run(panes, 'discard', visual or false)
end

--- Pane keymaps for the hunk actions that apply to what the panes show
---@param panes vimdiffx.Panes
---@return vimdiffx.PaneKeymap[]
function M.keymaps(panes)
  local keys = config.keymaps('panes', M.default_keymaps)
  local kind = target(panes)
  local out = {}

  local applies = {
    stage = kind == 'worktree',
    discard = kind == 'worktree',
    unstage = kind == 'index',
  }

  local desc = {
    stage = 'Stage hunk / selected lines',
    unstage = 'Unstage hunk / selected lines',
    discard = 'Discard hunk / selected lines',
  }

  for op, lhs_list in pairs(keys) do
    if applies[op] then
      for _, lhs in ipairs(lhs_list) do
        table.insert(out, { 'n', lhs, function() run(panes, op, false) end, desc = desc[op] })
        table.insert(out, { 'x', lhs, function() run(panes, op, true) end, desc = desc[op] })
      end
    end
  end

  return out
end

return M
