# Sweep

A fast, native Windows code editor built for Sublime Text speed with a native Windows 11 UI inspired by [Vex](https://github.com/Rayzerrek/Vex) and Rex (Superlogical).

## Highlights

- **Native performance-first stack**: Core editor, piece table, multi-cursor engine, incremental syntax lexer, fuzzy matcher, and workspace state in **Zig 0.17.1**; Win32, DirectWrite, D3D12, ConPTY, and native dialogs in **C++23**.
- **GPU-accelerated rendering**: Single D3D12 device and command queue, shared shelf-packed `R8_UNORM` glyph atlas with DirectWrite grayscale gamma blending and OpenType ligatures, and SDF rounded chrome.
- **Native Windows UI & dialogs**: Borderless window with Windows caption gestures and owned Win32 dialogs. Command Palette, Quick Open, Go to Line, and Settings block editor input; floating Find & Replace lets you keep editing.
- **Integrated terminal**: Embedded ConPTY + `libghostty-vt` terminal panes living inside the unified split-pane tree alongside editor panes.
- **Graphite workspace**: Neutral selection and focus states, stable tabs with overflow arrows, and color reserved for syntax and terminal output.
- **Language-aware completion**: Lazy LSP sessions for TypeScript/JavaScript, Python, Java, and Zig. Servers are installed separately.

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

## Language Servers

Open the project root as a folder so the server can use its build and dependency configuration. Type to request suggestions after a short pause, or press `Ctrl+Space` to request them immediately. Use `↑`/`↓` and `Enter`/`Tab`, click a suggestion to apply it, or press `Esc` to dismiss it. Completion is available at a single caret in saved or unsaved named files.

Sweep applies plain-text suggestions and any additional edits included in the completion response as one undo step. Snippet expansion and server-side resolution of additional edits are not supported.

| Language | Server on `PATH` | Executable override |
| --- | --- | --- |
| TypeScript / JavaScript (including TSX and JSX) | `typescript-language-server` (`npm install -g typescript typescript-language-server`) | `SWEEP_LSP_TYPESCRIPT` |
| Python (including stubs) | `pyright-langserver` (`npm install -g pyright`) | `SWEEP_LSP_PYTHON` |
| Java | [`jdtls`](https://github.com/eclipse-jdtls/eclipse.jdt.ls), with the JDK required by your release | `SWEEP_LSP_JAVA` |
| Zig | [`zls`](https://github.com/zigtools/zls), matching your Zig toolchain | `SWEEP_LSP_ZIG` |

Overrides are absolute executable paths (`.exe` or `.cmd`), without command-line arguments. The TypeScript and Python launchers receive `--stdio` automatically. Start Sweep from the environment containing these settings. Language servers are external processes that may load project build configuration; use them with projects you trust.

### Java without a `jdtls.exe` or `jdtls.cmd` launcher

For an extracted JDT LS distribution, point Sweep at `java.exe` and pass absolute paths to the launcher JAR and Windows configuration:

```powershell
$jdtls = 'C:\tools\jdtls'
$launcher = (Get-ChildItem "$jdtls\plugins\org.eclipse.equinox.launcher_*.jar" | Select-Object -First 1).FullName
$env:SWEEP_LSP_JAVA = "$env:JAVA_HOME\bin\java.exe"
$env:SWEEP_LSP_JAVA_ARGS = @(
    '-Declipse.application=org.eclipse.jdt.ls.core.id1'
    '-Dosgi.bundles.defaultStartLevel=4'
    '-Declipse.product=org.eclipse.jdt.ls.core.product'
    '-Xmx1G'
    '--add-modules=ALL-SYSTEM'
    '--add-opens java.base/java.util=ALL-UNNAMED'
    '--add-opens java.base/java.lang=ALL-UNNAMED'
    "-jar `"$launcher`""
    "-configuration `"$jdtls\config_win`""
) -join ' '
```

When launching `java.exe` without `-data`, Sweep assigns a workspace-specific data directory under `%LOCALAPPDATA%\Sweep\jdtls`. If you supply `-data` or use another launcher, make sure each workspace has a separate data directory. Leave JDT LS in stdio mode (do not set `CLIENT_PORT`).

## Tabs and Context Menus

Drag tabs to reorder them, middle-click to close, or use the arrows to reach hidden tabs.

Open the context menu with a right click, the Menu key, or `Shift+F10`. Use `↑`/`↓` or `Home`/`End` to navigate, `Enter` to choose, and `Esc` to dismiss.

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `Ctrl+Shift+P` | Command Palette |
| `Ctrl+P` | Quick Open (`file:line`) |
| `Ctrl+G` | Go to Line (`line:col`) |
| `Ctrl+Space` | Request language server completion |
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
