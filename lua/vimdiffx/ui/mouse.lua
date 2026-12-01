-- Mouse handling for vimdiffx buffers.
--
-- Buffer-local mouse mappings only fire when the buffer's window already has focus, so a first click into a panel
-- would just move the cursor. Watching keys with vim.on_key instead sees every click wherever it lands.
local config = require('vimdiffx.config')

local M = {}

---@class vimdiffx.MouseHandlers
---@field click fun(pos: vim.fn.getmousepos.ret)? left click (focus and cursor have moved already)
---@field double fun(pos: vim.fn.getmousepos.ret)? double click
---@field right fun(pos: vim.fn.getmousepos.ret)? right click (focus and cursor moved to the clicked line first)

---@type table<integer, vimdiffx.MouseHandlers>
local handlers = {}

--- Handle mouse clicks on a buffer (removed when the buffer is wiped out)
---@param buf integer
---@param h vimdiffx.MouseHandlers
function M.attach(buf, h)
  handlers[buf] = h

  vim.api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    once = true,
    callback = function()
      handlers[buf] = nil
    end,
  })
end

local keys = {
  left = vim.keycode('<LeftMouse>'),
  double = vim.keycode('<2-LeftMouse>'),
  right = vim.keycode('<RightMouse>'),
}

local wheel = {
  [vim.keycode('<ScrollWheelUp>')] = true,
  [vim.keycode('<ScrollWheelDown>')] = true,
  [vim.keycode('<ScrollWheelLeft>')] = true,
  [vim.keycode('<ScrollWheelRight>')] = true,
}

local ns

---@param key string
---@return string?
local function on_key(key)
  if not config.options.mouse.enabled then
    return
  end

  local is_click = key == keys.left or key == keys.double or key == keys.right

  if not is_click and not wheel[key] then
    return
  end

  if vim.api.nvim_get_mode().mode ~= 'n' then
    return
  end

  local pos = vim.fn.getmousepos()

  if pos.winid == 0 or not vim.api.nvim_win_is_valid(pos.winid) then
    return
  end

  if wheel[key] then
    if config.options.mouse.focus_on_scroll and pos.winid ~= vim.api.nvim_get_current_win() and vim.wo[pos.winid].scrollbind then
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(pos.winid) then
          vim.api.nvim_set_current_win(pos.winid)
        end

        vim.api.nvim_feedkeys(key, 'n', false)
      end)

      return ''
    end

    return
  end

  -- Clicks on the winbar / statusline (line 0) are left to their own handlers
  local h = handlers[vim.api.nvim_win_get_buf(pos.winid)]

  if not h or pos.line == 0 then
    return
  end

  if key == keys.left then
    if h.click then
      vim.schedule(function()
        h.click(pos)
      end)
    end

    return
  end

  local fn = key == keys.double and h.double or h.right

  if not fn then
    return
  end

  vim.schedule(function()
    if not vim.api.nvim_win_is_valid(pos.winid) then
      return
    end

    vim.api.nvim_set_current_win(pos.winid)
    pcall(vim.api.nvim_win_set_cursor, pos.winid, { pos.line, math.max(pos.column - 1, 0) })
    fn(pos)
  end)

  -- Swallow the default action: double click would select a word, right click open the PopUp menu
  return ''
end

function M.setup()
  if not ns then
    ns = vim.on_key(on_key, nil)
  end
end

return M
