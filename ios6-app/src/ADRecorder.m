#import "ADRecorder.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <math.h>
#import <string.h>
#import <pthread.h>

#define AD_SAMPLE_RATE 16000.0
#define AD_MAX_SECONDS 60.0
#define AD_MAX_BYTES ((NSUInteger)(AD_SAMPLE_RATE * 2 * AD_MAX_SECONDS))
#define AD_BUFFER_COUNT 4
#define AD_BUFFER_BYTES 1600
/// Stop capture and report failure if no audio callback arrives for this long.
#define AD_WATCHDOG_SECONDS 3.0

// Threading:
//  * The audio thread never hands an AudioQueueBufferRef to another thread.
//    ADInputCallback copies the samples into an NSData (inside an
//    @autoreleasepool), tags them with the current capture generation, appends
//    them to `_pending` under `_callbackLock`, and re-enqueues the queue buffer
//    synchronously while that lock is held. The buffer is dead to us as soon as
//    the callback returns.
//  * `stop` / `_disposeQueue` first invalidate the generation and detach
//    `_queue` under the lock, then call AudioQueueStop/Dispose outside the
//    lock. A callback that is already past the lock check may still be
//    enqueueing; AudioQueueStop(q, true) waits for it. No lock is held across
//    the AudioQueue calls, so that wait cannot deadlock.
//  * The main thread drains `_pending` in `_drainPending` and drops every entry
//    whose generation is not the current one, so a quick stop -> start cannot
//    leak old audio into the new recording.
@interface ADRecorder () {
    AudioQueueRef _queue;
    AudioQueueBufferRef _buffers[AD_BUFFER_COUNT];
    NSMutableData *_pcm;
    NSTimeInterval _startedAt;
    BOOL _recording;
    float _peak;
    float _rms;
    NSTimeInterval _lastDuration;
    NSTimeInterval _lastBufferAt;

    pthread_mutex_t _callbackLock;
    /// Main-thread owned, but also read by _drainPending. Incremented on every
    /// arm/disarm; always mutated under `_callbackLock`.
    NSUInteger _generation;
    /// Non-zero only while the current queue accepts buffers (under lock).
    NSUInteger _activeGeneration;
    /// Array of @[ @(generation), NSData ] written by the audio thread.
    NSMutableArray *_pending;
    BOOL _drainScheduled;
    OSStatus _callbackEnqueueError;
}
- (void)_handleInputBuffer:(AudioQueueBufferRef)inBuffer queue:(AudioQueueRef)inAQ;
- (void)_drainPending;
@end

static void ADInputCallback(void *inUserData, AudioQueueRef inAQ,
                            AudioQueueBufferRef inBuffer,
                            const AudioTimeStamp *inStartTime,
                            UInt32 inNumberPacketDescriptions,
                            const AudioStreamPacketDescription *inPacketDescs) {
    @autoreleasepool {
        ADRecorder *recorder = (__bridge ADRecorder *)inUserData;
        [recorder _handleInputBuffer:inBuffer queue:inAQ];
    }
}

@implementation ADRecorder

- (id)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_callbackLock, NULL);
        _pcm = [[NSMutableData alloc] initWithCapacity:AD_MAX_BYTES];
        _pending = [[NSMutableArray alloc] init];
        _queue = NULL;
        memset(_buffers, 0, sizeof(_buffers));
        _generation = 0;
        _activeGeneration = 0;
        _drainScheduled = NO;
        _callbackEnqueueError = noErr;
    }
    return self;
}

- (void)dealloc {
    _recording = NO;
    [self _disposeQueue];
    pthread_mutex_destroy(&_callbackLock);
}

- (BOOL)recording { return _recording; }

- (NSTimeInterval)duration {
    if (!_recording) return _lastDuration;
    return [NSDate timeIntervalSinceReferenceDate] - _startedAt;
}

- (NSUInteger)byteCount { return [_pcm length]; }

- (float)peakLevel { return _peak; }

- (float)rmsLevel { return _rms; }

- (NSTimeInterval)lastBufferAt {
    pthread_mutex_lock(&_callbackLock);
    NSTimeInterval t = _lastBufferAt;
    pthread_mutex_unlock(&_callbackLock);
    return t;
}

