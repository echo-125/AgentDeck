// AgentDeck Home-key tweak (iOS 6.1.3, armv7).
//
// Three trigger modes, all driven from the app's settings:
//
//   hold   — SpringBoard's own `_menuButtonWasHeld` starts a recording, the up
//            event stops it. Nothing is ever swallowed.
//   toggle — a short press flips recording state, but ONLY while our app is
//            frontmost and the tweak is on. `quitTopApplication:` is suppressed
//            for exactly that one press.
//   touch  — the Home key is not touched at all.
//
// Hard rules, learned from the PoC's crashes:
//
//   1. `menuButtonDown:` / `menuButtonUp:` ALWAYS call the original, first and
//      unconditionally. Never swallowing a down/up is what keeps the power key
//      working and prevents the watchdog panic.
//   2. The frontmost app is read strictly in-process:
//      `-[SpringBoard _accessibilityFrontMostApplication]` → `displayIdentifier`
//      / `bundleIdentifier`, gated on `isSuspended == NO`. No XPC, no Mach, no
//      `SBSCopyFrontmostApplicationDisplayIdentifier` — those deadlock
//      SpringBoard on this iOS.
//   3. Every decision is re-read from the shared preferences on each event, so
//      the app's settings screen takes effect immediately with no restart.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>
#import <substrate.h>
#import <pthread.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdarg.h>
#import <stdio.h>
#import <string.h>

#define AD_BUNDLE          @"com.he2000.agentdeck"
#define AD_OFF             "/var/mobile/agentdeck_tweak.off"
#define AD_LOG             "/var/mobile/agentdeck_tweak.log"

#define AD_NOTIFY_PTT_START   "com.he2000.agentdeck.ptt.start"
#define AD_NOTIFY_PTT_STOP    "com.he2000.agentdeck.ptt.stop"
#define AD_NOTIFY_TOGGLE_FLIP "com.he2000.agentdeck.toggle.flip"
#define AD_NOTIFY_HOME_DOWN   "com.he2000.agentdeck.home.down"
#define AD_NOTIFY_HOME_UP     "com.he2000.agentdeck.home.up"
#define AD_NOTIFY_SETTINGS    "com.he2000.agentdeck.settings.changed"

static int gLogFd = -1;

static void ADLog(const char *fmt, ...) {
    if (gLogFd < 0) return;
    char buf[256];
    va_list ap; va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf) - 1, fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    size_t len = strnlen(buf, sizeof(buf) - 1);
    buf[len++] = '\n';
    ssize_t w = write(gLogFd, buf, len);
    (void)w;
}

/// True while the emergency kill switch exists.
static BOOL ADKilled(void) {
    struct stat st;
    return stat(AD_OFF, &st) == 0;
}

/// Shared preferences plist, written by the app and only read here.
///
/// `-[NSUserDefaults initWithSuiteName:]` does not exist on iOS 6, and the app
/// and SpringBoard are separate processes with separate containers, so both
/// halves use this one file instead. The tweak deliberately does not link the
/// app's settings code: it stays a self-contained dylib.
static NSString *const ADPrefsPath =
    @"/var/mobile/Library/Preferences/com.he2000.agentdeck.plist";

static NSDictionary *gCachedPrefs = nil;
static NSTimeInterval gCachedAt = 0;
static pthread_mutex_t gPrefsLock = PTHREAD_MUTEX_INITIALIZER;

static NSDictionary *ADPrefs(void) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // The Home key is a hot path: cache the parse briefly rather than hitting
    // the filesystem on every event. `ADInvalidatePrefs` clears it the moment
    // the app says the settings changed.
    pthread_mutex_lock(&gPrefsLock);
    if (gCachedPrefs != nil && now - gCachedAt < 1.0) {
        NSDictionary *snapshot = gCachedPrefs;
        pthread_mutex_unlock(&gPrefsLock);
        return snapshot;
    }
    NSDictionary *loaded = [NSDictionary dictionaryWithContentsOfFile:ADPrefsPath];
    gCachedPrefs = [loaded isKindOfClass:[NSDictionary class]] ? loaded : @{};
    gCachedAt = now;
    NSDictionary *snapshot = gCachedPrefs;
    pthread_mutex_unlock(&gPrefsLock);
    return snapshot;
}

static void ADInvalidatePrefs(void) {
    pthread_mutex_lock(&gPrefsLock);
    gCachedPrefs = nil;
    gCachedAt = 0;
    pthread_mutex_unlock(&gPrefsLock);
}

