#pragma once

#include <windows.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

namespace sweep_win {

constexpr int kCommandChars = 32767;

struct Handle {
    HANDLE value = nullptr;

    Handle() = default;
    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;
    ~Handle() { close(); }

    explicit operator bool() const { return value && value != INVALID_HANDLE_VALUE; }
    void close() {
        if (*this) CloseHandle(value);
        value = nullptr;
    }
};

inline bool createKillOnCloseJob(Handle& job) {
    job.value = CreateJobObjectW(nullptr, nullptr);
    if (!job) return false;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    return SetInformationJobObject(job.value, JobObjectExtendedLimitInformation, &limits, sizeof(limits)) != FALSE;
}

inline bool openNullStdError(Handle& out, SECURITY_ATTRIBUTES& inherit) {
    out.value = CreateFileW(L"\\\\.\\NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
        &inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    return static_cast<bool>(out);
}

inline bool makeOverlappedPipe(
    Handle& parent,
    Handle& child,
    bool parentReads,
    const wchar_t* namePrefix,
    DWORD bufferBytes,
    SECURITY_ATTRIBUTES& inherit,
    LONG& sequence
) {
    wchar_t name[96];
    const DWORD pid = GetCurrentProcessId();
    const LONG id = InterlockedIncrement(&sequence);
    swprintf(name, ARRAYSIZE(name), L"\\\\.\\pipe\\%ls-%lu-%ld", namePrefix, pid, id);
    parent.value = CreateNamedPipeW(name,
        (parentReads ? PIPE_ACCESS_INBOUND : PIPE_ACCESS_OUTBOUND) | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, bufferBytes, bufferBytes, 0, nullptr);
    if (!parent) return false;
    child.value = CreateFileW(name, parentReads ? GENERIC_WRITE : GENERIC_READ, 0,
        &inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    ULONG clientPid = 0;
    return child && GetNamedPipeClientProcessId(parent.value, &clientPid) && clientPid == pid;
}

struct StdioAttributeList {
    LPPROC_THREAD_ATTRIBUTE_LIST list = nullptr;
    bool initialized = false;

    ~StdioAttributeList() {
        if (initialized) DeleteProcThreadAttributeList(list);
        free(list);
    }

    bool prepare(HANDLE (&handles)[3], HANDLE& job) {
        SIZE_T bytes = 0;
        InitializeProcThreadAttributeList(nullptr, 2, 0, &bytes);
        if (!bytes) return false;
        list = static_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(malloc(bytes));
        if (!list || !InitializeProcThreadAttributeList(list, 2, 0, &bytes)) return false;
        initialized = true;
        // Assign the kill-on-close job atomically at launch so exit cannot leave an orphan.
        return UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
            handles, sizeof(handles), nullptr, nullptr) &&
            UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &job, sizeof(job), nullptr, nullptr);
    }
};

struct CommandLine {
    wchar_t text[kCommandChars];
    size_t size = 0;

    bool put(wchar_t c) {
        if (size == ARRAYSIZE(text) - 1) return false;
        text[size++] = c;
        return true;
    }

    bool append(const wchar_t* s) {
        const size_t len = wcslen(s);
        if (len > ARRAYSIZE(text) - size - 1) return false;
        memcpy(text + size, s, len * sizeof(wchar_t));
        size += len;
        return true;
    }

    bool image(const wchar_t* path) {
        // The CRT treats argv[0] specially: quotes group the path, and backslashes are literal.
        if (!put(L'"')) return false;
        for (; *path; ++path) {
            if (*path == L'"' || !put(*path)) return false;
        }
        return put(L'"');
    }

    bool quoteArg(const wchar_t* word) {
        if (!put(L'"')) return false;
        for (;;) {
            size_t slashes = 0;
            while (*word == L'\\') { ++word; ++slashes; }
            if (!*word || *word == L'"') slashes *= 2;
            if (*word == L'"') ++slashes;
            for (size_t i = 0; i < slashes; ++i) if (!put(L'\\')) return false;
            if (!*word) return put(L'"');
            if (!put(*word++)) return false;
        }
    }

    bool arg(const wchar_t* word) {
        return put(L' ') && quoteArg(word);
    }

    wchar_t* finish() {
        text[size] = L'\0';
        return text;
    }
};

} // namespace sweep_win
