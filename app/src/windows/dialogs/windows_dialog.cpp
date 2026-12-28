#include "dialog_internal.h"
#include "windows_com.h"
#include <shobjidl.h>
#include <dwmapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

static void decodeUtf8(SweepText text, wchar_t* out, int cap) {
    if (!out || cap <= 0) return;
    if (!text.bytes || text.length == 0) {
        out[0] = 0;
        return;
    }
    int n = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(text.bytes), static_cast<int>(text.length), out, cap - 1);
    out[n > 0 ? n : 0] = 0;
}

static void encodeUtf8(const wchar_t* wide, uint8_t* out, size_t cap, size_t* outLen) {
    if (!wide || !wide[0]) {
        if (cap > 0) out[0] = 0;
        if (outLen) *outLen = 0;
        return;
    }
    int n = WideCharToMultiByte(CP_UTF8, 0, wide, -1, reinterpret_cast<char*>(out), static_cast<int>(cap), nullptr, nullptr);
    if (outLen) *outLen = n > 0 ? static_cast<size_t>(n - 1) : 0;
}

static bool isBlockingModal() {
    return state.kind != SWEEP_DIALOG_FIND_REPLACE;
}

static void copyItemList(const SweepDialogItem* inItems, size_t count) {
    state.itemCount = count < maxItems ? count : maxItems;
    for (size_t i = 0; i < state.itemCount; ++i) {
        ItemData& dst = state.items[i];
        dst.value = inItems[i].value;
        decodeUtf8(inItems[i].label, dst.label, ARRAYSIZE(dst.label));
        decodeUtf8(inItems[i].detail, dst.detail, ARRAYSIZE(dst.detail));
    }
}

static void releaseGdiResources() {
    if (state.font) { DeleteObject(state.font); state.font = nullptr; }
    if (state.boldFont) { DeleteObject(state.boldFont); state.boldFont = nullptr; }
    if (state.smallFont) { DeleteObject(state.smallFont); state.smallFont = nullptr; }
    if (state.headingFont) { DeleteObject(state.headingFont); state.headingFont = nullptr; }
    if (state.bgBrush) { DeleteObject(state.bgBrush); state.bgBrush = nullptr; }
    if (state.fieldBrush) { DeleteObject(state.fieldBrush); state.fieldBrush = nullptr; }
    releaseDialogD2dResources();
}

static int CALLBACK enumFontFoundProc(const LOGFONTW*, const TEXTMETRICW*, DWORD, LPARAM lp) {
    *reinterpret_cast<bool*>(lp) = true;
    return 0;
}

static const wchar_t* dialogUiFontFamily() {
    static int cached = -1;
    if (cached < 0) {
        bool found = false;
        if (HDC dc = GetDC(nullptr)) {
            LOGFONTW lf = {};
            lf.lfCharSet = DEFAULT_CHARSET;
            wcscpy(lf.lfFaceName, L"Segoe UI Variable Text");
            EnumFontFamiliesExW(dc, &lf, enumFontFoundProc, reinterpret_cast<LPARAM>(&found), 0);
            ReleaseDC(nullptr, dc);
        }
        cached = found ? 1 : 0;
    }
    return cached ? L"Segoe UI Variable Text" : L"Segoe UI";
}

static HFONT makeUiFont(const wchar_t* family, float size, int weight) {
    return CreateFontW(-px(size), 0, 0, 0, weight, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0,
                       CLEARTYPE_QUALITY, 0, family);
}

static bool rebuildGdiResources() {
    const bool regularSegoe = state.kind == SWEEP_DIALOG_WORKSPACE_TRUST || state.kind == SWEEP_DIALOG_CONFIRM_DELETE;
    const wchar_t* family = regularSegoe ? L"Segoe UI" : dialogUiFontFamily();
    const HFONT font = makeUiFont(family, 13, FW_NORMAL);
    const HFONT bold = regularSegoe ? nullptr : makeUiFont(family, 13, FW_SEMIBOLD);
    const HFONT small = makeUiFont(family, 11.5f, FW_NORMAL);
    const bool regularHeading = regularSegoe || state.kind == SWEEP_DIALOG_SETTINGS;
    const HFONT heading = makeUiFont(family, 18, regularHeading ? FW_NORMAL : FW_SEMIBOLD);
    const HBRUSH bg = CreateSolidBrush(surfaceBg());
    const HBRUSH field = CreateSolidBrush(fieldBg());
    if (!font || (!regularSegoe && !bold) || !small || !heading || !bg || !field) {
        const HGDIOBJ incomplete[] = { font, bold, small, heading, bg, field };
        for (HGDIOBJ object : incomplete) {
            if (object) DeleteObject(object);
        }
        return false;
    }

    const HGDIOBJ previous[] = { state.font, state.boldFont, state.smallFont, state.headingFont, state.bgBrush, state.fieldBrush };
    state.font = font;
    state.boldFont = bold;
    state.smallFont = small;
    state.headingFont = heading;
    state.bgBrush = bg;
    state.fieldBrush = field;
    if (state.window) refreshDialogControlMetrics();
    for (HGDIOBJ object : previous) {
        if (object) DeleteObject(object);
    }
    return true;
}

void notifyEvent(uint32_t ev, uint32_t value, const wchar_t* t1, const wchar_t* t2) {
    if (!state.callbacks.dialog_event) return;
    // A UTF-16 code unit can consume up to three UTF-8 bytes; leave room for the terminator.
    constexpr size_t utf8Capacity = (editTextCapacity - 1) * 3 + 1;
    uint8_t b1[utf8Capacity] = {};
    uint8_t b2[utf8Capacity] = {};
    size_t l1 = 0, l2 = 0;
    if (t1) encodeUtf8(t1, b1, sizeof(b1), &l1);
    if (t2) encodeUtf8(t2, b2, sizeof(b2), &l2);
    state.callbacks.dialog_event(state.callbacks.context, ev, value, b1, l1, b2, l2, state.settings);
}

