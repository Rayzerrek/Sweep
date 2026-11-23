#include "windows_conpty.h"
#include <wchar.h>

DWORD SweepConptyApi::load() {
    wchar_t path[32768];
    const DWORD length = GetModuleFileNameW(nullptr, path, ARRAYSIZE(path));
    if (length && length < ARRAYSIZE(path)) {
        if (wchar_t* filename = wcsrchr(path, L'\\')) {
            ++filename;
            if (static_cast<size_t>(filename - path) + ARRAYSIZE(L"OpenConsole.exe") <= ARRAYSIZE(path)) {
                wcscpy(filename, L"OpenConsole.exe");
                const DWORD attr = GetFileAttributesW(path);
                if (attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY)) {
                    wcscpy(filename, L"conpty.dll");
                    module = LoadLibraryExW(path, nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
                    if (module) {
                        create = reinterpret_cast<decltype(create)>(reinterpret_cast<void*>(GetProcAddress(module, "ConptyCreatePseudoConsole")));
                        resize = reinterpret_cast<decltype(resize)>(reinterpret_cast<void*>(GetProcAddress(module, "ConptyResizePseudoConsole")));
                        close = reinterpret_cast<decltype(close)>(reinterpret_cast<void*>(GetProcAddress(module, "ConptyClosePseudoConsole")));
                        if (create && resize && close) return ERROR_SUCCESS;
                        unload();
                    }
                }
            }
        }
    }

    // Fallback to inbox kernel32 ConPTY if bundled conpty.dll is unavailable.
    HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
    if (!k32) return ERROR_MOD_NOT_FOUND;
    create = reinterpret_cast<decltype(create)>(reinterpret_cast<void*>(GetProcAddress(k32, "CreatePseudoConsole")));
    resize = reinterpret_cast<decltype(resize)>(reinterpret_cast<void*>(GetProcAddress(k32, "ResizePseudoConsole")));
    close = reinterpret_cast<decltype(close)>(reinterpret_cast<void*>(GetProcAddress(k32, "ClosePseudoConsole")));
    if (!create || !resize || !close) {
        *this = {};
        return ERROR_PROC_NOT_FOUND;
    }
    return ERROR_SUCCESS;
}

void SweepConptyApi::unload() {
    if (module) FreeLibrary(module);
    *this = {};
}
