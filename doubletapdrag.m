// DoubleTapDrag: Windows-style tap-and-drag for Mac trackpads.
//
// Gesture: tap once, then put the finger back down and move.
//   * the left button goes down the moment the finger starts moving
//     (or after a short hold without moving)
//   * the button comes up the instant the finger leaves the trackpad:
//     no drag lock, no grace period to re-touch
//   * a plain double tap stays a normal double click
//
// Options, in the menu bar:
//   * Drag Sensitivity: how quickly, how close and how far the second touch
//     must come and move before it counts as a drag (fewer accidental drags
//     on Strict)
//   * Click Delay: like Windows, the click of a single tap waits a moment
//     (0.18 s by default) to see whether you touch again to drag, so dragging
//     from a link or button never clicks it first. The second touch must come
//     within that same moment to start a drag.
//   * Taps within half a second of a key press never start a drag (a palm
//     brushing the trackpad while typing).
//   * Setup: a window that checks every permission and setting it needs.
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
#import <os/lock.h>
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
    double tapNear;            // fraction of the trackpad: how close to the tap the second touch must land
    double dragStartDistance;  // pt the pointer must move before the button goes down
    double holdDelay;          // s: button goes down after this long even without moving
    double swallowAfterDrag;   // s: drop stray tap-to-click events right after a drag ends
    double typingGuard;        // s: taps this soon after a key press never start a drag
    double tapClickDelay;      // s: Click Delay; a single tap's click waits this long (0 = off)
} cfg;

static const double kClickDelays[] = { 0, 0.12, 0.18, 0.25 };

static NSArray<NSString *> *sensitivityNames(void) { return @[@"relaxed", @"balanced", @"strict"]; }

static NSDictionary *presetValues(NSString *name) {
    if ([name isEqualToString:@"relaxed"])
        return @{@"tapGap": @0.35, @"tapNear": @2.0, @"dragStartDistance": @3.0, @"holdDelay": @0.25};
    if ([name isEqualToString:@"strict"])
        return @{@"tapGap": @0.20, @"tapNear": @0.18, @"dragStartDistance": @8.0, @"holdDelay": @0.45};
    return @{@"tapGap": @0.28, @"tapNear": @0.35, @"dragStartDistance": @5.0, @"holdDelay": @0.30};
}

static NSString *currentSensitivity(void) {
    NSString *s = [NSUserDefaults.standardUserDefaults stringForKey:@"sensitivity"];
    return [sensitivityNames() containsObject:s] ? s : @"balanced";
}

static void loadSettings(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d registerDefaults:@{ @"enabled": @YES, @"tapClickDelay": @0.18, @"sensitivity": @"balanced" }];
    NSMutableDictionary *v = [@{ @"tapMaxDuration": @0.25, @"tapMaxTravel": @0.03, @"swallowAfterDrag": @0.20,
                                 @"typingGuard": @0.5 } mutableCopy];
    [v addEntriesFromDictionary:presetValues(currentSensitivity())];
    // A value set by hand with `defaults write` wins over the preset.
    NSString *domain = NSBundle.mainBundle.bundleIdentifier;
    NSDictionary *mine = domain ? [d persistentDomainForName:domain] : nil;
    for (NSString *k in v.allKeys) {
        id own = mine[k];
        if ([own isKindOfClass:NSNumber.class] || [own isKindOfClass:NSString.class]) v[k] = @([own doubleValue]);
    }
    cfg.tapMaxDuration    = [v[@"tapMaxDuration"] doubleValue];
    cfg.tapMaxTravel      = [v[@"tapMaxTravel"] doubleValue];
    cfg.tapGap            = [v[@"tapGap"] doubleValue];
    cfg.tapNear           = [v[@"tapNear"] doubleValue];
    cfg.dragStartDistance = [v[@"dragStartDistance"] doubleValue];
    cfg.holdDelay         = [v[@"holdDelay"] doubleValue];
    cfg.swallowAfterDrag  = [v[@"swallowAfterDrag"] doubleValue];
    cfg.typingGuard       = [v[@"typingGuard"] doubleValue];
    cfg.tapClickDelay     = fmax([d doubleForKey:@"tapClickDelay"], 0);
    // With Click Delay on, the second touch must land within the delay: one
    // moment decides both whether the tap was a click and whether a drag follows.
    if (cfg.tapClickDelay > 0 && ![mine[@"tapGap"] respondsToSelector:@selector(doubleValue)])
        cfg.tapGap = cfg.tapClickDelay;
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
    bool        afterTyping;    // this touch began right after a key press
    double      lastTapEnd;     // 0 = no recent tap
    float       tapX, tapY;     // where on the trackpad that tap was
    CGPoint     armedPoint;     // pointer position when the second touch landed
    uint64_t    armGeneration;
    double      dragStartedAt;
    double      dragEndedAt;
    bool        hidButtonDown;  // a real (non-synthetic) left button is held
} st;

// The click macOS made for the first tap, while Click Delay holds it back.
static struct {
    bool         active;
    CGPoint      p;
    CGEventFlags flags;
    uint64_t     gen;
} held;
static bool gSwallowNextUp;  // the real button-up of a held tap click
static bool gRepostNextUp;   // a real click replayed after a held one: replay its button-up too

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

