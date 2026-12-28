#ifndef SWEEP_PLATFORM_H
#define SWEEP_PLATFORM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SweepPty SweepPty;
typedef struct SweepLsp SweepLsp;

typedef struct {
    float x;
    float y;
    float width;
    float height;
} SweepRect;

typedef struct {
    uint32_t window_bg;
    uint32_t titlebar_bg;
    uint32_t sidebar_bg;
    uint32_t border;
    uint32_t pane_bg;
    uint32_t pane_header_bg;
    uint32_t active_tab_bg;
    uint32_t active_tab_border;
    uint32_t inactive_tab_hover_bg;
    uint32_t text_primary;
    uint32_t text_muted;
    uint32_t accent;
    bool is_dark;
} SweepChromePalette;

typedef struct {
    const uint8_t* bytes;
    size_t length;
} SweepText;

typedef struct {
    uint32_t value;
    SweepText label;
    SweepText detail;
} SweepDialogItem;

typedef enum {
    SWEEP_BACKDROP_OFF = 0,
    SWEEP_BACKDROP_MICA = 1,
    SWEEP_BACKDROP_MICA_ALT = 2,
    SWEEP_BACKDROP_ACRYLIC = 3
} SweepBackdropMode;

typedef struct {
    uint32_t editor_font_size;
    uint32_t terminal_font_size;
    uint32_t tab_size;
    bool insert_spaces;
    bool word_wrap;
    bool show_line_numbers;
    bool highlight_active_line;
    bool cursor_blink;
    uint32_t theme_mode; // 0 = dark, 1 = light, 2 = auto (system)
    uint32_t backdrop_mode; // SweepBackdropMode
    uint8_t font_family[128];
} SweepUserSettings;

typedef enum {
    SWEEP_DIALOG_COMMAND_PALETTE = 1,
    SWEEP_DIALOG_QUICK_OPEN = 2,
    SWEEP_DIALOG_QUICK_INPUT = 3,
    SWEEP_DIALOG_FIND_REPLACE = 4,
    SWEEP_DIALOG_SETTINGS = 6,
    SWEEP_DIALOG_CONFIRM_CLOSE = 7,
    SWEEP_DIALOG_WORKSPACE_TRUST = 8,
    SWEEP_DIALOG_CONFIRM_DELETE = 9,
    SWEEP_DIALOG_PROJECT_SEARCH = 10
} SweepDialogKind;

typedef enum {
    SWEEP_DIALOG_EV_CANCEL = 0,
    SWEEP_DIALOG_EV_CHOOSE = 1,
    SWEEP_DIALOG_EV_QUERY = 3,
    SWEEP_DIALOG_EV_SETTINGS = 4,
    SWEEP_DIALOG_EV_FIND_NEXT = 5,
    SWEEP_DIALOG_EV_FIND_PREV = 6,
    SWEEP_DIALOG_EV_REPLACE = 7,
    SWEEP_DIALOG_EV_REPLACE_ALL = 8,
    SWEEP_DIALOG_EV_FIND_OPTIONS = 9,
    SWEEP_DIALOG_EV_SAVE_CLOSE = 10,
    SWEEP_DIALOG_EV_DISCARD_CLOSE = 11,
    SWEEP_DIALOG_EV_FIND_SELECT_ALL = 12,
    SWEEP_DIALOG_EV_TRUST_FOLDER = 13
} SweepDialogEvent;

typedef struct {
    uint32_t kind;
    uint32_t selected;
    SweepText title;
    SweepText description; // Canonical folder path for SWEEP_DIALOG_WORKSPACE_TRUST.
    SweepText initial_query;
    SweepText replace_text;
    const SweepDialogItem* items;
    size_t item_count;
    SweepUserSettings settings;
    SweepChromePalette palette;
    bool find_replace_mode;
    bool find_case_sensitive;
    bool find_whole_word;
    uint32_t match_current;
    uint32_t match_total;
} SweepDialogRequest;

typedef enum {
    SWEEP_NOTICE_INFO = 0,
    SWEEP_NOTICE_SUCCESS = 1,
    SWEEP_NOTICE_WARNING = 2,
    SWEEP_NOTICE_ERROR = 3
} SweepNoticeKind;

