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
| `app/src/zig/editor/` | Piece table (`piece_table.zig`), multi-cursor (`cursor.zig`), transaction undo/redo (`history.zig`), incremental line-state lexer (`syntax.zig`, `syntax/`), lexical auto-edit & smart indent (`auto_edit.zig`, `auto_edit/`), search (`search.zig`), document editing API (`document.zig`, `document/`) |
| `app/src/zig/workspace/` | Sublime-style fuzzy scorer (`fuzzy.zig`), Graphite and Paper palettes (`theme.zig`), editor/terminal settings & layout metrics (`settings.zig`), command catalog (`commands.zig`), directory tree (`file_tree.zig`), binary split pane tree (`pane_tree.zig`) |
| `app/src/zig/terminal/` | `libghostty-vt` dynamic FFI (`ghostty_api.zig`) and ConPTY session state (`terminal_session.zig`) |
| `app/src/zig/app/` | Shared app state (`state.zig`) and coordinator (`application.zig`); startup, workspace, save, and terminal lifecycle (`lifecycle/`); UI layout, dialogs, sidebar, menus, commands, and LSP bridge (`ui/`); GPU workspace rendering (`render/`); keyboard and pointer input (`input/`); motion curves & springs (`motion.zig`); pill tab strip (`tab_bar.zig`); overlay scrollbars (`scrollbar.zig`); origin-scaled context menu (`context_menu.zig`); IntelliSense popovers (`intellisense_ui.zig`); LSP snippet expander (`snippet.zig`) |
| `app/src/zig/app/lsp.zig`, `app/src/zig/app/lsp/` + `app/src/windows/platform/windows_lsp.cpp` | Full LSP client (`types`, `uri`, `json_rpc`, `completion`, `open_doc`, `responses`, session manager) across 12 language families with universal system-wide server discovery and bounded asynchronous JSON-RPC over stdio |
| `app/src/zig/app/formatter.zig`, `format_save.zig` + `app/src/windows/platform/windows_formatter.cpp` | Save-time formatter discovery, background save jobs, and a deadline- and size-bounded Win32 stdio runner |
| `app/src/windows/platform/` | C ABI boundary (`sweep_platform.h`), RAII COM helper, Win32 filesystem/clipboard/COM file dialogs, DLL loader (`windows_system.cpp`) |
| `app/src/windows/renderer/` | DirectWrite font metrics & ligatures (`font_manager.cpp`), D3D12 instanced SDF + glyph atlas renderer (`glyph_renderer.cpp`), swapchain & DirectComposition Mica (`windows_renderer.cpp`) |
| `app/src/windows/pty/` | Bundled `conpty.dll` + `OpenConsole.exe` loader (`windows_conpty.cpp`), background shell launch, ConPTY I/O and resizing, and bounded off-thread teardown (`windows_pty.cpp`) |
| `app/src/windows/dialogs/` | Owned Win32 modals, floating non-blocking Find/Replace, and tabbed Settings (`windows_dialog.cpp`, `dialog_controls.cpp`, `dialog_paint.cpp`) |
| `app/src/windows/window/` | Borderless 100%-client Mica Win32 frame, Snap Layouts, custom caption buttons, high-DPI, drag-and-drop, and `--smoke-test` harness (`windows_window.cpp`) |
| `app/vendor/` | Prebuilt `ghostty-vt.dll`, `conpty.dll`, and `OpenConsole.exe` |

## Svelte

Sweep highlights `.svelte` markup, template expressions, and embedded JS/TS and CSS without a language server. For completions, diagnostics and navigation, install `svelte-language-server` as a project dev dependency or put its `svelteserver` executable on `PATH`. Sweep launches it only for trusted workspaces, using the same asynchronous LSP transport as other languages.

## Key Performance Design Choices

