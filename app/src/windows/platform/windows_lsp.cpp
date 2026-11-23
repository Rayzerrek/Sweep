#include "sweep_platform.h"
#include <windows.h>
#include <bcrypt.h>
#include <shellapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

HWND sweep_native_window();
bool sweep_lsp_post_output_internal(HWND hwnd);

namespace {

constexpr size_t kMaxFrame = 8 * 1024 * 1024;
constexpr size_t kQueuedBytes = 2 * kMaxFrame;
constexpr size_t kQueuedFrames = 128;
constexpr size_t kHeaderSpace = 32;
constexpr size_t kCommandChars = 32767;

struct Frame {
    Frame* next;
    size_t len;

    uint8_t* data() { return reinterpret_cast<uint8_t*>(this + 1); }
};

Frame* makeFrame(size_t len, size_t prefix = 0) {
    auto* frame = static_cast<Frame*>(malloc(sizeof(Frame) + prefix + len));
    if (frame) frame->len = len;
    return frame;
}

struct FrameQueue {
    Frame* head;
    Frame* tail;
    size_t bytes;
    size_t count;

    bool fits(size_t len) const { return count < kQueuedFrames && len <= kQueuedBytes - bytes; }

    void push(Frame* frame) {
        frame->next = nullptr;
        if (tail) tail->next = frame;
        else head = frame;
        tail = frame;
        bytes += frame->len;
        ++count;
    }

    Frame* pop() {
        Frame* frame = head;
        if (!frame) return nullptr;
        head = frame->next;
        if (!head) tail = nullptr;
        bytes -= frame->len;
        --count;
        return frame;
    }

    void clear() {
        while (Frame* frame = pop()) free(frame);
    }
};

} // namespace

struct SweepLsp {
    SweepLsp* activePrev;
    SweepLsp* activeNext;
    SweepLsp* readyPrev;
    SweepLsp* readyNext;
    uint32_t kind;
    uint32_t token;
    LONG refs; // Window handle and background worker each retain one reference.
    HANDLE wake;
    size_t rootLen;
    FrameQueue outgoing;
    FrameQueue incoming;
    bool stopping;
    bool exited;
    bool terminal;
    bool readBlocked;
    bool workspaceTools;
};

