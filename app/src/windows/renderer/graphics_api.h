#pragma once
#include <windows.h>

// Delay loading the accelerated backend until it is actually being prepared.
// Keep the modules alive for the process: the COM objects can outlive startup.
namespace sweep_graphics {
inline BOOL CALLBACK loadSystemModule(PINIT_ONCE, PVOID name, PVOID* module) {
    *module = LoadLibraryExW(static_cast<const wchar_t*>(name), nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    return TRUE;
}

inline HMODULE systemModule(INIT_ONCE& once, const wchar_t* name) {
    PVOID module = nullptr;
    InitOnceExecuteOnce(&once, loadSystemModule, const_cast<wchar_t*>(name), &module);
    return static_cast<HMODULE>(module);
}

inline HMODULE d3d12Module() {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    return systemModule(once, L"d3d12.dll");
}

inline HMODULE dxgiModule() {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    return systemModule(once, L"dxgi.dll");
}

inline HMODULE compositionModule() {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    return systemModule(once, L"dcomp.dll");
}

template<typename Proc>
Proc find(HMODULE module, const char* name) {
    return module ? reinterpret_cast<Proc>(GetProcAddress(module, name)) : nullptr;
}
} // namespace sweep_graphics
