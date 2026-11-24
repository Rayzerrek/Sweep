#pragma once

#include "setup_platform.h"
#include <windows.h>

namespace sweep::setup {

enum class LaunchMode {
    Normal,
    Modify,
    Uninstall,
    SmokeTest,
};

LaunchMode parseLaunchMode();
void loadInitialState(SweepSetupState& state);
bool userConfigExists();
bool isSweepProcessRunning(const wchar_t* install_dir);
bool closeRunningSweep(const wchar_t* install_dir);
bool browseInstallFolder(HWND owner, wchar_t* out_path, size_t cap);
bool validateInstallPath(const wchar_t* path, wchar_t* err_buf, size_t err_cap);
bool performInstallOrModify(
    const SweepSetupState& state,
    const wchar_t* previous_install_dir,
    bool apply_onboarding_theme,
    SweepSetupProgressFn progress_fn,
    void* progress_ctx,
    wchar_t* err_buf,
    size_t err_cap
);
bool performUninstall(
    const wchar_t* install_dir,
    SweepSetupProgressFn progress_fn,
    void* progress_ctx,
    bool* out_schedule_self_delete,
    wchar_t* err_buf,
    size_t err_cap
);
void scheduleSelfDelete(const wchar_t* install_dir);
bool launchSweepApp(const wchar_t* install_dir);

} // namespace sweep::setup
