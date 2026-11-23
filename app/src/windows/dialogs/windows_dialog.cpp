#include "dialog_internal.h"
#include <dwmapi.h>
#include <stdio.h>
#include <stdlib.h>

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

namespace sweep::dialog {

DialogState state;

void decodeUtf8(SweepText text, wchar_t* out, int cap) {
    if (!out || cap <= 0) return;
    if (!text.bytes || text.length == 0) {
        out[0] = 0;
        return;
    }
    int n = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(text.bytes), static_cast<int>(text.length), out, cap - 1);
    out[n > 0 ? n : 0] = 0;
}

void encodeUtf8(const wchar_t* wide, uint8_t* out, size_t cap, size_t* outLen) {
    if (!wide || !wide[0]) {
        if (cap > 0) out[0] = 0;
        if (outLen) *outLen = 0;
        return;
    }
    int n = WideCharToMultiByte(CP_UTF8, 0, wide, -1, reinterpret_cast<char*>(out), static_cast<int>(cap), nullptr, nullptr);
    if (outLen) *outLen = n > 0 ? static_cast<size_t>(n - 1) : 0;
}

bool isBlockingModal() {
    return state.kind != SWEEP_DIALOG_FIND_REPLACE;
}

void copyItemList(const SweepDialogItem* inItems, size_t count) {
    state.itemCount = count < maxItems ? count : maxItems;
    state.visibleCount = 0;
    for (size_t i = 0; i < state.itemCount; ++i) {
        ItemData& dst = state.items[i];
        dst.value = inItems[i].value;
        decodeUtf8(inItems[i].label, dst.label, ARRAYSIZE(dst.label));
        decodeUtf8(inItems[i].detail, dst.detail, ARRAYSIZE(dst.detail));
        dst.bg = toColorRef(inItems[i].background);
        dst.fg = toColorRef(inItems[i].foreground);
        dst.accent = toColorRef(inItems[i].accent);
        for (int s = 0; s < 5; ++s) dst.swatches[s] = toColorRef(inItems[i].swatches[s]);
        dst.isDark = inItems[i].is_dark;
        state.visibleIndices[state.visibleCount++] = i;
    }
}

void rebuildVisibleThemeItems() {
    state.visibleCount = 0;
    for (size_t i = 0; i < state.itemCount; ++i) {
        if (state.items[i].isDark == state.themeShowDark) {
            state.visibleIndices[state.visibleCount++] = i;
        }
    }
}

void releaseGdiResources() {
    if (state.font) { DeleteObject(state.font); state.font = nullptr; }
    if (state.boldFont) { DeleteObject(state.boldFont); state.boldFont = nullptr; }
    if (state.smallFont) { DeleteObject(state.smallFont); state.smallFont = nullptr; }
    if (state.headingFont) { DeleteObject(state.headingFont); state.headingFont = nullptr; }
    if (state.symbolFont) { DeleteObject(state.symbolFont); state.symbolFont = nullptr; }
    if (state.bgBrush) { DeleteObject(state.bgBrush); state.bgBrush = nullptr; }
    if (state.fieldBrush) { DeleteObject(state.fieldBrush); state.fieldBrush = nullptr; }
}

