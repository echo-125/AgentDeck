//
//  ADRootViewController.m — the main voice screen.
//
//  Layout is a plain UINavigationController-based screen: the 20 pt status bar
//  stays, the nav bar sits below it, and everything else is laid out from
//  `self.view.bounds` at viewDidLoad. Nothing uses auto layout, because iOS 6
//  needs no constraints for a single portrait screen and the PoC showed that
//  hand-laid frames are easier to reason about on a 320x416 content area.
//

#import "ADRootViewController.h"
#import "ADSettings.h"
#import "ADSettingsViewController.h"
#import "ADRecorder.h"
#import "ADNetClient.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <notify.h>
#import <unistd.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <stdarg.h>
#import <dlfcn.h>

#define AD_MAX_LOG 5

static void ADTrace(const char *fmt, ...) {
    static int fd = -2;
    if (fd == -2) fd = open("/var/mobile/agentdeck_app.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    char buf[512]; va_list ap; va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf) - 2, fmt, ap); va_end(ap);
    if (n <= 0) return; buf[n++] = '\n';
    ssize_t w = write(fd, buf, (size_t)n); (void)w;
}

/// Darwin-notification trampoline. Declared up front because `registerNotifications`
/// refers to it before its definition at the bottom of the file.
static void ADOnDarwin(CFNotificationCenterRef center, void *observer, CFStringRef name,
                       const void *object, CFDictionaryRef info);

@interface ADRootViewController () <ADRecorderDelegate, ADNetClientDelegate>
@property (nonatomic, strong) UILabel *statusLabel;@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UILabel *linkLabel;
@property (nonatomic, strong) UILabel *modeLabel;
@property (nonatomic, strong) UIView *meterFill;
@property (nonatomic, strong) UIView *meterTrack;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIButton *reconnectButton;
@property (nonatomic, strong) UIView *logPanel;
@property (nonatomic, strong) UIView *statusPanel;
@property (nonatomic, strong) UIButton *pttButton;
@property (nonatomic, strong) UILabel *pttTitle;
@property (nonatomic, strong) UILabel *pttSubtitle;
@property (nonatomic, strong) NSMutableArray *logLines;
@property (nonatomic, strong) ADRecorder *recorder;
@property (nonatomic, strong) AVAudioPlayer *player;
@property (nonatomic, strong) NSTimer *uiTimer;
@property (nonatomic, strong) ADNetClient *net;
@property (nonatomic, assign) ADNetState netState;
@property (nonatomic, assign) BOOL recording;
@property (nonatomic, assign) BOOL touchRecording;
@property (nonatomic, assign) BOOL homeRecording;
@property (nonatomic, assign) BOOL audioSessionOpen;
@property (nonatomic, assign) BOOL notificationsRegistered;
@property (nonatomic, assign) NSTimeInterval lastDuration;
@property (nonatomic, assign) NSUInteger lastBytes;
@property (nonatomic, assign) ADTriggerMode triggerMode;
@property (nonatomic, assign) int toggleToken;
@end

@implementation ADRootViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    ADTrace("viewDidLoad %.0fx%.0f nav=%.0f status=%.0f frame=%@",
            self.view.bounds.size.width, self.view.bounds.size.height,
            self.navigationController.navigationBar.frame.size.height,
            [UIApplication sharedApplication].statusBarFrame.size.height,
            NSStringFromCGRect(self.view.frame));

    self.title = @"语音输入";
    self.view.backgroundColor = [UIColor colorWithRed:0.94 green:0.94 blue:0.95 alpha:1.0];
    self.logLines = [NSMutableArray array];
    self.recorder = [[ADRecorder alloc] init];
    self.recorder.delegate = self;

    // Left: the settings screen. Right: an always-available escape hatch, so a
    // misbehaving tweak can never trap the user inside this app.
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"设置"
                                         style:UIBarButtonItemStyleBordered
                                        target:self
                                        action:@selector(onSettings:)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"退出"
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(onExit:)];

    [self buildStatusPanel];
    [self buildLogPanel];
    [self buildPTTButton];
    [self registerNotifications];
    [self applySettings];
    [self startNetwork];
    [self appendLog:@"[App] 就绪"];

    self.uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 target:self
                                                  selector:@selector(onTick:)
                                                  userInfo:nil repeats:YES];

    // Write one screenshot shortly after launch so a headless deploy can be
    // checked without touching the phone.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self captureScreenshot]; });
}