static CGPoint realCursor(void) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(e);
    CFRelease(e);
    return p;
}
static void realPost(CGEventRef e) { CGEventPost(kCGHIDEventTap, e); }
static double realSinceKey(void) {
    return CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGEventKeyDown);
}

// Swapped out by --selftest, so the gesture logic can run without touching the real pointer.
static CGPoint (*gCursor)(void) = realCursor;
static void (*gPost)(CGEventRef) = realPost;
static double (*gSinceKey)(void) = realSinceKey;

static CGEventFlags currentModifiers(void) {
    return CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState)
        & (kCGEventFlagMaskShift | kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand);
}

static void postMouseEx(CGEventType type, CGPoint p, CGPoint delta, int64_t clickState, CGEventFlags flags) {
    CGEventRef e = CGEventCreateMouseEvent(gSource, type, p, kCGMouseButtonLeft);
    if (!e) return;
    CGEventSetFlags(e, flags);
    CGEventSetIntegerValueField(e, kCGMouseEventClickState, clickState);
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaX, (int64_t)lround(delta.x));
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaY, (int64_t)lround(delta.y));
    CGEventSetIntegerValueField(e, kCGEventSourceUserData, kMagic);
    gPost(e);
    CFRelease(e);
}

static void postMouse(CGEventType type, CGPoint p, CGPoint delta) {
    postMouseEx(type, p, delta, 1, currentModifiers());
}

static void releaseHeldClick(const char *why) {
    if (!held.active) return;
    held.active = false;
    postMouseEx(kCGEventLeftMouseDown, held.p, CGPointZero, 1, held.flags);
    postMouseEx(kCGEventLeftMouseUp, held.p, CGPointZero, 1, held.flags);
    os_log(gLog, "tap click sent (%{public}s)", why);
}

static void dropHeldClick(const char *why) {
    if (!held.active) return;
    held.active = false;
    os_log(gLog, "tap click dropped (%{public}s)", why);
}

static void startDrag(CGPoint current, const char *why) {
    dropHeldClick("drag");  // the first tap was the start of a drag, not a click
    st.mode = ModeDragging;
    st.dragStartedAt = nowSeconds();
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
    CGPoint p = gCursor();
    postMouse(kCGEventLeftMouseUp, p, CGPointZero);
    st.dragEndedAt = nowSeconds();
    os_log(gLog, "drag end (%{public}s) after %.2fs, %.0f pt from start", why,
           st.dragEndedAt - st.dragStartedAt, hypot(p.x - st.armedPoint.x, p.y - st.armedPoint.y));
}

static void resetGesture(const char *why) {
    endDrag(why);
    dropHeldClick(why);
    gSwallowNextUp = gRepostNextUp = false;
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
    double sinceKey = gSinceKey();
    st.afterTyping = sinceKey >= 0 && sinceKey < cfg.typingGuard;

    bool afterTap = st.lastTapEnd > 0 && f->now - st.lastTapEnd <= cfg.tapGap;
    st.lastTapEnd = 0;
    float away = hypotf(f->xs[0] - st.tapX, f->ys[0] - st.tapY);
    bool arm = afterTap && f->contacts == 1 && !st.hidButtonDown && away <= cfg.tapNear && !st.afterTyping;
    if (afterTap && f->contacts == 1 && away > cfg.tapNear)
        os_log(gLog, "not armed: second touch %.2f away from the tap", away);
    if (!arm) {
        releaseHeldClick("no drag");  // whatever this touch is, the tap was a click
        return;
    }

    st.mode = ModeArmed;
    st.armedPoint = gCursor();
    uint64_t gen = ++st.armGeneration;
    os_log(gLog, "armed at %.0f,%.0f", st.armedPoint.x, st.armedPoint.y);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(cfg.holdDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (st.mode != ModeArmed || st.armGeneration != gen) return;
        if (st.hidButtonDown) { st.mode = ModeIdle; return; }  // physical click in progress
        startDrag(gCursor(), "hold");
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
        releaseHeldClick("more fingers");
    }
}

static void touchEnded(const FrameSummary *f) {
    double duration = f->now - st.touchStart;
    if (st.mode == ModeDragging) { endDrag("lift"); return; }
    if (st.mode == ModeArmed) {     // lifted before moving: a double tap, macOS handles it
        st.mode = ModeIdle;
        os_log(gLog, "double tap");
        if (held.active) {
            // macOS's click for this second tap normally sends the held one first
            // (see the event tap). If macOS sends none, send the held click anyway.
            uint64_t g = held.gen;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (held.active && held.gen == g) releaseHeldClick("double tap");
            });
        }
        return;
    }
    bool isTap = st.maxContacts == 1 && duration <= cfg.tapMaxDuration && st.maxTravel <= cfg.tapMaxTravel;
    if (isTap && st.afterTyping) {
        os_log(gLog, "tap ignored: right after a key press");
        isTap = false;
    }
    st.lastTapEnd = isTap ? f->now : 0;
    if (isTap) { st.tapX = st.startX; st.tapY = st.startY; }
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

