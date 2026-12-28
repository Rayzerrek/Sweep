#include "glyph_renderer.h"
#include "graphics_api.h"
#include "sweep_shaders.generated.h"
#include <math.h>
#include <string.h>

namespace {

D3D12_RESOURCE_BARRIER makeTransition(ID3D12Resource* resource, D3D12_RESOURCE_STATES before, D3D12_RESOURCE_STATES after) {
    D3D12_RESOURCE_BARRIER b = {};
    b.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    b.Transition.pResource = resource;
    b.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
    b.Transition.StateBefore = before;
    b.Transition.StateAfter = after;
    return b;
}

uint32_t packColor(uint32_t rgb, uint8_t alpha) {
    return (static_cast<uint32_t>(alpha) << 24) | ((rgb & 255u) << 16) | (rgb & 0xFF00u) | ((rgb >> 16) & 255u);
}

bool isLigatureCandidate(uint8_t b) {
    switch (b) {
        case '!': case '=': case '<': case '>': case '-': case '+': case '*': case '/':
        case ':': case '.': case '?': case '&': case '|': case '^': case '~': case '%':
        case '#': case '@': case '\\': case ';':
            return true;
        default:
            return false;
    }
}

bool canUseAsciiFastPath(const uint8_t* utf8, size_t len, bool ligatures) {
    bool prevLig = false;
    for (size_t i = 0; i < len; ++i) {
        const uint8_t b = utf8[i];
        if (b < 0x20 || b > 0x7E) return false;
        if (ligatures) {
            const bool curLig = isLigatureCandidate(b);
            if (prevLig && curLig) return false;
            prevLig = curLig;
        }
    }
    return true;
}

} // namespace

HRESULT GlyphRenderer::initTextRendering(IDWriteFactory* factory) {
    if (!factory) return E_INVALIDARG;
    SweepComPtr<IDWriteFactory1> factory1;
    SweepComPtr<IDWriteRenderingParams> defaults;
    SweepComPtr<IDWriteRenderingParams1> defaults1;
    HRESULT hr = factory->QueryInterface(IID_PPV_ARGS(&factory1));
    if (SUCCEEDED(hr)) hr = factory->CreateRenderingParams(&defaults);
    if (SUCCEEDED(hr)) hr = defaults.As(defaults1);
    if (FAILED(hr)) return hr;
    textContrast = defaults1->GetGrayscaleEnhancedContrast();
    hr = factory1->CreateCustomRenderingParams(
        1.0f, 0.0f, 0.0f, defaults->GetClearTypeLevel(), defaults->GetPixelGeometry(), defaults->GetRenderingMode(), &linearTextParams
    );
    if (FAILED(hr)) return hr;
    static constexpr float coeffs[13][4] = {
        { 0.0f, 0.0f, 0.0f, 0.0f },
        { 0.0166f, -0.0807f, 0.2227f, -0.0751f },
        { 0.0350f, -0.1760f, 0.4325f, -0.1370f },
        { 0.0543f, -0.2821f, 0.6302f, -0.1876f },
        { 0.0739f, -0.3963f, 0.8167f, -0.2287f },
        { 0.0933f, -0.5161f, 0.9926f, -0.2616f },
        { 0.1121f, -0.6395f, 1.1588f, -0.2877f },
        { 0.1300f, -0.7649f, 1.3159f, -0.3080f },
        { 0.1469f, -0.8911f, 1.4644f, -0.3234f },
        { 0.1627f, -1.0170f, 1.6051f, -0.3347f },
        { 0.1773f, -1.1420f, 1.7385f, -0.3426f },
        { 0.1908f, -1.2652f, 1.8650f, -0.3476f },
        { 0.2031f, -1.3864f, 1.9851f, -0.3501f },
    };
    const int idx = static_cast<int>(fminf(22.0f, fmaxf(10.0f, floorf(defaults->GetGamma() * 10.0f + 0.5f)))) - 10;
    for (unsigned i = 0; i < 4; ++i) {
        textGamma[i] = coeffs[idx][i] * ((i % 2) ? 256.0f / 255.0f : 65536.0f / (255.0f * 255.0f));
    }
    return S_OK;
}

HRESULT GlyphRenderer::initialize(ID3D12Device* device, ID2D1Factory* d2dFactory, IDWriteFactory* dwriteFactory) {
    if (!device || !d2dFactory || !dwriteFactory || deviceOwner) return E_INVALIDARG;
    HRESULT hr = device->QueryInterface(IID_PPV_ARGS(&deviceOwner));
    if (FAILED(hr)) return hr;
    hr = CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&imagingFactory));
    if (FAILED(hr)) return hr;
    hr = imagingFactory->CreateBitmap(rasterSize, rasterSize, GUID_WICPixelFormat32bppPBGRA, WICBitmapCacheOnLoad, &rasterBitmap);
    if (FAILED(hr)) return hr;
    const auto props = D2D1::RenderTargetProperties(
        D2D1_RENDER_TARGET_TYPE_SOFTWARE,
        D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED)
    );
    hr = d2dFactory->CreateWicBitmapRenderTarget(rasterBitmap.Get(), props, &rasterTarget);
    if (FAILED(hr)) return hr;
    rasterTarget->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
    hr = initTextRendering(dwriteFactory);
    if (FAILED(hr)) return hr;
    hr = rasterTarget->CreateSolidColorBrush(D2D1::ColorF(1.0f, 1.0f, 1.0f, 1.0f), &rasterBrush);
    if (FAILED(hr)) return hr;
    return createPipeline();
}

