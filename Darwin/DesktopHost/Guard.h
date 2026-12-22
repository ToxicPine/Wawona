#import <Foundation/Foundation.h>

// Watches this process, and ends the process group and runtime folder with it.
void GuardStart(pid_t group, NSString *runtime);
int GuardRun(pid_t host);
