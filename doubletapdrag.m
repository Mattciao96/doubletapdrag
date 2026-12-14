// DoubleTapDrag: Windows-style tap-and-drag for Mac trackpads.
//
// Gesture: tap once, then put the finger back down and move.
//   * the left button goes down the moment the finger starts moving
//     (or after a short hold without moving)
//   * the button comes up the instant the finger leaves the trackpad:
//     no drag lock, no grace period to re-touch
//   * a plain double tap is left to macOS, so it stays a normal double click
//
// Needs, in System Settings:
//   Trackpad > Tap to click: ON
//   Accessibility > Pointer Control > Trackpad Options > Use trackpad for dragging: OFF
//   Privacy & Security > Accessibility: DoubleTapDrag allowed
//
// How it works: raw finger contacts come from the private MultitouchSupport
// framework (the only way to know exactly when the finger lifts). An event tap
// turns pointer moves into drags while the gesture is active, and the button
// down/up events are posted with CGEventPost.

#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/IOKitLib.h>
#import <ServiceManagement/ServiceManagement.h>
#import <os/log.h>
#import <dlfcn.h>
#import <math.h>
#import <signal.h>
#import <time.h>

#pragma mark - MultitouchSupport.framework (private, loaded at runtime)

typedef struct { float x, y; } MTPoint;
typedef struct { MTPoint pos, vel; } MTVector;
typedef struct {
    int32_t  frame;
    double   timestamp;
    int32_t  identifier;
    int32_t  state;
    int32_t  fingerID;
    int32_t  handID;
    MTVector normalized;   // 0..1 across the trackpad
    float    size;
    int32_t  zero1;
    float    angle, majorAxis, minorAxis;
    MTVector mm;
    int32_t  zero2[2];
    float    density;
} MTTouch;
_Static_assert(sizeof(MTTouch) == 96, "MTTouch layout changed");

// Touch states: 1 starting, 2 hovering, 3 making contact, 4 touching,
// 5 breaking contact, 6 lingering, 7 leaving. Only 3 and 4 are "finger down".
enum { kMTStateMaking = 3, kMTStateTouching = 4 };

typedef void *MTDeviceRef;
typedef int (*MTFrameCallback)(MTDeviceRef, MTTouch *, int32_t, double, int32_t);

static CFMutableArrayRef (*MTDeviceCreateList_)(void);
static void (*MTRegisterContactFrameCallback_)(MTDeviceRef, MTFrameCallback);
static void (*MTUnregisterContactFrameCallback_)(MTDeviceRef, MTFrameCallback);
static int  (*MTDeviceStart_)(MTDeviceRef, int32_t);
static int  (*MTDeviceStop_)(MTDeviceRef);

static bool loadMultitouch(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW);
    if (!h) return false;
    MTDeviceCreateList_               = dlsym(h, "MTDeviceCreateList");
    MTRegisterContactFrameCallback_   = dlsym(h, "MTRegisterContactFrameCallback");
    MTUnregisterContactFrameCallback_ = dlsym(h, "MTUnregisterContactFrameCallback");
    MTDeviceStart_                    = dlsym(h, "MTDeviceStart");
    MTDeviceStop_                     = dlsym(h, "MTDeviceStop");
    return MTDeviceCreateList_ && MTRegisterContactFrameCallback_ && MTUnregisterContactFrameCallback_
        && MTDeviceStart_ && MTDeviceStop_;
}

#pragma mark - Settings (defaults domain: io.github.mattciao96.doubletapdrag)

static struct {
    double tapMaxDuration;     // s: longest touch that still counts as the first tap
    double tapMaxTravel;       // fraction of the trackpad the finger may slide during that tap
    double tapGap;             // s: how soon after the tap the finger must come back down
    double dragStartDistance;  // pt the pointer must move before the button goes down
    double holdDelay;          // s: button goes down after this long even without moving
    double swallowAfterDrag;   // s: drop stray tap-to-click events right after a drag ends
} cfg;

