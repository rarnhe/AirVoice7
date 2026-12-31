#pragma once

// Only controls from the connection that reserved the session may affect it.
typedef enum { AVForward, AVDefer, AVStop, AVCancel, AVIgnore } AVControl;
static inline AVControl AVRouteControl(unsigned tag, int owned, int starting, int recording) {
    if (!owned || tag == 6) return AVForward;
    if (tag == 8) return AVCancel;
    if (starting) return AVDefer;
    return recording ? AVStop : AVIgnore;
}
