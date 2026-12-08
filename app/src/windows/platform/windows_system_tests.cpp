#include "sweep_platform.h"
#include <windows.h>
#include <aclapi.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

HWND sweep_native_window() { return nullptr; }

bool sweep_write_file_impl(const uint8_t* path_utf8, size_t path_len, const uint8_t* bytes, size_t len,
                           void (*beforeCommit)(const wchar_t*));

static bool writeDocument(const wchar_t* path, const void* bytes, size_t len,
                          void (*beforeCommit)(const wchar_t*) = nullptr) {
    char utf8[MAX_PATH * 3];
    const int count = WideCharToMultiByte(CP_UTF8, 0, path, -1, utf8, sizeof(utf8), nullptr, nullptr);
    if (count <= 0) return false;
    const auto* name = reinterpret_cast<const uint8_t*>(utf8);
    const auto* data = static_cast<const uint8_t*>(bytes);
    return beforeCommit ? sweep_write_file_impl(name, count - 1, data, len, beforeCommit) :
                          sweep_write_file(name, count - 1, data, len);
}

static bool hasContents(const wchar_t* path, const char* expected) {
    char utf8[MAX_PATH * 3];
    const int count = WideCharToMultiByte(CP_UTF8, 0, path, -1, utf8, sizeof(utf8), nullptr, nullptr);
    uint8_t* bytes = nullptr;
    size_t len = 0;
    const bool success = count > 0 && sweep_read_file(reinterpret_cast<const uint8_t*>(utf8), count - 1,
                                                      false, false, &bytes, &len) == SWEEP_FILE_READ_OK;
    const bool equal = success && len == strlen(expected) && (!len || memcmp(bytes, expected, len) == 0);
    sweep_free_buffer(bytes);
    return equal;
}

static bool failedWriteKeepsOriginal(const wchar_t* path) {
    if (!writeDocument(path, "original", 8)) return false;
    // Force WriteFile to fail without exhausting the disk or injecting a mock.
    void* inaccessible = VirtualAlloc(nullptr, 4096, MEM_RESERVE | MEM_COMMIT, PAGE_NOACCESS);
    if (!inaccessible) return false;
    const bool failed = !writeDocument(path, inaccessible, 4096);
    VirtualFree(inaccessible, 0, MEM_RELEASE);
    return failed && hasContents(path, "original");
}

static bool replacedDestinationKeepsNewFile(const wchar_t* path) {
    if (!writeDocument(path, "original", 8)) return false;
    const bool saved = writeDocument(path, "staged", 6, [](const wchar_t* target) {
        wchar_t parked[MAX_PATH];
        if (swprintf(parked, ARRAYSIZE(parked), L"%ls.old", target) < 0 || !MoveFileW(target, parked)) return;
        writeDocument(target, "external", 8);
        DeleteFileW(parked);
    });
    return !saved && hasContents(path, "external");
}

static bool editedDestinationKeepsExternalChanges(const wchar_t* path) {
    if (!writeDocument(path, "original", 8)) return false;
    const bool saved = writeDocument(path, "staged", 6, [](const wchar_t* target) {
        HANDLE file = CreateFileW(target, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                  nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (file == INVALID_HANDLE_VALUE) return;
        constexpr char bytes[] = "external edit";
        DWORD written;
        WriteFile(file, bytes, sizeof(bytes) - 1, &written, nullptr);
        CloseHandle(file);
    });
    return !saved && hasContents(path, "external edit");
}

static bool newDestinationKeepsExternalFile(const wchar_t* path) {
    if (!DeleteFileW(path)) return false;
    const bool saved = writeDocument(path, "staged", 6, [](const wchar_t* target) {
        writeDocument(target, "external", 8);
    });
    return !saved && hasContents(path, "external");
}

static bool lockedDestinationKeepsOriginal(const wchar_t* path) {
    if (!writeDocument(path, "original", 8)) return false;
    HANDLE reader = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                                OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (reader == INVALID_HANDLE_VALUE) return false;
    const bool failed = !writeDocument(path, "replacement", 11);
    CloseHandle(reader);
    return failed && hasContents(path, "original");
}

static bool sharingReaderSeesOriginal(const wchar_t* path) {
    if (!writeDocument(path, "original", 8)) return false;
    HANDLE reader = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (reader == INVALID_HANDLE_VALUE) return false;
    char bytes[8];
    DWORD got = 0;
    const bool saved = writeDocument(path, "replacement", 11) &&
                       ReadFile(reader, bytes, sizeof(bytes), &got, nullptr) && got == sizeof(bytes) &&
                       memcmp(bytes, "original", sizeof(bytes)) == 0;
    CloseHandle(reader);
    return saved && hasContents(path, "replacement");
}

static bool hardLinkIsNotBroken(const wchar_t* dir, const wchar_t* path) {
    wchar_t alias[MAX_PATH];
    if (swprintf(alias, ARRAYSIZE(alias), L"%ls\\alias.txt", dir) < 0 || !writeDocument(path, "original", 8) ||
        !CreateHardLinkW(alias, path, nullptr)) return false;
    const bool preserved = !writeDocument(path, "replacement", 11) &&
                           hasContents(path, "original") && hasContents(alias, "original");
    return DeleteFileW(alias) && preserved;
}

static bool encryptedFileKeepsEfs(const wchar_t* path) {
    if (!writeDocument(path, "original", 8)) return false;
    if (!EncryptFileW(path)) {
        const DWORD error = GetLastError();
        if (error != ERROR_NOT_SUPPORTED && error != ERROR_VOLUME_NOT_SUPPORT_EFS &&
            error != ERROR_EFS_DISABLED && error != ERROR_ACCESS_DENIED) return false;
        fputs("Skipping encrypted-file test: EFS unavailable\n", stderr);
        return true;
    }
    const DWORD attrs = GetFileAttributesW(path);
    const bool refused = !writeDocument(path, "replacement", 11);
    const DWORD after = GetFileAttributesW(path);
    return DecryptFileW(path, 0) && refused && attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_ENCRYPTED) &&
           after != INVALID_FILE_ATTRIBUTES && (after & FILE_ATTRIBUTE_ENCRYPTED) && hasContents(path, "original");
}

