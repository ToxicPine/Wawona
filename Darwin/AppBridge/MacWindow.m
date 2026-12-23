#import "Bridge.h"
#import <Carbon/Carbon.h>

dispatch_queue_t AccessibilityQueue;

static __weak MacWindow *latest, *focused;

@implementation HostedWindow
@end

@implementation MacWindow {
  pid_t _process;
  NSRunningApplication *_app;
  id _element;
  Capture *_capture;
  NSSize _requested;
  BOOL _resizing, _closed, _activated, _entered, _clickedOutsideHosted;
  NSPoint _pointer;
  uint32_t _pressed;
  NSInteger _clicks;
  uint32_t _clickButton;
  NSPoint _clickPoint;
  NSTimeInterval _clickTime;
}

- (instancetype)initWithID:(CGWindowID)identifier
                      kind:(WindowKind)kind
                    bounds:(NSRect)bounds
                     title:(NSString *)title
                   element:(id)element
                    parent:(MacWindow *)parent
                   process:(pid_t)process
                       app:(NSRunningApplication *)app {
  if ((self = [super init])) {
    _identifier = identifier;
    _kind = kind;
    _bounds = bounds;
    _app = app;
    _process = process;
    _parent = parent;
    _element = element;
    _title = [title copy];
    if (kind != WindowKindTopLevel) {
      NSRect relative = NSOffsetRect(bounds, -parent.bounds.origin.x, -parent.bounds.origin.y);
      _surface = [[Surface alloc] initPopup:relative parent:parent.surface];
    } else {
      _surface = [[Surface alloc] initTopLevel:title
                                         appID:app.bundleIdentifier ?: app.localizedName
                                        parent:parent.surface];
    }
    _surface.owner = self;
    WaylandRegister(_surface, self);
    WaylandFlush();
    [self capture];
    [self hide];
  }
  return self;
}

+ (MacWindow *)latest { return latest; }

- (void)close {
  if (_closed) return;
  _closed = YES;
  [_capture stop];
  [_surface destroy];
}

#pragma mark Output

- (void)capture {
  __weak MacWindow *weak = self;
  _capture = [[Capture alloc] initWithWindow:_identifier
                                        size:self.pixels
                                     handler:^(IOSurfaceRef frame) { [weak show:frame]; }];
}

// Pixels per point on the display that holds most of the window.
- (double)density {
  double top = NSScreen.screens.firstObject.frame.size.height, best = 0, density = 1;
  for (NSScreen *screen in NSScreen.screens) {
    NSRect frame = screen.frame;
    frame.origin.y = top - NSMaxY(frame);
    NSRect overlap = NSIntersectionRect(frame, _bounds);
    if (overlap.size.width * overlap.size.height <= best) continue;
    best = overlap.size.width * overlap.size.height;
    density = screen.backingScaleFactor;
  }
  return density;
}

- (NSSize)pixels {
  double density = self.density;
  return NSMakeSize(_bounds.size.width * density, _bounds.size.height * density);
}

- (void)show:(IOSurfaceRef)frame {
  double density = self.density;
  [_surface show:frame
            size:NSMakeSize(IOSurfaceGetWidth(frame) / density, IOSurfaceGetHeight(frame) / density)];
}

- (void)moved:(NSRect)bounds {
  BOOL resized = !NSEqualSizes(bounds.size, _bounds.size);
  _bounds = bounds;
  if (resized) [_capture resize:self.pixels];
}

#pragma mark Geometry

- (void)hide {
  NSPoint origin;
  // Sheets and panels move with the window they belong to.
  if (_kind != WindowKindTopLevel || _parent || !_element || !StagePlace(_identifier, &origin)) return;
  id element = _element;
  dispatch_async(AccessibilityQueue, ^{
    CGPoint point = NSPointToCGPoint(origin);
    AXValueRef value = AXValueCreate(kAXValueTypeCGPoint, &point);
    AXUIElementSetAttributeValue((__bridge AXUIElementRef)element, kAXPositionAttribute, value);
    CFRelease(value);
    dispatch_async(dispatch_get_main_queue(), ^{ WindowsMayChange(); });
  });
}

