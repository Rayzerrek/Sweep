#include "sweep_platform.h"
#include "windows_conpty.h"
#include "windows_pty.h"
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

HWND sweep_native_window();

namespace {

constexpr size_t shellPathCapacity = 4096;
constexpr wchar_t shellSettingsKey[] = L"Software\\Sweep";
constexpr wchar_t shellDefaultValue[] = L"DefaultTerminalProfile";
wchar_t shellPaths[SWEEP_SHELL_COUNT][shellPathCapacity];
uint8_t shellProbed[SWEEP_SHELL_COUNT];
bool pathScanned = false;
bool defaultLoaded = false;
uint32_t cachedDefaultProfile = SWEEP_SHELL_AUTO;
uint8_t cachedCustomName[SWEEP_SHELL_NAME_BYTES];
size_t cachedCustomLen = 0;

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

void scanPathForShells() {
    if (pathScanned) return;
    pathScanned = true;
    // Do not search the workspace/current directory or relative PATH entries.
    wchar_t path[32768];
    wchar_t dir[shellPathCapacity];
    const DWORD pathLen = GetEnvironmentVariableW(L"PATH", path, ARRAYSIZE(path));
    if (!pathLen || pathLen >= ARRAYSIZE(path)) return;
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

void probeShell(uint32_t id) {
    if (id == 0 || id >= SWEEP_SHELL_COUNT || shellProbed[id]) return;
    shellProbed[id] = 1;
    wchar_t dir[shellPathCapacity];
    switch (id) {
    case SWEEP_SHELL_WINDOWS_POWERSHELL:
    case SWEEP_SHELL_CMD:
    case SWEEP_SHELL_WSL: {
        const UINT systemLen = GetSystemDirectoryW(dir, ARRAYSIZE(dir));
        if (!systemLen || systemLen >= ARRAYSIZE(dir)) break;
        if (id == SWEEP_SHELL_WINDOWS_POWERSHELL) {
            findShell(shellPaths[id], dir, systemLen, L"WindowsPowerShell\\v1.0\\powershell.exe");
        } else if (id == SWEEP_SHELL_CMD) {
            findShell(shellPaths[id], dir, systemLen, L"cmd.exe");
        } else {
            // The inbox wsl.exe can exist even with no registered distribution.
            if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Lxss",
                             L"DefaultDistribution", RRF_RT_REG_SZ, nullptr, nullptr, nullptr) == ERROR_SUCCESS) {
                findShell(shellPaths[id], dir, systemLen, L"wsl.exe");
            }
        }
        break;
    }
    case SWEEP_SHELL_PWSH: {
        const wchar_t* locations[] = {L"ProgramFiles", L"ProgramFiles(x86)", L"LOCALAPPDATA"};
        for (const wchar_t* env : locations) {
            const DWORD len = GetEnvironmentVariableW(env, dir, ARRAYSIZE(dir));
            if (len && len < ARRAYSIZE(dir) &&
                findShell(shellPaths[id], dir, len, L"PowerShell\\7\\pwsh.exe")) {
                break;
            }
        }
        if (!shellPaths[id][0]) scanPathForShells();
        break;
    }
    case SWEEP_SHELL_GIT_BASH: {
        const HKEY hives[] = {HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
        for (HKEY hive : hives) {
            DWORD bytes = sizeof(dir);
            if (RegGetValueW(hive, L"Software\\GitForWindows", L"InstallPath", RRF_RT_REG_SZ,
                             nullptr, dir, &bytes) == ERROR_SUCCESS &&
                findShell(shellPaths[id], dir, wcslen(dir), L"bin\\bash.exe")) {
                break;
            }
        }
        if (!shellPaths[id][0]) {
            const wchar_t* locations[] = {L"ProgramFiles", L"ProgramFiles(x86)", L"LOCALAPPDATA"};
            for (const wchar_t* env : locations) {
                const DWORD len = GetEnvironmentVariableW(env, dir, ARRAYSIZE(dir));
                if (len && len < ARRAYSIZE(dir)) {
                    if (findShell(shellPaths[id], dir, len, L"Git\\bin\\bash.exe")) break;
                    if (wcscmp(env, L"LOCALAPPDATA") == 0 &&
                        findShell(shellPaths[id], dir, len, L"Programs\\Git\\bin\\bash.exe")) break;
                }
            }
        }
        if (!shellPaths[id][0]) scanPathForShells();
        break;
    }
    default:
        break;
    }
}

} // namespace