namespace {

// Guards queues and notification state. No user callbacks or blocking IO under the lock.
SRWLOCK queueLock = SRWLOCK_INIT;
SweepLsp* activeHead = nullptr;
SweepLsp* readyHead = nullptr;
SweepLsp* readyTail = nullptr;
HWND outputWindow = nullptr;
bool outputScheduled = false;
LONG pipeNumber = 0;

void release(SweepLsp* server) {
    if (InterlockedDecrement(&server->refs) == 0) {
        server->incoming.clear();
        server->outgoing.clear();
        free(server);
    }
}

void wakeLocked(SweepLsp* server) {
    if (server->wake) SetEvent(server->wake);
}

void linkActiveLocked(SweepLsp* server) {
    server->activeNext = activeHead;
    if (activeHead) activeHead->activePrev = server;
    activeHead = server;
}

void unlinkActiveLocked(SweepLsp* server) {
    if (server->activePrev) server->activePrev->activeNext = server->activeNext;
    else activeHead = server->activeNext;
    if (server->activeNext) server->activeNext->activePrev = server->activePrev;
}

void linkReadyLocked(SweepLsp* server) {
    server->readyPrev = readyTail;
    server->readyNext = nullptr;
    if (readyTail) readyTail->readyNext = server;
    else readyHead = server;
    readyTail = server;
}

void unlinkReadyLocked(SweepLsp* server) {
    if (server->readyPrev) server->readyPrev->readyNext = server->readyNext;
    else readyHead = server->readyNext;
    if (server->readyNext) server->readyNext->readyPrev = server->readyPrev;
    else readyTail = server->readyPrev;
}

bool notifyLocked() {
    if (!outputScheduled && readyHead) outputScheduled = sweep_lsp_post_output_internal(outputWindow);
    return !readyHead || outputScheduled;
}

bool stopping(SweepLsp* server, bool* retryNotify) {
    AcquireSRWLockExclusive(&queueLock);
    const bool stopped = server->stopping;
    *retryNotify = !stopped && !notifyLocked();
    ReleaseSRWLockExclusive(&queueLock);
    return stopped;
}

bool publish(SweepLsp* server, Frame* frame, bool* retryNotify) {
    AcquireSRWLockExclusive(&queueLock);
    if (server->stopping || !server->incoming.fits(frame->len)) {
        server->readBlocked = true;
        ReleaseSRWLockExclusive(&queueLock);
        return false;
    }
    if (!server->incoming.head) linkReadyLocked(server);
    server->incoming.push(frame);
    *retryNotify = !notifyLocked();
    ReleaseSRWLockExclusive(&queueLock);
    return true;
}

Frame* takeOutgoing(SweepLsp* server) {
    AcquireSRWLockExclusive(&queueLock);
    Frame* frame = server->stopping ? nullptr : server->outgoing.pop();
    ReleaseSRWLockExclusive(&queueLock);
    return frame;
}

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

// With byte-mode named pipes, only the parent endpoints need overlapped IO.
// The child endpoints behave like the blocking stdio pipes servers expect.
bool makePipe(Handle& parent, Handle& child, bool parentReads) {
    wchar_t name[96];
    const DWORD pid = GetCurrentProcessId();
    const LONG id = InterlockedIncrement(&pipeNumber);
    swprintf(name, ARRAYSIZE(name), L"\\\\.\\pipe\\SweepLsp-%lu-%ld", pid, id);
    parent.value = CreateNamedPipeW(name,
        (parentReads ? PIPE_ACCESS_INBOUND : PIPE_ACCESS_OUTBOUND) | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 65536, 65536, 0, nullptr);
    if (!parent) return false;
    SECURITY_ATTRIBUTES inherit = { sizeof(inherit), nullptr, TRUE };
    child.value = CreateFileW(name, parentReads ? GENERIC_WRITE : GENERIC_READ, 0,
        &inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    ULONG clientPid = 0;
    return child && GetNamedPipeClientProcessId(parent.value, &clientPid) && clientPid == pid;
}

constexpr struct ServerSpec {
    const wchar_t* name;
    const wchar_t* overrideEnv;
    bool stdio;
} servers[] = {
    { L"typescript-language-server", L"SWEEP_LSP_TYPESCRIPT", true },
    { L"pyright-langserver", L"SWEEP_LSP_PYTHON", true },
    { L"jdtls", L"SWEEP_LSP_JAVA", false },
    { L"zls", L"SWEEP_LSP_ZIG", false },
};

bool separator(wchar_t c) { return c == L'\\' || c == L'/'; }

bool absolutePath(const wchar_t* path, size_t len) {
    if (len < 3) return false;
    const bool drive = ((path[0] >= L'A' && path[0] <= L'Z') || (path[0] >= L'a' && path[0] <= L'z'))
        && path[1] == L':' && separator(path[2]);
    if (!drive) {
        if (!separator(path[0]) || !separator(path[1]) || path[2] == L'.') return false;
        size_t i = 2;
        while (i < len && !separator(path[i])) ++i;
        if (i == 2 || i + 1 >= len || separator(path[i + 1])) return false;
    }
    for (size_t i = 2; i < len; ++i) {
        if (path[i] < 32 || wcschr(L"<>\"|?*:", path[i])) return false;
    }
    return true;
}

wchar_t* copyPath(wchar_t* out, const wchar_t* path, size_t len) {
    for (size_t i = 0; i < len; ++i) out[i] = path[i] == L'/' ? L'\\' : path[i];
    return out + len;
}

// Windows Conda/Pixi activation puts these directories before the inherited PATH.
constexpr const wchar_t* prefixBins[] = {
    L"", L"\\Library\\mingw-w64\\bin", L"\\Library\\usr\\bin", L"\\Library\\bin", L"\\Scripts", L"\\bin",
};

struct LaunchEnvironment {
    wchar_t* source = GetEnvironmentStringsW();
    wchar_t* block = nullptr;
    const wchar_t* path = nullptr;

    ~LaunchEnvironment() {
        free(block);
        if (source) FreeEnvironmentStringsW(source);
    }

    const wchar_t* get(const wchar_t* name) const {
        const size_t len = wcslen(name);
        for (const wchar_t* entry = source; *entry; entry += wcslen(entry) + 1) {
            if (_wcsnicmp(entry, name, len) == 0 && entry[len] == L'=') return entry + len + 1;
        }
        return nullptr;
    }

    static wchar_t* copy(wchar_t* out, const wchar_t* text, size_t len) {
        memcpy(out, text, len * sizeof(wchar_t));
        return out + len;
    }

    static wchar_t* filteredPath(wchar_t* out, const wchar_t* raw) {
        if (!raw) return out;
        bool first = true;
        while (*raw) {
            const wchar_t* end = raw;
            bool quoted = false;
            while (*end) {
                if (*end == L'"') quoted = !quoted;
                if (*end == L';' && !quoted) break;
                ++end;
            }
            const wchar_t* next = *end ? end + 1 : end;
            size_t len = end - raw;
            if (len >= 2 && raw[0] == L'"' && raw[len - 1] == L'"') {
                ++raw;
                len -= 2;
            }
            if (!quoted && absolutePath(raw, len) && !wmemchr(raw, L';', len)) {
                if (!first) *out++ = L';';
                out = copyPath(out, raw, len);
                first = false;
            }
            raw = next;
        }
        return out;
    }

    bool build(const wchar_t* prefix) {
        if (!source) return false;
        constexpr wchar_t noCwd[] = L"NoDefaultCurrentDirectoryInExePath";
        constexpr wchar_t pathKey[] = L"PATH=";
        const wchar_t* rawPath = get(L"PATH");
        const wchar_t* end = source;
        while (*end) end += wcslen(end) + 1;
        size_t prefixSpace = 0;
        const size_t prefixLen = wcslen(prefix);
        if (prefixLen) {
            for (const wchar_t* suffix : prefixBins) prefixSpace += prefixLen + wcslen(suffix) + 1;
        }
        block = static_cast<wchar_t*>(malloc((end - source + ARRAYSIZE(noCwd) + ARRAYSIZE(pathKey) + 4 + prefixSpace) * sizeof(wchar_t)));
        if (!block) return false;
        wchar_t* out = block;
        bool insertedNoCwd = false;
        // The inherited environment is sorted case-insensitively. Maintain that order.
        for (const wchar_t* entry = source;;) {
            if (!insertedNoCwd && (!*entry || CompareStringOrdinal(entry, -1, noCwd, -1, TRUE) != CSTR_LESS_THAN)) {
                out = copy(out, noCwd, ARRAYSIZE(noCwd) - 1);
                *out++ = L'=';
                *out++ = L'1';
                *out++ = L'\0';
                insertedNoCwd = true;
            }
            if (!path && (!*entry || CompareStringOrdinal(entry, -1, pathKey, -1, TRUE) != CSTR_LESS_THAN)) {
                out = copy(out, pathKey, ARRAYSIZE(pathKey) - 1);
                path = out;
                if (prefixLen) {
                    for (const wchar_t* suffix : prefixBins) {
                        out = copy(out, prefix, prefixLen);
                        out = copy(out, suffix, wcslen(suffix));
                        *out++ = L';';
                    }
                }
                out = filteredPath(out, rawPath);
                if (prefixLen && out[-1] == L';') --out;
                *out++ = L'\0';
            }
            if (!*entry) break;
            const size_t len = wcslen(entry);
            if (_wcsnicmp(entry, pathKey, ARRAYSIZE(pathKey) - 1) != 0 &&
                !(_wcsnicmp(entry, noCwd, ARRAYSIZE(noCwd) - 1) == 0 && entry[ARRAYSIZE(noCwd) - 1] == L'=')) {
                out = copy(out, entry, len + 1);
            }
            entry += len + 1;
        }
        *out = L'\0';
        return true;
    }
};

bool fileExists(const wchar_t* path) {
    const DWORD attrs = GetFileAttributesW(path);
    return attrs != INVALID_FILE_ATTRIBUTES && !(attrs & FILE_ATTRIBUTE_DIRECTORY);
}

bool resolveOverride(const wchar_t* overridePath, wchar_t* path, bool* cmd) {
    const size_t len = wcslen(overridePath);
    if (len >= kCommandChars || len < 4 || !absolutePath(overridePath, len)) return false;
    const wchar_t* suffix = overridePath + len - 4;
    *cmd = _wcsicmp(suffix, L".cmd") == 0 || _wcsicmp(suffix, L".bat") == 0;
    if (!*cmd && _wcsicmp(suffix, L".exe") != 0) return false;
    *copyPath(path, overridePath, len) = L'\0';
    return fileExists(path);
}

wchar_t* joinDirectory(wchar_t* out, const wchar_t* base, size_t len, const wchar_t* relative) {
    if (!absolutePath(base, len) || len + wcslen(relative) + 2 >= kCommandChars) return nullptr;
    wchar_t* end = copyPath(out, base, len);
    if (*relative) {
        if (!separator(end[-1])) *end++ = L'\\';
        end = LaunchEnvironment::copy(end, relative, wcslen(relative));
    }
    *end = L'\0';
    return end;
}

bool findLauncher(const wchar_t* base, size_t len, const wchar_t* relative, const ServerSpec& spec, wchar_t* image, bool* cmd) {
    const size_t nameLen = wcslen(spec.name);
    if (len + wcslen(relative) + nameLen + 8 >= kCommandChars) return false;
    wchar_t* out = joinDirectory(image, base, len, relative);
    if (!out) return false;
    if (!separator(out[-1])) *out++ = L'\\';
    out = LaunchEnvironment::copy(out, spec.name, nameLen);
    constexpr const wchar_t* extensions[] = { L".exe", L".cmd", L".bat" };
    for (size_t i = 0; i < ARRAYSIZE(extensions); ++i) {
        memcpy(out, extensions[i], 5 * sizeof(wchar_t));
        if (fileExists(image)) {
            *cmd = i != 0;
            return true;
        }
    }
    return false;
}

bool findPixiLauncher(const wchar_t* prefix, const ServerSpec& spec, wchar_t* image, bool* cmd) {
    const size_t len = wcslen(prefix);
    if (!joinDirectory(image, prefix, len, L"conda-meta\\pixi") || !fileExists(image)) return false;
    for (const wchar_t* suffix : prefixBins) {
        if (findLauncher(prefix, len, *suffix ? suffix + 1 : suffix, spec, image, cmd)) return true;
    }
    return false;
}

bool containsDirectory(const wchar_t* base, const wchar_t* path, size_t len) {
    size_t baseLen = wcslen(base);
    while (baseLen && separator(base[baseLen - 1])) --baseLen;
    return baseLen && len >= baseLen && _wcsnicmp(base, path, baseLen) == 0 &&
        (len == baseLen || separator(path[baseLen]));
}

bool resolveWorkspace(const SweepLsp& server, const LaunchEnvironment& env, const ServerSpec& spec,
    wchar_t* prefix, wchar_t* image, bool* cmd) {
    if (!server.rootLen) return false;
    wchar_t root[kCommandChars];
    const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, reinterpret_cast<const char*>(&server + 1),
        static_cast<int>(server.rootLen), root, ARRAYSIZE(root) - 1);
    if (!count) return false;
    root[count] = L'\0';
    size_t len = count;
    if (const wchar_t* active = env.get(L"PIXI_PROJECT_ROOT"); active && containsDirectory(active, root, len)) {
        if (const wchar_t* conda = env.get(L"CONDA_PREFIX")) {
            if (!wcschr(conda, L';') && findPixiLauncher(conda, spec, image, cmd)) {
                *copyPath(prefix, conda, wcslen(conda)) = L'\0';
                return true;
            }
        }
    }

    // Single-file opens start at the file's parent. Stop at the drive/share root.
    for (unsigned depth = 0; depth < 32 && absolutePath(root, len); ++depth) {
        if (joinDirectory(prefix, root, len, L".pixi\\envs\\default") &&
            !wcschr(prefix, L';') && findPixiLauncher(prefix, spec, image, cmd)) return true;
        if (((server.kind == 0 || server.kind == 1) &&
                findLauncher(root, len, L"node_modules\\.bin", spec, image, cmd)) ||
            (server.kind == 1 && findLauncher(root, len, L".venv\\Scripts", spec, image, cmd))) {
            *prefix = L'\0';
            return true;
        }

        wchar_t* last = wcsrchr(root, L'\\');
        if (!last || (last == root + 2 && root[1] == L':' && !last[1])) break;
        if (last == root + 2 && root[1] == L':') ++last;
        *last = L'\0';
        len = last - root;
    }
    *prefix = L'\0';
    return false;
}

bool resolveInstalled(const LaunchEnvironment& env, const ServerSpec& spec, wchar_t* image, bool* cmd) {
    for (const wchar_t* part = env.path; *part;) {
        const wchar_t* end = wcschr(part, L';');
        const size_t len = end ? static_cast<size_t>(end - part) : wcslen(part);
        if (findLauncher(part, len, L"", spec, image, cmd)) return true;
        if (!end) break;
        part = end + 1;
    }
    // These common user-level locations need not be on Explorer's inherited PATH.
    constexpr struct { const wchar_t* key; const wchar_t* relative; } locations[] = {
        { L"PIXI_HOME", L"bin" },
        { L"USERPROFILE", L".pixi\\bin" },
        { L"NPM_CONFIG_PREFIX", L"" },
        { L"APPDATA", L"npm" },
        { L"UV_TOOL_BIN_DIR", L"" },
        { L"USERPROFILE", L".local\\bin" },
        { L"LOCALAPPDATA", L"Microsoft\\WinGet\\Links" },
        { L"SCOOP", L"shims" },
        { L"USERPROFILE", L"scoop\\shims" },
        { L"ChocolateyInstall", L"bin" },
    };
    for (const auto& location : locations) {
        const wchar_t* base = env.get(location.key);
        if (base && findLauncher(base, wcslen(base), location.relative, spec, image, cmd)) return true;
    }
    return false;
}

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

