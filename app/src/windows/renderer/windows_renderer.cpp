#include "windows_renderer.h"
#include "graphics_api.h"
#include <math.h>

struct WindowsRenderer::Graphics {
    SweepComPtr<IDXGIFactory4> factory;
    SweepComPtr<ID3D12Device> device;
    SweepComPtr<ID3D12CommandQueue> queue;
    bool usesWarp = false;
};

struct WindowsRenderer::StartupJob {
    volatile LONG references = 2;
    volatile LONG complete = 0;
    HRESULT result = E_PENDING;
    Graphics graphics;

    static void* operator new(size_t, void* storage) noexcept { return storage; }

    static StartupJob* create() {
        void* storage = HeapAlloc(GetProcessHeap(), 0, sizeof(StartupJob));
        return storage ? new (storage) StartupJob : nullptr;
    }

    void destroy() {
        this->~StartupJob();
        HeapFree(GetProcessHeap(), 0, this);
    }

    void release() {
        if (!InterlockedDecrement(&references)) destroy();
    }

    static DWORD WINAPI run(void* param) {
        auto* job = static_cast<StartupJob*>(param);
        job->result = prepareGraphics(job->graphics);
        InterlockedExchange(&job->complete, 1);
        job->release();
        return 0;
    }
};

WindowsRenderer::~WindowsRenderer() {
    shutdown();
}

HRESULT WindowsRenderer::initialize(HWND window, bool allowComposition) {
    if (ready() || !IsWindow(window)) return E_INVALIDARG;

    HRESULT hr = fonts.initialize();
    if (FAILED(hr)) return hr;
    if (allowComposition && SUCCEEDED(startupCanvas.initialize(window, fonts.d2dFactory()))) {
        if (auto* job = StartupJob::create()) {
            if (HANDLE thread = CreateThread(nullptr, 0, StartupJob::run, job, 0, nullptr)) {
                CloseHandle(thread);
                startup = job;
                softwareReady = true;
                return S_OK;
            }
            job->destroy();
        }
    }

    startupCanvas.shutdown();
    Graphics graphics;
    hr = prepareGraphics(graphics);
    return FAILED(hr) ? hr : attachGraphics(window, allowComposition, graphics);
}

bool WindowsRenderer::finishStartup(HWND window) {
    if (!startup || !InterlockedCompareExchange(&startup->complete, 0, 0)) return false;
    if (SUCCEEDED(startup->result) && FAILED(attachGraphics(window, true, startup->graphics))) releaseDevice();
    startup->release();
    startup = nullptr;
    return true;
}

HRESULT WindowsRenderer::prepareGraphics(Graphics& graphics) {
    const auto createFactory = sweep_graphics::find<decltype(&CreateDXGIFactory2)>(sweep_graphics::dxgiModule(), "CreateDXGIFactory2");
    const auto createDevice = sweep_graphics::find<decltype(&D3D12CreateDevice)>(sweep_graphics::d3d12Module(), "D3D12CreateDevice");
    if (!createFactory || !createDevice) return HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND);
    HRESULT hr = createFactory(0, IID_PPV_ARGS(&graphics.factory));
    if (FAILED(hr)) return hr;

    for (UINT idx = 0;; ++idx) {
        SweepComPtr<IDXGIAdapter1> adapter;
        hr = graphics.factory->EnumAdapters1(idx, &adapter);
        if (hr == DXGI_ERROR_NOT_FOUND) break;
        if (FAILED(hr)) return hr;
        DXGI_ADAPTER_DESC1 desc = {};
        if (FAILED(adapter->GetDesc1(&desc))) continue;
        if (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) continue;
        if (SUCCEEDED(createDevice(adapter.Get(), D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&graphics.device)))) break;
    }

    graphics.usesWarp = !graphics.device;
    if (graphics.usesWarp) {
        SweepComPtr<IDXGIAdapter> warp;
        hr = graphics.factory->EnumWarpAdapter(IID_PPV_ARGS(&warp));
        if (FAILED(hr)) return hr;
        hr = createDevice(warp.Get(), D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&graphics.device));
        if (FAILED(hr)) return hr;
    }

    D3D12_COMMAND_QUEUE_DESC qdesc = {};
    qdesc.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
    return graphics.device->CreateCommandQueue(&qdesc, IID_PPV_ARGS(&graphics.queue));
}