/// 0 = hold, 1 = toggle, 2 = touch.
static int ADTriggerMode(void) {
    NSInteger mode = [[ADPrefs() objectForKey:@"triggerMode"] integerValue];
    if (mode < 0 || mode > 2) return 0;
    return (int)mode;
}

static BOOL ADTweakEnabled(void) {
    id v = [ADPrefs() objectForKey:@"tweakEnabled"];
    // Unset means "on": the tweak is installed on purpose.
    if (v == nil) return YES;
    return [v boolValue];
}

/// Extracts displayIdentifier (preferred) or bundleIdentifier from an
/// SBApplication instance. Only call on verified SBApplication objects —
/// never on a GSEventRef.
static NSString *ADAppBundle(id app) {
    if (app == nil) return nil;
    SEL dispSel = NSSelectorFromString(@"displayIdentifier");
    if ([app respondsToSelector:dispSel]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(app, dispSel);
        if ([v isKindOfClass:[NSString class]]) return v;
    }
    SEL bidSel = NSSelectorFromString(@"bundleIdentifier");
    if ([app respondsToSelector:bidSel]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(app, bidSel);
        if ([v isKindOfClass:[NSString class]]) return v;
    }
    return nil;
}

/// In-process frontmost lookup. Returns nil when the front app is suspended or
/// when SpringBoard does not expose the selector.
static NSString *ADFrontBundle(id sb) {
    SEL frontSel = NSSelectorFromString(@"_accessibilityFrontMostApplication");
    if (sb == nil || ![sb respondsToSelector:frontSel]) return nil;
    id app = ((id (*)(id, SEL))objc_msgSend)(sb, frontSel);
    if (app == nil) return nil;

    // A backgrounded app can still be reported as "frontmost" on iOS 6.
    // `isSuspended` is the cheap in-process liveness gate.
    SEL susSel = NSSelectorFromString(@"isSuspended");
    if ([app respondsToSelector:susSel] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(app, susSel)) {
        return nil;
    }

    return ADAppBundle(app);
}

static BOOL ADIsOurAppFront(id sb) {
    NSString *bid = ADFrontBundle(sb);
    return bid != nil && [bid isEqualToString:AD_BUNDLE];
}

/// Probes optional call-state selectors without linking private frameworks:
/// the iOS 6.1 SDK shipped without CoreTelephony headers, and SpringBoard's
/// own telephony selectors vary between firmware builds.
static BOOL ADSelectorReturnsTrue(id target, NSArray *selectors) {
    if (target == nil) return NO;
    for (NSString *name in selectors) {
        SEL sel = NSSelectorFromString(name);
        if ([target respondsToSelector:sel] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(target, sel)) {
            return YES;
        }
    }
    return NO;
}

/// Reads call state strictly in-process via SpringBoard's `SBTelephonyManager`
/// singleton. Do NOT allocate `CTCallCenter` here: under ARC `objc_msgSend` on
/// `alloc`/`init` leaks the +1 instance and opens CommCenter IPC from SpringBoard.
static BOOL ADCallActive(void) {
    Class telephony = objc_getClass("SBTelephonyManager");
    if (telephony != nil) {
        SEL sharedSel = NSSelectorFromString(@"sharedTelephonyManager");
        if (class_getClassMethod(telephony, sharedSel)) {
            id manager = ((id (*)(id, SEL))objc_msgSend)((id)telephony, sharedSel);
            NSArray *names = @[ @"inCall", @"hasIncomingCall", @"callInProgress",
                                @"isInCall", @"isCalling" ];
            if (ADSelectorReturnsTrue(manager, names)) return YES;
        }
    }
    return NO;
}

/// Lock-screen and call state are read defensively. Private SpringBoard
/// selectors differ between firmware builds and are only called after probing.
static BOOL ADDeviceBusy(id sb) {
    SEL lockSel = NSSelectorFromString(@"isLocked");
    if (sb != nil && [sb respondsToSelector:lockSel]) {
        if (((BOOL (*)(id, SEL))objc_msgSend)(sb, lockSel)) return YES;
    }
    return ADCallActive();
}

static void (*origMenuDown)(id, SEL, void *);
static void (*origMenuUp)(id, SEL, void *);
static void (*origMenuHeld)(id, SEL);
static void (*origQuitTop)(id, SEL, void *);
static BOOL (*origClickedMenuButton)(id, SEL);
static BOOL (*origShouldAssistant)(id, SEL);
static BOOL (*origShouldVoiceControl)(id, SEL);