HRESULT GlyphRenderer::createPipelineState() {
    D3D12_DESCRIPTOR_RANGE range = {};
    range.RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_SRV;
    range.NumDescriptors = 1;

    D3D12_ROOT_PARAMETER params[2] = {};
    params[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
    params[0].Constants.Num32BitValues = 12;
    params[0].ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;
    params[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
    params[1].DescriptorTable.NumDescriptorRanges = 1;
    params[1].DescriptorTable.pDescriptorRanges = &range;
    params[1].ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;

    D3D12_STATIC_SAMPLER_DESC sampler = {};
    sampler.Filter = D3D12_FILTER_MIN_MAG_MIP_POINT;
    sampler.AddressU = sampler.AddressV = sampler.AddressW = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
    sampler.MaxLOD = D3D12_FLOAT32_MAX;
    sampler.MaxAnisotropy = 1;
    sampler.ComparisonFunc = D3D12_COMPARISON_FUNC_ALWAYS;
    sampler.ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;

    D3D12_STATIC_SAMPLER_DESC samplers[] = { sampler, sampler };
    samplers[1].ShaderRegister = 1;
    samplers[1].Filter = D3D12_FILTER_MIN_MAG_MIP_LINEAR;

    D3D12_ROOT_SIGNATURE_DESC rootDesc = {};
    rootDesc.NumParameters = 2;
    rootDesc.pParameters = params;
    rootDesc.NumStaticSamplers = 2;
    rootDesc.pStaticSamplers = samplers;
    rootDesc.Flags = D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT;

    SweepComPtr<ID3DBlob> sig, errs;
    const auto serialize = sweep_graphics::find<decltype(&D3D12SerializeRootSignature)>(sweep_graphics::d3d12Module(), "D3D12SerializeRootSignature");
    if (!serialize) return HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND);
    HRESULT hr = serialize(&rootDesc, D3D_ROOT_SIGNATURE_VERSION_1, &sig, &errs);
    if (FAILED(hr)) return hr;
    hr = deviceOwner->CreateRootSignature(0, sig->GetBufferPointer(), sig->GetBufferSize(), IID_PPV_ARGS(&root));
    if (FAILED(hr)) return hr;

    const D3D12_INPUT_ELEMENT_DESC input[] = {
        { "POSITION", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, 0, D3D12_INPUT_CLASSIFICATION_PER_INSTANCE_DATA, 1 },
        { "TEXCOORD", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, 16, D3D12_INPUT_CLASSIFICATION_PER_INSTANCE_DATA, 1 },
        { "COLOR", 0, DXGI_FORMAT_R8G8B8A8_UNORM, 0, 32, D3D12_INPUT_CLASSIFICATION_PER_INSTANCE_DATA, 1 },
        { "TYPE", 0, DXGI_FORMAT_R32_UINT, 0, 36, D3D12_INPUT_CLASSIFICATION_PER_INSTANCE_DATA, 1 },
    };
    static_assert(sizeof(Quad) == 40);

    D3D12_GRAPHICS_PIPELINE_STATE_DESC desc = {};
    desc.pRootSignature = root.Get();
    desc.VS = { terminalVertexShader, sizeof(terminalVertexShader) };
    desc.PS = { terminalPixelShader, sizeof(terminalPixelShader) };
    desc.InputLayout = { input, 4 };
    desc.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
    desc.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
    desc.RasterizerState.DepthClipEnable = TRUE;
    auto& blend = desc.BlendState.RenderTarget[0];
    blend.BlendEnable = TRUE;
    blend.SrcBlend = D3D12_BLEND_SRC_ALPHA;
    blend.DestBlend = D3D12_BLEND_INV_SRC_ALPHA;
    blend.BlendOp = D3D12_BLEND_OP_ADD;
    blend.SrcBlendAlpha = D3D12_BLEND_ONE;
    blend.DestBlendAlpha = D3D12_BLEND_INV_SRC_ALPHA;
    blend.BlendOpAlpha = D3D12_BLEND_OP_ADD;
    blend.RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
    desc.DepthStencilState.DepthFunc = D3D12_COMPARISON_FUNC_ALWAYS;
    desc.SampleMask = UINT_MAX;
    desc.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
    desc.NumRenderTargets = 1;
    desc.RTVFormats[0] = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    return deviceOwner->CreateGraphicsPipelineState(&desc, IID_PPV_ARGS(&pipeline));
}

HRESULT GlyphRenderer::createPipeline() {
    HRESULT hr = createPipelineState();
    if (FAILED(hr)) return hr;

    D3D12_DESCRIPTOR_HEAP_DESC heap = {};
    heap.Type = D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
    heap.NumDescriptors = 1;
    heap.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE;
    hr = deviceOwner->CreateDescriptorHeap(&heap, IID_PPV_ARGS(&descriptors));
    if (FAILED(hr)) return hr;

    D3D12_HEAP_PROPERTIES mem = {};
    mem.Type = D3D12_HEAP_TYPE_DEFAULT;
    D3D12_RESOURCE_DESC tex = {};
    tex.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    tex.Width = atlasSize;
    tex.Height = atlasSize;
    tex.DepthOrArraySize = 1;
    tex.MipLevels = 1;
    tex.Format = DXGI_FORMAT_R8_UNORM;
    tex.SampleDesc.Count = 1;
    hr = deviceOwner->CreateCommittedResource(&mem, D3D12_HEAP_FLAG_NONE, &tex, D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE, nullptr, IID_PPV_ARGS(&atlas));
    if (FAILED(hr)) return hr;

    D3D12_SHADER_RESOURCE_VIEW_DESC srv = {};
    srv.Format = tex.Format;
    srv.ViewDimension = D3D12_SRV_DIMENSION_TEXTURE2D;
    srv.Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING;
    srv.Texture2D.MipLevels = 1;
    deviceOwner->CreateShaderResourceView(atlas.Get(), &srv, descriptors->GetCPUDescriptorHandleForHeapStart());

    for (auto& frame : frames) {
        hr = deviceOwner->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&frame.allocator));
        if (FAILED(hr)) return hr;
    }
    hr = deviceOwner->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, frames[0].allocator.Get(), pipeline.Get(), IID_PPV_ARGS(&commands));
    if (FAILED(hr)) return hr;
    return commands->Close();
}

