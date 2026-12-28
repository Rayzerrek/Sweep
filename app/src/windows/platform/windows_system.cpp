#include "sweep_platform.h"
#include "windows_com.h"
#include <windows.h>
#include <aclapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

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

constexpr size_t kUserPathChars = 32768;
constexpr wchar_t kConfigFile[] = L"\\config.lua";
constexpr wchar_t kSessionFile[] = L"\\session.json";
constexpr wchar_t kSessionLockFile[] = L"\\session.lock";
constexpr wchar_t kRecoveryPrefix[] = L"\\recovery-";
constexpr wchar_t kRecoverySuffix[] = L".txt";
constexpr size_t kRecoveryPrefixLen = ARRAYSIZE(kRecoveryPrefix) - 1;
constexpr size_t kRecoveryNameChars = kRecoveryPrefixLen + SWEEP_RECOVERY_KEY_BYTES + ARRAYSIZE(kRecoverySuffix);
constexpr wchar_t kWorkspaceTrustFile[] = L"\\workspace-trust.json";
constexpr wchar_t kShellProfilesFile[] = L"\\shell-profiles.json";
constexpr wchar_t kTempSuffix[] = L".tmp";
constexpr int kGuidChars = 39; // Braces and NUL.

size_t userDirectory(wchar_t (&path)[kUserPathChars]) {
    size_t len = GetEnvironmentVariableW(L"LOCALAPPDATA", path, ARRAYSIZE(path));
    if (len < 3 || len >= ARRAYSIZE(path)) return 0;
    const auto isSeparator = [](wchar_t c) { return c == L'\\' || c == L'/'; };
    const bool drive = path[1] == L':' && isSeparator(path[2]);
    const bool unc = isSeparator(path[0]) && isSeparator(path[1]);
    if (!drive && !unc) return 0;
    if (isSeparator(path[len - 1])) --len;
    constexpr wchar_t subdir[] = L"\\Sweep";
    if (len + ARRAYSIZE(subdir) - 1 + kRecoveryNameChars > ARRAYSIZE(path)) return 0;
    wmemcpy(path + len, subdir, ARRAYSIZE(subdir));
    return len + ARRAYSIZE(subdir) - 1;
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

extern "C" double sweep_time_ms(void) {
    static LARGE_INTEGER freq = {};
    static LARGE_INTEGER base = {};
    static bool initialized = false;
    static bool hasQpc = false;
    if (!initialized) {
        initialized = true;
        hasQpc = QueryPerformanceFrequency(&freq) && freq.QuadPart > 0 && QueryPerformanceCounter(&base);
    }
    if (hasQpc) {
        LARGE_INTEGER now = {};
        if (QueryPerformanceCounter(&now)) {
            return static_cast<double>(now.QuadPart - base.QuadPart) * 1000.0 / static_cast<double>(freq.QuadPart);
        }
    }
    return static_cast<double>(GetTickCount64());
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

static constexpr int kRetryFileRead = -1;

static int readFileAttempt(const wchar_t* path, bool text_only, bool stable, uint8_t** out_bytes, size_t* out_len) {
    HANDLE file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                              nullptr, OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        const DWORD err = GetLastError();
        // Atomic replace/delete-pending on NTFS can transiently surface as ACCESS_DENIED.
        return stable && (err == ERROR_SHARING_VIOLATION || err == ERROR_ACCESS_DENIED)
                   ? kRetryFileRead
                   : SWEEP_FILE_READ_FAILED;
    }
    const int interrupted = stable ? kRetryFileRead : SWEEP_FILE_READ_FAILED;
    struct CloseFile {
        HANDLE handle;
        ~CloseFile() { CloseHandle(handle); }
    } close{file};

    // A background reload must not lock out a save. Reject reads that race a
    // write instead of holding a restrictive share mode on an editor's file.
    FILE_BASIC_INFO before = {};
    const bool check_times = stable && GetFileInformationByHandleEx(file, FileBasicInfo, &before, sizeof(before));
    LARGE_INTEGER size = {};
    if (GetFileType(file) != FILE_TYPE_DISK || !GetFileSizeEx(file, &size) || size.QuadPart < 0) return SWEEP_FILE_READ_FAILED;
    const auto stillCurrent = [&] {
        if (!stable) return true;
        LARGE_INTEGER after_size;
        if (!GetFileSizeEx(file, &after_size) || after_size.QuadPart != size.QuadPart) return false;
        if (!check_times) return true;
        FILE_BASIC_INFO after;
        return GetFileInformationByHandleEx(file, FileBasicInfo, &after, sizeof(after)) &&
               after.ChangeTime.QuadPart == before.ChangeTime.QuadPart &&
               after.LastWriteTime.QuadPart == before.LastWriteTime.QuadPart;
    };
    if (size.QuadPart > 256LL * 1024LL * 1024LL) return SWEEP_FILE_TOO_LARGE;
    const size_t total = static_cast<size_t>(size.QuadPart);
    if (!total) return stillCurrent() ? SWEEP_FILE_READ_OK : interrupted;

    // Probe the same open file before allocating a full buffer for a likely binary.
    uint8_t prefix[8192];
    DWORD read_prefix = 0;
    if (text_only && total > sizeof(prefix)) {
        if (!ReadFile(file, prefix, sizeof(prefix), &read_prefix, nullptr) || read_prefix != sizeof(prefix)) return interrupted;
        if (memchr(prefix, 0, read_prefix)) return stillCurrent() ? SWEEP_FILE_CONTAINS_NUL : interrupted;
    }

    uint8_t* buf = static_cast<uint8_t*>(malloc(total));
    if (!buf) return SWEEP_FILE_READ_FAILED;
    if (read_prefix) memcpy(buf, prefix, read_prefix);
    size_t read_total = read_prefix;
    constexpr DWORD kReadChunk = 1024 * 1024;
    while (read_total < total) {
        const DWORD chunk = static_cast<DWORD>(total - read_total > kReadChunk ? kReadChunk : total - read_total);
        DWORD got = 0;
        if (!ReadFile(file, buf + read_total, chunk, &got, nullptr) || got == 0) {
            free(buf);
            return interrupted;
        }
        if (text_only && memchr(buf + read_total, 0, got)) {
            free(buf);
            return stillCurrent() ? SWEEP_FILE_CONTAINS_NUL : interrupted;
        }
        read_total += got;
    }
    if (!stillCurrent()) {
        free(buf);
        return interrupted;
    }
    *out_bytes = buf;
    *out_len = total;
    return SWEEP_FILE_READ_OK;
}

extern "C" int sweep_read_file(const uint8_t* path_utf8, size_t path_len, bool text_only, bool stable, uint8_t** out_bytes, size_t* out_len) {
    if (!out_bytes || !out_len || !path_utf8 || path_len == 0) return SWEEP_FILE_READ_FAILED;
    *out_bytes = nullptr;
    *out_len = 0;
    wchar_t path[4096];
    if (!utf8ToWide(path_utf8, path_len, path, ARRAYSIZE(path))) return SWEEP_FILE_READ_FAILED;
    for (int attempt = 0;; ++attempt) {
        const int result = readFileAttempt(path, text_only, stable, out_bytes, out_len);
        if (result != kRetryFileRead) return result;
        if (attempt == 5) return SWEEP_FILE_READ_FAILED;
        // Only background reloads retry interrupted reads while a writer finishes.
        Sleep(50);
    }
}

extern "C" void sweep_free_buffer(uint8_t* ptr) {
    free(ptr);
}

namespace {

constexpr DWORD kDocumentShare = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
constexpr DWORD kUnsupportedSaveAttributes = FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_READONLY |
                                             FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_ENCRYPTED;

struct DocumentVersion {
    BY_HANDLE_FILE_INFORMATION info;
    FILE_ID_INFO id = {};
    FILE_BASIC_INFO basic;

    bool read(HANDLE file) {
        // Atomic replacement would split hard links or risk dropping EFS encryption.
        if (GetFileType(file) != FILE_TYPE_DISK || !GetFileInformationByHandle(file, &info) ||
            info.nNumberOfLinks != 1 || (info.dwFileAttributes & kUnsupportedSaveAttributes) ||
            !GetFileInformationByHandleEx(file, FileBasicInfo, &basic, sizeof(basic))) return false;
        if (!GetFileInformationByHandleEx(file, FileIdInfo, &id, sizeof(id))) {
            const DWORD err = GetLastError();
            if (err != ERROR_INVALID_PARAMETER && err != ERROR_INVALID_FUNCTION && err != ERROR_NOT_SUPPORTED) return false;
            id = {};
        }
        return hasExtendedId() || ((info.nFileIndexHigh || info.nFileIndexLow) &&
                                   (info.nFileIndexHigh != MAXDWORD || info.nFileIndexLow != MAXDWORD));
    }

    bool hasExtendedId() const {
        constexpr FILE_ID_128 zero = {};
        return memcmp(&id.FileId, &zero, sizeof(zero)) != 0;
    }

    bool sameIdentity(const DocumentVersion& other) const {
        // Prefer 128-bit IDs for ReFS; older filesystems may only expose a 64-bit ID.
        if (hasExtendedId() || other.hasExtendedId()) {
            return id.VolumeSerialNumber == other.id.VolumeSerialNumber &&
                   memcmp(&id.FileId, &other.id.FileId, sizeof(id.FileId)) == 0;
        }
        return info.dwVolumeSerialNumber == other.info.dwVolumeSerialNumber &&
               info.nFileIndexHigh == other.info.nFileIndexHigh && info.nFileIndexLow == other.info.nFileIndexLow;
    }

    bool matches(const wchar_t* path, DWORD flags) const {
        HANDLE file = CreateFileW(path, FILE_READ_ATTRIBUTES, kDocumentShare, nullptr, OPEN_EXISTING, flags, nullptr);
        if (file == INVALID_HANDLE_VALUE) return false;
        DocumentVersion current;
        const bool same = current.read(file) && sameIdentity(current) &&
            current.info.nFileSizeHigh == info.nFileSizeHigh && current.info.nFileSizeLow == info.nFileSizeLow &&
            current.info.dwFileAttributes == info.dwFileAttributes &&
            current.basic.LastWriteTime.QuadPart == basic.LastWriteTime.QuadPart &&
            current.basic.ChangeTime.QuadPart == basic.ChangeTime.QuadPart;
        CloseHandle(file);
        return same;
    }
};

} // namespace

// The private callback lets the Windows integration test change the target after staging.
bool sweep_write_file_impl(const uint8_t* path_utf8, size_t path_len, const uint8_t* bytes, size_t len,
                           void (*beforeCommit)(const wchar_t*)) {
    if (!path_utf8 || !path_len || path_len > INT_MAX || memchr(path_utf8, 0, path_len) || (!bytes && len)) return false;
    wchar_t input[4096], fullPath[4096], resolved[4096];
    if (!utf8ToWide(path_utf8, path_len, input, ARRAYSIZE(input))) return false;
    const wchar_t* path = fullPath;
    wchar_t* name = nullptr;
    DWORD pathLen = GetFullPathNameW(input, ARRAYSIZE(fullPath), fullPath, &name);
    if (!pathLen || pathLen >= ARRAYSIZE(fullPath) || !name || wcschr(name, L':')) return false;

    const DWORD attrs = GetFileAttributesW(path);
    const bool exists = attrs != INVALID_FILE_ATTRIBUTES;
    if (!exists && GetLastError() != ERROR_FILE_NOT_FOUND) return false;
    DocumentVersion originalVersion;
    const auto& info = originalVersion.info;
    struct OriginalHandle {
        HANDLE value = INVALID_HANDLE_VALUE;
        void close() {
            if (value != INVALID_HANDLE_VALUE) CloseHandle(value);
            value = INVALID_HANDLE_VALUE;
        }
        ~OriginalHandle() { close(); }
    } original;
    PACL dacl = nullptr;
    struct SecurityDescriptor {
        PSECURITY_DESCRIPTOR value = nullptr;
        ~SecurityDescriptor() { if (value) LocalFree(value); }
    } security;
    SECURITY_DESCRIPTOR_CONTROL control = 0;
    if (exists) {
        if (attrs & (kUnsupportedSaveAttributes & ~FILE_ATTRIBUTE_REPARSE_POINT)) return false;
        original.value = CreateFileW(path, GENERIC_WRITE | READ_CONTROL | FILE_READ_ATTRIBUTES,
                                     kDocumentShare, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (original.value == INVALID_HANDLE_VALUE || !originalVersion.read(original.value)) return false;
        if (attrs & FILE_ATTRIBUTE_REPARSE_POINT) {
            // Save to the referent, not over the symbolic link itself.
            pathLen = GetFinalPathNameByHandleW(original.value, resolved, ARRAYSIZE(resolved), FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
            path = resolved;
            name = pathLen && pathLen < ARRAYSIZE(resolved) ? wcsrchr(resolved, L'\\') : nullptr;
            if (name) ++name;
        }
        const DWORD securityResult = GetSecurityInfo(original.value, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION,
                                                     nullptr, nullptr, &dacl, nullptr, &security.value);
        DWORD revision;
        const bool permissions = securityResult == ERROR_NOT_SUPPORTED ||
                                 (securityResult == ERROR_SUCCESS && GetSecurityDescriptorControl(security.value, &control, &revision));
        if (!permissions || !name || !*name || wcschr(name, L':')) return false;
    }

    wchar_t temp[ARRAYSIZE(fullPath) + kGuidChars + ARRAYSIZE(kTempSuffix)];
    const size_t dirLen = name - path;
    wmemcpy(temp, path, dirLen);
    GUID guid;
    if (FAILED(CoCreateGuid(&guid)) || StringFromGUID2(guid, temp + dirLen, kGuidChars) != kGuidChars) return false;
    wmemcpy(temp + dirLen + kGuidChars - 1, kTempSuffix, ARRAYSIZE(kTempSuffix));

    const DWORD access = GENERIC_WRITE | DELETE | (security.value ? WRITE_DAC : 0);
    HANDLE file = CreateFileW(temp, access, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    // Apply permissions before writing any document data, and don't publish a less restrictive file on failure.
    const bool permissions = !security.value || SetSecurityInfo(file, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION |
        ((control & SE_DACL_PROTECTED) ? PROTECTED_DACL_SECURITY_INFORMATION : UNPROTECTED_DACL_SECURITY_INFORMATION),
        nullptr, nullptr, dacl, nullptr) == ERROR_SUCCESS;
    size_t written = 0;
    while (permissions && written < len) {
        constexpr DWORD kWriteChunk = 0x40000000;
        const DWORD chunk = static_cast<DWORD>(len - written > kWriteChunk ? kWriteChunk : len - written);
        DWORD count = 0;
        if (!WriteFile(file, bytes + written, chunk, &count, nullptr) || count == 0) break;
        written += count;
    }

    bool ready = permissions && written == len;
    if (ready && exists) {
        FILE_BASIC_INFO basic = {};
        basic.CreationTime.LowPart = info.ftCreationTime.dwLowDateTime;
        basic.CreationTime.HighPart = static_cast<LONG>(info.ftCreationTime.dwHighDateTime);
        basic.FileAttributes = FILE_ATTRIBUTE_ARCHIVE | (info.dwFileAttributes &
            (FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM | FILE_ATTRIBUTE_NOT_CONTENT_INDEXED));
        ready = SetFileInformationByHandle(file, FileBasicInfo, &basic, sizeof(basic)) != FALSE;
    }
    bool saved = false;
    if (ready && FlushFileBuffers(file)) {
        if (beforeCommit) beforeCommit(path);
        // Commit in one rename; ReplaceFileW can move or remove the original on failure.
        alignas(FILE_RENAME_INFO) uint8_t buffer[sizeof(FILE_RENAME_INFO) + sizeof(fullPath)] = {};
        auto* rename = reinterpret_cast<FILE_RENAME_INFO*>(buffer);
        rename->ReplaceIfExists = exists;
        rename->RootDirectory = nullptr;
        rename->FileNameLength = pathLen * sizeof(wchar_t);
        wmemcpy(rename->FileName, path, pathLen + 1);
        const auto unchanged = [&] {
            return (path == fullPath || originalVersion.matches(fullPath, FILE_ATTRIBUTE_NORMAL)) &&
                   originalVersion.matches(path, FILE_FLAG_OPEN_REPARSE_POINT);
        };
        // Keep the original open through validation to prevent file ID reuse. The rename
        // takes a path, not an expected identity, so a change after validation can still win the race.
        const bool mayReplace = !exists || unchanged();
        original.close(); // A normal rename cannot replace a target held open by this handle.
        if (mayReplace) saved = SetFileInformationByHandle(file, FileRenameInfo, rename,
                                                           sizeof(FILE_RENAME_INFO) + rename->FileNameLength);
        if (mayReplace && !saved && exists && GetLastError() == ERROR_ACCESS_DENIED && unchanged()) {
            // A sharing reader can keep reading the old file after replacement.
            constexpr DWORD kReplaceIfExists = 0x1;
            constexpr DWORD kPosixSemantics = 0x2;
            rename->Flags = kReplaceIfExists | kPosixSemantics;
            saved = SetFileInformationByHandle(file, FileRenameInfoEx, rename,
                                               sizeof(FILE_RENAME_INFO) + rename->FileNameLength);
        }
        // NTFS can replace the staged creation time with a cached one during the rename.
        if (saved && exists) SetFileTime(file, &info.ftCreationTime, nullptr, nullptr);
    }
    if (!saved) {
        // Delete through the still-open handle so cleanup doesn't depend on reopening the temp.
        FILE_DISPOSITION_INFO dispose = {TRUE};
        if (!SetFileInformationByHandle(file, FileDispositionInfo, &dispose, sizeof(dispose))) {
            CloseHandle(file);
            DeleteFileW(temp);
            return false;
        }
    }
    CloseHandle(file);
    return saved;
}

extern "C" bool sweep_write_file(const uint8_t* path_utf8, size_t path_len, const uint8_t* bytes, size_t len) {
    return sweep_write_file_impl(path_utf8, path_len, bytes, len, nullptr);
}

static int readUserFile(const wchar_t* name, size_t nameChars, size_t maxBytes, uint8_t** out_bytes, size_t* out_len) {
    if (!out_bytes || !out_len) return -1;
    *out_bytes = nullptr;
    *out_len = 0;

    wchar_t path[kUserPathChars];
    const size_t dirLen = userDirectory(path);
    if (!dirLen) return -1;
    wmemcpy(path + dirLen, name, nameChars);
    HANDLE file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE,
                              nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        const DWORD err = GetLastError();
        return err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND ? 0 : -1;
    }

    LARGE_INTEGER size = {};
    if (!GetFileSizeEx(file, &size) || size.QuadPart < 0 || static_cast<uint64_t>(size.QuadPart) > maxBytes) {
        CloseHandle(file);
        return -1;
    }
    const DWORD len = static_cast<DWORD>(size.QuadPart);
    auto* bytes = static_cast<uint8_t*>(malloc(len ? len : 1));
    if (!bytes) {
        CloseHandle(file);
        return -1;
    }
    DWORD read_total = 0;
    while (read_total < len) {
        DWORD got = 0;
        if (!ReadFile(file, bytes + read_total, len - read_total, &got, nullptr) || got == 0) {
            free(bytes);
            CloseHandle(file);
            return -1;
        }
        read_total += got;
    }
    CloseHandle(file);
    *out_bytes = bytes;
    *out_len = len;
    return 1;
}

static bool atomicWrite(const wchar_t* temp, const wchar_t* path, const uint8_t* bytes, DWORD len, DWORD moveFlags) {
    HANDLE file = CreateFileW(temp, GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    bool written = true;
    DWORD written_total = 0;
    while (written_total < len) {
        DWORD wrote = 0;
        if (!WriteFile(file, bytes + written_total, len - written_total, &wrote, nullptr) || wrote == 0) {
            written = false;
            break;
        }
        written_total += wrote;
    }
    const bool flushed = written && FlushFileBuffers(file);
    const bool closed = CloseHandle(file) != FALSE;
    if (flushed && closed && MoveFileExW(temp, path, moveFlags | MOVEFILE_WRITE_THROUGH)) return true;
    DeleteFileW(temp);
    return false;
}

static bool writeUserFile(const wchar_t* name, size_t nameChars, size_t maxBytes, const uint8_t* bytes, size_t len) {
    if (!bytes || len == 0 || len > maxBytes) return false;
    wchar_t path[kUserPathChars];
    const size_t dirLen = userDirectory(path);
    if (!dirLen) return false;
    if (!CreateDirectoryW(path, nullptr) && GetLastError() != ERROR_ALREADY_EXISTS) return false;

    GUID guid;
    if (FAILED(CoCreateGuid(&guid))) return false;
    wchar_t temp[kUserPathChars];
    wmemcpy(temp, path, dirLen);
    temp[dirLen] = L'\\';
    if (StringFromGUID2(guid, temp + dirLen + 1, kGuidChars) != kGuidChars) return false;
    wmemcpy(temp + dirLen + kGuidChars, kTempSuffix, ARRAYSIZE(kTempSuffix));
    wmemcpy(path + dirLen, name, nameChars);

    return atomicWrite(temp, path, bytes, static_cast<DWORD>(len), MOVEFILE_REPLACE_EXISTING);
}

extern "C" int sweep_read_config(uint8_t** out_bytes, size_t* out_len) {
    return readUserFile(kConfigFile, ARRAYSIZE(kConfigFile), SWEEP_CONFIG_MAX_BYTES, out_bytes, out_len);
}

extern "C" bool sweep_config_path(uint8_t* out_utf8, size_t capacity, size_t* out_len) {
    if (!out_utf8 || !out_len) return false;
    wchar_t path[kUserPathChars];
    const size_t dirLen = userDirectory(path);
    if (!dirLen) return false;
    // The editor can only open files that exist, so first launch gets an empty config.
    if (!CreateDirectoryW(path, nullptr) && GetLastError() != ERROR_ALREADY_EXISTS) return false;
    wmemcpy(path + dirLen, kConfigFile, ARRAYSIZE(kConfigFile));
    HANDLE file = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                              nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file != INVALID_HANDLE_VALUE) CloseHandle(file);
    else if (GetLastError() != ERROR_FILE_EXISTS) return false;
    return wideToUtf8(path, out_utf8, capacity, out_len);
}

extern "C" int sweep_read_session(uint8_t** out_bytes, size_t* out_len) {
    return readUserFile(kSessionFile, ARRAYSIZE(kSessionFile), SWEEP_SESSION_MAX_BYTES, out_bytes, out_len);
}

extern "C" bool sweep_write_session(const uint8_t* bytes, size_t len) {
    return writeUserFile(kSessionFile, ARRAYSIZE(kSessionFile), SWEEP_SESSION_MAX_BYTES, bytes, len);
}

extern "C" void* sweep_lock_session(void) {
    wchar_t path[kUserPathChars];
    const size_t dirLen = userDirectory(path);
    if (!dirLen || (!CreateDirectoryW(path, nullptr) && GetLastError() != ERROR_ALREADY_EXISTS)) return nullptr;
    wmemcpy(path + dirLen, kSessionLockFile, ARRAYSIZE(kSessionLockFile));
    HANDLE file = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    return file == INVALID_HANDLE_VALUE ? nullptr : file;
}

extern "C" void sweep_unlock_session(void* lock) {
    if (lock) CloseHandle(lock);
}

static bool recoveryHex(wchar_t c) {
    return (c >= L'0' && c <= L'9') || (c >= L'a' && c <= L'f');
}

static bool recoveryName(const uint8_t* key, wchar_t (&name)[kRecoveryNameChars]) {
    if (!key) return false;
    wmemcpy(name, kRecoveryPrefix, kRecoveryPrefixLen);
    for (size_t i = 0; i < SWEEP_RECOVERY_KEY_BYTES; ++i) {
        if (!recoveryHex(key[i])) return false;
        name[kRecoveryPrefixLen + i] = key[i];
    }
    wmemcpy(name + kRecoveryPrefixLen + SWEEP_RECOVERY_KEY_BYTES, kRecoverySuffix, ARRAYSIZE(kRecoverySuffix));
    return true;
}

extern "C" int sweep_read_recovery(const uint8_t* key, uint8_t** out_bytes, size_t* out_len) {
    wchar_t name[kRecoveryNameChars];
    if (!recoveryName(key, name)) return -1;
    return readUserFile(name, ARRAYSIZE(name), SWEEP_RECOVERY_MAX_BYTES, out_bytes, out_len);
}

extern "C" bool sweep_write_recovery(const uint8_t* bytes, size_t len, uint8_t* out_key) {
    if ((!bytes && len > 0) || !out_key || len > SWEEP_RECOVERY_MAX_BYTES) return false;
    GUID guid;
    wchar_t guidText[kGuidChars];
    if (FAILED(CoCreateGuid(&guid)) || StringFromGUID2(guid, guidText, kGuidChars) != kGuidChars) return false;
    size_t keyLen = 0;
    for (size_t i = 1; i < kGuidChars - 2; ++i) {
        const wchar_t c = guidText[i];
        if (c != L'-') out_key[keyLen++] = static_cast<uint8_t>(c >= L'A' && c <= L'F' ? c - L'A' + L'a' : c);
    }
    wchar_t path[kUserPathChars];
    const size_t dirLen = userDirectory(path);
    wchar_t name[kRecoveryNameChars];
    if (keyLen != SWEEP_RECOVERY_KEY_BYTES || !dirLen || !recoveryName(out_key, name)) return false;
    if (!CreateDirectoryW(path, nullptr) && GetLastError() != ERROR_ALREADY_EXISTS) return false;
    wmemcpy(path + dirLen, name, ARRAYSIZE(name));

    wchar_t temp[kUserPathChars];
    const size_t suffixOffset = dirLen + kRecoveryPrefixLen + SWEEP_RECOVERY_KEY_BYTES;
    wmemcpy(temp, path, suffixOffset);
    wmemcpy(temp + suffixOffset, kTempSuffix, ARRAYSIZE(kTempSuffix));
    return atomicWrite(temp, path, bytes, static_cast<DWORD>(len), 0);
}

extern "C" void sweep_remove_recovery(const uint8_t* key) {
    wchar_t path[kUserPathChars];
    const size_t dirLen = userDirectory(path);
    wchar_t name[kRecoveryNameChars];
    if (!dirLen || !recoveryName(key, name)) return;
    wmemcpy(path + dirLen, name, ARRAYSIZE(name));
    DeleteFileW(path);
}

extern "C" void sweep_prune_recovery(const uint8_t* keys, size_t count) {
    if (!keys && count > 0) return;
    wchar_t path[kUserPathChars];
    const size_t dirLen = userDirectory(path);
    if (!dirLen) return;
    constexpr wchar_t pattern[] = L"\\recovery-*";
    wmemcpy(path + dirLen, pattern, ARRAYSIZE(pattern));
    WIN32_FIND_DATAW data;
    HANDLE search = FindFirstFileW(path, &data);
    if (search == INVALID_HANDLE_VALUE) return;
    do {
        const wchar_t* name = data.cFileName;
        if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) || wcslen(name) != kRecoveryNameChars - 2 ||
            wmemcmp(name, kRecoveryPrefix + 1, kRecoveryPrefixLen - 1) != 0) continue;
        const wchar_t* fileKey = name + kRecoveryPrefixLen - 1;
        const wchar_t* ext = fileKey + SWEEP_RECOVERY_KEY_BYTES;
        if (wcscmp(ext, kTempSuffix) != 0 && wcscmp(ext, kRecoverySuffix) != 0) continue;
        uint8_t key[SWEEP_RECOVERY_KEY_BYTES];
        size_t n = 0;
        for (; n < ARRAYSIZE(key) && recoveryHex(fileKey[n]); ++n) key[n] = static_cast<uint8_t>(fileKey[n]);
        if (n != ARRAYSIZE(key)) continue;
        bool live = false;
        if (wcscmp(ext, kRecoverySuffix) == 0) {
            for (size_t i = 0; i < count; ++i) {
                if (memcmp(key, keys + i * sizeof(key), sizeof(key)) == 0) {
                    live = true;
                    break;
                }
            }
        }
        if (!live) {
            path[dirLen] = L'\\';
            wmemcpy(path + dirLen + 1, name, kRecoveryNameChars - 1);
            DeleteFileW(path);
        }
    } while (FindNextFileW(search, &data));
    FindClose(search);
}

extern "C" int sweep_read_workspace_trust(uint8_t** out_bytes, size_t* out_len) {
    return readUserFile(kWorkspaceTrustFile, ARRAYSIZE(kWorkspaceTrustFile), SWEEP_WORKSPACE_TRUST_MAX_BYTES, out_bytes, out_len);
}

extern "C" bool sweep_write_workspace_trust(const uint8_t* bytes, size_t len) {
    return writeUserFile(kWorkspaceTrustFile, ARRAYSIZE(kWorkspaceTrustFile), SWEEP_WORKSPACE_TRUST_MAX_BYTES, bytes, len);
}

extern "C" int sweep_final_path(const uint8_t* path_utf8, size_t path_len, bool directory,
                                uint8_t* out_utf8, size_t cap, size_t* out_len) {
    wchar_t path[kUserPathChars];
    if (!path_utf8 || !path_len || path_len >= kUserPathChars || !cap || cap > kUserPathChars ||
        !utf8ToWide(path_utf8, path_len, path, ARRAYSIZE(path))) return 0;
    constexpr DWORD share = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
    HANDLE handle = CreateFileW(path, FILE_READ_ATTRIBUTES, share, nullptr, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr);
    if (handle == INVALID_HANDLE_VALUE) {
        if (directory || GetLastError() != ERROR_FILE_NOT_FOUND) return 0;
        // Never treat a dangling link as a new file in the link's parent.
        handle = CreateFileW(path, FILE_READ_ATTRIBUTES, share, nullptr, OPEN_EXISTING,
                             FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
        if (handle == INVALID_HANDLE_VALUE) return GetLastError() == ERROR_FILE_NOT_FOUND ? 2 : 0;
        CloseHandle(handle);
        return 0;
    }
    BY_HANDLE_FILE_INFORMATION info = {};
    const bool expectedType = GetFileType(handle) == FILE_TYPE_DISK && GetFileInformationByHandle(handle, &info) &&
                              ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) == directory;
    const DWORD len = expectedType ? GetFinalPathNameByHandleW(handle, path, ARRAYSIZE(path), FILE_NAME_NORMALIZED | VOLUME_NAME_DOS) : 0;
    CloseHandle(handle);
    if (!len || len >= ARRAYSIZE(path) || wcsncmp(path, L"\\\\?\\", 4) != 0) return 0;
    const wchar_t* finalPath = path + 4;
    if (wcsncmp(finalPath, L"UNC\\", 4) == 0) {
        path[6] = L'\\';
        finalPath = path + 6;
    } else if (len < 7 || path[5] != L':' || path[6] != L'\\') {
        return 0;
    }
    const int written = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, finalPath, -1,
                                            reinterpret_cast<char*>(out_utf8), static_cast<int>(cap), nullptr, nullptr);
    if (!written) return 0;
    *out_len = static_cast<size_t>(written - 1);
    return 1;
}