/// Saves the current screen to /var/mobile/agentdeck_screenshot.png.
///
/// `UIGetScreenImage` is the iOS 6 private entry point that includes the status
/// bar; the layer render is only a fallback for when the symbol is unavailable.
- (void)captureScreenshot {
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
    [png writeToFile:@"/var/mobile/agentdeck_screenshot.png" atomically:YES];
    ADTrace("screenshot %lu bytes", (unsigned long)[png length]);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // `viewDidLoad` runs before the navigation controller has applied its bar
    // inset, so the bottom-anchored rows are positioned here, where the geometry
    // is final. Re-running it is cheap and also covers a return from settings.
    [self layoutBottomAnchoredViews];
    [self applySettings];
}

/// Positions every block against the real content box.
///
/// The four blocks are laid out bottom-up from a single margin constant, so the
/// gaps stay even and the button never touches the screen edge:
///
///   [ status card 104 ]  8  [ log panel (fills) ]  10  [ buttons 36 ]  10  [ PTT 96 ]  12
- (void)layoutBottomAnchoredViews {
    CGFloat width = self.view.bounds.size.width;
    CGFloat height = [self contentHeight];
    const CGFloat margin = 12.0;
    const CGFloat gap = 10.0;
    const CGFloat pttH = 96.0;
    const CGFloat rowH = 36.0;
    const CGFloat statusH = 104.0;

    // Bottom-up: PTT sits `margin` above the edge, the button row above it.
    CGFloat pttY = height - margin - pttH;
    CGFloat rowY = pttY - gap - rowH;
    CGFloat logBottom = rowY - gap;

    self.playButton.frame = CGRectMake(10, rowY, (width - 26) / 2, rowH);
    self.reconnectButton.frame = CGRectMake(10 + (width - 26) / 2 + 6, rowY, (width - 26) / 2, rowH);
    self.pttButton.frame = CGRectMake(10, pttY, width - 20, pttH);

    // Top-down: the status card starts one margin below the nav bar.
    CGFloat statusY = margin;
    self.statusPanel.frame = CGRectMake(10, statusY, width - 20, statusH);

    CGFloat logTop = statusY + statusH + gap;
    CGFloat logH = logBottom - logTop;
    if (logH < 56.0) logH = 56.0;
    self.logPanel.frame = CGRectMake(10, logTop, width - 20, logH);
    self.logView.frame = CGRectMake(10, 22, width - 40, logH - 26);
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
    [UIApplication sharedApplication].idleTimerDisabled = NO;
}

- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == UIInterfaceOrientationPortrait;
}

#pragma mark - 布局

- (CGFloat)contentTop {
    // Zero, deliberately.
    //
    // A UINavigationController positions its child view *below* the bar, so
    // y=0 in this view's coordinate space is already just under the nav bar.
    // Adding the 44 pt bar height here is what produced the blank strip between
    // the bar and the first card.
    return 0.0;
}

/// Height available to this view. `bounds.size.height` already excludes the nav
/// bar because the controller inset the frame.
- (CGFloat)contentHeight {
    return self.view.bounds.size.height;
}

