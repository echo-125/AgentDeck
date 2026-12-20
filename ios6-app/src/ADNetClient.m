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

/// How long to wait between reconnect attempts, in seconds. The first few are
/// quick so a transient blip heals fast; after that it backs off so a PC that is
/// off overnight does not spin.
static const NSTimeInterval kRetryFast = 1.0;
static const NSTimeInterval kRetrySlow = 3.0;
static const int kFastRetries = 5;

/// Send a keepalive this often.
static const NSTimeInterval kPingSeconds = 8.0;
/// If nothing at all arrives for this long, the link is dead even though the
/// socket still looks open. This is what makes a PC restart (or an iOS suspend
/// that silently killed the socket) recover instead of hanging forever.
static const NSTimeInterval kDeadLinkSeconds = 22.0;

@interface ADNetClient () {
    pthread_mutex_t _lock;
    NSMutableData *_tx;
    NSMutableData *_rx;
    int _sock;
    int _wake[2];
    BOOL _stopRequested;
    ADNetState _state;
    /// Bumped on every successful connect so a stale reader cannot report state
    /// for a connection that has already been replaced.
    NSUInteger _generation;
}
@end

@implementation ADNetClient

- (id)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_lock, NULL);
        _tx = [[NSMutableData alloc] init];
        _rx = [[NSMutableData alloc] init];
        _sock = -1;
        _wake[0] = _wake[1] = -1;
        _state = ADNetStateOffline;
        _host = @"192.168.1.100";
        _port = 7801;
        _deviceName = @"iPhone 4s";
    }
    return self;
}

- (void)dealloc {
    [self stop];
    pthread_mutex_destroy(&_lock);
}

- (ADNetState)state {
    pthread_mutex_lock(&_lock);
    ADNetState s = _state;
    pthread_mutex_unlock(&_lock);
    return s;
}

#pragma mark - public

- (void)start {
    pthread_mutex_lock(&_lock);
    if (!_stopRequested && _wake[1] >= 0) {
        // Already running.
        pthread_mutex_unlock(&_lock);
        return;
    }
    _stopRequested = NO;
    pthread_mutex_unlock(&_lock);

    [NSThread detachNewThreadSelector:@selector(_threadMain) toTarget:self withObject:nil];
}

- (void)stop {
    pthread_mutex_lock(&_lock);
    if (_stopRequested) {
        pthread_mutex_unlock(&_lock);
        return;
    }
    _stopRequested = YES;
    pthread_mutex_unlock(&_lock);
    [self _wakeWriter];
}

- (void)reconnectNow {
    // Dropping the socket makes the worker's poll fail, which sends it straight
    // back to the connect step with no backoff.
    pthread_mutex_lock(&_lock);
    if (_sock >= 0) {
        close(_sock);
        _sock = -1;
    }
    [_rx setLength:0];
    [_tx setLength:0];
    pthread_mutex_unlock(&_lock);
    [self _wakeWriter];
}

- (void)sendAudioStart {
    NSData *meta = [@"{\"rate\":16000,\"ch\":1}" dataUsingEncoding:NSUTF8StringEncoding];
    [self _enqueueFrame:kFrameAudioStart payload:meta];
}

- (void)sendPCM:(NSData *)pcm {
    if (pcm.length == 0) return;
    [self _enqueueFrame:kFrameAudioPCM payload:pcm];
}

- (void)sendAudioStop {
    [self _enqueueFrame:kFrameAudioStop payload:nil];
}

#pragma mark - queueing

- (void)_enqueueFrame:(uint8_t)type payload:(NSData *)payload {
    NSUInteger n = payload.length;
    uint8_t hdr[5];
    hdr[0] = type;
    hdr[1] = (uint8_t)((n >> 24) & 0xFF);
    hdr[2] = (uint8_t)((n >> 16) & 0xFF);
    hdr[3] = (uint8_t)((n >> 8) & 0xFF);
    hdr[4] = (uint8_t)(n & 0xFF);

    pthread_mutex_lock(&_lock);
    // A disconnected client must not grow this buffer without bound: audio keeps
    // arriving from the recorder even while the PC is away.
    if (_tx.length < (2u << 20)) {
        [_tx appendBytes:hdr length:5];
        if (n > 0) [_tx appendData:payload];
    }
    pthread_mutex_unlock(&_lock);
    [self _wakeWriter];
}

- (void)_wakeWriter {
    pthread_mutex_lock(&_lock);
    int fd = _wake[1];
    pthread_mutex_unlock(&_lock);
    if (fd >= 0) {
        uint8_t b = 1;
        ssize_t ignored = write(fd, &b, 1);
        (void)ignored;
    }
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

    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(netClient:didChangeState:detail:)]) {
            [self.delegate netClient:self didChangeState:state detail:detail];
        }
    });
}

#pragma mark - worker