// Frames arrive on MultitouchSupport's own thread and wait here for the main
// thread. The event tap empties this queue first, so it always knows about
// every touch that happened before the mouse event it is looking at.
enum { kQueueSize = 128 };
static FrameSummary gQueue[kQueueSize];
static int gQueueHead, gQueueCount;
static os_unfair_lock gQueueLock = OS_UNFAIR_LOCK_INIT;

static void drainFrames(void) {
    for (;;) {
        FrameSummary f;
        os_unfair_lock_lock(&gQueueLock);
        bool have = gQueueCount > 0;
        if (have) {
            f = gQueue[gQueueHead];
            gQueueHead = (gQueueHead + 1) % kQueueSize;
            gQueueCount--;
        }
        os_unfair_lock_unlock(&gQueueLock);
        if (!have) return;
        handleFrame(&f);
    }
}

static int frameCallback(MTDeviceRef device, MTTouch *touches, int32_t count, double timestamp, int32_t frame) {
    FrameSummary s = { .device = device, .now = nowSeconds() };
    for (int i = 0; i < count && s.contacts < 10; i++) {
        if (touches[i].state != kMTStateMaking && touches[i].state != kMTStateTouching) continue;
        s.ids[s.contacts] = touches[i].identifier;
        s.xs[s.contacts]  = touches[i].normalized.pos.x;
        s.ys[s.contacts]  = touches[i].normalized.pos.y;
        s.contacts++;
    }
    os_unfair_lock_lock(&gQueueLock);
    if (gQueueCount == kQueueSize) {  // main thread stalled: drop the oldest frame
        gQueueHead = (gQueueHead + 1) % kQueueSize;
        gQueueCount--;
    }
    gQueue[(gQueueHead + gQueueCount) % kQueueSize] = s;
    gQueueCount++;
    os_unfair_lock_unlock(&gQueueLock);
    dispatch_async(dispatch_get_main_queue(), ^{ drainFrames(); });
    return 0;
}

#pragma mark - Event tap

static CGEventRef tapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (gTap) CGEventTapEnable(gTap, true);
        return event;
    }
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == kMagic) return event;
    drainFrames();

    double now = nowSeconds();
    bool nearDrag = st.mode == ModeDragging || now - st.dragEndedAt < cfg.swallowAfterDrag;
    switch (type) {
        case kCGEventLeftMouseDown: {
            // A tap-to-click (or press) on top of our own drag would double the button.
            if (nearDrag) return NULL;
            gSwallowNextUp = false;
            int64_t clicks = CGEventGetIntegerValueField(event, kCGMouseEventClickState);
            // macOS clicks for a tap after the finger has lifted; a real press comes while it is down.
            bool tapClick = st.contacts == 0 && st.lastTapEnd > 0 && now - st.lastTapEnd < 0.25;
            if (cfg.tapClickDelay > 0 && st.enabled && tapClick && clicks == 1 && !held.active) {
                // Click Delay: keep this click until we know the tap isn't the start of a drag.
                held.active = true;
                held.p = CGEventGetLocation(event);
                held.flags = CGEventGetFlags(event);
                uint64_t g = ++held.gen;
                gSwallowNextUp = true;
                double wait = st.lastTapEnd + cfg.tapClickDelay + 0.005 - now;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmax(wait, 0) * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    drainFrames();  // a second touch that just landed decides first
                    if (!held.active || held.gen != g) return;
                    if (st.mode == ModeArmed || st.mode == ModeDragging) return;  // the second touch decides
                    releaseHeldClick("no second touch");
                });
                os_log(gLog, "tap click held");
                return NULL;
            }
            st.hidButtonDown = true;
            if (held.active) {
                // Another click while one is held: send the held one first, then
                // replay this one, so the app sees them in the right order.
                releaseHeldClick("next click");
                postMouseEx(kCGEventLeftMouseDown, CGEventGetLocation(event), CGPointZero, clicks, CGEventGetFlags(event));
                gRepostNextUp = true;
                return NULL;
            }
            return event;
        }

        case kCGEventLeftMouseUp:
            if (nearDrag) return NULL;
            st.hidButtonDown = false;
            if (gSwallowNextUp) { gSwallowNextUp = false; return NULL; }
            if (gRepostNextUp) {
                gRepostNextUp = false;
                postMouseEx(kCGEventLeftMouseUp, CGEventGetLocation(event), CGPointZero,
                            CGEventGetIntegerValueField(event, kCGMouseEventClickState), CGEventGetFlags(event));
                return NULL;
            }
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

static void setSubtitle(NSMenuItem *mi, NSString *text) {
    if (@available(macOS 14.4, *)) mi.subtitle = text;
    else mi.toolTip = text;
}

static void openSettings(NSString *url) {
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
}

#pragma mark - Setup checks

