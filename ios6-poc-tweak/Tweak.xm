// VoiceMic Step-1 SpringBoard tweak (iOS 6.1.3, armv7).
// Probe-verified real selectors (see .evidence/step1/probe-ios6.1.3.log):
//   SpringBoard -menuButtonDown: / -menuButtonUp: (GSEventRef)
//   SpringBoard -quitTopApplication: (the actual return-to-home action)
//   +[SBAssistantController shouldEnterAssistant]
//   +[SBVoiceControlAlert shouldEnterVoiceControl]
//   SBVoiceControlController -handleHomeButtonHeld (calls the VC predicate)
// Safety: OFF wins first. menu down/up ALWAYS reach the original first, on every
// path. Suppression is action-level only, gated to "our app front + PTT active";
// quitTopApplication is suppressed only inside the one up call that ends PTT.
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
#import <dlfcn.h>

#define AD_OFF       "/var/mobile/agentdeck_tweak.off"
#define AD_BUNDLE    @"com.he2000.voicemic"
#define AD_DOWN      "com.he2000.voicemic.home.down"
#define AD_UP        "com.he2000.voicemic.home.up"
#define AD_START     "com.he2000.voicemic.ptt.start"
#define AD_STOP      "com.he2000.voicemic.ptt.stop"
#define AD_HOLD      0.28
#define AD_MAX_HOLD  15.0
#define AD_LOG       "/var/mobile/voicemic_tweak.log"
#define AD_LOG_MAX   (128 * 1024)

static BOOL gArmed = NO, gPTT = NO;
static NSTimeInterval gDownAt = 0;
static NSUInteger gGeneration = 0;
static int gLogFd = -1;
static size_t gLogBytes = 0;

static void ADLogLine(const char *fmt, ...) {
    if (gLogFd < 0 || gLogBytes > AD_LOG_MAX) return;
    char buf[320]; va_list ap; va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf) - 2, fmt, ap); va_end(ap);
    if (n <= 0) return; if (n > (int)sizeof(buf) - 2) n = (int)sizeof(buf) - 2;
    buf[n++] = '\n';
    ssize_t w = write(gLogFd, buf, (size_t)n); if (w > 0) gLogBytes += (size_t)w;
}

static BOOL ADOff(void) { struct stat st; return stat(AD_OFF, &st) == 0; }

static NSString *ADFrontBundle(void) {
    static NSString *(*copyFront)(void) = NULL;
    static BOOL looked = NO;
    if (!looked) {
        looked = YES;
        copyFront = (NSString *(*)(void))dlsym(RTLD_DEFAULT,
            "SBSCopyFrontmostApplicationDisplayIdentifier");
    }
    if (copyFront) { NSString *s = copyFront(); if (s) return s; }
    return nil;
}

static BOOL ADShouldEngage(void) {
    if (ADOff()) return NO;
    return [ADFrontBundle() isEqualToString:AD_BUNDLE];
}

static void ADStopPTT(const char *why) {
    if (!gPTT) return;
    gPTT = NO;
    notify_post(AD_STOP);
    ADLogLine("PTT stop (%s)", why);
}

static void ADReset(const char *why) {
    gGeneration++;
    if (gPTT) ADStopPTT(why);
    gArmed = NO;
    gDownAt = 0;
}

static void ADWatchdog(NSUInteger gen) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(AD_MAX_HOLD * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gen == gGeneration && (gPTT || gArmed)) {
            ADLogLine("watchdog fired");
            ADReset("watchdog");
        }
    });
}

static void ADScheduleHold(NSUInteger gen) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(AD_HOLD * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gen != gGeneration || !gArmed || gPTT || !ADShouldEngage()) return;
        gPTT = YES;
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
        notify_post(AD_START);
        ADLogLine("PTT start after %.0f ms", AD_HOLD * 1000.0);
    });
}