static bool symbolicLinkKeepsReferent(const wchar_t* dir, const wchar_t* path) {
    wchar_t alias[MAX_PATH];
    if (swprintf(alias, ARRAYSIZE(alias), L"%ls\\symlink.txt", dir) < 0 || !writeDocument(path, "original", 8)) return false;
    if (!CreateSymbolicLinkW(alias, L"document.txt", SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE)) {
        if (GetLastError() != ERROR_PRIVILEGE_NOT_HELD) return false;
        fputs("Skipping symbolic-link test: creation privilege unavailable\n", stderr);
        return true;
    }
    const bool preserved = writeDocument(alias, "replacement", 11) && hasContents(path, "replacement") &&
                           (GetFileAttributesW(alias) & FILE_ATTRIBUTE_REPARSE_POINT);
    return DeleteFileW(alias) && preserved;
}

static bool overwriteKeepsMetadata(const wchar_t* path) {
    if (!writeDocument(path, "original", 8) || !SetFileAttributesW(path, FILE_ATTRIBUTE_HIDDEN)) return false;
    HANDLE file = CreateFileW(path, FILE_WRITE_ATTRIBUTES | READ_CONTROL | WRITE_DAC, 0, nullptr, OPEN_EXISTING, 0, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    const FILETIME created = {0, 0x01c00000};
    const bool dated = SetFileTime(file, &created, nullptr, nullptr) != FALSE;
    PACL dacl = nullptr;
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    const bool protectedDacl = GetSecurityInfo(file, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION,
                                              nullptr, nullptr, &dacl, nullptr, &descriptor) == ERROR_SUCCESS &&
        SetSecurityInfo(file, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                        nullptr, nullptr, dacl, nullptr) == ERROR_SUCCESS;
    if (descriptor) LocalFree(descriptor);
    CloseHandle(file);
    if (!dated || !protectedDacl || !writeDocument(path, nullptr, 0) || !hasContents(path, "")) return false;
    WIN32_FILE_ATTRIBUTE_DATA info;
    if (!GetFileAttributesExW(path, GetFileExInfoStandard, &info) ||
        !(info.dwFileAttributes & FILE_ATTRIBUTE_HIDDEN) || CompareFileTime(&info.ftCreationTime, &created) != 0) return false;
    SECURITY_DESCRIPTOR_CONTROL control;
    DWORD revision;
    descriptor = nullptr;
    const bool retained = GetNamedSecurityInfoW(path, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION,
                                               nullptr, nullptr, &dacl, nullptr, &descriptor) == ERROR_SUCCESS &&
        GetSecurityDescriptorControl(descriptor, &control, &revision) && (control & SE_DACL_PROTECTED);
    if (descriptor) LocalFree(descriptor);
    return retained;
}

int main() {
    wchar_t root[MAX_PATH], dir[MAX_PATH], path[MAX_PATH];
    const DWORD rootLen = GetTempPathW(ARRAYSIZE(root), root);
    if (!rootLen || rootLen >= ARRAYSIZE(root) || !GetTempFileNameW(root, L"swp", 0, dir) ||
        !DeleteFileW(dir) || !CreateDirectoryW(dir, nullptr) ||
        swprintf(path, ARRAYSIZE(path), L"%ls\\document.txt", dir) < 0) {
        fputs("Could not create document test fixture\n", stderr);
        return 1;
    }

    const bool preserved = failedWriteKeepsOriginal(path);
    if (!preserved) fputs("Failed write did not preserve original contents\n", stderr);
    const bool replaced = replacedDestinationKeepsNewFile(path);
    if (!replaced) fputs("Save overwrote a destination replaced during staging\n", stderr);
    const bool edited = editedDestinationKeepsExternalChanges(path);
    if (!edited) fputs("Save overwrote an in-place edit made during staging\n", stderr);
    const bool created = newDestinationKeepsExternalFile(path);
    if (!created) fputs("Save overwrote a file created at the destination during staging\n", stderr);
    const bool locked = lockedDestinationKeepsOriginal(path);
    if (!locked) fputs("Rename against a locked destination did not preserve original contents\n", stderr);
    const bool sharingReader = sharingReaderSeesOriginal(path);
    if (!sharingReader) fputs("An open sharing reader blocked save or saw the replacement\n", stderr);
    const bool hardLink = hardLinkIsNotBroken(dir, path);
    if (!hardLink) fputs("Save did not preserve hard links\n", stderr);
    const bool encrypted = encryptedFileKeepsEfs(path);
    if (!encrypted) fputs("Save did not preserve an EFS-encrypted file\n", stderr);
    const bool symbolicLink = symbolicLinkKeepsReferent(dir, path);
    if (!symbolicLink) fputs("Save through a symbolic link did not update its referent\n", stderr);
    const bool metadata = overwriteKeepsMetadata(path);
    if (!metadata) fputs("Empty overwrite did not preserve document metadata\n", stderr);
    DeleteFileW(path);
    const bool clean = RemoveDirectoryW(dir) != FALSE;
    if (!clean) fputs("Document test directory still contains temporary files\n", stderr);
    return preserved && replaced && edited && created && locked && sharingReader && hardLink && encrypted &&
           symbolicLink && metadata && clean ? 0 : 1;
}
