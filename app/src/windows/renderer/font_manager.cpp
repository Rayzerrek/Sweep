#include "font_manager.h"
#include <math.h>

HRESULT FontManager::initialize() {
    HRESULT hr = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, __uuidof(ID2D1Factory), nullptr, reinterpret_cast<void**>(&d2d));
    if (FAILED(hr)) return hr;
    hr = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory), reinterpret_cast<IUnknown**>(&dwrite));
    if (FAILED(hr)) return hr;
    hr = dwrite->GetSystemFontCollection(&systemFonts);
    if (FAILED(hr)) return hr;
    hr = dwrite->CreateTypography(&typography);
    if (SUCCEEDED(hr)) {
        const DWRITE_FONT_FEATURE features[] = {
            { DWRITE_FONT_FEATURE_TAG_STANDARD_LIGATURES, 1 },
            { DWRITE_FONT_FEATURE_TAG_CONTEXTUAL_LIGATURES, 1 },
            { DWRITE_FONT_FEATURE_TAG_CONTEXTUAL_ALTERNATES, 1 },
            { DWRITE_FONT_FEATURE_TAG_KERNING, 0 },
        };
        for (const auto& f : features) {
            if (SUCCEEDED(hr)) hr = typography->AddFontFeature(f);
        }
    }
    if (FAILED(hr)) return hr;
    return buildUiFonts();
}

void FontManager::shutdown() {
    for (auto& f : editorFonts) f.Reset();
    for (auto& f : terminalFonts) f.Reset();
    uiNormal.Reset();
    uiBold.Reset();
    uiSmall.Reset();
    uiSmallBold.Reset();
    uiCode.Reset();
    uiCodeBold.Reset();
    uiTitle.Reset();
    uiCaptionIcon.Reset();
    fileIcons.Reset();
    if (fileIconLoader) dwrite->UnregisterFontFileLoader(fileIconLoader.Get());
    fileIconLoader.Reset();
    triedFileIcons = false;
    typography.Reset();
    systemFonts.Reset();
    dwrite.Reset();
    d2d.Reset();
    memset(widthCache, 0, sizeof(widthCache));
    codeFamily[0] = 0;
    codeEdSize = 0.0f;
    codeTermSize = 0.0f;
    codeEdW = 0.0f;
    codeTermW = 0.0f;
}

HRESULT FontManager::buildUiFonts() {
    if (!dwrite || !systemFonts) return E_UNEXPECTED;
    auto pickFamily = [&](const wchar_t* primary, const wchar_t* fallback) -> const wchar_t* {
        UINT32 idx = 0;
        BOOL exists = FALSE;
        if (SUCCEEDED(systemFonts->FindFamilyName(primary, &idx, &exists)) && exists) return primary;
        return fallback;
    };
    // Prefer Windows 11 optical-size Segoe UI Variable families, falling back cleanly to Segoe UI on Windows 10.
    const wchar_t* uiTextFamily = pickFamily(L"Segoe UI Variable Text", L"Segoe UI");
    const wchar_t* uiSmallFamily = pickFamily(L"Segoe UI Variable Small", uiTextFamily);
    const wchar_t* uiDisplayFamily = pickFamily(L"Segoe UI Variable Display", uiTextFamily);

    auto make = [&](const wchar_t* family, DWRITE_FONT_WEIGHT weight, float size, SweepComPtr<IDWriteTextFormat>& dst) -> HRESULT {
        SweepComPtr<IDWriteTextFormat> fmt;
        HRESULT r = dwrite->CreateTextFormat(family, systemFonts.Get(), weight, DWRITE_FONT_STYLE_NORMAL,
                                             DWRITE_FONT_STRETCH_NORMAL, size, L"en-us", &fmt);
        if (SUCCEEDED(r)) r = fmt->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
        if (SUCCEEDED(r)) {
            SweepComPtr<IDWriteInlineObject> ellipsis;
            if (SUCCEEDED(dwrite->CreateEllipsisTrimmingSign(fmt.Get(), &ellipsis))) {
                DWRITE_TRIMMING trimming = {};
                trimming.granularity = DWRITE_TRIMMING_GRANULARITY_CHARACTER;
                fmt->SetTrimming(&trimming, ellipsis.Get());
            }
            dst = fmt;
        }
        return r;
    };

    HRESULT hr = make(uiTextFamily, DWRITE_FONT_WEIGHT_NORMAL, 13.0f, uiNormal);
    if (SUCCEEDED(hr)) hr = make(uiTextFamily, DWRITE_FONT_WEIGHT_SEMI_BOLD, 13.0f, uiBold);
    if (SUCCEEDED(hr)) hr = make(uiSmallFamily, DWRITE_FONT_WEIGHT_NORMAL, 11.5f, uiSmall);
    if (SUCCEEDED(hr)) hr = make(uiSmallFamily, DWRITE_FONT_WEIGHT_SEMI_BOLD, 11.5f, uiSmallBold);
    if (SUCCEEDED(hr)) hr = make(uiDisplayFamily, DWRITE_FONT_WEIGHT_SEMI_BOLD, 15.0f, uiTitle);
    if (SUCCEEDED(hr)) hr = make(uiTextFamily, DWRITE_FONT_WEIGHT_NORMAL, 12.0f, uiCode);
    if (SUCCEEDED(hr)) hr = make(uiTextFamily, DWRITE_FONT_WEIGHT_SEMI_BOLD, 12.0f, uiCodeBold);

    // Native Windows 11 (Segoe Fluent Icons) / Windows 10 (Segoe MDL2 Assets) caption glyphs.
    if (SUCCEEDED(hr)) {
        UINT32 iconIdx = 0;
        BOOL hasIcons = FALSE;
        const wchar_t* iconFamily = nullptr;
        if (SUCCEEDED(systemFonts->FindFamilyName(L"Segoe Fluent Icons", &iconIdx, &hasIcons)) && hasIcons) {
            iconFamily = L"Segoe Fluent Icons";
        } else if (SUCCEEDED(systemFonts->FindFamilyName(L"Segoe MDL2 Assets", &iconIdx, &hasIcons)) && hasIcons) {
            iconFamily = L"Segoe MDL2 Assets";
        }
        if (iconFamily) {
            SweepComPtr<IDWriteTextFormat> fmt;
            if (SUCCEEDED(dwrite->CreateTextFormat(iconFamily, systemFonts.Get(), DWRITE_FONT_WEIGHT_NORMAL,
                                                   DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 10.0f, L"en-us", &fmt))) {
                fmt->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
                fmt->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
                fmt->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
                uiCaptionIcon = fmt;
            }
        }
    }
    return hr;
}

