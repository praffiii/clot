// The macOS half of clot: the menu bar item, the hotkey, the capture and the clipboard's picture. It also
// shows the frozen screen, since macOS can put its own capture on the screen without converting or copying it.
// Everything here runs on the main thread, except the capture's completion, which hops back to it.
#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

// Matches Shot in mac.blood. The frame is in points from the bottom left of the main screen.
typedef struct {
    float x, y, w, h;
    float at_x, at_y; // The pointer, from the top left of the screen.
    uint32_t px_w, px_h;
} ClotShot;

enum { MAX_WINDOWS = 256, STRIPS = 8, LEVEL = NSScreenSaverWindowLevel };

static int g_pipe[2] = { -1, -1 };
static NSStatusItem *g_item;
static NSObject *g_target;
static CGColorSpaceRef g_srgb;

static bool g_busy; // From the hotkey until clot_release(), so that clot never captures itself.
static bool g_ready;
static CGImageRef g_image;
static bool g_leaks; // macOS doesn't release the captures it hands over. Seen on macOS 27.0.1.
static ClotShot g_shot;
static float g_windows[MAX_WINDOWS * 4];
static size_t g_window_count;

static NSPanel *g_frozen; // Shows the capture, below the window that Blood draws in.
static CALayer *g_picture;
static CALayer *g_shades[4];

void clot_release(void);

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

static void make_frozen(void) {
    g_frozen = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 1, 1) styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                            backing:NSBackingStoreBuffered defer:NO];
    g_frozen.level = LEVEL - 1;
    g_frozen.opaque = NO;
    g_frozen.backgroundColor = NSColor.clearColor;
    g_frozen.hasShadow = NO;
    g_frozen.hidesOnDeactivate = NO;
    g_frozen.animationBehavior = NSWindowAnimationBehaviorNone;
    g_frozen.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorFullScreenAuxiliary;
    g_frozen.contentView.wantsLayer = YES;
    g_picture = [CALayer layer];
    [g_frozen.contentView.layer addSublayer:g_picture];
    for (int i = 0; i < 4; i++) {
        g_shades[i] = [CALayer layer];
        g_shades[i].backgroundColor = [NSColor colorWithSRGBRed:0 green:0 blue:0 alpha:0.45].CGColor;
        [g_frozen.contentView.layer addSublayer:g_shades[i]];
    }
}

// Darkens the frozen screen except for this area, in points from the top left.
void clot_light(float x, float y, float w, float h) {
    CGFloat all_w = g_shot.w, all_h = g_shot.h, bottom = all_h - y - h;
    CGRect sides[4] = { { { 0, bottom + h }, { all_w, y } }, { { 0, 0 }, { all_w, bottom } },
                        { { 0, bottom }, { x, h } }, { { x + w, bottom }, { all_w - x - w, h } } };
    [CATransaction begin];
    CATransaction.disableActions = YES;
    for (int i = 0; i < 4; i++) g_shades[i].frame = sides[i];
    [CATransaction commit];
}

// Lights the window under the pointer, or the whole screen, as State.target does.
static void light_target(void) {
    for (size_t i = 0; i < g_window_count; i++) {
        float *r = &g_windows[i * 4];
        if (g_shot.at_x < r[0] || g_shot.at_x >= r[0] + r[2] || g_shot.at_y < r[1] || g_shot.at_y >= r[1] + r[3]) continue;
        clot_light(r[0], r[1], r[2], r[3]);
        return;
    }
    clot_light(0, 0, g_shot.w, g_shot.h);
}

static void show_picture(CGImageRef image) {
    [CATransaction begin];
    CATransaction.disableActions = YES;
    g_picture.frame = g_frozen.contentView.bounds;
    g_picture.contents = (__bridge id)image;
    for (int i = 0; i < 4; i++) g_shades[i].hidden = !image;
    [CATransaction commit];
}

