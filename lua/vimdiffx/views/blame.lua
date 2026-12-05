-- Blame: a side panel next to a file window (scroll- and cursor-bound to it), and a popup for one line.
local Panel = require('vimdiffx.ui.panel')
local buffers = require('vimdiffx.buffers')
local config = require('vimdiffx.config')
local hl = require('vimdiffx.hl')
local util = require('vimdiffx.util')

local M = {}

M.default_keymaps = {
  open = '<CR>',
  reblame = 'b',
  back = 'B',
  yank = 'y',
  history = 'l',
  close = 'q',
}

M.defaults = {
  author_width = 20, -- longest author name shown before truncation
  debounce = 500,    -- delay before re-blaming after an edit
}

local colors = 6

do
  local links = {}

  for i = 1, colors do
    links['VimdiffxBlame' .. i] = 'VimdiffxGraph' .. i
  end

  hl.define(links)
end

local popup_ns = vim.api.nvim_create_namespace('vimdiffx.blame.popup')

---@class vimdiffx.BlameCommit
---@field sha string
---@field author string
---@field time integer author time (unix)
---@field summary string
---@field filename string path in that commit
---@field previous string? commit the lines came from, nil for a root (boundary) commit
---@field prev_filename string? path in `previous`
---@field uncommitted boolean

--- Parse `git blame --porcelain`
---@param out string
---@return table<integer, vimdiffx.BlameCommit> by_line final line -> commit
function M.parse(out)
  local commits, by_line = {}, {}
  local cur

  for _, l in ipairs(vim.split(out, '\n', { plain = true })) do
    local sha, final = l:match('^(%x+) %d+ (%d+)')

    if l:sub(1, 1) == '\t' then
      -- line content
    elseif sha and #sha >= 40 then
      cur = commits[sha]

      if not cur then
        cur = { sha = sha, author = '', time = 0, summary = '', filename = '', uncommitted = sha:match('^0+$') ~= nil }
        commits[sha] = cur
      end

      by_line[tonumber(final)] = cur
    elseif cur then
      local key, value = l:match('^(%S+) ?(.*)$')

      if key == 'author' then
        cur.author = value
      elseif key == 'author-time' then
        cur.time = tonumber(value) or 0
      elseif key == 'summary' then
        cur.summary = value
      elseif key == 'filename' then
        cur.filename = value
      elseif key == 'previous' then
        cur.previous, cur.prev_filename = value:match('^(%x+) (.*)$')
      end
    end
  end

  return by_line
end

---@class vimdiffx.BlameSource
---@field repo vimdiffx.Repo
---@field path string repo-relative
---@field rev string? commit-ish; nil = the buffer's own text (work tree, index or a conflict stage)
---@field buf integer

--- What a window shows, as something blame can run on
---@param win integer
---@return vimdiffx.BlameSource?
local function source(win)
  local buf = vim.api.nvim_win_get_buf(win)
  local info = buffers.info(buf)

  if info then
    local repo = require('vimdiffx.repo').by_root(info.root)

    if not repo or info.rev == 'EMPTY' then
      return nil
    end

    return { repo = repo, path = info.path, rev = not info.rev:match('^:') and info.rev or nil, buf = buf }
  end

  local name = vim.api.nvim_buf_get_name(buf)

  if vim.bo[buf].buftype ~= '' or name == '' then
    return nil
  end

  local repo = require('vimdiffx.repo').find(vim.fn.fnamemodify(name, ':p'))
  local rel = repo and repo:rel(name)

  if not repo or not rel then
    return nil
  end

  return { repo = repo, path = rel, buf = buf }
end

