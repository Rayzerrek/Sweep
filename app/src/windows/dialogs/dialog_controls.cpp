#include "dialog_internal.h"
#include <uxtheme.h>
#include <math.h>
#include <stdio.h>
#include <wctype.h>

namespace sweep::dialog {

static HANDLE listFrameTimer = nullptr;

static void setDarkScrollTheme(HWND ctrl) {
    SetWindowTheme(ctrl, state.palette.is_dark ? L"DarkMode_Explorer" : L"Explorer", nullptr);
}

static void trackControlState(HWND ctrl, UINT msg) {
    if (msg == WM_SETFOCUS && state.active) state.lastDialogFocus = ctrl;
    if (msg == WM_MOUSEMOVE && state.hoveredControl != ctrl) {
        TRACKMOUSEEVENT tracking = { sizeof(tracking), TME_LEAVE, ctrl, 0 };
        if (TrackMouseEvent(&tracking)) {
            const HWND previous = state.hoveredControl;
            state.hoveredControl = ctrl;
            if (previous) InvalidateRect(previous, nullptr, FALSE);
            InvalidateRect(ctrl, nullptr, FALSE);
        }
    } else if (msg == WM_MOUSELEAVE && state.hoveredControl == ctrl) {
        state.hoveredControl = nullptr;
        InvalidateRect(ctrl, nullptr, FALSE);
    }
}

static LRESULT CALLBACK editSubclassProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    if (msg == WM_KEYDOWN) {
        if ((wp == VK_UP || wp == VK_DOWN) && state.active) {
            if (const auto* setting = numericSetting(GetDlgCtrlID(hwnd))) {
                stepNumericSetting(*setting, wp == VK_UP ? 1 : -1);
                return 0;
            }
        }
        if (wp == 'A' && (GetKeyState(VK_CONTROL) & 0x8000) != 0) {
            SendMessageW(hwnd, EM_SETSEL, 0, -1);
            return 0;
        }
        if (isPickerDialog()) {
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
    if (msg == WM_MOUSEWHEEL && isPickerDialog()) {
        if (HWND list = GetDlgItem(state.window, idList)) {
            SendMessageW(list, WM_MOUSEWHEEL, wp, lp);
            return 0;
        }
    }
    if (msg == WM_CHAR && wp == 1) return 0; // Ctrl+A was handled on keydown.
    if ((msg == WM_SETFOCUS || msg == WM_KILLFOCUS) && state.active) {
        if (msg == WM_SETFOCUS) state.lastDialogFocus = hwnd;
        const RECT frame = editFrame(hwnd);
        InvalidateRect(state.window, &frame, FALSE);
    }
    return DefSubclassProc(hwnd, msg, wp, lp);
}

void resetListScrollState() {
    state.hoveredListIndex = -1;
    state.selectedListIndex = -1;
    state.pressedListIndex = -1;
    state.listScrollY = 0.0f;
    state.listTargetScrollY = 0.0f;
    state.listScrollHoverT = 0.0f;
    state.listScrollActivityT = 0.0f;
    state.listScrollGrabOffset = 0.0f;
    state.listScrollLastTickMs = 0.0;
    state.listScrollLastActivityMs = 0.0;
    state.listScrollHovered = false;
    state.listScrollDragging = false;
}

static float clampFloat(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static void listViewportDip(HWND list, float& outW, float& outH) {
    RECT rc = {};
    GetClientRect(list, &rc);
    const float inv = state.scale > 0.0f ? (1.0f / state.scale) : 1.0f;
    outW = static_cast<float>(rc.right) * inv;
    outH = static_cast<float>(rc.bottom) * inv;
}

static void clampListScroll(HWND list) {
    float vw = 0.0f, vh = 0.0f;
    listViewportDip(list, vw, vh);
    const ListScrollMetrics m = computeListScrollMetrics(vw, vh, state.listScrollY, state.listScrollHoverT);
    state.listScrollY = clampFloat(state.listScrollY, 0.0f, m.maxScroll);
    state.listTargetScrollY = clampFloat(state.listTargetScrollY, 0.0f, m.maxScroll);
}

static void stopListScrollTimer(HWND list) {
    if (!list || !state.listScrollTimerActive) return;
    if (listFrameTimer) {
        CloseHandle(listFrameTimer);
        listFrameTimer = nullptr;
    } else {
        KillTimer(list, timerIdListScroll);
    }
    state.listScrollTimerActive = false;
}

static float scrollbarHoverTarget() {
    return (state.listScrollHovered || state.listScrollDragging) ? 1.0f : 0.0f;
}

static void finishListScroll(HWND list) {
    state.listScrollY = state.listTargetScrollY;
    state.listScrollHoverT = scrollbarHoverTarget();
    state.listScrollActivityT = 0.0f;
    stopListScrollTimer(list);
}

static LONG listFrameIntervalMs(HWND list) {
    MONITORINFOEXW monitor = {};
    monitor.cbSize = sizeof(monitor);
    DEVMODEW mode = {};
    mode.dmSize = sizeof(mode);
    if (GetMonitorInfoW(MonitorFromWindow(list, MONITOR_DEFAULTTONEAREST), &monitor) &&
        EnumDisplaySettingsW(monitor.szDevice, ENUM_CURRENT_SETTINGS, &mode) && mode.dmDisplayFrequency > 1) {
        // Round down so the timer doesn't consistently undersample the display.
        return static_cast<LONG>((mode.dmDisplayFrequency <= 1000) ? 1000 / mode.dmDisplayFrequency : 1);
    }
    return 16;
}

static bool startListFrameTimer(HWND list) {
    listFrameTimer = CreateWaitableTimerExW(nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
                                           TIMER_MODIFY_STATE | SYNCHRONIZE);
    if (!listFrameTimer) return false;
    const LONG interval = listFrameIntervalMs(list);
    LARGE_INTEGER due = {};
    due.QuadPart = -1;
    if (SetWaitableTimer(listFrameTimer, &due, interval, nullptr, nullptr, FALSE)) return true;
    CloseHandle(listFrameTimer);
    listFrameTimer = nullptr;
    return false;
}

static void ensureListScrollTimer(HWND list) {
    if (!sweep_animations_enabled()) {
        finishListScroll(list);
    } else if (!state.listScrollTimerActive) {
        state.listScrollLastTickMs = sweep_time_ms();
        state.listScrollTimerActive = startListFrameTimer(list) || SetTimer(list, timerIdListScroll, 16, nullptr) != 0;
        if (!state.listScrollTimerActive) finishListScroll(list);
    }
}

static void notifyListScrollActivity(HWND list) {
    state.listScrollActivityT = 1.0f;
    state.listScrollLastActivityMs = sweep_time_ms();
    ensureListScrollTimer(list);
}

static float approach(float value, float target, float dt, float timeConstant, float epsilon) {
    // Use elapsed time so wheel events and uneven timer ticks don't change the easing.
    const float remaining = (value - target) * expf(-dt / timeConstant);
    return fabsf(remaining) <= epsilon ? target : target + remaining;
}

static void ensureListItemVisible(HWND list, int index) {
    if (index < 0 || static_cast<size_t>(index) >= state.itemCount) return;
    float vw = 0.0f, vh = 0.0f;
    listViewportDip(list, vw, vh);
    if (vh <= 0.0f) return;
    const float itemTop = static_cast<float>(index) * listRowHeightDip;
    const float itemBottom = itemTop + listRowHeightDip;
    const ListScrollMetrics m = computeListScrollMetrics(vw, vh, state.listScrollY, state.listScrollHoverT);
    float nextScroll = state.listScrollY;
    if (itemTop < nextScroll) {
        nextScroll = itemTop;
    } else if (itemBottom > nextScroll + vh) {
        nextScroll = itemBottom - vh;
    } else {
        return;
    }
    nextScroll = clampFloat(nextScroll, 0.0f, m.maxScroll);
    state.listScrollY = nextScroll;
    state.listTargetScrollY = nextScroll;
}

static int listItemAtDip(HWND list, float xDip, float yDip) {
    if (xDip < 0.0f || yDip < 0.0f || state.itemCount == 0) return -1;
    float vw = 0.0f, vh = 0.0f;
    listViewportDip(list, vw, vh);
    if (xDip >= vw || yDip >= vh) return -1;
    const ListScrollMetrics m = computeListScrollMetrics(vw, vh, state.listScrollY, state.listScrollHoverT);
    if (m.scrollable && xDip >= m.hitX) return -1;
    const int idx = listRowAtPixel(px(yDip) + px(state.listScrollY));
    if (idx < 0 || static_cast<size_t>(idx) >= state.itemCount) return -1;
    return idx;
}

static void advanceListScroll(HWND list) {
    if (!state.listScrollTimerActive) return;
    const float prevY = state.listScrollY;
    const float prevHover = state.listScrollHoverT;
    const float prevActivity = state.listScrollActivityT;
    if (!sweep_animations_enabled()) {
        finishListScroll(list);
    } else {
        const double now = sweep_time_ms();
        const float dt = fmaxf(0.0f, static_cast<float>(now - state.listScrollLastTickMs));
        state.listScrollLastTickMs = now;

        const float targetHover = scrollbarHoverTarget();
        state.listScrollHoverT = approach(prevHover, targetHover, dt, 22.0f, 0.01f);
        state.listScrollY = approach(prevY, state.listTargetScrollY, dt, 48.0f, 0.35f);

        if (state.listScrollDragging) {
            state.listScrollLastActivityMs = now;
        } else if (prevActivity > 0.0f) {
            const float t = clampFloat(static_cast<float>((now - state.listScrollLastActivityMs - 500.0) / 900.0), 0.0f, 1.0f);
            state.listScrollActivityT = 1.0f - t * t * (3.0f - 2.0f * t);
        }

        if (state.listScrollHoverT == targetHover && state.listScrollY == state.listTargetScrollY &&
            state.listScrollActivityT == 0.0f && !state.listScrollDragging) {
            stopListScrollTimer(list);
        }
    }
    if (prevY != state.listScrollY || prevHover != state.listScrollHoverT || prevActivity != state.listScrollActivityT) {
        InvalidateRect(list, nullptr, FALSE);
        // Don't queue a second, low-priority message after the frame timer has fired.
        UpdateWindow(list);
    }
}

static LRESULT CALLBACK customListProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    trackControlState(hwnd, msg);
    switch (msg) {
    case WM_ERASEBKGND:
        return 1;
    case WM_PAINT: {
        PAINTSTRUCT ps = {};
        HDC dc = BeginPaint(hwnd, &ps);
        if (dc) paintDialogList(dc, hwnd);
        EndPaint(hwnd, &ps);
        return 0;
    }
    case WM_SIZE:
        clampListScroll(hwnd);
        InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    case WM_MOUSEMOVE: {
        const float inv = state.scale > 0.0f ? (1.0f / state.scale) : 1.0f;
        const float xDip = static_cast<float>(static_cast<short>(LOWORD(lp))) * inv;
        const float yDip = static_cast<float>(static_cast<short>(HIWORD(lp))) * inv;
        float vw = 0.0f, vh = 0.0f;
        listViewportDip(hwnd, vw, vh);
        const ListScrollMetrics m = computeListScrollMetrics(vw, vh, state.listScrollY, state.listScrollHoverT);

        if (state.listScrollDragging) {
            const float freeTrack = fmaxf(m.trackH - m.thumbH, 1.0f);
            const float ratio = clampFloat((yDip - state.listScrollGrabOffset - m.trackY) / freeTrack, 0.0f, 1.0f);
            state.listScrollY = ratio * m.maxScroll;
            state.listTargetScrollY = state.listScrollY;
            notifyListScrollActivity(hwnd);
            InvalidateRect(hwnd, nullptr, FALSE);
            return 0;
        }

        const bool overSb = m.scrollable && xDip >= m.hitX && xDip <= m.hitX + m.hitW;
        bool redraw = false;
        if (state.listScrollHovered != overSb) {
            state.listScrollHovered = overSb;
            ensureListScrollTimer(hwnd);
            redraw = true;
        }
        const int nextHover = overSb ? -1 : listItemAtDip(hwnd, xDip, yDip);
        if (state.hoveredListIndex != nextHover) {
            state.hoveredListIndex = nextHover;
            redraw = true;
        }
        if (redraw) InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    }
    case WM_MOUSELEAVE: {
        bool redraw = false;
        if (state.hoveredListIndex != -1) {
            state.hoveredListIndex = -1;
            redraw = true;
        }
        if (state.listScrollHovered) {
            state.listScrollHovered = false;
            ensureListScrollTimer(hwnd);
            redraw = true;
        }
        if (redraw) InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    }
    case WM_LBUTTONDOWN: {
        const float inv = state.scale > 0.0f ? (1.0f / state.scale) : 1.0f;
        const float xDip = static_cast<float>(static_cast<short>(LOWORD(lp))) * inv;
        const float yDip = static_cast<float>(static_cast<short>(HIWORD(lp))) * inv;
        float vw = 0.0f, vh = 0.0f;
        listViewportDip(hwnd, vw, vh);
        const ListScrollMetrics m = computeListScrollMetrics(vw, vh, state.listScrollY, state.listScrollHoverT);

        if (m.scrollable && xDip >= m.hitX) {
            if (yDip >= m.thumbY && yDip <= m.thumbY + m.thumbH) {
                state.listScrollDragging = true;
                state.listTargetScrollY = state.listScrollY;
                state.listScrollGrabOffset = yDip - m.thumbY;
                SetCapture(hwnd);
                notifyListScrollActivity(hwnd);
            } else {
                const float dir = (yDip < m.thumbY) ? -1.0f : 1.0f;
                state.listTargetScrollY = clampFloat(state.listTargetScrollY + dir * (m.viewportH * 0.85f), 0.0f, m.maxScroll);
                notifyListScrollActivity(hwnd);
            }
            InvalidateRect(hwnd, nullptr, FALSE);
            return 0;
        }

        const int idx = listItemAtDip(hwnd, xDip, yDip);
        if (idx >= 0) {
            state.listTargetScrollY = state.listScrollY;
            state.pressedListIndex = idx;
            state.selectedListIndex = idx;
            SetCapture(hwnd);
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        return 0;
    }
    case WM_LBUTTONUP: {
        const float inv = state.scale > 0.0f ? (1.0f / state.scale) : 1.0f;
        const float xDip = static_cast<float>(static_cast<short>(LOWORD(lp))) * inv;
        const float yDip = static_cast<float>(static_cast<short>(HIWORD(lp))) * inv;
        if (state.listScrollDragging) {
            state.listScrollDragging = false;
            if (GetCapture() == hwnd) ReleaseCapture();
            POINT pt = {};
            GetCursorPos(&pt);
            ScreenToClient(hwnd, &pt);
            float vw = 0.0f, vh = 0.0f;
            listViewportDip(hwnd, vw, vh);
            const ListScrollMetrics m = computeListScrollMetrics(vw, vh, state.listScrollY, state.listScrollHoverT);
            const float curXDip = static_cast<float>(pt.x) * inv;
            const float curYDip = static_cast<float>(pt.y) * inv;
            state.listScrollHovered = m.scrollable && curXDip >= m.hitX && curXDip <= m.hitX + m.hitW &&
                curYDip >= 0.0f && curYDip <= vh;
            ensureListScrollTimer(hwnd);
            InvalidateRect(hwnd, nullptr, FALSE);
            return 0;
        }
        if (state.pressedListIndex >= 0) {
            state.pressedListIndex = -1;
            if (GetCapture() == hwnd) ReleaseCapture();
            const int idx = listItemAtDip(hwnd, xDip, yDip);
            if (idx >= 0) {
                state.selectedListIndex = idx;
                acceptCurrentDialog();
                return 0;
            }
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        return 0;
    }
    case WM_LBUTTONDBLCLK: {
        const float inv = state.scale > 0.0f ? (1.0f / state.scale) : 1.0f;
        const float xDip = static_cast<float>(static_cast<short>(LOWORD(lp))) * inv;
        const float yDip = static_cast<float>(static_cast<short>(HIWORD(lp))) * inv;
        const int idx = listItemAtDip(hwnd, xDip, yDip);
        if (idx >= 0) {
            state.selectedListIndex = idx;
            acceptCurrentDialog();
        }
        return 0;
    }
    case WM_CAPTURECHANGED:
    case WM_CANCELMODE:
        if (state.listScrollDragging || state.pressedListIndex >= 0) {
            state.listScrollDragging = false;
            state.pressedListIndex = -1;
            ensureListScrollTimer(hwnd);
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        return 0;
    case WM_MOUSEWHEEL: {
        const float notches = static_cast<float>(GET_WHEEL_DELTA_WPARAM(wp)) / static_cast<float>(WHEEL_DELTA);
        float vw = 0.0f, vh = 0.0f;
        listViewportDip(hwnd, vw, vh);
        const ListScrollMetrics m = computeListScrollMetrics(vw, vh, state.listScrollY, state.listScrollHoverT);
        if (m.scrollable && !state.listScrollDragging && state.pressedListIndex < 0) {
            const float delta = -notches * (listRowHeightDip * 2.5f);
            if (delta * (state.listTargetScrollY - state.listScrollY) < 0.0f) {
                state.listTargetScrollY = state.listScrollY;
            }
            state.listTargetScrollY = clampFloat(state.listTargetScrollY + delta, 0.0f, m.maxScroll);
            state.hoveredListIndex = -1;
            notifyListScrollActivity(hwnd);
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        return 0;
    }
    case WM_TIMER:
        if (wp == timerIdListScroll) {
            if (!listFrameTimer) advanceListScroll(hwnd);
            return 0;
        }
        break;
    case WM_DESTROY:
        stopListScrollTimer(hwnd);
        releaseListPaintBuffer();
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static LRESULT CALLBACK buttonSubclassProc(HWND ctrl, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    trackControlState(ctrl, msg);
    const LRESULT result = DefSubclassProc(ctrl, msg, wp, lp);
    if (msg == WM_SETFOCUS || msg == WM_KILLFOCUS) InvalidateRect(ctrl, nullptr, FALSE);
    return result;
}

static LRESULT CALLBACK themedComboProc(HWND ctrl, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    trackControlState(ctrl, msg);
    if (msg == WM_ERASEBKGND) return 1;
    if (msg == WM_PAINT || msg == WM_PRINTCLIENT) {
        PAINTSTRUCT ps = {};
        HDC dc = msg == WM_PAINT ? BeginPaint(ctrl, &ps) : reinterpret_cast<HDC>(wp);
        if (dc) paintComboControl(dc, ctrl);
        if (msg == WM_PAINT) EndPaint(ctrl, &ps);
        return 0;
    }
    const LRESULT result = DefSubclassProc(ctrl, msg, wp, lp);
    if (msg == WM_SETFOCUS || msg == WM_KILLFOCUS || msg == CB_SETCURSEL || msg == CB_SHOWDROPDOWN ||
        msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN || msg == WM_LBUTTONDOWN || msg == WM_LBUTTONUP) {
        InvalidateRect(ctrl, nullptr, FALSE);
    }
    return result;
}

static HWND withSubclass(HWND ctrl, SUBCLASSPROC proc) {
    if (!ctrl || SetWindowSubclass(ctrl, proc, 1, 0)) return ctrl;
    DestroyWindow(ctrl);
    return nullptr;
}

static HWND makeEdit(int id, const wchar_t* text, const wchar_t* placeholder, bool numberOnly = false) {
    DWORD style = WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_AUTOHSCROLL | (numberOnly ? ES_NUMBER | ES_CENTER : 0);
    HWND h = CreateWindowExW(0, L"EDIT", text ? text : L"", style, 0, 0, 10, 10, state.window,
                             reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    if (h && placeholder) SendMessageW(h, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(placeholder));
    return withSubclass(h, editSubclassProc);
}

static HWND makeButton(int id, const wchar_t* text) {
    HWND h = CreateWindowExW(0, L"BUTTON", text, WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
                             0, 0, 10, 10, state.window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)),
                             GetModuleHandleW(nullptr), nullptr);
    return withSubclass(h, buttonSubclassProc);
}

static bool makeNumericSetting(const NumericSetting& setting) {
    wchar_t value[16] = {}, up[64] = {}, down[64] = {};
    swprintf(value, ARRAYSIZE(value), L"%u", state.settings.*setting.value);
    swprintf(up, ARRAYSIZE(up), L"Increase %ls", setting.name);
    swprintf(down, ARRAYSIZE(down), L"Decrease %ls", setting.name);
    HWND edit = makeEdit(setting.edit, value, nullptr, true);
    if (!edit) return false;
    SendMessageW(edit, EM_SETLIMITTEXT, numericDigits(setting), 0);
    return makeButton(setting.up, up) && makeButton(setting.down, down);
}

static HWND makeLabel(int id, const wchar_t* text) {
    HWND h = CreateWindowExW(0, L"STATIC", text ? text : L"", WS_CHILD | WS_VISIBLE | SS_LEFT | SS_NOPREFIX,
                             0, 0, 10, 10, state.window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    return h;
}

static HWND makeCombo(int id) {
    HWND h = CreateWindowExW(0, L"COMBOBOX", L"",
                             WS_CHILD | WS_VISIBLE | WS_TABSTOP | CBS_DROPDOWNLIST | CBS_OWNERDRAWFIXED | CBS_HASSTRINGS | WS_VSCROLL,
                             0, 0, 10, 10, state.window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    if (h) setDarkScrollTheme(h);
    return withSubclass(h, themedComboProc);
}

bool createDialogControls() {
    const HINSTANCE inst = GetModuleHandleW(nullptr);
    bool complete = false;

    if (isPickerDialog()) {
        WNDCLASSW lwc = {};
        lwc.style = CS_DBLCLKS;
        lwc.lpfnWndProc = customListProc;
        lwc.hInstance = inst;
        lwc.lpszClassName = L"SweepDialogList";
        lwc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
        RegisterClassW(&lwc);

        const wchar_t* cue = state.kind == SWEEP_DIALOG_COMMAND_PALETTE ? L"Type a command..." :
            state.kind == SWEEP_DIALOG_PROJECT_SEARCH ? L"Find in files..." : L"Search files by name (add :line)...";
        HWND query = makeEdit(idQuery, state.initialQuery, cue);
        if (query && state.kind == SWEEP_DIALOG_PROJECT_SEARCH) {
            SendMessageW(query, EM_SETLIMITTEXT, editTextCapacity - 1, 0);
        }
        HWND list = CreateWindowExW(
            0, L"SweepDialogList", L"",
            WS_CHILD | WS_VISIBLE,
            0, 0, 10, 10, state.window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(idList)), inst, nullptr
        );
        complete = query && list;
    } else if (state.kind == SWEEP_DIALOG_QUICK_INPUT) {
        complete = makeLabel(idTitle, state.title) && makeEdit(idQuery, state.initialQuery, state.description);
    } else if (state.kind == SWEEP_DIALOG_FIND_REPLACE) {
        complete = makeEdit(idQuery, state.initialQuery, L"Find...") &&
            makeButton(idCaseToggle, L"Match case") &&
            makeLabel(idMatchBadge, L"No results") &&
            makeButton(idFindPrev, L"Prev") &&
            makeButton(idFindNext, L"Next") &&
            makeButton(idClose, L"\u00D7") &&
            makeEdit(idReplace, state.replaceText, L"Replace...") &&
            makeButton(idReplaceOne, L"Replace") &&
            makeButton(idReplaceAll, L"All");
    } else if (state.kind == SWEEP_DIALOG_SETTINGS) {
        complete = makeButton(idPageEditor, L"Editor") && makeButton(idPageTerminal, L"Terminal");

        HWND themeCb = makeCombo(idSetTheme);
        complete = complete && themeCb;
        if (themeCb) {
            if (SendMessageW(themeCb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"System (Auto)")) < 0) complete = false;
            if (SendMessageW(themeCb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Dark — Sweep Graphite")) < 0) complete = false;
            if (SendMessageW(themeCb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Light — Sweep Paper")) < 0) complete = false;
            const int sel = state.settings.theme_mode == 2u ? 0 : (state.settings.theme_mode == 0u ? 1 : 2);
            SendMessageW(themeCb, CB_SETCURSEL, sel, 0);
        }

        HWND fontCb = makeCombo(idSetFontFamily);
        complete = complete && fontCb;
        const wchar_t* fontChoices[] = {
            L"IoskeleyMono Nerd Font", L"Cascadia Code", L"Cascadia Mono",
            L"JetBrains Mono", L"Fira Code", L"Consolas", L"Courier New",
        };
        wchar_t curFont[128] = {};
        MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(state.settings.font_family), -1, curFont, ARRAYSIZE(curFont));
        int fontSel = -1;
        if (fontCb) {
            for (int i = 0; i < static_cast<int>(ARRAYSIZE(fontChoices)); ++i) {
                if (SendMessageW(fontCb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(fontChoices[i])) < 0) complete = false;
                if (_wcsicmp(curFont, fontChoices[i]) == 0) fontSel = i;
            }
            if (fontSel < 0 && curFont[0]) {
                if (SendMessageW(fontCb, CB_INSERTSTRING, 0, reinterpret_cast<LPARAM>(curFont)) >= 0) fontSel = 0;
            }
            SendMessageW(fontCb, CB_SETCURSEL, fontSel >= 0 ? fontSel : 0, 0);
        }

        // Creation order is tab order, so build editor-page rows top to bottom.
        for (int row = 0; row <= settingsEditorLastRow; ++row) {
            if (row == settingsBackdropRow) {
                HWND backdropCb = makeCombo(idSetBackdrop);
                complete = complete && backdropCb;
                if (backdropCb) {
                    const wchar_t* modes[] = { L"Off", L"Mica", L"Mica Alt", L"Acrylic" };
                    for (const wchar_t* mode : modes) {
                        if (SendMessageW(backdropCb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(mode)) < 0) complete = false;
                    }
                    const uint32_t mode = state.settings.backdrop_mode;
                    SendMessageW(backdropCb, CB_SETCURSEL, mode < ARRAYSIZE(modes) ? mode : 2, 0);
                }
            }
            for (const auto& setting : numericSettings) {
                if (setting.page == 0 && setting.row == row) complete = complete && makeNumericSetting(setting);
            }
            for (const auto& check : settingsCheckBoxes) {
                if (check.row == row) complete = complete && makeButton(check.id, check.label);
            }
        }
        for (const auto& setting : numericSettings) {
            if (setting.page != 0) complete = complete && makeNumericSetting(setting);
        }

        complete = complete && makeCombo(idShellDefault) &&
            makeLabel(idShellHeading, L"Shell Profiles") &&
            makeLabel(idShellHint, L"Choose which profiles appear in the terminal menu.") &&
            makeButton(idShellForm, L"Add Profile...") &&
            makeLabel(idShellEmpty, L"No shell profiles found.");
        for (int i = 0; i < SWEEP_SETTINGS_SHELL_COUNT; ++i) {
            complete = complete && makeButton(idShellOptionFirst + i, L"");
        }
        complete = complete &&
            makeLabel(idShellNameLabel, L"Name") &&
            makeEdit(idShellName, L"", L"e.g. PowerShell without profile") &&
            makeLabel(idShellPathLabel, L"Executable") &&
            makeEdit(idShellPath, L"", L"Full path to an .exe file") &&
            makeButton(idShellBrowse, L"Browse...") &&
            makeLabel(idShellArgsLabel, L"Arguments") &&
            makeEdit(idShellArgs, L"", L"Optional, e.g. -NoLogo -NoProfile") &&
            makeButton(idShellAdd, L"Add Profile") &&
            makeLabel(idShellStatus, L"") &&
            makeButton(idClose, L"Done");
        if (complete) {
            SendDlgItemMessageW(state.window, idShellName, EM_SETLIMITTEXT, SWEEP_SHELL_NAME_BYTES, 0);
            SendDlgItemMessageW(state.window, idShellPath, EM_SETLIMITTEXT, SWEEP_SHELL_COMMAND_PART_BYTES, 0);
            SendDlgItemMessageW(state.window, idShellArgs, EM_SETLIMITTEXT, SWEEP_SHELL_COMMAND_PART_BYTES, 0);
        }

        if (complete && state.settingsPage == 1) refreshShellControls();
        refreshSettingsVisibility();
    } else if (state.kind == SWEEP_DIALOG_WORKSPACE_TRUST) {
        complete = makeButton(idClose, L"Keep Restricted") && makeButton(idTrustFolder, L"Trust Folder") &&
            makeLabel(idTrustExplanation, L"Trust enables language servers (LSP) and project tools like formatters. "
                                          L"Only trust folders from sources you know.") &&
            makeLabel(idTrustHint, L"You can still browse and edit files without trust.");
        HWND path = complete ? makeEdit(idTrustPath, state.description, nullptr) : nullptr;
        complete = path && SendMessageW(path, EM_SETREADONLY, TRUE, 0);
    } else if (state.kind == SWEEP_DIALOG_CONFIRM_DELETE) {
        complete = makeButton(idSaveClose, L"Delete") && makeButton(idClose, L"Cancel");
    } else if (state.kind == SWEEP_DIALOG_CONFIRM_CLOSE) {
        complete = makeButton(idSaveClose, L"Save") &&
            makeButton(idDiscardClose, L"Don't Save") && makeButton(idClose, L"Cancel");
    }

    if (complete) {
        refreshDialogControlMetrics();
        layoutDialogControls();
        populateDialogList(state.selected);
    }
    return complete;
}

void refreshDialogControlMetrics() {
    for (HWND ctrl = GetWindow(state.window, GW_CHILD); ctrl; ctrl = GetWindow(ctrl, GW_HWNDNEXT)) {
        const int id = GetDlgCtrlID(ctrl);
        HFONT font = state.font;
        if (id == idTitle) font = state.boldFont;
        else if (id == idMatchBadge || id == idShellHint || id == idShellStatus || id == idShellEmpty || id == idTrustHint) font = state.smallFont;
        SendMessageW(ctrl, WM_SETFONT, reinterpret_cast<WPARAM>(font), FALSE);
        if (id == idList) {
            clampListScroll(ctrl);
            InvalidateRect(ctrl, nullptr, FALSE);
        } else if (id == idSetTheme || id == idSetFontFamily || id == idSetBackdrop || id == idShellDefault) {
            SendMessageW(ctrl, CB_SETITEMHEIGHT, static_cast<WPARAM>(-1), px(24));
            SendMessageW(ctrl, CB_SETITEMHEIGHT, 0, px(28));
        }
    }
}

void refreshDialogThemes() {
    if (!state.window) return;
    for (const int id : settingsComboIds) {
        if (HWND ctrl = GetDlgItem(state.window, id)) setDarkScrollTheme(ctrl);
    }
}

void refreshSettingsVisibility() {
    if (state.kind != SWEEP_DIALOG_SETTINGS) return;
    const int p = state.settingsPage;
    auto show = [](int id, bool vis) {
        if (HWND h = GetDlgItem(state.window, id)) ShowWindow(h, vis ? SW_SHOWNA : SW_HIDE);
    };
    show(idSetTheme, p == 0);
    show(idSetFontFamily, p == 0);
    show(idSetBackdrop, p == 0);
    for (const auto& setting : numericSettings) {
        show(setting.edit, p == setting.page);
        show(setting.up, p == setting.page);
        show(setting.down, p == setting.page);
    }
    for (const auto& check : settingsCheckBoxes) show(check.id, p == 0);

    const bool terminal = p == 1;
    const bool form = terminal && state.shellFormOpen;
    const bool list = terminal && !form;
    const int terminalIds[] = { idShellDefault, idShellHeading, idShellHint, idShellForm, idShellStatus };
    for (const int id : terminalIds) show(id, terminal);
    for (int id = idShellNameLabel; id <= idShellAdd; ++id) show(id, form);
    show(idShellEmpty, list && state.shellCount == 0);
    for (int i = 0; i < SWEEP_SETTINGS_SHELL_COUNT; ++i) {
        show(idShellOptionFirst + i, list && static_cast<size_t>(i) < state.shellCount);
    }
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

    if (isPickerDialog()) {
        const RECT frame = pickerQueryFrame(w);
        int editHeight = px(20);
        if (HDC dc = GetDC(state.window)) {
            HGDIOBJ oldFont = SelectObject(dc, state.font);
            TEXTMETRICW metrics = {};
            if (GetTextMetricsW(dc, &metrics)) editHeight = metrics.tmHeight + px(2);
            if (oldFont) SelectObject(dc, oldFont);
            ReleaseDC(state.window, dc);
        }
        const int inset = px(7);
        place(idQuery, frame.left + inset, (frame.top + frame.bottom - editHeight) / 2,
              frame.right - frame.left - 2 * inset, editHeight);
        const int listTop = frame.bottom + px(4);
        place(idList, px(12), listTop, w - px(24), h - px(42) - listTop);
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

        if (HWND rep = GetDlgItem(state.window, idReplace)) ShowWindow(rep, state.findReplaceMode ? SW_SHOWNA : SW_HIDE);
        if (HWND ro = GetDlgItem(state.window, idReplaceOne)) ShowWindow(ro, state.findReplaceMode ? SW_SHOWNA : SW_HIDE);
        if (HWND ra = GetDlgItem(state.window, idReplaceAll)) ShowWindow(ra, state.findReplaceMode ? SW_SHOWNA : SW_HIDE);
        if (state.findReplaceMode) {
            place(idReplace, px(18), px(54), px(210), px(22));
            place(idReplaceOne, px(240), px(50), px(72), px(28));
            place(idReplaceAll, px(318), px(50), px(54), px(28));
        }
    } else if (state.kind == SWEEP_DIALOG_SETTINGS) {
        place(idPageEditor, px(22), px(56), px(90), px(30));
        place(idPageTerminal, px(118), px(56), px(90), px(30));
        const int right = w - px(24);
        place(idClose, right - px(76), settingsFooterTop(h) + px(13), px(76), px(30));

        const int comboW = px(176);
        place(idSetTheme, right - comboW, settingsRowTop(0) + px(6), comboW, px(120));
        place(idSetFontFamily, right - comboW, settingsRowTop(1) + px(6), comboW, px(172));
        place(idSetBackdrop, right - comboW, settingsRowTop(settingsBackdropRow) + px(6), comboW, px(148));
        for (const auto& setting : numericSettings) {
            const RECT frame = numericFrame(setting, w);
            place(setting.edit, frame.right - px(65), frame.top + px(6), px(36), px(20));
            const int split = frame.top + px(16);
            place(setting.up, frame.right - px(25), frame.top + px(2), px(23), split - frame.top - px(2));
            place(setting.down, frame.right - px(25), split, px(23), frame.bottom - px(2) - split);
        }
        for (const auto& check : settingsCheckBoxes) {
            place(check.id, right - px(46), settingsRowTop(check.row) + px(9), px(46), px(26));
        }

        const int shellComboW = px(220);
        place(idShellDefault, right - shellComboW, settingsRowTop(1) + px(6), shellComboW, px(264));
        place(idShellHeading, px(24), px(211), right - px(160), px(20));
        place(idShellHint, px(24), px(234), right - px(24), px(20));
        place(idShellForm, right - px(112), px(207), px(112), px(28));
        place(idShellEmpty, px(24), px(269), right - px(24), px(20));
        const int colWidth = (right - px(24) - px(16)) / 2;
        for (int i = 0; i < SWEEP_SETTINGS_SHELL_COUNT; ++i) {
            const int x = px(24) + (i % 2) * (colWidth + px(16));
            place(idShellOptionFirst + i, x, px(262 + 29 * (i / 2)), colWidth, px(27));
        }

        const int fieldX = px(141);
        place(idShellNameLabel, px(24), px(278), px(106), px(22));
        place(idShellName, fieldX, px(273), right - fieldX - px(6), px(25));
        place(idShellPathLabel, px(24), px(320), px(106), px(22));
        place(idShellPath, fieldX, px(315), right - fieldX - px(97), px(25));
        place(idShellBrowse, right - px(79), px(312), px(79), px(30));
        place(idShellArgsLabel, px(24), px(362), px(106), px(22));
        place(idShellArgs, fieldX, px(357), right - fieldX - px(6), px(25));
        place(idShellAdd, right - px(108), px(400), px(108), px(30));
        place(idShellStatus, px(24), settingsFooterTop(h) + px(20), right - px(112), px(22));
    } else if (state.kind == SWEEP_DIALOG_WORKSPACE_TRUST) {
        place(idTrustExplanation, px(24), px(62), w - px(48), px(42));
        place(idTrustPath, px(30), px(116), w - px(60), px(22));
        place(idTrustHint, px(24), px(152), w - px(48), px(20));
        place(idClose, w - px(268), h - px(50), px(126), px(32));
        place(idTrustFolder, w - px(134), h - px(50), px(110), px(32));
    } else if (isConfirmationDialog()) {
        if (state.kind == SWEEP_DIALOG_CONFIRM_CLOSE) {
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
    HWND list = GetDlgItem(state.window, idList);
    if (!list) return;
    int selIdx = 0;
    for (size_t i = 0; i < state.itemCount; ++i) {
        const auto& item = state.items[i];
        if (item.value == selectedVal) {
            selIdx = static_cast<int>(i);
            break;
        }
    }
    state.selectedListIndex = state.itemCount > 0 ? selIdx : -1;
    state.hoveredListIndex = -1;
    state.pressedListIndex = -1;
    state.listScrollY = 0.0f;
    state.listTargetScrollY = 0.0f;
    if (state.selectedListIndex >= 0) {
        ensureListItemVisible(list, state.selectedListIndex);
    }
    ShowWindow(list, state.itemCount ? SW_SHOWNA : SW_HIDE);
    RECT rows = {};
    GetWindowRect(list, &rows);
    MapWindowPoints(nullptr, state.window, reinterpret_cast<POINT*>(&rows), 2);
    InvalidateRect(state.window, &rows, FALSE);
    InvalidateRect(list, nullptr, FALSE);
}

bool navigateListFromEdit(HWND list, WPARAM key) {
    if (key != VK_UP && key != VK_DOWN && key != VK_PRIOR && key != VK_NEXT) return false;
    const int count = static_cast<int>(state.itemCount);
    if (count <= 0) return true;
    int sel = state.selectedListIndex;
    if (sel < 0 || sel >= count) sel = 0;
    if (key == VK_UP) sel = (sel == 0) ? count - 1 : sel - 1;
    else if (key == VK_DOWN) sel = (sel + 1 >= count) ? 0 : sel + 1;
    else if (key == VK_PRIOR) sel = sel > 8 ? sel - 8 : 0;
    else sel = sel + 8 < count ? sel + 8 : count - 1;
    state.hoveredListIndex = -1;
    state.selectedListIndex = sel;
    state.listTargetScrollY = state.listScrollY;
    ensureListItemVisible(list, sel);
    InvalidateRect(list, nullptr, FALSE);
    return true;
}

} // namespace sweep::dialog

HANDLE dialogAnimationTimer() {
    return sweep::dialog::listFrameTimer;
}

void advanceDialogAnimation() {
    using namespace sweep::dialog;
    if (!state.window) return;
    if (HWND list = GetDlgItem(state.window, idList)) advanceListScroll(list);
}
