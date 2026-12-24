//
//  ADRecorder.h — 16 kHz / 16-bit / mono capture via AudioQueue.
//

#import <Foundation/Foundation.h>

@class ADRecorder;

@protocol ADRecorderDelegate <NSObject>
- (void)recorderDidStart:(ADRecorder *)recorder;
- (void)recorderDidStop:(ADRecorder *)recorder bytes:(NSUInteger)bytes
              duration:(NSTimeInterval)duration peakLevel:(float)peak;
- (void)recorderDidStreamPCM:(NSData *)pcm;
- (void)recorderDidUpdateLevel:(float)level elapsed:(NSTimeInterval)elapsed;
- (void)recorderDidFail:(ADRecorder *)recorder message:(NSString *)message;
@optional
/// Called alongside `recorderDidUpdateLevel:` when any sample clipped prior
/// to soft limiting.
- (void)recorderDidUpdateRMS:(float)rms clipped:(BOOL)clipped elapsed:(NSTimeInterval)elapsed;
@end

@interface ADRecorder : NSObject

@property (nonatomic, weak) id<ADRecorderDelegate> delegate;
@property (nonatomic, readonly) BOOL recording;
@property (nonatomic, readonly) NSTimeInterval duration;
@property (nonatomic, readonly) NSUInteger byteCount;
@property (nonatomic, readonly) float peakLevel;
@property (nonatomic, readonly) float rmsLevel;
/// Last time an AudioQueue buffer arrived (since reference date). Used by the
/// capture stall watchdog.
@property (nonatomic, readonly) NSTimeInterval lastBufferAt;
/// Software input gain in dB (0 / 3 / 6 / 9 / 12 / 15).
@property (nonatomic, assign) NSInteger gainDb;
/// AVAudioSession mode index: 0 = Default, 1 = Measurement, 2 = VoiceChat.
@property (nonatomic, assign) NSInteger sessionMode;

- (BOOL)start;
- (void)stop;
/// Checks whether the active AudioQueue stopped delivering buffers (>3.0 s)
/// and fails the capture cleanly if stalled. Returns YES if a stall fired.
- (BOOL)checkWatchdog;

/// The last capture as a canonical 44-byte-header WAV.
- (NSData *)wavData;

/// Drops the buffered audio without touching the session.
- (void)discard;

@end
