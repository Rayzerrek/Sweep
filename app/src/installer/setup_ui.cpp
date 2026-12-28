#include "setup_win32.h"
#include "../windows/platform/windows_com.h"
#include <d2d1.h>
#include <dwrite.h>
#include <dwmapi.h>
#include <commctrl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif
#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
#ifndef DWMWA_BORDER_COLOR
#define DWMWA_BORDER_COLOR 34
#endif
#ifndef DWMWCP_ROUND
#define DWMWCP_ROUND 2
#endif

namespace {

constexpr float kWindowDipW = 740.0f;
constexpr float kWindowDipH = 580.0f;
constexpr int kPathEditId = 101;
constexpr UINT_PTR kAnimTimerId = 1;
constexpr UINT kMsgProgress = WM_APP + 1;
constexpr UINT kMsgWorkerDone = WM_APP + 2;

enum class Page {
    Welcome,
    Setup,
    Progress,
    Done,
    ConfirmUninstall,
};

enum class HitId {
    None,
    CloseBtn,
    // Welcome
    ThemeDark,
    ThemeLight,
    WelcomeContinue,
    WelcomeQuickInstall,
    // Setup
    BrowseFolder,
    ToggleStartMenu,
    ToggleDesktop,
    TogglePath,
    CloseSweepRetry,
    PrimaryAction,
    LinkUninstall,
    LinkBack,
    // Done
    DoneLaunch,
    DoneClose,
    // ConfirmUninstall
    ConfirmRemove,
    ConfirmCancel,
};

struct HitBox {
    HitId id = HitId::None;
    D2D1_RECT_F rect = {};
};

struct ProgressSnapshot {
    CRITICAL_SECTION lock = {};
    float progress = 0.0f;
    wchar_t status[256] = {};
    bool running = false;
    bool is_uninstall = false;
    bool succeeded = false;
    bool schedule_self_delete = false;
    bool should_close_after_done = false;
    wchar_t error[256] = {};
};

struct UiState {
    HWND hwnd = nullptr;
    HWND pathEdit = nullptr;
    float dpi = 96.0f;
    HFONT editFont = nullptr;
    HBRUSH editBgBrush = nullptr;
    HCURSOR arrowCursor = nullptr;
    HCURSOR handCursor = nullptr;

    SweepComPtr<ID2D1Factory> d2d;
    SweepComPtr<IDWriteFactory> dwrite;
    SweepComPtr<ID2D1DCRenderTarget> dcRt;
    SweepComPtr<ID2D1SolidColorBrush> dcSolid;
    HDC memDc = nullptr;
    HBITMAP memBmp = nullptr;
    HBITMAP oldBmp = nullptr;
    int backW = 0;
    int backH = 0;
    ID2D1RenderTarget* rt = nullptr;
    ID2D1SolidColorBrush* solid = nullptr;
    SweepComPtr<ID2D1StrokeStyle> roundStroke;

    SweepComPtr<IDWriteTextFormat> fmtTitle;
    SweepComPtr<IDWriteTextFormat> fmtSubtitle;
    SweepComPtr<IDWriteTextFormat> fmtSection;
    SweepComPtr<IDWriteTextFormat> fmtBody;
    SweepComPtr<IDWriteTextFormat> fmtBodyCenter;
    SweepComPtr<IDWriteTextFormat> fmtSmall;
    SweepComPtr<IDWriteTextFormat> fmtSmallCenter;
    SweepComPtr<IDWriteTextFormat> fmtSmallRight;
    SweepComPtr<IDWriteTextFormat> fmtButton;

    SweepSetupState setup = {};
    wchar_t initialInstallPath[512] = {};
    bool existingConfigFound = false;
    bool applyOnboardingTheme = false;
    sweep::setup::LaunchMode launchMode = sweep::setup::LaunchMode::Normal;

    Page page = Page::Welcome;
    bool uninstallComplete = false;
    bool sweepLockedWarning = false;
    wchar_t errorBanner[256] = {};

    // Animated values
    float toggleAnim[3] = { 1.0f, 0.0f, 1.0f };
    float progressVisual = 0.0f;
    double lastTickMs = 0.0;
    bool animActive = false;

    HitId hovered = HitId::None;
    HitId pressed = HitId::None;
    HitBox hitBoxes[16] = {};
    size_t hitCount = 0;

    D2D1_RECT_F pathBoxRect = {};
    bool editFocused = false;
    bool smokeTest = false;

    ProgressSnapshot worker = {};
    HANDLE workerThread = nullptr;
} g;

double nowMs() {
    static LARGE_INTEGER freq = {};
    static bool init = false;
    if (!init) {
        init = true;
        QueryPerformanceFrequency(&freq);
    }
    LARGE_INTEGER now = {};
    QueryPerformanceCounter(&now);
    return freq.QuadPart > 0 ? static_cast<double>(now.QuadPart) * 1000.0 / static_cast<double>(freq.QuadPart)
                             : static_cast<double>(GetTickCount64());
}

D2D1_COLOR_F rgb(uint32_t hex, float alpha = 1.0f) {
    return D2D1::ColorF(
        static_cast<float>((hex >> 16) & 0xFF) / 255.0f,
        static_cast<float>((hex >> 8) & 0xFF) / 255.0f,
        static_cast<float>(hex & 0xFF) / 255.0f,
        alpha
    );
}

int px(float dip) {
    return static_cast<int>(dip * (g.dpi / 96.0f) + 0.5f);
}

bool pointInRect(float x, float y, const D2D1_RECT_F& r) {
    return x >= r.left && x <= r.right && y >= r.top && y <= r.bottom;
}

HitId hitTest(float x, float y) {
    for (size_t i = 0; i < g.hitCount; ++i) {
        if (pointInRect(x, y, g.hitBoxes[i].rect)) return g.hitBoxes[i].id;
    }
    return HitId::None;
}

void pushHitBox(HitId id, D2D1_RECT_F rc) {
    if (g.hitCount < ARRAYSIZE(g.hitBoxes)) {
        g.hitBoxes[g.hitCount++] = { id, rc };
    }
}

void setSolid(uint32_t hex, float alpha = 1.0f) {
    g.solid->SetColor(rgb(hex, alpha));
}

void drawText(IDWriteTextFormat* fmt, const wchar_t* text, D2D1_RECT_F rc, uint32_t hex, float alpha = 1.0f) {
    if (!text || !text[0]) return;
    setSolid(hex, alpha);
    g.rt->DrawTextW(text, static_cast<UINT32>(wcslen(text)), fmt, rc, g.solid, D2D1_DRAW_TEXT_OPTIONS_CLIP);
}

float measureTextWidth(IDWriteTextFormat* fmt, const wchar_t* text) {
    if (!fmt || !text || !text[0] || !g.dwrite) return 0.0f;
    SweepComPtr<IDWriteTextLayout> layout;
    const HRESULT hr = g.dwrite->CreateTextLayout(
        text, static_cast<UINT32>(wcslen(text)), fmt,
        kWindowDipW, 100.0f, &layout
    );
    if (FAILED(hr) || !layout) return 0.0f;
    layout->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
    DWRITE_TEXT_METRICS metrics = {};
    if (FAILED(layout->GetMetrics(&metrics))) return 0.0f;
    return metrics.widthIncludingTrailingWhitespace;
}

void applyWindowDwm(HWND hwnd) {
    BOOL dark = TRUE;
    DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof(dark));
    DWORD corner = DWMWCP_ROUND;
    DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner, sizeof(corner));
    COLORREF border = RGB(0x28, 0x2C, 0x38);
    DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &border, sizeof(border));
}

void rebuildEditResources() {
    if (g.editFont) {
        DeleteObject(g.editFont);
        g.editFont = nullptr;
    }
    g.editFont = CreateFontW(
        -px(13.0f), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI"
    );
    if (!g.editBgBrush) {
        g.editBgBrush = CreateSolidBrush(RGB(0x14, 0x16, 0x1D));
    }
    if (g.pathEdit && g.editFont) {
        SendMessageW(g.pathEdit, WM_SETFONT, reinterpret_cast<WPARAM>(g.editFont), TRUE);
    }
}

