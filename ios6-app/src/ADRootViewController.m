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
#import <pthread.h>
#import <stdio.h>

#define AD_MAX_LOG 5
#define AD_LOG_PATH "/var/mobile/agentdeck_app.log"
/// Rotate to `<path>.1` once the log grows past this many bytes.
static const long long AD_MAX_LOG_BYTES = 256 * 1024;

static void ADTrace(const char *fmt, ...) {
    static pthread_mutex_t logLock = PTHREAD_MUTEX_INITIALIZER;
    static int fd = -1;
    static long long written = 0;

    pthread_mutex_lock(&logLock);
    if (fd < 0) {
        fd = open(AD_LOG_PATH, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) {
            struct stat st;
            written = (fstat(fd, &st) == 0) ? (long long)st.st_size : 0;
        }
    }
    if (fd < 0) {
        pthread_mutex_unlock(&logLock);
        return;
    }

    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf) - 1, fmt, ap);
    va_end(ap);
    if (n <= 0) {
        pthread_mutex_unlock(&logLock);
        return;
    }
    // vsnprintf returns the length that *would* have been written. Clamp it to
    // what actually fit in the stack buffer before appending the newline (C9).
    if ((size_t)n > sizeof(buf) - 2) n = (int)(sizeof(buf) - 2);
    buf[n++] = '\n';
    ssize_t w = write(fd, buf, (size_t)n);
    if (w > 0) {
        written += (long long)w;
        if (written > AD_MAX_LOG_BYTES) {
            close(fd);
            fd = -1;
            rename(AD_LOG_PATH, AD_LOG_PATH ".1");
            fd = open(AD_LOG_PATH, O_WRONLY | O_CREAT | O_APPEND, 0644);
            written = 0;
        }
    }
    pthread_mutex_unlock(&logLock);
}

/// Darwin-notification trampoline. Declared up front because `registerNotifications`
/// refers to it before its definition at the bottom of the file.
static void ADOnDarwin(CFNotificationCenterRef center, void *observer, CFStringRef name,
                       const void *object, CFDictionaryRef info);

typedef NS_ENUM(NSInteger, ADUtteranceState) {
    ADUtteranceIdle = 0,
    ADUtteranceRecording = 1,
    ADUtteranceLocalOnly = 2,
    ADUtteranceWaiting = 3,
    ADUtteranceOK = 4,
    ADUtteranceFailed = 5,
    ADUtteranceInterrupted = 6,
};

@interface ADRootViewController () <ADRecorderDelegate, ADNetClientDelegate>
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UILabel *linkLabel;
@property (nonatomic, strong) UILabel *modeLabel;
@property (nonatomic, strong) UIView *meterFill;
@property (nonatomic, strong) UIView *meterTrack;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UIButton *clipboardButton;
@property (nonatomic, strong) UIButton *backspaceButton;
@property (nonatomic, strong) UIButton *enterButton;
@property (nonatomic, strong) UIButton *reconnectButton;
@property (nonatomic, strong) NSTimer *backspaceRepeatTimer;
@property (nonatomic, assign) BOOL backspaceRepeating;
@property (nonatomic, strong) UIView *logPanel;
@property (nonatomic, strong) UIView *statusPanel;
@property (nonatomic, strong) UIButton *pttButton;
@property (nonatomic, strong) UILabel *pttTitle;
@property (nonatomic, strong) UIView *dimOverlay;
@property (nonatomic, strong) NSTimer *dimTimer;
@property (nonatomic, assign) BOOL dimWhenIdle;
@property (nonatomic, assign) BOOL alwaysOn;
@property (nonatomic, strong) NSMutableArray *logLines;
@property (nonatomic, strong) ADRecorder *recorder;
@property (nonatomic, strong) NSTimer *uiTimer;
@property (nonatomic, strong) ADNetClient *net;
@property (nonatomic, assign) ADNetState netState;
@property (nonatomic, copy) NSString *netDetail;
@property (nonatomic, assign) double netRttMs;
@property (nonatomic, assign) BOOL handshaked;
@property (nonatomic, assign) BOOL recording;
@property (nonatomic, assign) BOOL touchRecording;
@property (nonatomic, assign) BOOL touchCancelArmed;
@property (nonatomic, assign) BOOL homeRecording;
@property (nonatomic, assign) BOOL audioSessionOpen;
@property (nonatomic, assign) BOOL notificationsRegistered;
@property (nonatomic, assign) NSTimeInterval lastDuration;
@property (nonatomic, assign) NSUInteger lastBytes;
@property (nonatomic, assign) NSTimeInterval clipFlashUntil;
@property (nonatomic, assign) ADUtteranceState utteranceState;
@property (nonatomic, copy) NSString *lastResultText;
@property (nonatomic, copy) NSString *lastErrorText;
@property (nonatomic, assign) ADTriggerMode triggerMode;
@property (nonatomic, assign) int toggleToken;
/// Guards the unified end-of-recording path against re-entry from the
/// synchronous recorderDidStop callback.
@property (nonatomic, assign) BOOL endingRecording;
@property (nonatomic, assign) BOOL interruptedRecording;
@end