extern "C" int sweep_read_shell_profiles(uint8_t** out_bytes, size_t* out_len) {
    return readUserFile(kShellProfilesFile, ARRAYSIZE(kShellProfilesFile), SWEEP_SHELL_PROFILES_MAX_BYTES, out_bytes, out_len);
}

extern "C" bool sweep_write_shell_profiles(const uint8_t* bytes, size_t len) {
    return writeUserFile(kShellProfilesFile, ARRAYSIZE(kShellProfilesFile), SWEEP_SHELL_PROFILES_MAX_BYTES, bytes, len);
}

extern "C" SweepPathKind sweep_path_kind(const uint8_t* path_utf8, size_t path_len) {
    wchar_t wpath[4096];
    if (!utf8ToWide(path_utf8, path_len, wpath, ARRAYSIZE(wpath))) return SWEEP_PATH_MISSING;
    const DWORD attr = GetFileAttributesW(wpath);
    if (attr == INVALID_FILE_ATTRIBUTES) return SWEEP_PATH_MISSING;
    return attr & FILE_ATTRIBUTE_DIRECTORY ? SWEEP_PATH_DIRECTORY : SWEEP_PATH_FILE;
}

extern "C" bool sweep_path_is_dir(const uint8_t* path_utf8, size_t path_len) {
    return sweep_path_kind(path_utf8, path_len) == SWEEP_PATH_DIRECTORY;
}