static bool readShellField(int id, uint8_t* bytes, int capacity, SweepText& field) {
    wchar_t text[SWEEP_SHELL_COMMAND_PART_BYTES + 1];
    const HWND edit = GetDlgItem(state.window, id);
    if (GetWindowTextLengthW(edit) >= static_cast<int>(ARRAYSIZE(text))) return false;
    GetWindowTextW(edit, text, ARRAYSIZE(text));
    const int size = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text, -1,
        reinterpret_cast<char*>(bytes), capacity, nullptr, nullptr);
    if (!size) return false;
    field = { bytes, static_cast<size_t>(size - 1) };
    return true;
}

void selectPreferredShell() {
    const HWND combo = GetDlgItem(state.window, idShellDefault);
    const LRESULT count = SendMessageW(combo, CB_GETCOUNT, 0, 0);
    for (LRESULT i = 0; i < count; ++i) {
        if (SendMessageW(combo, CB_GETITEMDATA, i, 0) != state.preferredShell) continue;
        SendMessageW(combo, CB_SETCURSEL, i, 0);
        break;
    }
}

void refreshShellControls() {
    SweepShellOption options[SWEEP_SETTINGS_SHELL_COUNT] = {};
    state.preferredShell = 0;
    state.shellCount = state.callbacks.settings_shells
        ? state.callbacks.settings_shells(state.callbacks.context, options, &state.preferredShell) : 0;
    const HWND combo = GetDlgItem(state.window, idShellDefault);
    SendMessageW(combo, CB_RESETCONTENT, 0, 0);
    auto addChoice = [combo](const wchar_t* name, size_t choice) {
        const LRESULT index = SendMessageW(combo, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(name));
        if (index >= 0) SendMessageW(combo, CB_SETITEMDATA, index, static_cast<LPARAM>(choice));
    };
    addChoice(L"Auto", 0);
    for (size_t i = 0; i < state.shellCount; ++i) {
        auto& shell = state.shells[i];
        decodeUtf8(options[i].label, shell.label, ARRAYSIZE(shell.label));
        shell.enabled = options[i].enabled;
        if (shell.enabled) addChoice(shell.label, i + 1);
        wchar_t action[264] = {};
        swprintf(action, ARRAYSIZE(action), shell.enabled ? L"Hide %ls" : L"Show %ls", shell.label);
        const HWND button = GetDlgItem(state.window, idShellOptionFirst + static_cast<int>(i));
        SetWindowTextW(button, action);
        InvalidateRect(button, nullptr, FALSE);
    }
    selectPreferredShell();
}

static void showShellError(const char* error) {
    wchar_t message[128] = {};
    if (error) MultiByteToWideChar(CP_UTF8, 0, error, -1, message, ARRAYSIZE(message));
    SetDlgItemTextW(state.window, idShellStatus, message);
}

static void showShellForm(bool open) {
    state.shellFormOpen = open;
    SetDlgItemTextW(state.window, idShellHeading, open ? L"Add Shell Profile" : L"Shell Profiles");
    SetDlgItemTextW(state.window, idShellHint, open ? L"Use a local executable and optional startup arguments."
                                                  : L"Choose which profiles appear in the terminal menu.");
    SetDlgItemTextW(state.window, idShellForm, open ? L"Back to Profiles" : L"Add Profile...");
    showShellError(nullptr);
    refreshSettingsVisibility();
    InvalidateRect(state.window, nullptr, FALSE);
    SetFocus(GetDlgItem(state.window, open ? idShellName : idShellForm));
}

static void addShellProfile() {
    uint8_t name[SWEEP_SHELL_NAME_BYTES + 1];
    uint8_t path[SWEEP_SHELL_COMMAND_PART_BYTES + 1];
    uint8_t args[SWEEP_SHELL_COMMAND_PART_BYTES + 1];
    SweepText n, p, a;
    const char* error = nullptr;
    if (!readShellField(idShellName, name, ARRAYSIZE(name), n)) {
        error = "Enter a name (up to 128 UTF-8 bytes).";
    } else if (!readShellField(idShellPath, path, ARRAYSIZE(path), p)) {
        error = "The executable path is too long or contains invalid text.";
    } else if (!readShellField(idShellArgs, args, ARRAYSIZE(args), a)) {
        error = "Arguments are too long or contain invalid text.";
    } else if (state.callbacks.settings_add_shell) {
        error = state.callbacks.settings_add_shell(state.callbacks.context, n, p, a);
    } else {
        error = "Shell profile settings are unavailable.";
    }
    if (error) {
        showShellError(error);
        return;
    }
    SetDlgItemTextW(state.window, idShellName, L"");
    SetDlgItemTextW(state.window, idShellPath, L"");
    SetDlgItemTextW(state.window, idShellArgs, L"");
    refreshShellControls();
    showShellForm(false);
    SetDlgItemTextW(state.window, idShellStatus, L"Profile added to the terminal menu.");
}

