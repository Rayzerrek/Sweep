# Sweep

A native Windows code editor that lets you start editing without waiting
for workspace indexing. Includes LSP, quick file search, and a built-in terminal.

## Build from source

On Windows x64, with Zig 0.17.1, run from the repository root:

```powershell
cd app
zig build run
```

## Features

- Piece-table text engine with multi-cursor editing, undo/redo, and incremental syntax highlighting
- Soft wrap with continuation markers (`Alt+Z` to toggle)
- GPU-accelerated Direct3D 12 renderer with DirectWrite font metrics and ligatures
- Built-in LSP client (completion, diagnostics, hover, go to definition, signature help) and save-time formatting
- Embedded terminal panes powered by ConPTY and `libghostty-vt`, with configurable shell profiles
- Fuzzy file finder, command palette, file tree, and split panes
- Find in Files (`Ctrl+Shift+F`): search the open folder and press Enter on a result to jump to it; Esc cancels.
- After a definition jump, use `Ctrl+Alt+Left` or `Ctrl+Alt+Right` to move through jump history.

Language servers and formatters run only in trusted folders. Sweep uses installed tools rather than downloading them. Run `Tools: Show Status` from the command palette to see the active language server, formatter selection, and whether formatting on save is enabled.

Find in Files searches saved UTF-8 files for case-sensitive literal text and lists the first match on each line. It skips linked entries, the file tree's excluded folders, and files over 1 MiB. It searches up to eight levels deep and stops at 20,000 entries, 64 MiB read, or 200 matching lines. It does not interpret `.gitignore` or include unsaved edits.

[Architecture](docs/architecture.md) · [Build and test commands](app/README.md)