extern "C" bool sweep_path_exists(const uint8_t* path_utf8, size_t path_len) {
    return sweep_path_kind(path_utf8, path_len) != SWEEP_PATH_MISSING;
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

extern "C" bool sweep_create_file(const uint8_t* path_utf8, size_t path_len) {
    if (!path_utf8 || path_len == 0) return false;
    wchar_t wpath[4096];
    if (!utf8ToWide(path_utf8, path_len, wpath, ARRAYSIZE(wpath))) return false;
    HANDLE file = CreateFileW(wpath, GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    CloseHandle(file);
    return true;
}

extern "C" bool sweep_create_dir(const uint8_t* path_utf8, size_t path_len, bool exclusive) {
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
    if (exclusive) return false;
    const DWORD attr = GetFileAttributesW(wpath);
    return attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_DIRECTORY) != 0;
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

static void normalizeDirPath(wchar_t* path) {
    for (wchar_t* p = path; *p; ++p) {
        if (*p == L'/') *p = L'\\';
    }
    size_t len = wcslen(path);
    while (len > 3 && path[len - 1] == L'\\') {
        path[--len] = 0;
    }
}

extern "C" bool sweep_restore_deleted_path(const uint8_t* path_utf8, size_t path_len) {
    if (!path_utf8 || path_len == 0) return false;
    wchar_t target[4096] = {};
    if (!utf8ToWide(path_utf8, path_len, target, ARRAYSIZE(target))) return false;
    normalizeDirPath(target);
    if (GetFileAttributesW(target) != INVALID_FILE_ATTRIBUTES) return false;

    const wchar_t* sep = wcsrchr(target, L'\\');
    if (!sep || !sep[1]) return false;
    wchar_t target_dir[4096] = {};
    const size_t dir_len = (sep == target + 2 && target[1] == L':') ? 3 : static_cast<size_t>(sep - target);
    if (dir_len >= ARRAYSIZE(target_dir)) return false;
    wmemcpy(target_dir, target, dir_len);
    target_dir[dir_len] = 0;
    const wchar_t* target_name = sep + 1;

    PIDLIST_ABSOLUTE bin_pidl = nullptr;
    if (FAILED(SHGetFolderLocation(nullptr, CSIDL_BITBUCKET, nullptr, 0, &bin_pidl)) || !bin_pidl) return false;
    SweepComPtr<IShellFolder> desktop;
    SweepComPtr<IShellFolder> bin;
    const bool bound = SUCCEEDED(SHGetDesktopFolder(&desktop)) && desktop &&
        SUCCEEDED(desktop->BindToObject(bin_pidl, nullptr, IID_PPV_ARGS(&bin))) && bin;
    ILFree(bin_pidl);
    if (!bound) return false;

    SweepComPtr<IEnumIDList> enumerator;
    if (FAILED(bin->EnumObjects(nullptr, SHCONTF_FOLDERS | SHCONTF_NONFOLDERS | SHCONTF_INCLUDEHIDDEN, &enumerator)) || !enumerator) {
        return false;
    }

    // System.FileName preserves the original extension even when Explorer hides it.
    static constexpr PROPERTYKEY kPropFileName = {
        { 0x41CF5AE0, 0xF75A, 0x4806, { 0xBD, 0x87, 0x59, 0xC7, 0xD9, 0x24, 0x8E, 0xB9 } }, 100
    };
    // PSGUID_DISPLACED {9B174B33-40FF-11D2-A27E-00C04FC30871}: pid 2 = original dir, pid 3 = deletion time.
    static constexpr PROPERTYKEY kPropOrigLoc = {
        { 0x9B174B33, 0x40FF, 0x11D2, { 0xA2, 0x7E, 0x00, 0xC0, 0x4F, 0xC3, 0x08, 0x71 } }, 2
    };
    static constexpr PROPERTYKEY kPropDateDeleted = {
        { 0x9B174B33, 0x40FF, 0x11D2, { 0xA2, 0x7E, 0x00, 0xC0, 0x4F, 0xC3, 0x08, 0x71 } }, 3
    };

    PITEMID_CHILD best_pidl = nullptr;
    uint64_t best_time = 0;
    PITEMID_CHILD item_pidl = nullptr;
    ULONG fetched = 0;
    while (enumerator->Next(1, &item_pidl, &fetched) == S_OK && fetched == 1 && item_pidl) {
        bool matched = false;
        uint64_t del_time = 0;
        SweepComPtr<IShellItem2> item;
        if (SUCCEEDED(SHCreateItemWithParent(nullptr, bin.Get(), item_pidl, IID_PPV_ARGS(&item))) && item) {
            PWSTR item_name = nullptr;
            const bool same_name = SUCCEEDED(item->GetString(kPropFileName, &item_name)) &&
                item_name && _wcsicmp(item_name, target_name) == 0;
            CoTaskMemFree(item_name);
            if (same_name) {
                PWSTR orig_dir = nullptr;
                if (SUCCEEDED(item->GetString(kPropOrigLoc, &orig_dir)) && orig_dir) {
                    normalizeDirPath(orig_dir);
                    matched = _wcsicmp(orig_dir, target_dir) == 0;
                }
                CoTaskMemFree(orig_dir);
                FILETIME ft = {};
                if (matched && SUCCEEDED(item->GetFileTime(kPropDateDeleted, &ft))) {
                    del_time = (static_cast<uint64_t>(ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
                }
            }
        }
        if (matched && (!best_pidl || del_time >= best_time)) {
            if (best_pidl) ILFree(best_pidl);
            best_pidl = item_pidl;
            best_time = del_time;
        } else {
            ILFree(item_pidl);
        }
    }

    if (!best_pidl) return false;
    PCUITEMID_CHILD child = best_pidl;
    SweepComPtr<IContextMenu> cm;
    bool restored = false;
    if (SUCCEEDED(bin->GetUIObjectOf(sweep_native_window(), 1, &child, IID_IContextMenu, nullptr, reinterpret_cast<void**>(&cm))) && cm) {
        CMINVOKECOMMANDINFO ici = {};
        ici.cbSize = sizeof(ici);
        ici.fMask = CMIC_MASK_FLAG_NO_UI;
        ici.hwnd = sweep_native_window();
        ici.lpVerb = "undelete";
        ici.nShow = SW_HIDE;
        restored = SUCCEEDED(cm->InvokeCommand(&ici)) && GetFileAttributesW(target) != INVALID_FILE_ATTRIBUTES;
    }
    ILFree(best_pidl);
    return restored;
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

extern "C" bool sweep_open_web_url(const uint8_t* url_utf8, size_t len) {
    wchar_t url[4097];
    if (!url_utf8 || len > 4096) return false;
    auto* bytes = reinterpret_cast<const char*>(url_utf8);
    const size_t scheme_len = len > 8 && _strnicmp(bytes, "https://", 8) == 0 ? 8
        : len > 7 && _strnicmp(bytes, "http://", 7) == 0 ? 7 : 0;
    if (!scheme_len || strchr("/?#", bytes[scheme_len])) return false;
    for (size_t i = scheme_len; i < len; ++i) {
        if (url_utf8[i] <= ' ' || url_utf8[i] == 0x7f || url_utf8[i] == '\\') return false;
    }
    const int written = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes, static_cast<int>(len), url, ARRAYSIZE(url) - 1);
    if (written <= 0) return false;
    url[written] = 0;
    return reinterpret_cast<INT_PTR>(ShellExecuteW(sweep_native_window(), L"open", url, nullptr, nullptr, SW_SHOWNORMAL)) > 32;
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
    if (h == INVALID_HANDLE_VALUE) return GetLastError() == ERROR_FILE_NOT_FOUND;

    size_t cap = 32;
    size_t count = 0;
    auto* list = static_cast<SweepDirEntry*>(calloc(cap, sizeof(SweepDirEntry)));
    size_t slabCap = 1024;
    size_t slabUsed = 0;
    auto* slab = static_cast<uint8_t*>(malloc(slabCap));
    if (!list || !slab) {
        free(list);
        free(slab);
        FindClose(h);
        return false;
    }

    do {
        if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
        const int bytes = WideCharToMultiByte(CP_UTF8, 0, fd.cFileName, -1, nullptr, 0, nullptr, nullptr);
        if (bytes <= 1) continue;
        if (count == cap) {
            cap *= 2;
            auto* grown = static_cast<SweepDirEntry*>(realloc(list, cap * sizeof(SweepDirEntry)));
            if (!grown) {
                free(slab);
                free(list);
                FindClose(h);
                return false;
            }
            list = grown;
        }
        const size_t need = static_cast<size_t>(bytes);
        if (slabUsed + need > slabCap) {
            size_t nextCap = slabCap * 2;
            while (nextCap < slabUsed + need) nextCap *= 2;
            auto* grownSlab = static_cast<uint8_t*>(realloc(slab, nextCap));
            if (!grownSlab) {
                free(slab);
                free(list);
                FindClose(h);
                return false;
            }
            slab = grownSlab;
            slabCap = nextCap;
        }
        WideCharToMultiByte(CP_UTF8, 0, fd.cFileName, -1, reinterpret_cast<char*>(slab + slabUsed), bytes, nullptr, nullptr);
        list[count].name = reinterpret_cast<uint8_t*>(static_cast<uintptr_t>(slabUsed));
        list[count].name_len = static_cast<size_t>(bytes - 1);
        list[count].is_dir = (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
        slabUsed += need;
        count++;
    } while (FindNextFileW(h, &fd));

    const DWORD endError = GetLastError();
    FindClose(h);
    if (endError != ERROR_NO_MORE_FILES || count == 0) {
        free(slab);
        free(list);
        return endError == ERROR_NO_MORE_FILES;
    }
    for (size_t i = 0; i < count; ++i) {
        list[i].name = slab + reinterpret_cast<uintptr_t>(list[i].name);
    }
    *out_entries = list;
    *out_count = count;
    return true;
}

extern "C" void sweep_free_dir_entries(SweepDirEntry* entries, size_t count) {
    if (!entries) return;
    if (count > 0) free(entries[0].name);
    free(entries);
}

extern "C" bool sweep_current_dir(uint8_t* out_utf8, size_t cap, size_t* out_len) {
    wchar_t wdir[4096];
    DWORD n = GetCurrentDirectoryW(ARRAYSIZE(wdir), wdir);
    if (!n || n >= ARRAYSIZE(wdir)) return false;
    return wideToUtf8(wdir, out_utf8, cap, out_len);
}

namespace {

INIT_ONCE gArgsOnce = INIT_ONCE_STATIC_INIT;
LPWSTR* gCachedArgv = nullptr;
int gCachedArgc = 0;

BOOL CALLBACK initArgsCallback(PINIT_ONCE, PVOID, PVOID*) {
    gCachedArgv = CommandLineToArgvW(GetCommandLineW(), &gCachedArgc);
    return TRUE;
}

void ensureCachedArgs() {
    InitOnceExecuteOnce(&gArgsOnce, initArgsCallback, nullptr, nullptr);
}

} // namespace

extern "C" size_t sweep_get_args_count(void) {
    ensureCachedArgs();
    return gCachedArgc > 0 ? static_cast<size_t>(gCachedArgc) : 0;
}

extern "C" bool sweep_get_arg(size_t index, uint8_t* out_utf8, size_t cap, size_t* out_len) {
    ensureCachedArgs();
    if (!gCachedArgv || index >= static_cast<size_t>(gCachedArgc)) return false;
    return wideToUtf8(gCachedArgv[index], out_utf8, cap, out_len);
}

static bool runFileDialog(
    REFCLSID clsid,
    DWORD extraFlags,
    const uint8_t* default_name,
    size_t default_len,
    uint8_t* out_utf8,
    size_t capacity,
    size_t* out_len
) {
    if (!out_utf8 || !out_len) return false;
    SweepComPtr<IFileDialog> dlg;
    if (FAILED(CoCreateInstance(clsid, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dlg)))) return false;
    DWORD opts = 0;
    dlg->GetOptions(&opts);
    dlg->SetOptions(opts | FOS_FORCEFILESYSTEM | extraFlags);
    if (default_name && default_len > 0) {
        wchar_t wdef[512];
        if (utf8ToWide(default_name, default_len, wdef, ARRAYSIZE(wdef))) {
            dlg->SetFileName(wdef);
        }
    }
    if (HWND owner = sweep_native_window()) SendMessageW(owner, WM_CANCELMODE, 0, 0);
    if (FAILED(dlg->Show(sweep_native_window()))) return false;
    SweepComPtr<IShellItem> item;
    if (FAILED(dlg->GetResult(&item))) return false;
    PWSTR path = nullptr;
    if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) || !path) return false;
    bool ok = wideToUtf8(path, out_utf8, capacity, out_len);
    CoTaskMemFree(path);
    return ok;
}

extern "C" bool sweep_open_file_dialog(uint8_t* out_utf8, size_t capacity, size_t* out_len) {
    return runFileDialog(CLSID_FileOpenDialog, FOS_FILEMUSTEXIST, nullptr, 0, out_utf8, capacity, out_len);
}

extern "C" bool sweep_open_folder_dialog(uint8_t* out_utf8, size_t capacity, size_t* out_len) {
    return runFileDialog(CLSID_FileOpenDialog, FOS_PICKFOLDERS | FOS_PATHMUSTEXIST, nullptr, 0, out_utf8, capacity, out_len);
}

extern "C" bool sweep_save_file_dialog(const uint8_t* default_name, size_t default_len, uint8_t* out_utf8, size_t capacity, size_t* out_len) {
    return runFileDialog(CLSID_FileSaveDialog, FOS_OVERWRITEPROMPT, default_name, default_len, out_utf8, capacity, out_len);
}

extern "C" int sweep_theme_preference(void) {
    wchar_t value[16] = {};
    DWORD bytes = sizeof(value);
    if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Sweep", L"Theme", RRF_RT_REG_SZ, nullptr, value, &bytes) != ERROR_SUCCESS) {
        return -1;
    }
    if (_wcsicmp(value, L"dark") == 0) return 0;
    if (_wcsicmp(value, L"light") == 0) return 1;
    if (_wcsicmp(value, L"auto") == 0) return 2;
    return -1;
}

extern "C" bool sweep_set_theme_preference(int32_t mode) {
    const wchar_t* value = mode == 1 ? L"light" : (mode == 2 ? L"auto" : L"dark");
    const DWORD bytes = static_cast<DWORD>((wcslen(value) + 1) * sizeof(wchar_t));
    return RegSetKeyValueW(HKEY_CURRENT_USER, L"Software\\Sweep", L"Theme", REG_SZ, value, bytes) == ERROR_SUCCESS;
}

extern "C" bool sweep_system_uses_dark_theme(void) {
    DWORD appsUseLightTheme = 0;
    DWORD bytes = sizeof(appsUseLightTheme);
    if (RegGetValueW(HKEY_CURRENT_USER,
                     L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                     L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &appsUseLightTheme, &bytes) == ERROR_SUCCESS) {
        return appsUseLightTheme == 0;
    }
    return true;
}
