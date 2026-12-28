//
//  ADNetClient.m — TCP client for the voice-device-v2 protocol.
//
//  Threading model
//  ---------------
//  * One worker thread owns the socket fd, the receive buffer `_rx`, the
//    transmit cursor (`_txCurrent` / `_txOffset`) and the per-connection
//    protocol state. It is the only code that opens, reads, writes or closes
//    the socket.
//  * Producer threads (audio callback -> main thread, UI) enqueue complete
//    frames into a bounded `_txQueue` under `_lock` and wake the worker through
//    a non-blocking pipe. They never touch the socket or `_rx`.
//  * `reconnectNow` only sets a flag and wakes the worker; the worker itself
//    closes the old socket and drops the old queue on its own thread.
//  * `start` / `stop` are idempotent. `stop` waits until the worker has fully
//    torn the socket down before returning.
//

#import "ADNetClient.h"
#import "ADSettings.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <mach/mach_time.h>
#import <poll.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <pthread.h>
#import <string.h>

static const uint8_t kFrameAudioStart = 0x01;
static const uint8_t kFrameAudioPCM   = 0x02;
static const uint8_t kFrameAudioStop  = 0x03;
static const uint8_t kFrameResult     = 0x04;
static const uint8_t kFramePing       = 0x05;
static const uint8_t kFramePong       = 0x06;
static const uint8_t kFrameHello      = 0x07;
static const uint8_t kFrameHelloAck   = 0x08;
static const uint8_t kFrameKeyAction  = 0x09;
static const uint8_t kFrameImageAction = 0x0E;

/// How long to wait between reconnect attempts, in seconds. The first few are
/// quick so a transient blip heals fast; after that it backs off so a PC that is
/// off overnight does not spin.
static const NSTimeInterval kRetryFast = 1.0;
static const NSTimeInterval kRetrySlow = 3.0;
static const int kFastRetries = 5;
static const NSUInteger kDefaultMaxAutoRetries = 10;

/// Send a keepalive this often.
static const NSTimeInterval kPingSeconds = 8.0;
/// If nothing at all arrives for this long, the link is dead even though the
/// socket still looks open. Only real bytes received refresh this clock.
static const NSTimeInterval kDeadLinkSeconds = 22.0;
/// The server must answer the first HELLO within this long, otherwise the link
/// is to something that does not speak voice-device-v2.
static const NSTimeInterval kHandshakeTimeout = 5.0;

/// Upper bounds. The protocol frame limit is 4 MiB; the send queue keeps at
/// most 4 MiB of unsent frames (so a ~2 MiB image fits comfortably alongside
/// keepalives/keys) and drops the oldest PCM first when full.
static const NSUInteger kMaxFramePayload = (4u << 20);
static const NSUInteger kMaxTxBytes = (4u << 20);
static const NSUInteger kMaxRxBytes = (5u << 20);

typedef NS_ENUM(NSInteger, ADReadStatus) {
    ADReadStatusClosed = 0,
    ADReadStatusWouldBlock = 1,
    ADReadStatusData = 2,
    ADReadStatusError = 3,
};

static NSTimeInterval ADNow(void) {
    return [NSDate timeIntervalSinceReferenceDate];
}

static uint64_t ADMonotonicMs(void) {
    static mach_timebase_info_data_t info;
    if (info.denom == 0) mach_timebase_info(&info);
    uint64_t t = mach_absolute_time();
    return (t * info.numer) / (info.denom * 1000000ULL);
}

static NSData *ADPingPayload(void) {
    uint64_t nowMs = ADMonotonicMs();
    return [NSData dataWithBytes:&nowMs length:sizeof(nowMs)];
}

static const char *kDiscoveryMagic = "AGENTDECK_DISCOVER_V1";

static void ADReachabilityCallback(SCNetworkReachabilityRef target,
                                   SCNetworkReachabilityFlags flags,
                                   void *info);

/// Builds one wire frame: 1-byte type + 4-byte big-endian length + payload.
static NSData *ADMakeFrame(uint8_t type, NSData *payload) {
    NSUInteger n = payload.length;
    uint8_t hdr[5];
    hdr[0] = type;
    hdr[1] = (uint8_t)((n >> 24) & 0xFF);
    hdr[2] = (uint8_t)((n >> 16) & 0xFF);
    hdr[3] = (uint8_t)((n >> 8) & 0xFF);
    hdr[4] = (uint8_t)(n & 0xFF);
    NSMutableData *frame = [NSMutableData dataWithCapacity:n + 5];
    [frame appendBytes:hdr length:5];
    if (n > 0) [frame appendData:payload];
    return frame;
}

@interface ADNetClient () {
    pthread_mutex_t _lock;
    pthread_cond_t _cond;

    // --- shared, guarded by _lock -------------------------------------------
    NSString *_hostValue;
    NSInteger _portValue;
    NSString *_deviceNameValue;
    NSUInteger _maxAutoRetriesValue;
    ADNetState _state;
    double _rttMs;
    BOOL _networkReachable;
    SCNetworkReachabilityRef _reachability;
    /// Complete frames waiting to be transmitted.
    NSMutableArray *_txQueue;
    NSUInteger _txBytes;
    /// Wake pipe. Created by `start` before the thread launches, closed by the
    /// worker under `_lock` on exit. Writes happen under `_lock` too.
    int _wake[2];
    BOOL _workerRunning;
    /// True while a `stop` caller is waiting for the worker to exit. Keeps a
    /// concurrent `start` from installing a new worker before the waiter sees
    /// the old one finish.
    BOOL _stopping;
    BOOL _stopRequested;
    BOOL _reconnectRequested;
    BOOL _connected;
    BOOL _handshaked;
    BOOL _audioOpen;
    NSUInteger _connectionGeneration;
    pthread_t _workerThread;
    BOOL _workerThreadValid;

