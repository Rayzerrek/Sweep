#include "sweep_platform.h"
#include "windows_com.h"
#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <stdlib.h>
#include <string.h>

HWND sweep_native_window();

namespace {

bool utf8ToWide(const uint8_t* utf8, size_t len, wchar_t* out, int cap, int* out_len = nullptr) {
    if (!utf8 || len == 0) {
        if (cap > 0) out[0] = 0;
        if (out_len) *out_len = 0;
        return true;
    }
    int n = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(utf8), static_cast<int>(len), out, cap - 1);
    if (n <= 0) return false;
    out[n] = 0;
    if (out_len) *out_len = n;
    return true;
}

bool wideToUtf8(const wchar_t* wide, uint8_t* out, size_t cap, size_t* out_len) {
    if (!wide || !wide[0]) {
        if (cap > 0) out[0] = 0;
        if (out_len) *out_len = 0;
        return true;
    }
    int needed = WideCharToMultiByte(CP_UTF8, 0, wide, -1, nullptr, 0, nullptr, nullptr);
    if (needed <= 0 || static_cast<size_t>(needed) > cap) return false;
    int written = WideCharToMultiByte(CP_UTF8, 0, wide, -1, reinterpret_cast<char*>(out), static_cast<int>(cap), nullptr, nullptr);
    if (written <= 0) return false;
    if (out_len) *out_len = static_cast<size_t>(written - 1);
    return true;
}

HMODULE ghosttyModule = nullptr;

} // namespace

extern "C" void* sweep_terminal_symbol(const char* name) {
    if (!name) return nullptr;
    if (!ghosttyModule) {
        wchar_t path[32768];
        DWORD len = GetModuleFileNameW(nullptr, path, ARRAYSIZE(path));
        if (!len || len >= ARRAYSIZE(path)) return nullptr;
        wchar_t* slash = wcsrchr(path, L'\\');
        if (!slash) return nullptr;
        wcscpy(slash + 1, L"ghostty-vt.dll");
        ghosttyModule = LoadLibraryExW(path, nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!ghosttyModule) return nullptr;
    }
    return reinterpret_cast<void*>(GetProcAddress(ghosttyModule, name));
}

extern "C" uint64_t sweep_tick_ms(void) {
    return GetTickCount64();
}

extern "C" bool sweep_clipboard_read(uint8_t** out_utf8, size_t* out_len) {
    if (!out_utf8 || !out_len) return false;
    *out_utf8 = nullptr;
    *out_len = 0;
    if (!OpenClipboard(sweep_native_window())) return false;
    HANDLE data = GetClipboardData(CF_UNICODETEXT);
    bool ok = false;
    if (data) {
        const wchar_t* text = static_cast<const wchar_t*>(GlobalLock(data));
        if (text) {
            int bytes = WideCharToMultiByte(CP_UTF8, 0, text, -1, nullptr, 0, nullptr, nullptr);
            if (bytes > 0) {
                uint8_t* buf = static_cast<uint8_t*>(malloc(static_cast<size_t>(bytes)));
                if (buf) {
                    int w = WideCharToMultiByte(CP_UTF8, 0, text, -1, reinterpret_cast<char*>(buf), bytes, nullptr, nullptr);
                    if (w > 0) {
                        *out_utf8 = buf;
                        *out_len = static_cast<size_t>(w - 1);
                        ok = true;
                    } else {
                        free(buf);
                    }
                }
            }
            GlobalUnlock(data);
        }
    }
    CloseClipboard();
    return ok;
}

extern "C" void sweep_clipboard_free(uint8_t* ptr) {
    free(ptr);
}

extern "C" bool sweep_clipboard_write(const uint8_t* utf8, size_t len) {
    int wlen = len > 0 ? MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(utf8), static_cast<int>(len), nullptr, 0) : 0;
    if (len > 0 && wlen <= 0) return false;
    HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, static_cast<size_t>(wlen + 1) * sizeof(wchar_t));
    if (!mem) return false;
    wchar_t* dst = static_cast<wchar_t*>(GlobalLock(mem));
    if (!dst) {
        GlobalFree(mem);
        return false;
    }
    if (wlen > 0) {
        MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(utf8), static_cast<int>(len), dst, wlen);
    }
    dst[wlen] = 0;
    GlobalUnlock(mem);

    if (!OpenClipboard(sweep_native_window())) {
        GlobalFree(mem);
        return false;
    }
    EmptyClipboard();
    if (!SetClipboardData(CF_UNICODETEXT, mem)) {
        CloseClipboard();
        GlobalFree(mem);
        return false;
    }
    CloseClipboard();
    return true;
}

