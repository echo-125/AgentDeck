#import "ADRootViewController.h"
#import "ADNetClient.h"
#import <AVFoundation/AVFoundation.h>
#import <notify.h>
#import <unistd.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <stdarg.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>

#define AD_OFF_FILE "/var/mobile/agentdeck_tweak.off"
#define AD_NOTIFY_DOWN "com.he2000.voicemic.home.down"
#define AD_NOTIFY_UP   "com.he2000.voicemic.home.up"
#define AD_NOTIFY_START "com.he2000.voicemic.ptt.start"
#define AD_NOTIFY_STOP  "com.he2000.voicemic.ptt.stop"
#define AD_NOTIFY_SNAPSHOT "com.he2000.voicemic.snapshot"
#define AD_TOPBAR_H 44.0
#define AD_MAX_LOG 6

static void ADTrace(const char *fmt, ...) {
    static int fd = -2;
    if (fd == -2) fd = open("/var/mobile/voicemic_app.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    char buf[512]; va_list ap; va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf) - 2, fmt, ap); va_end(ap);
    if (n <= 0) return; buf[n++] = '\n'; write(fd, buf, (size_t)n);
}
#define AD_HOLD_SECONDS 0.28

static void ADOnHomeDown(CFNotificationCenterRef center, void *observer, CFStringRef name,
                         const void *object, CFDictionaryRef info);
static void ADOnHomeUp(CFNotificationCenterRef center, void *observer, CFStringRef name,
                       const void *object, CFDictionaryRef info);
static void ADOnPTTStart(CFNotificationCenterRef center, void *observer, CFStringRef name,
                         const void *object, CFDictionaryRef info);
static void ADOnPTTStop(CFNotificationCenterRef center, void *observer, CFStringRef name,
                        const void *object, CFDictionaryRef info);
static void ADOnSnapshot(CFNotificationCenterRef center, void *observer, CFStringRef name,
                         const void *object, CFDictionaryRef info);

@interface ADRootViewController () <ADRecorderDelegate, ADNetClientDelegate>
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UIView *meterFill;
@property (nonatomic, strong) UIView *meterTrack;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIButton *toggleButton;
@property (nonatomic, strong) UIButton *pttButton;
@property (nonatomic, strong) UILabel *pttTitle;
@property (nonatomic, strong) UILabel *pttSubtitle;
@property (nonatomic, strong) UILabel *clockLabel;
@property (nonatomic, strong) NSMutableArray *logLines;
@property (nonatomic, strong) ADRecorder *recorder;
@property (nonatomic, strong) AVAudioPlayer *player;
@property (nonatomic, strong) NSTimer *uiTimer;
@property (nonatomic, strong) NSDate *homeDownAt;
@property (nonatomic, assign) BOOL recording;
@property (nonatomic, assign) BOOL touchRecording;
@property (nonatomic, assign) BOOL homeRecording;
@property (nonatomic, assign) BOOL pttArmed;
@property (nonatomic, assign) BOOL notificationsRegistered;
@property (nonatomic, assign) NSTimeInterval lastDuration;
@property (nonatomic, assign) NSUInteger lastBytes;
@property (nonatomic, assign) CGFloat contentTop;
@property (nonatomic, strong) ADNetClient *net;
@property (nonatomic, strong) UILabel *pcLabel;
@property (nonatomic, assign) ADNetState netState;
@property (nonatomic, assign) BOOL audioSessionOpen;
@end

@implementation ADRootViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    ADTrace("viewDidLoad bounds=%.0fx%.0f", self.view.bounds.size.width, self.view.bounds.size.height);
    // 状态栏保留时 root view 通常是 320x460；若系统给的是 320x480，
    // 才额外让出顶部 20pt，避免二次偏移。
    _contentTop = self.view.bounds.size.height > 470.0 ? 20.0 : 0.0;
    self.view.backgroundColor = [UIColor colorWithRed:0.043 green:0.063 blue:0.094 alpha:1.0];
    self.logLines = [NSMutableArray array];
    self.recorder = [[ADRecorder alloc] init];
    self.recorder.delegate = self;

    [self buildBackground];
    [self buildTopBar];
    [self buildStatusPanel];
    [self buildLogPanel];
    [self buildActionRow];
    [self buildPTTButton];
    [self registerNotifications];
    [self startNetwork];
    [self refreshTweakButton];
    [self appendLog:@"[App] VoiceMic PoC 就绪"];
    [self appendLog:@"[App] 等待 Home 键或触屏"];
    [self updateStatus];

    self.uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 target:self
                                                  selector:@selector(onTick:)
                                                  userInfo:nil repeats:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self captureScreenshot]; });
}

