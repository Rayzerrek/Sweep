#pragma once
#include "font_manager.h"
#include <math.h>

// Renders the same application frame while the D3D12 device is being created.
// The opaque software surface also remains usable if GPU initialization fails.
class StartupCanvas {
public:
    HRESULT initialize(HWND hwnd, ID2D1Factory* d2d) {
        window = hwnd;
        factory = d2d;
        if (!factory || !window) return E_INVALIDARG;
        const auto hr = createTarget();
        if (FAILED(hr)) resetTarget();
        return hr;
    }

    void shutdown() {
        resetTarget();
        factory = nullptr;
        window = nullptr;
    }

    HRESULT resize(UINT width, UINT height, float dpi) {
        scale = dpi / 96.0f;
        if (!target) return S_OK;
        target->SetDpi(dpi, dpi);
        const auto size = target->GetPixelSize();
        if (size.width == width && size.height == height) return S_OK;
        const auto hr = target->Resize(D2D1::SizeU(width, height));
        if (FAILED(hr)) resetTarget();
        return hr;
    }

    HRESULT begin(uint32_t rgb) {
        if (!target) {
            if (!window || !factory) return E_UNEXPECTED;
            const auto hr = createTarget();
            if (FAILED(hr)) {
                resetTarget();
                return hr;
            }
        }
        target->BeginDraw();
        target->Clear(color(rgb, 255));
        return S_OK;
    }

    HRESULT end() {
        while (depth) popClip();
        const auto hr = target->EndDraw();
        if (FAILED(hr)) resetTarget();
        return hr;
    }

    void pushClip(float l, float t, float r, float b) {
        if (++depth <= 16) {
            target->PushAxisAlignedClip(D2D1::RectF(l, t, fmaxf(l, r), fmaxf(t, b)), D2D1_ANTIALIAS_MODE_ALIASED);
        }
    }

    void popClip() {
        if (depth && depth-- <= 16) target->PopAxisAlignedClip();
    }

    void solid(float l, float t, float r, float b, uint32_t rgb, uint8_t a) {
        brush->SetColor(color(rgb, a));
        target->FillRectangle(D2D1::RectF(l, t, r, b), brush.Get());
    }

    void rounded(float l, float t, float r, float b, float radius, float stroke, uint32_t rgb, uint8_t a) {
        brush->SetColor(color(rgb, a));
        const auto shape = roundRect(l, t, r, b, radius);
        if (stroke > 0) target->DrawRoundedRectangle(shape, brush.Get(), stroke);
        else target->FillRoundedRectangle(shape, brush.Get());
    }

    void gradient(float l, float t, float r, float b, float radius, uint32_t top, uint32_t bottom, uint8_t a) {
        if (t >= b || l >= r) return;
        const D2D1_GRADIENT_STOP stops[] = {{0.0f, color(top, a)}, {1.0f, color(bottom, a)}};
        SweepComPtr<ID2D1GradientStopCollection> collection;
        if (FAILED(target->CreateGradientStopCollection(stops, ARRAYSIZE(stops), &collection))) return;
        SweepComPtr<ID2D1LinearGradientBrush> fill;
        const auto range = D2D1::LinearGradientBrushProperties(D2D1::Point2F(l, t), D2D1::Point2F(l, b));
        if (SUCCEEDED(target->CreateLinearGradientBrush(range, collection.Get(), &fill))) {
            target->FillRoundedRectangle(roundRect(l, t, r, b, radius), fill.Get());
        }
    }

    void line(float x1, float y1, float x2, float y2, float stroke, bool caps, uint32_t rgb, uint8_t a) {
        if (stroke <= 0) return;
        brush->SetColor(color(rgb, a));
        target->DrawLine(D2D1::Point2F(x1, y1), D2D1::Point2F(x2, y2), brush.Get(), stroke, caps ? roundCaps.Get() : nullptr);
    }

    void ellipse(float x, float y, float rx, float ry, float stroke, uint32_t rgb, uint8_t a) {
        if (rx <= 0 || ry <= 0) return;
        brush->SetColor(color(rgb, a));
        const auto shape = D2D1::Ellipse(D2D1::Point2F(x, y), rx, ry);
        if (stroke > 0) target->DrawEllipse(shape, brush.Get(), stroke);
        else target->FillEllipse(shape, brush.Get());
    }

    void text(const FontManager& fonts, IDWriteTextFormat* format, float x, float y, float width, float height,
              const uint8_t* utf8, size_t len, bool ui, bool ligatures, uint32_t rgb, uint8_t a) {
        if (!format || !utf8 || !len || width <= 0 || height <= 0) return;
        D2D1_RECT_F ink;
        SweepComPtr<IDWriteTextLayout> layout;
        const float layoutWidth = ui ? ceilf(width) : fmaxf(ceilf(width), 4096.0f);
        if (FAILED(fonts.measureText(format, utf8, len, ligatures, layoutWidth, ceilf(height), ink, layout))) return;
        brush->SetColor(color(rgb, a));
        target->DrawTextLayout(D2D1::Point2F(x, floorf(y * scale + 0.5f) / scale), layout.Get(), brush.Get(), D2D1_DRAW_TEXT_OPTIONS_NO_SNAP);
    }

private:
    static D2D1_COLOR_F color(uint32_t rgb, uint8_t a) { return D2D1::ColorF(rgb & 0xffffffu, a / 255.0f); }

    static D2D1_ROUNDED_RECT roundRect(float l, float t, float r, float b, float radius) {
        return D2D1::RoundedRect(D2D1::RectF(l, t, r, b), radius, radius);
    }

    HRESULT createTarget() {
        RECT rect;
        if (!GetClientRect(window, &rect)) return HRESULT_FROM_WIN32(GetLastError());
        const auto width = static_cast<UINT>(rect.right > 0 ? rect.right : 1);
        const auto height = static_cast<UINT>(rect.bottom > 0 ? rect.bottom : 1);
        const auto dpi = static_cast<float>(GetDpiForWindow(window));
        scale = dpi > 0 ? dpi / 96.0f : 1.0f;
        const auto format = D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_IGNORE);
        HRESULT hr = factory->CreateHwndRenderTarget(
            D2D1::RenderTargetProperties(D2D1_RENDER_TARGET_TYPE_SOFTWARE, format, dpi, dpi),
            D2D1::HwndRenderTargetProperties(window, D2D1::SizeU(width, height), D2D1_PRESENT_OPTIONS_IMMEDIATELY), &target);
        if (SUCCEEDED(hr)) hr = target->CreateSolidColorBrush(D2D1::ColorF(D2D1::ColorF::White), &brush);
        if (SUCCEEDED(hr)) hr = factory->CreateStrokeStyle(D2D1::StrokeStyleProperties(D2D1_CAP_STYLE_ROUND, D2D1_CAP_STYLE_ROUND), nullptr, 0, &roundCaps);
        if (SUCCEEDED(hr)) target->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
        return hr;
    }

    void resetTarget() {
        roundCaps.Reset();
        brush.Reset();
        target.Reset();
        depth = 0;
    }

    HWND window = nullptr;
    ID2D1Factory* factory = nullptr;
    SweepComPtr<ID2D1HwndRenderTarget> target;
    SweepComPtr<ID2D1SolidColorBrush> brush;
    SweepComPtr<ID2D1StrokeStyle> roundCaps;
    UINT depth = 0;
    float scale = 1.0f;
};