extern "C" bool sweep_shell_available(uint32_t profile) {
    if (profile == 0 || profile >= SWEEP_SHELL_COUNT) return false;
    probeShell(profile);
    return shellPaths[profile][0] != 0;
}

extern "C" uint32_t sweep_shell_profiles(void) {
    uint32_t mask = 0;
    for (uint32_t id = 1; id < SWEEP_SHELL_COUNT; ++id) {
        if (sweep_shell_available(id)) mask |= 1u << id;
    }
    return mask;
}

extern "C" uint32_t sweep_shell_default(uint8_t* custom_name, size_t* custom_len) {
    if (!defaultLoaded) {
        defaultLoaded = true;
        cachedDefaultProfile = SWEEP_SHELL_AUTO;
        cachedCustomLen = 0;
        DWORD profile = 0;
        DWORD bytes = sizeof(profile);
        if (RegGetValueW(HKEY_CURRENT_USER, shellSettingsKey, shellDefaultValue, RRF_RT_REG_DWORD,
                         nullptr, &profile, &bytes) == ERROR_SUCCESS) {
            cachedDefaultProfile = profile;
        } else {
            wchar_t name[SWEEP_SHELL_NAME_BYTES + 1];
            bytes = sizeof(name);
            if (RegGetValueW(HKEY_CURRENT_USER, shellSettingsKey, shellDefaultValue, RRF_RT_REG_SZ,
                             nullptr, name, &bytes) == ERROR_SUCCESS && bytes > sizeof(wchar_t)) {
                const int len = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, name, static_cast<int>(wcslen(name)),
                    reinterpret_cast<char*>(cachedCustomName), SWEEP_SHELL_NAME_BYTES, nullptr, nullptr);
                if (len > 0) cachedCustomLen = static_cast<size_t>(len);
            }
        }
    }
    if (cachedCustomLen > 0) memcpy(custom_name, cachedCustomName, cachedCustomLen);
    *custom_len = cachedCustomLen;
    return cachedDefaultProfile;
}

extern "C" bool sweep_shell_set_default(uint32_t profile, SweepText custom_name) {
    if (custom_name.length) {
        if (profile != SWEEP_SHELL_AUTO) return false;
        wchar_t name[SWEEP_SHELL_NAME_BYTES + 1];
        const int len = shellTextToWide(custom_name, name, ARRAYSIZE(name));
        if (!len || RegSetKeyValueW(HKEY_CURRENT_USER, shellSettingsKey, shellDefaultValue,
            REG_SZ, name, static_cast<DWORD>((len + 1) * sizeof(wchar_t))) != ERROR_SUCCESS) {
            return false;
        }
        defaultLoaded = true;
        cachedDefaultProfile = SWEEP_SHELL_AUTO;
        const size_t copyLen = custom_name.length < SWEEP_SHELL_NAME_BYTES ? custom_name.length : SWEEP_SHELL_NAME_BYTES;
        memcpy(cachedCustomName, custom_name.bytes, copyLen);
        cachedCustomLen = copyLen;
        return true;
    }
    if (profile >= SWEEP_SHELL_COUNT) return false;
    const DWORD value = profile;
    if (RegSetKeyValueW(HKEY_CURRENT_USER, shellSettingsKey, shellDefaultValue,
                        REG_DWORD, &value, sizeof(value)) != ERROR_SUCCESS) {
        return false;
    }
    defaultLoaded = true;
    cachedDefaultProfile = profile;
    cachedCustomLen = 0;
    return true;
}

struct RingBuffer {
    uint8_t data[262144];
    size_t head = 0;
    size_t tail = 0;
    size_t count = 0;

    bool push(const uint8_t* bytes, size_t len) {
        if (len == 0) return true;
        if (len > sizeof(data) - count) return false;
        (void)pushPartial(bytes, len);
        return true;
    }

    size_t pushPartial(const uint8_t* bytes, size_t len) {
        const size_t space = sizeof(data) - count;
        const size_t give = len < space ? len : space;
        if (give == 0) return 0;
        const size_t first = give < sizeof(data) - tail ? give : sizeof(data) - tail;
        memcpy(data + tail, bytes, first);
        if (first != give) memcpy(data, bytes + first, give - first);
        tail = (tail + give) % sizeof(data);
        count += give;
        return give;
    }

