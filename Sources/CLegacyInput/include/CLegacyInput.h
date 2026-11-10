#ifndef CLEGACYINPUT_H
#define CLEGACYINPUT_H
#include <stdint.h>

/// Legacy CoreGraphics input posting (CGPostKeyboardEvent / CGPostMouseEvent /
/// CGPostScrollWheelEvent) — what RealVNC's vncagent uses. These still work for a root process
/// at the login window, where CGEventPost'ed keyboard events don't reach the password field.
/// The mouse/scroll calls are variadic and marked unavailable for Swift, hence this C shim.
int32_t kv_post_key(uint16_t keyCode, int down);
int32_t kv_post_mouse(double x, double y, int left, int right, int middle);
int32_t kv_post_scroll(int32_t dy, int32_t dx);

/// Tell power management a user is active: wakes the display and resets the idle timer
/// (RealVNC does the same on remote input — "svr_sdisplay_wake_display_reason").
void kv_declare_user_activity(void);

#endif