static void loadSettings(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d registerDefaults:@{
        @"enabled": @YES,
        @"tapMaxDuration": @0.25,
        @"tapMaxTravel": @0.03,
        @"tapGap": @0.30,
        @"dragStartDistance": @3.0,
        @"holdDelay": @0.25,
        @"swallowAfterDrag": @0.20,
    }];
    cfg.tapMaxDuration    = [d doubleForKey:@"tapMaxDuration"];
    cfg.tapMaxTravel      = [d doubleForKey:@"tapMaxTravel"];
    cfg.tapGap            = [d doubleForKey:@"tapGap"];
    cfg.dragStartDistance = [d doubleForKey:@"dragStartDistance"];
    cfg.holdDelay         = [d doubleForKey:@"holdDelay"];
    cfg.swallowAfterDrag  = [d doubleForKey:@"swallowAfterDrag"];
}

#pragma mark - Gesture state (main thread only)

typedef enum { ModeIdle, ModeArmed, ModeDragging } Mode;

static struct {
    bool        enabled;
    Mode        mode;
    MTDeviceRef activeDevice;   // trackpad the current touch is on
    int         contacts;       // fingers down on activeDevice
    double      touchStart;
    int         maxContacts;
    int32_t     primaryID;
    float       startX, startY;
    float       maxTravel;
    double      lastTapEnd;     // 0 = no recent tap
    CGPoint     armedPoint;     // pointer position when the second touch landed
    uint64_t    armGeneration;
    double      dragEndedAt;
    bool        hidButtonDown;  // a real (non-synthetic) left button is held
} st;

typedef struct {
    MTDeviceRef device;
    double      now;
    int         contacts;
    int32_t     ids[10];
    float       xs[10], ys[10];
} FrameSummary;

static os_log_t gLog;
static const int64_t kMagic = 0x54415044;  // marks the events we post ('TAPD')
static CGEventSourceRef gSource;
static CFMachPortRef gTap;
static CFMutableArrayRef gDevices;

static double nowSeconds(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

static CGPoint cursorLocation(void) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(e);
    CFRelease(e);
    return p;
}

static void postMouse(CGEventType type, CGPoint p, CGPoint delta) {
    CGEventRef e = CGEventCreateMouseEvent(gSource, type, p, kCGMouseButtonLeft);
    if (!e) return;
    CGEventFlags mods = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState)
        & (kCGEventFlagMaskShift | kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand);
    CGEventSetFlags(e, mods);
    CGEventSetIntegerValueField(e, kCGMouseEventClickState, 1);
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaX, (int64_t)lround(delta.x));
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaY, (int64_t)lround(delta.y));
    CGEventSetIntegerValueField(e, kCGEventSourceUserData, kMagic);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

static void startDrag(CGPoint current, const char *why) {
    st.mode = ModeDragging;
    postMouse(kCGEventLeftMouseDown, st.armedPoint, CGPointZero);
    if (!CGPointEqualToPoint(current, st.armedPoint)) {
        postMouse(kCGEventLeftMouseDragged, current,
                  CGPointMake(current.x - st.armedPoint.x, current.y - st.armedPoint.y));
    }
    os_log(gLog, "drag start (%{public}s) at %.0f,%.0f", why, st.armedPoint.x, st.armedPoint.y);
}

static void endDrag(const char *why) {
    if (st.mode != ModeDragging) return;
    st.mode = ModeIdle;
    CGPoint p = cursorLocation();
    postMouse(kCGEventLeftMouseUp, p, CGPointZero);
    st.dragEndedAt = nowSeconds();
    os_log(gLog, "drag end (%{public}s) at %.0f,%.0f", why, p.x, p.y);
}

static void resetGesture(const char *why) {
    endDrag(why);
    st.mode = ModeIdle;
    st.contacts = 0;
    st.activeDevice = NULL;
    st.lastTapEnd = 0;
    st.armGeneration++;
}