@implementation ADRootViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    ADTrace("viewDidLoad %.0fx%.0f nav=%.0f status=%.0f frame=%s",
            self.view.bounds.size.width, self.view.bounds.size.height,
            self.navigationController.navigationBar.frame.size.height,
            [UIApplication sharedApplication].statusBarFrame.size.height,
            [NSStringFromCGRect(self.view.frame) UTF8String]);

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

    self.netRttMs = -1.0;
    self.utteranceState = ADUtteranceIdle;
    [self buildStatusPanel];
    [self buildLogPanel];
    [self buildPTTButton];
    [self buildDimOverlay];
    [self registerNotifications];
    [self registerAudioNotifications];
    [self applySettings];
    [self startNetwork];
    [self appendLog:@"[App] 就绪"];
    [self resetDimTimer];

    // Debug builds only: write one screenshot shortly after launch so a
    // headless deploy can be checked without touching the phone. Release
    // packages never take startup screenshots.
#if AD_DEBUG
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self captureScreenshot]; });
#endif
}

#if AD_DEBUG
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
#endif

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // `viewDidLoad` runs before the navigation controller has applied its bar
    // inset, so the bottom-anchored rows are positioned here, where the geometry
    // is final. Re-running it is cheap and also covers a return from settings.
    [self layoutBottomAnchoredViews];
    [self applySettings];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopBackspaceRepeat];
    [self stopDimTimer];
    [self hideDimOverlay];
}

/// Positions every block against the real content box.
///
/// The four blocks are laid out bottom-up from a single margin constant, so the
/// gaps stay even and the button never touches the screen edge:
///
///   [ status card 104 ]  8  [ log panel (fills) ]  8  [ 退格 | 回车 | 重连 42 ]  8  [ PTT 90 ]  10
- (void)layoutBottomAnchoredViews {
    CGFloat width = self.view.bounds.size.width;
    CGFloat height = [self contentHeight];
    const CGFloat margin = 10.0;
    const CGFloat gap = 8.0;
    const CGFloat pttH = 90.0;
    const CGFloat rowH = 42.0;
    const CGFloat statusH = 104.0;
    const CGFloat side = 10.0;
    const CGFloat innerW = width - side * 2.0;
    const CGFloat btnGap = 8.0;
    const CGFloat reconnectW = 68.0;
    const CGFloat keyW = floorf((innerW - reconnectW - btnGap * 2.0) / 2.0);
    const CGFloat enterW = innerW - reconnectW - btnGap * 2.0 - keyW;

    // Bottom-up: PTT sits `margin` above the edge, the action bar above it.
    CGFloat pttY = height - margin - pttH;
    CGFloat rowY = pttY - gap - rowH;
    CGFloat logBottom = rowY - gap;

    self.backspaceButton.frame = CGRectMake(side, rowY, keyW, rowH);
    self.enterButton.frame = CGRectMake(side + keyW + btnGap, rowY, enterW, rowH);
    self.reconnectButton.frame = CGRectMake(side + keyW + btnGap + enterW + btnGap, rowY, reconnectW, rowH);
    self.pttButton.frame = CGRectMake(side, pttY, innerW, pttH);
    self.pttTitle.frame = CGRectMake(0, (pttH - 34.0) / 2.0, innerW, 34.0);

    // Top-down: the status card starts one margin below the nav bar.
    CGFloat statusY = margin;
    self.statusPanel.frame = CGRectMake(side, statusY, innerW, statusH);

    CGFloat logTop = statusY + statusH + gap;
    CGFloat logH = logBottom - logTop;
    if (logH < 56.0) logH = 56.0;
    self.logPanel.frame = CGRectMake(side, logTop, innerW, logH);
    self.logView.frame = CGRectMake(10, 24, innerW - 20, logH - 28);
    self.clipboardButton.frame = CGRectMake(innerW - 58, 2, 48, 20);
    self.dimOverlay.frame = self.view.bounds;
}

- (void)viewDidUnload {
    [super viewDidUnload];
    [self stopBackspaceRepeat];
    [self stopDimTimer];
    [self stopUITimer];
}

- (void)dealloc {
    [self stopBackspaceRepeat];
    [self stopDimTimer];
    [self stopUITimer];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self unregisterNotifications];
    self.recorder.delegate = nil;
    if (self.recorder.recording) [self.recorder stop];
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

    UILabel *caption = [[UILabel alloc] initWithFrame:CGRectMake(14, 6, 160, 14)];
    caption.backgroundColor = [UIColor clearColor];
    caption.text = @"最近识别";
    caption.textColor = [UIColor grayColor];
    caption.font = [UIFont boldSystemFontOfSize:11];
    [panel addSubview:caption];

    self.clipboardButton = [UIButton buttonWithType:UIButtonTypeCustom];
    self.clipboardButton.frame = CGRectMake(width - 20 - 58, 2, 48, 20);
    [self.clipboardButton setTitle:@"复制" forState:UIControlStateNormal];
    [self.clipboardButton setTitleColor:[UIColor colorWithRed:0.16 green:0.47 blue:0.86 alpha:1.0]
                               forState:UIControlStateNormal];
    self.clipboardButton.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [self.clipboardButton addTarget:self action:@selector(onCopyLastResult:)
                   forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:self.clipboardButton];

    self.logView = [[UITextView alloc] initWithFrame:CGRectMake(10, 24, width - 40, logH - 28)];
    self.logView.backgroundColor = [UIColor clearColor];
    self.logView.textColor = [UIColor darkTextColor];
    self.logView.font = [UIFont systemFontOfSize:11];
    self.logView.editable = NO;
    self.logView.scrollEnabled = YES;
    self.logView.userInteractionEnabled = YES;
    [panel addSubview:self.logView];
}