1. **Owned initial buffer + bounded newline index**: The editor adopts the disk read buffer as immutable `original`, without copying it. Normal files use 32-bit newline offsets; dense files switch to cumulative counts every 512 bytes to bound index memory. Line lookups use binary search plus at most one block scan per original-buffer query.
2. **Incremental syntax lexing**: The document allocates end-state storage only for the lexed prefix, recomputing from the earliest edited line when needed. Large-file mode skips syntax lexing, LSP and formatters. Visible lines normally produce tokens and update state in one pass using reusable token storage. The lexer borrows contiguous text from the piece table, skips off-screen scans for languages without multiline state, and avoids token classification when only the next line's state is needed. Theme palettes are derived at compile time.
3. **Zero-idle CPU/GPU**: Paint runs only on invalidation, PTY output, cursor blink wake (`530 ms`), or active QPC-paced D3D12 VSync animations; idle windows consume zero frame ticks.
4. **Non-blocking ConPTY & batched grid rendering**: Set up each session at its actual pane size. The window thread runs libghostty-vt and feeds its VT replies (including the startup device-attributes response) back through the input queue. ConPTY and shell creation, pipe I/O, coalesced platform resizes, and teardown run off the window thread. `render/terminal.zig` merges contiguous cell backgrounds and same-style runs into single draw calls.
5. **Event-driven chrome**: Menus and completion popovers precompute bounds and animate via GPU transform offsets; sidebar and tab reorder animations use critically-damped `Spring1D` solvers gated by `sweep_animations_enabled()`.
6. **Demand-driven language intelligence**: The first active file starts its workspace's language server; unused languages launch nothing. Activation is deferred out of paint. A one-shot debounce coalesces typing, document mutations are batched for servers that support incremental sync, and outdated responses are discarded. Pipe reads, writes, process launch, and teardown stay off the UI thread.
7. **Snapshot-based format on save**: Each document has at most one worker. Resolution and subprocess I/O stay off the window thread; a posted completion commits only the requested path and revision. The editor keeps shared prefix/suffix bytes in the piece table, records formatting in one undo group, and writes the same bytes it exposes to LSP.
8. **Editable first frame**: The real editor paints through software Direct2D while a worker prepares the D3D12 device and command queue. The GPU libraries are resolved when preparing the accelerated backend, rather than imported at process startup. The window thread attaches the prepared device, keeps the software surface until a successful GPU frame, and enables DirectComposition without replacing the HWND or editor state. The headless smoke test still initializes D3D12 synchronously.
9. **Viewport-bounded highlights and tree painting**: Editor panes binary-search to the first search match on each visible line and ignore matches beyond its rendered text. The sidebar starts painting at the first potentially visible row, even when scrolled deep into a large tree.
10. **On-demand terminal link detection**: The terminal snapshot retains soft-wrap and OSC 8 flags. Hover resolves the pointed-to URL without scanning the whole viewport on repaint; press and release must match the same viewport revision and link range.
11. **Deferred, event-driven workspace index**: Startup waits for the document it is about to display, not a recursive directory walk. An overlapped `ReadDirectoryChangesW` watch batches structural changes and filters ignored subtrees before waking the window. Automatic and manual refreshes share one background scan per workspace, with at most one follow-up queued. The window installs changed snapshots without losing folder expansion, selection, or the Quick Open query. Closing or replacing the workspace cancels the watch and index without joining a directory I/O call.
12. **Lazy session restore & crash-safe hot exit**: An exclusive per-user lock (`session.lock`) gates session ownership so multiple windows do not overwrite each other. Clean inactive tabs are loaded on first selection; split editor layouts serialize in postorder without terminal subtrees. Dirty named and untitled buffers checkpoint into `recovery-*.txt` before atomically replacing `session.json`, deleting obsolete snapshots only after the new manifest is durable. On restore, a BLAKE3 disk baseline detaches externally modified files into a separate **Recovered** tab. Orphan recovery files are pruned after the first successful checkpoint, not on the first-paint path.
13. **Deferred settings I/O**: Saved shell profiles and workspace trust are loaded on first use, rather than before the first editor frame.
14. **Bounded Quick Open ranking**: An empty query takes the first page directly from the workspace index. For a non-empty query, a fixed-size heap keeps the best 128 matches without allocating a result list for all matching files. Scoring reuses the basename already stored in the index and preserves file order for equal scores.
15. **Revision-keyed Find results**: Repeating the same search on the same document revision and options reuses matches, including empty results, and reselects the active match from the current caret position. An edit, query or option change, or clearing highlights invalidates the previous search.