// Highest value of a trackpad setting across the built-in and Magic Trackpad
// domains (System Settings writes both); -1 if neither has it.
static int trackpadSetting(NSString *key) {
    int result = -1;
    for (NSString *domain in @[ @"com.apple.AppleMultitouchTrackpad", @"com.apple.driver.AppleBluetoothMultitouch.trackpad" ]) {
        CFStringRef app = (__bridge CFStringRef)domain;
        CFPreferencesAppSynchronize(app);
        CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, app);
        if (!v) continue;
        if (CFGetTypeID(v) == CFNumberGetTypeID() || CFGetTypeID(v) == CFBooleanGetTypeID())
            result = MAX(result, [(__bridge NSNumber *)v intValue]);
        CFRelease(v);
    }
    return result;
}

// Other tap-and-drag helpers (or another copy of this one) that would react to the same tap.
static NSArray<NSRunningApplication *> *otherDragApps(void) {
    NSSet *names = [NSSet setWithArray:@[ @"LiftDrop", @"Aera", @"SnapDrag", @"TapDrag", @"DoubleTapDrag" ]];
    NSMutableArray *found = [NSMutableArray array];
    for (NSRunningApplication *a in NSWorkspace.sharedWorkspace.runningApplications) {
        if (a.processIdentifier == getpid()) continue;
        NSString *exe = a.executableURL.lastPathComponent ?: @"";
        if ([names containsObject:a.localizedName ?: @""] || [names containsObject:exe]) [found addObject:a];
    }
    return found;
}

typedef struct { bool access, tapToClick, dragOff, alone; } Checks;

static Checks currentChecks(void) {
    return (Checks){
        .access     = AXIsProcessTrusted(),
        .tapToClick = trackpadSetting(@"Clicking") == 1,
        .dragOff    = trackpadSetting(@"Dragging") != 1,
        .alone      = otherDragApps().count == 0,
    };
}

static bool setupComplete(void) {
    Checks c = currentChecks();
    return c.access && c.tapToClick && c.dragOff && c.alone;
}

#pragma mark - Setup window

static NSTextField *makeLabel(NSString *text, NSFont *font, NSColor *color, CGFloat width) {
    NSTextField *t = [NSTextField wrappingLabelWithString:text];
    t.font = font;
    t.textColor = color;
    t.selectable = NO;
    if (width > 0) {
        t.preferredMaxLayoutWidth = width;
        [t.widthAnchor constraintEqualToConstant:width].active = YES;
    }
    return t;
}

@interface SetupRow : NSObject
@property (strong) NSImageView *icon;
@property (strong) NSTextField *title, *detail;
@property (strong) NSButton *button;
@property (strong) NSStackView *view;
@end
@implementation SetupRow
@end

@interface SetupController : NSObject <NSWindowDelegate>
@property (strong) NSWindow *window;
@property (strong) NSTimer *timer;
@property (strong) SetupRow *access, *tapToClick, *dragging, *others;
@property (strong) NSButton *login;
- (void)build;
- (void)refresh;
- (void)show;
@end

@implementation SetupController