void rebuildGdiResources() {
    releaseGdiResources();
    const wchar_t* uiFont = L"Segoe UI";
    state.font = CreateFontW(-px(13), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, uiFont);
    state.boldFont = CreateFontW(-px(13), 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, uiFont);
    state.smallFont = CreateFontW(-px(11.5f), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, uiFont);
    state.headingFont = CreateFontW(-px(18), 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, uiFont);
    state.symbolFont = CreateFontW(-px(13), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe Fluent Icons");
    state.bgBrush = CreateSolidBrush(surfaceBg());
    state.fieldBrush = CreateSolidBrush(fieldBg());
}

void notifyEvent(uint32_t ev, uint32_t value, const wchar_t* t1, const wchar_t* t2) {
    if (!state.callbacks.dialog_event) return;
    uint8_t b1[1024] = {};
    uint8_t b2[1024] = {};
    size_t l1 = 0, l2 = 0;
    if (t1) encodeUtf8(t1, b1, sizeof(b1), &l1);
    if (t2) encodeUtf8(t2, b2, sizeof(b2), &l2);
    state.callbacks.dialog_event(state.callbacks.context, ev, value, b1, l1, b2, l2, state.settings);
}

void closeDialogWindow(bool restoreFocus) {
    if (!state.active) return;
    state.active = false;
    HWND dlg = state.window;
    state.window = nullptr;
    if (IsWindow(state.backdrop)) DestroyWindow(state.backdrop);
    state.backdrop = nullptr;
    if (IsWindow(state.owner)) EnableWindow(state.owner, TRUE);
    if (IsWindow(dlg)) DestroyWindow(dlg);
    releaseGdiResources();
    if (restoreFocus && IsWindow(state.owner)) {
        SetActiveWindow(state.owner);
        SetFocus(state.owner);
    }
}

void acceptCurrentDialog() {
    if (!state.active || !IsWindow(state.window)) return;
    if (state.kind == SWEEP_DIALOG_FIND_REPLACE) {
        wchar_t q[512] = {}, r[512] = {};
        if (HWND qh = GetDlgItem(state.window, idQuery)) GetWindowTextW(qh, q, ARRAYSIZE(q));
        if (HWND rh = GetDlgItem(state.window, idReplace)) GetWindowTextW(rh, r, ARRAYSIZE(r));
        const bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
        notifyEvent(shift ? SWEEP_DIALOG_EV_FIND_PREV : SWEEP_DIALOG_EV_FIND_NEXT, 0, q, r);
        return;
    }
    if (state.kind == SWEEP_DIALOG_QUICK_INPUT) {
        wchar_t q[512] = {};
        if (HWND qh = GetDlgItem(state.window, idQuery)) GetWindowTextW(qh, q, ARRAYSIZE(q));
        closeDialogWindow(true);
        notifyEvent(SWEEP_DIALOG_EV_CHOOSE, 0, q, nullptr);
        return;
    }
    if (state.kind == SWEEP_DIALOG_SETTINGS || state.kind == SWEEP_DIALOG_CONFIRM_CLOSE) {
        if (state.kind == SWEEP_DIALOG_CONFIRM_CLOSE) {
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_SAVE_CLOSE);
        } else {
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_CANCEL);
        }
        return;
    }
    HWND list = GetDlgItem(state.window, state.kind == SWEEP_DIALOG_THEME_STUDIO ? idThemeGrid : idList);
    if (list) {
        int sel = static_cast<int>(SendMessageW(list, LB_GETCURSEL, 0, 0));
        if (sel < 0 && state.visibleCount > 0) sel = 0;
        if (sel >= 0 && static_cast<size_t>(sel) < state.visibleCount) {
            const uint32_t val = state.items[state.visibleIndices[sel]].value;
            wchar_t q[512] = {};
            if (HWND qh = GetDlgItem(state.window, idQuery)) GetWindowTextW(qh, q, ARRAYSIZE(q));
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_CHOOSE, val, q, nullptr);
        }
    }
}

void computeDialogBounds(RECT& outRect) {
    RECT ownerRc = {};
    GetWindowRect(state.owner, &ownerRc);
    const int ow = ownerRc.right - ownerRc.left;
    const int oh = ownerRc.bottom - ownerRc.top;

    switch (state.kind) {
    case SWEEP_DIALOG_COMMAND_PALETTE:
    case SWEEP_DIALOG_QUICK_OPEN:
        state.width = 580.0f;
        state.height = 424.0f;
        break;
    case SWEEP_DIALOG_QUICK_INPUT:
        state.width = 440.0f;
        state.height = 96.0f;
        break;
    case SWEEP_DIALOG_FIND_REPLACE:
        state.width = 516.0f;
        state.height = state.findReplaceMode ? 92.0f : 52.0f;
        break;
    case SWEEP_DIALOG_THEME_STUDIO:
        state.width = 634.0f;
        state.height = 440.0f;
        break;
    case SWEEP_DIALOG_SETTINGS:
        state.width = 620.0f;
        state.height = 498.0f;
        break;
    case SWEEP_DIALOG_CONFIRM_CLOSE:
        state.width = 440.0f;
        state.height = 176.0f;
        break;
    default:
        state.width = 520.0f;
        state.height = 360.0f;
        break;
    }

    const int dw = px(state.width);
    const int dh = px(state.height);

    if (state.kind == SWEEP_DIALOG_FIND_REPLACE) {
        outRect.right = ownerRc.right - px(18);
        outRect.left = outRect.right - dw;
        outRect.top = ownerRc.top + px(48);
        outRect.bottom = outRect.top + dh;
    } else if (state.kind == SWEEP_DIALOG_COMMAND_PALETTE || state.kind == SWEEP_DIALOG_QUICK_OPEN || state.kind == SWEEP_DIALOG_QUICK_INPUT) {
        outRect.left = ownerRc.left + (ow - dw) / 2;
        outRect.top = ownerRc.top + px(46);
        outRect.right = outRect.left + dw;
        outRect.bottom = outRect.top + dh;
    } else {
        outRect.left = ownerRc.left + (ow - dw) / 2;
        outRect.top = ownerRc.top + (oh - dh) / 2;
        outRect.right = outRect.left + dw;
        outRect.bottom = outRect.top + dh;
    }
}

