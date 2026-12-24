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
/// most 2 MiB of unsent frames and drops the oldest PCM first when full.
static const NSUInteger kMaxFramePayload = (4u << 20);
static const NSUInteger kMaxTxBytes = (2u << 20);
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

    NSThread *thread = [[NSThread alloc] initWithTarget:self
                                               selector:@selector(_threadMain)
                                                 object:nil];
    [thread start];
}

- (void)stop {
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
    if (![key isKindOfClass:[NSString class]]) return NO;
    if (![key isEqualToString:@"backspace"] && ![key isEqualToString:@"enter"]) {
        return NO;
    }
    NSDictionary *body = @{ @"key": key };
    NSData *json = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    if (json == nil) return NO;
    return [self _enqueueFrameType:kFrameKeyAction payload:json];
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
        case kFrameKeyAction:  accept = (_connected && _handshaked); break;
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
        pthread_mutex_lock(&_lock);
        _handshaked = YES;
        NSUInteger gen = _connectionGeneration;
        pthread_mutex_unlock(&_lock);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self _isCurrentGeneration:gen]) return;
            if ([self.delegate respondsToSelector:@selector(netClient:didHandshake:)]) {
                [self.delegate netClient:self didHandshake:json];
            }
        });
        return;
    }
    if (type == kFrameResult) {
        // Results are only legal while an AUDIO_STOP that carried data is
        // outstanding on this connection. Duplicates and late replies from a
        // previous connection (or from before a reconnect) are dropped.
        if (_awaitingResults == 0) return;
        pthread_mutex_lock(&_lock);
        BOOL handshaked = _handshaked;
        NSUInteger gen = _connectionGeneration;
        pthread_mutex_unlock(&_lock);
        if (!handshaked) return;
        _awaitingResults--;
        NSDictionary *json = nil;
        if (payload.length > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
            if ([obj isKindOfClass:[NSDictionary class]]) json = (NSDictionary *)obj;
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
    _txCurrent = nil;
    _txOffset = 0;
    _awaitingResults = 0;
    _audioHadPCM = NO;
    _peerClosed = NO;
    [_rx setLength:0];
    pthread_mutex_lock(&_lock);
    _connected = NO;
    _handshaked = NO;
    _audioOpen = NO;
    // Unsent frames belong to the dead connection: never replay old PCM or a
    // stale AUDIO_STOP after a reconnect (the next connection starts with HELLO).
    [_txQueue removeAllObjects];
    _txBytes = 0;
    pthread_mutex_unlock(&_lock);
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
            pthread_mutex_unlock(&_lock);
            if (stop) break;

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

            [self _setState:ADNetStateConnected detail:host];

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
                    [self _enqueueFrameType:kFramePing payload:nil];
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

@end