    // --- worker-owned (only the network thread touches these) --------------
    int _sock;
    NSMutableData *_rx;
    NSData *_txCurrent;
    NSUInteger _txOffset;
    /// OUTSTANDING results expected: incremented when an AUDIO_STOP that had
    /// audio data is fully written, decremented when a RESULT is consumed.
    NSUInteger _awaitingResults;
    BOOL _audioHadPCM;
    BOOL _peerClosed;
}
@end

@implementation ADNetClient

- (id)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_lock, NULL);
        pthread_cond_init(&_cond, NULL);
        _txQueue = [[NSMutableArray alloc] init];
        _txBytes = 0;
        _wake[0] = _wake[1] = -1;
        _workerRunning = NO;
        _stopping = NO;
        _stopRequested = NO;
        _reconnectRequested = NO;
        _connected = NO;
        _handshaked = NO;
        _audioOpen = NO;
        _connectionGeneration = 0;
        _workerThreadValid = NO;
        _sock = -1;
        _rx = [[NSMutableData alloc] init];
        _txCurrent = nil;
        _txOffset = 0;
        _awaitingResults = 0;
        _audioHadPCM = NO;
        _peerClosed = NO;
        _state = ADNetStateOffline;
        _hostValue = @"192.168.1.100";
        _portValue = 7801;
        _deviceNameValue = @"iPhone 4s";
        _maxAutoRetriesValue = kDefaultMaxAutoRetries;
        _rttMs = -1.0;
        _networkReachable = YES;
        _reachability = NULL;
    }
    return self;
}

- (void)dealloc {
    [self stop];
    pthread_cond_destroy(&_cond);
    pthread_mutex_destroy(&_lock);
}

#pragma mark - properties

- (ADNetState)state {
    pthread_mutex_lock(&_lock);
    ADNetState s = _state;
    pthread_mutex_unlock(&_lock);
    return s;
}

// These three are read by the worker on every connect/HELLO and written by the
// UI thread, so they are guarded explicitly instead of relying on `nonatomic`.
- (NSString *)host {
    pthread_mutex_lock(&_lock);
    NSString *v = _hostValue;
    pthread_mutex_unlock(&_lock);
    return v;
}

- (void)setHost:(NSString *)host {
    NSString *copy = [host copy];
    pthread_mutex_lock(&_lock);
    _hostValue = copy;
    pthread_mutex_unlock(&_lock);
}

- (NSInteger)port {
    pthread_mutex_lock(&_lock);
    NSInteger v = _portValue;
    pthread_mutex_unlock(&_lock);
    return v;
}

- (void)setPort:(NSInteger)port {
    pthread_mutex_lock(&_lock);
    _portValue = port;
    pthread_mutex_unlock(&_lock);
}

- (NSString *)deviceName {
    pthread_mutex_lock(&_lock);
    NSString *v = _deviceNameValue;
    pthread_mutex_unlock(&_lock);
    return v;
}

- (void)setDeviceName:(NSString *)deviceName {
    NSString *copy = [deviceName copy];
    pthread_mutex_lock(&_lock);
    _deviceNameValue = copy;
    pthread_mutex_unlock(&_lock);
}

- (NSUInteger)maxAutoRetries {
    pthread_mutex_lock(&_lock);
    NSUInteger v = _maxAutoRetriesValue;
    pthread_mutex_unlock(&_lock);
    return v;
}

- (void)setMaxAutoRetries:(NSUInteger)maxAutoRetries {
    pthread_mutex_lock(&_lock);
    _maxAutoRetriesValue = maxAutoRetries;
    pthread_mutex_unlock(&_lock);
}

- (double)rttMs {
    pthread_mutex_lock(&_lock);
    double v = _rttMs;
    pthread_mutex_unlock(&_lock);
    return v;
}

- (BOOL)networkReachable {
    pthread_mutex_lock(&_lock);
    BOOL v = _networkReachable;
    pthread_mutex_unlock(&_lock);
    return v;
}

- (void)_handleReachabilityFlags:(SCNetworkReachabilityFlags)flags {
    BOOL reachable = (flags & kSCNetworkReachabilityFlagsReachable) != 0 &&
                     (flags & kSCNetworkReachabilityFlagsConnectionRequired) == 0;
    BOOL changed = NO;
    BOOL becameReachable = NO;
    pthread_mutex_lock(&_lock);
    if (_networkReachable != reachable) {
        _networkReachable = reachable;
        changed = YES;
        if (reachable) {
            becameReachable = YES;
            _reconnectRequested = YES;
        }
        [self _wakeWorkerLocked];
    }
    pthread_mutex_unlock(&_lock);
    if (changed && !becameReachable) {
        [self _setState:ADNetStateStopped detail:@"wifi_off"];
    }
}

- (void)_startReachability {
    if (_reachability != NULL) return;
    struct sockaddr_in zero;
    memset(&zero, 0, sizeof(zero));
    zero.sin_len = sizeof(zero);
    zero.sin_family = AF_INET;
    SCNetworkReachabilityRef ref = SCNetworkReachabilityCreateWithAddress(
        kCFAllocatorDefault, (const struct sockaddr *)&zero);
    if (ref == NULL) return;
    SCNetworkReachabilityContext ctx = { 0, (__bridge void *)self, NULL, NULL, NULL };
    if (SCNetworkReachabilitySetCallback(ref, ADReachabilityCallback, &ctx) &&
        SCNetworkReachabilityScheduleWithRunLoop(ref, CFRunLoopGetMain(), kCFRunLoopCommonModes)) {
        _reachability = ref;
        SCNetworkReachabilityFlags flags = 0;
        if (SCNetworkReachabilityGetFlags(ref, &flags)) {
            [self _handleReachabilityFlags:flags];
        }
    } else {
        CFRelease(ref);
    }
}