IDWriteTextFormat* FontManager::fileIconFont() {
    // Avoid loading a font for sessions without a tree, and never retry per row.
    if (triedFileIcons) return fileIcons.Get();
    triedFileIcons = true;
    SweepComPtr<IDWriteFactory5> factory;
    if (FAILED(dwrite.As(factory))) return nullptr;
    const HMODULE module = GetModuleHandleW(nullptr);
    const HRSRC res = FindResourceW(module, MAKEINTRESOURCEW(2), MAKEINTRESOURCEW(10));
    if (!res) return nullptr;
    const void* data = LockResource(LoadResource(module, res));
    if (!data) return nullptr;
    SweepComPtr<IDWriteInMemoryFontFileLoader> loader;
    if (FAILED(factory->CreateInMemoryFontFileLoader(&loader)) ||
        FAILED(factory->RegisterFontFileLoader(loader.Get()))) return nullptr;
    fileIconLoader = loader;
    SweepComPtr<IDWriteFontFile> file;
    SweepComPtr<IDWriteFontSetBuilder1> builder;
    SweepComPtr<IDWriteFontSet> set;
    SweepComPtr<IDWriteFontCollection1> collection;
    if (FAILED(loader->CreateInMemoryFontFileReference(factory.Get(), data, SizeofResource(module, res), nullptr, &file)) ||
        FAILED(factory->CreateFontSetBuilder(&builder)) || FAILED(builder->AddFontFile(file.Get())) ||
        FAILED(builder->CreateFontSet(&set)) || FAILED(factory->CreateFontCollectionFromFontSet(set.Get(), &collection)) ||
        FAILED(factory->CreateTextFormat(L"devicon", collection.Get(), DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL,
                                         DWRITE_FONT_STRETCH_NORMAL, 15.0f, L"en-us", &fileIcons))) return nullptr;
    fileIcons->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
    fileIcons->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
    fileIcons->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
    return fileIcons.Get();
}

IDWriteTextFormat* FontManager::uiFont(uint32_t styleFlags) const {
    if (styleFlags & 8) return uiTitle.Get();
    if (styleFlags & 4) return (styleFlags & 1) ? uiSmallBold.Get() : uiSmall.Get();
    if (styleFlags & 2) return (styleFlags & 1) ? uiCodeBold.Get() : uiCode.Get();
    if (styleFlags & 1) return uiBold.Get();
    return uiNormal.Get();
}

