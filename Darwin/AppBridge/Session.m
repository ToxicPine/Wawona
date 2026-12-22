#import "Bridge.h"
#import <crt_externs.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <spawn.h>
#import <sys/wait.h>

// Runs a whole session, such as a compositor for a remote viewer, on behalf of
// this application. macOS grants permissions to the program responsible for a
// process, and a service manager would make that a shell or an interpreter.

static const char SessionMark[] = "WAWONA_SESSION";
static pid_t child;

BOOL InSession(void) { return getenv(SessionMark) != NULL; }

static void forward(int number) {
  if (child > 0) kill(child, number);
}

NSString *SessionRun(char **arguments) {
  extern char **environ;
  if (!InSession()) {
    setenv(SessionMark, "1", 1);
    int (*disclaim)(posix_spawnattr_t *, int) = dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim");
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETEXEC);
    // Only a failure returns, and leaves the permissions with whoever started this.
    if (disclaim && disclaim(&attributes, 1) == 0)
      posix_spawn(NULL, NSBundle.mainBundle.executablePath.fileSystemRepresentation, NULL, &attributes,
                  *_NSGetArgv(), environ);
    posix_spawnattr_destroy(&attributes);
  }
  // Asking also lists this application in System Settings.
  BOOL control = AXIsProcessTrustedWithOptions(
      (__bridge CFDictionaryRef) @{(__bridge id)kAXTrustedCheckOptionPrompt : @YES});
  BOOL record = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess();
  if (!control || !record)
    return @"On that Mac, open Privacy & Security in System Settings and allow Wawona App Bridge under "
           @"Accessibility and under Screen & System Audio Recording. Then try again.";
  int failed = posix_spawnp(&child, arguments[0], NULL, NULL, arguments, environ);
  if (failed) return [NSString stringWithFormat:@"cannot start %s: %s", arguments[0], strerror(failed)];
  signal(SIGTERM, forward);
  signal(SIGINT, forward);
  signal(SIGHUP, forward);
  int status;
  while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
  exit(WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status));
}