- (void)_stopReachability {
    SCNetworkReachabilityRef ref = _reachability;
    _reachability = NULL;
    if (ref != NULL) {
        SCNetworkReachabilityUnscheduleFromRunLoop(ref, CFRunLoopGetMain(), kCFRunLoopCommonModes);
        CFRelease(ref);
    }
}

#pragma mark - lifecycle

- (void)_wakeWorkerLocked {
    int fd = _wake[1];
    if (fd < 0) return;
    uint8_t b = 1;
    ssize_t r = write(fd, &b, 1); // non-blocking; EAGAIN just means already awake
    (void)r;
}

- (void)start {
    pthread_mutex_lock(&_lock);
    while (_stopping) {
        pthread_cond_wait(&_cond, &_lock);
    }
    if (_workerRunning) {
        pthread_mutex_unlock(&_lock);
        return;
    }
    int fds[2] = { -1, -1 };
    if (pipe(fds) != 0) {
        pthread_mutex_unlock(&_lock);
        return;
    }
    fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL, 0) | O_NONBLOCK);
    fcntl(fds[1], F_SETFL, fcntl(fds[1], F_GETFL, 0) | O_NONBLOCK);
    fcntl(fds[0], F_SETFD, FD_CLOEXEC);
    fcntl(fds[1], F_SETFD, FD_CLOEXEC);
    _wake[0] = fds[0];
    _wake[1] = fds[1];
    _stopRequested = NO;
    _reconnectRequested = NO;
    _connected = NO;
    _handshaked = NO;
    _audioOpen = NO;
    [_txQueue removeAllObjects];
    _txBytes = 0;
    _workerRunning = YES;
    _workerThreadValid = NO;
    pthread_mutex_unlock(&_lock);

    [self _startReachability];

    NSThread *thread = [[NSThread alloc] initWithTarget:self
                                               selector:@selector(_threadMain)
                                                 object:nil];
    [thread start];
}

- (void)stop {
    [self _stopReachability];
    pthread_mutex_lock(&_lock);
    if (!_workerRunning) {
        pthread_mutex_unlock(&_lock);
        return;
    }
    _stopRequested = YES;
    [self _wakeWorkerLocked];
    if (_workerThreadValid && pthread_equal(_workerThread, pthread_self())) {
        // Called from the worker itself; it will unwind on its own.
        pthread_mutex_unlock(&_lock);
        return;
    }
    // Wait for the worker to close the socket, drop the queue and exit.
    _stopping = YES;
    while (_workerRunning) {
        pthread_cond_wait(&_cond, &_lock);
    }
    _stopping = NO;
    pthread_cond_broadcast(&_cond);
    pthread_mutex_unlock(&_lock);
}

- (void)reconnectNow {
    // Never touches the socket or the receive buffer from this thread: just
    // tells the worker to drop the current connection and retry immediately.
    pthread_mutex_lock(&_lock);
    _reconnectRequested = YES;
    [self _wakeWorkerLocked];
    pthread_mutex_unlock(&_lock);
}

#pragma mark - public senders

- (void)sendAudioStart {
    NSData *meta = [@"{\"rate\":16000,\"ch\":1}" dataUsingEncoding:NSUTF8StringEncoding];
    [self _enqueueFrameType:kFrameAudioStart payload:meta];
}

- (void)sendPCM:(NSData *)pcm {
    if (pcm.length == 0) return;
    [self _enqueueFrameType:kFrameAudioPCM payload:pcm];
}

- (void)sendAudioStop {
    [self _enqueueFrameType:kFrameAudioStop payload:nil];
}

- (BOOL)sendKeyAction:(NSString *)key {
    return [self sendKeyAction:key repeat:1];
}

- (BOOL)sendKeyAction:(NSString *)key repeat:(NSUInteger)repeat {
    if (![key isKindOfClass:[NSString class]]) return NO;
    if (![key isEqualToString:@"backspace"] &&
        ![key isEqualToString:@"enter"] &&
        ![key isEqualToString:@"comma"] &&
        ![key isEqualToString:@"period"] &&
        ![key isEqualToString:@"undo"] &&
        ![key isEqualToString:@"up"] &&
        ![key isEqualToString:@"down"] &&
        ![key isEqualToString:@"left"] &&
        ![key isEqualToString:@"right"]) {
        return NO;
    }
    NSUInteger clamped = (repeat < 1) ? 1 : (repeat > 10 ? 10 : repeat);
    NSDictionary *body = @{ @"key": key, @"repeat": @(clamped) };
    NSData *json = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    if (json == nil) return NO;
    return [self _enqueueFrameType:kFrameKeyAction payload:json];
}

- (BOOL)sendImageData:(NSData *)jpegData mime:(NSString *)mime filename:(NSString *)name {
    if (jpegData == nil || jpegData.length == 0) return NO;
    NSString *safeMime = (mime.length > 0) ? mime : @"image/jpeg";
    NSString *safeName = (name.length > 0) ? name : @"photo.jpg";
    NSDictionary *meta = @{
        @"mime": safeMime,
        @"filename": safeName,
    };
    NSData *metaJson = [NSJSONSerialization dataWithJSONObject:meta options:0 error:NULL];
    if (metaJson == nil || metaJson.length > 4096u) return NO;
    if (2u + metaJson.length + jpegData.length > kMaxFramePayload) return NO;

    NSMutableData *payload = [NSMutableData dataWithCapacity:2u + metaJson.length + jpegData.length];
    uint16_t mlen = (uint16_t)metaJson.length;
    uint8_t metaHdr[2];
    metaHdr[0] = (uint8_t)((mlen >> 8) & 0xFF);
    metaHdr[1] = (uint8_t)(mlen & 0xFF);
    [payload appendBytes:metaHdr length:2];
    [payload appendData:metaJson];
    [payload appendData:jpegData];
    return [self _enqueueFrameType:kFrameImageAction payload:payload];
}

