// Shows one macOS application in the current Wayland session. Each of its
// windows becomes an ordinary toplevel or popup that the compositor manages.
#import <Carbon/Carbon.h>
#import "Bridge.h"


@interface Bridge : NSObject <NSApplicationDelegate>
@end

static NSString *requested;
static NSArray<NSURL *> *documents;
static pid_t existing;
static Bridge *bridge;

static void fail(NSString *message) {
  NSData *line = [NSJSONSerialization dataWithJSONObject:@{@"error" : message} options:0 error:nil];
  fprintf(stderr, "%.*s\n", (int)line.length, (const char *)line.bytes);
  exit(1);
}

@implementation Bridge {
  NSRunningApplication *_app;
  id _element;
  AXObserverRef _observer;
  MenuServer *_menus;
  NSMutableDictionary<NSNumber *, MacWindow *> *_windows;
  NSMutableDictionary<NSNumber *, NSDate *> *_unclassified;
  NSMutableDictionary<NSNumber *, NSNumber *> *_helpers;  // By process.
  NSDate *_until;
  NSTimer *_timer;
  BOOL _scanning, _quits, _shown;
  NSDate *_empty;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
  _windows = [NSMutableDictionary new];
  _unclassified = [NSMutableDictionary new];
  _helpers = [NSMutableDictionary new];
  AccessibilityQueue = dispatch_queue_create("accessibility", DISPATCH_QUEUE_SERIAL);
  if (!AXIsProcessTrustedWithOptions(
          (__bridge CFDictionaryRef) @{(__bridge id)kAXTrustedCheckOptionPrompt : @YES}))
    fail(@"Accessibility permission is needed to control app windows. Allow it in System Settings, "
         @"Privacy & Security.");
  if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess())
    fail(@"Screen Recording permission is needed to show app windows. Allow it in System Settings, "
         @"Privacy & Security.");
  NSString *error;
  if (!WaylandConnect(&error)) fail(error);
  StageJoin();
  if (existing) return [self attach:[NSRunningApplication runningApplicationWithProcessIdentifier:existing]];

  NSURL *location = [requested containsString:@"/"]
                        ? [NSURL fileURLWithPath:requested]
                        : [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:requested];
  if (!location) fail([NSString stringWithFormat:@"no application is installed as %@", requested]);
  NSWorkspaceOpenConfiguration *options = [NSWorkspaceOpenConfiguration configuration];
  options.activates = NO;
  options.addsToRecentItems = NO;
  // A session of its own gets a copy of its own, and leaves other windows alone.
  if (InSession()) {
    NSString *identifier = [NSBundle bundleWithURL:location].bundleIdentifier;
    options.createsNewApplicationInstance =
        identifier && [NSRunningApplication runningApplicationsWithBundleIdentifier:identifier].count;
    // Otherwise it would open the documents of the first copy again.
    if (options.createsNewApplicationInstance)
      options.arguments = @[ @"-ApplePersistenceIgnoreState", @"YES" ];
    _quits = YES;
  }
  void (^opened)(NSRunningApplication *, NSError *) = ^(NSRunningApplication *app, NSError *failure) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!app) fail(failure.localizedDescription ?: @"the application did not start");
      [self attach:app];
    });
  };
  if (documents.count)
    [NSWorkspace.sharedWorkspace openURLs:documents
                     withApplicationAtURL:location
                            configuration:options
                        completionHandler:opened];
  else
    [NSWorkspace.sharedWorkspace openApplicationAtURL:location configuration:options completionHandler:opened];
}

static void accessibilityChanged(AXObserverRef observer, AXUIElementRef element, CFStringRef name,
                                 void *context) {
  WindowsMayChange();
  if (CFEqual(name, kAXApplicationDeactivatedNotification)) return [bridge focusAgain];
  if (!CFEqual(name, kAXFocusedWindowChangedNotification)) return;
  [((__bridge MenuServer *)context) refresh];
  CGWindowID window;
  if (_AXUIElementGetWindow(element, &window) == kAXErrorSuccess) [bridge focusMoved:window];
}