    bool quoteArg(const wchar_t* arg) {
        if (!put(L'"')) return false;
        for (;;) {
            size_t slashes = 0;
            while (*arg == L'\\') { ++arg; ++slashes; }
            if (!*arg || *arg == L'"') slashes *= 2;
            for (size_t i = 0; i < slashes; ++i) if (!put(L'\\')) return false;
            if (!*arg) return put(L'"');
            if (*arg == L'"' && !put(L'\\')) return false;
            if (!put(*arg++)) return false;
        }
    }

    bool appendArgs(const wchar_t* args, bool* hasData) {
        // The first word is parsed as argv[0], with different quoting rules.
        CommandLine parse;
        if (!parse.append(L"sweep ") || !parse.append(args)) return false;
        int count = 0;
        LPWSTR* words = CommandLineToArgvW(parse.finish(), &count);
        if (!words) return false;
        bool ok = true;
        for (int i = 1; ok && i < count; ++i) {
            if (wcscmp(words[i], L"-data") == 0) *hasData = true;
            ok = put(L' ') && quoteArg(words[i]);
        }
        LocalFree(words);
        return ok;
    }

    wchar_t* finish() {
        text[size] = L'\0';
        return text;
    }
};

bool ensureDirectory(const wchar_t* path) {
    if (CreateDirectoryW(path, nullptr)) return true;
    if (GetLastError() != ERROR_ALREADY_EXISTS) return false;
    const DWORD attrs = GetFileAttributesW(path);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY);
}

