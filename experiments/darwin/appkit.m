// Native AppKit view rendered into a Wayland toplevel. All UI and display
// operations run on the main thread. No screen capture for the local view.
#import <Cocoa/Cocoa.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <poll.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>
#include <xkbcommon/xkbcommon.h>
#include "xdg-shell.h"

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_surface *surface;
static struct xdg_wm_base *shell;
static struct xkb_context *xkb;
static struct xkb_state *keys;
static bool running = true, configured, dirty = true;
static int width = 620, height = 420, pendingWidth, pendingHeight;
static NSWindow *window;
static NSTextView *editor;
static NSTextField *heading;
static NSButton *button;
static NSPoint pointer;
static int buffers;
static uint32_t windowID;
static SCContentFilter *filter;
static NSImage *preview;
static bool fetching;
#include "settings.h"

static void releaseBuffer(void *data, struct wl_buffer *buffer) {
    wl_buffer_destroy(buffer);
    --buffers;
}
static const struct wl_buffer_listener bufferEvents = { .release = releaseBuffer };

static void draw(void) {
    if (!configured || !dirty || buffers >= 2) return;
    size_t bytes = (size_t)width * height * 4;
    char path[] = "/tmp/appkit-wayland.XXXXXXXX";
    int fd = mkstemp(path);
    if (fd < 0 || unlink(path) || ftruncate(fd, bytes)) {
        perror("Wayland frame"); exit(1);
    }
    void *pixels = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (pixels == MAP_FAILED) { perror("mmap"); exit(1); }
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef cg = CGBitmapContextCreate(pixels, width, height, 8, width * 4,
        rgb, kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGColorSpaceRelease(rgb);
    if (!cg) exit(1);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithCGContext:cg flipped:NO];
    NSGraphicsContext.currentContext = context;
    [[NSColor colorWithWhite:0.13 alpha:1] setFill];
    NSRectFill(NSMakeRect(0, 0, width, height));
    if (windowID) {
        if (preview) {
            [preview drawInRect:fitted(preview.size, NSMakeSize(width, height))];
        }
    } else {
        [window setContentSize:NSMakeSize(width, height)];
        heading.frame = NSMakeRect(18, height - 40, MAX(1, width - 140), 26);
        button.frame = NSMakeRect(width - 112, height - 43, 98, 32);
        editor.frame = NSMakeRect(10, 10, MAX(1, width - 20), MAX(1, height - 62));
        [window.contentView layoutSubtreeIfNeeded];
        [window.contentView displayRectIgnoringOpacity:window.contentView.bounds inContext:context];
    }
    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(cg);
    munmap(pixels, bytes);
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, (int)bytes);
    close(fd);
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, width, height, width * 4,
                                                        WL_SHM_FORMAT_XRGB8888);
    wl_shm_pool_destroy(pool);
    wl_buffer_add_listener(buffer, &bufferEvents, NULL);
    ++buffers;
    wl_surface_attach(surface, buffer, 0, 0);
    wl_surface_damage(surface, 0, 0, width, height);
    wl_surface_commit(surface);
    dirty = false;
}