- (void)buildPTTButton {
    CGFloat width = self.view.bounds.size.width;
    // Pin the button row to the bottom of the *view*, not of the screen: with a
    // nav bar the view starts below it, so `bounds.size.height` already excludes
    // the 20 pt status bar and the 44 pt nav bar. Using the screen height here
    // is what pushed the button off the bottom edge.
    CGFloat pttH = 90.0;
    CGFloat rowH = 42.0;
    CGFloat rowY = [self contentTop] + [self contentHeight] - 10.0 - rowH - 8.0 - pttH;
    CGFloat pttY = rowY + rowH + 8.0;

    self.backspaceButton = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    self.backspaceButton.frame = CGRectMake(10, rowY, 108, rowH);
    [self.backspaceButton setTitle:@"⌫ 退格" forState:UIControlStateNormal];
    self.backspaceButton.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [self.backspaceButton addTarget:self action:@selector(onBackspaceDown:)
                   forControlEvents:UIControlEventTouchDown];
    [self.backspaceButton addTarget:self action:@selector(onBackspaceUp:)
                   forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside
                                  | UIControlEventTouchCancel];
    [self.view addSubview:self.backspaceButton];

    self.enterButton = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    self.enterButton.frame = CGRectMake(126, rowY, 108, rowH);
    [self.enterButton setTitle:@"↵ 回车" forState:UIControlStateNormal];
    self.enterButton.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [self.enterButton addTarget:self action:@selector(onEnter:)
               forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.enterButton];

    self.reconnectButton = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    self.reconnectButton.frame = CGRectMake(242, rowY, 68, rowH);
    [self.reconnectButton setTitle:@"重连" forState:UIControlStateNormal];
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
    [self.pttButton addTarget:self action:@selector(onPTTDragExit:)
             forControlEvents:UIControlEventTouchDragExit];
    [self.pttButton addTarget:self action:@selector(onPTTDragEnter:)
             forControlEvents:UIControlEventTouchDragEnter];
    [self.pttButton addTarget:self action:@selector(onPTTTouchUpInside:)
             forControlEvents:UIControlEventTouchUpInside];
    [self.pttButton addTarget:self action:@selector(onPTTTouchUpOutside:)
             forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self.view addSubview:self.pttButton];

    self.pttTitle = [[UILabel alloc] initWithFrame:CGRectMake(0, (pttH - 34.0) / 2.0, width - 20, 34.0)];
    self.pttTitle.backgroundColor = [UIColor clearColor];
    self.pttTitle.text = @"按住说话";
    self.pttTitle.textAlignment = NSTextAlignmentCenter;
    self.pttTitle.textColor = [UIColor whiteColor];
    self.pttTitle.font = [UIFont boldSystemFontOfSize:26];
    self.pttTitle.userInteractionEnabled = NO;
    [self.pttButton addSubview:self.pttTitle];
}

- (void)buildDimOverlay {
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.82];
    overlay.alpha = 0.0;
    overlay.hidden = YES;
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(20, 0, overlay.bounds.size.width - 40, 40)];
    hint.center = CGPointMake(overlay.bounds.size.width / 2.0, overlay.bounds.size.height / 2.0);
    hint.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin
                          | UIViewAutoresizingFlexibleWidth;
    hint.backgroundColor = [UIColor clearColor];
    hint.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
    hint.font = [UIFont systemFontOfSize:14];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.text = @"轻触屏幕唤醒";
    [overlay addSubview:hint];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                        action:@selector(onDimOverlayTap:)];
    [overlay addGestureRecognizer:tap];
    self.dimOverlay = overlay;
    [self.view addSubview:overlay];
}

- (void)onDimOverlayTap:(id)sender {
    [self hideDimOverlay];
    [self resetDimTimer];
}

- (void)hideDimOverlay {
    if (!self.dimOverlay.hidden) {
        self.dimOverlay.hidden = YES;
        self.dimOverlay.alpha = 0.0;
    }
}

- (void)stopDimTimer {
    if (self.dimTimer != nil) {
        [self.dimTimer invalidate];
        self.dimTimer = nil;
    }
}

- (void)resetDimTimer {
    [self stopDimTimer];
    if (!self.alwaysOn || !self.dimWhenIdle || self.recording) {
        [self hideDimOverlay];
        return;
    }
    self.dimTimer = [NSTimer scheduledTimerWithTimeInterval:20.0
                                                     target:self
                                                   selector:@selector(onDimTimer:)
                                                   userInfo:nil
                                                    repeats:NO];
}

- (void)onDimTimer:(NSTimer *)timer {
    self.dimTimer = nil;
    if (!self.alwaysOn || !self.dimWhenIdle || self.recording) return;
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    self.dimOverlay.frame = self.view.bounds;
    [self.view bringSubviewToFront:self.dimOverlay];
    self.dimOverlay.hidden = NO;
    [UIView animateWithDuration:0.25 animations:^{
        self.dimOverlay.alpha = 1.0;
    }];
}

