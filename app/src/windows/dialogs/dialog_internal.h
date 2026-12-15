#pragma once
#include "windows_dialog.h"
#include <commctrl.h>

namespace sweep::dialog {

constexpr int idTitle = 100;
constexpr int idDesc = 101;
constexpr int idQuery = 102;
constexpr int idList = 103;
constexpr int idReplace = 104;
constexpr int idClose = 105;
constexpr int idSaveClose = 106;
constexpr int idDiscardClose = 107;
constexpr int idFindPrev = 108;
constexpr int idFindNext = 109;
constexpr int idReplaceOne = 110;
constexpr int idReplaceAll = 111;
constexpr int idCaseToggle = 112;
constexpr int idMatchBadge = 113;
constexpr int idTrustFolder = 114;
constexpr int idTrustPath = 115;
constexpr int idTrustExplanation = 116;
constexpr int idTrustHint = 117;

constexpr int idPageEditor = 130;
constexpr int idPageTerminal = 132;

constexpr int idSetTheme = 139;
constexpr int idSetFontFamily = 140;
constexpr int idSetEdFontSize = 141;
constexpr int idSetTabSize = 142;
constexpr int idSetInsertSpaces = 143;
constexpr int idSetLineNumbers = 144;
constexpr int idSetActiveLine = 145;
constexpr int idSetCursorBlink = 146;
constexpr int idSetTransparentBg = 147;
constexpr int idSetPrintWidth = 148;
constexpr int idSetPrintGuide = 149;
constexpr int idSetWordWrap = 150;
constexpr int settingsWordWrapRow = 7;

struct SettingsCheckBox {
    int id;
    int row;
    const wchar_t* label;
    bool SweepUserSettings::* value;
};

constexpr SettingsCheckBox settingsCheckBoxes[] = {
    { idSetInsertSpaces, 4, L"Insert Spaces", &SweepUserSettings::insert_spaces },
    { idSetPrintGuide, 6, L"Print Width Guide", &SweepUserSettings::show_print_width_guide },
    { idSetLineNumbers, 8, L"Line Numbers", &SweepUserSettings::show_line_numbers },
    { idSetActiveLine, 9, L"Active Line Highlight", &SweepUserSettings::highlight_active_line },
    { idSetCursorBlink, 10, L"Cursor Blink", &SweepUserSettings::cursor_blink },
    { idSetTransparentBg, 11, L"Mica Backdrop", &SweepUserSettings::transparent_background },
};

constexpr int idSetTermFontSize = 151;
constexpr int idShellHeading = 152;
constexpr int idShellHint = 153;
constexpr int idShellNameLabel = 154;
constexpr int idShellName = 155;
constexpr int idShellPathLabel = 156;
constexpr int idShellPath = 157;
constexpr int idShellBrowse = 158;
constexpr int idShellArgsLabel = 159;
constexpr int idShellArgs = 160;
constexpr int idShellAdd = 161;
constexpr int idShellStatus = 162;
constexpr int idShellDefault = 169;
constexpr int idShellForm = 170;
constexpr int idShellEmpty = 171;
constexpr int idShellOptionFirst = 172;

// Every owner-drawn combo box in the Settings dialog.
constexpr int settingsComboIds[] = { idSetTheme, idSetFontFamily, idSetWordWrap, idShellDefault };

struct ShellOption {
    wchar_t label[256] = {};
    bool enabled = false;
};

struct NumericSetting {
    int edit, up, down, page, row;
    uint32_t SweepUserSettings::* value;
    uint32_t minimum, maximum;
    const wchar_t* name;
    const wchar_t* mark;
};

constexpr NumericSetting numericSettings[] = {
    { idSetEdFontSize, 163, 164, 0, 2, &SweepUserSettings::editor_font_size, 9, 32, L"editor font size", L"Aa" },
    { idSetTabSize, 165, 166, 0, 3, &SweepUserSettings::tab_size, 2, 8, L"tab size", L"\x2192" },
    { idSetPrintWidth, 190, 191, 0, 5, &SweepUserSettings::print_width, 40, 240, L"print width", L"\x2502" },
    { idSetTermFontSize, 167, 168, 1, 0, &SweepUserSettings::terminal_font_size, 9, 32, L"terminal font size", L"Aa" },
};

inline int numericDigits(const NumericSetting& setting) {
    return setting.maximum >= 100 ? 3 : 2;
}

constexpr int settingsEditorLastRow = [] {
    int last = 0;
    for (const auto& check : settingsCheckBoxes) last = check.row > last ? check.row : last;
    for (const auto& setting : numericSettings) {
        if (setting.page == 0) last = setting.row > last ? setting.row : last;
    }
    return last;
}();

inline bool isSettingsCheckBox(int id) {
    for (const auto& check : settingsCheckBoxes) {
        if (id == check.id) return true;
    }
    return false;
}

inline const NumericSetting* numericSetting(int id) {
    for (const auto& setting : numericSettings) {
        if (id == setting.edit || id == setting.up || id == setting.down) return &setting;
    }
    return nullptr;
}

constexpr UINT_PTR timerIdListScroll = 1;
constexpr float listRowHeightDip = 34.0f;

constexpr size_t maxItems = 256;

struct ListScrollMetrics {
    float hitX = 0.0f;
    float hitW = 0.0f;
    float trackX = 0.0f;
    float trackY = 0.0f;
    float trackW = 0.0f;
    float trackH = 0.0f;
    float thumbX = 0.0f;
    float thumbY = 0.0f;
    float thumbW = 0.0f;
    float thumbH = 0.0f;
    float maxScroll = 0.0f;
    float viewportH = 0.0f;
    bool scrollable = false;
};

struct ItemData {
    uint32_t value = 0;
    wchar_t label[256] = {};
    wchar_t detail[256] = {};
};

constexpr int editTextCapacity = 512;

struct DialogState {
    HWND owner = nullptr;
    HWND window = nullptr;
    HWND backdrop = nullptr;
    HWND previousFocus = nullptr;
    HWND lastDialogFocus = nullptr;
    HWND hoveredControl = nullptr;
    SweepWindowCallbacks callbacks = {};

