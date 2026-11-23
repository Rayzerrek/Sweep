#include "dialog_internal.h"
#include <uxtheme.h>
#include <stdio.h>
#include <wctype.h>

namespace sweep::dialog {

static void setDarkScrollTheme(HWND ctrl) {
    SetWindowTheme(ctrl, state.palette.is_dark ? L"DarkMode_Explorer" : L"Explorer", nullptr);
}

static LRESULT CALLBACK editSubclassProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    if (msg == WM_KEYDOWN) {
        if (wp == 'A' && (GetKeyState(VK_CONTROL) & 0x8000) != 0) {
            SendMessageW(hwnd, EM_SETSEL, 0, -1);
            return 0;
        }
        if (wp == VK_ESCAPE) {
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_CANCEL);
            return 0;
        }
        if (wp == VK_RETURN) {
            acceptCurrentDialog();
            return 0;
        }
        if (state.kind == SWEEP_DIALOG_COMMAND_PALETTE || state.kind == SWEEP_DIALOG_QUICK_OPEN) {
            HWND list = GetDlgItem(state.window, idList);
            if (list && navigateListFromEdit(list, wp)) return 0;
        }
    }
    if (msg == WM_CHAR && wp == 127) {
        // Ctrl+Backspace deletes the preceding word cleanly instead of inserting DEL box.
        DWORD start = 0, end = 0;
        SendMessageW(hwnd, EM_GETSEL, reinterpret_cast<WPARAM>(&start), reinterpret_cast<LPARAM>(&end));
        if (start == end && start > 0) {
            wchar_t text[1024] = {};
            const int length = GetWindowTextW(hwnd, text, ARRAYSIZE(text));
            if (start > static_cast<DWORD>(length)) start = static_cast<DWORD>(length);
            while (start > 0 && iswspace(text[start - 1])) --start;
            while (start > 0 && !iswspace(text[start - 1])) --start;
        }
        if (start != end) {
            SendMessageW(hwnd, EM_SETSEL, start, end);
            SendMessageW(hwnd, EM_REPLACESEL, TRUE, reinterpret_cast<LPARAM>(L""));
        }
        return 0;
    }
    if (msg == WM_CHAR && (wp == '\r' || wp == '\n' || wp == 27)) {
        return 0; // suppress system beep
    }
    return DefSubclassProc(hwnd, msg, wp, lp);
}

static LRESULT CALLBACK listSubclassProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    if (msg == WM_MOUSEMOVE) {
        TRACKMOUSEEVENT tme = { sizeof(tme), TME_LEAVE, hwnd, 0 };
        TrackMouseEvent(&tme);
        const int x = static_cast<int>(static_cast<short>(LOWORD(lp)));
        const int y = static_cast<int>(static_cast<short>(HIWORD(lp)));
        const LRESULT res = SendMessageW(hwnd, LB_ITEMFROMPOINT, 0, MAKELPARAM(x, y));
        const int hitIdx = (HIWORD(res) == 0) ? static_cast<int>(LOWORD(res)) : -1;
        if (hitIdx != state.hoveredListIndex) {
            const int prev = state.hoveredListIndex;
            state.hoveredListIndex = hitIdx;
            if (prev >= 0) {
                RECT pr = {};
                if (SendMessageW(hwnd, LB_GETITEMRECT, prev, reinterpret_cast<LPARAM>(&pr)) != LB_ERR) {
                    InvalidateRect(hwnd, &pr, FALSE);
                }
            }
            if (hitIdx >= 0) {
                RECT nr = {};
                if (SendMessageW(hwnd, LB_GETITEMRECT, hitIdx, reinterpret_cast<LPARAM>(&nr)) != LB_ERR) {
                    InvalidateRect(hwnd, &nr, FALSE);
                }
            }
        }
    } else if (msg == WM_MOUSELEAVE) {
        if (state.hoveredListIndex >= 0) {
            const int prev = state.hoveredListIndex;
            state.hoveredListIndex = -1;
            RECT pr = {};
            if (SendMessageW(hwnd, LB_GETITEMRECT, prev, reinterpret_cast<LPARAM>(&pr)) != LB_ERR) {
                InvalidateRect(hwnd, &pr, FALSE);
            }
        }
    } else if (msg == WM_LBUTTONUP && (state.kind == SWEEP_DIALOG_COMMAND_PALETTE || state.kind == SWEEP_DIALOG_QUICK_OPEN)) {
        const int x = static_cast<int>(static_cast<short>(LOWORD(lp)));
        const int y = static_cast<int>(static_cast<short>(HIWORD(lp)));
        const LRESULT res = SendMessageW(hwnd, LB_ITEMFROMPOINT, 0, MAKELPARAM(x, y));
        const int hitIdx = (HIWORD(res) == 0) ? static_cast<int>(LOWORD(res)) : -1;
        if (hitIdx >= 0 && static_cast<size_t>(hitIdx) < state.visibleCount) {
            SendMessageW(hwnd, LB_SETCURSEL, hitIdx, 0);
            acceptCurrentDialog();
            return 0;
        }
    }
    return DefSubclassProc(hwnd, msg, wp, lp);
}

