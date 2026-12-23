#import "DesktopWindow.h"
#import <Carbon/Carbon.h>
#import <IOSurface/IOSurfaceObjC.h>
#import <QuartzCore/QuartzCore.h>

// kVK positions to Linux evdev codes.
static const uint16_t kEvdev[128] = {
    [0x00] = 30,  [0x01] = 31,  [0x02] = 32,  [0x03] = 33,  [0x04] = 35,  [0x05] = 34,  [0x06] = 44,
    [0x07] = 45,  [0x08] = 46,  [0x09] = 47,  [0x0a] = 86,  [0x0b] = 48,  [0x0c] = 16,  [0x0d] = 17,
    [0x0e] = 18,  [0x0f] = 19,  [0x10] = 21,  [0x11] = 20,  [0x12] = 2,   [0x13] = 3,   [0x14] = 4,
    [0x15] = 5,   [0x16] = 7,   [0x17] = 6,   [0x18] = 13,  [0x19] = 10,  [0x1a] = 8,   [0x1b] = 12,
    [0x1c] = 9,   [0x1d] = 11,  [0x1e] = 27,  [0x1f] = 24,  [0x20] = 22,  [0x21] = 26,  [0x22] = 23,
    [0x23] = 25,  [0x24] = 28,  [0x25] = 38,  [0x26] = 36,  [0x27] = 40,  [0x28] = 37,  [0x29] = 39,
    [0x2a] = 43,  [0x2b] = 51,  [0x2c] = 53,  [0x2d] = 49,  [0x2e] = 50,  [0x2f] = 52,  [0x30] = 15,
    [0x31] = 57,  [0x32] = 41,  [0x33] = 14,  [0x35] = 1,   [0x36] = 126, [0x37] = 125, [0x38] = 42,
    [0x39] = 58,  [0x3a] = 56,  [0x3b] = 29,  [0x3c] = 54,  [0x3d] = 100, [0x3e] = 97,  [0x40] = 187,
    [0x41] = 83,  [0x43] = 55,  [0x45] = 78,  [0x47] = 69,  [0x48] = 115, [0x49] = 114, [0x4a] = 113,
    [0x4b] = 98,  [0x4c] = 96,  [0x4e] = 74,  [0x4f] = 188, [0x50] = 189, [0x51] = 117, [0x52] = 82,
    [0x53] = 79,  [0x54] = 80,  [0x55] = 81,  [0x56] = 75,  [0x57] = 76,  [0x58] = 77,  [0x59] = 71,
    [0x5a] = 190, [0x5b] = 72,  [0x5c] = 73,  [0x5d] = 124, [0x5e] = 89,  [0x5f] = 95,  [0x60] = 63,
    [0x61] = 64,  [0x62] = 65,  [0x63] = 61,  [0x64] = 66,  [0x65] = 67,  [0x66] = 94,  [0x67] = 87,
    [0x68] = 92,  [0x69] = 183, [0x6a] = 186, [0x6b] = 184, [0x6d] = 68,  [0x6e] = 127, [0x6f] = 88,
    [0x71] = 185, [0x72] = 110, [0x73] = 102, [0x74] = 104, [0x75] = 111, [0x76] = 62,  [0x77] = 107,
    [0x78] = 60,  [0x79] = 109, [0x7a] = 59,  [0x7b] = 105, [0x7c] = 106, [0x7d] = 108, [0x7e] = 103,
};

// Left and right modifiers share a flag, so prefer the device-specific bit.
static const struct {
  uint16_t key;
  NSUInteger device, any;
} kModifiers[] = {
    {0x37, NX_DEVICELCMDKEYMASK, NSEventModifierFlagCommand},
    {0x36, NX_DEVICERCMDKEYMASK, NSEventModifierFlagCommand},
    {0x38, NX_DEVICELSHIFTKEYMASK, NSEventModifierFlagShift},
    {0x3c, NX_DEVICERSHIFTKEYMASK, NSEventModifierFlagShift},
    {0x3a, NX_DEVICELALTKEYMASK, NSEventModifierFlagOption},
    {0x3d, NX_DEVICERALTKEYMASK, NSEventModifierFlagOption},
    {0x3b, NX_DEVICELCTLKEYMASK, NSEventModifierFlagControl},
    {0x3e, NX_DEVICERCTLKEYMASK, NSEventModifierFlagControl},
};