// Replaces the last drawing, which is as large as the screen. macOS keeps what a window shows after it closes, and only
// takes a new picture while the window is open.
static void empty(CAMetalLayer *layer) {
    layer.drawableSize = CGSizeMake(1, 1); // Blood sets it again when the window changes size,
    layer.presentsWithTransaction = NO;    // and this for every frame.
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable) return;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    id<MTLCommandBuffer> work = [[layer.device newCommandQueue] commandBuffer];
    [[work renderCommandEncoderWithDescriptor:pass] endEncoding];
    dispatch_semaphore_t shown = dispatch_semaphore_create(0);
    [drawable addPresentedHandler:^(id<MTLDrawable> d) { (void)d; dispatch_semaphore_signal(shown); }];
    [work presentDrawable:drawable];
    [work commit];
    [CATransaction flush];
    dispatch_semaphore_wait(shown, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC)); // Usually one refresh.
}

// Blood's window is made for its own background: it has a dark view that would hide the frozen screen, and a shadow
// that would follow every shape.
static void prepare_drawing(bool open) {
    for (NSWindow *window in NSApp.windows) {
        for (NSView *view in window == g_frozen ? @[] : window.contentView.subviews) {
            if (![view.layer isKindOfClass:CAMetalLayer.class]) { view.hidden = YES; continue; }
            window.hasShadow = NO;
            CAMetalLayer *layer = (CAMetalLayer *)view.layer;
            // Each is as large as the screen, so two will do. Closing needs a third, or Blood waits a second for it.
            layer.maximumDrawableCount = open ? 2 : 3;
            if (!open) empty(layer);
        }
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
    [SCScreenshotManager captureImageInRect:frame completionHandler:^(CGImageRef image, NSError *error) {
        if (!image) NSLog(@"clot: the capture failed: %@", error);
        CGImageRetain(image);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!image) { clot_release(); return; }
            g_image = image;
            g_shot = (ClotShot){ (float)f.origin.x, (float)f.origin.y, (float)f.size.width, (float)f.size.height,
                                 (float)(at.x - f.origin.x), (float)(NSMaxY(f) - at.y),
                                 (uint32_t)CGImageGetWidth(image), (uint32_t)CGImageGetHeight(image) };
            light_target();
            show_picture(image);
            [CATransaction flush];
            g_ready = true;
            (void)!write(g_pipe[1], "", 1);
        });
    }];
    // While macOS captures. The empty window is transparent, so it can't be in the picture, and it doesn't take the
    // keyboard, so open menus stay open.
    if (!NSEqualRects(g_frozen.frame, f)) [g_frozen setFrame:f display:NO];
    [g_frozen orderFrontRegardless];
    list_windows(frame);
    prepare_drawing(true);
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
    return done == STRIPS;
}

// Copies up to n / 4 windows and returns how many.
size_t clot_windows(float *out, size_t n) {
    size_t count = MIN(g_window_count, n / 4);
    memcpy(out, g_windows, count * 4 * sizeof(float));
    return count;
}

// Drops the capture and lets the hotkey work again.
void clot_release(void) {
    [g_frozen orderOut:nil];
    show_picture(NULL);
    CGImageRelease(g_image);
    if (g_leaks) CGImageRelease(g_image);
    g_image = NULL;
    g_busy = false;
    prepare_drawing(false);
}

// Gives the memory of a buffer that nobody reads again back to macOS. Freeing alone keeps large buffers for later.
void clot_forget(uint8_t *buffer, size_t n) {
    uintptr_t page = (uintptr_t)getpagesize(), start = ((uintptr_t)buffer + page - 1) & ~(page - 1), end = ((uintptr_t)buffer + n) & ~(page - 1);
    if (start < end) madvise((void *)start, end - start, MADV_FREE_REUSABLE);
}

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
    make_frozen();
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
        [SCScreenshotManager captureImageInRect:CGRectMake(0, 0, 8, 8) completionHandler:^(CGImageRef image, NSError *error) {
            (void)error;
            CGImageRetain(image);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                if (!image) return;
                // By now this reference should be the only one.
                g_leaks = CFGetRetainCount(image) > 1;
                CGImageRelease(image);
                if (g_leaks) CGImageRelease(image);
            });
        }];
    return g_pipe[0];
}