--- Run git blame on a source (whole file, or one line); `cb(by_line)` gets nil on failure
---@param src vimdiffx.BlameSource
---@param lnum integer?
---@param cb fun(by_line: table<integer, vimdiffx.BlameCommit>?)
local function run(src, lnum, cb)
  local args = { 'blame', '--porcelain' }
  local opts = {}

  if lnum then
    vim.list_extend(args, { '-L', lnum .. ',' .. lnum })
  end

  if src.rev then
    table.insert(args, src.rev)
  elseif vim.bo[src.buf].modified or buffers.info(src.buf) then
    -- Text git does not have as a file: blame what is on screen
    vim.list_extend(args, { '--contents', '-' })
    opts.stdin = buffers.serialize({
      lines = vim.api.nvim_buf_get_lines(src.buf, 0, -1, false),
      dos = vim.bo[src.buf].fileformat == 'dos',
      eol = true,
      missing = false,
      binary = false,
    })
  end

  vim.list_extend(args, { '--', src.path })

  src.repo:git_async(args, opts, function(res)
    if res.ok then
      cb(M.parse(res.stdout))
      return
    end

    -- Not in HEAD yet (untracked, added, or no commit at all): every line is uncommitted
    if not src.rev and (res.stderr:match('no such path') or res.stderr:match('bad revision')) then
      local by_line, commit = {}, { sha = string.rep('0', 40), author = '', time = 0, summary = '', filename = src.path, uncommitted = true }

      for i = lnum or 1, lnum or vim.api.nvim_buf_line_count(src.buf) do
        by_line[i] = commit
      end

      cb(by_line)
      return
    end

    util.error('git blame failed:\n' .. vim.trim(res.stderr))
    cb(nil)
  end)
end

-- Panel ------------------------------------------------------------------------------------------------------------

---@class vimdiffx.BlamePanel: vimdiffx.BlameSource
---@field panel vimdiffx.Panel
---@field win integer the panel's window
---@field file_win integer
---@field stack {buf: integer, rev: string?, path: string, lnum: integer}[] reblame history (B goes back)
---@field gen integer
---@field group integer
---@field saved table<string, any> file window options to restore
---@field closed boolean?
---@field head string? HEAD commit the blame was last run against
---@field unsubscribe fun()

---@type table<integer, vimdiffx.BlamePanel> by file window
local panels = {}

---@param b vimdiffx.BlamePanel
local function close(b)
  if b.closed then
    return
  end

  b.closed = true
  panels[b.file_win] = nil
  pcall(vim.api.nvim_del_augroup_by_id, b.group)
  b.unsubscribe()

  if vim.api.nvim_win_is_valid(b.file_win) then
    -- Leave the file window showing the file it showed before reblaming
    if b.stack[1] and vim.api.nvim_buf_is_valid(b.stack[1].buf) then
      vim.api.nvim_win_set_buf(b.file_win, b.stack[1].buf)
      pcall(vim.api.nvim_win_set_cursor, b.file_win, { b.stack[1].lnum, 0 })
    end

    for opt, value in pairs(b.saved) do
      vim.wo[b.file_win][0][opt] = value
    end
  end

  if vim.api.nvim_win_is_valid(b.win) then
    if vim.api.nvim_get_current_win() == b.win and vim.api.nvim_win_is_valid(b.file_win) then
      vim.api.nvim_set_current_win(b.file_win)
    end

    -- The last window cannot close: it gets another buffer when the panel's is deleted
    vim.wo[b.win][0].winfixbuf = false
    vim.wo[b.win][0].scrollbind = false
    vim.wo[b.win][0].cursorbind = false
    pcall(vim.api.nvim_win_close, b.win, true)
  end

  b.panel:destroy()
end