#pragma mark - hooks
static void (*origMenuDown)(id, SEL, void *);
static void (*origMenuUp)(id, SEL, void *);
static void (*origQuitTop)(id, SEL, void *);
static BOOL (*origShouldAssistant)(id, SEL);
static BOOL (*origShouldVoiceControl)(id, SEL);

static BOOL ADShouldAssistant(id self, SEL _cmd) {
    if (ADShouldEngage()) { ADLogLine("Siri predicate -> NO"); return NO; }
    return origShouldAssistant ? origShouldAssistant(self, _cmd) : NO;
}
static BOOL ADShouldVoiceControl(id self, SEL _cmd) {
    if (ADShouldEngage()) { ADLogLine("VoiceControl predicate -> NO"); return NO; }
    return origShouldVoiceControl ? origShouldVoiceControl(self, _cmd) : NO;
}
static void ADQuitTop(id self, SEL _cmd, void *event) {
    // Only the up call that ends our PTT is suppressed; all other paths pass.
    if (gPTT && ADShouldEngage()) {
        ADLogLine("suppressed quitTopApplication during PTT release");
        return;
    }
    if (origQuitTop) origQuitTop(self, _cmd, event);
}
static void ADMenuDown(id self, SEL _cmd, void *event) {
    if (origMenuDown) origMenuDown(self, _cmd, event);   // ALWAYS first
    if (ADOff()) { ADReset("off"); return; }
    if (!ADShouldEngage()) return;
    NSUInteger gen = ++gGeneration;
    gArmed = YES;
    gDownAt = [NSDate timeIntervalSinceReferenceDate];
    notify_post(AD_DOWN);
    ADLogLine("down");
    ADScheduleHold(gen);
    ADWatchdog(gen);
}
static void ADMenuUp(id self, SEL _cmd, void *event) {
    if (origMenuUp) origMenuUp(self, _cmd, event);       // ALWAYS first
    if (ADOff()) { ADReset("off"); return; }
    NSTimeInterval held = gDownAt > 0
        ? ([NSDate timeIntervalSinceReferenceDate] - gDownAt) : 0;
    notify_post(AD_UP);
    ADLogLine("up held=%.0fms ptt=%d", held * 1000.0, (int)gPTT);
    ADReset("up");
}

__attribute__((constructor)) static void VoiceMicTweakInit(void) {
    gLogFd = open(AD_LOG, O_WRONLY | O_CREAT | O_APPEND, 0644);
    ADLogLine("=== VoiceMic tweak loaded pid=%d ===", (int)getpid());
    Class sb = objc_getClass("SpringBoard");
    if (sb) {
        MSHookMessageEx(sb, @selector(menuButtonDown:), (IMP)ADMenuDown, (IMP *)&origMenuDown);
        MSHookMessageEx(sb, @selector(menuButtonUp:), (IMP)ADMenuUp, (IMP *)&origMenuUp);
        MSHookMessageEx(sb, NSSelectorFromString(@"quitTopApplication:"),
                        (IMP)ADQuitTop, (IMP *)&origQuitTop);
        ADLogLine("hooked down=%p up=%p quit=%p", origMenuDown, origMenuUp, origQuitTop);
    }
    Class ac = objc_getClass("SBAssistantController");
    if (ac) {
        SEL s = NSSelectorFromString(@"shouldEnterAssistant");
        if (class_getClassMethod(ac, s)) {
            MSHookMessageEx(object_getClass((id)ac), s,
                            (IMP)ADShouldAssistant, (IMP *)&origShouldAssistant);
            ADLogLine("hooked +shouldEnterAssistant");
        }
    }
    Class va = objc_getClass("SBVoiceControlAlert");
    if (va) {
        SEL s = NSSelectorFromString(@"shouldEnterVoiceControl");
        if (class_getClassMethod(va, s)) {
            MSHookMessageEx(object_getClass((id)va), s,
                            (IMP)ADShouldVoiceControl, (IMP *)&origShouldVoiceControl);
            ADLogLine("hooked +shouldEnterVoiceControl");
        }
    }
}
