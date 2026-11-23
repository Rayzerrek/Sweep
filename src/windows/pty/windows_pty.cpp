#include "sweep_platform.h"
#include "windows_conpty.h"
#include <windows.h>
#include <stdlib.h>
#include <string.h>

HWND sweep_native_window();

#ifndef WM_APP_PTY_OUTPUT
#define WM_APP_PTY_OUTPUT (WM_APP + 1)
#define WM_APP_PTY_EXITED (WM_APP + 2)
#endif

struct InputRing {
    uint8_t data[262144];
    size_t head = 0;
    size_t tail = 0;
    size_t count = 0;

    bool push(const uint8_t* bytes, size_t len) {
        if (len == 0) return true;
        if (len > sizeof(data) - count) return false;
        for (size_t i = 0; i < len; ++i) {
            data[tail] = bytes[i];
            tail = (tail + 1) % sizeof(data);
        }
        count += len;
        return true;
    }

    size_t pop(uint8_t* out, size_t max_len) {
        size_t take = count < max_len ? count : max_len;
        for (size_t i = 0; i < take; ++i) {
            out[i] = data[head];
            head = (head + 1) % sizeof(data);
        }
        count -= take;
        return take;
    }
};

struct SweepPty {
    uint32_t token;
    HWND window;
    SweepPty* next;
    HANDLE input;
    HANDLE output;
    HANDLE process;
    HANDLE job;
    HANDLE reader;
    HANDLE writer;
    HANDLE exitWatcher;
    HANDLE outputConsumed;
    HANDLE inputReady;
    HPCON console;
    SweepConptyApi conpty;
    CRITICAL_SECTION inputLock;
    InputRing inputQueue;
    uint8_t outputBuffer[65536];
    DWORD outputLength;
    volatile LONG stopping;
    volatile LONG outputPending;
};

static SweepPty* sessions = nullptr;
static SRWLOCK closingLock = SRWLOCK_INIT;
static CONDITION_VARIABLE closingChanged = CONDITION_VARIABLE_INIT;
static SweepPty* closingHead = nullptr;
static SweepPty* closingTail = nullptr;
static HANDLE reapers[2] = {};
static size_t closingRunning = 0;
static size_t closingCount = 0;

static SweepPty* findSession(uint32_t token) {
    for (SweepPty* s = sessions; s; s = s->next) {
        if (s->token == token) return s;
    }
    return nullptr;
}

static DWORD WINAPI readPtyOutput(void* ctx) {
    auto* s = static_cast<SweepPty*>(ctx);
    for (;;) {
        DWORD len = 0;
        if (!ReadFile(s->output, s->outputBuffer, sizeof(s->outputBuffer), &len, nullptr) || len == 0) {
            break;
        }
        if (InterlockedCompareExchange(&s->stopping, 0, 0)) continue;
        s->outputLength = len;
        InterlockedExchange(&s->outputPending, 1);
        if (!PostMessageW(s->window, WM_APP_PTY_OUTPUT, s->token, 0)) break;
        if (WaitForSingleObject(s->outputConsumed, INFINITE) != WAIT_OBJECT_0) break;
    }
    return 0;
}

static DWORD WINAPI writePtyInput(void* ctx) {
    auto* s = static_cast<SweepPty*>(ctx);
    uint8_t block[32768];
    for (;;) {
        if (InterlockedCompareExchange(&s->stopping, 0, 0)) return 0;
        EnterCriticalSection(&s->inputLock);
        size_t len = s->inputQueue.pop(block, sizeof(block));
        LeaveCriticalSection(&s->inputLock);
        if (len == 0) {
            WaitForSingleObject(s->inputReady, INFINITE);
            continue;
        }
        DWORD written = 0;
        if (!WriteFile(s->input, block, static_cast<DWORD>(len), &written, nullptr)) return 0;
    }
}

static DWORD WINAPI watchProcessExit(void* ctx) {
    auto* s = static_cast<SweepPty*>(ctx);
    if (WaitForSingleObject(s->process, INFINITE) == WAIT_OBJECT_0 && !InterlockedCompareExchange(&s->stopping, 0, 0)) {
        DWORD code = 0;
        GetExitCodeProcess(s->process, &code);
        PostMessageW(s->window, WM_APP_PTY_EXITED, s->token, code);
    }
    return 0;
}

static void joinPipeWorker(HANDLE thread) {
    if (!thread) return;
    DWORD status = WAIT_TIMEOUT;
    do {
        CancelSynchronousIo(thread);
        status = WaitForSingleObject(thread, 10);
    } while (status == WAIT_TIMEOUT);
    CloseHandle(thread);
}