- (BOOL)_openSocket:(NSString *)host port:(NSInteger)port {
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;

    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%ld", (long)port);
    if (getaddrinfo([host UTF8String], portStr, &hints, &res) != 0 || res == NULL) {
        return NO;
    }

    int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (fd < 0) {
        freeaddrinfo(res);
        return NO;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    int rc = connect(fd, res->ai_addr, res->ai_addrlen);
    freeaddrinfo(res);
    if (rc != 0 && errno != EINPROGRESS) {
        close(fd);
        return NO;
    }
    if (rc != 0) {
        struct pollfd pfd = { fd, POLLOUT, 0 };
        if (poll(&pfd, 1, 3000) <= 0) {
            close(fd);
            return NO;
        }
        int err = 0;
        socklen_t len = sizeof(err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) != 0 || err != 0) {
            close(fd);
            return NO;
        }
    }
    fcntl(fd, F_SETFL, flags);
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    // Notice a dead peer even when the app is otherwise idle.
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));

    pthread_mutex_lock(&_lock);
    _sock = fd;
    _generation++;
    pthread_mutex_unlock(&_lock);
    return YES;
}

- (void)_closeSocket {
    pthread_mutex_lock(&_lock);
    if (_sock >= 0) {
        close(_sock);
        _sock = -1;
    }
    [_rx setLength:0];
    pthread_mutex_unlock(&_lock);
}

- (void)_flushTx {
    NSData *batch = nil;
    int sock;
    pthread_mutex_lock(&_lock);
    sock = _sock;
    if (sock >= 0 && _tx.length > 0) {
        batch = [_tx copy];
        [_tx setLength:0];
    }
    pthread_mutex_unlock(&_lock);
    if (batch == nil || sock < 0) return;

    const uint8_t *p = batch.bytes;
    NSUInteger left = batch.length;
    while (left > 0) {
        ssize_t n = write(sock, p, left);
        if (n > 0) {
            p += n;
            left -= (NSUInteger)n;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pfd = { sock, POLLOUT, 0 };
            if (poll(&pfd, 1, 2000) <= 0) { [self _closeSocket]; return; }
        } else {
            [self _closeSocket];
            return;
        }
    }
}

- (void)_sendHello {
    NSDictionary *hello = @{
        @"device_id": [self _deviceId],
        @"device_name": self.deviceName ?: @"iPhone 4s",
        @"platform": @"ios6",
        @"trigger_mode": [self _triggerModeName],
        @"sample_rate": @16000,
        @"channels": @1,
        @"proto": @2,
        @"app_version": @"1.0.0",
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:hello options:0 error:NULL];
    if (json != nil) {
        [self _enqueueFrame:kFrameHello payload:json];
    }
}

- (NSString *)_deviceId {
    // Stable across launches so a reconnect reuses the same slot on the PC.
    NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithDictionary:ADLoadPrefs()];
    NSString *saved = [prefs objectForKey:@"deviceId"];
    if ([saved isKindOfClass:[NSString class]] && saved.length > 0) return saved;
    NSString *generated = [NSString stringWithFormat:@"iphone4s-%08x",
                           (unsigned)(arc4random() & 0xFFFFFFFF)];
    [prefs setObject:generated forKey:@"deviceId"];
    ADSavePrefs(prefs);
    return generated;
}

- (NSString *)_triggerModeName {
    NSDictionary *prefs = ADLoadPrefs();
    NSInteger mode = [[prefs objectForKey:ADKeyTriggerMode] integerValue];
    switch (mode) {
        case 1: return @"toggle";
        case 2: return @"touch";
        default: return @"hold";
    }
}

- (void)_readAvailable {
    int sock;
    pthread_mutex_lock(&_lock);
    sock = _sock;
    pthread_mutex_unlock(&_lock);
    if (sock < 0) return;

    uint8_t buf[8192];
    ssize_t n = read(sock, buf, sizeof(buf));
    if (n == 0) { [self _closeSocket]; return; }
    if (n < 0) {
        if (errno != EAGAIN && errno != EWOULDBLOCK) [self _closeSocket];
        return;
    }
    pthread_mutex_lock(&_lock);
    [_rx appendBytes:buf length:(NSUInteger)n];
    NSData *snapshot = [_rx copy];
    pthread_mutex_unlock(&_lock);

    const uint8_t *bytes = snapshot.bytes;
    NSUInteger total = snapshot.length;
    NSUInteger off = 0;
    while (total - off >= 5) {
        uint8_t type = bytes[off];
        uint32_t len = ((uint32_t)bytes[off+1] << 24) | ((uint32_t)bytes[off+2] << 16)
                     | ((uint32_t)bytes[off+3] << 8) | (uint32_t)bytes[off+4];
        if (len > (4u << 20)) { [self _closeSocket]; return; }
        if (total - off - 5 < len) break;
        NSData *payload = [NSData dataWithBytes:bytes + off + 5 length:len];
        off += 5 + len;
        [self _handleFrame:type payload:payload];
    }
    pthread_mutex_lock(&_lock);
    if (off > 0) [_rx replaceBytesInRange:NSMakeRange(0, off) withBytes:NULL length:0];
    pthread_mutex_unlock(&_lock);
}