- (void)buildStatusPanel {
    CGFloat top = [self contentTop] + 12.0;
    CGFloat width = self.view.bounds.size.width;

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(10, top, width - 20, 104)];
    self.statusPanel = panel;
    panel.backgroundColor = [UIColor whiteColor];
    panel.layer.cornerRadius = 10.0;
    // A plain background colour (not a rounded clip) keeps this off the
    // offscreen-render path that made iOS 6 scroll slowly in the PoC.
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:0.85 alpha:1.0].CGColor;
    [self.view addSubview:panel];

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 10, width - 48, 26)];
    self.statusLabel.backgroundColor = [UIColor clearColor];
    self.statusLabel.textColor = [UIColor darkTextColor];
    self.statusLabel.font = [UIFont boldSystemFontOfSize:20];
    self.statusLabel.text = @"待命";
    [panel addSubview:self.statusLabel];

    self.detailLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 34, width - 48, 16)];
    self.detailLabel.backgroundColor = [UIColor clearColor];
    self.detailLabel.textColor = [UIColor grayColor];
    self.detailLabel.font = [UIFont systemFontOfSize:12];
    [panel addSubview:self.detailLabel];

    self.linkLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 52, width - 48, 16)];
    self.linkLabel.backgroundColor = [UIColor clearColor];
    self.linkLabel.textColor = [UIColor grayColor];
    self.linkLabel.font = [UIFont systemFontOfSize:12];
    [panel addSubview:self.linkLabel];

    self.modeLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 70, width - 48, 16)];
    self.modeLabel.backgroundColor = [UIColor clearColor];
    self.modeLabel.textColor = [UIColor grayColor];
    self.modeLabel.font = [UIFont systemFontOfSize:12];
    [panel addSubview:self.modeLabel];

    self.meterTrack = [[UIView alloc] initWithFrame:CGRectMake(14, 90, width - 48, 6)];
    self.meterTrack.backgroundColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    [panel addSubview:self.meterTrack];

    self.meterFill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 6)];
    self.meterFill.backgroundColor = [UIColor colorWithRed:0.20 green:0.65 blue:0.35 alpha:1.0];
    [self.meterTrack addSubview:self.meterFill];
}

- (void)buildLogPanel {
    CGFloat top = [self contentTop] + 124.0;
    CGFloat width = self.view.bounds.size.width;
    // The log panel fills whatever is left between the status panel and the
    // button row, so the same layout works on a 3.5" 4s without hand-tuning.
    CGFloat pttH = 96.0;
    CGFloat rowY = [self contentTop] + [self contentHeight] - 12.0 - 36.0 - 10.0 - pttH;
    CGFloat logH = rowY - 10.0 - top;
    if (logH < 60.0) logH = 60.0;

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(10, top, width - 20, logH)];
    self.logPanel = panel;
    panel.backgroundColor = [UIColor whiteColor];
    panel.layer.cornerRadius = 10.0;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:0.85 alpha:1.0].CGColor;
    [self.view addSubview:panel];

    UILabel *caption = [[UILabel alloc] initWithFrame:CGRectMake(14, 6, 200, 14)];
    caption.backgroundColor = [UIColor clearColor];
    caption.text = @"最近识别";
    caption.textColor = [UIColor grayColor];
    caption.font = [UIFont boldSystemFontOfSize:11];
    [panel addSubview:caption];

    self.logView = [[UITextView alloc] initWithFrame:CGRectMake(10, 22, width - 40, logH - 26)];
    self.logView.backgroundColor = [UIColor clearColor];
    self.logView.textColor = [UIColor darkTextColor];
    self.logView.font = [UIFont systemFontOfSize:11];
    self.logView.editable = NO;
    self.logView.scrollEnabled = NO;
    self.logView.userInteractionEnabled = NO;
    [panel addSubview:self.logView];
}