/// Set on a down that happened while our app was frontmost.
static BOOL gDownInOurApp = NO;
/// True between a hold-mode start and its matching up.
static BOOL gHoldActive = NO;
/// True when the current down should be turned into a toggle flip on up.
static BOOL gToggleArmed = NO;
/// Set for exactly the one `quitTopApplication:` call that ends a handled
/// short-press in toggle mode. Preserved across `origMenuUp` returning because
/// iOS 6 may invoke `quitTopApplication:` asynchronously after its double-tap
/// wait window (~0.35-0.45 s).
static BOOL gSuppressQuitOnce = NO;
/// Mode captured when `gSuppressQuitOnce` was armed. Kept separate from
/// `gPressMode` so clearing press state cannot lose an async suppression.
static int gSuppressQuitMode = -1;
/// The mode captured on down.  A settings change during a press must not turn
/// the matching up event into a different gesture.
static int gPressMode = 0;
static NSTimeInterval gSuppressQuitUntil = 0;

static void ADClearQuitSuppression(void) {
    gSuppressQuitOnce = NO;
    gSuppressQuitUntil = 0;
    gSuppressQuitMode = -1;
}

static void ADResetPressState(void) {
    gDownInOurApp = NO;
    gHoldActive = NO;
    gToggleArmed = NO;
    ADClearQuitSuppression();
    gPressMode = 0;
}

// ---------------------------------------------------------------- hooks

static void ADMenuDown(id self, SEL _cmd, void *event) {
    if (ADKilled()) {
        ADResetPressState();
        if (origMenuDown) origMenuDown(self, _cmd, event);
        return;
    }
    BOOL enabled = ADTweakEnabled();
    int mode = ADTriggerMode();

    // Decide BEFORE the original runs, so any synchronous Siri predicate query
    // inside SpringBoard already sees the right gate. Also clears any stale
    // async quit suppression from a previous press (e.g. first tap of a
    // double-press).
    ADClearQuitSuppression();
    gPressMode = mode;
    gHoldActive = NO;
    gDownInOurApp = enabled && mode != 2 && ADIsOurAppFront(self) && !ADDeviceBusy(self);
    gToggleArmed = NO;

    if (gDownInOurApp && mode == 1) {
        gToggleArmed = YES;
        ADLog("down: toggle armed");
    }

    // RULE 1: the original always runs.
    if (origMenuDown) origMenuDown(self, _cmd, event);

    if (gDownInOurApp && gPressMode != 2) notify_post(AD_NOTIFY_HOME_DOWN);
}

static void ADMenuUp(id self, SEL _cmd, void *event) {
    if (ADKilled()) {
        ADResetPressState();
        if (origMenuUp) origMenuUp(self, _cmd, event);
        return;
    }
    BOOL enabled = ADTweakEnabled();
    int mode = ADTriggerMode();
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    BOOL hadDown = gDownInOurApp;
    BOOL wasHold = gHoldActive;
    BOOL wasToggle = gToggleArmed && gDownInOurApp && gPressMode == 1;

    // SpringBoard may handle a single Home press via either
    // -[SBUIController clickedMenuButton] or -[SpringBoard quitTopApplication:],
    // either synchronously inside menuButtonUp: or asynchronously when the
    // double-tap wait timer expires. Arm a one-shot window (0.75 s).
    if (wasToggle && enabled && mode == 1) {
        gSuppressQuitOnce = YES;
        gSuppressQuitUntil = now + 0.75;
        gSuppressQuitMode = 1;
    }

    // RULE 1: the original always runs, first.
    if (origMenuUp) origMenuUp(self, _cmd, event);

    // Clear per-press gates so Siri / VoiceControl predicates return to normal,
    // but DO NOT clear an unconsumed gSuppressQuitOnce / gSuppressQuitUntil
    // here: an async quitTopApplication: still needs to see it.
    gHoldActive = NO;
    gToggleArmed = NO;
    gDownInOurApp = NO;
    if (gSuppressQuitOnce && now > gSuppressQuitUntil) {
        ADClearQuitSuppression();
    }

    if (wasHold) {
        notify_post(AD_NOTIFY_PTT_STOP);
        ADLog("up -> ptt.stop");
    }

    if (wasToggle && enabled && mode == 1) {
        // Only post toggle.flip while our app is actually frontmost (if the
        // system already suspended/exited it, do not create a fake recording
        // state in the background).
        if (ADIsOurAppFront(self) && !ADDeviceBusy(self)) {
            notify_post(AD_NOTIFY_TOGGLE_FLIP);
            ADLog("up -> toggle.flip (suppressArmed=%d)", (int)gSuppressQuitOnce);
        } else {
            ADClearQuitSuppression();
            ADLog("up: toggle suppressed (app no longer frontmost)");
        }
    }

    if (hadDown && gPressMode != 2) notify_post(AD_NOTIFY_HOME_UP);
}

