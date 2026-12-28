//
//  ADFeedbackManager.m — low-latency haptics (via dlsym
//  AudioServicesPlaySystemSoundWithVibration with fallback) and tiny generated
//  PCM WAV cues registered as SystemSoundIDs.
//

#import "ADFeedbackManager.h"
#import "ADSettings.h"
#import <AudioToolbox/AudioToolbox.h>
#import <dlfcn.h>
#import <math.h>
#import <stdint.h>
#import <string.h>

typedef void (*ADVibratePatternFn)(SystemSoundID soundID, CFTypeRef arg, CFDictionaryRef pattern);

static const double kADSampleRate = 22050.0;
static const double kADTwoPi = 6.28318530717958647692;

static NSData *ADMakeWavFromSamples(const int16_t *samples, NSUInteger count) {
    uint32_t pcmBytes = (uint32_t)(count * sizeof(int16_t));
    uint32_t chunkSize = 36u + pcmBytes;
    uint32_t fmtSize = 16u;
    uint16_t audioFormat = 1u;
    uint16_t channels = 1u;
    uint32_t sampleRate = (uint32_t)kADSampleRate;
    uint32_t byteRate = sampleRate * 2u;
    uint16_t blockAlign = 2u;
    uint16_t bitsPerSample = 16u;

    NSMutableData *wav = [NSMutableData dataWithCapacity:44u + pcmBytes];
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&chunkSize length:4];
    [wav appendBytes:"WAVEfmt " length:8];
    [wav appendBytes:&fmtSize length:4];
    [wav appendBytes:&audioFormat length:2];
    [wav appendBytes:&channels length:2];
    [wav appendBytes:&sampleRate length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&blockAlign length:2];
    [wav appendBytes:&bitsPerSample length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&pcmBytes length:4];
    if (pcmBytes > 0) {
        [wav appendBytes:samples length:pcmBytes];
    }
    return wav;
}

static int16_t ADClampSample(double x) {
    if (x > 0.98) x = 0.98;
    if (x < -0.98) x = -0.98;
    return (int16_t)(x * 32767.0);
}

/// Generates a crisp mechanical key click with a short resonant drop so
/// comma ("da") and period ("ta") sound subtly distinct when blind-typing.
static NSData *ADGenerateKeyClickWav(double durationMs, double fStart, double fEnd,
                                     double amp, double noiseMix) {
    NSUInteger count = (NSUInteger)(kADSampleRate * (durationMs / 1000.0));
    if (count == 0) count = 1;
    NSMutableData *buf = [NSMutableData dataWithLength:count * sizeof(int16_t)];
    int16_t *out = (int16_t *)buf.mutableBytes;

    double phase = 0.0;
    uint32_t lfsr = 0xACE1u;
    for (NSUInteger i = 0; i < count; i++) {
        double t = (double)i / (double)count;
        double secs = (double)i / kADSampleRate;
        double freq = fStart + (fEnd - fStart) * pow(t, 0.55);
        phase += kADTwoPi * freq / kADSampleRate;

        // Fast attack (0.8 ms) to avoid speaker pop, snappy exponential decay.
        double attack = (secs < 0.0008) ? (secs / 0.0008) : 1.0;
        double decay = exp(-t * 6.5);
        double body = sin(phase) + 0.25 * sin(phase * 2.1);

        // Tiny filtered transient burst in the first ~6 ms for tactile crispness.
        uint32_t lsb = lfsr & 1u;
        lfsr >>= 1;
        if (lsb) lfsr ^= 0xB400u;
        double white = ((double)(lfsr & 0xFFFFu) / 32768.0) - 1.0;
        double clickEnv = exp(-t * 24.0);
        double sample = (body * (1.0 - noiseMix) + white * noiseMix * clickEnv * 2.2)
                        * attack * decay * amp;
        out[i] = ADClampSample(sample);
    }
    return ADMakeWavFromSamples(out, count);
}

/// Generates a short two-note cue (ascending for start, descending for stop,
/// muted low double-blip for error).
static NSData *ADGenerateTwoToneWav(double f1, double d1Ms, double gapMs,
                                    double f2, double d2Ms, double amp,
                                    double harmonicMix) {
    NSUInteger n1 = (NSUInteger)(kADSampleRate * (d1Ms / 1000.0));
    NSUInteger ng = (NSUInteger)(kADSampleRate * (gapMs / 1000.0));
    NSUInteger n2 = (NSUInteger)(kADSampleRate * (d2Ms / 1000.0));
    NSUInteger total = n1 + ng + n2;
    if (total == 0) total = 1;

    NSMutableData *buf = [NSMutableData dataWithLength:total * sizeof(int16_t)];
    int16_t *out = (int16_t *)buf.mutableBytes;
    memset(out, 0, total * sizeof(int16_t));

    double phase = 0.0;
    for (NSUInteger i = 0; i < n1; i++) {
        double t = (double)i / (double)n1;
        double env = sin(M_PI * t);
        env = pow(env, 0.55);
        phase += kADTwoPi * f1 / kADSampleRate;
        double s = (sin(phase) + harmonicMix * sin(phase * 2.0)) * env * amp;
        out[i] = ADClampSample(s);
    }

    phase = 0.0;
    for (NSUInteger i = 0; i < n2; i++) {
        double t = (double)i / (double)n2;
        double env = sin(M_PI * t);
        env = pow(env, 0.50);
        phase += kADTwoPi * f2 / kADSampleRate;
        double s = (sin(phase) + harmonicMix * sin(phase * 2.0)) * env * amp;
        out[n1 + ng + i] = ADClampSample(s);
    }

    return ADMakeWavFromSamples(out, total);
}

