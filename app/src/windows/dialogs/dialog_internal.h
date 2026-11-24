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

constexpr size_t maxItems = 256;

struct ItemData {
    uint32_t value = 0;
    wchar_t label[256] = {};
    wchar_t detail[256] = {};
};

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
    wchar_t description[512] = {};
    wchar_t initialQuery[512] = {};
    wchar_t replaceText[512] = {};
    SweepChromePalette palette = {};
    SweepUserSettings settings = {};
    bool findReplaceMode = false;
    bool findCaseSensitive = false;
    bool findWholeWord = false;
    uint32_t matchCurrent = 0;
    uint32_t matchTotal = 0;

    ItemData items[maxItems] = {};
    size_t itemCount = 0;
    size_t visibleIndices[maxItems] = {};
    size_t visibleCount = 0;

    int settingsPage = 0; // 0=Editor, 1=Terminal
    int themeSelectionOnOpen = -1;
    int fontSelectionOnOpen = -1;
    int hoveredListIndex = -1;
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

inline COLORREF toColorRef(uint32_t rgb) {
    return RGB((rgb >> 16) & 0xFFu, (rgb >> 8) & 0xFFu, rgb & 0xFFu);
}

COLORREF surfaceBg();
COLORREF fieldBg();

void closeDialogWindow(bool restoreFocus);
void acceptCurrentDialog();
void notifyEvent(uint32_t ev, uint32_t value = 0, const wchar_t* t1 = nullptr, const wchar_t* t2 = nullptr);

bool createDialogControls();
void layoutDialogControls();
void refreshDialogControlMetrics();
void refreshSettingsVisibility();
void refreshDialogThemes();
void populateDialogList(uint32_t selectedVal);
bool navigateListFromEdit(HWND list, WPARAM key);

void paintDialogBackground(HDC dc, RECT client);
RECT editFrame(HWND edit);
void paintComboControl(HDC dc, HWND combo);
void drawOwnerItem(const DRAWITEMSTRUCT& dis);

} // namespace sweep::dialog
