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
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdarg.h>
#import <stdio.h>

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
    int n = vsnprintf(buf, sizeof(buf) - 2, fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    if (n > (int)sizeof(buf) - 2) n = (int)sizeof(buf) - 2;
    buf[n++] = '\n';
    ssize_t w = write(gLogFd, buf, (size_t)n);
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

static NSDictionary *ADPrefs(void) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // The Home key is a hot path: cache the parse briefly rather than hitting
    // the filesystem on every event. `ADInvalidatePrefs` clears it the moment
    // the app says the settings changed.
    if (gCachedPrefs != nil && now - gCachedAt < 1.0) {
        return gCachedPrefs;
    }
    NSDictionary *loaded = [NSDictionary dictionaryWithContentsOfFile:ADPrefsPath];
    gCachedPrefs = [loaded isKindOfClass:[NSDictionary class]] ? loaded : @{};
    gCachedAt = now;
    return gCachedPrefs;
}

static void ADInvalidatePrefs(void) {
    gCachedPrefs = nil;
    gCachedAt = 0;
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

static BOOL ADIsOurAppFront(id sb) {
    NSString *bid = ADFrontBundle(sb);
    return bid != nil && [bid isEqualToString:AD_BUNDLE];
}

static void (*origMenuDown)(id, SEL, void *);
static void (*origMenuUp)(id, SEL, void *);
static void (*origMenuHeld)(id, SEL);
static void (*origQuitTop)(id, SEL, id);
static BOOL (*origShouldAssistant)(id, SEL);
static BOOL (*origShouldVoiceControl)(id, SEL);

/// Set on a down that happened while our app was frontmost.
static BOOL gDownInOurApp = NO;
/// True between a hold-mode start and its matching up.
static BOOL gHoldActive = NO;
/// True when the current down should be turned into a toggle flip on up.
static BOOL gToggleArmed = NO;
/// Set for exactly the one `quitTopApplication:` call that ends a handled press.
static BOOL gSuppressQuitOnce = NO;

// ---------------------------------------------------------------- hooks

static void ADMenuDown(id self, SEL _cmd, void *event) {
    BOOL killed = ADKilled();
    BOOL enabled = !killed && ADTweakEnabled();
    int mode = ADTriggerMode();

    // Decide BEFORE the original runs, so any synchronous Siri predicate query
    // inside SpringBoard already sees the right gate.
    gDownInOurApp = enabled && ADIsOurAppFront(self);
    gToggleArmed = NO;

    if (gDownInOurApp && mode == 1) {
        gToggleArmed = YES;
        ADLog("down: toggle armed");
    }

    // RULE 1: the original always runs.
    if (origMenuDown) origMenuDown(self, _cmd, event);

    notify_post(AD_NOTIFY_HOME_DOWN);
}

static void ADMenuUp(id self, SEL _cmd, void *event) {
    // RULE 1: the original always runs, first.
    if (origMenuUp) origMenuUp(self, _cmd, event);

    BOOL killed = ADKilled();
    BOOL enabled = !killed && ADTweakEnabled();
    int mode = ADTriggerMode();

    if (gHoldActive) {
        gHoldActive = NO;
        notify_post(AD_NOTIFY_PTT_STOP);
        ADLog("up -> ptt.stop");
    }

    if (gToggleArmed) {
        gToggleArmed = NO;
        if (enabled && mode == 1 && gDownInOurApp) {
            // Suppress the home-button "quit to springboard" for this one press.
            gSuppressQuitOnce = YES;
            notify_post(AD_NOTIFY_TOGGLE_FLIP);
            ADLog("up -> toggle.flip");
        }
    }

    gDownInOurApp = NO;
    notify_post(AD_NOTIFY_HOME_UP);
}

/// SpringBoard calls this itself once the native hold time expires. No custom
/// timer, so the timing is exactly the system's.
static void ADMenuHeld(id self, SEL _cmd) {
    BOOL killed = ADKilled();
    BOOL enabled = !killed && ADTweakEnabled();
    int mode = ADTriggerMode();

    if (enabled && mode == 0 && gDownInOurApp && !gHoldActive) {
        gHoldActive = YES;
        // A hold is not a toggle: make sure the up event does not also flip.
        gToggleArmed = NO;
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
        notify_post(AD_NOTIFY_PTT_START);
        ADLog("held -> ptt.start");
    }

    if (origMenuHeld) origMenuHeld(self, _cmd);
}

/// Only ever suppresses the single quit that ends a handled press. Everything
/// else — the double-press multitask gesture, a press outside our app — passes
/// through untouched.
static void ADQuitTopApplication(id self, SEL _cmd, id application) {
    if (gSuppressQuitOnce) {
        gSuppressQuitOnce = NO;
        ADLog("quitTopApplication suppressed once");
        return;
    }
    if (origQuitTop) origQuitTop(self, _cmd, application);
}

static BOOL ADShouldAssistant(id self, SEL _cmd) {
    BOOL killed = ADKilled();
    if (!killed && ADTweakEnabled() && (gDownInOurApp || gHoldActive || gToggleArmed)) {
        ADLog("suppress Siri predicate");
        return NO;
    }
    return origShouldAssistant ? origShouldAssistant(self, _cmd) : NO;
}

static BOOL ADShouldVoiceControl(id self, SEL _cmd) {
    BOOL killed = ADKilled();
    if (!killed && ADTweakEnabled() && (gDownInOurApp || gHoldActive || gToggleArmed)) {
        ADLog("suppress VoiceControl predicate");
        return NO;
    }
    return origShouldVoiceControl ? origShouldVoiceControl(self, _cmd) : NO;
}

static void ADOnSettingsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name,
                               const void *object, CFDictionaryRef info) {
    ADInvalidatePrefs();
    ADLog("settings changed");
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
        // Only hooked if it exists; on some builds the selector is named
        // differently and the toggle mode simply falls back to not suppressing.
        if ([sb instancesRespondToSelector:NSSelectorFromString(@"quitTopApplication:")]) {
            MSHookMessageEx(sb, NSSelectorFromString(@"quitTopApplication:"),
                            (IMP)ADQuitTopApplication, (IMP *)&origQuitTop);
            ADLog("hooked quitTopApplication:");
        } else {
            ADLog("quitTopApplication: not found; toggle mode will not suppress quit");
        }
        ADLog("hooked down=%p up=%p held=%p", origMenuDown, origMenuUp, origMenuHeld);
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