HRESULT GlyphRenderer::beginFrame(UINT index) {
    if (!deviceOwner || index >= frameCount || passOpen) return E_UNEXPECTED;
    frameIndex = index;
    auto& frame = frames[index];
    frame.pageIndex = 0;
    for (UINT i = 0; i < frame.pageCount; ++i) frame.pages[i].used = 0;
    return frame.allocator->Reset();
}

HRESULT GlyphRenderer::beginPass(ID3D12Resource* buffer, D3D12_CPU_DESCRIPTOR_HANDLE rtv, D3D12_RECT clip,
                                 UINT width, UINT height, float dpi, const float (*clearColor)[4]) {
    if (passOpen || !buffer || !width || !height || !isfinite(dpi) || dpi <= 0) return E_INVALIDARG;
    HRESULT hr = commands->Reset(frames[frameIndex].allocator.Get(), pipeline.Get());
    if (FAILED(hr)) return hr;
    passBuffer = buffer;
    passOpen = true;
    pendingQuads = 0;
    scale = dpi / 96.0f;
    auto barrier = makeTransition(buffer, D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_RENDER_TARGET);
    commands->ResourceBarrier(1, &barrier);
    if (clearColor) commands->ClearRenderTargetView(rtv, *clearColor, 0, nullptr);
    commands->SetGraphicsRootSignature(root.Get());
    ID3D12DescriptorHeap* heaps[] = { descriptors.Get() };
    commands->SetDescriptorHeaps(1, heaps);
    commands->SetGraphicsRootDescriptorTable(1, descriptors->GetGPUDescriptorHandleForHeapStart());
    const float constants[] = {
        static_cast<float>(width), static_cast<float>(height), 0.0f, 0.0f,
        textGamma[0], textGamma[1], textGamma[2], textGamma[3], textContrast, 0.0f, 0.0f, 0.0f,
    };
    commands->SetGraphicsRoot32BitConstants(0, 12, constants, 0);
    D3D12_VIEWPORT vp = { 0.0f, 0.0f, static_cast<float>(width), static_cast<float>(height), 0.0f, 1.0f };
    commands->RSSetViewports(1, &vp);
    textClip = clip;
    commands->RSSetScissorRects(1, &clip);
    commands->OMSetRenderTargets(1, &rtv, FALSE, nullptr);
    commands->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    rasterTarget->SetDpi(dpi, dpi);
    return S_OK;
}

HRESULT GlyphRenderer::endPass(ID3D12CommandQueue* queue) {
    if (!passOpen || !queue) return E_UNEXPECTED;
    flushQuads();
    auto barrier = makeTransition(passBuffer, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_PRESENT);
    commands->ResourceBarrier(1, &barrier);
    HRESULT hr = commands->Close();
    if (SUCCEEDED(hr)) {
        ID3D12CommandList* lists[] = { commands.Get() };
        queue->ExecuteCommandLists(1, lists);
    }
    passOpen = false;
    passBuffer = nullptr;
    return hr;
}

HRESULT GlyphRenderer::setClip(D3D12_RECT clip) {
    if (!passOpen) return E_UNEXPECTED;
    flushQuads();
    textClip = clip;
    commands->RSSetScissorRects(1, &clip);
    return S_OK;
}

