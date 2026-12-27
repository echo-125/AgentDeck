#import "ADSettings.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/stat.h>
#import <pthread.h>
#import <stdlib.h>

NSString *const ADPrefsSuite = @"com.he2000.agentdeck";

NSString *const ADKeyPCHost = @"pcHost";
NSString *const ADKeyPCPort = @"pcPort";
NSString *const ADKeyDeviceName = @"deviceName";
NSString *const ADKeyTriggerMode = @"triggerMode";
NSString *const ADKeyScreenAlwaysOn = @"screenAlwaysOn";
NSString *const ADKeyHapticOnStart = @"hapticOnStart";
NSString *const ADKeySoundOnStart = @"soundOnStart";
NSString *const ADKeyTweakEnabled = @"tweakEnabled";
NSString *const ADKeyKeepLastRecording = @"keepLastRecording";
NSString *const ADKeyMicGainDb = @"micGainDb";
NSString *const ADKeyAudioSessionMode = @"audioSessionMode";
NSString *const ADKeyDimWhenIdle = @"dimWhenIdle";

NSString *const ADNotifySettingsChanged = @"com.he2000.agentdeck.settings.changed";
NSString *const ADNotifyHomeDown = @"com.he2000.agentdeck.home.down";
NSString *const ADNotifyHomeUp = @"com.he2000.agentdeck.home.up";
NSString *const ADNotifyPTTStart = @"com.he2000.agentdeck.ptt.start";
NSString *const ADNotifyPTTStop = @"com.he2000.agentdeck.ptt.stop";
NSString *const ADNotifyToggleFlip = @"com.he2000.agentdeck.toggle.flip";
NSString *const ADNotifyRefused = @"com.he2000.agentdeck.refused";

NSString *const ADTweakOffPath = @"/var/mobile/agentdeck_tweak.off";

/// The last host the PoC was verified against. Kept as the default so an
/// upgrade in place keeps working without retyping the address.
static NSString *const ADDefaultHost = @"192.168.1.100";
static const NSInteger ADDefaultPort = 7801;
static NSString *const ADDefaultDeviceName = @"iPhone 4s";

/// Shared preferences file.
///
/// `-[NSUserDefaults initWithSuiteName:]` does not exist on iOS 6 (it arrived in
/// iOS 7), and the app and SpringBoard are different processes with different
/// containers anyway. So both halves read and write this one plist directly:
/// the app owns it, the tweak only reads it, and the file lives somewhere both
/// can reach.
static NSString *const ADPrefsPath = @"/var/mobile/Library/Preferences/com.he2000.agentdeck.plist";

NSString *ADPrefsFilePath(void) {
    return ADPrefsPath;
}

/// Serialises every in-process read/modify/write of the shared plist. A
/// recursive lock is used because the helpers below call each other.
static NSRecursiveLock *ADPrefsLock(void) {
    static NSRecursiveLock *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [[NSRecursiveLock alloc] init];
    });
    return lock;
}

NSDictionary *ADDefaultPrefs(void) {
    return @{
        ADKeyPCHost: ADDefaultHost,
        ADKeyPCPort: @(ADDefaultPort),
        ADKeyDeviceName: ADDefaultDeviceName,
        ADKeyTriggerMode: @(ADTriggerModeHold),
        ADKeyScreenAlwaysOn: @NO,
        ADKeyHapticOnStart: @YES,
        ADKeySoundOnStart: @YES,
        ADKeyTweakEnabled: @YES,
        ADKeyKeepLastRecording: @YES,
        ADKeyMicGainDb: @0,
        ADKeyAudioSessionMode: @0,
        ADKeyDimWhenIdle: @NO,
    };
}

/// Reads only what is actually on disk (defaults are not filled in).
static NSDictionary *ADReadSavedPrefsLocked(void) {
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:ADPrefsPath];
    if (![saved isKindOfClass:[NSDictionary class]]) return nil;
    return saved;
}

