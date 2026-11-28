#include "sweep_platform.h"
#include <windows.h>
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
constexpr size_t kSearchPathBytes = 4096;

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
    size_t searchPathsLen;
    FrameQueue outgoing;
    FrameQueue incoming;
    char resolvedName[24];
    uint8_t resolvedNameLen;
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

struct CandidateSpec {
    const wchar_t* binary;
    const char* shortName;
    const wchar_t* extraArgs;
};

constexpr CandidateSpec kTsCandidates[] = {
    { L"typescript-language-server", "ts-ls", L"--stdio" },
    { L"vtsls", "vtsls", L"--stdio" },
    { L"tsgo", "tsgo", L"--lsp --stdio" },
};

constexpr CandidateSpec kPythonCandidates[] = {
    { L"basedpyright-langserver", "basedpyright", L"--stdio" },
    { L"pyright-langserver", "pyright", L"--stdio" },
    { L"ty", "ty", L"server" },
    { L"pylsp", "pylsp", nullptr },
    { L"jedi-language-server", "jedi", nullptr },
};

constexpr CandidateSpec kJavaCandidates[] = {
    { L"jdtls", "jdtls", nullptr },
};

constexpr CandidateSpec kZigCandidates[] = {
    { L"zls", "zls", nullptr },
};

constexpr CandidateSpec kCppCandidates[] = {
    { L"clangd", "clangd", L"--header-insertion-decorators=0" },
};

constexpr CandidateSpec kRustCandidates[] = {
    { L"rust-analyzer", "rust-analyzer", nullptr },
};

constexpr CandidateSpec kGoCandidates[] = {
    { L"gopls", "gopls", nullptr },
};

constexpr CandidateSpec kLuaCandidates[] = {
    { L"lua-language-server", "lua-ls", nullptr },
};

constexpr CandidateSpec kJsonCandidates[] = {
    { L"vscode-json-language-server", "json-ls", L"--stdio" },
    { L"vscode-json-languageserver", "json-ls", L"--stdio" },
    { L"biome", "biome", L"lsp-proxy" },
};

constexpr CandidateSpec kHtmlCandidates[] = {
    { L"vscode-html-language-server", "html-ls", L"--stdio" },
    { L"vscode-html-languageserver", "html-ls", L"--stdio" },
};

constexpr CandidateSpec kCssCandidates[] = {
    { L"vscode-css-language-server", "css-ls", L"--stdio" },
    { L"vscode-css-languageserver", "css-ls", L"--stdio" },
};

constexpr CandidateSpec kSvelteCandidates[] = {
    { L"svelteserver", "svelte-ls", L"--stdio" },
};

constexpr struct ServerKindSpec {
    const wchar_t* overrideEnv;
    const CandidateSpec* candidates;
    size_t candidateCount;
    bool checkNodeModules = false;
} servers[] = {
    { L"SWEEP_LSP_TYPESCRIPT", kTsCandidates, ARRAYSIZE(kTsCandidates), true },
    { L"SWEEP_LSP_PYTHON", kPythonCandidates, ARRAYSIZE(kPythonCandidates), true },
    { L"SWEEP_LSP_JAVA", kJavaCandidates, ARRAYSIZE(kJavaCandidates) },
    { L"SWEEP_LSP_ZIG", kZigCandidates, ARRAYSIZE(kZigCandidates) },
    { L"SWEEP_LSP_CPP", kCppCandidates, ARRAYSIZE(kCppCandidates) },
    { L"SWEEP_LSP_RUST", kRustCandidates, ARRAYSIZE(kRustCandidates) },
    { L"SWEEP_LSP_GO", kGoCandidates, ARRAYSIZE(kGoCandidates) },
    { L"SWEEP_LSP_LUA", kLuaCandidates, ARRAYSIZE(kLuaCandidates) },
    { L"SWEEP_LSP_JSON", kJsonCandidates, ARRAYSIZE(kJsonCandidates), true },
    { L"SWEEP_LSP_HTML", kHtmlCandidates, ARRAYSIZE(kHtmlCandidates), true },
    { L"SWEEP_LSP_CSS", kCssCandidates, ARRAYSIZE(kCssCandidates), true },
    { L"SWEEP_LSP_SVELTE", kSvelteCandidates, ARRAYSIZE(kSvelteCandidates), true },
};