HRESULT GlyphRenderer::allocateUpload(UINT bytes, UINT alignment, UINT& page, UINT& offset) {
    if (!passOpen || !bytes || bytes > pageBytes || !alignment || (alignment & (alignment - 1))) return E_INVALIDARG;
    auto& frame = frames[frameIndex];
    for (;;) {
        if (frame.pageIndex == maxPages) return HRESULT_FROM_WIN32(ERROR_BUFFER_OVERFLOW);
        page = frame.pageIndex;
        auto& upload = frame.pages[page];
        if (!upload.resource) {
            D3D12_HEAP_PROPERTIES heap = {};
            heap.Type = D3D12_HEAP_TYPE_UPLOAD;
            D3D12_RESOURCE_DESC buf = {};
            buf.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
            buf.Width = pageBytes;
            buf.Height = 1;
            buf.DepthOrArraySize = 1;
            buf.MipLevels = 1;
            buf.SampleDesc.Count = 1;
            buf.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
            HRESULT hr = deviceOwner->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &buf, D3D12_RESOURCE_STATE_GENERIC_READ, nullptr, IID_PPV_ARGS(&upload.resource));
            if (FAILED(hr)) return hr;
            void* ptr = nullptr;
            const D3D12_RANGE noRead = { 0, 0 };
            hr = upload.resource->Map(0, &noRead, &ptr);
            if (FAILED(hr)) {
                upload.resource.Reset();
                return hr;
            }
            upload.mapped = static_cast<uint8_t*>(ptr);
            frame.pageCount++;
        }
        offset = (upload.used + alignment - 1) & ~(alignment - 1);
        if (offset <= pageBytes - bytes) {
            upload.used = offset + bytes;
            return S_OK;
        }
        frame.pageIndex++;
    }
}

void GlyphRenderer::flushQuads() {
    if (!pendingQuads) return;
    const auto& upload = frames[frameIndex].pages[pendingPage];
    D3D12_VERTEX_BUFFER_VIEW view = {
        upload.resource->GetGPUVirtualAddress() + pendingOffset,
        pendingQuads * static_cast<UINT>(sizeof(Quad)),
        sizeof(Quad),
    };
    commands->IASetVertexBuffers(0, 1, &view);
    commands->DrawInstanced(4, pendingQuads, 0, 0);
    pendingQuads = 0;
}

HRESULT GlyphRenderer::appendQuad(const Quad& quad) {
    UINT page = 0, offset = 0;
    if (pendingQuads) {
        auto& upload = frames[frameIndex].pages[pendingPage];
        const UINT nextOffset = pendingOffset + pendingQuads * static_cast<UINT>(sizeof(Quad));
        if (upload.used == nextOffset && nextOffset <= pageBytes - static_cast<UINT>(sizeof(Quad))) {
            page = pendingPage;
            offset = nextOffset;
            upload.used = nextOffset + static_cast<UINT>(sizeof(Quad));
        } else {
            HRESULT hr = allocateUpload(sizeof(quad), 4, page, offset);
            if (FAILED(hr)) return hr;
            flushQuads();
            pendingPage = page;
            pendingOffset = offset;
        }
    } else {
        HRESULT hr = allocateUpload(sizeof(quad), 4, page, offset);
        if (FAILED(hr)) return hr;
        pendingPage = page;
        pendingOffset = offset;
    }
    memcpy(frames[frameIndex].pages[page].mapped + offset, &quad, sizeof(quad));
    pendingQuads++;
    return S_OK;
}

HRESULT GlyphRenderer::drawSolid(float left, float top, float right, float bottom, uint32_t rgb, uint8_t alpha) {
    if (!passOpen || right <= left || bottom <= top) return S_OK;
    Quad q = {
        { left * scale, top * scale, right * scale, bottom * scale },
        { -1.0f, -1.0f, -1.0f, -1.0f },
        packColor(rgb, alpha),
        0,
    };
    return appendQuad(q);
}

HRESULT GlyphRenderer::drawRounded(float left, float top, float right, float bottom, float radius, float stroke, uint32_t rgb, uint8_t alpha) {
    if (!passOpen || right <= left || bottom <= top) return S_OK;
    const float pad = stroke * scale * 0.5f + 1.0f;
    Quad q = {
        { left * scale - pad, top * scale - pad, right * scale + pad, bottom * scale + pad },
        { radius * scale, stroke * scale, 0.0f, 0.0f },
        packColor(rgb, alpha),
        1,
    };
    return appendQuad(q);
}

HRESULT GlyphRenderer::drawRoundedGradient(float left, float top, float right, float bottom, float radius, uint32_t topRgb, uint32_t bottomRgb, uint8_t alpha) {
    if (!passOpen || right <= left || bottom <= top) return S_OK;
    Quad q = {
        { left * scale - 1.0f, top * scale - 1.0f, right * scale + 1.0f, bottom * scale + 1.0f },
        { radius * scale, 0.0f, static_cast<float>(bottomRgb & 0xFFFFFFu), 0.0f },
        packColor(topRgb, alpha),
        6,
    };
    return appendQuad(q);
}

HRESULT GlyphRenderer::drawLine(float x1, float y1, float x2, float y2, float stroke, bool roundCaps, uint32_t rgb, uint8_t alpha) {
    if (!passOpen || stroke <= 0.0f) return S_OK;
    const float pad = stroke * scale * 0.5f + 1.0f;
    Quad q = {
        { fminf(x1, x2) * scale - pad, fminf(y1, y2) * scale - pad, fmaxf(x1, x2) * scale + pad, fmaxf(y1, y2) * scale + pad },
        { x1 * scale, y1 * scale, x2 * scale, y2 * scale },
        packColor(rgb, alpha),
        roundCaps ? 2u : 3u,
    };
    return appendQuad(q);
}

HRESULT GlyphRenderer::drawEllipse(float cx, float cy, float rx, float ry, float stroke, uint32_t rgb, uint8_t alpha) {
    if (!passOpen || rx <= 0.0f || ry <= 0.0f) return S_OK;
    const float pad = stroke * scale * 0.5f + 1.0f;
    Quad q = {
        { (cx - rx) * scale - pad, (cy - ry) * scale - pad, (cx + rx) * scale + pad, (cy + ry) * scale + pad },
        { stroke * scale, 0.0f, 0.0f, 0.0f },
        packColor(rgb, alpha),
        4,
    };
    return appendQuad(q);
}