static void browseShellExecutable() {
    SweepComPtr<IFileOpenDialog> picker;
    if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&picker)))) {
        SetDlgItemTextW(state.window, idShellStatus, L"Could not open the file picker. Enter the path manually.");
        return;
    }
    constexpr COMDLG_FILTERSPEC types[] = {{L"Executables (*.exe)", L"*.exe"}};
    picker->SetTitle(L"Choose Shell Executable");
    picker->SetFileTypes(ARRAYSIZE(types), types);
    DWORD options = 0;
    picker->GetOptions(&options);
    picker->SetOptions(options | FOS_FORCEFILESYSTEM | FOS_FILEMUSTEXIST);
    const HWND owner = state.window;
    if (FAILED(picker->Show(owner)) || !state.active || state.window != owner) return;
    SweepComPtr<IShellItem> selection;
    PWSTR path = nullptr;
    if (FAILED(picker->GetResult(&selection)) || FAILED(selection->GetDisplayName(SIGDN_FILESYSPATH, &path))) return;
    SetDlgItemTextW(owner, idShellPath, path);
    CoTaskMemFree(path);
    SetFocus(GetDlgItem(owner, idShellPath));
}

void closeDialogWindow(bool restoreFocus) {
    const HWND dlg = state.window;
    const HWND focus = state.previousFocus;
    const bool restore = restoreFocus && (state.ownerDisabled || (dlg && (GetActiveWindow() == dlg || GetForegroundWindow() == dlg)));
    state.active = false;
    state.window = nullptr;
    state.previousFocus = nullptr;
    state.lastDialogFocus = nullptr;
    state.hoveredControl = nullptr;
    state.backdropPressed = false;
    resetListScrollState();
    if (IsWindow(state.backdrop) && GetCapture() == state.backdrop) ReleaseCapture();
    if (state.ownerDisabled && IsWindow(state.owner)) EnableWindow(state.owner, TRUE);
    state.ownerDisabled = false;
    if (restore && IsWindow(state.owner) && IsWindowEnabled(state.owner)) {
        SetActiveWindow(state.owner);
        SetForegroundWindow(state.owner);
    }
    if (IsWindow(dlg)) DestroyWindow(dlg);
    if (IsWindow(state.backdrop)) DestroyWindow(state.backdrop);
    state.backdrop = nullptr;
    releaseGdiResources();
    if (restore && IsWindow(state.owner) && IsWindowEnabled(state.owner)) {
        SetFocus(IsWindow(focus) ? focus : state.owner);
    }
}

static void acceptWorkspaceTrust() {
    uint8_t folder[SWEEP_WORKSPACE_TRUST_PATH_BYTES];
    size_t len = 0;
    encodeUtf8(state.description, folder, sizeof(folder), &len);
    closeDialogWindow(true);
    if (state.callbacks.dialog_event) {
        state.callbacks.dialog_event(state.callbacks.context, SWEEP_DIALOG_EV_TRUST_FOLDER, 0,
            folder, len, nullptr, 0, state.settings);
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
    if (isConfirmationDialog() || state.kind == SWEEP_DIALOG_WORKSPACE_TRUST) {
        const int targetId = state.kind == SWEEP_DIALOG_CONFIRM_CLOSE ? idSaveClose : idClose;
        if (HWND btn = GetDlgItem(state.window, targetId)) SendMessageW(btn, BM_CLICK, 0, 0);
        return;
    }
    if (state.kind == SWEEP_DIALOG_SETTINGS) {
        closeDialogWindow(true);
        notifyEvent(SWEEP_DIALOG_EV_CANCEL);
        return;
    }
    if (state.kind == SWEEP_DIALOG_QUICK_INPUT) {
        wchar_t q[512] = {};
        if (HWND qh = GetDlgItem(state.window, idQuery)) GetWindowTextW(qh, q, ARRAYSIZE(q));
        closeDialogWindow(true);
        notifyEvent(SWEEP_DIALOG_EV_CHOOSE, 0, q, nullptr);
        return;
    }
    if (GetDlgItem(state.window, idList)) {
        int sel = state.selectedListIndex;
        if (sel < 0 && state.itemCount > 0) sel = 0;
        if (sel >= 0 && static_cast<size_t>(sel) < state.itemCount) {
            const uint32_t val = state.items[sel].value;
            wchar_t q[editTextCapacity] = {};
            if (HWND qh = GetDlgItem(state.window, idQuery)) GetWindowTextW(qh, q, ARRAYSIZE(q));
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_CHOOSE, val, q, nullptr);
        }
    }
}

static RECT ownerClientBounds() {
    RECT rc = {};
    GetClientRect(state.owner, &rc);
    MapWindowPoints(state.owner, nullptr, reinterpret_cast<POINT*>(&rc), 2);
    return rc;
}

static void computeDialogBounds(RECT& outRect) {
    const RECT ownerRc = ownerClientBounds();
    const int ow = ownerRc.right - ownerRc.left;
    const int oh = ownerRc.bottom - ownerRc.top;

    switch (state.kind) {
    case SWEEP_DIALOG_COMMAND_PALETTE:
    case SWEEP_DIALOG_QUICK_OPEN:
    case SWEEP_DIALOG_PROJECT_SEARCH:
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
    case SWEEP_DIALOG_SETTINGS:
        state.width = 620.0f;
        state.height = 608.0f;
        break;
    case SWEEP_DIALOG_CONFIRM_CLOSE:
    case SWEEP_DIALOG_CONFIRM_DELETE:
        state.width = 440.0f;
        state.height = 176.0f;
        break;
    case SWEEP_DIALOG_WORKSPACE_TRUST:
        state.width = 480.0f;
        state.height = 244.0f;
        break;
    default:
        state.width = 520.0f;
        state.height = 360.0f;
        break;
    }

    const int dw = px(state.width);
    const int dh = px(state.height);

    int left = ownerRc.left + (ow - dw) / 2;
    int top = ownerRc.top + (oh - dh) / 2;
    if (state.kind == SWEEP_DIALOG_FIND_REPLACE) {
        left = ownerRc.right - px(18) - dw;
        top = ownerRc.top + px(48);
    } else if (isPickerDialog() || state.kind == SWEEP_DIALOG_QUICK_INPUT) {
        top = ownerRc.top + px(46);
    }

    MONITORINFO monitor = {};
    monitor.cbSize = sizeof(monitor);
    if (GetMonitorInfoW(MonitorFromWindow(state.owner, MONITOR_DEFAULTTONEAREST), &monitor)) {
        const RECT& work = monitor.rcWork;
        const int maxLeft = work.right - dw;
        const int maxTop = work.bottom - dh;
        if (left > maxLeft) left = maxLeft;
        if (left < work.left) left = work.left;
        if (top > maxTop) top = maxTop;
        if (top < work.top) top = work.top;
    }
    outRect = { left, top, left + dw, top + dh };
}