    size_t pop(uint8_t* out, size_t max_len) {
        size_t take = count < max_len ? count : max_len;
        if (take == 0) return 0;
        const size_t first = take < sizeof(data) - head ? take : sizeof(data) - head;
        memcpy(out, data + head, first);
        if (first != take) memcpy(out + first, data, take - first);
        head = (head + take) % sizeof(data);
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
    PTP_WORK launchWork;
    HANDLE reader;
    HANDLE writer;
    PTP_WAIT exitWait;
    HANDLE outputSpace;
    HANDLE inputReady;
    HPCON console;
    COORD initialSize;
    COORD desiredSize; // Protected by inputLock; only the writer resizes the console.
    CRITICAL_SECTION inputLock;
    CRITICAL_SECTION outputLock;
    RingBuffer inputQueue;
    RingBuffer outputQueue;
    volatile LONG stopping;
    bool outputScheduled;
};

struct PtyLaunch {
    SweepPty* pty;
    const wchar_t* executable;
    wchar_t customPath[shellPathCapacity];
    wchar_t command[shellPathCapacity * 2 + 3];
    wchar_t cwd[4096];
};

// All PTYs share the same process-lifetime ConPTY module and entry points.
static SweepConptyApi conpty;
static INIT_ONCE conptyOnce = INIT_ONCE_STATIC_INIT;
static DWORD conptyError;

static BOOL CALLBACK loadConpty(PINIT_ONCE, void*, void**) {
    conptyError = conpty.load();
    return TRUE;
}

static SweepPty* sessions = nullptr;
static SRWLOCK closingLock = SRWLOCK_INIT;
static CONDITION_VARIABLE closingChanged = CONDITION_VARIABLE_INIT;
static SweepPty* closingHead = nullptr;
static SweepPty* closingTail = nullptr;
static constexpr size_t maxReapers = 2;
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
    uint8_t chunk[32768];
    for (;;) {
        DWORD len = 0;
        if (!ReadFile(s->output, chunk, sizeof(chunk), &len, nullptr) || len == 0) break;
        size_t offset = 0;
        while (offset < len) {
            if (InterlockedCompareExchange(&s->stopping, 0, 0)) return 0;
            bool shouldPost = false;
            EnterCriticalSection(&s->outputLock);
            const size_t pushed = s->outputQueue.pushPartial(chunk + offset, len - offset);
            if (pushed > 0 && !s->outputScheduled) {
                s->outputScheduled = true;
                shouldPost = true;
            }
            LeaveCriticalSection(&s->outputLock);
            if (shouldPost) {
                if (!PostMessageW(s->window, WM_APP_PTY_OUTPUT, s->token, 0)) {
                    EnterCriticalSection(&s->outputLock);
                    s->outputScheduled = false;
                    LeaveCriticalSection(&s->outputLock);
                    return 0;
                }
            }
            offset += pushed;
            if (offset < len) {
                if (WaitForSingleObject(s->outputSpace, INFINITE) != WAIT_OBJECT_0) return 0;
            }
        }
    }
    return 0;
}

static DWORD WINAPI writePtyInput(void* ctx) {
    auto* s = static_cast<SweepPty*>(ctx);
    uint8_t block[32768];
    COORD applied = s->initialSize;
    for (;;) {
        if (InterlockedCompareExchange(&s->stopping, 0, 0)) return 0;
        EnterCriticalSection(&s->inputLock);
        const size_t len = s->inputQueue.pop(block, sizeof(block));
        const COORD desired = s->desiredSize;
        LeaveCriticalSection(&s->inputLock);
        for (size_t offset = 0; offset < len;) {
            DWORD written = 0;
            if (!WriteFile(s->input, block + offset, static_cast<DWORD>(len - offset), &written, nullptr) || written == 0) return 0;
            offset += written;
        }
        if (applied.X != desired.X || applied.Y != desired.Y) {
            conpty.resize(s->console, desired);
            applied = desired;
            continue;
        }
        if (len != 0) continue;
        // The auto-reset event also covers input or resize queued just before the wait.
        WaitForSingleObject(s->inputReady, INFINITE);
    }
}

