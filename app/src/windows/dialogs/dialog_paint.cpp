#include "dialog_internal.h"
#include <math.h>

namespace sweep::dialog {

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
    return toColorRef(state.palette.pane_bg);
}

COLORREF fieldBg() {
    return blendColor(surfaceBg(), toColorRef(state.palette.text_primary), state.palette.is_dark ? 0.045f : 0.035f);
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
    GetWindowRect(edit, &rc);
    MapWindowPoints(nullptr, state.window, reinterpret_cast<POINT*>(&rc), 2);
    InflateRect(&rc, px(6), px(4));
    return rc;
}

static void drawEditFrame(HDC dc, int id) {
    if (HWND edit = GetDlgItem(state.window, id); edit && IsWindowVisible(edit)) {
        const COLORREF border = GetFocus() == edit ? focusBorder() : toColorRef(state.palette.border);
        fillRoundedRect(dc, editFrame(edit), fieldBg(), border, static_cast<float>(px(5)));
    }
}

void paintDialogBackground(HDC dc, RECT client) {
    FillRect(dc, &client, state.bgBrush);
    const COLORREF border = toColorRef(state.palette.border);
    const COLORREF ink = toColorRef(state.palette.text_primary);
    const COLORREF muted = toColorRef(state.palette.text_muted);

    SetDCBrushColor(dc, border);
    FrameRect(dc, &client, reinterpret_cast<HBRUSH>(GetStockObject(DC_BRUSH)));

    SetBkMode(dc, TRANSPARENT);

    if (state.kind == SWEEP_DIALOG_COMMAND_PALETTE || state.kind == SWEEP_DIALOG_QUICK_OPEN) {
        drawEditFrame(dc, idQuery);
        if (HWND edit = GetDlgItem(state.window, idQuery)) {
            const RECT frame = editFrame(edit);
            const int cy = (frame.top + frame.bottom) / 2;
            const int penW = px(1.3f) > 1 ? px(1.3f) : 1;
            HPEN pen = CreatePen(PS_SOLID, penW, muted);
            HGDIOBJ oldPen = SelectObject(dc, pen);
            HGDIOBJ oldBrush = SelectObject(dc, GetStockObject(NULL_BRUSH));
            if (state.kind == SWEEP_DIALOG_COMMAND_PALETTE) {
                const int x = frame.left + px(12.0f);
                const POINT chevron[] = {
                    { x, cy - px(3.5f) }, { x + px(4.0f), cy }, { x, cy + px(3.5f) },
                };
                Polyline(dc, chevron, ARRAYSIZE(chevron));
            } else {
                const int cx = frame.left + px(14.0f);
                Ellipse(dc, cx - px(4.0f), cy - px(4.5f), cx + px(3.5f), cy + px(3.0f));
                MoveToEx(dc, cx + px(2.5f), cy + px(2.0f), nullptr);
                LineTo(dc, cx + px(5.5f), cy + px(5.0f));
            }
            SelectObject(dc, oldBrush);
            SelectObject(dc, oldPen);
            DeleteObject(pen);
        }
        if (state.visibleCount == 0) {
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
        DrawTextW(dc, L"\u2191 \u2193  Navigate", -1, &footRc, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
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

        struct RowLabel { const wchar_t* title; const wchar_t* desc; };
        const RowLabel editorRows[] = {
            { L"Color Theme", L"Editor & terminal appearance (Dark / Light)" },
            { L"Font Family", L"Monospace typeface for editor & terminal" },
            { L"Editor Font Size", L"Code font size in DIP (9 - 32)" },
            { L"Tab Size", L"Spaces per indentation level (2 - 8)" },
            { L"Insert Spaces", L"Insert spaces when pressing Tab" },
            { L"Line Numbers", L"Display line number gutter" },
            { L"Active Line Highlight", L"Subtle background on focused line" },
            { L"Cursor Blink", L"Animate steady blink on active carets" },
        };
        const RowLabel terminalRows[] = {
            { L"Terminal Font Size", L"Integrated ConPTY grid size in DIP (9 - 32)" },
        };

        const RowLabel* rows = state.settingsPage == 0 ? editorRows : terminalRows;
        const int rowCount = state.settingsPage == 0 ? 8 : 1;
        const int rowH = px(44);
        const int startY = px(102);

        for (int i = 0; i < rowCount; ++i) {
            const int ry = startY + i * rowH;
            if (i > 0) {
                fillSolid(dc, { rowLeft, ry, rowRight, ry + 1 }, border);
            }
            const RECT labels = { rowLeft, ry + px(4), rowLeft + px(340), ry + px(40) };
            if (!RectVisible(dc, &labels)) continue;
            RECT tRc = { rowLeft, ry + px(4), rowLeft + px(340), ry + px(22) };
            RECT dRc = { rowLeft, ry + px(22), rowLeft + px(340), ry + px(40) };
            HGDIOBJ o1 = SelectObject(dc, state.boldFont);
            SetTextColor(dc, ink);
            DrawTextW(dc, rows[i].title, -1, &tRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
            SelectObject(dc, state.smallFont);
            SetTextColor(dc, muted);
            DrawTextW(dc, rows[i].desc, -1, &dRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
            SelectObject(dc, o1);
        }
        if (state.settingsPage == 0) {
            drawEditFrame(dc, idSetEdFontSize);
            drawEditFrame(dc, idSetTabSize);
        } else {
            drawEditFrame(dc, idSetTermFontSize);
            fillSolid(dc, { rowLeft, px(146), rowRight, px(146) + 1 }, border);
            drawEditFrame(dc, idShellName);
            drawEditFrame(dc, idShellPath);
            drawEditFrame(dc, idShellArgs);
        }
        return;
    }

    if (state.kind == SWEEP_DIALOG_CONFIRM_CLOSE) {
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
    if (idx < 0 || static_cast<size_t>(idx) >= state.visibleCount) return;
    const ItemData& item = state.items[state.visibleIndices[idx]];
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
            DrawTextW(dc, item.detail, -1, &detail, DT_SINGLELINE | DT_VCENTER | DT_RIGHT | DT_END_ELLIPSIS | DT_NOPREFIX);
            label.right = detail.left - px(14);
        }
    }
    SelectObject(dc, selected ? state.boldFont : state.font);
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

    const float contentLen = static_cast<float>(state.visibleCount) * listRowHeightDip;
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

void paintDialogList(HDC dc, HWND list) {
    RECT rc = {};
    GetClientRect(list, &rc);
    if (rc.right <= 0 || rc.bottom <= 0) return;

    HDC memDc = CreateCompatibleDC(dc);
    HBITMAP memBmp = memDc ? CreateCompatibleBitmap(dc, rc.right, rc.bottom) : nullptr;
    HGDIOBJ oldBmp = nullptr;
    HDC targetDc = dc;
    if (memDc && memBmp) {
        oldBmp = SelectObject(memDc, memBmp);
        targetDc = memDc;
    }

    FillRect(targetDc, &rc, state.bgBrush);

    const float viewportW = static_cast<float>(rc.right) / state.scale;
    const float viewportH = static_cast<float>(rc.bottom) / state.scale;
    const ListScrollMetrics m = computeListScrollMetrics(viewportW, viewportH, state.listScrollY, state.listScrollHoverT);
    const LONG rowRight = m.scrollable ? (rc.right - px(12.0f)) : rc.right;

    if (state.visibleCount > 0) {
        int first = static_cast<int>(floorf(state.listScrollY / listRowHeightDip));
        if (first < 0) first = 0;
        int last = static_cast<int>(floorf((state.listScrollY + viewportH) / listRowHeightDip));
        const int maxIdx = static_cast<int>(state.visibleCount) - 1;
        if (last > maxIdx) last = maxIdx;
        for (int i = first; i <= last; ++i) {
            const float topDip = static_cast<float>(i) * listRowHeightDip - state.listScrollY;
            const float bottomDip = static_cast<float>(i + 1) * listRowHeightDip - state.listScrollY;
            RECT rowRc = { 0, px(topDip), rowRight, px(bottomDip) };
            drawListItemRow(targetDc, i, rowRc);
        }
    }

    paintListScrollbar(targetDc, m);

    if (targetDc == memDc) {
        BitBlt(dc, 0, 0, rc.right, rc.bottom, memDc, 0, 0, SRCCOPY);
        SelectObject(memDc, oldBmp);
    }
    if (memBmp) DeleteObject(memBmp);
    if (memDc) DeleteDC(memDc);
}

static void drawButtonItem(const DRAWITEMSTRUCT& dis) {
    const int id = static_cast<int>(dis.CtlID);
    const bool pressed = (dis.itemState & ODS_SELECTED) != 0;
    const bool focused = (dis.itemState & ODS_FOCUS) || GetFocus() == dis.hwndItem;
    const bool hovered = state.hoveredControl == dis.hwndItem;
    const COLORREF ink = toColorRef(state.palette.text_primary);
    const COLORREF muted = toColorRef(state.palette.text_muted);
    const COLORREF border = focused ? focusBorder() : toColorRef(state.palette.border);
    FillRect(dis.hDC, &dis.rcItem, state.bgBrush);

    const bool primary = id == idSaveClose || id == idFindNext || id == idShellAdd ||
        (id == idClose && state.kind == SWEEP_DIALOG_SETTINGS);
    const bool pageTab = id == idPageEditor || id == idPageTerminal;
    bool isToggleOn = false;
    if (id == idPageEditor) isToggleOn = (state.settingsPage == 0);
    else if (id == idPageTerminal) isToggleOn = (state.settingsPage == 1);
    else if (id == idCaseToggle) isToggleOn = state.findCaseSensitive;
    else if (id == idSetInsertSpaces) isToggleOn = state.settings.insert_spaces;
    else if (id == idSetLineNumbers) isToggleOn = state.settings.show_line_numbers;
    else if (id == idSetActiveLine) isToggleOn = state.settings.highlight_active_line;
    else if (id == idSetCursorBlink) isToggleOn = state.settings.cursor_blink;

    const bool isSwitch = id >= idSetInsertSpaces && id <= idSetCursorBlink;

    if (isSwitch) {
        RECT track = dis.rcItem;
        InflateRect(&track, -px(2), -px(4));
        const COLORREF trackFill = pressed ? pressedBg() : isToggleOn
            ? blendColor(selectionBg(), ink, hovered ? 0.24f : 0.16f)
            : (hovered ? hoverBg() : fieldBg());
        fillRoundedRect(dis.hDC, track, trackFill, border, static_cast<float>(track.bottom - track.top) * 0.5f);
        const int knobD = (track.bottom - track.top) - px(6);
        const int knobX = isToggleOn ? (track.right - knobD - px(3)) : (track.left + px(3));
        RECT knob = { knobX, track.top + px(3), knobX + knobD, track.top + px(3) + knobD };
        const COLORREF knobCol = isToggleOn ? ink : muted;
        fillRoundedRect(dis.hDC, knob, knobCol, knobCol, static_cast<float>(knobD) * 0.5f);
        return;
    }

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
    HGDIOBJ old = SelectObject(dis.hDC, (primary || isToggleOn) ? state.boldFont : state.font);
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

    wchar_t text[128] = {};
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