static LRESULT CALLBACK backdropProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
    if (msg == WM_LBUTTONDOWN || msg == WM_RBUTTONDOWN) {
        state.backdropPressed = true;
        SetCapture(hwnd);
        return 0;
    }
    if (msg == WM_CAPTURECHANGED || msg == WM_CANCELMODE) {
        state.backdropPressed = false;
        return 0;
    }
    if (msg == WM_LBUTTONUP || msg == WM_RBUTTONUP) {
        const bool wasPressed = state.backdropPressed;
        state.backdropPressed = false;
        if (GetCapture() == hwnd) ReleaseCapture();
        if (wasPressed && state.active) {
            POINT pt = { static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp)) };
            RECT rc = {};
            GetClientRect(hwnd, &rc);
            bool insideDialog = false;
            if (IsWindow(state.window)) {
                POINT screenPt = pt;
                ClientToScreen(hwnd, &screenPt);
                RECT dlgRc = {};
                if (GetWindowRect(state.window, &dlgRc) && PtInRect(&dlgRc, screenPt)) {
                    insideDialog = true;
                }
            }
            if (PtInRect(&rc, pt) && !insideDialog) {
                closeDialogWindow(true);
                notifyEvent(SWEEP_DIALOG_EV_CANCEL);
            }
        }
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

static bool readNumericSetting(const NumericSetting& setting, uint32_t& value) {
    wchar_t buf[16] = {};
    const int length = GetDlgItemTextW(state.window, setting.edit, buf, ARRAYSIZE(buf));
    if (length < 1 || length > numericDigits(setting)) return false;
    value = 0;
    for (int i = 0; i < length; ++i) {
        if (buf[i] < L'0' || buf[i] > L'9') return false;
        value = value * 10 + static_cast<uint32_t>(buf[i] - L'0');
    }
    return value >= setting.minimum && value <= setting.maximum;
}

void stepNumericSetting(const NumericSetting& setting, int delta) {
    const uint32_t last = state.settings.*setting.value;
    const uint32_t next = delta > 0 ? (last < setting.maximum ? last + 1 : last)
                                   : (last > setting.minimum ? last - 1 : last);
    uint32_t typed = 0;
    if (!readNumericSetting(setting, typed) || typed != next) {
        SetDlgItemInt(state.window, setting.edit, next, FALSE);
    }
}