---@param b vimdiffx.BlamePanel
---@param by_line table<integer, vimdiffx.BlameCommit>
local function render(b, by_line)
  local opts = config.get('blame', M.defaults)
  local count = vim.api.nvim_buf_line_count(b.buf)
  local author_w = 1

  for _, c in pairs(by_line) do
    if not c.uncommitted then
      author_w = math.max(author_w, util.width(c.author))
    end
  end

  author_w = math.min(author_w, opts.author_width)

  local uncommitted = 'Not committed yet'
  local width = math.max(8 + 1 + author_w + 1 + 10, util.width(uncommitted))
  local color, next_color = {}, 0
  local lines = {}
  local prev

  for i = 1, count do
    local c = by_line[i]

    if not c then
      lines[i] = { { '' } }
    elseif c == prev then
      lines[i] = { { '│', 'VimdiffxDim' }, item = c }
    elseif c.uncommitted then
      lines[i] = { { util.fit(uncommitted, width), 'VimdiffxDim' }, item = c }
    else
      if not color[c.sha] then
        color[c.sha] = 'VimdiffxBlame' .. (next_color % colors + 1)
        next_color = next_color + 1
      end

      lines[i] = {
        { c.sha:sub(1, 8), color[c.sha] },
        { ' ' },
        { util.fit(c.author, author_w), 'VimdiffxAuthor' },
        { ' ' },
        { os.date('%Y-%m-%d', c.time) --[[@as string]], 'VimdiffxDate' },
        item = c,
      }
    end

    prev = c
  end

  b.panel:render(lines)

  if vim.api.nvim_win_is_valid(b.win) then
    vim.api.nvim_win_set_width(b.win, width + 1)
  end

  -- Line up with the file window again
  if vim.api.nvim_win_is_valid(b.file_win) then
    local view = vim.api.nvim_win_call(b.file_win, vim.fn.winsaveview)

    vim.api.nvim_win_call(b.win, function()
      vim.fn.winrestview({ topline = view.topline, lnum = math.min(view.lnum, math.max(count, 1)), col = 0 })
    end)
  end
end

---@param b vimdiffx.BlamePanel
local function blame(b)
  b.gen = b.gen + 1
  local gen = b.gen

  run(b, nil, function(by_line)
    if by_line and not b.closed and b.gen == gen then
      render(b, by_line)
    end
  end)
end

---@param ctx vimdiffx.PanelCtx
---@return vimdiffx.BlameCommit?
local function committed(ctx)
  local c = ctx.item

  if not c then
    return nil
  end

  if c.uncommitted then
    util.warn('Not committed yet')
    return nil
  end

  return c
end

--- Show another revision of the file in the file window and blame it
---@param b vimdiffx.BlamePanel
---@param rev string?
---@param path string
---@param buf integer
---@param lnum integer
local function show(b, rev, path, buf, lnum)
  b.rev, b.path, b.buf = rev, path, buf

  vim.wo[b.file_win][0].winfixbuf = false
  vim.api.nvim_win_set_buf(b.file_win, buf)

  for opt, value in pairs({ scrollbind = true, cursorbind = true, wrap = false, foldenable = false }) do
    vim.wo[b.file_win][0][opt] = value
  end

  pcall(vim.api.nvim_win_set_cursor, b.file_win, { math.min(lnum, vim.api.nvim_buf_line_count(buf)), 0 })
  render(b, {})
  blame(b)
end

---@param b vimdiffx.BlamePanel
---@return table<string, vimdiffx.PanelAction>
local function actions(b)
  return {
    open = {
      function(ctx)
        local c = ctx.item

        if not c then
          return
        end

        if c.uncommitted then
          require('vimdiffx.views.status').open(b.repo, 'changes', { path = b.path })
        else
          require('vimdiffx.views.diff').open_commit(b.repo, c.sha, { path = c.filename })
        end
      end,
      desc = 'Open the commit',
    },
    reblame = {
      function(ctx)
        local c = committed(ctx)

        if not c then
          return
        end

        if not c.previous then
          util.warn('This is the first commit of the file')
          return
        end

        local path = c.prev_filename or c.filename
        local buf = buffers.get(b.repo, c.previous, path)
        table.insert(b.stack, { buf = b.buf, rev = b.rev, path = b.path, lnum = vim.api.nvim_win_get_cursor(b.file_win)[1] })
        show(b, c.previous, path, buf, ctx.lnum)
      end,
      desc = 'Blame the file before this commit',
    },
    back = {
      function()
        local top = table.remove(b.stack)

        if not top then
          util.notify('Already at the newest blame')
          return
        end

        if not vim.api.nvim_buf_is_valid(top.buf) then
          return
        end

        show(b, top.rev, top.path, top.buf, top.lnum)
      end,
      desc = 'Back to the newer blame',
    },
    yank = {
      function(ctx)
        local c = committed(ctx)

        if c then
          vim.fn.setreg('"', c.sha)
          pcall(vim.fn.setreg, '+', c.sha)
          util.notify('Copied ' .. c.sha)
        end
      end,
      desc = 'Copy the commit hash',
    },
    history = {
      function()
        require('vimdiffx.views.log').history(b.repo:abs(b.path), b.repo)
      end,
      desc = 'History of the file',
    },
    close = {
      function()
        close(b)
      end,
      desc = 'Close the blame panel',
    },
  }
