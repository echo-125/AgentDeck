#import "ADNetClient.h"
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

#define AD_RECONNECT_SECONDS 2.0
#define AD_PING_SECONDS      10.0

@interface ADNetClient () {
    pthread_mutex_t _lock;
    NSMutableData *_tx;       // queued outgoing bytes
    NSMutableData *_rx;       // partial incoming frame
    NSThread *_thread;
    int _sock;
    int _wake[2];
    BOOL _running;
    BOOL _stopRequested;
    ADNetState _state;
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
    }
    return self;
}

- (void)dealloc {
    [self stop];
    pthread_mutex_destroy(&_lock);
}

#pragma mark - public

- (void)start {
    if (_running) return;
    _running = YES;
    _stopRequested = NO;
    _thread = [[NSThread alloc] initWithTarget:self selector:@selector(_threadMain) object:nil];
    [_thread setName:@"ADNetClient"];
    [_thread start];
}

- (void)stop {
    if (!_running) return;
    _stopRequested = YES;
    [self _wakeWriter];
    // Give the worker a moment to unwind; it also closes the socket itself.
    for (int i = 0; i < 20 && _running; i++) {
        [NSThread sleepForTimeInterval:0.05];
    }
    _running = NO;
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
    [_tx appendBytes:hdr length:5];
    if (n > 0) [_tx appendData:payload];
    pthread_mutex_unlock(&_lock);
    [self _wakeWriter];
}

- (void)_wakeWriter {
    if (_wake[1] >= 0) {
        uint8_t b = 1;
        ssize_t ignored = write(_wake[1], &b, 1);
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
    _sock = fd;
    return YES;
}

- (void)_closeSocket {
    if (_sock >= 0) {
        close(_sock);
        _sock = -1;
    }
    pthread_mutex_lock(&_lock);
    [_rx setLength:0];
    pthread_mutex_unlock(&_lock);
}

- (void)_flushTx {
    NSData *batch = nil;
    pthread_mutex_lock(&_lock);
    if (_tx.length > 0) {
        batch = [_tx copy];
        [_tx setLength:0];
    }
    pthread_mutex_unlock(&_lock);
    if (batch == nil || _sock < 0) return;

    const uint8_t *p = batch.bytes;
    NSUInteger left = batch.length;
    while (left > 0 && _sock >= 0) {
        ssize_t n = write(_sock, p, left);
        if (n > 0) {
            p += n;
            left -= (NSUInteger)n;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pfd = { _sock, POLLOUT, 0 };
            if (poll(&pfd, 1, 2000) <= 0) { [self _closeSocket]; return; }
        } else {
            [self _closeSocket];
            return;
        }
    }
}

- (void)_readAvailable {
    uint8_t buf[8192];
    ssize_t n = read(_sock, buf, sizeof(buf));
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
        _wake[0] = pipeFds[0];
        _wake[1] = pipeFds[1];
    }

    while (!_stopRequested) {
        [self _setState:ADNetStateConnecting detail:self.host];
        if (![self _openSocket:self.host port:self.port]) {
            [self _setState:ADNetStateOffline detail:@"connect failed"];
            for (int i = 0; i < 20 && !_stopRequested; i++) [NSThread sleepForTimeInterval:0.1];
            continue;
        }
        [self _setState:ADNetStateConnected detail:self.host];

        NSTimeInterval lastPing = [NSDate timeIntervalSinceReferenceDate];
        while (!_stopRequested && _sock >= 0) {
            struct pollfd fds[2];
            fds[0].fd = _sock;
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
            }
            NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
            if (now - lastPing > AD_PING_SECONDS) {
                lastPing = now;
                [self _enqueueFrame:kFramePing payload:nil];
            }
        }

        [self _closeSocket];
        [self _setState:ADNetStateOffline detail:@"disconnected"];
        for (int i = 0; i < 20 && !_stopRequested; i++) [NSThread sleepForTimeInterval:0.1];
    }

    [self _closeSocket];
    if (_wake[0] >= 0) { close(_wake[0]); _wake[0] = -1; }
    if (_wake[1] >= 0) { close(_wake[1]); _wake[1] = -1; }
    _running = NO;
}

@end
