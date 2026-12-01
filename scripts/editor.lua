-- $GIT_EDITOR / $GIT_SEQUENCE_EDITOR for vimdiffx: open the file in the Nvim that started git and wait for it.
-- Run as: nvim --headless --clean -l scripts/editor.lua <file>
local file = vim.fn.fnamemodify(arg[1], ':p')
local server = os.getenv('VIMDIFFX_SERVER')
local session = os.getenv('VIMDIFFX_SESSION') or '0'

local ok, chan = pcall(vim.fn.sockconnect, 'pipe', server, { rpc = true })

if not ok or chan == 0 then
  io.stderr:write(('vimdiffx: cannot reach Nvim at %s\n'):format(server))
  os.exit(1)
end

local function call(fn, ...)
  return vim.rpcrequest(chan, 'nvim_exec_lua', ('return require("vimdiffx.editor").%s(...)'):format(fn), { ... })
end

local opened, key = pcall(call, 'open', file, session)

if not opened then
  os.exit(1)
end

while true do
  local polled, state = pcall(call, 'state', key)

  if not polled or state == 'abort' then
    os.exit(1)
  elseif state == 'done' then
    os.exit(0)
  end

  vim.uv.sleep(100)
end
