#include "setup_win32.h"
#include "../windows/platform/windows_com.h"
#include <shlobj.h>
#include <shobjidl.h>
#include <shellapi.h>
#include <stdio.h>
#include <wchar.h>

namespace sweep::setup {

namespace {

constexpr wchar_t kUninstallKey[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\Sweep";
constexpr wchar_t kAppPathsKey[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\sweep.exe";
constexpr wchar_t kEnvKey[] = L"Environment";

constexpr const wchar_t* kPayloadFiles[] = {
    L"sweep.exe",
    L"ghostty-vt.dll",
    L"conpty.dll",
    L"OpenConsole.exe",
    L"THIRD-PARTY-NOTICES.md",
};

void setError(wchar_t* buf, size_t cap, const wchar_t* msg) {
    if (!buf || cap == 0) return;
    wcsncpy(buf, msg ? msg : L"", cap - 1);
    buf[cap - 1] = 0;
}

void trimTrailingSlash(wchar_t* path) {
    size_t len = wcslen(path);
    while (len > 3 && (path[len - 1] == L'\\' || path[len - 1] == L'/')) {
        path[--len] = 0;
    }
}

void normalizeSlashes(wchar_t* path) {
    for (size_t i = 0; path[i]; ++i) {
        if (path[i] == L'/') path[i] = L'\\';
    }
    trimTrailingSlash(path);
}

bool joinPath(wchar_t* out, size_t cap, const wchar_t* dir, const wchar_t* leaf) {
    if (!out || cap == 0 || !dir || !leaf) return false;
    const size_t dlen = wcslen(dir);
    const bool has_sep = dlen > 0 && (dir[dlen - 1] == L'\\' || dir[dlen - 1] == L'/');
    const int n = _snwprintf(out, cap, has_sep ? L"%s%s" : L"%s\\%s", dir, leaf);
    return n > 0 && static_cast<size_t>(n) < cap;
}

bool fileExists(const wchar_t* path) {
    const DWORD attrs = GetFileAttributesW(path);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

bool dirExists(const wchar_t* path) {
    const DWORD attrs = GetFileAttributesW(path);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

bool createDirRecursive(const wchar_t* path) {
    if (!path || !path[0]) return false;
    if (dirExists(path)) return true;

    wchar_t buf[512] = {};
    wcsncpy(buf, path, ARRAYSIZE(buf) - 1);
    normalizeSlashes(buf);

    size_t start = 0;
    if (buf[0] && buf[1] == L':' && buf[2] == L'\\') {
        start = 3;
    } else if (buf[0] == L'\\' && buf[1] == L'\\') {
        start = 2;
        while (buf[start] && buf[start] != L'\\') ++start;
        if (buf[start] == L'\\') ++start;
        while (buf[start] && buf[start] != L'\\') ++start;
        if (buf[start] == L'\\') ++start;
    }

    for (size_t i = start; buf[i]; ++i) {
        if (buf[i] == L'\\') {
            buf[i] = 0;
            if (!dirExists(buf) && !CreateDirectoryW(buf, nullptr) && GetLastError() != ERROR_ALREADY_EXISTS) {
                return false;
            }
            buf[i] = L'\\';
        }
    }
    return dirExists(buf) || CreateDirectoryW(buf, nullptr) || GetLastError() == ERROR_ALREADY_EXISTS;
}

bool getKnownFolder(const KNOWNFOLDERID& id, wchar_t* out, size_t cap) {
    PWSTR raw = nullptr;
    if (FAILED(SHGetKnownFolderPath(id, 0, nullptr, &raw)) || !raw) return false;
    wcsncpy(out, raw, cap - 1);
    out[cap - 1] = 0;
    CoTaskMemFree(raw);
    return true;
}

bool readRegString(HKEY root, const wchar_t* subkey, const wchar_t* value_name, wchar_t* out, size_t cap) {
    if (!out || cap == 0) return false;
    out[0] = 0;
    DWORD bytes = static_cast<DWORD>(cap * sizeof(wchar_t));
    DWORD type = 0;
    const LSTATUS st = RegGetValueW(root, subkey, value_name, RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND, &type, out, &bytes);
    if (st != ERROR_SUCCESS) {
        out[0] = 0;
        return false;
    }
    out[cap - 1] = 0;
    return true;
}

bool writeRegString(HKEY root, const wchar_t* subkey, const wchar_t* value_name, const wchar_t* data, DWORD type = REG_SZ) {
    HKEY key = nullptr;
    if (RegCreateKeyExW(root, subkey, 0, nullptr, 0, KEY_SET_VALUE, nullptr, &key, nullptr) != ERROR_SUCCESS) {
        return false;
    }
    const DWORD bytes = static_cast<DWORD>((wcslen(data) + 1) * sizeof(wchar_t));
    const LSTATUS st = RegSetValueExW(key, value_name, 0, type, reinterpret_cast<const BYTE*>(data), bytes);
    RegCloseKey(key);
    return st == ERROR_SUCCESS;
}

bool writeRegDword(HKEY root, const wchar_t* subkey, const wchar_t* value_name, DWORD value) {
    HKEY key = nullptr;
    if (RegCreateKeyExW(root, subkey, 0, nullptr, 0, KEY_SET_VALUE, nullptr, &key, nullptr) != ERROR_SUCCESS) {
        return false;
    }
    const LSTATUS st = RegSetValueExW(key, value_name, 0, REG_DWORD, reinterpret_cast<const BYTE*>(&value), sizeof(value));
    RegCloseKey(key);
    return st == ERROR_SUCCESS;
}

void deleteRegTree(HKEY root, const wchar_t* subkey) {
    RegDeleteTreeW(root, subkey);
}

bool createShortcut(const wchar_t* lnk_path, const wchar_t* target_exe, const wchar_t* work_dir, const wchar_t* desc) {
    SweepComPtr<IShellLinkW> link;
    if (FAILED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&link)))) return false;
    link->SetPath(target_exe);
    link->SetWorkingDirectory(work_dir);
    link->SetIconLocation(target_exe, 0);
    link->SetDescription(desc);

    SweepComPtr<IPersistFile> pf;
    if (FAILED(link->QueryInterface(IID_PPV_ARGS(&pf)))) return false;
    if (FAILED(pf->Save(lnk_path, TRUE))) return false;
    SHChangeNotify(SHCNE_CREATE, SHCNF_PATHW, lnk_path, nullptr);
    return true;
}

bool startMenuShortcutPath(wchar_t* out, size_t cap) {
    wchar_t dir[512] = {};
    if (!getKnownFolder(FOLDERID_Programs, dir, ARRAYSIZE(dir))) return false;
    return joinPath(out, cap, dir, L"Sweep.lnk");
}

bool desktopShortcutPath(wchar_t* out, size_t cap) {
    wchar_t dir[512] = {};
    if (!getKnownFolder(FOLDERID_Desktop, dir, ARRAYSIZE(dir))) return false;
    return joinPath(out, cap, dir, L"Sweep.lnk");
}

bool isDirInUserPath(const wchar_t* install_dir) {
    wchar_t existing[16384] = {};
    readRegString(HKEY_CURRENT_USER, kEnvKey, L"Path", existing, ARRAYSIZE(existing));
    wchar_t without_dir[16384] = {};
    const size_t existing_len = wcslen(existing);
    const size_t dir_len = wcslen(install_dir);
    const size_t removed_len = sweep_setup_update_path_string(
        existing, existing_len, install_dir, dir_len, false, without_dir, ARRAYSIZE(without_dir)
    );
    return removed_len != existing_len || _wcsicmp(existing, without_dir) != 0;
}

bool updateUserPath(const wchar_t* install_dir, bool should_add) {
    HKEY key = nullptr;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, kEnvKey, 0, nullptr, 0, KEY_QUERY_VALUE | KEY_SET_VALUE, nullptr, &key, nullptr) != ERROR_SUCCESS) {
        return false;
    }

