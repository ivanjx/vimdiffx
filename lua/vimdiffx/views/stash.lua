-- Stashes sidebar view of the Git tab: stash list, files of each stash, diffs in the tab's panes
local Panel = require('vimdiffx.ui.panel')
local config = require('vimdiffx.config')
local filelist = require('vimdiffx.ui.filelist')
local util = require('vimdiffx.util')

local M = {}

M.default_keymaps = {
  open = '<CR>',
  toggle = { '<Tab>', 'za' },
  apply = 'a',
  pop = 'p',
  drop = 'D',
  branch = 'b',
  new = 'n',
  copy = 'y',
}

---@class vimdiffx.Stash
---@field kind 'stash'
---@field ref string stash@{n}
---@field sha string
---@field parents string[] 1: base commit, 2: index, 3: untracked files (when stashed with them)
---@field date integer?
---@field subject string

---@class vimdiffx.StashFile
---@field kind 'file'
---@field stash vimdiffx.Stash
---@field path string
---@field orig string?
---@field status string
---@field untracked boolean

---@class vimdiffx.StashView
---@field ctx table
---@field repo vimdiffx.Repo
---@field panel vimdiffx.Panel
---@field stashes vimdiffx.Stash[]? nil until loaded
---@field expanded table<string, boolean> by stash sha
---@field files table<string, vimdiffx.StashFile[]|false> by stash sha; false while loading
local View = {}
View.__index = View

---@param out string `git stash list` with the format below
---@return vimdiffx.Stash[]
local function parse_list(out)
  local stashes = {}

  for _, line in ipairs(util.lines(out)) do
    local f = vim.split(line, '\0', { plain = true })

    if f[1] and f[1] ~= '' then
      stashes[#stashes + 1] = {
        kind = 'stash',
        ref = f[1],
        sha = f[2],
        parents = vim.split(f[3] or '', ' ', { trimempty = true }),
        date = tonumber(f[4]),
        subject = f[5] or '',
      }
    end
  end

  return stashes
end

