#include "sweep_platform.h"
#include <windows.h>
#include <stdlib.h>
#include <wchar.h>

namespace {

constexpr int kSuccess = 0;
constexpr int kFailure = 1;
constexpr int kTimedOut = 2;
constexpr int kOutputTooLarge = 3;
constexpr DWORD kTimeoutMs = 3000;
constexpr DWORD kPipeChunk = 64 * 1024;
constexpr size_t kMaxOutput = 8 * 1024 * 1024;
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

bool separator(wchar_t c) { return c == L'\\' || c == L'/'; }

bool absoluteDrivePath(const wchar_t* path) {
    return ((path[0] >= L'A' && path[0] <= L'Z') || (path[0] >= L'a' && path[0] <= L'z')) &&
        path[1] == L':' && separator(path[2]);
}

bool absolutePath(const wchar_t* path) {
    if (absoluteDrivePath(path)) return true;
    if (!separator(path[0]) || !separator(path[1])) return false;
    if (path[0] == L'\\' && path[1] == L'\\' && path[2] == L'?' && path[3] == L'\\') {
        path += 4;
        if (absoluteDrivePath(path)) return true;
        if (_wcsnicmp(path, L"UNC\\", 4) != 0) return false;
        path += 4;
    } else {
        path += 2;
        if (*path == L'.' || *path == L'?') return false;
    }
    const wchar_t* server = path;
    while (*path && !separator(*path)) ++path;
    return path != server && *path && path[1] && !separator(path[1]);
}

bool toWide(const char* text, wchar_t (&wide)[kCommandChars]) {
    return text && MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, wide, kCommandChars) != 0;
}

struct CommandLine {
    wchar_t text[kCommandChars];
    size_t size = 0;