bool appendJavaData(CommandLine& command, const LaunchEnvironment& env, SweepLsp* server, wchar_t* path) {
    const wchar_t* local = env.get(L"LOCALAPPDATA");
    if (!local) return false;
    const size_t len = wcslen(local);
    constexpr wchar_t base[] = L"Sweep";
    constexpr wchar_t storage[] = L"\\jdtls";
    uint8_t hash[32];
    if (!absolutePath(local, len) || len + ARRAYSIZE(base) + ARRAYSIZE(storage) + sizeof(hash) * 2 + 2 >= kCommandChars) {
        return false;
    }
    BCRYPT_ALG_HANDLE alg = nullptr;
    if (!BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr, 0))) return false;
    const NTSTATUS result = BCryptHash(alg, nullptr, 0, reinterpret_cast<uint8_t*>(server + 1),
        static_cast<ULONG>(server->rootLen), hash, sizeof(hash));
    BCryptCloseAlgorithmProvider(alg, 0);
    if (!BCRYPT_SUCCESS(result)) return false;

    wchar_t* out = copyPath(path, local, len);
    if (!separator(out[-1])) *out++ = L'\\';
    out = LaunchEnvironment::copy(out, base, ARRAYSIZE(base) - 1);
    *out = L'\0';
    if (!ensureDirectory(path)) return false;
    out = LaunchEnvironment::copy(out, storage, ARRAYSIZE(storage) - 1);
    *out = L'\0';
    if (!ensureDirectory(path)) return false;
    *out++ = L'\\';
    constexpr wchar_t hex[] = L"0123456789abcdef";
    for (uint8_t byte : hash) {
        *out++ = hex[byte >> 4];
        *out++ = hex[byte & 15];
    }
    *out = L'\0';
    return command.append(L" -data ") && command.quoteArg(path);
}

