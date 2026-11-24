# Sweep

A fast, native Windows code editor built for Sublime Text speed with a native Windows 11 UI inspired by [Vex](https://github.com/Rayzerrek/Vex) and Rex (Superlogical).

## Highlights

- **Native performance-first stack**: Core editor, piece table, multi-cursor engine, incremental syntax lexer, fuzzy matcher, and workspace state in **Zig 0.17.1**; Win32, DirectWrite, D3D12, ConPTY, and native dialogs in **C++23**.
- **GPU-accelerated rendering**: Single D3D12 device and command queue, shared shelf-packed `R8_UNORM` glyph atlas with DirectWrite grayscale gamma blending and OpenType ligatures, and SDF rounded chrome.
- **Native Windows UI & dialogs**: Borderless window with Windows caption gestures and owned Win32 dialogs. Command Palette, Quick Open, Go to Line, and Settings block editor input; floating Find & Replace lets you keep editing.
- **Integrated terminal**: Embedded ConPTY + `libghostty-vt` terminal panes living inside the unified split-pane tree alongside editor panes.
- **Dark and light workspace themes**: Sweep Graphite (dark) and Sweep Paper (light) theme the editor, window chrome, dialogs, and integrated terminal.
- **Syntax highlighting**: Automatic lexical highlighting by file extension, including multiline strings and JSONC block comments. No language server required.
- **Language-aware completion**: Lazy LSP sessions with universal system-wide server discovery for 11 language families (TypeScript/JavaScript, Python, Java, Zig, C/C++, Rust, Go, Lua, JSON, HTML, CSS), snippet expansion, signature help, live diagnostics, hover docs, and Go to Definition. Servers are installed separately.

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
pixi run fmt-check        # Check Zig formatting
pixi run test-core        # Run pure Zig core unit tests
pixi run test             # Run full test suite
pixi run build-release    # Build ReleaseSafe binary
pixi run build-installer  # Build standalone onboarding installer (sweep-setup.exe)
.\app\zig-out\bin\sweep.exe --smoke-test
```

GitHub Actions runs on branch pushes and pull requests. The Windows x64 job uses the committed `pixi.lock`, checks formatting, runs the core and Lua config tests, builds Debug and ReleaseSafe, and runs the headless smoke test against the ReleaseSafe executable. Successful runs publish the executable and bundled runtime dependencies as `sweep-win-x64`.

Launch with a file or workspace directory:

```powershell
.\app\zig-out\bin\sweep.exe C:\path\to\project
.\app\zig-out\bin\sweep.exe app\src\zig\main.zig
```

To detach the workspace, use **×** in the sidebar header or right-click the header and choose **Close Folder**. Open editor tabs, unsaved changes, and running terminal sessions stay open.

## Integrated Terminal

Use the terminal header’s chevron to open a new split with a specific shell. The same picker is available from **Terminal: New Terminal with Profile…** in the Command Palette (`Ctrl+Shift+P`).

**Terminal: Select Default Profile…** saves your choice per Windows user. It applies to new terminals opened with `` Ctrl+` `` or `` Ctrl+Shift+` ``; existing terminals keep their shell.

Click an `http://` or `https://` link in terminal output to open it in your default browser. Sweep recognizes plain URLs and OSC 8 hyperlinks, including links that wrap across rows. Hover to see the destination before opening it.

Sweep detects PowerShell 7, Windows PowerShell, Command Prompt, Git Bash, and WSL (when a default distribution is registered) on first use, then reuses the list until restart. **Automatic** uses the first available profile in that order. If none is available, it uses the first configured custom profile. A saved profile that is no longer listed falls back to **Automatic**.

### Custom profiles

Open **Settings → Terminal → Add Shell Profile**. Enter a name, use **Browse…** to select the executable (or paste its full `.exe` path), and enter any optional Windows command-line arguments. **Add Profile** saves it in `%LOCALAPPDATA%\Sweep\shell-profiles.json` and makes it available in the terminal menu immediately. No `config.lua` or restart is needed.

You can also add `terminal.profiles` to the table returned by `%LOCALAPPDATA%\Sweep\config.lua`. Lua changes are read on restart:

```lua
return {
  terminal = {
    profiles = {
      {
        name = "PowerShell without profile",
        executable = [[C:\Program Files\PowerShell\7\pwsh.exe]],
        args = [[-NoLogo -NoProfile]],
      },
    },
  },
}
```

The terminal menu supports up to 10 custom profiles with unique names across Settings and Lua. Settings profiles take precedence if a later Lua edit introduces a name conflict or exceeds the combined limit. For both sources, quote argument values containing spaces. Use **Terminal: Select Default Profile…** to make a custom profile the default. Sweep remembers it by name, so reordering the list does not change it.

## Workspace Trust

Sweep starts in Restricted Mode for folders you have not approved. This blocks automatic and manual language servers and formatting, even if the tools are installed globally or configured explicitly. Editing, syntax highlighting, Quick Open, plain saves, and terminals you open yourself still work.

In the Command Palette (`Ctrl+Shift+P`), run **Workspace: Trust Folder** to enable external tools for the current folder. Only trust folders whose code and tool configuration you trust: language servers and formatters can run project code. **Workspace: Show Trust Status** reports the effective folder and its status. **Workspace: Revoke Folder Trust** stops language servers and discards any pending formatter output; pending saves can still write the unformatted text.

Approvals are stored per Windows user in `%LOCALAPPDATA%\Sweep\workspace-trust.json` and are separate from `config.lua`. With a folder open, only files inside that exact approved folder can use tools; a junction that resolves outside does not count. With no folder open, a standalone file uses its own parent folder, which must be approved separately if it is not already trusted.

## Format on Save

In a trusted folder, Sweep formats supported files on **Save** and **Save As** using tools already installed. It sends the buffer to the formatter over stdin with the target filename where supported; the formatter is never asked to write the file. A formatting change is a single Undo step.

| Files | Formatters |
| --- | --- |
| JavaScript, TypeScript, and supported web formats | Oxfmt, Biome, Prettier |
| Python | Ruff, Black |
| Zig / ZON | `zig fmt` |
| Go | `gofmt` |
| Rust | `rustfmt` |
| C / C++ / Objective-C | `clang-format` |
| Lua / Luau | StyLua |
| POSIX shell scripts | `shfmt` |
| Java | `google-java-format` native executable |

For web projects, Sweep looks at nearby formatter configs and `package.json` dependencies, then resolves the installed package in `node_modules`, including hoisted monorepo dependencies. It uses `node.exe` to run the package entry point without a shell. For Python it looks in `.venv`, `venv`, Pixi environments and `PATH`; formatter-specific configuration distinguishes Ruff from Black when both are available. Native tools are resolved from Pixi environments or absolute directories on `PATH`. Sweep does not install packages or run project scripts to detect formatters.

If no formatter is available or the web project gives equally strong signals for multiple tools, the file is saved normally. If a formatter fails or times out, Sweep saves the original buffer and shows a warning. Discovery and formatting run in the background for buffers up to 8 MiB; if you change the buffer during formatting, the stale result is discarded. Save again to format the new revision.

## Language Servers

In a trusted folder, Sweep automatically finds and starts an installed language server when a supported file becomes active. Open the project root as a folder so the server can use its build and dependency configuration. Suggestions appear as you type in a themed list beside the caret with vector symbol icons, fuzzy match highlighting, parameter signatures, and documentation flyouts; `Ctrl+Space` is optional. Navigate with `↑`/`↓` or `PageUp`/`PageDown` or the mouse wheel, accept with `Enter`, `Tab` or a click, and dismiss with `Esc`.

Sweep supports LSP snippet tabstops, `completionItem/resolve` (auto-imports and lazy documentation), `textDocument/signatureHelp` (`Ctrl+Shift+Space`), live `textDocument/publishDiagnostics` squiggles (`F8` / `Shift+F8`), `textDocument/hover` (mouse dwell or `Ctrl+K Ctrl+I`), and `textDocument/definition` (`F12` or `Ctrl+Click`).

| Language | Servers on `PATH` / standard installs | Executable override |
| --- | --- | --- |
| TypeScript / JavaScript (including TSX and JSX) | `typescript-language-server`, `vtsls`, `tsgo` (`npm install -g typescript@5.9 typescript-language-server`) | `SWEEP_LSP_TYPESCRIPT` |
| Python (including stubs) | `basedpyright-langserver`, `pyright-langserver`, `ty`, `pylsp`, `jedi-language-server` | `SWEEP_LSP_PYTHON` |
| Java | [`jdtls`](https://github.com/eclipse-jdtls/eclipse.jdt.ls), with the JDK required by your release | `SWEEP_LSP_JAVA` |
| Zig | [`zls`](https://github.com/zigtools/zls), matching your Zig toolchain | `SWEEP_LSP_ZIG` |
| C / C++ | [`clangd`](https://clangd.llvm.org/) (LLVM / Visual Studio / MSYS2) | `SWEEP_LSP_CPP` |
| Rust | `rust-analyzer` (Cargo / Rustup / VS Code storage) | `SWEEP_LSP_RUST` |
| Go | `gopls` (`GOPATH/bin` / `GOBIN`) | `SWEEP_LSP_GO` |
| Lua | `lua-language-server` | `SWEEP_LSP_LUA` |
| JSON / JSONC | `vscode-json-language-server`, `biome` | `SWEEP_LSP_JSON` |
| HTML | `vscode-html-language-server` | `SWEEP_LSP_HTML` |
| CSS / SCSS / LESS | `vscode-css-language-server` | `SWEEP_LSP_CSS` |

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

Create `%LOCALAPPDATA%\Sweep\config.lua` to override defaults (default `tab_size` is `2`, or `4` for Python). The file is read at startup and returns a Lua table; standard libraries and project-local Lua files are not loaded.

```lua
return {
  restore_session = true,
  lsp = { enabled = true, workspace_tools = true },
  editor = {
    theme = "dark", -- "light" selects Sweep Paper
    syntax_highlighting = true,
    font_family = "Cascadia Code",
    editor_font_size = 14,
    tab_size = 2,
    format_on_save = true,
    show_line_numbers = true,
  },
}
```

Set `editor.theme = "light"` and restart Sweep to switch to Sweep Paper. Set `editor.syntax_highlighting = false` for plain editor text without changing terminal colors or language-server features. Unknown file extensions use plain text automatically.

Sweep restores the last workspace folder, tab order, active tab, caret and scroll positions, and editor splits when launched without a file or folder argument. Clean inactive file tabs are read when selected. Terminal processes and terminal-only splits are not restored.

With `restore_session = true`, Sweep checkpoints unsaved named and untitled buffers after a short pause and on normal exit. The session manifest (`session.json`) and plain-text recovery buffers (`recovery-*.txt`) are stored under `%LOCALAPPDATA%\Sweep`. A successful save or explicit discard removes its recovery buffer. If a file changed on disk, Sweep opens the unsaved text as a separate **Recovered** tab and leaves the original alone. File or folder arguments take precedence over the previous layout; any unsaved buffers are still recovered.

Only one running Sweep window owns the session store. Checkpointing a very large changed buffer can briefly pause the editor. Set `restore_session = false` to disable session restore and recovery. If Sweep cannot checkpoint unsaved text on exit, it asks you to save or discard it instead.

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
| `Ctrl+\` | Split Editor Right |
| `Ctrl+Shift+E` | Toggle Pane Zoom |
| `Alt+↑` / `Alt+↓` | Move Line Up / Down |
| `Shift+Alt+↑` / `Shift+Alt+↓` | Copy Line Up / Down |
| `Ctrl+Shift+K` | Delete Line |
| `Ctrl+Shift+Enter` / `Ctrl+Enter` | Insert Line Above / Below |
| `Ctrl+[` / `Ctrl+]` | Outdent / Indent Lines |
| `Ctrl+/` / `Shift+Alt+A` | Toggle Line / Block Comment in supported languages |
| `Ctrl+K Ctrl+C` / `Ctrl+K Ctrl+U` | Add / Remove Line Comment |
| `Ctrl+K Ctrl+X` | Trim Trailing Whitespace |
| `Ctrl+D` / `Ctrl+K Ctrl+D` | Add / Move Last Selection to Next Occurrence |
| `Ctrl+Shift+L` / `Ctrl+F2` | Select All Occurrences of Selection / Current Word |
| `Ctrl+L` / `Ctrl+U` | Select Current Line / Undo Last Cursor Operation |
| `Ctrl+Alt+↑` / `Ctrl+Alt+↓` | Insert Cursor Above / Below |
| `Shift+Alt+I` | Insert a Cursor at the End of Each Selected Line |
| `Ctrl+Shift+Alt+Arrow` / `Ctrl+Shift+Alt+PageUp/PageDown` | Column Selection |
| `Ctrl+Shift+\` | Jump to Matching Bracket |
| `Shift+Alt+F` | Format Document without saving (supported file types and installed formatter) |
| `Alt+Enter` in Find | Select All Find Matches |
| `Ctrl+N` / `Ctrl+O` / `Ctrl+S` / `Ctrl+W` | New / Open / Save / Close Tab |
| `Ctrl+=` / `Ctrl+-` / `Ctrl+0` | Zoom In / Out / Reset |