NSCursor *DesktopCursor(uint32_t shape) {
  // Values of wp_cursor_shape_device_v1.shape.
  switch (shape) {
    case 2: return NSCursor.contextualMenuCursor;
    case 4: return NSCursor.pointingHandCursor;
    case 7: case 8: return NSCursor.crosshairCursor;
    case 9: return NSCursor.IBeamCursor;
    case 10: return NSCursor.IBeamCursorForVerticalLayout;
    case 11: return NSCursor.dragLinkCursor;
    case 12: return NSCursor.dragCopyCursor;
    case 13: case 16: case 32: return NSCursor.openHandCursor;
    case 14: case 15: return NSCursor.operationNotAllowedCursor;
    case 17: return NSCursor.closedHandCursor;
    case 18: case 25: case 26: case 30: return NSCursor.resizeLeftRightCursor;
    case 19: case 22: case 27: case 31: return NSCursor.resizeUpDownCursor;
    case 20: case 24: case 28:
      if (@available(macOS 15, *))
        return [NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionTopRight
                                          inDirections:NSCursorFrameResizeDirectionsAll];
      break;
    case 21: case 23: case 29:
      if (@available(macOS 15, *))
        return [NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionTopLeft
                                          inDirections:NSCursorFrameResizeDirectionsAll];
      break;
  }
  return NSCursor.arrowCursor;
}
// Whether modifiers keep the order of a PC keyboard: Control, Super, Alt.
BOOL DesktopPCModifiers;

static uint32_t linuxCode(uint16_t key) {
  if (DesktopPCModifiers) {
    if (key == kVK_Option) return 125;                             // KEY_LEFTMETA
    if (key == kVK_Command || key == kVK_RightCommand) return 56;  // KEY_LEFTALT
  }
  return key < 128 ? kEvdev[key] : 0;
}

// Sample the current layout so clients receive the matching XKB keymap.
void DesktopApplyKeyboardLayout(void) {
  TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
  CFDataRef data = source ? TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) : NULL;
  if (data) {
    const UCKeyboardLayout *layout = (const void *)CFDataGetBytePtr(data);
    const uint32_t levels[] = {0, shiftKey >> 8, optionKey >> 8, (shiftKey | optionKey) >> 8};
    int32_t ids[128];
    uint32_t symbols[128][4] = {0};
    size_t count = 0;
    for (uint16_t key = 0; key < 128; key++) {
      for (int level = 0; level < 4; level++) {
        uint32_t dead = 0;
        UniChar text[4] = {0};
        UniCharCount length = 0;
        symbols[count][level] = 0;
        if (UCKeyTranslate(layout, key, kUCKeyActionDisplay, levels[level], LMGetKbdType(),
                           kUCKeyTranslateNoDeadKeysMask, &dead, 4, &length, text) == noErr && length)
          symbols[count][level] = text[0];
      }
      if (symbols[count][0] || symbols[count][1]) ids[count++] = key;
    }
    if (count) WWNApplyHostKeyLevels(1, ids, symbols[0], count);
  }
  if (source) CFRelease(source);
}

@implementation DesktopView {
  WWNCore *_core;
  uint64_t _window;
  NSMutableArray<IOSurface *> *_pool;
  NSMutableDictionary<NSNumber *, NSNumber *> *_shown;
  CADisplayLink *_link;
  NSUInteger _frame;
  NSMutableIndexSet *_held;
  NSCursor *_cursor;
  BOOL _capsLock, _inside;
}

- (instancetype)initWithCore:(WWNCore *)core window:(uint64_t)window {
  if ((self = [super initWithFrame:NSZeroRect])) {
    _core = core;
    _window = window;
    _pool = [NSMutableArray new];
    _shown = [NSMutableDictionary new];
    _held = [NSMutableIndexSet new];
    _cursor = NSCursor.arrowCursor;
    self.layer = [CALayer layer];
    self.layer.contentsGravity = kCAGravityResize;
    self.layer.opaque = YES;
    self.layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    self.wantsLayer = YES;
    [self addTrackingArea:[[NSTrackingArea alloc]
        initWithRect:NSZeroRect
             options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveAlways |
                     NSTrackingInVisibleRect
               owner:self
            userInfo:nil]];
    _link = [self displayLinkWithTarget:self selector:@selector(vsync:)];
    _link.paused = YES;
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
  }
  return self;
}