HRESULT GlyphRenderer::uploadGlyph(const Glyph& glyph) {
    flushQuads();
    const UINT pitch = (glyph.width + 255u) & ~255u;
    UINT page = 0, offset = 0;
    HRESULT hr = allocateUpload(pitch * glyph.height, D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT, page, offset);
    if (FAILED(hr)) return hr;

    WICRect rect = { 0, 0, static_cast<INT>(glyph.width), static_cast<INT>(glyph.height) };
    SweepComPtr<IWICBitmapLock> lock;
    hr = rasterBitmap->Lock(&rect, WICBitmapLockRead, &lock);
    if (FAILED(hr)) return hr;
    UINT stride = 0, size = 0;
    BYTE* src = nullptr;
    hr = lock->GetStride(&stride);
    if (SUCCEEDED(hr)) hr = lock->GetDataPointer(&size, &src);
    if (FAILED(hr) || !src) return FAILED(hr) ? hr : E_UNEXPECTED;

    uint8_t* dst = frames[frameIndex].pages[page].mapped + offset;
    for (UINT y = 0; y < glyph.height; ++y) {
        for (UINT x = 0; x < glyph.width; ++x) {
            dst[y * pitch + x] = src[y * stride + x * 4 + 3];
        }
    }

    auto b1 = makeTransition(atlas.Get(), D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE, D3D12_RESOURCE_STATE_COPY_DEST);
    commands->ResourceBarrier(1, &b1);
    D3D12_TEXTURE_COPY_LOCATION from = {}, to = {};
    from.pResource = frames[frameIndex].pages[page].resource.Get();
    from.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
    from.PlacedFootprint.Offset = offset;
    from.PlacedFootprint.Footprint = { DXGI_FORMAT_R8_UNORM, glyph.width, glyph.height, 1, pitch };
    to.pResource = atlas.Get();
    to.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
    commands->CopyTextureRegion(&to, glyph.x, glyph.y, 0, &from, nullptr);
    auto b2 = makeTransition(atlas.Get(), D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE);
    commands->ResourceBarrier(1, &b2);
    return S_OK;
}

