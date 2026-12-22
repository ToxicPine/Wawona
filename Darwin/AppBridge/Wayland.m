#import "Bridge.h"
#import <Carbon/Carbon.h>
#import <sys/mman.h>
#import "viewporter-client-protocol.h"
#import "xdg-activation-v1-client-protocol.h"
#import "xdg-decoration-unstable-v1-client-protocol.h"
#import "xdg-shell-client-protocol.h"

static struct {
  struct wl_display *display;
  struct wl_compositor *compositor;
  struct wl_shm *shm;
  struct xdg_wm_base *shell;
  struct wl_seat *seat;
  struct wp_viewporter *viewporter;
  struct zxdg_decoration_manager_v1 *decorations;
  struct xdg_activation_v1 *activation;
  struct wl_pointer *pointer;
  struct wl_keyboard *keyboard;
} wayland;

static NSMapTable<NSValue *, id<InputTarget>> *targets;
static id<InputTarget> pointerTarget, keyboardTarget;
// What an activation request has to show for itself.
static struct wl_surface *keyboardSurface;
static uint32_t lastSerial;
static CGEventFlags modifiers;
static BOOL rightAlt;

static id<InputTarget> targetFor(struct wl_surface *surface) {
  return surface ? [targets objectForKey:[NSValue valueWithPointer:surface]] : nil;
}

void WaylandFlush(void) { wl_display_flush(wayland.display); }
CGEventFlags WaylandModifiers(void) { return modifiers; }
void WaylandRegister(Surface *surface, id<InputTarget> target) {
  [targets setObject:target forKey:[NSValue valueWithPointer:surface.handle]];
}

#pragma mark Buffers

@interface Buffer : NSObject {
 @public
  struct wl_buffer *handle;
  uint8_t *pixels;
  size_t size;
  BOOL busy;
}
@property(readonly) int width, height;
@end

static void bufferReleased(void *data, struct wl_buffer *handle) {
  ((__bridge Buffer *)data)->busy = NO;
}
static const struct wl_buffer_listener bufferEvents = {bufferReleased};

@implementation Buffer
- (instancetype)initWidth:(int)width height:(int)height {
  if (!(self = [super init])) return nil;
  _width = width;
  _height = height;
  size = (size_t)width * height * 4;
  char path[] = "/tmp/wawona-app.XXXXXX";
  int fd = mkstemp(path);
  if (fd < 0) return nil;
  unlink(path);
  if (ftruncate(fd, size) == 0)
    pixels = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (!pixels || pixels == MAP_FAILED) {
    pixels = NULL;
    close(fd);
    return nil;
  }
  struct wl_shm_pool *pool = wl_shm_create_pool(wayland.shm, fd, (int)size);
  handle = wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, WL_SHM_FORMAT_ARGB8888);
  wl_shm_pool_destroy(pool);
  close(fd);
  wl_buffer_add_listener(handle, &bufferEvents, (__bridge void *)self);
  return self;
}
- (void)dealloc {
  if (handle) wl_buffer_destroy(handle);
  if (pixels) munmap(pixels, size);
}
@end

