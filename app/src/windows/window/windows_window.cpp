#include "sweep_platform.h"
#include "windows_renderer.h"
#include "windows_dialog.h"
#include "windows_pty.h"
#include <windows.h>
#include <windowsx.h>
#include <dwmapi.h>
#include <shellapi.h>
#include <uxtheme.h>
#include <stdio.h>
#include <math.h>

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif
#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
#ifndef DWMWA_BORDER_COLOR
#define DWMWA_BORDER_COLOR 34
#endif
#ifndef DWMWA_CAPTION_COLOR
#define DWMWA_CAPTION_COLOR 35
#endif
#ifndef DWMWA_COLOR_NONE
#define DWMWA_COLOR_NONE 0xFFFFFFFEu
#endif
#ifndef DWMWA_SYSTEMBACKDROP_TYPE
#define DWMWA_SYSTEMBACKDROP_TYPE 38
#endif
#ifndef DWMSBT_NONE
#define DWMSBT_NONE 1
#endif
#ifndef DWMSBT_MAINWINDOW
#define DWMSBT_MAINWINDOW 2
#endif
#ifndef DWMSBT_TRANSIENTWINDOW
#define DWMSBT_TRANSIENTWINDOW 3
#endif
#ifndef DWMSBT_TABBEDWINDOW
#define DWMSBT_TABBEDWINDOW 4
#endif
#ifndef DWMWCP_ROUND
#define DWMWCP_ROUND 2
#endif

bool sweep_lsp_drain_output_internal(const SweepWindowCallbacks& callbacks);
void sweep_lsp_detach_window_internal(HWND hwnd);
HANDLE sweep_start_directory_watch_internal(HWND window, UINT message, WPARAM generation,
                                            const uint8_t* path, size_t len, SweepWorkspacePathFilter filter,
                                            SweepFileNameMask name_mask);

namespace {

constexpr UINT_PTR kTickTimerId = 1;
constexpr UINT_PTR kCursorTimerId = 2;
constexpr UINT_PTR kToastTimerId = 3;
constexpr UINT_PTR kLspWakeTimerId = 4;
constexpr UINT_PTR kLspOutputTimerId = 5;
constexpr UINT_PTR kGraphicsStartupTimerId = 6;
constexpr UINT_PTR kSessionWakeTimerId = 7;
constexpr UINT kLspOutputMessage = WM_APP + 3;
constexpr UINT kFormatterDoneMessage = WM_APP + 4;
constexpr UINT kWorkspaceChangedMessage = WM_APP + 6;
constexpr UINT kWorkspaceIndexDoneMessage = WM_APP + 7;
constexpr UINT kWorkspaceTrustPromptMessage = WM_APP + 8;
constexpr UINT kOpenFilesChangedMessage = WM_APP + 9;
constexpr UINT kFileReloadDoneMessage = WM_APP + 10;
constexpr UINT kProjectSearchDoneMessage = WM_APP + 11;
constexpr UINT_PTR kWorkspaceIndexTimerId = 8;

HWND mainHwnd = nullptr;
HANDLE gWorkspaceWatchStop = nullptr;
WPARAM gWorkspaceWatchGeneration = 0;
SweepWindowCallbacks gCallbacks = {};
WindowsRenderer gRenderer;
SweepChromePalette gPalette = {
    0x17181F, 0x1A1B24, 0x15161C, 0x3A3B46, 0x17181F, 0x1B1C25,
    0x272834, 0xB1A4E3, 0x22232D, 0xE3E1EB, 0x9C9AAA, 0xB1A4E3, true
};

float gDpi = 96.0f;
float gClientW = 1280.0f;
float gClientH = 800.0f;
float gEditorCellW = 8.0f, gEditorCellH = 19.0f;
float gTermCellW = 8.0f, gTermCellH = 18.0f;
float gTitlebarHeight = 42.0f;
float gCaptionLeftDragEndX = 0.0f;
float gCaptionReserved = 138.0f;
float gCaptionDragStartX = 280.0f;
uint32_t gRequestedBackdropMode = SWEEP_BACKDROP_MICA_ALT;
uint32_t gActiveBackdropMode = SWEEP_BACKDROP_OFF;
bool gBackdropActive = false;
bool gAnimScheduled = false;
bool gAnimTimerArmed = false;
bool gInRenderFrame = false;
bool gInvalidatePosted = false;
ULONGLONG gLspWakeDeadline = 0;
bool gLspOutputDispatching = false;
bool gSmokeTestMode = false;
bool gKeyDownHandled = false;
uint16_t gPendingSurrogate = 0;
int gHoveredCaptionBtn = -1; // 0=min, 1=max, 2=close
int gPressedCaptionBtn = -1;
float gCaptionHoverT[3] = { 0.0f, 0.0f, 0.0f };
double gCaptionLastTickMs = 0.0;
bool gClientPointerDown = false;
bool gTrackingLeave = false;
bool gWindowActive = true;
bool gHideMouseWhileTyping = true;
bool gMouseHiddenForTyping = false;
POINT gLastMouseScreenPt = { -32768, -32768 };
bool gStartupComplete = false;
bool gCloseAfterStartup = false;
bool gAnimationsEnabled = true;
uint32_t gActiveCursorKind = SWEEP_CURSOR_ARROW;
HCURSOR gCursors[5] = {};
wchar_t gConfiguredFontFamily[128] = L"Cascadia Code";
float gConfiguredEdSize = 14.0f;
float gConfiguredTermSize = 13.0f;

struct ToastState {
    bool visible = false;
    uint32_t kind = SWEEP_NOTICE_INFO;
    uint8_t title[128] = {};
    size_t titleLen = 0;
    uint8_t msg[256] = {};
    size_t msgLen = 0;
    double createdAt = 0.0;
    double expiresAt = 0.0;
} gToast;

float easeOutStrong(float t) {
    if (t <= 0.0f) return 0.0f;
    if (t >= 1.0f) return 1.0f;
    const float inv = 1.0f - t;
    return 1.0f - inv * inv * inv * inv;
}

void refreshAnimationsEnabled() {
    BOOL enabled = TRUE;
    SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &enabled, 0);
    gAnimationsEnabled = enabled != FALSE;
}

void initCachedCursors() {
    gCursors[SWEEP_CURSOR_ARROW] = LoadCursorW(nullptr, IDC_ARROW);
    gCursors[SWEEP_CURSOR_IBEAM] = LoadCursorW(nullptr, IDC_IBEAM);
    gCursors[SWEEP_CURSOR_HAND] = LoadCursorW(nullptr, IDC_HAND);
    gCursors[SWEEP_CURSOR_SIZE_WE] = LoadCursorW(nullptr, IDC_SIZEWE);
    gCursors[SWEEP_CURSOR_SIZE_NS] = LoadCursorW(nullptr, IDC_SIZENS);
}

uint32_t currentMods() {
    uint32_t m = 0;
    if (GetKeyState(VK_SHIFT) < 0) m |= SWEEP_MOD_SHIFT;
    if (GetKeyState(VK_CONTROL) < 0) m |= SWEEP_MOD_CTRL;
    if (GetKeyState(VK_MENU) < 0) m |= SWEEP_MOD_ALT;
    return m;
}

uint32_t captionButtonWidthDip() { return 46; }

int hitCaptionButton(float x, float y) {
    if (y < 0.0f || y >= gTitlebarHeight) return -1;
    const float totalW = static_cast<float>(captionButtonWidthDip() * 3);
    if (x < gClientW - totalW || x >= gClientW) return -1;
    const int idx = static_cast<int>((x - (gClientW - totalW)) / static_cast<float>(captionButtonWidthDip()));
    return (idx >= 0 && idx < 3) ? idx : -1;
}

uint32_t blendRgb(uint32_t a, uint32_t b, float t) {
    if (t <= 0.0f) return a;
    if (t >= 1.0f) return b;
    const float ar = static_cast<float>((a >> 16) & 255u);
    const float ag = static_cast<float>((a >> 8) & 255u);
    const float ab = static_cast<float>(a & 255u);
    const float br = static_cast<float>((b >> 16) & 255u);
    const float bg = static_cast<float>((b >> 8) & 255u);
    const float bb = static_cast<float>(b & 255u);
    const uint32_t r = static_cast<uint32_t>(ar + (br - ar) * t + 0.5f);
    const uint32_t g = static_cast<uint32_t>(ag + (bg - ag) * t + 0.5f);
    const uint32_t bl = static_cast<uint32_t>(ab + (bb - ab) * t + 0.5f);
    return (r << 16) | (g << 8) | bl;
}

void drawCaptionGlyph(IDWriteTextFormat* iconFont, float bx, float bw, float bh, const char* utf8, uint32_t rgb, uint8_t alpha) {
    const size_t len = strlen(utf8);
    if (auto* canvas = gRenderer.canvas()) {
        canvas->text(gRenderer.fonts, iconFont, bx, 0.0f, bw, bh, reinterpret_cast<const uint8_t*>(utf8), len, true, false, rgb, alpha);
    } else {
        gRenderer.ui.drawText(gRenderer.fonts, iconFont, bx, 0.0f, bw, bh, reinterpret_cast<const uint8_t*>(utf8), len, 0x110u, false, rgb, alpha);
    }
}

