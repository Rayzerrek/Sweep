#include "dialog_internal.h"
#include "windows_com.h"
#include <d2d1.h>
#include <math.h>

namespace sweep::dialog {

static SweepComPtr<ID2D1Factory> toggleD2dFactory;
static SweepComPtr<ID2D1DCRenderTarget> toggleD2dTarget;
static SweepComPtr<ID2D1SolidColorBrush> toggleD2dBrush;
static SweepComPtr<ID2D1PathGeometry> stepChevron;
static SweepComPtr<ID2D1StrokeStyle> roundedGlyphStroke;

void releaseDialogD2dResources() {
    roundedGlyphStroke.Reset();
    stepChevron.Reset();
    toggleD2dBrush.Reset();
    toggleD2dTarget.Reset();
    toggleD2dFactory.Reset();
}

static D2D1_COLOR_F d2dColor(COLORREF c, float alpha = 1.0f) {
    return D2D1::ColorF(GetRValue(c) / 255.0f, GetGValue(c) / 255.0f, GetBValue(c) / 255.0f, alpha);
}

static bool ensureDialogD2d() {
    if (toggleD2dTarget && toggleD2dBrush) return true;
    if (!toggleD2dFactory) {
        if (FAILED(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, __uuidof(ID2D1Factory), nullptr,
                                     reinterpret_cast<void**>(&toggleD2dFactory)))) {
            return false;
        }
    }
    const auto props = D2D1::RenderTargetProperties(
        D2D1_RENDER_TARGET_TYPE_SOFTWARE,
        D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_IGNORE),
        96.0f, 96.0f
    );
    if (FAILED(toggleD2dFactory->CreateDCRenderTarget(&props, &toggleD2dTarget))) {
        toggleD2dTarget.Reset();
        return false;
    }
    if (FAILED(toggleD2dTarget->CreateSolidColorBrush(D2D1::ColorF(D2D1::ColorF::White), &toggleD2dBrush))) {
        toggleD2dTarget.Reset();
        return false;
    }
    toggleD2dTarget->SetAntialiasMode(D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
    return true;
}

static float clamp01(float v) {
    return v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v);
}

static COLORREF blendColor(COLORREF a, COLORREF b, float t) {
    return RGB(
        static_cast<BYTE>(GetRValue(a) + (GetRValue(b) - GetRValue(a)) * t + 0.5f),
        static_cast<BYTE>(GetGValue(a) + (GetGValue(b) - GetGValue(a)) * t + 0.5f),
        static_cast<BYTE>(GetBValue(a) + (GetBValue(b) - GetBValue(a)) * t + 0.5f)
    );
}

COLORREF surfaceBg() {
    return toColorRef(state.palette.window_bg);
}

COLORREF fieldBg() {
    return state.palette.is_dark ? RGB(50, 50, 50) : RGB(255, 255, 255);
}

static COLORREF hoverBg() {
    return blendColor(surfaceBg(), toColorRef(state.palette.text_primary), state.palette.is_dark ? 0.085f : 0.065f);
}

static COLORREF selectionBg() {
    return blendColor(surfaceBg(), toColorRef(state.palette.text_primary), state.palette.is_dark ? 0.145f : 0.11f);
}

static COLORREF pressedBg() {
    return blendColor(surfaceBg(), toColorRef(state.palette.text_primary), state.palette.is_dark ? 0.24f : 0.19f);
}

static COLORREF focusBorder() {
    return blendColor(surfaceBg(), toColorRef(state.palette.text_primary), 0.52f);
}

static void fillSolid(HDC dc, const RECT& rc, COLORREF color) {
    SetDCBrushColor(dc, color);
    FillRect(dc, &rc, reinterpret_cast<HBRUSH>(GetStockObject(DC_BRUSH)));
}

static void fillRoundedRect(HDC dc, RECT rc, COLORREF fill, COLORREF border, float radius) {
    if (!RectVisible(dc, &rc)) return;
    const LONG w = rc.right - rc.left;
    const LONG h = rc.bottom - rc.top;
    if (w <= 0 || h <= 0) return;

    const LONG minSide = w < h ? w : h;
    int d = static_cast<int>(fminf(radius * 2.0f, static_cast<float>(minSide)) + 0.5f);
    if (d <= 1) {
        fillSolid(dc, rc, fill);
        if (fill != border) {
            SetDCBrushColor(dc, border);
            FrameRect(dc, &rc, reinterpret_cast<HBRUSH>(GetStockObject(DC_BRUSH)));
        }
        return;
    }

    HGDIOBJ oldBrush = SelectObject(dc, GetStockObject(DC_BRUSH));
    HGDIOBJ oldPen = SelectObject(dc, GetStockObject(DC_PEN));
    SetDCBrushColor(dc, fill);
    SetDCPenColor(dc, border);
    RoundRect(dc, rc.left, rc.top, rc.right, rc.bottom, d, d);
    SelectObject(dc, oldPen);
    SelectObject(dc, oldBrush);
}