- (void)onCopyLastResult:(id)sender {
    if (self.lastResultText.length == 0) {
        [self appendLog:@"[Copy] 暂无可复制结果"];
        return;
    }
    [UIPasteboard generalPasteboard].string = self.lastResultText;
    [self appendLog:@"[Copy] 已复制最近结果"];
    [self resetDimTimer];
}

#pragma mark - 设置

- (void)applySettings {
    NSDictionary *prefs = ADLoadPrefs();
    self.triggerMode = ADSanitizeTriggerMode([[prefs objectForKey:ADKeyTriggerMode] integerValue]);

    // Screen-awake and the Home-key takeover are the two settings that change
    // app behaviour rather than just the link, so they are applied here.
    BOOL alwaysOn = [[prefs objectForKey:ADKeyScreenAlwaysOn] boolValue];
    BOOL dimWhenIdle = [[prefs objectForKey:ADKeyDimWhenIdle] boolValue];
    self.alwaysOn = alwaysOn;
    self.dimWhenIdle = dimWhenIdle;
    [UIApplication sharedApplication].idleTimerDisabled = alwaysOn;

    self.recorder.gainDb = ADSanitizeMicGainDb([[prefs objectForKey:ADKeyMicGainDb] integerValue]);
    self.recorder.sessionMode = ADSanitizeAudioSessionMode(
        [[prefs objectForKey:ADKeyAudioSessionMode] integerValue]);

    NSInteger gainDb = self.recorder.gainDb;
    if (gainDb > 0) {
        self.modeLabel.text = [NSString stringWithFormat:@"%@ · +%lddB",
                               ADTriggerModeTitle(self.triggerMode), (long)gainDb];
    } else {
        self.modeLabel.text = [NSString stringWithFormat:@"唤起方式: %@",
                               ADTriggerModeTitle(self.triggerMode)];
    }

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
    [self resetDimTimer];
    [self updateStatus];
}

#if AD_DEBUG
- (void)forceStartRecording {
    ADTrace("forceStartRecording");
    [self startRecordingFrom:@"Force"];
}
#endif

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
    UIApplicationState appState = [UIApplication sharedApplication].applicationState;
    ADTrace("handlePTTStart mode=%d recording=%d appState=%ld",
            (int)self.triggerMode, (int)self.recording, (long)appState);
    if (appState != UIApplicationStateActive) return;
    if (self.triggerMode != ADTriggerModeHold) return;
    if (self.recording) return;
    self.homeRecording = YES;
    [self appendLog:@"[Home] 长按开始"];
    [self startRecordingFrom:@"Home"];
}

- (void)handlePTTStop {
    ADTrace("handlePTTStop mode=%d home=%d rec=%d",
            (int)self.triggerMode, (int)self.homeRecording, (int)self.recording);
    // Do not re-check the trigger mode here: if the user switched modes while
    // holding Home, the tweak still posts ptt.stop and the hold-started
    // recording must end. `homeRecording` remembers that Home started it.
    if (!self.homeRecording) return;
    self.homeRecording = NO;
    [self stopRecordingFrom:@"Home"];
}

