#import <AppKit/AppKit.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <wayland-client.h>

// One macOS application shown as Wayland windows. The connection, the window
// table and all input live on the main thread. Accessibility calls block on
// the application, so they run on their own queue.

@class MacWindow;

typedef NS_ENUM(NSInteger, WindowKind) {
  WindowKindTopLevel,  // Tiled, or floating when it has a parent.
  WindowKindPopup,     // Popovers and tooltips.
  WindowKindMenu,      // Dismissed as soon as anything else has focus.
};

@protocol SurfaceOwner <NSObject>
- (void)surfaceConfigured:(NSSize)size activated:(BOOL)activated;
- (void)surfaceClosed;
@end

// A mapped Wayland surface that shows IOSurface frames.
@interface Surface : NSObject
@property(weak) id<SurfaceOwner> owner;
@property(readonly) struct wl_surface *handle;
@property(readonly) struct xdg_surface *role;
@property(readonly) struct xdg_toplevel *toplevel;
@property(readonly) BOOL configured;
- (instancetype)initTopLevel:(NSString *)title
                       appID:(NSString *)appID
                      parent:(Surface *)parent;
- (instancetype)initPopup:(NSRect)rect parent:(Surface *)parent;
- (void)setTitle:(NSString *)title;
// Ask for focus. The compositor may only mark the window instead.
- (void)activate;
- (void)setMinimum:(NSSize)minimum maximum:(NSSize)maximum;
- (void)show:(IOSurfaceRef)frame size:(NSSize)size;
- (void)destroy;
@end

@protocol InputTarget <NSObject>
- (void)pointerMoved:(NSPoint)point;
- (void)pointerButton:(uint32_t)button pressed:(BOOL)pressed;
- (void)pointerLeft;
- (void)scroll:(NSPoint)delta discrete:(BOOL)discrete finished:(BOOL)finished;
- (void)keyboardEntered;
- (void)keyboardLeft;
- (void)key:(uint16_t)key pressed:(BOOL)pressed repeated:(BOOL)repeated;
- (void)flags:(CGEventFlags)flags;
@end

BOOL WaylandConnect(NSString **error);
void WaylandFlush(void);
void WaylandRegister(Surface *surface, id<InputTarget> target);
CGEventFlags WaylandModifiers(void);

// Frames of one window, delivered on the main thread as it changes. Hold a frame
// with IOSurfaceIncrementUseCount to keep it past the handler.
@interface Capture : NSObject
- (instancetype)initWithWindow:(CGWindowID)window
                          size:(NSSize)size
                       handler:(void (^)(IOSurfaceRef frame))handler;
- (void)resize:(NSSize)size;
- (void)stop;
@end

// A window that a helper process draws inside one of the application's, such as
// a save panel. WindowServer never shows it, but it takes the input.
@interface HostedWindow : NSObject
@property CGWindowID identifier;
@property pid_t process;
@property NSRect bounds;
@end

// A window of the application and its counterpart in the compositor.
@interface MacWindow : NSObject <SurfaceOwner, InputTarget>
@property(readonly) CGWindowID identifier;
@property(readonly) WindowKind kind;
@property(readonly) Surface *surface;
@property(readonly, weak) MacWindow *parent;
@property NSRect bounds;  // Global, top-left origin, in points.
@property(copy) NSString *title;
@property HostedWindow *hosted;
@property(readonly) BOOL focused;
- (instancetype)initWithID:(CGWindowID)identifier
                      kind:(WindowKind)kind
                    bounds:(NSRect)bounds
                     title:(NSString *)title
                   element:(id)element
                    parent:(MacWindow *)parent
                   process:(pid_t)process
                       app:(NSRunningApplication *)app;
- (void)dismiss;
// Return to the stage at the size the compositor asked for.
- (void)settle;
// The toplevel that most recently received input.
+ (MacWindow *)latest;
- (void)moved:(NSRect)bounds;
- (void)close;
@end

// In a directory that every session of this user shares.
NSString *TemporaryPath(NSString *name);

// A shared off-screen display for the real windows.
void StageJoin(void);
BOOL StagePlace(CGWindowID window, NSPoint *origin);
int StageRun(void);

// Bridges every application with a window until the session ends. Returns only
// on failure.
NSString *AdoptRun(void);
// One process shows an application, among all sessions of this user.
typedef NS_ENUM(NSInteger, Claim) { ClaimMine, ClaimHere, ClaimElsewhere };
Claim ClaimApplication(pid_t app);

// Runs a command that this application answers for. Returns only on failure.
NSString *SessionRun(char **arguments);
// Whether this process belongs to such a session.
BOOL InSession(void);

// Shares the clipboard until the session ends. Returns only on failure.
NSString *ClipboardRun(void);

extern dispatch_queue_t AccessibilityQueue;
void DismissMenus(void);
// Give a window a new surface if it outlived the one the compositor closed.
void ShowAgain(MacWindow *window);
// Look again for new or changed windows, soon and for a little while after.
void WindowsMayChange(void);

@interface MenuServer : NSObject
- (instancetype)initWithApplication:(id)element path:(NSString *)path;
- (void)refresh;
- (void)remove;
@end

// Private, long-stable interfaces. Weakly used: each has a degraded fallback.
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *identifier);
void FocusWindow(pid_t pid, CGWindowID window);
void UnfocusWindow(pid_t pid, CGWindowID window);
CGWindowID ParentWindow(CGWindowID window);
// Whether a process is a helper that works for an application.
BOOL Helps(pid_t process, pid_t app);
void SetEventWindow(CGEventRef event, CGWindowID window, CGPoint location);
