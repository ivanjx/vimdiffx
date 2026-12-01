-- Clickable statusline / winbar segments
local M = {}

---@type table<integer, fun(clicks: integer, button: string, mods: string)>
local callbacks = {}

---@type table<string, integer[]>
local owned = {}

local next_id = 0

---@diagnostic disable-next-line: duplicate-set-field
_G.VimdiffxClick = function(id, clicks, button, mods)
  local fn = callbacks[id]

  if fn then
    vim.schedule(function()
      fn(clicks, button, vim.trim(mods))
    end)
  end
end

--- Escape text for a statusline expression
---@param s string
---@return string
function M.escape(s)
  return (s:gsub('%%', '%%%%'))
end

--- Forget the callbacks an owner registered (call before rebuilding its bar)
---@param owner string
function M.clear(owner)
  for _, id in ipairs(owned[owner] or {}) do
    callbacks[id] = nil
  end

  owned[owner] = {}
end

--- A clickable segment
---@param owner string groups callbacks so they can be cleared together
---@param label string plain text
---@param fn fun(clicks: integer, button: string, mods: string)
---@param hl string? highlight group
---@return string
function M.button(owner, label, fn, hl)
  next_id = next_id + 1
  callbacks[next_id] = fn
  owned[owner] = owned[owner] or {}
  table.insert(owned[owner], next_id)

  return ('%%#%s#%%%d@v:lua.VimdiffxClick@%s%%X%%*'):format(hl or 'VimdiffxButton', next_id, M.escape(label))
end

--- Plain highlighted text
---@param label string
---@param hl string?
---@return string
function M.text(label, hl)
  return ('%%#%s#%s%%*'):format(hl or 'VimdiffxWinbar', M.escape(label))
end

return M
