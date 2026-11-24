#pragma once
#include "windows_com.h"
#include "font_manager.h"
#include "glyph_renderer.h"
#include "startup_canvas.h"
#include <d3d12.h>
#include <dcomp.h>
#include <dxgi1_4.h>

class WindowsRenderer final {
public:
    WindowsRenderer() = default;
    WindowsRenderer(const WindowsRenderer&) = delete;
    WindowsRenderer& operator=(const WindowsRenderer&) = delete;
    ~WindowsRenderer();

    HRESULT initialize(HWND window, bool allowComposition);
    bool startupPending() const { return startup != nullptr; }
    bool finishStartup(HWND window);
    HRESULT resize(UINT width, UINT height, float dpi);
    HRESULT beginFrame(uint32_t backgroundRgb, uint8_t opacity);
    HRESULT endFrame();
    HRESULT shutdown();

    void pushClip(float left, float top, float right, float bottom);
    void popClip();

    FontManager fonts;
    GlyphRenderer ui;

    StartupCanvas* canvas() { return softwareFrame ? &startupCanvas : nullptr; }

    bool ready() const { return softwareReady || swapChain.Get() != nullptr; }
    bool composition() const { return dcompTarget.Get() != nullptr; }
    bool compositionVisible() const { return composition() && !softwareReady; }
    bool usingSoftware() const { return softwareReady && !swapChain; }
    bool needsFrameTimer() const { return usingSoftware() || usesWarp; }
    UINT width() const { return pixelWidth; }
    UINT height() const { return pixelHeight; }
    float dpiScale() const { return targetDpi > 0 ? targetDpi / 96.0f : 1.0f; }

private:
    static constexpr UINT bufferCount = 2;
    struct Frame {
        SweepComPtr<ID3D12Resource> buffer;
        D3D12_CPU_DESCRIPTOR_HANDLE rtv = {};
        UINT64 fenceValue = 0;
    };

    struct Graphics;
    struct StartupJob;
    StartupJob* startup = nullptr;
    StartupCanvas startupCanvas;
    bool softwareReady = false;
    bool softwareFrame = false;

    SweepComPtr<IDXGIFactory4> dxgiFactory;
    SweepComPtr<ID3D12Device> device;
    SweepComPtr<ID3D12CommandQueue> queue;
    SweepComPtr<ID3D12Fence> fence;
    SweepComPtr<IDXGISwapChain3> swapChain;
    SweepComPtr<IDCompositionDevice> dcompDevice;
    SweepComPtr<IDCompositionTarget> dcompTarget;
    SweepComPtr<IDCompositionVisual> dcompVisual;
    SweepComPtr<ID3D12DescriptorHeap> renderViews;
    Frame frames[bufferCount];
    HANDLE fenceEvent = nullptr;
    UINT64 nextFence = 1;
    UINT pixelWidth = 0;
    UINT pixelHeight = 0;
    UINT frameIndex = 0;
    float targetDpi = 96.0f;
    bool usesWarp = false;
    bool inFrame = false;

    D3D12_RECT clips[16] = {};
    UINT clipDepth = 0;

    static HRESULT prepareGraphics(Graphics& graphics);
    HRESULT attachGraphics(HWND window, bool allowComposition, const Graphics& graphics);
    HRESULT createBuffers(float dpi);
    HRESULT waitForFence(UINT64 value);
    HRESULT waitIdle();
    void releaseBuffers();
    void releaseDevice();
};
