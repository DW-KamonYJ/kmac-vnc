#include "CLegacyInput.h"
#include <IOKit/pwr_mgt/IOPMLib.h>

// Declared here rather than via <CoreGraphics/CoreGraphics.h>, whose SDK annotations mark the
// variadic ones unavailable. The symbols are still exported by CoreGraphics on current macOS.
typedef struct { double x, y; } KVPoint;
extern int32_t CGPostKeyboardEvent(uint16_t keyChar, uint16_t virtualKey, uint32_t keyDown);
extern int32_t CGPostMouseEvent(KVPoint mouseCursorPosition, uint32_t updateMouseCursorPosition,
                                uint32_t buttonCount, uint32_t mouseButtonDown, ...);
extern int32_t CGPostScrollWheelEvent(uint32_t wheelCount, int32_t wheel1, ...);

int32_t kv_post_key(uint16_t keyCode, int down) {
    return CGPostKeyboardEvent(0, keyCode, down ? 1 : 0);
}

int32_t kv_post_mouse(double x, double y, int left, int right, int middle) {
    KVPoint p = { x, y };
    // Button order: 1 = left, 2 = right, 3 = middle.
    return CGPostMouseEvent(p, 1, 3, left ? 1 : 0, right ? 1 : 0, middle ? 1 : 0);
}

int32_t kv_post_scroll(int32_t dy, int32_t dx) {
    return CGPostScrollWheelEvent(2, dy, dx);
}

void kv_declare_user_activity(void) {
    static IOPMAssertionID assertion = kIOPMNullAssertionID;
    IOPMAssertionDeclareUserActivity(CFSTR("KMacVNC remote input"), kIOPMUserActiveLocal, &assertion);
}
