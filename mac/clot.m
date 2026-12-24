// The macOS half of clot: the menu bar item, the hotkey, the capture and the clipboard's picture. It draws nothing.
// Everything here runs on the main thread, except the capture's completion, which hops back to it.
#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <fcntl.h>
#include <unistd.h>

// Matches Shot in mac.blood. The frame is in points from the bottom left of the main screen.
typedef struct {
    float x, y, w, h;
    float at_x, at_y; // The pointer, from the top left of the screen.
    uint32_t px_w, px_h;
} ClotShot;

enum { MAX_WINDOWS = 256, STRIPS = 8 };

static int g_pipe[2] = { -1, -1 };
static NSStatusItem *g_item;
static NSObject *g_target;
static CGColorSpaceRef g_srgb;

static bool g_busy; // From the hotkey until clot_release(), so that clot never captures itself.
static bool g_ready;
static CGImageRef g_image;
static ClotShot g_shot;
static float g_windows[MAX_WINDOWS * 4];
static size_t g_window_count;

// The windows on the screen at `frame`, front to back, in points from its top left.
static void list_windows(CGRect frame) {
    g_window_count = 0;
    NSArray *all = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *window in all) {
        CGRect r;
        // Layer 0 holds normal windows. The menu bar, the Dock and overlays are on others.
        if ([window[(id)kCGWindowLayer] intValue] != 0 || [window[(id)kCGWindowAlpha] doubleValue] <= 0) continue;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(id)kCGWindowBounds], &r)) continue;
        r = CGRectIntersection(r, frame);
        if (CGRectIsEmpty(r) || r.size.width < 40 || r.size.height < 40) continue;
        float *out = &g_windows[g_window_count * 4];
        out[0] = (float)(r.origin.x - frame.origin.x), out[1] = (float)(r.origin.y - frame.origin.y);
        out[2] = (float)r.size.width, out[3] = (float)r.size.height;
        if (++g_window_count == MAX_WINDOWS) break;
    }
}

// Captures the screen the pointer is on.
static void capture(void) {
    if (g_busy) return;
    if (!CGPreflightScreenCaptureAccess()) {
        CGRequestScreenCaptureAccess(); // Shows macOS's own dialog, which leads to System Settings.
        return;
    }
    NSScreen *screen = NSScreen.mainScreen;
    NSPoint at = NSEvent.mouseLocation;
    for (NSScreen *s in NSScreen.screens) if (NSMouseInRect(at, s.frame, NO)) screen = s;
    if (!screen) return;
    g_busy = true;
    NSRect f = screen.frame;
    CGRect frame = CGDisplayBounds(screen.CGDirectDisplayID);
    list_windows(frame);
    [SCScreenshotManager captureImageInRect:frame completionHandler:^(CGImageRef image, NSError *error) {
        if (!image) NSLog(@"clot: the capture failed: %@", error);
        CGImageRetain(image);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!image) { g_busy = false; return; }
            CGImageRelease(g_image);
            g_image = image;
            g_shot = (ClotShot){ (float)f.origin.x, (float)f.origin.y, (float)f.size.width, (float)f.size.height,
                                 (float)(at.x - f.origin.x), (float)(NSMaxY(f) - at.y),
                                 (uint32_t)CGImageGetWidth(image), (uint32_t)CGImageGetHeight(image) };
            g_ready = true;
            (void)!write(g_pipe[1], "", 1);
        });
    }];
}

// Returns 1 and fills `out` when a new capture is ready.
uint32_t clot_take(ClotShot *out) {
    char sink[16];
    while (read(g_pipe[0], sink, sizeof sink) > 0) {}
    if (!g_ready) return 0;
    g_ready = false;
    *out = g_shot;
    return 1;
}