HRESULT WindowsRenderer::attachGraphics(HWND window, bool allowComposition, const Graphics& graphics) {
    dxgiFactory = graphics.factory;
    device = graphics.device;
    queue = graphics.queue;
    usesWarp = graphics.usesWarp;
    HRESULT hr = device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence));
    if (FAILED(hr)) return hr;

    fenceEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!fenceEvent) return HRESULT_FROM_WIN32(GetLastError());

    RECT rc = {};
    GetClientRect(window, &rc);
    pixelWidth = rc.right > 0 ? static_cast<UINT>(rc.right) : 1;
    pixelHeight = rc.bottom > 0 ? static_cast<UINT>(rc.bottom) : 1;

    DXGI_SWAP_CHAIN_DESC1 scDesc = {};
    scDesc.Width = pixelWidth;
    scDesc.Height = pixelHeight;
    scDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    scDesc.SampleDesc.Count = 1;
    scDesc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    scDesc.BufferCount = bufferCount;
    scDesc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;

    SweepComPtr<IDXGISwapChain1> chain;
    bool compReady = false;
    if (allowComposition && !usesWarp) {
        scDesc.AlphaMode = DXGI_ALPHA_MODE_PREMULTIPLIED;
        const auto createComposition = sweep_graphics::find<decltype(&DCompositionCreateDevice)>(sweep_graphics::compositionModule(), "DCompositionCreateDevice");
        if (createComposition && SUCCEEDED(dxgiFactory->CreateSwapChainForComposition(queue.Get(), &scDesc, nullptr, &chain)) &&
            SUCCEEDED(createComposition(nullptr, IID_PPV_ARGS(&dcompDevice))) &&
            SUCCEEDED(dcompDevice->CreateTargetForHwnd(window, TRUE, &dcompTarget)) &&
            SUCCEEDED(dcompDevice->CreateVisual(&dcompVisual)) &&
            SUCCEEDED(dcompVisual->SetContent(chain.Get())) &&
            SUCCEEDED(dcompTarget->SetRoot(dcompVisual.Get())) &&
            (softwareReady || SUCCEEDED(dcompDevice->Commit()))) {
            compReady = true;
        } else {
            dcompVisual.Reset();
            dcompTarget.Reset();
            dcompDevice.Reset();
            chain.Reset();
        }
    }

    if (!compReady) {
        scDesc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
        hr = dxgiFactory->CreateSwapChainForHwnd(queue.Get(), window, &scDesc, nullptr, nullptr, &chain);
        if (FAILED(hr)) return hr;
    }

    dxgiFactory->MakeWindowAssociation(window, DXGI_MWA_NO_ALT_ENTER);
    hr = chain.As(swapChain);
    if (FAILED(hr)) return hr;

    D3D12_DESCRIPTOR_HEAP_DESC views = {};
    views.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
    views.NumDescriptors = bufferCount;
    hr = device->CreateDescriptorHeap(&views, IID_PPV_ARGS(&renderViews));
    if (FAILED(hr)) return hr;

    hr = ui.initialize(device.Get(), fonts.d2dFactory(), fonts.dwriteFactory());
    if (FAILED(hr)) return hr;

    return createBuffers(static_cast<float>(GetDpiForWindow(window)));
}

HRESULT WindowsRenderer::createBuffers(float dpi) {
    targetDpi = dpi > 0.0f ? dpi : 96.0f;
    const UINT rtvStep = device->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
    for (UINT i = 0; i < bufferCount; ++i) {
        auto& f = frames[i];
        HRESULT hr = swapChain->GetBuffer(i, IID_PPV_ARGS(&f.buffer));
        if (FAILED(hr)) return hr;
        f.rtv = renderViews->GetCPUDescriptorHandleForHeapStart();
        f.rtv.ptr += static_cast<SIZE_T>(i) * rtvStep;
        device->CreateRenderTargetView(f.buffer.Get(), nullptr, f.rtv);
    }
    return S_OK;
}