- (void)viewDidUnload {
    [super viewDidUnload];
    [self.uiTimer invalidate];
    self.uiTimer = nil;
}

- (void)dealloc {
    [self.uiTimer invalidate];
    [self unregisterNotifications];
    [self.net stop];
}

- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == UIInterfaceOrientationPortrait;
}

#pragma mark - 布局（全部相对状态栏下方 320x460）

- (void)buildBackground {
    UIImageView *bg = [[UIImageView alloc] initWithFrame:CGRectMake(0, _contentTop, 320, 460)];
    bg.image = [UIImage imageNamed:@"bg_app.png"];
    bg.opaque = YES;
    [self.view addSubview:bg];
}

- (void)buildTopBar {
    UIImageView *bar = [[UIImageView alloc] initWithFrame:CGRectMake(0, _contentTop, 320, AD_TOPBAR_H)];
    bar.image = [UIImage imageNamed:@"bg_topbar.png"];
    bar.opaque = YES;
    [self.view addSubview:bar];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(12, _contentTop + 8, 180, 28)];
    title.backgroundColor = [UIColor clearColor];
    title.text = @"VoiceMic PoC";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:17];
    [self.view addSubview:title];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(12, _contentTop + 27, 180, 14)];
    sub.backgroundColor = [UIColor clearColor];
    sub.text = @"iPhone 4s · iOS 6.1.3";
    sub.textColor = [UIColor colorWithRed:0.55 green:0.62 blue:0.71 alpha:1.0];
    sub.font = [UIFont systemFontOfSize:10];
    [self.view addSubview:sub];

    // PC link status: tap to edit IP:Port. Kept out of the 退出 button's area.
    self.pcLabel = [[UILabel alloc] initWithFrame:CGRectMake(150, _contentTop + 27, 92, 14)];
    self.pcLabel.backgroundColor = [UIColor clearColor];
    self.pcLabel.text = @"PC: 离线";
    self.pcLabel.textAlignment = NSTextAlignmentRight;
    self.pcLabel.textColor = [UIColor colorWithRed:0.85 green:0.42 blue:0.38 alpha:1.0];
    self.pcLabel.font = [UIFont boldSystemFontOfSize:10];
    self.pcLabel.userInteractionEnabled = YES;
    [self.pcLabel addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(onEditEndpoint:)]];
    [self.view addSubview:self.pcLabel];

    UIButton *exit = [UIButton buttonWithType:UIButtonTypeCustom];
    exit.frame = CGRectMake(248, _contentTop + 7, 60, 30);
    [exit setBackgroundImage:[UIImage imageNamed:@"btn_exit.png"] forState:UIControlStateNormal];
    [exit setBackgroundImage:[UIImage imageNamed:@"btn_exit_pressed.png"] forState:UIControlStateHighlighted];
    [exit setTitle:@"退出" forState:UIControlStateNormal];
    [exit setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    exit.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [exit addTarget:self action:@selector(onExit:) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:exit];
}