struct AttributeList {
    LPPROC_THREAD_ATTRIBUTE_LIST list = nullptr;
    bool initialized = false;

    ~AttributeList() {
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
        // Assign the kill-on-close job during creation, not afterward, so even
        // application exit during launch cannot leave an orphan.
        return UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
            handles, sizeof(handles), nullptr, nullptr) &&
            UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &job, sizeof(job), nullptr, nullptr);
    }
};

struct Child {
    Handle input;
    Handle output;
    Handle process;
    Handle job;

    bool launch(SweepLsp* server) {
        const uint32_t kind = server->kind;
        LaunchEnvironment env;
        if (!env.source) return false;
        const ServerSpec& spec = servers[kind];
        wchar_t image[kCommandChars];
        wchar_t prefix[kCommandChars] = {};
        bool cmd = false;
        bool found = false;
        if (const wchar_t* path = env.get(spec.overrideEnv)) {
            if (!resolveOverride(path, image, &cmd)) return false;
            found = true;
        } else if (server->workspaceTools) {
            found = resolveWorkspace(*server, env, spec, prefix, image, &cmd);
        }
        if (!env.build(prefix) || (!found && !resolveInstalled(env, spec, image, &cmd))) return false;
        const wchar_t* basename = wcsrchr(image, L'\\') + 1;
        const wchar_t* args = kind == 2 ? env.get(L"SWEEP_LSP_JAVA_ARGS") : nullptr;
        wchar_t system[MAX_PATH];
        wchar_t interpreter[MAX_PATH];
        const wchar_t* application = image;
        wchar_t directory[kCommandChars];
        bool hasData = false;
        CommandLine command;
        if (cmd) {
            // Never pass shell syntax from the environment. cmd's outer quotes are
            // removed by /S; the inner pair protects spaces and parentheses in the path.
            if ((args && *args) || wcspbrk(image, L"%!^&")) return false;
            const UINT len = GetSystemDirectoryW(system, ARRAYSIZE(system));
            if (len == 0 || len + ARRAYSIZE(L"\\cmd.exe") > ARRAYSIZE(interpreter)) return false;
            memcpy(interpreter, system, len * sizeof(wchar_t));
            memcpy(interpreter + len, L"\\cmd.exe", sizeof(L"\\cmd.exe"));
            application = interpreter;
            if (!command.quoteArg(interpreter) || !command.append(L" /D /V:OFF /S /C \"\"") ||
                !command.append(image) || !command.put(L'"') ||
                (spec.stdio && !command.append(L" --stdio")) || !command.put(L'"')) return false;
        } else if (!command.quoteArg(image) || (spec.stdio && !command.append(L" --stdio")) ||
            (args && *args && !command.appendArgs(args, &hasData))) {
            return false;
        }
        if (kind == 2 && !hasData && _wcsicmp(basename, L"java.exe") == 0 &&
            !appendJavaData(command, env, server, directory)) return false;

        // Do not use the project root as the process working directory.
        // cmd.exe does not support a UNC current directory.
        const wchar_t* cwd = directory;
        if (cmd && separator(image[0])) {
            cwd = system;
        } else {
            const size_t len = basename - image;
            memcpy(directory, image, len * sizeof(wchar_t));
            directory[len] = L'\0';
        }

        Handle childInput;
        Handle childOutput;
        Handle childError;
        if (!makePipe(input, childInput, false) || !makePipe(output, childOutput, true)) return false;
        SECURITY_ATTRIBUTES inherit = { sizeof(inherit), nullptr, TRUE };
        childError.value = CreateFileW(L"\\\\.\\NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit,
            OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (!childError) return false;

        job.value = CreateJobObjectW(nullptr, nullptr);
        if (!job) return false;
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {};
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (!SetInformationJobObject(job.value, JobObjectExtendedLimitInformation, &limits, sizeof(limits))) return false;

        HANDLE inherited[] = { childInput.value, childOutput.value, childError.value };
        AttributeList attributes;
        if (!attributes.prepare(inherited, job.value)) return false;
        STARTUPINFOEXW startup = {};
        startup.StartupInfo.cb = sizeof(startup);
        startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        startup.StartupInfo.hStdInput = childInput.value;
        startup.StartupInfo.hStdOutput = childOutput.value;
        startup.StartupInfo.hStdError = childError.value;
        startup.lpAttributeList = attributes.list;
        PROCESS_INFORMATION info = {};
        const DWORD flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW;
        bool retryNotify = false;
        if (stopping(server, &retryNotify)) return false;
        if (!CreateProcessW(application, command.finish(), nullptr, nullptr, TRUE, flags, env.block, cwd, &startup.StartupInfo, &info)) {
            return false;
        }
        process.value = info.hProcess;
        CloseHandle(info.hThread);
        return true;
    }

    void killTree() { job.close(); }

    void reap() {
        killTree();
        if (process) WaitForSingleObject(process.value, INFINITE);
    }
};

bool parseHeader(const uint8_t* bytes, size_t len, size_t* bodySize) {
    constexpr char lengthName[] = "content-length";
    const uint8_t* cursor = bytes;
    const uint8_t* end = bytes + len - 2;
    bool haveLength = false;
    while (cursor < end) {
        const auto* newline = static_cast<const uint8_t*>(memchr(cursor, '\n', end - cursor));
        if (!newline || newline <= cursor + 1 || newline[-1] != '\r') return false;
        const uint8_t* limit = newline - 1;
        const auto* colon = static_cast<const uint8_t*>(memchr(cursor, ':', limit - cursor));
        if (!colon || colon == cursor) return false;
        bool isLength = static_cast<size_t>(colon - cursor) == sizeof(lengthName) - 1;
        for (const uint8_t* p = cursor; p < colon; ++p) {
            uint8_t c = *p;
            if (c <= ' ' || c >= 127) return false;
            if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
            if (isLength && c != lengthName[p - cursor]) isLength = false;
        }
        cursor = colon + 1;
        for (const uint8_t* p = cursor; p < limit; ++p) {
            if ((*p < ' ' && *p != '\t') || *p >= 127) return false;
        }
        if (isLength) {
            if (haveLength) return false;
            while (cursor < limit && (*cursor == ' ' || *cursor == '\t')) ++cursor;
            size_t value = 0;
            while (cursor < limit && *cursor >= '0' && *cursor <= '9') {
                value = value * 10 + (*cursor++ - '0');
                if (value > kMaxFrame) return false;
            }
            while (cursor < limit && (*cursor == ' ' || *cursor == '\t')) ++cursor;
            if (cursor != limit || value == 0) return false;
            haveLength = true;
            *bodySize = value;
        }
        cursor = newline + 1;
    }
    return haveLength;
}

struct PipeIo {
    Handle event;
    OVERLAPPED ov = {};
    bool pending = false;

