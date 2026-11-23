# Sweep

A fast, native Windows code editor built for Sublime Text speed with a native Windows 11 UI inspired by [Vex](https://github.com/Rayzerrek/Vex) and Rex (Superlogical).

## Highlights

- **Native performance-first stack**: Core editor, piece table, multi-cursor engine, incremental syntax lexer, fuzzy matcher, and workspace state in **Zig 0.17.1**; Win32, DirectWrite, D3D12, ConPTY, and native dialogs in **C++23**.
- **GPU-accelerated rendering**: Single D3D12 device and command queue, shared shelf-packed `R8_UNORM` glyph atlas with DirectWrite grayscale gamma blending and OpenType ligatures, and SDF rounded chrome.
- **Native Windows UI & dialogs**: Borderless window with Windows caption gestures and owned Win32 dialogs. Command Palette, Quick Open, Go to Line, and Settings block editor input; floating Find & Replace lets you keep editing.
- **Integrated terminal**: Embedded ConPTY + `libghostty-vt` terminal panes living inside the unified split-pane tree alongside editor panes.
- **Graphite workspace**: Neutral selection and focus states, stable tabs with overflow arrows, and color reserved for syntax and terminal output.

## Project Layout

- [`app/`](app/README.md) — native Windows application (`build.zig`, Zig core in `app/src/zig/`, C++/Win32/D3D12/ConPTY layer in `app/src/windows/`, bundled `app/vendor/` runtime dependencies).
- [`docs/architecture.md`](docs/architecture.md) — layer boundaries and performance notes.
- [`pixi.toml`](pixi.toml) — pinned Zig 0.17.1 toolchain and workspace tasks.
- [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md) — bundled dependency notices.

## Build & Run (Pixi)

Requires [pixi](https://pixi.sh) on Windows x64:

```powershell
pixi install
pixi run build
pixi run run
```

Useful tasks:

```powershell
pixi run fmt-check      # Check Zig formatting
pixi run test-core      # Run pure Zig core unit tests
pixi run test           # Run full test suite
pixi run build-release  # Build ReleaseSafe binary
.\app\zig-out\bin\sweep.exe --smoke-test
```

Launch with a file or workspace directory:

```powershell
.\app\zig-out\bin\sweep.exe C:\path\to\project
.\app\zig-out\bin\sweep.exe app\src\zig\main.zig
```

## Tabs and Context Menus

Drag tabs to reorder them, middle-click to close, or use the arrows to reach hidden tabs.

Open the context menu with a right click, the Menu key, or `Shift+F10`. Use `↑`/`↓` or `Home`/`End` to navigate, `Enter` to choose, and `Esc` to dismiss.

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `Ctrl+Shift+P` | Command Palette |
| `Ctrl+P` | Quick Open (`file:line`) |
| `Ctrl+G` | Go to Line (`line:col`) |
| `Ctrl+F` / `Ctrl+H` | Find / Find and Replace |
| `Ctrl+Tab` / `Ctrl+Shift+Tab` | Next / Previous Tab |
| `Ctrl+,` | Settings |
| `Ctrl+B` | Toggle File Explorer Sidebar |
| `Ctrl+\`` / `Ctrl+Shift+\`` | Toggle Integrated Terminal / New Terminal Split |
| `Ctrl+\` / `Ctrl+Shift+\` | Split Editor Right / Down |
| `Ctrl+Shift+E` | Toggle Pane Zoom |
| `Alt+Arrow` | Focus Pane Direction / Move Line Up & Down |
| `Ctrl+D` | Select Next Occurrence (Multi-cursor) |
| `Ctrl+/` | Toggle Line Comment |
| `Ctrl+Shift+D` / `Ctrl+Shift+K` | Duplicate Line / Delete Line |
| `Ctrl+N` / `Ctrl+O` / `Ctrl+S` / `Ctrl+W` | New / Open / Save / Close Tab |
| `Ctrl+=` / `Ctrl+-` / `Ctrl+0` | Zoom In / Out / Reset |