@interface ADFeedbackManager () {
    ADVibratePatternFn _vibrateFn;
    BOOL _vibrateLookedUp;
    BOOL _soundsReady;
    SystemSoundID _soundComma;
    SystemSoundID _soundPeriod;
    SystemSoundID _soundFunc;
    SystemSoundID _soundStart;
    SystemSoundID _soundStop;
    SystemSoundID _soundCancelTick;
    SystemSoundID _soundCancelConfirm;
    SystemSoundID _soundError;
}
@property (nonatomic, assign) BOOL hapticEnabled;
@property (nonatomic, assign) BOOL soundEnabled;
@end

@implementation ADFeedbackManager

+ (instancetype)sharedManager {
    static ADFeedbackManager *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[ADFeedbackManager alloc] init];
    });
    return shared;
}

- (id)init {
    self = [super init];
    if (self) {
        _vibrateFn = NULL;
        _vibrateLookedUp = NO;
        _soundsReady = NO;
        _soundComma = 0;
        _soundPeriod = 0;
        _soundFunc = 0;
        _soundStart = 0;
        _soundStop = 0;
        _soundCancelTick = 0;
        _soundCancelConfirm = 0;
        _soundError = 0;
        [self reloadPrefs];
        [self prepareSounds];
    }
    return self;
}

- (void)dealloc {
    [self disposeSound:&_soundComma];
    [self disposeSound:&_soundPeriod];
    [self disposeSound:&_soundFunc];
    [self disposeSound:&_soundStart];
    [self disposeSound:&_soundStop];
    [self disposeSound:&_soundCancelTick];
    [self disposeSound:&_soundCancelConfirm];
    [self disposeSound:&_soundError];
}

- (void)disposeSound:(SystemSoundID *)sid {
    if (*sid != 0) {
        AudioServicesDisposeSystemSoundID(*sid);
        *sid = 0;
    }
}

- (void)reloadPrefs {
    NSDictionary *prefs = ADLoadPrefs();
    self.hapticEnabled = [[prefs objectForKey:ADKeyHapticOnStart] boolValue];
    self.soundEnabled = [[prefs objectForKey:ADKeySoundOnStart] boolValue];
}

- (SystemSoundID)registerWav:(NSData *)wav filename:(NSString *)filename {
    if (wav.length == 0 || filename.length == 0) return 0;
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ad_sfx"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    NSString *path = [dir stringByAppendingPathComponent:filename];
    if (![wav writeToFile:path atomically:YES]) return 0;
    NSURL *url = [NSURL fileURLWithPath:path];
    SystemSoundID sid = 0;
    OSStatus st = AudioServicesCreateSystemSoundID((__bridge CFURLRef)url, &sid);
    return (st == noErr) ? sid : 0;
}

- (void)prepareSounds {
    if (_soundsReady) return;
    _soundsReady = YES;
    // Comma: brighter crisp click ("da").
    _soundComma = [self registerWav:ADGenerateKeyClickWav(36.0, 1280.0, 760.0, 0.56, 0.34)
                           filename:@"ad_comma.wav"];
    // Period: slightly lower grounded click ("ta").
    _soundPeriod = [self registerWav:ADGenerateKeyClickWav(44.0, 860.0, 480.0, 0.62, 0.28)
                            filename:@"ad_period.wav"];
    // Function key (backspace / enter / toggle): subtle tight tick.
    _soundFunc = [self registerWav:ADGenerateKeyClickWav(28.0, 1480.0, 920.0, 0.38, 0.36)
                          filename:@"ad_func.wav"];
    // Start recording: quick ascending two-note chime (~70 ms total).
    _soundStart = [self registerWav:ADGenerateTwoToneWav(587.33, 30.0, 5.0, 880.00, 35.0, 0.48, 0.14)
                           filename:@"ad_rec_start.wav"];
    // Stop recording: quick descending two-note chime (~74 ms total).
    _soundStop = [self registerWav:ADGenerateTwoToneWav(783.99, 32.0, 5.0, 523.25, 37.0, 0.44, 0.10)
                          filename:@"ad_rec_stop.wav"];
    // Cancel threshold crossed: crisp short high warning blip (~26 ms).
    _soundCancelTick = [self registerWav:ADGenerateKeyClickWav(26.0, 980.0, 1340.0, 0.48, 0.22)
                                filename:@"ad_cancel_tick.wav"];
    // Cancel confirmed: clear descending muted abort tone (~82 ms).
    _soundCancelConfirm = [self registerWav:ADGenerateTwoToneWav(440.0, 34.0, 10.0, 260.0, 38.0, 0.46, 0.18)
                                   filename:@"ad_cancel_confirm.wav"];
    // Error: short muted double-blip (~90 ms).
    _soundError = [self registerWav:ADGenerateTwoToneWav(310.0, 38.0, 14.0, 240.0, 38.0, 0.46, 0.26)
                           filename:@"ad_error.wav"];
}