- (void)buildStatusPanel {
    UIImageView *panel = [[UIImageView alloc] initWithFrame:CGRectMake(12, _contentTop + 54, 296, 92)];
    panel.image = [UIImage imageNamed:@"panel_status.png"];
    [self.view addSubview:panel];

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(24, _contentTop + 64, 272, 24)];
    self.statusLabel.backgroundColor = [UIColor clearColor];
    self.statusLabel.textColor = [UIColor whiteColor];
    self.statusLabel.font = [UIFont boldSystemFontOfSize:18];
    [self.view addSubview:self.statusLabel];

    self.detailLabel = [[UILabel alloc] initWithFrame:CGRectMake(24, _contentTop + 87, 272, 15)];
    self.detailLabel.backgroundColor = [UIColor clearColor];
    self.detailLabel.textColor = [UIColor colorWithRed:0.55 green:0.62 blue:0.71 alpha:1.0];
    self.detailLabel.font = [UIFont systemFontOfSize:11];
    [self.view addSubview:self.detailLabel];

    self.meterTrack = [[UIView alloc] initWithFrame:CGRectMake(24, _contentTop + 112, 264, 12)];
    self.meterTrack.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.11 alpha:1.0];
    [self.view addSubview:self.meterTrack];

    UIImageView *trackImg = [[UIImageView alloc] initWithFrame:self.meterTrack.bounds];
    trackImg.image = [UIImage imageNamed:@"meter_track.png"];
    [self.meterTrack addSubview:trackImg];

    self.meterFill = [[UIView alloc] initWithFrame:CGRectMake(2, 2, 0, 8)];
    self.meterFill.backgroundColor = [UIColor colorWithRed:0.25 green:0.70 blue:0.35 alpha:1.0];
    [self.meterTrack addSubview:self.meterFill];

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(24, _contentTop + 126, 272, 12)];
    hint.backgroundColor = [UIColor clearColor];
    hint.text = @"16 kHz / 16-bit / Mono · 峰值电平";
    hint.textColor = [UIColor colorWithRed:0.42 green:0.48 blue:0.57 alpha:1.0];
    hint.font = [UIFont systemFontOfSize:9];
    [self.view addSubview:hint];
}

- (void)buildLogPanel {
    UIImageView *panel = [[UIImageView alloc] initWithFrame:CGRectMake(12, _contentTop + 154, 296, 128)];
    panel.image = [UIImage imageNamed:@"panel_log.png"];
    [self.view addSubview:panel];

    UILabel *caption = [[UILabel alloc] initWithFrame:CGRectMake(24, _contentTop + 162, 200, 14)];
    caption.backgroundColor = [UIColor clearColor];
    caption.text = @"触发事件";
    caption.textColor = [UIColor colorWithRed:0.55 green:0.62 blue:0.71 alpha:1.0];
    caption.font = [UIFont boldSystemFontOfSize:10];
    [self.view addSubview:caption];

    self.logView = [[UITextView alloc] initWithFrame:CGRectMake(20, _contentTop + 178, 280, 98)];
    self.logView.backgroundColor = [UIColor clearColor];
    self.logView.textColor = [UIColor colorWithRed:0.82 green:0.87 blue:0.94 alpha:1.0];
    self.logView.font = [UIFont fontWithName:@"Courier" size:10.5];
    self.logView.editable = NO;
    self.logView.scrollEnabled = YES;
    self.logView.userInteractionEnabled = NO;
    [self.view addSubview:self.logView];
}