/// Applies software gain (in dB) with a smooth soft-limiter knee above 0.85 so
/// far-field boosts do not hard-clip. Returns whether pre-limited samples hit
/// near full-scale (>= 0.99).
static BOOL ADApplyGainAndMeasure(SInt16 *samples, NSUInteger count, NSInteger gainDb,
                                  float *outPeak, float *outRms) {
    float gain = (gainDb > 0) ? powf(10.0f, (float)gainDb / 20.0f) : 1.0f;
    float localPeak = 0.0f;
    double sumSq = 0.0;
    BOOL clipped = NO;
    for (NSUInteger i = 0; i < count; i++) {
        float x = ((float)samples[i] / 32768.0f) * gain;
        float absX = fabsf(x);
        if (absX >= 0.99f) clipped = YES;
        if (gainDb > 0) {
            if (absX > 0.85f) {
                float sign = (x < 0.0f) ? -1.0f : 1.0f;
                x = sign * (0.85f + 0.15f * tanhf((absX - 0.85f) / 0.15f));
            }
            if (x > 1.0f) x = 1.0f;
            if (x < -1.0f) x = -1.0f;
            float scaled = x * 32767.0f;
            samples[i] = (SInt16)(scaled >= 0.0f ? (scaled + 0.5f) : (scaled - 0.5f));
        }
        float ax = fabsf(x);
        if (ax > localPeak) localPeak = ax;
        sumSq += (double)x * (double)x;
    }
    if (outPeak != NULL) *outPeak = localPeak;
    if (outRms != NULL) {
        *outRms = (count > 0) ? (float)sqrt(sumSq / (double)count) : 0.0f;
    }
    return clipped;
}

#pragma mark - audio thread

- (void)_handleInputBuffer:(AudioQueueBufferRef)inBuffer queue:(AudioQueueRef)inAQ {
    NSData *chunk = nil;
    if (inBuffer != NULL && inBuffer->mAudioData != NULL) {
        NSUInteger n = (NSUInteger)inBuffer->mAudioDataByteSize;
        NSUInteger cap = (NSUInteger)inBuffer->mAudioDataBytesCapacity;
        if (cap > 0 && n > cap) n = cap;
        if (n > 0) chunk = [NSData dataWithBytes:inBuffer->mAudioData length:n];
    }

    BOOL schedule = NO;
    pthread_mutex_lock(&_callbackLock);
    NSUInteger gen = _activeGeneration;
    if (gen != 0 && inAQ == _queue) {
        _lastBufferAt = [NSDate timeIntervalSinceReferenceDate];
        if (chunk != nil) {
            [_pending addObject:@[ @(gen), chunk ]];
        }
        if (!_drainScheduled) {
            _drainScheduled = YES;
            schedule = YES;
        }
        if (inBuffer != NULL) {
            OSStatus st = AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
            if (st != noErr && _callbackEnqueueError == noErr) {
                _callbackEnqueueError = st;
            }
        }
    }
    pthread_mutex_unlock(&_callbackLock);

    if (schedule) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _drainPending];
        });
    }
}

#pragma mark - main thread

/// Invalidates the current generation and detaches the queue before stopping
/// and destroying it. Main thread only. Never holds the lock across AudioQueue.
- (void)_disposeQueue {
    pthread_mutex_lock(&_callbackLock);
    _generation++;
    _activeGeneration = 0;
    AudioQueueRef q = _queue;
    _queue = NULL;
    // Drop anything the audio thread had queued for the dead generation so it
    // cannot be appended after a quick stop -> start, and free it immediately.
    [_pending removeAllObjects];
    _drainScheduled = NO;
    pthread_mutex_unlock(&_callbackLock);
    if (q != NULL) {
        AudioQueueStop(q, true);
        AudioQueueDispose(q, true);
    }
    memset(_buffers, 0, sizeof(_buffers));
}

- (void)_failStartWithMessage:(NSString *)message {
    [self _disposeQueue];
    [[AVAudioSession sharedInstance] setActive:NO error:NULL];
    [self.delegate recorderDidFail:self message:message];
}