static LRESULT CALLBACK backdropProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
    if (msg == WM_LBUTTONUP) {
        closeDialogWindow(true);
        notifyEvent(SWEEP_DIALOG_EV_CANCEL);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static void applyWindowDecor(HWND hwnd) {
    BOOL dark = state.palette.is_dark ? TRUE : FALSE;
    DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof(dark));
    DWORD corner = DWMWCP_ROUND;
    DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner, sizeof(corner));
    COLORREF border = toColorRef(state.palette.border);
    DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &border, sizeof(border));
}

static LRESULT CALLBACK dialogProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_ERASEBKGND:
        return 1;
    case WM_PAINT: {
        PAINTSTRUCT ps = {};
        HDC dc = BeginPaint(hwnd, &ps);
        RECT rc = {};
        GetClientRect(hwnd, &rc);
        HDC memDc = CreateCompatibleDC(dc);
        HBITMAP bmp = CreateCompatibleBitmap(dc, rc.right, rc.bottom);
        HGDIOBJ prev = SelectObject(memDc, bmp);
        paintDialogBackground(memDc, rc);
        BitBlt(dc, 0, 0, rc.right, rc.bottom, memDc, 0, 0, SRCCOPY);
        SelectObject(memDc, prev);
        DeleteObject(bmp);
        DeleteDC(memDc);
        EndPaint(hwnd, &ps);
        return 0;
    }
    case WM_CTLCOLOREDIT:
    case WM_CTLCOLORLISTBOX: {
        HDC hdc = reinterpret_cast<HDC>(wp);
        SetTextColor(hdc, toColorRef(state.palette.text_primary));
        SetBkColor(hdc, fieldBg());
        return reinterpret_cast<LRESULT>(state.fieldBrush);
    }
    case WM_CTLCOLORSTATIC: {
        HDC hdc = reinterpret_cast<HDC>(wp);
        SetTextColor(hdc, toColorRef(state.palette.text_muted));
        SetBkColor(hdc, surfaceBg());
        return reinterpret_cast<LRESULT>(state.bgBrush);
    }
    case WM_DRAWITEM:
        drawOwnerItem(*reinterpret_cast<const DRAWITEMSTRUCT*>(lp));
        return TRUE;
    case DM_GETDEFID:
        SetWindowLongPtrW(hwnd, DWLP_MSGRESULT, MAKELRESULT(IDOK, DC_HASDEFID));
        return TRUE;
    case WM_COMMAND: {
        if (state.synchronizing) return 0;
        const int id = LOWORD(wp);
        const int code = HIWORD(wp);

        if (id == IDOK && code == BN_CLICKED) {
            acceptCurrentDialog();
            return 0;
        }
        if ((id == IDCANCEL || id == idClose) && code == BN_CLICKED) {
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_CANCEL);
            return 0;
        }
        if (id == idSaveClose && code == BN_CLICKED) {
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_SAVE_CLOSE);
            return 0;
        }
        if (id == idDiscardClose && code == BN_CLICKED) {
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_DISCARD_CLOSE);
            return 0;
        }
        if (id == idQuery && code == EN_CHANGE) {
            wchar_t q[512] = {};
            GetWindowTextW(GetDlgItem(hwnd, idQuery), q, ARRAYSIZE(q));
            notifyEvent(SWEEP_DIALOG_EV_QUERY, 0, q, nullptr);
            return 0;
        }
        if ((id == idList || id == idThemeGrid) && (code == LBN_SELCHANGE || code == LBN_DBLCLK)) {
            HWND list = GetDlgItem(hwnd, id);
            int sel = static_cast<int>(SendMessageW(list, LB_GETCURSEL, 0, 0));
            if (sel >= 0 && static_cast<size_t>(sel) < state.visibleCount) {
                const uint32_t val = state.items[state.visibleIndices[sel]].value;
                if (code == LBN_DBLCLK) {
                    closeDialogWindow(true);
                    notifyEvent(SWEEP_DIALOG_EV_CHOOSE, val);
                } else if (state.kind == SWEEP_DIALOG_THEME_STUDIO) {
                    notifyEvent(SWEEP_DIALOG_EV_PREVIEW, val);
                }
            }
            return 0;
        }
        if (state.kind == SWEEP_DIALOG_FIND_REPLACE && code == BN_CLICKED) {
            wchar_t q[512] = {}, r[512] = {};
            GetWindowTextW(GetDlgItem(hwnd, idQuery), q, ARRAYSIZE(q));
            GetWindowTextW(GetDlgItem(hwnd, idReplace), r, ARRAYSIZE(r));
            if (id == idFindNext) notifyEvent(SWEEP_DIALOG_EV_FIND_NEXT, 0, q, r);
            else if (id == idFindPrev) notifyEvent(SWEEP_DIALOG_EV_FIND_PREV, 0, q, r);
            else if (id == idReplaceOne) notifyEvent(SWEEP_DIALOG_EV_REPLACE, 0, q, r);
            else if (id == idReplaceAll) notifyEvent(SWEEP_DIALOG_EV_REPLACE_ALL, 0, q, r);
            else if (id == idCaseToggle) {
                state.findCaseSensitive = !state.findCaseSensitive;
                InvalidateRect(GetDlgItem(hwnd, idCaseToggle), nullptr, FALSE);
                notifyEvent(SWEEP_DIALOG_EV_FIND_OPTIONS, state.findCaseSensitive ? 1u : 0u, q, r);
            }
            return 0;
        }
        if (state.kind == SWEEP_DIALOG_THEME_STUDIO && code == BN_CLICKED) {
            if (id == idThemeTabDark || id == idThemeTabLight) {
                state.themeShowDark = (id == idThemeTabDark);
                rebuildVisibleThemeItems();
                populateDialogList(state.selected);
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            return 0;
        }
        if (state.kind == SWEEP_DIALOG_SETTINGS) {
            if (code == BN_CLICKED && (id == idPageEditor || id == idPageAppearance || id == idPageTerminal)) {
                state.settingsPage = (id == idPageEditor) ? 0 : (id == idPageAppearance ? 1 : 2);
                refreshSettingsVisibility();
                InvalidateRect(hwnd, nullptr, FALSE);
                return 0;
            }
            bool changed = false;
            if (code == BN_CLICKED) {
                if (id == idSetInsertSpaces) { state.settings.insert_spaces = !state.settings.insert_spaces; changed = true; }
                else if (id == idSetLineNumbers) { state.settings.show_line_numbers = !state.settings.show_line_numbers; changed = true; }
                else if (id == idSetActiveLine) { state.settings.highlight_active_line = !state.settings.highlight_active_line; changed = true; }
                else if (id == idSetCursorBlink) { state.settings.cursor_blink = !state.settings.cursor_blink; changed = true; }
                else if (id == idSetSidebar) { state.settings.show_sidebar = !state.settings.show_sidebar; changed = true; }
                else if (id == idSetMinimap) { state.settings.show_minimap = !state.settings.show_minimap; changed = true; }
                if (changed) InvalidateRect(GetDlgItem(hwnd, id), nullptr, FALSE);
            } else if (code == CBN_SELCHANGE) {
                int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, id), CB_GETCURSEL, 0, 0));
                if (sel >= 0) {
                    if (id == idSetFontFamily) {
                        wchar_t buf[128] = {};
                        SendMessageW(GetDlgItem(hwnd, id), CB_GETLBTEXT, sel, reinterpret_cast<LPARAM>(buf));
                        memset(state.settings.font_family, 0, sizeof(state.settings.font_family));
                        encodeUtf8(buf, state.settings.font_family, sizeof(state.settings.font_family), nullptr);
                        changed = true;
                    } else if (id == idSetTheme && static_cast<size_t>(sel) < state.itemCount) {
                        state.settings.theme_index = state.items[sel].value;
                        changed = true;
                    } else if (id == idSetDensity) {
                        state.settings.ui_density = static_cast<uint32_t>(sel);
                        changed = true;
                    }
                }
            } else if (code == EN_CHANGE) {
                wchar_t buf[16] = {};
                GetWindowTextW(GetDlgItem(hwnd, id), buf, ARRAYSIZE(buf));
                int v = _wtoi(buf);
                if (id == idSetEdFontSize && v >= 9 && v <= 32) { state.settings.editor_font_size = static_cast<uint32_t>(v); changed = true; }
                else if (id == idSetTermFontSize && v >= 9 && v <= 32) { state.settings.terminal_font_size = static_cast<uint32_t>(v); changed = true; }
                else if (id == idSetTabSize && v >= 2 && v <= 8) { state.settings.tab_size = static_cast<uint32_t>(v); changed = true; }
            }
            if (changed) notifyEvent(SWEEP_DIALOG_EV_SETTINGS);
            return 0;
        }
        return 0;
    }
    case WM_CLOSE:
        closeDialogWindow(true);
        notifyEvent(SWEEP_DIALOG_EV_CANCEL);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

} // namespace sweep::dialog