static VOID CALLBACK watchProcessExit(PTP_CALLBACK_INSTANCE, void* ctx, PTP_WAIT, TP_WAIT_RESULT) {
    auto* s = static_cast<SweepPty*>(ctx);
    if (!InterlockedCompareExchange(&s->stopping, 0, 0)) {
        DWORD code = 0;
        GetExitCodeProcess(s->process, &code);
        PostMessageW(s->window, WM_APP_PTY_EXITED, s->token, code);
    }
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
    if (s->launchWork) {
        WaitForThreadpoolWorkCallbacks(s->launchWork, FALSE);
        CloseThreadpoolWork(s->launchWork);
        s->launchWork = nullptr;
    }
    if (s->outputSpace) SetEvent(s->outputSpace);
    if (s->inputReady) SetEvent(s->inputReady);

    if (s->job) TerminateJobObject(s->job, 0);
    if (s->process) TerminateProcess(s->process, 0);
    joinPipeWorker(s->writer);
    if (s->console) conpty.close(s->console);
    joinPipeWorker(s->reader);
    if (s->input) CloseHandle(s->input);
    if (s->output) CloseHandle(s->output);
    if (s->exitWait) {
        SetThreadpoolWait(s->exitWait, nullptr, nullptr);
        WaitForThreadpoolWaitCallbacks(s->exitWait, TRUE);
        CloseThreadpoolWait(s->exitWait);
    }
    if (s->process) CloseHandle(s->process);
    if (s->job) CloseHandle(s->job);
    if (s->outputSpace) CloseHandle(s->outputSpace);
    if (s->inputReady) CloseHandle(s->inputReady);
    DeleteCriticalSection(&s->outputLock);
    DeleteCriticalSection(&s->inputLock);
    free(s);
}

