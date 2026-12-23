#import "Bridge.h"
#import <spawn.h>
#import <sys/file.h>
#import <sys/wait.h>

// Bridges every application that opens a window, however it was started: from a
// link, a document, a login item or the Dock.

// Two compositors must never pull at the same windows, so sessions share these.
NSString *TemporaryPath(NSString *name) {
  char directory[PATH_MAX] = "/tmp/";
  confstr(_CS_DARWIN_USER_TEMP_DIR, directory, sizeof(directory));
  return [@(directory) stringByAppendingString:name];
}

static NSString *lockPath(pid_t app) {
  return TemporaryPath([NSString stringWithFormat:@"wawona-app-%d.lock", app]);
}

// The lock is held until this process ends, and names its session.
Claim ClaimApplication(pid_t app) {
  const char *session = getenv("XDG_RUNTIME_DIR") ?: "";
  int file = open(lockPath(app).fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
  if (file < 0) return ClaimMine;
  if (flock(file, LOCK_EX | LOCK_NB) != 0) {
    char owner[PATH_MAX] = "";
    (void)!pread(file, owner, sizeof(owner) - 1, 0);
    close(file);
    return strcmp(owner, session) == 0 ? ClaimHere : ClaimElsewhere;
  }
  ftruncate(file, 0);
  (void)!pwrite(file, session, strlen(session), 0);
  // macOS clears temporary files that nobody touched for three days.
  [NSTimer scheduledTimerWithTimeInterval:86400 repeats:YES block:^(NSTimer *timer) { futimes(file, NULL); }];
  return ClaimMine;
}

static BOOL claimed(pid_t app) {
  int file = open(lockPath(app).fileSystemRepresentation, O_RDWR | O_CLOEXEC);
  if (file < 0) return NO;
  BOOL free = flock(file, LOCK_SH | LOCK_NB) == 0;
  close(file);
  return !free;
}

static void adopt(pid_t app) {
  extern char **environ;
  const char *program = NSBundle.mainBundle.executablePath.fileSystemRepresentation;
  char number[16];
  snprintf(number, sizeof(number), "%d", app);
  posix_spawnattr_t attributes;
  posix_spawnattr_init(&attributes);
  posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
  posix_spawn_file_actions_t files;
  posix_spawn_file_actions_init(&files);
  for (int file = 0; file < 3; file++) posix_spawn_file_actions_addinherit_np(&files, file);
  pid_t child;
  posix_spawn(&child, program, &files, &attributes, (char *[]){(char *)program, "--pid", number, NULL},
              environ);
  posix_spawn_file_actions_destroy(&files);
  posix_spawnattr_destroy(&attributes);
}

NSString *AdoptRun(void) {
  NSString *error;
  NSApplication.sharedApplication.activationPolicy = NSApplicationActivationPolicyProhibited;
  if (!WaylandConnect(&error)) return error;  // Ends with the session.
  signal(SIGCHLD, SIG_IGN);  // Bridges come and go on their own.
  StageJoin();               // Keep the stage through moments without a bridge.
  // The process whose window the compositor draws in.
  int host = atoi(getenv("WAWONA_HOST_PID") ?: "0");
  // When an application was first seen with a window nobody shows.
  NSMutableDictionary<NSNumber *, NSDate *> *waiting = [NSMutableDictionary new];
  [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
    NSArray<NSDictionary *> *list = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    NSMutableSet<NSNumber *> *visible = [NSMutableSet new];
    for (NSDictionary *info in list)
      if ([info[(__bridge id)kCGWindowLayer] intValue] == 0)
        [visible addObject:info[(__bridge id)kCGWindowOwnerPID]];
    for (NSNumber *gone in waiting.allKeys)
      if (![visible containsObject:gone]) [waiting removeObjectForKey:gone];
    for (NSNumber *each in visible) {
      if (each.intValue == host) continue;
      NSRunningApplication *app =
          [NSRunningApplication runningApplicationWithProcessIdentifier:each.intValue];
      if (app.activationPolicy != NSApplicationActivationPolicyRegular || claimed(each.intValue)) continue;
      // Whoever launched it may be about to bridge it, and knows where it belongs.
      if (!waiting[each]) waiting[each] = [NSDate date];
      if (waiting[each].timeIntervalSinceNow > -1.5) continue;
      waiting[each] = [NSDate dateWithTimeIntervalSinceNow:5];  // Then try again.
      adopt(each.intValue);
    }
  }].tolerance = 0.1;
  [NSApp run];
  return nil;
}