- (void)buildActionRow {
    UIButton *play = [UIButton buttonWithType:UIButtonTypeCustom];
    play.frame = CGRectMake(12, _contentTop + 290, 140, 36);
    [play setBackgroundImage:[UIImage imageNamed:@"btn_secondary.png"] forState:UIControlStateNormal];
    [play setBackgroundImage:[UIImage imageNamed:@"btn_secondary_pressed.png"] forState:UIControlStateHighlighted];
    [play setTitle:@"回放录音" forState:UIControlStateNormal];
    [play setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    play.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [play addTarget:self action:@selector(onPlay:) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:play];
    self.playButton = play;

    UIButton *toggle = [UIButton buttonWithType:UIButtonTypeCustom];
    toggle.frame = CGRectMake(168, _contentTop + 290, 140, 36);
    [toggle setBackgroundImage:[UIImage imageNamed:@"btn_secondary.png"] forState:UIControlStateNormal];
    [toggle setBackgroundImage:[UIImage imageNamed:@"btn_secondary_pressed.png"] forState:UIControlStateHighlighted];
    [toggle setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    toggle.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [toggle addTarget:self action:@selector(onToggleTweak:) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:toggle];
    self.toggleButton = toggle;
}

- (void)buildPTTButton {
    UIButton *ptt = [UIButton buttonWithType:UIButtonTypeCustom];
    ptt.frame = CGRectMake(12, _contentTop + 338, 296, 100);
    [ptt setBackgroundImage:[UIImage imageNamed:@"btn_ptt_idle.png"] forState:UIControlStateNormal];
    [ptt setBackgroundImage:[UIImage imageNamed:@"btn_ptt_pressed.png"] forState:UIControlStateHighlighted];
    [ptt addTarget:self action:@selector(onPTTTouchDown:) forControlEvents:UIControlEventTouchDown];
    [ptt addTarget:self action:@selector(onPTTTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self.view addSubview:ptt];
    self.pttButton = ptt;

    self.pttTitle = [[UILabel alloc] initWithFrame:CGRectMake(0, 26, 296, 32)];
    self.pttTitle.backgroundColor = [UIColor clearColor];
    self.pttTitle.text = @"按住说话";
    self.pttTitle.textAlignment = NSTextAlignmentCenter;
    self.pttTitle.textColor = [UIColor whiteColor];
    self.pttTitle.font = [UIFont boldSystemFontOfSize:26];
    self.pttTitle.userInteractionEnabled = NO;
    [ptt addSubview:self.pttTitle];

    self.pttSubtitle = [[UILabel alloc] initWithFrame:CGRectMake(0, 60, 296, 18)];
    self.pttSubtitle.backgroundColor = [UIColor clearColor];
    self.pttSubtitle.text = @"或长按物理 Home 键";
    self.pttSubtitle.textAlignment = NSTextAlignmentCenter;
    self.pttSubtitle.textColor = [UIColor colorWithRed:0.82 green:0.89 blue:1.0 alpha:1.0];
    self.pttSubtitle.font = [UIFont systemFontOfSize:12];
    self.pttSubtitle.userInteractionEnabled = NO;
    [ptt addSubview:self.pttSubtitle];
}

#pragma mark - 通知

- (void)registerNotifications {
    if (self.notificationsRegistered) return;
    CFNotificationCenterRef c = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(c, (__bridge const void *)self, ADOnHomeDown, CFSTR(AD_NOTIFY_DOWN), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(c, (__bridge const void *)self, ADOnHomeUp, CFSTR(AD_NOTIFY_UP), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(c, (__bridge const void *)self, ADOnPTTStart, CFSTR(AD_NOTIFY_START), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(c, (__bridge const void *)self, ADOnPTTStop, CFSTR(AD_NOTIFY_STOP), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(c, (__bridge const void *)self, ADOnSnapshot, CFSTR(AD_NOTIFY_SNAPSHOT), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    self.notificationsRegistered = YES;
}

- (void)unregisterNotifications {
    if (!self.notificationsRegistered) return;
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self);
    self.notificationsRegistered = NO;
}

#pragma mark - Home 事件

- (void)handleHomeDown {
    self.homeDownAt = [NSDate date];
    self.pttArmed = NO;
    [self appendLog:@"[Home] 按下"];
}

- (void)handleHomeUp {
    NSTimeInterval held = self.homeDownAt ? -[self.homeDownAt timeIntervalSinceNow] : 0;
    [self appendLog:[NSString stringWithFormat:@"[Home] 松手 %.0f ms", held * 1000.0]];
    self.homeDownAt = nil;
    if (self.pttArmed || self.homeRecording) {
        [self stopRecordingFrom:@"Home"];
    }
    self.pttArmed = NO;
}

- (void)handlePTTStart {
    if (self.recording) return;
    self.pttArmed = YES;
    self.homeRecording = YES;
    [self appendLog:@"[Home] 长按开始"];
    [self startRecordingFrom:@"Home"];
}

- (void)handlePTTStop {
    if (!self.homeRecording && !self.recording) return;
    self.homeRecording = NO;
    [self stopRecordingFrom:@"Home"];
}

#pragma mark - 网络（desktop-asr）

- (void)startNetwork {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    id savedHost = [d objectForKey:@"ad_pc_host"];
    id savedPort = [d objectForKey:@"ad_pc_port"];
    NSString *host = [savedHost isKindOfClass:[NSString class]] ? savedHost : nil;
    NSInteger port = [savedPort isKindOfClass:[NSNumber class]] ? [savedPort integerValue] : 0;
    // Sanity-check whatever came out of preferences: a corrupt plist must never
    // be able to point the socket at garbage.
    if (host.length < 7 || [host rangeOfString:@"."].location == NSNotFound) host = @"192.168.1.100";
    if (port < 1 || port > 65535) port = 7801;

    self.net = [[ADNetClient alloc] init];
    self.net.delegate = self;
    self.net.host = host;
    self.net.port = port;
    [self.net start];
    ADTrace("net start host=%s port=%ld", [host UTF8String] ?: "(nil)", (long)port);
}

- (void)netClient:(ADNetClient *)client didChangeState:(ADNetState)state detail:(NSString *)detail {
    self.netState = state;
    if (state == ADNetStateConnected) {
        self.pcLabel.text = @"PC: 已连";
        self.pcLabel.textColor = [UIColor colorWithRed:0.36 green:0.85 blue:0.51 alpha:1.0];
        [self appendLog:@"[Net] 已连接 PC"];
    } else {
        self.pcLabel.text = @"PC: 离线";
        self.pcLabel.textColor = [UIColor colorWithRed:0.85 green:0.42 blue:0.38 alpha:1.0];
        if (state == ADNetStateOffline) {
            [self appendLog:@"[Net] 离线，2s 后重连"];
        }
    }
}

- (void)netClient:(ADNetClient *)client didReceiveResult:(NSDictionary *)result {
    BOOL ok = [[result objectForKey:@"ok"] boolValue];
    NSString *text = [result objectForKey:@"text"];
    NSString *err = [result objectForKey:@"err"];
    NSNumber *ms = [result objectForKey:@"ms"];
    if (ok && text.length > 0) {
        [self appendLog:[NSString stringWithFormat:@"[ASR] %@ (%@ ms)", text, ms ?: @0]];
    } else {
        [self appendLog:[NSString stringWithFormat:@"[ASR] 失败 %@", err.length ? err : @"unknown"]];
    }
}

- (void)onEditEndpoint:(id)sender {
    UIAlertView *alert = [[UIAlertView alloc] initWithTitle:@"PC 地址"
                                                    message:@"格式 IP:Port"
                                                   delegate:self
                                          cancelButtonTitle:@"取消"
                                          otherButtonTitles:@"保存", nil];
    alert.alertViewStyle = UIAlertViewStylePlainTextInput;
    UITextField *field = [alert textFieldAtIndex:0];
    field.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    field.text = [NSString stringWithFormat:@"%@:%ld", self.net.host, (long)self.net.port];
    [alert show];
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex != alertView.firstOtherButtonIndex) return;
    NSString *raw = [[alertView textFieldAtIndex:0].text stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange colon = [raw rangeOfString:@":" options:NSBackwardsSearch];
    if (colon.location == NSNotFound) {
        [self appendLog:@"[Net] 地址格式错误"];
        return;
    }
    NSString *host = [raw substringToIndex:colon.location];
    NSInteger port = [[raw substringFromIndex:colon.location + 1] integerValue];
    if (host.length == 0 || port <= 0 || port > 65535) {
        [self appendLog:@"[Net] 地址格式错误"];
        return;
    }
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setObject:host forKey:@"ad_pc_host"];
    [d setInteger:port forKey:@"ad_pc_port"];
    [d synchronize];

    [self.net stop];
    self.net = [[ADNetClient alloc] init];
    self.net.delegate = self;
    self.net.host = host;
    self.net.port = port;
    [self.net start];
    [self appendLog:[NSString stringWithFormat:@"[Net] 切换到 %@:%ld", host, (long)port]];
}

#pragma mark - 录音

- (void)startRecordingFrom:(NSString *)source {
    if (self.recording) return;
    self.lastBytes = 0;
    self.lastDuration = 0;
    if ([self.recorder start]) {
        self.recording = YES;
        [self setPTTActive:YES];
        [self appendLog:[NSString stringWithFormat:@"[Audio] 开始 (%@)", source]];
        if (self.netState == ADNetStateConnected) {
            [self.net sendAudioStart];
            self.audioSessionOpen = YES;
        }
        [self updateStatus];
    }
}

- (void)stopRecordingFrom:(NSString *)source {
    if (!self.recording) return;
    [self.recorder stop];
    self.recording = NO;
    [self setPTTActive:NO];
    if (self.audioSessionOpen) {
        [self.net sendAudioStop];
        self.audioSessionOpen = NO;
    }
}

- (void)setPTTActive:(BOOL)active {
    NSString *img = active ? @"btn_ptt_active.png" : @"btn_ptt_idle.png";
    [self.pttButton setBackgroundImage:[UIImage imageNamed:img] forState:UIControlStateNormal];
    [self.pttButton setBackgroundImage:[UIImage imageNamed:@"btn_ptt_pressed.png"] forState:UIControlStateHighlighted];
    self.pttTitle.text = active ? @"录音中…" : @"按住说话";
}

#pragma mark - ADRecorderDelegate

- (void)recorderDidStart:(ADRecorder *)recorder {
    [self updateStatus];
}

- (void)recorderDidStop:(ADRecorder *)recorder bytes:(NSUInteger)bytes
              duration:(NSTimeInterval)duration peakLevel:(float)peak {
    self.lastBytes = bytes;
    self.lastDuration = duration;
    self.recording = NO;
    [self setPTTActive:NO];
    [self appendLog:[NSString stringWithFormat:@"[Audio] 录制 %.1f KB / %.1f s", bytes / 1024.0, duration]];
    [self updateStatus];
}

- (void)recorderDidStreamPCM:(NSData *)pcm {
    if (self.netState == ADNetStateConnected) {
        [self.net sendPCM:pcm];
    }
}

- (void)recorderDidUpdateLevel:(float)level elapsed:(NSTimeInterval)elapsed {
    CGFloat w = 260.0 * MAX(0.02, MIN(1.0, level * 2.2));
    CGRect f = self.meterFill.frame;
    f.size.width = w;
    self.meterFill.frame = f;
    self.meterFill.backgroundColor = level > 0.75
        ? [UIColor colorWithRed:0.88 green:0.29 blue:0.24 alpha:1.0]
        : [UIColor colorWithRed:0.25 green:0.70 blue:0.35 alpha:1.0];
}

- (void)recorderDidFail:(ADRecorder *)recorder message:(NSString *)message {
    self.recording = NO;
    [self setPTTActive:NO];
    [self appendLog:[NSString stringWithFormat:@"[Audio] 失败 %@", message]];
    [self updateStatus];
}

#pragma mark - 定时刷新

- (void)onTick:(NSTimer *)timer {
    [self updateStatus];
    [self refreshTweakButton];
}

- (void)updateStatus {
    if (self.recording) {
        NSTimeInterval d = self.recorder.duration;
        self.statusLabel.text = [NSString stringWithFormat:@"录音中 %.1fs", d];
        self.statusLabel.textColor = [UIColor colorWithRed:1.0 green:0.42 blue:0.38 alpha:1.0];
        self.detailLabel.text = [NSString stringWithFormat:@"实时 %lu B · 峰值 %.2f",
                                 (unsigned long)self.recorder.byteCount, self.recorder.peakLevel];
    } else if (self.lastBytes > 0) {
        self.statusLabel.text = [NSString stringWithFormat:@"已完成 %.1fs (%.1f KB)",
                                 self.lastDuration, self.lastBytes / 1024.0];
        self.statusLabel.textColor = [UIColor colorWithRed:0.36 green:0.85 blue:0.51 alpha:1.0];
        self.detailLabel.text = @"可回放 · WAV 44 字节头";
        CGRect f = self.meterFill.frame; f.size.width = 0; self.meterFill.frame = f;
    } else {
        self.statusLabel.text = @"待命";
        self.statusLabel.textColor = [UIColor whiteColor];
        self.detailLabel.text = @"按住说话 或 长按 Home 键";
    }
}

#pragma mark - 按钮

- (void)onExit:(id)sender {
    [self appendLog:@"[App] 退出"];
    exit(0);
}

- (void)onPlay:(id)sender {
    if (self.lastBytes == 0) {
        [self appendLog:@"[Play] 还没有录音"];
        return;
    }
    NSData *wav = [self.recorder wavData];
    NSError *error = nil;
    self.player = [[AVAudioPlayer alloc] initWithData:wav error:&error];
    if (self.player == nil) {
        [self appendLog:[NSString stringWithFormat:@"[Play] 失败 %@", [error localizedDescription]]];
        return;
    }
    [self.player setVolume:1.0];
    [self.player prepareToPlay];
    [self.player play];
    [self appendLog:[NSString stringWithFormat:@"[Play] 回放 %.1f KB", [wav length] / 1024.0]];
}

- (void)onToggleTweak:(id)sender {
    BOOL off = [[NSFileManager defaultManager] fileExistsAtPath:@AD_OFF_FILE];
    if (off) {
        [[NSFileManager defaultManager] removeItemAtPath:@AD_OFF_FILE error:NULL];
        [self appendLog:@"[Tweak] 已启用 Home 接管"];
    } else {
        [[NSData data] writeToFile:@AD_OFF_FILE atomically:YES];
        [self appendLog:@"[Tweak] 已禁用 Home 接管"];
    }
    [self refreshTweakButton];
}

- (void)refreshTweakButton {
    BOOL off = [[NSFileManager defaultManager] fileExistsAtPath:@AD_OFF_FILE];
    NSString *title = off ? @"Tweak: 关" : @"Tweak: 开";
    [self.toggleButton setTitle:title forState:UIControlStateNormal];
}

#pragma mark - 触屏按住

- (void)onPTTTouchDown:(id)sender {
    if (self.recording) return;
    self.touchRecording = YES;
    [self appendLog:@"[Touch] 触屏开始"];
    [self startRecordingFrom:@"Touch"];
}

- (void)onPTTTouchUp:(id)sender {
    if (!self.touchRecording) return;
    self.touchRecording = NO;
    [self appendLog:@"[Touch] 触屏结束"];
    [self stopRecordingFrom:@"Touch"];
}

#pragma mark - 截图取证

- (void)captureScreenshot {
    // UIGetScreenImage 是 iOS 6 的私有全屏截图入口，包含状态栏。
    typedef CGImageRef (*ScreenImageFn)(void);
    static ScreenImageFn screenFn = NULL;
    static BOOL looked = NO;
    if (!looked) {
        looked = YES;
        screenFn = (ScreenImageFn)dlsym(RTLD_DEFAULT, "UIGetScreenImage");
    }
    UIImage *image = nil;
    if (screenFn != NULL) {
        CGImageRef cg = screenFn();
        if (cg != NULL) {
            image = [UIImage imageWithCGImage:cg];
            CGImageRelease(cg);
        }
    }
    if (image == nil) {
        UIWindow *w = self.view.window;
        UIGraphicsBeginImageContextWithOptions(w.bounds.size, YES, 0.0);
        [w.layer renderInContext:UIGraphicsGetCurrentContext()];
        image = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    }
    NSData *png = UIImagePNGRepresentation(image);
    [png writeToFile:@"/var/mobile/voicemic_screenshot.png" atomically:YES];
}

#pragma mark - 日志

- (void)appendLog:(NSString *)line {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    [f setDateFormat:@"HH:mm:ss"];
    NSString *stamped = [NSString stringWithFormat:@"%@ %@", [f stringFromDate:[NSDate date]], line];
    [self.logLines addObject:stamped];
    while ([self.logLines count] > AD_MAX_LOG) [self.logLines removeObjectAtIndex:0];
    NSArray *reversed = [[self.logLines reverseObjectEnumerator] allObjects];
    self.logView.text = [reversed componentsJoinedByString:@"\n"];
    [self.logView setContentOffset:CGPointZero animated:NO];
}

@end

#pragma mark - Darwin 回调

static void ADOnHomeDown(CFNotificationCenterRef center, void *observer, CFStringRef name,
                         const void *object, CFDictionaryRef info) {
    ADRootViewController *vc = (__bridge ADRootViewController *)observer;
    [vc performSelectorOnMainThread:@selector(handleHomeDown) withObject:nil waitUntilDone:NO];
}

static void ADOnHomeUp(CFNotificationCenterRef center, void *observer, CFStringRef name,
                       const void *object, CFDictionaryRef info) {
    ADRootViewController *vc = (__bridge ADRootViewController *)observer;
    [vc performSelectorOnMainThread:@selector(handleHomeUp) withObject:nil waitUntilDone:NO];
}

static void ADOnPTTStart(CFNotificationCenterRef center, void *observer, CFStringRef name,
                         const void *object, CFDictionaryRef info) {
    ADRootViewController *vc = (__bridge ADRootViewController *)observer;
    [vc performSelectorOnMainThread:@selector(handlePTTStart) withObject:nil waitUntilDone:NO];
}

static void ADOnPTTStop(CFNotificationCenterRef center, void *observer, CFStringRef name,
                        const void *object, CFDictionaryRef info) {
    ADRootViewController *vc = (__bridge ADRootViewController *)observer;
    [vc performSelectorOnMainThread:@selector(handlePTTStop) withObject:nil waitUntilDone:NO];
}

static void ADOnSnapshot(CFNotificationCenterRef center, void *observer, CFStringRef name,
                         const void *object, CFDictionaryRef info) {
    ADRootViewController *vc = (__bridge ADRootViewController *)observer;
    [vc performSelectorOnMainThread:@selector(captureScreenshot) withObject:nil waitUntilDone:NO];
}