- (void)_abortWithStatus:(OSStatus)status {
    if (!_recording) return;
    _recording = NO;
    _lastDuration = [NSDate timeIntervalSinceReferenceDate] - _startedAt;
    [self _disposeQueue];
    [[AVAudioSession sharedInstance] setActive:NO error:NULL];
    [self.delegate recorderDidFail:self
                           message:[NSString stringWithFormat:@"EnqueueBuffer %ld", (long)status]];
}

- (void)_drainPending {
    NSMutableArray *entries = nil;
    OSStatus enqueueErr = noErr;
    pthread_mutex_lock(&_callbackLock);
    entries = [NSMutableArray arrayWithArray:_pending];
    [_pending removeAllObjects];
    _drainScheduled = NO;
    enqueueErr = _callbackEnqueueError;
    _callbackEnqueueError = noErr;
    pthread_mutex_unlock(&_callbackLock);

    NSUInteger curGen = _generation;
    BOOL reachedLimit = NO;
    if (_recording) {
        for (NSArray *entry in entries) {
            if (![entry isKindOfClass:[NSArray class]] || entry.count < 2) continue;
            NSUInteger gen = [[entry objectAtIndex:0] unsignedIntegerValue];
            id dataObj = [entry objectAtIndex:1];
            // Old-generation audio is dropped here on the main thread.
            if (gen != curGen || ![dataObj isKindOfClass:[NSData class]]) continue;
            if (reachedLimit) continue;
            NSData *chunk = (NSData *)dataObj;
            NSUInteger n = chunk.length;
            if (n == 0) continue;

            NSUInteger room = ([_pcm length] < AD_MAX_BYTES) ? (AD_MAX_BYTES - [_pcm length]) : 0;
            NSUInteger take = (n > room) ? room : n;
            if (take > 0) {
                NSMutableData *processed = [NSMutableData dataWithBytes:chunk.bytes length:take];
                SInt16 *samples = (SInt16 *)processed.mutableBytes;
                NSUInteger count = take / 2;
                float localPeak = 0.0f;
                float localRms = 0.0f;
                BOOL clipped = ADApplyGainAndMeasure(samples, count, self.gainDb,
                                                     &localPeak, &localRms);
                if (localPeak > _peak) _peak = localPeak;
                _rms = localRms;
                [_pcm appendBytes:processed.bytes length:take];

                if ([self.delegate respondsToSelector:@selector(recorderDidUpdateRMS:clipped:elapsed:)]) {
                    [self.delegate recorderDidUpdateRMS:localRms clipped:clipped elapsed:self.duration];
                } else {
                    [self.delegate recorderDidUpdateLevel:localRms elapsed:self.duration];
                }

                // Forward the processed slice for network streaming. The
                // delegate copies it into the socket client's bounded queue.
                [self.delegate recorderDidStreamPCM:processed];
            }
            if ([_pcm length] >= AD_MAX_BYTES) reachedLimit = YES;
        }
    }

    if (enqueueErr != noErr) {
        // The queue ran out of buffers because a re-enqueue failed: fail the
        // capture cleanly instead of leaving a half-dead AudioQueue behind.
        [self _abortWithStatus:enqueueErr];
        return;
    }
    if (reachedLimit && _recording) {
        // 60 s limit reached. Stops the queue and reports via recorderDidStop;
        // the controller's unified end path sends AUDIO_STOP exactly once.
        [self stop];
    }
}

#pragma mark - public

