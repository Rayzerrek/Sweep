#include "sweep_platform.h"
#include "windows_process_internal.h"
#include <windows.h>
#include <shellapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

HWND sweep_native_window();
bool sweep_lsp_post_output_internal(HWND hwnd);

namespace {

using sweep_win::CommandLine;
using sweep_win::Handle;
using sweep_win::StdioAttributeList;

constexpr size_t kMaxFrame = 8 * 1024 * 1024;
constexpr size_t kQueuedBytes = 2 * kMaxFrame;
constexpr size_t kQueuedFrames = 128;
constexpr size_t kHeaderSpace = 32;
constexpr size_t kCommandChars = sweep_win::kCommandChars;
constexpr size_t kPathChars = 4096;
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
    char* resolvedPath;
    size_t resolvedPathLen;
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
        free(server->resolvedPath);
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

// With byte-mode named pipes, only the parent endpoints need overlapped IO.
// The child endpoints behave like the blocking stdio pipes servers expect.
bool makePipe(Handle& parent, Handle& child, bool parentReads) {
    SECURITY_ATTRIBUTES inherit = { sizeof(inherit), nullptr, TRUE };
    return sweep_win::makeOverlappedPipe(parent, child, parentReads, L"SweepLsp", 65536, inherit, pipeNumber);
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
    { L"tsc", "tsc", L"--lsp --stdio" },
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

constexpr CandidateSpec kOxlintCandidates[] = {
    { L"oxlint", "oxlint", L"--lsp" },
    { L"oxc_language_server", "oxlint", nullptr },
};

constexpr CandidateSpec kBiomeCandidates[] = {
    { L"biome", "biome", L"lsp-proxy" },
};

constexpr CandidateSpec kEslintCandidates[] = {
    { L"vscode-eslint-language-server", "eslint", L"--stdio" },
};

constexpr CandidateSpec kStylelintCandidates[] = {
    { L"stylelint-lsp", "stylelint", L"--stdio" },
};

constexpr CandidateSpec kRuffCandidates[] = {
    { L"ruff", "ruff", L"server" },
};

constexpr CandidateSpec kGolangciLintCandidates[] = {
    { L"golangci-lint-langserver", "golangci-lint", nullptr },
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
    { L"SWEEP_LSP_OXLINT", kOxlintCandidates, ARRAYSIZE(kOxlintCandidates), true },
    { L"SWEEP_LSP_BIOME", kBiomeCandidates, ARRAYSIZE(kBiomeCandidates), true },
    { L"SWEEP_LSP_ESLINT", kEslintCandidates, ARRAYSIZE(kEslintCandidates), true },
    { L"SWEEP_LSP_STYLELINT", kStylelintCandidates, ARRAYSIZE(kStylelintCandidates), true },
    { L"SWEEP_LSP_RUFF", kRuffCandidates, ARRAYSIZE(kRuffCandidates) },
    { L"SWEEP_LSP_GOLANGCI_LINT", kGolangciLintCandidates, ARRAYSIZE(kGolangciLintCandidates) },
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
    wchar_t userRegPath[kCommandChars];
    wchar_t machineRegPath[kCommandChars];
    bool registryLoaded = false;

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
        if (registryLoaded) return;
        registryLoaded = true;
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

wchar_t* joinDirectory(wchar_t* out, const wchar_t* base, size_t len, const wchar_t* relative, size_t cap = kCommandChars) {
    if (!absolutePath(base, len) || len + wcslen(relative) + 2 >= cap) return nullptr;
    wchar_t* end = copyPath(out, base, len);
    if (*relative) {
        if (!separator(end[-1])) *end++ = L'\\';
        end = LaunchEnvironment::copy(end, relative, wcslen(relative));
    }
    *end = L'\0';
    return end;
}

int parseTscMajorVersion(const char* text) {
    // Only TypeScript 7+ ships native --lsp --stdio inside tsc.
    for (const char* p = text; *p; ++p) {
        if (_strnicmp(p, "version", 7) != 0) continue;
        const char* q = p + 7;
        while (*q == ' ' || *q == '\t' || *q == ':') ++q;
        if (*q < '0' || *q > '9') continue;
        int major = 0;
        while (*q >= '0' && *q <= '9') {
            if (major < 1000) major = major * 10 + (*q - '0');
            ++q;
        }
        return major;
    }
    return 0;
}

bool tscSupportsLsp(const wchar_t* image, bool cmd) {
    if (cmd && wcspbrk(image, L"%!^&")) return false;
    const wchar_t* basename = wcsrchr(image, L'\\');
    basename = basename ? basename + 1 : image;
    wchar_t resolvedDir[kCommandChars];
    const size_t dirLen = static_cast<size_t>(basename - image);
    if (dirLen >= ARRAYSIZE(resolvedDir)) return false;
    memcpy(resolvedDir, image, dirLen * sizeof(wchar_t));
    resolvedDir[dirLen] = L'\0';

    LaunchEnvironment env;
    if (!env.source) return false;
    env.loadRegistryPaths();
    SweepLsp empty = {};
    if (!env.build(empty, resolvedDir, nullptr)) return false;

    wchar_t system[MAX_PATH];
    wchar_t interpreter[MAX_PATH];
    const wchar_t* application = image;
    CommandLine command;
    if (cmd) {
        const UINT len = GetSystemDirectoryW(system, ARRAYSIZE(system));
        if (len == 0 || len + ARRAYSIZE(L"\\cmd.exe") > ARRAYSIZE(interpreter)) return false;
        memcpy(interpreter, system, len * sizeof(wchar_t));
        memcpy(interpreter + len, L"\\cmd.exe", sizeof(L"\\cmd.exe"));
        application = interpreter;
        if (!command.quoteArg(interpreter) || !command.append(L" /D /V:OFF /S /C \"\"") ||
            !command.append(image) || !command.append(L"\" --version\"")) return false;
    } else if (!command.quoteArg(image) || !command.append(L" --version")) {
        return false;
    }
    const wchar_t* cwd = (cmd && separator(image[0])) ? system : resolvedDir;

    Handle readPipe;
    Handle writePipe;
    SECURITY_ATTRIBUTES inherit = { sizeof(inherit), nullptr, TRUE };
    if (!CreatePipe(&readPipe.value, &writePipe.value, &inherit, 0)) return false;
    SetHandleInformation(readPipe.value, HANDLE_FLAG_INHERIT, 0);

    Handle stdIn;
    stdIn.value = CreateFileW(L"\\\\.\\NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
        &inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    Handle stdErr;
    if (!stdIn || !sweep_win::openNullStdError(stdErr, inherit)) return false;
    Handle job;
    if (!sweep_win::createKillOnCloseJob(job)) return false;

    HANDLE inherited[] = { stdIn.value, writePipe.value, stdErr.value };
    StdioAttributeList attributes;
    if (!attributes.prepare(inherited, job.value)) return false;
    STARTUPINFOEXW startup = {};
    startup.StartupInfo.cb = sizeof(startup);
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput = stdIn.value;
    startup.StartupInfo.hStdOutput = writePipe.value;
    startup.StartupInfo.hStdError = stdErr.value;
    startup.lpAttributeList = attributes.list;
    PROCESS_INFORMATION info = {};
    const DWORD flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW;
    if (!CreateProcessW(application, command.finish(), nullptr, nullptr, TRUE, flags,
            env.block, cwd, &startup.StartupInfo, &info)) {
        return false;
    }
    Handle process;
    process.value = info.hProcess;
    CloseHandle(info.hThread);
    writePipe.close();

    char buf[256] = {};
    size_t total = 0;
    const ULONGLONG deadline = GetTickCount64() + 3000;
    bool exited = false;
    for (;;) {
        DWORD avail = 0;
        if (PeekNamedPipe(readPipe.value, nullptr, 0, nullptr, &avail, nullptr) && avail > 0) {
            char discard[256];
            DWORD got = 0;
            const bool intoBuf = total < sizeof(buf) - 1;
            char* dst = intoBuf ? buf + total : discard;
            const DWORD want = intoBuf ? static_cast<DWORD>(sizeof(buf) - 1 - total) : sizeof(discard);
            if (ReadFile(readPipe.value, dst, want, &got, nullptr) && intoBuf) total += got;
            if (got > 0) continue;
        }
        if (exited) break;
        const ULONGLONG now = GetTickCount64();
        if (now >= deadline) {
            job.close();
            WaitForSingleObject(process.value, INFINITE);
            return false;
        }
        const DWORD waitMs = static_cast<DWORD>(deadline - now < 25 ? deadline - now : 25);
        if (WaitForSingleObject(process.value, waitMs) == WAIT_OBJECT_0) exited = true;
    }
    buf[total] = '\0';
    DWORD exitCode = 1;
    if (!GetExitCodeProcess(process.value, &exitCode) || exitCode != 0) return false;
    return parseTscMajorVersion(buf) >= 7;
}

bool findLauncher(const wchar_t* base, size_t len, const wchar_t* relative, const wchar_t* binary,
    wchar_t* image, bool* cmd, bool skipRustup = false) {
    const size_t nameLen = wcslen(binary);
    const size_t suffixLen = nameLen < 6 ? 6 : nameLen;
    if (len + wcslen(relative) + suffixLen + 8 >= kCommandChars) return false;
    wchar_t* out = joinDirectory(image, base, len, relative);
    if (!out) return false;
    if (!separator(out[-1])) *out++ = L'\\';
    wchar_t* stem = out;
    out = LaunchEnvironment::copy(out, binary, nameLen);
    constexpr const wchar_t* extensions[] = { L".exe", L".cmd", L".bat" };
    const size_t count = cmd ? ARRAYSIZE(extensions) : 1;
    for (size_t i = 0; i < count; ++i) {
        memcpy(out, extensions[i], 5 * sizeof(wchar_t));
        if (fileExists(image)) {
            if (skipRustup) {
                memcpy(stem, L"rustup.exe", sizeof(L"rustup.exe"));
                if (fileExists(image)) return false;
                LaunchEnvironment::copy(stem, binary, nameLen);
                memcpy(out, extensions[i], 5 * sizeof(wchar_t));
            }
            if (cmd && _wcsicmp(binary, L"tsc") == 0 && !tscSupportsLsp(image, i != 0)) {
                continue;
            }
            if (cmd) *cmd = i != 0;
            return true;
        }
    }
    return false;
}

bool findInPixiEnvDir(const wchar_t* envDir, size_t len, const wchar_t* binary, wchar_t* image, bool* cmd, bool skipRustup = false) {
    for (const wchar_t* suffix : prefixBins) {
        if (findLauncher(envDir, len, *suffix ? suffix + 1 : suffix, binary, image, cmd, skipRustup)) return true;
    }
    return false;
}

bool findPixiLauncher(const wchar_t* prefix, const wchar_t* binary, wchar_t* image, bool* cmd) {
    const size_t len = wcslen(prefix);
    if (!joinDirectory(image, prefix, len, L"conda-meta\\pixi") || !fileExists(image)) return false;
    return findInPixiEnvDir(prefix, len, binary, image, cmd);
}

bool containsDirectory(const wchar_t* base, const wchar_t* path, size_t len) {
    size_t baseLen = wcslen(base);
    while (baseLen && separator(base[baseLen - 1])) --baseLen;
    return baseLen && len >= baseLen && _wcsnicmp(base, path, baseLen) == 0 &&
        (len == baseLen || separator(path[baseLen]));
}

bool validPixiEnvironmentName(const wchar_t* name) {
    if (!name || !*name) return false;
    const wchar_t* p = name;
    for (; *p; ++p) {
        if (*p < 32 || wcschr(L"\\/:*?\"<>|;", *p)) return false;
    }
    return p[-1] != L'.' && p[-1] != L' ';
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

bool resolveFromPathString(const wchar_t* pathList, const wchar_t* binary, wchar_t* image, bool* cmd, bool skipRustup = false) {
    if (!pathList) return false;
    for (const wchar_t* part = pathList; *part;) {
        const wchar_t* end = wcschr(part, L';');
        size_t len = end ? static_cast<size_t>(end - part) : wcslen(part);
        const wchar_t* dir = part;
        if (!cmd) {
            while (len && (*dir == L' ' || *dir == L'\t')) { ++dir; --len; }
            while (len && (dir[len - 1] == L' ' || dir[len - 1] == L'\t')) --len;
        }
        if (len >= 2 && dir[0] == L'"' && dir[len - 1] == L'"') {
            ++dir;
            len -= 2;
        }
        if (len && findLauncher(dir, len, L"", binary, image, cmd, skipRustup)) return true;
        if (!end) break;
        part = end + 1;
    }
    return false;
}

bool searchSubdirsDepth(const wchar_t* dir, const wchar_t* subRel, const wchar_t* namePrefix,
    const wchar_t* binary, wchar_t* image, bool* cmd, int depth, bool skipRustup) {
    if (!dirExists(dir)) return false;
    wchar_t pattern[kPathChars];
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
        wchar_t child[kPathChars];
        if (!joinDirectory(child, dir, dlen, fd.cFileName, ARRAYSIZE(child))) continue;
        if (depth <= 1) {
            if (findLauncher(child, wcslen(child), subRel, binary, image, cmd, skipRustup)) {
                found = true;
                break;
            }
        } else if (searchSubdirsDepth(child, subRel, nullptr, binary, image, cmd, depth - 1, skipRustup)) {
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

    const wchar_t* active = env.get(L"PIXI_PROJECT_ROOT");
    const bool activeMatches = active && containsDirectory(active, root, len);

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
        if (server.kind == 1 || server.kind == 16) {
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
    // The named environment is project-specific; CONDA_PREFIX may not be.
    if (activeMatches) {
        const wchar_t* name = env.get(L"PIXI_ENVIRONMENT_NAME");
        if (validPixiEnvironmentName(name) && joinDirectory(root, active, wcslen(active), L".pixi\\envs") &&
            joinDirectory(prefix, root, wcslen(root), name) && !wcschr(prefix, L';')) {
            for (size_t i = 0; i < kindSpec.candidateCount; ++i) {
                if (findPixiLauncher(prefix, kindSpec.candidates[i].binary, image, cmd)) {
                    *matchedIdx = i;
                    return true;
                }
            }
        }
    }
    *prefix = L'\0';
    return false;
}

struct InstalledExeCache {
    static constexpr size_t kCapacity = 64;
    static constexpr ULONGLONG kNegativeTtlMs = 30000;

    struct Entry {
        uint32_t kind = 0;
        wchar_t stem[64] = {};
        bool skipRustup = false;
        bool occupied = false;
        bool found = false;
        bool cmd = false;
        wchar_t* image = nullptr;
        wchar_t* prefix = nullptr;
        uint64_t lastUsed = 0;
        ULONGLONG timestampMs = 0;
    };

    SRWLOCK lock = SRWLOCK_INIT;
    Entry entries[kCapacity] = {};
    uint64_t clock = 0;

    static bool matches(const Entry& e, uint32_t kind, const wchar_t* binary, bool skipRustup) {
        return e.occupied && e.kind == kind && e.skipRustup == skipRustup && _wcsicmp(e.stem, binary) == 0;
    }

    bool lookup(uint32_t kind, const wchar_t* binary, bool skipRustup, wchar_t* prefix, wchar_t* image, bool* cmd, bool* outFound) {
        AcquireSRWLockShared(&lock);
        bool hit = false;
        for (const auto& e : entries) {
            if (!matches(e, kind, binary, skipRustup)) continue;
            if (e.found) {
                if (!e.image || GetFileAttributesW(e.image) == INVALID_FILE_ATTRIBUTES) {
                    break;
                }
                const size_t imgLen = wcslen(e.image);
                if (imgLen >= kCommandChars) break;
                wmemcpy(image, e.image, imgLen + 1);
                if (cmd) *cmd = e.cmd;
                if (prefix) {
                    if (e.prefix && e.prefix[0]) {
                        const size_t prefLen = wcslen(e.prefix);
                        if (prefLen >= kCommandChars) break;
                        wmemcpy(prefix, e.prefix, prefLen + 1);
                    } else {
                        *prefix = L'\0';
                    }
                }
                *outFound = true;
                hit = true;
            } else if (GetTickCount64() - e.timestampMs < kNegativeTtlMs) {
                *outFound = false;
                hit = true;
            }
            break;
        }
        ReleaseSRWLockShared(&lock);
        return hit;
    }

    void store(uint32_t kind, const wchar_t* binary, bool skipRustup, bool found, const wchar_t* prefix, const wchar_t* image, bool cmd) {
        if (wcslen(binary) >= ARRAYSIZE(entries[0].stem)) return;
        wchar_t* dupImage = (found && image && image[0]) ? _wcsdup(image) : nullptr;
        wchar_t* dupPrefix = (found && prefix && prefix[0]) ? _wcsdup(prefix) : nullptr;
        if (found && (!dupImage || (prefix && prefix[0] && !dupPrefix))) {
            free(dupImage);
            free(dupPrefix);
            return;
        }

        AcquireSRWLockExclusive(&lock);
        Entry* target = nullptr;
        for (auto& e : entries) {
            if (matches(e, kind, binary, skipRustup)) {
                target = &e;
                break;
            }
            if (!e.occupied && !target) target = &e;
        }
        if (!target) {
            target = &entries[0];
            for (size_t i = 1; i < kCapacity; ++i) {
                if (entries[i].lastUsed < target->lastUsed) target = &entries[i];
            }
        }
        free(target->image);
        free(target->prefix);
        target->kind = kind;
        wcscpy_s(target->stem, ARRAYSIZE(target->stem), binary);
        target->skipRustup = skipRustup;
        target->occupied = true;
        target->found = found;
        target->cmd = cmd;
        target->image = dupImage;
        target->prefix = dupPrefix;
        target->lastUsed = ++clock;
        target->timestampMs = GetTickCount64();
        ReleaseSRWLockExclusive(&lock);
    }
};

InstalledExeCache installedExeCache;

bool resolveInstalledCandidateUncached(LaunchEnvironment& env, uint32_t kind, const wchar_t* binary,
    wchar_t* prefix, wchar_t* image, bool* cmd, bool skipRustup = false) {
    if (resolveFromPathString(env.get(L"PATH"), binary, image, cmd, skipRustup)) return true;
    env.loadRegistryPaths();
    if (resolveFromPathString(env.userRegPath, binary, image, cmd, skipRustup)) return true;
    if (resolveFromPathString(env.machineRegPath, binary, image, cmd, skipRustup)) return true;

    auto checkEnvLoc = [&](const wchar_t* envKey, const wchar_t* rel) -> bool {
        const wchar_t* base = env.get(envKey);
        return base && findLauncher(base, wcslen(base), rel, binary, image, cmd, skipRustup);
    };
    auto checkAbsLoc = [&](const wchar_t* absDir, const wchar_t* rel) -> bool {
        return findLauncher(absDir, wcslen(absDir), rel, binary, image, cmd, skipRustup);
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
        wchar_t envsDir[kPathChars];
        if (!joinDirectory(envsDir, base, wcslen(base), rel, ARRAYSIZE(envsDir)) || !dirExists(envsDir)) return false;
        wchar_t pattern[kPathChars];
        if (!joinDirectory(pattern, envsDir, wcslen(envsDir), L"*", ARRAYSIZE(pattern))) return false;
        WIN32_FIND_DATAW fd = {};
        HANDLE h = FindFirstFileExW(pattern, FindExInfoBasic, &fd, FindExSearchLimitToDirectories, nullptr, FIND_FIRST_EX_LARGE_FETCH);
        if (h == INVALID_HANDLE_VALUE) return false;
        bool found = false;
        unsigned visited = 0;
        do {
            if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
            if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
            if (++visited > 64) break;
            wchar_t child[kPathChars];
            if (!joinDirectory(child, envsDir, wcslen(envsDir), fd.cFileName, ARRAYSIZE(child))) continue;
            if (findInPixiEnvDir(child, wcslen(child), binary, image, cmd, skipRustup)) {
                if (prefix) *copyPath(prefix, child, wcslen(child)) = L'\0';
                found = true;
                break;
            }
        } while (FindNextFileW(h, &fd));
        FindClose(h);
        return found;
    };
    if (checkPixiEnvs(L"PIXI_HOME", L"envs") || checkPixiEnvs(L"USERPROFILE", L".pixi\\envs")) return true;

    // Language-specific direct install locations (envKey == nullptr => absolute path in rel).
    static constexpr struct { uint32_t kind; const wchar_t* envKey; const wchar_t* rel; } kKindDirect[] = {
        { 1, L"USERPROFILE", L"miniforge3\\Scripts" },
        { 1, L"USERPROFILE", L"miniconda3\\Scripts" },
        { 3, L"APPDATA", L"Code\\User\\globalStorage\\ziglang.vscode-zig\\zls_install" },
        { 3, L"APPDATA", L"VSCodium\\User\\globalStorage\\ziglang.vscode-zig\\zls_install" },
        { 4, L"ProgramFiles", L"LLVM\\bin" },
        { 4, L"VCINSTALLDIR", L"Tools\\Llvm\\x64\\bin" },
        { 4, L"VCINSTALLDIR", L"Tools\\Llvm\\bin" },
        { 4, nullptr, L"C:\\msys64\\clang64\\bin" },
        { 4, nullptr, L"C:\\msys64\\ucrt64\\bin" },
        { 4, nullptr, L"C:\\msys64\\mingw64\\bin" },
        { 5, L"APPDATA", L"Code\\User\\globalStorage\\rust-lang.rust-analyzer\\server" },
        { 5, L"APPDATA", L"VSCodium\\User\\globalStorage\\rust-lang.rust-analyzer\\server" },
    };
    // Share Python/Go tool probe paths with companion linters (ruff, golangci-lint).
    const uint32_t probeKind = (kind == 16) ? 1 : (kind == 17) ? 6 : kind;
    for (const auto& loc : kKindDirect) {
        if (loc.kind != probeKind) continue;
        if (loc.envKey ? checkEnvLoc(loc.envKey, loc.rel) : checkAbsLoc(loc.rel, L"")) return true;
    }

    // Language-specific & editor-managed subdirectory probes (kind == 0xFFFFFFFF => any language).
    constexpr uint32_t kAnyKind = 0xFFFFFFFFu;
    static constexpr struct {
        uint32_t kind;
        const wchar_t* envKey;
        const wchar_t* relDir;
        const wchar_t* subRel;
        const wchar_t* namePrefix;
        int depth;
    } kSubdirProbes[] = {
        { 1, L"APPDATA", L"uv\\tools", L"Scripts", nullptr, 1 },
        { 1, L"LOCALAPPDATA", L"Programs\\Python", L"Scripts", L"Python", 1 },
        { 4, L"ProgramFiles", L"Microsoft Visual Studio", L"VC\\Tools\\Llvm\\x64\\bin", nullptr, 2 },
        { 4, L"APPDATA", L"Code\\User\\globalStorage\\llvm-vs-code-extensions.vscode-clangd\\install", L"bin", nullptr, 2 },
        { 4, L"APPDATA", L"VSCodium\\User\\globalStorage\\llvm-vs-code-extensions.vscode-clangd\\install", L"bin", nullptr, 2 },
        { 5, L"RUSTUP_HOME", L"toolchains", L"bin", nullptr, 1 },
        { 5, L"USERPROFILE", L".rustup\\toolchains", L"bin", nullptr, 1 },
        { 7, L"USERPROFILE", L".vscode\\extensions", L"server\\bin", L"sumneko.lua-", 1 },
        { 7, L"USERPROFILE", L".vscode-insiders\\extensions", L"server\\bin", L"sumneko.lua-", 1 },
        { kAnyKind, L"LOCALAPPDATA", L"Microsoft\\WinGet\\Packages", L"", nullptr, 1 },
        { kAnyKind, L"LOCALAPPDATA", L"Microsoft\\WinGet\\Packages", L"bin", nullptr, 1 },
        { kAnyKind, L"LOCALAPPDATA", L"Sublime Text\\Package Storage", L"node_modules\\.bin", L"LSP-", 2 },
        { kAnyKind, L"LOCALAPPDATA", L"Sublime Text\\Package Storage", L"bin", L"LSP-", 1 },
        { kAnyKind, L"LOCALAPPDATA", L"Zed\\languages", L"", nullptr, 2 },
    };
    wchar_t probeDir[kPathChars];
    for (const auto& probe : kSubdirProbes) {
        if (probe.kind != kAnyKind && probe.kind != probeKind) continue;
        const wchar_t* base = env.get(probe.envKey);
        if (!base) continue;
        if (joinDirectory(probeDir, base, wcslen(base), probe.relDir, ARRAYSIZE(probeDir)) &&
            searchSubdirsDepth(probeDir, probe.subRel, probe.namePrefix, binary, image, cmd, probe.depth, skipRustup)) {
            return true;
        }
    }
    return false;
}

bool resolveInstalledCandidate(LaunchEnvironment& env, uint32_t kind, const wchar_t* binary,
    wchar_t* prefix, wchar_t* image, bool* cmd, bool skipRustup = false) {
    bool cachedFound = false;
    if (installedExeCache.lookup(kind, binary, skipRustup, prefix, image, cmd, &cachedFound)) {
        return cachedFound;
    }
    wchar_t localPrefix[kPathChars] = {};
    wchar_t* resolvedPrefix = prefix ? prefix : localPrefix;
    bool localCmd = cmd ? *cmd : false;
    const bool found = resolveInstalledCandidateUncached(env, kind, binary, resolvedPrefix, image, &localCmd, skipRustup);
    if (found && cmd) *cmd = localCmd;
    installedExeCache.store(kind, binary, skipRustup, found, resolvedPrefix, image, localCmd);
    return found;
}

bool appendCommandArgs(CommandLine& command, const wchar_t* args, bool* hasData) {
    // The first word is parsed as argv[0], with different quoting rules.
    CommandLine parse;
    if (!parse.append(L"sweep ") || !parse.append(args)) return false;
    int count = 0;
    LPWSTR* words = CommandLineToArgvW(parse.finish(), &count);
    if (!words) return false;
    bool ok = true;
    for (int i = 1; ok && i < count; ++i) {
        if (wcscmp(words[i], L"-data") == 0) *hasData = true;
        ok = command.arg(words[i]);
    }
    LocalFree(words);
    return ok;
}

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

struct Child {
    Handle input;
    Handle output;
    Handle process;
    Handle job;

    bool launch(SweepLsp* server) {
        const uint32_t kind = server->kind;
        LaunchEnvironment env;
        if (!env.source) return false;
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
        env.loadRegistryPaths();
        if (!env.build(*server, resolvedDir, prefix)) return false;

        // Publish the launcher image, not its interpreter, for Tools status.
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
            const int imageChars = static_cast<int>(wcslen(image));
            const int pathBytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, image, imageChars,
                nullptr, 0, nullptr, nullptr);
            auto* path = pathBytes ? static_cast<char*>(malloc(pathBytes)) : nullptr;
            if (path && !WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, image, imageChars,
                path, pathBytes, nullptr, nullptr)) {
                free(path);
                path = nullptr;
            }
            AcquireSRWLockExclusive(&queueLock);
            memcpy(server->resolvedName, nameBuf, nlen);
            server->resolvedNameLen = static_cast<uint8_t>(nlen);
            server->resolvedPath = path;
            server->resolvedPathLen = path ? static_cast<size_t>(pathBytes) : 0;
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
            (args && *args && !appendCommandArgs(command, args, &hasData))) {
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
        if (!sweep_win::openNullStdError(childError, inherit)) return false;
        if (!sweep_win::createKillOnCloseJob(job)) return false;

        HANDLE inherited[] = { childInput.value, childOutput.value, childError.value };
        StdioAttributeList attributes;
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

bool skipJsonString(const uint8_t* data, size_t len, size_t* pos) {
    if (*pos >= len || data[*pos] != '"') return false;
    ++(*pos);
    while (*pos < len) {
        const uint8_t c = data[*pos];
        ++(*pos);
        if (c == '"') return true;
        if (c == '\\') {
            if (*pos >= len) return false;
            ++(*pos);
        }
    }
    return false;
}

bool skipJsonValue(const uint8_t* data, size_t len, size_t* pos) {
    while (*pos < len && (data[*pos] == ' ' || data[*pos] == '\t' || data[*pos] == '\r' || data[*pos] == '\n')) ++(*pos);
    if (*pos >= len) return false;
    const uint8_t first = data[*pos];
    if (first == '"') return skipJsonString(data, len, pos);
    if (first == '{' || first == '[') {
        size_t depth = 0;
        while (*pos < len) {
            const uint8_t c = data[*pos];
            if (c == '"') {
                if (!skipJsonString(data, len, pos)) return false;
                continue;
            }
            if (c == '{' || c == '[') ++depth;
            else if (c == '}' || c == ']') {
                if (depth == 0) return false;
                --depth;
                ++(*pos);
                if (depth == 0) return true;
                continue;
            }
            ++(*pos);
        }
        return false;
    }
    while (*pos < len) {
        const uint8_t c = data[*pos];
        if (c == ',' || c == '}' || c == ']' || c == ' ' || c == '\t' || c == '\r' || c == '\n') return true;
        ++(*pos);
    }
    return true;
}

bool isIgnoredNotification(const uint8_t* data, size_t len) {
    auto skipWs = [&](size_t& p) {
        while (p < len && (data[p] == ' ' || data[p] == '\t' || data[p] == '\r' || data[p] == '\n')) ++p;
    };
    size_t pos = 0;
    skipWs(pos);
    if (pos >= len || data[pos] != '{') return false;
    ++pos;
    bool ignoredMethod = false;
    for (;;) {
        skipWs(pos);
        if (pos >= len) return false;
        if (data[pos] == '}') return ignoredMethod;
        if (data[pos] == ',') {
            ++pos;
            continue;
        }
        const size_t keyStart = pos;
        if (!skipJsonString(data, len, &pos)) return false;
        const size_t keyLen = pos - keyStart;
        skipWs(pos);
        if (pos >= len || data[pos] != ':') return false;
        ++pos;
        skipWs(pos);
        if (keyLen == 4 && memcmp(data + keyStart, "\"id\"", 4) == 0) {
            if (pos + 4 <= len && memcmp(data + pos, "null", 4) == 0) {
                pos += 4;
                continue;
            }
            return false;
        }
        if ((keyLen == 8 && memcmp(data + keyStart, "\"result\"", 8) == 0) ||
            (keyLen == 7 && memcmp(data + keyStart, "\"error\"", 7) == 0)) {
            return false;
        }
        if (keyLen == 8 && memcmp(data + keyStart, "\"method\"", 8) == 0) {
            const size_t valStart = pos;
            if (!skipJsonString(data, len, &pos)) return false;
            const size_t valLen = pos - valStart;
            ignoredMethod =
                (valLen == 12 && memcmp(data + valStart, "\"$/progress\"", 12) == 0) ||
                (valLen == 19 && memcmp(data + valStart, "\"window/logMessage\"", 19) == 0) ||
                (valLen == 17 && memcmp(data + valStart, "\"telemetry/event\"", 17) == 0);
            if (!ignoredMethod) return false;
            continue;
        }
        if (!skipJsonValue(data, len, &pos)) return false;
    }
}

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
                    if (isIgnoredNotification(body->data(), bodyLen)) {
                        free(body);
                        body = nullptr;
                        bodyLen = 0;
                        validated = false;
                        continue;
                    }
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

extern "C" size_t sweep_resolve_installed_exe(uint32_t kind, const char* stem, bool skip_rustup, uint8_t* out_utf8, size_t cap) {
    if (!stem || !out_utf8 || !cap) return 0;
    wchar_t binary[64];
    size_t len = 0;
    for (; stem[len]; ++len) {
        const char c = stem[len];
        if (len + 1 == ARRAYSIZE(binary) || !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '-' || c == '_')) return 0;
        binary[len] = c;
    }
    if (!len) return 0;
    binary[len] = L'\0';
    LaunchEnvironment env;
    wchar_t image[kCommandChars];
    if (!resolveInstalledCandidate(env, kind, binary, nullptr, image, nullptr, skip_rustup)) return 0;
    const int bytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, image, static_cast<int>(wcslen(image)),
        reinterpret_cast<char*>(out_utf8), static_cast<int>(cap < kCommandChars * 4 ? cap : kCommandChars * 4), nullptr, nullptr);
    return bytes > 0 ? static_cast<size_t>(bytes) : 0;
}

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

extern "C" size_t sweep_lsp_server_path(SweepLsp* server, uint8_t* out_utf8, size_t cap) {
    if (!server || !out_utf8 || !cap) return 0;
    AcquireSRWLockShared(&queueLock);
    const size_t len = server->resolvedPathLen <= cap ? server->resolvedPathLen : 0;
    if (len) memcpy(out_utf8, server->resolvedPath, len);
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