- (SetupRow *)rowWithAction:(SEL)action {
    SetupRow *r = [SetupRow new];
    r.icon = [NSImageView new];
    r.icon.translatesAutoresizingMaskIntoConstraints = NO;
    [r.icon.widthAnchor constraintEqualToConstant:22].active = YES;
    [r.icon.heightAnchor constraintEqualToConstant:22].active = YES;
    r.title = makeLabel(@"", [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold], NSColor.labelColor, 330);
    r.detail = makeLabel(@"", [NSFont systemFontOfSize:12], NSColor.secondaryLabelColor, 330);
    NSStackView *text = [NSStackView stackViewWithViews:@[ r.title, r.detail ]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 3;
    r.button = [NSButton buttonWithTitle:@"" target:self action:action];
    r.view = [NSStackView stackViewWithViews:@[ r.icon, text, r.button ]];
    r.view.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    r.view.alignment = NSLayoutAttributeTop;
    r.view.spacing = 12;
    return r;
}

- (void)build {
    NSImageView *appIcon = [NSImageView imageViewWithImage:NSApp.applicationIconImage];
    [appIcon.widthAnchor constraintEqualToConstant:60].active = YES;
    [appIcon.heightAnchor constraintEqualToConstant:60].active = YES;
    NSTextField *heading = makeLabel(@"Set up DoubleTapDrag", [NSFont systemFontOfSize:20 weight:NSFontWeightBold],
                                     NSColor.labelColor, 0);
    NSTextField *intro = makeLabel(@"Zero-delay double tap and drag. Check these once: this window updates by itself as you go.",
                                   [NSFont systemFontOfSize:13], NSColor.secondaryLabelColor, 380);
    NSStackView *titles = [NSStackView stackViewWithViews:@[ heading, intro ]];
    titles.orientation = NSUserInterfaceLayoutOrientationVertical;
    titles.alignment = NSLayoutAttributeLeading;
    titles.spacing = 4;
    NSStackView *header = [NSStackView stackViewWithViews:@[ appIcon, titles ]];
    header.spacing = 14;

    self.access     = [self rowWithAction:@selector(openAccessibility:)];
    self.tapToClick = [self rowWithAction:@selector(openTrackpad:)];
    self.dragging   = [self rowWithAction:@selector(openPointerControl:)];
    self.others     = [self rowWithAction:@selector(quitOthers:)];

    self.login = [NSButton checkboxWithTitle:@"Open DoubleTapDrag at login" target:self action:@selector(toggleLogin:)];
    NSButton *done = [NSButton buttonWithTitle:@"Done" target:self action:@selector(done:)];
    done.keyEquivalent = @"\r";
    NSStackView *footer = [NSStackView new];
    [footer addView:self.login inGravity:NSStackViewGravityLeading];
    [footer addView:done inGravity:NSStackViewGravityTrailing];
    NSTextField *hint = makeLabel(@"You can open this again from the menu bar icon › Setup…",
                                  [NSFont systemFontOfSize:11], NSColor.tertiaryLabelColor, 0);

    NSStackView *main = [NSStackView stackViewWithViews:@[ header, self.access.view, self.tapToClick.view,
                                                           self.dragging.view, self.others.view, footer, hint ]];
    main.orientation = NSUserInterfaceLayoutOrientationVertical;
    main.alignment = NSLayoutAttributeLeading;
    main.spacing = 18;
    main.edgeInsets = NSEdgeInsetsMake(24, 24, 20, 24);
    [main setCustomSpacing:22 afterView:header];
    [main setCustomSpacing:8 afterView:footer];
    main.translatesAutoresizingMaskIntoConstraints = NO;

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 580, 480)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"DoubleTapDrag Setup";
    self.window.releasedWhenClosed = NO;
    self.window.delegate = self;
    NSView *content = self.window.contentView;
    [content addSubview:main];
    [NSLayoutConstraint activateConstraints:@[
        [main.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [main.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [main.topAnchor constraintEqualToAnchor:content.topAnchor],
        [main.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [footer.widthAnchor constraintEqualToAnchor:main.widthAnchor constant:-48],
        [main.widthAnchor constraintEqualToConstant:600],
    ]];
}

- (void)setRow:(SetupRow *)r ok:(BOOL)ok title:(NSString *)title detail:(NSString *)detail button:(NSString *)button {
    r.icon.image = [NSImage imageWithSystemSymbolName:ok ? @"checkmark.circle.fill" : @"exclamationmark.circle.fill"
                             accessibilityDescription:ok ? @"Done" : @"Needs attention"];
    r.icon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:18 weight:NSFontWeightRegular];
    r.icon.contentTintColor = ok ? NSColor.systemGreenColor : NSColor.systemOrangeColor;
    r.title.stringValue = title;
    r.detail.stringValue = detail;
    r.button.title = button ?: @"";
    r.button.hidden = ok || !button;
}

- (void)refresh {
    Checks c = currentChecks();
    [self setRow:self.access ok:c.access
           title:c.access ? @"Accessibility is allowed" : @"Allow Accessibility"
          detail:c.access ? @"DoubleTapDrag can press and release the button for you."
                          : @"Turn on DoubleTapDrag in Privacy & Security › Accessibility. If it's already on, select it, "
                             "remove it with the − button, then add it again."
          button:@"Open Accessibility"];
    [self setRow:self.tapToClick ok:c.tapToClick
           title:c.tapToClick ? @"Tap to click is on" : @"Turn on Tap to click"
          detail:@"System Settings › Trackpad › Tap to click. DoubleTapDrag works from your taps."
          button:@"Open Trackpad"];
    [self setRow:self.dragging ok:c.dragOff
           title:c.dragOff ? @"macOS dragging is off" : @"Turn off macOS dragging"
          detail:@"Accessibility › Pointer Control › Trackpad Options › Use trackpad for dragging: off. "
                  "Otherwise macOS keeps holding after you lift."
          button:@"Open Pointer Control"];
    NSArray<NSRunningApplication *> *others = otherDragApps();
    NSString *names = [[others valueForKey:@"localizedName"] componentsJoinedByString:@" and "];
    [self setRow:self.others ok:others.count == 0
           title:others.count == 0 ? @"No other tap-and-drag app is running"
                : [NSString stringWithFormat:@"%@ %@ also running", names, others.count == 1 ? @"is" : @"are"]
          detail:@"Two apps reacting to the same tap cause stray drags and clicks."
          button:others.count ? [NSString stringWithFormat:@"Quit %@", names] : nil];
    self.login.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled
        ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)show {
    if (!self.window) [self build];
    [self refresh];
    [self.window layoutIfNeeded];
    [self.window setContentSize:self.window.contentView.fittingSize];
    [self.timer invalidate];
    self.timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) { [self refresh]; }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
    if (!self.window.visible) [self.window center];
    if (@available(macOS 14, *)) [NSApp activate];
    else [NSApp activateIgnoringOtherApps:YES];
    [self.window makeKeyAndOrderFront:nil];
}

- (void)windowWillClose:(NSNotification *)note {
    [self.timer invalidate];
    self.timer = nil;
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"setupShown"];
}