end

---@param file_win integer
---@param src vimdiffx.BlameSource
local function open(file_win, src)
  ---@type vimdiffx.BlamePanel
  local b = {
    repo = src.repo,
    path = src.path,
    rev = src.rev,
    buf = src.buf,
    file_win = file_win,
    stack = {},
    gen = 0,
    saved = {},
  } --[[@as vimdiffx.BlamePanel]]

  local acts = actions(b)

  b.panel = Panel.new({
    name = 'vimdiffx://blame/' .. src.path,
    filetype = 'vimdiffx-blame',
    view = 'blame',
    keymaps = M.default_keymaps,
    actions = acts,
    on_double = acts.open[1],
    menu = function(ctx)
      local c = ctx.item

      if not c then
        return {}
      end

      local p = b.panel

      return {
        { label = 'Open commit', action = function() acts.open[1](ctx) end, key = p:key('open') },
        { label = 'Blame before this commit', action = function() acts.reblame[1](ctx) end, key = p:key('reblame'), disabled = c.uncommitted or not c.previous },
        { label = 'Back to newer blame', action = function() acts.back[1](ctx) end, key = p:key('back'), disabled = #b.stack == 0 },
        { label = 'Copy hash', action = function() acts.yank[1](ctx) end, key = p:key('yank'), disabled = c.uncommitted },
        { label = 'File history', action = function() acts.history[1](ctx) end, key = p:key('history') },
        '-',
        { label = 'Close', action = function() close(b) end, key = p:key('close') },
      }
    end,
  })

  for _, opt in ipairs({ 'scrollbind', 'cursorbind', 'wrap', 'foldenable' }) do
    b.saved[opt] = vim.wo[file_win][opt]
  end

  b.win = vim.api.nvim_open_win(b.panel.buf, false, { split = 'left', win = file_win, width = 30 })
  b.panel:show(b.win)
  vim.wo[b.win][0].scrollbind = true
  vim.wo[b.win][0].cursorbind = true

  for opt, value in pairs({ scrollbind = true, cursorbind = true, wrap = false, foldenable = false }) do
    vim.wo[file_win][0][opt] = value
  end

  -- Rows line up with the file while git runs
  render(b, {})
  panels[file_win] = b

  b.group = vim.api.nvim_create_augroup('vimdiffx.blame.' .. file_win, { clear = true })

  vim.api.nvim_create_autocmd('WinClosed', {
    group = b.group,
    pattern = { tostring(file_win), tostring(b.win) },
    callback = function()
      vim.schedule(function()
        close(b)
      end)
    end,
  })

  local reblame = util.debounce(config.get('blame', M.defaults).debounce, function()
    if not b.closed and not b.rev then
      blame(b)
    end
  end)

  vim.api.nvim_create_autocmd({ 'BufWritePost', 'TextChanged', 'InsertLeave' }, {
    group = b.group,
    callback = function(ev)
      if ev.buf == b.buf and not b.rev then
        if ev.event == 'BufWritePost' then
          blame(b)
        else
          reblame()
        end
      end
    end,
  })

  -- Another file in the file window: this blame no longer applies
  vim.api.nvim_create_autocmd('BufWinEnter', {
    group = b.group,
    callback = function(ev)
      if vim.api.nvim_get_current_win() == file_win and ev.buf ~= b.buf then
        close(b)
      end
    end,
  })

  -- A commit (or checkout, reset, ...) changes what the work tree's lines are blamed on
  b.head = b.repo.status and b.repo.status.branch.oid

  b.unsubscribe = b.repo:subscribe(function(repo)
    local head = repo.status and repo.status.branch.oid

    if head == b.head then
      return
    end

    b.head = head

    if not b.rev then
      blame(b)
    end
  end)

  blame(b)
end

--- Toggle the blame panel of the current file window (or close the current blame panel)
function M.toggle()
  local win = vim.api.nvim_get_current_win()

  for _, b in pairs(panels) do
    if b.win == win then
      close(b)
      return
    end
  end

  if panels[win] then
    close(panels[win])
    return
  end

  local src = source(win)

  if not src then
    util.warn('Blame needs a file of a git repository')
    return
  end

  open(win, src)
end

-- Line popup -------------------------------------------------------------------------------------------------------

---@param c vimdiffx.BlameCommit
---@return string[] lines, string[][] highlights per line {group}
local function popup_lines(c)
  if c.uncommitted then
    return { 'Not committed yet' }, { 'VimdiffxDim' }
  end

  return {
    c.sha:sub(1, 8) .. '  ' .. c.author,
    util.reltime(c.time) .. '  (' .. os.date('%Y-%m-%d %H:%M', c.time) .. ')',
    '',
    c.summary,
  }, { 'VimdiffxHash', 'VimdiffxDate', nil, 'VimdiffxSubject' }
end

--- Popup with the commit of the current line
function M.line()
  local win = vim.api.nvim_get_current_win()
  local lnum = vim.api.nvim_win_get_cursor(win)[1]

  -- From the blame panel: its file window's line
  for _, b in pairs(panels) do
    if b.win == win and vim.api.nvim_win_is_valid(b.file_win) then
      win = b.file_win
    end
  end

  local src = source(win)

  if not src then
    util.warn('Blame needs a file of a git repository')
    return
  end

  local cursor = vim.api.nvim_win_get_cursor(0)

  run(src, lnum, function(by_line)
    local c = by_line and by_line[lnum]

    -- The user moved on while git ran
    if not c or not vim.deep_equal(vim.api.nvim_win_get_cursor(0), cursor) then
      return
    end

    local lines, groups = popup_lines(c)
    local width = 1

    for i, l in ipairs(lines) do
      lines[i] = ' ' .. l .. ' '
      width = math.max(width, util.width(lines[i]))
    end

    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.bo[buf].bufhidden = 'wipe'

    for i = 1, #lines do
      if groups[i] then
        vim.api.nvim_buf_set_extmark(buf, popup_ns, i - 1, 0, { end_col = #lines[i], hl_group = groups[i] })
      end
    end

    local float = vim.api.nvim_open_win(buf, false, {
      relative = 'cursor',
      row = 1,
      col = 0,
      width = math.min(width, math.max(vim.o.columns - 4, 1)),
      height = #lines,
      style = 'minimal',
      border = 'rounded',
      focusable = false,
    })

    local group = vim.api.nvim_create_augroup('vimdiffx.blame.popup', { clear = true })
    local cur_buf = vim.api.nvim_get_current_buf()

    local function dismiss()
      pcall(vim.api.nvim_win_close, float, true)
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end

    vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI' }, {
      group = group,
      buffer = cur_buf,
      callback = function()
        if not vim.deep_equal(vim.api.nvim_win_get_cursor(0), cursor) then
          dismiss()
        end
      end,
    })

    vim.api.nvim_create_autocmd({ 'InsertEnter', 'BufLeave', 'WinLeave' }, {
      group = group,
      buffer = cur_buf,
      callback = dismiss,
    })
  end)
end

return M