    wchar_t existing[16384] = {};
    DWORD type = REG_EXPAND_SZ;
    DWORD bytes = sizeof(existing);
    const LSTATUS q = RegQueryValueExW(key, L"Path", nullptr, &type, reinterpret_cast<BYTE*>(existing), &bytes);
    if (q == ERROR_FILE_NOT_FOUND) {
        existing[0] = 0;
        type = REG_EXPAND_SZ;
    } else if (q != ERROR_SUCCESS) {
        RegCloseKey(key);
        return false;
    }
    existing[ARRAYSIZE(existing) - 1] = 0;

    wchar_t updated[16384] = {};
    sweep_setup_update_path_string(
        existing, wcslen(existing), install_dir, wcslen(install_dir), should_add, updated, ARRAYSIZE(updated)
    );

    if (wcscmp(existing, updated) == 0) {
        RegCloseKey(key);
        return true;
    }

    const DWORD write_type = (type == REG_SZ || type == REG_EXPAND_SZ) ? type : REG_EXPAND_SZ;
    const DWORD write_bytes = static_cast<DWORD>((wcslen(updated) + 1) * sizeof(wchar_t));
    const LSTATUS st = RegSetValueExW(key, L"Path", 0, write_type, reinterpret_cast<const BYTE*>(updated), write_bytes);
    RegCloseKey(key);