// WindowServer blurs whatever lies behind menus and popovers, which a frame of
// the window alone leaves out. Put the plain material there instead.
static void addBacking(uint8_t *pixels, int width, int height) {
  uint32_t body = pixels[((size_t)(height / 2) * width + width / 2) * 4 + 3];
  if (body == 0 || body == 255) return;
  NSString *match = [NSApp.effectiveAppearance
      bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
  uint32_t material = [match isEqual:NSAppearanceNameDarkAqua] ? 40 : 246;
  for (uint8_t *pixel = pixels, *end = pixels + (size_t)width * height * 4; pixel < end; pixel += 4) {
    uint32_t alpha = pixel[3];
    if (alpha == 0 || alpha == 255) continue;
    // Pixels fainter than the body belong to its antialiased outline.
    uint32_t coverage = MIN(255, alpha * 255 / body);
    uint32_t behind = coverage > alpha ? (coverage - alpha) * material / 255 : 0;
    for (int channel = 0; channel < 3; channel++) pixel[channel] = MIN(255, pixel[channel] + behind);
    pixel[3] = MAX(alpha, coverage);
  }
}

#pragma mark Surfaces

static void activationReady(void *data, struct xdg_activation_token_v1 *token, const char *name) {
  Surface *surface = (__bridge_transfer Surface *)data;
  if (surface.handle) xdg_activation_v1_activate(wayland.activation, name, surface.handle);
  xdg_activation_token_v1_destroy(token);
}
static const struct xdg_activation_token_v1_listener activationEvents = {activationReady};

@implementation Surface {
  struct xdg_popup *_popup;
  struct zxdg_toplevel_decoration_v1 *_decoration;
  struct wp_viewport *_viewport;
  struct wl_callback *_callback;
  NSMutableArray<Buffer *> *_buffers;
  IOSurfaceRef _pending;
  NSSize _pendingSize, _asked;
  BOOL _activated, _mapped;
  __weak Surface *_parent;
  NSHashTable<Surface *> *_waiting;
}

static void toplevelConfigure(void *data, struct xdg_toplevel *toplevel, int32_t width, int32_t height,
                              struct wl_array *states) {
  Surface *self = (__bridge Surface *)data;
  self->_asked = NSMakeSize(width, height);
  self->_activated = NO;
  uint32_t *state;
  wl_array_for_each(state, states) if (*state == XDG_TOPLEVEL_STATE_ACTIVATED) self->_activated = YES;
}
static void toplevelClose(void *data, struct xdg_toplevel *toplevel) {
  [((__bridge Surface *)data).owner surfaceClosed];
}
static void toplevelBounds(void *data, struct xdg_toplevel *toplevel, int32_t width, int32_t height) {}
static void toplevelCapabilities(void *data, struct xdg_toplevel *toplevel, struct wl_array *list) {}
static const struct xdg_toplevel_listener toplevelEvents = {
    toplevelConfigure, toplevelClose, toplevelBounds, toplevelCapabilities};

static void popupConfigure(void *data, struct xdg_popup *popup, int32_t x, int32_t y, int32_t width,
                           int32_t height) {}
static void popupDone(void *data, struct xdg_popup *popup) {
  [((__bridge Surface *)data).owner surfaceClosed];
}
static void popupRepositioned(void *data, struct xdg_popup *popup, uint32_t token) {}
static const struct xdg_popup_listener popupEvents = {popupConfigure, popupDone, popupRepositioned};

static void surfaceConfigure(void *data, struct xdg_surface *role, uint32_t serial) {
  Surface *self = (__bridge Surface *)data;
  xdg_surface_ack_configure(role, serial);
  self->_configured = YES;
  [self.owner surfaceConfigured:self->_asked activated:self->_activated];
  if (self->_pending && self.drawable) [self draw];
  else wl_surface_commit(self->_handle);
}
static const struct xdg_surface_listener surfaceEvents = {surfaceConfigure};

static void frameDone(void *data, struct wl_callback *callback, uint32_t time) {
  Surface *self = (__bridge Surface *)data;
  wl_callback_destroy(callback);
  self->_callback = NULL;
  if (self->_pending) [self draw];
}
static const struct wl_callback_listener frameEvents = {frameDone};

- (instancetype)init {
  if ((self = [super init])) {
    _buffers = [NSMutableArray new];
    _waiting = [NSHashTable weakObjectsHashTable];
    _handle = wl_compositor_create_surface(wayland.compositor);
    _role = xdg_wm_base_get_xdg_surface(wayland.shell, _handle);
    xdg_surface_add_listener(_role, &surfaceEvents, (__bridge void *)self);
    _viewport = wp_viewporter_get_viewport(wayland.viewporter, _handle);
  }
  return self;
}

- (instancetype)initTopLevel:(NSString *)title appID:(NSString *)appID parent:(Surface *)parent {
  if ((self = [self init])) {
    _toplevel = xdg_surface_get_toplevel(_role);
    xdg_toplevel_add_listener(_toplevel, &toplevelEvents, (__bridge void *)self);
    xdg_toplevel_set_app_id(_toplevel, appID.UTF8String);
    [self setTitle:title];
    _parent = parent;
    if (wayland.decorations) {
      _decoration = zxdg_decoration_manager_v1_get_toplevel_decoration(wayland.decorations, _toplevel);
      zxdg_toplevel_decoration_v1_set_mode(_decoration, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    }
    wl_surface_commit(_handle);
  }
  return self;
}

- (instancetype)initPopup:(NSRect)rect parent:(Surface *)parent {
  if ((self = [self init])) {
    struct xdg_positioner *positioner = xdg_wm_base_create_positioner(wayland.shell);
    xdg_positioner_set_size(positioner, MAX(1, rect.size.width), MAX(1, rect.size.height));
    xdg_positioner_set_anchor_rect(positioner, 0, 0, 1, 1);
    xdg_positioner_set_anchor(positioner, XDG_POSITIONER_ANCHOR_TOP_LEFT);
    xdg_positioner_set_gravity(positioner, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
    xdg_positioner_set_offset(positioner, rect.origin.x, rect.origin.y);
    // Its window may be narrower here than on the stage, or near an edge.
    xdg_positioner_set_constraint_adjustment(positioner, XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X |
                                                             XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_Y);
    _parent = parent;
    _popup = xdg_surface_get_popup(_role, parent.role, positioner);
    xdg_positioner_destroy(positioner);
    xdg_popup_add_listener(_popup, &popupEvents, (__bridge void *)self);
    wl_surface_commit(_handle);
  }
  return self;
}

- (void)activate {
  if (!wayland.activation) return;
  struct xdg_activation_token_v1 *token = xdg_activation_v1_get_activation_token(wayland.activation);
  xdg_activation_token_v1_add_listener(token, &activationEvents, (__bridge_retained void *)self);
  if (keyboardSurface) {
    xdg_activation_token_v1_set_serial(token, lastSerial, wayland.seat);
    xdg_activation_token_v1_set_surface(token, keyboardSurface);
  }
  xdg_activation_token_v1_commit(token);
  WaylandFlush();
}

- (void)setTitle:(NSString *)title {
  if (_toplevel) xdg_toplevel_set_title(_toplevel, title.UTF8String ?: "");
}

- (void)setMinimum:(NSSize)minimum maximum:(NSSize)maximum {
  if (!_toplevel) return;
  xdg_toplevel_set_min_size(_toplevel, minimum.width, minimum.height);
  xdg_toplevel_set_max_size(_toplevel, maximum.width, maximum.height);
}

- (void)show:(IOSurfaceRef)frame size:(NSSize)size {
  [self forget];
  _pending = (IOSurfaceRef)CFRetain(frame);
  IOSurfaceIncrementUseCount(frame);
  _pendingSize = size;
  // Only the newest frame matters while the compositor is busy.
  if (self.drawable) [self draw];
}

// Compositors ignore a parent that is not on screen yet, and would tile its
// dialog. Windows that appear together therefore follow each other.
- (BOOL)drawable {
  Surface *parent = _parent;
  if (parent.handle && !parent->_mapped) {
    [parent->_waiting addObject:self];
    return NO;
  }
  return _configured && !_callback;
}

- (void)forget {
  if (!_pending) return;
  IOSurfaceDecrementUseCount(_pending);
  CFRelease(_pending);
  _pending = NULL;
}

- (void)draw {
  IOSurfaceRef frame = _pending;
  int width = (int)IOSurfaceGetWidth(frame), height = (int)IOSurfaceGetHeight(frame);
  Buffer *buffer = nil;
  for (Buffer *candidate in _buffers.copy) {
    if (candidate->busy) continue;
    if (candidate.width != width || candidate.height != height) [_buffers removeObject:candidate];
    else buffer = candidate;
  }
  if (!buffer) {
    // The compositor holds at most the current and the previous buffer.
    if (_buffers.count >= 4) return;
    buffer = [[Buffer alloc] initWidth:width height:height];
    if (!buffer) return;
    [_buffers addObject:buffer];
  }
  IOSurfaceLock(frame, kIOSurfaceLockReadOnly, NULL);
  const uint8_t *source = IOSurfaceGetBaseAddress(frame);
  size_t stride = IOSurfaceGetBytesPerRow(frame);
  for (int y = 0; y < height; y++)
    memcpy(buffer->pixels + (size_t)y * width * 4, source + y * stride, (size_t)width * 4);
  IOSurfaceUnlock(frame, kIOSurfaceLockReadOnly, NULL);
  if (_popup) addBacking(buffer->pixels, width, height);
  [self forget];

  buffer->busy = YES;
  if (!_mapped && _toplevel && _parent.toplevel) xdg_toplevel_set_parent(_toplevel, _parent.toplevel);
  wl_surface_attach(_handle, buffer->handle, 0, 0);
  wl_surface_damage_buffer(_handle, 0, 0, width, height);
  wp_viewport_set_destination(_viewport, MAX(1, round(_pendingSize.width)),
                              MAX(1, round(_pendingSize.height)));
  _callback = wl_surface_frame(_handle);
  wl_callback_add_listener(_callback, &frameEvents, (__bridge void *)self);
  wl_surface_commit(_handle);
  _mapped = YES;
  [self followers];
  WaylandFlush();
}

- (void)followers {
  NSArray<Surface *> *waiting = _waiting.allObjects;
  [_waiting removeAllObjects];
  for (Surface *each in waiting)
    if (each->_pending && each.drawable) [each draw];
}

- (void)destroy {
  if (!_handle) return;
  id<InputTarget> target = targetFor(_handle);
  if (target == pointerTarget) pointerTarget = nil;
  if (target == keyboardTarget) keyboardTarget = nil;
  [targets removeObjectForKey:[NSValue valueWithPointer:_handle]];
  [self forget];
  if (_callback) wl_callback_destroy(_callback);
  if (_decoration) zxdg_toplevel_decoration_v1_destroy(_decoration);
  if (_toplevel) xdg_toplevel_destroy(_toplevel);
  if (_popup) xdg_popup_destroy(_popup);
  xdg_surface_destroy(_role);
  wp_viewport_destroy(_viewport);
  wl_surface_destroy(_handle);
  _handle = NULL;
  _toplevel = NULL;
  [_buffers removeAllObjects];
  [self followers];
  WaylandFlush();
}
@end

#pragma mark Pointer

static struct {
  NSPoint scroll;
  BOOL scrolled, discrete, finished;
} axis;

static void pointerEnter(void *data, struct wl_pointer *pointer, uint32_t serial,
                         struct wl_surface *surface, wl_fixed_t x, wl_fixed_t y) {
  pointerTarget = targetFor(surface);
  [pointerTarget pointerMoved:NSMakePoint(wl_fixed_to_double(x), wl_fixed_to_double(y))];
}
static void pointerLeave(void *data, struct wl_pointer *pointer, uint32_t serial,
                         struct wl_surface *surface) {
  [pointerTarget pointerLeft];
  pointerTarget = nil;
}
static void pointerMotion(void *data, struct wl_pointer *pointer, uint32_t time, wl_fixed_t x,
                          wl_fixed_t y) {
  [pointerTarget pointerMoved:NSMakePoint(wl_fixed_to_double(x), wl_fixed_to_double(y))];
}
static NSMutableIndexSet *heldButtons;
static void pointerButton(void *data, struct wl_pointer *pointer, uint32_t serial, uint32_t time,
                          uint32_t button, uint32_t state) {
  BOOL pressed = state == WL_POINTER_BUTTON_STATE_PRESSED;
  if (!heldButtons) heldButtons = [NSMutableIndexSet new];
  if (pressed) [heldButtons addIndex:button];
  else [heldButtons removeIndex:button];
  [pointerTarget pointerButton:button pressed:pressed];
}
static void pointerAxis(void *data, struct wl_pointer *pointer, uint32_t time, uint32_t direction,
                        wl_fixed_t value) {
  axis.scrolled = YES;
  if (direction == WL_POINTER_AXIS_VERTICAL_SCROLL) axis.scroll.y += wl_fixed_to_double(value);
  else axis.scroll.x += wl_fixed_to_double(value);
}
static void pointerFrame(void *data, struct wl_pointer *pointer) {
  if (axis.scrolled || axis.finished)
    [pointerTarget scroll:axis.scroll discrete:axis.discrete finished:axis.finished];
  memset(&axis, 0, sizeof(axis));
}
static void pointerSource(void *data, struct wl_pointer *pointer, uint32_t source) {
  axis.discrete = source == WL_POINTER_AXIS_SOURCE_WHEEL;
}
static void pointerStop(void *data, struct wl_pointer *pointer, uint32_t time, uint32_t direction) {
  axis.finished = YES;
}
static void pointerDiscrete(void *data, struct wl_pointer *pointer, uint32_t direction, int32_t steps) {}
static const struct wl_pointer_listener pointerEvents = {
    .enter = pointerEnter,         .leave = pointerLeave,       .motion = pointerMotion,
    .button = pointerButton,       .axis = pointerAxis,         .frame = pointerFrame,
    .axis_source = pointerSource,  .axis_stop = pointerStop,    .axis_discrete = pointerDiscrete,
};

#pragma mark Keyboard

// evdev codes to kVK. Positions, not symbols: macOS applies its own layout.
static uint16_t virtualKey(uint32_t code) {
  static const uint16_t codes[] = {
      [1] = 0x35,  [2] = 0x12,  [3] = 0x13,  [4] = 0x14,  [5] = 0x15,  [6] = 0x17,  [7] = 0x16,
      [8] = 0x1a,  [9] = 0x1c,  [10] = 0x19, [11] = 0x1d, [12] = 0x1b, [13] = 0x18, [14] = 0x33,
      [15] = 0x30, [16] = 0x0c, [17] = 0x0d, [18] = 0x0e, [19] = 0x0f, [20] = 0x11, [21] = 0x10,
      [22] = 0x20, [23] = 0x22, [24] = 0x1f, [25] = 0x23, [26] = 0x21, [27] = 0x1e, [28] = 0x24,
      [29] = 0x3b, [31] = 0x01, [32] = 0x02, [33] = 0x03, [34] = 0x05, [35] = 0x04, [36] = 0x26,
      [37] = 0x28, [38] = 0x25, [39] = 0x29, [40] = 0x27, [41] = 0x32, [42] = 0x38, [43] = 0x2a,
      [44] = 0x06, [45] = 0x07, [46] = 0x08, [47] = 0x09, [48] = 0x0b, [49] = 0x2d, [50] = 0x2e,
      [51] = 0x2b, [52] = 0x2f, [53] = 0x2c, [54] = 0x3c, [55] = 0x43, [56] = 0x3a, [57] = 0x31,
      [58] = 0x39, [59] = 0x7a, [60] = 0x78, [61] = 0x63, [62] = 0x76, [63] = 0x60, [64] = 0x61,
      [65] = 0x62, [66] = 0x64, [67] = 0x65, [68] = 0x6d, [69] = 0x47, [71] = 0x59, [72] = 0x5b,
      [73] = 0x5c, [74] = 0x4e, [75] = 0x56, [76] = 0x57, [77] = 0x58, [78] = 0x45, [79] = 0x53,
      [80] = 0x54, [81] = 0x55, [82] = 0x52, [83] = 0x41, [86] = 0x0a, [87] = 0x67, [88] = 0x6f,
      [96] = 0x4c, [97] = 0x3e, [98] = 0x4b, [100] = 0x3d, [102] = 0x73, [103] = 0x7e, [104] = 0x74,
      [105] = 0x7b, [106] = 0x7c, [107] = 0x77, [108] = 0x7d, [109] = 0x79, [110] = 0x72, [111] = 0x75,
      [117] = 0x51, [125] = 0x37, [126] = 0x36, [183] = 0x69, [184] = 0x6b, [185] = 0x71, [186] = 0x6a,
      [187] = 0x40, [188] = 0x4f, [189] = 0x50, [190] = 0x5a,
  };
  if (code == 30) return 0;  // kVK_ANSI_A is zero.
  return code < sizeof(codes) / sizeof(*codes) && codes[code] ? codes[code] : UINT16_MAX;
}

static BOOL isModifier(uint16_t key) { return key >= kVK_RightCommand && key <= kVK_RightControl; }

static struct {
  int32_t rate, delay;
  uint16_t key;
  dispatch_source_t timer;
} repeat = {.rate = 25, .delay = 600, .key = UINT16_MAX};

static void stopRepeat(void) {
  if (repeat.timer) dispatch_source_cancel(repeat.timer);
  repeat.timer = nil;
  repeat.key = UINT16_MAX;
}

static void startRepeat(uint16_t key) {
  stopRepeat();
  if (repeat.rate <= 0) return;
  repeat.key = key;
  repeat.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(repeat.timer, dispatch_time(DISPATCH_TIME_NOW, repeat.delay * NSEC_PER_MSEC),
                            NSEC_PER_SEC / repeat.rate, NSEC_PER_MSEC);
  dispatch_source_set_event_handler(repeat.timer, ^{
    [keyboardTarget key:key pressed:YES repeated:YES];
  });
  dispatch_resume(repeat.timer);
}

static void keyboardKeymap(void *data, struct wl_keyboard *keyboard, uint32_t format, int32_t fd,
                           uint32_t size) {
  close(fd);
}
static void keyboardEnter(void *data, struct wl_keyboard *keyboard, uint32_t serial,
                          struct wl_surface *surface, struct wl_array *keys) {
  keyboardTarget = targetFor(surface);
  keyboardSurface = surface;
  lastSerial = serial;
  rightAlt = NO;
  uint32_t *held;
  wl_array_for_each(held, keys) if (*held == 100) rightAlt = YES;  // KEY_RIGHTALT
  [keyboardTarget keyboardEntered];
}
static void keyboardLeave(void *data, struct wl_keyboard *keyboard, uint32_t serial,
                          struct wl_surface *surface) {
  stopRepeat();
  [keyboardTarget keyboardLeft];
  keyboardTarget = nil;
  keyboardSurface = NULL;
}
static void keyboardKey(void *data, struct wl_keyboard *keyboard, uint32_t serial, uint32_t time,
                        uint32_t code, uint32_t state) {
  lastSerial = serial;
  uint16_t key = virtualKey(code);
  BOOL pressed = state == WL_KEYBOARD_KEY_STATE_PRESSED;
  if (code == 100) rightAlt = pressed;
  // Modifier changes arrive separately, already merged.
  if (key == UINT16_MAX || isModifier(key)) return;
  if (pressed) startRepeat(key);
  else if (repeat.key == key) stopRepeat();
  [keyboardTarget key:key pressed:pressed repeated:NO];
}
static void keyboardModifiers(void *data, struct wl_keyboard *keyboard, uint32_t serial,
                              uint32_t depressed, uint32_t latched, uint32_t locked, uint32_t group) {
  // The real modifier bits have fixed positions in every XKB keymap.
  uint32_t held = depressed | latched;
  CGEventFlags alt = kCGEventFlagMaskAlternate, super = kCGEventFlagMaskCommand;
  // A PC keyboard has them the other way round. Right Alt still types symbols.
  const char *order = getenv("WAWONA_MODIFIERS");
  if (order && strcmp(order, "pc") == 0) {
    super = kCGEventFlagMaskAlternate;
    if (!rightAlt) alt = kCGEventFlagMaskCommand;
  }
  modifiers = (held & 1 ? kCGEventFlagMaskShift : 0) | (locked & 2 ? kCGEventFlagMaskAlphaShift : 0) |
              (held & 4 ? kCGEventFlagMaskControl : 0) | (held & 8 ? alt : 0) | (held & 64 ? super : 0);
  [keyboardTarget flags:modifiers];
}
static void keyboardRepeat(void *data, struct wl_keyboard *keyboard, int32_t rate, int32_t delay) {
  repeat.rate = rate;
  repeat.delay = delay;
}
static const struct wl_keyboard_listener keyboardEvents = {
    keyboardKeymap, keyboardEnter, keyboardLeave, keyboardKey, keyboardModifiers, keyboardRepeat};

#pragma mark Connection

// A remote session's devices go with its connection, and new ones come back.
static void losePointer(void) {
  [heldButtons enumerateIndexesUsingBlock:^(NSUInteger button, BOOL *stop) {
    [pointerTarget pointerButton:(uint32_t)button pressed:NO];
  }];
  [heldButtons removeAllIndexes];
  pointerLeave(NULL, wayland.pointer, 0, NULL);
  if (wl_pointer_get_version(wayland.pointer) >= WL_POINTER_RELEASE_SINCE_VERSION)
    wl_pointer_release(wayland.pointer);
  else
    wl_pointer_destroy(wayland.pointer);
  wayland.pointer = NULL;
}
static void loseKeyboard(void) {
  modifiers = 0;
  [keyboardTarget flags:modifiers];
  keyboardLeave(NULL, wayland.keyboard, 0, NULL);
  if (wl_keyboard_get_version(wayland.keyboard) >= WL_KEYBOARD_RELEASE_SINCE_VERSION)
    wl_keyboard_release(wayland.keyboard);
  else
    wl_keyboard_destroy(wayland.keyboard);
  wayland.keyboard = NULL;
}

static void seatCapabilities(void *data, struct wl_seat *seat, uint32_t capabilities) {
  if (!(capabilities & WL_SEAT_CAPABILITY_POINTER) && wayland.pointer) losePointer();
  if (!(capabilities & WL_SEAT_CAPABILITY_KEYBOARD) && wayland.keyboard) loseKeyboard();
  if (capabilities & WL_SEAT_CAPABILITY_POINTER && !wayland.pointer) {
    wayland.pointer = wl_seat_get_pointer(seat);
    wl_pointer_add_listener(wayland.pointer, &pointerEvents, NULL);
  }
  if (capabilities & WL_SEAT_CAPABILITY_KEYBOARD && !wayland.keyboard) {
    wayland.keyboard = wl_seat_get_keyboard(seat);
    wl_keyboard_add_listener(wayland.keyboard, &keyboardEvents, NULL);
  }
}
static void seatName(void *data, struct wl_seat *seat, const char *name) {}
static const struct wl_seat_listener seatEvents = {seatCapabilities, seatName};

static void ping(void *data, struct xdg_wm_base *shell, uint32_t serial) {
  xdg_wm_base_pong(shell, serial);
}
static const struct xdg_wm_base_listener shellEvents = {ping};

static void globalAdded(void *data, struct wl_registry *registry, uint32_t name, const char *interface,
                        uint32_t version) {
  const struct {
    const struct wl_interface *interface;
    void *slot;
    uint32_t version;
  } wanted[] = {
      {&wl_compositor_interface, &wayland.compositor, 4},
      {&wl_shm_interface, &wayland.shm, 1},
      {&xdg_wm_base_interface, &wayland.shell, 5},
      {&wl_seat_interface, &wayland.seat, 5},
      {&wp_viewporter_interface, &wayland.viewporter, 1},
      {&zxdg_decoration_manager_v1_interface, &wayland.decorations, 1},
      {&xdg_activation_v1_interface, &wayland.activation, 1},
  };
  for (size_t i = 0; i < sizeof(wanted) / sizeof(*wanted); i++) {
    void **slot = wanted[i].slot;
    if (!*slot && strcmp(interface, wanted[i].interface->name) == 0)
      *slot = wl_registry_bind(registry, name, wanted[i].interface, MIN(version, wanted[i].version));
  }
}
static void globalRemoved(void *data, struct wl_registry *registry, uint32_t name) {}
static const struct wl_registry_listener registryEvents = {globalAdded, globalRemoved};

static dispatch_source_t readable;

BOOL WaylandConnect(NSString **error) {
  targets = [NSMapTable strongToWeakObjectsMapTable];
  wayland.display = wl_display_connect(NULL);
  if (!wayland.display) {
    *error = @"cannot connect to the Wayland display";
    return NO;
  }
  struct wl_registry *registry = wl_display_get_registry(wayland.display);
  wl_registry_add_listener(registry, &registryEvents, NULL);
  if (wl_display_roundtrip(wayland.display) < 0 || !wayland.compositor || !wayland.shm ||
      !wayland.shell || !wayland.seat || !wayland.viewporter) {
    *error = @"the compositor must support xdg-shell, wl_seat and wp_viewporter";
    return NO;
  }
  xdg_wm_base_add_listener(wayland.shell, &shellEvents, NULL);
  wl_seat_add_listener(wayland.seat, &seatEvents, NULL);
  readable = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, wl_display_get_fd(wayland.display), 0,
                                    dispatch_get_main_queue());
  dispatch_source_set_event_handler(readable, ^{
    // The compositor decides when the session ends.
    if (wl_display_dispatch(wayland.display) < 0) [NSApp terminate:nil];
    WaylandFlush();
  });
  dispatch_resume(readable);
  WaylandFlush();
  return YES;
}