void syncPathEditVisibilityAndBounds() {
    if (!g.pathEdit) return;
    if (g.page == Page::Setup) {
        const D2D1_RECT_F& r = g.pathBoxRect;
        const int ex = px(r.left + 10.0f);
        const int ey = px(r.top + 8.0f);
        const int ew = px((r.right - r.left) - 20.0f);
        const int eh = px((r.bottom - r.top) - 16.0f);
        SetWindowPos(g.pathEdit, nullptr, ex, ey, ew > 10 ? ew : 10, eh > 10 ? eh : 10, SWP_NOZORDER | SWP_NOACTIVATE);
        if (!IsWindowVisible(g.pathEdit)) {
            ShowWindow(g.pathEdit, SW_SHOW);
        }
    } else if (IsWindowVisible(g.pathEdit)) {
        ShowWindow(g.pathEdit, SW_HIDE);
    }
}

void readPathFromEdit() {
    if (g.pathEdit) {
        GetWindowTextW(g.pathEdit, g.setup.install_path, ARRAYSIZE(g.setup.install_path));
    }
}

void writePathToEdit() {
    if (g.pathEdit) {
        SetWindowTextW(g.pathEdit, g.setup.install_path);
    }
}

void snapAnimations() {
    g.toggleAnim[0] = g.setup.opt_start_menu ? 1.0f : 0.0f;
    g.toggleAnim[1] = g.setup.opt_desktop_shortcut ? 1.0f : 0.0f;
    g.toggleAnim[2] = g.setup.opt_add_to_path ? 1.0f : 0.0f;
}

void requestAnimFrame() {
    if (!g.animActive && g.hwnd) {
        g.animActive = true;
        g.lastTickMs = nowMs();
        SetTimer(g.hwnd, kAnimTimerId, 16, nullptr);
    }
}

void stopAnimIfSettled() {
    if (!g.animActive) return;
    KillTimer(g.hwnd, kAnimTimerId);
    g.animActive = false;
}

bool stepAnimations() {
    const double now = nowMs();
    float dt = static_cast<float>((now - g.lastTickMs) / 1000.0);
    g.lastTickMs = now;
    if (dt <= 0.0f || dt > 0.1f) dt = 0.016f;

    bool moving = false;
    const float speed = 10.0f;
    const bool targets[3] = {
        g.setup.opt_start_menu,
        g.setup.opt_desktop_shortcut,
        g.setup.opt_add_to_path,
    };
    for (int i = 0; i < 3; ++i) {
        const float target = targets[i] ? 1.0f : 0.0f;
        const float diff = target - g.toggleAnim[i];
        if (fabsf(diff) > 0.004f) {
            g.toggleAnim[i] += diff * fminf(1.0f, dt * speed * 1.4f);
            moving = true;
        } else {
            g.toggleAnim[i] = target;
        }
    }

    if (g.page == Page::Progress) {
        EnterCriticalSection(&g.worker.lock);
        const float targetP = g.worker.progress;
        LeaveCriticalSection(&g.worker.lock);
        const float diff = targetP - g.progressVisual;
        if (fabsf(diff) > 0.002f) {
            g.progressVisual += diff * fminf(1.0f, dt * 8.0f);
            moving = true;
        } else {
            g.progressVisual = targetP;
        }
    }

    if (!moving) stopAnimIfSettled();
    return moving;
}

void releaseBackbuffer() {
    g.dcSolid.Reset();
    g.dcRt.Reset();
    if (g.memDc) {
        if (g.oldBmp) SelectObject(g.memDc, g.oldBmp);
        if (g.memBmp) DeleteObject(g.memBmp);
        DeleteDC(g.memDc);
    }
    g.memDc = nullptr;
    g.memBmp = nullptr;
    g.oldBmp = nullptr;
    g.backW = 0;
    g.backH = 0;
}

HRESULT ensureBackbuffer(int w, int h) {
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    if (g.memDc && g.dcRt && g.backW == w && g.backH == h) return S_OK;

    if (!g.memDc) {
        HDC screen = GetDC(nullptr);
        g.memDc = CreateCompatibleDC(screen);
        if (screen) ReleaseDC(nullptr, screen);
        if (!g.memDc) return E_FAIL;
    }

    if (g.memBmp) {
        if (g.oldBmp) SelectObject(g.memDc, g.oldBmp);
        DeleteObject(g.memBmp);
        g.memBmp = nullptr;
        g.oldBmp = nullptr;
    }

    BITMAPINFO bmi = {};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = w;
    bmi.bmiHeader.biHeight = -h;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;
    void* bits = nullptr;
    g.memBmp = CreateDIBSection(g.memDc, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!g.memBmp) return E_FAIL;
    g.oldBmp = static_cast<HBITMAP>(SelectObject(g.memDc, g.memBmp));
    g.backW = w;
    g.backH = h;

    if (!g.dcRt) {
        D2D1_RENDER_TARGET_PROPERTIES props = D2D1::RenderTargetProperties(
            D2D1_RENDER_TARGET_TYPE_DEFAULT,
            D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_IGNORE),
            g.dpi, g.dpi
        );
        HRESULT hr = g.d2d->CreateDCRenderTarget(&props, &g.dcRt);
        if (FAILED(hr)) return hr;
        g.dcRt->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_CLEARTYPE);
        hr = g.dcRt->CreateSolidColorBrush(rgb(0xFFFFFF), &g.dcSolid);
        if (FAILED(hr)) return hr;
    } else {
        g.dcRt->SetDpi(g.dpi, g.dpi);
    }

    RECT bindRc = { 0, 0, w, h };
    return g.dcRt->BindDC(g.memDc, &bindRc);
}

HRESULT createIndependentResources() {
    HRESULT hr = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, __uuidof(ID2D1Factory), nullptr, reinterpret_cast<void**>(&g.d2d));
    if (FAILED(hr)) return hr;
    hr = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory), reinterpret_cast<IUnknown**>(&g.dwrite));
    if (FAILED(hr)) return hr;

    const D2D1_STROKE_STYLE_PROPERTIES strokeProps = D2D1::StrokeStyleProperties(
        D2D1_CAP_STYLE_ROUND, D2D1_CAP_STYLE_ROUND, D2D1_CAP_STYLE_ROUND, D2D1_LINE_JOIN_ROUND
    );
    hr = g.d2d->CreateStrokeStyle(strokeProps, nullptr, 0, &g.roundStroke);
    if (FAILED(hr)) return hr;

    auto makeFmt = [&](float size, DWRITE_FONT_WEIGHT weight, DWRITE_TEXT_ALIGNMENT align, SweepComPtr<IDWriteTextFormat>& out) -> HRESULT {
        HRESULT r = g.dwrite->CreateTextFormat(L"Segoe UI", nullptr, weight, DWRITE_FONT_STYLE_NORMAL,
                                               DWRITE_FONT_STRETCH_NORMAL, size, L"en-us", &out);
        if (SUCCEEDED(r)) {
            out->SetTextAlignment(align);
            out->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
        }
        return r;
    };

    if (FAILED(makeFmt(21.0f, DWRITE_FONT_WEIGHT_SEMI_BOLD, DWRITE_TEXT_ALIGNMENT_CENTER, g.fmtTitle))) return E_FAIL;
    if (FAILED(makeFmt(13.0f, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_TEXT_ALIGNMENT_CENTER, g.fmtSubtitle))) return E_FAIL;
    if (FAILED(makeFmt(13.5f, DWRITE_FONT_WEIGHT_SEMI_BOLD, DWRITE_TEXT_ALIGNMENT_LEADING, g.fmtSection))) return E_FAIL;
    if (FAILED(makeFmt(12.5f, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_TEXT_ALIGNMENT_LEADING, g.fmtBody))) return E_FAIL;
    if (FAILED(makeFmt(12.5f, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_TEXT_ALIGNMENT_CENTER, g.fmtBodyCenter))) return E_FAIL;
    if (FAILED(makeFmt(11.5f, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_TEXT_ALIGNMENT_LEADING, g.fmtSmall))) return E_FAIL;
    if (FAILED(makeFmt(11.5f, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_TEXT_ALIGNMENT_CENTER, g.fmtSmallCenter))) return E_FAIL;
    if (FAILED(makeFmt(11.5f, DWRITE_FONT_WEIGHT_SEMI_BOLD, DWRITE_TEXT_ALIGNMENT_TRAILING, g.fmtSmallRight))) return E_FAIL;
    if (FAILED(makeFmt(12.5f, DWRITE_FONT_WEIGHT_SEMI_BOLD, DWRITE_TEXT_ALIGNMENT_CENTER, g.fmtButton))) return E_FAIL;
    return S_OK;
}