static LRESULT CALLBACK themedComboProc(HWND ctrl, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    if (msg == WM_ERASEBKGND) return 1;
    if (msg == WM_PAINT || msg == WM_PRINTCLIENT) {
        PAINTSTRUCT ps = {};
        HDC dc = (msg == WM_PAINT) ? BeginPaint(ctrl, &ps) : reinterpret_cast<HDC>(wp);
        if (dc) {
            RECT bounds = {};
            GetClientRect(ctrl, &bounds);
            HDC memDc = CreateCompatibleDC(dc);
            HBITMAP bmp = memDc ? CreateCompatibleBitmap(dc, bounds.right, bounds.bottom) : nullptr;
            HGDIOBJ prev = bmp ? SelectObject(memDc, bmp) : nullptr;
            HDC target = bmp ? memDc : dc;

            HBRUSH bgBrush = CreateSolidBrush(cardBg());
            FillRect(target, &bounds, bgBrush);
            DeleteObject(bgBrush);

            RECT field = bounds;
            InflateRect(&field, -1, -1);
            const COLORREF ink = toColorRef(state.palette.text_primary);
            const COLORREF muted = toColorRef(state.palette.text_muted);
            const COLORREF stroke = (GetFocus() == ctrl)
                ? blendColor(fieldBg(), ink, 0.28f)
                : toColorRef(state.palette.border);

            {
                Gdiplus::Graphics g(target);
                g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
                const float x = static_cast<float>(field.left) + 0.5f;
                const float y = static_cast<float>(field.top) + 0.5f;
                const float w = static_cast<float>(field.right - field.left) - 1.0f;
                const float h = static_cast<float>(field.bottom - field.top) - 1.0f;
                const float d = static_cast<float>(px(12));
                Gdiplus::GraphicsPath path;
                path.AddArc(x, y, d, d, 180.0f, 90.0f);
                path.AddArc(x + w - d, y, d, d, 270.0f, 90.0f);
                path.AddArc(x + w - d, y + h - d, d, d, 0.0f, 90.0f);
                path.AddArc(x, y + h - d, d, d, 90.0f, 90.0f);
                path.CloseFigure();
                const COLORREF fb = fieldBg();
                Gdiplus::SolidBrush fillB(Gdiplus::Color(255, GetRValue(fb), GetGValue(fb), GetBValue(fb)));
                g.FillPath(&fillB, &path);
                Gdiplus::Pen borderP(Gdiplus::Color(255, GetRValue(stroke), GetGValue(stroke), GetBValue(stroke)), 1.0f);
                g.DrawPath(&borderP, &path);

                const float cx = static_cast<float>(field.right - px(14));
                const float cy = (field.top + field.bottom) * 0.5f;
                const float s = state.scale;
                Gdiplus::Pen chevP(Gdiplus::Color(255, GetRValue(muted), GetGValue(muted), GetBValue(muted)), 1.25f * s);
                chevP.SetStartCap(Gdiplus::LineCapRound);
                chevP.SetEndCap(Gdiplus::LineCapRound);
                chevP.SetLineJoin(Gdiplus::LineJoinRound);
                Gdiplus::PointF pts[3] = {
                    Gdiplus::PointF(cx - 3.5f * s, cy - 1.5f * s),
                    Gdiplus::PointF(cx, cy + 2.0f * s),
                    Gdiplus::PointF(cx + 3.5f * s, cy - 1.5f * s),
                };
                g.DrawLines(&chevP, pts, 3);
            }

            wchar_t text[256] = {};
            GetWindowTextW(ctrl, text, ARRAYSIZE(text));
            RECT label = field;
            label.left += px(10);
            label.right -= px(26);
            SetBkMode(target, TRANSPARENT);
            SetTextColor(target, ink);
            HGDIOBJ oldF = SelectObject(target, state.font);
            DrawTextW(target, text, -1, &label, DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);
            SelectObject(target, oldF);

            if (bmp) {
                BitBlt(dc, 0, 0, bounds.right, bounds.bottom, memDc, 0, 0, SRCCOPY);
                SelectObject(memDc, prev);
                DeleteObject(bmp);
            }
            if (memDc) DeleteDC(memDc);
        }
        if (msg == WM_PAINT) EndPaint(ctrl, &ps);
        return 0;
    }
    const LRESULT res = DefSubclassProc(ctrl, msg, wp, lp);
    if (msg == WM_SETFOCUS || msg == WM_KILLFOCUS || msg == CB_SETCURSEL) {
        InvalidateRect(ctrl, nullptr, FALSE);
    }
    return res;
}

