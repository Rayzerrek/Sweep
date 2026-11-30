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
