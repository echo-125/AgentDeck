// VoiceMic Step-1 SpringBoard tweak (iOS 6.1.3, armv7). Hot-fix build.
// Probe-verified selectors: -menuButtonDown: / -menuButtonUp: / -_menuButtonWasHeld,
// +[SBAssistantController shouldEnterAssistant], +[SBVoiceControlAlert shouldEnterVoiceControl].
// Frontmost app is read strictly in-process (no SBSCopyFrontmostApplicationDisplayIdentifier,
// no XPC/Mach). Every key hook calls the original; nothing is ever swallowed.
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

#define AD_OFF     "/var/mobile/agentdeck_tweak.off"
#define AD_BUNDLE  @"com.he2000.voicemic"
#define AD_START   "com.he2000.voicemic.ptt.start"
#define AD_STOP    "com.he2000.voicemic.ptt.stop"
#define AD_LOG     "/var/mobile/voicemic_tweak.log"

static BOOL gDownInOurApp = NO;
static BOOL gPTT = NO;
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

static BOOL ADOff(void) {
    struct stat st;
    return stat(AD_OFF, &st) == 0;
}

// In-process only: ask the SpringBoard instance for its frontmost app, then read
// displayIdentifier (preferred) or bundleIdentifier from the returned SBApplication.
static NSString *ADFrontBundle(id sb) {
    SEL frontSel = NSSelectorFromString(@"_accessibilityFrontMostApplication");
    if (sb == nil || ![sb respondsToSelector:frontSel]) return nil;
    id app = ((id (*)(id, SEL))objc_msgSend)(sb, frontSel);
    if (app == nil) return nil;

    // A backgrounded app can still be reported as "frontmost" on iOS 6.
    // isSuspended is the cheap in-process liveness gate.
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
static BOOL (*origShouldAssistant)(id, SEL);
static BOOL (*origShouldVoiceControl)(id, SEL);

// Set the gate BEFORE the original runs so any synchronous Siri predicate query
// inside SpringBoard already sees it. The original is always called.
static void ADMenuDown(id self, SEL _cmd, void *event) {
    if (ADOff()) {
        gDownInOurApp = NO;
    } else {
        gDownInOurApp = ADIsOurAppFront(self);
    }
    if (origMenuDown) origMenuDown(self, _cmd, event);
    if (gDownInOurApp) ADLog("down in our app");
}

// Original first; then stop PTT; always clear the gate.
static void ADMenuUp(id self, SEL _cmd, void *event) {
    if (origMenuUp) origMenuUp(self, _cmd, event);
    if (gPTT) {
        gPTT = NO;
        notify_post(AD_STOP);
        ADLog("up -> ptt.stop");
    }
    gDownInOurApp = NO;
}

// SpringBoard calls this itself once the native hold time expires. No custom timer.
static void ADMenuHeld(id self, SEL _cmd) {
    if (!ADOff() && gDownInOurApp) {
        gPTT = YES;
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
        notify_post(AD_START);
        ADLog("held -> ptt.start");
    }
    if (origMenuHeld) origMenuHeld(self, _cmd);
}

static BOOL ADShouldAssistant(id self, SEL _cmd) {
    if (!ADOff() && (gDownInOurApp || gPTT)) {
        ADLog("suppress Siri predicate");
        return NO;
    }
    return origShouldAssistant ? origShouldAssistant(self, _cmd) : NO;
}

static BOOL ADShouldVoiceControl(id self, SEL _cmd) {
    if (!ADOff() && (gDownInOurApp || gPTT)) {
        ADLog("suppress VoiceControl predicate");
        return NO;
    }
    return origShouldVoiceControl ? origShouldVoiceControl(self, _cmd) : NO;
}

__attribute__((constructor)) static void VoiceMicInit(void) {
    gLogFd = open(AD_LOG, O_WRONLY | O_CREAT | O_APPEND, 0644);
    ADLog("=== loaded pid=%d ===", (int)getpid());

    Class sb = objc_getClass("SpringBoard");
    if (sb) {
        MSHookMessageEx(sb, @selector(menuButtonDown:), (IMP)ADMenuDown, (IMP *)&origMenuDown);
        MSHookMessageEx(sb, @selector(menuButtonUp:), (IMP)ADMenuUp, (IMP *)&origMenuUp);
        MSHookMessageEx(sb, NSSelectorFromString(@"_menuButtonWasHeld"),
                        (IMP)ADMenuHeld, (IMP *)&origMenuHeld);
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
}
