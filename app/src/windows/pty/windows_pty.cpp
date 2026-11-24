#include "sweep_platform.h"
#include "windows_conpty.h"
#include <windows.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

HWND sweep_native_window();

#ifndef WM_APP_PTY_OUTPUT
#define WM_APP_PTY_OUTPUT (WM_APP + 1)
#define WM_APP_PTY_EXITED (WM_APP + 2)
#endif

namespace {

constexpr size_t shellPathCapacity = 4096;
constexpr wchar_t shellSettingsKey[] = L"Software\\Sweep";
constexpr wchar_t shellDefaultValue[] = L"DefaultTerminalProfile";
wchar_t shellPaths[SWEEP_SHELL_COUNT][shellPathCapacity];

int shellTextToWide(SweepText text, wchar_t* out, int capacity) {
    if (text.length == 0 || text.length >= static_cast<size_t>(capacity) ||
        !text.bytes || memchr(text.bytes, 0, text.length)) return 0;
    const int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
        reinterpret_cast<const char*>(text.bytes), static_cast<int>(text.length), out, capacity - 1);
    if (n) out[n] = 0;
    return n;
}

bool absoluteDirectory(const wchar_t* path, size_t len) {
    const auto sep = [](wchar_t c) { return c == L'\\' || c == L'/'; };
    return len >= 3 && ((path[1] == L':' && sep(path[2])) || (sep(path[0]) && sep(path[1])));
}

bool findShell(wchar_t (&out)[shellPathCapacity], const wchar_t* dir, size_t len, const wchar_t* relative) {
    if (out[0]) return true;
    const size_t suffixLen = wcslen(relative);
    if (len >= shellPathCapacity - suffixLen - 1 || !absoluteDirectory(dir, len)) return false;
    wmemcpy(out, dir, len);
    if (out[len - 1] != L'\\' && out[len - 1] != L'/') out[len++] = L'\\';
    wmemcpy(out + len, relative, suffixLen + 1);
    const DWORD attr = GetFileAttributesW(out);
    if (attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY)) return true;
    out[0] = 0;
    return false;
}

uint32_t detectShells() {
    wchar_t dir[shellPathCapacity];
    const UINT systemLen = GetSystemDirectoryW(dir, ARRAYSIZE(dir));
    if (systemLen && systemLen < ARRAYSIZE(dir)) {
        findShell(shellPaths[SWEEP_SHELL_WINDOWS_POWERSHELL], dir, systemLen, L"WindowsPowerShell\\v1.0\\powershell.exe");
        findShell(shellPaths[SWEEP_SHELL_CMD], dir, systemLen, L"cmd.exe");
        // The inbox wsl.exe can exist even with no registered distribution.
        if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Lxss",
                         L"DefaultDistribution", RRF_RT_REG_SZ, nullptr, nullptr, nullptr) == ERROR_SUCCESS) {
            findShell(shellPaths[SWEEP_SHELL_WSL], dir, systemLen, L"wsl.exe");
        }
    }
    const HKEY hives[] = {HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
    for (HKEY hive : hives) {
        DWORD bytes = sizeof(dir);
        if (RegGetValueW(hive, L"Software\\GitForWindows", L"InstallPath", RRF_RT_REG_SZ,
                         nullptr, dir, &bytes) == ERROR_SUCCESS &&
            findShell(shellPaths[SWEEP_SHELL_GIT_BASH], dir, wcslen(dir), L"bin\\bash.exe")) break;
    }
    const wchar_t* locations[] = {L"ProgramFiles", L"ProgramFiles(x86)", L"LOCALAPPDATA"};
    for (const wchar_t* env : locations) {
        const DWORD len = GetEnvironmentVariableW(env, dir, ARRAYSIZE(dir));
        if (len && len < ARRAYSIZE(dir)) {
            findShell(shellPaths[SWEEP_SHELL_PWSH], dir, len, L"PowerShell\\7\\pwsh.exe");
            findShell(shellPaths[SWEEP_SHELL_GIT_BASH], dir, len, L"Git\\bin\\bash.exe");
            if (wcscmp(env, L"LOCALAPPDATA") == 0) {
                findShell(shellPaths[SWEEP_SHELL_GIT_BASH], dir, len, L"Programs\\Git\\bin\\bash.exe");
            }
        }
    }
    // Do not search the workspace/current directory or relative PATH entries.
    wchar_t path[32768];
    const DWORD pathLen = GetEnvironmentVariableW(L"PATH", path, ARRAYSIZE(path));
    if (pathLen && pathLen < ARRAYSIZE(path) &&
        (!shellPaths[SWEEP_SHELL_PWSH][0] || !shellPaths[SWEEP_SHELL_GIT_BASH][0])) {
        for (const wchar_t* start = path; *start;) {
            const wchar_t* end = wcschr(start, L';');
            if (!end) end = path + pathLen;
            const wchar_t* dirStart = start;
            const wchar_t* dirEnd = end;
            if (dirEnd - dirStart >= 2 && *dirStart == L'"' && dirEnd[-1] == L'"') {
                ++dirStart;
                --dirEnd;
            }
            const size_t len = static_cast<size_t>(dirEnd - dirStart);
            findShell(shellPaths[SWEEP_SHELL_PWSH], dirStart, len, L"pwsh.exe");
            if (!shellPaths[SWEEP_SHELL_GIT_BASH][0] && len > 4 &&
                (_wcsnicmp(dirEnd - 4, L"\\cmd", 4) == 0 || _wcsnicmp(dirEnd - 4, L"\\bin", 4) == 0)) {
                dir[0] = 0;
                if (findShell(dir, dirStart, len - 4, L"cmd\\git.exe")) {
                    findShell(shellPaths[SWEEP_SHELL_GIT_BASH], dirStart, len - 4, L"bin\\bash.exe");
                }
            }
            if ((shellPaths[SWEEP_SHELL_PWSH][0] && shellPaths[SWEEP_SHELL_GIT_BASH][0]) || !*end) break;
            start = end + 1;
        }
    }
    uint32_t mask = 0;
    for (uint32_t id = 1; id < SWEEP_SHELL_COUNT; ++id) {
        if (shellPaths[id][0]) mask |= 1u << id;
    }
    return mask;
}

} // namespace

