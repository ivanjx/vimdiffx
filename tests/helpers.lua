local M = {}

local dirs = {}

--- Assert deep equality with a readable message
function M.eq(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    error(('%sexpected:\n%s\ngot:\n%s'):format(msg and (msg .. '\n') or '', vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

function M.truthy(value, msg)
  if not value then
    error(msg or 'expected a truthy value', 2)
  end
end

--- Wait until fn() is truthy (processing events meanwhile)
function M.wait(fn, timeout, msg)
  if not vim.wait(timeout or 5000, fn, 20) then
    error('timed out' .. (msg and (': ' .. msg) or ''), 2)
  end
end

---@class TestRepo
---@field dir string
---@field git fun(...: string): string stdout; errors on failure
---@field write fun(rel: string, content: string)
---@field read fun(rel: string): string
---@field repo fun(): vimdiffx.Repo

--- A fresh repository in a temp folder with one commit (README)
---@param opts {empty: boolean?}?
---@return TestRepo
function M.repo(opts)
  opts = opts or {}

  local dir = require('vimdiffx.util').normalize(vim.fn.tempname())
  vim.fn.mkdir(dir, 'p')
  dirs[#dirs + 1] = dir

  local t = { dir = dir }

  function t.git(...)
    local res = vim.system({ 'git', ... }, { cwd = dir }):wait()

    if res.code ~= 0 then
      error(('git %s failed: %s'):format(table.concat({ ... }, ' '), res.stderr), 2)
    end

    return res.stdout
  end

  function t.write(rel, content)
    local path = dir .. '/' .. rel
    vim.fn.mkdir(vim.fn.fnamemodify(path, ':h'), 'p')
    local f = assert(io.open(path, 'wb'))
    f:write(content)
    f:close()
  end

  function t.read(rel)
    local f = assert(io.open(dir .. '/' .. rel, 'rb'))
    local data = f:read('*a')
    f:close()
    return data
  end

  function t.repo()
    return assert(require('vimdiffx.repo').find(dir))
  end

  t.git('init', '-q', '-b', 'main')
  t.git('config', 'user.name', 'Test')
  t.git('config', 'user.email', 'test@example.com')
  t.git('config', 'core.autocrlf', 'false')
  t.git('config', 'commit.gpgsign', 'false')

  if not opts.empty then
    t.write('README.md', 'hello\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'initial')
  end

  return t
end

--- Back to a single empty window between tests
function M.cleanup()
  pcall(vim.cmd, 'silent! tabonly!')
  pcall(vim.cmd, 'silent! only!')

  -- The window left may be a vimdiffx sidebar, which pins its buffer
  vim.wo.winfixbuf = false
  pcall(vim.cmd, 'silent! enew!')

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if buf ~= vim.api.nvim_get_current_buf() then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
end

---@class TestChild
---@field chan integer
---@field lua fun(code: string, ...): any run Lua in the child (`...` as its varargs) and return its result
---@field input fun(keys: string) type keys
---@field click fun(row: integer, col: integer, button: string?, count: integer?) mouse press + release, 0-based screen cell
---@field wait fun(code: string, timeout: integer?, msg: string?) wait until the Lua expression `code` is truthy in the child
---@field stop fun()

--- An embedded Nvim with a UI attached (needed for typed keys and mouse input) and vimdiffx loaded
---@param opts {width: integer?, height: integer?}?
---@return TestChild
function M.child(opts)
  opts = opts or {}

  local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
  local chan = vim.fn.jobstart({ vim.v.progpath, '--embed', '--clean', '-n' }, { rpc = true })
  vim.rpcrequest(chan, 'nvim_ui_attach', opts.width or 120, opts.height or 40, { rgb = true })
  vim.rpcrequest(chan, 'nvim_exec_lua', [[
    vim.opt.rtp:prepend(...)
    vim.o.shadafile = 'NONE'
    vim.cmd('runtime plugin/vimdiffx.lua')
  ]], { root })

  local c = { chan = chan }

  function c.lua(code, ...)
    return vim.rpcrequest(chan, 'nvim_exec_lua', code, { ... })
  end

  function c.input(keys)
    vim.rpcrequest(chan, 'nvim_input', keys)
  end

  function c.click(row, col, button, count)
    button = button or 'left'

    for _ = 1, count or 1 do
      vim.rpcrequest(chan, 'nvim_input_mouse', button, 'press', '', 0, row, col)
      vim.rpcrequest(chan, 'nvim_input_mouse', button, 'release', '', 0, row, col)
    end
  end

  function c.wait(code, timeout, msg)
    local ok = vim.wait(timeout or 5000, function()
      local value = vim.rpcrequest(chan, 'nvim_exec_lua', 'return ' .. code, {})
      return value ~= vim.NIL and value ~= false and value ~= nil
    end, 30)

    if not ok then
      error('timed out waiting for ' .. (msg or code), 2)
    end
  end

  function c.stop()
    vim.fn.jobstop(chan)
  end

  return c
end

return M
