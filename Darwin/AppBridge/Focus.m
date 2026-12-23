#import "Bridge.h"
#import <Carbon/Carbon.h>
#import <dlfcn.h>

// Make a window key without raising it or moving keyboard focus away from the
// compositor. WindowServer delivers these records to the application as if it
// had been activated, so menus, carets and responders behave normally.

typedef CGError (*PostRecord)(ProcessSerialNumber *process, uint8_t *record);

static PostRecord postRecord(void) {
  static PostRecord post;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    void *library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    post = library ? (PostRecord)dlsym(library, "SLPSPostEventRecordTo") : NULL;
  });
  return post;
}

static BOOL processFor(pid_t pid, ProcessSerialNumber *process) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  return GetProcessForPID(pid, process) == noErr;
#pragma clang diagnostic pop
}

static void setActive(ProcessSerialNumber *process, CGWindowID window, uint8_t state) {
  uint8_t record[0xf8] = {[0x04] = 0xf8, [0x08] = 0x0d, [0x8a] = state};
  memcpy(record + 0x3c, &window, sizeof(window));
  postRecord()(process, record);
}

void FocusWindow(pid_t pid, CGWindowID window) {
  ProcessSerialNumber process;
  if (!postRecord() || !processFor(pid, &process)) return;
  setActive(&process, window, 1);
  // A click outside every control makes the window key.
  uint8_t record[0xf8] = {[0x04] = 0xf8, [0x3a] = 0x10};
  memcpy(record + 0x3c, &window, sizeof(window));
  memset(record + 0x20, 0xff, 0x10);
  for (uint8_t type = 1; type <= 2; type++) {
    record[0x08] = type;
    postRecord()(&process, record);
  }
}

void UnfocusWindow(pid_t pid, CGWindowID window) {
  ProcessSerialNumber process;
  if (postRecord() && processFor(pid, &process)) setActive(&process, window, 2);
}

void SetEventWindow(CGEventRef event, CGWindowID window, CGPoint location) {
  // Undocumented fields: the window, the window under the pointer, and the one
  // that will handle the event.
  for (NSNumber *field in @[ @51, @91, @92 ]) CGEventSetIntegerValueField(event, field.intValue, window);
  // Events sent straight to a process skip WindowServer, which would otherwise
  // work out where in the window they happened.
  static void (*setLocation)(CGEventRef, CGPoint);
  static dispatch_once_t once;
  dispatch_once(&once, ^{ setLocation = dlsym(RTLD_DEFAULT, "CGEventSetWindowLocation"); });
  if (setLocation) setLocation(event, location);
}

BOOL Helps(pid_t process, pid_t app) {
  static pid_t (*responsible)(pid_t);
  static dispatch_once_t once;
  dispatch_once(&once, ^{ responsible = dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid"); });
  if (process == app || !responsible || responsible(process) != app) return NO;
  // A terminal also answers for the applications started from it.
  return [NSRunningApplication runningApplicationWithProcessIdentifier:process].activationPolicy !=
         NSApplicationActivationPolicyRegular;
}

// Sheets and child windows name their parent. Menus do not.
CGWindowID ParentWindow(CGWindowID window) {
  static int (*connection)(void);
  static CFTypeRef (*query)(int, CFArrayRef, int), (*windows)(CFTypeRef);
  static bool (*advance)(CFTypeRef);
  static CGWindowID (*parent)(CFTypeRef);
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    void *library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    if (!library) return;
    connection = dlsym(library, "SLSMainConnectionID");
    query = dlsym(library, "SLSWindowQueryWindows");
    windows = dlsym(library, "SLSWindowQueryResultCopyWindows");
    advance = dlsym(library, "SLSWindowIteratorAdvance");
    parent = dlsym(library, "SLSWindowIteratorGetParentID");
  });
  if (!connection || !query || !windows || !advance || !parent) return kCGNullWindowID;
  id result = CFBridgingRelease(query(connection(), (__bridge CFArrayRef) @[ @(window) ], 1));
  id iterator = result ? CFBridgingRelease(windows((__bridge CFTypeRef)result)) : nil;
  if (!iterator || !advance((__bridge CFTypeRef)iterator)) return kCGNullWindowID;
  return parent((__bridge CFTypeRef)iterator);
}
