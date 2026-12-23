// Runs one nested Wayland compositor as a native macOS window or as the whole
// screen. The Rust core speaks Wayland. This file owns the process lifecycle.
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <dlfcn.h>
#import <spawn.h>
#import <sys/wait.h>
#import "DesktopWindow.h"
#import "Guard.h"

extern char **environ;

@interface Host : NSApplication <NSApplicationDelegate>
@end

static struct {
  BOOL fullscreen, captureKeys;
  NSString *title;
  NSImage *icon;
  NSSize size;
  char **command, **arguments;
} options = {.title = @"Wawona", .size = {1120, 700}};

@implementation Host {
  WWNCore *_core;
  NSString *_runtime;
  NSMutableArray<dispatch_source_t> *_sources;
  NSMutableDictionary<NSNumber *, DesktopWindow *> *_windows;
  pid_t _child;
  BOOL _stopping;
  NSInteger _pasteboard;
  void *_hotKeys;
}

- (void)fail:(NSString *)message {
  NSData *line = [NSJSONSerialization dataWithJSONObject:@{@"error" : message} options:0 error:nil];
  fprintf(stderr, "%.*s\n", (int)line.length, (const char *)line.bytes);
  [self finish:1];
}

- (void)finish:(int)status {
  if (_hotKeys) PopSymbolicHotKeyMode(_hotKeys);
  if (_runtime) [NSFileManager.defaultManager removeItemAtPath:_runtime error:nil];
  exit(status);
}

// A desktop that covers the screen also covers macOS's own permission prompts
// and any window it may not show, so settle this first.
- (void)requirePermissions {
  if (AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()) return;
  // Asking adds this application to both lists in System Settings.
  AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge id)kAXTrustedCheckOptionPrompt : @NO});
  CGRequestScreenCaptureAccess();
  NSString *name = NSRunningApplication.currentApplication.localizedName;
  NSAlert *alert = [NSAlert new];
  alert.icon = options.icon;
  alert.messageText = [NSString stringWithFormat:@"%@ needs permission to manage your windows", options.title];
  alert.informativeText = [NSString
      stringWithFormat:@"In Privacy & Security, allow %@ under Accessibility and under Screen & System "
                       @"Audio Recording. Then choose Continue.",
                       name];
  [alert addButtonWithTitle:@"Continue"];
  [alert addButtonWithTitle:@"Open Settings"];
  [alert addButtonWithTitle:@"Quit"];
  for (;;) {
    [self activateIgnoringOtherApps:YES];
    NSModalResponse answer = [alert runModal];
    if (answer == NSAlertThirdButtonReturn) exit(0);
    // macOS tells only a new process about a new Screen Recording permission.
    if (answer == NSAlertFirstButtonReturn)
      execv(NSBundle.mainBundle.executablePath.fileSystemRepresentation, options.arguments);
    NSString *pane = AXIsProcessTrusted() ? @"ScreenCapture" : @"Accessibility";
    [NSWorkspace.sharedWorkspace
        openURL:[NSURL URLWithString:[@"x-apple.systempreferences:com.apple.preference.security?Privacy_"
                                         stringByAppendingString:pane]]];
  }
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
  if (options.fullscreen) {
    [self registerExit];
    [self requirePermissions];
  }
  _sources = [NSMutableArray new];
  _windows = [NSMutableDictionary new];
  _pasteboard = -1;

  // Socket paths are limited to 104 bytes, so avoid the long per-user folder.
  char runtime[] = "/tmp/wawona.XXXXXX";
  if (!mkdtemp(runtime)) return [self fail:@"cannot create a runtime directory"];
  _runtime = @(runtime);
  setenv("XDG_RUNTIME_DIR", runtime, 1);

  DesktopApplyKeyboardLayout();
  // This window needs no guest frames, so keep that shared socket closed.
  setenv("WWN_BRIDGE_PRESENT", "0", 1);
  // Lets clients that know about it, such as the app bridge, undo the order.
  setenv("WAWONA_HOST_PID", [@(getpid()) stringValue].UTF8String, 1);
  if (DesktopPCModifiers) setenv("WAWONA_MODIFIERS", "pc", 1);
  _core = WWNCoreNew();
  WWNCoreSetForceSSD(_core, true);
  NSScreen *screen = NSScreen.screens.firstObject;
  WWNCoreSetOutputSize(_core, screen.frame.size.width, screen.frame.size.height,
                       screen.backingScaleFactor);
  if (!WWNCoreStart(_core, "wayland-0")) return [self fail:@"cannot start the Wayland server"];

  int32_t fds[8];
  size_t count = MIN(WWNCoreGetPollFds(_core, fds, 8), 8);
  for (size_t i = 0; i < count; i++) {
    [self watch:dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fds[i], 0, dispatch_get_main_queue())
           with:^{ [self pump]; }];
  }
  for (NSNumber *number in @[ @SIGTERM, @SIGINT, @SIGHUP ]) {
    signal(number.intValue, SIG_IGN);
    [self watch:dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, number.unsignedLongValue, 0,
                                       dispatch_get_main_queue())
           with:^{ [self stop]; }];
  }

  NSNotificationCenter *distributed = NSDistributedNotificationCenter.defaultCenter;
  [distributed addObserver:self
                  selector:@selector(layoutChanged)
                      name:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged
                    object:nil];
  [NSTimer scheduledTimerWithTimeInterval:0.5
                                   target:self
                                 selector:@selector(readPasteboard)
                                 userInfo:nil
                                  repeats:YES].tolerance = 0.25;
  if (options.fullscreen)
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self
                                                       selector:@selector(otherActivated:)
                                                           name:NSWorkspaceDidActivateApplicationNotification
                                                         object:nil];
  [self launch];
}