    if (st == ERROR_SUCCESS) {
        DWORD_PTR res = 0;
        SendMessageTimeoutW(HWND_BROADCAST, WM_SETTINGCHANGE, 0, reinterpret_cast<LPARAM>(L"Environment"), SMTO_ABORTIFHUNG, 1200, &res);
        return true;
    }
    return false;
}

bool userConfigPath(wchar_t* out, size_t cap) {
    wchar_t local[512] = {};
    if (!getKnownFolder(FOLDERID_LocalAppData, local, ARRAYSIZE(local))) return false;
    wchar_t dir[512] = {};
    if (!joinPath(dir, ARRAYSIZE(dir), local, L"Sweep")) return false;
    return joinPath(out, cap, dir, L"config.lua");
}

bool writeOnboardingThemeConfig(uint32_t theme_choice) {
    wchar_t cfg_path[512] = {};
    if (!userConfigPath(cfg_path, ARRAYSIZE(cfg_path))) return false;
    if (fileExists(cfg_path)) return true;

    wchar_t local[512] = {};
    if (!getKnownFolder(FOLDERID_LocalAppData, local, ARRAYSIZE(local))) return false;
    wchar_t dir[512] = {};
    if (!joinPath(dir, ARRAYSIZE(dir), local, L"Sweep")) return false;
    if (!createDirRecursive(dir)) return false;

    uint8_t buf[256] = {};
    const size_t len = sweep_setup_default_config_lua(theme_choice, buf, sizeof(buf));
    if (len == 0 || len > sizeof(buf)) return false;

    HANDLE h = CreateFileW(cfg_path, GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return GetLastError() == ERROR_FILE_EXISTS;
    DWORD written = 0;
    const BOOL ok = WriteFile(h, buf, static_cast<DWORD>(len), &written, nullptr);
    CloseHandle(h);
    return ok && written == len;
}

void removeInstalledBinaries(const wchar_t* dir) {
    for (const wchar_t* name : kPayloadFiles) {
        wchar_t path[512] = {};
        if (joinPath(path, ARRAYSIZE(path), dir, name)) {
            DeleteFileW(path);
        }
    }
}

bool isRunningFromDir(const wchar_t* dir) {
    wchar_t self_path[512] = {};
    if (!GetModuleFileNameW(nullptr, self_path, ARRAYSIZE(self_path))) return false;
    wchar_t setup_path[512] = {};
    if (!joinPath(setup_path, ARRAYSIZE(setup_path), dir, L"Sweep Setup.exe")) return false;
    return _wcsicmp(self_path, setup_path) == 0;
}

} // namespace

LaunchMode parseLaunchMode() {
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (!argv) return LaunchMode::Normal;
    LaunchMode mode = LaunchMode::Normal;
    for (int i = 1; i < argc; ++i) {
        if (_wcsicmp(argv[i], L"--smoke-test") == 0) {
            mode = LaunchMode::SmokeTest;
            break;
        }
        if (_wcsicmp(argv[i], L"--uninstall") == 0) {
            mode = LaunchMode::Uninstall;
        } else if (_wcsicmp(argv[i], L"--modify") == 0) {
            mode = LaunchMode::Modify;
        }
    }
    LocalFree(argv);
    return mode;
}

bool userConfigExists() {
    wchar_t cfg[512] = {};
    return userConfigPath(cfg, ARRAYSIZE(cfg)) && fileExists(cfg);
}

void loadInitialState(SweepSetupState& state) {
    memset(&state, 0, sizeof(state));

    uint8_t ver_utf8[64] = {};
    size_t vlen = sweep_setup_current_version_utf8(ver_utf8, sizeof(ver_utf8));
    if (vlen >= sizeof(ver_utf8)) vlen = sizeof(ver_utf8) - 1;
    ver_utf8[vlen] = 0;
    MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(ver_utf8), -1, state.current_version, ARRAYSIZE(state.current_version));

