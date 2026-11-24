#pragma once

#include <stddef.h>
#include <stdint.h>
#include <windows.h>

inline constexpr UINT WM_APP_PTY_OUTPUT = WM_APP + 1;
inline constexpr UINT WM_APP_PTY_EXITED = WM_APP + 2;
inline constexpr UINT WM_APP_PTY_STARTED = WM_APP + 5;

bool sweep_pty_finish_start_internal(uint32_t token);
void sweep_pty_drain_output_internal(uint32_t token, void* ctx, void (*on_output)(void*, uint32_t, const uint8_t*, size_t));