- (void)handleToggleFlip {
    UIApplicationState appState = [UIApplication sharedApplication].applicationState;
    if (self.triggerMode != ADTriggerModeToggle) return;
    if (self.recording) {
        [self appendLog:@"[Home] 短按停止"];
        [self stopRecordingFrom:@"Toggle"];
    } else {
        if (appState != UIApplicationStateActive) {
            ADTrace("handleToggleFlip ignored: appState=%ld", (long)appState);
            return;
        }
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
    [self requestReconnect];
}

/// Used by the settings screen's "重新连接" row and by the main screen button.
/// Pulls in pending endpoint edits and always forces a reconnect, even when the
/// address did not change.
- (void)requestReconnect {
    [self applySettings];
    [self.net reconnectNow];
    [self appendLog:@"[Net] 手动重连"];
}

- (void)netClient:(ADNetClient *)client didChangeState:(ADNetState)state detail:(NSString *)detail {
    self.netState = state;
    self.netDetail = detail;
    if (state != ADNetStateConnected) {
        self.handshaked = NO;
        self.netRttMs = -1.0;
        [self stopBackspaceRepeat];
    }
    if (state == ADNetStateConnected) {
        [self appendLog:@"[Net] 已连接 PC"];
    } else if (state == ADNetStateStopped) {
        if ([detail isEqualToString:@"wifi_off"]) {
            [self appendLog:@"[Net] Wi-Fi 未连接，已暂停重连"];
        } else {
            [self appendLog:[NSString stringWithFormat:@"[Net] 重连 %@ 次失败，已停止",
                             detail.length ? detail : @""]];
        }
    } else if (state == ADNetStateOffline) {
        [self appendLog:@"[Net] 离线，自动重连中"];
    }
    [self updateStatus];
}

- (void)netClient:(ADNetClient *)client didHandshake:(NSDictionary *)ack {
    self.handshaked = YES;
    NSString *session = [ack objectForKey:@"session"];
    if ([session isKindOfClass:[NSString class]] && session.length > 0) {
        ADTrace("handshake session=%s", session.length ? [session UTF8String] : "?");
    }
    [self updateStatus];
}

- (void)netClient:(ADNetClient *)client didUpdateRTT:(double)rttMs {
    self.netRttMs = rttMs;
    [self updateStatus];
}

- (void)netClient:(ADNetClient *)client didInterruptUtterance:(NSString *)reason {
    if (self.utteranceState == ADUtteranceWaiting || self.utteranceState == ADUtteranceRecording) {
        self.utteranceState = ADUtteranceInterrupted;
        self.lastErrorText = reason.length ? reason : @"连接中断";
        [self appendLog:@"[Net] 连接中断，本句未完成"];
        [self playFeedbackError];
        [self updateStatus];
    }
}

- (void)netClient:(ADNetClient *)client didReceiveResult:(NSDictionary *)result {
    BOOL ok = [[result objectForKey:@"ok"] boolValue];
    NSString *text = [result objectForKey:@"text"];
    NSString *err = [result objectForKey:@"err"];
    NSNumber *ms = [result objectForKey:@"ms"];
    if (ok && [text isKindOfClass:[NSString class]] && text.length > 0) {
        self.lastResultText = text;
        self.lastErrorText = nil;
        self.utteranceState = ADUtteranceOK;
        [self appendLog:[NSString stringWithFormat:@"%@ (%@ms)", text, ms ?: @0]];
    } else {
        NSString *reason = [err isKindOfClass:[NSString class]] && err.length ? err : @"未知错误";
        self.lastErrorText = reason;
        self.utteranceState = ADUtteranceFailed;
        [self playFeedbackError];
        [self appendLog:[NSString stringWithFormat:@"失败: %@", reason]];
    }
    [self updateStatus];
}

- (void)playFeedbackError {
    NSDictionary *prefs = ADLoadPrefs();
    if ([[prefs objectForKey:ADKeyHapticOnStart] boolValue]) {
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
    }
    if ([[prefs objectForKey:ADKeySoundOnStart] boolValue]) {
        AudioServicesPlaySystemSound(1053);
    }
}

#pragma mark - 录音

- (void)startRecordingFrom:(NSString *)source {
    UIApplicationState appState = [UIApplication sharedApplication].applicationState;
    ADTrace("startRecording enter src=%s rec=%d appState=%ld",
            [source UTF8String], (int)self.recording, (long)appState);
    if (appState != UIApplicationStateActive) {
        ADTrace("startRecording refused: app not active");
        self.homeRecording = NO;
        self.touchRecording = NO;
        return;
    }
    if (self.recording || self.recorder.recording) return;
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
        self.touchCancelArmed = NO;
        self.utteranceState = ADUtteranceRecording;
        self.lastErrorText = nil;
        [self hideDimOverlay];
        [self stopDimTimer];
        [self startUITimer];
        [self setPTTActive:YES];
        [self appendLog:[NSString stringWithFormat:@"[Audio] 开始 (%@)", source]];
        if (self.netState == ADNetStateConnected && self.handshaked) {
            [self.net sendAudioStart];
            self.audioSessionOpen = YES;
        } else {
            self.audioSessionOpen = NO;
        }
        [self updateStatus];
    }
}

- (void)stopRecordingFrom:(NSString *)source {
    [self endRecordingWithReason:source ?: @"Stop"];
}

- (void)cancelRecording {
    if (!self.recording) return;
    if (self.endingRecording) return;
    self.endingRecording = YES;
    BOOL wasOpen = self.audioSessionOpen;
    self.audioSessionOpen = NO;
    if (self.recorder.recording) {
        [self.recorder stop];
    }
    self.recording = NO;
    self.touchRecording = NO;
    self.touchCancelArmed = NO;
    self.homeRecording = NO;
    self.lastBytes = 0;
    self.lastDuration = 0;
    self.utteranceState = ADUtteranceIdle;
    [self stopUITimer];
    [self setPTTActive:NO];
    if (wasOpen) {
        // Spec §4: a second AUDIO_START discards buffered PCM on the PC; an
        // immediate AUDIO_STOP returns cleanly to idle with zero ASR/injection.
        [self.net sendAudioStart];
        [self.net sendAudioStop];
    }
    self.endingRecording = NO;
    [self appendLog:@"[Touch] 已取消"];
    [self resetDimTimer];
    [self updateStatus];
}