- (void)buildPTTButton {
    CGFloat width = self.view.bounds.size.width;
    // Pin the button row to the bottom of the *view*, not of the screen: with a
    // nav bar the view starts below it, so `bounds.size.height` already excludes
    // the 20 pt status bar and the 44 pt nav bar. Using the screen height here
    // is what pushed the button off the bottom edge.
    CGFloat pttH = 96.0;
    CGFloat rowY = [self contentTop] + [self contentHeight] - 12.0 - 36.0 - 10.0 - pttH;
    CGFloat pttY = rowY + 36.0 + 10.0;

    self.playButton = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    self.playButton.frame = CGRectMake(10, rowY, (width - 26) / 2, 36);
    [self.playButton setTitle:@"回放录音" forState:UIControlStateNormal];
    self.playButton.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [self.playButton addTarget:self action:@selector(onPlay:)
              forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.playButton];

    self.reconnectButton = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    self.reconnectButton.frame = CGRectMake(10 + (width - 26) / 2 + 6, rowY, (width - 26) / 2, 36);
    [self.reconnectButton setTitle:@"重新连接" forState:UIControlStateNormal];
    self.reconnectButton.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [self.reconnectButton addTarget:self action:@selector(onReconnect:)
                   forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.reconnectButton];

    self.pttButton = [UIButton buttonWithType:UIButtonTypeCustom];
    self.pttButton.frame = CGRectMake(10, pttY, width - 20, pttH);
    self.pttButton.backgroundColor = [UIColor colorWithRed:0.16 green:0.47 blue:0.86 alpha:1.0];
    self.pttButton.layer.cornerRadius = 10.0;
    [self.pttButton addTarget:self action:@selector(onPTTTouchDown:)
             forControlEvents:UIControlEventTouchDown];
    [self.pttButton addTarget:self action:@selector(onPTTTouchUp:)
             forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside
                           | UIControlEventTouchCancel];
    [self.view addSubview:self.pttButton];

    self.pttTitle = [[UILabel alloc] initWithFrame:CGRectMake(0, 26, width - 20, 32)];
    self.pttTitle.backgroundColor = [UIColor clearColor];
    self.pttTitle.text = @"按住说话";
    self.pttTitle.textAlignment = NSTextAlignmentCenter;
    self.pttTitle.textColor = [UIColor whiteColor];
    self.pttTitle.font = [UIFont boldSystemFontOfSize:26];
    self.pttTitle.userInteractionEnabled = NO;
    [self.pttButton addSubview:self.pttTitle];

    self.pttSubtitle = [[UILabel alloc] initWithFrame:CGRectMake(8, 58, width - 36, 16)];
    self.pttSubtitle.backgroundColor = [UIColor clearColor];
    self.pttSubtitle.text = @"";
    self.pttSubtitle.textAlignment = NSTextAlignmentCenter;
    self.pttSubtitle.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    self.pttSubtitle.font = [UIFont systemFontOfSize:11];
    self.pttSubtitle.userInteractionEnabled = NO;
    self.pttButton.clipsToBounds = NO;
    [self.pttButton addSubview:self.pttSubtitle];
}

#pragma mark - 设置

- (void)applySettings {
    NSDictionary *prefs = ADLoadPrefs();
    self.triggerMode = ADSanitizeTriggerMode([[prefs objectForKey:ADKeyTriggerMode] integerValue]);

    // Screen-awake and the Home-key takeover are the two settings that change
    // app behaviour rather than just the link, so they are applied here.
    BOOL alwaysOn = [[prefs objectForKey:ADKeyScreenAlwaysOn] boolValue];
    [UIApplication sharedApplication].idleTimerDisabled = alwaysOn;

    self.pttSubtitle.text = ADTriggerModeDetail(self.triggerMode);
    self.modeLabel.text = [NSString stringWithFormat:@"唤起方式: %@",
                           ADTriggerModeTitle(self.triggerMode)];

    NSString *name = ADSanitizeDeviceName([prefs objectForKey:ADKeyDeviceName]);
    NSString *host = ADSanitizeHost([prefs objectForKey:ADKeyPCHost]);
    NSInteger port = ADSanitizePort([[prefs objectForKey:ADKeyPCPort] integerValue]);
    if (![self.net.host isEqualToString:host] || self.net.port != port) {
        self.net.host = host;
        self.net.port = port;
        [self.net reconnectNow];
    }
    if (![self.net.deviceName isEqualToString:name]) {
        self.net.deviceName = name;
    }
    [self updateStatus];
}