// Writes the capture as rows of BGRA8 in sRGB. The strips are converted side by side, since this is most of the wait.
uint32_t clot_pixels(uint8_t *out, size_t n) {
    size_t w = g_shot.px_w, h = g_shot.px_h;
    if (!g_image || n != w * h * 4) return 0;
    CGImageRef image = g_image;
    __block _Atomic uint32_t done = 0;
    dispatch_apply(STRIPS, DISPATCH_APPLY_AUTO, ^(size_t i) {
        size_t top = h * i / STRIPS, rows = h * (i + 1) / STRIPS - top;
        CGContextRef ctx = CGBitmapContextCreate(out + top * w * 4, w, rows, 8, w * 4, g_srgb,
                                                 (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        if (!ctx) return;
        CGContextSetBlendMode(ctx, kCGBlendModeCopy);
        CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
        // A context's origin is its bottom left.
        CGContextDrawImage(ctx, CGRectMake(0, -(CGFloat)(h - top - rows), w, h), image);
        CGContextRelease(ctx);
        done++;
    });
    CGImageRelease(g_image);
    g_image = NULL;
    return done == STRIPS;
}

// Copies up to n / 4 windows and returns how many.
size_t clot_windows(float *out, size_t n) {
    size_t count = MIN(g_window_count, n / 4);
    memcpy(out, g_windows, count * 4 * sizeof(float));
    return count;
}

// Lets the hotkey work again.
void clot_release(void) { g_busy = false; }

uint32_t clot_copy_png(const uint8_t *png, size_t n) {
    NSPasteboard *board = NSPasteboard.generalPasteboard;
    [board clearContents];
    return [board setData:[NSData dataWithBytes:png length:n] forType:NSPasteboardTypePNG];
}

void clot_reveal(const uint8_t *path, size_t n) {
    NSString *file = [[NSString alloc] initWithBytes:path length:n encoding:NSUTF8StringEncoding];
    if (file) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[ [NSURL fileURLWithPath:file] ]];
}

// Writes the local time as 20261224-163305 and returns its length.
size_t clot_stamp(uint8_t *out, size_t n) {
    time_t now = time(NULL);
    struct tm local;
    return localtime_r(&now, &local) ? strftime((char *)out, n, "%Y%m%d-%H%M%S", &local) : 0;
}

// ---- Menu bar and hotkey ----

// The ui package asks for a Dock icon while it starts. A menu bar app never has one.
@interface ClotApplication : NSApplication
@end
@implementation ClotApplication
- (BOOL)setActivationPolicy:(NSApplicationActivationPolicy)policy {
    (void)policy;
    return [super setActivationPolicy:NSApplicationActivationPolicyAccessory];
}
@end

@interface ClotTarget : NSObject
@end
@implementation ClotTarget
- (void)launched:(NSNotification *)n {
    (void)n;
    // macOS loads its text input when an app first takes the keyboard. That is slow, so it doesn't wait for the hotkey.
    static NSTextView *text;
    static NSTextInputContext *input;
    text = [[NSTextView alloc] initWithFrame:NSZeroRect];
    input = [[NSTextInputContext alloc] initWithClient:text];
    [input activate];
    [input deactivate];
    // The ui package answers macOS's quit request by closing the window, which would stop a logout.
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:self andSelector:@selector(quit) forEventClass:kCoreEventClass andEventID:kAEQuitApplication];
}
- (void)quit { exit(0); }
// The menu is still fading out, and would be in the picture.
- (void)capture { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ capture(); }); }
@end

static OSStatus on_hotkey(EventHandlerCallRef next, EventRef event, void *context) {
    (void)context;
    EventHotKeyID id;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof id, NULL, &id) != noErr || id.signature != 'clot')
        return CallNextEventHandler(next, event);
    capture();
    return noErr;
}

// Call once, on the main thread, before any ui window opens. Returns the descriptor to watch.
int32_t clot_start(void) {
    if (pipe(g_pipe) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        fcntl(g_pipe[i], F_SETFL, O_NONBLOCK);
        fcntl(g_pipe[i], F_SETFD, FD_CLOEXEC);
    }
    g_srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);

    [ClotApplication sharedApplication];
    ClotTarget *target = [[ClotTarget alloc] init];
    g_target = target;
    g_item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    g_item.button.image = [NSImage imageWithSystemSymbolName:@"drop.fill" accessibilityDescription:@"clot"];
    NSMenu *menu = [[NSMenu alloc] init];
    NSMenuItem *shoot = [menu addItemWithTitle:@"Take a Screenshot" action:@selector(capture) keyEquivalent:@"2"];
    shoot.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    shoot.target = target;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Quit clot" action:@selector(quit) keyEquivalent:@""].target = target;
    g_item.menu = menu;

    EventTypeSpec pressed = { kEventClassKeyboard, kEventHotKeyPressed };
    InstallApplicationEventHandler(on_hotkey, 1, &pressed, NULL, NULL);
    EventHotKeyRef ref;
    if (RegisterEventHotKey(kVK_ANSI_2, cmdKey | shiftKey, (EventHotKeyID){ 'clot', 1 }, GetApplicationEventTarget(), 0, &ref) != noErr)
        NSLog(@"clot: another app has taken the hotkey");

    // Not earlier: AppKit sets its own handler while the app launches.
    [NSNotificationCenter.defaultCenter addObserver:target selector:@selector(launched:) name:NSApplicationDidFinishLaunchingNotification object:nil];
    // The first capture of a process takes 40 ms longer, so it is one nobody waits for.
    if (CGPreflightScreenCaptureAccess())
        [SCScreenshotManager captureImageInRect:CGRectMake(0, 0, 8, 8) completionHandler:^(CGImageRef image, NSError *error) { (void)image, (void)error; }];
    return g_pipe[0];
}