void drawSweepLogo(float cx, float cy, float size) {
    const float half = size * 0.5f;
    const float r = size * 0.21f;
    const D2D1_ROUNDED_RECT box = D2D1::RoundedRect(D2D1::RectF(cx - half, cy - half, cx + half, cy + half), r, r);

    // Squircle dark gradient
    {
        D2D1_GRADIENT_STOP bgStops[2] = {
            { 0.0f, rgb(0x21232E) },
            { 1.0f, rgb(0x13151D) },
        };
        SweepComPtr<ID2D1GradientStopCollection> stops;
        if (SUCCEEDED(g.rt->CreateGradientStopCollection(bgStops, 2, &stops))) {
            SweepComPtr<ID2D1LinearGradientBrush> bgBrush;
            const D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES lgp =
                D2D1::LinearGradientBrushProperties(D2D1::Point2F(cx, cy - half), D2D1::Point2F(cx, cy + half));
            if (SUCCEEDED(g.rt->CreateLinearGradientBrush(lgp, stops.Get(), &bgBrush))) {
                g.rt->FillRoundedRectangle(box, bgBrush.Get());
            }
        }
    }

    setSolid(0x2E323E);
    g.rt->DrawRoundedRectangle(box, g.solid, 1.0f);

    // Stylized gradient 'S' sweep ribbon
    SweepComPtr<ID2D1PathGeometry> path;
    if (SUCCEEDED(g.d2d->CreatePathGeometry(&path))) {
        SweepComPtr<ID2D1GeometrySink> sink;
        if (SUCCEEDED(path->Open(&sink))) {
            const float dx = size * 0.20f;
            const float dy = size * 0.185f;
            sink->BeginFigure(D2D1::Point2F(cx + dx, cy - dy), D2D1_FIGURE_BEGIN_HOLLOW);
            sink->AddLine(D2D1::Point2F(cx - dx * 0.92f, cy - dy));
            sink->AddLine(D2D1::Point2F(cx + dx * 0.92f, cy + dy));
            sink->AddLine(D2D1::Point2F(cx - dx, cy + dy));
            sink->EndFigure(D2D1_FIGURE_END_OPEN);
            sink->Close();

            D2D1_GRADIENT_STOP markStops[3] = {
                { 0.0f, rgb(0xFA8FA3) },
                { 0.5f, rgb(0xB1A4E3) },
                { 1.0f, rgb(0x73D6DB) },
            };
            SweepComPtr<ID2D1GradientStopCollection> stops;
            if (SUCCEEDED(g.rt->CreateGradientStopCollection(markStops, 3, &stops))) {
                SweepComPtr<ID2D1LinearGradientBrush> markBrush;
                const D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES lgp = D2D1::LinearGradientBrushProperties(
                    D2D1::Point2F(cx - half * 0.6f, cy - half * 0.6f),
                    D2D1::Point2F(cx + half * 0.6f, cy + half * 0.6f)
                );
                if (SUCCEEDED(g.rt->CreateLinearGradientBrush(lgp, stops.Get(), &markBrush))) {
                    g.rt->DrawGeometry(path.Get(), markBrush.Get(), size * 0.125f, g.roundStroke.Get());
                }
            }
        }
    }
}

void drawCloseButton() {
    const D2D1_RECT_F rc = D2D1::RectF(kWindowDipW - 40.0f, 6.0f, kWindowDipW - 6.0f, 36.0f);
    pushHitBox(HitId::CloseBtn, rc);

    const bool hov = g.hovered == HitId::CloseBtn;
    const bool prs = g.pressed == HitId::CloseBtn;
    if (hov) {
        setSolid(prs ? 0xB12618u : 0x262934u, 1.0f);
        g.rt->FillRoundedRectangle(D2D1::RoundedRect(rc, 6.0f, 6.0f), g.solid);
    }

    const float cx = (rc.left + rc.right) * 0.5f;
    const float cy = (rc.top + rc.bottom) * 0.5f;
    const float d = 4.2f;
    setSolid(hov ? 0xFFFFFFu : 0x9CA3B2u);
    g.rt->DrawLine(D2D1::Point2F(cx - d, cy - d), D2D1::Point2F(cx + d, cy + d), g.solid, 1.35f, g.roundStroke.Get());
    g.rt->DrawLine(D2D1::Point2F(cx + d, cy - d), D2D1::Point2F(cx - d, cy + d), g.solid, 1.35f, g.roundStroke.Get());
}

void drawDivider(float y, float width = 330.0f) {
    const float x1 = (kWindowDipW - width) * 0.5f;
    const float x2 = x1 + width;
    setSolid(0x222630);
    g.rt->DrawLine(D2D1::Point2F(x1, y), D2D1::Point2F(x2, y), g.solid, 1.0f);
}

void drawButton(HitId id, D2D1_RECT_F rc, const wchar_t* label, bool primary, bool danger = false) {
    pushHitBox(id, rc);
    const bool hov = g.hovered == id;
    const bool prs = g.pressed == id;

    uint32_t bg = 0x1D2029;
    uint32_t border = 0x2C303D;
    uint32_t fg = 0xE6E9F0;

    if (danger) {
        bg = prs ? 0x942D38 : (hov ? 0xC6414E : 0xAE3542);
        border = 0xD2525E;
        fg = 0xFFFFFF;
    } else if (primary) {
        bg = prs ? 0xCFD4DF : (hov ? 0xF2F4F8 : 0xE4E7EF);
        border = 0xD8DCE6;
        fg = 0x111319;
    } else {
        bg = prs ? 0x2A2E3B : (hov ? 0x252934 : 0x1D2029);
        border = hov ? 0x393E4E : 0x2A2E3A;
    }

    const D2D1_ROUNDED_RECT rr = D2D1::RoundedRect(rc, 6.0f, 6.0f);
    setSolid(bg);
    g.rt->FillRoundedRectangle(rr, g.solid);
    setSolid(border);
    g.rt->DrawRoundedRectangle(rr, g.solid, 1.0f);
    drawText(g.fmtButton.Get(), label, rc, fg);
}

void drawTextLink(HitId id, D2D1_RECT_F rc, const wchar_t* label, uint32_t baseHex = 0xC8CDD8) {
    pushHitBox(id, rc);
    const bool hov = g.hovered == id;
    if (hov) {
        setSolid(0x1C1F27);
        g.rt->FillRoundedRectangle(D2D1::RoundedRect(rc, 5.0f, 5.0f), g.solid);
    }
    drawText(g.fmtSmallCenter.Get(), label, rc, hov ? 0xFFFFFFu : baseHex);
}

void drawToggleRow(HitId id, float x, float y, float w, float h, const wchar_t* label, float animT) {
    const D2D1_RECT_F rowRc = D2D1::RectF(x, y, x + w, y + h);
    pushHitBox(id, rowRc);
    const bool hov = g.hovered == id;

    // Pill track on the left (matching Rex screenshot)
    const float trackW = 30.0f;
    const float trackH = 16.0f;
    const float trackX = x;
    const float trackY = y + (h - trackH) * 0.5f;
    const D2D1_ROUNDED_RECT track = D2D1::RoundedRect(
        D2D1::RectF(trackX, trackY, trackX + trackW, trackY + trackH),
        trackH * 0.5f, trackH * 0.5f
    );

    const float t = fminf(fmaxf(animT, 0.0f), 1.0f);
    const uint32_t offTrack = hov ? 0x4C505Eu : 0x3C404Cu;
    const uint32_t onTrack = hov ? 0xF0F2F7u : 0xE2E5EEu;
    const uint8_t r = static_cast<uint8_t>(((offTrack >> 16) & 0xFF) * (1.0f - t) + ((onTrack >> 16) & 0xFF) * t);
    const uint8_t gr = static_cast<uint8_t>(((offTrack >> 8) & 0xFF) * (1.0f - t) + ((onTrack >> 8) & 0xFF) * t);
    const uint8_t b = static_cast<uint8_t>((offTrack & 0xFF) * (1.0f - t) + (onTrack & 0xFF) * t);
    setSolid((static_cast<uint32_t>(r) << 16) | (static_cast<uint32_t>(gr) << 8) | b);
    g.rt->FillRoundedRectangle(track, g.solid);

    const float knobR = 5.4f;
    const float knobX = trackX + trackH * 0.5f + t * (trackW - trackH);
    const float knobY = trackY + trackH * 0.5f;
    setSolid(t > 0.5f ? 0x13151Du : 0xECEFF6u);
    g.rt->FillEllipse(D2D1::Ellipse(D2D1::Point2F(knobX, knobY), knobR, knobR), g.solid);

    const D2D1_RECT_F textRc = D2D1::RectF(trackX + trackW + 11.0f, y, x + w, y + h);
    drawText(g.fmtBody.Get(), label, textRc, hov ? 0xFFFFFFu : 0xD2D6E0u);
}