    bool init() {
        event.value = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        return static_cast<bool>(event);
    }

    bool issue(HANDLE pipe, bool read, uint8_t* data, DWORD len, DWORD* transferred) {
        ResetEvent(event.value);
        ov = {};
        ov.hEvent = event.value;
        const BOOL ok = read ? ReadFile(pipe, data, len, transferred, &ov) : WriteFile(pipe, data, len, transferred, &ov);
        pending = !ok && GetLastError() == ERROR_IO_PENDING;
        return ok || pending;
    }

    bool collect(HANDLE pipe, DWORD* transferred) {
        pending = false;
        return GetOverlappedResult(pipe, &ov, transferred, FALSE) != FALSE;
    }

    void cancel(HANDLE pipe) {
        if (!pending) return;
        CancelIoEx(pipe, &ov);
        DWORD discarded = 0;
        GetOverlappedResult(pipe, &ov, &discarded, TRUE);
        pending = false;
    }
};

struct Reader {
    PipeIo io;
    uint8_t block[32768];
    uint8_t header[8192];
    size_t consumed = 0;
    size_t available = 0;
    size_t headerLen = 0;
    size_t bodyLen = 0;
    Frame* body = nullptr;
    bool readingBody = false;
    bool validated = false;

    ~Reader() { free(body); }

    bool received(DWORD len) {
        if (len == 0) return false;
        if (readingBody) bodyLen += len;
        else {
            available = len;
            consumed = 0;
        }
        return true;
    }

    bool read(HANDLE pipe, SweepLsp* server, bool* progress, bool* retryNotify) {
        if (io.pending) return true;
        for (;;) {
            if (body && bodyLen == body->len) {
                if (!validated) {
                    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, reinterpret_cast<const char*>(body->data()),
                        static_cast<int>(bodyLen), nullptr, 0)) return false;
                    validated = true;
                }
                if (!publish(server, body, retryNotify)) return true; // Backpressure while the window drains.
                body = nullptr;
                bodyLen = 0;
                validated = false;
            }
            if (consumed == available) break;
            const uint8_t* start = block + consumed;
            size_t len = available - consumed;
            if (body) {
                const size_t remaining = body->len - bodyLen;
                if (len > remaining) len = remaining;
                memcpy(body->data() + bodyLen, start, len);
                bodyLen += len;
            } else {
                const auto* newline = static_cast<const uint8_t*>(memchr(start, '\n', len));
                if (newline) len = newline - start + 1;
                if (len > sizeof(header) - headerLen) return false;
                memcpy(header + headerLen, start, len);
                headerLen += len;
                if (newline && headerLen >= 4 && memcmp(header + headerLen - 4, "\r\n\r\n", 4) == 0) {
                    size_t frameSize = 0;
                    if (!parseHeader(header, headerLen, &frameSize)) return false;
                    body = makeFrame(frameSize);
                    if (!body) return false;
                    headerLen = 0;
                }
            }
            consumed += len;
        }
        const size_t remaining = body ? body->len - bodyLen : 0;
        readingBody = remaining >= sizeof(block);
        DWORD got = 0;
        if (!io.issue(pipe, true, readingBody ? body->data() + bodyLen : block,
            static_cast<DWORD>(readingBody ? remaining : sizeof(block)), &got)) return false;
        if (io.pending) return true;
        *progress = true;
        return received(got);
    }
};