    bool put(wchar_t c) {
        if (size == ARRAYSIZE(text) - 1) return false;
        text[size++] = c;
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

    bool arg(const wchar_t* word) {
        if (!put(L' ') || !put(L'"')) return false;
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

    wchar_t* finish() {
        text[size] = L'\0';
        return text;
    }
};

struct Pipe {
    Handle handle;
    Handle event;
    OVERLAPPED operation = {};
    bool pending = false;

    ~Pipe() {
        if (!pending) return;
        CancelIoEx(handle.value, &operation);
        // Cancellation is asynchronous. The OVERLAPPED and its buffer must outlive it.
        DWORD discarded = 0;
        GetOverlappedResult(handle.value, &operation, &discarded, TRUE);
    }

    OVERLAPPED* prepare() {
        operation = {};
        operation.hEvent = event.value;
        return &operation;
    }

    DWORD started(BOOL ok) {
        const DWORD error = ok ? ERROR_SUCCESS : GetLastError();
        // A synchronous success also signals the overlapped event.
        pending = error == ERROR_SUCCESS || error == ERROR_IO_PENDING;
        return pending ? ERROR_SUCCESS : error;
    }

    DWORD read(uint8_t* data, DWORD count) {
        return started(ReadFile(handle.value, data, count, nullptr, prepare()));
    }

    DWORD write(const uint8_t* data, DWORD count) {
        return started(WriteFile(handle.value, data, count, nullptr, prepare()));
    }

    DWORD collect(DWORD& count) {
        const DWORD error = GetOverlappedResult(handle.value, &operation, &count, FALSE) ? ERROR_SUCCESS : GetLastError();
        pending = error == ERROR_IO_INCOMPLETE;
        return error;
    }
};

LONG pipeNumber = 0;

bool makePipe(Pipe& parent, Handle& child, bool parentReads, SECURITY_ATTRIBUTES& inherit) {
    wchar_t name[96];
    const DWORD pid = GetCurrentProcessId();
    const LONG id = InterlockedIncrement(&pipeNumber);
    swprintf(name, ARRAYSIZE(name), L"\\\\.\\pipe\\SweepFormatter-%lu-%ld", pid, id);
    parent.handle.value = CreateNamedPipeW(name,
        (parentReads ? PIPE_ACCESS_INBOUND : PIPE_ACCESS_OUTBOUND) | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, kPipeChunk, kPipeChunk, 0, nullptr);
    if (!parent.handle) return false;
    child.value = CreateFileW(name, parentReads ? GENERIC_WRITE : GENERIC_READ, 0,
        &inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    ULONG clientPid = 0;
    if (!child || !GetNamedPipeClientProcessId(parent.handle.value, &clientPid) || clientPid != pid) return false;
    parent.event.value = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    return static_cast<bool>(parent.event);
}

struct AttributeList {
    LPPROC_THREAD_ATTRIBUTE_LIST list = nullptr;
    bool initialized = false;

    ~AttributeList() {
        if (initialized) DeleteProcThreadAttributeList(list);
        free(list);
    }

    bool prepare(HANDLE (&stdioHandles)[3], HANDLE& job) {
        SIZE_T bytes = 0;
        InitializeProcThreadAttributeList(nullptr, 2, 0, &bytes);
        if (!bytes) return false;
        list = static_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(malloc(bytes));
        if (!list || !InitializeProcThreadAttributeList(list, 2, 0, &bytes)) return false;
        initialized = true;
        // Assign the job atomically at launch so the process cannot escape teardown.
        return UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
            stdioHandles, sizeof(stdioHandles), nullptr, nullptr) &&
            UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &job, sizeof(job), nullptr, nullptr);
    }
};

bool launch(const char* const* argv, size_t argc, const char* cwd, Pipe& input, Pipe& output, Handle& process, Handle& job,
            SweepFormatterAuthorize authorize, void* context) {
    wchar_t executable[kCommandChars];
    wchar_t wide[kCommandChars];
    CommandLine command;
    if (!toWide(argv[0], executable) || !absolutePath(executable) || !command.image(executable)) return false;
    for (size_t i = 1; i < argc; ++i) {
        if (!toWide(argv[i], wide) || !command.arg(wide)) return false;
    }
    if (cwd && !toWide(cwd, wide)) return false;

    Handle childInput;
    Handle childOutput;
    Handle childError;
    SECURITY_ATTRIBUTES inherit = { sizeof(inherit), nullptr, TRUE };
    if (!makePipe(input, childInput, false, inherit) || !makePipe(output, childOutput, true, inherit)) return false;
    childError.value = CreateFileW(L"\\\\.\\NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
        &inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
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
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
    startup.StartupInfo.wShowWindow = SW_HIDE;
    startup.StartupInfo.hStdInput = childInput.value;
    startup.StartupInfo.hStdOutput = childOutput.value;
    startup.StartupInfo.hStdError = childError.value;
    startup.lpAttributeList = attributes.list;
    PROCESS_INFORMATION info = {};
    const DWORD flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW;
    if (!authorize(context)) return false;
    if (!CreateProcessW(executable, command.finish(), nullptr, nullptr, TRUE, flags, nullptr,
        cwd ? wide : nullptr, &startup.StartupInfo, &info)) return false;
    process.value = info.hProcess;
    CloseHandle(info.hThread);
    return true;
}

DWORD chunk(size_t remaining) { return remaining > kPipeChunk ? kPipeChunk : static_cast<DWORD>(remaining); }

struct OutputBuffer {
    uint8_t* bytes = nullptr;
    size_t size = 0;
    size_t capacity = 0;
    uint8_t extra;

    ~OutputBuffer() { free(bytes); }

    DWORD read(Pipe& pipe) {
        // Distinguish exactly-at-limit output from overflow without growing the buffer.
        if (size == kMaxOutput) return pipe.read(&extra, 1);
        if (size == capacity) {
            const size_t next = capacity ? capacity * 2 : 4096;
            auto* grown = static_cast<uint8_t*>(realloc(bytes, next));
            if (!grown) return ERROR_NOT_ENOUGH_MEMORY;
            bytes = grown;
            capacity = next;
        }
        return pipe.read(bytes + size, chunk(capacity - size));
    }
};

bool pipeEof(DWORD error) {
    return error == ERROR_BROKEN_PIPE || error == ERROR_PIPE_NOT_CONNECTED || error == ERROR_NO_DATA;
}

int pump(Pipe& writer, Pipe& reader, Handle& process, const uint8_t* input, size_t inputLen,
    OutputBuffer& output, ULONGLONG deadline) {
    size_t sent = 0;
    bool preferWrite = false;
    for (;;) {
        if (writer.handle && !writer.pending) {
            if (sent == inputLen) writer.handle.close(); // EOF lets stdin-driven formatters finish.
            else if (writer.write(input + sent, chunk(inputLen - sent)) != ERROR_SUCCESS) return kFailure;
        }
        if (reader.handle && !reader.pending) {
            const DWORD error = output.read(reader);
            if (pipeEof(error)) reader.handle.close();
            else if (error != ERROR_SUCCESS) return kFailure;
        }

        HANDLE waits[3];
        DWORD count = 0;
        if (process) waits[count++] = process.value;
        // Keep either pipe from starving when both operations complete immediately.
        if (preferWrite && writer.pending) waits[count++] = writer.event.value;
        if (reader.pending) waits[count++] = reader.event.value;
        if (!preferWrite && writer.pending) waits[count++] = writer.event.value;
        if (!count) return kSuccess;
        const ULONGLONG now = GetTickCount64();
        if (now >= deadline) return kTimedOut;
        const DWORD signaled = WaitForMultipleObjects(count, waits, FALSE, static_cast<DWORD>(deadline - now));
        if (signaled == WAIT_TIMEOUT) return kTimedOut;
        if (signaled >= WAIT_OBJECT_0 + count) return kFailure;
        const HANDLE ready = waits[signaled - WAIT_OBJECT_0];
        if (ready == process.value) {
            DWORD exitCode = 0;
            if (!GetExitCodeProcess(process.value, &exitCode) || exitCode != 0) return kFailure;
            process.close();
        } else if (ready == reader.event.value) {
            preferWrite = true;
            DWORD consumed = 0;
            const DWORD error = reader.collect(consumed);
            if (pipeEof(error)) reader.handle.close();
            else if (error != ERROR_SUCCESS) return kFailure;
            else if (consumed) {
                if (output.size == kMaxOutput) return kOutputTooLarge;
                output.size += consumed;
            }
        } else {
            preferWrite = false;
            DWORD written = 0;
            // Early stdin closure means the formatter did not accept the whole snapshot.
            if (writer.collect(written) != ERROR_SUCCESS || !written) return kFailure;
            sent += written;
        }
    }
}

} // namespace

extern "C" int sweep_formatter_run(const char* const* argv, size_t argc, const char* cwd,
    const uint8_t* input, size_t input_len, uint8_t** output, size_t* output_len,
    SweepFormatterAuthorize authorize, void* context) {
    if (!output || !output_len) return kFailure;
    *output = nullptr;
    *output_len = 0;
    if (!argv || !argc || (!input && input_len) || !authorize) return kFailure;

    // Destruction closes the job first, then settles pipe I/O before freeing its buffers.
    OutputBuffer collected;
    Pipe writer;
    Pipe reader;
    Handle process;
    Handle job;
    const ULONGLONG deadline = GetTickCount64() + kTimeoutMs;
    if (!launch(argv, argc, cwd, writer, reader, process, job, authorize, context)) return kFailure;
    const int result = pump(writer, reader, process, input, input_len, collected, deadline);
    if (result == kSuccess) {
        *output = collected.bytes;
        *output_len = collected.size;
        collected.bytes = nullptr;
    }
    return result;
}