extern "C" bool sweep_read_file(const uint8_t* path_utf8, size_t path_len, uint8_t** out_bytes, size_t* out_len) {
    if (!out_bytes || !out_len || !path_utf8 || path_len == 0) return false;
    *out_bytes = nullptr;
    *out_len = 0;

    wchar_t wpath[4096];
    if (!utf8ToWide(path_utf8, path_len, wpath, ARRAYSIZE(wpath))) return false;
    HANDLE file = CreateFileW(wpath, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;

    LARGE_INTEGER size = {};
    if (!GetFileSizeEx(file, &size) || size.QuadPart < 0 || size.QuadPart > 256LL * 1024LL * 1024LL) {
        CloseHandle(file);
        return false;
    }
    size_t total = static_cast<size_t>(size.QuadPart);
    uint8_t* buf = static_cast<uint8_t*>(malloc(total > 0 ? total : 1));
    if (!buf) {
        CloseHandle(file);
        return false;
    }

    size_t read_total = 0;
    while (read_total < total) {
        DWORD chunk = static_cast<DWORD>(total - read_total > 0x40000000 ? 0x40000000 : (total - read_total));
        DWORD got = 0;
        if (!ReadFile(file, buf + read_total, chunk, &got, nullptr) || got == 0) {
            free(buf);
            CloseHandle(file);
            return false;
        }
        read_total += got;
    }
    CloseHandle(file);
    *out_bytes = buf;
    *out_len = total;
    return true;
}

extern "C" void sweep_free_buffer(uint8_t* ptr) {
    free(ptr);
}

extern "C" bool sweep_write_file(const uint8_t* path_utf8, size_t path_len, const uint8_t* bytes, size_t len) {
    if (!path_utf8 || path_len == 0) return false;
    wchar_t wpath[4096];
    if (!utf8ToWide(path_utf8, path_len, wpath, ARRAYSIZE(wpath))) return false;
    HANDLE file = CreateFileW(wpath, GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;

    size_t written_total = 0;
    while (written_total < len) {
        DWORD chunk = static_cast<DWORD>(len - written_total > 0x40000000 ? 0x40000000 : (len - written_total));
        DWORD wrote = 0;
        if (!WriteFile(file, bytes + written_total, chunk, &wrote, nullptr) || wrote != chunk) {
            CloseHandle(file);
            return false;
        }
        written_total += wrote;
    }
    CloseHandle(file);
    return true;
}

extern "C" bool sweep_path_is_dir(const uint8_t* path_utf8, size_t path_len) {
    wchar_t wpath[4096];
    if (!utf8ToWide(path_utf8, path_len, wpath, ARRAYSIZE(wpath))) return false;
    DWORD attr = GetFileAttributesW(wpath);
    return attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

extern "C" bool sweep_path_exists(const uint8_t* path_utf8, size_t path_len) {
    wchar_t wpath[4096];
    if (!utf8ToWide(path_utf8, path_len, wpath, ARRAYSIZE(wpath))) return false;
    return GetFileAttributesW(wpath) != INVALID_FILE_ATTRIBUTES;
}

static bool deleteRecursiveFallback(const wchar_t* path) {
    DWORD attr = GetFileAttributesW(path);
    if (attr == INVALID_FILE_ATTRIBUTES) return false;
    if ((attr & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        return DeleteFileW(path) != FALSE;
    }
    wchar_t pattern[4096] = {};
    size_t len = wcslen(path);
    if (len + 4 >= ARRAYSIZE(pattern)) return false;
    memcpy(pattern, path, len * sizeof(wchar_t));
    if (len > 0 && pattern[len - 1] != L'\\' && pattern[len - 1] != L'/') pattern[len++] = L'\\';
    pattern[len++] = L'*';
    pattern[len] = 0;

    WIN32_FIND_DATAW fd = {};
    HANDLE h = FindFirstFileExW(pattern, FindExInfoBasic, &fd, FindExSearchNameMatch, nullptr, 0);
    if (h != INVALID_HANDLE_VALUE) {
        do {
            if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
            wchar_t child[4096] = {};
            size_t baseLen = len - 1;
            if (baseLen + wcslen(fd.cFileName) + 2 < ARRAYSIZE(child)) {
                memcpy(child, pattern, baseLen * sizeof(wchar_t));
                wcscpy(child + baseLen, fd.cFileName);
                deleteRecursiveFallback(child);
            }
        } while (FindNextFileW(h, &fd));
        FindClose(h);
    }
    return RemoveDirectoryW(path) != FALSE;
}

extern "C" bool sweep_create_dir(const uint8_t* path_utf8, size_t path_len) {
    if (!path_utf8 || path_len == 0) return false;
    wchar_t wpath[4096];
    if (!utf8ToWide(path_utf8, path_len, wpath, ARRAYSIZE(wpath))) return false;
    // Create missing parent directories iteratively.
    for (wchar_t* p = wpath; *p; ++p) {
        if ((*p == L'\\' || *p == L'/') && p > wpath && *(p - 1) != L':') {
            wchar_t saved = *p;
            *p = 0;
            CreateDirectoryW(wpath, nullptr);
            *p = saved;
        }
    }
    if (CreateDirectoryW(wpath, nullptr)) return true;
    return GetLastError() == ERROR_ALREADY_EXISTS;
}

extern "C" bool sweep_rename_path(const uint8_t* old_utf8, size_t old_len, const uint8_t* new_utf8, size_t new_len) {
    if (!old_utf8 || old_len == 0 || !new_utf8 || new_len == 0) return false;
    wchar_t wold[4096], wnew[4096];
    if (!utf8ToWide(old_utf8, old_len, wold, ARRAYSIZE(wold))) return false;
    if (!utf8ToWide(new_utf8, new_len, wnew, ARRAYSIZE(wnew))) return false;
    return MoveFileExW(wold, wnew, MOVEFILE_COPY_ALLOWED) != FALSE;
}

extern "C" bool sweep_delete_path(const uint8_t* path_utf8, size_t path_len) {
    if (!path_utf8 || path_len == 0) return false;
    wchar_t wpath[4096] = {};
    int wlen = 0;
    if (!utf8ToWide(path_utf8, path_len, wpath, ARRAYSIZE(wpath) - 2, &wlen) || wlen <= 0) return false;
    wpath[wlen] = 0;
    wpath[wlen + 1] = 0; // Double null terminator required by SHFILEOPSTRUCTW

    SHFILEOPSTRUCTW op = {};
    op.hwnd = sweep_native_window();
    op.wFunc = FO_DELETE;
    op.pFrom = wpath;
    op.fFlags = FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_NOERRORUI | FOF_SILENT;
    if (SHFileOperationW(&op) == 0 && !op.fAnyOperationsAborted) {
        return true;
    }
    return deleteRecursiveFallback(wpath);
}

extern "C" bool sweep_reveal_in_explorer(const uint8_t* path_utf8, size_t path_len) {
    if (!path_utf8 || path_len == 0) return false;
    wchar_t wpath[4096] = {};
    if (!utf8ToWide(path_utf8, path_len, wpath, ARRAYSIZE(wpath))) return false;
    PIDLIST_ABSOLUTE pidl = ILCreateFromPathW(wpath);
    if (!pidl) return false;
    HRESULT hr = SHOpenFolderAndSelectItems(pidl, 0, nullptr, 0);
    ILFree(pidl);
    return SUCCEEDED(hr);
}

extern "C" uint32_t sweep_sidebar_context_menu(float x_dip, float y_dip, bool has_target, bool is_dir, bool is_dark) {
    (void)is_dir;
    HWND hwnd = sweep_native_window();
    if (!hwnd) return 0;

    if (HMODULE ux = GetModuleHandleW(L"uxtheme.dll")) {
        using FnSetPreferredAppMode = int(WINAPI*)(int);
        using FnFlushMenuThemes = void(WINAPI*)();
        auto setMode = reinterpret_cast<FnSetPreferredAppMode>(GetProcAddress(ux, MAKEINTRESOURCEA(135)));
        auto flush = reinterpret_cast<FnFlushMenuThemes>(GetProcAddress(ux, MAKEINTRESOURCEA(136)));
        if (setMode) setMode(is_dark ? 2 : 3); // 2 = ForceDark, 3 = ForceLight
        if (flush) flush();
    }

    HMENU menu = CreatePopupMenu();
    if (!menu) return 0;

    AppendMenuW(menu, MF_STRING, 1, L"New File...");
    AppendMenuW(menu, MF_STRING, 2, L"New Folder...");
    if (has_target) {
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, 3, L"Rename...");
        AppendMenuW(menu, MF_STRING, 4, L"Delete");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, 5, L"Copy Path");
    } else {
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    }
    AppendMenuW(menu, MF_STRING, 6, L"Reveal in File Explorer");
    AppendMenuW(menu, MF_STRING, 7, L"Collapse All Folders");

    const float scale = static_cast<float>(GetDpiForWindow(hwnd)) / 96.0f;
    POINT pt = {
        static_cast<LONG>(x_dip * scale + 0.5f),
        static_cast<LONG>(y_dip * scale + 0.5f)
    };
    ClientToScreen(hwnd, &pt);
    SetForegroundWindow(hwnd);
    const UINT cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_LEFTALIGN | TPM_TOPALIGN, pt.x, pt.y, 0, hwnd, nullptr);
    DestroyMenu(menu);
    return static_cast<uint32_t>(cmd);
}

extern "C" bool sweep_list_dir(const uint8_t* dir_utf8, size_t dir_len, SweepDirEntry** out_entries, size_t* out_count) {
    if (!dir_utf8 || dir_len == 0 || !out_entries || !out_count) return false;
    *out_entries = nullptr;
    *out_count = 0;

    wchar_t pattern[4096];
    int wlen = 0;
    if (!utf8ToWide(dir_utf8, dir_len, pattern, ARRAYSIZE(pattern) - 4, &wlen)) return false;
    if (wlen > 0 && pattern[wlen - 1] != L'\\' && pattern[wlen - 1] != L'/') {
        pattern[wlen++] = L'\\';
    }
    pattern[wlen++] = L'*';
    pattern[wlen] = 0;

    WIN32_FIND_DATAW fd = {};
    HANDLE h = FindFirstFileExW(pattern, FindExInfoBasic, &fd, FindExSearchNameMatch, nullptr, FIND_FIRST_EX_LARGE_FETCH);
    if (h == INVALID_HANDLE_VALUE) return false;

    size_t cap = 32;
    size_t count = 0;
    SweepDirEntry* list = static_cast<SweepDirEntry*>(calloc(cap, sizeof(SweepDirEntry)));
    if (!list) {
        FindClose(h);
        return false;
    }

    do {
        if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
        if (count == cap) {
            cap *= 2;
            SweepDirEntry* grown = static_cast<SweepDirEntry*>(realloc(list, cap * sizeof(SweepDirEntry)));
            if (!grown) {
                sweep_free_dir_entries(list, count);
                FindClose(h);
                return false;
            }
            list = grown;
        }
        int bytes = WideCharToMultiByte(CP_UTF8, 0, fd.cFileName, -1, nullptr, 0, nullptr, nullptr);
        if (bytes <= 1) continue;
        uint8_t* name = static_cast<uint8_t*>(malloc(static_cast<size_t>(bytes)));
        if (!name) continue;
        WideCharToMultiByte(CP_UTF8, 0, fd.cFileName, -1, reinterpret_cast<char*>(name), bytes, nullptr, nullptr);
        list[count].name = name;
        list[count].name_len = static_cast<size_t>(bytes - 1);
        list[count].is_dir = (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
        count++;
    } while (FindNextFileW(h, &fd));

    FindClose(h);
    *out_entries = list;
    *out_count = count;
    return true;
}

extern "C" void sweep_free_dir_entries(SweepDirEntry* entries, size_t count) {
    if (!entries) return;
    for (size_t i = 0; i < count; ++i) {
        free(entries[i].name);
    }
    free(entries);
}

extern "C" bool sweep_current_dir(uint8_t* out_utf8, size_t cap, size_t* out_len) {
    wchar_t wdir[4096];
    DWORD n = GetCurrentDirectoryW(ARRAYSIZE(wdir), wdir);
    if (!n || n >= ARRAYSIZE(wdir)) return false;
    return wideToUtf8(wdir, out_utf8, cap, out_len);
}

extern "C" size_t sweep_get_args_count(void) {
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (argv) LocalFree(argv);
    return argc > 0 ? static_cast<size_t>(argc) : 0;
}

extern "C" bool sweep_get_arg(size_t index, uint8_t* out_utf8, size_t cap, size_t* out_len) {
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (!argv) return false;
    bool ok = false;
    if (index < static_cast<size_t>(argc)) {
        ok = wideToUtf8(argv[index], out_utf8, cap, out_len);
    }
    LocalFree(argv);
    return ok;
}

extern "C" bool sweep_default_shell(uint8_t* out_utf8, size_t cap, size_t* out_len) {
    const wchar_t* candidates[] = { L"pwsh.exe", L"powershell.exe", L"cmd.exe" };
    wchar_t resolved[4096];
    for (const wchar_t* cand : candidates) {
        DWORD n = SearchPathW(nullptr, cand, nullptr, ARRAYSIZE(resolved), resolved, nullptr);
        if (n > 0 && n < ARRAYSIZE(resolved)) {
            return wideToUtf8(resolved, out_utf8, cap, out_len);
        }
    }
    return wideToUtf8(L"cmd.exe", out_utf8, cap, out_len);
}

extern "C" bool sweep_open_file_dialog(uint8_t* out_utf8, size_t capacity, size_t* out_len) {
    if (!out_utf8 || !out_len) return false;
    SweepComPtr<IFileOpenDialog> dlg;
    if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dlg)))) return false;
    DWORD opts = 0;
    dlg->GetOptions(&opts);
    dlg->SetOptions(opts | FOS_FORCEFILESYSTEM | FOS_FILEMUSTEXIST);
    if (FAILED(dlg->Show(sweep_native_window()))) return false;
    SweepComPtr<IShellItem> item;
    if (FAILED(dlg->GetResult(&item))) return false;
    PWSTR path = nullptr;
    if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) || !path) return false;
    bool ok = wideToUtf8(path, out_utf8, capacity, out_len);
    CoTaskMemFree(path);
    return ok;
}