// Windows Conda/Pixi activation puts these directories before PATH.
constexpr const wchar_t* prefixBins[] = {
    L"", L"\\Library\\mingw-w64\\bin", L"\\Library\\usr\\bin", L"\\Library\\bin", L"\\Scripts", L"\\bin",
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

bool validRelativeCharacter(wchar_t c) {
    return c >= 32 && !wcschr(L"<>\"|?*:;", c);
}

wchar_t* workspaceDirectory(wchar_t* out, const wchar_t* limit,
    const wchar_t* root, size_t rootLen, const wchar_t* part, size_t len) {
    if (!rootLen || !len || separator(*part) || rootLen >= static_cast<size_t>(limit - out)) return nullptr;
    wchar_t* end = copyPath(out, root, rootLen);
    const wchar_t* floor = end;
    const wchar_t* stop = part + len;
    while (part < stop) {
        const wchar_t* first = part;
        while (part < stop && !separator(*part)) {
            if (!validRelativeCharacter(*part)) return nullptr;
            ++part;
        }
        const size_t count = part - first;
        if (part < stop) ++part;
        if (!count || (count == 1 && first[0] == L'.')) continue;
        if (count == 2 && first[0] == L'.' && first[1] == L'.') {
            if (end == floor) return nullptr;
            while (end > floor && !separator(end[-1])) --end;
            if (end > floor) --end;
            continue;
        }
        // Win32 strips trailing spaces and dots; don't let a component acquire
        // a different meaning after we check it for parent traversal.
        if (first[count - 1] == L' ' || first[count - 1] == L'.') return nullptr;
        if (count + 1 >= static_cast<size_t>(limit - end)) return nullptr;
        if (!separator(end[-1])) *end++ = L'\\';
        end = copyPath(end, first, count);
    }
    return end;
}

size_t configuredPath(const SweepLsp& server, wchar_t (&out)[kCommandChars]) {
    wchar_t entries[kSearchPathBytes];
    const char* bytes = reinterpret_cast<const char*>(&server + 1);
    const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes + server.rootLen,
        static_cast<int>(server.searchPathsLen), entries, ARRAYSIZE(entries));
    if (!count) return 0;

    wchar_t root[kCommandChars];
    size_t rootLen = 0;
    if (server.workspaceTools && server.rootLen) {
        const int len = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes,
            static_cast<int>(server.rootLen), root, ARRAYSIZE(root));
        if (len && absolutePath(root, len) && !wmemchr(root, L';', len)) rootLen = len;
    }

    wchar_t* end = out;
    const wchar_t* limit = out + ARRAYSIZE(out);
    const wchar_t* stop = entries + count;
    for (const wchar_t* part = entries; part < stop;) {
        const wchar_t* next = wmemchr(part, L';', stop - part);
        const size_t len = (next ? next : stop) - part;
        wchar_t* dest = end + (end != out);
        if (dest == limit) break;
        wchar_t* added = nullptr;
        if (absolutePath(part, len)) {
            if (len < static_cast<size_t>(limit - dest)) added = copyPath(dest, part, len);
        } else {
            added = workspaceDirectory(dest, limit, root, rootLen, part, len);
        }
        if (added) {
            if (end != out) *end = L';';
            end = added;
        }
        part = next ? next + 1 : stop;
    }
    return end - out;
}

bool fileExists(const wchar_t* path) {
    const DWORD attrs = GetFileAttributesW(path);
    return attrs != INVALID_FILE_ATTRIBUTES && !(attrs & FILE_ATTRIBUTE_DIRECTORY);
}

bool dirExists(const wchar_t* path) {
    const DWORD attrs = GetFileAttributesW(path);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

bool pathContainsEntry(const wchar_t* start, const wchar_t* end, const wchar_t* candidate, size_t candLen) {
    for (const wchar_t* p = start; p < end;) {
        const wchar_t* sep = wmemchr(p, L';', end - p);
        const size_t len = (sep ? sep : end) - p;
        if (len == candLen && _wcsnicmp(p, candidate, len) == 0) return true;
        p = sep ? sep + 1 : end;
    }
    return false;
}

void appendPathEntry(wchar_t* pathStart, wchar_t*& out, const wchar_t* limit, const wchar_t* raw, size_t len) {
    while (len > 1 && separator(raw[len - 1]) && !(len == 3 && raw[1] == L':')) --len;
    if (!absolutePath(raw, len) || wmemchr(raw, L';', len)) return;
    if (pathContainsEntry(pathStart, out, raw, len)) return;
    const size_t need = (out != pathStart ? 1 : 0) + len + 1;
    if (need > static_cast<size_t>(limit - out)) return;
    if (out != pathStart) *out++ = L';';
    out = copyPath(out, raw, len);
}

void appendPathList(wchar_t* pathStart, wchar_t*& out, const wchar_t* limit, const wchar_t* raw) {
    if (!raw) return;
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
        if (!quoted && len) appendPathEntry(pathStart, out, limit, raw, len);
        raw = next;
    }
}

bool readRegistryPath(HKEY rootKey, const wchar_t* subkey, wchar_t (&out)[kCommandChars]) {
    DWORD type = 0;
    DWORD bytes = sizeof(out);
    if (RegGetValueW(rootKey, subkey, L"Path", RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ, &type, out, &bytes) != ERROR_SUCCESS) {
        out[0] = L'\0';
        return false;
    }
    out[ARRAYSIZE(out) - 1] = L'\0';
    return out[0] != L'\0';
}