- (void)attach:(NSRunningApplication *)app {
  if (!app) fail(@"the application is no longer running");
  switch (ClaimApplication(app.processIdentifier)) {
    case ClaimMine: break;
    // It runs once and was just told to open whatever was asked for.
    case ClaimHere: exit(0);
    case ClaimElsewhere:
      fail([NSString stringWithFormat:@"%@ is already open in another session", app.localizedName]);
  }
  _app = app;
  AXUIElementRef element = AXUIElementCreateApplication(app.processIdentifier);
  AXUIElementSetMessagingTimeout(element, 2);
  _element = (__bridge_transfer id)element;
  // Named after this process, which the compositor reports for every window.
  NSString *runtime = NSProcessInfo.processInfo.environment[@"XDG_RUNTIME_DIR"];
  _menus = [[MenuServer alloc]
      initWithApplication:_element
                     path:[NSString stringWithFormat:@"%@/menu-%d.sock", runtime, getpid()]];
  if (AXObserverCreate(app.processIdentifier, accessibilityChanged, &_observer) == kAXErrorSuccess) {
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(_observer), kCFRunLoopCommonModes);
    [self observe:20];
  }
  [NSWorkspace.sharedWorkspace.notificationCenter
      addObserverForName:NSWorkspaceDidTerminateApplicationNotification
                  object:nil
                   queue:NSOperationQueue.mainQueue
              usingBlock:^(NSNotification *note) {
                NSRunningApplication *ended = note.userInfo[NSWorkspaceApplicationKey];
                if (ended.processIdentifier == self->_app.processIdentifier) [self end];
              }];
  // The stage follows the real displays, and macOS shuffles windows around then.
  [NSNotificationCenter.defaultCenter
      addObserverForName:NSApplicationDidChangeScreenParametersNotification
                  object:nil
                   queue:NSOperationQueue.mainQueue
              usingBlock:^(NSNotification *note) {
                for (MacWindow *window in self->_windows.allValues) [window settle];
              }];
  // Events carry almost every change. This finds the rest.
  [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) { [self scan]; }]
      .tolerance = 0.5;
  WindowsMayChange();
}

// An application only accepts observers once it has finished launching.
- (void)observe:(int)attempts {
  NSArray *names = @[
    (__bridge id)kAXWindowCreatedNotification, (__bridge id)kAXUIElementDestroyedNotification,
    (__bridge id)kAXWindowMovedNotification, (__bridge id)kAXWindowResizedNotification,
    (__bridge id)kAXTitleChangedNotification, (__bridge id)kAXFocusedWindowChangedNotification,
    (__bridge id)kAXMenuOpenedNotification, (__bridge id)kAXMenuClosedNotification,
    (__bridge id)kAXSheetCreatedNotification, (__bridge id)kAXWindowMiniaturizedNotification,
    (__bridge id)kAXWindowDeminiaturizedNotification, (__bridge id)kAXCreatedNotification,
    (__bridge id)kAXApplicationDeactivatedNotification,
  ];
  BOOL ready = YES;
  for (id name in names) {
    AXError result = AXObserverAddNotification(_observer, (__bridge AXUIElementRef)_element,
                                               (__bridge CFStringRef)name, (__bridge void *)_menus);
    if (result == kAXErrorCannotComplete) ready = NO;
  }
  if (!ready && attempts)
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), dispatch_get_main_queue(),
                   ^{ [self observe:attempts - 1]; });
}

void WindowsMayChange(void) { [bridge scanFor:0.6]; }