static void keymap(void *data, struct wl_keyboard *kb, uint32_t format, int fd, uint32_t size) {
    if (format == WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 && size) {
        char *map = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
        if (map != MAP_FAILED) {
            struct xkb_keymap *km = xkb_keymap_new_from_buffer(xkb, map, size - 1,
                XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS);
            munmap(map, size);
            if (km) {
                xkb_state_unref(keys);
                keys = xkb_state_new(km);
                xkb_keymap_unref(km);
            }
        }
    }
    close(fd);
}
static void modifiers(void *d, struct wl_keyboard *k, uint32_t s, uint32_t down,
                      uint32_t latched, uint32_t locked, uint32_t layout) {
    if (keys) xkb_state_update_mask(keys, down, latched, locked, 0, 0, layout);
}
static void key(void *d, struct wl_keyboard *kb, uint32_t serial, uint32_t time,
                uint32_t code, uint32_t state) {
    if (!keys || state != WL_KEYBOARD_KEY_STATE_PRESSED) return;
    if (settingsMode) { settingsKey(code + 8); return; }
    if (!editor) return;
    char text[64];
    switch (xkb_state_key_get_one_sym(keys, code + 8)) {
        case XKB_KEY_Return: [editor insertNewline:nil]; break;
        case XKB_KEY_BackSpace: [editor deleteBackward:nil]; break;
        case XKB_KEY_Delete: [editor deleteForward:nil]; break;
        case XKB_KEY_Left: [editor moveLeft:nil]; break;
        case XKB_KEY_Right: [editor moveRight:nil]; break;
        case XKB_KEY_Up: [editor moveUp:nil]; break;
        case XKB_KEY_Down: [editor moveDown:nil]; break;
        default:
            if (xkb_state_key_get_utf8(keys, code + 8, text, sizeof(text)) > 0 &&
                (unsigned char)text[0] >= 32) {
                [editor insertText:[NSString stringWithUTF8String:text] replacementRange:editor.selectedRange];
            }
    }
    dirty = true;
}
static void enter(void *d, struct wl_keyboard *kb, uint32_t s, struct wl_surface *sf, struct wl_array *a) { focused = sf == surface; }
static void leave(void *d, struct wl_keyboard *kb, uint32_t s, struct wl_surface *sf) {
    if (pressed) settingsMouse(kCGEventLeftMouseUp, 0, 0);
    focused = pressed = false;
}
static const struct wl_keyboard_listener keyboardEvents = {
    .keymap = keymap, .enter = enter, .leave = leave, .key = key, .modifiers = modifiers
};
static void motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    pointer = NSMakePoint(wl_fixed_to_double(x), height - wl_fixed_to_double(y));
    if (settingsMode && pressed) settingsMouse(kCGEventLeftMouseDragged, 0, 0);
}
static void pointerEnter(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf,
                         wl_fixed_t x, wl_fixed_t y) { motion(d, p, 0, x, y); }
static void pointerLeave(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf) {}
static void axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t a, wl_fixed_t value) {
    if (!settingsMode) return;
    double v = wl_fixed_to_double(value);
    settingsMouse(kCGEventScrollWheel, a == WL_POINTER_AXIS_HORIZONTAL_SCROLL ? v : 0,
                  a == WL_POINTER_AXIS_VERTICAL_SCROLL ? v : 0);
}
static void click(void *d, struct wl_pointer *p, uint32_t s, uint32_t t, uint32_t b, uint32_t state) {
    if (b != 0x110) return;
    if (settingsMode) {
        settingsMouse(state == WL_POINTER_BUTTON_STATE_PRESSED ? kCGEventLeftMouseDown : kCGEventLeftMouseUp, 0, 0);
        return;
    }
    if (!editor || state != WL_POINTER_BUTTON_STATE_PRESSED) return;
    if (NSPointInRect(pointer, button.frame)) {
        [button performClick:nil];
    } else if (NSPointInRect(pointer, editor.frame)) {
        NSPoint at = [editor convertPoint:pointer fromView:window.contentView];
        editor.selectedRange = NSMakeRange([editor characterIndexForInsertionAtPoint:at], 0);
    }
    dirty = true;
}
static const struct wl_pointer_listener pointerEvents = {
    .enter = pointerEnter, .leave = pointerLeave, .motion = motion, .button = click, .axis = axis
};
static void seatCaps(void *data, struct wl_seat *seat, uint32_t caps) {
    static struct wl_keyboard *keyboard;
    static struct wl_pointer *mouse;
    if (!keyboard && (caps & WL_SEAT_CAPABILITY_KEYBOARD)) {
        keyboard = wl_seat_get_keyboard(seat);
        wl_keyboard_add_listener(keyboard, &keyboardEvents, NULL);
    }
    if (!mouse && (caps & WL_SEAT_CAPABILITY_POINTER)) {
        mouse = wl_seat_get_pointer(seat);
        wl_pointer_add_listener(mouse, &pointerEvents, NULL);
    }
}
static const struct wl_seat_listener seatEvents = { .capabilities = seatCaps };
static void ping(void *d, struct xdg_wm_base *wm, uint32_t serial) { xdg_wm_base_pong(wm, serial); }
static const struct xdg_wm_base_listener pings = { .ping = ping };
static void global(void *data, struct wl_registry *registry, uint32_t id, const char *name, uint32_t version) {
    if (!strcmp(name, "wl_compositor")) compositor = wl_registry_bind(registry, id, &wl_compositor_interface, 1);
    if (!strcmp(name, "wl_shm")) shm = wl_registry_bind(registry, id, &wl_shm_interface, 1);
    if (!strcmp(name, "xdg_wm_base")) {
        shell = wl_registry_bind(registry, id, &xdg_wm_base_interface, 1);
        xdg_wm_base_add_listener(shell, &pings, NULL);
    }
    if ((!windowID || settingsMode) && !strcmp(name, "wl_seat")) {
        struct wl_seat *seat = wl_registry_bind(registry, id, &wl_seat_interface, 1);
        wl_seat_add_listener(seat, &seatEvents, NULL);
    }
}
static void removed(void *d, struct wl_registry *r, uint32_t id) {}
static const struct wl_registry_listener registryEvents = { global, removed };
static void configure(void *d, struct xdg_toplevel *top, int32_t w, int32_t h, struct wl_array *states) {
    pendingWidth = w; pendingHeight = h;
}
static void closeTop(void *d, struct xdg_toplevel *top) { running = false; }
static const struct xdg_toplevel_listener topEvents = { .configure = configure, .close = closeTop };
static void ack(void *d, struct xdg_surface *xdg, uint32_t serial) {
    xdg_surface_ack_configure(xdg, serial);
    if (pendingWidth > 0) width = MIN(8192, pendingWidth);
    if (pendingHeight > 0) height = MIN(8192, pendingHeight);
    dirty = configured = true;
}
static const struct xdg_surface_listener xdgEvents = { .configure = ack };

