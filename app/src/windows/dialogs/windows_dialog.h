#pragma once
#include "sweep_platform.h"
#include <windows.h>

void initializeDialogs(HWND owner, SweepWindowCallbacks callbacks);
bool routeDialogMessage(MSG& message);
void repositionDialogs();
void destroyDialogs();
HWND activeDialogWindow();