static void reapDetachedQueue() {
    for (;;) {
        AcquireSRWLockExclusive(&closingLock);
        if (!closingHead) {
            closingRunning--;
            WakeAllConditionVariable(&closingChanged);
            ReleaseSRWLockExclusive(&closingLock);
            return;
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

static VOID CALLBACK reaperCallback(PTP_CALLBACK_INSTANCE, void*) {
    reapDetachedQueue();
}

static DWORD prepareLaunch(PtyLaunch& request, uint32_t profile, SweepText custom_executable,
                           SweepText custom_args, const uint8_t* cwd_utf8, size_t cwd_len) {
    wchar_t (&customPath)[shellPathCapacity] = request.customPath;
    const wchar_t* executable;
    if (profile == SWEEP_SHELL_AUTO) {
        const int len = shellTextToWide(custom_executable, customPath, ARRAYSIZE(customPath));
        if (len < 5 || !absoluteDirectory(customPath, len) ||
            wcschr(customPath, L'"') || _wcsicmp(customPath + len - 4, L".exe") != 0) return ERROR_INVALID_PARAMETER;
        executable = customPath;
    } else {
        if (!sweep_shell_available(profile)) return ERROR_FILE_NOT_FOUND;
        executable = shellPaths[profile];
    }
    const wchar_t* args = profile == SWEEP_SHELL_GIT_BASH ? L" --login -i" : L"";
    auto& command = request.command;
    // The executable never participates in command-line parsing for image lookup.
    const int prefix = swprintf(command, ARRAYSIZE(command), L"\"%ls\"%ls", executable, args);
    if (prefix < 0) return ERROR_INVALID_PARAMETER;
    if (profile == SWEEP_SHELL_AUTO && custom_args.length) {
        command[prefix] = L' ';
        if (!shellTextToWide(custom_args, command + prefix + 1, ARRAYSIZE(command) - prefix - 1)) {
            return ERROR_INVALID_PARAMETER;
        }
    }

    request.executable = executable;
    request.cwd[0] = L'\0';
    if (cwd_utf8 && cwd_len > 0 && !shellTextToWide({cwd_utf8, cwd_len}, request.cwd, ARRAYSIZE(request.cwd))) {
        return ERROR_INVALID_PARAMETER;
    }
    return ERROR_SUCCESS;
}

static DWORD startPty(SweepPty* s, PtyLaunch& request) {
    if (InterlockedCompareExchange(&s->stopping, 0, 0)) return ERROR_CANCELLED;
    if (!InitOnceExecuteOnce(&conptyOnce, loadConpty, nullptr, nullptr)) return GetLastError();
    DWORD err = conptyError;
    HANDLE inputRead = nullptr;
    HANDLE outputWrite = nullptr;
    LPPROC_THREAD_ATTRIBUTE_LIST attrList = nullptr;

    if (InterlockedCompareExchange(&s->stopping, 0, 0)) return ERROR_CANCELLED;
    if (!err && (!CreatePipe(&inputRead, &s->input, nullptr, 0) || !CreatePipe(&s->output, &outputWrite, nullptr, 65536))) {
        err = GetLastError();
    }
    if (!err) {
        const HRESULT hr = conpty.create(s->initialSize, inputRead, outputWrite, 0, &s->console);
        if (FAILED(hr)) err = static_cast<DWORD>(hr);
    }
    if (inputRead) CloseHandle(inputRead);
    if (outputWrite) CloseHandle(outputWrite);

    if (!err && InterlockedCompareExchange(&s->stopping, 0, 0)) err = ERROR_CANCELLED;
    if (!err) {
        s->reader = CreateThread(nullptr, 0, readPtyOutput, s, 0, nullptr);
        if (!s->reader) err = GetLastError();
    }
    if (!err) {
        s->writer = CreateThread(nullptr, 0, writePtyInput, s, 0, nullptr);
        if (!s->writer) err = GetLastError();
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
        if (!attrList) {
            err = ERROR_OUTOFMEMORY;
        } else if (!InitializeProcThreadAttributeList(attrList, 2, 0, &attrSize)) {
            err = GetLastError();
            HeapFree(GetProcessHeap(), 0, attrList);
            attrList = nullptr;
        } else if (!UpdateProcThreadAttribute(attrList, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, s->console, sizeof(s->console), nullptr, nullptr) ||
                   !UpdateProcThreadAttribute(attrList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &s->job, sizeof(s->job), nullptr, nullptr)) {
            err = GetLastError();
        }
    }
    if (!err && InterlockedCompareExchange(&s->stopping, 0, 0)) err = ERROR_CANCELLED;
    if (!err) {
        STARTUPINFOEXW si = {};
        si.StartupInfo.cb = sizeof(si);
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        si.lpAttributeList = attrList;
        PROCESS_INFORMATION pi = {};
        const wchar_t* cwd = request.cwd[0] ? request.cwd : nullptr;
        if (!CreateProcessW(request.executable, request.command, nullptr, nullptr, FALSE, EXTENDED_STARTUPINFO_PRESENT, nullptr, cwd, &si.StartupInfo, &pi)) {
            err = GetLastError();
        } else {
            s->process = pi.hProcess;
            CloseHandle(pi.hThread);
            s->exitWait = CreateThreadpoolWait(watchProcessExit, s, nullptr);
            if (!s->exitWait) err = GetLastError();
            else SetThreadpoolWait(s->exitWait, s->process, nullptr);
        }
    }

    if (attrList) {
        DeleteProcThreadAttributeList(attrList);
        HeapFree(GetProcessHeap(), 0, attrList);
    }

    return err;
}

static VOID CALLBACK launchPtyCallback(PTP_CALLBACK_INSTANCE, void* ctx, PTP_WORK) {
    auto* request = static_cast<PtyLaunch*>(ctx);
    SweepPty* s = request->pty;
    const DWORD err = startPty(s, *request);
    free(request);
    if (!InterlockedCompareExchange(&s->stopping, 0, 0)) {
        PostMessageW(s->window, WM_APP_PTY_STARTED, s->token, err);
    }
}

extern "C" int sweep_pty_open(
    uint32_t token, uint16_t cols, uint16_t rows, uint32_t profile,
    SweepText custom_executable, SweepText custom_args,
    const uint8_t* cwd_utf8, size_t cwd_len, SweepPty** out_pty
) {
    if (!out_pty || token == 0 || cols < 2 || rows < 1 || cols > SHRT_MAX || rows > SHRT_MAX ||
        findSession(token)) return ERROR_INVALID_PARAMETER;
    *out_pty = nullptr;
    auto* request = static_cast<PtyLaunch*>(malloc(sizeof(PtyLaunch)));
    if (!request) return ERROR_OUTOFMEMORY;
    DWORD err = prepareLaunch(*request, profile, custom_executable, custom_args, cwd_utf8, cwd_len);
    if (err) {
        free(request);
        return static_cast<int>(err);
    }
    auto* s = static_cast<SweepPty*>(calloc(1, sizeof(SweepPty)));
    if (!s) {
        free(request);
        return ERROR_OUTOFMEMORY;
    }
    s->token = token;
    s->window = sweep_native_window();
    s->initialSize = s->desiredSize = COORD{static_cast<SHORT>(cols), static_cast<SHORT>(rows)};
    InitializeCriticalSection(&s->inputLock);
    InitializeCriticalSection(&s->outputLock);
    s->outputSpace = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!s->outputSpace) err = GetLastError();
    if (!err) {
        s->inputReady = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!s->inputReady) err = GetLastError();
    }
    if (!err) {
        request->pty = s;
        s->launchWork = CreateThreadpoolWork(launchPtyCallback, request, nullptr);
        if (!s->launchWork) err = GetLastError();
    }
    if (err) {
        free(request);
        destroyDetachedPty(s);
        return static_cast<int>(err);
    }
    s->next = sessions;
    sessions = s;
    *out_pty = s;
    SubmitThreadpoolWork(s->launchWork);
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
    if (!pty || cols < 2 || rows < 1 || cols > SHRT_MAX || rows > SHRT_MAX) return false;
    EnterCriticalSection(&pty->inputLock);
    pty->desiredSize = COORD{static_cast<SHORT>(cols), static_cast<SHORT>(rows)};
    LeaveCriticalSection(&pty->inputLock);
    return SetEvent(pty->inputReady) != FALSE;
}

extern "C" void sweep_pty_close(SweepPty* pty) {
    if (!pty) return;
    InterlockedExchange(&pty->stopping, 1);
    if (pty->outputSpace) SetEvent(pty->outputSpace);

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

    bool reapHere = false;
    if (closingRunning < maxReapers) {
        if (TrySubmitThreadpoolCallback(reaperCallback, nullptr, nullptr)) {
            ++closingRunning;
        } else if (closingRunning == 0) {
            ++closingRunning;
            reapHere = true;
        }
    }
    ReleaseSRWLockExclusive(&closingLock);
    if (reapHere) reapDetachedQueue();
}

extern "C" void sweep_pty_drain_closed(void) {
    AcquireSRWLockExclusive(&closingLock);
    while (closingCount > 0 || closingRunning > 0) {
        SleepConditionVariableSRW(&closingChanged, &closingLock, INFINITE, 0);
    }
    ReleaseSRWLockExclusive(&closingLock);
}

bool sweep_pty_finish_start_internal(uint32_t token) {
    SweepPty* s = findSession(token);
    if (!s || !s->launchWork) return false;
    WaitForThreadpoolWorkCallbacks(s->launchWork, FALSE);
    CloseThreadpoolWork(s->launchWork);
    s->launchWork = nullptr;
    return true;
}

void sweep_pty_drain_output_internal(uint32_t token, void* ctx, void (*on_output)(void*, uint32_t, const uint8_t*, size_t)) {
    SweepPty* s = findSession(token);
    if (!s || InterlockedCompareExchange(&s->stopping, 0, 0)) return;
    uint8_t chunk[65536];
    size_t totalDrained = 0;
    constexpr size_t kTurnBudget = 262144;
    for (;;) {
        EnterCriticalSection(&s->outputLock);
        const size_t remain = kTurnBudget - totalDrained;
        const size_t maxTake = sizeof(chunk) < remain ? sizeof(chunk) : remain;
        const size_t len = maxTake > 0 ? s->outputQueue.pop(chunk, maxTake) : 0;
        const bool hasMore = s->outputQueue.count > 0;
        if (len == 0 && !hasMore) {
            s->outputScheduled = false;
            LeaveCriticalSection(&s->outputLock);
            return;
        }
        if (len == 0 && hasMore) {
            LeaveCriticalSection(&s->outputLock);
            if (!PostMessageW(s->window, WM_APP_PTY_OUTPUT, token, 0)) {
                EnterCriticalSection(&s->outputLock);
                s->outputScheduled = false;
                LeaveCriticalSection(&s->outputLock);
            }
            return;
        }
        LeaveCriticalSection(&s->outputLock);
        SetEvent(s->outputSpace);
        if (on_output) on_output(ctx, token, chunk, len);
        if (findSession(token) != s || InterlockedCompareExchange(&s->stopping, 0, 0)) return;
        totalDrained += len;
    }
}
