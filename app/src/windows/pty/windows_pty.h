#pragma once

#include <stddef.h>
#include <stdint.h>
#include <windows.h>

inline constexpr UINT WM_APP_PTY_OUTPUT = WM_APP + 1;
inline constexpr UINT WM_APP_PTY_EXITED = WM_APP + 2;
inline constexpr UINT WM_APP_PTY_STARTED = WM_APP + 5;

bool sweep_pty_finish_start_internal(uint32_t token);
bool sweep_pty_borrow_output_internal(uint32_t token, const uint8_t** bytes, size_t* len);
void sweep_pty_ack_output_internal(uint32_t token);
