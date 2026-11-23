# Sweep

A fast, native Windows code editor built for Sublime Text speed with a native Windows 11 UI inspired by [Vex](https://github.com/Rayzerrek/Vex) and Rex (Superlogical).

## Highlights

- **Native performance-first stack**: Core editor, piece table, multi-cursor engine, incremental syntax lexer, fuzzy matcher, and workspace state in **Zig 0.17.1**; Win32, DirectWrite, D3D12, ConPTY, and native dialogs in **C++23**.
- **GPU-accelerated rendering**: Single D3D12 device and command queue, shared shelf-packed `R8_UNORM` glyph atlas with DirectWrite grayscale gamma blending and OpenType ligatures, and SDF rounded chrome.
- **Native Windows UI & dialogs**: Borderless window with Windows caption gestures and owned Win32 dialogs. Command Palette, Quick Open, Go to Line, and Settings block editor input; floating Find & Replace lets you keep editing.
- **Integrated terminal**: Embedded ConPTY + `libghostty-vt` terminal panes living inside the unified split-pane tree alongside editor panes.
- **Graphite workspace**: Neutral selection and focus states, clean pill tabs, and color reserved for syntax and terminal output.
- **Language-aware completion**: Lazy LSP sessions with universal system-wide server discovery for TypeScript/JavaScript, Python, Java, Zig, and C/C++. Servers are installed separately.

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

Sweep automatically finds and starts an installed language server when a supported file becomes active. Open the project root as a folder so the server can use its build and dependency configuration. Suggestions appear as you type in a themed list beside the caret; `Ctrl+Space` is optional. Navigate with `↑`/`↓` or the mouse wheel, accept with `Enter`, `Tab` or a click, and dismiss with `Esc`. Completion requires a single caret in a named file.

Sweep applies plain-text suggestions and any additional edits included in the completion response as one undo step. Snippet expansion and server-side resolution of additional edits are not supported.

| Language | Servers on `PATH` / standard installs | Executable override |
| --- | --- | --- |
| TypeScript / JavaScript (including TSX and JSX) | `typescript-language-server`, `vtsls`, `tsgo` (`npm install -g typescript@5.9 typescript-language-server`) | `SWEEP_LSP_TYPESCRIPT` |
| Python (including stubs) | `basedpyright-langserver`, `pyright-langserver`, `ty`, `pylsp`, `jedi-language-server` | `SWEEP_LSP_PYTHON` |
| Java | [`jdtls`](https://github.com/eclipse-jdtls/eclipse.jdt.ls), with the JDK required by your release | `SWEEP_LSP_JAVA` |
| Zig | [`zls`](https://github.com/zigtools/zls), matching your Zig toolchain | `SWEEP_LSP_ZIG` |
| C / C++ | [`clangd`](https://clangd.llvm.org/) (LLVM / Visual Studio / MSYS2) | `SWEEP_LSP_CPP` |

Sweep checks explicit overrides first, then workspace tools (active Pixi/Conda, `.pixi/envs/default`, `node_modules/.bin`, `.venv/Scripts`, `venv/Scripts`), then custom `lsp.search_paths` from `config.lua`, process and Windows Registry `PATH`, package managers (Pixi global & envs, npm, pnpm, bun, volta, fnm, nvm, deno, uv, pipx, conda, WinGet, Scoop, Chocolatey, Cargo, LLVM, Visual Studio, MSYS2), and editor-managed LSP directories (Mason, Sublime Package Storage, VS Code/VSCodium globalStorage, Zed). Non-default and detached Pixi environments are supported when launching Sweep from their activated shell. Sweep does not install dependencies or run workspace activation scripts.

Overrides are absolute executable paths (`.exe`, `.cmd`, or `.bat`) without arguments. TypeScript and Python servers (`typescript-language-server`, `vtsls`, `basedpyright-langserver`, `pyright-langserver`, `jedi-language-server`) receive `--stdio` automatically, `ty server`, and `tsgo --lsp --stdio`. You can also configure extra server directories in `config.lua`:

```lua
sweep.setup({
  lsp = {
    enabled = true,
    workspace_tools = true,
    search_paths = { "C:/tools/llvm/bin", "C:/dev/zls" },
  },
})
```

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

## Configuration and Session

Create `%LOCALAPPDATA%\Sweep\config.lua` to override defaults. The file is read at startup and returns a Lua table; standard libraries and project-local Lua files are not loaded.

```lua
return {
  restore_session = true,
  lsp = { enabled = true, workspace_tools = true },
  editor = {
    font_family = "Cascadia Code",
    editor_font_size = 14,
    tab_size = 4,
    show_line_numbers = true,
  },
}
```

On normal exit, Sweep stores the workspace folder, named tabs in order, the active tab, and their caret positions in `%LOCALAPPDATA%\Sweep\session.json`. Launch without a file or folder argument to restore it. Unsaved text, terminal processes, and split layouts are not restored.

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
