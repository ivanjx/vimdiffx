local M = {}

local did_setup = false

--- Configure vimdiffx (optional: defaults apply without it)
---@param opts table?
function M.setup(opts)
  require('vimdiffx.config').setup(opts)
  did_setup = true
  M._init()
end

function M._init()
  -- Snapshot editor gutter defaults before VimEnter dashboards/explorers can clobber window 0
  if vim.bo[0].buftype == '' then
    M._default_gutter = {
      number = vim.wo[0].number,
      relativenumber = vim.wo[0].relativenumber,
      signcolumn = vim.wo[0].signcolumn,
      statuscolumn = vim.wo[0].statuscolumn,
    }
  end

  require('vimdiffx.hl').setup()
  require('vimdiffx.commands').setup()
  require('vimdiffx.ui.mouse').setup()

  -- Both also turn themselves off when disabled, so setup() called again can switch them either way
  require('vimdiffx.signs').setup()
  require('vimdiffx.views.merge').setup()
end

---@return boolean
function M.did_setup()
  return did_setup
end

-- Entry points (also reachable as :Vdx subcommands)

--- Toggle the Git tab
function M.status()
  require('vimdiffx.views.status').toggle()
end

---@param args string[]?
function M.diff(args)
  require('vimdiffx.views.diff').open(args or {})
end

---@param args string[]?
function M.log(args)
  require('vimdiffx.views.log').open({ args = args })
end

---@param path string?
function M.history(path)
  require('vimdiffx.views.log').history(path)
end

function M.blame()
  require('vimdiffx.views.blame').toggle()
end

---@param args string[]?
function M.commit(args)
  require('vimdiffx.actions.commit').commit(nil, { args = args })
end

return M
