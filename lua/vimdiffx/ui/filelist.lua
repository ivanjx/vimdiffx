-- File lists for panels: flat paths or a folder tree, with status letters
local config = require('vimdiffx.config')

local M = {}

---@class vimdiffx.FileEntry
---@field path string repo-relative
---@field orig string? rename source
---@field status string one letter: M A D R C T U ? (others shown as-is)
---@field item any? panel item for the file line (default: the entry itself)

---@class vimdiffx.FileListOpts
---@field tree boolean? folder tree instead of flat paths (default: config.status.tree)
---@field indent integer? leading spaces
---@field collapsed table<string, boolean>? collapsed folders (key: folder path), kept by the caller between renders
---@field key string? prefix for line keys, to keep several lists apart in one panel
---@field folder_item (fun(folder: string): any)? item for folder lines (default: { folder = path, key = ... })

local status_hl = {
  M = 'VimdiffxModified',
  A = 'VimdiffxAdded',
  D = 'VimdiffxDeleted',
  R = 'VimdiffxRenamed',
  C = 'VimdiffxRenamed',
  T = 'VimdiffxModified',
  U = 'VimdiffxConflict',
  ['?'] = 'VimdiffxUntracked',
  ['!'] = 'VimdiffxIgnored',
}

---@param letter string
---@return string
function M.hl(letter)
  return status_hl[letter] or 'VimdiffxModified'
end

---@param entry vimdiffx.FileEntry
---@param name string text shown for the file
---@param indent string
---@param key string
---@return vimdiffx.PanelLine
local function file_line(entry, name, indent, key)
  local hl = M.hl(entry.status)
  local line = {
    { indent },
    { entry.status == '?' and 'U' or entry.status, hl },
    { ' ' },
    { name, entry.status == 'D' and 'VimdiffxDeleted' or 'VimdiffxFile' },
    item = entry.item or entry,
    key = key .. entry.path,
  }

  if entry.orig then
    table.insert(line, { ' ← ' .. entry.orig, 'VimdiffxDim' })
  end

  return line
end

--- Panel lines for a list of files
---@param entries vimdiffx.FileEntry[]
---@param opts vimdiffx.FileListOpts?
---@return vimdiffx.PanelLine[]
function M.render(entries, opts)
  opts = opts or {}

  local tree = opts.tree

  if tree == nil then
    tree = config.options.status.tree
  end

  local base = string.rep(' ', opts.indent or 0)
  local key = opts.key or ''
  local lines = {}

  if not tree then
    for _, entry in ipairs(entries) do
      local dir, name = entry.path:match('^(.*)/([^/]+)$')
      local line = file_line(entry, name or entry.path, base, key)

      if dir then
        table.insert(line, 5, { ' ' .. dir, 'VimdiffxDim' })
      end

      lines[#lines + 1] = line
    end

    return lines
  end

  -- Build the folder tree; single-child folder chains are shown joined (a/b/c)
  local root = { dirs = {}, files = {}, order = {} }

  for _, entry in ipairs(entries) do
    local node = root
    local parts = vim.split(entry.path, '/', { plain = true })

    for i = 1, #parts - 1 do
      local part = parts[i]

      if not node.dirs[part] then
        node.dirs[part] = { dirs = {}, files = {}, order = {}, name = part }
        table.insert(node.order, part)
      end

      node = node.dirs[part]
    end

    table.insert(node.files, { entry = entry, name = parts[#parts] })
  end

  local glyphs = config.options.glyphs
  local collapsed = opts.collapsed or {}

  local function walk(node, prefix, depth)
    table.sort(node.order)

    for _, part in ipairs(node.order) do
      local dir = node.dirs[part]
      local label = part
      local path = prefix .. part

      while #dir.order == 1 and #dir.files == 0 do
        local only = dir.order[1]
        dir = dir.dirs[only]
        label = label .. '/' .. only
        path = path .. '/' .. only
      end

      local indent = base .. string.rep('  ', depth)
      local closed = collapsed[path]
      local item = opts.folder_item and opts.folder_item(path) or { folder = path, key = key .. 'dir:' .. path }

      lines[#lines + 1] = {
        { indent },
        { (closed and glyphs.fold_closed or glyphs.fold_open) .. ' ', 'VimdiffxFold' },
        { label, 'VimdiffxPath' },
        item = item,
        key = key .. 'dir:' .. path,
      }

      if not closed then
        walk(dir, path .. '/', depth + 1)
      end
    end

    table.sort(node.files, function(a, b)
      return a.name < b.name
    end)

    for _, f in ipairs(node.files) do
      lines[#lines + 1] = file_line(f.entry, f.name, base .. string.rep('  ', depth), key)
    end
  end

  walk(root, '', 0)

  return lines
end

return M
