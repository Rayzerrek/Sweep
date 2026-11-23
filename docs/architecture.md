# Sweep Architecture

Sweep is a single-process native Windows code editor combining Vex's Zig + C++/Win32/D3D12/ConPTY architecture with Rex's crisp modal and workspace UX.

## Layer Boundaries

```text
Win32 Window + D3D12 / DirectWrite + Native Modals (C++23)
                        ↕  C ABI (sweep_platform.h)
Application Coordinator + Workspace + Editor Core + libghostty-vt (Zig 0.17.1)
```

| Path | Responsibility |
| --- | --- |
| `src/zig/editor/` | Piece table (`piece_table.zig`), multi-cursor (`cursor.zig`), transaction undo/redo (`history.zig`), incremental line-state lexer (`syntax.zig`), search (`search.zig`), document editing API (`document.zig`) |
| `src/zig/workspace/` | Sublime-style fuzzy scorer (`fuzzy.zig`), 12 Vex palettes (`theme.zig`), settings & density metrics (`settings.zig`), command catalog (`commands.zig`), directory tree (`file_tree.zig`), binary split pane tree (`pane_tree.zig`) |
| `src/zig/terminal/` | `libghostty-vt` dynamic FFI (`ghostty_api.zig`) and ConPTY session state (`terminal_session.zig`) |
| `src/zig/app/` | Unified input routing, GPU workspace painting, modal orchestration (`application.zig`) |
| `src/windows/platform/` | C ABI boundary (`sweep_platform.h`), RAII COM helper, Win32 filesystem/clipboard/COM file dialogs, DLL loader (`windows_system.cpp`) |
| `src/windows/renderer/` | DirectWrite font metrics & ligatures (`font_manager.cpp`), D3D12 instanced SDF + glyph atlas renderer (`glyph_renderer.cpp`), swapchain & DirectComposition Mica (`windows_renderer.cpp`) |
| `src/windows/pty/` | Bundled `conpty.dll` + `OpenConsole.exe` loader (`windows_conpty.cpp`), non-blocking ConPTY pipes & off-thread reaper pool (`windows_pty.cpp`) |
| `src/windows/dialogs/` | Owned Win32 modals, floating non-blocking Find/Replace, Theme Studio grid, and tabbed Settings (`windows_dialog.cpp`, `dialog_controls.cpp`, `dialog_paint.cpp`) |
| `src/windows/window/` | Borderless Mica Win32 frame, Aero Snap, custom caption buttons, high-DPI, drag-and-drop, and `--smoke-test` harness (`windows_window.cpp`) |

## Key Performance Design Choices

1. **Zero-copy initial buffer + newline index**: Opening a file keeps one immutable `original` buffer and records newline offsets once, making line range lookups `O(log N)` even on 100k+ line files, while sequential typing coalesces in `O(1)`.
2. **Incremental syntax lexing**: Each line caches only its ending `LexState` (`normal`, `block_comment`, `multiline_string`), propagating lazily across visible lines and stopping on convergence.
3. **Zero-idle CPU/GPU**: Paint runs only on invalidation, PTY output, cursor blink wake (`530 ms`), or active smooth-scroll interpolation (`16 ms` timer).
4. **Non-blocking ConPTY teardown**: Closing a terminal detaches handles onto a background reaper worker so the UI thread never stalls waiting on `ClosePseudoConsole`.
