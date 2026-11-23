#include "dialog_internal.h"
#include <math.h>
#include <stdio.h>

namespace sweep::dialog {

COLORREF blendColor(COLORREF a, COLORREF b, float t) {
    return RGB(
        static_cast<BYTE>(GetRValue(a) + (GetRValue(b) - GetRValue(a)) * t + 0.5f),
        static_cast<BYTE>(GetGValue(a) + (GetGValue(b) - GetGValue(a)) * t + 0.5f),
        static_cast<BYTE>(GetBValue(a) + (GetBValue(b) - GetBValue(a)) * t + 0.5f)
    );
}

COLORREF surfaceBg() {
    return blendColor(toColorRef(state.palette.pane_bg), toColorRef(state.palette.text_primary), state.palette.is_dark ? 0.045f : 0.02f);
}

COLORREF cardBg() {
    return blendColor(surfaceBg(), toColorRef(state.palette.text_primary), state.palette.is_dark ? 0.045f : 0.03f);
}

COLORREF fieldBg() {
    return blendColor(surfaceBg(), toColorRef(state.palette.text_primary), state.palette.is_dark ? 0.065f : 0.038f);
}

COLORREF hoverBg() {
    return blendColor(surfaceBg(), toColorRef(state.palette.text_primary), state.palette.is_dark ? 0.065f : 0.045f);
}

COLORREF selectionBg() {
    return blendColor(surfaceBg(), toColorRef(state.palette.text_primary), state.palette.is_dark ? 0.12f : 0.085f);
}

static void fillRoundedRect(HDC dc, RECT rc, COLORREF fill, COLORREF border, float radius) {
    Gdiplus::Graphics g(dc);
    g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
    const float x = static_cast<float>(rc.left) + 0.5f;
    const float y = static_cast<float>(rc.top) + 0.5f;
    const float w = static_cast<float>(rc.right - rc.left) - 1.0f;
    const float h = static_cast<float>(rc.bottom - rc.top) - 1.0f;
    if (w <= 0.0f || h <= 0.0f) return;

    const float d = fminf(radius * 2.0f, fminf(w, h));
    Gdiplus::GraphicsPath path;
    if (d > 1.0f) {
        path.AddArc(x, y, d, d, 180.0f, 90.0f);
        path.AddArc(x + w - d, y, d, d, 270.0f, 90.0f);
        path.AddArc(x + w - d, y + h - d, d, d, 0.0f, 90.0f);
        path.AddArc(x, y + h - d, d, d, 90.0f, 90.0f);
        path.CloseFigure();
    } else {
        path.AddRectangle(Gdiplus::RectF(x, y, w, h));
    }

    Gdiplus::SolidBrush brush(Gdiplus::Color(255, GetRValue(fill), GetGValue(fill), GetBValue(fill)));
    g.FillPath(&brush, &path);
    if (fill != border) {
        Gdiplus::Pen pen(Gdiplus::Color(255, GetRValue(border), GetGValue(border), GetBValue(border)), 1.0f);
        g.DrawPath(&pen, &path);
    }
}

static void drawControlFrame(HDC dc, HWND hwnd, COLORREF fill, COLORREF border) {
    if (!hwnd || !IsWindowVisible(hwnd)) return;
    RECT rc = {};
    GetWindowRect(hwnd, &rc);
    MapWindowPoints(nullptr, state.window, reinterpret_cast<POINT*>(&rc), 2);
    InflateRect(&rc, px(6), px(4));
    fillRoundedRect(dc, rc, fill, border, static_cast<float>(px(6)));
}

void paintDialogBackground(HDC dc, RECT client) {
    const COLORREF bg = surfaceBg();
    const COLORREF border = toColorRef(state.palette.border);
    const COLORREF ink = toColorRef(state.palette.text_primary);
    const COLORREF muted = toColorRef(state.palette.text_muted);

    HBRUSH fill = CreateSolidBrush(bg);
    FillRect(dc, &client, fill);
    DeleteObject(fill);
    fillRoundedRect(dc, client, bg, border, static_cast<float>(px(10)));

    SetBkMode(dc, TRANSPARENT);

    if (state.kind == SWEEP_DIALOG_COMMAND_PALETTE || state.kind == SWEEP_DIALOG_QUICK_OPEN || state.kind == SWEEP_DIALOG_QUICK_INPUT) {
        const COLORREF inputBorder = blendColor(surfaceBg(), ink, state.palette.is_dark ? 0.16f : 0.14f);
        if (state.kind != SWEEP_DIALOG_QUICK_INPUT) {
            RECT searchBox = { px(12), px(12), client.right - px(12), px(52) };
            fillRoundedRect(dc, searchBox, fieldBg(), inputBorder, static_cast<float>(px(7)));
            {
                Gdiplus::Graphics g(dc);
                g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
                Gdiplus::Pen pen(Gdiplus::Color(255, GetRValue(muted), GetGValue(muted), GetBValue(muted)), state.scale * 1.45f);
                pen.SetStartCap(Gdiplus::LineCapRound);
                pen.SetEndCap(Gdiplus::LineCapRound);
                g.DrawEllipse(&pen, static_cast<float>(px(23)), static_cast<float>(px(24)), static_cast<float>(px(11)), static_cast<float>(px(11)));
                g.DrawLine(&pen, static_cast<float>(px(32)), static_cast<float>(px(33)), static_cast<float>(px(37)), static_cast<float>(px(38)));
            }
            RECT div = { px(12), px(59), client.right - px(12), px(60) };
            HBRUSH db = CreateSolidBrush(border);
            FillRect(dc, &div, db);
            DeleteObject(db);

            if (state.visibleCount == 0) {
                RECT emptyRc = { px(20), px(78), client.right - px(20), px(124) };
                HGDIOBJ o = SelectObject(dc, state.font);
                SetTextColor(dc, muted);
                DrawTextW(dc, L"No matching results", -1, &emptyRc, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
                SelectObject(dc, o);
            }

            RECT fRule = { px(14), client.bottom - px(38), client.right - px(14), client.bottom - px(37) };
            HBRUSH fb = CreateSolidBrush(border);
            FillRect(dc, &fRule, fb);
            DeleteObject(fb);

            RECT footRc = { px(18), client.bottom - px(34), client.right - px(18), client.bottom - px(6) };
            HGDIOBJ o = SelectObject(dc, state.smallFont);
            SetTextColor(dc, muted);
            DrawTextW(dc, L"\u2191 \u2193  Navigate", -1, &footRc, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            DrawTextW(dc, L"Enter  Select     Esc  Close", -1, &footRc, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            SelectObject(dc, o);
        } else {
            drawControlFrame(dc, GetDlgItem(state.window, idQuery), fieldBg(), inputBorder);
        }
        return;
    }

    if (state.kind == SWEEP_DIALOG_FIND_REPLACE) {
        drawControlFrame(dc, GetDlgItem(state.window, idQuery), fieldBg(), border);
        if (state.findReplaceMode) {
            drawControlFrame(dc, GetDlgItem(state.window, idReplace), fieldBg(), border);
        }
        return;
    }

    if (state.kind == SWEEP_DIALOG_THEME_STUDIO) {
        RECT titleRc = { px(20), px(14), client.right - px(60), px(44) };
        HGDIOBJ old = SelectObject(dc, state.headingFont);
        SetTextColor(dc, ink);
        DrawTextW(dc, L"Theme Studio", -1, &titleRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
        SelectObject(dc, old);

        RECT footRc = { px(20), client.bottom - px(30), client.right - px(20), client.bottom - px(10) };
        old = SelectObject(dc, state.smallFont);
        SetTextColor(dc, muted);
        DrawTextW(dc, L"Arrow keys preview live   \u2022   Enter applies   \u2022   Esc reverts", -1, &footRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
        SelectObject(dc, old);
        return;
    }

    if (state.kind == SWEEP_DIALOG_SETTINGS) {
        RECT titleRc = { px(24), px(16), client.right - px(60), px(46) };
        HGDIOBJ old = SelectObject(dc, state.headingFont);
        SetTextColor(dc, ink);
        DrawTextW(dc, L"Settings", -1, &titleRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
        SelectObject(dc, old);

        // Card container for current settings page
        RECT card = { px(22), px(96), client.right - px(22), client.bottom - px(52) };
        fillRoundedRect(dc, card, cardBg(), border, static_cast<float>(px(10)));

        struct RowLabel { const wchar_t* title; const wchar_t* desc; };
        const RowLabel editorRows[] = {
            { L"Font Family", L"Monospace typeface for editor & terminal" },
            { L"Editor Font Size", L"Code font size in DIP (9 - 32)" },
            { L"Tab Size", L"Spaces per indentation level (2 - 8)" },
            { L"Insert Spaces", L"Insert spaces when pressing Tab" },
            { L"Line Numbers", L"Display line number gutter" },
            { L"Active Line Highlight", L"Subtle background on focused line" },
            { L"Cursor Blink", L"Animate steady blink on active carets" },
        };
        const RowLabel appearanceRows[] = {
            { L"Color Theme", L"Coordinated editor, chrome, and terminal palette" },
            { L"Interface Density", L"Chrome spacing and tab strip proportions" },
            { L"File Sidebar", L"Show workspace tree panel on left" },
            { L"Code Minimap", L"Show overview strip on right edge" },
        };
        const RowLabel terminalRows[] = {
            { L"Terminal Font Size", L"Integrated ConPTY grid size in DIP (9 - 32)" },
        };

        const RowLabel* rows = state.settingsPage == 0 ? editorRows : (state.settingsPage == 1 ? appearanceRows : terminalRows);
        const int rowCount = state.settingsPage == 0 ? 7 : (state.settingsPage == 1 ? 4 : 1);
        const int rowH = px(48);
        const int startY = px(102);

        for (int i = 0; i < rowCount; ++i) {
            const int ry = startY + i * rowH;
            if (i > 0) {
                RECT sep = { card.left + px(14), ry, card.right - px(14), ry + 1 };
                HBRUSH sb = CreateSolidBrush(border);
                FillRect(dc, &sep, sb);
                DeleteObject(sb);
            }
            RECT tRc = { card.left + px(16), ry + px(6), card.left + px(340), ry + px(24) };
            RECT dRc = { card.left + px(16), ry + px(24), card.left + px(340), ry + px(42) };
            HGDIOBJ o1 = SelectObject(dc, state.boldFont);
            SetTextColor(dc, ink);
            DrawTextW(dc, rows[i].title, -1, &tRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
            SelectObject(dc, state.smallFont);
            SetTextColor(dc, muted);
            DrawTextW(dc, rows[i].desc, -1, &dRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
            SelectObject(dc, o1);
        }
        return;
    }

    if (state.kind == SWEEP_DIALOG_CONFIRM_CLOSE) {
        RECT titleRc = { px(24), px(20), client.right - px(24), px(50) };
        HGDIOBJ old = SelectObject(dc, state.headingFont);
        SetTextColor(dc, ink);
        DrawTextW(dc, state.title, -1, &titleRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
        SelectObject(dc, state.font);
        SetTextColor(dc, muted);
        RECT descRc = { px(24), px(56), client.right - px(24), client.bottom - px(68) };
        DrawTextW(dc, state.description, -1, &descRc, DT_WORDBREAK | DT_NOPREFIX);
        SelectObject(dc, old);
    }
}

static void drawListItemRow(const DRAWITEMSTRUCT& dis) {
    const int idx = static_cast<int>(dis.itemID);
    if (idx < 0 || static_cast<size_t>(idx) >= state.visibleCount) return;
    const ItemData& item = state.items[state.visibleIndices[idx]];
    const bool selected = (dis.itemState & ODS_SELECTED) != 0;
    const bool hovered = (!selected && idx == state.hoveredListIndex);

    RECT bgRc = dis.rcItem;
    HBRUSH clearB = CreateSolidBrush(surfaceBg());
    FillRect(dis.hDC, &bgRc, clearB);
    DeleteObject(clearB);

    if (selected) {
        RECT pill = bgRc;
        InflateRect(&pill, -px(4), -px(1));
        const COLORREF selBorder = blendColor(selectionBg(), toColorRef(state.palette.text_primary), 0.08f);
        fillRoundedRect(dis.hDC, pill, selectionBg(), selBorder, static_cast<float>(px(6)));
    } else if (hovered) {
        RECT pill = bgRc;
        InflateRect(&pill, -px(4), -px(1));
        fillRoundedRect(dis.hDC, pill, hoverBg(), hoverBg(), static_cast<float>(px(6)));
    }

    SetBkMode(dis.hDC, TRANSPARENT);
    const COLORREF ink = toColorRef(state.palette.text_primary);
    const COLORREF muted = toColorRef(state.palette.text_muted);

    RECT textRc = bgRc;
    textRc.left += px(14);
    textRc.right -= px(14);

    if (item.detail[0]) {
        HGDIOBJ old = SelectObject(dis.hDC, state.smallFont);
        RECT dMeas = { 0, 0, px(240), bgRc.bottom - bgRc.top };
        DrawTextW(dis.hDC, item.detail, -1, &dMeas, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
        const bool keycap = (state.kind == SWEEP_DIALOG_COMMAND_PALETTE);
        const int detailW = dMeas.right - dMeas.left + px(keycap ? 20 : 14);

        RECT labelRc = textRc;
        labelRc.right -= detailW;

        const wchar_t* colon = keycap ? wcsstr(item.label, L": ") : nullptr;
        if (colon && colon > item.label && (colon - item.label) < 28) {
            wchar_t prefix[36] = {};
            const size_t catLen = static_cast<size_t>(colon - item.label);
            memcpy(prefix, item.label, catLen * sizeof(wchar_t));
            wcscpy(prefix + catLen, L"  \u203A  ");
            SelectObject(dis.hDC, state.font);
            RECT catCalc = labelRc;
            DrawTextW(dis.hDC, prefix, -1, &catCalc, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
            const int catW = catCalc.right - catCalc.left;
            if (labelRc.left + catW + px(40) < labelRc.right) {
                RECT catRc = labelRc;
                catRc.right = catRc.left + catW;
                SetTextColor(dis.hDC, muted);
                DrawTextW(dis.hDC, prefix, -1, &catRc, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);

                RECT actRc = labelRc;
                actRc.left += catW;
                SelectObject(dis.hDC, selected ? state.boldFont : state.font);
                SetTextColor(dis.hDC, ink);
                DrawTextW(dis.hDC, colon + 2, -1, &actRc, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
            } else {
                SelectObject(dis.hDC, selected ? state.boldFont : state.font);
                SetTextColor(dis.hDC, ink);
                DrawTextW(dis.hDC, item.label, -1, &labelRc, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
            }
        } else {
            SelectObject(dis.hDC, selected ? state.boldFont : state.font);
            SetTextColor(dis.hDC, ink);
            DrawTextW(dis.hDC, item.label, -1, &labelRc, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
        }

        if (keycap) {
            const int midY = (bgRc.top + bgRc.bottom) / 2;
            RECT pillRc = { textRc.right - (dMeas.right - dMeas.left + px(14)), midY - px(10), textRc.right, midY + px(10) };
            const COLORREF pillFill = selected ? blendColor(selectionBg(), fieldBg(), 0.55f) : fieldBg();
            const COLORREF pillBorder = toColorRef(state.palette.border);
            fillRoundedRect(dis.hDC, pillRc, pillFill, pillBorder, static_cast<float>(px(5)));
            SelectObject(dis.hDC, state.smallFont);
            SetTextColor(dis.hDC, selected ? ink : muted);
            DrawTextW(dis.hDC, item.detail, -1, &pillRc, DT_SINGLELINE | DT_VCENTER | DT_CENTER | DT_NOPREFIX);
        } else {
            RECT detailRc = textRc;
            detailRc.left = labelRc.right + px(6);
            SelectObject(dis.hDC, state.smallFont);
            SetTextColor(dis.hDC, muted);
            DrawTextW(dis.hDC, item.detail, -1, &detailRc, DT_SINGLELINE | DT_VCENTER | DT_RIGHT | DT_END_ELLIPSIS | DT_NOPREFIX);
        }
        SelectObject(dis.hDC, old);
    } else {
        HGDIOBJ old = SelectObject(dis.hDC, selected ? state.boldFont : state.font);
        SetTextColor(dis.hDC, ink);
        DrawTextW(dis.hDC, item.label, -1, &textRc, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
        SelectObject(dis.hDC, old);
    }
}

static void drawThemeCardItem(const DRAWITEMSTRUCT& dis) {
    const int idx = static_cast<int>(dis.itemID);
    if (idx < 0 || static_cast<size_t>(idx) >= state.visibleCount) return;
    const ItemData& item = state.items[state.visibleIndices[idx]];
    const bool selected = (dis.itemState & ODS_SELECTED) != 0;

    HBRUSH clearB = CreateSolidBrush(surfaceBg());
    FillRect(dis.hDC, &dis.rcItem, clearB);
    DeleteObject(clearB);

    RECT card = dis.rcItem;
    InflateRect(&card, -px(5), -px(5));
    const COLORREF border = selected
        ? blendColor(cardBg(), toColorRef(state.palette.text_primary), state.palette.is_dark ? 0.36f : 0.32f)
        : toColorRef(state.palette.border);
    fillRoundedRect(dis.hDC, card, selected ? selectionBg() : cardBg(), border, static_cast<float>(px(10)));

    RECT preview = card;
    InflateRect(&preview, -px(8), -px(8));
    preview.bottom -= px(42);
    if (preview.bottom > preview.top + px(20)) {
        fillRoundedRect(dis.hDC, preview, item.bg, blendColor(item.bg, item.fg, 0.18f), static_cast<float>(px(6)));
        RECT codeLine = { preview.left + px(10), preview.top + px(8), preview.right - px(8), preview.top + px(26) };
        SetBkMode(dis.hDC, TRANSPARENT);
        HGDIOBJ old = SelectObject(dis.hDC, state.smallFont);
        SetTextColor(dis.hDC, item.accent);
        DrawTextW(dis.hDC, L"fn sweep() { ... }", -1, &codeLine, DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);
        SelectObject(dis.hDC, old);

        for (int s = 0; s < 5; ++s) {
            RECT sw = { preview.left + px(10 + s * 14), preview.bottom - px(14), preview.left + px(20 + s * 14), preview.bottom - px(6) };
            fillRoundedRect(dis.hDC, sw, item.swatches[s], item.swatches[s], 3.0f);
        }
    }

    SetBkMode(dis.hDC, TRANSPARENT);
    RECT nameRc = { card.left + px(10), preview.bottom + px(6), card.right - px(24), preview.bottom + px(24) };
    HGDIOBJ old = SelectObject(dis.hDC, state.boldFont);
    SetTextColor(dis.hDC, toColorRef(state.palette.text_primary));
    DrawTextW(dis.hDC, item.label, -1, &nameRc, DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);

    RECT subRc = { card.left + px(10), preview.bottom + px(24), card.right - px(10), card.bottom - px(4) };
    SelectObject(dis.hDC, state.smallFont);
    SetTextColor(dis.hDC, toColorRef(state.palette.text_muted));
    DrawTextW(dis.hDC, item.detail, -1, &subRc, DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);
    SelectObject(dis.hDC, old);
}

static void drawButtonItem(const DRAWITEMSTRUCT& dis) {
    const int id = static_cast<int>(dis.CtlID);
    const bool pressed = (dis.itemState & ODS_SELECTED) != 0;
    const bool focused = (dis.itemState & ODS_FOCUS) != 0;
    const COLORREF bg = surfaceBg();
    const COLORREF ink = toColorRef(state.palette.text_primary);
    const COLORREF muted = toColorRef(state.palette.text_muted);
    const COLORREF border = focused ? blendColor(surfaceBg(), ink, 0.28f) : toColorRef(state.palette.border);

    HBRUSH clearB = CreateSolidBrush(bg);
    FillRect(dis.hDC, &dis.rcItem, clearB);
    DeleteObject(clearB);

    bool isPrimary = (id == idSaveClose || id == idFindNext);
    bool isToggleOn = false;
    if (id == idThemeTabDark) isToggleOn = state.themeShowDark;
    else if (id == idThemeTabLight) isToggleOn = !state.themeShowDark;
    else if (id == idPageEditor) isToggleOn = (state.settingsPage == 0);
    else if (id == idPageAppearance) isToggleOn = (state.settingsPage == 1);
    else if (id == idPageTerminal) isToggleOn = (state.settingsPage == 2);
    else if (id == idCaseToggle) isToggleOn = state.findCaseSensitive;
    else if (id == idSetInsertSpaces) isToggleOn = state.settings.insert_spaces;
    else if (id == idSetLineNumbers) isToggleOn = state.settings.show_line_numbers;
    else if (id == idSetActiveLine) isToggleOn = state.settings.highlight_active_line;
    else if (id == idSetCursorBlink) isToggleOn = state.settings.cursor_blink;
    else if (id == idSetSidebar) isToggleOn = state.settings.show_sidebar;
    else if (id == idSetMinimap) isToggleOn = state.settings.show_minimap;

    const bool isCheckPill = (id == idSetInsertSpaces || id == idSetLineNumbers || id == idSetActiveLine ||
                              id == idSetCursorBlink || id == idSetSidebar || id == idSetMinimap);

    if (isCheckPill) {
        RECT track = dis.rcItem;
        InflateRect(&track, -px(2), -px(4));
        const COLORREF trackFill = isToggleOn ? blendColor(surfaceBg(), ink, state.palette.is_dark ? 0.24f : 0.22f) : fieldBg();
        const COLORREF trackBorder = isToggleOn ? blendColor(surfaceBg(), ink, 0.34f) : border;
        fillRoundedRect(dis.hDC, track, trackFill, trackBorder, static_cast<float>(track.bottom - track.top) * 0.5f);
        const int knobD = (track.bottom - track.top) - px(6);
        const int knobX = isToggleOn ? (track.right - knobD - px(3)) : (track.left + px(3));
        RECT knob = { knobX, track.top + px(3), knobX + knobD, track.top + px(3) + knobD };
        const COLORREF knobCol = isToggleOn ? ink : muted;
        fillRoundedRect(dis.hDC, knob, knobCol, knobCol, static_cast<float>(knobD) * 0.5f);
        return;
    }

    COLORREF fillCol = fieldBg();
    COLORREF textCol = ink;
    COLORREF btnBorder = border;
    if (isPrimary) {
        fillCol = blendColor(surfaceBg(), ink, state.palette.is_dark ? 0.22f : 0.18f);
        btnBorder = blendColor(surfaceBg(), ink, 0.34f);
        textCol = ink;
    } else if (isToggleOn) {
        fillCol = selectionBg();
        btnBorder = blendColor(surfaceBg(), ink, 0.24f);
        textCol = ink;
    }
    if (pressed) fillCol = blendColor(fillCol, bg, 0.20f);

    fillRoundedRect(dis.hDC, dis.rcItem, fillCol, btnBorder, static_cast<float>(px(6)));

    wchar_t text[128] = {};
    GetWindowTextW(dis.hwndItem, text, ARRAYSIZE(text));
    SetBkMode(dis.hDC, TRANSPARENT);
    HGDIOBJ old = SelectObject(dis.hDC, (isPrimary || isToggleOn) ? state.boldFont : state.font);
    SetTextColor(dis.hDC, textCol);
    RECT tRc = dis.rcItem;
    DrawTextW(dis.hDC, text, -1, &tRc, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
    SelectObject(dis.hDC, old);
}

static void drawComboItem(const DRAWITEMSTRUCT& dis) {
    RECT rc = dis.rcItem;
    const bool selected = (dis.itemState & ODS_SELECTED) != 0;
    const COLORREF fill = selected ? selectionBg() : fieldBg();
    HBRUSH fb = CreateSolidBrush(fill);
    FillRect(dis.hDC, &rc, fb);
    DeleteObject(fb);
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
    if (dis.CtlType == ODT_LISTBOX) {
        if (dis.CtlID == idThemeGrid) drawThemeCardItem(dis);
        else drawListItemRow(dis);
    } else if (dis.CtlType == ODT_COMBOBOX) {
        drawComboItem(dis);
    } else if (dis.CtlType == ODT_BUTTON) {
        drawButtonItem(dis);
    }
}

} // namespace sweep::dialog