- (void)viewWillMoveToWindow:(NSWindow *)window {
  // The display link retains its target.
  if (!window) [_link invalidate];
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (uint32_t)now { return WWNCoreGetTimestampMs(_core); }

#pragma mark Output

// Core Animation reads a surface until WindowServer moves on, so never write
// into one that is still in use.
- (IOSurface *)uploadSurface:(const WWNBuffer *)buffer {
  IOSurface *current = (IOSurface *)self.layer.contents;
  IOSurface *target = nil;
  for (IOSurface *candidate in _pool.copy) {
    if (candidate.width != buffer->width || candidate.height != buffer->height)
      [_pool removeObject:candidate];
    else if (candidate != current && !candidate.isInUse)
      target = candidate;
  }
  if (!target) {
    target = [[IOSurface alloc] initWithProperties:@{
      IOSurfacePropertyKeyWidth : @(buffer->width),
      IOSurfacePropertyKeyHeight : @(buffer->height),
      IOSurfacePropertyKeyBytesPerElement : @4,
      IOSurfacePropertyKeyPixelFormat : @(kCVPixelFormatType_32BGRA),
    }];
    if (!target) return nil;
    [_pool addObject:target];
  }
  [target lockWithOptions:0 seed:nil];
  uint8_t *out = target.baseAddress;
  size_t row = MIN((size_t)buffer->width * 4, buffer->stride);
  for (uint32_t y = 0; y < buffer->height && (size_t)(y + 1) * buffer->stride <= buffer->size; y++)
    memcpy(out + (size_t)y * target.bytesPerRow, buffer->pixels + (size_t)y * buffer->stride, row);
  [target unlockWithOptions:0 seed:nil];
  return target;
}

- (void)present:(const WWNBuffer *)buffer {
  IOSurface *surface = nil;
  if (buffer->iosurface)
    surface = (__bridge_transfer IOSurface *)IOSurfaceLookup(buffer->iosurface);
  else if (buffer->pixels && buffer->width && buffer->height)
    surface = [self uploadSurface:buffer];
  if (surface) {
    [CATransaction begin];
    CATransaction.disableActions = YES;
    // Assigning the same object again would not repaint it.
    if (self.layer.contents == surface) self.layer.contents = nil;
    self.layer.contents = surface;
    [CATransaction commit];
  }
  _shown[@(buffer->surface)] = @(buffer->buffer);
  _link.paused = NO;
  // Display links stop for covered windows. Keep clients alive at 10 Hz.
  NSUInteger frame = ++_frame;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10), dispatch_get_main_queue(), ^{
    if (self->_frame == frame && self->_shown.count) [self vsync:nil];
  });
}

- (void)vsync:(CADisplayLink *)link {
  _link.paused = YES;
  NSDictionary<NSNumber *, NSNumber *> *shown = _shown.copy;
  [_shown removeAllObjects];
  uint32_t time = self.now;
  for (NSNumber *surface in shown)
    WWNCoreNotifyFramePresented(_core, surface.unsignedIntValue, shown[surface].unsignedLongLongValue, time);
  if (shown.count) WWNCoreFlushClients(_core);
}

- (void)viewDidChangeBackingProperties {
  [super viewDidChangeBackingProperties];
  [self updateOutput];
}

- (void)updateOutput {
  NSScreen *screen = self.window.screen ?: NSScreen.screens.firstObject;
  WWNCoreSetOutputSize(_core, screen.frame.size.width, screen.frame.size.height,
                       self.window.backingScaleFactor ?: screen.backingScaleFactor);
  WWNCoreFlushClients(_core);
}

#pragma mark Pointer

- (NSPoint)point:(NSEvent *)event {
  NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
  // Drags may leave the window. Clients see the nearest point inside it.
  return NSMakePoint(MAX(0, MIN(point.x, self.bounds.size.width - 1)),
                     MAX(0, MIN(point.y, self.bounds.size.height - 1)));
}