- (void)_handleFrame:(uint8_t)type payload:(NSData *)payload {
    if (type == kFramePong) return;
    if (type == kFrameHelloAck) {
        NSDictionary *json = nil;
        if (payload.length > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
            if ([obj isKindOfClass:[NSDictionary class]]) json = obj;
        }
        if (json != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([self.delegate respondsToSelector:@selector(netClient:didHandshake:)]) {
                    [self.delegate netClient:self didHandshake:json];
                }
            });
        }
        return;
    }
    if (type == kFrameResult) {
        NSDictionary *json = nil;
        if (payload.length > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
            if ([obj isKindOfClass:[NSDictionary class]]) json = obj;
        }
        if (json == nil) json = @{ @"ok": @NO, @"err": @"bad result json" };
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([self.delegate respondsToSelector:@selector(netClient:didReceiveResult:)]) {
                [self.delegate netClient:self didReceiveResult:json];
            }
        });
    }
}

- (void)_threadMain {
    int pipeFds[2];
    if (pipe(pipeFds) == 0) {
        fcntl(pipeFds[0], F_SETFL, O_NONBLOCK);
        fcntl(pipeFds[1], F_SETFL, O_NONBLOCK);
        pthread_mutex_lock(&_lock);
        _wake[0] = pipeFds[0];
        _wake[1] = pipeFds[1];
        pthread_mutex_unlock(&_lock);
    }

    int attempts = 0;
    while (YES) {
        pthread_mutex_lock(&_lock);
        BOOL stop = _stopRequested;
        pthread_mutex_unlock(&_lock);
        if (stop) break;

        [self _setState:ADNetStateConnecting detail:self.host];
        if (![self _openSocket:self.host port:self.port]) {
            [self _setState:ADNetStateOffline detail:@"connect failed"];
            attempts++;
            NSTimeInterval wait = attempts <= kFastRetries ? kRetryFast : kRetrySlow;
            // Sleep in slices so `stop` and `reconnectNow` stay responsive.
            for (NSTimeInterval slept = 0; slept < wait; slept += 0.1) {
                pthread_mutex_lock(&_lock);
                stop = _stopRequested;
                pthread_mutex_unlock(&_lock);
                if (stop) break;
                [NSThread sleepForTimeInterval:0.1];
            }
            continue;
        }

        attempts = 0;
        [self _setState:ADNetStateConnected detail:self.host];
        [self _sendHello];

        NSTimeInterval lastPing = [NSDate timeIntervalSinceReferenceDate];
        NSTimeInterval lastRx = lastPing;

        while (YES) {
            pthread_mutex_lock(&_lock);
            stop = _stopRequested;
            int sock = _sock;
            pthread_mutex_unlock(&_lock);
            if (stop || sock < 0) break;

            struct pollfd fds[2];
            fds[0].fd = sock;
            fds[0].events = POLLIN;
            fds[1].fd = _wake[0];
            fds[1].events = POLLIN;
            int rc = poll(fds, 2, 500);
            if (rc < 0 && errno != EINTR) break;

            if (rc > 0 && (fds[1].revents & POLLIN)) {
                uint8_t drain[64];
                while (read(_wake[0], drain, sizeof(drain)) > 0) {}
                [self _flushTx];
            }
            if (rc > 0 && (fds[0].revents & (POLLIN | POLLHUP | POLLERR))) {
                [self _readAvailable];
                lastRx = [NSDate timeIntervalSinceReferenceDate];
            }

            NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
            if (now - lastRx > kDeadLinkSeconds) {
                // The socket looks open but nothing has arrived: the PC went
                // away (restart, sleep) and the OS never told us. Reconnect.
                [self _closeSocket];
                break;
            }
            if (now - lastPing > kPingSeconds) {
                lastPing = now;
                [self _enqueueFrame:kFramePing payload:nil];
                [self _flushTx];
            }
        }

        [self _closeSocket];
        [self _setState:ADNetStateOffline detail:@"disconnected"];
        // Brief pause before the next attempt, but never a long one: a PC that
        // just rebooted comes back within seconds.
        for (int i = 0; i < 5; i++) {
            pthread_mutex_lock(&_lock);
            stop = _stopRequested;
            pthread_mutex_unlock(&_lock);
            if (stop) break;
            [NSThread sleepForTimeInterval:0.1];
        }
    }

    [self _closeSocket];
    pthread_mutex_lock(&_lock);
    if (_wake[0] >= 0) { close(_wake[0]); _wake[0] = -1; }
    if (_wake[1] >= 0) { close(_wake[1]); _wake[1] = -1; }
    _stopRequested = YES;
    pthread_mutex_unlock(&_lock);
}

@end
