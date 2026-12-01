local h = require('helpers')

---@return TestRepo, string sha1 (Alice), string sha2 (Bob)
local function two_authors()
  local t = h.repo()

  t.write('a.txt', 'one\ntwo\nthree\n')
  t.git('add', '.')
  t.git('-c', 'user.name=Alice', '-c', 'user.email=alice@example.com', 'commit', '-q', '-m', 'first lines')
  local sha1 = vim.trim(t.git('rev-parse', 'HEAD'))

  t.write('a.txt', 'one\nTWO\nthree\nfour\nfive\n')
  t.git('-c', 'user.name=Bob', '-c', 'user.email=bob@example.com', 'commit', '-q', '-am', 'second lines')
  local sha2 = vim.trim(t.git('rev-parse', 'HEAD'))

  return t, sha1, sha2
end

--- Window and lines of the blame panel of the current tabpage
local function panel()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)

    if vim.bo[buf].filetype == 'vimdiffx-blame' then
      return win, vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    end
  end
end

local function wait_rows(pred)
  h.wait(function()
    local _, rows = panel()
    return rows and rows[1] ~= '' and pred(rows)
  end, 5000, 'blame rows')

  local _, rows = panel()
  return rows
end

local today = os.date('%Y-%m-%d')

describe('blame', function()
  it('shows the commit of every line, text only on the first line of a run', function()
    local t, sha1, sha2 = two_authors()

    vim.cmd('edit ' .. vim.fn.fnameescape(t.dir .. '/a.txt'))
    local file_win = vim.api.nvim_get_current_win()
    require('vimdiffx.views.blame').toggle()

    local rows = wait_rows(function(r) return #r == 5 end)

    h.eq(sha1:sub(1, 8) .. ' Alice ' .. today, rows[1])
    h.eq(sha2:sub(1, 8) .. ' Bob   ' .. today, rows[2])
    h.eq(sha1:sub(1, 8) .. ' Alice ' .. today, rows[3])
    h.eq(sha2:sub(1, 8) .. ' Bob   ' .. today, rows[4])
    h.eq('│', rows[5])

    local win = panel()
    h.eq(file_win, vim.api.nvim_get_current_win(), 'the file window keeps the focus')
    h.eq(vim.fn.win_screenpos(file_win)[2] > vim.fn.win_screenpos(win)[2], true, 'the panel is left of the file')
    h.eq(true, vim.wo[win].scrollbind and vim.wo[win].cursorbind)

    require('vimdiffx.views.blame').toggle()
    h.eq(nil, panel(), 'toggling again closes it')
    h.eq(false, vim.wo[file_win].scrollbind)
  end)

  it('blames unsaved edits as not committed yet', function()
    local t, sha1 = two_authors()

    vim.cmd('edit ' .. vim.fn.fnameescape(t.dir .. '/a.txt'))
    vim.api.nvim_buf_set_lines(0, 1, 1, false, { 'inserted' })
    require('vimdiffx.views.blame').toggle()

    local rows = wait_rows(function(r) return #r == 6 end)

    h.eq(sha1:sub(1, 8) .. ' Alice ' .. today, rows[1])
    h.eq('Not committed yet', vim.trim(rows[2]))
    h.eq(true, vim.startswith(rows[3], vim.trim(t.git('rev-parse', '--short=8', 'HEAD'))))
  end)

  it('blames again after a commit made through the repo', function()
    local t = two_authors()

    vim.cmd('edit ' .. vim.fn.fnameescape(t.dir .. '/a.txt'))
    vim.api.nvim_buf_set_lines(0, 0, 1, false, { 'ONE' })
    vim.cmd('silent write')
    require('vimdiffx.views.blame').toggle()
    wait_rows(function(r) return vim.startswith(r[1], 'Not committed yet') end)

    t.repo():exec({ 'commit', '-q', '-am', 'third' }, { notify = false })
    h.wait(function() return #t.git('status', '--porcelain') == 0 end, 5000, 'committed')

    local sha = vim.trim(t.git('rev-parse', '--short=8', 'HEAD'))
    local rows = wait_rows(function(r) return vim.startswith(r[1], sha) end)
    h.truthy(vim.startswith(rows[1], sha), rows[1])
  end)

  it('reblames the file before a commit, and back', function()
    local t, sha1 = two_authors()

    vim.cmd('edit ' .. vim.fn.fnameescape(t.dir .. '/a.txt'))
    local file_win = vim.api.nvim_get_current_win()
    require('vimdiffx.views.blame').toggle()
    wait_rows(function(r) return #r == 5 end)

    local win = panel()
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(win, { 2, 0 })
    vim.cmd('normal b')

    local rows = wait_rows(function(r) return #r == 3 end)
    h.eq({ 'one', 'two', 'three' }, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(file_win), 0, -1, false))
    h.eq(sha1:sub(1, 8) .. ' Alice ' .. today, rows[1])
    h.eq('│', rows[2])

    vim.cmd('normal B')
    wait_rows(function(r) return #r == 5 end)
    h.eq(t.dir .. '/a.txt', require('vimdiffx.util').normalize(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(file_win))))

    vim.cmd('normal q')
    h.eq(nil, panel(), 'q closes the panel')
    h.eq(file_win, vim.api.nvim_get_current_win())
  end)

  it('scrolls with the file', function()
    local t = h.repo()
    local lines = {}

    for i = 1, 200 do
      lines[i] = 'line ' .. i
    end

    t.write('long.txt', table.concat(lines, '\n') .. '\n')
    t.git('add', '.')
    t.git('commit', '-q', '-m', 'long')

    local c = h.child({ height = 30 })
    c.lua('vim.cmd.edit(...)', t.dir .. '/long.txt')
    c.lua([[
      _G.file_win = vim.api.nvim_get_current_win()
      require('vimdiffx.views.blame').toggle()
    ]])
    c.wait([[(function()
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local b = vim.api.nvim_win_get_buf(w)
        if vim.bo[b].filetype == 'vimdiffx-blame' and vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] ~= '' then
          _G.blame_win = w
          return true
        end
      end

      return false
    end)()]])

    c.input('150Gzt')
    c.wait('vim.fn.line("w0", _G.file_win) == 150')
    c.wait('vim.fn.line("w0", _G.blame_win) == 150', 2000, 'the panel follows the file')

    c.input('<C-u>')
    c.wait('vim.fn.line("w0", _G.file_win) < 150')
    c.wait('vim.fn.line("w0", _G.blame_win) == vim.fn.line("w0", _G.file_win)')
    c.wait('vim.fn.line(".", _G.blame_win) == vim.fn.line(".", _G.file_win)')
    c.stop()
  end)

  it('shows the commit of the current line in a popup', function()
    local t = two_authors()

    vim.cmd('edit ' .. vim.fn.fnameescape(t.dir .. '/a.txt'))
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    require('vimdiffx.views.blame').line()

    local text

    h.wait(function()
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(win).relative ~= '' then
          text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), '\n')
          return true
        end
      end
    end)

    h.truthy(text:find('second lines', 1, true), text)
    h.truthy(text:find('Bob', 1, true), text)
    h.truthy(text:find(today, 1, true), text)
  end)
end)