void drawFolderIcon(float cx, float cy, uint32_t color) {
    setSolid(color);
    SweepComPtr<ID2D1PathGeometry> path;
    if (SUCCEEDED(g.d2d->CreatePathGeometry(&path))) {
        SweepComPtr<ID2D1GeometrySink> sink;
        if (SUCCEEDED(path->Open(&sink))) {
            sink->BeginFigure(D2D1::Point2F(cx - 6.0f, cy - 4.0f), D2D1_FIGURE_BEGIN_HOLLOW);
            sink->AddLine(D2D1::Point2F(cx - 2.0f, cy - 4.0f));
            sink->AddLine(D2D1::Point2F(cx - 0.5f, cy - 2.3f));
            sink->AddLine(D2D1::Point2F(cx + 6.0f, cy - 2.3f));
            sink->AddLine(D2D1::Point2F(cx + 6.0f, cy + 4.3f));
            sink->AddLine(D2D1::Point2F(cx - 6.0f, cy + 4.3f));
            sink->EndFigure(D2D1_FIGURE_END_CLOSED);
            sink->Close();
            g.rt->DrawGeometry(path.Get(), g.solid, 1.25f, g.roundStroke.Get());
        }
    }
}

void paintWelcomePage() {
    const float cx = kWindowDipW * 0.5f;
    drawSweepLogo(cx, 94.0f, 68.0f);
    drawText(g.fmtTitle.Get(), L"Sweep", D2D1::RectF(0, 138.0f, kWindowDipW, 170.0f), 0xF3F5FA);

    // Version pill
    wchar_t verPill[64] = {};
    _snwprintf(verPill, ARRAYSIZE(verPill), L"v%s", g.setup.current_version);
    const float pillTextW = measureTextWidth(g.fmtSmallCenter.Get(), verPill);
    const float pillHalfW = fminf(fmaxf(32.0f, ceilf(pillTextW * 0.5f) + 12.0f), kWindowDipW * 0.4f);
    const D2D1_RECT_F pillBox = D2D1::RectF(cx - pillHalfW, 178.0f, cx + pillHalfW, 198.0f);
    const D2D1_ROUNDED_RECT pillRc = D2D1::RoundedRect(pillBox, 10.0f, 10.0f);
    setSolid(0x181B23);
    g.rt->FillRoundedRectangle(pillRc, g.solid);
    setSolid(0x2B2F3B);
    g.rt->DrawRoundedRectangle(pillRc, g.solid, 1.0f);
    drawText(g.fmtSmallCenter.Get(), verPill, pillBox, 0xB8BECB);

    drawDivider(226.0f, 440.0f);

    const float colX = cx - 220.0f;

    // Theme picker section
    drawText(g.fmtSection.Get(), L"Choose your starting theme", D2D1::RectF(colX, 252.0f, colX + 300.0f, 274.0f), 0xE6E9F2);
    if (g.existingConfigFound) {
        drawText(g.fmtSmallRight.Get(), L"Existing config.lua kept", D2D1::RectF(colX + 220.0f, 252.0f, colX + 440.0f, 274.0f), 0x7E8594);
    }

    struct ThemeCard { HitId id; uint32_t idx; const wchar_t* name; const wchar_t* sub; uint32_t bg; uint32_t accent; float x; };
    const ThemeCard cards[] = {
        { HitId::ThemeDark, 0, L"Sweep Graphite", L"Dark neutral chrome", 0x181818, 0xB7B7B7, colX },
        { HitId::ThemeLight, 1, L"Sweep Paper", L"Light neutral chrome", 0xFAF9F6, 0x325E94, colX + 226.0f },
    };
    for (const ThemeCard& c : cards) {
        const D2D1_RECT_F rc = D2D1::RectF(c.x, 288.0f, c.x + 214.0f, 358.0f);
        pushHitBox(c.id, rc);
        const bool selected = (g.setup.theme_choice == c.idx);
        const bool hov = (g.hovered == c.id);

        setSolid(selected ? 0x1C1F28 : (hov ? 0x181B24 : 0x14171E));
        g.rt->FillRoundedRectangle(D2D1::RoundedRect(rc, 8.0f, 8.0f), g.solid);
        setSolid(selected ? 0xD2D6E2 : (hov ? 0x3B4052 : 0x262A35));
        g.rt->DrawRoundedRectangle(D2D1::RoundedRect(rc, 8.0f, 8.0f), g.solid, selected ? 1.5f : 1.0f);

        // Mini swatch
        const D2D1_ROUNDED_RECT sw = D2D1::RoundedRect(D2D1::RectF(c.x + 14.0f, 305.0f, c.x + 48.0f, 341.0f), 6.0f, 6.0f);
        setSolid(c.bg);
        g.rt->FillRoundedRectangle(sw, g.solid);
        setSolid(0x3A3F4D);
        g.rt->DrawRoundedRectangle(sw, g.solid, 1.0f);
        setSolid(c.accent);
        g.rt->FillEllipse(D2D1::Ellipse(D2D1::Point2F(c.x + 31.0f, 323.0f), 5.0f, 5.0f), g.solid);

        drawText(g.fmtSection.Get(), c.name, D2D1::RectF(c.x + 60.0f, 303.0f, c.x + 204.0f, 323.0f), 0xEEF0F6);
        drawText(g.fmtSmall.Get(), c.sub, D2D1::RectF(c.x + 60.0f, 323.0f, c.x + 204.0f, 341.0f), 0x8C93A3);
    }

    drawButton(HitId::WelcomeContinue, D2D1::RectF(cx - 102.0f, 408.0f, cx + 102.0f, 444.0f), L"Continue to Setup", true);
    if (!g.setup.is_installed) {
        drawTextLink(HitId::WelcomeQuickInstall, D2D1::RectF(cx - 70.0f, 458.0f, cx + 70.0f, 482.0f), L"Quick Install", 0x9CA3B4);
    }
}

