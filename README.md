# vimdiffx

A git client for Neovim, written in pure Lua with no dependencies.

vimdiffx opens git in its own tabs: a list on the left and 1 to 4 diff panes on the right, side by side or stacked. It covers staging, committing, branches, stashes, history, blame, merges, rebases and conflict resolution, and it works with the keyboard or the mouse.

## Features

- **Git tab**: Changes / Branches / Stashes views. Stage, unstage or discard files, hunks or selected lines; commit, amend, push, pull, fetch. While a merge, rebase, cherry-pick or revert is in progress, a banner offers Continue / Abort / Skip.
- **Editable index**: the index side of a diff is a normal buffer, and `:w` in it stages what it holds.
- **Diff tab**: `rev`, `a..b`, `a...b`, `--cached` and paths; a commit or stash opens as a diff. File lists can be flat or a folder tree.
- **Log tab**: commit graph with expandable commits, plus file or folder history that follows renames. From a commit: checkout, cherry-pick, revert, reset, reword, fixup, interactive rebase, compare two commits.
- **Merge conflicts**:
  - In any buffer with conflict markers: clickable "Accept Current / Incoming / Both" and the keys `co`, `ct`, `cb`, `cB`, `c0`.
  - A 3-way view: Ours | Result | Theirs, with Base on demand.
- **Interactive rebase**: the todo list opens inside Neovim, with keys to pick, reword, squash, fixup, drop and reorder commits.
- **Commit messages**: git's editor is this Neovim. Write and close to accept, close without writing to cancel.
- **Gutter signs** with hunk navigation, preview, stage and reset, plus a hunk text object.
- **Blame**: a side panel and a per-line popup.
- **Mouse**: click selects, double click opens, right click shows the actions menu, and the winbar buttons are clickable. With the mouse wheel, both sides of a diff scroll together.
- **Keys**: `g?` lists the keys of any view, `.` opens its actions menu, and every key can be remapped.
- **Glyphs**: plain by default; no Nerd Font needed.

## Requirements

- Neovim 0.11 or newer (developed on 0.12)
- git on `PATH`

It runs on Windows, Linux and macOS.

## Installation

Point your plugin manager at the folder (or at the repository URL once it's published).

vim-plug:

```lua
Plug('~/projects/vimdiffx')
```

lazy.nvim:

```lua
{ dir = '~/projects/vimdiffx' }
```

Native packages: put the folder in `~/.local/share/nvim/site/pack/plugins/start/` (on Windows, `~/AppData/Local/nvim-data/site/pack/plugins/start/`).

It works without calling `setup()`. Run `:helptags ALL` once if your plugin manager doesn't build help tags.

## Usage

```vim
:Vdx                    " toggle the Git tab
:Vdx diff main..feature
:Vdx log
:Vdx history            " history of the current file
:Vdx blame
:Vdx merge feature
```

Suggested mappings:

```lua
vim.keymap.set('n', '<leader>gd', function() require('vimdiffx.views.status').toggle() end)
vim.keymap.set('n', '<leader>gh', function() require('vimdiffx.views.log').history() end)
```

Open the Git tab with a given file selected (for example, from a file tree):

```lua
require('vimdiffx.views.status').open(nil, 'changes', { path = '/abs/path/to/file' })
```

### Commands

| Command | Does |
|---|---|
| `status`, `branches`, `stash` | Git tab, on that view |
| `diff [args]` | Diff tab: `[rev \| rev..rev \| rev...rev] [--cached] [-- paths]` |
| `show {rev}` | A commit or stash in a diff tab |
| `log [args]` | Commit graph (git log arguments allowed) |
| `history [path]` | History of a file or folder |
| `blame` | Toggle the blame panel |
| `conflicts [file]` | Resolve merge conflicts |
| `commit`, `push`, `pull`, `fetch` | Run them (git arguments allowed) |
| `checkout`, `branch`, `merge`, `rebase [-i]`, `cherrypick`, `revert` | Branch and history operations |
| `continue`, `abort`, `skip` | The merge / rebase / cherry-pick / revert in progress |
| `stage`, `unstage`, `discard` | The current file, or the selected lines |
| `git {args}` | Any git command, with this Neovim as git's editor |

### Keys in normal buffers

| Key | Action |
|---|---|
| `]h` / `[h` | Next / previous hunk |
| `<leader>hs` / `<leader>hr` | Stage / reset hunk (or the selected lines) |
| `<leader>hu` | Undo the last stage |
| `<leader>hS` / `<leader>hR` | Stage / reset the file |
| `<leader>hp` | Preview hunk |
| `<leader>hb` / `<leader>hB` | Blame the line / toggle the blame panel |
| `<leader>hd` / `<leader>hh` | This file in the Git tab / its history |
| `ih` | Hunk text object |

Every view's keys are listed by `g?` and in `:h vimdiffx`.

## Configuration

Defaults shown; pass only what you change.

```lua
require('vimdiffx').setup({
  git_cmd = 'git',
  sidebar = { width = 40 },
  diff = {
    layout = 'vertical',     -- 'vertical' side by side, 'horizontal' stacked
    foldlevel = 99,          -- 99 shows whole files, 0 folds unchanged lines
    algorithm = 'histogram',
    tree = false,            -- Diff tab file list as a folder tree
  },
  status = {
    untracked = 'all',       -- 'all' | 'normal' | 'no'
    tree = false,
  },
  commit = { verbose = true },
  log = { max_count = 1000 },
  signs = { enabled = true },
  merge = { markers = true },
  mouse = { enabled = true, focus_on_scroll = true },
  keymaps = {
    -- per view: action = key, list of keys, or false to disable
    -- status = { stage = 'a', discard = false },
    -- signs = { next_hunk = ']c', prev_hunk = '[c' },
  },
})
```

See `:h vimdiffx-config` for every option, including the glyphs, sign text, and the blame and debounce settings.

## Development

Tests run in headless Neovim. Some of them start an embedded Neovim with a UI attached, to drive real keys and mouse clicks.

```sh
nvim --headless --clean -l tests/run.lua                  # all specs
nvim --headless --clean -l tests/run.lua merge_spec       # one spec file
nvim --headless --clean -l tests/run.lua core_spec undo   # tests matching a name
```

The spec filter matches the file path, so use `diff_spec` rather than `diff`: every path contains "vimdiffx".

## License

MIT, see [LICENSE](LICENSE).