static LRESULT CALLBACK dialogProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_ACTIVATE:
        if (LOWORD(wp) != WA_INACTIVE && state.active) {
            const HWND cur = GetFocus();
            if (!IsChild(hwnd, cur) && IsWindowVisible(state.lastDialogFocus)) {
                SetFocus(state.lastDialogFocus);
            }
        }
        return 0;
    case WM_LBUTTONDOWN:
    case WM_RBUTTONDOWN:
        if (state.active) {
            if (GetActiveWindow() != hwnd) SetActiveWindow(hwnd);
            const HWND cur = GetFocus();
            if (!IsChild(hwnd, cur) && IsWindowVisible(state.lastDialogFocus)) {
                SetFocus(state.lastDialogFocus);
            }
        }
        return 0;
    case WM_SETFOCUS:
        if (state.active && IsWindowVisible(state.lastDialogFocus)) SetFocus(state.lastDialogFocus);
        return 0;
    case WM_ERASEBKGND:
        return 1;
    case WM_PAINT: {
        PAINTSTRUCT ps = {};
        HDC dc = BeginPaint(hwnd, &ps);
        RECT rc = {};
        GetClientRect(hwnd, &rc);
        paintDialogBackground(dc, rc);
        EndPaint(hwnd, &ps);
        return 0;
    }
    case WM_MOUSEWHEEL:
        if (isPickerDialog()) {
            if (HWND list = GetDlgItem(hwnd, idList)) {
                SendMessageW(list, WM_MOUSEWHEEL, wp, lp);
                return 0;
            }
        }
        break;
    case WM_CTLCOLOREDIT:
    case WM_CTLCOLORLISTBOX: {
        HDC hdc = reinterpret_cast<HDC>(wp);
        SetTextColor(hdc, toColorRef(state.palette.text_primary));
        SetBkColor(hdc, fieldBg());
        return reinterpret_cast<LRESULT>(state.fieldBrush);
    }
    case WM_CTLCOLORBTN:
    case WM_CTLCOLORSTATIC: {
        HDC hdc = reinterpret_cast<HDC>(wp);
        const int id = GetDlgCtrlID(reinterpret_cast<HWND>(lp));
        if (id == idTrustPath) {
            SetTextColor(hdc, toColorRef(state.palette.text_primary));
            SetBkColor(hdc, fieldBg());
            return reinterpret_cast<LRESULT>(state.fieldBrush);
        }
        const bool primary = id == idTitle || id == idShellHeading || isSettingsCheckBox(id);
        SetTextColor(hdc, toColorRef(primary ? state.palette.text_primary : state.palette.text_muted));
        SetBkColor(hdc, surfaceBg());
        return reinterpret_cast<LRESULT>(state.bgBrush);
    }
    case WM_DRAWITEM:
        drawOwnerItem(*reinterpret_cast<const DRAWITEMSTRUCT*>(lp));
        return TRUE;
    case WM_COMMAND: {
        if (!state.active) return 0;
        const int id = LOWORD(wp);
        const int code = HIWORD(wp);

        if ((id == IDCANCEL || id == idClose) && code == BN_CLICKED) {
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_CANCEL);
            return 0;
        }
        if (id == idTrustFolder && code == BN_CLICKED && state.kind == SWEEP_DIALOG_WORKSPACE_TRUST) {
            acceptWorkspaceTrust();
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
            wchar_t q[editTextCapacity] = {};
            GetWindowTextW(GetDlgItem(hwnd, idQuery), q, ARRAYSIZE(q));
            notifyEvent(SWEEP_DIALOG_EV_QUERY, 0, q, nullptr);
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
                notifyEvent(SWEEP_DIALOG_EV_FIND_OPTIONS,
                    (state.findCaseSensitive ? 1u : 0u) | (state.findWholeWord ? 2u : 0u), q, r);
            }
            return 0;
        }
        if (state.kind == SWEEP_DIALOG_SETTINGS) {
            if (const auto* setting = numericSetting(id)) {
                if (state.active && id == setting->edit && (code == EN_CHANGE || code == EN_KILLFOCUS)) {
                    uint32_t value = 0;
                    auto& saved = state.settings.*setting->value;
                    if (readNumericSetting(*setting, value)) {
                        if (value != saved) {
                            saved = value;
                            notifyEvent(SWEEP_DIALOG_EV_SETTINGS);
                        }
                    } else if (code == EN_KILLFOCUS) {
                        SetDlgItemInt(hwnd, id, saved, FALSE);
                    }
                } else if (state.active && code == BN_CLICKED && id != setting->edit) {
                    stepNumericSetting(*setting, id == setting->up ? 1 : -1);
                }
                return 0;
            }
            if (code == BN_CLICKED && (id == idPageEditor || id == idPageTerminal)) {
                state.settingsPage = (id == idPageEditor) ? 0 : 1;
                if (state.settingsPage == 1) refreshShellControls();
                refreshSettingsVisibility();
                InvalidateRect(hwnd, nullptr, FALSE);
                InvalidateRect(GetDlgItem(hwnd, idPageEditor), nullptr, FALSE);
                InvalidateRect(GetDlgItem(hwnd, idPageTerminal), nullptr, FALSE);
                return 0;
            }
            if (state.settingsPage == 1) {
                if (code == BN_CLICKED && id == idShellForm) {
                    showShellForm(!state.shellFormOpen);
                    return 0;
                }
                const int option = id - idShellOptionFirst;
                if (code == BN_CLICKED && option >= 0 && static_cast<size_t>(option) < state.shellCount && !state.shellFormOpen) {
                    const char* error = state.callbacks.settings_toggle_shell
                        ? state.callbacks.settings_toggle_shell(state.callbacks.context, static_cast<uint32_t>(option + 1))
                        : "Shell profile settings are unavailable.";
                    if (!error) refreshShellControls();
                    showShellError(error);
                    return 0;
                }
                if (code == BN_CLICKED && id == idShellAdd) {
                    addShellProfile();
                    return 0;
                }
                if (code == BN_CLICKED && id == idShellBrowse) {
                    browseShellExecutable();
                    return 0;
                }
                if (id >= idShellName && id <= idShellArgs) {
                    if (code == EN_CHANGE) SetDlgItemTextW(hwnd, idShellStatus, L"");
                    return 0;
                }
            }
            bool changed = false;
            if (code == BN_CLICKED) {
                for (const auto& check : settingsCheckBoxes) {
                    if (id != check.id) continue;
                    state.settings.*check.value = !(state.settings.*check.value);
                    changed = true;
                    InvalidateRect(reinterpret_cast<HWND>(lp), nullptr, FALSE);
                    break;
                }
            } else if (id == idSetTheme || id == idSetFontFamily || id == idSetBackdrop || id == idShellDefault) {
                const HWND combo = reinterpret_cast<HWND>(lp);
                int& savedSel = id == idSetTheme ? state.themeSelectionOnOpen
                    : id == idSetFontFamily ? state.fontSelectionOnOpen
                    : id == idSetBackdrop ? state.backdropSelectionOnOpen : state.shellSelectionOnOpen;
                const int selection = static_cast<int>(SendMessageW(combo, CB_GETCURSEL, 0, 0));
                if (code == CBN_DROPDOWN) {
                    savedSel = selection;
                    InvalidateRect(combo, nullptr, FALSE);
                } else if (code == CBN_SELENDCANCEL && savedSel >= 0) {
                    SendMessageW(combo, CB_SETCURSEL, savedSel, 0);
                } else if (code == CBN_CLOSEUP) {
                    savedSel = -1;
                    InvalidateRect(combo, nullptr, FALSE);
                } else if (selection >= 0 && (code == CBN_SELENDOK ||
                           (code == CBN_SELCHANGE && !SendMessageW(combo, CB_GETDROPPEDSTATE, 0, 0)))) {
                    if (id == idShellDefault) {
                        const LRESULT choice = SendMessageW(combo, CB_GETITEMDATA, selection, 0);
                        if (choice >= 0 && static_cast<uint32_t>(choice) != state.preferredShell) {
                            const char* error = state.callbacks.settings_set_default_shell
                                ? state.callbacks.settings_set_default_shell(state.callbacks.context, static_cast<uint32_t>(choice))
                                : "Shell profile settings are unavailable.";
                            if (error) selectPreferredShell();
                            else state.preferredShell = static_cast<uint32_t>(choice);
                            showShellError(error);
                        }
                    } else if (id == idSetBackdrop) {
                        // Combo rows are listed in SweepBackdropMode order.
                        if (state.settings.backdrop_mode != static_cast<uint32_t>(selection)) {
                            state.settings.backdrop_mode = static_cast<uint32_t>(selection);
                            changed = true;
                        }
                    } else if (id == idSetTheme) {
                        const uint32_t wantMode = (selection == 0) ? 2u : (selection == 1 ? 0u : 1u);
                        if (state.settings.theme_mode != wantMode) {
                            state.settings.theme_mode = wantMode;
                            changed = true;
                        }
                    } else {
                        wchar_t name[128] = {};
                        if (SendMessageW(combo, CB_GETLBTEXT, selection, reinterpret_cast<LPARAM>(name)) != CB_ERR) {
                            uint8_t family[sizeof(state.settings.font_family)] = {};
                            encodeUtf8(name, family, sizeof(family), nullptr);
                            if (strcmp(reinterpret_cast<const char*>(state.settings.font_family),
                                       reinterpret_cast<const char*>(family)) != 0) {
                                memcpy(state.settings.font_family, family, sizeof(family));
                                changed = true;
                            }
                        }
                    }
                    InvalidateRect(combo, nullptr, FALSE);
                }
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
}

bool routeDialogMessage(MSG& message) {
    using namespace sweep::dialog;
    if (!state.active || !IsWindow(state.window) ||
        message.message < WM_KEYFIRST || message.message > WM_KEYLAST) return false;

    const bool blocking = isBlockingModal();
    const HWND root = GetAncestor(message.hwnd, GA_ROOT);
    const bool forDialog = root == state.window;
    const bool keydown = message.message == WM_KEYDOWN;
    const WPARAM key = message.wParam;

    if (state.kind == SWEEP_DIALOG_SETTINGS && keydown && (key == VK_ESCAPE || key == VK_RETURN)) {
        for (const int comboId : settingsComboIds) {
            if (HWND combo = GetDlgItem(state.window, comboId)) {
                if (SendMessageW(combo, CB_GETDROPPEDSTATE, 0, 0)) {
                    COMBOBOXINFO info = {};
                    info.cbSize = sizeof(info);
                    if (forDialog || (GetComboBoxInfo(combo, &info) && message.hwnd == info.hwndList)) {
                        // Let the native combo commit or roll back and close its own list first.
                        SendMessageW(combo, WM_KEYDOWN, key, message.lParam);
                        return true;
                    }
                }
            }
        }
    }
    if (!forDialog) return blocking && root == state.owner;
    if (!blocking && (message.message == WM_SYSKEYDOWN || keydown) &&
        (GetKeyState(VK_MENU) & 0x8000) != 0 &&
        (GetKeyState(VK_CONTROL) & 0x8000) == 0 &&
        (GetKeyState(VK_SHIFT) & 0x8000) == 0) {
        if (key == 'C' || key == 'W' || key == VK_RETURN) {
            if ((message.lParam & (1L << 30)) == 0) {
                wchar_t q[512] = {}, r[512] = {};
                if (HWND qh = GetDlgItem(state.window, idQuery)) GetWindowTextW(qh, q, ARRAYSIZE(q));
                if (HWND rh = GetDlgItem(state.window, idReplace)) GetWindowTextW(rh, r, ARRAYSIZE(r));
                if (key == VK_RETURN) {
                    closeDialogWindow(true);
                    notifyEvent(SWEEP_DIALOG_EV_FIND_SELECT_ALL, 0, q, r);
                } else {
                    if (key == 'C') {
                        state.findCaseSensitive = !state.findCaseSensitive;
                        if (HWND button = GetDlgItem(state.window, idCaseToggle)) InvalidateRect(button, nullptr, FALSE);
                    } else {
                        state.findWholeWord = !state.findWholeWord;
                    }
                    notifyEvent(SWEEP_DIALOG_EV_FIND_OPTIONS,
                        (state.findCaseSensitive ? 1u : 0u) | (state.findWholeWord ? 2u : 0u), q, r);
                }
            }
            return true;
        }
    }
    if (!keydown) return false;

    const bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
    const bool repeated = (message.lParam & (1L << 30)) != 0;
    if (key == VK_ESCAPE) {
        if (!repeated) {
            closeDialogWindow(true);
            notifyEvent(SWEEP_DIALOG_EV_CANCEL);
        }
        return true;
    }
    if (key == VK_F3 && state.kind == SWEEP_DIALOG_FIND_REPLACE) {
        if (!repeated) {
            wchar_t q[512] = {}, r[512] = {};
            if (HWND qh = GetDlgItem(state.window, idQuery)) GetWindowTextW(qh, q, ARRAYSIZE(q));
            if (HWND rh = GetDlgItem(state.window, idReplace)) GetWindowTextW(rh, r, ARRAYSIZE(r));
            notifyEvent(shift ? SWEEP_DIALOG_EV_FIND_PREV : SWEEP_DIALOG_EV_FIND_NEXT, 0, q, r);
        }
        return true;
    }
    if (key == VK_LEFT || key == VK_RIGHT || key == VK_UP || key == VK_DOWN) {
        const HWND focused = GetFocus();
        if (IsChild(state.window, focused) &&
            (SendMessageW(focused, WM_GETDLGCODE, 0, 0) & DLGC_BUTTON) != 0) {
            const bool prev = (key == VK_LEFT || key == VK_UP);
            if (HWND next = GetNextDlgTabItem(state.window, focused, prev)) {
                state.lastDialogFocus = next;
                SetFocus(next);
            }
            return true;
        }
    }
    if (key == VK_RETURN) {
        const HWND focused = GetFocus();
        const int id = GetDlgCtrlID(focused);
        if (state.kind == SWEEP_DIALOG_SETTINGS && state.settingsPage == 1 &&
            (id == idShellName || id == idShellPath || id == idShellArgs)) {
            if (!repeated) addShellProfile();
            return true;
        }
        if (IsChild(state.window, focused) &&
            (SendMessageW(focused, WM_GETDLGCODE, 0, 0) & DLGC_BUTTON)) {
            if (!repeated) SendMessageW(focused, BM_CLICK, 0, 0);
        } else if (!repeated || !blocking) {
            acceptCurrentDialog();
        }
        return true;
    }
    if (key == VK_TAB) {
        if (state.kind == SWEEP_DIALOG_SETTINGS && (GetKeyState(VK_CONTROL) & 0x8000)) {
            if (!repeated) {
                const int id = state.settingsPage == 0 ? idPageTerminal : idPageEditor;
                if (HWND page = GetDlgItem(state.window, id)) {
                    SetFocus(page);
                    SendMessageW(page, BM_CLICK, 0, 0);
                }
            }
            return true;
        }
        const HWND focused = GetFocus();
        if (HWND next = GetNextDlgTabItem(state.window, IsChild(state.window, focused) ? focused : nullptr, shift)) {
            state.lastDialogFocus = next;
            SetFocus(next);
            if (SendMessageW(next, WM_GETDLGCODE, 0, 0) & DLGC_HASSETSEL) {
                SendMessageW(next, EM_SETSEL, 0, -1);
            }
        }
        return true;
    }
    if (!blocking && (GetKeyState(VK_CONTROL) & 0x8000) != 0 && (GetKeyState(VK_MENU) & 0x8000) == 0) {
        const uint32_t vk = static_cast<uint32_t>(key);
        if (vk == 'F' && !shift) {
            if (HWND qh = GetDlgItem(state.window, idQuery)) {
                state.lastDialogFocus = qh;
                SetFocus(qh);
                SendMessageW(qh, EM_SETSEL, 0, -1);
            }
            return true;
        }
        const bool closesFind =
            vk == 'P' || vk == 'O' || vk == 'G' || vk == 0xBC;
        const bool forwardsLive =
            vk == 'S' || vk == 'H' || vk == 'B' || vk == 'N' || vk == 'W' ||
            vk == 0xC0 || vk == 0xDC || (vk == 'F' && shift);
        if (closesFind || forwardsLive) {
            const auto callbacks = state.callbacks;
            if (closesFind) {
                closeDialogWindow(true);
                notifyEvent(SWEEP_DIALOG_EV_CANCEL);
            }
            if (callbacks.key) {
                const uint32_t mods = SWEEP_MOD_CTRL | (shift ? SWEEP_MOD_SHIFT : 0u);
                const uint32_t scan = (static_cast<uint32_t>(message.lParam) >> 16) & 0xFFu;
                (void)callbacks.key(callbacks.context, vk, scan, mods, true);
            }
            return true;
        }
    }
    return false;
}

void repositionDialogs() {
    using namespace sweep::dialog;
    if (!state.active || !IsWindow(state.window)) return;
    const float scale = static_cast<float>(GetDpiForWindow(state.owner)) / 96.0f;
    bool dpiChanged = false;
    if (scale > 0.0f && state.scale != scale) {
        const float previous = state.scale;
        state.scale = scale;
        dpiChanged = rebuildGdiResources();
        if (!dpiChanged) state.scale = previous;
    }
    RECT rc = {};
    computeDialogBounds(rc);
    SetWindowPos(state.window, HWND_TOP, rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top, SWP_NOACTIVATE);
    if (IsWindow(state.backdrop)) {
        const RECT client = ownerClientBounds();
        SetWindowPos(state.backdrop, state.window, client.left, client.top, client.right - client.left, client.bottom - client.top,
                     SWP_NOACTIVATE);
    }
    if (dpiChanged) {
        layoutDialogControls();
        RedrawWindow(state.window, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN);
    }
}

void destroyDialogs() {
    sweep::dialog::closeDialogWindow(false);
}

bool isOwnedDialogWindow(HWND hwnd) {
    using namespace sweep::dialog;
    if (!state.active || !hwnd) return false;
    return hwnd == state.window || hwnd == state.backdrop ||
           (IsWindow(state.window) && IsChild(state.window, hwnd));
}

void activateOwnedDialogIfBlocking() {
    using namespace sweep::dialog;
    if (!state.active || !isBlockingModal() || !IsWindow(state.window)) return;
    SetWindowPos(state.window, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    SetActiveWindow(state.window);
    if (IsWindowVisible(state.lastDialogFocus)) SetFocus(state.lastDialogFocus);
}

extern "C" int sweep_dialog_open(SweepDialogRequest req) {
    using namespace sweep::dialog;
    if (!IsWindow(state.owner)) return ERROR_INVALID_WINDOW_HANDLE;
    if (state.active) closeDialogWindow(true);
    const HWND focus = GetFocus();
    state.previousFocus = (focus == state.owner || IsChild(state.owner, focus)) ? focus : nullptr;

    state.kind = req.kind;
    state.selected = req.selected;
    resetListScrollState();
    state.themeSelectionOnOpen = -1;
    state.fontSelectionOnOpen = -1;
    state.backdropSelectionOnOpen = -1;
    state.shellSelectionOnOpen = -1;
    state.shellCount = 0;
    state.shellFormOpen = false;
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
    if (!rebuildGdiResources()) {
        closeDialogWindow(false);
        return ERROR_NOT_ENOUGH_MEMORY;
    }

    const HINSTANCE inst = GetModuleHandleW(nullptr);
    WNDCLASSW bwc = {};
    bwc.lpfnWndProc = backdropProc;
    bwc.hInstance = inst;
    bwc.lpszClassName = L"SweepDialogBackdrop";
    bwc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
    bwc.hbrBackground = reinterpret_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
    RegisterClassW(&bwc);

    WNDCLASSW wc = {};
    wc.style = CS_DROPSHADOW;
    wc.lpfnWndProc = dialogProc;
    wc.hInstance = inst;
    wc.lpszClassName = L"SweepModalDialog";
    wc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
    RegisterClassW(&wc);

    if (isBlockingModal()) {
        const RECT client = ownerClientBounds();
        state.backdrop = CreateWindowExW(
            WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED,
            L"SweepDialogBackdrop", L"", WS_POPUP,
            client.left, client.top, client.right - client.left, client.bottom - client.top,
            state.owner, nullptr, inst, nullptr
        );
        if (state.backdrop) SetLayeredWindowAttributes(state.backdrop, 0, 72, LWA_ALPHA);
    }

    RECT rc = {};
    computeDialogBounds(rc);
    state.window = CreateWindowExW(
        WS_EX_TOOLWINDOW, L"SweepModalDialog", state.title, WS_POPUP | WS_CLIPCHILDREN,
        rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top,
        state.owner, nullptr, inst, nullptr
    );
    if (!state.window || !createDialogControls()) {
        const DWORD error = state.window ? ERROR_NOT_ENOUGH_MEMORY : GetLastError();
        closeDialogWindow(false);
        return static_cast<int>(error);
    }

    applyWindowDecor(state.window);
    state.active = true;
    state.backdropPressed = false;
    SendMessageW(state.owner, WM_CANCELMODE, 0, 0);
    if (isBlockingModal()) {
        state.ownerDisabled = IsWindowEnabled(state.owner) != FALSE;
        if (state.ownerDisabled) EnableWindow(state.owner, FALSE);
        if (state.backdrop) ShowWindow(state.backdrop, SW_SHOWNA);
    }
    ShowWindow(state.window, SW_SHOW);
    SetWindowPos(state.window, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    SetActiveWindow(state.window);

    HWND focusCtrl = GetDlgItem(state.window, idQuery);
    if (!focusCtrl) {
        int initialId = idClose;
        if (state.kind == SWEEP_DIALOG_CONFIRM_CLOSE) initialId = idSaveClose;
        else if (state.kind == SWEEP_DIALOG_SETTINGS) initialId = state.settingsPage == 0 ? idPageEditor : idPageTerminal;
        focusCtrl = GetDlgItem(state.window, initialId);
    }
    if (focusCtrl) {
        state.lastDialogFocus = focusCtrl;
        SetFocus(focusCtrl);
        if (GetDlgCtrlID(focusCtrl) == idQuery) SendMessageW(focusCtrl, EM_SETSEL, 0, -1);
    }
    sweep_dialog_update_match_status(state.matchCurrent, state.matchTotal);
    return 0;
}

extern "C" void sweep_dialog_update_items(const SweepDialogItem* items, size_t count, uint32_t selected) {
    using namespace sweep::dialog;
    if (!state.active || !IsWindow(state.window)) return;
    copyItemList(items, count);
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

extern "C" void sweep_dialog_update_project_search_status(SweepText status) {
    using namespace sweep::dialog;
    if (!state.active || state.kind != SWEEP_DIALOG_PROJECT_SEARCH) return;
    decodeUtf8(status, state.description, ARRAYSIZE(state.description));
    InvalidateRect(state.window, nullptr, FALSE);
}

extern "C" bool sweep_dialog_smoke_type_query(SweepText query) {
    using namespace sweep::dialog;
    if (!state.active || state.kind != SWEEP_DIALOG_PROJECT_SEARCH) return false;
    const HWND edit = GetDlgItem(state.window, idQuery);
    if (!edit) return false;
    wchar_t text[ARRAYSIZE(state.initialQuery)] = {};
    decodeUtf8(query, text, ARRAYSIZE(text));
    if (!text[0]) return false;
    SendMessageW(edit, EM_SETSEL, 0, -1);
    SendMessageW(edit, EM_REPLACESEL, FALSE, reinterpret_cast<LPARAM>(text));
    return GetWindowTextLengthW(edit) == static_cast<int>(wcslen(text));
}

extern "C" void sweep_dialog_set_palette(SweepChromePalette palette) {
    using namespace sweep::dialog;
    if (memcmp(&state.palette, &palette, sizeof(palette)) == 0) return;
    state.palette = palette;
    if (!state.active || !IsWindow(state.window)) return;
    (void)rebuildGdiResources();
    applyWindowDecor(state.window);
    refreshDialogThemes();
    RedrawWindow(state.window, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN | RDW_FRAME);
}

extern "C" void sweep_dialog_close(void) {
    sweep::dialog::closeDialogWindow(true);
}