#pragma mark - queueing

/// Evicts queued frames until `need` more bytes fit. PCM is discarded first
/// (oldest first) because audio is only useful in order and in full; if the
/// queue is somehow all control frames, the oldest non-HELLO frame is dropped.
/// Must be called with `_lock` held.
- (BOOL)_makeRoomLocked:(NSUInteger)need {
    if (need > kMaxTxBytes) return NO;
    while (_txBytes + need > kMaxTxBytes) {
        NSUInteger idx = NSNotFound;
        for (NSUInteger i = 0; i < _txQueue.count; i++) {
            NSData *f = [_txQueue objectAtIndex:i];
            if (f.length > 0 && ((const uint8_t *)f.bytes)[0] == kFrameAudioPCM) {
                idx = i;
                break;
            }
        }
        if (idx == NSNotFound) {
            for (NSUInteger i = 0; i < _txQueue.count; i++) {
                NSData *f = [_txQueue objectAtIndex:i];
                if (f.length > 0 && ((const uint8_t *)f.bytes)[0] != kFrameHello) {
                    idx = i;
                    break;
                }
            }
        }
        if (idx == NSNotFound) return NO;
        NSData *victim = [_txQueue objectAtIndex:idx];
        _txBytes -= victim.length;
        [_txQueue removeObjectAtIndex:idx];
    }
    return YES;
}

/// Enqueues one frame from any thread. Admission policy:
///  * PCM is only accepted while connected, handshake-ACKed and inside an
///    AUDIO_START..AUDIO_STOP window, so audio captured before a reconnect or
///    before HELLO_ACK can never leak into a new session.
///  * START/STOP/PING/PONG are only accepted on a live connection.
///  * The queue is bounded (kMaxTxBytes); oldest PCM is evicted first.
- (BOOL)_enqueueFrameType:(uint8_t)type payload:(NSData *)payload {
    if (type == kFrameHello) return NO;
    NSUInteger n = payload.length;
    if (n > kMaxFramePayload) return NO;
    NSData *frame = ADMakeFrame(type, payload);

    pthread_mutex_lock(&_lock);
    BOOL accept = NO;
    switch (type) {
        case kFrameAudioPCM:   accept = (_connected && _handshaked && _audioOpen); break;
        case kFrameAudioStart: accept = _connected; break;
        case kFrameAudioStop:  accept = (_connected && _audioOpen); break;
        case kFramePing:       accept = (_connected && _handshaked); break;
        case kFramePong:       accept = _connected; break;
        case kFrameKeyAction:   accept = (_connected && _handshaked); break;
        case kFrameImageAction: accept = (_connected && _handshaked); break;
        default:               accept = NO; break;
    }
    if (accept && ![self _makeRoomLocked:frame.length]) accept = NO;
    if (accept) {
        [_txQueue addObject:frame];
        _txBytes += frame.length;
        if (type == kFrameAudioStart) {
            _audioOpen = YES;
        } else if (type == kFrameAudioStop) {
            _audioOpen = NO;
        }
        [self _wakeWorkerLocked];
    }
    pthread_mutex_unlock(&_lock);
    return accept;
}

#pragma mark - state

- (void)_setState:(ADNetState)state detail:(NSString *)detail {
    pthread_mutex_lock(&_lock);
    if (_state == state) {
        pthread_mutex_unlock(&_lock);
        return;
    }
    _state = state;
    pthread_mutex_unlock(&_lock);

    NSString *d = [detail copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(netClient:didChangeState:detail:)]) {
            [self.delegate netClient:self didChangeState:state detail:d];
        }
    });
}

- (BOOL)_isCurrentGeneration:(NSUInteger)gen {
    pthread_mutex_lock(&_lock);
    BOOL same = (gen == _connectionGeneration && _connected);
    pthread_mutex_unlock(&_lock);
    return same;
}

#pragma mark - connect helpers (worker thread only)

- (BOOL)_waitForConnect:(int)fd {
    NSTimeInterval deadline = ADNow() + 3.0;
    for (;;) {
        NSTimeInterval left = deadline - ADNow();
        if (left <= 0) return NO;
        int timeoutMs = (int)(left * 1000.0);
        if (timeoutMs < 1) timeoutMs = 1;
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLOUT;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, timeoutMs);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (pr == 0) return NO;
        int err = 0;
        socklen_t len = sizeof(err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) != 0 || err != 0) return NO;
        return YES;
    }
}

/// Opens a non-blocking IPv4 TCP connection. Returns the fd or -1. Worker only.
- (int)_openSocketToHost:(NSString *)host port:(NSInteger)port {
    if (host.length == 0) return -1;
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;

    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%ld", (long)port);
    const char *hostC = [host UTF8String];
    if (hostC == NULL) return -1;
    if (getaddrinfo(hostC, portStr, &hints, &res) != 0 || res == NULL) return -1;

    int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (fd < 0) {
        freeaddrinfo(res);
        return -1;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) flags = 0;
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    fcntl(fd, F_SETFD, FD_CLOEXEC);

    int one = 1;
    // A write to a socket whose PC rebooted must return EPIPE, not raise
    // SIGPIPE (C7; main.m also ignores the signal process-wide).
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    int rc = connect(fd, res->ai_addr, res->ai_addrlen);
    int connectErrno = (rc == 0) ? 0 : errno;
    freeaddrinfo(res);
    if (rc != 0 && connectErrno != EINPROGRESS && connectErrno != EINTR) {
        close(fd);
        return -1;
    }
    if (rc != 0 && ![self _waitForConnect:fd]) {
        close(fd);
        return -1;
    }

    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    // Notice a dead peer even when the app is otherwise idle.
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    return fd;
}