/// The single exit from a recording. Called for user release/tap, the 60 s
/// limit (recorder stops itself and calls back into recorderDidStop), recorder
/// failure, audio interruptions and route loss. `audioSessionOpen` flips to NO
/// before sending, so AUDIO_STOP goes out exactly once per AUDIO_START.
- (void)endRecordingWithReason:(NSString *)reason {
    if (self.endingRecording) return;
    self.endingRecording = YES;
    BOOL wasOpen = self.audioSessionOpen;
    if (self.recorder.recording) {
        // Synchronous: recorderDidStop re-enters this method, which returns
        // immediately because of the guard; the outer call finishes the work.
        [self.recorder stop];
    }
    self.recording = NO;
    self.touchRecording = NO;
    self.touchCancelArmed = NO;
    self.homeRecording = NO;
    [self stopUITimer];
    [self setPTTActive:NO];
    if (self.audioSessionOpen) {
        self.audioSessionOpen = NO;
        [self.net sendAudioStop];
        ADTrace("AUDIO_STOP reason=%s", reason ? [reason UTF8String] : "?");
    }
    if ([[ADLoadPrefs() objectForKey:ADKeySoundOnStart] boolValue]) {
        AudioServicesPlaySystemSound(1114);
    }
    if (self.lastBytes > 0) {
        if ([reason isEqualToString:@"Failed"]) {
            self.utteranceState = ADUtteranceFailed;
        } else if (wasOpen) {
            self.utteranceState = ADUtteranceWaiting;
        } else {
            self.utteranceState = ADUtteranceLocalOnly;
        }
    } else if (self.utteranceState == ADUtteranceRecording) {
        self.utteranceState = ADUtteranceIdle;
    }
    self.endingRecording = NO;
    [self resetDimTimer];
    [self updateStatus];
}

- (void)setPTTActive:(BOOL)active {
    self.pttButton.backgroundColor = active
        ? [UIColor colorWithRed:0.80 green:0.24 blue:0.20 alpha:1.0]
        : [UIColor colorWithRed:0.16 green:0.47 blue:0.86 alpha:1.0];
    self.pttTitle.text = active ? @"点击停止录音" : @"按住说话";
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
    // Playback has been removed: immediately discard the buffered WAV to keep
    // memory usage low on iPhone 4s.
    [self.recorder discard];
    self.recording = NO;
    [self setPTTActive:NO];
    [self appendLog:[NSString stringWithFormat:@"[Audio] %.1f KB / %.1f s", bytes / 1024.0, duration]];
    // Covers the 60 s automatic stop as well as explicit stops: the recorder
    // has already stopped its queue, so this goes straight to AUDIO_STOP.
    [self endRecordingWithReason:@"Recorder"];
    [self updateStatus];
}

- (void)recorderDidStreamPCM:(NSData *)pcm {
    static int chunkCount = 0;
    if (++chunkCount % 20 == 1) {
        ADTrace("pcm chunk #%d len=%lu net=%d", chunkCount, (unsigned long)pcm.length, (int)self.netState);
    }
    if (self.netState == ADNetStateConnected && self.handshaked && self.audioSessionOpen) {
        [self.net sendPCM:pcm];
    }
}

- (void)recorderDidUpdateLevel:(float)level elapsed:(NSTimeInterval)elapsed {
    [self recorderDidUpdateRMS:level clipped:NO elapsed:elapsed];
}

- (void)recorderDidUpdateRMS:(float)rms clipped:(BOOL)clipped elapsed:(NSTimeInterval)elapsed {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (clipped) {
        self.clipFlashUntil = now + 1.0;
    }
    CGFloat trackW = self.meterTrack.frame.size.width;
    // RMS values sit lower than peak; scale 3.6x so far-field speech reads clearly.
    CGFloat w = trackW * MAX(0.0, MIN(1.0, rms * 3.6));
    CGRect f = self.meterFill.frame;
    f.size.width = w;
    self.meterFill.frame = f;
    BOOL flashRed = (now < self.clipFlashUntil) || (rms > 0.60);
    self.meterFill.backgroundColor = flashRed
        ? [UIColor colorWithRed:0.86 green:0.20 blue:0.18 alpha:1.0]
        : [UIColor colorWithRed:0.20 green:0.65 blue:0.35 alpha:1.0];
}

- (void)recorderDidFail:(ADRecorder *)recorder message:(NSString *)message {
    self.recording = NO;
    self.lastErrorText = message;
    self.utteranceState = ADUtteranceFailed;
    [self stopUITimer];
    [self setPTTActive:NO];
    [self playFeedbackError];
    ADTrace("recorderDidFail: %s", message ? [message UTF8String] : "?");
    [self appendLog:[NSString stringWithFormat:@"[Audio] 失败 %@", message]];
    self.homeRecording = NO;
    self.touchRecording = NO;
    // If this happened mid-recording, still close the audio session on the PC.
    [self endRecordingWithReason:@"Failed"];
    [self updateStatus];
}

#pragma mark - 音频中断与路由

- (void)registerAudioNotifications {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self
           selector:@selector(onAudioSessionInterruption:)
               name:AVAudioSessionInterruptionNotification
             object:nil];
    [nc addObserver:self
           selector:@selector(onAudioRouteChange:)
               name:AVAudioSessionRouteChangeNotification
             object:nil];
    [nc addObserver:self
           selector:@selector(onAppDidEnterBackground:)
               name:UIApplicationDidEnterBackgroundNotification
             object:nil];
}

- (void)onAppDidEnterBackground:(NSNotification *)note {
    [self stopBackspaceRepeat];
    if (self.recording) {
        ADTrace("didEnterBackground while recording -> stop");
        [self appendLog:@"[Audio] 退至后台，已停止录音"];
        [self endRecordingWithReason:@"Background"];
    }
}

