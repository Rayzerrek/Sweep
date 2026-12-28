#include "font_manager.h"
#include "glyph_renderer.h"
#include "graphics_api.h"
#include <dxgi1_4.h>
#include <stdio.h>
#include <string.h>

static double nowMs() {
    static LARGE_INTEGER freq = {};
    if (!freq.QuadPart) QueryPerformanceFrequency(&freq);
    LARGE_INTEGER c = {};
    QueryPerformanceCounter(&c);
    return (double)c.QuadPart * 1000.0 / (double)freq.QuadPart;
}

static bool initHeadlessD3D12(
    SweepComPtr<IDXGIFactory4>& factory,
    SweepComPtr<ID3D12Device>& device,
    SweepComPtr<ID3D12CommandQueue>& queue,
    SweepComPtr<ID3D12Fence>& fence,
    HANDLE& fenceEvent
) {
    const auto createFactory = sweep_graphics::find<decltype(&CreateDXGIFactory2)>(sweep_graphics::dxgiModule(), "CreateDXGIFactory2");
    const auto createDevice = sweep_graphics::find<decltype(&D3D12CreateDevice)>(sweep_graphics::d3d12Module(), "D3D12CreateDevice");
    if (!createFactory || !createDevice) return false;
    if (FAILED(createFactory(0, IID_PPV_ARGS(&factory)))) return false;

    // Prefer WARP for deterministic headless benchmarking.
    SweepComPtr<IDXGIAdapter> warp;
    if (SUCCEEDED(factory->EnumWarpAdapter(IID_PPV_ARGS(&warp)))) {
        if (FAILED(createDevice(warp.Get(), D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device)))) {
            device.Reset();
        }
    }
    if (!device) return false;

    D3D12_COMMAND_QUEUE_DESC qdesc = {};
    qdesc.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
    if (FAILED(device->CreateCommandQueue(&qdesc, IID_PPV_ARGS(&queue)))) return false;
    if (FAILED(device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence)))) return false;
    fenceEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    return fenceEvent != nullptr;
}