static void touchBegan(const FrameSummary *f) {
    if (st.mode == ModeDragging) endDrag("missed lift");
    st.touchStart  = f->now;
    st.maxContacts = f->contacts;
    st.primaryID   = f->ids[0];
    st.startX      = f->xs[0];
    st.startY      = f->ys[0];
    st.maxTravel   = 0;

    bool afterTap = st.lastTapEnd > 0 && f->now - st.lastTapEnd <= cfg.tapGap;
    st.lastTapEnd = 0;
    if (!afterTap || f->contacts != 1 || st.hidButtonDown) return;

    st.mode = ModeArmed;
    st.armedPoint = cursorLocation();
    uint64_t gen = ++st.armGeneration;
    os_log(gLog, "armed at %.0f,%.0f", st.armedPoint.x, st.armedPoint.y);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(cfg.holdDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (st.mode != ModeArmed || st.armGeneration != gen) return;
        if (st.hidButtonDown) { st.mode = ModeIdle; return; }  // physical click in progress
        startDrag(cursorLocation(), "hold");
    });
}

static void touchMoved(const FrameSummary *f) {
    if (f->contacts > st.maxContacts) st.maxContacts = f->contacts;
    for (int i = 0; i < f->contacts; i++) {
        if (f->ids[i] != st.primaryID) continue;
        float dx = f->xs[i] - st.startX, dy = f->ys[i] - st.startY;
        float d = sqrtf(dx * dx + dy * dy);
        if (d > st.maxTravel) st.maxTravel = d;
    }
    if (st.mode == ModeArmed && f->contacts > 1) {  // second finger: it's a scroll or other gesture
        st.mode = ModeIdle;
        os_log(gLog, "disarmed (more fingers)");
    }
}

static void touchEnded(const FrameSummary *f) {
    double duration = f->now - st.touchStart;
    if (st.mode == ModeDragging) { endDrag("lift"); return; }
    if (st.mode == ModeArmed) {     // lifted before moving: a double tap, macOS handles it
        st.mode = ModeIdle;
        os_log(gLog, "double tap");
        return;
    }
    bool isTap = st.maxContacts == 1 && duration <= cfg.tapMaxDuration && st.maxTravel <= cfg.tapMaxTravel;
    st.lastTapEnd = isTap ? f->now : 0;
}

static void handleFrame(const FrameSummary *f) {
    if (!st.enabled) return;
    if (st.contacts > 0 && f->device != st.activeDevice) return;  // ignore a second trackpad mid-touch
    int prev = st.contacts;
    st.activeDevice = f->device;
    st.contacts = f->contacts;
    if (prev == 0 && f->contacts > 0) touchBegan(f);
    if (f->contacts > 0) touchMoved(f);
    if (prev > 0 && f->contacts == 0) touchEnded(f);
}

// Runs on MultitouchSupport's own thread; hands a copy to the main thread.
static int frameCallback(MTDeviceRef device, MTTouch *touches, int32_t count, double timestamp, int32_t frame) {
    FrameSummary s = { .device = device, .now = nowSeconds() };
    for (int i = 0; i < count && s.contacts < 10; i++) {
        if (touches[i].state != kMTStateMaking && touches[i].state != kMTStateTouching) continue;
        s.ids[s.contacts] = touches[i].identifier;
        s.xs[s.contacts]  = touches[i].normalized.pos.x;
        s.ys[s.contacts]  = touches[i].normalized.pos.y;
        s.contacts++;
    }
    dispatch_async(dispatch_get_main_queue(), ^{ handleFrame(&s); });
    return 0;
}

#pragma mark - Event tap