typedef enum {
    SWEEP_CURSOR_ARROW = 0,
    SWEEP_CURSOR_IBEAM = 1,
    SWEEP_CURSOR_HAND = 2,
    SWEEP_CURSOR_SIZE_WE = 3,
    SWEEP_CURSOR_SIZE_NS = 4
} SweepCursorKind;

typedef enum {
    SWEEP_MOD_SHIFT = 1 << 0,
    SWEEP_MOD_CTRL = 1 << 1,
    SWEEP_MOD_ALT = 1 << 2
} SweepModifiers;

#define SWEEP_SETTINGS_SHELL_COUNT 15

typedef struct {
    SweepText label;
    bool enabled;
} SweepShellOption;

typedef bool (*SweepWorkspacePathFilter)(const uint16_t* relative_path, size_t len);
typedef uint64_t (*SweepFileNameMask)(const uint16_t* name, size_t len);

typedef struct {
    void* context;
    void (*resize)(void* ctx, float width, float height, float dpi, float code_cell_w, float code_cell_h, float term_cell_w, float term_cell_h);
    void (*paint)(void* ctx);
    bool (*key)(void* ctx, uint32_t vk, uint32_t scancode, uint32_t mods, bool down);
    void (*text)(void* ctx, const uint8_t* utf8, size_t len);
    void (*paste)(void* ctx, const uint8_t* utf8, size_t len);
    void (*scroll)(void* ctx, int32_t delta_y, int32_t delta_x, float x, float y, uint32_t mods);
    void (*mouse_button)(void* ctx, uint32_t button, bool down, uint32_t clicks, float x, float y, uint32_t mods);
    uint32_t (*mouse_move)(void* ctx, float x, float y, uint32_t mods);
    void (*cancel_input)(void* ctx);
    void (*drop_file)(void* ctx, const uint8_t* path_utf8, size_t len);
    void (*pty_output)(void* ctx, uint32_t token, const uint8_t* bytes, size_t len);
    void (*pty_started)(void* ctx, uint32_t token, uint32_t error_code);
    void (*pty_exited)(void* ctx, uint32_t token, uint32_t exit_code);
    void (*tick)(void* ctx);
    void (*cursor_wake)(void* ctx);
    void (*session_wake)(void* ctx);
    bool (*close_requested)(void* ctx);
    void (*dialog_event)(void* ctx, uint32_t ev, uint32_t value, const uint8_t* text, size_t len, const uint8_t* text2, size_t len2, SweepUserSettings settings);
    const char* (*settings_add_shell)(void* ctx, SweepText name, SweepText executable, SweepText args);
    // Option text is borrowed. Choice 0 is Auto; other choices are one-based option indices.
    size_t (*settings_shells)(void* ctx, SweepShellOption options[SWEEP_SETTINGS_SHELL_COUNT], uint32_t* preferred);
    const char* (*settings_set_default_shell)(void* ctx, uint32_t choice);
    const char* (*settings_toggle_shell)(void* ctx, uint32_t choice);
    // Runs on the window thread. bytes is borrowed; NULL means launch failure or exit.
    void (*lsp_message)(void* ctx, uint32_t token, const uint8_t* bytes, size_t len);
    void (*lsp_wake)(void* ctx);
    void (*formatter_done)(void* ctx, void* job);
    // Optional; joins workspace loading before the first App callback.
    bool (*await_startup_state)(void* ctx);
    void (*workspace_index_wake)(void* ctx);
    void (*project_search_done)(void* ctx);
    // Called when the watcher arms, batches a change, or fails to arm (rescan = false).
    void (*workspace_changed)(void* ctx, bool rescan);
    void (*workspace_trust_prompt)(void* ctx);
    // Called on the window thread when Windows theme or accent color changes.
    void (*system_theme_changed)(void* ctx);
    void (*files_changed)(void* ctx, size_t watch_id, uint64_t name_mask);
    void (*file_reload_done)(void* ctx);
    void (*window_activated)(void* ctx);
    bool (*smoke_test_file_changes)(void* ctx, const uint8_t* path, size_t len);
} SweepWindowCallbacks;

typedef struct {
    uint8_t* name;
    size_t name_len;
    bool is_dir;
} SweepDirEntry;

