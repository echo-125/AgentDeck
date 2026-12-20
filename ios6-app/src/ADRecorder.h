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
@end

@interface ADRecorder : NSObject

@property (nonatomic, weak) id<ADRecorderDelegate> delegate;
@property (nonatomic, readonly) BOOL recording;
@property (nonatomic, readonly) NSTimeInterval duration;
@property (nonatomic, readonly) NSUInteger byteCount;
@property (nonatomic, readonly) float peakLevel;

- (BOOL)start;
- (void)stop;

/// The last capture as a canonical 44-byte-header WAV.
- (NSData *)wavData;

/// Drops the buffered audio without touching the session.
- (void)discard;

@end