static void destroyDetachedPty(SweepPty* s) {
    if (!s) return;
    if (s->outputConsumed) SetEvent(s->outputConsumed);
    if (s->inputReady) SetEvent(s->inputReady);

    if (s->console) {
        if (s->job) TerminateJobObject(s->job, 0);
        if (s->process) TerminateProcess(s->process, 0);
        s->conpty.close(s->console);
        s->console = nullptr;
    }

    if (s->input) { CloseHandle(s->input); s->input = nullptr; }
    if (s->output) { CloseHandle(s->output); s->output = nullptr; }

    joinPipeWorker(s->reader);
    joinPipeWorker(s->writer);
    if (s->exitWatcher) {
        WaitForSingleObject(s->exitWatcher, 2000);
        CloseHandle(s->exitWatcher);
    }
    if (s->process) CloseHandle(s->process);
    if (s->job) CloseHandle(s->job);
    if (s->outputConsumed) CloseHandle(s->outputConsumed);
    if (s->inputReady) CloseHandle(s->inputReady);
    DeleteCriticalSection(&s->inputLock);
    s->conpty.unload();
    free(s);
}

static DWORD WINAPI reaperWorker(void*) {
    for (;;) {
        AcquireSRWLockExclusive(&closingLock);
        if (!closingHead) {
            closingRunning--;
            WakeAllConditionVariable(&closingChanged);
            ReleaseSRWLockExclusive(&closingLock);
            return 0;
        }
        SweepPty* s = closingHead;
        closingHead = s->next;
        if (!closingHead) closingTail = nullptr;
        ReleaseSRWLockExclusive(&closingLock);

        destroyDetachedPty(s);

        AcquireSRWLockExclusive(&closingLock);
        closingCount--;
        WakeAllConditionVariable(&closingChanged);
        ReleaseSRWLockExclusive(&closingLock);
    }
}

extern "C" int sweep_pty_open(
    uint32_t token,
    uint16_t cols,
    uint16_t rows,
    const uint8_t* shell_utf8,
    size_t shell_len,
    const uint8_t* cwd_utf8,
    size_t cwd_len,
    SweepPty** out_pty
) {
    if (!out_pty || token == 0 || cols < 2 || rows < 1 || findSession(token)) return ERROR_INVALID_PARAMETER;
    *out_pty = nullptr;

    wchar_t wshell[4096] = {};
    if (shell_utf8 && shell_len > 0) {
        int n = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(shell_utf8), static_cast<int>(shell_len), wshell, ARRAYSIZE(wshell) - 1);
        if (n <= 0) return ERROR_INVALID_PARAMETER;
        wshell[n] = 0;
    } else {
        wcscpy(wshell, L"cmd.exe");
    }

    wchar_t wcwd[4096] = {};
    const wchar_t* cwd_ptr = nullptr;
    if (cwd_utf8 && cwd_len > 0) {
        int n = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(cwd_utf8), static_cast<int>(cwd_len), wcwd, ARRAYSIZE(wcwd) - 1);
        if (n > 0) {
            wcwd[n] = 0;
            cwd_ptr = wcwd;
        }
    }

    auto* s = static_cast<SweepPty*>(calloc(1, sizeof(SweepPty)));
    if (!s) return ERROR_OUTOFMEMORY;
    s->token = token;
    s->window = sweep_native_window();
    InitializeCriticalSection(&s->inputLock);
    s->next = sessions;
    sessions = s;

    DWORD err = s->conpty.load();
    HANDLE inputRead = nullptr;
    HANDLE outputWrite = nullptr;
    LPPROC_THREAD_ATTRIBUTE_LIST attrList = nullptr;

    if (!err) {
        s->outputConsumed = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        s->inputReady = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!s->outputConsumed || !s->inputReady) err = GetLastError();
    }
    if (!err && (!CreatePipe(&inputRead, &s->input, nullptr, 0) || !CreatePipe(&s->output, &outputWrite, nullptr, sizeof(s->outputBuffer)))) {
        err = GetLastError();
    }
    if (!err) {
        HRESULT hr = s->conpty.create(COORD{ static_cast<SHORT>(cols), static_cast<SHORT>(rows) }, inputRead, outputWrite, 0, &s->console);
        if (FAILED(hr)) err = static_cast<DWORD>(hr);
    }
    if (inputRead) CloseHandle(inputRead);
    if (outputWrite) CloseHandle(outputWrite);

    if (!err) {
        s->reader = CreateThread(nullptr, 0, readPtyOutput, s, 0, nullptr);
        s->writer = CreateThread(nullptr, 0, writePtyInput, s, 0, nullptr);
        if (!s->reader || !s->writer) err = GetLastError();
    }
    if (!err) {
        s->job = CreateJobObjectW(nullptr, nullptr);
        if (!s->job) err = GetLastError();
        else {
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {};
            limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            if (!SetInformationJobObject(s->job, JobObjectExtendedLimitInformation, &limits, sizeof(limits))) {
                err = GetLastError();
            }
        }
    }
    if (!err) {
        SIZE_T attrSize = 0;
        InitializeProcThreadAttributeList(nullptr, 2, 0, &attrSize);
        attrList = static_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(HeapAlloc(GetProcessHeap(), 0, attrSize));
        if (!attrList || !InitializeProcThreadAttributeList(attrList, 2, 0, &attrSize)) {
            err = GetLastError();
        } else if (!UpdateProcThreadAttribute(attrList, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, s->console, sizeof(s->console), nullptr, nullptr) ||
                   !UpdateProcThreadAttribute(attrList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &s->job, sizeof(s->job), nullptr, nullptr)) {
            err = GetLastError();
        }
    }
    if (!err) {
        STARTUPINFOEXW si = {};
        si.StartupInfo.cb = sizeof(si);
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        si.lpAttributeList = attrList;
        PROCESS_INFORMATION pi = {};
        if (!CreateProcessW(nullptr, wshell, nullptr, nullptr, FALSE, EXTENDED_STARTUPINFO_PRESENT, nullptr, cwd_ptr, &si.StartupInfo, &pi)) {
            err = GetLastError();
        } else {
            s->process = pi.hProcess;
            CloseHandle(pi.hThread);
            s->exitWatcher = CreateThread(nullptr, 0, watchProcessExit, s, 0, nullptr);
            if (!s->exitWatcher) err = GetLastError();
        }
    }

    if (attrList) {
        DeleteProcThreadAttributeList(attrList);
        HeapFree(GetProcessHeap(), 0, attrList);
    }

    if (err) {
        sweep_pty_close(s);
        return static_cast<int>(err);
    }
    *out_pty = s;
    return 0;
}