- (void)openAccessibility:(id)sender {
    openSettings(@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility");
}
- (void)openTrackpad:(id)sender {
    openSettings(@"x-apple.systempreferences:com.apple.Trackpad-Settings.extension");
}
- (void)openPointerControl:(id)sender {
    openSettings(@"x-apple.systempreferences:com.apple.Accessibility-Settings.extension?PointerControl");
}
- (void)quitOthers:(id)sender {
    for (NSRunningApplication *a in otherDragApps()) [a terminate];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ [self refresh]; });
}
- (void)toggleLogin:(id)sender {
    SMAppService *svc = SMAppService.mainAppService;
    NSError *err = nil;
    if (svc.status == SMAppServiceStatusEnabled) [svc unregisterAndReturnError:&err];
    else [svc registerAndReturnError:&err];
    if (err) os_log(gLog, "login item: %{public}@", err.localizedDescription);
    [self refresh];
}
- (void)done:(id)sender { [self.window close]; }

@end

#pragma mark - Menu bar app

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (strong) NSStatusItem *item;
@property (strong) NSTimer *permissionTimer;
@property (strong) SetupController *setup;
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
    os_log(gLog, "started: %ld trackpad(s), sensitivity %{public}@, click delay %.2fs",
           (long)n, currentSensitivity(), cfg.tapClickDelay);
    watchDevices();

    // First launch, or something still missing: show the setup window.
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"setupShown"] || !setupComplete())
        [self showSetup:nil];

    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    if (AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) && createTap()) return;
    self.permissionTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        if (AXIsProcessTrusted() && createTap()) {
            [t invalidate];
            self.permissionTimer = nil;
            [self refreshIcon];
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
                     : !setupComplete() ? @"Setup needs attention"
                     : [NSString stringWithFormat:@"Active on %ld trackpad%@", n, n == 1 ? @"" : @"s"];
    [menu addItemWithTitle:status action:nil keyEquivalent:@""].enabled = NO;
    [menu addItem:NSMenuItem.separatorItem];

    [self addItem:menu title:@"Tap-and-drag" action:@selector(toggleEnabled:)].state =
        st.enabled ? NSControlStateValueOn : NSControlStateValueOff;

    NSMenuItem *delay = [menu addItemWithTitle:@"Click Delay" action:nil keyEquivalent:@""];
    setSubtitle(delay, @"Stops the first tap of a drag from clicking");
    NSMenu *delays = [NSMenu new];
    NSString *delayNotes[] = { @"Taps click at once; a drag may click first", @"Touch again quickly to drag",
                               @"Recommended", @"Most time to touch again" };
    for (size_t i = 0; i < sizeof kClickDelays / sizeof *kClickDelays; i++) {
        double v = kClickDelays[i];
        NSString *title = v > 0 ? [NSString stringWithFormat:@"%.2f s", v] : @"Off";
        NSMenuItem *mi = [self addItem:delays title:title action:@selector(setClickDelay:)];
        mi.representedObject = @(v);
        mi.state = fabs(cfg.tapClickDelay - v) < 0.005 ? NSControlStateValueOn : NSControlStateValueOff;
        setSubtitle(mi, delayNotes[i]);
    }
    delay.submenu = delays;

    NSMenuItem *sens = [menu addItemWithTitle:@"Drag Sensitivity" action:nil keyEquivalent:@""];
    NSMenu *sub = [NSMenu new];
    NSDictionary *titles = @{ @"relaxed": @"Relaxed", @"balanced": @"Balanced", @"strict": @"Strict" };
    NSDictionary *notes = @{ @"relaxed": @"Drags start most easily",
                             @"balanced": @"Recommended",
                             @"strict": @"Fewest accidental drags" };
    NSString *current = currentSensitivity();
    for (NSString *name in sensitivityNames()) {
        NSMenuItem *mi = [self addItem:sub title:titles[name] action:@selector(setSensitivity:)];
        mi.representedObject = name;
        mi.state = [name isEqualToString:current] ? NSControlStateValueOn : NSControlStateValueOff;
        setSubtitle(mi, notes[name]);
    }
    sens.submenu = sub;

    [menu addItem:NSMenuItem.separatorItem];
    [self addItem:menu title:@"Setup…" action:@selector(showSetup:)];
    [self addItem:menu title:@"Open at Login" action:@selector(toggleLogin:)].state =
        SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:NSMenuItem.separatorItem];
    [self addItem:menu title:@"Quit DoubleTapDrag" action:@selector(quit:)];
}

- (void)showSetup:(id)sender {
    if (!self.setup) self.setup = [SetupController new];
    [self.setup show];
}

- (void)toggleEnabled:(id)sender {
    resetGesture("toggle");
    st.enabled = !st.enabled;
    [NSUserDefaults.standardUserDefaults setBool:st.enabled forKey:@"enabled"];
    [self refreshIcon];
}

- (void)setClickDelay:(NSMenuItem *)sender {
    double v = [sender.representedObject doubleValue];
    if (v == 0) releaseHeldClick("click delay turned off");
    [NSUserDefaults.standardUserDefaults setDouble:v forKey:@"tapClickDelay"];
    loadSettings();
    os_log(gLog, "click delay %.2fs", cfg.tapClickDelay);
}

