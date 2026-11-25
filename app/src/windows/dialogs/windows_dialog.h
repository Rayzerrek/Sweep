#pragma once
#include "sweep_platform.h"
#include <windows.h>

void initializeDialogs(HWND owner, SweepWindowCallbacks callbacks);
bool routeDialogMessage(MSG& message);
HANDLE dialogAnimationTimer();
void advanceDialogAnimation();
void repositionDialogs();
void destroyDialogs();
bool isOwnedDialogWindow(HWND hwnd);
void activateOwnedDialogIfBlocking();