extern "C" uint32_t sweep_shell_profiles(void) {
    static uint32_t profiles = 0;
    if (!profiles) profiles = detectShells() | (1u << SWEEP_SHELL_AUTO);
    return profiles & ~(1u << SWEEP_SHELL_AUTO);
}

extern "C" uint32_t sweep_shell_default(uint8_t* custom_name, size_t* custom_len) {
    *custom_len = 0;
    DWORD profile = 0;
    DWORD bytes = sizeof(profile);
    if (RegGetValueW(HKEY_CURRENT_USER, shellSettingsKey, shellDefaultValue, RRF_RT_REG_DWORD,
                     nullptr, &profile, &bytes) == ERROR_SUCCESS) return profile;

    wchar_t name[SWEEP_SHELL_NAME_BYTES + 1];
    bytes = sizeof(name);
    if (RegGetValueW(HKEY_CURRENT_USER, shellSettingsKey, shellDefaultValue, RRF_RT_REG_SZ,
                     nullptr, name, &bytes) == ERROR_SUCCESS && bytes > sizeof(wchar_t)) {
        const int len = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, name, static_cast<int>(wcslen(name)),
            reinterpret_cast<char*>(custom_name), SWEEP_SHELL_NAME_BYTES, nullptr, nullptr);
        *custom_len = static_cast<size_t>(len);
    }
    return SWEEP_SHELL_AUTO;
}

extern "C" bool sweep_shell_set_default(uint32_t profile, SweepText custom_name) {
    if (custom_name.length) {
        if (profile != SWEEP_SHELL_AUTO) return false;
        wchar_t name[SWEEP_SHELL_NAME_BYTES + 1];
        const int len = shellTextToWide(custom_name, name, ARRAYSIZE(name));
        return len && RegSetKeyValueW(HKEY_CURRENT_USER, shellSettingsKey, shellDefaultValue,
            REG_SZ, name, static_cast<DWORD>((len + 1) * sizeof(wchar_t))) == ERROR_SUCCESS;
    }
    if (profile >= SWEEP_SHELL_COUNT) return false;
    const DWORD value = profile;
    return RegSetKeyValueW(HKEY_CURRENT_USER, shellSettingsKey, shellDefaultValue,
                           REG_DWORD, &value, sizeof(value)) == ERROR_SUCCESS;
}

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
    uint32_t profile,
    SweepText custom_executable,
    SweepText custom_args,
    const uint8_t* cwd_utf8,
    size_t cwd_len,
    SweepPty** out_pty
) {
    if (!out_pty || token == 0 || cols < 2 || rows < 1 || findSession(token)) return ERROR_INVALID_PARAMETER;
    *out_pty = nullptr;

    wchar_t customPath[shellPathCapacity];
    const wchar_t* executable;
    if (profile == SWEEP_SHELL_AUTO) {
        const int len = shellTextToWide(custom_executable, customPath, ARRAYSIZE(customPath));
        if (len < 5 || !absoluteDirectory(customPath, len) ||
            wcschr(customPath, L'"') || _wcsicmp(customPath + len - 4, L".exe") != 0) return ERROR_INVALID_PARAMETER;
        executable = customPath;
    } else {
        if (profile >= SWEEP_SHELL_COUNT || !(sweep_shell_profiles() & (1u << profile))) return ERROR_FILE_NOT_FOUND;
        executable = shellPaths[profile];
    }
    const wchar_t* args = profile == SWEEP_SHELL_GIT_BASH ? L" --login -i" : L"";
    wchar_t command[shellPathCapacity * 2 + 3];
    // The executable never participates in command-line parsing for image lookup.
    const int prefix = swprintf(command, ARRAYSIZE(command), L"\"%ls\"%ls", executable, args);
    if (prefix < 0) return ERROR_INVALID_PARAMETER;
    if (profile == SWEEP_SHELL_AUTO && custom_args.length) {
        command[prefix] = L' ';
        if (!shellTextToWide(custom_args, command + prefix + 1, ARRAYSIZE(command) - prefix - 1)) {
            return ERROR_INVALID_PARAMETER;
        }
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
        if (!CreateProcessW(executable, command, nullptr, nullptr, FALSE, EXTENDED_STARTUPINFO_PRESENT, nullptr, cwd_ptr, &si.StartupInfo, &pi)) {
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
