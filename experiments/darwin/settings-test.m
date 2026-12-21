// Geometry and permission-independent tests. No application, display server,
// screen capture or event posting is required.
#define main client_main
#include "appkit.m"
#undef main
#include <assert.h>

int main(void) {
    @autoreleasepool {
        NSRect bounds = NSMakeRect(-720, 31, 720, 540);
        NSRect fit = fitted(bounds.size, NSMakeSize(400, 600));
        assert(NSEqualRects(fit, NSMakeRect(0, 150, 400, 300)));
        NSPoint position;
        assert(project(fit, bounds, NSMakePoint(200, 300), &position));
        assert(NSEqualPoints(position, NSMakePoint(-360, 301)));
        assert(!project(fit, bounds, NSMakePoint(200, 120), &position));
        assert(!project(fit, bounds, NSMakePoint(200, 470), &position));
        fit = fitted(bounds.size, NSMakeSize(1200, 540));
        assert(NSEqualRects(fit, NSMakeRect(240, 0, 720, 540)));
        assert(project(fit, bounds, NSMakePoint(241, 1), &position));
        assert(NSEqualPoints(position, NSMakePoint(-719, 32)));
        assert(!project(fit, bounds, NSMakePoint(960, 40), &position));
        assert(!project(NSZeroRect, bounds, NSZeroPoint, &position));
        assert(!settingsBounds(&bounds));
        assert(!settingsMode && !focused && !pressed);
    }
}