    wchar_t reg_dir[512] = {};
    wchar_t reg_ver[64] = {};
    const bool has_reg = readRegString(HKEY_CURRENT_USER, kUninstallKey, L"InstallLocation", reg_dir, ARRAYSIZE(reg_dir)) && reg_dir[0] != 0;
    if (has_reg) {
        normalizeSlashes(reg_dir);
        wchar_t exe_path[512] = {};
        if (joinPath(exe_path, ARRAYSIZE(exe_path), reg_dir, L"sweep.exe") && fileExists(exe_path)) {
            state.is_installed = true;
            wcsncpy(state.install_path, reg_dir, ARRAYSIZE(state.install_path) - 1);
            if (!readRegString(HKEY_CURRENT_USER, kUninstallKey, L"DisplayVersion", reg_ver, ARRAYSIZE(reg_ver)) || !reg_ver[0]) {
                wcscpy(reg_ver, L"installed");
            }
            wcsncpy(state.installed_version, reg_ver, ARRAYSIZE(state.installed_version) - 1);
        }
    }

    if (!state.is_installed) {
        wcscpy(state.installed_version, L"Not installed");
        wchar_t local[512] = {};
        if (getKnownFolder(FOLDERID_LocalAppData, local, ARRAYSIZE(local))) {
            _snwprintf(state.install_path, ARRAYSIZE(state.install_path), L"%s\\Programs\\Sweep", local);
        } else {
            wcscpy(state.install_path, L"C:\\Programs\\Sweep");
        }
        state.opt_start_menu = true;
        state.opt_desktop_shortcut = false;
        state.opt_add_to_path = true;
        state.launch_after_install = true;
        state.theme_choice = 0;
    } else {
        wchar_t sm[512] = {};
        wchar_t dt[512] = {};
        state.opt_start_menu = startMenuShortcutPath(sm, ARRAYSIZE(sm)) && fileExists(sm);
        state.opt_desktop_shortcut = desktopShortcutPath(dt, ARRAYSIZE(dt)) && fileExists(dt);
        state.opt_add_to_path = isDirInUserPath(state.install_path);
        state.launch_after_install = false;
        state.theme_choice = 0;
    }
}

bool isSweepProcessRunning(const wchar_t* install_dir) {
    if (!install_dir || !install_dir[0]) return false;
    wchar_t exe[512] = {};
    if (!joinPath(exe, ARRAYSIZE(exe), install_dir, L"sweep.exe") || !fileExists(exe)) return false;

    HANDLE h = CreateFileW(exe, GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) {
        const DWORD err = GetLastError();
        return err == ERROR_SHARING_VIOLATION || err == ERROR_ACCESS_DENIED;
    }
    CloseHandle(h);
    return false;
}

bool closeRunningSweep(const wchar_t* install_dir) {
    if (HWND hwnd = FindWindowW(L"SweepMainWindow", nullptr)) {
        PostMessageW(hwnd, WM_CLOSE, 0, 0);
    }
    for (int i = 0; i < 30; ++i) {
        if (!isSweepProcessRunning(install_dir)) return true;
        Sleep(100);
    }
    return !isSweepProcessRunning(install_dir);
}

bool browseInstallFolder(HWND owner, wchar_t* out_path, size_t cap) {
    SweepComPtr<IFileOpenDialog> dlg;
    if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dlg)))) return false;
    DWORD opts = 0;
    dlg->GetOptions(&opts);
    dlg->SetOptions(opts | FOS_FORCEFILESYSTEM | FOS_PICKFOLDERS | FOS_PATHMUSTEXIST);
    dlg->SetTitle(L"Choose Sweep installation folder");
    if (FAILED(dlg->Show(owner))) return false;

    SweepComPtr<IShellItem> item;
    if (FAILED(dlg->GetResult(&item))) return false;
    PWSTR picked = nullptr;
    if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &picked)) || !picked) return false;

    wchar_t buf[512] = {};
    wcsncpy(buf, picked, ARRAYSIZE(buf) - 1);
    CoTaskMemFree(picked);
    normalizeSlashes(buf);

    const size_t len = wcslen(buf);
    const bool ends_with_sweep = len >= 6 && _wcsicmp(buf + len - 6, L"\\Sweep") == 0;
    if (!ends_with_sweep) {
        wchar_t with_sub[512] = {};
        if (joinPath(with_sub, ARRAYSIZE(with_sub), buf, L"Sweep")) {
            wcsncpy(out_path, with_sub, cap - 1);
            out_path[cap - 1] = 0;
            return true;
        }
    }
    wcsncpy(out_path, buf, cap - 1);
    out_path[cap - 1] = 0;
    return true;
}