static HWND makeEdit(int id, const wchar_t* text, const wchar_t* placeholder, bool numberOnly = false) {
    DWORD style = WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_AUTOHSCROLL | (numberOnly ? ES_NUMBER : 0);
    HWND h = CreateWindowExW(0, L"EDIT", text ? text : L"", style, 0, 0, 10, 10, state.window,
                             reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    if (h) {
        SendMessageW(h, WM_SETFONT, reinterpret_cast<WPARAM>(state.font), TRUE);
        if (placeholder) SendMessageW(h, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(placeholder));
        SetWindowSubclass(h, editSubclassProc, 1, 0);
    }
    return h;
}

static HWND makeButton(int id, const wchar_t* text, bool ownerDraw = true) {
    DWORD style = WS_CHILD | WS_VISIBLE | WS_TABSTOP | (ownerDraw ? BS_OWNERDRAW : BS_PUSHBUTTON);
    HWND h = CreateWindowExW(0, L"BUTTON", text, style, 0, 0, 10, 10, state.window,
                             reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    if (h) SendMessageW(h, WM_SETFONT, reinterpret_cast<WPARAM>(state.font), TRUE);
    return h;
}

static HWND makeLabel(int id, const wchar_t* text) {
    HWND h = CreateWindowExW(0, L"STATIC", text ? text : L"", WS_CHILD | WS_VISIBLE | SS_LEFT | SS_NOPREFIX,
                             0, 0, 10, 10, state.window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    if (h) SendMessageW(h, WM_SETFONT, reinterpret_cast<WPARAM>(state.smallFont), TRUE);
    return h;
}

static HWND makeCombo(int id) {
    HWND h = CreateWindowExW(0, L"COMBOBOX", L"",
                             WS_CHILD | WS_VISIBLE | WS_TABSTOP | CBS_DROPDOWNLIST | CBS_OWNERDRAWFIXED | CBS_HASSTRINGS | WS_VSCROLL,
                             0, 0, 10, 10, state.window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    if (h) {
        SendMessageW(h, WM_SETFONT, reinterpret_cast<WPARAM>(state.font), TRUE);
        setDarkScrollTheme(h);
        SendMessageW(h, CB_SETITEMHEIGHT, static_cast<WPARAM>(-1), px(26));
        SendMessageW(h, CB_SETITEMHEIGHT, 0, px(28));
        SetWindowSubclass(h, themedComboProc, 3, 0);
    }
    return h;
}

bool createDialogControls() {
    state.synchronizing = true;
    const HINSTANCE inst = GetModuleHandleW(nullptr);

    if (state.kind == SWEEP_DIALOG_COMMAND_PALETTE || state.kind == SWEEP_DIALOG_QUICK_OPEN) {
        const wchar_t* cue = state.kind == SWEEP_DIALOG_COMMAND_PALETTE ? L"Type a command..." : L"Search files by name (add :line)...";
        makeEdit(idQuery, state.initialQuery, cue);
        HWND list = CreateWindowExW(
            0, L"LISTBOX", L"",
            WS_CHILD | WS_VISIBLE | WS_VSCROLL | LBS_NOTIFY | LBS_OWNERDRAWFIXED | LBS_NOINTEGRALHEIGHT,
            0, 0, 10, 10, state.window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(idList)), inst, nullptr
        );
        if (list) {
            SendMessageW(list, LB_SETITEMHEIGHT, 0, px(34));
            setDarkScrollTheme(list);
            SetWindowSubclass(list, listSubclassProc, 2, 0);
        }
        populateDialogList(state.selected);
    } else if (state.kind == SWEEP_DIALOG_QUICK_INPUT) {
        makeLabel(idTitle, state.title);
        makeEdit(idQuery, state.initialQuery, state.description);
    } else if (state.kind == SWEEP_DIALOG_FIND_REPLACE) {
        makeEdit(idQuery, state.initialQuery, L"Find...");
        makeEdit(idReplace, state.replaceText, L"Replace...");
        makeButton(idCaseToggle, L"Aa");
        makeLabel(idMatchBadge, L"No results");
        makeButton(idFindPrev, L"Prev");
        makeButton(idFindNext, L"Next");
        makeButton(idReplaceOne, L"Replace");
        makeButton(idReplaceAll, L"All");
        makeButton(idClose, L"\u00D7");
    } else if (state.kind == SWEEP_DIALOG_THEME_STUDIO) {
        state.themeShowDark = state.palette.is_dark;
        makeButton(idThemeTabDark, L"Dark");
        makeButton(idThemeTabLight, L"Light");
        makeButton(idClose, L"Done");
        HWND grid = CreateWindowExW(
            0, L"LISTBOX", L"",
            WS_CHILD | WS_VISIBLE | WS_VSCROLL | LBS_NOTIFY | LBS_MULTICOLUMN | LBS_OWNERDRAWFIXED | LBS_NOINTEGRALHEIGHT,
            0, 0, 10, 10, state.window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(idThemeGrid)), inst, nullptr
        );
        if (grid) {
            SendMessageW(grid, LB_SETITEMHEIGHT, 0, px(124));
            SendMessageW(grid, LB_SETCOLUMNWIDTH, px(196), 0);
            setDarkScrollTheme(grid);
        }
        rebuildVisibleThemeItems();
        populateDialogList(state.selected);
    } else if (state.kind == SWEEP_DIALOG_SETTINGS) {
        makeButton(idPageEditor, L"Editor");
        makeButton(idPageAppearance, L"Appearance");
        makeButton(idPageTerminal, L"Terminal");
        makeButton(idClose, L"Done");

        HWND fontCb = makeCombo(idSetFontFamily);
        const wchar_t* fontChoices[] = { L"Cascadia Code", L"Cascadia Mono", L"Consolas", L"JetBrains Mono", L"Courier New" };
        wchar_t curFont[128] = {};
        MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(state.settings.font_family), -1, curFont, ARRAYSIZE(curFont));
        int fontSel = 0;
        for (int i = 0; i < static_cast<int>(ARRAYSIZE(fontChoices)); ++i) {
            SendMessageW(fontCb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(fontChoices[i]));
            if (_wcsicmp(curFont, fontChoices[i]) == 0) fontSel = i;
        }
        SendMessageW(fontCb, CB_SETCURSEL, fontSel, 0);

        wchar_t numBuf[16] = {};
        swprintf(numBuf, ARRAYSIZE(numBuf), L"%u", state.settings.editor_font_size);
        makeEdit(idSetEdFontSize, numBuf, L"14", true);

        swprintf(numBuf, ARRAYSIZE(numBuf), L"%u", state.settings.tab_size);
        makeEdit(idSetTabSize, numBuf, L"4", true);

        makeButton(idSetInsertSpaces, L"");
        makeButton(idSetLineNumbers, L"");
        makeButton(idSetActiveLine, L"");
        makeButton(idSetCursorBlink, L"");

        HWND themeCb = makeCombo(idSetTheme);
        int themeSel = 0;
        for (size_t i = 0; i < state.itemCount; ++i) {
            SendMessageW(themeCb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(state.items[i].label));
            if (state.items[i].value == state.settings.theme_index) themeSel = static_cast<int>(i);
        }
        SendMessageW(themeCb, CB_SETCURSEL, themeSel, 0);

        HWND densCb = makeCombo(idSetDensity);
        SendMessageW(densCb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Compact"));
        SendMessageW(densCb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Comfortable"));
        SendMessageW(densCb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Spacious"));
        SendMessageW(densCb, CB_SETCURSEL, static_cast<WPARAM>(state.settings.ui_density), 0);

        makeButton(idSetSidebar, L"");
        makeButton(idSetMinimap, L"");

        swprintf(numBuf, ARRAYSIZE(numBuf), L"%u", state.settings.terminal_font_size);
        makeEdit(idSetTermFontSize, numBuf, L"13", true);

        refreshSettingsVisibility();
    } else if (state.kind == SWEEP_DIALOG_CONFIRM_CLOSE) {
        if (wcsstr(state.title, L"Delete") != nullptr) {
            makeButton(idSaveClose, L"Delete");
            makeButton(idClose, L"Cancel");
        } else {
            makeButton(idSaveClose, L"Save");
            makeButton(idDiscardClose, L"Don't Save");
            makeButton(idClose, L"Cancel");
        }
    }

    state.synchronizing = false;
    layoutDialogControls();
    return true;
}

void refreshSettingsVisibility() {
    if (state.kind != SWEEP_DIALOG_SETTINGS) return;
    const int p = state.settingsPage;
    auto show = [](int id, bool vis) {
        if (HWND h = GetDlgItem(state.window, id)) ShowWindow(h, vis ? SW_SHOW : SW_HIDE);
    };
    show(idSetFontFamily, p == 0);
    show(idSetEdFontSize, p == 0);
    show(idSetTabSize, p == 0);
    show(idSetInsertSpaces, p == 0);
    show(idSetLineNumbers, p == 0);
    show(idSetActiveLine, p == 0);
    show(idSetCursorBlink, p == 0);

    show(idSetTheme, p == 1);
    show(idSetDensity, p == 1);
    show(idSetSidebar, p == 1);
    show(idSetMinimap, p == 1);

    show(idSetTermFontSize, p == 2);
}

void layoutDialogControls() {
    RECT c = {};
    GetClientRect(state.window, &c);
    const int w = c.right;
    const int h = c.bottom;

    auto place = [](int id, int x, int y, int cw, int ch) {
        if (HWND ctrl = GetDlgItem(state.window, id)) {
            MoveWindow(ctrl, x, y, cw, ch, TRUE);
        }
    };

    if (state.kind == SWEEP_DIALOG_COMMAND_PALETTE || state.kind == SWEEP_DIALOG_QUICK_OPEN) {
        place(idQuery, px(44), px(21), w - px(64), px(22));
        place(idList, px(12), px(66), w - px(24), h - px(108));
    } else if (state.kind == SWEEP_DIALOG_QUICK_INPUT) {
        place(idTitle, px(20), px(14), w - px(40), px(20));
        place(idQuery, px(20), px(46), w - px(40), px(26));
    } else if (state.kind == SWEEP_DIALOG_FIND_REPLACE) {
        place(idQuery, px(18), px(16), px(210), px(22));
        place(idCaseToggle, px(240), px(12), px(34), px(28));
        place(idMatchBadge, px(280), px(18), px(78), px(20));
        place(idFindPrev, px(362), px(12), px(48), px(28));
        place(idFindNext, px(414), px(12), px(48), px(28));
        place(idClose, w - px(38), px(12), px(28), px(28));

        if (HWND rep = GetDlgItem(state.window, idReplace)) ShowWindow(rep, state.findReplaceMode ? SW_SHOW : SW_HIDE);
        if (HWND ro = GetDlgItem(state.window, idReplaceOne)) ShowWindow(ro, state.findReplaceMode ? SW_SHOW : SW_HIDE);
        if (HWND ra = GetDlgItem(state.window, idReplaceAll)) ShowWindow(ra, state.findReplaceMode ? SW_SHOW : SW_HIDE);
        if (state.findReplaceMode) {
            place(idReplace, px(18), px(54), px(210), px(22));
            place(idReplaceOne, px(240), px(50), px(72), px(28));
            place(idReplaceAll, px(318), px(50), px(54), px(28));
        }
    } else if (state.kind == SWEEP_DIALOG_THEME_STUDIO) {
        place(idThemeTabDark, px(20), px(52), px(80), px(28));
        place(idThemeTabLight, px(106), px(52), px(80), px(28));
        place(idClose, w - px(96), px(14), px(76), px(30));
        place(idThemeGrid, px(16), px(92), w - px(32), h - px(130));
    } else if (state.kind == SWEEP_DIALOG_SETTINGS) {
        place(idPageEditor, px(22), px(56), px(90), px(30));
        place(idPageAppearance, px(118), px(56), px(106), px(30));
        place(idPageTerminal, px(230), px(56), px(90), px(30));
        place(idClose, w - px(98), h - px(42), px(76), px(30));

        const int rx = w - px(200);
        const int rowH = px(48);
        const int y0 = px(110);
        // Editor page
        place(idSetFontFamily, rx, y0 + 0 * rowH, px(162), px(28));
        place(idSetEdFontSize, rx + px(82), y0 + 1 * rowH + px(4), px(80), px(22));
        place(idSetTabSize, rx + px(82), y0 + 2 * rowH + px(4), px(80), px(22));
        place(idSetInsertSpaces, rx + px(112), y0 + 3 * rowH + px(2), px(50), px(28));
        place(idSetLineNumbers, rx + px(112), y0 + 4 * rowH + px(2), px(50), px(28));
        place(idSetActiveLine, rx + px(112), y0 + 5 * rowH + px(2), px(50), px(28));
        place(idSetCursorBlink, rx + px(112), y0 + 6 * rowH + px(2), px(50), px(28));

        // Appearance page
        place(idSetTheme, rx, y0 + 0 * rowH, px(162), px(28));
        place(idSetDensity, rx, y0 + 1 * rowH, px(162), px(28));
        place(idSetSidebar, rx + px(112), y0 + 2 * rowH + px(2), px(50), px(28));
        place(idSetMinimap, rx + px(112), y0 + 3 * rowH + px(2), px(50), px(28));

        // Terminal page
        place(idSetTermFontSize, rx + px(82), y0 + 0 * rowH + px(4), px(80), px(22));
    } else if (state.kind == SWEEP_DIALOG_CONFIRM_CLOSE) {
        if (GetDlgItem(state.window, idDiscardClose)) {
            place(idSaveClose, w - px(294), h - px(48), px(86), px(32));
            place(idDiscardClose, w - px(200), h - px(48), px(96), px(32));
            place(idClose, w - px(96), h - px(48), px(76), px(32));
        } else {
            place(idSaveClose, w - px(188), h - px(48), px(84), px(32));
            place(idClose, w - px(96), h - px(48), px(76), px(32));
        }
    }
}

void populateDialogList(uint32_t selectedVal) {
    HWND list = GetDlgItem(state.window, state.kind == SWEEP_DIALOG_THEME_STUDIO ? idThemeGrid : idList);
    if (!list) return;
    state.hoveredListIndex = -1;
    SendMessageW(list, WM_SETREDRAW, FALSE, 0);
    SendMessageW(list, LB_RESETCONTENT, 0, 0);
    int selIdx = 0;
    for (size_t i = 0; i < state.visibleCount; ++i) {
        const auto& item = state.items[state.visibleIndices[i]];
        SendMessageW(list, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(item.label));
        if (item.value == selectedVal) selIdx = static_cast<int>(i);
    }
    if (state.visibleCount > 0) {
        SendMessageW(list, LB_SETCURSEL, selIdx, 0);
    }
    SendMessageW(list, WM_SETREDRAW, TRUE, 0);
    InvalidateRect(list, nullptr, FALSE);
}

bool navigateListFromEdit(HWND list, WPARAM key) {
    if (key != VK_UP && key != VK_DOWN && key != VK_PRIOR && key != VK_NEXT) return false;
    const int count = static_cast<int>(SendMessageW(list, LB_GETCOUNT, 0, 0));
    if (count <= 0) return true;
    int sel = static_cast<int>(SendMessageW(list, LB_GETCURSEL, 0, 0));
    if (sel < 0) sel = 0;
    if (key == VK_UP) sel = (sel == 0) ? count - 1 : sel - 1;
    else if (key == VK_DOWN) sel = (sel + 1 >= count) ? 0 : sel + 1;
    else if (key == VK_PRIOR) sel = sel > 8 ? sel - 8 : 0;
    else sel = sel + 8 < count ? sel + 8 : count - 1;
    SendMessageW(list, LB_SETCURSEL, sel, 0);
    InvalidateRect(list, nullptr, FALSE);
    return true;
}

} // namespace sweep::dialog
