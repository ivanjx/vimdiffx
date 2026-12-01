-- Line diffs between two versions of a file, and partial staging / unstaging / discarding built on them.
--
-- Partial operations never go through `git apply`: the new index (or work tree) text is computed here and written
-- directly, which sidesteps patch context, whitespace and line ending trouble.
local buffers = require('vimdiffx.buffers')
local config = require('vimdiffx.config')

local M = {}

---@class vimdiffx.Hunk
---@field old_start integer first old line; for pure additions the line they come after (0 = top)
---@field old_count integer
---@field new_start integer first new line; for pure deletions the line they come after (0 = top)
---@field new_count integer
---@field kind 'add'|'delete'|'change'

---@class vimdiffx.Range
---@field [1] integer first line
---@field [2] integer last line
---@field partial boolean? only the lines inside the range, not whole hunks

---@param lines string[]
---@return string
local function text(lines)
  if #lines == 0 then
    return ''
  end

  return table.concat(lines, '\n') .. '\n'
end

--- Hunks turning `old` into `new`
---@param old string[]
---@param new string[]
---@return vimdiffx.Hunk[]
function M.diff(old, new)
  local indices = vim.diff(text(old), text(new), {
    result_type = 'indices',
    algorithm = config.options.diff.algorithm or 'histogram',
  }) --[[@as integer[][] ]]

  local hunks = {}

  for _, d in ipairs(indices) do
    local kind = d[2] == 0 and 'add' or d[4] == 0 and 'delete' or 'change'
    hunks[#hunks + 1] = { old_start = d[1], old_count = d[2], new_start = d[3], new_count = d[4], kind = kind }
  end

  return hunks
end

--- First and last line of a hunk on one side; an empty side is the line after which it sits, as a 1-line span
---@param hunk vimdiffx.Hunk
---@param side 'old'|'new'
---@return integer, integer
function M.span(hunk, side)
  local start, count = hunk[side .. '_start'], hunk[side .. '_count']

  if count == 0 then
    return math.max(start, 1), math.max(start, 1)
  end

  return start, start + count - 1
end

--- How much of a hunk a range selects: 'none', 'all', or the partial range of lines on that side
---@param hunk vimdiffx.Hunk
---@param range vimdiffx.Range?
---@param side 'old'|'new'
---@return 'none'|'all'|integer[]
function M.selection(hunk, range, side)
  if not range then
    return 'all'
  end

  local first, last = M.span(hunk, side)

  -- A pure deletion touches the line on each side of the gap
  if hunk[side .. '_count'] == 0 then
    last = last + 1
  end

  if range[2] < first or range[1] > last then
    return 'none'
  end

  if not range.partial or hunk[side .. '_count'] == 0 or (range[1] <= first and range[2] >= last) then
    return 'all'
  end

  return { math.max(range[1], first), math.min(range[2], last) }
end

--- `old` with the hunks the range selects (in `new` coordinates) taken from `new`: staging work tree lines
--- into the index. A partial selection replaces the hunk's old lines with only the selected new lines.
---@param old string[]
---@param new string[]
---@param hunks vimdiffx.Hunk[]
---@param range vimdiffx.Range?
---@return string[]
function M.apply(old, new, hunks, range)
  local out, pos = {}, 1

  for _, h in ipairs(hunks) do
    local first = h.old_count == 0 and h.old_start + 1 or h.old_start

    for i = pos, first - 1 do
      out[#out + 1] = old[i]
    end

    pos = first + h.old_count
    local sel = M.selection(h, range, 'new')

    if sel == 'none' then
      for i = first, pos - 1 do
        out[#out + 1] = old[i]
      end
    else
      local lo, hi = h.new_start, h.new_start + h.new_count - 1

      if sel ~= 'all' then
        lo, hi = sel[1], sel[2]
      end

      for i = lo, hi do
        out[#out + 1] = new[i]
      end
    end
  end

  for i = pos, #old do
    out[#out + 1] = old[i]
  end

  return out
end

--- `new` with the hunks the range selects (in `new` coordinates) put back to `old`: unstaging index lines, or
--- discarding work tree lines. A partial selection swaps only the selected new lines for the hunk's old lines.
---@param old string[]
---@param new string[]
---@param hunks vimdiffx.Hunk[]
---@param range vimdiffx.Range?
---@return string[]
function M.revert(old, new, hunks, range)
  local out, pos = {}, 1

  for _, h in ipairs(hunks) do
    local first = h.new_count == 0 and h.new_start + 1 or h.new_start

    for i = pos, first - 1 do
      out[#out + 1] = new[i]
    end

    pos = first + h.new_count
    local sel = M.selection(h, range, 'new')

    if sel == 'none' then
      for i = first, pos - 1 do
        out[#out + 1] = new[i]
      end
    elseif sel == 'all' then
      for i = h.old_start, h.old_start + h.old_count - 1 do
        out[#out + 1] = old[i]
      end
    else
      for i = first, pos - 1 do
        if i == sel[1] then
          for j = h.old_start, h.old_start + h.old_count - 1 do
            out[#out + 1] = old[j]
          end
        end

        if i < sel[1] or i > sel[2] then
          out[#out + 1] = new[i]
        end
      end
    end
  end

  for i = pos, #new do
    out[#out + 1] = new[i]
  end

  return out
end

--- Hunk containing (or touching) a line on one side
---@param hunks vimdiffx.Hunk[]
---@param lnum integer
---@param side 'old'|'new'?
---@return vimdiffx.Hunk?, integer? index
function M.at(hunks, lnum, side)
  side = side or 'new'

  for i, h in ipairs(hunks) do
    if M.selection(h, { lnum, lnum }, side) ~= 'none' then
      return h, i
    end
  end

  return nil
end

--- Stage the work tree changes of a file that a range selects (work tree line numbers; nil = everything)
---@param repo vimdiffx.Repo
---@param path string
---@param range vimdiffx.Range?
---@return boolean ok, string? why nothing happened
function M.stage(repo, path, range)
  local index = buffers.read(repo, ':0', path)
  local worktree = buffers.read(repo, nil, path)

  if index.binary or worktree.binary then
    return false, 'binary file'
  end

  local hunks = M.diff(index.lines, worktree.lines)
  local lines = M.apply(index.lines, worktree.lines, hunks, range)

  if vim.deep_equal(lines, index.lines) and not index.missing then
    return false, 'no changes there'
  end

  -- A new file takes the work tree's line endings and goes through git's clean filters (autocrlf)
  local content = {
    lines = lines,
    dos = index.missing and worktree.dos or index.dos,
    eol = (index.missing or #index.lines == 0) and worktree.eol or index.eol,
    missing = false,
    binary = false,
  }

  local ok = buffers.write_index(repo, path, content, { filters = index.missing })

  return ok
end

--- Unstage the index changes of a file that a range selects (index line numbers; nil = everything)
---@param repo vimdiffx.Repo
---@param path string
---@param range vimdiffx.Range?
---@return boolean ok, string? why nothing happened
function M.unstage(repo, path, range)
  local head = buffers.read(repo, 'HEAD', path)
  local index = buffers.read(repo, ':0', path)

  if head.binary or index.binary then
    return false, 'binary file'
  end

  local hunks = M.diff(head.lines, index.lines)
  local lines = M.revert(head.lines, index.lines, hunks, range)

  if vim.deep_equal(lines, index.lines) then
    return false, 'no changes there'
  end

  -- Unstaging all of an added file removes it from the index
  if head.missing and #lines == 0 then
    local res = repo:git({ 'rm', '--cached', '--quiet', '--', path })
    return res.ok
  end

  return buffers.write_index(repo, path, { lines = lines, dos = index.dos, eol = index.eol, missing = false, binary = false })
end

--- Throw away the work tree changes of a file that a range selects (work tree line numbers; nil = everything)
---@param repo vimdiffx.Repo
---@param path string
---@param range vimdiffx.Range?
---@return boolean ok, string? why nothing happened
function M.discard(repo, path, range)
  local index = buffers.read(repo, ':0', path)
  local worktree = buffers.read(repo, nil, path)

  if index.binary or worktree.binary then
    return false, 'binary file'
  end

  local hunks = M.diff(index.lines, worktree.lines)
  local lines = M.revert(index.lines, worktree.lines, hunks, range)

  if vim.deep_equal(lines, worktree.lines) then
    return false, 'no changes there'
  end

  buffers.write_worktree(repo, path, { lines = lines, dos = worktree.dos, eol = worktree.eol, missing = false, binary = false })

  return true
end

return M
