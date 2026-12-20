#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>

@class ADRecorder;

@protocol ADRecorderDelegate <NSObject>
- (void)recorderDidStart:(ADRecorder *)recorder;
- (void)recorderDidStop:(ADRecorder *)recorder
              bytes:(NSUInteger)bytes
           duration:(NSTimeInterval)duration
           peakLevel:(float)peak;
- (void)recorderDidUpdateLevel:(float)level elapsed:(NSTimeInterval)elapsed;
// Called on the main thread with exactly the PCM that was just captured, so the
// app can forward ~50 ms slices to the PC without touching the recorder buffer.
- (void)recorderDidStreamPCM:(NSData *)pcm;
- (void)recorderDidFail:(ADRecorder *)recorder message:(NSString *)message;
@end

// 16 kHz / 16-bit / mono PCM captured by AudioQueue into memory.
// Also exposes a 44-byte-header WAV built on demand for AVAudioPlayer.
@interface ADRecorder : NSObject
@property (nonatomic, weak) id<ADRecorderDelegate> delegate;
@property (nonatomic, readonly) BOOL recording;
@property (nonatomic, readonly) NSTimeInterval duration;
@property (nonatomic, readonly) NSUInteger byteCount;
@property (nonatomic, readonly) float peakLevel;
- (BOOL)start;
- (void)stop;
- (NSData *)wavData;
- (void)discard;
@end
