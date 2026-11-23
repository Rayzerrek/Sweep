#pragma once
#include <windows.h>

struct SweepConptyApi {
    HMODULE module = nullptr;
    HRESULT(WINAPI* create)(COORD, HANDLE, HANDLE, DWORD, HPCON*) = nullptr;
    HRESULT(WINAPI* resize)(HPCON, COORD) = nullptr;
    void(WINAPI* close)(HPCON) = nullptr;

    DWORD load();
    void unload();
};