struct LaunchEnvironment {
    wchar_t* source = GetEnvironmentStringsW();
    wchar_t* block = nullptr;
    wchar_t userRegPath[kCommandChars] = {};
    wchar_t machineRegPath[kCommandChars] = {};

    ~LaunchEnvironment() {
        free(block);
        if (source) FreeEnvironmentStringsW(source);
    }

    const wchar_t* get(const wchar_t* name) const {
        if (!source) return nullptr;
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

    void loadRegistryPaths() {
        readRegistryPath(HKEY_CURRENT_USER, L"Environment", userRegPath);
        readRegistryPath(HKEY_LOCAL_MACHINE, L"SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment", machineRegPath);
    }

    bool build(const SweepLsp& server, const wchar_t* resolvedDir, const wchar_t* resolvedPrefix) {
        if (!source) return false;
        constexpr wchar_t noCwd[] = L"NoDefaultCurrentDirectoryInExePath";
        constexpr wchar_t pathKey[] = L"PATH=";
        const wchar_t* rawPath = get(L"PATH");
        const wchar_t* end = source;
        while (*end) end += wcslen(end) + 1;
        wchar_t configured[kCommandChars];
        const size_t configuredLen = server.searchPathsLen ? configuredPath(server, configured) : 0;
        const size_t extraPathCap = kCommandChars;
        block = static_cast<wchar_t*>(malloc((end - source + ARRAYSIZE(noCwd) + ARRAYSIZE(pathKey) + extraPathCap + 8) * sizeof(wchar_t)));
        if (!block) return false;
        wchar_t* out = block;
        bool insertedNoCwd = false;
        bool insertedPath = false;
        // The inherited environment is sorted case-insensitively. Maintain that order.
        for (const wchar_t* entry = source;;) {
            if (!insertedNoCwd && (!*entry || CompareStringOrdinal(entry, -1, noCwd, -1, TRUE) != CSTR_LESS_THAN)) {
                out = copy(out, noCwd, ARRAYSIZE(noCwd) - 1);
                *out++ = L'=';
                *out++ = L'1';
                *out++ = L'\0';
                insertedNoCwd = true;
            }
            if (!insertedPath && (!*entry || CompareStringOrdinal(entry, -1, pathKey, -1, TRUE) != CSTR_LESS_THAN)) {
                out = copy(out, pathKey, ARRAYSIZE(pathKey) - 1);
                wchar_t* pathStart = out;
                wchar_t* pathLimit = pathStart + extraPathCap - 2;
                if (configuredLen) {
                    configured[configuredLen] = L'\0';
                    appendPathList(pathStart, out, pathLimit, configured);
                }
                if (resolvedPrefix && *resolvedPrefix) {
                    const size_t plen = wcslen(resolvedPrefix);
                    for (const wchar_t* suffix : prefixBins) {
                        wchar_t joined[kCommandChars];
                        const size_t slen = wcslen(suffix);
                        if (plen + slen < ARRAYSIZE(joined)) {
                            copy(copy(joined, resolvedPrefix, plen), suffix, slen);
                            joined[plen + slen] = L'\0';
                            appendPathEntry(pathStart, out, pathLimit, joined, plen + slen);
                        }
                    }
                }
                if (resolvedDir && *resolvedDir) {
                    appendPathEntry(pathStart, out, pathLimit, resolvedDir, wcslen(resolvedDir));
                }
                appendPathList(pathStart, out, pathLimit, rawPath);
                appendPathList(pathStart, out, pathLimit, userRegPath);
                appendPathList(pathStart, out, pathLimit, machineRegPath);
                // Common runtime helper directories so .cmd shims find node/python when launched from Explorer.
                constexpr struct { const wchar_t* key; const wchar_t* rel; } runtimeDirs[] = {
                    { L"PIXI_HOME", L"bin" },
                    { L"USERPROFILE", L".pixi\\bin" },
                    { L"USERPROFILE", L".pixi\\envs\\nodejs" },
                    { L"ProgramFiles", L"nodejs" },
                    { L"APPDATA", L"npm" },
                    { L"LOCALAPPDATA", L"pnpm" },
                    { L"USERPROFILE", L".bun\\bin" },
                    { L"USERPROFILE", L".local\\bin" },
                    { L"USERPROFILE", L".cargo\\bin" },
                    { L"USERPROFILE", L"go\\bin" },
                };
                for (const auto& rt : runtimeDirs) {
                    const wchar_t* base = get(rt.key);
                    if (!base) continue;
                    wchar_t dir[kCommandChars];
                    const size_t blen = wcslen(base);
                    const size_t rlen = wcslen(rt.rel);
                    if (blen + rlen + 2 >= ARRAYSIZE(dir)) continue;
                    wchar_t* endDir = copyPath(dir, base, blen);
                    if (*rt.rel) {
                        if (!separator(endDir[-1])) *endDir++ = L'\\';
                        endDir = copy(endDir, rt.rel, rlen);
                    }
                    *endDir = L'\0';
                    if (dirExists(dir)) appendPathEntry(pathStart, out, pathLimit, dir, static_cast<size_t>(endDir - dir));
                }
                *out++ = L'\0';
                insertedPath = true;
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

bool findLauncher(const wchar_t* base, size_t len, const wchar_t* relative, const wchar_t* binary, wchar_t* image, bool* cmd) {
    const size_t nameLen = wcslen(binary);
    if (len + wcslen(relative) + nameLen + 8 >= kCommandChars) return false;
    wchar_t* out = joinDirectory(image, base, len, relative);
    if (!out) return false;
    if (!separator(out[-1])) *out++ = L'\\';
    out = LaunchEnvironment::copy(out, binary, nameLen);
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

bool findPixiLauncher(const wchar_t* prefix, const wchar_t* binary, wchar_t* image, bool* cmd) {
    const size_t len = wcslen(prefix);
    if (!joinDirectory(image, prefix, len, L"conda-meta\\pixi") || !fileExists(image)) return false;
    for (const wchar_t* suffix : prefixBins) {
        if (findLauncher(prefix, len, *suffix ? suffix + 1 : suffix, binary, image, cmd)) return true;
    }
    return false;
}

bool findInPixiEnvDir(const wchar_t* envDir, size_t len, const wchar_t* binary, wchar_t* image, bool* cmd) {
    for (const wchar_t* suffix : prefixBins) {
        if (findLauncher(envDir, len, *suffix ? suffix + 1 : suffix, binary, image, cmd)) return true;
    }
    return false;
}

bool containsDirectory(const wchar_t* base, const wchar_t* path, size_t len) {
    size_t baseLen = wcslen(base);
    while (baseLen && separator(base[baseLen - 1])) --baseLen;
    return baseLen && len >= baseLen && _wcsnicmp(base, path, baseLen) == 0 &&
        (len == baseLen || separator(path[baseLen]));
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

bool resolveFromPathString(const wchar_t* pathList, const wchar_t* binary, wchar_t* image, bool* cmd) {
    if (!pathList) return false;
    for (const wchar_t* part = pathList; *part;) {
        const wchar_t* end = wcschr(part, L';');
        size_t len = end ? static_cast<size_t>(end - part) : wcslen(part);
        const wchar_t* dir = part;
        if (len >= 2 && dir[0] == L'"' && dir[len - 1] == L'"') {
            ++dir;
            len -= 2;
        }
        if (len && findLauncher(dir, len, L"", binary, image, cmd)) return true;
        if (!end) break;
        part = end + 1;
    }
    return false;
}

bool searchSubdirsDepth(const wchar_t* dir, const wchar_t* subRel, const wchar_t* namePrefix,
    const wchar_t* binary, wchar_t* image, bool* cmd, int depth) {
    if (!dirExists(dir)) return false;
    wchar_t pattern[kCommandChars];
    const size_t dlen = wcslen(dir);
    const size_t nlen = namePrefix ? wcslen(namePrefix) : 0;
    if (dlen + nlen + 4 >= ARRAYSIZE(pattern)) return false;
    wchar_t* p = copyPath(pattern, dir, dlen);
    if (!separator(p[-1])) *p++ = L'\\';
    if (nlen) p = LaunchEnvironment::copy(p, namePrefix, nlen);
    *p++ = L'*';
    *p = L'\0';

    WIN32_FIND_DATAW fd = {};
    HANDLE h = FindFirstFileExW(pattern, FindExInfoBasic, &fd, FindExSearchLimitToDirectories, nullptr, FIND_FIRST_EX_LARGE_FETCH);
    if (h == INVALID_HANDLE_VALUE) return false;

    bool found = false;
    unsigned visited = 0;
    do {
        if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
        if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
        if (++visited > 128) break;
        wchar_t child[kCommandChars];
        if (!joinDirectory(child, dir, dlen, fd.cFileName)) continue;
        if (depth <= 1) {
            if (findLauncher(child, wcslen(child), subRel, binary, image, cmd)) {
                found = true;
                break;
            }
        } else if (searchSubdirsDepth(child, subRel, nullptr, binary, image, cmd, depth - 1)) {
            found = true;
            break;
        }
    } while (FindNextFileW(h, &fd));

    FindClose(h);
    return found;
}

bool resolveWorkspace(const SweepLsp& server, const LaunchEnvironment& env, const ServerKindSpec& kindSpec,
    wchar_t* prefix, wchar_t* image, bool* cmd, size_t* matchedIdx) {
    if (!server.rootLen) return false;
    wchar_t root[kCommandChars];
    const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, reinterpret_cast<const char*>(&server + 1),
        static_cast<int>(server.rootLen), root, ARRAYSIZE(root) - 1);
    if (!count) return false;
    root[count] = L'\0';
    size_t len = count;

    if (const wchar_t* active = env.get(L"PIXI_PROJECT_ROOT"); active && containsDirectory(active, root, len)) {
        if (const wchar_t* conda = env.get(L"CONDA_PREFIX"); conda && !wcschr(conda, L';')) {
            for (size_t i = 0; i < kindSpec.candidateCount; ++i) {
                if (findPixiLauncher(conda, kindSpec.candidates[i].binary, image, cmd)) {
                    *copyPath(prefix, conda, wcslen(conda)) = L'\0';
                    *matchedIdx = i;
                    return true;
                }
            }
        }
    }

    // Single-file opens start at the file's parent. Stop at the drive/share root.
    for (unsigned depth = 0; depth < 32 && absolutePath(root, len); ++depth) {
        if (joinDirectory(prefix, root, len, L".pixi\\envs\\default") && !wcschr(prefix, L';')) {
            for (size_t i = 0; i < kindSpec.candidateCount; ++i) {
                if (findPixiLauncher(prefix, kindSpec.candidates[i].binary, image, cmd)) {
                    *matchedIdx = i;
                    return true;
                }
            }
        }
        if (kindSpec.checkNodeModules) {
            for (size_t i = 0; i < kindSpec.candidateCount; ++i) {
                if (findLauncher(root, len, L"node_modules\\.bin", kindSpec.candidates[i].binary, image, cmd)) {
                    *prefix = L'\0';
                    *matchedIdx = i;
                    return true;
                }
            }
        }
        if (server.kind == 1) {
            for (size_t i = 0; i < kindSpec.candidateCount; ++i) {
                if (findLauncher(root, len, L".venv\\Scripts", kindSpec.candidates[i].binary, image, cmd) ||
                    findLauncher(root, len, L"venv\\Scripts", kindSpec.candidates[i].binary, image, cmd)) {
                    *prefix = L'\0';
                    *matchedIdx = i;
                    return true;
                }
            }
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

bool resolveInstalledCandidate(const LaunchEnvironment& env, uint32_t kind, const wchar_t* binary,
    wchar_t* prefix, wchar_t* image, bool* cmd) {
    if (resolveFromPathString(env.get(L"PATH"), binary, image, cmd)) return true;
    if (resolveFromPathString(env.userRegPath, binary, image, cmd)) return true;
    if (resolveFromPathString(env.machineRegPath, binary, image, cmd)) return true;

    auto checkEnvLoc = [&](const wchar_t* envKey, const wchar_t* rel) -> bool {
        const wchar_t* base = env.get(envKey);
        return base && findLauncher(base, wcslen(base), rel, binary, image, cmd);
    };
    auto checkAbsLoc = [&](const wchar_t* absDir, const wchar_t* rel) -> bool {
        return findLauncher(absDir, wcslen(absDir), rel, binary, image, cmd);
    };

    // Universal user & package manager install locations.
    constexpr struct { const wchar_t* key; const wchar_t* relative; } commonLocations[] = {
        { L"PIXI_HOME", L"bin" },
        { L"USERPROFILE", L".pixi\\bin" },
        { L"NPM_CONFIG_PREFIX", L"" },
        { L"APPDATA", L"npm" },
        { L"PNPM_HOME", L"" },
        { L"LOCALAPPDATA", L"pnpm" },
        { L"BUN_INSTALL", L"bin" },
        { L"USERPROFILE", L".bun\\bin" },
        { L"VOLTA_HOME", L"bin" },
        { L"LOCALAPPDATA", L"Volta\\bin" },
        { L"FNM_MULTISHELL_PATH", L"" },
        { L"APPDATA", L"fnm\\aliases\\default" },
        { L"NVM_SYMLINK", L"" },
        { L"ProgramFiles", L"nodejs" },
        { L"USERPROFILE", L".deno\\bin" },
        { L"UV_TOOL_BIN_DIR", L"" },
        { L"USERPROFILE", L".local\\bin" },
        { L"PIPX_BIN_DIR", L"" },
        { L"CONDA_PREFIX", L"Scripts" },
        { L"CONDA_PREFIX", L"Library\\bin" },
        { L"LOCALAPPDATA", L"Microsoft\\WinGet\\Links" },
        { L"SCOOP", L"shims" },
        { L"USERPROFILE", L"scoop\\shims" },
        { L"ChocolateyInstall", L"bin" },
        { L"CARGO_HOME", L"bin" },
        { L"USERPROFILE", L".cargo\\bin" },
        { L"GOBIN", L"" },
        { L"GOPATH", L"bin" },
        { L"USERPROFILE", L"go\\bin" },
        { L"LOCALAPPDATA", L"nvim-data\\mason\\bin" },
    };
    for (const auto& loc : commonLocations) {
        if (checkEnvLoc(loc.key, loc.relative)) return true;
    }
    if (checkAbsLoc(L"C:\\ProgramData\\scoop\\shims", L"") ||
        checkAbsLoc(L"C:\\ProgramData\\chocolatey\\bin", L"")) {
        return true;
    }

    // Pixi named global environments (e.g. ~/.pixi/envs/nodejs for npm -g packages, ~/.pixi/envs/python, etc.).
    auto checkPixiEnvs = [&](const wchar_t* envKey, const wchar_t* rel) -> bool {
        const wchar_t* base = env.get(envKey);
        if (!base) return false;
        wchar_t envsDir[kCommandChars];
        if (!joinDirectory(envsDir, base, wcslen(base), rel) || !dirExists(envsDir)) return false;
        wchar_t pattern[kCommandChars];
        if (!joinDirectory(pattern, envsDir, wcslen(envsDir), L"*")) return false;
        WIN32_FIND_DATAW fd = {};
        HANDLE h = FindFirstFileExW(pattern, FindExInfoBasic, &fd, FindExSearchLimitToDirectories, nullptr, FIND_FIRST_EX_LARGE_FETCH);
        if (h == INVALID_HANDLE_VALUE) return false;
        bool found = false;
        unsigned visited = 0;
        do {
            if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
            if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
            if (++visited > 64) break;
            wchar_t child[kCommandChars];
            if (!joinDirectory(child, envsDir, wcslen(envsDir), fd.cFileName)) continue;
            if (findInPixiEnvDir(child, wcslen(child), binary, image, cmd)) {
                *copyPath(prefix, child, wcslen(child)) = L'\0';
                found = true;
                break;
            }
        } while (FindNextFileW(h, &fd));
        FindClose(h);
        return found;
    };
    if (checkPixiEnvs(L"PIXI_HOME", L"envs") || checkPixiEnvs(L"USERPROFILE", L".pixi\\envs")) return true;

    // Language-specific & editor-managed directories.
    if (kind == 1) {
        if (const wchar_t* appData = env.get(L"APPDATA")) {
            wchar_t uvTools[kCommandChars];
            if (joinDirectory(uvTools, appData, wcslen(appData), L"uv\\tools") &&
                searchSubdirsDepth(uvTools, L"Scripts", nullptr, binary, image, cmd, 1)) return true;
        }
        if (checkEnvLoc(L"USERPROFILE", L"miniforge3\\Scripts") || checkEnvLoc(L"USERPROFILE", L"miniconda3\\Scripts")) return true;
        if (const wchar_t* local = env.get(L"LOCALAPPDATA")) {
            wchar_t pyDir[kCommandChars];
            if (joinDirectory(pyDir, local, wcslen(local), L"Programs\\Python") &&
                searchSubdirsDepth(pyDir, L"Scripts", L"Python", binary, image, cmd, 1)) return true;
        }
    }

    if (kind == 4) {
        if (checkEnvLoc(L"ProgramFiles", L"LLVM\\bin") ||
            checkEnvLoc(L"VCINSTALLDIR", L"Tools\\Llvm\\x64\\bin") ||
            checkEnvLoc(L"VCINSTALLDIR", L"Tools\\Llvm\\bin") ||
            checkAbsLoc(L"C:\\msys64\\clang64\\bin", L"") ||
            checkAbsLoc(L"C:\\msys64\\ucrt64\\bin", L"") ||
            checkAbsLoc(L"C:\\msys64\\mingw64\\bin", L"")) {
            return true;
        }
        if (const wchar_t* pf = env.get(L"ProgramFiles")) {
            wchar_t vsDir[kCommandChars];
            if (joinDirectory(vsDir, pf, wcslen(pf), L"Microsoft Visual Studio") &&
                searchSubdirsDepth(vsDir, L"VC\\Tools\\Llvm\\x64\\bin", nullptr, binary, image, cmd, 2)) {
                return true;
            }
        }
        static constexpr const wchar_t* const kClangdGs[] = {
            L"Code\\User\\globalStorage\\llvm-vs-code-extensions.vscode-clangd\\install",
            L"VSCodium\\User\\globalStorage\\llvm-vs-code-extensions.vscode-clangd\\install",
        };
        for (const wchar_t* codeRel : kClangdGs) {
            if (const wchar_t* appData = env.get(L"APPDATA")) {
                wchar_t gsDir[kCommandChars];
                if (joinDirectory(gsDir, appData, wcslen(appData), codeRel) &&
                    searchSubdirsDepth(gsDir, L"bin", nullptr, binary, image, cmd, 2)) {
                    return true;
                }
            }
        }
    }

    if (kind == 3) {
        static constexpr const wchar_t* const kZlsGs[] = {
            L"Code\\User\\globalStorage\\ziglang.vscode-zig\\zls_install",
            L"VSCodium\\User\\globalStorage\\ziglang.vscode-zig\\zls_install",
        };
        for (const wchar_t* codeRel : kZlsGs) {
            if (checkEnvLoc(L"APPDATA", codeRel)) return true;
        }
    }

    if (kind == 5) {
        if (const wchar_t* rustupHome = env.get(L"RUSTUP_HOME")) {
            wchar_t tcDir[kCommandChars];
            if (joinDirectory(tcDir, rustupHome, wcslen(rustupHome), L"toolchains") &&
                searchSubdirsDepth(tcDir, L"bin", nullptr, binary, image, cmd, 1)) return true;
        }
        if (const wchar_t* userProfile = env.get(L"USERPROFILE")) {
            wchar_t tcDir[kCommandChars];
            if (joinDirectory(tcDir, userProfile, wcslen(userProfile), L".rustup\\toolchains") &&
                searchSubdirsDepth(tcDir, L"bin", nullptr, binary, image, cmd, 1)) return true;
        }
        static constexpr const wchar_t* const kRaGs[] = {
            L"Code\\User\\globalStorage\\rust-lang.rust-analyzer\\server",
            L"VSCodium\\User\\globalStorage\\rust-lang.rust-analyzer\\server",
        };
        for (const wchar_t* codeRel : kRaGs) {
            if (checkEnvLoc(L"APPDATA", codeRel)) return true;
        }
    }

    if (kind == 7) {
        if (const wchar_t* userProfile = env.get(L"USERPROFILE")) {
            static constexpr const wchar_t* const kExtRoots[] = {
                L".vscode\\extensions",
                L".vscode-insiders\\extensions",
            };
            for (const wchar_t* extRel : kExtRoots) {
                wchar_t extDir[kCommandChars];
                if (joinDirectory(extDir, userProfile, wcslen(userProfile), extRel) &&
                    searchSubdirsDepth(extDir, L"server\\bin", L"sumneko.lua-", binary, image, cmd, 1)) return true;
            }
        }
    }

    if (const wchar_t* local = env.get(L"LOCALAPPDATA")) {
        wchar_t dir[kCommandChars];
        if (joinDirectory(dir, local, wcslen(local), L"Microsoft\\WinGet\\Packages") &&
            (searchSubdirsDepth(dir, L"", nullptr, binary, image, cmd, 1) ||
             searchSubdirsDepth(dir, L"bin", nullptr, binary, image, cmd, 1))) return true;
        if (joinDirectory(dir, local, wcslen(local), L"Sublime Text\\Package Storage") &&
            (searchSubdirsDepth(dir, L"node_modules\\.bin", L"LSP-", binary, image, cmd, 2) ||
             searchSubdirsDepth(dir, L"bin", L"LSP-", binary, image, cmd, 1))) return true;
        if (joinDirectory(dir, local, wcslen(local), L"Zed\\languages") &&
            searchSubdirsDepth(dir, L"", nullptr, binary, image, cmd, 2)) return true;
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

static void hashWorkspacePath(const uint8_t* data, size_t len, uint8_t (&out)[16]) {
    uint64_t h1 = 14695981039346656037ULL;
    uint64_t h2 = 0x9e3779b97f4a7c15ULL;
    for (size_t i = 0; i < len; ++i) {
        h1 = (h1 ^ data[i]) * 1099511628211ULL;
        h2 = (h2 ^ static_cast<uint8_t>(data[i] + i)) * 0xbf58476d1ce4e5b9ULL;
    }
    memcpy(out, &h1, 8);
    memcpy(out + 8, &h2, 8);
}

bool appendJavaData(CommandLine& command, const LaunchEnvironment& env, SweepLsp* server, wchar_t* path) {
    const wchar_t* local = env.get(L"LOCALAPPDATA");
    if (!local) return false;
    const size_t len = wcslen(local);
    constexpr wchar_t base[] = L"Sweep";
    constexpr wchar_t storage[] = L"\\jdtls";
    uint8_t hash[16];
    if (!absolutePath(local, len) || len + ARRAYSIZE(base) + ARRAYSIZE(storage) + sizeof(hash) * 2 + 2 >= kCommandChars) {
        return false;
    }
    hashWorkspacePath(reinterpret_cast<const uint8_t*>(server + 1), server->rootLen, hash);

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
        env.loadRegistryPaths();
        const ServerKindSpec& kindSpec = servers[kind];
        wchar_t image[kCommandChars];
        wchar_t prefix[kCommandChars] = {};
        bool cmd = false;
        bool found = false;
        size_t matchedIdx = 0;
        const wchar_t* extraArgs = nullptr;
        const char* resolvedLabel = nullptr;

        if (const wchar_t* path = env.get(kindSpec.overrideEnv)) {
            if (!resolveOverride(path, image, &cmd)) return false;
            found = true;
            const wchar_t* base = wcsrchr(image, L'\\');
            base = base ? base + 1 : image;
            const wchar_t* dot = wcsrchr(base, L'.');
            const size_t stemLen = dot ? static_cast<size_t>(dot - base) : wcslen(base);
            for (size_t i = 0; i < kindSpec.candidateCount; ++i) {
                if (wcslen(kindSpec.candidates[i].binary) == stemLen &&
                    _wcsnicmp(base, kindSpec.candidates[i].binary, stemLen) == 0) {
                    extraArgs = kindSpec.candidates[i].extraArgs;
                    resolvedLabel = kindSpec.candidates[i].shortName;
                    break;
                }
            }
        }
        if (!found && server->searchPathsLen) {
            wchar_t configured[kCommandChars];
            if (const size_t clen = configuredPath(*server, configured)) {
                configured[clen] = L'\0';
                for (size_t i = 0; i < kindSpec.candidateCount; ++i) {
                    if (resolveFromPathString(configured, kindSpec.candidates[i].binary, image, &cmd)) {
                        found = true;
                        matchedIdx = i;
                        break;
                    }
                }
            }
        }
        if (!found && server->workspaceTools) {
            found = resolveWorkspace(*server, env, kindSpec, prefix, image, &cmd, &matchedIdx);
        }
        if (!found) {
            for (size_t i = 0; i < kindSpec.candidateCount; ++i) {
                if (resolveInstalledCandidate(env, kind, kindSpec.candidates[i].binary, prefix, image, &cmd)) {
                    found = true;
                    matchedIdx = i;
                    break;
                }
            }
        }
        if (!found) return false;
        if (!resolvedLabel) {
            extraArgs = kindSpec.candidates[matchedIdx].extraArgs;
            resolvedLabel = kindSpec.candidates[matchedIdx].shortName;
        }

        const wchar_t* basename = wcsrchr(image, L'\\');
        basename = basename ? basename + 1 : image;
        wchar_t resolvedDir[kCommandChars];
        const size_t dirLen = static_cast<size_t>(basename - image);
        if (dirLen < ARRAYSIZE(resolvedDir)) {
            memcpy(resolvedDir, image, dirLen * sizeof(wchar_t));
            resolvedDir[dirLen] = L'\0';
        } else {
            resolvedDir[0] = L'\0';
        }
        if (!env.build(*server, resolvedDir, prefix)) return false;

        // Publish resolved server short name for UI status chip.
        {
            char nameBuf[sizeof(server->resolvedName)] = {};
            size_t nlen = 0;
            if (resolvedLabel) {
                nlen = strlen(resolvedLabel);
                if (nlen > sizeof(nameBuf)) nlen = sizeof(nameBuf);
                memcpy(nameBuf, resolvedLabel, nlen);
            } else {
                const wchar_t* dot = wcsrchr(basename, L'.');
                const int stemChars = dot ? static_cast<int>(dot - basename) : static_cast<int>(wcslen(basename));
                const int utf8Len = stemChars > 0
                    ? WideCharToMultiByte(CP_UTF8, 0, basename, stemChars, nameBuf, sizeof(nameBuf), nullptr, nullptr)
                    : 0;
                nlen = utf8Len > 0 ? static_cast<size_t>(utf8Len) : 0;
            }
            AcquireSRWLockExclusive(&queueLock);
            memcpy(server->resolvedName, nameBuf, nlen);
            server->resolvedNameLen = static_cast<uint8_t>(nlen);
            ReleaseSRWLockExclusive(&queueLock);
        }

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
                (extraArgs && *extraArgs && (!command.put(L' ') || !command.append(extraArgs))) ||
                !command.put(L'"')) return false;
        } else if (!command.quoteArg(image) ||
            (extraArgs && *extraArgs && (!command.put(L' ') || !command.append(extraArgs))) ||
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

extern "C" SweepLsp* sweep_lsp_start(uint32_t kind, uint32_t token, const uint8_t* root, size_t root_len, bool workspace_tools,
    const uint8_t* search_paths, size_t search_paths_len) {
    const HWND window = sweep_native_window();
    if (!window || kind >= ARRAYSIZE(servers)) return nullptr;
    if (root_len && (!root || root_len > kCommandChars * 4)) return nullptr;
    if (search_paths_len && (!search_paths || search_paths_len > kSearchPathBytes)) return nullptr;
    auto* server = static_cast<SweepLsp*>(calloc(1, sizeof(SweepLsp) + root_len + search_paths_len));
    if (!server) return nullptr;
    server->rootLen = root_len;
    if (root_len) memcpy(server + 1, root, root_len);
    server->searchPathsLen = search_paths_len;
    if (search_paths_len) memcpy(reinterpret_cast<uint8_t*>(server + 1) + root_len, search_paths, search_paths_len);
    server->kind = kind;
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

extern "C" size_t sweep_lsp_server_name(SweepLsp* server, uint8_t* out_utf8, size_t cap) {
    if (!server || !out_utf8 || cap == 0) return 0;
    AcquireSRWLockShared(&queueLock);
    const size_t len = server->resolvedNameLen < cap ? server->resolvedNameLen : cap;
    if (len) memcpy(out_utf8, server->resolvedName, len);
    ReleaseSRWLockShared(&queueLock);
    return len;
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