- (void)setSensitivity:(NSMenuItem *)sender {
    [NSUserDefaults.standardUserDefaults setObject:sender.representedObject forKey:@"sensitivity"];
    loadSettings();
    os_log(gLog, "sensitivity %{public}@", currentSensitivity());
}

- (void)toggleLogin:(id)sender {
    SMAppService *svc = SMAppService.mainAppService;
    NSError *err = nil;
    if (svc.status == SMAppServiceStatusEnabled) [svc unregisterAndReturnError:&err];
    else [svc registerAndReturnError:&err];
    if (err) os_log(gLog, "login item: %{public}@", err.localizedDescription);
}

- (void)quit:(id)sender { [NSApp terminate:nil]; }

@end

// --render-setup PATH: draws the setup window into a PNG, to check its layout.
static int renderSetup(const char *path) {
    [NSApplication sharedApplication];
    NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    loadSettings();
    SetupController *c = [SetupController new];
    [c build];
    [c refresh];
    [c.window setContentSize:c.window.contentView.fittingSize];
    NSView *v = c.window.contentView;
    [v layoutSubtreeIfNeeded];
    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    printf("%.0f x %.0f\n", v.bounds.size.width, v.bounds.size.height);
    return [png writeToFile:@(path) atomically:YES] ? 0 : 1;
}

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

// --selftest: plays scripted touches and mouse events through the real gesture
// logic, with posting and the pointer replaced by fakes. Nothing reaches the screen.
static NSMutableArray<NSString *> *gRecord;
static CGPoint gFakeCursor;
static CGPoint fakeCursor(void) { return gFakeCursor; }
static double gFakeSinceKey;
static double fakeSinceKey(void) { return gFakeSinceKey; }
static void tMark(void) { [gRecord addObject:@"|"]; }  // "this much had happened by now"

static NSString *eventCode(CGEventRef e) {
    CGEventType t = CGEventGetType(e);
    long long cs = CGEventGetIntegerValueField(e, kCGMouseEventClickState);
    switch (t) {
        case kCGEventLeftMouseDown:    return [NSString stringWithFormat:@"D%lld", cs];
        case kCGEventLeftMouseUp:      return [NSString stringWithFormat:@"U%lld", cs];
        case kCGEventLeftMouseDragged: return @"G";
        case kCGEventMouseMoved:       return @"M";
        default:                       return @"?";
    }
}
static void recordPost(CGEventRef e) { [gRecord addObject:eventCode(e)]; }

static void tWait(double s) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, s, false); }

static void tFrame(int fingers, float x, float y) {
    FrameSummary f = { .device = (MTDeviceRef)1, .now = nowSeconds(), .contacts = fingers };
    for (int i = 0; i < fingers; i++) { f.ids[i] = i + 1; f.xs[i] = x + 0.05f * i; f.ys[i] = y; }
    handleFrame(&f);
}

// An event from macOS going through the tap; "p" marks one that was let through.
static void tEvent(CGEventType type, CGPoint p, int clicks) {
    if (type == kCGEventMouseMoved) gFakeCursor = p;
    CGEventRef e = CGEventCreateMouseEvent(NULL, type, p, kCGMouseButtonLeft);
    CGEventSetIntegerValueField(e, kCGMouseEventClickState, clicks);
    CGEventRef out = tapCallback(NULL, type, e, NULL);
    if (out) [gRecord addObject:[@"p" stringByAppendingString:eventCode(out)]];
    CFRelease(e);
}

static void tTap(float x, float y) { tFrame(1, x, y); tWait(0.04); tFrame(0, x, y); }
static void tClick(int clicks) {  // macOS's tap-to-click: button down and up together
    tEvent(kCGEventLeftMouseDown, gFakeCursor, clicks);
    tEvent(kCGEventLeftMouseUp, gFakeCursor, clicks);
}
static void tMove(double dx) {
    tEvent(kCGEventMouseMoved, CGPointMake(gFakeCursor.x + dx, gFakeCursor.y), 0);
}