void initializeDialogs(HWND owner, SweepWindowCallbacks callbacks) {
    using namespace sweep::dialog;
    state.owner = owner;
    state.callbacks = callbacks;
    if (!state.gdiplusToken) {
        Gdiplus::GdiplusStartupInput input;
        Gdiplus::GdiplusStartup(&state.gdiplusToken, &input, nullptr);
    }
}

bool routeDialogMessage(MSG& message) {
    using namespace sweep::dialog;
    if (!state.active || !IsWindow(state.window)) return false;

    const bool forDialog = (GetAncestor(message.hwnd, GA_ROOT) == state.window || message.hwnd == state.window);
    if (message.message == WM_KEYDOWN && forDialog) {
        if (message.wParam == VK_ESCAPE) {
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_CANCEL);
            return true;
        }
        if (message.wParam == VK_RETURN) {
            acceptCurrentDialog();
            return true;
        }
        const bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
        const bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
        const bool alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
        if (ctrl && !alt) {
            const uint32_t vk = static_cast<uint32_t>(message.wParam);
            const bool isGlobalShortcut =
                vk == 'P' || vk == 'M' || vk == 'O' || vk == 'S' || vk == 'G' ||
                vk == 'F' || vk == 'H' || vk == 'B' || vk == 'N' || vk == 'W' ||
                vk == 0xBC || vk == 0xC0 || vk == 0xDC;
            if (isGlobalShortcut && !(vk == 'F' && state.kind == SWEEP_DIALOG_FIND_REPLACE && !shift)) {
                closeDialogWindow(true);
                notifyEvent(SWEEP_DIALOG_EV_CANCEL);
                if (state.callbacks.key) {
                    const uint32_t mods = SWEEP_MOD_CTRL | (shift ? SWEEP_MOD_SHIFT : 0u);
                    const uint32_t scan = (static_cast<uint32_t>(message.lParam) >> 16) & 0xFFu;
                    (void)state.callbacks.key(state.callbacks.context, vk, scan, mods, true);
                }
                return true;
            }
        }
    }
    if (forDialog) {
        return IsDialogMessageW(state.window, &message) != FALSE;
    }
    return false;
}