HRESULT FontManager::buildMonoSet(const wchar_t* family, float size, SweepComPtr<IDWriteTextFormat> (&out)[4], float& cellW, float& cellH) {
    if (!dwrite || !systemFonts || !family || !isfinite(size) || size <= 0) return E_INVALIDARG;

    UINT32 familyIndex = 0;
    BOOL exists = FALSE;
    HRESULT hr = systemFonts->FindFamilyName(family, &familyIndex, &exists);
    if (FAILED(hr)) return hr;
    if (!exists) {
        const wchar_t* fallbacks[] = { L"Cascadia Code", L"Cascadia Mono", L"Consolas", L"Courier New" };
        for (const wchar_t* fb : fallbacks) {
            hr = systemFonts->FindFamilyName(fb, &familyIndex, &exists);
            if (FAILED(hr)) return hr;
            if (exists) {
                family = fb;
                break;
            }
        }
        if (!exists) return DWRITE_E_NOFONT;
    }

    SweepComPtr<IDWriteTextFormat> created[4];
    float width = 0, ascent = 0, descent = 0;
    for (int i = 0; i < 4 && SUCCEEDED(hr); ++i) {
        hr = dwrite->CreateTextFormat(
            family,
            systemFonts.Get(),
            (i & 1) ? DWRITE_FONT_WEIGHT_BOLD : DWRITE_FONT_WEIGHT_NORMAL,
            (i & 2) ? DWRITE_FONT_STYLE_ITALIC : DWRITE_FONT_STYLE_NORMAL,
            DWRITE_FONT_STRETCH_NORMAL,
            size,
            L"en-us",
            &created[i]
        );
        if (SUCCEEDED(hr)) hr = created[i]->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
        if (i == 0 && SUCCEEDED(hr)) {
            SweepComPtr<IDWriteTextLayout> measure;
            hr = dwrite->CreateTextLayout(L"M", 1, created[0].Get(), 200.0f, 200.0f, &measure);
            DWRITE_TEXT_METRICS tm = {};
            DWRITE_LINE_METRICS lm = {};
            UINT32 lineCount = 0;
            if (SUCCEEDED(hr)) hr = measure->GetMetrics(&tm);
            if (SUCCEEDED(hr)) hr = measure->GetLineMetrics(&lm, 1, &lineCount);
            if (SUCCEEDED(hr)) {
                width = tm.width;
                ascent = lm.baseline;
                descent = lm.height - lm.baseline;
            }
        }
    }

    const float baseline = ceilf(ascent);
    const float height = baseline + ceilf(descent) + 2.0f;
    if (SUCCEEDED(hr) && (!isfinite(width) || !isfinite(height) || width <= 0 || height <= 0)) hr = E_INVALIDARG;
    for (int i = 0; i < 4 && SUCCEEDED(hr); ++i) {
        hr = created[i]->SetLineSpacing(DWRITE_LINE_SPACING_METHOD_UNIFORM, height, baseline);
    }
    if (FAILED(hr)) return hr;

    for (int i = 0; i < 4; ++i) out[i] = created[i];
    cellW = width;
    cellH = height;
    return S_OK;
}

HRESULT FontManager::setCodeFonts(const wchar_t* family, float editorSize, float terminalSize,
                                    float& outEdW, float& outEdH, float& outTermW, float& outTermH,
                                    bool* outChanged) {
    if (!family) return E_INVALIDARG;
    if (editorFonts[0] && terminalFonts[0] &&
        codeEdSize == editorSize && codeTermSize == terminalSize &&
        wcscmp(codeFamily, family) == 0) {
        outEdW = codeEdW;
        outEdH = codeEdH;
        outTermW = codeTermW;
        outTermH = codeTermH;
        if (outChanged) *outChanged = false;
        return S_OK;
    }
    SweepComPtr<IDWriteTextFormat> newEditor[4];
    SweepComPtr<IDWriteTextFormat> newTerminal[4];
    float edW = 0.0f, edH = 0.0f, termW = 0.0f, termH = 0.0f;
    HRESULT hr = buildMonoSet(family, editorSize, newEditor, edW, edH);
    if (FAILED(hr)) return hr;
    hr = buildMonoSet(family, terminalSize, newTerminal, termW, termH);
    if (FAILED(hr)) return hr;
    for (int i = 0; i < 4; ++i) {
        editorFonts[i] = newEditor[i];
        terminalFonts[i] = newTerminal[i];
    }
    wcsncpy(codeFamily, family, ARRAYSIZE(codeFamily) - 1);
    codeFamily[ARRAYSIZE(codeFamily) - 1] = 0;
    codeEdSize = editorSize;
    codeTermSize = terminalSize;
    codeEdW = edW;
    codeEdH = edH;
    codeTermW = termW;
    codeTermH = termH;
    outEdW = edW;
    outEdH = edH;
    outTermW = termW;
    outTermH = termH;
    if (outChanged) *outChanged = true;
    return S_OK;
}