// Window & renderer lifecycle
int sweep_window_run(SweepWindowCallbacks callbacks, bool smoke_test);
void sweep_window_smoke_pump(void);
void sweep_window_invalidate(void);
void sweep_window_request_animation_frame(void);
void sweep_window_close(void);
bool sweep_window_post_workspace_trust_prompt(void);
void sweep_window_set_title(const uint8_t* utf8, size_t len);
void sweep_window_set_chrome_palette(SweepChromePalette palette);
void sweep_window_set_fonts(const uint8_t* family_utf8, size_t len, float editor_size, float terminal_size, float* out_ed_w, float* out_ed_h, float* out_term_w, float* out_term_h);
void sweep_window_schedule_cursor_wake(uint32_t delay_ms);
void sweep_window_schedule_lsp_wake(uint32_t delay_ms);
void sweep_window_schedule_session_wake(uint32_t delay_ms);
void sweep_window_schedule_workspace_index_wake(bool pending);
bool sweep_window_watch_workspace(const uint8_t* path, size_t len, SweepWorkspacePathFilter filter);
void* sweep_window_watch_open_files(const uint8_t* dir, size_t len, size_t id, SweepFileNameMask name_mask);
void sweep_window_stop_open_file_watch(void* stop);
void sweep_window_post_file_reload_done(void* target);
void* sweep_window_workspace_index_target(void);
void sweep_window_post_workspace_index_done(void* target);
void* sweep_window_project_search_target(void);
void sweep_window_post_project_search_done(void* target);
void* sweep_window_formatter_target(void);
void sweep_window_post_formatter_done(void* target, void* job);
void sweep_window_toast(uint32_t kind, const uint8_t* title, size_t title_len, const uint8_t* msg, size_t msg_len);
void sweep_window_tool_status(SweepText report);
void sweep_window_set_caption_drag_region(float left_drag_end_x_dip, float drag_start_x_dip, float right_reserved_dip, float titlebar_height_dip);
void sweep_window_set_backdrop_mode(uint32_t mode);
uint32_t sweep_window_backdrop_mode(void);
bool sweep_window_has_backdrop(void);
bool sweep_window_is_active(void);
void sweep_window_set_mouse_hide_while_typing(bool enabled);
bool sweep_animations_enabled(void);

// Immediate GPU drawing during paint callback
void sweep_draw_rect(float x, float y, float w, float h, uint32_t rgb, uint8_t alpha);
void sweep_draw_rounded_rect(float x, float y, float w, float h, float radius, float stroke, uint32_t rgb, uint8_t alpha);
void sweep_draw_rounded_gradient(float x, float y, float w, float h, float radius, uint32_t top_rgb, uint32_t bot_rgb, uint8_t alpha);
void sweep_draw_line(float x1, float y1, float x2, float y2, float stroke, bool round_caps, uint32_t rgb, uint8_t alpha);
void sweep_draw_ellipse(float cx, float cy, float rx, float ry, float stroke, uint32_t rgb, uint8_t alpha);
bool sweep_draw_file_icon(float x, float y, const uint8_t* utf8, size_t len, uint32_t rgb);
void sweep_draw_text_ui(float x, float y, float max_w, float h, const uint8_t* utf8, size_t len, uint32_t style_flags, uint32_t rgb, uint8_t alpha);
float sweep_measure_text_ui(const uint8_t* utf8, size_t len, uint32_t style_flags);
void sweep_draw_text_code(float x, float y, float max_w, float h, const uint8_t* utf8, size_t len, uint32_t style_flags, uint32_t rgb, uint8_t alpha, bool use_terminal_font);
void sweep_push_clip(float x, float y, float w, float h);
void sweep_pop_clip(void);
void sweep_set_draw_opacity(float opacity);

// Native Win32 modals & COM file pickers
int sweep_dialog_open(SweepDialogRequest request);
void sweep_dialog_update_items(const SweepDialogItem* items, size_t count, uint32_t selected);
void sweep_dialog_update_match_status(uint32_t current, uint32_t total);
void sweep_dialog_update_project_search_status(SweepText status);
bool sweep_dialog_smoke_type_query(SweepText query);
void sweep_dialog_set_palette(SweepChromePalette palette);
void sweep_dialog_close(void);
int sweep_theme_preference(void);
bool sweep_set_theme_preference(int32_t mode);
bool sweep_system_uses_dark_theme(void);
bool sweep_open_file_dialog(uint8_t* out_utf8, size_t capacity, size_t* out_len);
bool sweep_open_folder_dialog(uint8_t* out_utf8, size_t capacity, size_t* out_len);
bool sweep_save_file_dialog(const uint8_t* default_name, size_t default_len, uint8_t* out_utf8, size_t capacity, size_t* out_len);

