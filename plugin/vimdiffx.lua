if vim.g.loaded_vimdiffx then
  return
end

vim.g.loaded_vimdiffx = true

if vim.fn.has('nvim-0.11') == 0 then
  vim.notify('vimdiffx needs Nvim 0.11 or newer', vim.log.levels.ERROR)
  return
end

-- Works with defaults; require('vimdiffx').setup({...}) reconfigures
require('vimdiffx')._init()