- (void)scanFor:(NSTimeInterval)seconds {
  _until = [NSDate dateWithTimeIntervalSinceNow:seconds];
  if (_timer) return;
  // Set the timer first. A scan can ask for another one.
  _timer = [NSTimer timerWithTimeInterval:1. / 30
                                  repeats:YES
                                    block:^(NSTimer *timer) {
                                      if (self->_until.timeIntervalSinceNow < 0) {
                                        [timer invalidate];
                                        self->_timer = nil;
                                      }
                                      [self scan];
                                    }];
  [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
  [self scan];
}

#pragma mark Windows

// The application chose another of its windows, for example to show a document
// it was told to open. Keys go to whatever it chose, so settle on one answer.
- (void)focusMoved:(CGWindowID)identifier {
  MacWindow *window = _windows[@(identifier)];
  if (!window || window.kind != WindowKindTopLevel || window.focused) return;
  [window.surface activate];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 3), dispatch_get_main_queue(), ^{
    if (!window.focused) [self focusAgain];
  });
}

// Something else became the active application for macOS, but not here.
- (void)focusAgain {
  for (MacWindow *each in _windows.allValues)
    if (each.focused) return [each keyboardEntered];
}

- (void)scan {
  if (!_app) return;
  // Front to back, so parents follow the popups in front of them.
  NSArray<NSDictionary *> *list = CFBridgingRelease(CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
  NSMutableSet<NSNumber *> *present = [NSMutableSet new];
  NSMutableArray<NSDictionary *> *added = [NSMutableArray new], *menus = [NSMutableArray new];
  for (NSDictionary *info in list) {
    if (![self owns:info]) continue;
    NSInteger layer = [info[(__bridge id)kCGWindowLayer] integerValue];
    CGRect bounds;
    CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(__bridge id)kCGWindowBounds],
                                           &bounds);
    // Status items live in the system menu bar. Ignore them and helper windows.
    if (layer < 0 || layer == kCGStatusWindowLevel || layer == kCGMainMenuWindowLevel ||
        bounds.size.width < 8 || bounds.size.height < 8 ||
        [info[(__bridge id)kCGWindowAlpha] doubleValue] < 0.01)
      continue;
    NSNumber *identifier = info[(__bridge id)kCGWindowNumber];
    [present addObject:identifier];
    MacWindow *window = _windows[identifier];
    if (!window) {
      [layer >= kCGPopUpMenuWindowLevel ? menus : added addObject:info];
      continue;
    }
    if (!NSEqualRects(window.bounds, bounds)) [window moved:bounds];
    NSString *title = info[(__bridge id)kCGWindowName];
    if (title.length && ![title isEqual:window.title]) {
      window.title = title;
      [window.surface setTitle:title];
      WaylandFlush();
    }
  }
  for (NSNumber *identifier in _windows.allKeys) {
    if ([present containsObject:identifier]) continue;
    [self remove:_windows[identifier]];
  }
  [self findHosted];
  if (_quits) [self quitWithoutWindows:list.count && !present.count];
  // An application may not answer Accessibility while a menu is open.
  if (menus.count) [self add:menus elements:@{}];
  if (added.count) [self classify:added];
}

// macOS keeps applications running without windows. Nobody could reach one in a
// session that ended, so ask the copy that this session started to quit.
- (void)quitWithoutWindows:(BOOL)empty {
  if (!empty) {
    _shown = YES;
    _empty = nil;
  } else if (_shown && !_empty) {
    _empty = [NSDate date];
  } else if (_shown && _empty.timeIntervalSinceNow < -1) {
    _quits = NO;
    [_app terminate];
  }
}

- (BOOL)owns:(NSDictionary *)info {
  NSNumber *process = info[(__bridge id)kCGWindowOwnerPID];
  if (process.intValue == _app.processIdentifier) return YES;
  NSNumber *helper = _helpers[process];
  if (!helper) _helpers[process] = helper = @(Helps(process.intValue, _app.processIdentifier));
  return helper.boolValue;
}

