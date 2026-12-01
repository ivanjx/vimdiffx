-- Branches sidebar view of the Git tab: local branches, remote branches per remote, tags
local Panel = require('vimdiffx.ui.panel')
local config = require('vimdiffx.config')
local util = require('vimdiffx.util')

local M = {}

M.default_keymaps = {
  checkout = '<CR>',
  toggle = { '<Tab>', 'za' },
  create = 'n',
  delete = 'D',
  rename = 'r',
  merge = 'm',
  rebase = 'e',
  upstream = 'U',
  push = 'P',
  pull = 'p',
  fetch = 'f',
  branch_log = 'l',
  compare = 'd',
  copy = 'y',
  tag = 't',
  add_remote = 'A',
}

---@class vimdiffx.BranchesItem
---@field kind 'section'|'remote_group'|'local'|'remote'|'tag'
---@field fold string key of the fold the row is (headers) or belongs to
---@field name string?
---@field ref vimdiffx.Ref?

---@class vimdiffx.BranchesView
---@field ctx table
---@field repo vimdiffx.Repo
---@field panel vimdiffx.Panel
---@field refs vimdiffx.Ref[]? nil until loaded
---@field remotes string[]
---@field folds table<string, boolean> fold key -> closed, overriding the defaults
local View = {}
View.__index = View

local sections = {
  { id = 'local', title = 'Local' },
  { id = 'remotes', title = 'Remotes' },
  { id = 'tags', title = 'Tags' },
}

---@param key string
---@return boolean
function View:closed(key)
  local v = self.folds[key]

  if v ~= nil then
    return v
  end

  -- Tags and each remote start folded
  return key == 'section:tags' or vim.startswith(key, 'remote:')
end

---@param key string
function View:toggle(key)
  self.folds[key] = not self:closed(key)
  self:draw()
  self.panel:select(key)
end

---@param key string
---@param title string
---@param count integer
---@param hl string
---@param indent string
---@param item vimdiffx.BranchesItem
---@return vimdiffx.PanelLine
function View:header(key, title, count, hl, indent, item)
  local glyphs = config.options.glyphs

  return {
    { indent },
    {
      (self:closed(key) and glyphs.fold_closed or glyphs.fold_open) .. ' ',
      'VimdiffxFold',
      click = function()
        self:toggle(key)
      end,
    },
    { title, hl },
    { (' (%d)'):format(count), 'VimdiffxCount' },
    item = item,
    key = key,
  }
end

---@param line vimdiffx.PanelLine
---@param ref vimdiffx.Ref
local function add_date(line, ref)
  if ref.date then
    table.insert(line, { '  ' .. util.reltime(ref.date), 'VimdiffxDate' })
  end
end

---@param ref vimdiffx.Ref
---@return vimdiffx.PanelLine
local function local_line(ref)
  local glyphs = config.options.glyphs
  local line = {
    { '  ' },
    { ref.current and (glyphs.current .. ' ') or '  ', 'VimdiffxBranchCurrent' },
    { ref.name, ref.current and 'VimdiffxBranchCurrent' or 'VimdiffxBranch' },
  }

  if ref.upstream then
    table.insert(line, { ' → ' .. ref.upstream, 'VimdiffxRemote' })

    if ref.gone then
      table.insert(line, { ' gone', 'VimdiffxWarning' })
    end

    if ref.ahead > 0 then
      table.insert(line, { ' ↑' .. ref.ahead, 'VimdiffxAdded' })
    end

    if ref.behind > 0 then
      table.insert(line, { ' ↓' .. ref.behind, 'VimdiffxDeleted' })
    end
  end

  add_date(line, ref)

  return line
end