- (void)watch:(dispatch_source_t)source with:(dispatch_block_t)handler {
  dispatch_source_set_event_handler(source, handler);
  dispatch_resume(source);
  [_sources addObject:source];
}

- (void)launch {
  char *socket = WWNCoreGetSocketPath(_core);
  setenv("WAYLAND_DISPLAY", socket, 1);
  WWNStringFree(socket);

  // A separate group lets shutdown reach everything the command started.
  posix_spawnattr_t attributes;
  posix_spawnattr_init(&attributes);
  sigset_t defaults;
  sigemptyset(&defaults);
  for (int number = SIGHUP; number <= SIGTERM; number++)
    if (number != SIGKILL) sigaddset(&defaults, number);
  posix_spawnattr_setsigdefault(&attributes, &defaults);
  posix_spawnattr_setpgroup(&attributes, 0);
  posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF |
                                            POSIX_SPAWN_CLOEXEC_DEFAULT);
  posix_spawn_file_actions_t files;
  posix_spawn_file_actions_init(&files);
  for (int fd = 0; fd < 3; fd++) posix_spawn_file_actions_addinherit_np(&files, fd);
  int error = posix_spawnp(&_child, options.command[0], &files, &attributes, options.command, environ);
  posix_spawn_file_actions_destroy(&files);
  posix_spawnattr_destroy(&attributes);
  if (error)
    return [self fail:[NSString stringWithFormat:@"cannot run %s: %s", options.command[0],
                                                 strerror(error)]];
  if (options.fullscreen) GuardStart(_child, _runtime);
  [self watch:dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, _child, DISPATCH_PROC_EXIT,
                                     dispatch_get_main_queue())
         with:^{
           int status = 0;
           if (waitpid(self->_child, &status, WNOHANG) != self->_child) return;
           self->_child = 0;
           // Closing the desktop on purpose is a success, whatever the signal did.
           if (self->_stopping) return [self finish:0];
           [self finish:WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status)];
         }];
}

- (void)stop {
  _stopping = YES;
  if (!_child) return [self finish:0];
  pid_t group = _child;
  kill(-group, SIGTERM);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    kill(-group, SIGKILL);
  });
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  // Logging out waits for the desktop to close.
  [self stop];
  return NSTerminateLater;
}

#pragma mark Core