- (void)forceStartRecording {
    ADTrace("forceStartRecording");
    [self startRecordingFrom:@"Force"];
}

- (void)onSettings:(id)sender {
    ADSettingsViewController *vc = [[ADSettingsViewController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

/// The escape hatch. `exit(0)` is what the PoC used and it is the only reliable
/// way to leave on iOS 6 when a tweak may be holding the Home key.
- (void)onExit:(id)sender {
    [self appendLog:@"[App] 退出"];
    exit(0);
}

#pragma mark - 通知

- (void)registerNotifications {
    if (self.notificationsRegistered) return;
    CFNotificationCenterRef c = CFNotificationCenterGetDarwinNotifyCenter();
    const void *observer = (__bridge const void *)self;
    CFNotificationCenterAddObserver(c, observer, ADOnDarwin, (__bridge CFStringRef)ADNotifyPTTStart, NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(c, observer, ADOnDarwin, (__bridge CFStringRef)ADNotifyPTTStop, NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(c, observer, ADOnDarwin, (__bridge CFStringRef)ADNotifyToggleFlip, NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(c, observer, ADOnDarwin, (__bridge CFStringRef)ADNotifyHomeDown, NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(c, observer, ADOnDarwin, (__bridge CFStringRef)ADNotifyHomeUp, NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(c, observer, ADOnDarwin, (__bridge CFStringRef)ADNotifySettingsChanged, NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    self.notificationsRegistered = YES;
}

- (void)unregisterNotifications {
    if (!self.notificationsRegistered) return;
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
    self.notificationsRegistered = NO;
}

- (void)handleDarwin:(NSString *)name {
    ADTrace("darwin %s", [name UTF8String]);
    if ([name isEqualToString:ADNotifyPTTStart]) {
        [self handlePTTStart];
    } else if ([name isEqualToString:ADNotifyPTTStop]) {
        [self handlePTTStop];
    } else if ([name isEqualToString:ADNotifyToggleFlip]) {
        [self handleToggleFlip];
    } else if ([name isEqualToString:ADNotifyHomeDown]) {
        [self appendLog:@"[Home] 按下"];
    } else if ([name isEqualToString:ADNotifyHomeUp]) {
        [self appendLog:@"[Home] 松手"];
    } else if ([name isEqualToString:ADNotifySettingsChanged]) {
        [self applySettings];
    }
}

#pragma mark - Home 事件

- (void)handlePTTStart {
    // Hold mode only. A toggle-mode tap never posts this.
    ADTrace("handlePTTStart mode=%d recording=%d", (int)self.triggerMode, (int)self.recording);
    if (self.triggerMode != ADTriggerModeHold) return;
    if (self.recording) return;
    self.homeRecording = YES;
    [self appendLog:@"[Home] 长按开始"];
    [self startRecordingFrom:@"Home"];
}

- (void)handlePTTStop {
    if (self.triggerMode != ADTriggerModeHold) return;
    if (!self.homeRecording && !self.recording) return;
    self.homeRecording = NO;
    [self stopRecordingFrom:@"Home"];
}

- (void)handleToggleFlip {
    if (self.triggerMode != ADTriggerModeToggle) return;
    if (self.recording) {
        [self appendLog:@"[Home] 短按停止"];
        [self stopRecordingFrom:@"Toggle"];
    } else {
        [self appendLog:@"[Home] 短按开始"];
        [self startRecordingFrom:@"Toggle"];
    }
}

#pragma mark - 网络

- (void)startNetwork {
    NSDictionary *prefs = ADLoadPrefs();
    self.net = [[ADNetClient alloc] init];
    self.net.delegate = self;
    self.net.host = ADSanitizeHost([prefs objectForKey:ADKeyPCHost]);
    self.net.port = ADSanitizePort([[prefs objectForKey:ADKeyPCPort] integerValue]);
    self.net.deviceName = ADSanitizeDeviceName([prefs objectForKey:ADKeyDeviceName]);
    [self.net start];
    ADTrace("net start %s:%ld", [self.net.host UTF8String], (long)self.net.port);
}

- (void)onReconnect:(id)sender {
    [self appendLog:@"[Net] 手动重连"];
    [self.net reconnectNow];
}

- (void)netClient:(ADNetClient *)client didChangeState:(ADNetState)state detail:(NSString *)detail {
    self.netState = state;
    if (state == ADNetStateConnected) {
        [self appendLog:@"[Net] 已连接 PC"];
    } else if (state == ADNetStateOffline) {
        [self appendLog:@"[Net] 离线，自动重连中"];
    }
    [self updateStatus];
}

- (void)netClient:(ADNetClient *)client didHandshake:(NSDictionary *)ack {
    NSString *session = [ack objectForKey:@"session"];
    if ([session isKindOfClass:[NSString class]] && session.length > 0) {
        ADTrace("handshake session=%s", [session UTF8String]);
    }
}

- (void)netClient:(ADNetClient *)client didReceiveResult:(NSDictionary *)result {
    BOOL ok = [[result objectForKey:@"ok"] boolValue];
    NSString *text = [result objectForKey:@"text"];
    NSString *err = [result objectForKey:@"err"];
    NSNumber *ms = [result objectForKey:@"ms"];
    if (ok && [text isKindOfClass:[NSString class]] && text.length > 0) {
        [self appendLog:[NSString stringWithFormat:@"%@ (%@ms)", text, ms ?: @0]];
    } else {
        NSString *reason = [err isKindOfClass:[NSString class]] && err.length ? err : @"未知错误";
        [self appendLog:[NSString stringWithFormat:@"失败: %@", reason]];
    }
}

#pragma mark - 录音

- (void)startRecordingFrom:(NSString *)source {
    ADTrace("startRecording enter src=%s rec=%d", [source UTF8String], (int)self.recording);
    if (self.recording) return;
    self.lastBytes = 0;
    self.lastDuration = 0;

    NSDictionary *prefs = ADLoadPrefs();
    ADTrace("startRecording prefs ok");
    if ([[prefs objectForKey:ADKeyHapticOnStart] boolValue]) {
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
        ADTrace("startRecording vibrated");
    }
    if ([[prefs objectForKey:ADKeySoundOnStart] boolValue]) {
        AudioServicesPlaySystemSound(1113);
    }

    ADTrace("startRecording calling recorder start");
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
    (void)source;
}

- (void)setPTTActive:(BOOL)active {
    self.pttButton.backgroundColor = active
        ? [UIColor colorWithRed:0.80 green:0.24 blue:0.20 alpha:1.0]
        : [UIColor colorWithRed:0.16 green:0.47 blue:0.86 alpha:1.0];
    self.pttTitle.text = active ? @"录音中…" : @"按住说话";
}

#pragma mark - ADRecorderDelegate

- (void)recorderDidStart:(ADRecorder *)recorder {
    ADTrace("recorderDidStart");
    [self updateStatus];
}

- (void)recorderDidStop:(ADRecorder *)recorder bytes:(NSUInteger)bytes
              duration:(NSTimeInterval)duration peakLevel:(float)peak {
    ADTrace("recorderDidStop bytes=%lu dur=%.2f peak=%.3f",
            (unsigned long)bytes, duration, peak);
    self.lastBytes = bytes;
    self.lastDuration = duration;
    self.recording = NO;
    [self setPTTActive:NO];
    [self appendLog:[NSString stringWithFormat:@"[Audio] %.1f KB / %.1f s", bytes / 1024.0, duration]];
    [self updateStatus];
}

- (void)recorderDidStreamPCM:(NSData *)pcm {
    static int chunkCount = 0;
    if (++chunkCount % 10 == 1) {
        ADTrace("pcm chunk #%d len=%lu net=%d", chunkCount, (unsigned long)pcm.length, (int)self.netState);
    }
    if (self.netState == ADNetStateConnected) {
        [self.net sendPCM:pcm];
    }
}

- (void)recorderDidUpdateLevel:(float)level elapsed:(NSTimeInterval)elapsed {
    CGFloat trackW = self.meterTrack.frame.size.width;
    CGFloat w = trackW * MAX(0.0, MIN(1.0, level * 2.2));
    CGRect f = self.meterFill.frame;
    f.size.width = w;
    self.meterFill.frame = f;
    self.meterFill.backgroundColor = level > 0.75
        ? [UIColor colorWithRed:0.82 green:0.27 blue:0.22 alpha:1.0]
        : [UIColor colorWithRed:0.20 green:0.65 blue:0.35 alpha:1.0];
}

- (void)recorderDidFail:(ADRecorder *)recorder message:(NSString *)message {
    self.recording = NO;
    [self setPTTActive:NO];
    ADTrace("recorderDidFail: %s", [message UTF8String]);
    [self appendLog:[NSString stringWithFormat:@"[Audio] 失败 %@", message]];
    [self updateStatus];
}

#pragma mark - 定时刷新

- (void)onTick:(NSTimer *)timer {
    [self updateStatus];
}

- (void)updateStatus {
    if (self.recording) {
        self.statusLabel.text = [NSString stringWithFormat:@"录音中 %.1fs", self.recorder.duration];
        self.statusLabel.textColor = [UIColor colorWithRed:0.80 green:0.24 blue:0.20 alpha:1.0];
        self.detailLabel.text = [NSString stringWithFormat:@"%lu B · 峰值 %.2f",
                                 (unsigned long)self.recorder.byteCount, self.recorder.peakLevel];
    } else if (self.lastBytes > 0) {
        self.statusLabel.text = [NSString stringWithFormat:@"已发送 %.1fs", self.lastDuration];
        self.statusLabel.textColor = [UIColor colorWithRed:0.15 green:0.60 blue:0.30 alpha:1.0];
        self.detailLabel.text = [NSString stringWithFormat:@"%.1f KB · 等待识别", self.lastBytes / 1024.0];
        CGRect f = self.meterFill.frame; f.size.width = 0; self.meterFill.frame = f;
    } else {
        self.statusLabel.text = @"待命";
        self.statusLabel.textColor = [UIColor darkTextColor];
        self.detailLabel.text = ADTriggerModeDetail(self.triggerMode);
    }

    NSString *link;
    switch (self.netState) {
        case ADNetStateConnected:  link = @"PC 已连接"; break;
        case ADNetStateConnecting: link = @"PC 连接中…"; break;
        default:                   link = @"PC 离线（自动重连）"; break;
    }
    self.linkLabel.text = [NSString stringWithFormat:@"%@ · %@:%ld",
                           link, self.net.host, (long)self.net.port];
    self.linkLabel.textColor = self.netState == ADNetStateConnected
        ? [UIColor colorWithRed:0.15 green:0.60 blue:0.30 alpha:1.0]
        : [UIColor grayColor];
}

#pragma mark - 按钮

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
}

#pragma mark - 触屏按住

- (void)onPTTTouchDown:(id)sender {
    if (self.recording) return;
    self.touchRecording = YES;
    [self startRecordingFrom:@"Touch"];
}

- (void)onPTTTouchUp:(id)sender {
    if (!self.touchRecording) return;
    self.touchRecording = NO;
    [self stopRecordingFrom:@"Touch"];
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

static void ADOnDarwin(CFNotificationCenterRef center, void *observer, CFStringRef name,
                       const void *object, CFDictionaryRef info) {
    NSString *n = (__bridge NSString *)name;
    ADRootViewController *vc = (__bridge ADRootViewController *)observer;
    [vc performSelectorOnMainThread:@selector(handleDarwin:)
                         withObject:n
                      waitUntilDone:NO];
}