HRESULT FontManager::measureText(IDWriteTextFormat* fmt, const uint8_t* utf8, size_t len, bool ligatures,
                                 float maxW, float maxH, D2D1_RECT_F& outInk, SweepComPtr<IDWriteTextLayout>& outLayout) const {
    if (!dwrite || !fmt || !utf8 || !len) return E_INVALIDARG;
    wchar_t stack[2048];
    wchar_t* wide = stack;
    int wcount = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(utf8), static_cast<int>(len), nullptr, 0);
    if (wcount <= 0) return HRESULT_FROM_WIN32(GetLastError());
    if (wcount > static_cast<int>(ARRAYSIZE(stack))) {
        wide = static_cast<wchar_t*>(HeapAlloc(GetProcessHeap(), 0, static_cast<size_t>(wcount) * sizeof(wchar_t)));
        if (!wide) return E_OUTOFMEMORY;
    }
    MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(utf8), static_cast<int>(len), wide, wcount);

    SweepComPtr<IDWriteTextLayout> layout;
    HRESULT hr = dwrite->CreateTextLayout(wide, static_cast<UINT32>(wcount), fmt, maxW, maxH, &layout);
    if (wide != stack) HeapFree(GetProcessHeap(), 0, wide);
    if (FAILED(hr)) return hr;

    if (ligatures && typography) {
        hr = layout->SetTypography(typography.Get(), { 0, static_cast<UINT32>(wcount) });
        if (FAILED(hr)) return hr;
    }

    DWRITE_OVERHANG_METRICS ov = {};
    hr = layout->GetOverhangMetrics(&ov);
    if (FAILED(hr)) return hr;
    outInk = D2D1::RectF(-ov.left, -ov.top, maxW + ov.right, maxH + ov.bottom);
    outLayout = layout;
    return S_OK;
}

float FontManager::measureUiWidth(uint32_t styleFlags, const uint8_t* utf8, size_t len) {
    if (!dwrite || !utf8 || !len) return 0.0f;
    IDWriteTextFormat* fmt = uiFont(styleFlags);
    if (!fmt) return 0.0f;

    const uint32_t styleKey = styleFlags & 15u;
    uint64_t hash = 14695981039346656037ULL ^ styleKey;
    for (size_t i = 0; i < len; ++i) hash = (hash ^ utf8[i]) * 1099511628211ULL;
    const size_t baseSlot = static_cast<size_t>(hash & (widthCacheSlots - 1));
    size_t insertSlot = baseSlot;
    if (len <= sizeof(WidthCacheEntry::inlineKey)) {
        for (size_t probe = 0; probe < 8; ++probe) {
            const size_t slot = (baseSlot + probe) & (widthCacheSlots - 1);
            const WidthCacheEntry& cached = widthCache[slot];
            if (!cached.occupied) {
                insertSlot = slot;
                break;
            }
            if (cached.hash == hash && cached.len == len && cached.styleFlags == styleKey &&
                memcmp(cached.inlineKey, utf8, len) == 0) {
                return cached.width;
            }
        }
    }

    wchar_t stack[2048];
    wchar_t* wide = stack;
    const int wcount = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(utf8), static_cast<int>(len), nullptr, 0);
    if (wcount <= 0) return 0.0f;
    if (wcount > static_cast<int>(ARRAYSIZE(stack))) {
        wide = static_cast<wchar_t*>(HeapAlloc(GetProcessHeap(), 0, static_cast<size_t>(wcount) * sizeof(wchar_t)));
        if (!wide) return 0.0f;
    }
    MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(utf8), static_cast<int>(len), wide, wcount);

    SweepComPtr<IDWriteTextLayout> layout;
    const HRESULT hr = dwrite->CreateTextLayout(wide, static_cast<UINT32>(wcount), fmt, 4096.0f, 32.0f, &layout);
    if (wide != stack) HeapFree(GetProcessHeap(), 0, wide);
    if (FAILED(hr) || !layout) return 0.0f;

    DWRITE_TEXT_METRICS tm = {};
    if (FAILED(layout->GetMetrics(&tm))) return 0.0f;
    if (len <= sizeof(WidthCacheEntry::inlineKey)) {
        WidthCacheEntry& dst = widthCache[insertSlot];
        dst.occupied = true;
        dst.hash = hash;
        dst.len = len;
        dst.styleFlags = styleKey;
        dst.width = tm.widthIncludingTrailingWhitespace;
        memcpy(dst.inlineKey, utf8, len);
    }
    return tm.widthIncludingTrailingWhitespace;
}