HRESULT WindowsRenderer::waitForFence(UINT64 value) {
    if (!value) return S_OK;
    UINT64 done = fence->GetCompletedValue();
    if (done == UINT64_MAX) return device->GetDeviceRemovedReason();
    if (done >= value) return S_OK;
    HRESULT hr = fence->SetEventOnCompletion(value, fenceEvent);
    if (FAILED(hr)) return hr;
    WaitForSingleObject(fenceEvent, 5000);
    return S_OK;
}

HRESULT WindowsRenderer::waitIdle() {
    if (!queue || !fence || !fenceEvent) return S_OK;
    if (FAILED(device->GetDeviceRemovedReason())) return device->GetDeviceRemovedReason();
    const UINT64 v = nextFence++;
    HRESULT hr = queue->Signal(fence.Get(), v);
    if (FAILED(hr)) return hr;
    return waitForFence(v);
}

void WindowsRenderer::releaseBuffers() {
    for (auto& f : frames) {
        f.buffer.Reset();
        f.fenceValue = 0;
    }
}

HRESULT WindowsRenderer::resize(UINT width, UINT height, float dpi) {
    if (softwareReady && !swapChain) return startupCanvas.resize(width, height, dpi);
    if (!ready() || inFrame || !width || !height || !isfinite(dpi) || dpi <= 0.0f) return E_INVALIDARG;
    if (width == pixelWidth && height == pixelHeight && dpi == targetDpi) return S_OK;
    HRESULT hr = waitIdle();
    if (FAILED(hr)) return hr;
    if (dpi != targetDpi) ui.clearGlyphCache();
    releaseBuffers();
    if (width != pixelWidth || height != pixelHeight) {
        hr = swapChain->ResizeBuffers(bufferCount, width, height, DXGI_FORMAT_UNKNOWN, 0);
        if (FAILED(hr)) return hr;
        if (dcompDevice) dcompDevice->Commit();
    }
    pixelWidth = width;
    pixelHeight = height;
    return createBuffers(dpi);
}

HRESULT WindowsRenderer::beginFrame(uint32_t backgroundRgb, uint8_t opacity) {
    if (softwareReady && !swapChain) {
        const auto hr = startupCanvas.begin(backgroundRgb);
        softwareFrame = SUCCEEDED(hr);
        return hr;
    }
    if (!ready() || inFrame) return E_UNEXPECTED;
    frameIndex = swapChain->GetCurrentBackBufferIndex();
    HRESULT hr = waitForFence(frames[frameIndex].fenceValue);
    if (SUCCEEDED(hr)) hr = ui.beginFrame(frameIndex);
    if (FAILED(hr)) {
        if (!softwareReady) return hr;
        releaseDevice();
        return beginFrame(backgroundRgb, opacity);
    }

    clipDepth = 0;
    const D3D12_RECT fullClip = { 0, 0, static_cast<LONG>(pixelWidth), static_cast<LONG>(pixelHeight) };
    const float alpha = opacity / 255.0f;
    const float clear[] = {
        ((backgroundRgb >> 16) & 255u) / 255.0f * alpha,
        ((backgroundRgb >> 8) & 255u) / 255.0f * alpha,
        (backgroundRgb & 255u) / 255.0f * alpha,
        alpha,
    };
    hr = ui.beginPass(frames[frameIndex].buffer.Get(), frames[frameIndex].rtv, fullClip, pixelWidth, pixelHeight, targetDpi, &clear);
    if (SUCCEEDED(hr)) inFrame = true;
    if (FAILED(hr) && softwareReady) {
        releaseDevice();
        return beginFrame(backgroundRgb, opacity);
    }
    return hr;
}