void paintSetupPage() {
    const float cx = kWindowDipW * 0.5f;
    drawSweepLogo(cx, 54.0f, 54.0f);
    drawText(g.fmtTitle.Get(), L"Sweep", D2D1::RectF(0, 88.0f, kWindowDipW, 116.0f), 0xF3F5FA);

    // Installed Version / Current Version rows (matching Rex screenshot)
    drawText(g.fmtSmallRight.Get(), L"Installed Version", D2D1::RectF(cx - 165.0f, 120.0f, cx - 6.0f, 138.0f), 0x8F96A6);
    drawText(g.fmtSmall.Get(), g.setup.installed_version, D2D1::RectF(cx + 6.0f, 120.0f, cx + 170.0f, 138.0f),
             g.setup.is_installed ? 0xECEFF6u : 0x7A8191u);

    drawText(g.fmtSmallRight.Get(), L"Current Version", D2D1::RectF(cx - 165.0f, 139.0f, cx - 6.0f, 157.0f), 0x8F96A6);
    drawText(g.fmtSmall.Get(), g.setup.current_version, D2D1::RectF(cx + 6.0f, 139.0f, cx + 170.0f, 157.0f), 0xECEFF6u);

    drawDivider(172.0f, 340.0f);

    const float colLeft = cx - 170.0f;
    const float colW = 340.0f;

    // Installed Path + folder picker button
    drawText(g.fmtSection.Get(), L"Installed Path", D2D1::RectF(colLeft, 186.0f, colLeft + 240.0f, 208.0f), 0xECEFF6);

    const D2D1_RECT_F browseRc = D2D1::RectF(colLeft + colW - 28.0f, 184.0f, colLeft + colW, 210.0f);
    pushHitBox(HitId::BrowseFolder, browseRc);
    if (g.hovered == HitId::BrowseFolder) {
        setSolid(0x1E222C);
        g.rt->FillRoundedRectangle(D2D1::RoundedRect(browseRc, 5.0f, 5.0f), g.solid);
    }
    drawFolderIcon((browseRc.left + browseRc.right) * 0.5f, (browseRc.top + browseRc.bottom) * 0.5f,
                   g.hovered == HitId::BrowseFolder ? 0xFFFFFFu : 0xA8AFBFu);

    // Path input frame
    g.pathBoxRect = D2D1::RectF(colLeft, 214.0f, colLeft + colW, 248.0f);
    setSolid(0x14161D);
    g.rt->FillRoundedRectangle(D2D1::RoundedRect(g.pathBoxRect, 6.0f, 6.0f), g.solid);
    setSolid(g.editFocused ? 0x70778Au : 0x2A2E39u);
    g.rt->DrawRoundedRectangle(D2D1::RoundedRect(g.pathBoxRect, 6.0f, 6.0f), g.solid, g.editFocused ? 1.35f : 1.0f);

    // Setup Options
    drawText(g.fmtSection.Get(), L"Setup Options", D2D1::RectF(colLeft, 266.0f, colLeft + colW, 288.0f), 0xECEFF6);

    drawToggleRow(HitId::ToggleStartMenu, colLeft, 294.0f, colW, 26.0f, L"Add to Start Menu", g.toggleAnim[0]);
    drawToggleRow(HitId::ToggleDesktop, colLeft, 324.0f, colW, 26.0f, L"Add Desktop shortcut", g.toggleAnim[1]);
    drawToggleRow(HitId::TogglePath, colLeft, 354.0f, colW, 26.0f, L"Add to PATH", g.toggleAnim[2]);

    if (g.errorBanner[0]) {
        const D2D1_RECT_F errRc = D2D1::RectF(colLeft, 392.0f, colLeft + colW, 412.0f);
        drawText(g.fmtSmallCenter.Get(), g.errorBanner, errRc, 0xF08CA8);
    }

    if (g.sweepLockedWarning) {
        drawButton(HitId::CloseSweepRetry, D2D1::RectF(cx - 88.0f, 422.0f, cx + 88.0f, 456.0f), L"Close Sweep & Retry", true);
    } else {
        const wchar_t* cta = L"Install";
        bool primaryStyle = true;
        if (g.setup.is_installed) {
            primaryStyle = wcscmp(g.setup.installed_version, g.setup.current_version) != 0;
            cta = primaryStyle ? L"Update" : L"Modify";
        }
        drawButton(HitId::PrimaryAction, D2D1::RectF(cx - 56.0f, 422.0f, cx + 56.0f, 456.0f), cta, primaryStyle);
    }

    drawDivider(488.0f, 340.0f);

    if (g.setup.is_installed) {
        drawTextLink(HitId::LinkUninstall, D2D1::RectF(cx - 46.0f, 498.0f, cx + 46.0f, 520.0f), L"Uninstall", 0xD2D6E0);
        drawTextLink(HitId::LinkBack, D2D1::RectF(cx - 34.0f, 524.0f, cx + 34.0f, 546.0f), L"Back", 0xA8AFBF);
    } else {
        drawTextLink(HitId::LinkBack, D2D1::RectF(cx - 34.0f, 506.0f, cx + 34.0f, 530.0f), L"Back", 0xA8AFBF);
    }
}

void paintProgressPage() {
    const float cx = kWindowDipW * 0.5f;
    drawSweepLogo(cx, 150.0f, 72.0f);

    EnterCriticalSection(&g.worker.lock);
    const bool uninst = g.worker.is_uninstall;
    wchar_t status[256] = {};
    wcsncpy(status, g.worker.status, ARRAYSIZE(status) - 1);
    LeaveCriticalSection(&g.worker.lock);

    drawText(g.fmtTitle.Get(), uninst ? L"Removing Sweep..." : L"Installing Sweep...",
             D2D1::RectF(0, 206.0f, kWindowDipW, 238.0f), 0xF3F5FA);

    const float barW = 340.0f;
    const float barH = 8.0f;
    const float barX = cx - barW * 0.5f;
    const float barY = 268.0f;
    const D2D1_ROUNDED_RECT track = D2D1::RoundedRect(D2D1::RectF(barX, barY, barX + barW, barY + barH), 4.0f, 4.0f);
    setSolid(0x1C1F28);
    g.rt->FillRoundedRectangle(track, g.solid);

    const float fillW = fmaxf(8.0f, barW * fminf(fmaxf(g.progressVisual, 0.02f), 1.0f));
    const D2D1_ROUNDED_RECT fill = D2D1::RoundedRect(D2D1::RectF(barX, barY, barX + fillW, barY + barH), 4.0f, 4.0f);
    D2D1_GRADIENT_STOP stopsData[2] = {
        { 0.0f, rgb(0xE2E5EE) },
        { 1.0f, rgb(0x9EA6B8) },
    };
    SweepComPtr<ID2D1GradientStopCollection> stops;
    if (SUCCEEDED(g.rt->CreateGradientStopCollection(stopsData, 2, &stops))) {
        SweepComPtr<ID2D1LinearGradientBrush> brush;
        const D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES lgp =
            D2D1::LinearGradientBrushProperties(D2D1::Point2F(barX, barY), D2D1::Point2F(barX + barW, barY));
        if (SUCCEEDED(g.rt->CreateLinearGradientBrush(lgp, stops.Get(), &brush))) {
            g.rt->FillRoundedRectangle(fill, brush.Get());
        }
    }

    drawText(g.fmtSmallCenter.Get(), status, D2D1::RectF(0, 290.0f, kWindowDipW, 314.0f), 0x9CA3B4);
}

void paintDonePage() {
    const float cx = kWindowDipW * 0.5f;
    drawSweepLogo(cx, 126.0f, 66.0f);

    if (g.uninstallComplete) {
        drawText(g.fmtTitle.Get(), L"Sweep has been removed", D2D1::RectF(0, 180.0f, kWindowDipW, 212.0f), 0xF3F5FA);
        drawText(g.fmtSubtitle.Get(), L"Your personal configuration in %LOCALAPPDATA%\\Sweep was kept intact.",
                 D2D1::RectF(80.0f, 220.0f, kWindowDipW - 80.0f, 250.0f), 0x8F96A6);
        drawButton(HitId::DoneClose, D2D1::RectF(cx - 64.0f, 300.0f, cx + 64.0f, 338.0f), L"Close", true);
        return;
    }

    drawText(g.fmtTitle.Get(), L"Sweep is ready", D2D1::RectF(0, 178.0f, kWindowDipW, 210.0f), 0xF3F5FA);
    drawText(g.fmtSubtitle.Get(), g.setup.install_path, D2D1::RectF(60.0f, 212.0f, kWindowDipW - 60.0f, 234.0f), 0x8F96A6);

    drawDivider(252.0f, 380.0f);

    // Quick-start hints
    const D2D1_ROUNDED_RECT card = D2D1::RoundedRect(D2D1::RectF(cx - 210.0f, 270.0f, cx + 210.0f, 382.0f), 8.0f, 8.0f);
    setSolid(0x14171F);
    g.rt->FillRoundedRectangle(card, g.solid);
    setSolid(0x242834);
    g.rt->DrawRoundedRectangle(card, g.solid, 1.0f);

    drawText(g.fmtSection.Get(), L"Quick shortcuts", D2D1::RectF(cx - 190.0f, 282.0f, cx + 190.0f, 304.0f), 0xECEFF6);
    drawText(g.fmtSmall.Get(), L"Ctrl+Shift+P   Open Command Palette", D2D1::RectF(cx - 190.0f, 308.0f, cx + 190.0f, 328.0f), 0xA8AFBF);
    drawText(g.fmtSmall.Get(), L"Ctrl+`             Toggle integrated terminal", D2D1::RectF(cx - 190.0f, 330.0f, cx + 190.0f, 350.0f), 0xA8AFBF);
    drawText(g.fmtSmall.Get(),
             g.setup.opt_add_to_path ? L"sweep .           Open any folder from your terminal" : L"Ctrl+O             Open file or folder in Sweep",
             D2D1::RectF(cx - 190.0f, 352.0f, cx + 190.0f, 372.0f), 0xA8AFBF);

    drawButton(HitId::DoneLaunch, D2D1::RectF(cx - 82.0f, 412.0f, cx + 82.0f, 448.0f), L"Launch Sweep", true);
    drawTextLink(HitId::DoneClose, D2D1::RectF(cx - 40.0f, 462.0f, cx + 40.0f, 486.0f), L"Done", 0x9CA3B4);
}

