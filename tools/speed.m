// Measures how long a screenshot app takes from the hotkey until the screen gets darker. Run the app first, alone, then:
//   clang -fobjc-arc -framework Cocoa -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo tools/speed.m -o build/speed
//   build/speed 10      presses ⌘⇧2, ten times
//   build/speed 10 21   presses ⌘⇧ and the key with code 21, which is 4
// It opens two white windows and rests the pointer on one. The app darkens the other one, and macOS tells when the
// display shows that. Don't touch the Mac meanwhile.
#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <mach/mach_time.h>

enum { AREA = 32, DARKER = 20 };

static double g_pressed; // 0 while nothing is measured.
static double g_dark;    // When the display got darker, or 0.

static double ms(uint64_t ticks) {
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    return (double)ticks * base.numer / base.denom / 1e6;
}

static void wait_ms(double time) { [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:time / 1000]]; }

static void press(CGKeyCode key, CGEventFlags flags) {
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(NULL, key, down);
        CGEventSetFlags(e, flags);
        CGEventPost(kCGHIDEventTap, e);
        CFRelease(e);
    }
}

static NSWindow *white_window(double x) {
    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(x, 500, 300, 200) styleMask:0 backing:NSBackingStoreBuffered defer:NO];
    w.backgroundColor = NSColor.whiteColor;
    [w orderFrontRegardless];
    return w;
}

@interface Watcher : NSObject <SCStreamOutput>
@end
@implementation Watcher
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    (void)stream, (void)type;
    NSDictionary *info = ((__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false)).firstObject;
    CVPixelBufferRef frame = CMSampleBufferGetImageBuffer(sample);
    if (!frame || [info[SCStreamFrameInfoStatus] intValue] != SCFrameStatusComplete) return;
    CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    uint8_t *pixels = CVPixelBufferGetBaseAddress(frame);
    int green = pixels[CVPixelBufferGetBytesPerRow(frame) * AREA / 2 + AREA / 2 * 4 + 1];
    CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    double at = ms([info[SCStreamFrameInfoDisplayTime] unsignedLongLongValue]);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_pressed && !g_dark && at > g_pressed && green < 255 - DARKER) g_dark = at;
    });
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        int runs = argc > 1 ? atoi(argv[1]) : 10;
        CGKeyCode key = argc > 2 ? (CGKeyCode)atoi(argv[2]) : kVK_ANSI_2;
        [NSApplication sharedApplication];
        NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
        NSWindow *rest = white_window(300), *watched = white_window(700);
        double height = CGDisplayBounds(CGMainDisplayID()).size.height;
        CGPoint home = CGEventGetLocation(CGEventCreate(NULL)), on = { NSMidX(rest.frame), height - NSMidY(rest.frame) };

        SCStreamConfiguration *config = [SCStreamConfiguration new];
        config.sourceRect = CGRectMake(NSMidX(watched.frame), height - NSMidY(watched.frame), AREA, AREA);
        config.width = config.height = AREA;
        config.minimumFrameInterval = kCMTimeZero;
        config.pixelFormat = kCVPixelFormatType_32BGRA;
        Watcher *watcher = [Watcher new];
        __block SCStream *stream;
        __block bool started = false;
        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
            if (error) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); exit(1); }
            for (SCDisplay *display in content.displays) {
                if (display.displayID != CGMainDisplayID()) continue;
                stream = [[SCStream alloc] initWithFilter:[[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]] configuration:config delegate:nil];
                [stream addStreamOutput:watcher type:SCStreamOutputTypeScreen sampleHandlerQueue:nil error:nil];
                [stream startCaptureWithCompletionHandler:^(NSError *e) { (void)e; started = true; }];
            }
        }];
        while (!started) wait_ms(10);
        wait_ms(600);

        NSMutableArray<NSNumber *> *times = [NSMutableArray array];
        for (int i = 0; i < runs; i++) {
            CGEventPost(kCGHIDEventTap, CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, on, kCGMouseButtonLeft));
            wait_ms(50);
            g_dark = 0;
            g_pressed = ms(mach_absolute_time());
            press(key, kCGEventFlagMaskCommand | kCGEventFlagMaskShift);
            for (int t = 0; t < 1500 && !g_dark; t += 5) wait_ms(5);
            if (g_dark) {
                [times addObject:@(g_dark - g_pressed)];
                printf("%.0f ms\n", g_dark - g_pressed);
            } else puts("the screen didn't get darker");
            g_pressed = 0;
            wait_ms(150);
            press(kVK_Escape, 0);
            wait_ms(700);
        }
        CGWarpMouseCursorPosition(home);
        if (!times.count) return 1;
        [times sortUsingSelector:@selector(compare:)];
        printf("median %.0f ms\n", times[times.count / 2].doubleValue);
    }
}