HRESULT WindowsRenderer::endFrame() {
    if (softwareFrame) {
        softwareFrame = false;
        return startupCanvas.end();
    }
    if (!inFrame) return E_UNEXPECTED;
    HRESULT hr = ui.endPass(queue.Get());
    inFrame = false;
    if (SUCCEEDED(hr)) {
        const UINT64 v = nextFence++;
        hr = queue->Signal(fence.Get(), v);
        if (SUCCEEDED(hr)) {
            frames[frameIndex].fenceValue = v;
            hr = swapChain->Present(1, 0);
        }
    }
    if (softwareReady && hr == S_OK) {
        if (dcompDevice) hr = dcompDevice->Commit();
        if (SUCCEEDED(hr)) {
            startupCanvas.shutdown();
            softwareReady = false;
        }
    }
    if (softwareReady && FAILED(hr)) {
        waitIdle();
        releaseDevice();
    }
    return hr;
}

void WindowsRenderer::pushClip(float left, float top, float right, float bottom) {
    if (softwareFrame) return startupCanvas.pushClip(left, top, right, bottom);
    if (!inFrame || clipDepth >= ARRAYSIZE(clips)) return;
    const float s = dpiScale();
    D3D12_RECT r = {
        static_cast<LONG>(floorf(left * s)),
        static_cast<LONG>(floorf(top * s)),
        static_cast<LONG>(ceilf(right * s)),
        static_cast<LONG>(ceilf(bottom * s)),
    };
    if (r.left < 0) r.left = 0;
    if (r.top < 0) r.top = 0;
    if (r.right > static_cast<LONG>(pixelWidth)) r.right = static_cast<LONG>(pixelWidth);
    if (r.bottom > static_cast<LONG>(pixelHeight)) r.bottom = static_cast<LONG>(pixelHeight);
    if (r.right < r.left) r.right = r.left;
    if (r.bottom < r.top) r.bottom = r.top;
    if (clipDepth > 0) {
        const auto& prev = clips[clipDepth - 1];
        if (r.left < prev.left) r.left = prev.left;
        if (r.top < prev.top) r.top = prev.top;
        if (r.right > prev.right) r.right = prev.right;
        if (r.bottom > prev.bottom) r.bottom = prev.bottom;
        if (r.right < r.left) r.right = r.left;
        if (r.bottom < r.top) r.bottom = r.top;
    }
    clips[clipDepth++] = r;
    ui.setClip(r);
}

void WindowsRenderer::popClip() {
    if (softwareFrame) return startupCanvas.popClip();
    if (!inFrame || clipDepth == 0) return;
    clipDepth--;
    if (clipDepth > 0) {
        ui.setClip(clips[clipDepth - 1]);
    } else {
        D3D12_RECT full = { 0, 0, static_cast<LONG>(pixelWidth), static_cast<LONG>(pixelHeight) };
        ui.setClip(full);
    }
}

void WindowsRenderer::releaseDevice() {
    ui.shutdown();
    releaseBuffers();
    renderViews.Reset();
    if (dcompTarget) dcompTarget->SetRoot(nullptr);
    if (dcompVisual) dcompVisual->SetContent(nullptr);
    if (dcompDevice) dcompDevice->Commit();
    dcompVisual.Reset();
    dcompTarget.Reset();
    dcompDevice.Reset();
    swapChain.Reset();
    fence.Reset();
    queue.Reset();
    device.Reset();
    dxgiFactory.Reset();
    if (fenceEvent) {
        CloseHandle(fenceEvent);
        fenceEvent = nullptr;
    }
    pixelWidth = pixelHeight = 0;
    nextFence = 1;
    usesWarp = false;
    inFrame = false;
}

HRESULT WindowsRenderer::shutdown() {
    if (startup) {
        startup->release();
        startup = nullptr;
    }
    startupCanvas.shutdown();
    softwareReady = softwareFrame = false;
    HRESULT hr = waitIdle();
    releaseDevice();
    fonts.shutdown();
    return hr;
}