/// Sleeps up to `seconds`, returning early when a command arrives on the wake
/// pipe. Worker only.
- (void)_waitSeconds:(NSTimeInterval)seconds {
    NSTimeInterval deadline = ADNow() + seconds;
    for (;;) {
        NSTimeInterval left = deadline - ADNow();
        if (left <= 0) return;
        int timeoutMs = (int)(left * 1000.0);
        if (timeoutMs < 1) timeoutMs = 1;
        struct pollfd pfd;
        pfd.fd = _wake[0];
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, timeoutMs);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return;
        }
        if (pr == 0) return;
        if (pfd.revents & POLLIN) {
            [self _drainWakePipe];
            return;
        }
        return;
    }
}

- (void)_drainWakePipe {
    uint8_t drain[64];
    while (read(_wake[0], drain, sizeof(drain)) > 0) {}
}

/// Parks the worker thread with zero polling until `stop` or `reconnectNow`
/// writes to the wake pipe. Worker only.
- (void)_waitUntilWoken {
    for (;;) {
        struct pollfd pfd;
        pfd.fd = _wake[0];
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, -1);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return;
        }
        if (pfd.revents & POLLIN) {
            [self _drainWakePipe];
        }
        return;
    }
}

#pragma mark - transmit (worker thread only)

/// Moves the next sendable frame from the shared queue into the worker's
/// transmit cursor. Nothing except HELLO may leave before HELLO_ACK.
- (void)_loadNextTx {
    if (_txCurrent != nil) return;
    pthread_mutex_lock(&_lock);
    if (_txQueue.count > 0) {
        NSData *front = [_txQueue objectAtIndex:0];
        uint8_t ft = (front.length > 0) ? ((const uint8_t *)front.bytes)[0] : 0;
        if (ft == kFrameHello || _handshaked) {
            _txCurrent = front;
            _txOffset = 0;
            [_txQueue removeObjectAtIndex:0];
            _txBytes -= front.length;
        }
    }
    pthread_mutex_unlock(&_lock);
}

/// Writes as much pending data as the non-blocking socket accepts right now.
/// Handles partial writes, EINTR and EAGAIN. Returns NO on a fatal write error.
- (BOOL)_flushSomeTx {
    for (;;) {
        [self _loadNextTx];
        if (_txCurrent == nil) return YES;
        const uint8_t *bytes = (const uint8_t *)_txCurrent.bytes;
        NSUInteger left = _txCurrent.length - _txOffset;
        ssize_t n = write(_sock, bytes + _txOffset, left);
        if (n > 0) {
            _txOffset += (NSUInteger)n;
            if (_txOffset >= _txCurrent.length) {
                uint8_t type = bytes[0];
                _txCurrent = nil;
                _txOffset = 0;
                if (type == kFrameAudioPCM) {
                    _audioHadPCM = YES;
                } else if (type == kFrameAudioStop) {
                    // The server only answers a STOP that carried audio, and a
                    // RESULT arriving without a matching STOP is stale.
                    if (_audioHadPCM) {
                        _awaitingResults++;
                        _audioHadPCM = NO;
                    }
                }
            }
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return YES;
        return NO;
    }
}

#pragma mark - receive (worker thread only)

/// Reads until EAGAIN, the peer closes, or an error. Returns whether any real
/// bytes were read; only ADReadStatusData should refresh the last-RX clock.
- (ADReadStatus)_readAvailable {
    BOOL gotData = NO;
    for (;;) {
        uint8_t buf[8192];
        ssize_t n = read(_sock, buf, sizeof(buf));
        if (n > 0) {
            gotData = YES;
            [_rx appendBytes:buf length:(NSUInteger)n];
            if (_rx.length > kMaxRxBytes) return ADReadStatusError;
            if (![self _parseFrames]) return ADReadStatusError;
            continue;
        }
        if (n == 0) {
            _peerClosed = YES;
            return gotData ? ADReadStatusData : ADReadStatusClosed;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            return gotData ? ADReadStatusData : ADReadStatusWouldBlock;
        }
        return ADReadStatusError;
    }
}

/// Extracts every complete frame from `_rx` (worker-owned) and removes the
/// consumed prefix. Returns NO if a frame declares an impossible length.
- (BOOL)_parseFrames {
    NSUInteger total = _rx.length;
    const uint8_t *bytes = (const uint8_t *)_rx.bytes;
    NSUInteger off = 0;
    BOOL ok = YES;
    while (total - off >= 5) {
        uint8_t type = bytes[off];
        uint32_t len = ((uint32_t)bytes[off + 1] << 24) | ((uint32_t)bytes[off + 2] << 16)
                     | ((uint32_t)bytes[off + 3] << 8) | (uint32_t)bytes[off + 4];
        if ((NSUInteger)len > kMaxFramePayload) {
            ok = NO;
            break;
        }
        if (total - off - 5 < (NSUInteger)len) break;
        NSData *payload = [NSData dataWithBytes:(bytes + off + 5) length:(NSUInteger)len];
        off += 5 + (NSUInteger)len;
        [self _handleFrameType:type payload:payload];
    }
    if (off > 0) [_rx replaceBytesInRange:NSMakeRange(0, off) withBytes:NULL length:0];
    return ok;
}

- (void)_handleFrameType:(uint8_t)type payload:(NSData *)payload {
    if (type == kFramePong) {
        if (payload.length == sizeof(uint64_t)) {
            uint64_t sentMs = 0;
            memcpy(&sentMs, payload.bytes, sizeof(sentMs));
            uint64_t nowMs = ADMonotonicMs();
            if (nowMs >= sentMs) {
                double sample = (double)(nowMs - sentMs);
                if (sample <= 60000.0) {
                    pthread_mutex_lock(&_lock);
                    double smoothed = (_rttMs < 0.0) ? sample : (_rttMs * 0.7 + sample * 0.3);
                    _rttMs = smoothed;
                    pthread_mutex_unlock(&_lock);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if ([self.delegate respondsToSelector:@selector(netClient:didUpdateRTT:)]) {
                            [self.delegate netClient:self didUpdateRTT:smoothed];
                        }
                    });
                }
            }
        }
        return;
    }
    if (type == kFramePing) {
        // Server-initiated keepalive: echo its payload back as PONG.
        NSData *echo = payload;
        if (echo == nil) echo = [NSData data];
        [self _enqueueFrameType:kFramePong payload:echo];
        return;
    }
    if (type == kFrameHelloAck) {
        pthread_mutex_lock(&_lock);
        BOOL awaitingAck = (_connected && !_handshaked);
        pthread_mutex_unlock(&_lock);
        if (!awaitingAck) return;
        NSDictionary *json = nil;
        if (payload.length > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
            if ([obj isKindOfClass:[NSDictionary class]]) json = (NSDictionary *)obj;
        }
        // A malformed ACK is not a handshake; the handshake timeout retries.
        if (json == nil) return;
        NSString *hostCopy = self.host;
        pthread_mutex_lock(&_lock);
        _handshaked = YES;
        NSUInteger gen = _connectionGeneration;
        pthread_mutex_unlock(&_lock);
        // Only report Connected after HELLO_ACK so the UI never shows a fake
        // "connected" state on a half-open or wrong-protocol socket.
        [self _setState:ADNetStateConnected detail:hostCopy];
        // Fire one immediate RTT probe after handshake.
        [self _enqueueFrameType:kFramePing payload:ADPingPayload()];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self _isCurrentGeneration:gen]) return;
            if ([self.delegate respondsToSelector:@selector(netClient:didHandshake:)]) {
                [self.delegate netClient:self didHandshake:json];
            }
        });
        return;
    }
    if (type == kFrameResult) {
        pthread_mutex_lock(&_lock);
        BOOL handshaked = _handshaked;
        NSUInteger gen = _connectionGeneration;
        pthread_mutex_unlock(&_lock);
        if (!handshaked) return;

        NSDictionary *json = nil;
        if (payload.length > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
            if ([obj isKindOfClass:[NSDictionary class]]) json = (NSDictionary *)obj;
        }
        BOOL isImageResult = (json != nil &&
                              [[json objectForKey:@"action"] isKindOfClass:[NSString class]] &&
                              [[json objectForKey:@"action"] isEqualToString:@"image"]);
        if (!isImageResult) {
            // Speech results are only legal while an AUDIO_STOP that carried
            // data is outstanding on this connection. Duplicates and late
            // replies from a previous connection are dropped.
            if (_awaitingResults == 0) return;
            _awaitingResults--;
        }
        if (json == nil) json = @{ @"ok": @NO, @"err": @"bad result json" };
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self _isCurrentGeneration:gen]) return;
            if ([self.delegate respondsToSelector:@selector(netClient:didReceiveResult:)]) {
                [self.delegate netClient:self didReceiveResult:json];
            }
        });
        return;
    }
    // Unknown frame types are ignored so a newer PC build stays compatible.
}

