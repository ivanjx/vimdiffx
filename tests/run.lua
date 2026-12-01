-- Test runner: nvim --headless --clean -l tests/run.lua [file-pattern] [test-pattern]
local root = vim.fn.fnamemodify(arg[0], ':p:h:h')
vim.opt.rtp:prepend(root)
package.path = root .. '/tests/?.lua;' .. package.path

vim.o.swapfile = false
vim.o.shadafile = 'NONE'
vim.cmd('runtime plugin/vimdiffx.lua')

local file_pattern = arg[1]
local test_pattern = arg[2]

local tests = {}
local prefix = {}

_G.describe = function(name, fn)
  table.insert(prefix, name)
  fn()
  table.remove(prefix)
end

_G.it = function(name, fn)
  tests[#tests + 1] = { name = table.concat(prefix, ' › ') .. ' › ' .. name, fn = fn }
end

local files = vim.fn.globpath(root .. '/tests/spec', '*_spec.lua', false, true)
table.sort(files)

for _, file in ipairs(files) do
  if not file_pattern or file:find(file_pattern, 1, true) then
    dofile(file)
  end
end

local helpers = require('helpers')
local passed, failed = 0, 0

for _, t in ipairs(tests) do
  if not test_pattern or t.name:find(test_pattern, 1, true) then
    local ok, err = xpcall(t.fn, debug.traceback)
    helpers.cleanup()

    if ok then
      passed = passed + 1
      io.stdout:write('ok   ' .. t.name .. '\n')
    else
      failed = failed + 1
      io.stdout:write('FAIL ' .. t.name .. '\n' .. tostring(err) .. '\n')
    end
  end
end

io.stdout:write(('\n%d passed, %d failed\n'):format(passed, failed))
os.exit(failed > 0 and 1 or 0)