// System, clipboard, filesystem, args, and libghostty-vt loader
void* sweep_terminal_symbol(const char* name);
uint64_t sweep_tick_ms(void);
double sweep_time_ms(void);
bool sweep_clipboard_read(uint8_t** out_utf8, size_t* out_len);
void sweep_clipboard_free(uint8_t* ptr);
bool sweep_clipboard_write(const uint8_t* utf8, size_t len);
void sweep_window_paste_clipboard(void);

enum SweepFileReadResult { SWEEP_FILE_READ_FAILED, SWEEP_FILE_READ_OK, SWEEP_FILE_TOO_LARGE, SWEEP_FILE_CONTAINS_NUL };
int sweep_read_file(const uint8_t* path_utf8, size_t path_len, bool text_only, bool stable, uint8_t** out_bytes, size_t* out_len);
void sweep_free_buffer(uint8_t* ptr);
bool sweep_write_file(const uint8_t* path_utf8, size_t path_len, const uint8_t* bytes, size_t len);

// Direct process launch. On success stdout is owned by the caller (sweep_free_buffer).
// Returns 1 for process/IO failure, 2 for timeout, 3 for oversized stdout.
typedef bool (*SweepFormatterAuthorize)(void* context);
int sweep_formatter_run(const char* const* argv, size_t argc, const char* cwd,
                        const uint8_t* input, size_t input_len, uint8_t** output, size_t* output_len,
                        SweepFormatterAuthorize authorize, void* context);
// Per-user Lua configuration; read returns 1 (free with sweep_free_buffer), 0 if absent, or -1 on failure.
#define SWEEP_CONFIG_MAX_BYTES (64 * 1024)
int sweep_read_config(uint8_t** out_bytes, size_t* out_len);
// Writes the UTF-8 config path, creating an empty file if absent.
bool sweep_config_path(uint8_t* out_utf8, size_t capacity, size_t* out_len);
// Per-user session storage; read returns 1 (free with sweep_free_buffer), 0 if absent, or -1 on failure.
#define SWEEP_SESSION_MAX_BYTES (1024 * 1024)
int sweep_read_session(uint8_t** out_bytes, size_t* out_len);
bool sweep_write_session(const uint8_t* bytes, size_t len);
// Exclusive per-user checkpoint ownership, released by closing the handle.
void* sweep_lock_session(void);
void sweep_unlock_session(void* lock);
#define SWEEP_RECOVERY_KEY_BYTES 32
#define SWEEP_RECOVERY_MAX_BYTES (256 * 1024 * 1024)
int sweep_read_recovery(const uint8_t* key, uint8_t** out_bytes, size_t* out_len);
bool sweep_write_recovery(const uint8_t* bytes, size_t len, uint8_t* out_key);
void sweep_remove_recovery(const uint8_t* key);
void sweep_prune_recovery(const uint8_t* keys, size_t count);
// Per-user external tool approvals, independent of workspace files and Lua configuration.
#define SWEEP_WORKSPACE_TRUST_MAX_BYTES (1024 * 1024)
#define SWEEP_WORKSPACE_TRUST_PATH_BYTES 4096
int sweep_read_workspace_trust(uint8_t** out_bytes, size_t* out_len);
bool sweep_write_workspace_trust(const uint8_t* bytes, size_t len);
// Final path: 1 if resolved, 2 if the file leaf truly does not exist, 0 otherwise.
int sweep_final_path(const uint8_t* path_utf8, size_t path_len, bool directory,
                     uint8_t* out_utf8, size_t cap, size_t* out_len);
