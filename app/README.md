# Sweep app

This directory contains the native Windows x64 application package for Sweep. It uses Zig 0.17.1, C++23, Win32, Direct3D 12, ConPTY, and `libghostty-vt`.

## Structure

- `build.zig` configures the Zig build for `sweep.exe`, unit tests, C and C++ platform modules, and runtime DLL installation.
- `src/zig/` contains the core editor, workspace logic, terminal FFI, and application state.
- `src/windows/` contains the Win32 borderless frame, the Direct3D 12 and DirectWrite renderer, the ConPTY backend, system helpers, and native modals.
- `vendor/` holds the Lua 5.4.8 source, `ghostty-vt.dll` with its headers, and Windows `conpty.dll` with `OpenConsole.exe`.

## Commands

With Zig 0.17.1 on your `PATH`, run these commands from `app/`:

```powershell
zig fmt --check build.zig build.zig.zon src tools
zig build test-core
zig build
zig build -Drelease
zig build test
zig build run
```

## Terminal profiles

In Settings, open Terminal to choose the default shell for new terminals and select which profiles appear in the terminal menu. "Auto" picks the first enabled profile. Use "Add Profile..." to register a local `.exe` with optional startup arguments. Hiding a profile does not remove it or affect running terminals.

## Window backdrop

In Settings, open Window Backdrop to choose Off, Mica, Mica Alt as the default, or Acrylic on Windows 11. Windows 10 and unsupported configurations fall back to an opaque window frame. In `config.lua`, set `backdrop` to `"off"`, `"mica"`, `"mica_alt"`, or `"acrylic"`. The legacy `transparent_background` boolean still works.

## Word wrap

In Settings, Word Wrap wraps long lines at word, code, and path boundaries with hanging continuation indentation. Wrapping changes only how lines appear on screen. Sweep does not modify the file.

Press `Alt+Z` to toggle word wrap. In `config.lua`, set `word_wrap` to `true` or `false`. Legacy string values `"off"`, `"on"`, `"wordWrapColumn"`, and `"bounded"` still work.

## EditorConfig

Sweep reads `.editorconfig` when you open a document or give it a new path, including with Save As. Reopen a file to pick up configuration changes. Sweep searches from the file's directory up to `root = true` or the filesystem root. Closer files and later matching sections take precedence, and `unset` falls back to Sweep's normal settings.

- `indent_style` accepts `space` or `tab`, `indent_size` accepts 1 to 16 or `tab`, and `tab_width` accepts 1 to 16. Sweep uses one width, so `indent_size` takes precedence for spaces and `tab_width` takes precedence for tabs. Sweep does not rewrite existing indentation.
- `end_of_line` accepts `lf` or `crlf` for new lines and normalizes existing line endings on save after any formatter runs. Setting `insert_final_newline = true` adds a missing trailing newline, and `false` leaves existing newlines unchanged. Save normalization skips files in large-file mode, leaves empty files empty, and preserves bare CR bytes.
- Setting `trim_trailing_whitespace = true` removes trailing spaces and tabs from every line on save.
- `max_line_length` accepts 1 to 4096 or `off`. Sweep parses this value from `.editorconfig` and stores it in the document options.
- Section patterns are case-sensitive and support literal names, `*`, `**`, and byte-wise `?`. Patterns without `/` match the basename at any depth, and patterns with `/` match paths relative to the config directory. Sweep does not support character classes, escapes, CR-only line endings, or `charset`. Config files must use UTF-8 with an optional BOM and stay within 64 KiB, and patterns stay within 256 bytes. EditorConfig never launches tools or changes a file's encoding.
