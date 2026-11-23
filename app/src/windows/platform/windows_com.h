#pragma once
#include <windows.h>
#include <unknwn.h>
#include <stddef.h>

template <class T>
class SweepComPtr {
public:
    SweepComPtr() = default;
    SweepComPtr(decltype(nullptr)) {}
    SweepComPtr(const SweepComPtr& other) : ptr(other.ptr) {
        if (ptr) ptr->AddRef();
    }
    SweepComPtr(SweepComPtr&& other) noexcept : ptr(other.ptr) {
        other.ptr = nullptr;
    }
    ~SweepComPtr() { Reset(); }

    SweepComPtr& operator=(decltype(nullptr)) {
        Reset();
        return *this;
    }
    SweepComPtr& operator=(const SweepComPtr& other) {
        if (this != &other) {
            if (other.ptr) other.ptr->AddRef();
            Reset();
            ptr = other.ptr;
        }
        return *this;
    }
    SweepComPtr& operator=(SweepComPtr&& other) noexcept {
        if (this != &other) {
            Reset();
            ptr = other.ptr;
            other.ptr = nullptr;
        }
        return *this;
    }

    T* Get() const { return ptr; }
    T* operator->() const { return ptr; }
    T** operator&() {
        Reset();
        return &ptr;
    }
    T** ReleaseAndGetAddressOf() {
        Reset();
        return &ptr;
    }
    explicit operator bool() const { return ptr != nullptr; }

    void Reset() {
        if (ptr) {
            ptr->Release();
            ptr = nullptr;
        }
    }

    template <class U>
    HRESULT As(SweepComPtr<U>& out) const {
        if (!ptr) {
            out.Reset();
            return E_POINTER;
        }
        return ptr->QueryInterface(__uuidof(U), reinterpret_cast<void**>(&out));
    }

private:
    T* ptr = nullptr;
};