@interface Notes : NSObject
@end
@implementation Notes
- (void)toggleSize:(id)sender {
    BOOL large = editor.font.pointSize < 20;
    editor.font = [NSFont systemFontOfSize:large ? 24 : 17];
    button.title = large ? @"Smaller" : @"Larger";
}
@end

static void buildView(Notes *actions) {
    window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,width,height)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    heading = [NSTextField labelWithString:@"AppKit Notes"];
    heading.font = [NSFont boldSystemFontOfSize:18];
    heading.textColor = NSColor.whiteColor;
    button = [NSButton buttonWithTitle:@"Larger" target:actions action:@selector(toggleSize:)];
    editor = [[NSTextView alloc] initWithFrame:NSMakeRect(10,10,width-20,height-62)];
    editor.richText = NO;
    editor.textContainerInset = NSMakeSize(12, 16);
    editor.font = [NSFont systemFontOfSize:17];
    editor.backgroundColor = [NSColor colorWithWhite:0.97 alpha:1];
    editor.textColor = [NSColor colorWithWhite:0.12 alpha:1];
    editor.verticallyResizable = NO;
    editor.string = @"This is a native NSTextView.\n\n";
    editor.selectedRange = NSMakeRange(editor.string.length, 0);
    [window.contentView addSubview:editor];
    [window.contentView addSubview:heading];
    [window.contentView addSubview:button];
}

// Use a single explicitly selected window. Never fall back to a display.
static bool selectWindow(void) API_AVAILABLE(macos(14.0)) {
    if (!CGPreflightScreenCaptureAccess()) {
        fprintf(stderr, "Window preview needs Screen Recording permission for the launching app.\n");
        return false;
    }
    __block BOOL done = NO;
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *content, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
                CGFloat largest = 0;
                for (SCWindow *candidate in content.windows) {
                    if (settingsMode) {
                        CGRect frame = candidate.frame;
                        CGFloat area = frame.size.width * frame.size.height;
                        if (candidate.owningApplication.processID != settingsApp.processIdentifier ||
                            !candidate.isOnScreen || candidate.windowLayer != 0 ||
                            frame.size.width < 400 || frame.size.height < 300 || area <= largest) continue;
                        largest = area;
                        windowID = candidate.windowID;
                    }
                    if (!windowID) printf("%u\t%s\t%s\n", candidate.windowID,
                        candidate.owningApplication.applicationName.UTF8String ?: "", candidate.title.UTF8String ?: "");
                    if (windowID && candidate.windowID == windowID) {
                        filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:candidate];
                    }
                }
                done = YES;
            });
        }];
    while (!done) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    if (windowID && !filter) fprintf(stderr, "Window is unavailable.\n");
    return (!settingsMode && !windowID) || filter != nil;
}