int main() {
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    printf("=== Sweep Renderer Performance Benchmark ===\n");

    FontManager fonts;
    if (FAILED(fonts.initialize())) {
        printf("FontManager::initialize failed\n");
        return 1;
    }

    float edW = 0, edH = 0, termW = 0, termH = 0;
    if (FAILED(fonts.setCodeFonts(L"Consolas", 14.0f, 13.0f, edW, edH, termW, termH))) {
        printf("FontManager::setCodeFonts failed\n");
        return 1;
    }

    // 1. FontManager::measureUiWidth on long UI strings (64-110 bytes).
    {
        static char strings[100][160];
        static size_t stringLens[100];
        for (int i = 0; i < 100; ++i) {
            int n = snprintf(strings[i], sizeof(strings[i]), "Type 'number' is not assignable to parameter 'value_%03d' of type 'string' (src/module_%02d.ts:%d)", i, i % 10, i * 3 + 1);
            stringLens[i] = n > 0 ? static_cast<size_t>(n) : 0;
        }
        float sink = 0.0f;
        const double t0 = nowMs();
        for (int iter = 0; iter < 50; ++iter) {
            for (int i = 0; i < 100; ++i) {
                sink += fonts.measureUiWidth(0, reinterpret_cast<const uint8_t*>(strings[i]), stringLens[i]);
            }
        }
        const double ms = nowMs() - t0;
        printf("%-34s %10.3f ms  (5000 calls, 100 unique long strings, sink=%.0f)\n", "font_manager_measure_ui_long", ms, sink);
    }

    // 2. GlyphRenderer::drawText scrolling unique monospace lines (terminal & editor).
    SweepComPtr<IDXGIFactory4> factory;
    SweepComPtr<ID3D12Device> device;
    SweepComPtr<ID3D12CommandQueue> queue;
    SweepComPtr<ID3D12Fence> fence;
    HANDLE fenceEvent = nullptr;
    if (!initHeadlessD3D12(factory, device, queue, fence, fenceEvent)) {
        printf("WARP D3D12 init failed; skipping GlyphRenderer benchmark\n");
        fonts.shutdown();
        return 0;
    }

    const UINT width = 1280, height = 720;
    D3D12_HEAP_PROPERTIES heap = {};
    heap.Type = D3D12_HEAP_TYPE_DEFAULT;
    D3D12_RESOURCE_DESC rtDesc = {};
    rtDesc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    rtDesc.Width = width;
    rtDesc.Height = height;
    rtDesc.DepthOrArraySize = 1;
    rtDesc.MipLevels = 1;
    rtDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    rtDesc.SampleDesc.Count = 1;
    rtDesc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;

    SweepComPtr<ID3D12Resource> rt;
    if (FAILED(device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &rtDesc, D3D12_RESOURCE_STATE_PRESENT, nullptr, IID_PPV_ARGS(&rt)))) {
        printf("CreateCommittedResource RT failed\n");
        return 1;
    }
    D3D12_DESCRIPTOR_HEAP_DESC rtvHeapDesc = {};
    rtvHeapDesc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
    rtvHeapDesc.NumDescriptors = 1;
    SweepComPtr<ID3D12DescriptorHeap> rtvHeap;
    device->CreateDescriptorHeap(&rtvHeapDesc, IID_PPV_ARGS(&rtvHeap));
    D3D12_CPU_DESCRIPTOR_HANDLE rtv = rtvHeap->GetCPUDescriptorHandleForHeapStart();
    device->CreateRenderTargetView(rt.Get(), nullptr, rtv);

    GlyphRenderer glyph;
    if (FAILED(glyph.initialize(device.Get(), fonts.d2dFactory(), fonts.dwriteFactory()))) {
        printf("GlyphRenderer::initialize failed\n");
        return 1;
    }

    static char lines[250][128];
    static size_t lineLens[250];
    for (int i = 0; i < 250; ++i) {
        int n = snprintf(lines[i], sizeof(lines[i]), "row %04d  const value_%d = computeResult(alpha_%d, beta_%d)   info log ok", i, i, i % 97, i % 53);
        lineLens[i] = n > 0 ? static_cast<size_t>(n) : 0;
    }

    const D3D12_RECT clip = { 0, 0, (LONG)width, (LONG)height };
    const float clear[4] = { 0.1f, 0.1f, 0.12f, 1.0f };
    UINT64 fenceVal = 1;

    auto waitFence = [&](UINT64 v) {
        if (fence->GetCompletedValue() < v) {
            fence->SetEventOnCompletion(v, fenceEvent);
            WaitForSingleObject(fenceEvent, 5000);
        }
    };

    // Terminal benchmark (ligatures = false, unique runs per frame simulating scrolling output).
    {
        double cpuMs = 0.0;
        const double t0 = nowMs();
        for (int frame = 0; frame < 60; ++frame) {
            const UINT fi = frame & 1;
            glyph.beginFrame(fi);
            glyph.beginPass(rt.Get(), rtv, clip, width, height, 96.0f, &clear);
            const double tc0 = nowMs();
            for (int row = 0; row < 40; ++row) {
                const int idx = (frame * 3 + row) % 250;
                glyph.drawText(fonts, fonts.terminalFont(0), 12.0f, 12.0f + row * termH, 1200.0f, termH,
                               reinterpret_cast<const uint8_t*>(lines[idx]), lineLens[idx], 0x200u, false, 0xE0E0E0, 255);
            }
            cpuMs += nowMs() - tc0;
            glyph.endPass(queue.Get());
            const UINT64 v = fenceVal++;
            queue->Signal(fence.Get(), v);
            waitFence(v);
        }
        const double ms = nowMs() - t0;
        printf("%-34s %10.3f ms  (60 frames x 40 lines, CPU drawText=%.3f ms)\n", "glyph_renderer_term_scroll", ms, cpuMs);
    }

    // Editor benchmark (ligatures = true, unique lines without ligature pairs).
    {
        double cpuMs = 0.0;
        const double t0 = nowMs();
        for (int frame = 0; frame < 60; ++frame) {
            const UINT fi = frame & 1;
            glyph.beginFrame(fi);
            glyph.beginPass(rt.Get(), rtv, clip, width, height, 96.0f, &clear);
            const double tc0 = nowMs();
            for (int row = 0; row < 40; ++row) {
                const int idx = (frame * 3 + row) % 250;
                glyph.drawText(fonts, fonts.editorFont(0), 12.0f, 12.0f + row * edH, 1200.0f, edH,
                               reinterpret_cast<const uint8_t*>(lines[idx]), lineLens[idx], 0x300u, true, 0xE0E0E0, 255);
            }
            cpuMs += nowMs() - tc0;
            glyph.endPass(queue.Get());
            const UINT64 v = fenceVal++;
            queue->Signal(fence.Get(), v);
            waitFence(v);
        }
        const double ms = nowMs() - t0;
        printf("%-34s %10.3f ms  (60 frames x 40 lines, CPU drawText=%.3f ms)\n", "glyph_renderer_editor_scroll", ms, cpuMs);
    }

    glyph.shutdown();
    CloseHandle(fenceEvent);
    fonts.shutdown();
    return 0;
}
