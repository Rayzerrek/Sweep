# Sweep

A native Windows code editor written in Zig and C++23, using Win32, Direct3D 12, DirectWrite, ConPTY, and `libghostty-vt`.

## Features

- Piece-table text engine with multi-cursor editing, undo/redo, and incremental syntax highlighting
- GPU-accelerated Direct3D 12 renderer with DirectWrite font metrics and ligatures
- Built-in LSP client (completion, diagnostics, hover, go to definition, signature help) and save-time formatting
- Embedded terminal panes powered by ConPTY and `libghostty-vt`
- Fuzzy file finder, command palette, file tree, and split panes

## Workspace trust

When you explicitly open an untrusted folder, Sweep asks whether to trust it. Restoring a session does not ask again. **Trust Folder** remembers your choice and allows LSP and project tools such as formatters. **Keep Restricted** leaves those tools disabled; you can still browse and edit files. To change your choice later, use **Workspace: Trust Folder** or **Workspace: Revoke Folder Trust** in the command palette.

See [docs/architecture.md](docs/architecture.md) for architecture details.
