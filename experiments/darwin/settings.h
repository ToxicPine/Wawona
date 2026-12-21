// Interactive proxy for the Apple-signed System Settings application only.
// Never post a global event. Keep the original window identity across frames.
#import <ApplicationServices/ApplicationServices.h>

static NSRunningApplication *settingsApp;
static NSString *const settingsPath = @"/System/Applications/System Settings.app";
static bool settingsMode, focused, pressed;

static NSRect fitted(NSSize size, NSSize tile) {
    if (size.width <= 0 || size.height <= 0) return NSZeroRect;
    CGFloat scale = MIN(tile.width / size.width, tile.height / size.height);
    size.width *= scale;
    size.height *= scale;
    return NSMakeRect((tile.width - size.width)/2, (tile.height - size.height)/2,
                      size.width, size.height);
}

// Both Wayland and Quartz screen coordinates use the top left. AppKit's
// drawing rectangle is vertically centered, so both origins give this inset.
static bool project(NSRect fit, NSRect source, NSPoint point, NSPoint *target) {
    if (NSIsEmptyRect(fit) || NSIsEmptyRect(source) || !NSPointInRect(point, fit)) return false;
    target->x = source.origin.x + (point.x - fit.origin.x) * source.size.width / fit.size.width;
    target->y = source.origin.y + (point.y - fit.origin.y) * source.size.height / fit.size.height;
    return true;
}

static bool settingsBounds(NSRect *rect) {
    if (!settingsApp || settingsApp.terminated || !windowID) return false;
    NSArray *items = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionIncludingWindow, windowID));
    NSDictionary *info = items.firstObject;
    if (!info || [info[(id)kCGWindowOwnerPID] intValue] != settingsApp.processIdentifier ||
        [info[(id)kCGWindowNumber] unsignedIntValue] != windowID ||
        ![info[(id)kCGWindowIsOnscreen] boolValue]) return false;
    return CGRectMakeWithDictionaryRepresentation(
        (__bridge CFDictionaryRef)info[(id)kCGWindowBounds], rect);
}

static bool openSettings(void) {
    if (!CGPreflightScreenCaptureAccess() || !AXIsProcessTrusted() || !CGPreflightPostEventAccess()) {
        fprintf(stderr, "System Settings bridge needs Screen Recording and Accessibility for the launching app. No permission was requested.\n");
        return false;
    }
    __block BOOL done = NO;
    NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
    config.activates = NO;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:[NSURL fileURLWithPath:settingsPath]
        configuration:config completionHandler:^(NSRunningApplication *app, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
                if ([app.bundleIdentifier isEqualToString:@"com.apple.systempreferences"] &&
                    [app.bundleURL.path isEqualToString:settingsPath]) settingsApp = app;
                done = YES;
            });
        }];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!done && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    return settingsApp != nil;
}

static void postSettings(CGEventRef event) {
    if (!event) return;
    if (!settingsApp.terminated && CGPreflightPostEventAccess())
        CGEventPostToPid(settingsApp.processIdentifier, event);
    CFRelease(event);
}

// Only forward pointer actions in the fitted image. A release outside the
// image ends a drag at its last valid position.
static void settingsMouse(CGEventType type, double dx, double dy) {
    static CGPoint last;
    NSRect bounds;
    if (!preview || !focused || !settingsBounds(&bounds)) return;
    NSRect fit = fitted(preview.size, NSMakeSize(width, height));
    CGPoint position;
    if (!project(fit, bounds, NSMakePoint(pointer.x, height - pointer.y), &position)) {
        if (type != kCGEventLeftMouseUp || !pressed) return;
        position = last;
    }
    if (type == kCGEventLeftMouseUp && !pressed) return;
    if (type == kCGEventLeftMouseDown) pressed = true;
    if (type == kCGEventLeftMouseUp) pressed = false;
    last = position;
    CGEventRef event;
    if (type == kCGEventScrollWheel) {
        event = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2,
                                              (int32_t)-dy, (int32_t)-dx);
        if (event) CGEventSetLocation(event, position);
    } else {
        event = CGEventCreateMouseEvent(NULL, type, position, kCGMouseButtonLeft);
        if (event) {
            CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, windowID);
            CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, windowID);
            CGEventSetIntegerValueField(event, kCGMouseEventClickState, 1);
        }
    }
    postSettings(event);
}

// Support text entry and navigation. Avoid global shortcuts and system keys.
static void settingsKey(xkb_keycode_t code) {
    NSRect bounds;
    if (!preview || !focused || !settingsBounds(&bounds)) return;
    if (xkb_state_mod_name_is_active(keys, XKB_MOD_NAME_CTRL, XKB_STATE_MODS_EFFECTIVE) > 0 ||
        xkb_state_mod_name_is_active(keys, XKB_MOD_NAME_LOGO, XKB_STATE_MODS_EFFECTIVE) > 0) return;
    CGKeyCode keyCode;
    UniChar chars[8];
    NSUInteger n = 0;
    switch (xkb_state_key_get_one_sym(keys, code)) {
        case XKB_KEY_Return: keyCode = 36; break;
        case XKB_KEY_Tab: keyCode = 48; break;
        case XKB_KEY_BackSpace: keyCode = 51; break;
        case XKB_KEY_Escape: keyCode = 53; break;
        case XKB_KEY_Delete: keyCode = 117; break;
        case XKB_KEY_Left: keyCode = 123; break;
        case XKB_KEY_Right: keyCode = 124; break;
        case XKB_KEY_Down: keyCode = 125; break;
        case XKB_KEY_Up: keyCode = 126; break;
        default: {
            char text[32];
            int bytes = xkb_state_key_get_utf8(keys, code, text, sizeof(text));
            if (bytes <= 0 || bytes >= (int)sizeof(text) || (unsigned char)text[0] < 32) return;
            NSString *string = [NSString stringWithUTF8String:text];
            n = string.length;
            if (!n || n > 8) return;
            [string getCharacters:chars range:NSMakeRange(0, n)];
            keyCode = 0;
        }
    }
    for (int down = 1; down >= 0; --down) {
        CGEventRef event = CGEventCreateKeyboardEvent(NULL, keyCode, down);
        if (event && n) CGEventKeyboardSetUnicodeString(event, n, chars);
        postSettings(event);
    }
}