// Per-user shell profiles, independent of Lua configuration and session restore.
#define SWEEP_SHELL_PROFILES_MAX_BYTES (512 * 1024)
int sweep_read_shell_profiles(uint8_t** out_bytes, size_t* out_len);
bool sweep_write_shell_profiles(const uint8_t* bytes, size_t len);
typedef enum {
    SWEEP_PATH_MISSING,
    SWEEP_PATH_FILE,
    SWEEP_PATH_DIRECTORY
} SweepPathKind;
SweepPathKind sweep_path_kind(const uint8_t* path_utf8, size_t path_len);
bool sweep_path_is_dir(const uint8_t* path_utf8, size_t path_len);
bool sweep_path_exists(const uint8_t* path_utf8, size_t path_len);
bool sweep_create_file(const uint8_t* path_utf8, size_t path_len);
bool sweep_create_dir(const uint8_t* path_utf8, size_t path_len, bool exclusive);
bool sweep_rename_path(const uint8_t* old_utf8, size_t old_len, const uint8_t* new_utf8, size_t new_len);
bool sweep_delete_path(const uint8_t* path_utf8, size_t path_len);
bool sweep_restore_deleted_path(const uint8_t* path_utf8, size_t path_len);
bool sweep_reveal_in_explorer(const uint8_t* path_utf8, size_t path_len);
bool sweep_open_web_url(const uint8_t* url_utf8, size_t len);
bool sweep_list_dir(const uint8_t* dir_utf8, size_t dir_len, SweepDirEntry** out_entries, size_t* out_count);
void sweep_free_dir_entries(SweepDirEntry* entries, size_t count);
bool sweep_current_dir(uint8_t* out_utf8, size_t cap, size_t* out_len);
size_t sweep_get_args_count(void);
bool sweep_get_arg(size_t index, uint8_t* out_utf8, size_t cap, size_t* out_len);
// Stable profile IDs (also stored in the per-user default preference).
enum {
    SWEEP_SHELL_AUTO = 0,
    SWEEP_SHELL_PWSH = 1,
    SWEEP_SHELL_WINDOWS_POWERSHELL = 2,
    SWEEP_SHELL_CMD = 3,
    SWEEP_SHELL_GIT_BASH = 4,
    SWEEP_SHELL_WSL = 5,
    SWEEP_SHELL_COUNT,
};
// Window-thread only. Detection is lazy and cached for the life of the app.
uint32_t sweep_shell_profiles(void);
bool sweep_shell_available(uint32_t profile);
#define SWEEP_SHELL_NAME_BYTES 128
#define SWEEP_SHELL_COMMAND_PART_BYTES 4095
uint32_t sweep_shell_default(uint8_t* custom_name, size_t* custom_len);
bool sweep_shell_set_default(uint32_t profile, SweepText custom_name);

// ConPTY integrated terminal backend
// Queues a launch on a worker. The window receives pty_started with zero on success.
int sweep_pty_open(uint32_t token, uint16_t cols, uint16_t rows, uint32_t profile,
                   SweepText custom_executable, SweepText custom_args,
                   const uint8_t* cwd_utf8, size_t cwd_len, SweepPty** out_pty);
int sweep_pty_write(SweepPty* pty, const uint8_t* bytes, size_t len);
bool sweep_pty_resize(SweepPty* pty, uint16_t cols, uint16_t rows);
void sweep_pty_close(SweepPty* pty);
void sweep_pty_drain_closed(void);

// Language servers (0 TS/JS, 1 Python, 2 Java, 3 Zig, 4 C/C++, 5 Rust, 6 Go, 7 Lua, 8 JSON, 9 HTML, 10 CSS).
// Window-thread calls. Launch and stop are asynchronous; stop consumes the handle.
SweepLsp* sweep_lsp_start(uint32_t kind, uint32_t token, const uint8_t* root, size_t root_len, bool workspace_tools,
    const uint8_t* search_paths, size_t search_paths_len);
// Copies one UTF-8 JSON payload (up to 8 MiB); returns false if the queue is full or closed.
bool sweep_lsp_send(SweepLsp* server, const uint8_t* json, size_t len);
size_t sweep_lsp_server_name(SweepLsp* server, uint8_t* out_utf8, size_t cap);
size_t sweep_lsp_server_path(SweepLsp* server, uint8_t* out_utf8, size_t cap);
void sweep_lsp_stop(SweepLsp* server);

#ifdef __cplusplus
}
#endif

#endif