RECT editFrame(HWND edit) {
    RECT rc = {};
    if (const auto* setting = numericSetting(GetDlgCtrlID(edit))) {
        GetClientRect(state.window, &rc);
        return numericFrame(*setting, rc.right);
    }
    if (isPickerDialog() && GetDlgCtrlID(edit) == idQuery) {
        GetClientRect(state.window, &rc);
        return pickerQueryFrame(rc.right);
    }
    GetWindowRect(edit, &rc);
    MapWindowPoints(nullptr, state.window, reinterpret_cast<POINT*>(&rc), 2);
    InflateRect(&rc, px(6), px(4));
    return rc;
}

static void drawEditFrame(HDC dc, int id) {
    if (HWND edit = GetDlgItem(state.window, id); edit && IsWindowVisible(edit)) {
        COLORREF border = toColorRef(state.palette.border);
        if (GetFocus() == edit) {
            border = isPickerDialog() ? blendColor(border, toColorRef(state.palette.text_primary), 0.18f) : focusBorder();
        }
        fillRoundedRect(dc, editFrame(edit), fieldBg(), border, static_cast<float>(px(5)));
    }
}

static void drawNumericSetting(HDC dc, const NumericSetting& setting, int width) {
    drawEditFrame(dc, setting.edit);
    const RECT frame = numericFrame(setting, width);
    const int divider = frame.right - px(27);
    const COLORREF border = toColorRef(state.palette.border);
    fillSolid(dc, { divider, frame.top + px(5), divider + 1, frame.bottom - px(5) }, border);
    RECT mark = { frame.left + px(8), frame.top, frame.left + px(29), frame.bottom };
    HGDIOBJ old = SelectObject(dc, state.font);
    SetTextColor(dc, toColorRef(state.palette.text_muted));
    DrawTextW(dc, setting.mark, -1, &mark, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
    SelectObject(dc, old);
}

void paintDialogBackground(HDC dc, RECT client) {
    FillRect(dc, &client, state.bgBrush);
    const COLORREF border = toColorRef(state.palette.border);
    const COLORREF ink = toColorRef(state.palette.text_primary);
    const COLORREF muted = toColorRef(state.palette.text_muted);

    SetDCBrushColor(dc, border);
    FrameRect(dc, &client, reinterpret_cast<HBRUSH>(GetStockObject(DC_BRUSH)));

    SetBkMode(dc, TRANSPARENT);

    if (isPickerDialog()) {
        drawEditFrame(dc, idQuery);
        if (state.itemCount == 0 && state.kind != SWEEP_DIALOG_PROJECT_SEARCH) {
            RECT emptyRc = { px(20), px(64), client.right - px(20), px(110) };
            HGDIOBJ old = SelectObject(dc, state.font);
            SetTextColor(dc, muted);
            DrawTextW(dc, L"No matching results", -1, &emptyRc, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            SelectObject(dc, old);
        }

        const int footerTop = client.bottom - px(36);
        fillSolid(dc, { px(14), footerTop, client.right - px(14), footerTop + 1 }, border);

        RECT footRc = { px(18), client.bottom - px(34), client.right - px(18), client.bottom - px(6) };
        HGDIOBJ old = SelectObject(dc, state.smallFont);
        SetTextColor(dc, muted);
        const wchar_t* status = state.kind == SWEEP_DIALOG_PROJECT_SEARCH ? state.description : L"\u2191 \u2193  Navigate";
        DrawTextW(dc, status, -1, &footRc, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        DrawTextW(dc, L"Enter  Select     Esc  Close", -1, &footRc, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        SelectObject(dc, old);
        return;
    }
    if (state.kind == SWEEP_DIALOG_QUICK_INPUT) {
        drawEditFrame(dc, idQuery);
        return;
    }

    if (state.kind == SWEEP_DIALOG_FIND_REPLACE) {
        drawEditFrame(dc, idQuery);
        if (state.findReplaceMode) {
            drawEditFrame(dc, idReplace);
        }
        return;
    }

    if (state.kind == SWEEP_DIALOG_SETTINGS) {
        RECT titleRc = { px(24), px(16), client.right - px(60), px(46) };
        HGDIOBJ old = SelectObject(dc, state.headingFont);
        SetTextColor(dc, ink);
        DrawTextW(dc, L"Settings", -1, &titleRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
        SelectObject(dc, old);

        const int rowLeft = px(24);
        const int rowRight = client.right - px(24);
        fillSolid(dc, { rowLeft, px(96), rowRight, px(96) + 1 }, border);
        const int footerTop = settingsFooterTop(client.bottom);
        fillSolid(dc, { rowLeft, footerTop, rowRight, footerTop + 1 }, border);

        struct RowLabel { const wchar_t* title; const wchar_t* desc; };
        const RowLabel editorRows[] = {
            { L"Color Theme", L"Follow Windows appearance or select Dark / Light" },
            { L"Font Family", L"Monospace typeface for editor & terminal" },
            { L"Editor Font Size", L"Code font size in DIP (9 - 32)" },
            { L"Tab Size", L"Spaces per indentation level (2 - 8)" },
            { L"Insert Spaces", L"Insert spaces when pressing Tab" },
            { L"Print Width", L"Preferred maximum line length in columns (40 - 240)" },
            { L"Print Width Guide", L"Show a vertical guide at the print width column" },
            { L"Word Wrap", L"Wrap at the window, the print width, or whichever is narrower" },
            { L"Line Numbers", L"Show line numbers beside the code" },
            { L"Active Line Highlight", L"Highlight the line that contains the cursor" },
            { L"Cursor Blink", L"Blink the cursor in the active pane" },
            { L"Mica Backdrop", L"Translucent Mica Alt backdrop on Windows 11" },
        };
        const RowLabel terminalRows[] = {
            { L"Terminal Font Size", L"Integrated ConPTY grid size in DIP (9 - 32)" },
            { L"Default Shell", L"Used when opening a new terminal" },
        };

        const RowLabel* rows = state.settingsPage == 0 ? editorRows : terminalRows;
        const int rowCount = state.settingsPage == 0 ? ARRAYSIZE(editorRows) : ARRAYSIZE(terminalRows);

        for (int i = 0; i < rowCount; ++i) {
            const int ry = settingsRowTop(i);
            if (i > 0) {
                fillSolid(dc, { rowLeft, ry, rowRight, ry + 1 }, border);
            }
            const RECT labels = { rowLeft, ry + px(4), rowLeft + px(340), ry + px(40) };
            if (!RectVisible(dc, &labels)) continue;
            RECT tRc = { rowLeft, ry + px(4), rowLeft + px(340), ry + px(22) };
            RECT dRc = { rowLeft, ry + px(22), rowLeft + px(340), ry + px(40) };
            HGDIOBJ o1 = SelectObject(dc, state.font);
            if (rows[i].title) {
                SetTextColor(dc, ink);
                DrawTextW(dc, rows[i].title, -1, &tRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
            }
            SelectObject(dc, state.smallFont);
            SetTextColor(dc, muted);
            DrawTextW(dc, rows[i].desc, -1, &dRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
            SelectObject(dc, o1);
        }
        for (const auto& setting : numericSettings) {
            if (state.settingsPage == setting.page) drawNumericSetting(dc, setting, client.right);
        }
        if (state.settingsPage == 1) {
            fillSolid(dc, { rowLeft, px(194), rowRight, px(194) + 1 }, border);
            drawEditFrame(dc, idShellName);
            drawEditFrame(dc, idShellPath);
            drawEditFrame(dc, idShellArgs);
        }
        return;
    }

    if (state.kind == SWEEP_DIALOG_WORKSPACE_TRUST) {
        RECT titleRc = { px(24), px(20), client.right - px(24), px(50) };
        HGDIOBJ old = SelectObject(dc, state.headingFont);
        SetTextColor(dc, ink);
        DrawTextW(dc, state.title, -1, &titleRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
        SelectObject(dc, old);

        drawEditFrame(dc, idTrustPath);
        const int footer = client.bottom - px(64);
        fillSolid(dc, { px(24), footer, client.right - px(24), footer + 1 }, border);
        return;
    }

    if (isConfirmationDialog()) {
        RECT titleRc = { px(24), px(20), client.right - px(24), px(50) };
        HGDIOBJ old = SelectObject(dc, state.headingFont);
        SetTextColor(dc, ink);
        DrawTextW(dc, state.title, -1, &titleRc, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
        SelectObject(dc, state.font);
        SetTextColor(dc, muted);
        RECT descRc = { px(24), px(56), client.right - px(24), client.bottom - px(68) };
        DrawTextW(dc, state.description, -1, &descRc, DT_WORDBREAK | DT_NOPREFIX);
        SelectObject(dc, old);
    }
}

static void drawListItemRow(HDC dc, int idx, const RECT& itemRect) {
    if (idx < 0 || static_cast<size_t>(idx) >= state.itemCount) return;
    const ItemData& item = state.items[idx];
    const bool selected = (idx == state.selectedListIndex);
    const bool hovered = (!selected && idx == state.hoveredListIndex);

    if (selected || hovered) {
        RECT row = itemRect;
        InflateRect(&row, -px(2), -px(1));
        const COLORREF fill = selected ? selectionBg() : hoverBg();
        fillRoundedRect(dc, row, fill, fill, static_cast<float>(px(5)));
    }

    SetBkMode(dc, TRANSPARENT);
    RECT label = itemRect;
    label.left += px(10);
    label.right -= px(10);
    HGDIOBJ old = SelectObject(dc, state.font);
    if (item.detail[0]) {
        SelectObject(dc, state.smallFont);
        SIZE size = {};
        GetTextExtentPoint32W(dc, item.detail, static_cast<int>(wcslen(item.detail)), &size);
        RECT detail = label;
        const LONG maxWidth = (detail.right - detail.left) / 2;
        const LONG textW = size.cx < maxWidth ? size.cx : maxWidth;
        if (state.kind == SWEEP_DIALOG_COMMAND_PALETTE) {
            RECT cap = { detail.right - textW - px(12), itemRect.top + px(6), detail.right, itemRect.bottom - px(6) };
            fillRoundedRect(dc, cap, fieldBg(), toColorRef(state.palette.border), static_cast<float>(px(4)));
            detail = cap;
            SetTextColor(dc, toColorRef(state.palette.text_muted));
            DrawTextW(dc, item.detail, -1, &detail, DT_SINGLELINE | DT_VCENTER | DT_CENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
            label.right = cap.left - px(12);
        } else {
            detail.left = detail.right - textW;
            SetTextColor(dc, toColorRef(state.palette.text_muted));
            const UINT ellipsis = state.kind == SWEEP_DIALOG_PROJECT_SEARCH ? DT_PATH_ELLIPSIS : DT_END_ELLIPSIS;
            DrawTextW(dc, item.detail, -1, &detail, DT_SINGLELINE | DT_VCENTER | DT_RIGHT | ellipsis | DT_NOPREFIX);
            label.right = detail.left - px(14);
        }
    }
    SelectObject(dc, state.font);
    SetTextColor(dc, toColorRef(state.palette.text_primary));
    DrawTextW(dc, item.label, -1, &label, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
    SelectObject(dc, old);
}

ListScrollMetrics computeListScrollMetrics(float viewportW, float viewportH, float scrollDip, float hoverT) {
    constexpr float hitThickness = 12.0f;
    constexpr float trackThickness = 9.0f;
    constexpr float minThumb = 28.0f;
    constexpr float topPad = 4.0f;
    constexpr float bottomPad = 4.0f;

    const float contentLen = static_cast<float>(state.itemCount) * listRowHeightDip;
    const float maxScroll = fmaxf(contentLen - viewportH, 0.0f);
    const bool scrollable = contentLen > viewportH + 1.0f && viewportH > 48.0f;
    const float trackX = viewportW - trackThickness - 1.0f;
    const float trackY = topPad;
    const float trackW = trackThickness;
    const float trackH = fmaxf(viewportH - topPad - bottomPad, 1.0f);
    const float clampedHover = clamp01(hoverT);
    const float thickness = 4.0f + 3.0f * clampedHover;
    const float thumbH = fminf(fmaxf(trackH * (viewportH / fmaxf(contentLen, 1.0f)), minThumb), trackH);
    const float ratio = maxScroll > 0.0f ? clamp01(scrollDip / maxScroll) : 0.0f;

    return {
        .hitX = viewportW - hitThickness,
        .hitW = hitThickness,
        .trackX = trackX,
        .trackY = trackY,
        .trackW = trackW,
        .trackH = trackH,
        .thumbX = trackX + trackW - thickness - 1.0f,
        .thumbY = trackY + (trackH - thumbH) * ratio,
        .thumbW = thickness,
        .thumbH = thumbH,
        .maxScroll = maxScroll,
        .viewportH = viewportH,
        .scrollable = scrollable,
    };
}

static void paintListScrollbar(HDC dc, const ListScrollMetrics& m) {
    if (!m.scrollable) return;
    const float h = clamp01(state.listScrollHoverT);
    const float act = clamp01(state.listScrollActivityT);
    const COLORREF paneBg = surfaceBg();
    const COLORREF ink = toColorRef(state.palette.text_primary);
    const COLORREF muted = toColorRef(state.palette.text_muted);
    const COLORREF border = toColorRef(state.palette.border);

    COLORREF underThumb = paneBg;
    if (h > 0.02f) {
        const COLORREF trackBase = blendColor(paneBg, ink, 0.045f);
        const COLORREF trackFill = blendColor(paneBg, trackBase, (125.0f / 255.0f) * h);
        const COLORREF trackBorder = blendColor(paneBg, border, (70.0f / 255.0f) * h);
        RECT tr = { px(m.trackX), px(m.trackY), px(m.trackX + m.trackW), px(m.trackY + m.trackH) };
        if (tr.right <= tr.left) tr.right = tr.left + 1;
        if (tr.bottom <= tr.top) tr.bottom = tr.top + 1;
        fillRoundedRect(dc, tr, trackFill, trackBorder, static_cast<float>(px(4.5f)));
        underThumb = trackFill;
    }

    const float restAlpha = (58.0f + 52.0f * act) / 255.0f;
    const float alpha = state.listScrollDragging ? (220.0f / 255.0f) : (restAlpha + ((168.0f / 255.0f) - restAlpha) * h);
    const COLORREF thumbBase = state.listScrollDragging ? ink : blendColor(muted, ink, 0.45f * h);
    const COLORREF thumbFill = blendColor(underThumb, thumbBase, clamp01(alpha));

    RECT th = { px(m.thumbX), px(m.thumbY), px(m.thumbX + m.thumbW), px(m.thumbY + m.thumbH) };
    if (th.right <= th.left) th.right = th.left + 1;
    if (th.bottom <= th.top) th.bottom = th.top + 1;
    fillRoundedRect(dc, th, thumbFill, thumbFill, static_cast<float>(th.right - th.left) * 0.5f);
}

static HDC listPaintDc = nullptr;
static HBITMAP listPaintBitmap = nullptr;
static SIZE listPaintSize = {};

void releaseListPaintBuffer() {
    if (listPaintDc) DeleteDC(listPaintDc);
    if (listPaintBitmap) DeleteObject(listPaintBitmap);
    listPaintDc = nullptr;
    listPaintBitmap = nullptr;
    listPaintSize = {};
}

static HDC listPaintBuffer(HDC dc, LONG width, LONG height) {
    if (listPaintDc && listPaintSize.cx == width && listPaintSize.cy == height) return listPaintDc;

    releaseListPaintBuffer();
    listPaintDc = CreateCompatibleDC(dc);
    listPaintBitmap = listPaintDc ? CreateCompatibleBitmap(dc, width, height) : nullptr;
    if (!listPaintBitmap || !SelectObject(listPaintDc, listPaintBitmap)) {
        releaseListPaintBuffer();
        return dc;
    }
    listPaintSize = { width, height };
    return listPaintDc;
}

void paintDialogList(HDC dc, HWND list) {
    RECT rc = {};
    GetClientRect(list, &rc);
    if (rc.right <= 0 || rc.bottom <= 0) return;

    HDC targetDc = listPaintBuffer(dc, rc.right, rc.bottom);
    FillRect(targetDc, &rc, state.bgBrush);

    const float viewportW = static_cast<float>(rc.right) / state.scale;
    const float viewportH = static_cast<float>(rc.bottom) / state.scale;
    const ListScrollMetrics m = computeListScrollMetrics(viewportW, viewportH, state.listScrollY, state.listScrollHoverT);
    const LONG rowRight = m.scrollable ? (rc.right - px(12.0f)) : rc.right;

    if (state.itemCount > 0) {
        // Round the translation once so rows keep their height at fractional DPI.
        const int scrollPx = px(state.listScrollY);
        const int first = listRowAtPixel(scrollPx);
        int last = listRowAtPixel(scrollPx + rc.bottom - 1);
        const int maxIdx = static_cast<int>(state.itemCount) - 1;
        if (last > maxIdx) last = maxIdx;
        for (int i = first; i <= last; ++i) {
            const int top = px(static_cast<float>(i) * listRowHeightDip) - scrollPx;
            const int bottom = px(static_cast<float>(i + 1) * listRowHeightDip) - scrollPx;
            RECT rowRc = { 0, top, rowRight, bottom };
            drawListItemRow(targetDc, i, rowRc);
        }
    }

    paintListScrollbar(targetDc, m);

    if (targetDc != dc) BitBlt(dc, 0, 0, rc.right, rc.bottom, targetDc, 0, 0, SRCCOPY);
}

static void drawToggleSwitch(const DRAWITEMSTRUCT& dis, bool checked, bool hovered, bool pressed, bool focused) {
    const COLORREF bg = surfaceBg();
    const COLORREF ink = toColorRef(state.palette.text_primary);
    const COLORREF muted = toColorRef(state.palette.text_muted);

    const COLORREF accent = toColorRef(state.palette.accent);
    const COLORREF trackFill = checked
        ? (pressed ? blendColor(accent, bg, 0.23f) : hovered ? blendColor(accent, ink, 0.14f) : accent)
        : (pressed ? pressedBg() : hovered ? hoverBg() : fieldBg());
    const COLORREF trackStroke = checked
        ? trackFill
        : (hovered || pressed ? blendColor(muted, ink, 0.25f) : muted);
    const COLORREF thumbFill = checked
        ? bg
        : (hovered || pressed ? ink : blendColor(muted, ink, 0.35f));

    const float s = state.scale > 0.0f ? state.scale : 1.0f;
    const float rcW = static_cast<float>(dis.rcItem.right - dis.rcItem.left);
    const float rcH = static_cast<float>(dis.rcItem.bottom - dis.rcItem.top);
    const float trackW = 40.0f * s;
    const float trackH = 20.0f * s;
    const float tx = rcW - trackW - 2.0f * s;
    const float ty = (rcH - trackH) * 0.5f;

    if (ensureDialogD2d() && SUCCEEDED(toggleD2dTarget->BindDC(dis.hDC, &dis.rcItem))) {
        toggleD2dTarget->BeginDraw();
        toggleD2dTarget->Clear(d2dColor(bg));

        const float radius = trackH * 0.5f;
        if (focused) {
            const float pad = 2.0f * s;
            toggleD2dBrush->SetColor(d2dColor(focusBorder()));
            toggleD2dTarget->DrawRoundedRectangle(
                D2D1::RoundedRect(D2D1::RectF(tx - pad, ty - pad, tx + trackW + pad, ty + trackH + pad),
                                  radius + pad, radius + pad),
                toggleD2dBrush.Get(), 1.25f * s
            );
        }

        const D2D1_ROUNDED_RECT track = D2D1::RoundedRect(D2D1::RectF(tx, ty, tx + trackW, ty + trackH), radius, radius);
        toggleD2dBrush->SetColor(d2dColor(trackFill));
        toggleD2dTarget->FillRoundedRectangle(track, toggleD2dBrush.Get());
        if (!checked) {
            const float halfStroke = 0.6f * s;
            const D2D1_ROUNDED_RECT borderTrack = D2D1::RoundedRect(
                D2D1::RectF(tx + halfStroke, ty + halfStroke, tx + trackW - halfStroke, ty + trackH - halfStroke),
                radius - halfStroke, radius - halfStroke
            );
            toggleD2dBrush->SetColor(d2dColor(trackStroke));
            toggleD2dTarget->DrawRoundedRectangle(borderTrack, toggleD2dBrush.Get(), 1.2f * s);
        }

        const float knobH = (hovered || pressed ? 13.0f : 12.0f) * s;
        const float knobW = (pressed ? 15.0f : (hovered ? 13.0f : 12.0f)) * s;
        const float knobR = knobH * 0.5f;
        const float margin = 4.0f * s;
        const float kx = checked ? (tx + trackW - margin - knobW) : (tx + margin);
        const float ky = ty + (trackH - knobH) * 0.5f;
        toggleD2dBrush->SetColor(d2dColor(thumbFill));
        toggleD2dTarget->FillRoundedRectangle(
            D2D1::RoundedRect(D2D1::RectF(kx, ky, kx + knobW, ky + knobH), knobR, knobR),
            toggleD2dBrush.Get()
        );

        if (FAILED(toggleD2dTarget->EndDraw())) {
            toggleD2dBrush.Reset();
            toggleD2dTarget.Reset();
        }
        return;
    }

    // GDI fallback if D2D DC target is unavailable.
    FillRect(dis.hDC, &dis.rcItem, state.bgBrush);
    RECT trackRc = {
        dis.rcItem.left + static_cast<LONG>(tx + 0.5f),
        dis.rcItem.top + static_cast<LONG>(ty + 0.5f),
        dis.rcItem.left + static_cast<LONG>(tx + trackW + 0.5f),
        dis.rcItem.top + static_cast<LONG>(ty + trackH + 0.5f),
    };
    fillRoundedRect(dis.hDC, trackRc, trackFill, trackStroke, trackH * 0.5f);
    const LONG kd = static_cast<LONG>(12.0f * s + 0.5f);
    const LONG km = static_cast<LONG>(4.0f * s + 0.5f);
    const LONG kl = checked ? (trackRc.right - km - kd) : (trackRc.left + km);
    const LONG kt = trackRc.top + ((trackRc.bottom - trackRc.top) - kd) / 2;
    fillRoundedRect(dis.hDC, { kl, kt, kl + kd, kt + kd }, thumbFill, thumbFill, static_cast<float>(kd) * 0.5f);
}

static bool ensureRoundedGlyphStroke() {
    if (!ensureDialogD2d()) return false;
    if (roundedGlyphStroke) return true;
    const auto style = D2D1::StrokeStyleProperties(D2D1_CAP_STYLE_ROUND, D2D1_CAP_STYLE_ROUND,
        D2D1_CAP_STYLE_FLAT, D2D1_LINE_JOIN_ROUND);
    return SUCCEEDED(toggleD2dFactory->CreateStrokeStyle(style, nullptr, 0, &roundedGlyphStroke));
}

static bool drawStepChevron(HDC dc, RECT bounds, bool up, COLORREF fill, COLORREF ink) {
    if (!ensureRoundedGlyphStroke()) return false;
    if (!stepChevron) {
        SweepComPtr<ID2D1PathGeometry> geometry;
        SweepComPtr<ID2D1GeometrySink> sink;
        if (FAILED(toggleD2dFactory->CreatePathGeometry(&geometry)) || FAILED(geometry->Open(&sink))) return false;
        sink->BeginFigure(D2D1::Point2F(-4.2f, -1.9f), D2D1_FIGURE_BEGIN_HOLLOW);
        sink->AddLine(D2D1::Point2F(0.0f, 1.9f));
        sink->AddLine(D2D1::Point2F(4.2f, -1.9f));
        sink->EndFigure(D2D1_FIGURE_END_OPEN);
        if (FAILED(sink->Close())) return false;
        stepChevron = geometry;
    }
    // Keep the focus outline outside the D2D surface, which clears on each draw.
    InflateRect(&bounds, -px(3), -px(2));
    if (FAILED(toggleD2dTarget->BindDC(dc, &bounds))) return false;
    const float s = state.scale;
    toggleD2dTarget->BeginDraw();
    toggleD2dTarget->Clear(d2dColor(fill));
    toggleD2dTarget->SetTransform(D2D1::Matrix3x2F::Scale(s, up ? -s : s) *
        D2D1::Matrix3x2F::Translation((bounds.right - bounds.left) * 0.5f, (bounds.bottom - bounds.top) * 0.5f));
    toggleD2dBrush->SetColor(d2dColor(ink));
    toggleD2dTarget->DrawGeometry(stepChevron.Get(), toggleD2dBrush.Get(), 1.4f, roundedGlyphStroke.Get());
    toggleD2dTarget->SetTransform(D2D1::Matrix3x2F::Identity());
    if (SUCCEEDED(toggleD2dTarget->EndDraw())) return true;
    toggleD2dBrush.Reset();
    toggleD2dTarget.Reset();
    return false;
}

static bool drawCheckMark(HDC dc, RECT bounds, COLORREF fill, COLORREF ink) {
    // Leave the rounded checkbox border outside the surface that Direct2D clears.
    InflateRect(&bounds, -px(2), -px(2));
    if (!ensureRoundedGlyphStroke() || FAILED(toggleD2dTarget->BindDC(dc, &bounds))) return false;
    const float s = state.scale;
    toggleD2dTarget->BeginDraw();
    toggleD2dTarget->Clear(d2dColor(fill));
    toggleD2dTarget->SetTransform(D2D1::Matrix3x2F::Scale(s, s) *
        D2D1::Matrix3x2F::Translation((bounds.right - bounds.left) * 0.5f, (bounds.bottom - bounds.top) * 0.5f));
    toggleD2dBrush->SetColor(d2dColor(ink));
    const auto bend = D2D1::Point2F(-1.35f, 2.45f);
    toggleD2dTarget->DrawLine(D2D1::Point2F(-3.85f, 0.0f), bend, toggleD2dBrush.Get(), 1.6f, roundedGlyphStroke.Get());
    toggleD2dTarget->DrawLine(bend, D2D1::Point2F(3.75f, -2.65f), toggleD2dBrush.Get(), 1.6f, roundedGlyphStroke.Get());
    toggleD2dTarget->SetTransform(D2D1::Matrix3x2F::Identity());
    if (SUCCEEDED(toggleD2dTarget->EndDraw())) return true;
    toggleD2dBrush.Reset();
    toggleD2dTarget.Reset();
    return false;
}

static void drawShellOption(const DRAWITEMSTRUCT& dis, const ShellOption& shell, bool hovered, bool pressed, bool focused) {
    const COLORREF ink = toColorRef(state.palette.text_primary);
    const COLORREF muted = toColorRef(state.palette.text_muted);
    const COLORREF border = toColorRef(state.palette.border);
    const RECT bounds = dis.rcItem;
    FillRect(dis.hDC, &bounds, state.bgBrush);
    if (hovered || pressed || focused) {
        const COLORREF fill = pressed ? pressedBg() : hovered ? hoverBg() : surfaceBg();
        fillRoundedRect(dis.hDC, bounds, fill, focused ? focusBorder() : fill, static_cast<float>(px(5)));
    }

    const int size = px(15);
    const int x = bounds.left + px(8), y = (bounds.top + bounds.bottom - size) / 2;
    RECT box = { x, y, x + size, y + size };
    const COLORREF boxFill = shell.enabled ? selectionBg() : fieldBg();
    fillRoundedRect(dis.hDC, box, boxFill, shell.enabled ? focusBorder() : border, static_cast<float>(px(3)));
    if (shell.enabled && !drawCheckMark(dis.hDC, box, boxFill, ink)) {
        const POINT check[] = { { x + px(3.5f), y + px(7.5f) }, { x + px(6.0f), y + px(10.0f) }, { x + px(11.25f), y + px(4.85f) } };
        if (HPEN pen = CreatePen(PS_SOLID, px(1.6f), ink)) {
            HGDIOBJ old = SelectObject(dis.hDC, pen);
            Polyline(dis.hDC, check, ARRAYSIZE(check));
            SelectObject(dis.hDC, old);
            DeleteObject(pen);
        }
    }
    RECT text = { box.right + px(9), bounds.top, bounds.right - px(8), bounds.bottom };
    SetBkMode(dis.hDC, TRANSPARENT);
    SetTextColor(dis.hDC, shell.enabled ? ink : muted);
    HGDIOBJ old = SelectObject(dis.hDC, state.font);
    DrawTextW(dis.hDC, shell.label, -1, &text, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
    SelectObject(dis.hDC, old);
}

static void drawButtonItem(const DRAWITEMSTRUCT& dis) {
    const int id = static_cast<int>(dis.CtlID);
    const bool pressed = (dis.itemState & ODS_SELECTED) != 0;
    const bool focused = (dis.itemState & ODS_FOCUS) || GetFocus() == dis.hwndItem;
    const bool hovered = state.hoveredControl == dis.hwndItem;
    const int option = id - idShellOptionFirst;
    if (option >= 0 && static_cast<size_t>(option) < state.shellCount) {
        drawShellOption(dis, state.shells[option], hovered, pressed, focused);
        return;
    }
    if (const auto* setting = numericSetting(id); setting && id != setting->edit) {
        const RECT bounds = dis.rcItem;
        const COLORREF ink = toColorRef(state.palette.text_primary);
        const COLORREF fill = blendColor(fieldBg(), ink, pressed ? 0.18f : hovered ? 0.09f : 0.0f);
        fillSolid(dis.hDC, bounds, fieldBg());
        if (pressed || hovered || focused) fillRoundedRect(dis.hDC, bounds, fill, focused ? focusBorder() : fill, static_cast<float>(px(3)));
        const bool up = id == setting->up;
        const COLORREF arrowInk = hovered || focused ? ink : toColorRef(state.palette.text_muted);
        if (drawStepChevron(dis.hDC, bounds, up, fill, arrowInk)) return;
        const int x = (bounds.left + bounds.right) / 2, y = (bounds.top + bounds.bottom) / 2;
        const int dx = px(3.2f), dy = up ? px(1.5f) : -px(1.5f);
        const POINT arrow[] = { { x - dx, y + dy }, { x, y - dy }, { x + dx, y + dy } };
        if (HPEN pen = CreatePen(PS_SOLID, px(1.2f), arrowInk)) {
            HGDIOBJ old = SelectObject(dis.hDC, pen);
            Polyline(dis.hDC, arrow, ARRAYSIZE(arrow));
            SelectObject(dis.hDC, old);
            DeleteObject(pen);
        }
        return;
    }
    for (const auto& check : settingsCheckBoxes) {
        if (id == check.id) {
            drawToggleSwitch(dis, state.settings.*check.value, hovered, pressed, focused);
            return;
        }
    }
    const COLORREF ink = toColorRef(state.palette.text_primary);
    const COLORREF border = focused ? focusBorder() : toColorRef(state.palette.border);
    FillRect(dis.hDC, &dis.rcItem, state.bgBrush);

    const bool primary = id == idSaveClose || id == idTrustFolder || id == idFindNext || id == idShellAdd ||
        (id == idClose && state.kind == SWEEP_DIALOG_SETTINGS);
    const bool pageTab = id == idPageEditor || id == idPageTerminal;
    bool isToggleOn = false;
    if (id == idPageEditor) isToggleOn = (state.settingsPage == 0);
    else if (id == idPageTerminal) isToggleOn = (state.settingsPage == 1);
    else if (id == idCaseToggle) isToggleOn = state.findCaseSensitive;

    const COLORREF fill = pressed ? pressedBg() : (primary || isToggleOn)
        ? (hovered ? blendColor(selectionBg(), ink, 0.06f) : selectionBg())
        : hovered ? hoverBg() : pageTab || id == idClose ? surfaceBg() : fieldBg();
    const COLORREF stroke = focused || (!pageTab && id != idClose && !isToggleOn) ? border : fill;
    if (fill != surfaceBg() || stroke != fill) {
        fillRoundedRect(dis.hDC, dis.rcItem, fill, stroke, static_cast<float>(px(5)));
    }

    wchar_t text[128] = {};
    if (id != idCaseToggle) GetWindowTextW(dis.hwndItem, text, ARRAYSIZE(text));
    SetBkMode(dis.hDC, TRANSPARENT);
    const bool emphasized = state.boldFont && state.kind != SWEEP_DIALOG_SETTINGS && (primary || isToggleOn);
    HGDIOBJ old = SelectObject(dis.hDC, emphasized ? state.boldFont : state.font);
    SetTextColor(dis.hDC, ink);
    RECT tRc = dis.rcItem;
    DrawTextW(dis.hDC, id == idCaseToggle ? L"Aa" : text, -1, &tRc,
              DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
    SelectObject(dis.hDC, old);
}

void paintComboControl(HDC dc, HWND combo) {
    RECT rc = {};
    GetClientRect(combo, &rc);
    FillRect(dc, &rc, state.bgBrush);
    const bool dropped = SendMessageW(combo, CB_GETDROPPEDSTATE, 0, 0) != FALSE;
    const COLORREF fill = dropped ? selectionBg() : state.hoveredControl == combo ? hoverBg() : fieldBg();
    const COLORREF border = GetFocus() == combo || dropped ? focusBorder() : toColorRef(state.palette.border);
    fillRoundedRect(dc, rc, fill, border, static_cast<float>(px(5)));

    const COLORREF muted = toColorRef(state.palette.text_muted);
    {
        const int penW = px(1.25f) > 1 ? px(1.25f) : 1;
        HPEN pen = CreatePen(PS_SOLID, penW, muted);
        HGDIOBJ oldPen = SelectObject(dc, pen);
        const int cx = rc.right - px(13.0f);
        const int cy = rc.bottom / 2;
        const POINT arrow[] = {
            { cx - px(3.5f), cy - px(1.5f) }, { cx, cy + px(2.0f) }, { cx + px(3.5f), cy - px(1.5f) },
        };
        Polyline(dc, arrow, ARRAYSIZE(arrow));
        SelectObject(dc, oldPen);
        DeleteObject(pen);
    }

    wchar_t text[256] = {};
    GetWindowTextW(combo, text, ARRAYSIZE(text));
    rc.left += px(10);
    rc.right -= px(24);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, toColorRef(state.palette.text_primary));
    HGDIOBJ old = SelectObject(dc, state.font);
    DrawTextW(dc, text, -1, &rc, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
    SelectObject(dc, old);
}

static void drawComboItem(const DRAWITEMSTRUCT& dis) {
    RECT rc = dis.rcItem;
    const bool selected = (dis.itemState & ODS_SELECTED) != 0;
    const COLORREF fill = selected ? selectionBg() : fieldBg();
    fillSolid(dis.hDC, rc, fill);
    if (dis.itemID == static_cast<UINT>(-1)) return;
    wchar_t text[256] = {};
    SendMessageW(dis.hwndItem, CB_GETLBTEXT, dis.itemID, reinterpret_cast<LPARAM>(text));
    rc.left += px(10);
    rc.right -= px(10);
    SetBkMode(dis.hDC, TRANSPARENT);
    SetTextColor(dis.hDC, toColorRef(state.palette.text_primary));
    HGDIOBJ old = SelectObject(dis.hDC, state.font);
    DrawTextW(dis.hDC, text, -1, &rc, DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);
    SelectObject(dis.hDC, old);
}

void drawOwnerItem(const DRAWITEMSTRUCT& dis) {
    if (dis.CtlType == ODT_COMBOBOX) {
        drawComboItem(dis);
    } else if (dis.CtlType == ODT_BUTTON) {
        drawButtonItem(dis);
    }
}

} // namespace sweep::dialog