extern "C" int sweep_pty_write(SweepPty* pty, const uint8_t* bytes, size_t len) {
    if (!pty || (!bytes && len)) return ERROR_INVALID_PARAMETER;
    if (len == 0) return 0;
    EnterCriticalSection(&pty->inputLock);
    bool ok = pty->inputQueue.push(bytes, len);
    LeaveCriticalSection(&pty->inputLock);
    if (!ok) return ERROR_NOT_ENOUGH_QUOTA;
    SetEvent(pty->inputReady);
    return 0;
}

extern "C" bool sweep_pty_resize(SweepPty* pty, uint16_t cols, uint16_t rows) {
    if (!pty || !pty->console || cols < 2 || rows < 1) return false;
    return SUCCEEDED(pty->conpty.resize(pty->console, COORD{ static_cast<SHORT>(cols), static_cast<SHORT>(rows) }));
}

extern "C" void sweep_pty_close(SweepPty* pty) {
    if (!pty) return;
    InterlockedExchange(&pty->stopping, 1);

    SweepPty** link = &sessions;
    while (*link) {
        if (*link == pty) {
            *link = pty->next;
            break;
        }
        link = &(*link)->next;
    }
    pty->next = nullptr;

    AcquireSRWLockExclusive(&closingLock);
    if (closingTail) closingTail->next = pty;
    else closingHead = pty;
    closingTail = pty;
    closingCount++;

    if (closingRunning < ARRAYSIZE(reapers)) {
        HANDLE t = CreateThread(nullptr, 0, reaperWorker, nullptr, 0, nullptr);
        if (t) {
            for (HANDLE& slot : reapers) {
                if (!slot) {
                    slot = t;
                    break;
                }
            }
            closingRunning++;
        }
    }
    WakeConditionVariable(&closingChanged);
    ReleaseSRWLockExclusive(&closingLock);
}

extern "C" void sweep_pty_drain_closed(void) {
    AcquireSRWLockExclusive(&closingLock);
    while (closingCount > 0) {
        SleepConditionVariableSRW(&closingChanged, &closingLock, INFINITE, 0);
    }
    ReleaseSRWLockExclusive(&closingLock);
    for (HANDLE& slot : reapers) {
        if (slot) {
            WaitForSingleObject(slot, INFINITE);
            CloseHandle(slot);
            slot = nullptr;
        }
    }
}

bool sweep_pty_borrow_output_internal(uint32_t token, const uint8_t** bytes, size_t* len) {
    SweepPty* s = findSession(token);
    if (!s || !InterlockedCompareExchange(&s->outputPending, 0, 0)) return false;
    *bytes = s->outputBuffer;
    *len = s->outputLength;
    return true;
}

void sweep_pty_ack_output_internal(uint32_t token) {
    SweepPty* s = findSession(token);
    if (!s) return;
    InterlockedExchange(&s->outputPending, 0);
    SetEvent(s->outputConsumed);
}
