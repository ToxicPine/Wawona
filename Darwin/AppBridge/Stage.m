#import "Bridge.h"
#import <fcntl.h>
#import <spawn.h>
#import <sys/file.h>
#import <sys/socket.h>
#import <sys/un.h>

// The real windows need a display to live on, but nobody needs to see them
// twice. The first bridge starts a process that owns a virtual display, which
// all sessions of this user share. It leaves with the last bridge, and macOS
// then moves whatever is left back to a real screen.

@interface CGVirtualDisplayDescriptor : NSObject
@property(strong) dispatch_queue_t queue;
@property(copy) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, productID, vendorID, serialNum;
@property CGSize sizeInMillimeters;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(strong) NSArray<CGVirtualDisplayMode *> *modes;
@property unsigned int hiDPI;
@end
@interface CGVirtualDisplay : NSObject
@property(readonly) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

static CGDirectDisplayID stage = kCGNullDirectDisplay;

static struct sockaddr_un address(void) {
  struct sockaddr_un result = {.sun_family = AF_UNIX};
  strlcpy(result.sun_path, TemporaryPath(@"wawona-stage.sock").fileSystemRepresentation,
          sizeof(result.sun_path));
  return result;
}

#pragma mark Bridges

static BOOL join(void) {
  struct sockaddr_un path = address();
  int channel = socket(AF_UNIX, SOCK_STREAM, 0);
  fcntl(channel, F_SETFD, FD_CLOEXEC);
  // The connection stays open for as long as this process needs the display.
  if (connect(channel, (struct sockaddr *)&path, sizeof(path)) == 0 &&
      recv(channel, &stage, sizeof(stage), MSG_WAITALL) == sizeof(stage))
    return stage != kCGNullDirectDisplay;
  close(channel);
  return NO;
}

void StageJoin(void) {
  if (!NSClassFromString(@"CGVirtualDisplay") || join()) return;
  extern char **environ;
  const char *program = NSBundle.mainBundle.executablePath.fileSystemRepresentation;
  posix_spawnattr_t attributes;
  posix_spawnattr_init(&attributes);
  posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
  pid_t child;
  int failed = posix_spawn(&child, program, NULL, &attributes,
                           (char *[]){(char *)program, "--stage", NULL}, environ);
  posix_spawnattr_destroy(&attributes);
  // Without a stage, the originals just stay on the desktop.
  for (int i = 0; !failed && i < 100 && !join(); i++) usleep(30000);
}

// Give every window its own sliver of the stage. macOS tells applications to
// stop drawing windows that others cover completely.
BOOL StagePlace(CGWindowID window, NSPoint *origin) {
  if (stage == kCGNullDirectDisplay || !CGDisplayIsActive(stage)) return NO;
  CGRect display = CGDisplayBounds(stage);
  NSArray<NSDictionary *> *list = CFBridgingRelease(
      CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
  NSMutableIndexSet *taken = [NSMutableIndexSet new];
  for (NSDictionary *info in list) {
    CGRect bounds;
    CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(__bridge id)kCGWindowBounds],
                                           &bounds);
    if ([info[(__bridge id)kCGWindowNumber] unsignedIntValue] == window ||
        [info[(__bridge id)kCGWindowLayer] intValue] != 0 || !CGRectContainsPoint(display, bounds.origin))
      continue;
    [taken addIndex:(NSUInteger)(bounds.origin.x - display.origin.x) / 12];
  }
  NSUInteger slot = 1;
  while ([taken containsIndex:slot] && slot < 40) slot++;
  *origin = NSMakePoint(display.origin.x + slot * 12, display.origin.y + 40);
  return YES;
}

#pragma mark The stage itself

