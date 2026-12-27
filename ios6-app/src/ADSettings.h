//
//  ADSettings.h — the single source of truth shared by the app and the tweak.
//
//  Both halves read the same NSUserDefaults domain, so a change made in the
//  settings screen takes effect on the next Home-key event without a restart.
//  The tweak is a separate process: it reads through `ADSettingsSnapshot`,
//  which is deliberately a plain struct with no allocation on the hot path.
//

#import <Foundation/Foundation.h>

/// How the Home key (or the screen) starts and stops a recording.
typedef NS_ENUM(NSInteger, ADTriggerMode) {
    /// Hold Home to talk, release to stop. Uses SpringBoard's own hold timer.
    ADTriggerModeHold = 0,
    /// Tap Home to start, tap again to stop. Only while this app is frontmost.
    ADTriggerModeToggle = 1,
    /// Home key is never intercepted; only the on-screen button records.
    ADTriggerModeTouch = 2,
};

extern NSString *const ADPrefsSuite;

extern NSString *const ADKeyPCHost;
extern NSString *const ADKeyPCPort;
extern NSString *const ADKeyDeviceName;
extern NSString *const ADKeyTriggerMode;
extern NSString *const ADKeyScreenAlwaysOn;
extern NSString *const ADKeyHapticOnStart;
extern NSString *const ADKeySoundOnStart;
extern NSString *const ADKeyTweakEnabled;
extern NSString *const ADKeyKeepLastRecording;
/// Software microphone gain in dB (0 / 3 / 6 / 9 / 12 / 15).
extern NSString *const ADKeyMicGainDb;
/// AVAudioSession mode: 0 = Default, 1 = Measurement, 2 = VoiceChat.
extern NSString *const ADKeyAudioSessionMode;
/// When screen-always-on is enabled, dim the screen with an in-app overlay
/// after idle so accidental touches do not trigger controls.
extern NSString *const ADKeyDimWhenIdle;

/// Darwin notification the app posts when a setting the tweak cares about
/// changed, so the tweak can re-read without polling.
extern NSString *const ADNotifySettingsChanged;
/// Posted by the tweak on Home down / up (informational, for the app log).
extern NSString *const ADNotifyHomeDown;
extern NSString *const ADNotifyHomeUp;
/// Posted by the tweak to start / stop a hold-mode recording.
extern NSString *const ADNotifyPTTStart;
extern NSString *const ADNotifyPTTStop;
/// Posted by the tweak when a toggle-mode tap should flip recording state.
extern NSString *const ADNotifyToggleFlip;
/// Posted by the tweak when it deliberately refused to act, with the reason
/// available through `ADLastRefusalReason()`.
extern NSString *const ADNotifyRefused;

/// Path of the tweak kill switch. While this file exists the tweak does nothing
/// at all and every hook calls straight through to the original.
extern NSString *const ADTweakOffPath;

/// Reads the whole configuration. Safe to call from any thread.
NSDictionary *ADLoadPrefs(void);
void ADSavePrefs(NSDictionary *prefs);

/// Merges only `changes` into the latest on-disk configuration. Keys that other
/// components maintain (for example the stable `deviceId` written by
/// ADNetClient) are preserved, so a settings screen that was opened before an
/// external change cannot overwrite it on exit.
void ADMergePrefs(NSDictionary *changes);

/// Returns the stable device identity stored in the shared plist, generating
/// and persisting one on first use. Persisting it is bookkeeping, not a user
/// setting: this never posts `ADNotifySettingsChanged` and never touches the
/// other keys in the file. Safe to call from any thread.
NSString *ADEnsureDeviceId(void);

/// Defaults for keys the user has never set.
NSDictionary *ADDefaultPrefs(void);

/// The subset of the configuration the tweak needs, read in one pass.
typedef struct {
    /// 0 = hold, 1 = toggle, 2 = touch.
    int triggerMode;
    /// False when the user turned the tweak off in the app.
    bool enabled;
    /// True while the kill-switch file exists.
    bool killed;
} ADSettingsSnapshot;

ADSettingsSnapshot ADReadSettingsSnapshot(void);

/// Clamps whatever came out of preferences into something usable. A corrupt
/// plist must never be able to point the socket at garbage or pick a mode that
/// does not exist.
NSString *ADSanitizeHost(NSString *host);
BOOL ADIsValidIPv4Host(NSString *host);
NSInteger ADSanitizePort(NSInteger port);
NSString *ADSanitizeDeviceName(NSString *name);
ADTriggerMode ADSanitizeTriggerMode(NSInteger mode);
NSInteger ADSanitizeMicGainDb(NSInteger gainDb);
NSInteger ADSanitizeAudioSessionMode(NSInteger mode);
NSString *ADAudioSessionModeTitle(NSInteger mode);

/// One-line description of a trigger mode, for the UI.
NSString *ADTriggerModeTitle(ADTriggerMode mode);
NSString *ADTriggerModeDetail(ADTriggerMode mode);