#pragma mark - HELLO

- (NSString *)_triggerModeName {
    NSDictionary *prefs = ADLoadPrefs();
    NSInteger mode = [[prefs objectForKey:ADKeyTriggerMode] integerValue];
    switch (mode) {
        case 1: return @"toggle";
        case 2: return @"touch";
        default: return @"hold";
    }
}

- (NSData *)_buildHelloFrame {
    NSString *name = self.deviceName;
    if (name == nil || name.length == 0) name = @"iPhone 4s";
    NSString *deviceId = ADEnsureDeviceId();
    NSDictionary *hello = @{
        @"device_id": deviceId,
        @"device_name": name,
        @"platform": @"ios6",
        @"trigger_mode": [self _triggerModeName],
        @"sample_rate": @16000,
        @"channels": @1,
        @"proto": @2,
        @"app_version": @"1.0.0",
    };
    NSError *error = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:hello options:0 error:&error];
    if (json == nil) return nil;
    return ADMakeFrame(kFrameHello, json);
}

#pragma mark - disconnect (worker thread only)

- (void)_disconnectWorker {
    if (_sock >= 0) {
        close(_sock);
        _sock = -1;
    }
    BOOL hadAwaiting = (_awaitingResults > 0);
    _txCurrent = nil;
    _txOffset = 0;
    _awaitingResults = 0;
    _audioHadPCM = NO;
    _peerClosed = NO;
    [_rx setLength:0];
    pthread_mutex_lock(&_lock);
    BOOL interrupted = (_audioOpen || hadAwaiting);
    _connected = NO;
    _handshaked = NO;
    _audioOpen = NO;
    _rttMs = -1.0;
    // Unsent frames belong to the dead connection: never replay old PCM or a
    // stale AUDIO_STOP after a reconnect (the next connection starts with HELLO).
    [_txQueue removeAllObjects];
    _txBytes = 0;
    pthread_mutex_unlock(&_lock);
    if (interrupted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([self.delegate respondsToSelector:@selector(netClient:didInterruptUtterance:)]) {
                [self.delegate netClient:self didInterruptUtterance:@"连接中断"];
            }
        });
    }
}

#pragma mark - worker

