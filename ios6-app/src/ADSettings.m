#import "ADSettings.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/stat.h>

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

NSDictionary *ADDefaultPrefs(void) {
    return @{
        ADKeyPCHost: ADDefaultHost,
        ADKeyPCPort: @(ADDefaultPort),
        ADKeyDeviceName: ADDefaultDeviceName,
        ADKeyTriggerMode: @(ADTriggerModeHold),
        ADKeyScreenAlwaysOn: @NO,
        ADKeyHapticOnStart: @YES,
        ADKeySoundOnStart: @NO,
        ADKeyTweakEnabled: @YES,
        ADKeyKeepLastRecording: @YES,
    };
}

NSDictionary *ADLoadPrefs(void) {
    NSMutableDictionary *out = [NSMutableDictionary dictionaryWithDictionary:ADDefaultPrefs()];
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:ADPrefsPath];
    if ([saved isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in [out allKeys]) {
            id value = [saved objectForKey:key];
            if (value != nil && value != [NSNull null]) {
                [out setObject:value forKey:key];
            }
        }
    }
    return out;
}

void ADSavePrefs(NSDictionary *prefs) {
    NSString *dir = [ADPrefsPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    [prefs writeToFile:ADPrefsPath atomically:YES];
    // Both processes run as users that can read the file, but the app may have
    // created it with a restrictive umask.
    chmod([ADPrefsPath fileSystemRepresentation], 0644);

    // Tell the tweak (a different process) that it should re-read.
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)ADNotifySettingsChanged,
                                         NULL, NULL, true);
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
    // The protocol caps this at 128 bytes; clip here so the handshake cannot be
    // rejected for length.
    if (trimmed.length > 64) trimmed = [trimmed substringToIndex:64];
    return trimmed;
}

ADTriggerMode ADSanitizeTriggerMode(NSInteger mode) {
    if (mode < ADTriggerModeHold || mode > ADTriggerModeTouch) return ADTriggerModeHold;
    return (ADTriggerMode)mode;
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
