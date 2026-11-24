#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SweepSetupState {
    bool is_installed;
    bool opt_start_menu;
    bool opt_desktop_shortcut;
    bool opt_add_to_path;
    bool launch_after_install;
    uint32_t theme_choice; // 0 = dark (Sweep Graphite), 1 = light (Sweep Paper)
    wchar_t installed_version[64];
    wchar_t current_version[64];
    wchar_t install_path[512];
} SweepSetupState;

typedef void (*SweepSetupProgressFn)(void* ctx, float progress, const wchar_t* status_text);

// Zig payload / pure-logic functions exported to C++ setup UI.
size_t sweep_setup_current_version_utf8(uint8_t* out_buf, size_t cap);
bool sweep_setup_extract_payload(
    const wchar_t* install_dir_utf16,
    size_t install_dir_len,
    uint64_t* out_total_bytes,
    SweepSetupProgressFn progress_fn,
    void* progress_ctx
);
size_t sweep_setup_update_path_string(
    const wchar_t* existing_path,
    size_t existing_len,
    const wchar_t* install_dir,
    size_t install_dir_len,
    bool should_add,
    wchar_t* out_buf,
    size_t out_cap
);
size_t sweep_setup_default_config_lua(uint32_t theme_choice, uint8_t* out_buf, size_t cap);

#ifdef __cplusplus
}
#endif