--- Render from the loaded refs (no git call)
function View:draw()
  if not self.panel:valid() then
    return
  end

  if not self.refs then
    self.panel:render({ { { 'Loading…', 'VimdiffxDim' } } })
    return
  end

  local by_kind = { ['local'] = {}, remote = {}, tag = {} }
  local by_remote = {}

  for _, ref in ipairs(self.refs) do
    table.insert(by_kind[ref.kind], ref)

    if ref.kind == 'remote' then
      local remote = ref.remote or ''
      by_remote[remote] = by_remote[remote] or {}
      table.insert(by_remote[remote], ref)
    end
  end

  local remotes = vim.deepcopy(self.remotes)

  -- Remote branches of a remote that is gone from the config still deserve a group
  for remote in pairs(by_remote) do
    if not vim.tbl_contains(remotes, remote) then
      remotes[#remotes + 1] = remote
    end
  end

  table.sort(remotes)

  local counts = { ['local'] = #by_kind['local'], remotes = #remotes, tags = #by_kind.tag }
  local lines = {}

  for _, s in ipairs(sections) do
    local key = 'section:' .. s.id

    if #lines > 0 then
      lines[#lines + 1] = {}
    end

    lines[#lines + 1] = self:header(key, s.title, counts[s.id], 'VimdiffxSection', '', { kind = 'section', fold = key, name = s.id })

    if not self:closed(key) then
      if s.id == 'local' then
        for _, ref in ipairs(by_kind['local']) do
          local line = local_line(ref)
          line.item = { kind = 'local', fold = key, name = ref.name, ref = ref }
          line.key = ref.ref
          lines[#lines + 1] = line
        end
      elseif s.id == 'remotes' then
        for _, remote in ipairs(remotes) do
          local rkey = 'remote:' .. remote
          local refs = by_remote[remote] or {}

          lines[#lines + 1] = self:header(rkey, remote, #refs, 'VimdiffxRemote', '  ', { kind = 'remote_group', fold = rkey, name = remote })

          if not self:closed(rkey) then
            for _, ref in ipairs(refs) do
              local line = { { '      ' }, { ref.branch or ref.name, 'VimdiffxRemote' } }
              add_date(line, ref)
              line.item = { kind = 'remote', fold = rkey, name = ref.name, ref = ref }
              line.key = ref.ref
              lines[#lines + 1] = line
            end
          end
        end
      else
        for _, ref in ipairs(by_kind.tag) do
          local line = { { '    ' }, { ref.name, 'VimdiffxTag' } }
          add_date(line, ref)
          line.item = { kind = 'tag', fold = key, name = ref.name, ref = ref }
          line.key = ref.ref
          lines[#lines + 1] = line
        end
      end
    end
  end

  self.panel:render(lines)
end

--- Reload refs in the background, then draw
function View:render()
  self.generation = self.generation + 1
  local generation = self.generation

  if not self.refs then
    self:draw()
  end

  require('vimdiffx.actions.branch').refs(self.repo, function(refs, remotes)
    if generation ~= self.generation then
      return
    end

    self.refs, self.remotes = refs, remotes
    self:draw()
  end)
end

function View:destroy()
  self.generation = self.generation + 1
  self.panel:destroy()
end

---@param item vimdiffx.BranchesItem?
---@param kinds string[]
---@param what string
---@return vimdiffx.BranchesItem?
local function need(item, kinds, what)
  if item and vim.tbl_contains(kinds, item.kind) then
    return item
  end

  util.warn('Select ' .. what)
  return nil
end

local refs_kinds = { 'local', 'remote', 'tag' }

--- Create the view
---@param ctx {repo: vimdiffx.Repo, tab: vimdiffx.Tab?, actions: table?, keymaps: table?, close: fun()?, switch: fun(view: string)?}
---@return vimdiffx.BranchesView
function M.new(ctx)
  local self = setmetatable({
    ctx = ctx,
    repo = ctx.repo,
    remotes = {},
    folds = {},
    generation = 0,
  }, View)

  local repo = self.repo

  local function branch()
    return require('vimdiffx.actions.branch')
  end

  local function remote()
    return require('vimdiffx.actions.remote')
  end

  local actions = {
    checkout = {
      function(c)
        local item = c.item

        if item and item.ref then
          if not item.ref.current then
            branch().checkout(repo, item.ref.ref)
          end
        elseif item then
          self:toggle(item.fold)
        end
      end,
      desc = 'Checkout (remote branch: local tracking branch; tag: detached)',
    },
    toggle = {
      function(c)
        if c.item then
          self:toggle(c.item.fold)
        end
      end,
      desc = 'Fold / unfold',
    },
    create = {
      function(c)
        local item = c.item
        branch().create(repo, nil, item and item.ref and item.name or nil)
      end,
      desc = 'New branch from the selected one',
    },
    delete = {
      function(c)
        for _, item in ipairs(c.items) do
          if item.kind == 'local' then
            branch().delete(repo, item.name)
          elseif item.kind == 'remote' then
            branch().delete(repo, item.name, { remote = true })
          elseif item.kind == 'tag' then
            branch().delete_tag(repo, item.name)
          elseif item.kind == 'remote_group' then
            remote().remove(repo, item.name)
          end
        end
      end,
      desc = 'Delete branch / remote branch / tag / remote',
    },
    rename = {
      function(c)
        local item = need(c.item, { 'local' }, 'a local branch')

        if item then
          branch().rename(repo, item.name)
        end
      end,
      desc = 'Rename branch',
    },
    merge = {
      function(c)
        local item = need(c.item, refs_kinds, 'a branch or tag')

        if item then
          require('vimdiffx.actions.sequencer').merge(repo, item.name)
        end
      end,
      desc = 'Merge into the current branch',
    },
    rebase = {
      function(c)
        local item = need(c.item, refs_kinds, 'a branch or tag')

        if item then
          require('vimdiffx.actions.sequencer').rebase(repo, item.name)
        end
      end,
      desc = 'Rebase the current branch onto it',
    },
    upstream = {
      function(c)
        local item = need(c.item, { 'local' }, 'a local branch')

        if item then
          branch().set_upstream(repo, item.name)
        end
      end,
      desc = 'Set upstream',
    },
    push = {
      function(c)
        local item = c.item

        if item and item.kind == 'tag' then
          remote().push_tag(repo, item.name)
        elseif item and item.kind == 'local' then
          remote().push(repo, { branch = item.name })
        else
          remote().push(repo)
        end
      end,
      desc = 'Push branch (sets the upstream on first push) / push tag',
    },
    pull = {
      function()
        remote().pull(repo)
      end,
      desc = 'Pull the current branch',
    },
    fetch = {
      function(c)
        local item = c.item

        if item and item.kind == 'remote_group' then
          remote().fetch(repo, { args = { '--prune', item.name } })
        else
          remote().fetch(repo)
        end
      end,
      desc = 'Fetch (remote row: that remote; else all)',
    },
    branch_log = {
      function(c)
        local item = need(c.item, refs_kinds, 'a branch or tag')

        if item then
          require('vimdiffx.views.log').open({ repo = repo, args = { item.name } })
        end
      end,
      desc = 'Log of the branch',
    },
    compare = {
      function(c)
        local item = need(c.item, refs_kinds, 'a branch or tag')

        if item then
          require('vimdiffx.views.diff').open({ 'HEAD...' .. item.name }, repo)
        end
      end,
      desc = 'Compare with the current branch (changes since they diverged)',
    },
    copy = {
      function(c)
        local item = c.item

        if item and item.name then
          vim.fn.setreg('"', item.name)
          pcall(vim.fn.setreg, '+', item.name)
          util.notify('Copied ' .. item.name)
        end
      end,
      desc = 'Copy name',
    },
    tag = {
      function(c)
        local item = c.item
        branch().create_tag(repo, nil, item and item.ref and item.name or nil)
      end,
      desc = 'New tag on the selected branch',
    },
    add_remote = {
      function()
        remote().add(repo)
      end,
      desc = 'Add remote',
    },
  }

  ---@param c vimdiffx.PanelCtx
  ---@return vimdiffx.MenuEntry[]
  local function menu(c)
    local item = c.item

    local function entry(label, action)
      return {
        label = label,
        key = self.panel:key(action),
        action = function()
          self.panel.actions[action][1](c)
        end,
      }
    end

    local entries = {}

    local function add(...)
      for _, e in ipairs({ ... }) do
        entries[#entries + 1] = e
      end
    end

    local kind = item and item.kind

    if kind == 'local' or kind == 'remote' or kind == 'tag' then
      local name = item.name

      if kind == 'local' then
        add(entry(item.ref.current and 'Checkout (current)' or 'Checkout', 'checkout'))
        entries[1].disabled = item.ref.current
      elseif kind == 'remote' then
        add(entry('Checkout as local tracking branch', 'checkout'))
      else
        add(entry('Checkout (detached)', 'checkout'))
      end

      add(entry('New branch from ' .. name, 'create'), entry('New tag on ' .. name, 'tag'))

      if kind == 'local' then
        add(entry('Rename', 'rename'), entry('Delete', 'delete'))
      elseif kind == 'remote' then
        add(entry('Delete on remote', 'delete'))
      else
        add(entry('Delete tag', 'delete'))
      end

      add('-', entry('Merge into current branch', 'merge'), entry('Rebase current branch onto ' .. name, 'rebase'), '-')

      if kind == 'local' then
        add(entry('Push', 'push'), {
          label = 'Force push (with lease)',
          action = function()
            remote().push(repo, { branch = name, force = true })
          end,
        })

        if item.ref.current then
          add(entry('Pull', 'pull'))
        end

        add(entry('Set upstream', 'upstream'))
      elseif kind == 'tag' then
        add(entry('Push tag', 'push'))
      end

      add(entry('Fetch all', 'fetch'), '-', entry('Log', 'branch_log'), entry('Compare with current branch', 'compare'), entry('Copy name', 'copy'))
    elseif kind == 'remote_group' then
      add(entry('Fetch ' .. item.name, 'fetch'), entry('Remove remote ' .. item.name, 'delete'), '-', entry('Add remote', 'add_remote'))
    else
      if kind == 'section' then
        add(entry(self:closed(item.fold) and 'Unfold' or 'Fold', 'toggle'), '-')
      end

      add(entry('New branch', 'create'), entry('New tag', 'tag'), entry('Push current branch', 'push'), entry('Pull', 'pull'),
        entry('Fetch all', 'fetch'), entry('Add remote', 'add_remote'))
    end

    return entries
  end

  self.panel = Panel.new({
    name = 'vimdiffx://branches',
    filetype = 'vimdiffx-branches',
    view = 'branches',
    keymaps = vim.tbl_extend('force', ctx.keymaps or {}, M.default_keymaps),
    actions = vim.tbl_extend('force', ctx.actions or {}, actions),
    on_click = function(c)
      if c.item and (c.item.kind == 'section' or c.item.kind == 'remote_group') then
        self:toggle(c.item.fold)
      end
    end,
    on_double = function(c)
      if c.item and c.item.ref then
        actions.checkout[1](c)
      end
    end,
    menu = menu,
  })

  return self
end

return M