/// Writes `prefs` as the whole file. Must be called with ADPrefsLock held.
/// `notify` is NO for internal bookkeeping such as the device identity.
static BOOL ADWritePrefsLocked(NSDictionary *prefs, BOOL notify) {
    if (![prefs isKindOfClass:[NSDictionary class]]) return NO;
    NSString *dir = [ADPrefsPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    BOOL ok = [prefs writeToFile:ADPrefsPath atomically:YES];
    if (!ok) return NO;
    // Both processes run as users that can read the file, but the app may have
    // created it with a restrictive umask.
    chmod([ADPrefsPath fileSystemRepresentation], 0644);

    if (notify) {
        // Tell the tweak (a different process) that it should re-read.
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)ADNotifySettingsChanged,
                                             NULL, NULL, true);
    }
    return YES;
}

NSDictionary *ADLoadPrefs(void) {
    [ADPrefsLock() lock];
    NSMutableDictionary *out = [NSMutableDictionary dictionaryWithDictionary:ADDefaultPrefs()];
    NSDictionary *saved = ADReadSavedPrefsLocked();
    // Merge everything that is on disk, not only the keys with defaults:
    // `deviceId` (and any future key) must survive a settings save.
    for (id key in saved) {
        if (![key isKindOfClass:[NSString class]]) continue;
        id value = [saved objectForKey:key];
        if (value != nil && ![value isKindOfClass:[NSNull class]]) {
            [out setObject:value forKey:key];
        }
    }
    NSDictionary *result = [out copy];
    [ADPrefsLock() unlock];
    return result;
}

void ADSavePrefs(NSDictionary *prefs) {
    if (![prefs isKindOfClass:[NSDictionary class]]) return;
    [ADPrefsLock() lock];
    ADWritePrefsLocked(prefs, YES);
    [ADPrefsLock() unlock];
}

void ADMergePrefs(NSDictionary *changes) {
    if (![changes isKindOfClass:[NSDictionary class]] || changes.count == 0) return;
    [ADPrefsLock() lock];
    // Start from the latest on-disk state (including keys we do not know
    // about), then apply only what the caller actually changed.
    NSDictionary *latest = ADLoadPrefs();
    NSMutableDictionary *merged = [NSMutableDictionary dictionaryWithDictionary:latest];
    for (id key in changes) {
        if (![key isKindOfClass:[NSString class]]) continue;
        id value = [changes objectForKey:key];
        if (value != nil && ![value isKindOfClass:[NSNull class]]) {
            [merged setObject:value forKey:key];
        }
    }
    ADWritePrefsLocked(merged, YES);
    [ADPrefsLock() unlock];
}

NSString *ADEnsureDeviceId(void) {
    static NSString *cached = nil;
    [ADPrefsLock() lock];
    if (cached != nil && cached.length > 0) {
        NSString *result = cached;
        [ADPrefsLock() unlock];
        return result;
    }
    NSDictionary *saved = ADReadSavedPrefsLocked();
    id existing = [saved objectForKey:@"deviceId"];
    if ([existing isKindOfClass:[NSString class]] && [(NSString *)existing length] > 0) {
        cached = [existing copy];
        NSString *result = cached;
        [ADPrefsLock() unlock];
        return result;
    }
    NSString *generated = [NSString stringWithFormat:@"iphone4s-%08x",
                           (unsigned)(arc4random() & 0xFFFFFFFF)];
    // Preserve every other key that is already in the file; fill in defaults
    // only in memory, never in the file.
    NSMutableDictionary *raw = saved ? [NSMutableDictionary dictionaryWithDictionary:saved]
                                     : [NSMutableDictionary dictionary];
    [raw setObject:generated forKey:@"deviceId"];
    // Bookkeeping must not look like a user setting change: no Darwin post.
    ADWritePrefsLocked(raw, NO);
    cached = generated;
    NSString *result = cached;
    [ADPrefsLock() unlock];
    return result;
}

ADSettingsSnapshot ADReadSettingsSnapshot(void) {
    NSDictionary *prefs = ADLoadPrefs();
    ADSettingsSnapshot snap;
    snap.triggerMode = (int)ADSanitizeTriggerMode([[prefs objectForKey:ADKeyTriggerMode] integerValue]);
    snap.enabled = [[prefs objectForKey:ADKeyTweakEnabled] boolValue];
    snap.killed = [[NSFileManager defaultManager] fileExistsAtPath:ADTweakOffPath];
    return snap;
}