void paintConfirmUninstallPage() {
    const float cx = kWindowDipW * 0.5f;
    drawSweepLogo(cx, 126.0f, 66.0f);
    drawText(g.fmtTitle.Get(), L"Uninstall Sweep?", D2D1::RectF(0, 182.0f, kWindowDipW, 214.0f), 0xF3F5FA);

    drawText(g.fmtBodyCenter.Get(),
             L"This removes Sweep binaries, shortcuts, and PATH entry.\nYour personal settings in %LOCALAPPDATA%\\Sweep will be preserved.",
             D2D1::RectF(110.0f, 224.0f, kWindowDipW - 110.0f, 276.0f), 0x9CA3B4);

    if (g.errorBanner[0]) {
        drawText(g.fmtSmallCenter.Get(), g.errorBanner, D2D1::RectF(90.0f, 290.0f, kWindowDipW - 90.0f, 314.0f), 0xF08CA8);
    }

    if (g.sweepLockedWarning) {
        drawButton(HitId::CloseSweepRetry, D2D1::RectF(cx - 88.0f, 336.0f, cx + 88.0f, 372.0f), L"Close Sweep & Remove", false, true);
    } else {
        drawButton(HitId::ConfirmRemove, D2D1::RectF(cx - 118.0f, 336.0f, cx - 8.0f, 372.0f), L"Uninstall", false, true);
        drawButton(HitId::ConfirmCancel, D2D1::RectF(cx + 8.0f, 336.0f, cx + 118.0f, 372.0f), L"Cancel", false);
    }
}

void renderScene(ID2D1RenderTarget* target, ID2D1SolidColorBrush* brush) {
    g.rt = target;
    g.solid = brush;
    g.hitCount = 0;
    g.rt->BeginDraw();
    g.rt->Clear(rgb(0x0F1115));

    drawCloseButton();

    switch (g.page) {
    case Page::Welcome: paintWelcomePage(); break;
    case Page::Setup: paintSetupPage(); break;
    case Page::Progress: paintProgressPage(); break;
    case Page::Done: paintDonePage(); break;
    case Page::ConfirmUninstall: paintConfirmUninstallPage(); break;
    }

    // Subtle 1px inner border
    setSolid(0x232732);
    g.rt->DrawRectangle(D2D1::RectF(0.5f, 0.5f, kWindowDipW - 0.5f, kWindowDipH - 0.5f), g.solid, 1.0f);
    g.rt = nullptr;
    g.solid = nullptr;
}

void renderToTargetDc(HDC targetDc) {
    RECT cr = {};
    GetClientRect(g.hwnd, &cr);
    const int w = cr.right - cr.left;
    const int h = cr.bottom - cr.top;
    if (w <= 0 || h <= 0) return;
    if (FAILED(ensureBackbuffer(w, h))) return;

    renderScene(g.dcRt.Get(), g.dcSolid.Get());
    const HRESULT hr = g.dcRt->EndDraw();
    if (hr == D2DERR_RECREATE_TARGET) {
        releaseBackbuffer();
        return;
    }
    BitBlt(targetDc, 0, 0, w, h, g.memDc, 0, 0, SRCCOPY);
    syncPathEditVisibilityAndBounds();
}

void progressCallback(void* ctx, float progress, const wchar_t* status_text) {
    auto* snap = static_cast<ProgressSnapshot*>(ctx);
    EnterCriticalSection(&snap->lock);
    snap->progress = progress;
    if (status_text) {
        wcsncpy(snap->status, status_text, ARRAYSIZE(snap->status) - 1);
        snap->status[ARRAYSIZE(snap->status) - 1] = 0;
    }
    LeaveCriticalSection(&snap->lock);
    PostMessageW(g.hwnd, kMsgProgress, 0, 0);
}

struct WorkerArgs {
    SweepSetupState state;
    wchar_t previousInstallDir[512];
    bool applyOnboardingTheme;
    bool isUninstall;
};

DWORD WINAPI workerThreadProc(LPVOID param) {
    const HRESULT comHr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    auto* args = static_cast<WorkerArgs*>(param);
    wchar_t err[256] = {};
    bool ok = false;
    bool selfDelete = false;

    if (args->isUninstall) {
        ok = sweep::setup::performUninstall(args->state.install_path, progressCallback, &g.worker, &selfDelete, err, ARRAYSIZE(err));
    } else {
        ok = sweep::setup::performInstallOrModify(
            args->state, args->previousInstallDir, args->applyOnboardingTheme,
            progressCallback, &g.worker, err, ARRAYSIZE(err)
        );
    }

    EnterCriticalSection(&g.worker.lock);
    g.worker.running = false;
    g.worker.succeeded = ok;
    g.worker.schedule_self_delete = selfDelete;
    if (ok) g.worker.progress = 1.0f;
    wcsncpy(g.worker.error, err, ARRAYSIZE(g.worker.error) - 1);
    g.worker.error[ARRAYSIZE(g.worker.error) - 1] = 0;
    LeaveCriticalSection(&g.worker.lock);

    free(args);
    if (SUCCEEDED(comHr)) CoUninitialize();
    PostMessageW(g.hwnd, kMsgWorkerDone, 0, 0);
    return 0;
}

void startWorker(bool isUninstall) {
    if (g.workerThread) {
        WaitForSingleObject(g.workerThread, INFINITE);
        CloseHandle(g.workerThread);
        g.workerThread = nullptr;
    }

    g.errorBanner[0] = 0;
    g.sweepLockedWarning = false;

    if (g.page == Page::Setup) readPathFromEdit();
    if (!isUninstall) {
        wchar_t err[256] = {};
        if (!sweep::setup::validateInstallPath(g.setup.install_path, err, ARRAYSIZE(err))) {
            wcsncpy(g.errorBanner, err, ARRAYSIZE(g.errorBanner) - 1);
            InvalidateRect(g.hwnd, nullptr, FALSE);
            return;
        }
        if (sweep::setup::isSweepProcessRunning(g.setup.install_path) ||
            (g.initialInstallPath[0] && _wcsicmp(g.initialInstallPath, g.setup.install_path) != 0 &&
             sweep::setup::isSweepProcessRunning(g.initialInstallPath))) {
            wcsncpy(g.errorBanner, L"Sweep is currently running. Close it before continuing.", ARRAYSIZE(g.errorBanner) - 1);
            g.sweepLockedWarning = true;
            InvalidateRect(g.hwnd, nullptr, FALSE);
            return;
        }
    } else if (sweep::setup::isSweepProcessRunning(g.setup.install_path)) {
        wcsncpy(g.errorBanner, L"Sweep is currently running. Close it before uninstalling.", ARRAYSIZE(g.errorBanner) - 1);
        g.sweepLockedWarning = true;
        InvalidateRect(g.hwnd, nullptr, FALSE);
        return;
    }

    auto* args = static_cast<WorkerArgs*>(calloc(1, sizeof(WorkerArgs)));
    if (!args) return;
    args->state = g.setup;
    wcsncpy(args->previousInstallDir, g.initialInstallPath, ARRAYSIZE(args->previousInstallDir) - 1);
    args->applyOnboardingTheme = g.applyOnboardingTheme;
    args->isUninstall = isUninstall;

    EnterCriticalSection(&g.worker.lock);
    g.worker.running = true;
    g.worker.is_uninstall = isUninstall;
    g.worker.progress = 0.04f;
    g.worker.succeeded = false;
    g.worker.schedule_self_delete = false;
    g.worker.error[0] = 0;
    wcscpy(g.worker.status, isUninstall ? L"Preparing uninstall..." : L"Preparing installation...");
    LeaveCriticalSection(&g.worker.lock);

    g.progressVisual = 0.04f;
    g.page = Page::Progress;
    syncPathEditVisibilityAndBounds();
    requestAnimFrame();
    InvalidateRect(g.hwnd, nullptr, FALSE);

    g.workerThread = CreateThread(nullptr, 0, workerThreadProc, args, 0, nullptr);
}

