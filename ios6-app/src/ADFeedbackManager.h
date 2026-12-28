//
//  ADFeedbackManager.h — low-latency haptics and synthesized PCM sound cues
//  compatible with iOS 6.1.3 (iPhone 4s / armv7).
//

#import <Foundation/Foundation.h>

@interface ADFeedbackManager : NSObject

+ (instancetype)sharedManager;

- (void)reloadPrefs;
- (void)setHapticEnabled:(BOOL)enabled;
- (void)setSoundEnabled:(BOOL)enabled;

@property (nonatomic, readonly) BOOL hapticEnabled;
@property (nonatomic, readonly) BOOL soundEnabled;

- (void)playCommaFeedbackAllowSound:(BOOL)allowSound;
- (void)playPeriodFeedbackAllowSound:(BOOL)allowSound;
- (void)playFunctionKeyFeedbackAllowSound:(BOOL)allowSound;
- (void)playRecordStartFeedback;
- (void)playRecordStopFeedback;
- (void)playCancelThresholdFeedbackAllowSound:(BOOL)allowSound;
- (void)playCancelConfirmFeedback;
- (void)playImageSuccessFeedback;
- (void)playImageClipboardFeedback;
- (void)playErrorFeedbackAllowSound:(BOOL)allowSound;

- (BOOL)shouldDelayCaptureForStartSound;

@end