- (void)move:(NSEvent *)event {
  NSPoint point = [self point:event];
  if (!_inside) {
    _inside = YES;
    WWNCoreInjectPointerEnter(_core, _window, point.x, point.y, self.now);
  }
  WWNCoreInjectPointerMotion(_core, _window, point.x, point.y, self.now);
  WWNCoreFlushClients(_core);
}

- (void)button:(NSEvent *)event pressed:(BOOL)pressed {
  // BTN_LEFT, BTN_RIGHT, BTN_MIDDLE, BTN_SIDE, BTN_EXTRA
  static const uint32_t codes[] = {0x110, 0x111, 0x112, 0x113, 0x114};
  if ((NSUInteger)event.buttonNumber >= sizeof(codes) / sizeof(*codes)) return;
  [self move:event];
  WWNCoreInjectPointerButton(_core, _window, codes[event.buttonNumber], pressed, self.now);
  WWNCoreFlushClients(_core);
}

- (void)mouseEntered:(NSEvent *)event { [self move:event]; }
- (void)mouseMoved:(NSEvent *)event { [self move:event]; }
- (void)mouseDragged:(NSEvent *)event { [self move:event]; }
- (void)rightMouseDragged:(NSEvent *)event { [self move:event]; }
- (void)otherMouseDragged:(NSEvent *)event { [self move:event]; }
- (void)mouseDown:(NSEvent *)event { [self button:event pressed:YES]; }
- (void)mouseUp:(NSEvent *)event { [self button:event pressed:NO]; }
- (void)rightMouseDown:(NSEvent *)event { [self button:event pressed:YES]; }
- (void)rightMouseUp:(NSEvent *)event { [self button:event pressed:NO]; }
- (void)otherMouseDown:(NSEvent *)event { [self button:event pressed:YES]; }
- (void)otherMouseUp:(NSEvent *)event { [self button:event pressed:NO]; }

- (void)mouseExited:(NSEvent *)event {
  if (!_inside || NSEvent.pressedMouseButtons) return;
  _inside = NO;
  WWNCoreInjectPointerLeave(_core, _window, self.now);
  WWNCoreFlushClients(_core);
}

- (void)scrollWheel:(NSEvent *)event {
  [self move:event];
  // Wheels report lines. 15 is one notch in Wayland's axis units.
  double unit = event.hasPreciseScrollingDeltas ? 1 : 15;
  if (event.scrollingDeltaY)
    WWNCoreInjectPointerAxis(_core, _window, 0, -event.scrollingDeltaY * unit, self.now);
  if (event.scrollingDeltaX)
    WWNCoreInjectPointerAxis(_core, _window, 1, -event.scrollingDeltaX * unit, self.now);
  WWNCoreFlushClients(_core);
}

- (void)showCursor:(NSCursor *)cursor {
  _cursor = cursor;
  [self.window invalidateCursorRectsForView:self];
}

- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:_cursor]; }

#pragma mark Keyboard

- (void)send:(uint16_t)key pressed:(BOOL)pressed {
  uint32_t code = linuxCode(key);
  if (!code || [_held containsIndex:key] == pressed) return;
  if (pressed) [_held addIndex:key];
  else [_held removeIndex:key];
  WWNCoreInjectKey(_core, code, pressed, self.now);
}

- (void)syncModifiers:(NSEventModifierFlags)flags {
  NSUInteger device = 0;
  for (size_t i = 0; i < sizeof(kModifiers) / sizeof(*kModifiers); i++) device |= kModifiers[i].device;
  for (size_t i = 0; i < sizeof(kModifiers) / sizeof(*kModifiers); i++) {
    // Synthetic events often carry only the shared flag. Treat them as left.
    BOOL specific = flags & device;
    [self send:kModifiers[i].key
        pressed:specific ? !!(flags & kModifiers[i].device) : i % 2 == 0 && flags & kModifiers[i].any];
  }
  BOOL caps = !!(flags & NSEventModifierFlagCapsLock);
  if (caps != _capsLock) {
    _capsLock = caps;
    [self send:kVK_CapsLock pressed:YES];
    [self send:kVK_CapsLock pressed:NO];
  }
}