bool validateInstallPath(const wchar_t* path, wchar_t* err_buf, size_t err_cap) {
    if (!path || !path[0]) {
        setError(err_buf, err_cap, L"Enter an installation path.");
        return false;
    }
    const size_t len = wcslen(path);
    if (len > 240) {
        setError(err_buf, err_cap, L"Installation path is too long.");
        return false;
    }
    const bool is_drive = ((path[0] >= L'A' && path[0] <= L'Z') || (path[0] >= L'a' && path[0] <= L'z')) &&
                          path[1] == L':' && (path[2] == L'\\' || path[2] == L'/');
    const bool is_unc = (path[0] == L'\\' && path[1] == L'\\');
    if (!is_drive && !is_unc) {
        setError(err_buf, err_cap, L"Use a full absolute folder path (e.g. C:\\Users\\...\\Sweep).");
        return false;
    }
    if (is_drive && len <= 3) {
        setError(err_buf, err_cap, L"Choose a subfolder rather than a drive root.");
        return false;
    }
    for (size_t i = 0; i < len; ++i) {
        const wchar_t c = path[i];
        if (c < 32 || c == L'<' || c == L'>' || c == L'"' || c == L'|' || c == L'?' || c == L'*' ||
            (c == L':' && i != 1)) {
            setError(err_buf, err_cap, L"Path contains invalid characters.");
            return false;
        }
    }
    return true;
}

