<p align="center"><img src="Resources/vimble.png" alt="" width="112"></p>

# vimble 1.1.0

vimble is a single-window macOS editor built with Swift and AppKit. It runs your
installed Neovim with `nvim --embed`, draws the editor in a native view, and
uses Finder, the macOS clipboard, and standard file dialogs.

## Build and run

Use macOS 14 or newer, Swift 6, and a recent Neovim. Tested on Apple silicon
with Swift 6.2.4 and Neovim 0.13.0. vimble looks for `nvim` on PATH and in
`/opt/homebrew/bin` and `/usr/local/bin`. There are no external Swift dependencies.

```sh
# If Neovim is missing
brew install neovim

# From the project directory
make run
```

`make app` builds an ad hoc signed app at `.build/vimble.app` without launching
it. You can copy that app to Applications for everyday use. Quit a running copy
before opening a new build. To open a file from the command line, run
`swift run vimble README.md`. To work in Xcode, open `Package.swift`.

## Files and shortcuts

Choose **Open With → vimble** in Finder, drop files or folders onto the window,
or use the File menu. The first item becomes active. Other files stay in Neovim
buffers, including unsaved edits.

Starting vimble without a file gives you an empty editor. This placeholder
stays out of ⌘B and Ctrl+Tab. Opening a file replaces it. Start typing or
press ⌘N to create an untitled document that stays in the list, even if you
undo back to empty.

Press **⌘B** to search open buffers by filename or path. The most recently
used buffers come first. A checkmark marks the current buffer, and a mint dot
marks unsaved edits. Use ↑ and ↓ to select, Return to switch, or Escape to
cancel. You can also click a result. The list follows Neovim's listed buffers,
including files opened with `:edit` or plugins.

Tap **Ctrl+Tab** to return to the last buffer. Hold Control and press Tab
repeatedly to move further back, then release Control to switch. Both commands
are in the Window menu.

| Shortcut | Action |
| --- | --- |
| ⌘N | Start an untitled buffer in this window |
| ⌘O | Choose files or folders |
| ⌘B | Search open buffers |
| Ctrl+Tab | Cycle through recently used buffers |
| ⌘S | Write through Neovim, choosing a name for a new file |
| ⇧⌘S | Save As and continue editing the new file |
| ⌘A | Select the whole buffer in Visual Line mode |
| ⌘X / ⌘C | Cut or copy a Visual selection to the macOS clipboard |
| ⌘V | Paste plain text at the cursor or replace the selection |
| ⌘Z / ⇧⌘Z | Undo or redo with Neovim’s undo history |
| ⌘+ or ⌘= / ⌘− | Increase or decrease the font by one point |
| ⌘0 | Reset the font to 12 points (or your `guifont` size) |
| ⌘W | Close the current buffer, or close the window on the untouched placeholder |
| ⌘Q | Quit vimble, confirming unsaved changes across buffers |

Use `i` to type and Escape to return to Normal mode. Copy and Cut preserve
your Vim yank registers. Use `:q` to close just the current Neovim split.
⌘W uses Neovim’s `:confirm bdelete` for documents. Closing the last document
returns to the empty editor. Press ⌘W again to close the window and quit.
Close and quit prompts appear inside the editor.
vimble remembers the window frame
and font size (9–32 points) between launches.

## Configuration

vimble loads your usual Neovim configuration and sets `vim.g.vimble` before
startup. You can use this in your existing `init.lua` for GUI-only preferences.

```lua
if vim.g.vimble then
  vim.opt.mouse = "a"
  -- Optional: customize font and line spacing
  -- vim.opt.guifont = "SF Mono:h12"
  -- vim.opt.linespace = 0
end
```

Your colorscheme supplies the grid and cursor colors. vimble defaults to 12 pt
SF Mono and honors `guifont` and `linespace` when set in your Neovim config.
When `guifont` is set, `⌘+` / `⌘−` adjusts the size for the current session and
`⌘0` resets to your configured `guifont` size. The renderer supports a single
composite grid and basic marked text composition. Some advanced input methods
and highlight styles may differ from a terminal.

## Tests

Run `make test`. The Makefile locates Swift Testing in the standalone Command
Line Tools. Tests cover MessagePack decoding and overflow handling, grid
updates and scrolling, file-drop pasteboard, font preferences, `guifont` and
`linespace`, key and mouse helpers, menu wiring, text composition, clipboard
edits, buffer search and switching, closing, new files, saving, modified-state
tracking, and exit/quit handling. Most
sessions use `nvim --clean -n`. The large-file test loads a temporary
configuration, plugins and custom mappings in isolated directories. Normal
launches respect your Neovim swap and recovery settings.
