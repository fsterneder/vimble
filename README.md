# Vimble

A single-window macOS front end for Neovim, written in Swift and AppKit.
Vimble launches the local `nvim --embed` process and renders Neovim's composite
grid in a native view. It reads your usual Neovim configuration and sets
`vim.g.vimble` to true before startup.

## Run locally

Use macOS 14 or newer, Swift 6, and a recent Neovim. This build was tested with
Swift 6.2.4 and Neovim 0.13.0. Vimble looks for `nvim` on PATH and in the
standard Homebrew directories. There are no external Swift dependencies.

```sh
make run
```

This builds and opens `.build/Vimble.app`. The app is ad hoc signed for local
development. Use `make app` to build without launching or `swift run Vimble README.md`
to open a file from the command line. To work in Xcode, open `Package.swift`.

## Try it

- Press `i` to type, then Escape to return to Normal mode.
- Select text with the mouse or Visual mode and press ⌘C. Vimble reads the
  selected text directly, leaving your yank registers and selection intact.
- Press ⌘V to paste plain text using Neovim's paste API.
- In Finder, choose **Open With → Vimble** for text or source files. Launch the
  app bundle once with `make run` to register it. The default editor stays unchanged.
- Drop files onto the editor or press ⌘O to choose one or more files. The first
  file becomes active. Use `:ls`, `:bnext`, and `:bprevious` to navigate buffers.
  Opening another file keeps unsaved edits in the original buffer.
- Press ⌘S to write the current file through Neovim. For an unnamed buffer,
  choose a path in the macOS Save sheet. The title bar tracks the current file
  and its edited state, including changes made with `:edit` and `:write`.
- Use `:q` to close the current Neovim window. ⌘W and ⌘Q request `:confirm qall`
  for the whole session. Respond to any unsaved changes prompt inside Neovim.

## Development

Run `make test` for the MessagePack, grid, and file-drop pasteboard tests, plus
editing and file integration tests using `nvim --clean`. The Makefile handles the Swift Testing
framework location in the standalone Command Line Tools.

The UI currently targets basic keyboard and mouse editing. Complex input methods,
full font and highlight customization, and native tabs are outside this first build.