--- Parse `diff --name-status -z`
---@param out string
---@param stash vimdiffx.Stash
---@return vimdiffx.StashFile[]
local function parse_name_status(out, stash)
  local files = {}
  local f = vim.split(out, '\0', { plain = true })
  local i = 1

  while i <= #f do
    local status = f[i]

    if status == '' then
      break
    end

    local letter = status:sub(1, 1)

    if letter == 'R' or letter == 'C' then
      files[#files + 1] = { kind = 'file', stash = stash, status = letter, orig = f[i + 1], path = f[i + 2], untracked = false }
      i = i + 3
    else
      files[#files + 1] = { kind = 'file', stash = stash, status = letter, path = f[i + 1], untracked = false }
      i = i + 2
    end
  end

  return files
end

--- Load the files of a stash in the background
---@param stash vimdiffx.Stash
function View:load_files(stash)
  local sha = stash.sha

  if self.files[sha] ~= nil then
    return
  end

  self.files[sha] = false

  local tracked
  local untracked = stash.parents[3] == nil and {} or nil

  local function done()
    if not tracked or not untracked then
      return
    end

    local files = vim.list_extend(tracked, untracked)

    table.sort(files, function(a, b)
      return a.path < b.path
    end)

    self.files[sha] = files
    self:draw()
  end

  self.repo:git_async({ 'diff', '--name-status', '-z', stash.parents[1], sha }, nil, function(res)
    tracked = res.ok and parse_name_status(res.stdout, stash) or {}
    done()
  end)

  if not untracked then
    self.repo:git_async({ 'ls-tree', '-r', '-z', '--name-only', stash.parents[3] }, nil, function(res)
      untracked = {}

      for _, path in ipairs(vim.split(res.ok and res.stdout or '', '\0', { trimempty = true })) do
        untracked[#untracked + 1] = { kind = 'file', stash = stash, status = '?', path = path, untracked = true }
      end

      done()
    end)
  end
end

---@param stash vimdiffx.Stash
function View:toggle(stash)
  self.expanded[stash.sha] = not self.expanded[stash.sha]

  if self.expanded[stash.sha] then
    self:load_files(stash)
  end

  self:draw()
  self.panel:select(stash.sha)
end

--- Render from the loaded list (no git call besides missing file lists)
function View:draw()
  if not self.panel:valid() then
    return
  end

  if not self.stashes then
    self.panel:render({ { { 'Loading…', 'VimdiffxDim' } } })
    return
  end

  local glyphs = config.options.glyphs
  local lines = {
    {
      { 'Stashes', 'VimdiffxSection' },
      { (' (%d)'):format(#self.stashes), 'VimdiffxCount' },
      { '  ' },
      {
        '[+ new]',
        'VimdiffxButton',
        click = function(c)
          self.new_stash(c)
        end,
      },
    },
  }

  if #self.stashes == 0 then
    lines[#lines + 1] = { { '  No stashes', 'VimdiffxDim' } }
  end

  for _, stash in ipairs(self.stashes) do
    local open = self.expanded[stash.sha]

    local line = {
      {
        (open and glyphs.fold_open or glyphs.fold_closed) .. ' ',
        'VimdiffxFold',
        click = function()
          self:toggle(stash)
        end,
      },
      { stash.ref, 'VimdiffxHash' },
      { ' ' .. stash.subject, 'VimdiffxSubject' },
      item = stash,
      key = stash.sha,
    }

    if stash.date then
      table.insert(line, { '  ' .. util.reltime(stash.date), 'VimdiffxDate' })
    end

    lines[#lines + 1] = line

    if open then
      local files = self.files[stash.sha]

      if not files then
        lines[#lines + 1] = { { '    Loading…', 'VimdiffxDim' } }
      elseif #files == 0 then
        lines[#lines + 1] = { { '    No changes', 'VimdiffxDim' } }
      else
        local entries = {}

        for i, file in ipairs(files) do
          entries[i] = { path = file.path, orig = file.orig, status = file.status, item = file }
        end

        vim.list_extend(lines, filelist.render(entries, { tree = false, indent = 4, key = stash.sha .. ':' }))
      end
    end
  end

  self.panel:render(lines)
end

--- Reload the stash list in the background, then draw
function View:render()
  self.generation = self.generation + 1
  local generation = self.generation

  if not self.stashes then
    self:draw()
  end

  self.repo:git_async({ 'stash', 'list', '--format=%gd%x00%H%x00%P%x00%ct%x00%gs' }, nil, function(res)
    if generation ~= self.generation then
      return
    end

    self.stashes = parse_list(res.ok and res.stdout or '')
    self:draw()
  end)
end

--- Show a stash file in the tab's diff panes: base vs stash, or nothing vs the untracked file
---@param file vimdiffx.StashFile
---@param enter boolean?
function View:show_file(file, enter)
  local tab = self.ctx.tab

  if not tab then
    return
  end

  local stash = file.stash
  local key = stash.sha .. ':' .. file.path
  local spec = tab.panes.spec

  if spec and spec.data and spec.data.stash_file == key and not enter then
    return
  end

  local sides

  if file.untracked then
    sides = {
      { rev = 'EMPTY', label = '(none)' },
      { rev = stash.parents[3], label = stash.ref .. ' untracked' },
    }
  else
    sides = {
      { rev = stash.parents[1], path = file.orig, label = stash.ref .. ' base' },
      { rev = stash.sha, label = stash.ref },
    }
  end

  tab.panes:show({ repo = self.repo, path = file.path, sides = sides, enter = enter, data = { stash_file = key } })
end

function View:destroy()
  self.generation = self.generation + 1
  self.panel:destroy()
end

---@param item vimdiffx.Stash|vimdiffx.StashFile|nil
---@return vimdiffx.Stash?
local function stash_of(item)
  if not item then
    util.warn('Select a stash')
    return nil
  end

  return item.kind == 'file' and item.stash or item
end

--- Create the view
---@param ctx {repo: vimdiffx.Repo, tab: vimdiffx.Tab?, actions: table?, keymaps: table?, close: fun()?, switch: fun(view: string)?}
---@return vimdiffx.StashView
function M.new(ctx)
  local self = setmetatable({
    ctx = ctx,
    repo = ctx.repo,
    expanded = {},
    files = {},
    generation = 0,
  }, View)

  local repo = self.repo

  local function stash()
    return require('vimdiffx.actions.stash')
  end

  ---@param c vimdiffx.PanelCtx
  function self.new_stash(c)
    local function push(opts)
      vim.ui.input({ prompt = 'Stash message (optional): ' }, function(message)
        if message ~= nil then
          opts.message = message
          stash().push(repo, opts)
        end
      end)
    end

    require('vimdiffx.ui.menu').open({
      { label = 'All changes', action = function() push({}) end },
      { label = 'Including untracked files', action = function() push({ include_untracked = true }) end },
      { label = 'Staged changes only', action = function() push({ staged = true }) end },
      { label = 'All changes, keep the staged ones in place', action = function() push({ keep_index = true }) end },
    }, { title = 'New stash', at = c and c.pos and 'mouse' or 'cursor' })
  end

  local actions = {
    open = {
      function(c)
        local item = c.item

        if item and item.kind == 'file' then
          self:show_file(item, true)
        elseif item then
          require('vimdiffx.views.diff').open_commit(repo, item.ref)
        end
      end,
      desc = 'Open the stash as a commit / file: focus its diff',
    },
    toggle = {
      function(c)
        local s = c.item and stash_of(c.item)

        if s then
          self:toggle(s)
        end
      end,
      desc = 'Show / hide the files',
    },
    apply = {
      function(c)
        local s = stash_of(c.item)

        if s then
          stash().apply(repo, s.ref)
        end
      end,
      desc = 'Apply (keep the stash)',
    },
    pop = {
      function(c)
        local s = stash_of(c.item)

        if s then
          stash().pop(repo, s.ref)
        end
      end,
      desc = 'Pop (apply and drop)',
    },
    drop = {
      function(c)
        local s = stash_of(c.item)

        if s then
          stash().drop(repo, s.ref)
        end
      end,
      desc = 'Drop',
    },
    branch = {
      function(c)
        local s = stash_of(c.item)

        if s then
          stash().branch(repo, s.ref)
        end
      end,
      desc = 'New branch from the stash (applies and drops it)',
    },
    new = {
      function(c)
        self.new_stash(c)
      end,
      desc = 'New stash',
    },
    copy = {
      function(c)
        local item = c.item

        if item then
          local text = item.kind == 'file' and item.path or item.ref
          vim.fn.setreg('"', text)
          pcall(vim.fn.setreg, '+', text)
          util.notify('Copied ' .. text)
        end
      end,
      desc = 'Copy stash ref / file path',
    },
  }

  ---@param c vimdiffx.PanelCtx
  ---@return vimdiffx.MenuEntry[]
  local function menu(c)
    local function entry(label, action)
      return {
        label = label,
        key = self.panel:key(action),
        action = function()
          self.panel.actions[action][1](c)
        end,
      }
    end

    local item = c.item

    if not item then
      return { entry('New stash', 'new') }
    end

    local entries = {}

    if item.kind == 'file' then
      vim.list_extend(entries, { entry('Show diff', 'open'), entry('Copy path', 'copy'), '-' })
    else
      vim.list_extend(entries, {
        entry('Open as commit', 'open'),
        entry(self.expanded[item.sha] and 'Hide files' or 'Show files', 'toggle'),
        entry('Copy ' .. item.ref, 'copy'),
        '-',
      })
    end

    vim.list_extend(entries, {
      entry('Apply', 'apply'),
      entry('Pop', 'pop'),
      entry('Branch from stash', 'branch'),
      entry('Drop', 'drop'),
      '-',
      entry('New stash', 'new'),
    })

    return entries
  end

  local function preview(c)
    if c.item and c.item.kind == 'file' then
      self:show_file(c.item)
    end
  end

  self.panel = Panel.new({
    name = 'vimdiffx://stashes',
    filetype = 'vimdiffx-stash',
    view = 'stash',
    keymaps = vim.tbl_extend('force', ctx.keymaps or {}, M.default_keymaps),
    actions = vim.tbl_extend('force', ctx.actions or {}, actions),
    on_click = preview,
    on_cursor = preview,
    on_double = function(c)
      if c.item then
        actions.open[1](c)
      end
    end,
    menu = menu,
  })

  return self
end

return M