- (void)_threadMain {
    pthread_mutex_lock(&_lock);
    _workerThread = pthread_self();
    _workerThreadValid = YES;
    pthread_mutex_unlock(&_lock);

    NSUInteger attempts = 0;
    for (;;) {
        // One pool per connection attempt / retry cycle: autoreleased frames
        // and parsed JSON are reclaimed as the loop turns, not when the client
        // is finally stopped.
        @autoreleasepool {
            pthread_mutex_lock(&_lock);
            BOOL stop = _stopRequested;
            BOOL reachable = _networkReachable;
            pthread_mutex_unlock(&_lock);
            if (stop) break;

            if (!reachable) {
                [self _setState:ADNetStateStopped detail:@"wifi_off"];
                [self _waitUntilWoken];
                pthread_mutex_lock(&_lock);
                if (_reconnectRequested) {
                    _reconnectRequested = NO;
                    attempts = 0;
                }
                stop = _stopRequested;
                pthread_mutex_unlock(&_lock);
                if (stop) break;
                continue;
            }

            NSString *host = self.host;
            NSInteger port = self.port;
            [self _setState:ADNetStateConnecting detail:host];

            int fd = [self _openSocketToHost:host port:port];
            if (fd < 0) {
                pthread_mutex_lock(&_lock);
                BOOL pendingStop = _stopRequested;
                BOOL pendingReconnect = _reconnectRequested;
                if (pendingReconnect) _reconnectRequested = NO;
                pthread_mutex_unlock(&_lock);
                if (pendingStop) break;
                if (pendingReconnect) {
                    attempts = 0;
                    continue;
                }

                attempts++;
                NSUInteger limit = self.maxAutoRetries;
                if (limit > 0 && attempts >= limit) {
                    NSString *countStr = [NSString stringWithFormat:@"%lu",
                                          (unsigned long)attempts];
                    [self _setState:ADNetStateStopped detail:countStr];
                    for (;;) {
                        [self _waitUntilWoken];
                        pthread_mutex_lock(&_lock);
                        stop = _stopRequested;
                        BOOL reconnect = _reconnectRequested;
                        if (reconnect) _reconnectRequested = NO;
                        pthread_mutex_unlock(&_lock);
                        if (stop || reconnect) break;
                    }
                    if (stop) break;
                    attempts = 0;
                    continue;
                }

                [self _setState:ADNetStateOffline detail:@"connect failed"];
                NSTimeInterval wait = (attempts <= kFastRetries) ? kRetryFast : kRetrySlow;
                [self _waitSeconds:wait];
                pthread_mutex_lock(&_lock);
                if (_reconnectRequested) {
                    _reconnectRequested = NO;
                    attempts = 0;
                }
                stop = _stopRequested;
                pthread_mutex_unlock(&_lock);
                if (stop) break;
                continue;
            }

            attempts = 0;
            NSData *hello = [self _buildHelloFrame];
            pthread_mutex_lock(&_lock);
            _sock = fd;
            _connected = YES;
            _handshaked = NO;
            _audioOpen = NO;
            _connectionGeneration++;
            [_txQueue removeAllObjects];
            _txBytes = 0;
            if (hello != nil) {
                // HELLO is queued first and is the only frame allowed on the
                // wire until its HELLO_ACK has been parsed.
                [_txQueue addObject:hello];
                _txBytes += hello.length;
            }
            pthread_mutex_unlock(&_lock);
            _txCurrent = nil;
            _txOffset = 0;
            _awaitingResults = 0;
            _audioHadPCM = NO;
            _peerClosed = NO;
            [_rx setLength:0];

            // Stay in Connecting until HELLO_ACK arrives and proves the peer
            // speaks voice-device-v2.
            [self _setState:ADNetStateConnecting detail:@"handshaking"];

            NSTimeInterval connectedAt = ADNow();
            NSTimeInterval lastRx = connectedAt;
            NSTimeInterval lastPing = connectedAt;
            BOOL reconnecting = NO;

            for (;;) {
                pthread_mutex_lock(&_lock);
                stop = _stopRequested;
                BOOL reconnect = _reconnectRequested;
                if (reconnect) _reconnectRequested = NO;
                BOOL handshaked = _handshaked;
                pthread_mutex_unlock(&_lock);
                if (stop || reconnect) {
                    reconnecting = reconnect;
                    break;
                }

                NSTimeInterval now = ADNow();
                if (!handshaked && now - connectedAt > kHandshakeTimeout) break;
                if (now - lastRx > kDeadLinkSeconds) break;

                // Push as much queued data as the non-blocking socket accepts.
                if (![self _flushSomeTx]) break;

                if (handshaked && now - lastPing > kPingSeconds) {
                    lastPing = now;
                    [self _enqueueFrameType:kFramePing payload:ADPingPayload()];
                }

                BOOL wantWrite = (_txCurrent != nil);
                struct pollfd fds[2];
                fds[0].fd = _sock;
                fds[0].events = (short)(POLLIN | (wantWrite ? POLLOUT : 0));
                fds[0].revents = 0;
                fds[1].fd = _wake[0];
                fds[1].events = POLLIN;
                fds[1].revents = 0;
                int rc = poll(fds, 2, 200);
                if (rc < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                if (rc == 0) continue;

                if (fds[1].revents & POLLIN) [self _drainWakePipe];

                if (fds[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) {
                    ADReadStatus rs = [self _readAvailable];
                    // Only bytes actually read prove the link is alive; EAGAIN
                    // and POLLHUP alone must never refresh the dead-link clock.
                    if (rs == ADReadStatusData) lastRx = ADNow();
                    if (rs == ADReadStatusClosed || rs == ADReadStatusError) break;
                    if (_peerClosed) break;
                    if (fds[0].revents & (POLLERR | POLLNVAL)) break;
                    if ((fds[0].revents & POLLHUP) && rs == ADReadStatusWouldBlock) break;
                }
                // POLLOUT simply falls through; the next iteration flushes.
            }

            pthread_mutex_lock(&_lock);
            BOOL wasStopping = _stopRequested;
            BOOL wasReconnect = reconnecting || _reconnectRequested;
            if (wasReconnect) _reconnectRequested = NO;
            pthread_mutex_unlock(&_lock);

            [self _disconnectWorker];
            [self _setState:ADNetStateOffline detail:@"disconnected"];
            if (wasStopping) break;
            if (!wasReconnect) {
                [self _waitSeconds:0.5];
                pthread_mutex_lock(&_lock);
                if (_reconnectRequested) {
                    _reconnectRequested = NO;
                }
                stop = _stopRequested;
                pthread_mutex_unlock(&_lock);
                if (stop) break;
            }
        }
    }

    [self _disconnectWorker];
    [self _setState:ADNetStateOffline detail:@"stopped"];
    pthread_mutex_lock(&_lock);
    // Closing under the lock serialises with _wakeWorkerLocked writers.
    if (_wake[0] >= 0) {
        close(_wake[0]);
        _wake[0] = -1;
    }
    if (_wake[1] >= 0) {
        close(_wake[1]);
        _wake[1] = -1;
    }
    _workerRunning = NO;
    _workerThreadValid = NO;
    pthread_cond_broadcast(&_cond);
    pthread_mutex_unlock(&_lock);
}

#pragma mark - LAN UDP discovery

+ (void)discoverServersOnPort:(NSInteger)port
                   completion:(void (^)(NSArray *servers))completion {
    NSInteger targetPort = (port > 0 && port <= 65535) ? port : 7801;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSMutableArray *found = [NSMutableArray array];
        NSMutableSet *seen = [NSMutableSet set];

        int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (fd < 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(@[]);
            });
            return;
        }
        int yes = 1;
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes));
        int flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

        // Enumerate IPv4 broadcast targets from active interfaces plus global fallback.
        NSMutableArray *targets = [NSMutableArray array];
        struct ifaddrs *ifaddr = NULL;
        if (getifaddrs(&ifaddr) == 0 && ifaddr != NULL) {
            for (struct ifaddrs *ifa = ifaddr; ifa != NULL; ifa = ifa->ifa_next) {
                if (ifa->ifa_addr == NULL || ifa->ifa_addr->sa_family != AF_INET) continue;
                if ((ifa->ifa_flags & IFF_UP) == 0 || (ifa->ifa_flags & IFF_LOOPBACK) != 0) continue;
                if ((ifa->ifa_flags & IFF_BROADCAST) != 0 && ifa->ifa_broadaddr != NULL &&
                    ifa->ifa_broadaddr->sa_family == AF_INET) {
                    struct sockaddr_in *b = (struct sockaddr_in *)ifa->ifa_broadaddr;
                    char ip[INET_ADDRSTRLEN] = { 0 };
                    if (inet_ntop(AF_INET, &b->sin_addr, ip, sizeof(ip)) != NULL) {
                        NSString *s = [NSString stringWithUTF8String:ip];
                        if (s.length > 0 && ![targets containsObject:s]) {
                            [targets addObject:s];
                        }
                    }
                }
            }
            freeifaddrs(ifaddr);
        }
        if (![targets containsObject:@"255.255.255.255"]) {
            [targets addObject:@"255.255.255.255"];
        }

        size_t magicLen = strlen(kDiscoveryMagic);
        for (NSString *addrStr in targets) {
            struct sockaddr_in dst;
            memset(&dst, 0, sizeof(dst));
            dst.sin_len = sizeof(dst);
            dst.sin_family = AF_INET;
            dst.sin_port = htons((uint16_t)targetPort);
            if (inet_pton(AF_INET, [addrStr UTF8String], &dst.sin_addr) == 1) {
                sendto(fd, kDiscoveryMagic, magicLen, 0,
                       (const struct sockaddr *)&dst, sizeof(dst));
            }
        }

        NSTimeInterval deadline = ADNow() + 1.2;
        for (;;) {
            NSTimeInterval left = deadline - ADNow();
            if (left <= 0) break;
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int ms = (int)(left * 1000.0);
            if (ms < 1) ms = 1;
            int rc = poll(&pfd, 1, ms);
            if (rc <= 0) {
                if (rc < 0 && errno == EINTR) continue;
                break;
            }
            if ((pfd.revents & POLLIN) == 0) continue;
            uint8_t buf[512];
            struct sockaddr_in src;
            socklen_t srcLen = sizeof(src);
            ssize_t n = recvfrom(fd, buf, sizeof(buf), 0,
                                 (struct sockaddr *)&src, &srcLen);
            if (n <= 0) continue;
            id obj = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:buf length:(NSUInteger)n]
                                                     options:0
                                                       error:NULL];
            if (![obj isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *dict = (NSDictionary *)obj;
            NSInteger replyPort = [[dict objectForKey:@"port"] integerValue];
            if (replyPort <= 0 || replyPort > 65535) continue;
            char hostBuf[INET_ADDRSTRLEN] = { 0 };
            if (inet_ntop(AF_INET, &src.sin_addr, hostBuf, sizeof(hostBuf)) == NULL) continue;
            NSString *host = [NSString stringWithUTF8String:hostBuf];
            NSString *server = [dict objectForKey:@"server"];
            if (![server isKindOfClass:[NSString class]] || server.length == 0) {
                server = @"AgentDeck IME";
            }
            NSString *key = [NSString stringWithFormat:@"%@:%ld", host, (long)replyPort];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [found addObject:@{
                @"host": host,
                @"port": @(replyPort),
                @"server": server,
            }];
        }
        close(fd);
        NSArray *result = [found copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(result);
        });
    });
}

@end

static void ADReachabilityCallback(SCNetworkReachabilityRef target,
                                   SCNetworkReachabilityFlags flags,
                                   void *info) {
    if (info == NULL) return;
    ADNetClient *client = (__bridge ADNetClient *)info;
    [client _handleReachabilityFlags:flags];
}