void drawCaptionButtons() {
    const float bw = static_cast<float>(captionButtonWidthDip());
    const float bh = gTitlebarHeight;
    const float startX = gClientW - bw * 3.0f;
    const uint8_t idleAlpha = gWindowActive ? 235 : 115;

    const double now = sweep_time_ms();
    const float dtMs = gCaptionLastTickMs > 0.0 ? fminf(50.0f, fmaxf(0.0f, static_cast<float>(now - gCaptionLastTickMs))) : 16.0f;
    gCaptionLastTickMs = now;
    bool animating = false;
    for (int i = 0; i < 3; ++i) {
        const float target = (gHoveredCaptionBtn == i || gPressedCaptionBtn == i) ? 1.0f : 0.0f;
        if (!gAnimationsEnabled) {
            gCaptionHoverT[i] = target;
        } else if (gCaptionHoverT[i] != target) {
            const float step = dtMs / 85.0f;
            if (gCaptionHoverT[i] < target) gCaptionHoverT[i] = fminf(target, gCaptionHoverT[i] + step);
            else gCaptionHoverT[i] = fmaxf(target, gCaptionHoverT[i] - step);
            if (gCaptionHoverT[i] != target) animating = true;
        }
    }
    if (animating) sweep_window_request_animation_frame();

    IDWriteTextFormat* iconFont = gRenderer.fonts.captionIconFont();
    const bool zoomed = IsZoomed(mainHwnd) != FALSE;

    for (int i = 0; i < 3; ++i) {
        const float bx = startX + i * bw;
        const bool isClose = (i == 2);
        const bool pressed = (gPressedCaptionBtn == i);
        const float hoverT = gCaptionHoverT[i];
        if (hoverT > 0.005f) {
            if (isClose) {
                const uint32_t bg = pressed ? 0xB12618u : 0xC42B1Cu;
                sweep_draw_rect(bx, 0.0f, bw, bh, bg, static_cast<uint8_t>(255.0f * hoverT + 0.5f));
            } else if (gBackdropActive) {
                // Translucent Fluent hover veil lets Windows 11 Mica Alt show through caption controls.
                const uint32_t veil = gPalette.is_dark ? 0xFFFFFFu : 0x000000u;
                const float maxA = gPalette.is_dark ? (pressed ? 34.0f : 22.0f) : (pressed ? 24.0f : 14.0f);
                sweep_draw_rect(bx, 0.0f, bw, bh, veil, static_cast<uint8_t>(maxA * hoverT + 0.5f));
            } else {
                const uint32_t bg = pressed ? gPalette.active_tab_bg : gPalette.inactive_tab_hover_bg;
                sweep_draw_rect(bx, 0.0f, bw, bh, bg, static_cast<uint8_t>(255.0f * hoverT + 0.5f));
            }
        }
        const uint32_t iconColor = isClose ? blendRgb(gPalette.text_primary, 0xFFFFFFu, hoverT) : gPalette.text_primary;
        const uint8_t iconAlpha = isClose
            ? static_cast<uint8_t>(idleAlpha + (255.0f - idleAlpha) * hoverT + 0.5f)
            : (hoverT > 0.005f ? static_cast<uint8_t>(idleAlpha + (255.0f - idleAlpha) * hoverT + 0.5f) : idleAlpha);

        if (iconFont) {
            // Segoe Fluent Icons (Win11) / Segoe MDL2 Assets (Win10): E921 Min, E922 Max, E923 Restore, E8BB Close.
            const char* glyph = (i == 0) ? "\xEE\xA4\xA1"
                              : (i == 1) ? (zoomed ? "\xEE\xA4\xA3" : "\xEE\xA4\xA2")
                                         : "\xEE\xA2\xBB";
            drawCaptionGlyph(iconFont, bx, bw, bh, glyph, iconColor, iconAlpha);
        } else {
            const float cx = bx + bw * 0.5f;
            const float cy = bh * 0.5f;
            if (i == 0) {
                sweep_draw_line(cx - 5.0f, cy, cx + 5.0f, cy, 1.0f, false, iconColor, iconAlpha);
            } else if (i == 1) {
                if (zoomed) {
                    const uint8_t backAlpha = gWindowActive ? 210 : 110;
                    sweep_draw_rounded_rect(cx - 3.5f, cy - 5.0f, 8.5f, 8.5f, 1.0f, 1.0f, iconColor, backAlpha);
                    sweep_draw_rounded_rect(cx - 5.0f, cy - 3.5f, 8.5f, 8.5f, 1.0f, 1.0f, iconColor, iconAlpha);
                } else {
                    sweep_draw_rounded_rect(cx - 4.5f, cy - 4.5f, 9.0f, 9.0f, 1.0f, 1.0f, iconColor, iconAlpha);
                }
            } else {
                sweep_draw_line(cx - 4.5f, cy - 4.5f, cx + 4.5f, cy + 4.5f, 1.1f, true, iconColor, iconAlpha);
                sweep_draw_line(cx + 4.5f, cy - 4.5f, cx - 4.5f, cy + 4.5f, 1.1f, true, iconColor, iconAlpha);
            }
        }
    }
}

void drawToastOverlay() {
    if (!gToast.visible) return;
    const double now = sweep_time_ms();
    if (now >= gToast.expiresAt) {
        gToast.visible = false;
        return;
    }

    float animAlpha = 1.0f;
    float yOffset = 0.0f;
    float cardScale = 1.0f;
    const bool animEnabled = gAnimationsEnabled;
    if (animEnabled) {
        const float enterT = static_cast<float>((now - gToast.createdAt) / 220.0);
        const float remain = static_cast<float>(gToast.expiresAt - now);
        if (enterT < 1.0f) {
            const float e = easeOutStrong(enterT);
            animAlpha = e;
            yOffset = (1.0f - e) * 12.0f;
            cardScale = 0.96f + 0.04f * e;
            sweep_window_request_animation_frame();
        } else if (remain < 160.0f) {
            const float exitE = easeOutStrong(remain / 160.0f);
            animAlpha = exitE;
            yOffset = (1.0f - exitE) * 8.0f;
            cardScale = 0.97f + 0.03f * exitE;
            sweep_window_request_animation_frame();
        }
    }

    const float baseW = 310.0f;
    const float baseH = gToast.msgLen > 0 ? 58.0f : 40.0f;
    const float baseX = gClientW - baseW - 14.0f;
    const float baseY = gClientH - baseH - 14.0f + yOffset;
    const float cx = baseX + baseW * 0.5f;
    const float cy = baseY + baseH * 0.5f;
    const float w = baseW * cardScale;
    const float h = baseH * cardScale;
    const float x = cx - w * 0.5f;
    const float y = cy - h * 0.5f;

    const uint8_t bgA = static_cast<uint8_t>(244.0f * animAlpha);
    const uint8_t fgA = static_cast<uint8_t>(255.0f * animAlpha);
    const uint32_t kindColor = (gToast.kind == SWEEP_NOTICE_SUCCESS) ? 0x5FB878u :
                               (gToast.kind == SWEEP_NOTICE_WARNING) ? 0xDDB15Bu :
                               (gToast.kind == SWEEP_NOTICE_ERROR) ? 0xE06C75u : gPalette.text_muted;
    sweep_draw_rounded_rect(x - 3.0f, y - 2.0f, w + 6.0f, h + 6.0f, 11.0f, 0.0f, 0x000000u, static_cast<uint8_t>(28.0f * animAlpha));
    sweep_draw_rounded_rect(x - 1.5f, y - 0.5f, w + 3.0f, h + 2.5f, 9.5f, 0.0f, 0x000000u, static_cast<uint8_t>(48.0f * animAlpha));
    sweep_draw_rounded_rect(x, y, w, h, 8.0f, 0.0f, gPalette.titlebar_bg, bgA);
    sweep_draw_rounded_rect(x, y, w, h, 8.0f, 1.0f, gPalette.border, static_cast<uint8_t>(200.0f * animAlpha));
    sweep_draw_rounded_rect(x + 12.0f, y + 14.0f, 6.0f, 6.0f, 3.0f, 0.0f, kindColor, fgA);
    if (gToast.titleLen > 0) {
        sweep_draw_text_ui(x + 26.0f, y + 8.0f, baseW - 38.0f, 18.0f, gToast.title, gToast.titleLen, 1, gPalette.text_primary, fgA);
    }
    if (gToast.msgLen > 0) {
        sweep_draw_text_ui(x + 26.0f, y + 28.0f, baseW - 38.0f, 20.0f, gToast.msg, gToast.msgLen, 4, gPalette.text_muted, fgA);
    }
}

void suppressNativeNonClientCaption(HWND hwnd) {
    WTA_OPTIONS options = {
        WTNCA_NODRAWCAPTION | WTNCA_NODRAWICON | WTNCA_NOSYSMENU | WTNCA_NOMIRRORHELP,
        WTNCA_NODRAWCAPTION | WTNCA_NODRAWICON | WTNCA_NOSYSMENU | WTNCA_NOMIRRORHELP,
    };
    SetWindowThemeAttribute(hwnd, WTA_NONCLIENT, &options, sizeof(options));
    GetSystemMenu(hwnd, FALSE);
    if (!gSmokeTestMode) {
        const LONG_PTR style = GetWindowLongPtrW(hwnd, GWL_STYLE);
        if (style & WS_SYSMENU) {
            SetWindowLongPtrW(hwnd, GWL_STYLE, style & ~static_cast<LONG_PTR>(WS_SYSMENU));
            SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                         SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
        }
    }
}