void repositionDialogs() {
    using namespace sweep::dialog;
    if (!state.active || !IsWindow(state.window)) return;
    if (IsWindow(state.backdrop)) {
        RECT client = {};
        GetClientRect(state.owner, &client);
        POINT tl = { client.left, client.top };
        POINT br = { client.right, client.bottom };
        ClientToScreen(state.owner, &tl);
        ClientToScreen(state.owner, &br);
        SetWindowPos(state.backdrop, nullptr, tl.x, tl.y, br.x - tl.x, br.y - tl.y, SWP_NOACTIVATE | SWP_NOZORDER);
    }
    RECT rc = {};
    computeDialogBounds(rc);
    SetWindowPos(state.window, nullptr, rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top, SWP_NOACTIVATE | SWP_NOZORDER);
}

void destroyDialogs() {
    using namespace sweep::dialog;
    closeDialogWindow(false);
    if (state.gdiplusToken) {
        Gdiplus::GdiplusShutdown(state.gdiplusToken);
        state.gdiplusToken = 0;
    }
}

HWND activeDialogWindow() {
    return sweep::dialog::state.window;
}

extern "C" int sweep_dialog_open(SweepDialogRequest req) {
    using namespace sweep::dialog;
    if (!IsWindow(state.owner)) return ERROR_INVALID_WINDOW_HANDLE;
    if (state.active) closeDialogWindow(false);

    state.kind = req.kind;
    state.selected = req.selected;
    state.hoveredListIndex = -1;
    state.palette = req.palette;
    state.settings = req.settings;
    state.findReplaceMode = req.find_replace_mode;
    state.findCaseSensitive = req.find_case_sensitive;
    state.findWholeWord = req.find_whole_word;
    state.matchCurrent = req.match_current;
    state.matchTotal = req.match_total;
    decodeUtf8(req.title, state.title, ARRAYSIZE(state.title));
    decodeUtf8(req.description, state.description, ARRAYSIZE(state.description));
    decodeUtf8(req.initial_query, state.initialQuery, ARRAYSIZE(state.initialQuery));
    decodeUtf8(req.replace_text, state.replaceText, ARRAYSIZE(state.replaceText));
    copyItemList(req.items, req.item_count);

    state.scale = static_cast<float>(GetDpiForWindow(state.owner)) / 96.0f;
    if (state.scale <= 0.0f) state.scale = 1.0f;
    rebuildGdiResources();

    const HINSTANCE inst = GetModuleHandleW(nullptr);
    WNDCLASSW bwc = {};
    bwc.lpfnWndProc = backdropProc;
    bwc.hInstance = inst;
    bwc.lpszClassName = L"SweepDialogBackdrop";
    bwc.hbrBackground = reinterpret_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
    RegisterClassW(&bwc);

    WNDCLASSW wc = {};
    wc.lpfnWndProc = dialogProc;
    wc.hInstance = inst;
    wc.lpszClassName = L"SweepModalDialog";
    wc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
    RegisterClassW(&wc);

    if (isBlockingModal()) {
        RECT cr = {};
        GetClientRect(state.owner, &cr);
        POINT tl = { cr.left, cr.top };
        POINT br = { cr.right, cr.bottom };
        ClientToScreen(state.owner, &tl);
        ClientToScreen(state.owner, &br);
        state.backdrop = CreateWindowExW(
            WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED,
            L"SweepDialogBackdrop", L"", WS_POPUP,
            tl.x, tl.y, br.x - tl.x, br.y - tl.y,
            state.owner, nullptr, inst, nullptr
        );
        if (state.backdrop) {
            SetLayeredWindowAttributes(state.backdrop, 0, 88, LWA_ALPHA);
            ShowWindow(state.backdrop, SW_SHOWNA);
        }
        EnableWindow(state.owner, FALSE);
    }

    RECT rc = {};
    computeDialogBounds(rc);
    state.window = CreateWindowExW(
        WS_EX_TOOLWINDOW, L"SweepModalDialog", state.title, WS_POPUP,
        rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top,
        state.owner, nullptr, inst, nullptr
    );
    if (!state.window) {
        closeDialogWindow(true);
        return static_cast<int>(GetLastError());
    }

    applyWindowDecor(state.window);
    state.active = true;
    createDialogControls();
    ShowWindow(state.window, SW_SHOW);
    SetActiveWindow(state.window);

    if (HWND focusCtrl = GetDlgItem(state.window, idQuery)) {
        SetFocus(focusCtrl);
        SendMessageW(focusCtrl, EM_SETSEL, 0, -1);
    } else if (HWND grid = GetDlgItem(state.window, idThemeGrid)) {
        SetFocus(grid);
    }
    sweep_dialog_update_match_status(state.matchCurrent, state.matchTotal);
    return 0;
}

extern "C" void sweep_dialog_update_items(const SweepDialogItem* items, size_t count, uint32_t selected) {
    using namespace sweep::dialog;
    if (!state.active || !IsWindow(state.window)) return;
    copyItemList(items, count);
    if (state.kind == SWEEP_DIALOG_THEME_STUDIO) rebuildVisibleThemeItems();
    populateDialogList(selected);
}

extern "C" void sweep_dialog_update_match_status(uint32_t current, uint32_t total) {
    using namespace sweep::dialog;
    state.matchCurrent = current;
    state.matchTotal = total;
    if (!state.active || state.kind != SWEEP_DIALOG_FIND_REPLACE) return;
    HWND badge = GetDlgItem(state.window, idMatchBadge);
    if (!badge) return;
    wchar_t buf[64] = {};
    if (total == 0) wcscpy(buf, L"No results");
    else swprintf(buf, ARRAYSIZE(buf), L"%u of %u", current, total);
    SetWindowTextW(badge, buf);
}

extern "C" void sweep_dialog_close(void) {
    sweep::dialog::closeDialogWindow(true);
}