bool performInstallOrModify(
    const SweepSetupState& state,
    const wchar_t* previous_install_dir,
    bool apply_onboarding_theme,
    SweepSetupProgressFn progress_fn,
    void* progress_ctx,
    wchar_t* err_buf,
    size_t err_cap
) {
    wchar_t target_dir[512] = {};
    wcsncpy(target_dir, state.install_path, ARRAYSIZE(target_dir) - 1);
    normalizeSlashes(target_dir);

    if (!validateInstallPath(target_dir, err_buf, err_cap)) return false;

    if (isSweepProcessRunning(target_dir) ||
        (previous_install_dir && previous_install_dir[0] && _wcsicmp(previous_install_dir, target_dir) != 0 &&
         isSweepProcessRunning(previous_install_dir))) {
        setError(err_buf, err_cap, L"Sweep is currently running. Close it before updating.");
        return false;
    }

    if (progress_fn) progress_fn(progress_ctx, 0.05f, L"Preparing installation folder...");
    if (!createDirRecursive(target_dir)) {
        setError(err_buf, err_cap, L"Could not create installation folder.");
        return false;
    }

    uint64_t total_bytes = 0;
    if (!sweep_setup_extract_payload(target_dir, wcslen(target_dir), &total_bytes, progress_fn, progress_ctx)) {
        setError(err_buf, err_cap, L"Failed to extract Sweep files (check permissions or if files are in use).");
        return false;
    }

    if (progress_fn) progress_fn(progress_ctx, 0.80f, L"Installing Sweep Setup manager...");
    wchar_t self_path[512] = {};
    wchar_t setup_copy[512] = {};
    if (GetModuleFileNameW(nullptr, self_path, ARRAYSIZE(self_path)) &&
        joinPath(setup_copy, ARRAYSIZE(setup_copy), target_dir, L"Sweep Setup.exe")) {
        if (_wcsicmp(self_path, setup_copy) != 0) {
            CopyFileW(self_path, setup_copy, FALSE);
        }
    }

    if (previous_install_dir && previous_install_dir[0]) {
        wchar_t prev_norm[512] = {};
        wcsncpy(prev_norm, previous_install_dir, ARRAYSIZE(prev_norm) - 1);
        normalizeSlashes(prev_norm);
        if (_wcsicmp(prev_norm, target_dir) != 0) {
            updateUserPath(prev_norm, false);
            removeInstalledBinaries(prev_norm);
            wchar_t old_setup[512] = {};
            if (joinPath(old_setup, ARRAYSIZE(old_setup), prev_norm, L"Sweep Setup.exe") &&
                _wcsicmp(self_path, old_setup) != 0) {
                DeleteFileW(old_setup);
                RemoveDirectoryW(prev_norm);
            }
        }
    }

    wchar_t sweep_exe[512] = {};
    if (!joinPath(sweep_exe, ARRAYSIZE(sweep_exe), target_dir, L"sweep.exe")) {
        setError(err_buf, err_cap, L"Installation path is too long.");
        return false;
    }

    if (progress_fn) progress_fn(progress_ctx, 0.86f, L"Configuring shortcuts...");
    wchar_t sm_lnk[512] = {};
    if (state.opt_start_menu) {
        if (!startMenuShortcutPath(sm_lnk, ARRAYSIZE(sm_lnk))) {
            setError(err_buf, err_cap, L"Could not resolve Start Menu folder.");
            return false;
        }
        wchar_t sm_dir[512] = {};
        if (getKnownFolder(FOLDERID_Programs, sm_dir, ARRAYSIZE(sm_dir))) createDirRecursive(sm_dir);
        if (!createShortcut(sm_lnk, sweep_exe, target_dir, L"Sweep Code Editor")) {
            setError(err_buf, err_cap, L"Could not create Start Menu shortcut.");
            return false;
        }
    } else if (startMenuShortcutPath(sm_lnk, ARRAYSIZE(sm_lnk))) {
        DeleteFileW(sm_lnk);
    }

    wchar_t dt_lnk[512] = {};
    if (state.opt_desktop_shortcut) {
        if (!desktopShortcutPath(dt_lnk, ARRAYSIZE(dt_lnk)) ||
            !createShortcut(dt_lnk, sweep_exe, target_dir, L"Sweep Code Editor")) {
            setError(err_buf, err_cap, L"Could not create Desktop shortcut.");
            return false;
        }
    } else if (desktopShortcutPath(dt_lnk, ARRAYSIZE(dt_lnk))) {
        DeleteFileW(dt_lnk);
    }

    if (progress_fn) progress_fn(progress_ctx, 0.91f, L"Updating PATH...");
    updateUserPath(target_dir, state.opt_add_to_path);

    writeRegString(HKEY_CURRENT_USER, kAppPathsKey, nullptr, sweep_exe);
    writeRegString(HKEY_CURRENT_USER, kAppPathsKey, L"Path", target_dir);

    if (apply_onboarding_theme) {
        writeOnboardingThemeConfig(state.theme_choice);
    }

    if (progress_fn) progress_fn(progress_ctx, 0.96f, L"Registering Sweep in Windows...");
    wchar_t icon_val[600] = {};
    wchar_t uninst_cmd[600] = {};
    wchar_t mod_cmd[600] = {};
    _snwprintf(icon_val, ARRAYSIZE(icon_val), L"\"%s\",0", sweep_exe);
    _snwprintf(uninst_cmd, ARRAYSIZE(uninst_cmd), L"\"%s\" --uninstall", setup_copy);
    _snwprintf(mod_cmd, ARRAYSIZE(mod_cmd), L"\"%s\" --modify", setup_copy);

    writeRegString(HKEY_CURRENT_USER, kUninstallKey, L"DisplayName", L"Sweep");
    writeRegString(HKEY_CURRENT_USER, kUninstallKey, L"DisplayVersion", state.current_version);
    writeRegString(HKEY_CURRENT_USER, kUninstallKey, L"Publisher", L"Sweep");
    writeRegString(HKEY_CURRENT_USER, kUninstallKey, L"InstallLocation", target_dir);
    writeRegString(HKEY_CURRENT_USER, kUninstallKey, L"DisplayIcon", icon_val);
    writeRegString(HKEY_CURRENT_USER, kUninstallKey, L"UninstallString", uninst_cmd);
    writeRegString(HKEY_CURRENT_USER, kUninstallKey, L"ModifyPath", mod_cmd);
    writeRegDword(HKEY_CURRENT_USER, kUninstallKey, L"NoRepair", 0);
    writeRegDword(HKEY_CURRENT_USER, kUninstallKey, L"EstimatedSize", static_cast<DWORD>((total_bytes + 1023) / 1024));

    if (progress_fn) progress_fn(progress_ctx, 1.0f, L"Done!");
    return true;
}