// A helper keeps a hidden window behind whatever it draws in the application's.
- (void)findHosted {
  NSMutableDictionary<NSNumber *, HostedWindow *> *found = [NSMutableDictionary new];
  NSArray<NSDictionary *> *list =
      CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
  for (NSDictionary *info in list) {
    if ([info[(__bridge id)kCGWindowOwnerPID] intValue] == _app.processIdentifier ||
        [info[(__bridge id)kCGWindowIsOnscreen] boolValue] || ![self owns:info])
      continue;
    CGRect bounds;
    CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(__bridge id)kCGWindowBounds],
                                           &bounds);
    MacWindow *host = nil;
    for (MacWindow *each in _windows.allValues)
      if (NSContainsRect(NSInsetRect(each.bounds, -1, -1), bounds) &&
          (!host || each.bounds.size.width * each.bounds.size.height <
                        host.bounds.size.width * host.bounds.size.height))
        host = each;
    if (!host) continue;
    HostedWindow *hosted = [HostedWindow new];
    hosted.identifier = [info[(__bridge id)kCGWindowNumber] unsignedIntValue];
    hosted.process = [info[(__bridge id)kCGWindowOwnerPID] intValue];
    hosted.bounds = bounds;
    found[@(host.identifier)] = hosted;
  }
  for (NSNumber *identifier in _windows) _windows[identifier].hosted = found[identifier];
}

- (void)remove:(MacWindow *)window {
  if (!window) return;
  [_windows removeObjectForKey:@(window.identifier)];
  // Wayland wants the innermost popup gone first.
  for (MacWindow *each in _windows.allValues)
    if (each.kind != WindowKindTopLevel && each.parent == window) [self remove:each];
  [window close];
}

void ShowAgain(MacWindow *window) {
  if (bridge->_windows[@(window.identifier)] == window) [bridge remove:window];
  WindowsMayChange();
}

void DismissMenus(void) {
  // Dismissing the innermost menu also ends the ones it came from.
  for (MacWindow *each in bridge->_windows.allValues) {
    if (each.kind != WindowKindMenu) continue;
    [each dismiss];
    return;
  }
}

static id attribute(id element, CFStringRef name) {
  CFTypeRef value = NULL;
  AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, name, &value);
  return CFBridgingRelease(value);
}

static void identify(id element, NSString *type, NSMutableDictionary<NSNumber *, NSArray *> *known) {
  CGWindowID identifier;
  if (_AXUIElementGetWindow((__bridge AXUIElementRef)element, &identifier) == kAXErrorSuccess)
    known[@(identifier)] = @[ element, type ?: @"" ];
}

- (void)classify:(NSArray<NSDictionary *> *)added {
  if (_scanning) return;
  _scanning = YES;
  id application = _element;
  dispatch_async(AccessibilityQueue, ^{
    NSMutableDictionary<NSNumber *, NSArray *> *known = [NSMutableDictionary new];
    for (id window in attribute(application, kAXWindowsAttribute)) {
      identify(window, attribute(window, kAXSubroleAttribute), known);
      // A sheet is a window of its own, listed only inside the one it covers.
      for (id child in attribute(window, kAXChildrenAttribute))
        if ([attribute(child, kAXRoleAttribute) isEqual:(__bridge id)kAXSheetRole])
          identify(child, (__bridge id)kAXSheetRole, known);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      self->_scanning = NO;
      [self add:added elements:known];
    });
  });
}

- (MacWindow *)parentOf:(CGWindowID)window {
  CGWindowID parent = window;
  for (int depth = 0; depth < 8 && (parent = ParentWindow(parent)); depth++) {
    MacWindow *known = _windows[@(parent)];
    if (known && known.kind == WindowKindTopLevel) return known;
    for (MacWindow *each in _windows.allValues)
      if (each.hosted.identifier == parent) return each;
  }
  // Menus, popovers and panels follow whatever the user just did.
  MacWindow *latest = MacWindow.latest;
  if (latest && _windows[@(latest.identifier)] == latest) return latest;
  for (MacWindow *each in _windows.allValues)
    if (each.kind == WindowKindTopLevel) return each;
  return nil;
}

