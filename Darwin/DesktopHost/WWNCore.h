/* The part of src/ffi/c_api.rs that a native host needs. */
#ifndef WWN_CORE_H
#define WWN_CORE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct WWNCore WWNCore;

enum {
  WWNWindowCreated = 0,
  WWNWindowDestroyed = 1,
  WWNWindowTitleChanged = 2,
  WWNWindowSizeChanged = 3,
  WWNWindowMinimizeRequested = 9,
  WWNWindowMaximizeRequested = 10,
  WWNWindowUnmaximizeRequested = 11,
  WWNCursorShapeChanged = 12,
  WWNWindowFullscreenRequested = 14,
  WWNWindowUnfullscreenRequested = 15,
  WWNSystemBell = 17,
};

typedef struct {
  uint64_t type;
  uint64_t window;
  uint32_t surface;  // The wp_cursor_shape for WWNCursorShapeChanged.
  char *title;
  uint32_t width, height;
  uint64_t parent;
  int32_t x, y;
  uint8_t decoration_mode, fullscreen_shell, host_locked, edges;
  uint8_t size_kind, size_cause, fills_host;
  uint32_t configure_serial;
  uint64_t transaction;
} WWNWindowEvent;

typedef struct {
  uint64_t window;
  uint32_t surface;
  uint64_t buffer;
  uint32_t width, height, stride;
  uint32_t format;  // 0 ARGB8888, 1 XRGB8888
  uint8_t *pixels;
  size_t size, capacity;
  uint32_t iosurface;  // Nonzero when the client shares an IOSurface.
  uint8_t cpu_y_flip;
  uint8_t padding[3];
  uint8_t top_origin_row_reverse;
} WWNBuffer;

_Static_assert(offsetof(WWNBuffer, cpu_y_flip) == 68, "matches CBufferData");
_Static_assert(offsetof(WWNBuffer, top_origin_row_reverse) == 72, "matches CBufferData");

WWNCore *WWNCoreNew(void);
bool WWNCoreStart(WWNCore *core, const char *socket);
bool WWNCoreStop(WWNCore *core);
void WWNCoreFree(WWNCore *core);
char *WWNCoreGetSocketPath(const WWNCore *core);
void WWNStringFree(char *string);
size_t WWNCoreGetPollFds(WWNCore *core, int32_t *fds, size_t capacity);
bool WWNCoreProcessEvents(WWNCore *core);
void WWNCoreFlushClients(WWNCore *core);
uint32_t WWNCoreGetTimestampMs(WWNCore *core);

void WWNCoreSetForceSSD(WWNCore *core, bool enabled);
void WWNCoreSetOutputSize(WWNCore *core, uint32_t width, uint32_t height, float scale);
WWNWindowEvent *WWNCorePopWindowEvent(WWNCore *core);
void WWNWindowEventFree(WWNWindowEvent *event);
WWNBuffer *WWNCorePopPendingBuffer(WWNCore *core);
void WWNBufferDataFree(WWNBuffer *buffer);
void WWNCoreNotifyFramePresented(WWNCore *core, uint32_t surface, uint64_t buffer, uint32_t time);

void WWNCoreInjectWindowResize(WWNCore *core, uint64_t window, uint32_t width, uint32_t height);
void WWNCoreBeginInteractiveResize(WWNCore *core, uint64_t window);
void WWNCoreEndInteractiveResize(WWNCore *core, uint64_t window, uint32_t width, uint32_t height);
void WWNCoreApplyHostWindowFullscreen(WWNCore *core, uint64_t window, bool fullscreen,
                                     uint32_t width, uint32_t height);
void WWNCoreSetWindowActivated(WWNCore *core, uint64_t window, bool active);
bool WWNCoreRequestWindowClose(WWNCore *core, uint64_t window);

void WWNCoreInjectPointerEnter(WWNCore *core, uint64_t window, double x, double y, uint32_t time);
void WWNCoreInjectPointerMotion(WWNCore *core, uint64_t window, double x, double y, uint32_t time);
void WWNCoreInjectPointerLeave(WWNCore *core, uint64_t window, uint32_t time);
void WWNCoreInjectPointerButton(WWNCore *core, uint64_t window, uint32_t button, uint32_t state,
                                uint32_t time);
void WWNCoreInjectPointerAxis(WWNCore *core, uint64_t window, uint32_t axis, double value,
                              uint32_t time);
void WWNCoreInjectKeyboardEnter(WWNCore *core, uint64_t window, const uint32_t *keys, size_t count,
                                uint32_t time);
void WWNCoreInjectKeyboardLeave(WWNCore *core, uint64_t window);
void WWNCoreInjectKey(WWNCore *core, uint32_t keycode, uint32_t state, uint32_t time);

void WWNApplyHostKeyLevels(int32_t kind, const int32_t *ids, const uint32_t *levels, size_t count);
void WWNCoreReloadHostKeymap(WWNCore *core);
void WWNCoreSetClipboardText(WWNCore *core, const char *text);
char *WWNCorePollClipboardText(WWNCore *core);
#endif