- (void)key:(NSEvent *)event {
  [self syncModifiers:event.modifierFlags];
  // Wayland clients repeat keys themselves.
  if (event.type != NSEventTypeFlagsChanged && !(event.type == NSEventTypeKeyDown && event.isARepeat))
    [self send:event.keyCode pressed:event.type == NSEventTypeKeyDown];
  WWNCoreFlushClients(_core);
}

- (void)focus:(BOOL)focused {
  if (focused) {
    WWNCoreInjectKeyboardEnter(_core, _window, NULL, 0, self.now);
  } else {
    // macOS sends no key-up once another window has focus.
    [_held.copy enumerateIndexesUsingBlock:^(NSUInteger key, BOOL *stop) {
      [self send:key pressed:NO];
    }];
    WWNCoreInjectKeyboardLeave(_core, _window);
  }
  WWNCoreSetWindowActivated(_core, _window, focused);
  WWNCoreFlushClients(_core);
}
@end

@implementation DesktopWindow {
  WWNCore *_core;
  uint64_t _window;
  BOOL _borderless;
}

- (instancetype)initWithCore:(WWNCore *)core
                      window:(uint64_t)window
                        size:(NSSize)size
                  fullscreen:(BOOL)fullscreen {
  // The one with the menu bar. NSScreen.mainScreen follows the active application,
  // which can be on a display that only holds captured windows.
  NSScreen *screen = NSScreen.screens.firstObject;
  NSRect rect = fullscreen ? screen.frame : NSMakeRect(0, 0, size.width, size.height);
  NSWindowStyleMask style = fullscreen ? NSWindowStyleMaskBorderless
                                       : NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                             NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
  if ((self = [super initWithContentRect:rect styleMask:style backing:NSBackingStoreBuffered defer:NO])) {
    _core = core;
    _window = window;
    _borderless = fullscreen;
    _desktop = [[DesktopView alloc] initWithCore:core window:window];
    self.releasedWhenClosed = NO;
    self.delegate = self;
    self.contentView = _desktop;
    self.backgroundColor = NSColor.blackColor;
    self.contentMinSize = NSMakeSize(640, 400);
    self.collectionBehavior = fullscreen ? NSWindowCollectionBehaviorStationary |
                                               NSWindowCollectionBehaviorFullScreenNone
                                         : NSWindowCollectionBehaviorFullScreenPrimary;
    // Above every ordinary window, below prompts, menus and the login window.
    if (fullscreen) self.level = NSFloatingWindowLevel + 1;
    else [self center];
    [self makeFirstResponder:_desktop];
    [self configure];
  }
  return self;
}

- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }

- (void)configure {
  NSSize size = _desktop.bounds.size;
  WWNCoreInjectWindowResize(_core, _window, size.width, size.height);
  WWNCoreFlushClients(_core);
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
  WWNCoreRequestWindowClose(_core, _window);
  WWNCoreFlushClients(_core);
  return NO;
}

- (void)windowDidResize:(NSNotification *)note { [self configure]; }
- (void)windowWillStartLiveResize:(NSNotification *)note {
  WWNCoreBeginInteractiveResize(_core, _window);
}
- (void)windowDidEndLiveResize:(NSNotification *)note {
  NSSize size = _desktop.bounds.size;
  WWNCoreEndInteractiveResize(_core, _window, size.width, size.height);
  WWNCoreFlushClients(_core);
}
- (void)windowDidEnterFullScreen:(NSNotification *)note { [self fullscreen:YES]; }
- (void)windowDidExitFullScreen:(NSNotification *)note { [self fullscreen:NO]; }
- (void)fullscreen:(BOOL)fullscreen {
  NSSize size = _desktop.bounds.size;
  WWNCoreApplyHostWindowFullscreen(_core, _window, fullscreen, size.width, size.height);
  WWNCoreFlushClients(_core);
}

- (void)windowDidBecomeKey:(NSNotification *)note { [_desktop focus:YES]; }
- (void)windowDidResignKey:(NSNotification *)note { [_desktop focus:NO]; }

// Follow resolution changes, docking and display swaps.
- (void)screensChanged {
  if (_borderless) [self setFrame:NSScreen.screens.firstObject.frame display:YES];
  [_desktop updateOutput];
}
@end