void showWindowSystemMenu(HWND hwnd, int x, int y) {
    HMENU menu = GetSystemMenu(hwnd, FALSE);
    if (!menu) return;
    const bool zoomed = IsZoomed(hwnd) != FALSE;
    EnableMenuItem(menu, SC_RESTORE, MF_BYCOMMAND | (zoomed ? MF_ENABLED : MF_GRAYED));
    EnableMenuItem(menu, SC_MOVE, MF_BYCOMMAND | (zoomed ? MF_GRAYED : MF_ENABLED));
    EnableMenuItem(menu, SC_SIZE, MF_BYCOMMAND | (zoomed ? MF_GRAYED : MF_ENABLED));
    EnableMenuItem(menu, SC_MINIMIZE, MF_BYCOMMAND | MF_ENABLED);
    EnableMenuItem(menu, SC_MAXIMIZE, MF_BYCOMMAND | (zoomed ? MF_GRAYED : MF_ENABLED));
    EnableMenuItem(menu, SC_CLOSE, MF_BYCOMMAND | MF_ENABLED);
    SetMenuDefaultItem(menu, zoomed ? SC_RESTORE : SC_MAXIMIZE, FALSE);
    const int cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, x, y, 0, hwnd, nullptr);
    if (cmd) SendMessageW(hwnd, WM_SYSCOMMAND, static_cast<WPARAM>(cmd), 0);
}

void clearWindowRedirectionBitmap(HWND hwnd) {
    if (!IsWindow(hwnd)) return;
    HDC hdc = GetDC(hwnd);
    if (!hdc) return;
    RECT rc = {};
    if (GetClientRect(hwnd, &rc) && rc.right > rc.left && rc.bottom > rc.top) {
        // Zeroing the GDI redirection surface clears stale StartupCanvas pixels so they do not bleed through Mica.
        PatBlt(hdc, 0, 0, rc.right, rc.bottom, BLACKNESS);
    }
    ReleaseDC(hwnd, hdc);
}

void applyDwmWindowFrame(HWND hwnd) {
    if (!IsWindow(hwnd)) return;
    suppressNativeNonClientCaption(hwnd);
    BOOL dark = gPalette.is_dark ? TRUE : FALSE;
    DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof(dark));
    DWORD corner = DWMWCP_ROUND;
    DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner, sizeof(corner));
    COLORREF border = RGB((gPalette.border >> 16) & 255u, (gPalette.border >> 8) & 255u, gPalette.border & 255u);
    DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &border, sizeof(border));
    const bool canCompose = !gSmokeTestMode && gRenderer.compositionVisible();
    uint32_t activeMode = SWEEP_BACKDROP_OFF;
    if (canCompose && gRequestedBackdropMode != SWEEP_BACKDROP_OFF) {
        DWORD backdrop = DWMSBT_MAINWINDOW;
        if (gRequestedBackdropMode == SWEEP_BACKDROP_ACRYLIC) {
            backdrop = DWMSBT_TRANSIENTWINDOW;
            if (SUCCEEDED(DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &backdrop, sizeof(backdrop)))) {
                activeMode = SWEEP_BACKDROP_ACRYLIC;
            }
        }
        if (activeMode == SWEEP_BACKDROP_OFF &&
            (gRequestedBackdropMode == SWEEP_BACKDROP_MICA_ALT || gRequestedBackdropMode == SWEEP_BACKDROP_ACRYLIC)) {
            backdrop = DWMSBT_TABBEDWINDOW;
            if (SUCCEEDED(DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &backdrop, sizeof(backdrop)))) {
                activeMode = SWEEP_BACKDROP_MICA_ALT;
            }
        }
        if (activeMode == SWEEP_BACKDROP_OFF) {
            backdrop = DWMSBT_MAINWINDOW;
            if (SUCCEEDED(DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &backdrop, sizeof(backdrop)))) {
                activeMode = SWEEP_BACKDROP_MICA;
            }
        }
    } else if (!gSmokeTestMode) {
        DWORD noneBackdrop = DWMSBT_NONE;
        DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &noneBackdrop, sizeof(noneBackdrop));
    }
    const uint32_t prevActiveMode = gActiveBackdropMode;
    gActiveBackdropMode = activeMode;
    gBackdropActive = gActiveBackdropMode != SWEEP_BACKDROP_OFF;
    if (gBackdropActive) {
        clearWindowRedirectionBitmap(hwnd);
        COLORREF none = DWMWA_COLOR_NONE;
        DwmSetWindowAttribute(hwnd, DWMWA_CAPTION_COLOR, &none, sizeof(none));
        MARGINS m = { 0, 0, 0, 0x7fff };
        DwmExtendFrameIntoClientArea(hwnd, &m);
    } else {
        COLORREF caption = RGB((gPalette.titlebar_bg >> 16) & 255u, (gPalette.titlebar_bg >> 8) & 255u, gPalette.titlebar_bg & 255u);
        DwmSetWindowAttribute(hwnd, DWMWA_CAPTION_COLOR, &caption, sizeof(caption));
        MARGINS m = { 0, 0, 0, 1 };
        DwmExtendFrameIntoClientArea(hwnd, &m);
    }
    if (prevActiveMode != gActiveBackdropMode) sweep_window_invalidate();
}

void updateCursorShape() {
    if (gMouseHiddenForTyping) {
        SetCursor(nullptr);
        return;
    }
    const uint32_t kind = gActiveCursorKind < ARRAYSIZE(gCursors) ? gActiveCursorKind : SWEEP_CURSOR_ARROW;
    SetCursor(gCursors[kind] ? gCursors[kind] : LoadCursorW(nullptr, IDC_ARROW));
}

void loadWindowSize(LONG& width, LONG& height, int& showCmd) {
    WINDOWPLACEMENT wp = {};
    DWORD bytes = sizeof(wp);
    if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Sweep", L"WindowPlacement",
                     RRF_RT_REG_BINARY, nullptr, &wp, &bytes) != ERROR_SUCCESS ||
        bytes != sizeof(wp) || wp.length != sizeof(WINDOWPLACEMENT)) {
        return;
    }
    const RECT& rc = wp.rcNormalPosition;
    const LONG w = rc.right - rc.left;
    const LONG h = rc.bottom - rc.top;
    if (w < 640 || h < 400 || w > 16384 || h > 16384) return;

    width = w;
    height = h;
    showCmd = (wp.showCmd == SW_SHOWMAXIMIZED || (wp.flags & WPF_RESTORETOMAXIMIZED)) ? SW_SHOWMAXIMIZED : SW_SHOW;
}

void saveWindowPlacement(HWND hwnd) {
    if (gSmokeTestMode || !IsWindow(hwnd)) return;
    WINDOWPLACEMENT wp = {};
    wp.length = sizeof(wp);
    if (!GetWindowPlacement(hwnd, &wp)) return;
    if (wp.showCmd == SW_SHOWMINIMIZED) {
        wp.showCmd = (wp.flags & WPF_RESTORETOMAXIMIZED) ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL;
    }
    RegSetKeyValueW(HKEY_CURRENT_USER, L"Software\\Sweep", L"WindowPlacement",
                    REG_BINARY, &wp, sizeof(wp));
}

void armAnimationTimer() {
    // SetTimer would restart the countdown on every input event.
    if (!gAnimTimerArmed) gAnimTimerArmed = SetTimer(mainHwnd, kTickTimerId, 16, nullptr) != 0;
}

void cancelAnimationTimer(HWND hwnd) {
    if (gAnimTimerArmed) {
        KillTimer(hwnd, kTickTimerId);
        gAnimTimerArmed = false;
    }
}

void renderCurrentFrame() {
    if (!gRenderer.ready()) return;
    gInvalidatePosted = false;
    cancelAnimationTimer(mainHwnd);
    gInRenderFrame = true;
    const bool runTick = gAnimScheduled;
    gAnimScheduled = false;
    if (runTick && gCallbacks.tick) gCallbacks.tick(gCallbacks.context);
    const uint8_t bgOpacity = gBackdropActive ? 0 : 255;
    if (FAILED(gRenderer.beginFrame(gPalette.window_bg, bgOpacity))) {
        gInRenderFrame = false;
        return;
    }
    if (gCallbacks.paint) gCallbacks.paint(gCallbacks.context);
    drawCaptionButtons();
    drawToastOverlay();
    const bool compositionVisible = gRenderer.compositionVisible();
    const bool wasSoftware = gRenderer.usingSoftware();
    const HRESULT presentHr = gRenderer.endFrame();
    gInRenderFrame = false;
    if (mainHwnd && compositionVisible != gRenderer.compositionVisible()) applyDwmWindowFrame(mainHwnd);
    if (wasSoftware != gRenderer.usingSoftware() && gRenderer.usingSoftware()) sweep_window_invalidate();
    if (gAnimScheduled && !gSmokeTestMode && mainHwnd) {
        if (gRenderer.needsFrameTimer() || presentHr == DXGI_STATUS_OCCLUDED || IsIconic(mainHwnd)) {
            armAnimationTimer();
        } else {
            sweep_window_invalidate();
        }
    }
}

void dispatchLspOutput(HWND hwnd) {
    if (gLspOutputDispatching) return;
    gLspOutputDispatching = true;
    const bool remaining = sweep_lsp_drain_output_internal(gCallbacks);
    gLspOutputDispatching = false;
    // A timer yields to input and paint while a server is producing a burst.
    if (remaining && !SetTimer(hwnd, kLspOutputTimerId, USER_TIMER_MINIMUM, nullptr)) {
        PostMessageW(hwnd, kLspOutputMessage, 0, 0);
    }
}