- (void)pump {
  WWNCoreProcessEvents(_core);
  WWNWindowEvent *event;
  while ((event = WWNCorePopWindowEvent(_core))) {
    [self handle:event];
    WWNWindowEventFree(event);
  }
  WWNBuffer *buffer;
  while ((buffer = WWNCorePopPendingBuffer(_core))) {
    [_windows[@(buffer->window)].desktop present:buffer];
    WWNBufferDataFree(buffer);
  }
  char *text = WWNCorePollClipboardText(_core);
  if (text) {
    NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
    [pasteboard clearContents];
    [pasteboard setString:@(text) ?: @"" forType:NSPasteboardTypeString];
    _pasteboard = pasteboard.changeCount;
    WWNStringFree(text);
  }
  WWNCoreFlushClients(_core);
}

- (void)handle:(const WWNWindowEvent *)event {
  DesktopWindow *window = _windows[@(event->window)];
  switch (event->type) {
    case WWNWindowCreated: {
      window = [[DesktopWindow alloc] initWithCore:_core
                                            window:event->window
                                              size:options.size
                                        fullscreen:options.fullscreen];
      window.title = options.title;
      _windows[@(event->window)] = window;
      [window makeKeyAndOrderFront:nil];
      [self activateIgnoringOtherApps:YES];
      break;
    }
    case WWNWindowDestroyed:
      [_windows removeObjectForKey:@(event->window)];
      [window close];
      break;
    case WWNWindowMinimizeRequested: [window miniaturize:nil]; break;
    case WWNWindowMaximizeRequested:
      if (!window.zoomed) [window zoom:nil];
      break;
    case WWNWindowUnmaximizeRequested:
      if (window.zoomed) [window zoom:nil];
      break;
    case WWNWindowFullscreenRequested:
      if (!options.fullscreen && !(window.styleMask & NSWindowStyleMaskFullScreen))
        [window toggleFullScreen:nil];
      break;
    case WWNWindowUnfullscreenRequested:
      if (window.styleMask & NSWindowStyleMaskFullScreen) [window toggleFullScreen:nil];
      break;
    case WWNCursorShapeChanged:
      for (DesktopWindow *each in _windows.allValues)
        [each.desktop showCursor:DesktopCursor(event->surface)];
      break;
    case WWNSystemBell: NSBeep(); break;
  }
}

- (void)readPasteboard {
  NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
  if (pasteboard.changeCount == _pasteboard) return;
  _pasteboard = pasteboard.changeCount;
  NSString *text = [pasteboard stringForType:NSPasteboardTypeString];
  if (!text) return;
  WWNCoreSetClipboardText(_core, text.UTF8String);
  [self pump];
}

- (void)layoutChanged {
  DesktopApplyKeyboardLayout();
  WWNCoreReloadHostKeymap(_core);
  [self pump];
}

#pragma mark Leaving

// macOS never delivers this chord with Delete, so it cannot be used here.
static OSStatus leave(EventHandlerCallRef next, EventRef event, void *host) {
  [(__bridge Host *)host stop];
  return noErr;
}

// Works even while a prompt of macOS has the keyboard. This application sees
// the chord itself while it is active, because it then disables all hot keys.
- (void)registerExit {
  EventTypeSpec type = {kEventClassKeyboard, kEventHotKeyPressed};
  InstallApplicationEventHandler(leave, 1, &type, (__bridge void *)self, NULL);
  EventHotKeyRef key;
  RegisterEventHotKey(kVK_Escape, controlKey | optionKey | cmdKey, (EventHotKeyID){'WWNA', 1},
                      GetApplicationEventTarget(), 0, &key);
}

#pragma mark Focus

- (void)applicationDidChangeScreenParameters:(NSNotification *)note {
  for (DesktopWindow *window in _windows.allValues) [window screensChanged];
}

- (void)applicationDidBecomeActive:(NSNotification *)note {
  [self readPasteboard];
  if (options.fullscreen)
    self.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
  // The compositor wants every chord, including those macOS usually keeps.
  if (options.captureKeys && !_hotKeys && AXIsProcessTrusted())
    _hotKeys = PushSymbolicHotKeyMode(kHIHotKeyModeAllDisabled);
}

- (void)applicationDidResignActive:(NSNotification *)note {
  if (_hotKeys) PopSymbolicHotKeyMode(_hotKeys);
  _hotKeys = NULL;
}