    uint32_t kind = 0;
    uint32_t selected = 0;
    wchar_t title[128] = {};
    wchar_t description[SWEEP_WORKSPACE_TRUST_PATH_BYTES] = {};
    wchar_t initialQuery[editTextCapacity] = {};
    wchar_t replaceText[editTextCapacity] = {};
    SweepChromePalette palette = {};
    SweepUserSettings settings = {};
    bool findReplaceMode = false;
    bool findCaseSensitive = false;
    bool findWholeWord = false;
    uint32_t matchCurrent = 0;
    uint32_t matchTotal = 0;

    ItemData items[maxItems] = {};
    size_t itemCount = 0;

    int settingsPage = 0; // 0=Editor, 1=Terminal
    int themeSelectionOnOpen = -1;
    int fontSelectionOnOpen = -1;
    int wordWrapSelectionOnOpen = -1;
    int shellSelectionOnOpen = -1;
    ShellOption shells[SWEEP_SETTINGS_SHELL_COUNT] = {};
    size_t shellCount = 0;
    uint32_t preferredShell = 0;
    bool shellFormOpen = false;
    int hoveredListIndex = -1;
    int selectedListIndex = -1;
    int pressedListIndex = -1;
    float listScrollY = 0.0f;
    float listTargetScrollY = 0.0f;
    float listScrollHoverT = 0.0f;
    float listScrollActivityT = 0.0f;
    float listScrollGrabOffset = 0.0f;
    double listScrollLastTickMs = 0.0;
    double listScrollLastActivityMs = 0.0;
    bool listScrollHovered = false;
    bool listScrollDragging = false;
    bool listScrollTimerActive = false;
    bool active = false;
    bool ownerDisabled = false;
    bool backdropPressed = false;

    HFONT font = nullptr;
    HFONT boldFont = nullptr;
    HFONT smallFont = nullptr;
    HFONT headingFont = nullptr;
    HBRUSH bgBrush = nullptr;
    HBRUSH fieldBrush = nullptr;

    float scale = 1.0f;
    float width = 600.0f;
    float height = 420.0f;
};

extern DialogState state;

inline int px(float dip) {
    return static_cast<int>(dip * state.scale + 0.5f);
}

inline int settingsRowTop(int row) {
    return px(102 + 44 * row);
}

inline RECT numericFrame(const NumericSetting& setting, int width) {
    const int right = width - px(24);
    const int top = settingsRowTop(setting.row) + px(6);
    return { right - px(96), top, right, top + px(32) };
}

inline int settingsFooterTop(int height) {
    return height - px(56);
}

inline bool isPickerDialog() {
    return state.kind == SWEEP_DIALOG_COMMAND_PALETTE || state.kind == SWEEP_DIALOG_QUICK_OPEN ||
        state.kind == SWEEP_DIALOG_PROJECT_SEARCH;
}

inline bool isConfirmationDialog() {
    return state.kind == SWEEP_DIALOG_CONFIRM_CLOSE || state.kind == SWEEP_DIALOG_CONFIRM_DELETE;
}

inline RECT pickerQueryFrame(LONG width) {
    return { px(8), px(8), width - px(8), px(40) };
}

inline int listRowAtPixel(int contentY) {
    int idx = static_cast<int>(static_cast<float>(contentY) / (state.scale * listRowHeightDip));
    if (px(static_cast<float>(idx + 1) * listRowHeightDip) <= contentY) ++idx;
    return idx;
}

inline COLORREF toColorRef(uint32_t rgb) {
    return RGB((rgb >> 16) & 0xFFu, (rgb >> 8) & 0xFFu, rgb & 0xFFu);
}

COLORREF surfaceBg();
COLORREF fieldBg();

void closeDialogWindow(bool restoreFocus);
void acceptCurrentDialog();
void stepNumericSetting(const NumericSetting& setting, int delta);
void notifyEvent(uint32_t ev, uint32_t value = 0, const wchar_t* t1 = nullptr, const wchar_t* t2 = nullptr);

bool createDialogControls();
void layoutDialogControls();
void refreshDialogControlMetrics();
void refreshSettingsVisibility();
void refreshShellControls();
void selectPreferredShell();
void refreshDialogThemes();
void populateDialogList(uint32_t selectedVal);
bool navigateListFromEdit(HWND list, WPARAM key);

void paintDialogBackground(HDC dc, RECT client);
RECT editFrame(HWND edit);
void paintComboControl(HDC dc, HWND combo);
void drawOwnerItem(const DRAWITEMSTRUCT& dis);
ListScrollMetrics computeListScrollMetrics(float viewportW, float viewportH, float scrollDip, float hoverT);
void paintDialogList(HDC dc, HWND list);
void releaseListPaintBuffer();
void releaseDialogD2dResources();
void resetListScrollState();

} // namespace sweep::dialog
