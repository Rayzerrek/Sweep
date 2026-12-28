#pragma once
#include "windows_com.h"
#include <dwrite_3.h>
#include <d2d1.h>
#include <stdint.h>

class FontManager final {
public:
    HRESULT initialize();
    void shutdown();

    HRESULT setCodeFonts(const wchar_t* family, float editorSize, float terminalSize,
                         float& outEdW, float& outEdH, float& outTermW, float& outTermH,
                         bool* outChanged = nullptr);

    IDWriteFactory* dwriteFactory() const { return dwrite.Get(); }
    ID2D1Factory* d2dFactory() const { return d2d.Get(); }

    IDWriteTextFormat* editorFont(uint32_t styleFlags) const { return editorFonts[styleFlags & 3].Get(); }
    IDWriteTextFormat* terminalFont(uint32_t styleFlags) const { return terminalFonts[styleFlags & 3].Get(); }
    IDWriteTextFormat* uiFont(uint32_t styleFlags) const;
    IDWriteTextFormat* fileIconFont();
    IDWriteTextFormat* captionIconFont() const { return uiCaptionIcon.Get(); }
    IDWriteTypography* codeTypography() const { return typography.Get(); }
    float codeCellWidth(uint32_t keyTag) const {
        const uint32_t band = keyTag & 0xF00u;
        if (band == 0x200u) return codeTermW;
        if (band == 0x300u) return codeEdW;
        return 0.0f;
    }

    HRESULT measureText(IDWriteTextFormat* fmt, const uint8_t* utf8, size_t len, bool ligatures,
                        float maxW, float maxH, D2D1_RECT_F& outInk, SweepComPtr<IDWriteTextLayout>& outLayout) const;
    float measureUiWidth(uint32_t styleFlags, const uint8_t* utf8, size_t len);

private:
    static constexpr size_t widthCacheSlots = 512;
    struct WidthCacheEntry {
        uint64_t hash = 0;
        size_t len = 0;
        uint32_t styleFlags = 0;
        float width = 0.0f;
        uint8_t inlineKey[128] = {};
        bool occupied = false;
    };

    SweepComPtr<ID2D1Factory> d2d;
    SweepComPtr<IDWriteFactory> dwrite;
    SweepComPtr<IDWriteFontCollection> systemFonts;
    SweepComPtr<IDWriteTypography> typography;
    SweepComPtr<IDWriteTextFormat> editorFonts[4];
    SweepComPtr<IDWriteTextFormat> terminalFonts[4];
    SweepComPtr<IDWriteTextFormat> uiNormal;
    SweepComPtr<IDWriteTextFormat> uiBold;
    SweepComPtr<IDWriteTextFormat> uiSmall;
    SweepComPtr<IDWriteTextFormat> uiSmallBold;
    SweepComPtr<IDWriteTextFormat> uiCode;
    SweepComPtr<IDWriteTextFormat> uiCodeBold;
    SweepComPtr<IDWriteTextFormat> uiTitle;
    SweepComPtr<IDWriteTextFormat> uiCaptionIcon;
    SweepComPtr<IDWriteInMemoryFontFileLoader> fileIconLoader;
    SweepComPtr<IDWriteTextFormat> fileIcons;
    bool triedFileIcons = false;
    WidthCacheEntry widthCache[widthCacheSlots] = {};
    wchar_t codeFamily[128] = {};
    float codeEdSize = 0.0f;
    float codeTermSize = 0.0f;
    float codeEdW = 0.0f;
    float codeEdH = 0.0f;
    float codeTermW = 0.0f;
    float codeTermH = 0.0f;

    HRESULT buildMonoSet(const wchar_t* family, float size, SweepComPtr<IDWriteTextFormat> (&out)[4], float& cellW, float& cellH);
    HRESULT buildUiFonts();
};