NSString *ADSanitizeHost(NSString *host) {
    if (![host isKindOfClass:[NSString class]]) return ADDefaultHost;
    NSString *trimmed = [host stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // An IPv4 literal is all this client ever needs. Anything else (a hostname,
    // a stray path, an empty string) falls back to the default rather than
    // letting `getaddrinfo` block on a DNS lookup for garbage.
    NSArray *parts = [trimmed componentsSeparatedByString:@"."];
    if (parts.count != 4) return ADDefaultHost;
    for (NSString *p in parts) {
        if (p.length == 0 || p.length > 3) return ADDefaultHost;
        for (NSUInteger i = 0; i < p.length; i++) {
            unichar c = [p characterAtIndex:i];
            if (c < '0' || c > '9') return ADDefaultHost;
        }
        if ([p integerValue] > 255) return ADDefaultHost;
    }
    return trimmed;
}

NSInteger ADSanitizePort(NSInteger port) {
    if (port < 1 || port > 65535) return ADDefaultPort;
    return port;
}

NSString *ADSanitizeDeviceName(NSString *name) {
    if (![name isKindOfClass:[NSString class]]) return ADDefaultDeviceName;
    NSString *trimmed = [name stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return ADDefaultDeviceName;
    // The wire format caps the name at 128 UTF-8 *bytes* (and the server clips
    // to 128 characters). Clipping by UTF-16 units either lets a Chinese name
    // exceed the byte budget or splits a surrogate pair; walk composed
    // character sequences and stop before the next one would overflow.
    const NSUInteger maxBytes = 128;
    if ([trimmed lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= maxBytes) return trimmed;
    NSMutableString *out = [NSMutableString string];
    NSUInteger used = 0;
    NSUInteger idx = 0;
    while (idx < trimmed.length) {
        NSRange r = [trimmed rangeOfComposedCharacterSequenceAtIndex:idx];
        if (r.length == 0) break;
        NSString *ch = [trimmed substringWithRange:r];
        NSUInteger bytes = [ch lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (bytes == 0) bytes = 1; // un-encodable units: count conservatively
        if (used + bytes > maxBytes) break;
        [out appendString:ch];
        used += bytes;
        idx = NSMaxRange(r);
    }
    // A name consisting solely of over-long clusters falls back to the default.
    if (out.length == 0) return ADDefaultDeviceName;
    return out;
}

ADTriggerMode ADSanitizeTriggerMode(NSInteger mode) {
    if (mode < ADTriggerModeHold || mode > ADTriggerModeTouch) return ADTriggerModeHold;
    return (ADTriggerMode)mode;
}

NSInteger ADSanitizeMicGainDb(NSInteger gainDb) {
    if (gainDb < 0) return 0;
    if (gainDb > 15) return 15;
    // Snap to nearest 3 dB preset step: 0, 3, 6, 9, 12, 15.
    return ((gainDb + 1) / 3) * 3;
}

NSInteger ADSanitizeAudioSessionMode(NSInteger mode) {
    if (mode < 0 || mode > 2) return 0;
    return mode;
}

NSString *ADAudioSessionModeTitle(NSInteger mode) {
    switch (ADSanitizeAudioSessionMode(mode)) {
        case 1:  return @"Measurement";
        case 2:  return @"VoiceChat";
        default: return @"Default";
    }
}

NSString *ADTriggerModeTitle(ADTriggerMode mode) {
    switch (mode) {
        case ADTriggerModeHold:   return @"长按 Home 键";
        case ADTriggerModeToggle: return @"短按 Home 键开关";
        case ADTriggerModeTouch:  return @"仅触屏";
    }
    return @"长按 Home 键";
}

NSString *ADTriggerModeDetail(ADTriggerMode mode) {
    switch (mode) {
        case ADTriggerModeHold:
            return @"按住 Home 说话，松手停止并发送";
        case ADTriggerModeToggle:
            return @"在本 App 前台时，短按一下开始，再短按一下停止";
        case ADTriggerModeTouch:
            return @"完全不劫持 Home 键，只用屏幕上的按钮";
    }
    return @"";
}
