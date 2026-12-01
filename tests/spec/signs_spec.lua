local h = require('helpers')

local signs = require('vimdiffx.signs')

--- line -> 'text hl' of the signs in a buffer
local function placed(buf)
  local out = {}

  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, signs.ns, 0, -1, { details = true })) do
    out[m[2] + 1] = vim.trim(m[4].sign_text) .. ' ' .. m[4].sign_hl_group
  end

  return out
end

local function wait_signs(buf, expected)
  local ok = vim.wait(5000, function()
    return vim.deep_equal(placed(buf), expected)
  end, 20)

  if not ok then
    h.eq(expected, placed(buf))
  end
end

local ten = 'l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n'

---@return TestRepo, integer buf
local function edit_file(content)
  local t = h.repo()
  t.write('a.txt', content)
  t.git('add', '.')
  t.git('commit', '-q', '-m', 'a')

  vim.cmd('edit ' .. vim.fn.fnameescape(t.dir .. '/a.txt'))

  return t, vim.api.nvim_get_current_buf()
end

local function sync_undo()
  vim.cmd('let &undolevels = &undolevels')
end

describe('signs', function()
  it('marks added, changed and deleted lines of a tracked file', function()
    local _, buf = edit_file('l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\n')

    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'l2', 'X', 'l5', 'new', 'l6', 'l8' })

    wait_signs(buf, {
      [1] = '‾ VimdiffxSignDelete',
      [2] = '~ VimdiffxSignChange',
      [4] = '│ VimdiffxSignAdd',
      [5] = '_ VimdiffxSignDelete',
    })

    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { 'l3', 'l4' })
    wait_signs(buf, {
      [1] = '‾ VimdiffxSignDelete',
      [5] = '│ VimdiffxSignAdd',
      [6] = '_ VimdiffxSignDelete',
    })
  end)

  it('marks every line of an untracked file', function()
    local t = h.repo()
    t.write('new.txt', 'a\nb\n')

    vim.cmd('edit ' .. vim.fn.fnameescape(t.dir .. '/new.txt'))
    local buf = vim.api.nvim_get_current_buf()

    wait_signs(buf, { [1] = '┆ VimdiffxSignUntracked', [2] = '┆ VimdiffxSignUntracked' })
  end)

  it('shows no signs for ignored files', function()
    local t = h.repo()
    t.write('.gitignore', '*.log\n')
    t.write('x.log', 'a\n')

    vim.cmd('edit ' .. vim.fn.fnameescape(t.dir .. '/x.log'))
    local buf = vim.api.nvim_get_current_buf()
    vim.wait(300)

    h.eq({}, placed(buf))
  end)

  it('moves between hunks with ]h / [h, with counts and wrapping', function()
    local _, buf = edit_file(ten)

    vim.api.nvim_buf_set_lines(buf, 2, 3, false, { 'L3' })
    vim.api.nvim_buf_set_lines(buf, 7, 8, false, { 'L8' })
    h.wait(function() return #signs.hunks(buf) == 2 end)

    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.cmd('normal ]h')
    h.eq(3, vim.fn.line('.'))
    vim.cmd('normal ]h')
    h.eq(8, vim.fn.line('.'))
    vim.cmd('normal ]h')
    h.eq(3, vim.fn.line('.'), 'wraps to the first hunk')
    vim.cmd('normal [h')
    h.eq(8, vim.fn.line('.'), 'wraps to the last hunk')
    vim.cmd('normal [h')
    h.eq(3, vim.fn.line('.'))

    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.cmd('normal 2]h')
    h.eq(8, vim.fn.line('.'))
  end)

  it('stages the hunk under the cursor, and undoes that stage', function()
    local t, buf = edit_file(ten)

    vim.api.nvim_buf_set_lines(buf, 2, 3, false, { 'L3' })
    vim.api.nvim_buf_set_lines(buf, 7, 8, false, { 'L8' })
    wait_signs(buf, { [3] = '│ VimdiffxSignChange', [8] = '│ VimdiffxSignChange' })

    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.cmd('normal \\hs')

    h.eq('l1\nl2\nL3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n', t.git('show', ':a.txt'))
    wait_signs(buf, { [8] = '│ VimdiffxSignChange' })

    vim.cmd('normal \\hu')
    h.eq(ten, t.git('show', ':a.txt'))
    wait_signs(buf, { [3] = '│ VimdiffxSignChange', [8] = '│ VimdiffxSignChange' })
  end)

  it('stages selected lines only', function()
    local t, buf = edit_file(ten)

    vim.api.nvim_buf_set_lines(buf, 1, 1, false, { 'a', 'b', 'c' })
    wait_signs(buf, { [2] = '│ VimdiffxSignAdd', [3] = '│ VimdiffxSignAdd', [4] = '│ VimdiffxSignAdd' })

    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.cmd('normal Vj\\hs')

    h.eq('l1\nb\nc\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n', t.git('show', ':a.txt'))
    wait_signs(buf, { [2] = '│ VimdiffxSignAdd' })
  end)

  it('resets a hunk to the index text as an undoable edit', function()
    local t, buf = edit_file(ten)

    sync_undo()
    vim.api.nvim_buf_set_lines(buf, 2, 3, false, { 'L3' })
    vim.api.nvim_buf_set_lines(buf, 7, 8, false, { 'L8' })
    wait_signs(buf, { [3] = '│ VimdiffxSignChange', [8] = '│ VimdiffxSignChange' })

    sync_undo()
    vim.api.nvim_win_set_cursor(0, { 8, 0 })
    vim.cmd('normal \\hr')

    h.eq('l8', vim.api.nvim_buf_get_lines(buf, 7, 8, false)[1])
    h.eq('L3', vim.api.nvim_buf_get_lines(buf, 2, 3, false)[1])
    h.eq(ten, t.read('a.txt'), 'the file on disk is untouched')
    wait_signs(buf, { [3] = '│ VimdiffxSignChange' })

    vim.cmd('undo')
    h.eq('L8', vim.api.nvim_buf_get_lines(buf, 7, 8, false)[1])
    wait_signs(buf, { [3] = '│ VimdiffxSignChange', [8] = '│ VimdiffxSignChange' })
  end)

  it('previews the hunk in a float', function()
    local _, buf = edit_file(ten)

    vim.api.nvim_buf_set_lines(buf, 2, 3, false, { 'L3' })
    h.wait(function() return #signs.hunks(buf) == 1 end)

    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.cmd('normal \\hp')

    local float

    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_config(win).relative ~= '' then
        float = win
      end
    end

    h.truthy(float, 'a float opened')
    h.eq({ '-l3', '+L3' }, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(float), 0, -1, false))
  end)

  it('selects the hunk with the ih text object', function()
    local _, buf = edit_file(ten)

    vim.api.nvim_buf_set_lines(buf, 4, 4, false, { 'a', 'b' })
    h.wait(function() return #signs.hunks(buf) == 1 end)

    vim.api.nvim_win_set_cursor(0, { 6, 0 })
    vim.cmd('normal dih')

    h.eq(vim.split(vim.trim(ten), '\n'), vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  end)
end)