/// SpringBoard calls this itself once the native hold time expires. No custom
/// timer, so the timing is exactly the system's.
static void ADMenuHeld(id self, SEL _cmd) {
    if (ADKilled()) {
        ADResetPressState();
        if (origMenuHeld) origMenuHeld(self, _cmd);
        return;
    }
    BOOL enabled = ADTweakEnabled();
    int mode = ADTriggerMode();

    if (enabled && mode == 0 && gPressMode == 0 && gDownInOurApp &&
        !gHoldActive && !ADDeviceBusy(self)) {
        gHoldActive = YES;
        // A hold is not a toggle: make sure the up event does not also flip.
        gToggleArmed = NO;
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
        notify_post(AD_NOTIFY_PTT_START);
        ADLog("held -> ptt.start");
    }

    if (origMenuHeld) origMenuHeld(self, _cmd);
}

static BOOL ADShouldSuppressSingleHome(id sb, const char *where) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    BOOL armed = gSuppressQuitOnce;
    BOOL inWindow = now <= gSuppressQuitUntil;
    BOOL isOurApp = ADIsOurAppFront(sb);
    BOOL busy = ADDeviceBusy(sb);
    if (armed && inWindow && !ADKilled() &&
        ADTweakEnabled() && ADTriggerMode() == 1 && gSuppressQuitMode == 1 &&
        isOurApp && !busy) {
        ADClearQuitSuppression();
        ADLog("%s suppressed once", where);
        return YES;
    }
    if (armed) {
        NSString *front = ADFrontBundle(sb);
        ADLog("%s pass-through (inWin=%d ourApp=%d busy=%d mode=%d front=%s)",
              where, (int)inWindow, (int)isOurApp, (int)busy, ADTriggerMode(),
              front ? [front UTF8String] : "(nil)");
    }
    ADClearQuitSuppression();
    return NO;
}

/// Only ever suppresses the single quit that ends a handled toggle press.
/// NOTE: On iOS 6, `-[SpringBoard quitTopApplication:(GSEventRef)event]` takes
/// a GSEventRef (NOT an SBApplication *), so we must NEVER send Objective-C
/// messages to `event`. We verify the target in-process via `ADIsOurAppFront`.
static void ADQuitTopApplication(id self, SEL _cmd, void *event) {
    if (ADShouldSuppressSingleHome(self, "quitTopApplication")) {
        return;
    }
    if (origQuitTop) origQuitTop(self, _cmd, event);
}

/// Primary single-Home-click handler on iOS 6. Returning YES tells SpringBoard
/// the click was consumed without suspending the frontmost app.
static BOOL ADClickedMenuButton(id self, SEL _cmd) {
    id sb = [UIApplication sharedApplication];
    if (ADShouldSuppressSingleHome(sb, "SBUIController clickedMenuButton")) {
        return YES;
    }
    return origClickedMenuButton ? origClickedMenuButton(self, _cmd) : NO;
}

static BOOL ADShouldAssistant(id self, SEL _cmd) {
    if (ADKilled()) return origShouldAssistant ? origShouldAssistant(self, _cmd) : NO;
    if (ADTweakEnabled() && ADTriggerMode() != 2 && gPressMode != 2 &&
        (gDownInOurApp || gHoldActive || gToggleArmed)) {
        ADLog("suppress Siri predicate");
        return NO;
    }
    return origShouldAssistant ? origShouldAssistant(self, _cmd) : NO;
}

static BOOL ADShouldVoiceControl(id self, SEL _cmd) {
    if (ADKilled()) return origShouldVoiceControl ? origShouldVoiceControl(self, _cmd) : NO;
    if (ADTweakEnabled() && ADTriggerMode() != 2 && gPressMode != 2 &&
        (gDownInOurApp || gHoldActive || gToggleArmed)) {
        ADLog("suppress VoiceControl predicate");
        return NO;
    }
    return origShouldVoiceControl ? origShouldVoiceControl(self, _cmd) : NO;
}