static int runSelfTest(void) {
    gRecord = [NSMutableArray new];
    gCursor = fakeCursor;
    gPost = recordPost;
    gSinceKey = fakeSinceKey;
    st.enabled = true;
    int failures = 0;

    struct { const char *name; const char *preset; double delay; const char *expect; void (^steps)(void); bool typing; } tests[] = {
        { "tap, then touch again and move: drag", "balanced", 0, "pD1 pU1 D1 G U1", ^{
            tTap(.5, .5); tClick(1); tWait(.08);
            tFrame(1, .5, .5); tMove(10); tWait(.05); tFrame(0, .5, .5); }, false },
        { "tap, then touch again and hold still: drag", "balanced", 0, "pD1 pU1 D1 U1", ^{
            tTap(.5, .5); tClick(1); tWait(.08);
            tFrame(1, .5, .5); tWait(.4); tFrame(0, .5, .5); }, false },
        { "double tap with a small wobble: double click, no drag", "balanced", 0, "pD1 pU1 pM pD2 pU2", ^{
            tTap(.5, .5); tClick(1); tWait(.08);
            tFrame(1, .5, .5); tMove(3); tFrame(0, .5, .5); tClick(2); }, false },
        { "second touch too late: just moves the pointer", "balanced", 0, "pD1 pU1 pM", ^{
            tTap(.5, .5); tClick(1); tWait(.4);
            tFrame(1, .5, .5); tMove(10); tFrame(0, .5, .5); }, false },
        { "strict: second touch far from the tap: no drag", "strict", 0, "pD1 pU1 pM", ^{
            tTap(.2, .2); tClick(1); tWait(.08);
            tFrame(1, .8, .8); tMove(10); tFrame(0, .8, .8); }, false },
        { "relaxed: second touch far from the tap: drag", "relaxed", 0, "pD1 pU1 D1 G U1", ^{
            tTap(.2, .2); tClick(1); tWait(.08);
            tFrame(1, .8, .8); tMove(10); tWait(.05); tFrame(0, .8, .8); }, false },
        { "click delay 0.18 s: single tap clicks after a short wait", "balanced", 0.18, "D1 U1", ^{
            tTap(.5, .5); tClick(1); tWait(.5); }, false },
        { "click delay 0.18 s: tap and drag never clicks first", "balanced", 0.18, "D1 G U1", ^{
            tTap(.5, .5); tClick(1); tWait(.08);
            tFrame(1, .5, .5); tMove(10); tWait(.05); tFrame(0, .5, .5); }, false },
        { "click delay 0.18 s: double tap is still a double click", "balanced", 0.18, "D1 U1 D2 U2", ^{
            tTap(.5, .5); tClick(1); tWait(.08);
            tTap(.5, .5); tClick(2); tWait(.3); }, false },
        { "click delay 0.18 s: double tap without a second click from macOS", "balanced", 0.18, "D1 U1", ^{
            tTap(.5, .5); tClick(1); tWait(.08);
            tTap(.5, .5); tWait(.3); }, false },
        { "click delay 0.18 s: tap, then two-finger scroll", "balanced", 0.18, "D1 U1", ^{
            tTap(.5, .5); tClick(1); tWait(.08);
            tFrame(2, .5, .5); tWait(.05); tFrame(0, .5, .5); }, false },
        { "click delay 0.18 s: a single tap has clicked by 0.23 s", "balanced", 0.18, "D1 U1 |", ^{
            tTap(.5, .5); tClick(1); tWait(.23); tMark(); }, false },
        { "click delay 0.12 s: a single tap has clicked by 0.16 s", "balanced", 0.12, "D1 U1 |", ^{
            tTap(.5, .5); tClick(1); tWait(.16); tMark(); }, false },
        { "click delay 0.18 s: no click yet at 0.12 s", "balanced", 0.18, "| D1 U1", ^{
            tTap(.5, .5); tClick(1); tWait(.12); tMark(); }, false },
        { "click delay 0.18 s: second touch after the delay is just a move", "balanced", 0.18, "D1 U1 pM", ^{
            tTap(.5, .5); tClick(1); tWait(.24);
            tFrame(1, .5, .5); tMove(10); tFrame(0, .5, .5); }, false },
        { "typing guard: tap right after a key press never drags", "balanced", 0.18, "pD1 pU1 pM", ^{
            tTap(.5, .5); tClick(1); tWait(.08);
            tFrame(1, .5, .5); tMove(10); tFrame(0, .5, .5); }, true },
    };

    for (size_t i = 0; i < sizeof tests / sizeof *tests; i++) {
        resetGesture("test");
        st.hidButtonDown = false;
        st.dragEndedAt = 0;
        gFakeCursor = CGPointMake(400, 300);
        gFakeSinceKey = tests[i].typing ? 0.1 : 100;
        [NSUserDefaults.standardUserDefaults setVolatileDomain:@{ @"sensitivity": @(tests[i].preset),
                                                                  @"tapClickDelay": @(tests[i].delay) }
                                                       forName:NSArgumentDomain];
        loadSettings();
        [gRecord removeAllObjects];
        tests[i].steps();
        tWait(.6);  // let every timer fire
        NSString *got = [gRecord componentsJoinedByString:@" "];
        bool ok = [got isEqualToString:@(tests[i].expect)];
        if (!ok) failures++;
        printf("%s  %s%s\n", ok ? "PASS" : "FAIL", tests[i].name,
               ok ? "" : [NSString stringWithFormat:@"\n      expected: %s\n      got:      %@", tests[i].expect, got].UTF8String);
    }
    printf("%s: %d of %zu passed\n", failures ? "FAILED" : "OK",
           (int)(sizeof tests / sizeof *tests) - failures, sizeof tests / sizeof *tests);
    return failures ? 1 : 0;
}

static AppDelegate *gDelegate;

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        gLog = os_log_create("io.github.mattciao96.doubletapdrag", "gesture");
        if (argc > 1 && strcmp(argv[1], "--selftest") == 0) return runSelfTest();
        if (argc > 2 && strcmp(argv[1], "--render-setup") == 0) return renderSetup(argv[2]);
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