extern "C" bool sweep_open_folder_dialog(uint8_t* out_utf8, size_t capacity, size_t* out_len) {
    if (!out_utf8 || !out_len) return false;
    SweepComPtr<IFileOpenDialog> dlg;
    if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dlg)))) return false;
    DWORD opts = 0;
    dlg->GetOptions(&opts);
    dlg->SetOptions(opts | FOS_FORCEFILESYSTEM | FOS_PICKFOLDERS | FOS_PATHMUSTEXIST);
    if (FAILED(dlg->Show(sweep_native_window()))) return false;
    SweepComPtr<IShellItem> item;
    if (FAILED(dlg->GetResult(&item))) return false;
    PWSTR path = nullptr;
    if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) || !path) return false;
    bool ok = wideToUtf8(path, out_utf8, capacity, out_len);
    CoTaskMemFree(path);
    return ok;
}

extern "C" bool sweep_save_file_dialog(const uint8_t* default_name, size_t default_len, uint8_t* out_utf8, size_t capacity, size_t* out_len) {
    if (!out_utf8 || !out_len) return false;
    SweepComPtr<IFileSaveDialog> dlg;
    if (FAILED(CoCreateInstance(CLSID_FileSaveDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dlg)))) return false;
    DWORD opts = 0;
    dlg->GetOptions(&opts);
    dlg->SetOptions(opts | FOS_FORCEFILESYSTEM | FOS_OVERWRITEPROMPT);
    if (default_name && default_len > 0) {
        wchar_t wdef[512];
        if (utf8ToWide(default_name, default_len, wdef, ARRAYSIZE(wdef))) {
            dlg->SetFileName(wdef);
        }
    }
    if (FAILED(dlg->Show(sweep_native_window()))) return false;
    SweepComPtr<IShellItem> item;
    if (FAILED(dlg->GetResult(&item))) return false;
    PWSTR path = nullptr;
    if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) || !path) return false;
    bool ok = wideToUtf8(path, out_utf8, capacity, out_len);
    CoTaskMemFree(path);
    return ok;
}
