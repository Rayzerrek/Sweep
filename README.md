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
- Embedded terminal panes powered by ConPTY and `libghostty-vt`
- Fuzzy file finder, command palette, file tree, and split panes

Language servers and formatters run only in trusted folders.

[Architecture](docs/architecture.md) · [Build and test commands](app/README.md)