static CGEventRef tapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (gTap) CGEventTapEnable(gTap, true);
        return event;
    }
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == kMagic) return event;

    bool nearDrag = st.mode == ModeDragging || nowSeconds() - st.dragEndedAt < cfg.swallowAfterDrag;
    switch (type) {
        case kCGEventLeftMouseDown:
            // A tap-to-click (or press) on top of our own drag would double the button.
            if (nearDrag) return NULL;
            st.hidButtonDown = true;
            return event;

        case kCGEventLeftMouseUp:
            if (nearDrag) return NULL;
            st.hidButtonDown = false;
            return event;

        case kCGEventMouseMoved:
            if (st.mode == ModeDragging) {
                CGEventSetType(event, kCGEventLeftMouseDragged);
                CGEventSetIntegerValueField(event, kCGMouseEventButtonNumber, kCGMouseButtonLeft);
                return event;
            }
            if (st.mode == ModeArmed && !st.hidButtonDown) {
                CGPoint p = CGEventGetLocation(event);
                if (hypot(p.x - st.armedPoint.x, p.y - st.armedPoint.y) >= cfg.dragStartDistance) {
                    // Drop this move and replay it as down + drag so the order stays right.
                    startDrag(p, "move");
                    return NULL;
                }
            }
            return event;

        default:
            return event;
    }
}

static bool createTap(void) {
    if (gTap) return true;
    CGEventMask mask = CGEventMaskBit(kCGEventMouseMoved)
                     | CGEventMaskBit(kCGEventLeftMouseDown)
                     | CGEventMaskBit(kCGEventLeftMouseUp);
    gTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                            mask, tapCallback, NULL);
    if (!gTap) return false;
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, gTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
    CFRelease(src);
    CGEventTapEnable(gTap, true);
    os_log(gLog, "event tap installed");
    return true;
}

#pragma mark - Devices

static void stopDevices(MTFrameCallback cb) {
    if (!gDevices) return;
    for (CFIndex i = 0; i < CFArrayGetCount(gDevices); i++) {
        MTDeviceRef dev = (MTDeviceRef)CFArrayGetValueAtIndex(gDevices, i);
        MTUnregisterContactFrameCallback_(dev, cb);
        MTDeviceStop_(dev);
    }
    CFRelease(gDevices);
    gDevices = NULL;
}

static CFIndex startDevices(MTFrameCallback cb) {
    stopDevices(cb);
    gDevices = MTDeviceCreateList_();
    if (!gDevices) return 0;
    for (CFIndex i = 0; i < CFArrayGetCount(gDevices); i++) {
        MTDeviceRef dev = (MTDeviceRef)CFArrayGetValueAtIndex(gDevices, i);
        MTRegisterContactFrameCallback_(dev, cb);
        MTDeviceStart_(dev, 0);
    }
    return CFArrayGetCount(gDevices);
}

static uint64_t gRestartGeneration;

static void scheduleRestart(const char *why) {
    uint64_t gen = ++gRestartGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (gen != gRestartGeneration) return;
        resetGesture("restart");
        CFIndex n = startDevices(frameCallback);
        os_log(gLog, "restarted (%{public}s): %ld trackpad(s)", why, (long)n);
    });
}

static void drainIterator(io_iterator_t it) {
    io_object_t o;
    while ((o = IOIteratorNext(it))) IOObjectRelease(o);
}

static void devicesChanged(void *refcon, io_iterator_t it) {
    drainIterator(it);
    scheduleRestart("trackpad added or removed");
}

static void watchDevices(void) {
    IONotificationPortRef port = IONotificationPortCreate(kIOMainPortDefault);
    CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port), kCFRunLoopDefaultMode);
    io_iterator_t added, removed;
    if (IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, IOServiceMatching("AppleMultitouchDevice"),
                                         devicesChanged, NULL, &added) == KERN_SUCCESS)
        drainIterator(added);
    if (IOServiceAddMatchingNotification(port, kIOTerminatedNotification, IOServiceMatching("AppleMultitouchDevice"),
                                         devicesChanged, NULL, &removed) == KERN_SUCCESS)
        drainIterator(removed);
}