void handleHit(HitId id) {
    switch (id) {
    case HitId::CloseBtn:
        PostMessageW(g.hwnd, WM_CLOSE, 0, 0);
        break;
    case HitId::ThemeDark:
        g.setup.theme_choice = 0;
        g.applyOnboardingTheme = true;
        InvalidateRect(g.hwnd, nullptr, FALSE);
        break;
    case HitId::ThemeLight:
        g.setup.theme_choice = 1;
        g.applyOnboardingTheme = true;
        InvalidateRect(g.hwnd, nullptr, FALSE);
        break;
    case HitId::WelcomeContinue:
        g.page = Page::Setup;
        writePathToEdit();
        snapAnimations();
        InvalidateRect(g.hwnd, nullptr, FALSE);
        break;
    case HitId::WelcomeQuickInstall:
        g.applyOnboardingTheme = true;
        startWorker(false);
        break;
    case HitId::BrowseFolder: {
        readPathFromEdit();
        wchar_t picked[512] = {};
        if (sweep::setup::browseInstallFolder(g.hwnd, picked, ARRAYSIZE(picked))) {
            wcsncpy(g.setup.install_path, picked, ARRAYSIZE(g.setup.install_path) - 1);
            writePathToEdit();
            g.errorBanner[0] = 0;
            g.sweepLockedWarning = false;
            InvalidateRect(g.hwnd, nullptr, FALSE);
        }
        break;
    }
    case HitId::ToggleStartMenu:
        g.setup.opt_start_menu = !g.setup.opt_start_menu;
        requestAnimFrame();
        InvalidateRect(g.hwnd, nullptr, FALSE);
        break;
    case HitId::ToggleDesktop:
        g.setup.opt_desktop_shortcut = !g.setup.opt_desktop_shortcut;
        requestAnimFrame();
        InvalidateRect(g.hwnd, nullptr, FALSE);
        break;
    case HitId::TogglePath:
        g.setup.opt_add_to_path = !g.setup.opt_add_to_path;
        requestAnimFrame();
        InvalidateRect(g.hwnd, nullptr, FALSE);
        break;
    case HitId::CloseSweepRetry: {
        const bool isUninst = (g.page == Page::ConfirmUninstall);
        const wchar_t* targetDir = g.setup.install_path;
        if (!isUninst) readPathFromEdit();
        sweep::setup::closeRunningSweep(targetDir);
        if (!isUninst && g.initialInstallPath[0] && _wcsicmp(g.initialInstallPath, targetDir) != 0) {
            sweep::setup::closeRunningSweep(g.initialInstallPath);
        }
        startWorker(isUninst);
        break;
    }
    case HitId::PrimaryAction:
        startWorker(false);
        break;
    case HitId::LinkUninstall:
        readPathFromEdit();
        g.errorBanner[0] = 0;
        g.sweepLockedWarning = false;
        g.page = Page::ConfirmUninstall;
        InvalidateRect(g.hwnd, nullptr, FALSE);
        break;
    case HitId::LinkBack:
        readPathFromEdit();
        g.errorBanner[0] = 0;
        g.sweepLockedWarning = false;
        g.page = Page::Welcome;
        InvalidateRect(g.hwnd, nullptr, FALSE);
        break;
    case HitId::DoneLaunch:
        sweep::setup::launchSweepApp(g.setup.install_path);
        PostMessageW(g.hwnd, WM_CLOSE, 0, 0);
        break;
    case HitId::DoneClose:
        PostMessageW(g.hwnd, WM_CLOSE, 0, 0);
        break;
    case HitId::ConfirmRemove:
        startWorker(true);
        break;
    case HitId::ConfirmCancel:
        if (g.launchMode == sweep::setup::LaunchMode::Uninstall) {
            PostMessageW(g.hwnd, WM_CLOSE, 0, 0);
        } else {
            g.errorBanner[0] = 0;
            g.sweepLockedWarning = false;
            g.page = Page::Setup;
            InvalidateRect(g.hwnd, nullptr, FALSE);
        }
        break;
    case HitId::None:
        break;
    }
}

LRESULT CALLBACK editSubclassProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    if (msg == WM_SETFOCUS || msg == WM_KILLFOCUS) {
        g.editFocused = (msg == WM_SETFOCUS);
        InvalidateRect(g.hwnd, nullptr, FALSE);
    } else if (msg == WM_KEYDOWN && wp == VK_RETURN) {
        handleHit(HitId::PrimaryAction);
        return 0;
    } else if (msg == WM_KEYDOWN && wp == VK_ESCAPE) {
        handleHit(HitId::LinkBack);
        return 0;
    } else if (msg == WM_KEYDOWN && wp == 'A' && (GetKeyState(VK_CONTROL) & 0x8000) != 0) {
        SendMessageW(hwnd, EM_SETSEL, 0, -1);
        return 0;
    }
    return DefSubclassProc(hwnd, msg, wp, lp);
}