- (void)ensureVibrateSymbol {
    if (_vibrateLookedUp) return;
    _vibrateLookedUp = YES;
    _vibrateFn = (ADVibratePatternFn)dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSoundWithVibration");
}

- (void)playVibePattern:(NSArray *)pattern intensity:(float)intensity allowFallback:(BOOL)allowFallback {
    if (!self.hapticEnabled) return;
    [self ensureVibrateSymbol];
    if (_vibrateFn != NULL) {
        NSDictionary *dict = @{
            @"VibePattern": pattern,
            @"Intensity": @(intensity),
        };
        _vibrateFn(kSystemSoundID_Vibrate, NULL, (__bridge CFDictionaryRef)dict);
    } else if (allowFallback) {
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
    }
}

- (void)playSound:(SystemSoundID)sid fallback:(SystemSoundID)fallback allowSound:(BOOL)allowSound {
    if (!self.soundEnabled || !allowSound) return;
    if (sid != 0) {
        AudioServicesPlaySystemSound(sid);
    } else if (fallback != 0) {
        AudioServicesPlaySystemSound(fallback);
    }
}

- (BOOL)shouldDelayCaptureForStartSound {
    return self.soundEnabled;
}

- (void)playCommaFeedbackAllowSound:(BOOL)allowSound {
    [self playVibePattern:@[ @YES, @35 ] intensity:1.0f allowFallback:NO];
    [self playSound:_soundComma fallback:1104 allowSound:allowSound];
}

- (void)playPeriodFeedbackAllowSound:(BOOL)allowSound {
    [self playVibePattern:@[ @YES, @35 ] intensity:1.0f allowFallback:NO];
    [self playSound:_soundPeriod fallback:1104 allowSound:allowSound];
}

- (void)playFunctionKeyFeedbackAllowSound:(BOOL)allowSound {
    [self playVibePattern:@[ @YES, @30 ] intensity:0.9f allowFallback:NO];
    [self playSound:_soundFunc fallback:1104 allowSound:allowSound];
}

- (void)playRecordStartFeedback {
    // Crisp double-pulse vibration: 30ms on, 35ms off, 25ms on.
    [self playVibePattern:@[ @YES, @30, @NO, @35, @YES, @25 ] intensity:1.0f allowFallback:YES];
    [self playSound:_soundStart fallback:1113 allowSound:YES];
}

- (void)playRecordStopFeedback {
    // Clean single pulse on release/stop.
    [self playVibePattern:@[ @YES, @45 ] intensity:1.0f allowFallback:NO];
    [self playSound:_soundStop fallback:1114 allowSound:YES];
}

- (void)playCancelThresholdFeedbackAllowSound:(BOOL)allowSound {
    // Edge-triggered crisp snap when crossing the 58pt slide-up threshold.
    [self playVibePattern:@[ @YES, @40 ] intensity:1.0f allowFallback:NO];
    [self playSound:_soundCancelTick fallback:1104 allowSound:allowSound];
}

- (void)playCancelConfirmFeedback {
    [self playVibePattern:@[ @YES, @50, @NO, @30, @YES, @35 ] intensity:1.0f allowFallback:NO];
    [self playSound:_soundCancelConfirm fallback:1053 allowSound:YES];
}

- (void)playImageSuccessFeedback {
    [self playVibePattern:@[ @YES, @35, @NO, @30, @YES, @25 ] intensity:1.0f allowFallback:NO];
    [self playSound:_soundStart fallback:1113 allowSound:YES];
}

- (void)playImageClipboardFeedback {
    [self playVibePattern:@[ @YES, @40 ] intensity:0.95f allowFallback:NO];
    [self playSound:_soundComma fallback:1104 allowSound:YES];
}

- (void)playErrorFeedbackAllowSound:(BOOL)allowSound {
    [self playVibePattern:@[ @YES, @85, @NO, @55, @YES, @85 ] intensity:1.0f allowFallback:YES];
    [self playSound:_soundError fallback:1053 allowSound:allowSound];
}

@end