// Leave room for menus beside a window as large as the biggest screen.
static BOOL fit(CGVirtualDisplay *display) {
  static NSSize current;
  static double currentDensity;
  double width = 0, height = 0, density = 1;
  // NSScreen makes sizes up until the application runs.
  CGDirectDisplayID displays[16];
  uint32_t count = 0;
  CGGetActiveDisplayList(16, displays, &count);
  for (uint32_t i = 0; i < count; i++) {
    CGDisplayModeRef mode = displays[i] == display.displayID ? NULL : CGDisplayCopyDisplayMode(displays[i]);
    if (!mode) continue;
    width = MAX(width, CGDisplayModeGetWidth(mode));
    height = MAX(height, CGDisplayModeGetHeight(mode));
    density = MAX(density, (double)CGDisplayModeGetPixelWidth(mode) / CGDisplayModeGetWidth(mode));
    CGDisplayModeRelease(mode);
  }
  NSSize size = NSMakeSize(MIN(width + 600, 8192 / density), MIN(height + 200, 8192 / density));
  if (!width || (NSEqualSizes(size, current) && density == currentDensity)) return width > 0;
  CGVirtualDisplaySettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
  settings.hiDPI = density > 1;
  settings.modes = @[ [[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:size.width
                                                                                  height:size.height
                                                                             refreshRate:60] ];
  if (![display applySettings:settings]) return NO;
  current = size;
  currentDensity = density;
  return YES;
}

// Displays always touch. Meeting only at a corner keeps the pointer out.
static void arrange(CGDirectDisplayID display) {
  CGFloat right = 0, bottom = 0;
  CGDirectDisplayID others[16];
  uint32_t count = 0;
  CGGetActiveDisplayList(16, others, &count);
  for (uint32_t i = 0; i < count; i++) {
    CGRect bounds = CGDisplayBounds(others[i]);
    if (others[i] == display || CGRectGetMaxX(bounds) < right) continue;
    right = CGRectGetMaxX(bounds);
    bottom = CGRectGetMaxY(bounds);
  }
  if (CGPointEqualToPoint(CGDisplayBounds(display).origin, CGPointMake(right, bottom))) return;
  CGDisplayConfigRef change;
  if (CGBeginDisplayConfiguration(&change) != kCGErrorSuccess) return;
  CGConfigureDisplayOrigin(change, display, right, bottom);
  CGCompleteDisplayConfiguration(change, kCGConfigureForAppOnly);
}

int StageRun(void) {
  struct sockaddr_un path = address();
  char lockPath[sizeof(path.sun_path) + 8];
  snprintf(lockPath, sizeof(lockPath), "%s.lock", path.sun_path);
  int lock = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
  if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB) != 0) return 0;  // Another bridge was faster.

  CGVirtualDisplayDescriptor *descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
  descriptor.queue = dispatch_get_main_queue();
  descriptor.name = @"Wayland Applications";
  descriptor.maxPixelsWide = descriptor.maxPixelsHigh = 8192;
  descriptor.sizeInMillimeters = CGSizeMake(8192 / 2 * 25.4 / 110, 8192 / 2 * 25.4 / 110);
  descriptor.vendorID = 0x7777;
  descriptor.productID = 1;
  descriptor.serialNum = 1;
  CGVirtualDisplay *display =
      [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
  if (!display || !fit(display)) return 1;
  for (int i = 0; i < 100 && !CGDisplayIsActive(display.displayID); i++) usleep(20000);
  arrange(display.displayID);
  // Displays come, go and change their size. macOS also remembers modes for
  // each set of displays, so the arrival of this one can change the others.
  void (^follow)(id) = ^(id change) {
    fit(display);
    arrange(display.displayID);
  };
  [NSNotificationCenter.defaultCenter
      addObserverForName:NSApplicationDidChangeScreenParametersNotification
                  object:nil
                   queue:NSOperationQueue.mainQueue
              usingBlock:follow];
  [NSTimer scheduledTimerWithTimeInterval:1 repeats:NO block:follow];

  unlink(path.sun_path);
  int listener = socket(AF_UNIX, SOCK_STREAM, 0);
  if (bind(listener, (struct sockaddr *)&path, sizeof(path)) != 0 || listen(listener, 16) != 0) return 1;
  NSMutableSet *bridges = [NSMutableSet new];
  dispatch_source_t incoming =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, listener, 0, dispatch_get_main_queue());
  dispatch_source_set_event_handler(incoming, ^{
    int channel = accept(listener, NULL, NULL);
    if (channel < 0) return;
    CGDirectDisplayID identifier = display.displayID;
    write(channel, &identifier, sizeof(identifier));
    dispatch_source_t ended =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, channel, 0, dispatch_get_main_queue());
    [bridges addObject:ended];
    dispatch_source_set_event_handler(ended, ^{
      dispatch_source_cancel(ended);
      close(channel);
      [bridges removeObject:ended];
      if (bridges.count) return;
      unlink(path.sun_path);
      exit(0);
    });
    dispatch_resume(ended);
  });
  dispatch_resume(incoming);
  // macOS clears temporary files that nobody touched for three days.
  [NSTimer scheduledTimerWithTimeInterval:86400 repeats:YES block:^(NSTimer *timer) {
    futimes(lock, NULL);
    utimes(address().sun_path, NULL);
  }];
  signal(SIGPIPE, SIG_IGN);
  NSApplication.sharedApplication.activationPolicy = NSApplicationActivationPolicyProhibited;
  [NSApp run];
  return 0;
}