- (void)onAudioSessionInterruption:(NSNotification *)note {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self onAudioSessionInterruption:note];
        });
        return;
    }
    NSDictionary *info = [note userInfo];
    NSInteger type = [[info objectForKey:AVAudioSessionInterruptionTypeKey] integerValue];
    if (type == AVAudioSessionInterruptionTypeBegan) {
        ADTrace("audio interruption began");
        if (self.recording) {
            // The OS has already taken the audio session; stop the queue and
            // close the utterance on the PC with AUDIO_STOP.
            self.interruptedRecording = YES;
            [self appendLog:@"[Audio] 被系统中断"];
            [self endRecordingWithReason:@"Interruption"];
        }
    } else if (type == AVAudioSessionInterruptionTypeEnded) {
        NSInteger options = [[info objectForKey:AVAudioSessionInterruptionOptionKey] integerValue];
        BOOL wasInterrupted = self.interruptedRecording;
        self.interruptedRecording = NO;
        ADTrace("audio interruption ended options=%ld", (long)options);
        if (wasInterrupted && !self.recording) {
            // Do not auto-open the mic after a phone call / alarm ends.
            [self appendLog:@"[Audio] 中断结束，请手动重新开始录音"];
        }
    }
}

- (void)onAudioRouteChange:(NSNotification *)note {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self onAudioRouteChange:note];
        });
        return;
    }
    NSDictionary *info = [note userInfo];
    NSInteger reason = [[info objectForKey:AVAudioSessionRouteChangeReasonKey] integerValue];
    if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
        ADTrace("audio route lost");
        if (self.recording) {
            [self appendLog:@"[Audio] 设备断开，停止录音"];
            [self endRecordingWithReason:@"RouteChange"];
        }
    } else if (reason == AVAudioSessionRouteChangeReasonNewDeviceAvailable) {
        ADTrace("audio route added");
    } else if ((reason == AVAudioSessionRouteChangeReasonNoSuitableRouteForCategory || reason == 8) &&
               self.recording) {
        // No usable input route (or, on iOS 7+, a route reconfiguration, which
        // has no constant in the iOS 6 SDK): end the capture cleanly.
        ADTrace("audio route reconfigured");
        [self endRecordingWithReason:@"RouteChange"];
    }
}

#pragma mark - 定时刷新

- (void)startUITimer {
    if (self.uiTimer != nil) return;
    self.uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.15
                                                    target:self
                                                  selector:@selector(onTick:)
                                                  userInfo:nil
                                                   repeats:YES];
}

- (void)stopUITimer {
    if (self.uiTimer != nil) {
        [self.uiTimer invalidate];
        self.uiTimer = nil;
    }
}

- (void)onTick:(NSTimer *)timer {
    if (!self.recording) {
        [self stopUITimer];
        return;
    }
    if ([self.recorder checkWatchdog]) {
        return;
    }
    [self updateStatus];
}

- (void)updateStatus {
    UIColor *green = [UIColor colorWithRed:0.15 green:0.60 blue:0.30 alpha:1.0];
    UIColor *red = [UIColor colorWithRed:0.80 green:0.24 blue:0.20 alpha:1.0];
    UIColor *amber = [UIColor colorWithRed:0.82 green:0.48 blue:0.10 alpha:1.0];

    if (self.recording) {
        self.statusLabel.text = [NSString stringWithFormat:@"录音中 %.1fs", self.recorder.duration];
        self.statusLabel.textColor = red;
        self.detailLabel.text = [NSString stringWithFormat:@"%lu B · RMS %.2f",
                                 (unsigned long)self.recorder.byteCount, self.recorder.rmsLevel];
    } else {
        CGRect f = self.meterFill.frame;
        if (f.size.width > 0) {
            f.size.width = 0;
            self.meterFill.frame = f;
        }
        switch (self.utteranceState) {
            case ADUtteranceLocalOnly:
                self.statusLabel.text = [NSString stringWithFormat:@"离线未发送 %.1fs", self.lastDuration];
                self.statusLabel.textColor = amber;
                self.detailLabel.text = [NSString stringWithFormat:@"%.1f KB · 未连接 PC", self.lastBytes / 1024.0];
                break;
            case ADUtteranceWaiting:
                self.statusLabel.text = [NSString stringWithFormat:@"已发送 %.1fs", self.lastDuration];
                self.statusLabel.textColor = green;
                self.detailLabel.text = [NSString stringWithFormat:@"%.1f KB · 等待识别…", self.lastBytes / 1024.0];
                break;
            case ADUtteranceOK:
                self.statusLabel.text = @"识别完成";
                self.statusLabel.textColor = green;
                self.detailLabel.text = self.lastResultText.length ? self.lastResultText : @"";
                break;
            case ADUtteranceFailed:
                self.statusLabel.text = @"识别失败";
                self.statusLabel.textColor = red;
                self.detailLabel.text = self.lastErrorText.length ? self.lastErrorText : @"未知错误";
                break;
            case ADUtteranceInterrupted:
                self.statusLabel.text = @"本句已中断";
                self.statusLabel.textColor = amber;
                self.detailLabel.text = self.lastErrorText.length ? self.lastErrorText : @"连接断开";
                break;
            default:
                self.statusLabel.text = @"待命";
                self.statusLabel.textColor = [UIColor darkTextColor];
                self.detailLabel.text = ADTriggerModeDetail(self.triggerMode);
                break;
        }
    }

    NSString *link;
    switch (self.netState) {
        case ADNetStateConnected:
            if (self.netRttMs >= 0.0) {
                link = [NSString stringWithFormat:@"PC 已连接 · %.0fms", self.netRttMs];
            } else {
                link = @"PC 已连接";
            }
            break;
        case ADNetStateConnecting:
            link = [self.netDetail isEqualToString:@"handshaking"] ? @"PC 握手中…" : @"PC 连接中…";
            break;
        case ADNetStateStopped:
            link = [self.netDetail isEqualToString:@"wifi_off"]
                ? @"Wi-Fi 未连接"
                : @"已停止重连（点「重连」）";
            break;
        default:
            link = @"PC 离线（自动重连）";
            break;
    }
    self.linkLabel.text = [NSString stringWithFormat:@"%@ · %@:%ld",
                           link, self.net.host, (long)self.net.port];
    self.linkLabel.textColor = (self.netState == ADNetStateConnected) ? green : [UIColor grayColor];

    BOOL ready = (self.netState == ADNetStateConnected && self.handshaked);
    CGFloat alpha = ready ? 1.0 : 0.55;
    self.backspaceButton.alpha = alpha;
    self.enterButton.alpha = alpha;
}