// Applications come forward when they start or finish something, but this
// desktop decides what has focus. Password and permission prompts belong to
// background agents and stay in front until they are answered.
- (void)otherActivated:(NSNotification *)note {
  NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
  if (app.processIdentifier == getpid() || app.activationPolicy != NSApplicationActivationPolicyRegular)
    return;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
    AXUIElementRef element = AXUIElementCreateApplication(getpid());
    AXUIElementSetAttributeValue(element, kAXFrontmostAttribute, kCFBooleanTrue);
    CFRelease(element);
  });
}

// NSApplication treats Command chords as menu shortcuts and drops their key-up
// events, so take keyboard events before it does.
- (void)sendEvent:(NSEvent *)event {
  NSEventType type = event.type;
  if ((type == NSEventTypeKeyDown || type == NSEventTypeKeyUp || type == NSEventTypeFlagsChanged) &&
      [self.keyWindow isKindOfClass:DesktopWindow.class]) {
    const NSEventModifierFlags escape =
        NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
    if (type == NSEventTypeKeyDown && (event.modifierFlags & escape) == escape &&
        event.keyCode == kVK_Escape)
      return [self stop];
    return [((DesktopWindow *)self.keyWindow).desktop key:event];
  }
  [super sendEvent:event];
}
@end

// macOS grants permissions to whatever launched a process first: a terminal, or
// the shell inside a login item. Start over as this application, so that the
// user sees its name and allows nothing else.
static void takeResponsibility(char **arguments) {
  static const char done[] = "WAWONA_RESPONSIBLE";
  if (getenv(done)) {
    unsetenv(done);
    return;
  }
  int (*disclaim)(posix_spawnattr_t *, int) = dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim");
  if (!disclaim) return;
  setenv(done, "1", 1);
  posix_spawnattr_t attributes;
  posix_spawnattr_init(&attributes);
  posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETEXEC);
  disclaim(&attributes, 1);
  posix_spawn(NULL, NSBundle.mainBundle.executablePath.fileSystemRepresentation, NULL, &attributes, arguments,
              environ);
  // Only a failure returns.
  posix_spawnattr_destroy(&attributes);
  unsetenv(done);
}

static void usage(void) {
  fputs("Usage: wawona-desktop [--title TITLE] [--icon FILE] [--size WIDTHxHEIGHT]\n"
        "                      [--fullscreen] [--capture-keys] [--pc-modifiers]\n"
        "                      [--] COMMAND [ARGUMENT...]\n",
        stderr);
  exit(2);
}

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc == 3 && strcmp(argv[1], "--guard") == 0) return GuardRun(atoi(argv[2]));
    int i = 1;
    for (; i < argc && argv[i][0] == '-'; i++) {
      NSString *flag = @(argv[i]);
      if ([flag isEqual:@"--"]) {
        i++;
        break;
      }
      if ([flag isEqual:@"--fullscreen"]) options.fullscreen = YES;
      else if ([flag isEqual:@"--capture-keys"]) options.captureKeys = YES;
      else if ([flag isEqual:@"--pc-modifiers"]) DesktopPCModifiers = YES;
      else if (i + 1 >= argc) usage();
      else if ([flag isEqual:@"--title"]) options.title = @(argv[++i]);
      else if ([flag isEqual:@"--icon"]) options.icon = [[NSImage alloc] initWithContentsOfFile:@(argv[++i])];
      else if ([flag isEqual:@"--size"]) {
        int width, height;
        if (sscanf(argv[++i], "%dx%d", &width, &height) != 2 || width < 1 || height < 1) usage();
        options.size = NSMakeSize(width, height);
      } else usage();
    }
    if (i >= argc) usage();
    options.command = argv + i;
    options.arguments = argv;
    takeResponsibility(argv);

    Host *host = (Host *)[Host sharedApplication];
    host.delegate = host;
    host.activationPolicy = NSApplicationActivationPolicyRegular;
    if (options.icon) host.applicationIconImage = options.icon;
    NSMenu *bar = [NSMenu new], *menu = [NSMenu new];
    // No key equivalents: every chord belongs to the desktop.
    [menu addItemWithTitle:[@"Quit " stringByAppendingString:options.title]
                    action:@selector(terminate:)
             keyEquivalent:@""];
    [bar addItemWithTitle:@"" action:nil keyEquivalent:@""].submenu = menu;
    host.mainMenu = bar;
    [host run];
  }
}
