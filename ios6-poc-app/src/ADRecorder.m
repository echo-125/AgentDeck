#import "ADRecorder.h"
#import <AVFoundation/AVFoundation.h>
#import <math.h>
#import <string.h>

#define AD_SAMPLE_RATE 16000.0
#define AD_MAX_SECONDS 60.0
#define AD_MAX_BYTES ((NSUInteger)(AD_SAMPLE_RATE * 2 * AD_MAX_SECONDS))

@interface ADRecorder () {
    AudioQueueRef _queue;
    AudioQueueBufferRef _buffers[3];
    NSMutableData *_pcm;
    NSTimeInterval _startedAt;
    BOOL _recording;
    BOOL _sessionConfigured;
    float _peak;
    NSTimeInterval _lastDuration;
}
@end

static void ADInputCallback(void *inUserData, AudioQueueRef inAQ,
                            AudioQueueBufferRef inBuffer,
                            const AudioTimeStamp *inStartTime,
                            UInt32 inNumberPacketDescriptions,
                            const AudioStreamPacketDescription *inPacketDescs) {
    ADRecorder *recorder = (__bridge ADRecorder *)inUserData;
    [recorder performSelectorOnMainThread:@selector(_consumeBuffer:)
                               withObject:[NSValue valueWithPointer:inBuffer]
                            waitUntilDone:NO];
}

@implementation ADRecorder

- (id)init {
    self = [super init];
    if (self) {
        _pcm = [[NSMutableData alloc] initWithCapacity:AD_MAX_BYTES];
    }
    return self;
}

- (void)dealloc {
    if (_queue) {
        AudioQueueStop(_queue, true);
        AudioQueueDispose(_queue, true);
        _queue = NULL;
    }
}

- (BOOL)recording { return _recording; }
- (NSTimeInterval)duration {
    if (!_recording) return _lastDuration;
    return [NSDate timeIntervalSinceReferenceDate] - _startedAt;
}
- (NSUInteger)byteCount { return [_pcm length]; }
- (float)peakLevel { return _peak; }

- (BOOL)start {
    if (_recording) return YES;
    [_pcm setLength:0];
    _peak = 0.0f;

    NSError *error = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryRecord error:&error];
    [session setActive:YES error:&error];
    if (error) {
        [self.delegate recorderDidFail:self message:[error localizedDescription]];
        return NO;
    }

    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = AD_SAMPLE_RATE;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mBytesPerPacket = 2;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = 2;
    fmt.mChannelsPerFrame = 1;
    fmt.mBitsPerChannel = 16;

    OSStatus st = AudioQueueNewInput(&fmt, ADInputCallback, (__bridge void *)self,
                                     NULL, kCFRunLoopCommonModes, 0, &_queue);
    if (st != noErr) {
        [self.delegate recorderDidFail:self message:[NSString stringWithFormat:@"AudioQueueNewInput %ld", (long)st]];
        return NO;
    }

    UInt32 bufferBytes = 3200; // 100 ms
    for (int i = 0; i < 3; i++) {
        AudioQueueAllocateBuffer(_queue, bufferBytes, &_buffers[i]);
        AudioQueueEnqueueBuffer(_queue, _buffers[i], 0, NULL);
    }

    _startedAt = [NSDate timeIntervalSinceReferenceDate];
    _recording = YES;
    st = AudioQueueStart(_queue, NULL);
    if (st != noErr) {
        _recording = NO;
        AudioQueueDispose(_queue, true);
        _queue = NULL;
        [self.delegate recorderDidFail:self message:[NSString stringWithFormat:@"AudioQueueStart %ld", (long)st]];
        return NO;
    }
    [self.delegate recorderDidStart:self];
    return YES;
}

- (void)_consumeBuffer:(NSValue *)value {
    if (!_recording) return;
    AudioQueueBufferRef buffer = (AudioQueueBufferRef)[value pointerValue];
    if (buffer == NULL) return;

    NSUInteger room = AD_MAX_BYTES - [_pcm length];
    NSUInteger n = buffer->mAudioDataByteSize;
    if (n > room) n = room;
    if (n > 0) [_pcm appendBytes:buffer->mAudioData length:n];

    const SInt16 *samples = (const SInt16 *)buffer->mAudioData;
    NSUInteger count = n / 2;
    float localPeak = 0.0f;
    for (NSUInteger i = 0; i < count; i++) {
        float v = fabsf((float)samples[i] / 32768.0f);
        if (v > localPeak) localPeak = v;
    }
    if (localPeak > _peak) _peak = localPeak;
    [self.delegate recorderDidUpdateLevel:localPeak elapsed:self.duration];

    // Forward the captured slice for network streaming. The delegate copies it
    // into the socket queue, so we stay off the audio thread.
    if (n > 0) {
        NSData *slice = [NSData dataWithBytes:buffer->mAudioData length:n];
        [self.delegate recorderDidStreamPCM:slice];
    }

    if (_recording && [_pcm length] < AD_MAX_BYTES) {
        AudioQueueEnqueueBuffer(_queue, buffer, 0, NULL);
    } else if ([_pcm length] >= AD_MAX_BYTES) {
        [self stop];
    }
}

- (void)stop {
    if (!_recording) return;
    _recording = NO;
    _lastDuration = [NSDate timeIntervalSinceReferenceDate] - _startedAt;
    if (_queue) {
        AudioQueueStop(_queue, true);
        AudioQueueDispose(_queue, true);
        _queue = NULL;
    }
    [[AVAudioSession sharedInstance] setActive:NO error:NULL];
    [self.delegate recorderDidStop:self bytes:[_pcm length] duration:_lastDuration peakLevel:_peak];
}

- (NSData *)wavData {
    NSUInteger pcmBytes = [_pcm length];
    NSMutableData *wav = [NSMutableData dataWithCapacity:pcmBytes + 44];
    uint32_t chunkSize = (uint32_t)(36 + pcmBytes);
    uint32_t subchunk2 = (uint32_t)pcmBytes;
    uint32_t sampleRate = (uint32_t)AD_SAMPLE_RATE;
    uint32_t byteRate = sampleRate * 2;
    uint16_t bits = 16, channels = 1, align = 2, fmt = 1;
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&chunkSize length:4];
    [wav appendBytes:"WAVEfmt " length:8];
    uint32_t fmtSize = 16;
    [wav appendBytes:&fmtSize length:4];
    [wav appendBytes:&fmt length:2];
    [wav appendBytes:&channels length:2];
    [wav appendBytes:&sampleRate length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&align length:2];
    [wav appendBytes:&bits length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&subchunk2 length:4];
    [wav appendData:_pcm];
    return wav;
}

- (void)discard {
    [_pcm setLength:0];
    _peak = 0;
    _lastDuration = 0;
}

@end