- (BOOL)start {
    if (_recording) return YES;
    // Defensive: a previous attempt must never leave a live queue behind.
    if (_queue != NULL) [self _disposeQueue];
    pthread_mutex_lock(&_callbackLock);
    [_pending removeAllObjects];
    _drainScheduled = NO;
    _callbackEnqueueError = noErr;
    pthread_mutex_unlock(&_callbackLock);
    [_pcm setLength:0];
    _peak = 0.0f;
    _rms = 0.0f;
    _lastDuration = 0;

    NSError *error = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    if (![session setCategory:AVAudioSessionCategoryRecord error:&error]) {
        [self _failStartWithMessage:[NSString stringWithFormat:@"setCategory: %@",
                                     error ? [error localizedDescription] : @"error"]];
        return NO;
    }
    NSString *modeName = AVAudioSessionModeDefault;
    if (self.sessionMode == 1) {
        modeName = AVAudioSessionModeMeasurement;
    } else if (self.sessionMode == 2) {
        modeName = AVAudioSessionModeVoiceChat;
    }
    error = nil;
    if (![session setMode:modeName error:&error]) {
        // Non-fatal: some older routes reject Measurement/VoiceChat; stay on default.
        [session setMode:AVAudioSessionModeDefault error:NULL];
    }
    error = nil;
    if (![session setActive:YES error:&error]) {
        [self _failStartWithMessage:[NSString stringWithFormat:@"setActive: %@",
                                     error ? [error localizedDescription] : @"error"]];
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

    AudioQueueRef queue = NULL;
    OSStatus st = AudioQueueNewInput(&fmt, ADInputCallback, (__bridge void *)self,
                                     NULL, kCFRunLoopCommonModes, 0, &queue);
    if (st != noErr || queue == NULL) {
        [self _failStartWithMessage:[NSString stringWithFormat:@"AudioQueueNewInput %ld", (long)st]];
        return NO;
    }
    pthread_mutex_lock(&_callbackLock);
    _queue = queue;
    pthread_mutex_unlock(&_callbackLock);
    memset(_buffers, 0, sizeof(_buffers));

    for (int i = 0; i < AD_BUFFER_COUNT; i++) {
        OSStatus allocSt = AudioQueueAllocateBuffer(queue, AD_BUFFER_BYTES, &_buffers[i]);
        if (allocSt != noErr) {
            [self _failStartWithMessage:[NSString stringWithFormat:@"AllocateBuffer %ld", (long)allocSt]];
            return NO;
        }
        OSStatus enqSt = AudioQueueEnqueueBuffer(queue, _buffers[i], 0, NULL);
        if (enqSt != noErr) {
            [self _failStartWithMessage:[NSString stringWithFormat:@"EnqueueBuffer %ld", (long)enqSt]];
            return NO;
        }
    }

    // Arm the generation before the queue can deliver any buffer.
    pthread_mutex_lock(&_callbackLock);
    _generation++;
    _activeGeneration = _generation;
    pthread_mutex_unlock(&_callbackLock);

    _startedAt = [NSDate timeIntervalSinceReferenceDate];
    pthread_mutex_lock(&_callbackLock);
    _lastBufferAt = _startedAt;
    pthread_mutex_unlock(&_callbackLock);
    _lastDuration = 0;
    _recording = YES;
    st = AudioQueueStart(queue, NULL);
    if (st != noErr) {
        _recording = NO;
        [self _failStartWithMessage:[NSString stringWithFormat:@"AudioQueueStart %ld", (long)st]];
        return NO;
    }
    [self.delegate recorderDidStart:self];
    return YES;
}

- (void)stop {
    if (!_recording) return;
    _recording = NO;
    _lastDuration = [NSDate timeIntervalSinceReferenceDate] - _startedAt;
    // _disposeQueue invalidates the generation and detaches the queue before
    // stopping/disposing it, so no late callback can feed this session again.
    [self _disposeQueue];
    [[AVAudioSession sharedInstance] setActive:NO error:NULL];
    [self.delegate recorderDidStop:self bytes:[_pcm length] duration:_lastDuration peakLevel:_peak];
}

- (BOOL)checkWatchdog {
    if (!_recording) return NO;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval last = self.lastBufferAt;
    if (last > 0 && now - last > AD_WATCHDOG_SECONDS) {
        _recording = NO;
        _lastDuration = now - _startedAt;
        [self _disposeQueue];
        [[AVAudioSession sharedInstance] setActive:NO error:NULL];
        [self.delegate recorderDidFail:self message:@"采集超时（无音频回调）"];
        return YES;
    }
    return NO;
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
    if (_recording) return;
    [_pcm setLength:0];
    _peak = 0;
    _rms = 0;
    _lastDuration = 0;
}

@end
