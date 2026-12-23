#import <AppKit/AppKit.h>
#import "WWNCore.h"

// One Wayland toplevel in one native window. Everything runs on the main thread.
@interface DesktopView : NSView
- (instancetype)initWithCore:(WWNCore *)core window:(uint64_t)window;
- (void)present:(const WWNBuffer *)buffer;
- (void)key:(NSEvent *)event;
- (void)focus:(BOOL)focused;
- (void)showCursor:(NSCursor *)cursor;
- (void)updateOutput;
@end

@interface DesktopWindow : NSWindow <NSWindowDelegate>
@property(readonly) DesktopView *desktop;
- (instancetype)initWithCore:(WWNCore *)core
                      window:(uint64_t)window
                        size:(NSSize)size
                  fullscreen:(BOOL)fullscreen;
- (void)screensChanged;
@end

NSCursor *DesktopCursor(uint32_t shape);
void DesktopApplyKeyboardLayout(void);
extern BOOL DesktopPCModifiers;