static void ADOnSettingsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name,
                               const void *object, CFDictionaryRef info) {
    ADInvalidatePrefs();
    ADResetPressState();
    ADLog("settings changed (mode=%d enabled=%d)", ADTriggerMode(), (int)ADTweakEnabled());
}

static void ADLogMatchingSelectors(Class cls, const char *clsName) {
    if (!cls) return;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) return;
    for (unsigned int i = 0; i < count; i++) {
        const char *name = sel_getName(method_getName(methods[i]));
        if (name && (strstr(name, "Menu") || strstr(name, "menu") ||
                     strstr(name, "quitTop") || strstr(name, "TopApplication"))) {
            ADLog("sel %s -%s (%s)", clsName, name, method_getTypeEncoding(methods[i]));
        }
    }
    free(methods);
}

__attribute__((constructor)) static void AgentDeckInit(void) {
    gLogFd = open(AD_LOG, O_WRONLY | O_CREAT | O_APPEND, 0644);
    ADLog("=== loaded pid=%d ===", (int)getpid());

    Class sb = objc_getClass("SpringBoard");
    ADLog("SpringBoard class=%p", sb);
    if (sb) {
        MSHookMessageEx(sb, @selector(menuButtonDown:), (IMP)ADMenuDown, (IMP *)&origMenuDown);
        MSHookMessageEx(sb, @selector(menuButtonUp:), (IMP)ADMenuUp, (IMP *)&origMenuUp);
        MSHookMessageEx(sb, NSSelectorFromString(@"_menuButtonWasHeld"),
                        (IMP)ADMenuHeld, (IMP *)&origMenuHeld);
        SEL quitSel = NSSelectorFromString(@"quitTopApplication:");
        Method quitMethod = class_getInstanceMethod(sb, quitSel);
        if (quitMethod != NULL) {
            const char *enc = method_getTypeEncoding(quitMethod);
            MSHookMessageEx(sb, quitSel, (IMP)ADQuitTopApplication, (IMP *)&origQuitTop);
            ADLog("hooked quitTopApplication: enc=%s", enc ? enc : "?");
        } else {
            ADLog("quitTopApplication: not found; toggle mode will not suppress quit");
        }
        ADLog("hooked down=%p up=%p held=%p", origMenuDown, origMenuUp, origMenuHeld);
        ADLogMatchingSelectors(sb, "SpringBoard");
    }

    Class uic = objc_getClass("SBUIController");
    if (uic) {
        SEL clickSel = NSSelectorFromString(@"clickedMenuButton");
        Method clickMethod = class_getInstanceMethod(uic, clickSel);
        if (clickMethod != NULL) {
            const char *enc = method_getTypeEncoding(clickMethod);
            MSHookMessageEx(uic, clickSel, (IMP)ADClickedMenuButton, (IMP *)&origClickedMenuButton);
            ADLog("hooked SBUIController clickedMenuButton enc=%s", enc ? enc : "?");
        } else {
            ADLog("SBUIController clickedMenuButton not found");
        }
        ADLogMatchingSelectors(uic, "SBUIController");
    }

    Class ac = objc_getClass("SBAssistantController");
    if (ac) {
        SEL s = NSSelectorFromString(@"shouldEnterAssistant");
        if (class_getClassMethod(ac, s)) {
            MSHookMessageEx(object_getClass((id)ac), s,
                            (IMP)ADShouldAssistant, (IMP *)&origShouldAssistant);
            ADLog("hooked +shouldEnterAssistant");
        }
    }
    Class va = objc_getClass("SBVoiceControlAlert");
    if (va) {
        SEL s = NSSelectorFromString(@"shouldEnterVoiceControl");
        if (class_getClassMethod(va, s)) {
            MSHookMessageEx(object_getClass((id)va), s,
                            (IMP)ADShouldVoiceControl, (IMP *)&origShouldVoiceControl);
            ADLog("hooked +shouldEnterVoiceControl");
        }
    }

    // Drop the cached settings the moment the app saves a change, so the very
    // next Home-key event sees the new mode.
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    ADOnSettingsChanged,
                                    (__bridge CFStringRef)[NSString stringWithUTF8String:AD_NOTIFY_SETTINGS],
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}