LRESULT CALLBACK mainWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_NCCALCSIZE:
        if (wp == TRUE) {
            auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lp);
            if (IsZoomed(hwnd)) {
                UINT dpi = GetDpiForWindow(hwnd);
                int frame = GetSystemMetricsForDpi(SM_CXSIZEFRAME, dpi) + GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
                params->rgrc[0].left += frame;
                params->rgrc[0].top += frame;
                params->rgrc[0].right -= frame;
                params->rgrc[0].bottom -= frame;
                HMONITOR mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
                MONITORINFO mi = {};
                mi.cbSize = sizeof(mi);
                if (GetMonitorInfoW(mon, &mi)) {
                    if (params->rgrc[0].top < mi.rcWork.top) params->rgrc[0].top = mi.rcWork.top;
                    if (params->rgrc[0].bottom > mi.rcWork.bottom) params->rgrc[0].bottom = mi.rcWork.bottom;
                }
            }
            return 0;
        }
        break;
    case WM_NCACTIVATE:
        return DefWindowProcW(hwnd, msg, wp, -1);
    case WM_ACTIVATE:
        gWindowActive = (LOWORD(wp) != WA_INACTIVE) || isOwnedDialogWindow(reinterpret_cast<HWND>(lp));
        gMouseHiddenForTyping = false;
        sweep_window_invalidate();
        if (LOWORD(wp) != WA_INACTIVE) {
            if (gCallbacks.window_activated) gCallbacks.window_activated(gCallbacks.context);
            activateOwnedDialogIfBlocking();
            if (IsWindowEnabled(hwnd) && GetFocus() != hwnd) SetFocus(hwnd);
            break;
        }
        [[fallthrough]];
    case WM_CANCELMODE:
        gPressedCaptionBtn = -1;
        gHoveredCaptionBtn = -1;
        gClientPointerDown = false;
        if (GetCapture() == hwnd) ReleaseCapture();
        if (gCallbacks.cancel_input) gCallbacks.cancel_input(gCallbacks.context);
        sweep_window_invalidate();
        break;
    case WM_CAPTURECHANGED:
        if (gClientPointerDown) {
            gClientPointerDown = false;
            gPressedCaptionBtn = -1;
            if (gCallbacks.cancel_input) gCallbacks.cancel_input(gCallbacks.context);
            sweep_window_invalidate();
        }
        return 0;
    case WM_GETMINMAXINFO: {
        auto* limits = reinterpret_cast<MINMAXINFO*>(lp);
        const float scale = gDpi / 96.0f;
        limits->ptMinTrackSize = POINT{ static_cast<LONG>(640.0f * scale), static_cast<LONG>(400.0f * scale) };
        MONITORINFO monitor = {};
        monitor.cbSize = sizeof(monitor);
        if (GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &monitor)) {
            limits->ptMaxPosition = POINT{ monitor.rcWork.left - monitor.rcMonitor.left, monitor.rcWork.top - monitor.rcMonitor.top };
            limits->ptMaxSize = POINT{ monitor.rcWork.right - monitor.rcMonitor.left, monitor.rcWork.bottom - monitor.rcMonitor.top };
        }
        return 0;
    }
    case WM_NCRBUTTONUP:
        if (wp == HTCAPTION && !gSmokeTestMode) {
            if (gCallbacks.cancel_input) gCallbacks.cancel_input(gCallbacks.context);
            showWindowSystemMenu(hwnd, GET_X_LPARAM(lp), GET_Y_LPARAM(lp));
            return 0;
        }
        break;
    case WM_NCMOUSEMOVE:
        if (wp == HTMAXBUTTON) {
            TRACKMOUSEEVENT tracking = { sizeof(tracking), TME_LEAVE | TME_NONCLIENT, hwnd, 0 };
            TrackMouseEvent(&tracking);
            if (gHoveredCaptionBtn != 1) {
                gHoveredCaptionBtn = 1;
                gCaptionLastTickMs = sweep_time_ms();
                sweep_window_invalidate();
            }
            return 0;
        } else if (gHoveredCaptionBtn == 1) {
            gHoveredCaptionBtn = -1;
            gCaptionLastTickMs = sweep_time_ms();
            sweep_window_invalidate();
        }
        break;
    case WM_NCMOUSELEAVE:
        if (gHoveredCaptionBtn == 1) {
            gHoveredCaptionBtn = -1;
            gCaptionLastTickMs = sweep_time_ms();
            sweep_window_invalidate();
        }
        break;
    case WM_NCLBUTTONDOWN:
    case WM_NCLBUTTONDBLCLK:
        if (gCallbacks.cancel_input) gCallbacks.cancel_input(gCallbacks.context);
        if (wp == HTMAXBUTTON) {
            gPressedCaptionBtn = 1;
            sweep_window_invalidate();
            return 0;
        }
        break;
    case WM_NCLBUTTONUP:
        if (wp == HTMAXBUTTON) {
            const bool fire = (gPressedCaptionBtn == 1);
            gPressedCaptionBtn = -1;
            sweep_window_invalidate();
            if (fire) {
                ShowWindow(hwnd, IsZoomed(hwnd) ? SW_RESTORE : SW_MAXIMIZE);
            }
            return 0;
        }
        break;
    case WM_NCHITTEST: {
        POINT pt = { GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
        ScreenToClient(hwnd, &pt);
        RECT rc = {};
        GetClientRect(hwnd, &rc);
        if (pt.x < 0 || pt.y < 0 || pt.x >= rc.right || pt.y >= rc.bottom) {
            return DefWindowProcW(hwnd, msg, wp, lp);
        }
        const int border = static_cast<int>(6.0f * (gDpi / 96.0f));
        if (!IsZoomed(hwnd)) {
            const bool left = pt.x < border;
            const bool right = pt.x >= rc.right - border;
            const bool top = pt.y < border;
            const bool bottom = pt.y >= rc.bottom - border;
            if (top && left) return HTTOPLEFT;
            if (top && right) return HTTOPRIGHT;
            if (bottom && left) return HTBOTTOMLEFT;
            if (bottom && right) return HTBOTTOMRIGHT;
            if (left) return HTLEFT;
            if (right) return HTRIGHT;
            if (top) return HTTOP;
            if (bottom) return HTBOTTOM;
        }
        const float scale = gDpi / 96.0f;
        const float dx = static_cast<float>(pt.x) / scale;
        const float dy = static_cast<float>(pt.y) / scale;
        const int cap = hitCaptionButton(dx, dy);
        if (cap == 1) return HTMAXBUTTON;
        if (dy < gTitlebarHeight && cap < 0) {
            if (dx < gCaptionLeftDragEndX || (dx >= gCaptionDragStartX && dx < gClientW - gCaptionReserved)) {
                return HTCAPTION;
            }
        }
        return HTCLIENT;
    }
    case WM_SIZE: {
        const UINT pw = LOWORD(lp);
        const UINT ph = HIWORD(lp);
        if (pw > 0 && ph > 0) {
            const float scale = gDpi / 96.0f;
            gClientW = static_cast<float>(pw) / scale;
            gClientH = static_cast<float>(ph) / scale;
            if (gBackdropActive && !gRenderer.usingSoftware()) {
                clearWindowRedirectionBitmap(hwnd);
            }
            if (gRenderer.ready()) {
                gRenderer.resize(pw, ph, gDpi);
                if (gStartupComplete && gCallbacks.resize) {
                    gCallbacks.resize(gCallbacks.context, gClientW, gClientH, gDpi, gEditorCellW, gEditorCellH, gTermCellW, gTermCellH);
                }
            }
            repositionDialogs();
            if (gStartupComplete && !gInRenderFrame && gRenderer.ready()) {
                renderCurrentFrame();
                if (!gInvalidatePosted) ValidateRect(hwnd, nullptr);
            } else {
                InvalidateRect(hwnd, nullptr, FALSE);
            }
        }
        return 0;
    }
    case WM_SETTINGCHANGE:
        if (wp == SPI_SETCLIENTAREAANIMATION || wp == 0) {
            refreshAnimationsEnabled();
        }
        if (gCallbacks.system_theme_changed &&
            ((lp && _wcsicmp(reinterpret_cast<const wchar_t*>(lp), L"ImmersiveColorSet") == 0) ||
             (wp == 0 && lp == 0))) {
            gCallbacks.system_theme_changed(gCallbacks.context);
        }
        break;
    case WM_DPICHANGED: {
        gDpi = static_cast<float>(HIWORD(wp));
        auto* suggested = reinterpret_cast<const RECT*>(lp);
        SetWindowPos(hwnd, nullptr, suggested->left, suggested->top,
                     suggested->right - suggested->left, suggested->bottom - suggested->top,
                     SWP_NOZORDER | SWP_NOACTIVATE);
        return 0;
    }
    case WM_MOVE:
        repositionDialogs();
        return 0;
    case WM_PAINT: {
        PAINTSTRUCT ps = {};
        BeginPaint(hwnd, &ps);
        renderCurrentFrame();
        EndPaint(hwnd, &ps);
        return 0;
    }
    case WM_ERASEBKGND:
        if (gBackdropActive && !gRenderer.usingSoftware()) {
            RECT rc = {};
            if (GetClientRect(hwnd, &rc) && rc.right > rc.left && rc.bottom > rc.top) {
                PatBlt(reinterpret_cast<HDC>(wp), 0, 0, rc.right, rc.bottom, BLACKNESS);
            }
        }
        return 1;
    case WM_SETCURSOR:
        if (LOWORD(lp) == HTCLIENT) {
            updateCursorShape();
            return TRUE;
        }
        break;
    case WM_MOUSEMOVE: {
        POINT screenPt = { GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
        ClientToScreen(hwnd, &screenPt);
        if (gMouseHiddenForTyping && (screenPt.x != gLastMouseScreenPt.x || screenPt.y != gLastMouseScreenPt.y)) {
            gMouseHiddenForTyping = false;
            updateCursorShape();
        }
        gLastMouseScreenPt = screenPt;
        if (!gTrackingLeave) {
            TRACKMOUSEEVENT tme = { sizeof(tme), TME_LEAVE, hwnd, 0 };
            TrackMouseEvent(&tme);
            gTrackingLeave = true;
        }
        const float scale = gDpi / 96.0f;
        const float x = static_cast<float>(GET_X_LPARAM(lp)) / scale;
        const float y = static_cast<float>(GET_Y_LPARAM(lp)) / scale;
        const int capHit = hitCaptionButton(x, y);
        if (capHit != gHoveredCaptionBtn) {
            gHoveredCaptionBtn = capHit;
            gCaptionLastTickMs = sweep_time_ms();
            sweep_window_invalidate();
        }
        const uint32_t cursor = gCallbacks.mouse_move
            ? gCallbacks.mouse_move(gCallbacks.context, x, y, currentMods())
            : SWEEP_CURSOR_ARROW;
        if (cursor != gActiveCursorKind) {
            gActiveCursorKind = cursor;
            updateCursorShape();
        }
        return 0;
    }
    case WM_MOUSELEAVE:
        gTrackingLeave = false;
        gMouseHiddenForTyping = false;
        if (gHoveredCaptionBtn != -1) {
            gHoveredCaptionBtn = -1;
            gCaptionLastTickMs = sweep_time_ms();
            sweep_window_invalidate();
        }
        if (!gClientPointerDown && gCallbacks.mouse_move) {
            gCallbacks.mouse_move(gCallbacks.context, -1000.0f, -1000.0f, 0);
        }
        return 0;
    case WM_LBUTTONDOWN:
    case WM_LBUTTONDBLCLK:
    case WM_RBUTTONDOWN:
    case WM_MBUTTONDOWN:
    case WM_LBUTTONUP:
    case WM_RBUTTONUP:
    case WM_MBUTTONUP: {
        if (gMouseHiddenForTyping) {
            gMouseHiddenForTyping = false;
            updateCursorShape();
        }
        const float scale = gDpi / 96.0f;
        const float x = static_cast<float>(GET_X_LPARAM(lp)) / scale;
        const float y = static_cast<float>(GET_Y_LPARAM(lp)) / scale;
        const uint32_t btn = (msg == WM_LBUTTONDOWN || msg == WM_LBUTTONUP || msg == WM_LBUTTONDBLCLK) ? 0 :
                             (msg == WM_RBUTTONDOWN || msg == WM_RBUTTONUP) ? 1 : 2;
        const bool down = (msg == WM_LBUTTONDOWN || msg == WM_RBUTTONDOWN || msg == WM_MBUTTONDOWN || msg == WM_LBUTTONDBLCLK);
        const uint32_t clicks = (msg == WM_LBUTTONDBLCLK) ? 2 : 1;

        if (down && IsWindowEnabled(hwnd) && GetFocus() != hwnd) {
            SetFocus(hwnd);
        }
        if (btn == 0) {
            const int cap = hitCaptionButton(x, y);
            if (down) {
                if (IsWindowEnabled(hwnd)) SetCapture(hwnd);
                gClientPointerDown = true;
                if (cap >= 0) {
                    if (gCallbacks.cancel_input) gCallbacks.cancel_input(gCallbacks.context);
                    gPressedCaptionBtn = cap;
                    sweep_window_invalidate();
                    return 0;
                }
            } else {
                gClientPointerDown = false;
                if (GetCapture() == hwnd) ReleaseCapture();
                if (gPressedCaptionBtn >= 0) {
                    const bool fire = gPressedCaptionBtn == cap;
                    gPressedCaptionBtn = -1;
                    sweep_window_invalidate();
                    if (fire && cap == 0) ShowWindow(hwnd, SW_MINIMIZE);
                    if (fire && cap == 1) ShowWindow(hwnd, IsZoomed(hwnd) ? SW_RESTORE : SW_MAXIMIZE);
                    if (fire && cap == 2) PostMessageW(hwnd, WM_CLOSE, 0, 0);
                    return 0;
                }
            }
        }

        if (gCallbacks.mouse_button) {
            gCallbacks.mouse_button(gCallbacks.context, btn, down, clicks, x, y, currentMods());
        }
        return 0;
    }
    case WM_MOUSEWHEEL:
    case WM_MOUSEHWHEEL: {
        if (gMouseHiddenForTyping) {
            gMouseHiddenForTyping = false;
            updateCursorShape();
        }
        POINT pt = { GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
        ScreenToClient(hwnd, &pt);
        const float scale = gDpi / 96.0f;
        const float x = static_cast<float>(pt.x) / scale;
        const float y = static_cast<float>(pt.y) / scale;
        const int32_t delta = GET_WHEEL_DELTA_WPARAM(wp);
        if (gCallbacks.scroll) {
            if (msg == WM_MOUSEWHEEL) gCallbacks.scroll(gCallbacks.context, delta, 0, x, y, currentMods());
            else gCallbacks.scroll(gCallbacks.context, 0, delta, x, y, currentMods());
        }
        return 0;
    }
    case WM_SYSKEYDOWN: {
        if (wp == VK_SPACE && !gSmokeTestMode) {
            if (gCallbacks.cancel_input) gCallbacks.cancel_input(gCallbacks.context);
            RECT wr = {};
            GetWindowRect(hwnd, &wr);
            gKeyDownHandled = true;
            showWindowSystemMenu(hwnd, wr.left + 12, wr.top + static_cast<int>(gTitlebarHeight * (gDpi / 96.0f)));
            return 0;
        }
        [[fallthrough]];
    }
    case WM_KEYDOWN: {
        const uint32_t vk = static_cast<uint32_t>(wp);
        const uint32_t scan = (static_cast<uint32_t>(lp) >> 16) & 0xFFu;
        if (gCallbacks.key && gCallbacks.key(gCallbacks.context, vk, scan, currentMods(), true)) {
            gKeyDownHandled = true;
            return 0;
        }
        break;
    }
    case WM_KEYUP:
    case WM_SYSKEYUP: {
        const uint32_t vk = static_cast<uint32_t>(wp);
        const uint32_t scan = (static_cast<uint32_t>(lp) >> 16) & 0xFFu;
        if (gCallbacks.key && gCallbacks.key(gCallbacks.context, vk, scan, currentMods(), false)) {
            return 0;
        }
        break;
    }
    case WM_CHAR: {
        const uint16_t ch = static_cast<uint16_t>(wp);
        if (ch >= 0xD800 && ch <= 0xDBFF) {
            gPendingSurrogate = ch;
            return 0;
        }
        wchar_t buf[2] = { ch, 0 };
        int wlen = 1;
        if (ch >= 0xDC00 && ch <= 0xDFFF && gPendingSurrogate) {
            buf[0] = gPendingSurrogate;
            buf[1] = ch;
            wlen = 2;
            gPendingSurrogate = 0;
        } else {
            gPendingSurrogate = 0;
            if (ch < 0x20 || ch == 0x7F) return 0;
        }
        if ((GetKeyState(VK_CONTROL) < 0 && GetKeyState(VK_MENU) >= 0)) return 0;
        uint8_t utf8[8] = {};
        int bytes = WideCharToMultiByte(CP_UTF8, 0, buf, wlen, reinterpret_cast<char*>(utf8), sizeof(utf8), nullptr, nullptr);
        if (bytes > 0 && gCallbacks.text) {
            if (gHideMouseWhileTyping && !gMouseHiddenForTyping && gWindowActive) {
                POINT pt = {};
                RECT rc = {};
                if (GetCursorPos(&pt) && GetClientRect(hwnd, &rc)) {
                    gLastMouseScreenPt = pt;
                    POINT clientPt = pt;
                    ScreenToClient(hwnd, &clientPt);
                    const int titlebarPx = static_cast<int>(gTitlebarHeight * (gDpi / 96.0f));
                    if (clientPt.x >= 0 && clientPt.x < rc.right && clientPt.y >= titlebarPx && clientPt.y < rc.bottom) {
                        gMouseHiddenForTyping = true;
                        SetCursor(nullptr);
                    }
                }
            }
            gCallbacks.text(gCallbacks.context, utf8, static_cast<size_t>(bytes));
        }
        return 0;
    }
    case WM_DROPFILES: {
        HDROP drop = reinterpret_cast<HDROP>(wp);
        const UINT count = DragQueryFileW(drop, 0xFFFFFFFFu, nullptr, 0);
        for (UINT i = 0; i < count; ++i) {
            wchar_t wpath[4096] = {};
            if (DragQueryFileW(drop, i, wpath, ARRAYSIZE(wpath))) {
                uint8_t utf8[8192] = {};
                int bytes = WideCharToMultiByte(CP_UTF8, 0, wpath, -1, reinterpret_cast<char*>(utf8), sizeof(utf8), nullptr, nullptr);
                if (bytes > 1 && gCallbacks.drop_file) {
                    gCallbacks.drop_file(gCallbacks.context, utf8, static_cast<size_t>(bytes - 1));
                }
            }
        }
        DragFinish(drop);
        return 0;
    }
    case WM_APP_PTY_OUTPUT:
        sweep_pty_drain_output_internal(static_cast<uint32_t>(wp), gCallbacks.context, gCallbacks.pty_output);
        return 0;
    case WM_APP_PTY_STARTED: {
        const uint32_t token = static_cast<uint32_t>(wp);
        if (sweep_pty_finish_start_internal(token) && gCallbacks.pty_started) {
            gCallbacks.pty_started(gCallbacks.context, token, static_cast<uint32_t>(lp));
        }
        return 0;
    }
    case WM_APP_PTY_EXITED: {
        if (gCallbacks.pty_exited) {
            gCallbacks.pty_exited(gCallbacks.context, static_cast<uint32_t>(wp), static_cast<uint32_t>(lp));
        }
        return 0;
    }
    case kLspOutputMessage:
        dispatchLspOutput(hwnd);
        return 0;
    case kFormatterDoneMessage:
        if (gCallbacks.formatter_done) gCallbacks.formatter_done(gCallbacks.context, reinterpret_cast<void*>(lp));
        return 0;
    case kWorkspaceTrustPromptMessage:
        if (gCallbacks.workspace_trust_prompt) gCallbacks.workspace_trust_prompt(gCallbacks.context);
        return 0;
    case WM_TIMER:
        if (wp == kGraphicsStartupTimerId) {
            if (gRenderer.finishStartup(hwnd)) {
                KillTimer(hwnd, kGraphicsStartupTimerId);
                sweep_window_invalidate();
            }
            return 0;
        }
        if (wp == kTickTimerId) {
            cancelAnimationTimer(hwnd);
            if (gAnimScheduled) sweep_window_invalidate();
            return 0;
        }
        if (wp == kCursorTimerId) {
            KillTimer(hwnd, kCursorTimerId);
            if (gCallbacks.cursor_wake) gCallbacks.cursor_wake(gCallbacks.context);
            return 0;
        }
        if (wp == kSessionWakeTimerId) {
            KillTimer(hwnd, kSessionWakeTimerId);
            if (gCallbacks.session_wake) gCallbacks.session_wake(gCallbacks.context);
            return 0;
        }
        if (wp == kToastTimerId) {
            KillTimer(hwnd, kToastTimerId);
            gToast.visible = false;
            sweep_window_invalidate();
            return 0;
        }
        if (wp == kLspWakeTimerId) {
            if (gLspWakeDeadline && GetTickCount64() >= gLspWakeDeadline) {
                KillTimer(hwnd, kLspWakeTimerId);
                gLspWakeDeadline = 0;
                if (gCallbacks.lsp_wake) gCallbacks.lsp_wake(gCallbacks.context);
            }
            return 0;
        }
        if (wp == kLspOutputTimerId) {
            KillTimer(hwnd, kLspOutputTimerId);
            dispatchLspOutput(hwnd);
            return 0;
        }
        if (wp == kWorkspaceIndexTimerId) {
            if (gCallbacks.workspace_index_wake) gCallbacks.workspace_index_wake(gCallbacks.context);
            return 0;
        }
        break;
    case kWorkspaceChangedMessage:
        if (wp == gWorkspaceWatchGeneration && gCallbacks.workspace_changed)
            gCallbacks.workspace_changed(gCallbacks.context, lp != 0);
        return 0;
    case kWorkspaceIndexDoneMessage:
        if (gCallbacks.workspace_index_wake) gCallbacks.workspace_index_wake(gCallbacks.context);
        return 0;
    case kProjectSearchDoneMessage:
        if (gCallbacks.project_search_done) gCallbacks.project_search_done(gCallbacks.context);
        return 0;
    case kOpenFilesChangedMessage:
        if (gCallbacks.files_changed) gCallbacks.files_changed(gCallbacks.context, wp, static_cast<uint64_t>(lp));
        return 0;
    case kFileReloadDoneMessage:
        if (gCallbacks.file_reload_done) gCallbacks.file_reload_done(gCallbacks.context);
        return 0;
    case WM_CLOSE:
        if (!gStartupComplete) {
            gCloseAfterStartup = true;
            return 0;
        }
        if (gCallbacks.close_requested && !gCallbacks.close_requested(gCallbacks.context)) {
            return 0;
        }
        saveWindowPlacement(hwnd);
        DestroyWindow(hwnd);
        return 0;
    case WM_DESTROY:
        cancelAnimationTimer(hwnd);
        KillTimer(hwnd, kCursorTimerId);
        KillTimer(hwnd, kToastTimerId);
        KillTimer(hwnd, kLspWakeTimerId);
        KillTimer(hwnd, kSessionWakeTimerId);
        KillTimer(hwnd, kLspOutputTimerId);
        KillTimer(hwnd, kGraphicsStartupTimerId);
        gLspWakeDeadline = 0;
        sweep_lsp_detach_window_internal(hwnd);
        destroyDialogs();
        sweep_pty_drain_closed();
        KillTimer(hwnd, kWorkspaceIndexTimerId);
        sweep_window_watch_workspace(nullptr, 0, nullptr);
        gRenderer.shutdown();
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

bool nextWindowMessage(MSG& msg) {
    for (;;) {
        if (HANDLE timer = dialogAnimationTimer(); timer && WaitForSingleObject(timer, 0) == WAIT_OBJECT_0) {
            advanceDialogAnimation();
        }
        if (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) return msg.message != WM_QUIT;

        // Wait for input or a palette frame without blocking the UI through a refresh.
        const HANDLE timer = dialogAnimationTimer();
        const DWORD result = MsgWaitForMultipleObjectsEx(timer ? 1 : 0, timer ? &timer : nullptr,
                                                         INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        if (result == WAIT_FAILED) return GetMessageW(&msg, nullptr, 0, 0) > 0;
        if (timer && result == WAIT_OBJECT_0) advanceDialogAnimation();
    }
}

} // namespace

HWND sweep_native_window() {
    return mainHwnd;
}

bool sweep_lsp_post_output_internal(HWND hwnd) {
    return PostMessageW(hwnd, kLspOutputMessage, 0, 0) != FALSE;
}

extern "C" void* sweep_window_formatter_target(void) {
    return mainHwnd;
}

extern "C" void sweep_window_post_formatter_done(void* target, void* job) {
    HWND hwnd = static_cast<HWND>(target);
    // A full queue is temporary. If the window was destroyed, App::deinit owns cleanup.
    while (!PostMessageW(hwnd, kFormatterDoneMessage, 0, reinterpret_cast<LPARAM>(job)) &&
           GetLastError() == ERROR_NOT_ENOUGH_QUOTA && IsWindow(hwnd)) {
        Sleep(1);
    }
}

extern "C" int sweep_window_run(SweepWindowCallbacks callbacks, bool smoke_test) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    const HWND launchWindow = GetForegroundWindow();
    const HMONITOR launchMonitor = MonitorFromWindow(launchWindow, launchWindow ? MONITOR_DEFAULTTONEAREST : MONITOR_DEFAULTTOPRIMARY);
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    gSmokeTestMode = smoke_test;
    gStartupComplete = false;
    gCloseAfterStartup = false;
    refreshAnimationsEnabled();
    initCachedCursors();

    const HINSTANCE inst = GetModuleHandleW(nullptr);
    HICON appIcon = LoadIconW(inst, MAKEINTRESOURCEW(1));
    if (!appIcon) appIcon = LoadIconW(nullptr, IDI_APPLICATION);
    WNDCLASSEXW wc = {};
    wc.cbSize = sizeof(wc);
    wc.style = CS_DBLCLKS;
    wc.lpfnWndProc = mainWndProc;
    wc.hInstance = inst;
    wc.lpszClassName = L"SweepMainWindow";
    wc.hCursor = gCursors[SWEEP_CURSOR_ARROW];
    wc.hIcon = appIcon;
    wc.hIconSm = appIcon;
    RegisterClassExW(&wc);

    int initialShowCmd = SW_SHOW;
    LONG winX = CW_USEDEFAULT;
    LONG winY = CW_USEDEFAULT;
    LONG winW = 1280;
    LONG winH = 820;
    if (!smoke_test) {
        loadWindowSize(winW, winH, initialShowCmd);
        MONITORINFO mi = {};
        mi.cbSize = sizeof(mi);
        if (GetMonitorInfoW(launchMonitor, &mi)) {
            const RECT& work = mi.rcWork;
            const LONG workW = work.right - work.left;
            const LONG workH = work.bottom - work.top;
            if (winW > workW) winW = workW;
            if (winH > workH) winH = workH;
            winX = work.left + (workW - winW) / 2;
            winY = work.top + (workH - winH) / 2;
        }
    }

    mainHwnd = CreateWindowExW(
        WS_EX_ACCEPTFILES,
        L"SweepMainWindow",
        L"Sweep",
        WS_OVERLAPPEDWINDOW,
        winX, winY, winW, winH,
        nullptr, nullptr, inst, nullptr
    );
    if (!mainHwnd) return static_cast<int>(GetLastError());

    gDpi = static_cast<float>(GetDpiForWindow(mainHwnd));
    if (gDpi <= 0.0f) gDpi = 96.0f;

    HRESULT hr = gRenderer.initialize(mainHwnd, !smoke_test);
    if (FAILED(hr)) {
        DestroyWindow(mainHwnd);
        mainHwnd = nullptr;
        return static_cast<int>(hr);
    }

    gRenderer.fonts.setCodeFonts(gConfiguredFontFamily, gConfiguredEdSize, gConfiguredTermSize, gEditorCellW, gEditorCellH, gTermCellW, gTermCellH);
    applyDwmWindowFrame(mainHwnd);
    if (callbacks.await_startup_state && !callbacks.await_startup_state(callbacks.context)) {
        DestroyWindow(mainHwnd);
        mainHwnd = nullptr;
        CoUninitialize();
        return 1;
    }
    gCallbacks = callbacks;
    initializeDialogs(mainHwnd, callbacks);

    RECT cr = {};
    GetClientRect(mainHwnd, &cr);
    const float scale = gDpi / 96.0f;
    gClientW = static_cast<float>(cr.right) / scale;
    gClientH = static_cast<float>(cr.bottom) / scale;
    gStartupComplete = true;
    if (gCallbacks.resize) {
        gCallbacks.resize(gCallbacks.context, gClientW, gClientH, gDpi, gEditorCellW, gEditorCellH, gTermCellW, gTermCellH);
    }

    if (smoke_test) {
        renderCurrentFrame();
        int result = gRenderer.fonts.fileIconFont() ? 0 : 3;
        if (callbacks.smoke_test_file_changes) {
            wchar_t tempDir[MAX_PATH], file[MAX_PATH];
            const DWORD len = GetTempPathW(ARRAYSIZE(tempDir), tempDir);
            if (!len || len >= ARRAYSIZE(tempDir) || !GetTempFileNameW(tempDir, L"swp", 0, file)) {
                result = 2;
            } else {
                char utf8[MAX_PATH * 3];
                const int size = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, file, -1, utf8, sizeof(utf8), nullptr, nullptr);
                if (!size || !callbacks.smoke_test_file_changes(callbacks.context, reinterpret_cast<const uint8_t*>(utf8), size - 1))
                    result = 2;
                DeleteFileW(file);
            }
        }
        if (result == 0) renderCurrentFrame();
        DestroyWindow(mainHwnd);
        mainHwnd = nullptr;
        CoUninitialize();
        return result;
    }

    ShowWindow(mainHwnd, initialShowCmd);
    if (!IsWindowVisible(mainHwnd) || IsIconic(mainHwnd)) ShowWindow(mainHwnd, initialShowCmd);
    SetForegroundWindow(mainHwnd);
    gWindowActive = (GetActiveWindow() == mainHwnd) || (GetForegroundWindow() == mainHwnd);
    if (gWindowActive && IsWindowEnabled(mainHwnd)) SetFocus(mainHwnd);
    UpdateWindow(mainHwnd);
    if (gRenderer.startupPending()) SetTimer(mainHwnd, kGraphicsStartupTimerId, 16, nullptr);
    if (gCloseAfterStartup) PostMessageW(mainHwnd, WM_CLOSE, 0, 0);

    MSG msg = {};
    while (nextWindowMessage(msg)) {
        if (routeDialogMessage(msg)) continue;
        if (msg.hwnd == mainHwnd && (msg.message == WM_KEYDOWN || msg.message == WM_SYSKEYDOWN)) {
            // Consumed shortcuts (including a rejected second chord stroke) must not type.
            gKeyDownHandled = false;
            DispatchMessageW(&msg);
            if (!gKeyDownHandled || (GetKeyState(VK_RMENU) < 0 && GetKeyState(VK_CONTROL) < 0)) {
                TranslateMessage(&msg);
            }
            continue;
        }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    mainHwnd = nullptr;
    CoUninitialize();
    return static_cast<int>(msg.wParam);
}

extern "C" void sweep_window_smoke_pump(void) {
    if (!gSmokeTestMode) return;
    MsgWaitForMultipleObjectsEx(0, nullptr, 20, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    MSG msg;
    while (PeekMessageW(&msg, mainHwnd, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
}

extern "C" void sweep_window_invalidate(void) {
    if (mainHwnd && !gInvalidatePosted) {
        gInvalidatePosted = true;
        InvalidateRect(mainHwnd, nullptr, FALSE);
    }
}

extern "C" void sweep_window_request_animation_frame(void) {
    gAnimScheduled = true;
    if (!gInRenderFrame && mainHwnd) {
        if (gRenderer.needsFrameTimer() || IsIconic(mainHwnd)) {
            armAnimationTimer();
        } else {
            sweep_window_invalidate();
        }
    }
}

extern "C" void sweep_window_close(void) {
    if (mainHwnd) PostMessageW(mainHwnd, WM_CLOSE, 0, 0);
}

extern "C" bool sweep_window_post_workspace_trust_prompt(void) {
    return mainHwnd && PostMessageW(mainHwnd, kWorkspaceTrustPromptMessage, 0, 0);
}

extern "C" void sweep_window_set_title(const uint8_t* utf8, size_t len) {
    if (!mainHwnd) return;
    wchar_t wtitle[512] = {};
    if (utf8 && len > 0) {
        int n = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(utf8), static_cast<int>(len), wtitle, ARRAYSIZE(wtitle) - 1);
        wtitle[n > 0 ? n : 0] = 0;
    } else {
        wcscpy(wtitle, L"Sweep");
    }
    SetWindowTextW(mainHwnd, wtitle);
}

extern "C" void sweep_window_set_chrome_palette(SweepChromePalette palette) {
    gPalette = palette;
    if (mainHwnd) {
        applyDwmWindowFrame(mainHwnd);
        sweep_window_invalidate();
    }
}

extern "C" void sweep_window_set_fonts(const uint8_t* family_utf8, size_t len, float editor_size, float terminal_size,
                                      float* out_ed_w, float* out_ed_h, float* out_term_w, float* out_term_h) {
    wchar_t wfam[128] = L"Cascadia Code";
    if (family_utf8 && len > 0) {
        int n = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(family_utf8), static_cast<int>(len), wfam, ARRAYSIZE(wfam) - 1);
        if (n > 0) wfam[n] = 0;
    }
    wcsncpy(gConfiguredFontFamily, wfam, ARRAYSIZE(gConfiguredFontFamily) - 1);
    gConfiguredFontFamily[ARRAYSIZE(gConfiguredFontFamily) - 1] = 0;
    gConfiguredEdSize = editor_size;
    gConfiguredTermSize = terminal_size;
    if (!gRenderer.ready()) return;

    bool fontsChanged = false;
    gRenderer.fonts.setCodeFonts(wfam, editor_size, terminal_size, gEditorCellW, gEditorCellH, gTermCellW, gTermCellH, &fontsChanged);
    if (fontsChanged) gRenderer.ui.clearGlyphCache();
    if (out_ed_w) *out_ed_w = gEditorCellW;
    if (out_ed_h) *out_ed_h = gEditorCellH;
    if (out_term_w) *out_term_w = gTermCellW;
    if (out_term_h) *out_term_h = gTermCellH;
    sweep_window_invalidate();
}

extern "C" void sweep_window_schedule_cursor_wake(uint32_t delay_ms) {
    if (!mainHwnd) return;
    if (delay_ms == 0) {
        KillTimer(mainHwnd, kCursorTimerId);
    } else {
        SetTimer(mainHwnd, kCursorTimerId, delay_ms, nullptr);
    }
}

extern "C" void sweep_window_schedule_lsp_wake(uint32_t delay_ms) {
    if (!mainHwnd) return;
    if (delay_ms == 0) {
        KillTimer(mainHwnd, kLspWakeTimerId);
        gLspWakeDeadline = 0;
    } else {
        gLspWakeDeadline = GetTickCount64() + delay_ms;
        SetTimer(mainHwnd, kLspWakeTimerId, delay_ms, nullptr);
    }
}

extern "C" void sweep_window_schedule_session_wake(uint32_t delay_ms) {
    if (!mainHwnd) return;
    if (delay_ms) SetTimer(mainHwnd, kSessionWakeTimerId, delay_ms, nullptr);
    else KillTimer(mainHwnd, kSessionWakeTimerId);
}

extern "C" bool sweep_window_watch_workspace(const uint8_t* path, size_t len, SweepWorkspacePathFilter filter) {
    ++gWorkspaceWatchGeneration;
    if (gWorkspaceWatchStop) {
        SetEvent(gWorkspaceWatchStop);
        CloseHandle(gWorkspaceWatchStop);
        gWorkspaceWatchStop = nullptr;
    }
    if (mainHwnd && path && filter) {
        gWorkspaceWatchStop = sweep_start_directory_watch_internal(mainHwnd, kWorkspaceChangedMessage,
                                                                   gWorkspaceWatchGeneration, path, len, filter, nullptr);
    }
    return gWorkspaceWatchStop != nullptr;
}

extern "C" void* sweep_window_watch_open_files(const uint8_t* dir, size_t len, size_t id, SweepFileNameMask name_mask) {
    if (!mainHwnd || !name_mask) return nullptr;
    return sweep_start_directory_watch_internal(mainHwnd, kOpenFilesChangedMessage, id, dir, len, nullptr, name_mask);
}

extern "C" void sweep_window_stop_open_file_watch(void* stop) {
    if (!stop) return;
    SetEvent(static_cast<HANDLE>(stop));
    CloseHandle(static_cast<HANDLE>(stop));
}

extern "C" void sweep_window_post_file_reload_done(void* target) {
    HWND hwnd = static_cast<HWND>(target);
    while (!PostMessageW(hwnd, kFileReloadDoneMessage, 0, 0) &&
           GetLastError() == ERROR_NOT_ENOUGH_QUOTA && IsWindow(hwnd)) {
        Sleep(1);
    }
}

extern "C" void* sweep_window_workspace_index_target() { return mainHwnd; }

extern "C" void sweep_window_post_workspace_index_done(void* target) {
    PostMessageW(static_cast<HWND>(target), kWorkspaceIndexDoneMessage, 0, 0);
}

extern "C" void* sweep_window_project_search_target() { return mainHwnd; }

extern "C" void sweep_window_post_project_search_done(void* target) {
    HWND hwnd = static_cast<HWND>(target);
    while (!PostMessageW(hwnd, kProjectSearchDoneMessage, 0, 0) &&
           GetLastError() == ERROR_NOT_ENOUGH_QUOTA && IsWindow(hwnd)) {
        Sleep(1);
    }
}

extern "C" void sweep_window_schedule_workspace_index_wake(bool pending) {
    if (!mainHwnd) return;
    if (pending) SetTimer(mainHwnd, kWorkspaceIndexTimerId, 16, nullptr);
    else KillTimer(mainHwnd, kWorkspaceIndexTimerId);
}

extern "C" void sweep_window_tool_status(SweepText report) {
    wchar_t text[16384];
    if (!mainHwnd || !report.bytes || report.length == 0 || report.length >= ARRAYSIZE(text)) return;
    const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
        reinterpret_cast<const char*>(report.bytes), static_cast<int>(report.length), text, ARRAYSIZE(text) - 1);
    if (count == 0) return;
    text[count] = 0;
    MessageBoxW(mainHwnd, text, L"Tools: Show Status", MB_OK | MB_ICONINFORMATION);
}

extern "C" void sweep_window_toast(uint32_t kind, const uint8_t* title, size_t title_len, const uint8_t* msg, size_t msg_len) {
    const double now = sweep_time_ms();
    const bool wasVisible = gToast.visible && now < gToast.expiresAt;
    gToast.visible = true;
    gToast.kind = kind;
    gToast.titleLen = title && title_len ? (title_len < sizeof(gToast.title) ? title_len : sizeof(gToast.title)) : 0;
    if (gToast.titleLen) memcpy(gToast.title, title, gToast.titleLen);
    gToast.msgLen = msg && msg_len ? (msg_len < sizeof(gToast.msg) ? msg_len : sizeof(gToast.msg)) : 0;
    if (gToast.msgLen) memcpy(gToast.msg, msg, gToast.msgLen);
    if (!wasVisible) {
        gToast.createdAt = now;
    } else if (now - gToast.createdAt >= 220.0) {
        gToast.createdAt = now - 220.0;
    }
    gToast.expiresAt = now + 2600.0;
    if (mainHwnd) {
        SetTimer(mainHwnd, kToastTimerId, 2650, nullptr);
        sweep_window_invalidate();
        sweep_window_request_animation_frame();
    }
}

extern "C" void sweep_window_set_caption_drag_region(float left_drag_end_x_dip, float drag_start_x_dip, float right_reserved_dip, float titlebar_height_dip) {
    gCaptionLeftDragEndX = (isfinite(left_drag_end_x_dip) && left_drag_end_x_dip >= 0.0f) ? left_drag_end_x_dip : 0.0f;
    gCaptionDragStartX = (isfinite(drag_start_x_dip) && drag_start_x_dip >= 0.0f) ? drag_start_x_dip : 0.0f;
    gCaptionReserved = (isfinite(right_reserved_dip) && right_reserved_dip >= 0.0f) ? right_reserved_dip : 0.0f;
    gTitlebarHeight = (isfinite(titlebar_height_dip) && titlebar_height_dip >= 0.0f) ? titlebar_height_dip : 0.0f;
}

extern "C" void sweep_window_set_backdrop_mode(uint32_t mode) {
    const uint32_t clamped = mode <= SWEEP_BACKDROP_ACRYLIC ? mode : SWEEP_BACKDROP_MICA_ALT;
    if (gRequestedBackdropMode == clamped) return;
    gRequestedBackdropMode = clamped;
    if (mainHwnd) {
        applyDwmWindowFrame(mainHwnd);
        sweep_window_invalidate();
    }
}

extern "C" uint32_t sweep_window_backdrop_mode(void) {
    return gActiveBackdropMode;
}

extern "C" bool sweep_window_has_backdrop(void) {
    return gBackdropActive;
}

extern "C" bool sweep_window_is_active(void) {
    return gWindowActive;
}

extern "C" void sweep_window_set_mouse_hide_while_typing(bool enabled) {
    gHideMouseWhileTyping = enabled;
    if (!enabled && gMouseHiddenForTyping) {
        gMouseHiddenForTyping = false;
        updateCursorShape();
    }
}

extern "C" bool sweep_animations_enabled(void) {
    return gAnimationsEnabled;
}

extern "C" void sweep_window_paste_clipboard(void) {
    uint8_t* utf8 = nullptr;
    size_t len = 0;
    if (sweep_clipboard_read(&utf8, &len)) {
        if (gCallbacks.paste && len > 0) {
            gCallbacks.paste(gCallbacks.context, utf8, len);
        }
        sweep_clipboard_free(utf8);
    }
}

// Multiplies every immediate draw so a whole region can fade without threading alpha through each call.
static float gDrawOpacity = 1.0f;

static uint8_t drawAlpha(uint8_t alpha) {
    if (gDrawOpacity >= 1.0f) return alpha;
    return static_cast<uint8_t>(static_cast<float>(alpha) * gDrawOpacity + 0.5f);
}

extern "C" void sweep_set_draw_opacity(float opacity) {
    // Written so NaN maps to 0 instead of reaching the float-to-uint8 cast.
    gDrawOpacity = opacity > 0.0f ? (opacity < 1.0f ? opacity : 1.0f) : 0.0f;
}

extern "C" void sweep_draw_rect(float x, float y, float w, float h, uint32_t rgb, uint8_t alpha) {
    alpha = drawAlpha(alpha);
    if (auto* canvas = gRenderer.canvas()) return canvas->solid(x, y, x + w, y + h, rgb, alpha);
    gRenderer.ui.drawSolid(x, y, x + w, y + h, rgb, alpha);
}

extern "C" void sweep_draw_rounded_rect(float x, float y, float w, float h, float radius, float stroke, uint32_t rgb, uint8_t alpha) {
    alpha = drawAlpha(alpha);
    if (auto* canvas = gRenderer.canvas()) return canvas->rounded(x, y, x + w, y + h, radius, stroke, rgb, alpha);
    gRenderer.ui.drawRounded(x, y, x + w, y + h, radius, stroke, rgb, alpha);
}

extern "C" void sweep_draw_rounded_gradient(float x, float y, float w, float h, float radius, uint32_t top_rgb, uint32_t bot_rgb, uint8_t alpha) {
    alpha = drawAlpha(alpha);
    if (auto* canvas = gRenderer.canvas()) return canvas->gradient(x, y, x + w, y + h, radius, top_rgb, bot_rgb, alpha);
    gRenderer.ui.drawRoundedGradient(x, y, x + w, y + h, radius, top_rgb, bot_rgb, alpha);
}

extern "C" void sweep_draw_line(float x1, float y1, float x2, float y2, float stroke, bool round_caps, uint32_t rgb, uint8_t alpha) {
    alpha = drawAlpha(alpha);
    if (auto* canvas = gRenderer.canvas()) return canvas->line(x1, y1, x2, y2, stroke, round_caps, rgb, alpha);
    gRenderer.ui.drawLine(x1, y1, x2, y2, stroke, round_caps, rgb, alpha);
}

extern "C" void sweep_draw_ellipse(float cx, float cy, float rx, float ry, float stroke, uint32_t rgb, uint8_t alpha) {
    alpha = drawAlpha(alpha);
    if (auto* canvas = gRenderer.canvas()) return canvas->ellipse(cx, cy, rx, ry, stroke, rgb, alpha);
    gRenderer.ui.drawEllipse(cx, cy, rx, ry, stroke, rgb, alpha);
}

extern "C" bool sweep_draw_file_icon(float x, float y, const uint8_t* utf8, size_t len, uint32_t rgb) {
    IDWriteTextFormat* fmt = gRenderer.fonts.fileIconFont();
    if (!fmt) return false;
    const uint8_t alpha = drawAlpha(195);
    if (auto* canvas = gRenderer.canvas()) {
        canvas->text(gRenderer.fonts, fmt, x, y, 18, 20, utf8, len, true, false, rgb, alpha);
        return true;
    }
    return SUCCEEDED(gRenderer.ui.drawText(gRenderer.fonts, fmt, x, y, 18, 20, utf8, len, 0x111u, false, rgb, alpha));
}

extern "C" void sweep_draw_text_ui(float x, float y, float max_w, float h, const uint8_t* utf8, size_t len, uint32_t style_flags, uint32_t rgb, uint8_t alpha) {
    IDWriteTextFormat* fmt = gRenderer.fonts.uiFont(style_flags);
    alpha = drawAlpha(alpha);
    if (auto* canvas = gRenderer.canvas()) return canvas->text(gRenderer.fonts, fmt, x, y, max_w, h, utf8, len, true, false, rgb, alpha);
    gRenderer.ui.drawText(gRenderer.fonts, fmt, x, y, max_w, h, utf8, len, 0x100u | (style_flags & 15u), false, rgb, alpha);
}

extern "C" float sweep_measure_text_ui(const uint8_t* utf8, size_t len, uint32_t style_flags) {
    return gRenderer.fonts.measureUiWidth(style_flags, utf8, len);
}

extern "C" void sweep_draw_text_code(float x, float y, float max_w, float h, const uint8_t* utf8, size_t len, uint32_t style_flags, uint32_t rgb, uint8_t alpha, bool use_terminal_font) {
    IDWriteTextFormat* fmt = use_terminal_font ? gRenderer.fonts.terminalFont(style_flags) : gRenderer.fonts.editorFont(style_flags);
    alpha = drawAlpha(alpha);
    if (auto* canvas = gRenderer.canvas()) return canvas->text(gRenderer.fonts, fmt, x, y, max_w, h, utf8, len, false, !use_terminal_font, rgb, alpha);
    const uint32_t tag = (use_terminal_font ? 0x200u : 0x300u) | (style_flags & 3u);
    gRenderer.ui.drawText(gRenderer.fonts, fmt, x, y, max_w, h, utf8, len, tag, !use_terminal_font, rgb, alpha);
}

extern "C" void sweep_push_clip(float x, float y, float w, float h) {
    gRenderer.pushClip(x, y, x + w, y + h);
}

extern "C" void sweep_pop_clip(void) {
    gRenderer.popClip();
}