- (void)settle {
  [self hide];
  if (_kind == WindowKindTopLevel && _requested.width > 0) [self resize];
}

- (void)surfaceConfigured:(NSSize)size activated:(BOOL)activated {
  _activated = activated;
  [self resignKey];
  if (_kind != WindowKindTopLevel || size.width <= 0 || size.height <= 0) return;
  _requested = size;
  [self resize];
}

// Coalesce live resizes: the application only ever works on one size, then
// jumps to the newest.
- (void)resize {
  if (_resizing || !_element || NSEqualSizes(_requested, _bounds.size)) return;
  _resizing = YES;
  CGSize size = _requested;
  id element = _element;
  dispatch_async(AccessibilityQueue, ^{
    AXValueRef value = AXValueCreate(kAXValueTypeCGSize, &size);
    AXUIElementSetAttributeValue((__bridge AXUIElementRef)element, kAXSizeAttribute, value);
    CFRelease(value);
    // It may refuse, clamp or snap the size. Show what it really did.
    CGSize actual = size;
    CFTypeRef current = NULL;
    if (AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, kAXSizeAttribute, &current) ==
        kAXErrorSuccess) {
      AXValueGetValue(current, kAXValueTypeCGSize, &actual);
      CFRelease(current);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      self->_resizing = NO;
      if (self->_closed) return;
      [self moved:(NSRect){self->_bounds.origin, actual}];
      if (!NSEqualSizes(self->_requested, size)) [self resize];
      WindowsMayChange();
    });
  });
}

// Escape works for menus and popovers alike.
- (void)dismiss {
  [self key:kVK_Escape pressed:YES repeated:NO];
  [self key:kVK_Escape pressed:NO repeated:NO];
}

- (void)surfaceClosed {
  if (_kind != WindowKindTopLevel) {
    [self dismiss];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(),
                   ^{ ShowAgain(self); });
    return;
  }
  id element = _element;
  dispatch_async(AccessibilityQueue, ^{
    CFTypeRef button = NULL;
    if (AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, kAXCloseButtonAttribute, &button) ==
        kAXErrorSuccess) {
      // The application may still ask about unsaved work.
      AXUIElementPerformAction(button, kAXPressAction);
      CFRelease(button);
    }
    dispatch_async(dispatch_get_main_queue(), ^{ WindowsMayChange(); });
  });
}

#pragma mark Input

- (NSPoint)pointer {
  return NSMakePoint(_bounds.origin.x + _pointer.x, _bounds.origin.y + _pointer.y);
}

- (BOOL)overHosted { return _hosted && NSPointInRect(self.pointer, _hosted.bounds); }

- (void)post:(CGEventRef)event hosted:(BOOL)hosted {
  hosted = hosted && _hosted;
  MacWindow *root = self;
  while (root.kind != WindowKindTopLevel && root.parent) root = root.parent;
  latest = root;
  NSPoint origin = hosted ? _hosted.bounds.origin : _bounds.origin, pointer = self.pointer;
  SetEventWindow(event, hosted ? _hosted.identifier : _identifier,
                 CGPointMake(pointer.x - origin.x, pointer.y - origin.y));
  CGEventSetFlags(event, WaylandModifiers() | (CGEventGetFlags(event) & kCGEventFlagMaskSecondaryFn));
  CGEventPostToPid(hosted ? _hosted.process : _process, event);
  CFRelease(event);
}

- (void)postMouse:(CGEventType)type button:(CGMouseButton)button {
  CGEventRef event = CGEventCreateMouseEvent(NULL, type, NSPointToCGPoint(self.pointer), button);
  CGEventSetIntegerValueField(event, kCGMouseEventClickState, type == kCGEventMouseMoved ? 0 : _clicks);
  [self post:event hosted:type == kCGEventMouseMoved ? self.overHosted : !_clickedOutsideHosted];
}

