// Measures how long clot takes from the hotkey to the frozen screen. Run clot first, then:
//   clang -fobjc-arc -framework Cocoa tools/speed.m -o build/speed && build/speed 10
// It presses the hotkey, waits for clot's window to be on the screen, and closes it with Escape.
#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>

static double now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }

static void press(CGKeyCode key, CGEventFlags flags) {
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(NULL, key, down);
        CGEventSetFlags(e, flags);
        CGEventPost(kCGHIDEventTap, e);
        CFRelease(e);
    }
}

static bool shown(void) {
    NSArray *all = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    for (NSDictionary *w in all)
        if ([w[(id)kCGWindowOwnerName] isEqual:@"clot"] && [w[(id)kCGWindowLayer] intValue] == NSScreenSaverWindowLevel) return true;
    return false;
}

static bool wait_for(bool want, double limit) {
    for (double t = now(); now() - t < limit; usleep(500)) if (shown() == want) return true;
    return false;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        int runs = argc > 1 ? atoi(argv[1]) : 10;
        NSMutableArray<NSNumber *> *times = [NSMutableArray array];
        // This tool's own first call and first event are slow, which isn't clot's time. The event moves the pointer nowhere.
        shown();
        CGEventRef here = CGEventCreate(NULL);
        CGEventPost(kCGHIDEventTap, CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, CGEventGetLocation(here), kCGMouseButtonLeft));
        usleep(100000);
        for (int i = 0; i < runs; i++) {
            double t = now();
            press(kVK_ANSI_2, kCGEventFlagMaskCommand | kCGEventFlagMaskShift);
            if (!wait_for(true, 3000)) { fprintf(stderr, "clot's window never came up\n"); return 1; }
            [times addObject:@(now() - t)];
            usleep(150000);
            press(kVK_Escape, 0);
            if (!wait_for(false, 3000)) { fprintf(stderr, "clot's window didn't close\n"); return 1; }
            usleep(400000);
        }
        for (NSNumber *n in times) printf("%.0f ", n.doubleValue);
        [times sortUsingSelector:@selector(compare:)];
        printf("\nmedian %.0f ms, worst %.0f ms\n", times[times.count / 2].doubleValue, times.lastObject.doubleValue);
    }
}
