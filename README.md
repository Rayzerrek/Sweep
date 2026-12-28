# Sweep

Sweep is a native Windows code editor that opens files without waiting for workspace indexing. It includes an LSP client, quick file search, and a built-in terminal.

## Build from source

On Windows x64 with Zig 0.17.1, run these commands from the repository root:

```powershell
cd app
zig build run
```

## Features

- The piece-table text engine supports multi-cursor editing, undo and redo, and incremental syntax highlighting.
- Soft wrap wraps long lines with continuation markers, and `Alt+Z` toggles it.
- The renderer uses Direct3D 12 with DirectWrite font metrics and ligatures.
- The built-in LSP client supports completion, diagnostics, hover, go to definition, and signature help, alongside save-time formatting.
- Embedded terminal panes run on ConPTY and `libghostty-vt` with configurable shell profiles.
- Workspace navigation includes a fuzzy file finder, a command palette, a file tree, and split panes.
- Press `Ctrl+Shift+F` to open Find in Files, press Enter on a result to jump to it, and press Esc to cancel.
- After a definition jump, press `Ctrl+Alt+Left` or `Ctrl+Alt+Right` to move through jump history.

Language servers and formatters run only in trusted folders. Sweep uses installed tools instead of downloading them. Run `Tools: Show Status` from the command palette to see the active language server, formatter selection, and the format-on-save state.

Find in Files searches saved UTF-8 files for case-sensitive literal text and lists the first match on each line. It skips linked entries, the file tree's excluded folders, and files over 1 MiB. It searches up to 8 levels deep and stops at 20,000 entries, 64 MiB read, or 200 matching lines. It does not interpret `.gitignore` or include unsaved edits.

See [Architecture](docs/architecture.md) and [Build and test commands](app/README.md).