static void refreshPreview(void) API_AVAILABLE(macos(14.0)) {
    static double next;
    if (!filter || fetching || !configured || buffers >= 2 || NSProcessInfo.processInfo.systemUptime < next) return;
    if (settingsMode) {
        NSRect bounds;
        if (!settingsBounds(&bounds)) { running = false; return; }
    }
    fetching = true;
    next = NSProcessInfo.processInfo.systemUptime + 0.1;
    SCStreamConfiguration *config = [SCStreamConfiguration new];
    config.showsCursor = NO;
    config.ignoreShadowsSingleWindow = YES;
    config.width = MAX(1, MIN(4096, filter.contentRect.size.width));
    config.height = MAX(1, MIN(4096, filter.contentRect.size.height));
    [SCScreenshotManager captureImageWithFilter:filter configuration:config
        completionHandler:^(CGImageRef image, NSError *error) {
            NSImage *frame = image ? [[NSImage alloc] initWithCGImage:image size:NSZeroSize] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                fetching = false;
                if (!frame) {
                    fprintf(stderr, "Capture ended: %s\n", error.localizedDescription.UTF8String ?: "");
                    running = false;
                } else {
                    preview = frame;
                    dirty = true;
                }
            });
        }];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 2 && (!strcmp(argv[1], "--permissions") ||
                          !strcmp(argv[1], "--request-permissions"))) {
            BOOL request = !strcmp(argv[1], "--request-permissions");
            if (request && !CGPreflightScreenCaptureAccess()) {
                fprintf(stderr, "Requesting Screen Recording...\n");
                CGRequestScreenCaptureAccess();
            }
            if (request && !AXIsProcessTrusted()) {
                fprintf(stderr, "Requesting Accessibility...\n");
                AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{
                    (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES
                });
            } else if (request && !CGPreflightPostEventAccess()) {
                CGRequestPostEventAccess();
            }
            BOOL screen = CGPreflightScreenCaptureAccess();
            BOOL access = AXIsProcessTrusted();
            BOOL post = CGPreflightPostEventAccess();
            fprintf(stderr, "Screen Recording=%d Accessibility=%d PostEvent=%d\n", screen, access, post);
            return screen && access && post ? 0 : 1;
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        [NSApp finishLaunching];
        Notes * __attribute__((objc_precise_lifetime)) actions = [Notes new];
        if (argc == 1) {
            buildView(actions);
        } else if (@available(macOS 14.0, *)) {
            if (argc == 2 && !strcmp(argv[1], "--settings")) {
                settingsMode = true;
                if (!openSettings()) return 1;
            } else if (argc == 3 && !strcmp(argv[1], "--window")) {
                char *end;
                unsigned long value = strtoul(argv[2], &end, 10);
                if (*end || !value || value > UINT32_MAX) return 2;
                windowID = (uint32_t)value;
            } else if (argc != 2 || strcmp(argv[1], "--list")) {
                fprintf(stderr, "Usage: wayland-appkit [--list | --window ID | --settings | --permissions | --request-permissions]\n");
                return 2;
            }
            if (settingsMode) {
                NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:6];
                while (!selectWindow()) {
                    if (deadline.timeIntervalSinceNow <= 0) {
                        fprintf(stderr, "No visible System Settings window. Unlock the Mac and open System Settings.\n");
                        return 1;
                    }
                    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
                }
            } else if (!selectWindow()) return 1;
            if (!windowID) return 0;
        } else {
            fprintf(stderr, "Window previews require macOS 14 or later.\n");
            return 1;
        }
        display = wl_display_connect(NULL);
        if (!display) { perror("Wayland connection"); return 1; }
        xkb = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
        struct wl_registry *registry = wl_display_get_registry(display);
        wl_registry_add_listener(registry, &registryEvents, NULL);
        if (wl_display_roundtrip(display) < 0 || !compositor || !shm || !shell) return 1;
        surface = wl_compositor_create_surface(compositor);
        struct xdg_surface *xdg = xdg_wm_base_get_xdg_surface(shell, surface);
        xdg_surface_add_listener(xdg, &xdgEvents, NULL);
        struct xdg_toplevel *top = xdg_surface_get_toplevel(xdg);
        xdg_toplevel_add_listener(top, &topEvents, NULL);
        xdg_toplevel_set_title(top, settingsMode ? "System Settings (Mac bridge)" : windowID ? "Mac window (view only)" : "AppKit Notes (temporary)");
        xdg_toplevel_set_app_id(top, settingsMode ? "io.wawona.settings" : "io.wawona.appkit");
        wl_surface_commit(surface);
        while (running) @autoreleasepool {
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
            if (@available(macOS 14.0, *)) refreshPreview();
            draw();
            struct pollfd fd = { wl_display_get_fd(display), POLLIN, 0 };
            if (wl_display_flush(display) < 0) {
                if (errno != EAGAIN) return 1;
                fd.events |= POLLOUT;
            }
            int n = poll(&fd, 1, windowID ? 15 : 40);
            if (n < 0 && errno != EINTR) return 1;
            if (n > 0 && (fd.revents & (POLLIN | POLLERR | POLLHUP)) &&
                wl_display_dispatch(display) < 0) return 1;
        }
        wl_display_disconnect(display);
        return 0;
    }
}
