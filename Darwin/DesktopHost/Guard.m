#import "Guard.h"
#import <poll.h>
#import <spawn.h>

// A desktop that covers the screen must never trap its user. This second process
// outlives the host, ends a host that stops responding, and clears up behind it.
// macOS brings back its menu bar, Dock and shortcuts as soon as the host is gone.

static const int Patience = 10;  // Seconds. Time asleep does not count.

struct message {
  pid_t group;
  char runtime[64];
};

static int channel = -1;

static void beat(struct message message) { (void)!write(channel, &message, sizeof(message)); }

void GuardStart(pid_t group, NSString *runtime) {
  extern char **environ;
  int ends[2];
  if (pipe(ends) != 0) return;
  fcntl(ends[1], F_SETFD, FD_CLOEXEC);
  fcntl(ends[1], F_SETFL, O_NONBLOCK);
  signal(SIGPIPE, SIG_IGN);
  char host[16];
  snprintf(host, sizeof(host), "%d", getpid());
  posix_spawnattr_t attributes;
  posix_spawnattr_init(&attributes);
  posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
  posix_spawn_file_actions_t files;
  posix_spawn_file_actions_init(&files);
  posix_spawn_file_actions_adddup2(&files, ends[0], 0);
  posix_spawn_file_actions_addinherit_np(&files, 2);
  const char *program = NSBundle.mainBundle.executablePath.fileSystemRepresentation;
  pid_t child;
  int failed = posix_spawn(&child, program, &files, &attributes,
                           (char *[]){(char *)program, "--guard", host, NULL}, environ);
  posix_spawn_file_actions_destroy(&files);
  posix_spawnattr_destroy(&attributes);
  close(ends[0]);
  if (failed) {
    close(ends[1]);
    return;
  }
  channel = ends[1];
  struct message message = {.group = group};
  strlcpy(message.runtime, runtime.fileSystemRepresentation, sizeof(message.runtime));
  beat(message);
  // Only the main thread can prove that the desktop still responds.
  [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) { beat(message); }];
}

int GuardRun(pid_t host) {
  // Signals meant for the desktop must not remove its safety net.
  for (int number = SIGHUP; number <= SIGTERM; number++) signal(number, SIG_IGN);
  struct message message = {0};
  struct pollfd input = {.fd = 0, .events = POLLIN};
  for (;;) {
    int ready = poll(&input, 1, Patience * 1000);
    if (ready < 0 && errno == EINTR) continue;
    if (ready <= 0) {
      fputs("{\"error\": \"the desktop stopped responding and was closed\"}\n", stderr);
      kill(host, SIGKILL);
      break;
    }
    struct message next;
    if (read(0, &next, sizeof(next)) != sizeof(next)) break;
    message = next;
  }
  if (message.group > 1 && kill(-message.group, SIGTERM) == 0)
    for (int i = 0; i < 50 && kill(-message.group, 0) == 0; i++) usleep(100000);
  if (message.group > 1) kill(-message.group, SIGKILL);
  if (message.runtime[0]) [NSFileManager.defaultManager removeItemAtPath:@(message.runtime) error:nil];
  return 0;
}