HRESULT GlyphRenderer::drawText(const FontManager& fonts, IDWriteTextFormat* fmt, float x, float y, float maxW, float maxH,
                                const uint8_t* utf8, size_t len, uint32_t keyTag, bool ligatures, uint32_t rgb, uint8_t alpha) {
    if (!passOpen || !fmt || !utf8 || len == 0 || maxW <= 0.0f || maxH <= 0.0f) return S_OK;

    const float top = floorf(y * scale + 0.5f);
    const uint32_t kindBand = keyTag & 0xF00u;
    const bool isUi = kindBand == 0x100u;
    const float layoutMaxH = ceilf(maxH);

    // Per-glyph monospace ASCII fast path: ~95 cached glyphs cover scrolling code & terminal text.
    if (kindBand == 0x200u || kindBand == 0x300u) {
        const float cellW = fonts.codeCellWidth(keyTag);
        if (cellW > 0.0f && canUseAsciiFastPath(utf8, len, ligatures)) {
            const UINT fontIdx = (((keyTag >> 8) & 1u) << 2) | (keyTag & 3u);
            const uint32_t color = packColor(rgb, alpha);
            const float invAtlas = 1.0f / static_cast<float>(atlasSize);
            const float charMaxW = ceilf(cellW) + 8.0f;

            for (size_t i = 0; i < len; ++i) {
                const uint8_t ch = utf8[i];
                if (ch == ' ') continue;
                const float cx = (x + static_cast<float>(i) * cellW) * scale;
                const float cLeft = floorf(cx);
                if (cLeft > static_cast<float>(textClip.right) + 8.0f) break;
                const UINT cPhase = static_cast<UINT>(fminf(3.0f, floorf((cx - cLeft) * 4.0f)));
                AsciiGlyph& ag = asciiGlyphs[fontIdx][cPhase][ch - 0x20];
                if (!ag.occupied) {
                    D2D1_RECT_F ink = {};
                    SweepComPtr<IDWriteTextLayout> layout;
                    HRESULT hr = fonts.measureText(fmt, &ch, 1, false, charMaxW, layoutMaxH, ink, layout);
                    if (FAILED(hr)) return hr;
                    const float inkX = floorf(ink.left * scale + cPhase * 0.25f) - 1.0f;
                    const float inkY = floorf(ink.top * scale) - 1.0f;
                    const float bw = ceilf(ink.right * scale + cPhase * 0.25f) + 1.0f - inkX;
                    const float bh = ceilf(ink.bottom * scale) + 1.0f - inkY;
                    if (bw <= 0.0f || bh <= 0.0f || bw > rasterSize || bh > rasterSize) {
                        ag.occupied = true;
                        ag.empty = true;
                        continue;
                    }
                    const UINT w = static_cast<UINT>(bw);
                    const UINT h = static_cast<UINT>(bh);
                    UINT nextX = shelfX, nextY = shelfY, nextH = shelfHeight;
                    if (nextX + w + 2 > atlasSize) {
                        nextX = 0;
                        nextY += nextH;
                        nextH = 0;
                    }
                    if (nextY + h + 2 > atlasSize) {
                        flushQuads();
                        clearGlyphCache();
                        nextX = 0;
                        nextY = 0;
                        nextH = 0;
                    }
                    rasterTarget->BeginDraw();
                    rasterTarget->SetTextRenderingParams(linearTextParams.Get());
                    rasterTarget->PushAxisAlignedClip(D2D1::RectF(0.0f, 0.0f, w / scale, h / scale), D2D1_ANTIALIAS_MODE_ALIASED);
                    rasterTarget->Clear(D2D1::ColorF(0.0f, 0.0f));
                    rasterTarget->DrawTextLayout(
                        D2D1::Point2F((cPhase * 0.25f - inkX) / scale, (-inkY) / scale),
                        layout.Get(),
                        rasterBrush.Get(),
                        D2D1_DRAW_TEXT_OPTIONS_NO_SNAP
                    );
                    rasterTarget->PopAxisAlignedClip();
                    hr = rasterTarget->EndDraw();
                    if (FAILED(hr)) return hr;

                    // Tightly crop the rasterized glyph to non-zero alpha pixels so quads have zero overdraw.
                    UINT minX = w, minY = h, maxX = 0, maxY = 0;
                    {
                        WICRect lockRect = { 0, 0, static_cast<INT>(w), static_cast<INT>(h) };
                        SweepComPtr<IWICBitmapLock> lock;
                        hr = rasterBitmap->Lock(&lockRect, WICBitmapLockRead, &lock);
                        if (FAILED(hr)) return hr;
                        UINT stride = 0, size = 0;
                        BYTE* src = nullptr;
                        hr = lock->GetStride(&stride);
                        if (SUCCEEDED(hr)) hr = lock->GetDataPointer(&size, &src);
                        if (FAILED(hr) || !src) return FAILED(hr) ? hr : E_UNEXPECTED;
                        for (UINT ry = 0; ry < h; ++ry) {
                            const BYTE* row = src + ry * stride;
                            for (UINT rx = 0; rx < w; ++rx) {
                                if (row[rx * 4 + 3] != 0) {
                                    if (rx < minX) minX = rx;
                                    if (rx > maxX) maxX = rx;
                                    if (ry < minY) minY = ry;
                                    if (ry > maxY) maxY = ry;
                                }
                            }
                        }
                        if (minX > maxX || minY > maxY) {
                            ag.occupied = true;
                            ag.empty = true;
                            continue;
                        }
                        const UINT cropW = maxX - minX + 1;
                        const UINT cropH = maxY - minY + 1;
                        if (shelfX + cropW + 2 > atlasSize) {
                            nextX = 0;
                            nextY = shelfY + shelfHeight;
                            nextH = 0;
                        } else {
                            nextX = shelfX;
                            nextY = shelfY;
                            nextH = shelfHeight;
                        }
                        if (glyphCount == maxGlyphs || nextY + cropH + 2 > atlasSize) {
                            lock.Reset();
                            flushQuads();
                            clearGlyphCache();
                            nextX = 0;
                            nextY = 0;
                            nextH = 0;
                            hr = rasterBitmap->Lock(&lockRect, WICBitmapLockRead, &lock);
                            if (FAILED(hr)) return hr;
                            hr = lock->GetStride(&stride);
                            if (SUCCEEDED(hr)) hr = lock->GetDataPointer(&size, &src);
                            if (FAILED(hr) || !src) return FAILED(hr) ? hr : E_UNEXPECTED;
                        }
                        flushQuads();
                        const UINT pitch = (cropW + 255u) & ~255u;
                        UINT page = 0, offset = 0;
                        hr = allocateUpload(pitch * cropH, D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT, page, offset);
                        if (FAILED(hr)) return hr;
                        uint8_t* dst = frames[frameIndex].pages[page].mapped + offset;
                        for (UINT ry = 0; ry < cropH; ++ry) {
                            const BYTE* srow = src + (minY + ry) * stride + minX * 4;
                            uint8_t* drow = dst + ry * pitch;
                            for (UINT rx = 0; rx < cropW; ++rx) {
                                drow[rx] = srow[rx * 4 + 3];
                            }
                        }
                        auto b1 = makeTransition(atlas.Get(), D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE, D3D12_RESOURCE_STATE_COPY_DEST);
                        commands->ResourceBarrier(1, &b1);
                        D3D12_TEXTURE_COPY_LOCATION from = {}, to = {};
                        from.pResource = frames[frameIndex].pages[page].resource.Get();
                        from.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
                        from.PlacedFootprint.Offset = offset;
                        from.PlacedFootprint.Footprint = { DXGI_FORMAT_R8_UNORM, cropW, cropH, 1, pitch };
                        to.pResource = atlas.Get();
                        to.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
                        commands->CopyTextureRegion(&to, nextX + 1, nextY + 1, 0, &from, nullptr);
                        auto b2 = makeTransition(atlas.Get(), D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE);
                        commands->ResourceBarrier(1, &b2);

                        AsciiGlyph& dstGlyph = asciiGlyphs[fontIdx][cPhase][ch - 0x20];
                        dstGlyph.x = nextX + 1;
                        dstGlyph.y = nextY + 1;
                        dstGlyph.width = cropW;
                        dstGlyph.height = cropH;
                        dstGlyph.offsetX = inkX + static_cast<float>(minX);
                        dstGlyph.offsetY = inkY + static_cast<float>(minY);
                        dstGlyph.occupied = true;
                        dstGlyph.empty = false;
                        shelfX = nextX + cropW + 2;
                        shelfY = nextY;
                        shelfHeight = nextH > cropH + 2 ? nextH : cropH + 2;
                        glyphCount++;
                    }
                }
                const AsciiGlyph& g = asciiGlyphs[fontIdx][cPhase][ch - 0x20];
                if (g.empty) continue;
                const Quad q = {
                    { cLeft + g.offsetX, top + g.offsetY, cLeft + g.offsetX + g.width, top + g.offsetY + g.height },
                    { static_cast<float>(g.x) * invAtlas, static_cast<float>(g.y) * invAtlas,
                      static_cast<float>(g.x + g.width) * invAtlas, static_cast<float>(g.y + g.height) * invAtlas },
                    color,
                    7,
                };
                const HRESULT hr = appendQuad(q);
                if (FAILED(hr)) return hr;
            }
            return S_OK;
        }
    }

    const float left = floorf(x * scale);
    const UINT phaseX = static_cast<UINT>(fminf(3.0f, floorf((x * scale - left) * 4.0f)));
    const UINT phase = phaseX;
    const float layoutMaxW = isUi ? ceilf(maxW) : fmaxf(ceilf(maxW), 4096.0f);
    const float rasterW = layoutMaxW * scale;
    const float rasterH = layoutMaxH * scale;

    UINT wBits = 0, hBits = 0;
    memcpy(&wBits, &rasterW, sizeof(wBits));
    memcpy(&hBits, &rasterH, sizeof(hBits));

    UINT64 hash = 14695981039346656037ull;
    for (size_t i = 0; i < len; ++i) hash = (hash ^ utf8[i]) * 1099511628211ull;
    hash ^= (static_cast<UINT64>(wBits) << 32) | hBits;
    hash = (hash ^ ((static_cast<UINT64>(phase) << 16) | keyTag)) * 1099511628211ull;

    const auto tileHash = [hash](UINT tile) { return hash ^ (static_cast<UINT64>(tile) * 0x9E3779B97F4A7C15ull); };
    const auto findTile = [&](UINT tile) {
        const UINT64 key = tileHash(tile);
        UINT slot = static_cast<UINT>(key % cacheSlots);
        while (glyphs[slot].occupied) {
            const auto& c = glyphs[slot];
            if (c.hash == key && c.tile == tile && c.length == len && c.layoutWidth == rasterW &&
                c.layoutHeight == rasterH && c.tag == keyTag && c.phase == phase && memcmp(c.bytes(), utf8, len) == 0) {
                break;
            }
            slot = (slot + 1) % cacheSlots;
        }
        return slot;
    };
    const auto emit = [&](const Glyph& g) {
        const Quad q = {
            { left + g.offsetX, top + g.offsetY, left + g.offsetX + g.width, top + g.offsetY + g.height },
            { static_cast<float>(g.x) / atlasSize, static_cast<float>(g.y) / atlasSize,
              static_cast<float>(g.x + g.width) / atlasSize, static_cast<float>(g.y + g.height) / atlasSize },
            packColor(rgb, alpha),
            7,
        };
        return appendQuad(q);
    };
    const auto isTiled = [](UINT w, UINT h) { return w > rasterSize || h > rasterSize; };
    const UINT single = findTile(0);
    const auto& cached = glyphs[single];
    if (cached.occupied && !isTiled(cached.width, cached.height)) return emit(cached);

    D2D1_RECT_F ink = {};
    SweepComPtr<IDWriteTextLayout> layout;
    const auto shape = [&] { return fonts.measureText(fmt, utf8, len, ligatures, layoutMaxW, layoutMaxH, ink, layout); };
    float inkX = cached.offsetX, inkY = cached.offsetY;
    UINT width = cached.width, height = cached.height;
    if (!cached.occupied) {
        const HRESULT hr = shape();
        if (FAILED(hr)) return hr;
        inkX = floorf(ink.left * scale + phaseX * 0.25f) - 1.0f;
        inkY = floorf(ink.top * scale) - 1.0f;
        const float bw = ceilf(ink.right * scale + phaseX * 0.25f) + 1.0f - inkX;
        const float bh = ceilf(ink.bottom * scale) + 1.0f - inkY;
        if (bw <= 0.0f || bh <= 0.0f) return S_OK;
        width = static_cast<UINT>(bw);
        height = static_cast<UINT>(bh);
    }

    const auto drawTile = [&](UINT tile, UINT slot, float offsetX, float offsetY, UINT w, UINT h) -> HRESULT {
        const bool boundsOnly = isTiled(w, h);
        if (!boundsOnly && !layout) {
            const HRESULT hr = shape();
            if (FAILED(hr)) return hr;
        }
        UINT nextX = shelfX, nextY = shelfY, nextH = shelfHeight;
        if (!boundsOnly && nextX + w + 2 > atlasSize) {
            nextX = 0;
            nextY += nextH;
            nextH = 0;
        }
        if (glyphCount == maxGlyphs || keyBytes + len > 1024 * 1024 || (!boundsOnly && nextY + h + 2 > atlasSize)) {
            flushQuads();
            clearGlyphCache();
            nextX = 0;
            nextY = 0;
            nextH = 0;
            slot = static_cast<UINT>(tileHash(tile) % cacheSlots);
        }

        Glyph g;
        if (len <= sizeof(g.inlineText)) {
            memcpy(g.inlineText, utf8, len);
        } else {
            auto* heapKey = static_cast<uint8_t*>(HeapAlloc(GetProcessHeap(), 0, len));
            if (!heapKey) return E_OUTOFMEMORY;
            memcpy(heapKey, utf8, len);
            g.text = heapKey;
        }
        g.occupied = true;
        g.length = static_cast<UINT>(len);
        g.hash = tileHash(tile);
        g.tile = tile;
        g.width = w;
        g.height = h;
        g.x = nextX + 1;
        g.y = nextY + 1;
        g.tag = keyTag;
        g.phase = phase;
        g.layoutWidth = rasterW;
        g.layoutHeight = rasterH;
        g.offsetX = offsetX;
        g.offsetY = offsetY;

        // The unsliced key only caches geometry; warm tiles then need no DirectWrite layout.
        if (boundsOnly) {
            glyphs[slot] = g;
            glyphCount++;
            keyBytes += static_cast<UINT>(len);
            return S_OK;
        }

        rasterTarget->BeginDraw();
        rasterTarget->SetTextRenderingParams(linearTextParams.Get());
        rasterTarget->PushAxisAlignedClip(D2D1::RectF(0.0f, 0.0f, w / scale, h / scale), D2D1_ANTIALIAS_MODE_ALIASED);
        rasterTarget->Clear(D2D1::ColorF(0.0f, 0.0f));
        rasterTarget->DrawTextLayout(
            D2D1::Point2F((phaseX * 0.25f - offsetX) / scale, (-offsetY) / scale),
            layout.Get(),
            rasterBrush.Get(),
            D2D1_DRAW_TEXT_OPTIONS_NO_SNAP
        );
        rasterTarget->PopAxisAlignedClip();
        HRESULT hr = rasterTarget->EndDraw();
        if (SUCCEEDED(hr)) hr = uploadGlyph(g);
        if (FAILED(hr)) {
            if (g.text) HeapFree(GetProcessHeap(), 0, g.text);
            return hr;
        }

        glyphs[slot] = g;
        shelfX = nextX + w + 2;
        shelfY = nextY;
        shelfHeight = nextH > h + 2 ? nextH : h + 2;
        glyphCount++;
        keyBytes += static_cast<UINT>(len);
        return emit(glyphs[slot]);
    };

    if (!cached.occupied) {
        const HRESULT hr = drawTile(0, single, inkX, inkY, width, height);
        if (FAILED(hr) || !isTiled(width, height)) return hr;
    }

    // Rasterize the same shaped layout in tiles so ligatures and combining marks survive tile edges.
    const float originX = left + inkX, originY = top + inkY;
    const UINT columns = (width + rasterSize - 1) / rasterSize;
    const UINT firstX = static_cast<UINT>(fmaxf(0.0f, textClip.left - originX)) / rasterSize * rasterSize;
    const UINT firstY = static_cast<UINT>(fmaxf(0.0f, textClip.top - originY)) / rasterSize * rasterSize;
    for (UINT dy = firstY; dy < height && originY + dy < textClip.bottom; dy += rasterSize) {
        const float ty = inkY + dy;
        const UINT h = height - dy < rasterSize ? height - dy : rasterSize;
        for (UINT dx = firstX; dx < width && originX + dx < textClip.right; dx += rasterSize) {
            const float tx = inkX + dx;
            const UINT w = width - dx < rasterSize ? width - dx : rasterSize;
            if (originX + dx + w <= textClip.left || originY + dy + h <= textClip.top) continue;
            const UINT tile = 1 + (dy / rasterSize) * columns + dx / rasterSize;
            const UINT slot = findTile(tile);
            const HRESULT hr = glyphs[slot].occupied ? emit(glyphs[slot]) : drawTile(tile, slot, tx, ty, w, h);
            if (FAILED(hr)) return hr;
        }
    }
    return S_OK;
}

void GlyphRenderer::clearGlyphCache() {
    if (glyphCount) {
        for (auto& g : glyphs) {
            if (g.text) HeapFree(GetProcessHeap(), 0, g.text);
            g = {};
        }
        memset(asciiGlyphs, 0, sizeof(asciiGlyphs));
    }
    shelfX = shelfY = shelfHeight = glyphCount = keyBytes = 0;
}

void GlyphRenderer::shutdown() {
    clearGlyphCache();
    for (auto& f : frames) {
        for (auto& u : f.pages) {
            if (u.resource && u.mapped) u.resource->Unmap(0, nullptr);
            u.resource.Reset();
            u.mapped = nullptr;
            u.used = 0;
        }
        f.allocator.Reset();
        f.pageCount = f.pageIndex = 0;
    }
    commands.Reset();
    atlas.Reset();
    descriptors.Reset();
    pipeline.Reset();
    root.Reset();
    rasterBrush.Reset();
    rasterTarget.Reset();
    rasterBitmap.Reset();
    imagingFactory.Reset();
    linearTextParams.Reset();
    deviceOwner.Reset();
    passOpen = false;
}