- (void)add:(NSArray<NSDictionary *> *)added elements:(NSDictionary<NSNumber *, NSArray *> *)known {
  // Create windows back to front, so a dialog finds its parent.
  for (NSDictionary *info in added.reverseObjectEnumerator) {
    NSNumber *identifier = info[(__bridge id)kCGWindowNumber];
    if (_windows[identifier]) continue;
    CGRect bounds;
    CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(__bridge id)kCGWindowBounds],
                                           &bounds);
    NSArray *match = known[identifier];
    BOOL menu = [info[(__bridge id)kCGWindowLayer] integerValue] >= kCGPopUpMenuWindowLevel;
    MacWindow *parent = [self parentOf:identifier.unsignedIntValue];
    if (menu) {
      // A submenu opens from the menu beside it.
      for (MacWindow *each in _windows.allValues)
        if (each.kind == WindowKindMenu && each.identifier < identifier.unsignedIntValue &&
            (parent.kind != WindowKindMenu || each.identifier > parent.identifier) &&
            NSIntersectsRect(NSInsetRect(bounds, -8, -8), each.bounds))
          parent = each;
    }
    if (!match) {
      // Accessibility can trail WindowServer by a moment. Only a normal-level
      // window that never appears there is really a popup.
      NSDate *since = _unclassified[identifier] ?: (_unclassified[identifier] = [NSDate date]);
      if (!parent || (!menu && since.timeIntervalSinceNow > -0.3)) {
        WindowsMayChange();
        continue;
      }
    }
    [_unclassified removeObjectForKey:identifier];
    BOOL standard = [match.lastObject isEqual:(__bridge id)kAXStandardWindowSubrole];
    NSString *title = info[(__bridge id)kCGWindowName];
    _windows[identifier] =
        [[MacWindow alloc] initWithID:identifier.unsignedIntValue
                                 kind:match ? WindowKindTopLevel : menu ? WindowKindMenu : WindowKindPopup
                               bounds:bounds
                                title:title.length ? title : _app.localizedName
                              element:match.firstObject
                               parent:standard ? nil : parent
                              process:[info[(__bridge id)kCGWindowOwnerPID] intValue]
                                  app:_app];
  }
}

- (void)end {
  [_menus remove];
  exit(0);
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  [self end];
  return NSTerminateNow;
}
@end

static void usage(void) {
  fputs("Usage: wawona-app [--] BUNDLE-ID|PATH [DOCUMENT...]\n       wawona-app --pid PID\n"
        "       wawona-app --all\n       wawona-app --clipboard\n"
        "       wawona-app --session [--] COMMAND [ARGUMENT...]\n", stderr);
  exit(2);
}

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc == 2 && strcmp(argv[1], "--stage") == 0) return StageRun();
    if (argc == 2 && strcmp(argv[1], "--clipboard") == 0) fail(ClipboardRun());
    if (argc == 2 && strcmp(argv[1], "--all") == 0) fail(AdoptRun());
    if (argc > 2 && strcmp(argv[1], "--session") == 0) {
      char **command = argv + (strcmp(argv[2], "--") == 0 ? 3 : 2);
      if (!*command) usage();
      fail(SessionRun(command));
    }
    int i = 1;
    if (i + 1 < argc && strcmp(argv[i], "--pid") == 0) {
      char *end;
      existing = (pid_t)strtol(argv[i + 1], &end, 10);
      if (*end || existing <= 0 || argc != 3) usage();
    } else {
      if (i < argc && strcmp(argv[i], "--") == 0) i++;
      else if (i < argc && argv[i][0] == '-') usage();
      if (i >= argc) usage();
      requested = @(argv[i++]);
      NSMutableArray *urls = [NSMutableArray new];
      for (; i < argc; i++) {
        NSURL *address = [NSURL URLWithString:@(argv[i])];
        [urls addObject:address.scheme ? address : [NSURL fileURLWithPath:@(argv[i])]];
      }
      documents = urls;
    }
    NSApplication *app = NSApplication.sharedApplication;
    bridge = [Bridge new];
    app.delegate = bridge;
    // The bridge itself has no Dock icon, menu or windows.
    app.activationPolicy = NSApplicationActivationPolicyProhibited;
    [app run];
  }
}