- (void)pointerMoved:(NSPoint)point {
  _pointer = point;
  if (_pressed & 1) [self postMouse:kCGEventLeftMouseDragged button:kCGMouseButtonLeft];
  else if (_pressed & 2) [self postMouse:kCGEventRightMouseDragged button:kCGMouseButtonRight];
  else if (_pressed) [self postMouse:kCGEventOtherMouseDragged button:kCGMouseButtonCenter];
  else [self postMouse:kCGEventMouseMoved button:kCGMouseButtonLeft];
}

- (void)pointerLeft {
  // A point outside the window ends hover effects.
  if (_pressed) return;
  _pointer = NSMakePoint(-1, -1);
  [self postMouse:kCGEventMouseMoved button:kCGMouseButtonLeft];
}

- (void)pointerButton:(uint32_t)button pressed:(BOOL)pressed {
  // BTN_LEFT, BTN_RIGHT, BTN_MIDDLE, BTN_SIDE, BTN_EXTRA
  uint32_t index = button - 0x110;
  if (index > 4) return;
  if (pressed) {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL again = button == _clickButton && now - _clickTime <= NSEvent.doubleClickInterval &&
                 hypot(_pointer.x - _clickPoint.x, _pointer.y - _clickPoint.y) < 5;
    _clicks = again ? _clicks + 1 : 1;
    _clickButton = button;
    _clickTime = now;
    _clickPoint = _pointer;
    if (!_pressed) _clickedOutsideHosted = !self.overHosted;
    _pressed |= 1u << index;
  } else {
    _pressed &= ~(1u << index);
  }
  CGEventType type = index == 0   ? (pressed ? kCGEventLeftMouseDown : kCGEventLeftMouseUp)
                     : index == 1 ? (pressed ? kCGEventRightMouseDown : kCGEventRightMouseUp)
                                  : (pressed ? kCGEventOtherMouseDown : kCGEventOtherMouseUp);
  [self postMouse:type button:(CGMouseButton)index];
  WindowsMayChange();
}

- (void)scroll:(NSPoint)delta discrete:(BOOL)discrete finished:(BOOL)finished {
  CGEventRef event;
  if (discrete)
    event = CGEventCreateScrollWheelEvent2(NULL, kCGScrollEventUnitLine, 2, -round(delta.y / 15),
                                           -round(delta.x / 15), 0);
  else
    event = CGEventCreateScrollWheelEvent2(NULL, kCGScrollEventUnitPixel, 2, -round(delta.y),
                                           -round(delta.x), 0);
  CGEventSetLocation(event, NSPointToCGPoint(self.pointer));
  [self post:event hosted:self.overHosted];
}

- (void)keyboardEntered {
  _entered = YES;
  focused = self;
  FocusWindow(_process, _identifier);
}

- (void)keyboardLeft {
  _entered = NO;
  DismissMenus();
  [self resignKey];
}

- (BOOL)focused { return focused == self; }

// Menus and panels of the desktop borrow the keyboard from a window that stays
// activated. It stays key then, or its application would disable their items.
- (void)resignKey {
  if (!self.focused || _entered || _activated) return;
  focused = nil;
  UnfocusWindow(_process, _identifier);
}

// Keys follow the last click, and start in the hosted part if there is one.
- (BOOL)typesIntoHosted { return _hosted && !_clickedOutsideHosted; }

- (void)key:(uint16_t)key pressed:(BOOL)pressed repeated:(BOOL)repeated {
  CGEventRef event = CGEventCreateKeyboardEvent(NULL, key, pressed);
  CGEventSetIntegerValueField(event, kCGKeyboardEventAutorepeat, repeated);
  [self post:event hosted:self.typesIntoHosted];
  WindowsMayChange();
}

- (void)flags:(CGEventFlags)flags {
  CGEventRef event = CGEventCreate(NULL);
  CGEventSetType(event, kCGEventFlagsChanged);
  [self post:event hosted:self.typesIntoHosted];
}
@end
