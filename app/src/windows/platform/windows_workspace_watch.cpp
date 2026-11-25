#include "sweep_platform.h"
#include <windows.h>
#include <stdlib.h>

namespace {

constexpr DWORD kBatchMs = 120;

struct Watch {
    HWND window;
    UINT message;
    WPARAM generation;
    SweepWorkspacePathFilter affects_index;
    HANDLE stop;
    wchar_t path[4096];
};

void destroyWatch(Watch* watch) {
    if (watch->stop) CloseHandle(watch->stop);
    free(watch);
}

struct Handle {
    HANDLE value;
    ~Handle() { if (value && value != INVALID_HANDLE_VALUE) CloseHandle(value); }
};

bool affectsIndex(const Watch& watch, const BYTE* buffer, DWORD size) {
    // An overflow loses individual names, so the only safe recovery is a rescan.
    if (size == 0) return true;
    constexpr size_t header = offsetof(FILE_NOTIFY_INFORMATION, FileName);
    for (size_t offset = 0; size - offset >= header;) {
        const auto& entry = *reinterpret_cast<const FILE_NOTIFY_INFORMATION*>(buffer + offset);
        if (entry.FileNameLength > size - offset - header || entry.FileNameLength % sizeof(wchar_t)) return true;
        if (watch.affects_index(reinterpret_cast<const uint16_t*>(entry.FileName), entry.FileNameLength / sizeof(wchar_t))) return true;
        if (entry.NextEntryOffset == 0) return false;
        if (entry.NextEntryOffset < header || entry.NextEntryOffset > size - offset || entry.NextEntryOffset % sizeof(DWORD)) return true;
        offset += entry.NextEntryOffset;
    }
    return true;
}

bool runWatch(const Watch& watch) {
    Handle dir{CreateFileW(watch.path, FILE_LIST_DIRECTORY, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                          nullptr, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, nullptr)};
    if (dir.value == INVALID_HANDLE_VALUE) return false;
    Handle changed{CreateEventW(nullptr, TRUE, FALSE, nullptr)};
    if (!changed.value) return false;

    // 64 KiB is also the maximum notification buffer on network shares.
    alignas(DWORD) BYTE buffer[64 * 1024];
    const HANDLE events[] = {watch.stop, changed.value};
    bool armed = false;
    ULONGLONG deadline = 0;
    while (WaitForSingleObject(watch.stop, 0) == WAIT_TIMEOUT) {
        OVERLAPPED read = {};
        read.hEvent = changed.value;
        ResetEvent(changed.value);
        if (!ReadDirectoryChangesW(dir.value, buffer, sizeof(buffer), TRUE,
                                   FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME,
                                   nullptr, &read, nullptr)) {
            if (armed) PostMessageW(watch.window, watch.message, watch.generation, 1);
            break;
        }
        // Start the initial scan only once the kernel can report concurrent changes.
        if (!armed) {
            armed = true;
            PostMessageW(watch.window, watch.message, watch.generation, 1);
        }

        for (;;) {
            const auto now = GetTickCount64();
            if (deadline && now >= deadline) {
                PostMessageW(watch.window, watch.message, watch.generation, 1);
                deadline = 0;
            }
            const auto result = WaitForMultipleObjects(ARRAYSIZE(events), events, FALSE,
                                                        deadline ? static_cast<DWORD>(deadline - now) : INFINITE);
            if (result == WAIT_TIMEOUT) continue;
            DWORD bytes = 0;
            if (result != WAIT_OBJECT_0 + 1) {
                // The overlapped request owns the buffer until cancellation completes.
                CancelIoEx(dir.value, &read);
                GetOverlappedResult(dir.value, &read, &bytes, TRUE);
                return armed;
            }
            const BOOL ok = GetOverlappedResult(dir.value, &read, &bytes, FALSE);
            if (!ok && GetLastError() != ERROR_NOTIFY_ENUM_DIR) {
                PostMessageW(watch.window, watch.message, watch.generation, 1);
                return armed;
            }
            if (!deadline && (!ok || affectsIndex(watch, buffer, bytes))) deadline = GetTickCount64() + kBatchMs;
            break;
        }
    }
    return armed;
}

DWORD WINAPI watchThread(void* arg) {
    auto* watch = static_cast<Watch*>(arg);
    if (!runWatch(*watch) && WaitForSingleObject(watch->stop, 0) == WAIT_TIMEOUT)
        PostMessageW(watch->window, watch->message, watch->generation, 0);
    destroyWatch(watch);
    return 0;
}

} // namespace

HANDLE sweep_start_workspace_watch_internal(HWND window, UINT message, WPARAM generation,
                                            const uint8_t* path, size_t len, SweepWorkspacePathFilter filter) {
    if (!path || len == 0 || len > 4096) return nullptr;
    auto* watch = static_cast<Watch*>(malloc(sizeof(Watch)));
    if (!watch) return nullptr;
    watch->window = window;
    watch->message = message;
    watch->generation = generation;
    watch->affects_index = filter;
    watch->stop = nullptr;
    const int written = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, reinterpret_cast<const char*>(path),
                                           static_cast<int>(len), watch->path, ARRAYSIZE(watch->path) - 1);
    if (!written) {
        destroyWatch(watch);
        return nullptr;
    }
    watch->path[written] = 0;
    // Separate handles let the UI signal shutdown without joining directory I/O.
    Handle stop{CreateEventW(nullptr, TRUE, FALSE, nullptr)};
    if (!stop.value || !DuplicateHandle(GetCurrentProcess(), stop.value, GetCurrentProcess(), &watch->stop,
                                        0, FALSE, DUPLICATE_SAME_ACCESS)) {
        destroyWatch(watch);
        return nullptr;
    }
    Handle thread{CreateThread(nullptr, 0, watchThread, watch, 0, nullptr)};
    if (!thread.value) {
        destroyWatch(watch);
        return nullptr;
    }
    const HANDLE result = stop.value;
    stop.value = nullptr;
    return result;
}