struct Writer {
    PipeIo io;
    Frame* frame = nullptr;
    uint8_t* data = nullptr;
    size_t remaining = 0;

    ~Writer() { free(frame); }

    void format(Frame* next) {
        frame = next;
        uint8_t* cursor = frame->data() + kHeaderSpace;
        cursor -= 4;
        memcpy(cursor, "\r\n\r\n", 4);
        size_t size = frame->len;
        do {
            *--cursor = static_cast<uint8_t>('0' + size % 10);
            size /= 10;
        } while (size);
        constexpr char field[] = "Content-Length: ";
        cursor -= sizeof(field) - 1;
        memcpy(cursor, field, sizeof(field) - 1);
        data = cursor;
        remaining = frame->len + (frame->data() + kHeaderSpace - cursor);
    }

    bool written(DWORD len) {
        if (!len) return false;
        data += len;
        remaining -= len;
        if (!remaining) {
            free(frame);
            frame = nullptr;
        }
        return true;
    }

    bool write(HANDLE pipe, SweepLsp* server, bool* progress) {
        if (io.pending) return true;
        if (!frame) {
            Frame* next = takeOutgoing(server);
            if (!next) return true;
            format(next);
        }
        DWORD sent = 0;
        if (!io.issue(pipe, false, data, static_cast<DWORD>(remaining), &sent)) return false;
        if (io.pending) return true;
        *progress = true;
        return written(sent);
    }
};

void runPipes(SweepLsp* server, Child& child, HANDLE wake) {
    Reader reader;
    Writer writer;
    if (!reader.io.init() || !writer.io.init()) return;
    bool exited = false;
    for (;;) {
        bool retryNotify = false;
        if (stopping(server, &retryNotify)) break;
        bool progress = false;
        if (!reader.read(child.output.value, server, &progress, &retryNotify)) break;
        if (!exited && !writer.write(child.input.value, server, &progress)) break;

        const HANDLE events[] = { wake, child.process.value, reader.io.event.value, writer.io.event.value };
        DWORD count = 1;
        HANDLE waiting[ARRAYSIZE(events)] = { wake };
        DWORD map[ARRAYSIZE(events)] = {};
        const bool watch[] = { true, !exited, reader.io.pending, !exited && writer.io.pending };
        for (DWORD i = 1; i < ARRAYSIZE(events); ++i) {
            if (!watch[i]) continue;
            map[count] = i;
            waiting[count++] = events[i];
        }
        const DWORD status = WaitForMultipleObjects(count, waiting, FALSE, progress ? 0 : (retryNotify ? 10 : INFINITE));
        if (status == WAIT_TIMEOUT) continue;
        if (status >= WAIT_OBJECT_0 + count) break;
        DWORD transferred = 0;
        switch (map[status - WAIT_OBJECT_0]) {
        case 1:
            exited = true;
            // Kill stray descendants retaining the pipe, then drain buffered stdout.
            child.killTree();
            writer.io.cancel(child.input.value);
            break;
        case 2:
            if (!reader.io.collect(child.output.value, &transferred) || !reader.received(transferred)) goto done;
            break;
        case 3:
            if (!writer.io.collect(child.input.value, &transferred) || !writer.written(transferred)) goto done;
            break;
        default:
            break;
        }
    }
done:
    child.killTree();
    reader.io.cancel(child.output.value);
    writer.io.cancel(child.input.value);
}

void CALLBACK runServer(PTP_CALLBACK_INSTANCE instance, void* context) {
    CallbackMayRunLong(instance);
    auto* server = static_cast<SweepLsp*>(context);
    Handle wake;
    wake.value = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    AcquireSRWLockExclusive(&queueLock);
    server->wake = wake.value;
    const bool stopped = server->stopping;
    ReleaseSRWLockExclusive(&queueLock);
    if (wake && !stopped) {
        Child child;
        if (child.launch(server)) runPipes(server, child, wake.value);
        child.reap();
    }

    AcquireSRWLockExclusive(&queueLock);
    server->exited = true;
    FrameQueue unused = server->outgoing;
    server->outgoing = {};
    if (!server->stopping) {
        if (!server->incoming.head) linkReadyLocked(server);
        server->terminal = true;
    }
    bool notified = notifyLocked();
    ReleaseSRWLockExclusive(&queueLock);
    unused.clear();
    // PostMessage can fail if the window queue reaches its quota. Keep the
    // terminal notification alive until we can wake the window or it closes.
    while (!notified) {
        if (wake) WaitForSingleObject(wake.value, 10);
        else Sleep(10);
        bool retry = false;
        if (stopping(server, &retry)) break;
        notified = !retry;
    }
    AcquireSRWLockExclusive(&queueLock);
    server->wake = nullptr;
    ReleaseSRWLockExclusive(&queueLock);
    release(server);
}

} // namespace