bool performUninstall(
    const wchar_t* install_dir,
    SweepSetupProgressFn progress_fn,
    void* progress_ctx,
    bool* out_schedule_self_delete,
    wchar_t* err_buf,
    size_t err_cap
) {
    if (out_schedule_self_delete) *out_schedule_self_delete = false;
    wchar_t dir[512] = {};
    wcsncpy(dir, install_dir, ARRAYSIZE(dir) - 1);
    normalizeSlashes(dir);

    if (isSweepProcessRunning(dir)) {
        setError(err_buf, err_cap, L"Sweep is currently running. Close it before uninstalling.");
        return false;
    }

    if (progress_fn) progress_fn(progress_ctx, 0.20f, L"Removing shortcuts and integrations...");
    wchar_t sm_lnk[512] = {};
    if (startMenuShortcutPath(sm_lnk, ARRAYSIZE(sm_lnk))) DeleteFileW(sm_lnk);
    wchar_t dt_lnk[512] = {};
    if (desktopShortcutPath(dt_lnk, ARRAYSIZE(dt_lnk))) DeleteFileW(dt_lnk);

    if (dir[0]) updateUserPath(dir, false);
    deleteRegTree(HKEY_CURRENT_USER, kAppPathsKey);
    deleteRegTree(HKEY_CURRENT_USER, kUninstallKey);

    if (progress_fn) progress_fn(progress_ctx, 0.65f, L"Removing Sweep files...");
    if (dir[0]) {
        removeInstalledBinaries(dir);
        if (isRunningFromDir(dir)) {
            if (out_schedule_self_delete) *out_schedule_self_delete = true;
        } else {
            wchar_t setup_copy[512] = {};
            if (joinPath(setup_copy, ARRAYSIZE(setup_copy), dir, L"Sweep Setup.exe")) {
                DeleteFileW(setup_copy);
            }
            RemoveDirectoryW(dir);
        }
    }

    if (progress_fn) progress_fn(progress_ctx, 1.0f, L"Sweep uninstalled.");
    return true;
}

void scheduleSelfDelete(const wchar_t* install_dir) {
    wchar_t dir[512] = {};
    wcsncpy(dir, install_dir, ARRAYSIZE(dir) - 1);
    normalizeSlashes(dir);
    if (!dir[0]) return;

    wchar_t setup_copy[512] = {};
    if (!joinPath(setup_copy, ARRAYSIZE(setup_copy), dir, L"Sweep Setup.exe")) return;

    wchar_t system_dir[MAX_PATH] = {};
    const UINT system_dir_len = GetSystemDirectoryW(system_dir, ARRAYSIZE(system_dir));
    wchar_t shell[MAX_PATH] = {};
    if (!system_dir_len || system_dir_len >= ARRAYSIZE(system_dir) ||
        !joinPath(shell, ARRAYSIZE(shell), system_dir, L"cmd.exe")) return;

    wchar_t cmd[1400] = {};
    _snwprintf(
        cmd, ARRAYSIZE(cmd),
        L"cmd.exe /d /c ping 127.0.0.1 -n 2 >nul & del /f /q \"%s\" & rmdir /q \"%s\"",
        setup_copy, dir
    );

    STARTUPINFOW si = {};
    si.cb = sizeof(si);
    PROCESS_INFORMATION pi = {};
    // DETACHED_PROCESS would make Windows ignore CREATE_NO_WINDOW.
    if (CreateProcessW(shell, cmd, nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi)) {
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
    }
}

bool launchSweepApp(const wchar_t* install_dir) {
    wchar_t exe[512] = {};
    if (!joinPath(exe, ARRAYSIZE(exe), install_dir, L"sweep.exe")) return false;
    if (!fileExists(exe)) return false;

    wchar_t cmd[540] = {};
    _snwprintf(cmd, ARRAYSIZE(cmd), L"\"%s\"", exe);

    STARTUPINFOW si = {};
    si.cb = sizeof(si);
    PROCESS_INFORMATION pi = {};
    if (!CreateProcessW(exe, cmd, nullptr, nullptr, FALSE, 0, nullptr, install_dir, &si, &pi)) {
        return false;
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return true;
}

} // namespace sweep::setup
