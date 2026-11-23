# Sweep Architecture

Sweep is a native Windows code editor combining Vex's Zig + C++/Win32/D3D12/ConPTY architecture with Rex's modal and workspace UX. The editor runs in one process; language servers run separately.

## Layer Boundaries

```text
Win32 Window + D3D12 / DirectWrite + Native Modals (C++23)
                        ↕  C ABI (sweep_platform.h)
Application Coordinator + Workspace + Editor Core + libghostty-vt (Zig 0.17.1)
```

| Path | Responsibility |
| --- | --- |
| `app/src/zig/editor/` | Piece table (`piece_table.zig`), multi-cursor (`cursor.zig`), transaction undo/redo (`history.zig`), incremental line-state lexer (`syntax.zig`), search (`search.zig`), document editing API (`document.zig`) |
| `app/src/zig/workspace/` | Sublime-style fuzzy scorer (`fuzzy.zig`), Sweep Graphite palette (`theme.zig`), editor/terminal settings & layout metrics (`settings.zig`), command catalog (`commands.zig`), directory tree (`file_tree.zig`), binary split pane tree (`pane_tree.zig`) |
| `app/src/zig/terminal/` | `libghostty-vt` dynamic FFI (`ghostty_api.zig`) and ConPTY session state (`terminal_session.zig`) |
| `app/src/zig/app/` | Unified input routing, GPU workspace painting, sidebar file operations, and modal orchestration (`application.zig`); stable tab strip (`tab_bar.zig`); overlay scrollbars (`scrollbar.zig`); event-driven context menu (`context_menu.zig`) |
| `app/src/zig/app/lsp.zig` + `app/src/windows/platform/windows_lsp.cpp` | Completion-focused LSP client and bounded, asynchronous JSON-RPC transport over child process stdio |
| `app/src/windows/platform/` | C ABI boundary (`sweep_platform.h`), RAII COM helper, Win32 filesystem/clipboard/COM file dialogs, DLL loader (`windows_system.cpp`) |
| `app/src/windows/renderer/` | DirectWrite font metrics & ligatures (`font_manager.cpp`), D3D12 instanced SDF + glyph atlas renderer (`glyph_renderer.cpp`), swapchain & DirectComposition Mica (`windows_renderer.cpp`) |
| `app/src/windows/pty/` | Bundled `conpty.dll` + `OpenConsole.exe` loader (`windows_conpty.cpp`), non-blocking ConPTY pipes & off-thread reaper pool (`windows_pty.cpp`) |
| `app/src/windows/dialogs/` | Owned Win32 modals, floating non-blocking Find/Replace, and tabbed Settings (`windows_dialog.cpp`, `dialog_controls.cpp`, `dialog_paint.cpp`) |
| `app/src/windows/window/` | Borderless 100%-client Mica Win32 frame, Snap Layouts, custom caption buttons, high-DPI, drag-and-drop, and `--smoke-test` harness (`windows_window.cpp`) |
| `app/vendor/` | Prebuilt `ghostty-vt.dll`, `conpty.dll`, and `OpenConsole.exe` |

## Key Performance Design Choices

1. **Zero-copy initial buffer + newline index**: Opening a file keeps one immutable `original` buffer and records newline offsets once, making line range lookups `O(log N)` even on 100k+ line files, while sequential typing coalesces in `O(1)`.
2. **Incremental syntax lexing**: Each line caches only its ending `LexState` (`normal`, `block_comment`, `multiline_string`), propagating lazily across visible lines and stopping on convergence.
3. **Zero-idle CPU/GPU**: Paint runs only on invalidation, PTY output, cursor blink wake (`530 ms`), or active smooth-scroll interpolation (`16 ms` timer).
4. **Non-blocking ConPTY teardown**: Closing a terminal detaches handles onto a background reaper worker so the UI thread never stalls waiting on `ClosePseudoConsole`.
5. **Event-driven chrome**: The tab strip derives hit regions from the same geometry it paints and does not measure labels or animate tab changes. Menus precompute row geometry on open and repaint only when interaction state changes. The workspace retains its pane traversal buffer between frames.
6. **Demand-driven language intelligence**: Servers start on the first completion request, not on editor startup. Dependency indexing stays in the server process. A one-shot debounce coalesces typing; document mutations are batched as incremental edits for servers that support them. Responses from an outdated document revision or caret are discarded. Pipe reads, writes, process launch, and teardown stay off the UI thread.