LRESULT CALLBACK setupWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    const float scale = g.dpi / 96.0f;

    switch (msg) {
    case WM_CREATE: {
        g.hwnd = hwnd;
        g.dpi = static_cast<float>(GetDpiForWindow(hwnd));
        if (g.dpi <= 0.0f) g.dpi = 96.0f;
        applyWindowDwm(hwnd);
        rebuildEditResources();

        g.pathEdit = CreateWindowExW(
            0, L"EDIT", g.setup.install_path,
            WS_CHILD | WS_TABSTOP | ES_AUTOHSCROLL,
            0, 0, 100, 24, hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kPathEditId)),
            GetModuleHandleW(nullptr), nullptr
        );
        if (g.pathEdit) {
            if (g.editFont) SendMessageW(g.pathEdit, WM_SETFONT, reinterpret_cast<WPARAM>(g.editFont), FALSE);
            SetWindowSubclass(g.pathEdit, editSubclassProc, 1, 0);
        }
        return 0;
    }
    case WM_DPICHANGED: {
        g.dpi = static_cast<float>(HIWORD(wp));
        if (g.dpi <= 0.0f) g.dpi = 96.0f;
        const RECT* suggested = reinterpret_cast<const RECT*>(lp);
        SetWindowPos(hwnd, nullptr, suggested->left, suggested->top,
                     suggested->right - suggested->left, suggested->bottom - suggested->top,
                     SWP_NOZORDER | SWP_NOACTIVATE);
        rebuildEditResources();
        InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    }
    case WM_SIZE:
        InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    case WM_ERASEBKGND:
        return 1;
    case WM_CTLCOLOREDIT: {
        HDC dc = reinterpret_cast<HDC>(wp);
        SetTextColor(dc, RGB(0xEE, 0xF0, 0xF6));
        SetBkColor(dc, RGB(0x14, 0x16, 0x1D));
        return reinterpret_cast<LRESULT>(g.editBgBrush);
    }
    case WM_NCHITTEST: {
        POINT pt = { static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp)) };
        ScreenToClient(hwnd, &pt);
        const float dx = static_cast<float>(pt.x) / scale;
        const float dy = static_cast<float>(pt.y) / scale;
        if (g.page == Page::Setup && pointInRect(dx, dy, g.pathBoxRect)) return HTCLIENT;
        if (hitTest(dx, dy) != HitId::None) return HTCLIENT;
        return HTCAPTION;
    }
    case WM_SETCURSOR:
        if (LOWORD(lp) == HTCLIENT) {
            SetCursor(g.hovered != HitId::None ? g.handCursor : g.arrowCursor);
            return TRUE;
        }
        break;
    case WM_MOUSEMOVE: {
        const float dx = static_cast<float>(static_cast<short>(LOWORD(lp))) / scale;
        const float dy = static_cast<float>(static_cast<short>(HIWORD(lp))) / scale;
        const HitId hit = hitTest(dx, dy);
        if (hit != g.hovered) {
            g.hovered = hit;
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        TRACKMOUSEEVENT tme = { sizeof(tme), TME_LEAVE, hwnd, 0 };
        TrackMouseEvent(&tme);
        return 0;
    }
    case WM_MOUSELEAVE:
        if (g.hovered != HitId::None || g.pressed != HitId::None) {
            g.hovered = HitId::None;
            g.pressed = HitId::None;
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        return 0;
    case WM_LBUTTONDOWN: {
        const float dx = static_cast<float>(static_cast<short>(LOWORD(lp))) / scale;
        const float dy = static_cast<float>(static_cast<short>(HIWORD(lp))) / scale;
        g.pressed = hitTest(dx, dy);
        if (g.pressed != HitId::None) {
            SetCapture(hwnd);
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        return 0;
    }
    case WM_LBUTTONUP: {
        const float dx = static_cast<float>(static_cast<short>(LOWORD(lp))) / scale;
        const float dy = static_cast<float>(static_cast<short>(HIWORD(lp))) / scale;
        const HitId releaseHit = hitTest(dx, dy);
        const HitId active = g.pressed;
        g.pressed = HitId::None;
        if (GetCapture() == hwnd) ReleaseCapture();
        InvalidateRect(hwnd, nullptr, FALSE);
        if (active != HitId::None && active == releaseHit) {
            handleHit(active);
        }
        return 0;
    }
    case WM_KEYDOWN:
        if (wp == VK_ESCAPE) {
            if (g.page == Page::Setup) handleHit(HitId::LinkBack);
            else if (g.page == Page::ConfirmUninstall) handleHit(HitId::ConfirmCancel);
            else if (g.page != Page::Progress) PostMessageW(hwnd, WM_CLOSE, 0, 0);
            return 0;
        }
        if (wp == VK_RETURN) {
            if (g.page == Page::Welcome) handleHit(HitId::WelcomeContinue);
            else if (g.page == Page::Setup) handleHit(HitId::PrimaryAction);
            else if (g.page == Page::Done) handleHit(g.uninstallComplete ? HitId::DoneClose : HitId::DoneLaunch);
            return 0;
        }
        break;
    case WM_TIMER:
        if (wp == kAnimTimerId) {
            if (stepAnimations()) {
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            return 0;
        }
        break;
    case kMsgProgress:
        requestAnimFrame();
        InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    case kMsgWorkerDone: {
        EnterCriticalSection(&g.worker.lock);
        const bool ok = g.worker.succeeded;
        const bool uninst = g.worker.is_uninstall;
        const bool selfDel = g.worker.schedule_self_delete;
        wchar_t err[256] = {};
        wcsncpy(err, g.worker.error, ARRAYSIZE(err) - 1);
        LeaveCriticalSection(&g.worker.lock);

        if (ok) {
            g.uninstallComplete = uninst;
            g.worker.should_close_after_done = selfDel;
            if (!uninst) {
                g.setup.is_installed = true;
                wcsncpy(g.setup.installed_version, g.setup.current_version, ARRAYSIZE(g.setup.installed_version) - 1);
                wcsncpy(g.initialInstallPath, g.setup.install_path, ARRAYSIZE(g.initialInstallPath) - 1);
            } else {
                g.setup.is_installed = false;
                wcscpy(g.setup.installed_version, L"Not installed");
            }
            g.page = Page::Done;
        } else {
            wcsncpy(g.errorBanner, err, ARRAYSIZE(g.errorBanner) - 1);
            g.sweepLockedWarning = wcsstr(err, L"running") != nullptr;
            g.page = uninst ? Page::ConfirmUninstall : Page::Setup;
        }
        stopAnimIfSettled();
        InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    }
    case WM_PAINT: {
        PAINTSTRUCT ps = {};
        HDC dc = BeginPaint(hwnd, &ps);
        renderToTargetDc(dc);
        EndPaint(hwnd, &ps);
        return 0;
    }
    case WM_PRINTCLIENT:
        if (wp) {
            renderToTargetDc(reinterpret_cast<HDC>(wp));
            return 0;
        }
        break;
    case WM_CLOSE:
        if (g.worker.running) return 0;
        DestroyWindow(hwnd);
        return 0;
    case WM_DESTROY:
        stopAnimIfSettled();
        if (g.workerThread) {
            WaitForSingleObject(g.workerThread, INFINITE);
            CloseHandle(g.workerThread);
            g.workerThread = nullptr;
        }
        if (g.worker.should_close_after_done) {
            sweep::setup::scheduleSelfDelete(g.setup.install_path);
        }
        releaseBackbuffer();
        if (g.editFont) { DeleteObject(g.editFont); g.editFont = nullptr; }
        if (g.editBgBrush) { DeleteObject(g.editBgBrush); g.editBgBrush = nullptr; }
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

} // namespace

extern "C" int sweep_setup_run(void) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    InitializeCriticalSection(&g.worker.lock);

    g.launchMode = sweep::setup::parseLaunchMode();
    g.smokeTest = (g.launchMode == sweep::setup::LaunchMode::SmokeTest);
    g.arrowCursor = LoadCursorW(nullptr, IDC_ARROW);
    g.handCursor = LoadCursorW(nullptr, IDC_HAND);

    if (FAILED(createIndependentResources())) {
        DeleteCriticalSection(&g.worker.lock);
        CoUninitialize();
        return 1;
    }

    sweep::setup::loadInitialState(g.setup);
    wcsncpy(g.initialInstallPath, g.setup.install_path, ARRAYSIZE(g.initialInstallPath) - 1);
    g.existingConfigFound = sweep::setup::userConfigExists();
    g.applyOnboardingTheme = !g.setup.is_installed && !g.existingConfigFound;
    snapAnimations();

    if (g.launchMode == sweep::setup::LaunchMode::Uninstall && g.setup.is_installed) {
        g.page = Page::ConfirmUninstall;
    } else if (g.launchMode == sweep::setup::LaunchMode::Modify || g.setup.is_installed) {
        g.page = Page::Setup;
    } else {
        g.page = Page::Welcome;
    }

    const HINSTANCE inst = GetModuleHandleW(nullptr);
    HICON appIcon = LoadIconW(inst, MAKEINTRESOURCEW(1));
    if (!appIcon) appIcon = LoadIconW(nullptr, IDI_APPLICATION);

    WNDCLASSEXW wc = {};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = setupWndProc;
    wc.hInstance = inst;
    wc.lpszClassName = L"SweepSetupWindow";
    wc.hCursor = g.arrowCursor;
    wc.hIcon = appIcon;
    wc.hIconSm = appIcon;
    RegisterClassExW(&wc);

    // Center on primary monitor work area at system DPI.
    const HDC screenDc = GetDC(nullptr);
    const float sysDpi = screenDc ? static_cast<float>(GetDeviceCaps(screenDc, LOGPIXELSX)) : 96.0f;
    if (screenDc) ReleaseDC(nullptr, screenDc);
    const float initScale = sysDpi / 96.0f;
    const int winW = static_cast<int>(kWindowDipW * initScale + 0.5f);
    const int winH = static_cast<int>(kWindowDipH * initScale + 0.5f);

    RECT work = {};
    SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
    const int x = work.left + ((work.right - work.left) - winW) / 2;
    const int y = work.top + ((work.bottom - work.top) - winH) / 2;

    HWND hwnd = CreateWindowExW(
        0, L"SweepSetupWindow", L"Sweep Setup",
        WS_POPUP | WS_MINIMIZEBOX | WS_SYSMENU | WS_CLIPCHILDREN,
        x, y, winW, winH, nullptr, nullptr, inst, nullptr
    );
    if (!hwnd) {
        DeleteCriticalSection(&g.worker.lock);
        CoUninitialize();
        return static_cast<int>(GetLastError());
    }

    if (g.smokeTest) {
        HDC dc = GetDC(hwnd);
        g.page = Page::Welcome;
        renderToTargetDc(dc);
        g.page = Page::Setup;
        renderToTargetDc(dc);
        g.page = Page::Done;
        renderToTargetDc(dc);
        if (dc) ReleaseDC(hwnd, dc);
        DestroyWindow(hwnd);
        DeleteCriticalSection(&g.worker.lock);
        CoUninitialize();
        return 0;
    }

    ShowWindow(hwnd, SW_SHOW);
    UpdateWindow(hwnd);

    MSG msg = {};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        if (IsDialogMessageW(hwnd, &msg)) continue;
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    DeleteCriticalSection(&g.worker.lock);
    CoUninitialize();
    return static_cast<int>(msg.wParam);
}