#pragma mark - Menu bar app

// The app icon's picture as a menu bar template: a fingertip with two rings
// (the double tap) and an arrow up and to the right (the drag).
static NSImage *menuBarIcon(void) {
    NSImage *img = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        NSPoint c = NSMakePoint(5.6, 5.6);
        NSRect (^around)(CGFloat) = ^NSRect(CGFloat r) { return NSMakeRect(c.x - r, c.y - r, 2 * r, 2 * r); };
        [[NSColor colorWithWhite:0 alpha:0.5] set];
        NSBezierPath *outer = [NSBezierPath bezierPathWithOvalInRect:around(5.0)];
        outer.lineWidth = 1.0;
        [outer stroke];
        [NSColor.blackColor set];
        NSBezierPath *inner = [NSBezierPath bezierPathWithOvalInRect:around(3.4)];
        inner.lineWidth = 1.2;
        [inner stroke];
        [[NSBezierPath bezierPathWithOvalInRect:around(1.9)] fill];
        NSBezierPath *arrow = [NSBezierPath bezierPath];
        arrow.lineWidth = 1.7;
        arrow.lineCapStyle = NSLineCapStyleRound;
        arrow.lineJoinStyle = NSLineJoinStyleRound;
        [arrow moveToPoint:NSMakePoint(11, 11)];
        [arrow lineToPoint:NSMakePoint(16.4, 16.4)];
        [arrow moveToPoint:NSMakePoint(13.2, 16.9)];
        [arrow lineToPoint:NSMakePoint(16.9, 16.9)];
        [arrow lineToPoint:NSMakePoint(16.9, 13.2)];
        [arrow stroke];
        return YES;
    }];
    img.template = YES;
    img.accessibilityDescription = @"DoubleTapDrag";
    return img;
}

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (strong) NSStatusItem *item;
@property (strong) NSTimer *permissionTimer;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.item.button.image = menuBarIcon();
    NSMenu *menu = [NSMenu new];
    menu.delegate = self;
    self.item.menu = menu;
    [self refreshIcon];

    NSNotificationCenter *wc = NSWorkspace.sharedWorkspace.notificationCenter;
    [wc addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *n) { resetGesture("sleep"); }];
    [wc addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *n) { scheduleRestart("wake"); }];

    CFIndex n = startDevices(frameCallback);
    os_log(gLog, "started: %ld trackpad(s)", (long)n);
    watchDevices();

    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    if (AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) && createTap()) return;
    self.permissionTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        if (AXIsProcessTrusted() && createTap()) {
            [t invalidate];
            self.permissionTimer = nil;
        }
    }];
}

- (void)applicationWillTerminate:(NSNotification *)note {
    resetGesture("quit");
}

- (void)refreshIcon {
    self.item.button.appearsDisabled = !st.enabled || !gTap;
}

- (NSMenuItem *)addItem:(NSMenu *)menu title:(NSString *)title action:(SEL)action {
    NSMenuItem *mi = [menu addItemWithTitle:title action:action keyEquivalent:@""];
    mi.target = self;
    return mi;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    [self refreshIcon];
    long n = gDevices ? (long)CFArrayGetCount(gDevices) : 0;
    NSString *status = !gTap ? @"Waiting for Accessibility permission"
                     : [NSString stringWithFormat:@"Active on %ld trackpad%@", n, n == 1 ? @"" : @"s"];
    [menu addItemWithTitle:status action:nil keyEquivalent:@""].enabled = NO;
    [menu addItem:NSMenuItem.separatorItem];

    [self addItem:menu title:@"Tap-and-drag" action:@selector(toggleEnabled:)].state =
        st.enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [self addItem:menu title:@"Open at Login" action:@selector(toggleLogin:)].state =
        SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    if (!gTap) [self addItem:menu title:@"Open Accessibility Settings…" action:@selector(openAccessibility:)];
    [menu addItem:NSMenuItem.separatorItem];
    [self addItem:menu title:@"Quit DoubleTapDrag" action:@selector(quit:)];
}