#pragma mark - 远程按键

- (BOOL)sendRemoteKey:(NSString *)key label:(NSString *)label silentRepeat:(BOOL)silentRepeat {
    if (self.netState != ADNetStateConnected || !self.handshaked) {
        if (!silentRepeat) [self appendLog:@"[Key] 未连接 PC"];
        return NO;
    }
    if (![self.net sendKeyAction:key]) {
        if (!silentRepeat) [self appendLog:@"[Key] 未连接 PC"];
        return NO;
    }
    if (!silentRepeat) {
        // Subtle native keyboard tap sound when idle so it cannot bleed into mic.
        if (!self.recording) AudioServicesPlaySystemSound(1104);
        [self appendLog:[NSString stringWithFormat:@"[Key] %@", label]];
    }
    return YES;
}

- (void)onBackspaceDown:(id)sender {
    [self stopBackspaceRepeat];
    if (![self sendRemoteKey:@"backspace" label:@"退格" silentRepeat:NO]) {
        return;
    }
    self.backspaceRepeating = NO;
    self.backspaceRepeatTimer =
        [NSTimer scheduledTimerWithTimeInterval:0.40
                                         target:self
                                       selector:@selector(onBackspaceHoldTimer:)
                                       userInfo:nil
                                        repeats:NO];
}

- (void)onBackspaceHoldTimer:(NSTimer *)timer {
    self.backspaceRepeatTimer = nil;
    if (![self sendRemoteKey:@"backspace" label:@"退格" silentRepeat:YES]) {
        return;
    }
    self.backspaceRepeating = YES;
    self.backspaceRepeatTimer =
        [NSTimer scheduledTimerWithTimeInterval:0.12
                                         target:self
                                       selector:@selector(onBackspaceRepeatTick:)
                                       userInfo:nil
                                        repeats:YES];
}

- (void)onBackspaceRepeatTick:(NSTimer *)timer {
    if (![self sendRemoteKey:@"backspace" label:@"退格" silentRepeat:YES]) {
        [self stopBackspaceRepeat];
    }
}

- (void)onBackspaceUp:(id)sender {
    [self stopBackspaceRepeat];
}

- (void)stopBackspaceRepeat {
    if (self.backspaceRepeatTimer != nil) {
        [self.backspaceRepeatTimer invalidate];
        self.backspaceRepeatTimer = nil;
    }
    self.backspaceRepeating = NO;
}

- (void)onEnter:(id)sender {
    [self sendRemoteKey:@"enter" label:@"回车" silentRepeat:NO];
}

#pragma mark - 触屏按住

- (void)onPTTTouchDown:(id)sender {
    [self resetDimTimer];
    if (self.recording) {
        // Always let the on-screen button stop an active recording, whether it
        // was started by Touch, Hold-Home, or Toggle-Home.
        ADTrace("onPTTTouchDown while recording -> stop");
        [self appendLog:@"[Touch] 点击停止"];
        [self stopRecordingFrom:@"TouchStop"];
        return;
    }
    self.touchRecording = YES;
    self.touchCancelArmed = NO;
    [self startRecordingFrom:@"Touch"];
}

- (void)onPTTDragExit:(id)sender {
    if (!self.touchRecording || !self.recording) return;
    self.touchCancelArmed = YES;
    self.pttButton.backgroundColor = [UIColor colorWithRed:0.82 green:0.48 blue:0.10 alpha:1.0];
    self.pttTitle.text = @"松手取消";
}

- (void)onPTTDragEnter:(id)sender {
    if (!self.touchRecording || !self.recording) return;
    self.touchCancelArmed = NO;
    [self setPTTActive:YES];
}

- (void)onPTTTouchUpInside:(id)sender {
    if (!self.touchRecording) return;
    self.touchRecording = NO;
    self.touchCancelArmed = NO;
    [self stopRecordingFrom:@"Touch"];
}

- (void)onPTTTouchUpOutside:(id)sender {
    if (!self.touchRecording) return;
    if (self.touchCancelArmed) {
        [self cancelRecording];
    } else {
        self.touchRecording = NO;
        [self stopRecordingFrom:@"Touch"];
    }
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
