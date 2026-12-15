# Sweep App (`app/`)

Native Windows x64 application package for Sweep (Zig 0.17.1 + C++23 / Win32 / D3D12 / ConPTY / `libghostty-vt`).

## Structure

- `build.zig` — Zig build configuration (`sweep.exe`, unit tests, C/C++ platform modules, and runtime DLL installation)
- `src/zig/` — Core editor, workspace, terminal FFI, and application state
- `src/windows/` — Win32 borderless frame, D3D12 + DirectWrite renderer, ConPTY backend, system helpers, and native modals
- `vendor/` — Lua 5.4.8 source, `ghostty-vt.dll` + headers, and Windows `conpty.dll` + `OpenConsole.exe`

## Commands

With Zig 0.17.1 on your `PATH`, run these from `app/`:

```powershell
zig fmt --check build.zig build.zig.zon src tools
zig build test-core
zig build
zig build -Drelease
zig build test
zig build run
```

## Terminal profiles

In **Settings → Terminal**, choose the default shell for new terminals and which profiles appear in the terminal menu. **Auto** picks the first enabled profile. Use **Add Profile…** to register a local `.exe` with optional startup arguments. Hiding a profile does not remove it or affect running terminals.

## Word wrap

**Settings → Word Wrap** works like VS Code's `editor.wordWrap`. Wrapping only changes how lines are displayed; the file is not modified.

- **Off**: lines never wrap.
- **Viewport**: wrap at the window edge (default).
- **Print Width**: wrap at the print width, even when the window is narrower (scroll sideways to see the rest).
- **Bounded**: wrap at the print width or the window edge, whichever is narrower.

`Alt+Z` switches between Off and the last wrap mode. In `config.lua`, set `word_wrap` to `"off"`, `"on"`, `"wordWrapColumn"`, or `"bounded"`; `true` and `false` still work.

## EditorConfig

Sweep reads `.editorconfig` when a document is opened or gets a new path (including Save As). Reopen a file to pick up configuration changes. Sweep looks from the file's directory up to `root = true` or the filesystem root. Closer files and later matching sections take precedence; `unset` falls back to Sweep's normal settings.

- Supports `indent_style` (`space` or `tab`), `indent_size` (1–16 or `tab`), and `tab_width` (1–16). Sweep uses one width: `indent_size` takes precedence for spaces, `tab_width` for tabs. Existing indentation is not rewritten.
- Supports `end_of_line = lf` or `crlf` for new lines and normalizes existing line endings on save, after any formatter runs. `insert_final_newline = true` adds a missing newline; `false` leaves existing newlines alone. Save normalization skips files in large-file mode, leaves empty files empty, and preserves bare CR bytes.
- Supports `trim_trailing_whitespace = true`, which removes trailing spaces and tabs from every line on save.
- Supports `max_line_length` (1–4096 or `off`). It overrides **Settings → Print Width** for that file, which moves the guide and the wrap column; `off` hides the guide and wraps at the window. Sweep does not pass it to formatters.
- Section patterns are case-sensitive and support literal names, `*`, `**`, and byte-wise `?`. Patterns without `/` match the basename at any depth; patterns with `/` match paths relative to the config directory. Character classes, escapes, CR-only line endings, and `charset` are not supported. Config files are UTF-8 (optional BOM) and limited to 64 KiB; patterns are limited to 256 bytes. EditorConfig never launches tools or changes a file's encoding.