extern "C" SweepLsp* sweep_lsp_start(uint32_t server_kind, uint32_t token, const uint8_t* root, size_t root_len, bool workspace_tools) {
    const HWND window = sweep_native_window();
    if (!window || server_kind >= ARRAYSIZE(servers)) return nullptr;
    if (root_len && (!root || root_len > kCommandChars * 4)) return nullptr;
    auto* server = static_cast<SweepLsp*>(calloc(1, sizeof(SweepLsp) + root_len));
    if (!server) return nullptr;
    server->rootLen = root_len;
    if (root_len) memcpy(server + 1, root, root_len);
    server->kind = server_kind;
    server->token = token;
    server->workspaceTools = workspace_tools;
    server->refs = 2;
    AcquireSRWLockExclusive(&queueLock);
    outputWindow = window;
    linkActiveLocked(server);
    ReleaseSRWLockExclusive(&queueLock);
    if (!TrySubmitThreadpoolCallback(runServer, server, nullptr)) {
        AcquireSRWLockExclusive(&queueLock);
        unlinkActiveLocked(server);
        ReleaseSRWLockExclusive(&queueLock);
        free(server);
        return nullptr;
    }
    return server;
}

extern "C" bool sweep_lsp_send(SweepLsp* server, const uint8_t* json, size_t len) {
    if (!server || !json || len == 0 || len > kMaxFrame) return false;
    AcquireSRWLockShared(&queueLock);
    const bool canSend = !server->stopping && !server->exited && server->outgoing.fits(len);
    ReleaseSRWLockShared(&queueLock);
    // Only the window thread sends; the worker can only make more room.
    if (!canSend) return false;
    Frame* frame = makeFrame(len, kHeaderSpace);
    if (!frame) return false;
    memcpy(frame->data() + kHeaderSpace, json, len);
    AcquireSRWLockExclusive(&queueLock);
    const bool live = !server->stopping && !server->exited;
    if (live) {
        const bool idle = !server->outgoing.head;
        server->outgoing.push(frame);
        if (idle) wakeLocked(server);
    }
    ReleaseSRWLockExclusive(&queueLock);
    if (!live) free(frame);
    return live;
}

extern "C" void sweep_lsp_stop(SweepLsp* server) {
    if (!server) return;
    AcquireSRWLockExclusive(&queueLock);
    if (!server->stopping) {
        server->stopping = true;
        unlinkActiveLocked(server);
        if (server->incoming.head || server->terminal) unlinkReadyLocked(server);
        wakeLocked(server);
    }
    ReleaseSRWLockExclusive(&queueLock);
    release(server);
}

bool sweep_lsp_drain_output_internal(const SweepWindowCallbacks& callbacks) {
    LARGE_INTEGER frequency;
    LARGE_INTEGER start;
    const bool timed = QueryPerformanceFrequency(&frequency) && QueryPerformanceCounter(&start);
    size_t bytes = 0;
    for (size_t i = 0; i < 8; ++i) {
        AcquireSRWLockExclusive(&queueLock);
        SweepLsp* server = readyHead;
        if (!server) {
            outputScheduled = false;
            ReleaseSRWLockExclusive(&queueLock);
            return false;
        }
        Frame* frame = server->incoming.pop();
        const uint32_t token = server->token;
        unlinkReadyLocked(server);
        if (frame) {
            if (server->incoming.head || server->terminal) linkReadyLocked(server);
            if (server->readBlocked) {
                server->readBlocked = false;
                wakeLocked(server);
            }
        } else {
            server->terminal = false;
        }
        ReleaseSRWLockExclusive(&queueLock);

        const size_t len = frame ? frame->len : 0;
        if (callbacks.lsp_message) callbacks.lsp_message(callbacks.context, token, frame ? frame->data() : nullptr, len);
        free(frame);
        bytes += len;
        LARGE_INTEGER now;
        if (bytes >= 256 * 1024 || (timed && QueryPerformanceCounter(&now) &&
            now.QuadPart - start.QuadPart >= frequency.QuadPart / 500)) break;
    }
    AcquireSRWLockExclusive(&queueLock);
    const bool remaining = readyHead != nullptr;
    if (!remaining) outputScheduled = false;
    ReleaseSRWLockExclusive(&queueLock);
    return remaining;
}

void sweep_lsp_detach_window_internal(HWND hwnd) {
    AcquireSRWLockExclusive(&queueLock);
    if (outputWindow == hwnd) {
        for (SweepLsp* server = activeHead; server; server = server->activeNext) {
            server->stopping = true;
            wakeLocked(server);
        }
        activeHead = readyHead = readyTail = nullptr;
        outputWindow = nullptr;
        outputScheduled = false;
    }
    ReleaseSRWLockExclusive(&queueLock);
}
