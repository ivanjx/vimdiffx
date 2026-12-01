local M = {}

-- Defaults link to standard groups so every colorscheme gives sensible colors; users override any of them
M.links = {
  VimdiffxAdded = 'Added',
  VimdiffxDeleted = 'Removed',
  VimdiffxModified = 'Changed',
  VimdiffxRenamed = 'Changed',
  VimdiffxUntracked = 'Added',
  VimdiffxConflict = 'DiagnosticError',
  VimdiffxIgnored = 'Comment',

  VimdiffxHeader = 'Title',
  VimdiffxSection = 'Label',
  VimdiffxCount = 'Comment',
  VimdiffxDim = 'Comment',
  VimdiffxFold = 'Comment',
  VimdiffxPath = 'Directory',
  VimdiffxFile = 'Normal',
  VimdiffxWarning = 'WarningMsg',
  VimdiffxError = 'ErrorMsg',

  VimdiffxHash = 'Identifier',
  VimdiffxBranch = 'Function',
  VimdiffxBranchCurrent = 'Title',
  VimdiffxRemote = 'Constant',
  VimdiffxTag = 'String',
  VimdiffxAuthor = 'Special',
  VimdiffxDate = 'Comment',
  VimdiffxSubject = 'Normal',

  VimdiffxButton = 'TabLine',
  VimdiffxButtonActive = 'TabLineSel',
  VimdiffxWinbar = 'WinBar',
  VimdiffxWinbarLabel = 'Title',

  VimdiffxGraph1 = 'DiagnosticInfo',
  VimdiffxGraph2 = 'DiagnosticWarn',
  VimdiffxGraph3 = 'DiagnosticHint',
  VimdiffxGraph4 = 'Function',
  VimdiffxGraph5 = 'Constant',
  VimdiffxGraph6 = 'Special',

  VimdiffxSignAdd = 'Added',
  VimdiffxSignChange = 'Changed',
  VimdiffxSignDelete = 'Removed',
  VimdiffxSignUntracked = 'Comment',
  VimdiffxSignStaged = 'Comment',

  VimdiffxConflictOurs = 'DiffAdd',
  VimdiffxConflictTheirs = 'DiffChange',
  VimdiffxConflictBase = 'DiffText',
  VimdiffxConflictMarker = 'DiffDelete',
  VimdiffxConflictAction = 'Comment',

  VimdiffxMenuKey = 'Special',
  VimdiffxMenuDisabled = 'Comment',
}

--- Add default links (modules call this for their own groups)
---@param links table<string, string|vim.api.keyset.highlight>
function M.define(links)
  for name, target in pairs(links) do
    M.links[name] = target

    local spec = type(target) == 'string' and { link = target } or vim.deepcopy(target)
    spec.default = true
    vim.api.nvim_set_hl(0, name, spec)
  end
end

function M.setup()
  M.define(M.links)
end

M.setup()

vim.api.nvim_create_autocmd('ColorScheme', {
  group = vim.api.nvim_create_augroup('vimdiffx.hl', { clear = true }),
  callback = M.setup,
})

return M