- (void)toggleEnabled:(id)sender {
    resetGesture("toggle");
    st.enabled = !st.enabled;
    [NSUserDefaults.standardUserDefaults setBool:st.enabled forKey:@"enabled"];
    [self refreshIcon];
}

- (void)toggleLogin:(id)sender {
    SMAppService *svc = SMAppService.mainAppService;
    NSError *err = nil;
    if (svc.status == SMAppServiceStatusEnabled) [svc unregisterAndReturnError:&err];
    else [svc registerAndReturnError:&err];
    if (err) os_log(gLog, "login item: %{public}@", err.localizedDescription);
}

- (void)openAccessibility:(id)sender {
    [NSWorkspace.sharedWorkspace openURL:
        [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

- (void)quit:(id)sender { [NSApp terminate:nil]; }

@end

#pragma mark - Command-line diagnostics

static int monitorCallback(MTDeviceRef device, MTTouch *touches, int32_t count, double timestamp, int32_t frame) {
    static int lastDown = -1;
    int down = 0;
    for (int i = 0; i < count; i++)
        if (touches[i].state == kMTStateMaking || touches[i].state == kMTStateTouching) down++;
    if (down != lastDown || frame % 10 == 0) {
        printf("frame %d  t=%.3f  fingers down %d:", frame, nowSeconds(), down);
        for (int i = 0; i < count; i++)
            printf("  [id %d state %d  %.3f,%.3f]", touches[i].identifier, touches[i].state,
                   touches[i].normalized.pos.x, touches[i].normalized.pos.y);
        printf("\n");
        fflush(stdout);
        lastDown = down;
    }
    return 0;
}

static AppDelegate *gDelegate;

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        gLog = os_log_create("io.github.mattciao96.doubletapdrag", "gesture");
        if (!loadMultitouch()) {
            fprintf(stderr, "DoubleTapDrag: MultitouchSupport.framework is not available on this system\n");
            return 1;
        }
        if (argc > 1 && strcmp(argv[1], "--probe") == 0) {
            CFMutableArrayRef list = MTDeviceCreateList_();
            printf("%ld multitouch device(s)\n", list ? (long)CFArrayGetCount(list) : 0L);
            return 0;
        }
        if (argc > 1 && strcmp(argv[1], "--monitor") == 0) {
            setvbuf(stdout, NULL, _IOLBF, 0);
            printf("%ld device(s). Touch the trackpad; Ctrl-C to stop.\n", (long)startDevices(monitorCallback));
            CFRunLoopRun();
            return 0;
        }

        loadSettings();
        st.enabled = [NSUserDefaults.standardUserDefaults boolForKey:@"enabled"];

        gSource = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        CGEventSourceSetUserData(gSource, kMagic);
        // Never hold back the real trackpad while our synthetic button is down.
        CGEventSourceSetLocalEventsSuppressionInterval(gSource, 0.0);
        CGEventSourceSetLocalEventsFilterDuringSuppressionState(gSource, kCGEventFilterMaskPermitAllEvents,
                                                                kCGEventSuppressionStateSuppressionInterval);
        CGEventSourceSetLocalEventsFilterDuringSuppressionState(gSource, kCGEventFilterMaskPermitAllEvents,
                                                                kCGEventSuppressionStateRemoteMouseDrag);

        // Release the button if we are killed mid-drag.
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        static dispatch_source_t sigs[2];
        int signums[2] = { SIGTERM, SIGINT };
        for (int i = 0; i < 2; i++) {
            sigs[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, signums[i], 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(sigs[i], ^{ resetGesture("signal"); exit(0); });
            dispatch_resume(sigs[i]);
        }

        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        gDelegate = [AppDelegate new];
        app.delegate = gDelegate;
        [app run];
    }
    return 0;
}
