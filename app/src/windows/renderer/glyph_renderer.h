#pragma once
#include "windows_com.h"
#include "font_manager.h"
#include <d3d12.h>
#include <d2d1.h>
#include <dwrite_1.h>
#include <wincodec.h>
#include <stdint.h>

class GlyphRenderer final {
public:
    static constexpr UINT atlasSize = 2048;
    static constexpr UINT frameCount = 2;

    HRESULT initialize(ID3D12Device* device, ID2D1Factory* d2dFactory, IDWriteFactory* dwriteFactory);
    void shutdown();

    HRESULT beginFrame(UINT index);
    HRESULT beginPass(ID3D12Resource* buffer, D3D12_CPU_DESCRIPTOR_HANDLE rtv, D3D12_RECT clip, UINT width, UINT height, float dpi, const float (*clearColor)[4] = nullptr);
    HRESULT endPass(ID3D12CommandQueue* queue);
    HRESULT setClip(D3D12_RECT clip);
    void clearGlyphCache();

    HRESULT drawSolid(float left, float top, float right, float bottom, uint32_t rgb, uint8_t alpha = 255);
    HRESULT drawRounded(float left, float top, float right, float bottom, float radius, float stroke, uint32_t rgb, uint8_t alpha = 255);
    HRESULT drawRoundedGradient(float left, float top, float right, float bottom, float radius, uint32_t topRgb, uint32_t bottomRgb, uint8_t alpha = 255);
    HRESULT drawLine(float x1, float y1, float x2, float y2, float stroke, bool roundCaps, uint32_t rgb, uint8_t alpha = 255);
    HRESULT drawEllipse(float cx, float cy, float rx, float ry, float stroke, uint32_t rgb, uint8_t alpha = 255);
    HRESULT drawText(const FontManager& fonts, IDWriteTextFormat* fmt, float x, float y, float maxW, float maxH,
                     const uint8_t* utf8, size_t len, uint32_t keyTag, bool ligatures, uint32_t rgb, uint8_t alpha = 255);

private:
    static constexpr UINT pageBytes = 256 * 1024;
    static constexpr UINT maxPages = 256;
    static constexpr UINT maxGlyphs = 4096;
    static constexpr UINT cacheSlots = 8192;
    static constexpr UINT rasterSize = 512;

    struct UploadPage {
        SweepComPtr<ID3D12Resource> resource;
        uint8_t* mapped = nullptr;
        UINT used = 0;
    };

    struct Frame {
        SweepComPtr<ID3D12CommandAllocator> allocator;
        UploadPage pages[maxPages];
        UINT pageCount = 0;
        UINT pageIndex = 0;
    };

    struct Quad {
        float bounds[4];
        float uv[4];
        uint32_t color;
        uint32_t kind;
    };

    struct Glyph {
        uint8_t* text = nullptr;
        uint8_t inlineText[16] = {};
        UINT length = 0;
        UINT x = 0;
        UINT y = 0;
        UINT width = 0;
        UINT height = 0;
        float layoutWidth = 0;
        float layoutHeight = 0;
        float offsetX = 0;
        float offsetY = 0;
        uint32_t tag = 0;
        uint32_t phase = 0;
        UINT tile = 0;
        UINT64 hash = 0;
        bool occupied = false;

        const uint8_t* bytes() const { return length <= sizeof(inlineText) ? inlineText : text; }
    };

    struct AsciiGlyph {
        UINT x = 0;
        UINT y = 0;
        UINT width = 0;
        UINT height = 0;
        float offsetX = 0;
        float offsetY = 0;
        bool occupied = false;
        bool empty = false;
    };

    SweepComPtr<ID3D12Device> deviceOwner;
    SweepComPtr<ID3D12RootSignature> root;
    SweepComPtr<ID3D12PipelineState> pipeline;
    SweepComPtr<ID3D12DescriptorHeap> descriptors;
    SweepComPtr<ID3D12Resource> atlas;
    SweepComPtr<ID3D12GraphicsCommandList> commands;
    SweepComPtr<IWICImagingFactory> imagingFactory;
    SweepComPtr<IWICBitmap> rasterBitmap;
    SweepComPtr<ID2D1RenderTarget> rasterTarget;
    SweepComPtr<ID2D1SolidColorBrush> rasterBrush;
    SweepComPtr<IDWriteRenderingParams1> linearTextParams;
    float textGamma[4] = {};
    float textContrast = 0.0f;

    Frame frames[frameCount];
    Glyph glyphs[cacheSlots];
    // Fast direct-mapped cache for monospace ASCII glyphs (8 font/style tags, 4 subpixel phases, 95 chars).
    AsciiGlyph asciiGlyphs[8][4][95] = {};
    UINT frameIndex = 0;
    UINT shelfX = 0;
    UINT shelfY = 0;
    UINT shelfHeight = 0;
    UINT glyphCount = 0;
    UINT keyBytes = 0;
    UINT pendingPage = 0;
    UINT pendingOffset = 0;
    UINT pendingQuads = 0;
    float scale = 1.0f;
    D3D12_RECT textClip = {};
    bool asciiCacheDirty = false;
    bool passOpen = false;
    ID3D12Resource* passBuffer = nullptr;

    HRESULT initTextRendering(IDWriteFactory* dwriteFactory);
    HRESULT createPipelineState();
    HRESULT createPipeline();
    HRESULT allocateUpload(UINT bytes, UINT alignment, UINT& page, UINT& offset);
    HRESULT appendQuad(const Quad& quad);
    void flushQuads();
    HRESULT uploadAtlasRegion(const BYTE* src, UINT stride, UINT dstX, UINT dstY, UINT w, UINT h);
    HRESULT uploadGlyph(const Glyph& glyph);
};
