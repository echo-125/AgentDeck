//
//  ADRootViewController.m — heterogeneous 4-layout voice & punctuation screen
//  (iOS 6.1.3 / 320x480pt exact math, gracefully scaled on 320x568pt).
//
//  Layout archetypes on 320x416pt content box:
//    1. ADThemeLayoutClassic   — stacked skeuo cards, 144x54 primary keys, 32pt 3-seg bar, 300x140 PTT
//    2. ADThemeLayoutTapeDeck  — recessed LCD, 3x34pt micro switches, 66x136 paddles, 148 ring + 132 orange dial
//    3. ADThemeLayoutCyberDeck — chamfered HUD + scope, 128/160 chamfer keys, 28pt F-keys, 300x146 launch trigger
//    4. ADThemeLayoutAuroraOrb — borderless top + 4pt glow line, stadium pills, 136 orb + 2x46pt corner bubbles
//

#import "ADRootViewController.h"
#import "ADSettings.h"
#import "ADSettingsViewController.h"
#import "ADRecorder.h"
#import "ADNetClient.h"
#import "ADFeedbackManager.h"
#import "ADThemeManager.h"
#import "ADThemedViews.h"
#import "ADCancelHUDView.h"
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

#define AD_MAX_HISTORY 30
#define AD_LOG_PATH "/var/mobile/agentdeck_app.log"
static const long long AD_MAX_LOG_BYTES = 256 * 1024;

static const CGFloat ADCancelPullStartDy = 12.0;
static const CGFloat ADCancelEnterDy = 58.0;
static const CGFloat ADCancelExitDy = 42.0;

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

@interface ADRootViewController () <ADRecorderDelegate, ADNetClientDelegate, UITableViewDataSource, UITableViewDelegate, ADPTTButtonTrackingDelegate, UIActionSheetDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@property (nonatomic, strong) UIImageView *bgImageView;
@property (nonatomic, assign) CGSize lastBgSize;
@property (nonatomic, copy) NSString *lastBgThemeId;

// Status card
@property (nonatomic, strong) ADThemedCardView *statusPanel;
@property (nonatomic, strong) ADStatusDotView *statusDot;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *linkBadge; // Tappable reconnect pill on all skins
@property (nonatomic, strong) ADStatusDotView *linkDot;
@property (nonatomic, strong) UILabel *linkBadgeLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) ADMeterView *meterView;

// TapeDeck hardware silkscreen labels (hidden on other layouts)
@property (nonatomic, strong) UILabel *deckSilkLabel;
@property (nonatomic, strong) UILabel *deckDialCaption;

// Recent recognition card (strictly 2 lines in all skins)
@property (nonatomic, strong) ADThemedCardView *logPanel;
@property (nonatomic, strong) UIButton *logHeaderButton;
@property (nonatomic, strong) UILabel *logCaption;
@property (nonatomic, strong) UIButton *clipboardButton;
@property (nonatomic, strong) UIButton *expandButton;
@property (nonatomic, strong) UIView *logDivider;
@property (nonatomic, strong) UIView *collapsedRowsView;
@property (nonatomic, strong) UILabel *recentRow0;
@property (nonatomic, strong) UILabel *recentRow1;

// Unified expanded recent-history modal overlay (0.22s animation)
@property (nonatomic, strong) UIButton *historyBackdrop;
@property (nonatomic, strong) ADThemedCardView *historyOverlayPanel;
@property (nonatomic, strong) UILabel *overlayCaption;
@property (nonatomic, strong) UIButton *overlayCopyButton;
@property (nonatomic, strong) UIButton *overlayCloseButton;
@property (nonatomic, strong) UIView *overlayDivider;
@property (nonatomic, strong) UITableView *historyTable;
@property (nonatomic, assign) BOOL logExpanded;
@property (nonatomic, assign) NSTimeInterval copyFlashUntil;
@property (nonatomic, assign) NSTimeInterval toastUntil;
@property (nonatomic, copy) NSString *toastMessage;

// Primary & auxiliary keys
@property (nonatomic, strong) ADKeyButton *backspaceButton;
@property (nonatomic, strong) ADKeyButton *enterButton;
@property (nonatomic, strong) ADKeyButton *commaButton;
@property (nonatomic, strong) ADKeyButton *periodButton;
@property (nonatomic, strong) ADKeyButton *reconnectButton;
@property (nonatomic, strong) ADKeyButton *upButton;
@property (nonatomic, strong) ADKeyButton *downButton;
@property (nonatomic, strong) ADKeyButton *leftButton;
@property (nonatomic, strong) ADKeyButton *rightButton;
@property (nonatomic, strong) ADKeyButton *photoButton;
@property (nonatomic, strong) ADKeyButton *undoButton;
@property (nonatomic, strong) NSTimer *backspaceRepeatTimer;
@property (nonatomic, assign) BOOL backspaceRepeating;
@property (nonatomic, strong) NSTimer *dirRepeatTimer;
@property (nonatomic, copy) NSString *dirRepeatKey;
@property (nonatomic, copy) NSString *dirRepeatLabel;

// Image picker / async compression state (ClassicPlus)
@property (nonatomic, strong) dispatch_queue_t imageQueue;
@property (nonatomic, assign) BOOL pickerPresented;
@property (nonatomic, assign) BOOL imageProcessing;
@property (nonatomic, assign) NSUInteger imageStatusToken;
@property (nonatomic, copy) NSString *imageStatusText;
@property (nonatomic, copy) NSString *imageStatusDetail;
@property (nonatomic, strong) UIColor *imageStatusColor;
@property (nonatomic, assign) NSTimeInterval imageStatusUntil;

// Main PTT control + slide-up cancel HUD
@property (nonatomic, strong) ADPTTButton *pttButton;
@property (nonatomic, strong) ADCancelHUDView *cancelHUD;

// Dim overlay
@property (nonatomic, strong) UIView *dimOverlay;
@property (nonatomic, strong) NSTimer *dimTimer;
@property (nonatomic, assign) BOOL dimWhenIdle;
@property (nonatomic, assign) BOOL alwaysOn;

// State
@property (nonatomic, strong) NSMutableArray *historyEntries; // newest at end; display reversed
@property (nonatomic, strong) ADRecorder *recorder;
@property (nonatomic, strong) NSTimer *uiTimer;
@property (nonatomic, strong) ADNetClient *net;
@property (nonatomic, assign) ADNetState netState;
@property (nonatomic, copy) NSString *netDetail;
@property (nonatomic, assign) double netRttMs;
@property (nonatomic, assign) BOOL handshaked;
@property (nonatomic, assign) BOOL recording;
@property (nonatomic, assign) BOOL pendingStart;
@property (nonatomic, assign) NSUInteger startToken;
@property (nonatomic, assign) BOOL touchRecording;
@property (nonatomic, assign) BOOL touchCancelArmed;
@property (nonatomic, assign) BOOL homeRecording;
@property (nonatomic, assign) BOOL audioSessionOpen;
@property (nonatomic, assign) BOOL notificationsRegistered;
@property (nonatomic, assign) NSTimeInterval lastDuration;
@property (nonatomic, assign) NSUInteger lastBytes;
@property (nonatomic, assign) NSTimeInterval clipFlashUntil;
@property (nonatomic, assign) NSTimeInterval ignoreEmptyCancelResultUntil;
@property (nonatomic, assign) ADUtteranceState utteranceState;
@property (nonatomic, copy) NSString *lastResultText;
@property (nonatomic, copy) NSString *lastErrorText;
@property (nonatomic, assign) ADTriggerMode triggerMode;
@property (nonatomic, assign) BOOL endingRecording;
@property (nonatomic, assign) BOOL interruptedRecording;
@end

@implementation ADRootViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    ADTrace("viewDidLoad %.0fx%.0f nav=%.0f status=%.0f",
            self.view.bounds.size.width, self.view.bounds.size.height,
            self.navigationController.navigationBar.frame.size.height,
            [UIApplication sharedApplication].statusBarFrame.size.height);

    self.title = @"语音输入";
    self.historyEntries = [NSMutableArray array];
    self.recorder = [[ADRecorder alloc] init];
    self.recorder.delegate = self;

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
    self.imageQueue = dispatch_queue_create("com.he2000.agentdeck.image", DISPATCH_QUEUE_SERIAL);

    self.bgImageView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    self.bgImageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.bgImageView];

    [self buildStatusPanel];
    [self buildLogPanel];
    [self buildDeckLabels];
    [self buildActionKeys];
    [self buildPTTButton];
    [self buildHistoryOverlay];
    [self buildCancelHUD];
    [self buildDimOverlay];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onThemeDidChange:)
                                                 name:ADThemeDidChangeNotification
                                               object:nil];

    [self registerNotifications];
    [self registerAudioNotifications];
    [self applyTheme];
    [self applySettings];
    [self startNetwork];
    [self appendEntryKind:@"sys" text:@"就绪" meta:nil];
    [self resetDimTimer];

#if AD_DEBUG
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self captureScreenshot]; });
#endif
}

#if AD_DEBUG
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

- (void)debugPreviewCancelArmed {
    ADTrace("debugPreviewCancelArmed");
    self.pttButton.recordingActive = YES;
    self.pttButton.audioLevel = 0.62f;
    self.pttButton.cancelProgress = 1.0;
    [self setPTTVisualState:ADPTTVisualCancelArmed];
    self.meterView.active = YES;
    self.meterView.level = 0.62f;
    self.statusLabel.text = @"录音中 1.8s";
    self.statusDot.dotColor = [ADThemeManager sharedManager].currentTheme.recordingColor;
    self.cancelHUD.frame = self.view.bounds;
    [self.cancelHUD showHintAboveFrame:self.pttButton.frame];
    [self.cancelHUD updateWithVerticalDistance:76.0 armed:YES];
}

- (void)debugPreviewPhotoSheet {
    ADTrace("debugPreviewPhotoSheet");
    [self presentPhotoSourceSheet];
}
#endif

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self applyTheme];
    [self applySettings];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopAllKeyRepeats];
    [self stopDimTimer];
    [self hideDimOverlay];
    [self.pttButton stopAmbientAnimations];
}

- (void)viewDidUnload {
    [super viewDidUnload];
    [self stopAllKeyRepeats];
    [self stopDimTimer];
    [self stopUITimer];
}

- (void)dealloc {
    [self stopAllKeyRepeats];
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

#pragma mark - 4 套异构布局引擎（精确适配 320×416pt，兼顾 320×504pt）

- (void)layoutLogCardSubviewsWithWidth:(CGFloat)innerW height:(CGFloat)h headerH:(CGFloat)headerH {
    self.logHeaderButton.frame = CGRectMake(0, 0, innerW, headerH);
    self.logCaption.frame = CGRectMake(12, floorf((headerH - 18.0) * 0.5), 110, 18);
    self.expandButton.frame = CGRectMake(innerW - 58, floorf((headerH - 22.0) * 0.5), 50, 22);
    self.clipboardButton.frame = CGRectMake(innerW - 102, floorf((headerH - 22.0) * 0.5), 42, 22);
    self.logDivider.frame = CGRectMake(10, headerH, innerW - 20, 1);
    CGFloat bodyH = h - headerH - 1.0;
    self.collapsedRowsView.frame = CGRectMake(0, headerH + 1.0, innerW, bodyH);
    CGFloat rowH = floorf((bodyH - 6.0) * 0.5);
    if (rowH < 16.0) rowH = 16.0;
    self.recentRow0.frame = CGRectMake(12, 3.0, innerW - 24, rowH);
    self.recentRow1.frame = CGRectMake(12, 3.0 + rowH + 1.0, innerW - 24, rowH);
}

- (void)layoutHistoryOverlayForTheme:(ADTheme *)t {
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    CGFloat overlayH = MIN(238.0 + MAX(0.0, h - 416.0) * 0.45, h - 104.0);
    CGFloat overlayY = (t.layoutStyle == ADThemeLayoutAuroraOrb) ? 62.0 : 72.0;
    CGFloat innerW = w - 20.0;
    self.historyBackdrop.frame = self.view.bounds;
    self.historyOverlayPanel.frame = CGRectMake(10.0, overlayY, innerW, overlayH);
    self.overlayCaption.frame = CGRectMake(14.0, 6.0, 118.0, 20.0);
    self.overlayCloseButton.frame = CGRectMake(innerW - 60.0, 4.0, 52.0, 24.0);
    self.overlayCopyButton.frame = CGRectMake(innerW - 106.0, 4.0, 44.0, 24.0);
    self.overlayDivider.frame = CGRectMake(10.0, 32.0, innerW - 20.0, 1.0);
    self.historyTable.frame = CGRectMake(4.0, 34.0, innerW - 8.0, overlayH - 40.0);
}

- (void)layoutAllViews {
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    CGFloat width = self.view.bounds.size.width;
    CGFloat height = self.view.bounds.size.height;
    const CGFloat side = 10.0;
    const CGFloat innerW = width - side * 2.0;
    const CGFloat extra = MAX(0.0, height - 416.0);

    self.bgImageView.frame = self.view.bounds;
    self.dimOverlay.frame = self.view.bounds;
    self.cancelHUD.frame = self.view.bounds;

    // Reset layout-specific optional visibility / parentage.
    self.deckSilkLabel.hidden = YES;
    self.deckDialCaption.hidden = YES;
    self.reconnectButton.hidden = NO;
    self.upButton.hidden = YES;
    self.downButton.hidden = YES;
    self.leftButton.hidden = YES;
    self.rightButton.hidden = YES;
    self.photoButton.hidden = YES;
    self.undoButton.hidden = YES;
    self.logDivider.hidden = NO;
    self.meterView.hidden = NO;

    switch (t.layoutStyle) {
        case ADThemeLayoutClassicPlus: {
            // --- 皮肤 5: 经典增强 (320x416pt exact math, scaled cleanly on 320x504pt) ---
            CGFloat statusY = 8.0;
            CGFloat statusH = 54.0;
            CGFloat logY = 68.0;
            CGFloat logH = 60.0;
            CGFloat btnH = 48.0 + MIN(12.0, floorf(extra * 0.14));
            CGFloat row0Y = 136.0;
            CGFloat row1Y = row0Y + btnH + 5.0; // 189pt on 4s (bottom 237)
            CGFloat funcY = row1Y + btnH + 9.0; // 246pt on 4s
            CGFloat funcH = 42.0;               // 246..288 on 4s
            CGFloat pttY = funcY + funcH + 8.0; // 296pt on 4s
            CGFloat pttH = MAX(106.0, height - 14.0 - pttY); // 106pt on 4s (296..402)

            self.statusPanel.frame = CGRectMake(side, statusY, innerW, statusH);
            self.statusDot.frame = CGRectMake(12, 11, 11, 11);
            self.metaLabel.frame = CGRectMake(12, 29, innerW - 24, 12);
            if (self.meterView.superview != self.statusPanel) {
                [self.statusPanel addSubview:self.meterView];
            }
            self.meterView.frame = CGRectMake(12, 43, innerW - 24, 6);
            [self layoutStatusHeaderForTheme:t];

            self.logPanel.frame = CGRectMake(side, logY, innerW, logH);
            [self layoutLogCardSubviewsWithWidth:innerW height:logH headerH:22.0];

            // Left 3x2 D-pad + punctuation cluster (x=10..158, w=148, each 46x48, gap=5)
            self.upButton.hidden = NO;
            self.downButton.hidden = NO;
            self.leftButton.hidden = NO;
            self.rightButton.hidden = NO;
            self.photoButton.hidden = NO;
            self.undoButton.hidden = NO;
            self.reconnectButton.hidden = YES;

            CGFloat dW = 46.0;
            CGFloat dGap = 5.0;
            self.commaButton.frame  = CGRectMake(side, row0Y, dW, btnH);
            self.upButton.frame     = CGRectMake(side + dW + dGap, row0Y, dW, btnH);
            self.periodButton.frame = CGRectMake(side + (dW + dGap) * 2.0, row0Y, dW, btnH);
            self.leftButton.frame   = CGRectMake(side, row1Y, dW, btnH);
            self.downButton.frame   = CGRectMake(side + dW + dGap, row1Y, dW, btnH);
            self.rightButton.frame  = CGRectMake(side + (dW + dGap) * 2.0, row1Y, dW, btnH);

            // Right stacked primary edit controls (x=166..310, w=144, each 144x48)
            self.backspaceButton.frame = CGRectMake(166.0, row0Y, 144.0, btnH);
            self.enterButton.frame     = CGRectMake(166.0, row1Y, 144.0, btnH);

            // Photo & Undo utility row (y=246..288, h=42)
            self.photoButton.frame = CGRectMake(side, funcY, 192.0, funcH);
            self.undoButton.frame  = CGRectMake(210.0, funcY, 100.0, funcH);

            // Compact PTT button (y=296..402, h=106)
            self.pttButton.frame = CGRectMake(side, pttY, innerW, pttH);
            break;
        }

        case ADThemeLayoutTapeDeck: {
            // --- 皮肤 2: 工业随身听 (TE TP-7 / Braun T3) ---
            CGFloat statusY = 8.0;
            CGFloat statusH = 54.0;
            CGFloat logY = 70.0;
            CGFloat logH = 66.0;
            CGFloat switchY = 148.0 + floorf(extra * 0.08);
            CGFloat consoleShift = floorf(extra * 0.42);
            CGFloat consoleCenterY = 301.0 + consoleShift;

            self.statusPanel.frame = CGRectMake(side, statusY, innerW, statusH);
            self.statusDot.frame = CGRectMake(14, 17, 10, 10);
            self.metaLabel.frame = CGRectMake(14, 33, innerW - 28, 13);
            [self layoutStatusHeaderForTheme:t];

            self.logPanel.frame = CGRectMake(side, logY, innerW, logH);
            [self layoutLogCardSubviewsWithWidth:innerW height:logH headerH:24.0];

            // 3x 34x34pt concave circular micro switches + right hardware silkscreen.
            self.commaButton.frame = CGRectMake(10, switchY, 34, 34);
            self.periodButton.frame = CGRectMake(54, switchY, 34, 34);
            self.reconnectButton.frame = CGRectMake(98, switchY, 34, 34);
            self.deckSilkLabel.hidden = NO;
            self.deckSilkLabel.frame = CGRectMake(140, switchY, innerW - 130, 34);

            // Core console: left 66x136 paddle | 148 ring + 132 orange dial | right 66x136 paddle.
            CGFloat ringSize = 148.0;
            CGFloat dialSize = 132.0;
            CGFloat paddleW = 66.0;
            CGFloat paddleH = 136.0;
            CGFloat ringX = floorf((width - ringSize) * 0.5);
            CGFloat ringY = floorf(consoleCenterY - ringSize * 0.5);
            CGFloat dialX = floorf((width - dialSize) * 0.5);
            CGFloat dialY = floorf(consoleCenterY - dialSize * 0.5);
            CGFloat paddleY = floorf(consoleCenterY - paddleH * 0.5);

            if (self.meterView.superview != self.view) {
                [self.view insertSubview:self.meterView belowSubview:self.pttButton];
            }
            self.meterView.frame = CGRectMake(ringX, ringY, ringSize, ringSize);
            self.pttButton.frame = CGRectMake(dialX, dialY, dialSize, dialSize);
            self.backspaceButton.frame = CGRectMake(10, paddleY, paddleW, paddleH);
            self.enterButton.frame = CGRectMake(width - 10 - paddleW, paddleY, paddleW, paddleH);

            self.deckDialCaption.hidden = NO;
            self.deckDialCaption.frame = CGRectMake(ringX - 10, ringY + ringSize + 6.0, ringSize + 20, 16.0);
            break;
        }

        case ADThemeLayoutCyberDeck: {
            // --- 皮肤 3: 赛博战术台 (LCARS / 45° Chamfered HUD) ---
            CGFloat statusY = 8.0;
            CGFloat statusH = 60.0;
            CGFloat logY = 76.0;
            CGFloat logH = 68.0;
            CGFloat primaryY = 154.0 + floorf(extra * 0.14);
            CGFloat primaryH = 56.0 + MIN(12.0, floorf(extra * 0.14));
            CGFloat tagY = primaryY + primaryH + 10.0;
            CGFloat tagH = 28.0;
            CGFloat pttY = tagY + tagH + 10.0;
            CGFloat pttH = MAX(146.0, height - 12.0 - pttY);

            self.statusPanel.frame = CGRectMake(side, statusY, innerW, statusH);
            self.statusDot.frame = CGRectMake(12, 13, 10, 10);
            self.metaLabel.frame = CGRectMake(124, 34, 72, 16);
            if (self.meterView.superview != self.statusPanel) {
                [self.statusPanel addSubview:self.meterView];
            }
            self.meterView.frame = CGRectMake(innerW - 92.0, 11.0, 80.0, 38.0);
            [self layoutStatusHeaderForTheme:t];

            self.logPanel.frame = CGRectMake(side, logY, innerW, logH);
            [self layoutLogCardSubviewsWithWidth:innerW height:logH headerH:25.0];

            // Asymmetric chamfered primary controls: 43% backspace (128) | 53% enter (160).
            CGFloat bsW = floorf(innerW * 0.4267); // 128pt on 300
            CGFloat entGap = 12.0;
            CGFloat entW = innerW - bsW - entGap;  // 160pt on 300
            self.backspaceButton.frame = CGRectMake(side, primaryY, bsW, primaryH);
            self.enterButton.frame = CGRectMake(side + bsW + entGap, primaryY, entW, primaryH);

            // Slim trapezoid/chamfer F-key tags directly above launch trigger.
            CGFloat tagGap = 9.0;
            CGFloat tagW = floorf((innerW - tagGap * 2.0) / 3.0); // 94pt
            self.commaButton.frame = CGRectMake(side, tagY, tagW, tagH);
            self.periodButton.frame = CGRectMake(side + tagW + tagGap, tagY, tagW, tagH);
            self.reconnectButton.frame = CGRectMake(side + (tagW + tagGap) * 2.0, tagY, innerW - (tagW + tagGap) * 2.0, tagH);

            self.pttButton.frame = CGRectMake(side, pttY, innerW, pttH);
            break;
        }

        case ADThemeLayoutAuroraOrb: {
            // --- 皮肤 4: 极光光球 (Borderless + Stadium Pills + Orb + Satellite Bubbles) ---
            CGFloat statusY = 6.0;
            CGFloat statusH = 50.0;
            CGFloat logY = 62.0;
            CGFloat logH = 68.0;
            CGFloat pillY = 144.0 + floorf(extra * 0.14);
            CGFloat pillH = 50.0;
            CGFloat stageTop = pillY + pillH + 10.0;
            CGFloat stageBot = height - 12.0;
            CGFloat orbSize = 136.0;
            CGFloat orbY = floorf((stageTop + stageBot) * 0.5 - orbSize * 0.5);

            self.statusPanel.frame = CGRectMake(side, statusY, innerW, statusH);
            self.statusDot.frame = CGRectMake(4, 14, 11, 11);
            self.metaLabel.frame = CGRectMake(20, 30, innerW - 30, 12);
            if (self.meterView.superview != self.statusPanel) {
                [self.statusPanel addSubview:self.meterView];
            }
            self.meterView.frame = CGRectMake(0, 46, innerW, 4);
            [self layoutStatusHeaderForTheme:t];

            self.logPanel.frame = CGRectMake(side, logY, innerW, logH);
            [self layoutLogCardSubviewsWithWidth:innerW height:logH headerH:25.0];

            // Pair of full-rounded stadium pills (cornerRadius = 25).
            CGFloat pillGap = 16.0;
            CGFloat pillW = floorf((innerW - pillGap) * 0.5); // 142pt
            self.backspaceButton.frame = CGRectMake(side, pillY, pillW, pillH);
            self.enterButton.frame = CGRectMake(side + pillW + pillGap, pillY, innerW - pillW - pillGap, pillH);

            // Central glowing breathing orb + left/right 46x46 satellite bubbles.
            self.pttButton.frame = CGRectMake(floorf((width - orbSize) * 0.5), orbY, orbSize, orbSize);
            CGFloat bubY = 336.0 + floorf(extra * 0.72);
            self.commaButton.frame = CGRectMake(22.0, bubY, 46.0, 46.0);
            self.periodButton.frame = CGRectMake(width - 22.0 - 46.0, bubY, 46.0, 46.0);
            // Reconnect lives on the top glass IP pill in AuroraOrb.
            self.reconnectButton.hidden = YES;
            break;
        }

        default: {
            // --- 皮肤 1: 经典拟物 (Exact 320x416pt math) ---
            CGFloat statusY = 8.0;
            CGFloat statusH = 66.0;
            CGFloat logY = 82.0;
            CGFloat logH = 70.0;
            CGFloat primaryY = 162.0 + floorf(extra * 0.16);
            CGFloat primaryH = 54.0 + MIN(12.0, floorf(extra * 0.14));
            CGFloat segY = primaryY + primaryH + 8.0;
            CGFloat segH = 32.0;
            CGFloat pttY = segY + segH + 10.0;
            CGFloat pttH = MAX(140.0, height - 10.0 - pttY);

            self.statusPanel.frame = CGRectMake(side, statusY, innerW, statusH);
            self.statusDot.frame = CGRectMake(12, 13, 12, 12);
            self.metaLabel.frame = CGRectMake(12, 34, innerW - 24, 13);
            if (self.meterView.superview != self.statusPanel) {
                [self.statusPanel addSubview:self.meterView];
            }
            self.meterView.frame = CGRectMake(12, 51, innerW - 24, 7);
            [self layoutStatusHeaderForTheme:t];

            self.logPanel.frame = CGRectMake(side, logY, innerW, logH);
            [self layoutLogCardSubviewsWithWidth:innerW height:logH headerH:26.0];

            // Prominent side-by-side raised Backspace & Enter (144x54pt).
            CGFloat keyGap = 12.0;
            CGFloat keyW = floorf((innerW - keyGap) * 0.5); // 144pt
            self.backspaceButton.frame = CGRectMake(side, primaryY, keyW, primaryH);
            self.enterButton.frame = CGRectMake(side + keyW + keyGap, primaryY, innerW - keyW - keyGap, primaryH);

            // Slim fused 3-segment auxiliary bar (32pt tall).
            CGFloat segW = floorf(innerW / 3.0); // 100pt
            self.commaButton.frame = CGRectMake(side, segY, segW, segH);
            self.periodButton.frame = CGRectMake(side + segW, segY, segW, segH);
            self.reconnectButton.frame = CGRectMake(side + segW * 2.0, segY, innerW - segW * 2.0, segH);

            self.pttButton.frame = CGRectMake(side, pttY, innerW, pttH);
            break;
        }
    }

    [self layoutHistoryOverlayForTheme:t];
    [self refreshBackgroundImageIfNeeded];
}

- (void)layoutStatusHeaderForTheme:(ADTheme *)t {
    CGFloat innerW = self.statusPanel.bounds.size.width;
    if (innerW < 100.0) return;

    UIFont *pillFont = self.linkBadgeLabel.font ?: [UIFont boldSystemFontOfSize:10.5];
    NSString *badgeText = self.linkBadgeLabel.text ?: @"";
    CGSize textSz = [badgeText sizeWithFont:pillFont];

    if (t.layoutStyle == ADThemeLayoutCyberDeck) {
        CGFloat maxLeftW = innerW - 108.0; // 8pt clearance inside vertical divider at innerW-100
        self.statusLabel.frame = CGRectMake(26.0, 6.0, maxLeftW - 26.0, 22.0);
        CGFloat pillW = MIN(108.0, MAX(68.0, ceilf(textSz.width) + 22.0));
        self.linkBadge.frame = CGRectMake(12.0, 32.0, pillW, 20.0);
        self.linkDot.frame = CGRectMake(6.0, 6.0, 8.0, 8.0);
        self.linkBadgeLabel.frame = CGRectMake(17.0, 0.0, pillW - 22.0, 20.0);
        self.metaLabel.frame = CGRectMake(12.0 + pillW + 6.0, 34.0, MAX(16.0, maxLeftW - pillW - 18.0), 16.0);
        return;
    }

    CGFloat rightPad = (t.layoutStyle == ADThemeLayoutTapeDeck) ? 14.0
                     : (t.layoutStyle == ADThemeLayoutAuroraOrb ? 0.0 : 12.0);
    CGFloat pillY = (t.layoutStyle == ADThemeLayoutTapeDeck) ? 11.0
                  : (t.layoutStyle == ADThemeLayoutAuroraOrb ? 7.0
                  : (t.layoutStyle == ADThemeLayoutClassicPlus ? 5.0 : 8.0));
    CGFloat pillH = (t.layoutStyle == ADThemeLayoutTapeDeck) ? 20.0
                  : (t.layoutStyle == ADThemeLayoutClassicPlus ? 20.0 : 22.0);
    CGFloat pillW = MIN(136.0, MAX(66.0, ceilf(textSz.width) + 26.0));
    CGFloat pillX = innerW - rightPad - pillW;

    self.linkBadge.frame = CGRectMake(pillX, pillY, pillW, pillH);
    self.linkDot.frame = CGRectMake(7.0, (pillH - 8.0) * 0.5, 8.0, 8.0);
    self.linkBadgeLabel.frame = CGRectMake(18.0, 0.0, pillW - 24.0, pillH);

    CGFloat titleX = (t.layoutStyle == ADThemeLayoutAuroraOrb) ? 20.0 : 28.0;
    CGFloat titleY = (t.layoutStyle == ADThemeLayoutTapeDeck) ? 10.0
                   : (t.layoutStyle == ADThemeLayoutClassicPlus ? 3.0 : 6.0);
    CGFloat titleW = MAX(60.0, pillX - titleX - 8.0);
    self.statusLabel.frame = CGRectMake(titleX, titleY, titleW, 25.0);
}

#pragma mark - 构建视图

- (void)buildStatusPanel {
    ADThemedCardView *panel = [[ADThemedCardView alloc] initWithFrame:CGRectMake(10, 8, 300, 66)];
    panel.cardRole = ADCardRoleStatus;
    self.statusPanel = panel;
    [self.view addSubview:panel];

    self.statusDot = [[ADStatusDotView alloc] initWithFrame:CGRectMake(12, 13, 12, 12)];
    [panel addSubview:self.statusDot];

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(28, 6, 138, 25)];
    self.statusLabel.backgroundColor = [UIColor clearColor];
    self.statusLabel.text = @"待命";
    self.statusLabel.adjustsFontSizeToFitWidth = YES;
    self.statusLabel.minimumScaleFactor = 0.62;
    [panel addSubview:self.statusLabel];

    // Tappable connection capsule triggers reconnect across ALL 4 skins.
    self.linkBadge = [UIButton buttonWithType:UIButtonTypeCustom];
    self.linkBadge.frame = CGRectMake(176, 8, 112, 22);
    self.linkBadge.layer.borderWidth = 1.0;
    [self.linkBadge addTarget:self action:@selector(onLinkBadgeDown:)
             forControlEvents:UIControlEventTouchDown];
    [self.linkBadge addTarget:self action:@selector(onLinkBadgeUp:)
             forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside
                            | UIControlEventTouchCancel];
    [self.linkBadge addTarget:self action:@selector(onReconnect:)
             forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:self.linkBadge];

    self.linkDot = [[ADStatusDotView alloc] initWithFrame:CGRectMake(7, 7, 8, 8)];
    self.linkDot.userInteractionEnabled = NO;
    [self.linkBadge addSubview:self.linkDot];

    self.linkBadgeLabel = [[UILabel alloc] initWithFrame:CGRectMake(18, 0, 88, 22)];
    self.linkBadgeLabel.backgroundColor = [UIColor clearColor];
    self.linkBadgeLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.linkBadgeLabel.userInteractionEnabled = NO;
    self.linkBadgeLabel.text = @"未连接";
    [self.linkBadge addSubview:self.linkBadgeLabel];

    self.metaLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, 34, 276, 13)];
    self.metaLabel.backgroundColor = [UIColor clearColor];
    self.metaLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [panel addSubview:self.metaLabel];

    self.meterView = [[ADMeterView alloc] initWithFrame:CGRectMake(12, 51, 276, 7)];
    [panel addSubview:self.meterView];
}

- (void)buildLogPanel {
    ADThemedCardView *panel = [[ADThemedCardView alloc] initWithFrame:CGRectMake(10, 82, 300, 70)];
    panel.cardRole = ADCardRoleLog;
    self.logPanel = panel;
    [self.view addSubview:panel];

    self.logHeaderButton = [UIButton buttonWithType:UIButtonTypeCustom];
    self.logHeaderButton.backgroundColor = [UIColor clearColor];
    [self.logHeaderButton addTarget:self action:@selector(onToggleLogExpand:)
                   forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:self.logHeaderButton];

    self.logCaption = [[UILabel alloc] initWithFrame:CGRectMake(12, 4, 110, 18)];
    self.logCaption.backgroundColor = [UIColor clearColor];
    self.logCaption.text = @"最近识别";
    self.logCaption.userInteractionEnabled = NO;
    [panel addSubview:self.logCaption];

    self.clipboardButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.clipboardButton setTitle:@"复制" forState:UIControlStateNormal];
    [self.clipboardButton addTarget:self action:@selector(onCopyLastResult:)
                   forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:self.clipboardButton];

    self.expandButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.expandButton setTitle:@"展开 ▾" forState:UIControlStateNormal];
    [self.expandButton addTarget:self action:@selector(onToggleLogExpand:)
                forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:self.expandButton];

    self.logDivider = [[UIView alloc] initWithFrame:CGRectMake(10, 26, 280, 1)];
    [panel addSubview:self.logDivider];

    self.collapsedRowsView = [[UIView alloc] initWithFrame:CGRectMake(0, 27, 300, 43)];
    self.collapsedRowsView.backgroundColor = [UIColor clearColor];
    [panel addSubview:self.collapsedRowsView];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
                                   initWithTarget:self action:@selector(onToggleLogExpand:)];
    [self.collapsedRowsView addGestureRecognizer:tap];

    self.recentRow0 = [[UILabel alloc] initWithFrame:CGRectMake(12, 3, 276, 18)];
    self.recentRow0.backgroundColor = [UIColor clearColor];
    self.recentRow0.numberOfLines = 1;
    self.recentRow0.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.collapsedRowsView addSubview:self.recentRow0];

    self.recentRow1 = [[UILabel alloc] initWithFrame:CGRectMake(12, 22, 276, 18)];
    self.recentRow1.backgroundColor = [UIColor clearColor];
    self.recentRow1.numberOfLines = 1;
    self.recentRow1.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.collapsedRowsView addSubview:self.recentRow1];
}

- (void)buildDeckLabels {
    self.deckSilkLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.deckSilkLabel.backgroundColor = [UIColor clearColor];
    self.deckSilkLabel.textAlignment = NSTextAlignmentRight;
    self.deckSilkLabel.text = @"CH-1 · 16K";
    self.deckSilkLabel.hidden = YES;
    [self.view addSubview:self.deckSilkLabel];

    self.deckDialCaption = [[UILabel alloc] initWithFrame:CGRectZero];
    self.deckDialCaption.backgroundColor = [UIColor clearColor];
    self.deckDialCaption.textAlignment = NSTextAlignmentCenter;
    self.deckDialCaption.text = @"HOLD TO REC · TP-1";
    self.deckDialCaption.hidden = YES;
    [self.view addSubview:self.deckDialCaption];
}

- (void)buildActionKeys {
    // Primary controls: Backspace & Enter
    self.backspaceButton = [[ADKeyButton alloc] initWithFrame:CGRectMake(10, 162, 144, 54)];
    self.backspaceButton.primaryKey = YES;
    self.backspaceButton.vectorGlyph = ADVectorGlyphBackspace;
    self.backspaceButton.labelText = @"退格";
    [self.backspaceButton addTarget:self action:@selector(onBackspaceDown:)
                   forControlEvents:UIControlEventTouchDown];
    [self.backspaceButton addTarget:self action:@selector(onBackspaceUp:)
                   forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside
                                  | UIControlEventTouchCancel];
    [self.view addSubview:self.backspaceButton];

    self.enterButton = [[ADKeyButton alloc] initWithFrame:CGRectMake(166, 162, 144, 54)];
    self.enterButton.primaryKey = YES;
    self.enterButton.vectorGlyph = ADVectorGlyphEnter;
    self.enterButton.labelText = @"回车";
    [self.enterButton addTarget:self action:@selector(onEnter:)
               forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.enterButton];

    // Auxiliary micro keys: Comma, Period, Reconnect (vector glyphs = mathematically centered)
    self.commaButton = [[ADKeyButton alloc] initWithFrame:CGRectMake(10, 224, 100, 32)];
    self.commaButton.vectorGlyph = ADVectorGlyphComma;
    [self.commaButton addTarget:self action:@selector(onComma:)
               forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.commaButton];

    self.periodButton = [[ADKeyButton alloc] initWithFrame:CGRectMake(110, 224, 100, 32)];
    self.periodButton.vectorGlyph = ADVectorGlyphPeriod;
    [self.periodButton addTarget:self action:@selector(onPeriod:)
                forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.periodButton];

    self.reconnectButton = [[ADKeyButton alloc] initWithFrame:CGRectMake(210, 224, 100, 32)];
    self.reconnectButton.mutedKey = YES;
    self.reconnectButton.vectorGlyph = ADVectorGlyphReconnect;
    [self.reconnectButton addTarget:self action:@selector(onReconnect:)
                   forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.reconnectButton];

    // ClassicPlus D-pad arrow buttons (hold to repeat: 0.35s delay, 0.10s interval)
    ADVectorGlyph arrowGlyphs[4] = {
        ADVectorGlyphArrowUp,
        ADVectorGlyphArrowDown,
        ADVectorGlyphArrowLeft,
        ADVectorGlyphArrowRight,
    };
    NSMutableArray *arrows = [NSMutableArray arrayWithCapacity:4];
    for (NSInteger i = 0; i < 4; i++) {
        ADKeyButton *btn = [[ADKeyButton alloc] initWithFrame:CGRectZero];
        btn.tag = i + 1;
        btn.keyShape = ADKeyShapeRounded;
        btn.vectorGlyph = arrowGlyphs[i];
        btn.symbolOnly = YES;
        btn.glyphSize = 20.0;
        btn.hidden = YES;
        [btn addTarget:self action:@selector(onDirectionDown:)
      forControlEvents:UIControlEventTouchDown];
        [btn addTarget:self action:@selector(onDirectionUp:)
      forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside
                     | UIControlEventTouchCancel];
        [self.view addSubview:btn];
        [arrows addObject:btn];
    }
    self.upButton = [arrows objectAtIndex:0];
    self.downButton = [arrows objectAtIndex:1];
    self.leftButton = [arrows objectAtIndex:2];
    self.rightButton = [arrows objectAtIndex:3];

    // ClassicPlus Photo & Undo utility buttons
    self.photoButton = [[ADKeyButton alloc] initWithFrame:CGRectZero];
    self.photoButton.keyShape = ADKeyShapeRounded;
    self.photoButton.vectorGlyph = ADVectorGlyphCamera;
    self.photoButton.labelText = @"拍照 / 相册";
    self.photoButton.glyphSize = 18.0;
    self.photoButton.labelSize = 14.5;
    self.photoButton.hidden = YES;
    [self.photoButton addTarget:self action:@selector(onPhotoButton:)
               forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.photoButton];

    self.undoButton = [[ADKeyButton alloc] initWithFrame:CGRectZero];
    self.undoButton.keyShape = ADKeyShapeRounded;
    self.undoButton.vectorGlyph = ADVectorGlyphUndo;
    self.undoButton.labelText = @"撤销";
    self.undoButton.glyphSize = 17.0;
    self.undoButton.labelSize = 14.5;
    self.undoButton.hidden = YES;
    [self.undoButton addTarget:self action:@selector(onUndo:)
              forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.undoButton];
}

- (void)buildPTTButton {
    self.pttButton = [[ADPTTButton alloc] initWithFrame:CGRectMake(10, 266, 300, 140)];
    self.pttButton.mainText = @"按住说话";
    self.pttButton.trackingDelegate = self;
    [self.view addSubview:self.pttButton];
}

- (void)buildHistoryOverlay {
    self.historyBackdrop = [UIButton buttonWithType:UIButtonTypeCustom];
    self.historyBackdrop.frame = self.view.bounds;
    self.historyBackdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.50];
    self.historyBackdrop.alpha = 0.0;
    self.historyBackdrop.hidden = YES;
    [self.historyBackdrop addTarget:self action:@selector(onCloseLogOverlay:)
                   forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.historyBackdrop];

    self.historyOverlayPanel = [[ADThemedCardView alloc] initWithFrame:CGRectMake(10, 72, 300, 238)];
    self.historyOverlayPanel.cardRole = ADCardRoleOverlay;
    self.historyOverlayPanel.alpha = 0.0;
    self.historyOverlayPanel.hidden = YES;
    [self.view addSubview:self.historyOverlayPanel];

    self.overlayCaption = [[UILabel alloc] initWithFrame:CGRectMake(14, 6, 118, 20)];
    self.overlayCaption.backgroundColor = [UIColor clearColor];
    self.overlayCaption.text = @"最近识别";
    [self.historyOverlayPanel addSubview:self.overlayCaption];

    self.overlayCopyButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.overlayCopyButton setTitle:@"复制" forState:UIControlStateNormal];
    [self.overlayCopyButton addTarget:self action:@selector(onCopyLastResult:)
                     forControlEvents:UIControlEventTouchUpInside];
    [self.historyOverlayPanel addSubview:self.overlayCopyButton];

    self.overlayCloseButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.overlayCloseButton setTitle:@"收起 ▴" forState:UIControlStateNormal];
    [self.overlayCloseButton addTarget:self action:@selector(onCloseLogOverlay:)
                      forControlEvents:UIControlEventTouchUpInside];
    [self.historyOverlayPanel addSubview:self.overlayCloseButton];

    self.overlayDivider = [[UIView alloc] initWithFrame:CGRectMake(10, 32, 280, 1)];
    [self.historyOverlayPanel addSubview:self.overlayDivider];

    self.historyTable = [[UITableView alloc] initWithFrame:CGRectMake(4, 34, 292, 198)
                                                     style:UITableViewStylePlain];
    self.historyTable.dataSource = self;
    self.historyTable.delegate = self;
    self.historyTable.backgroundColor = [UIColor clearColor];
    self.historyTable.backgroundView = nil;
    [self.historyOverlayPanel addSubview:self.historyTable];
}

- (void)buildCancelHUD {
    self.cancelHUD = [[ADCancelHUDView alloc] initWithFrame:self.view.bounds];
    [self.view addSubview:self.cancelHUD];
}

- (void)buildDimOverlay {
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.84];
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

#pragma mark - 主题应用与异构控件配置

- (void)onThemeDidChange:(NSNotification *)note {
    [self stopAllKeyRepeats];
    [self applyTheme];
}

- (void)refreshBackgroundImageIfNeeded {
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    CGSize sz = self.view.bounds.size;
    if (sz.width < 1.0 || sz.height < 1.0) return;
    if ([self.lastBgThemeId isEqualToString:t.themeId] && CGSizeEqualToSize(self.lastBgSize, sz)) {
        return;
    }
    self.bgImageView.image = [t renderBackgroundImageForSize:sz];
    self.lastBgSize = sz;
    self.lastBgThemeId = t.themeId;
    self.view.backgroundColor = t.bgBottomColor;
}

- (void)configureKeyGeometryForTheme:(ADTheme *)t {
    // Clear previous per-layout flags cleanly.
    NSArray *allKeys = @[
        self.backspaceButton, self.enterButton,
        self.commaButton, self.periodButton, self.reconnectButton,
        self.upButton, self.downButton, self.leftButton, self.rightButton,
        self.photoButton, self.undoButton,
    ];
    for (ADKeyButton *k in allKeys) {
        k.theme = t;
        k.verticalLayout = NO;
        k.symbolOnly = NO;
        k.accentKey = NO;
        k.tagPrefix = nil;
        k.chamferTL = k.chamferTR = k.chamferBR = k.chamferBL = 0.0;
    }

    self.backspaceButton.labelText = @"退格";
    self.enterButton.labelText = @"回车";

    switch (t.layoutStyle) {
        case ADThemeLayoutClassicPlus:
            self.backspaceButton.keyShape = ADKeyShapeRounded;
            self.backspaceButton.glyphSize = 18.0;
            self.backspaceButton.labelSize = 16.0;

            self.enterButton.keyShape = ADKeyShapeRounded;
            self.enterButton.glyphSize = 18.0;
            self.enterButton.labelSize = 16.0;

            self.commaButton.keyShape = ADKeyShapeRounded;
            self.commaButton.symbolOnly = YES;
            self.commaButton.labelText = nil;
            self.commaButton.glyphSize = 18.0;

            self.periodButton.keyShape = ADKeyShapeRounded;
            self.periodButton.symbolOnly = YES;
            self.periodButton.labelText = nil;
            self.periodButton.glyphSize = 18.0;

            self.upButton.symbolOnly = YES;
            self.downButton.symbolOnly = YES;
            self.leftButton.symbolOnly = YES;
            self.rightButton.symbolOnly = YES;
            self.upButton.keyShape = ADKeyShapeRounded;
            self.downButton.keyShape = ADKeyShapeRounded;
            self.leftButton.keyShape = ADKeyShapeRounded;
            self.rightButton.keyShape = ADKeyShapeRounded;

            self.photoButton.keyShape = ADKeyShapeRounded;
            self.photoButton.labelText = @"拍照 / 相册";
            self.photoButton.glyphSize = 18.0;
            self.photoButton.labelSize = 14.5;

            self.undoButton.keyShape = ADKeyShapeRounded;
            self.undoButton.labelText = @"撤销";
            self.undoButton.glyphSize = 17.0;
            self.undoButton.labelSize = 14.5;

            self.pttButton.pttShape = ADPTTShapeBar;
            break;

        case ADThemeLayoutTapeDeck:
            self.backspaceButton.keyShape = ADKeyShapeVerticalPaddle;
            self.backspaceButton.verticalLayout = YES;
            self.backspaceButton.glyphSize = 24.0;
            self.backspaceButton.labelSize = 14.0;

            self.enterButton.keyShape = ADKeyShapeVerticalPaddle;
            self.enterButton.verticalLayout = YES;
            self.enterButton.accentKey = YES;
            self.enterButton.glyphSize = 24.0;
            self.enterButton.labelSize = 14.0;

            self.commaButton.keyShape = ADKeyShapeCircle;
            self.commaButton.symbolOnly = YES;
            self.commaButton.labelText = nil;
            self.commaButton.glyphSize = 16.0;

            self.periodButton.keyShape = ADKeyShapeCircle;
            self.periodButton.symbolOnly = YES;
            self.periodButton.labelText = nil;
            self.periodButton.glyphSize = 16.0;

            self.reconnectButton.keyShape = ADKeyShapeCircle;
            self.reconnectButton.symbolOnly = YES;
            self.reconnectButton.labelText = nil;
            self.reconnectButton.glyphSize = 14.0;

            self.pttButton.pttShape = ADPTTShapeDial;
            break;

        case ADThemeLayoutCyberDeck:
            self.backspaceButton.keyShape = ADKeyShapeChamfer;
            self.backspaceButton.chamferTL = 10.0;
            self.backspaceButton.chamferBL = 10.0;
            self.backspaceButton.glyphSize = 17.0;
            self.backspaceButton.labelSize = 15.0;

            self.enterButton.keyShape = ADKeyShapeChamfer;
            self.enterButton.chamferTR = 10.0;
            self.enterButton.chamferBR = 10.0;
            self.enterButton.accentKey = YES;
            self.enterButton.glyphSize = 17.0;
            self.enterButton.labelSize = 16.0;

            self.commaButton.keyShape = ADKeyShapeChamfer;
            self.commaButton.chamferTL = 6.0;
            self.commaButton.chamferBR = 6.0;
            self.commaButton.tagPrefix = @"F1";
            self.commaButton.labelText = nil;
            self.commaButton.glyphSize = 13.0;

            self.periodButton.keyShape = ADKeyShapeChamfer;
            self.periodButton.chamferTL = 6.0;
            self.periodButton.chamferBR = 6.0;
            self.periodButton.tagPrefix = @"F2";
            self.periodButton.labelText = nil;
            self.periodButton.glyphSize = 13.0;

            self.reconnectButton.keyShape = ADKeyShapeChamfer;
            self.reconnectButton.chamferTL = 6.0;
            self.reconnectButton.chamferBR = 6.0;
            self.reconnectButton.tagPrefix = @"SYNC";
            self.reconnectButton.labelText = nil;
            self.reconnectButton.glyphSize = 11.0;

            self.pttButton.pttShape = ADPTTShapeTrigger;
            break;

        case ADThemeLayoutAuroraOrb:
            self.backspaceButton.keyShape = ADKeyShapeCapsule;
            self.backspaceButton.glyphSize = 17.0;
            self.backspaceButton.labelSize = 15.0;

            self.enterButton.keyShape = ADKeyShapeCapsule;
            self.enterButton.glyphSize = 17.0;
            self.enterButton.labelSize = 15.0;

            self.commaButton.keyShape = ADKeyShapeCircle;
            self.commaButton.symbolOnly = YES;
            self.commaButton.labelText = nil;
            self.commaButton.glyphSize = 20.0;

            self.periodButton.keyShape = ADKeyShapeCircle;
            self.periodButton.symbolOnly = YES;
            self.periodButton.labelText = nil;
            self.periodButton.glyphSize = 20.0;

            self.pttButton.pttShape = ADPTTShapeOrb;
            break;

        default:
            self.backspaceButton.keyShape = ADKeyShapeRounded;
            self.backspaceButton.glyphSize = 18.0;
            self.backspaceButton.labelSize = 16.0;

            self.enterButton.keyShape = ADKeyShapeRounded;
            self.enterButton.glyphSize = 18.0;
            self.enterButton.labelSize = 16.0;

            self.commaButton.keyShape = ADKeyShapeSegmentLeft;
            self.commaButton.symbolOnly = YES;
            self.commaButton.labelText = nil;
            self.commaButton.glyphSize = 16.0;

            self.periodButton.keyShape = ADKeyShapeSegmentMid;
            self.periodButton.symbolOnly = YES;
            self.periodButton.labelText = nil;
            self.periodButton.glyphSize = 16.0;

            self.reconnectButton.keyShape = ADKeyShapeSegmentRight;
            self.reconnectButton.labelText = @"重连";
            self.reconnectButton.glyphSize = 12.0;
            self.reconnectButton.labelSize = 12.5;

            self.pttButton.pttShape = ADPTTShapeBar;
            break;
    }
}

- (void)applyTheme {
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    if (self.navigationController.topViewController == self) {
        [t applyToNavigationController:self.navigationController navigationItem:self.navigationItem];
    }

    self.statusPanel.theme = t;
    self.logPanel.theme = t;
    self.historyOverlayPanel.theme = t;
    self.meterView.theme = t;
    self.pttButton.theme = t;

    [self configureKeyGeometryForTheme:t];
    [self layoutAllViews];

    self.statusLabel.font = [t statusFont:(t.layoutStyle == ADThemeLayoutTapeDeck ? 16.0 : 19.0) bold:YES];
    self.linkBadge.layer.cornerRadius = (t.layoutStyle == ADThemeLayoutCyberDeck) ? 2.0
                                      : (t.layoutStyle == ADThemeLayoutTapeDeck ? 3.5 : 11.0);
    self.linkBadgeLabel.font = [t monoFont:10.0 bold:YES];
    self.metaLabel.font = [t statusFont:10.5 bold:NO];

    self.deckSilkLabel.font = [t monoFont:9.5 bold:YES];
    self.deckSilkLabel.textColor = t.textSecondary;
    self.deckDialCaption.font = [t monoFont:9.5 bold:YES];
    self.deckDialCaption.textColor = t.textSecondary;

    self.logCaption.font = [t statusFont:11.0 bold:YES];
    self.logCaption.textColor = t.textSecondary;
    self.logDivider.backgroundColor = t.dividerColor;

    self.overlayCaption.font = [t statusFont:12.5 bold:YES];
    self.overlayCaption.textColor = t.textSecondary;
    self.overlayDivider.backgroundColor = t.dividerColor;

    UIColor *actionTextCol = (t.layoutStyle == ADThemeLayoutCyberDeck) ? t.accentColor : t.accentColor;
    for (UIButton *b in @[ self.clipboardButton, self.expandButton, self.overlayCopyButton, self.overlayCloseButton ]) {
        b.titleLabel.font = [t bodyFont:11.5 bold:YES];
        [b setTitleColor:actionTextCol forState:UIControlStateNormal];
        [b setTitleColor:t.textMuted forState:UIControlStateHighlighted];
    }

    self.historyTable.separatorColor = t.dividerColor;
    [self.historyTable reloadData];
    [self refreshCollapsedRows];
    [self updateStatus];
    [self.pttButton startAmbientAnimationIfNeeded];
}

#pragma mark - 最近识别统一浮层展开 / 收起 (0.22s)

- (void)onToggleLogExpand:(id)sender {
    [self resetDimTimer];
    [self stopAllKeyRepeats];
    [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:!self.recording];
    if (self.logExpanded) {
        [self onCloseLogOverlay:nil];
        return;
    }

    self.logExpanded = YES;
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    [self layoutHistoryOverlayForTheme:t];
    [self.historyOverlayPanel setNeedsDisplay];
    [self.historyTable reloadData];

    self.historyBackdrop.hidden = NO;
    self.historyOverlayPanel.hidden = NO;
    [self.view bringSubviewToFront:self.historyBackdrop];
    [self.view bringSubviewToFront:self.historyOverlayPanel];
    if (!self.dimOverlay.hidden) [self.view bringSubviewToFront:self.dimOverlay];

    self.historyBackdrop.alpha = 0.0;
    self.historyOverlayPanel.alpha = 0.0;
    self.historyOverlayPanel.transform = CGAffineTransformMakeScale(0.94, 0.94);

    [self.expandButton setTitle:@"收起 ▴" forState:UIControlStateNormal];
    [UIView animateWithDuration:0.22
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
                         self.historyBackdrop.alpha = 1.0;
                         self.historyOverlayPanel.alpha = 1.0;
                         self.historyOverlayPanel.transform = CGAffineTransformIdentity;
                     }
                     completion:nil];
}

- (void)onCloseLogOverlay:(id)sender {
    if (!self.logExpanded) return;
    self.logExpanded = NO;
    [self.expandButton setTitle:@"展开 ▾" forState:UIControlStateNormal];
    [UIView animateWithDuration:0.22
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseIn
                     animations:^{
                         self.historyBackdrop.alpha = 0.0;
                         self.historyOverlayPanel.alpha = 0.0;
                         self.historyOverlayPanel.transform = CGAffineTransformMakeScale(0.95, 0.95);
                     }
                     completion:^(BOOL finished) {
                         if (!self.logExpanded) {
                             self.historyBackdrop.hidden = YES;
                             self.historyOverlayPanel.hidden = YES;
                             self.historyOverlayPanel.transform = CGAffineTransformIdentity;
                         }
                     }];
}

- (void)flashCopyCaption {
    self.copyFlashUntil = [NSDate timeIntervalSinceReferenceDate] + 1.2;
    self.logCaption.text = @"已复制 ✓";
    self.overlayCaption.text = @"已复制 ✓";
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    self.logCaption.textColor = t.connectedColor;
    self.overlayCaption.textColor = t.connectedColor;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       if ([NSDate timeIntervalSinceReferenceDate] >= self.copyFlashUntil - 0.05) {
                           ADTheme *cur = [ADThemeManager sharedManager].currentTheme;
                           self.logCaption.text = @"最近识别";
                           self.overlayCaption.text = @"最近识别";
                           self.logCaption.textColor = cur.textSecondary;
                           self.overlayCaption.textColor = cur.textSecondary;
                       }
                   });
}

- (void)showShortToast:(NSString *)message {
    self.toastMessage = message;
    self.toastUntil = [NSDate timeIntervalSinceReferenceDate] + 1.5;
    [self updateStatus];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.55 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       if ([NSDate timeIntervalSinceReferenceDate] >= self.toastUntil - 0.05) {
                           self.toastMessage = nil;
                           [self updateStatus];
                       }
                   });
}

- (void)onCopyLastResult:(id)sender {
    [self resetDimTimer];
    if (self.lastResultText.length == 0) {
        [self showShortToast:@"暂无可复制结果"];
        return;
    }
    [UIPasteboard generalPasteboard].string = self.lastResultText;
    [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:!self.recording];
    [self flashCopyCaption];
}

- (void)refreshCollapsedRows {
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    NSMutableArray *results = [NSMutableArray array];
    NSMutableArray *others = [NSMutableArray array];

    for (NSInteger i = (NSInteger)self.historyEntries.count - 1; i >= 0; i--) {
        NSDictionary *entry = [self.historyEntries objectAtIndex:(NSUInteger)i];
        NSString *kind = [entry objectForKey:@"kind"];
        if ([kind isEqualToString:@"result"]) {
            if (results.count < 2) [results addObject:entry];
        } else {
            if (others.count < 2) [others addObject:entry];
        }
        if (results.count >= 2 && others.count >= 2) break;
    }

    NSMutableArray *display = [NSMutableArray arrayWithArray:results];
    NSUInteger otherIdx = 0;
    while (display.count < 2 && otherIdx < others.count) {
        [display addObject:[others objectAtIndex:otherIdx++]];
    }

    NSArray *labels = @[ self.recentRow0, self.recentRow1 ];
    for (NSUInteger i = 0; i < 2; i++) {
        UILabel *lbl = [labels objectAtIndex:i];
        if (i >= display.count) {
            lbl.text = (i == 0) ? @"暂无识别记录" : @"";
            lbl.textColor = t.textMuted;
            lbl.font = [t bodyFont:11.5 bold:NO];
            continue;
        }
        NSDictionary *entry = [display objectAtIndex:i];
        NSString *kind = [entry objectForKey:@"kind"];
        NSString *text = [entry objectForKey:@"text"] ?: @"";
        NSString *time = [entry objectForKey:@"time"] ?: @"";
        if ([kind isEqualToString:@"result"]) {
            lbl.text = text;
            lbl.textColor = (i == 0) ? t.textPrimary : t.textSecondary;
            lbl.font = [t bodyFont:(i == 0 ? 12.5 : 12.0) bold:(i == 0)];
        } else if ([kind isEqualToString:@"error"]) {
            lbl.text = [NSString stringWithFormat:@"%@ · %@", time, text];
            lbl.textColor = t.recordingColor;
            lbl.font = [t bodyFont:11.5 bold:NO];
        } else {
            lbl.text = [NSString stringWithFormat:@"%@  %@", time, text];
            lbl.textColor = t.textMuted;
            lbl.font = [t monoFont:11.0 bold:NO];
        }
    }
}

#pragma mark - UITableViewDataSource / Delegate (展开态历史列表)

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.historyEntries.count;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSInteger idx = (NSInteger)self.historyEntries.count - 1 - indexPath.row;
    if (idx < 0 || idx >= (NSInteger)self.historyEntries.count) return 30.0;
    NSDictionary *entry = [self.historyEntries objectAtIndex:(NSUInteger)idx];
    NSString *kind = [entry objectForKey:@"kind"];
    if ([kind isEqualToString:@"result"]) {
        NSString *text = [entry objectForKey:@"text"] ?: @"";
        ADTheme *t = [ADThemeManager sharedManager].currentTheme;
        CGFloat maxW = MAX(120.0, tableView.bounds.size.width - 68.0);
        CGSize sz = [text sizeWithFont:[t bodyFont:12.5 bold:NO]
                     constrainedToSize:CGSizeMake(maxW, 42.0)
                         lineBreakMode:NSLineBreakByTruncatingTail];
        return MAX(34.0, sz.height + 14.0);
    }
    return 26.0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellId = @"ADHistoryRow";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellId];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                      reuseIdentifier:cellId];
        cell.backgroundColor = [UIColor clearColor];
        cell.contentView.backgroundColor = [UIColor clearColor];
        cell.textLabel.backgroundColor = [UIColor clearColor];
        cell.detailTextLabel.backgroundColor = [UIColor clearColor];
        cell.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    }

    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    UIView *sel = [[UIView alloc] initWithFrame:cell.bounds];
    sel.backgroundColor = t.tableCellSelectedColor;
    cell.selectedBackgroundView = sel;

    NSInteger idx = (NSInteger)self.historyEntries.count - 1 - indexPath.row;
    NSDictionary *entry = [self.historyEntries objectAtIndex:(NSUInteger)idx];
    NSString *kind = [entry objectForKey:@"kind"];
    NSString *text = [entry objectForKey:@"text"] ?: @"";
    NSString *time = [entry objectForKey:@"time"] ?: @"";
    NSString *meta = [entry objectForKey:@"meta"];

    if ([kind isEqualToString:@"result"]) {
        cell.textLabel.text = text;
        cell.textLabel.numberOfLines = 2;
        cell.textLabel.font = [t bodyFont:12.5 bold:NO];
        cell.textLabel.textColor = t.textPrimary;
        cell.detailTextLabel.text = meta.length ? meta : time;
        cell.detailTextLabel.font = [t monoFont:10.0 bold:NO];
        cell.detailTextLabel.textColor = t.textMuted;
    } else if ([kind isEqualToString:@"error"]) {
        cell.textLabel.text = text;
        cell.textLabel.numberOfLines = 1;
        cell.textLabel.font = [t bodyFont:11.5 bold:NO];
        cell.textLabel.textColor = t.recordingColor;
        cell.detailTextLabel.text = time;
        cell.detailTextLabel.font = [t monoFont:10.0 bold:NO];
        cell.detailTextLabel.textColor = t.textMuted;
    } else {
        cell.textLabel.text = text;
        cell.textLabel.numberOfLines = 1;
        cell.textLabel.font = [t monoFont:11.0 bold:NO];
        cell.textLabel.textColor = t.textMuted;
        cell.detailTextLabel.text = time;
        cell.detailTextLabel.font = [t monoFont:9.5 bold:NO];
        cell.detailTextLabel.textColor = t.textMuted;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSInteger idx = (NSInteger)self.historyEntries.count - 1 - indexPath.row;
    if (idx < 0 || idx >= (NSInteger)self.historyEntries.count) return;
    NSDictionary *entry = [self.historyEntries objectAtIndex:(NSUInteger)idx];
    NSString *text = [entry objectForKey:@"text"];
    if (text.length == 0) return;
    [UIPasteboard generalPasteboard].string = text;
    [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:!self.recording];
    [self flashCopyCaption];
    [self resetDimTimer];
}

#pragma mark - 暗屏防误触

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
    if (!self.alwaysOn || !self.dimWhenIdle || self.recording || self.pickerPresented) {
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
    if (!self.alwaysOn || !self.dimWhenIdle || self.recording || self.pickerPresented) return;
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    self.dimOverlay.frame = self.view.bounds;
    [self.view bringSubviewToFront:self.dimOverlay];
    self.dimOverlay.hidden = NO;
    [UIView animateWithDuration:0.25 animations:^{
        self.dimOverlay.alpha = 1.0;
    }];
}

#pragma mark - 设置

- (void)applySettings {
    NSDictionary *prefs = ADLoadPrefs();
    self.triggerMode = ADSanitizeTriggerMode([[prefs objectForKey:ADKeyTriggerMode] integerValue]);

    BOOL alwaysOn = [[prefs objectForKey:ADKeyScreenAlwaysOn] boolValue];
    BOOL dimWhenIdle = [[prefs objectForKey:ADKeyDimWhenIdle] boolValue];
    self.alwaysOn = alwaysOn;
    self.dimWhenIdle = dimWhenIdle;
    [UIApplication sharedApplication].idleTimerDisabled = alwaysOn;

    [[ADFeedbackManager sharedManager] reloadPrefs];

    self.recorder.gainDb = ADSanitizeMicGainDb([[prefs objectForKey:ADKeyMicGainDb] integerValue]);
    self.recorder.sessionMode = ADSanitizeAudioSessionMode(
        [[prefs objectForKey:ADKeyAudioSessionMode] integerValue]);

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

- (void)onExit:(id)sender {
    [self appendEntryKind:@"sys" text:@"退出" meta:nil];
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
    } else if ([name isEqualToString:ADNotifySettingsChanged]) {
        [self applySettings];
    }
}

#pragma mark - Home 事件

- (void)handlePTTStart {
    UIApplicationState appState = [UIApplication sharedApplication].applicationState;
    if (appState != UIApplicationStateActive) return;
    if (self.triggerMode != ADTriggerModeHold) return;
    if (self.recording || self.pendingStart) return;
    self.homeRecording = YES;
    self.touchRecording = NO;
    [self.cancelHUD hideAnimated:NO];
    [self startRecordingFrom:@"Home"];
}

- (void)handlePTTStop {
    if (!self.homeRecording) return;
    self.homeRecording = NO;
    [self stopRecordingFrom:@"Home"];
}

- (void)handleToggleFlip {
    UIApplicationState appState = [UIApplication sharedApplication].applicationState;
    if (self.triggerMode != ADTriggerModeToggle) return;
    if (self.recording || self.pendingStart) {
        [self stopRecordingFrom:@"Toggle"];
    } else {
        if (appState != UIApplicationStateActive) return;
        self.touchRecording = NO;
        [self.cancelHUD hideAnimated:NO];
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

- (void)onLinkBadgeDown:(id)sender {
    self.linkBadge.alpha = 0.62;
}

- (void)onLinkBadgeUp:(id)sender {
    self.linkBadge.alpha = 1.0;
}

- (void)onReconnect:(id)sender {
    [self resetDimTimer];
    [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:!self.recording];
    [self requestReconnect];
}

- (void)requestReconnect {
    [self applySettings];
    [self.net reconnectNow];
    [self showShortToast:@"正在重连…"];
    [self appendEntryKind:@"sys" text:@"手动重连" meta:nil];
}

- (NSDictionary *)connectionStatusSnapshot {
    return @{
        @"state": @(self.netState),
        @"detail": self.netDetail ?: @"",
        @"host": self.net.host ?: ADSanitizeHost([ADLoadPrefs() objectForKey:ADKeyPCHost]),
        @"port": @(self.net.port > 0 ? self.net.port : ADSanitizePort([[ADLoadPrefs() objectForKey:ADKeyPCPort] integerValue])),
        @"rttMs": @(self.netRttMs),
        @"handshaked": @(self.handshaked),
    };
}

- (void)netClient:(ADNetClient *)client didChangeState:(ADNetState)state detail:(NSString *)detail {
    self.netState = state;
    self.netDetail = detail;
    if (state != ADNetStateConnected) {
        self.handshaked = NO;
        self.netRttMs = -1.0;
        [self stopAllKeyRepeats];
    }
    if (state == ADNetStateConnected) {
        [self appendEntryKind:@"sys" text:@"已连接 PC" meta:nil];
    } else if (state == ADNetStateStopped) {
        if ([detail isEqualToString:@"wifi_off"]) {
            [self appendEntryKind:@"sys" text:@"Wi-Fi 未连接，已暂停" meta:nil];
        } else {
            [self appendEntryKind:@"sys"
                             text:[NSString stringWithFormat:@"重连 %@ 次失败，已停止", detail.length ? detail : @""]
                             meta:nil];
        }
    } else if (state == ADNetStateOffline) {
        [self appendEntryKind:@"sys" text:@"离线，自动重连中" meta:nil];
    }
    [self updateStatus];
}

- (void)netClient:(ADNetClient *)client didHandshake:(NSDictionary *)ack {
    self.handshaked = YES;
    NSString *session = [ack objectForKey:@"session"];
    if ([session isKindOfClass:[NSString class]] && session.length > 0) {
        ADTrace("handshake session=%s", [session UTF8String]);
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
        [self appendEntryKind:@"error" text:@"连接中断，本句未完成" meta:nil];
        [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:!self.recording];
        [self updateStatus];
    }
}

- (void)netClient:(ADNetClient *)client didReceiveResult:(NSDictionary *)result {
    NSString *action = [result objectForKey:@"action"];
    if ([action isKindOfClass:[NSString class]] && [action isEqualToString:@"image"]) {
        [self handleImageActionResult:result];
        return;
    }

    BOOL ok = [[result objectForKey:@"ok"] boolValue];
    NSString *text = [result objectForKey:@"text"];
    NSString *err = [result objectForKey:@"err"];
    NSNumber *ms = [result objectForKey:@"ms"];

    // Suppress the synthetic "音频为空，未提交识别" error returned after an
    // intentional slide-up cancel resets the PC session back to idle.
    if (!ok && [NSDate timeIntervalSinceReferenceDate] < self.ignoreEmptyCancelResultUntil &&
        [err isKindOfClass:[NSString class]] &&
        [err rangeOfString:@"音频为空"].location != NSNotFound) {
        self.ignoreEmptyCancelResultUntil = 0;
        return;
    }

    if (ok && [text isKindOfClass:[NSString class]] && text.length > 0) {
        self.lastResultText = text;
        self.lastErrorText = nil;
        self.utteranceState = ADUtteranceOK;
        NSString *meta = ms ? [NSString stringWithFormat:@"%@ms", ms] : nil;
        [self appendEntryKind:@"result" text:text meta:meta];
    } else {
        NSString *reason = [err isKindOfClass:[NSString class]] && err.length ? err : @"未知错误";
        self.lastErrorText = reason;
        self.utteranceState = ADUtteranceFailed;
        [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:!self.recording];
        [self appendEntryKind:@"error" text:[NSString stringWithFormat:@"失败: %@", reason] meta:nil];
    }
    [self updateStatus];
}

#pragma mark - 录音

- (void)beginRecorderNowFrom:(NSString *)source {
    self.pendingStart = NO;
    UIApplicationState appState = [UIApplication sharedApplication].applicationState;
    if (appState != UIApplicationStateActive || self.recording || self.recorder.recording) {
        self.homeRecording = NO;
        self.touchRecording = NO;
        [self.cancelHUD hideAnimated:YES];
        return;
    }
    if ([self.recorder start]) {
        self.recording = YES;
        self.touchCancelArmed = NO;
        self.utteranceState = ADUtteranceRecording;
        self.lastErrorText = nil;
        self.pttButton.recordingActive = YES;
        [self hideDimOverlay];
        [self stopDimTimer];
        [self startUITimer];
        [self setPTTVisualState:ADPTTVisualRecording];
        if (self.netState == ADNetStateConnected && self.handshaked) {
            [self.net sendAudioStart];
            self.audioSessionOpen = YES;
        } else {
            self.audioSessionOpen = NO;
        }
        [self updateStatus];
    } else {
        self.homeRecording = NO;
        self.touchRecording = NO;
        [self.cancelHUD hideAnimated:YES];
    }
}

- (void)startRecordingFrom:(NSString *)source {
    UIApplicationState appState = [UIApplication sharedApplication].applicationState;
    if (appState != UIApplicationStateActive) {
        self.homeRecording = NO;
        self.touchRecording = NO;
        return;
    }
    if (self.recording || self.pendingStart || self.recorder.recording) return;
    self.lastBytes = 0;
    self.lastDuration = 0;

    ADFeedbackManager *fb = [ADFeedbackManager sharedManager];
    [fb playRecordStartFeedback];

    NSUInteger token = ++self.startToken;
    if ([fb shouldDelayCaptureForStartSound]) {
        self.pendingStart = YES;
        self.utteranceState = ADUtteranceRecording;
        self.pttButton.recordingActive = YES;
        [self setPTTVisualState:ADPTTVisualRecording];
        [self updateStatus];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(65 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
                           if (token != self.startToken || !self.pendingStart) return;
                           [self beginRecorderNowFrom:source];
                       });
    } else {
        [self beginRecorderNowFrom:source];
    }
}

- (void)stopRecordingFrom:(NSString *)source {
    [self.cancelHUD hideAnimated:YES];
    self.pttButton.cancelProgress = 0.0;
    if (self.pendingStart && !self.recording) {
        self.startToken++;
        self.pendingStart = NO;
        self.homeRecording = NO;
        self.touchRecording = NO;
        self.touchCancelArmed = NO;
        self.pttButton.recordingActive = NO;
        self.utteranceState = ADUtteranceIdle;
        [self setPTTVisualState:ADPTTVisualIdle];
        [self updateStatus];
        return;
    }
    [self endRecordingWithReason:source ?: @"Stop"];
}

- (void)cancelRecording {
    self.startToken++;
    self.pendingStart = NO;
    self.pttButton.cancelProgress = 0.0;
    self.pttButton.recordingActive = NO;
    self.pttButton.audioLevel = 0.0f;
    [self.cancelHUD playCancelDismissAnimation];

    if (!self.recording) {
        self.touchRecording = NO;
        self.touchCancelArmed = NO;
        self.homeRecording = NO;
        self.utteranceState = ADUtteranceIdle;
        [self setPTTVisualState:ADPTTVisualIdle];
        [self updateStatus];
        return;
    }
    if (self.endingRecording) return;
    self.endingRecording = YES;
    BOOL wasOpen = self.audioSessionOpen;
    self.audioSessionOpen = NO;
    if (self.recorder.recording) {
        [self.recorder stop];
    }
    [self.recorder discard];
    self.recording = NO;
    self.touchRecording = NO;
    self.touchCancelArmed = NO;
    self.homeRecording = NO;
    self.lastBytes = 0;
    self.lastDuration = 0;
    self.utteranceState = ADUtteranceIdle;
    [self stopUITimer];
    [self setPTTVisualState:ADPTTVisualIdle];
    if (wasOpen) {
        // Send AUDIO_START (clears server PCM buffer) immediately followed by
        // AUDIO_STOP (resets server & desktop floating overlay cleanly to idle).
        self.ignoreEmptyCancelResultUntil = [NSDate timeIntervalSinceReferenceDate] + 2.5;
        [self.net sendAudioStart];
        [self.net sendAudioStop];
    }
    self.endingRecording = NO;
    [[ADFeedbackManager sharedManager] playCancelConfirmFeedback];
    [self showShortToast:@"已取消发送"];
    [self appendEntryKind:@"sys" text:@"已上滑取消" meta:nil];
    [self resetDimTimer];
    [self updateStatus];
}

- (void)endRecordingWithReason:(NSString *)reason {
    if (self.endingRecording) return;
    self.endingRecording = YES;
    BOOL wasOpen = self.audioSessionOpen;
    BOOL wasRecording = self.recording || self.recorder.recording;
    if (self.recorder.recording) {
        [self.recorder stop];
    }
    self.recording = NO;
    self.pendingStart = NO;
    self.touchRecording = NO;
    self.touchCancelArmed = NO;
    self.homeRecording = NO;
    self.pttButton.recordingActive = NO;
    self.pttButton.cancelProgress = 0.0;
    self.pttButton.audioLevel = 0.0f;
    [self.cancelHUD hideAnimated:YES];
    [self stopUITimer];
    [self setPTTVisualState:ADPTTVisualIdle];
    if (self.audioSessionOpen) {
        self.audioSessionOpen = NO;
        [self.net sendAudioStop];
        ADTrace("AUDIO_STOP reason=%s", reason ? [reason UTF8String] : "?");
    }
    if (wasRecording && ![reason isEqualToString:@"Failed"]) {
        [[ADFeedbackManager sharedManager] playRecordStopFeedback];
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

- (void)setPTTVisualState:(ADPTTVisualState)state {
    self.pttButton.visualState = state;
    if (state == ADPTTVisualRecording) {
        self.pttButton.mainText = self.homeRecording ? @"录音中" : @"松开发送";
        self.pttButton.subText = self.homeRecording ? @"松开 Home 发送" : nil;
    } else if (state == ADPTTVisualCancelArmed) {
        self.pttButton.mainText = @"松手取消";
        self.pttButton.subText = nil;
    } else {
        self.pttButton.mainText = @"按住说话";
        self.pttButton.subText = nil;
    }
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
    [self.recorder discard];
    self.recording = NO;
    [self setPTTVisualState:ADPTTVisualIdle];
    [self endRecordingWithReason:@"Recorder"];
    [self updateStatus];
}

- (void)recorderDidStreamPCM:(NSData *)pcm {
    if (self.netState == ADNetStateConnected && self.handshaked && self.audioSessionOpen) {
        [self.net sendPCM:pcm];
    }
}

- (void)recorderDidUpdateLevel:(float)level elapsed:(NSTimeInterval)elapsed {
    [self recorderDidUpdateRMS:level clipped:NO elapsed:elapsed];
}

- (void)recorderDidUpdateRMS:(float)rms clipped:(BOOL)clipped elapsed:(NSTimeInterval)elapsed {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (clipped) self.clipFlashUntil = now + 0.9;
    float scaled = MAX(0.0f, MIN(1.0f, rms * 3.6f));
    self.meterView.active = YES;
    self.meterView.level = scaled;
    self.meterView.peakWarning = (now < self.clipFlashUntil) || (rms > 0.60f);
    self.pttButton.audioLevel = scaled;
}

- (void)recorderDidFail:(ADRecorder *)recorder message:(NSString *)message {
    self.recording = NO;
    self.pendingStart = NO;
    self.lastErrorText = message;
    self.utteranceState = ADUtteranceFailed;
    [self stopUITimer];
    [self.cancelHUD hideAnimated:YES];
    self.pttButton.recordingActive = NO;
    [self setPTTVisualState:ADPTTVisualIdle];
    [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:YES];
    [self appendEntryKind:@"error"
                     text:[NSString stringWithFormat:@"录音失败: %@", message ?: @"未知"]
                     meta:nil];
    self.homeRecording = NO;
    self.touchRecording = NO;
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
    [self stopAllKeyRepeats];
    if (self.recording || self.pendingStart) {
        self.startToken++;
        self.pendingStart = NO;
        [self appendEntryKind:@"sys" text:@"退至后台，已停止录音" meta:nil];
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
        if (self.recording || self.pendingStart) {
            self.startToken++;
            self.pendingStart = NO;
            self.interruptedRecording = YES;
            [self appendEntryKind:@"sys" text:@"录音被系统中断" meta:nil];
            [self endRecordingWithReason:@"Interruption"];
        }
    } else if (type == AVAudioSessionInterruptionTypeEnded) {
        BOOL wasInterrupted = self.interruptedRecording;
        self.interruptedRecording = NO;
        if (wasInterrupted && !self.recording) {
            [self appendEntryKind:@"sys" text:@"中断结束，请手动重试" meta:nil];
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
        if (self.recording || self.pendingStart) {
            [self appendEntryKind:@"sys" text:@"音频设备断开" meta:nil];
            [self endRecordingWithReason:@"RouteChange"];
        }
    } else if ((reason == AVAudioSessionRouteChangeReasonNoSuitableRouteForCategory || reason == 8) &&
               self.recording) {
        [self endRecordingWithReason:@"RouteChange"];
    }
}

#pragma mark - 状态刷新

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
    if ([self.recorder checkWatchdog]) return;
    [self updateStatus];
}

- (NSString *)compactModeBadge {
    switch (self.triggerMode) {
        case ADTriggerModeHold:   return @"Home长按";
        case ADTriggerModeToggle: return @"Home短按";
        case ADTriggerModeTouch:  return @"仅触屏";
    }
    return @"Home长按";
}

- (void)updateStatus {
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    BOOL isLCD = (t.layoutStyle == ADThemeLayoutTapeDeck);
    UIColor *idleTitleCol = isLCD ? t.lcdTextColor : t.textPrimary;
    UIColor *mutedMetaCol = isLCD ? t.lcdMutedColor : t.textMuted;
    UIColor *secMetaCol = isLCD ? t.lcdTextColor : t.textSecondary;

    if (self.recording || self.pendingStart) {
        self.statusLabel.text = self.pendingStart
            ? @"录音中…"
            : [NSString stringWithFormat:@"录音中 %.1fs", self.recorder.duration];
        self.statusLabel.textColor = t.recordingColor;
        self.statusDot.dotColor = t.recordingColor;
        self.statusDot.showGlow = YES;
        self.metaLabel.text = self.pendingStart
            ? @"正在打开麦克风…"
            : [NSString stringWithFormat:@"%.1f KB · RMS %.2f",
               self.recorder.byteCount / 1024.0, self.recorder.rmsLevel];
        self.metaLabel.textColor = t.recordingColor;
        if (isLCD) {
            self.deckDialCaption.text = self.touchCancelArmed ? @"RELEASE TO CANCEL"
                : (self.homeRecording ? @"RELEASE HOME TO SEND" : @"RECORDING · SLIDE UP");
            self.deckDialCaption.textColor = t.recordingColor;
        }
    } else {
        self.meterView.active = NO;
        self.meterView.level = 0.0f;
        self.meterView.peakWarning = NO;
        self.statusDot.showGlow = t.isDark || isLCD;

        NSString *defaultMeta = [self compactModeBadge];
        if (self.recorder.gainDb > 0) {
            defaultMeta = [NSString stringWithFormat:@"%@ · +%lddB", defaultMeta, (long)self.recorder.gainDb];
        }
        if (self.netState == ADNetStateConnected && self.netRttMs >= 0.0) {
            defaultMeta = [NSString stringWithFormat:@"%@ · %.0fms", defaultMeta, self.netRttMs];
        }

        if (isLCD) {
            self.deckSilkLabel.text = @"CH-1 · 16K";
            self.deckDialCaption.text = @"HOLD TO REC · TP-1";
            self.deckDialCaption.textColor = t.textSecondary;
        }

        switch (self.utteranceState) {
            case ADUtteranceLocalOnly:
                self.statusLabel.text = [NSString stringWithFormat:@"未发送 %.1fs", self.lastDuration];
                self.statusLabel.textColor = t.warningColor;
                self.statusDot.dotColor = t.warningColor;
                self.metaLabel.text = [NSString stringWithFormat:@"%.1f KB · 未连接 PC", self.lastBytes / 1024.0];
                self.metaLabel.textColor = t.warningColor;
                break;
            case ADUtteranceWaiting:
                self.statusLabel.text = @"识别中…";
                self.statusLabel.textColor = t.warningColor;
                self.statusDot.dotColor = t.warningColor;
                self.metaLabel.text = [NSString stringWithFormat:@"已发送 %.1fs · %.1f KB",
                                       self.lastDuration, self.lastBytes / 1024.0];
                self.metaLabel.textColor = secMetaCol;
                break;
            case ADUtteranceOK:
                self.statusLabel.text = @"已上屏";
                self.statusLabel.textColor = t.connectedColor;
                self.statusDot.dotColor = t.connectedColor;
                self.metaLabel.text = defaultMeta;
                self.metaLabel.textColor = mutedMetaCol;
                break;
            case ADUtteranceFailed:
                self.statusLabel.text = @"识别失败";
                self.statusLabel.textColor = t.recordingColor;
                self.statusDot.dotColor = t.recordingColor;
                self.metaLabel.text = self.lastErrorText.length ? self.lastErrorText : @"未知错误";
                self.metaLabel.textColor = t.recordingColor;
                break;
            case ADUtteranceInterrupted:
                self.statusLabel.text = @"已中断";
                self.statusLabel.textColor = t.warningColor;
                self.statusDot.dotColor = t.warningColor;
                self.metaLabel.text = self.lastErrorText.length ? self.lastErrorText : @"连接断开";
                self.metaLabel.textColor = t.warningColor;
                break;
            default:
                self.statusLabel.text = @"待命";
                self.statusLabel.textColor = idleTitleCol;
                self.statusDot.dotColor = (self.netState == ADNetStateConnected)
                    ? t.connectedColor : t.offlineColor;
                self.metaLabel.text = defaultMeta;
                self.metaLabel.textColor = mutedMetaCol;
                break;
        }
    }

    if (self.imageStatusText.length > 0 &&
        !self.recording && !self.pendingStart &&
        (self.imageProcessing || [NSDate timeIntervalSinceReferenceDate] < self.imageStatusUntil)) {
        self.statusLabel.text = self.imageStatusText;
        self.statusLabel.textColor = self.imageStatusColor ?: t.accentColor;
        self.statusDot.dotColor = self.imageStatusColor ?: t.accentColor;
        self.statusDot.showGlow = YES;
        if (self.imageStatusDetail.length > 0) {
            self.metaLabel.text = self.imageStatusDetail;
            self.metaLabel.textColor = self.imageStatusColor ?: t.textSecondary;
        }
    }

    if (self.toastMessage.length > 0 && [NSDate timeIntervalSinceReferenceDate] < self.toastUntil) {
        self.metaLabel.text = self.toastMessage;
        self.metaLabel.textColor = t.warningColor;
    }

    switch (self.netState) {
        case ADNetStateConnected:
            self.linkBadgeLabel.text = self.net.host ?: @"已连接";
            self.linkBadgeLabel.textColor = t.connectedColor;
            self.linkDot.dotColor = t.connectedColor;
            self.linkDot.showGlow = t.isDark || isLCD;
            self.linkBadge.backgroundColor = t.pillOkBg;
            self.linkBadge.layer.borderColor = t.pillOkBorder.CGColor;
            break;
        case ADNetStateConnecting:
            self.linkBadgeLabel.text = [self.netDetail isEqualToString:@"handshaking"] ? @"握手中…" : @"连接中…";
            self.linkBadgeLabel.textColor = t.warningColor;
            self.linkDot.dotColor = t.warningColor;
            self.linkDot.showGlow = t.isDark || isLCD;
            self.linkBadge.backgroundColor = t.pillWarnBg;
            self.linkBadge.layer.borderColor = t.pillWarnBorder.CGColor;
            break;
        case ADNetStateStopped:
            self.linkBadgeLabel.text = [self.netDetail isEqualToString:@"wifi_off"] ? @"无 Wi-Fi" : @"已暂停";
            self.linkBadgeLabel.textColor = t.warningColor;
            self.linkDot.dotColor = t.warningColor;
            self.linkDot.showGlow = NO;
            self.linkBadge.backgroundColor = t.pillWarnBg;
            self.linkBadge.layer.borderColor = t.pillWarnBorder.CGColor;
            break;
        default:
            self.linkBadgeLabel.text = @"未连接";
            self.linkBadgeLabel.textColor = t.recordingColor;
            self.linkDot.dotColor = t.recordingColor;
            self.linkDot.showGlow = NO;
            self.linkBadge.backgroundColor = t.pillOffBg;
            self.linkBadge.layer.borderColor = t.pillOffBorder.CGColor;
            break;
    }
    [self layoutStatusHeaderForTheme:t];

    BOOL ready = (self.netState == ADNetStateConnected && self.handshaked);
    CGFloat a = ready ? 1.0 : 0.68;
    self.commaButton.alpha = a;
    self.periodButton.alpha = a;
    self.backspaceButton.alpha = a;
    self.enterButton.alpha = a;
    self.upButton.alpha = a;
    self.downButton.alpha = a;
    self.leftButton.alpha = a;
    self.rightButton.alpha = a;
    self.undoButton.alpha = a;
    self.photoButton.alpha = (ready && !self.imageProcessing) ? 1.0 : 0.68;
}

#pragma mark - 快捷标点与远程按键

- (BOOL)sendRemoteKey:(NSString *)key label:(NSString *)label silentRepeat:(BOOL)silentRepeat {
    [self resetDimTimer];
    if (self.netState != ADNetStateConnected || !self.handshaked) {
        if (!silentRepeat) {
            [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:!self.recording];
            [self showShortToast:@"未连接 PC，无法发送按键"];
        }
        return NO;
    }
    if (![self.net sendKeyAction:key repeat:1]) {
        if (!silentRepeat) {
            [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:!self.recording];
            [self showShortToast:@"发送失败，请重连"];
        }
        return NO;
    }
    if (!silentRepeat) {
        ADFeedbackManager *fb = [ADFeedbackManager sharedManager];
        if ([key isEqualToString:@"comma"]) {
            [fb playCommaFeedbackAllowSound:!self.recording];
        } else if ([key isEqualToString:@"period"]) {
            [fb playPeriodFeedbackAllowSound:!self.recording];
        } else {
            [fb playFunctionKeyFeedbackAllowSound:!self.recording];
        }
        [self showShortToast:[NSString stringWithFormat:@"已发送 %@", label]];
    }
    return YES;
}

- (void)onComma:(id)sender {
    [self sendRemoteKey:@"comma" label:@"逗号，" silentRepeat:NO];
}

- (void)onPeriod:(id)sender {
    [self sendRemoteKey:@"period" label:@"句号。" silentRepeat:NO];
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
    if (![self sendRemoteKey:@"backspace" label:@"退格" silentRepeat:YES]) return;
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

- (void)onUndo:(id)sender {
    [self sendRemoteKey:@"undo" label:@"撤销" silentRepeat:NO];
}

- (NSString *)directionKeyForTag:(NSInteger)tag outLabel:(NSString **)outLabel {
    switch (tag) {
        case 1: if (outLabel) *outLabel = @"↑"; return @"up";
        case 2: if (outLabel) *outLabel = @"↓"; return @"down";
        case 3: if (outLabel) *outLabel = @"←"; return @"left";
        case 4: if (outLabel) *outLabel = @"→"; return @"right";
        default: return nil;
    }
}

- (void)onDirectionDown:(UIButton *)sender {
    [self stopDirectionRepeat];
    NSString *label = nil;
    NSString *key = [self directionKeyForTag:sender.tag outLabel:&label];
    if (key.length == 0) return;
    if (![self sendRemoteKey:key label:label silentRepeat:NO]) {
        return;
    }
    self.dirRepeatKey = key;
    self.dirRepeatLabel = label;
    self.dirRepeatTimer =
        [NSTimer scheduledTimerWithTimeInterval:0.35
                                         target:self
                                       selector:@selector(onDirectionHoldTimer:)
                                       userInfo:nil
                                        repeats:NO];
}

- (void)onDirectionHoldTimer:(NSTimer *)timer {
    self.dirRepeatTimer = nil;
    if (self.dirRepeatKey.length == 0) return;
    if (![self sendRemoteKey:self.dirRepeatKey label:self.dirRepeatLabel silentRepeat:NO]) {
        [self stopDirectionRepeat];
        return;
    }
    self.dirRepeatTimer =
        [NSTimer scheduledTimerWithTimeInterval:0.10
                                         target:self
                                       selector:@selector(onDirectionRepeatTick:)
                                       userInfo:nil
                                        repeats:YES];
}

- (void)onDirectionRepeatTick:(NSTimer *)timer {
    if (self.dirRepeatKey.length == 0 ||
        ![self sendRemoteKey:self.dirRepeatKey label:self.dirRepeatLabel silentRepeat:NO]) {
        [self stopDirectionRepeat];
    }
}

- (void)onDirectionUp:(id)sender {
    [self stopDirectionRepeat];
}

- (void)stopDirectionRepeat {
    if (self.dirRepeatTimer != nil) {
        [self.dirRepeatTimer invalidate];
        self.dirRepeatTimer = nil;
    }
    self.dirRepeatKey = nil;
    self.dirRepeatLabel = nil;
}

- (void)stopAllKeyRepeats {
    [self stopBackspaceRepeat];
    [self stopDirectionRepeat];
}

#pragma mark - 拍照 / 相册传图 (0x0E IMAGE_ACTION)

- (void)setImageStatusText:(NSString *)text
                    detail:(NSString *)detail
                     color:(UIColor *)color
                  duration:(NSTimeInterval)duration
                processing:(BOOL)processing {
    NSUInteger token = ++self.imageStatusToken;
    self.imageProcessing = processing;
    self.imageStatusText = text;
    self.imageStatusDetail = detail;
    self.imageStatusColor = color;
    self.imageStatusUntil = processing ? 0.0 : ([NSDate timeIntervalSinceReferenceDate] + duration);
    [self updateStatus];

    if (!processing && duration > 0.0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((duration + 0.05) * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
                           if (token != self.imageStatusToken) return;
                           self.imageStatusText = nil;
                           self.imageStatusDetail = nil;
                           self.imageStatusColor = nil;
                           self.imageStatusUntil = 0.0;
                           [self updateStatus];
                       });
    }
}

- (void)onPhotoButton:(id)sender {
    [self resetDimTimer];
    [self stopAllKeyRepeats];
    if (self.recording || self.pendingStart || self.imageProcessing) return;
    if (self.netState != ADNetStateConnected || !self.handshaked) {
        [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:YES];
        [self showShortToast:@"未连接 PC"];
        return;
    }
    [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
    [self presentPhotoSourceSheet];
}

- (void)presentPhotoSourceSheet {
    UIActionSheet *sheet = [[UIActionSheet alloc] initWithTitle:@"发送图片到电脑"
                                                       delegate:self
                                              cancelButtonTitle:nil
                                         destructiveButtonTitle:nil
                                              otherButtonTitles:nil];
    if ([UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) {
        [sheet addButtonWithTitle:@"拍照发送"];
    }
    [sheet addButtonWithTitle:@"从相册选择"];
    sheet.cancelButtonIndex = [sheet addButtonWithTitle:@"取消"];
    [sheet showInView:self.view];
}

- (void)actionSheet:(UIActionSheet *)actionSheet clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex == actionSheet.cancelButtonIndex || buttonIndex < 0) return;
    NSString *title = [actionSheet buttonTitleAtIndex:buttonIndex];
    UIImagePickerControllerSourceType src = UIImagePickerControllerSourceTypePhotoLibrary;
    if ([title isEqualToString:@"拍照发送"]) {
        if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) return;
        src = UIImagePickerControllerSourceTypeCamera;
    } else if ([title isEqualToString:@"从相册选择"]) {
        if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypePhotoLibrary]) return;
        src = UIImagePickerControllerSourceTypePhotoLibrary;
    } else {
        return;
    }

    self.pickerPresented = YES;
    [self stopDimTimer];
    [self hideDimOverlay];

    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.delegate = self;
    picker.sourceType = src;
    picker.allowsEditing = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    self.pickerPresented = NO;
    [picker dismissViewControllerAnimated:YES completion:^{
        [self resetDimTimer];
    }];
}

- (void)imagePickerController:(UIImagePickerController *)picker
didFinishPickingMediaWithInfo:(NSDictionary *)info {
    UIImage *picked = [info objectForKey:UIImagePickerControllerOriginalImage];
    BOOL fromCamera = (picker.sourceType == UIImagePickerControllerSourceTypeCamera);
    self.pickerPresented = NO;

    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    [self setImageStatusText:@"处理图片中…"
                      detail:@"正在压缩与修正方向…"
                       color:t.warningColor
                    duration:0.0
                  processing:YES];

    [picker dismissViewControllerAnimated:YES completion:^{
        [self resetDimTimer];
    }];

    if (picked == nil) {
        [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:YES];
        [self setImageStatusText:@"图片读取失败"
                          detail:@"未获取到有效图片"
                           color:t.recordingColor
                        duration:2.5
                      processing:NO];
        return;
    }

    NSUInteger reqToken = self.imageStatusToken;
    NSString *filename = fromCamera ? @"camera.jpg" : @"photo.jpg";
    dispatch_async(self.imageQueue, ^{
        NSData *jpegData = nil;
        @autoreleasepool {
            CGSize srcSize = picked.size;
            CGFloat maxSide = MAX(srcSize.width, srcSize.height);
            CGSize targetSize = srcSize;
            const CGFloat kMaxLongEdge = 1600.0;
            if (maxSide > kMaxLongEdge && maxSide > 0.0) {
                CGFloat scale = kMaxLongEdge / maxSide;
                targetSize = CGSizeMake(MAX(1.0, floorf(srcSize.width * scale)),
                                        MAX(1.0, floorf(srcSize.height * scale)));
            }
            if (targetSize.width < 1.0 || targetSize.height < 1.0) {
                targetSize = CGSizeMake(1.0, 1.0);
            }

            // Opaque 1x context draws with imageOrientation applied, fixing EXIF rotation
            // and bounding peak bitmap RAM on iPhone 4s (512MB).
            UIGraphicsBeginImageContextWithOptions(targetSize, YES, 1.0);
            [picked drawInRect:CGRectMake(0.0, 0.0, targetSize.width, targetSize.height)];
            UIImage *normalized = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();

            if (normalized != nil) {
                jpegData = UIImageJPEGRepresentation(normalized, 0.82);
                if (jpegData != nil && jpegData.length > (2u * 1024u * 1024u)) {
                    @autoreleasepool {
                        NSData *reencoded = UIImageJPEGRepresentation(normalized, 0.65);
                        if (reencoded != nil && reencoded.length > 0) {
                            jpegData = reencoded;
                        }
                    }
                }
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            ADTheme *cur = [ADThemeManager sharedManager].currentTheme;
            if (reqToken != self.imageStatusToken) return;
            if (jpegData == nil || jpegData.length == 0) {
                [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:YES];
                [self appendEntryKind:@"error" text:@"[图片] 压缩编码失败" meta:nil];
                [self setImageStatusText:@"图片处理失败"
                                  detail:@"JPEG 编码失败"
                                   color:cur.recordingColor
                                duration:2.8
                              processing:NO];
                return;
            }
            if (self.netState != ADNetStateConnected || !self.handshaked) {
                [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:YES];
                [self appendEntryKind:@"error" text:@"[图片] 发送失败: 未连接 PC" meta:nil];
                [self setImageStatusText:@"未连接 PC"
                                  detail:@"连接断开，请重试"
                                   color:cur.recordingColor
                                duration:2.8
                              processing:NO];
                return;
            }
            if (![self.net sendImageData:jpegData mime:@"image/jpeg" filename:filename]) {
                [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:YES];
                [self appendEntryKind:@"error" text:@"[图片] 发送失败: 入队失败" meta:nil];
                [self setImageStatusText:@"图片发送失败"
                                  detail:@"网络队列已满或图片过大"
                                   color:cur.recordingColor
                                duration:2.8
                              processing:NO];
                return;
            }

            NSString *kbDetail = [NSString stringWithFormat:@"%.0f KB · 等待电脑响应…",
                                  jpegData.length / 1024.0];
            [self setImageStatusText:@"发送图片中…"
                              detail:kbDetail
                               color:cur.accentColor
                            duration:0.0
                          processing:YES];
            NSUInteger waitToken = self.imageStatusToken;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                               if (waitToken != self.imageStatusToken || !self.imageProcessing) return;
                               ADTheme *late = [ADThemeManager sharedManager].currentTheme;
                               [self appendEntryKind:@"error" text:@"[图片] 等待电脑确认超时" meta:nil];
                               [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:YES];
                               [self setImageStatusText:@"图片发送超时"
                                                 detail:@"电脑端未响应 0x0E"
                                                  color:late.warningColor
                                               duration:3.0
                                             processing:NO];
                           });
        });
    });
}

- (void)handleImageActionResult:(NSDictionary *)result {
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    BOOL ok = [[result objectForKey:@"ok"] boolValue];
    BOOL pasted = [[result objectForKey:@"pasted"] boolValue];
    BOOL clipboard = [[result objectForKey:@"clipboard"] boolValue];
    NSString *summary = [result objectForKey:@"text"];
    NSString *target = [result objectForKey:@"target"];
    NSString *err = [result objectForKey:@"err"];
    NSString *summaryStr = ([summary isKindOfClass:[NSString class]] && summary.length > 0) ? summary : nil;
    NSString *targetStr = ([target isKindOfClass:[NSString class]] && target.length > 0) ? target : nil;
    NSString *detailText = summaryStr ?: (targetStr ? [NSString stringWithFormat:@"目标: %@", targetStr] : nil);

    if (ok && pasted) {
        NSString *entry = detailText
            ? [NSString stringWithFormat:@"[图片] %@", (summaryStr ?: [NSString stringWithFormat:@"已粘贴 → %@", targetStr])]
            : @"[图片] 已粘贴到电脑";
        [self appendEntryKind:@"result" text:entry meta:nil];
        [[ADFeedbackManager sharedManager] playImageSuccessFeedback];
        [self setImageStatusText:@"图片已粘贴到电脑"
                          detail:(detailText ?: @"已自动粘贴")
                           color:t.connectedColor
                        duration:2.6
                      processing:NO];
    } else if (ok && !pasted && clipboard) {
        NSString *entry = summaryStr ? [NSString stringWithFormat:@"[图片] %@", summaryStr] : @"[图片] 已存入剪贴板";
        [self appendEntryKind:@"result" text:entry meta:nil];
        [[ADFeedbackManager sharedManager] playImageClipboardFeedback];
        [self setImageStatusText:@"图片已存入电脑剪贴板"
                          detail:@"当前无输入光标，可在电脑按 Ctrl+V"
                           color:t.warningColor
                        duration:3.2
                      processing:NO];
    } else {
        NSString *reason = ([err isKindOfClass:[NSString class]] && err.length > 0)
            ? err : @"电脑端处理图片失败";
        [self appendEntryKind:@"error" text:[NSString stringWithFormat:@"[图片] 失败: %@", reason] meta:nil];
        [[ADFeedbackManager sharedManager] playErrorFeedbackAllowSound:YES];
        [self setImageStatusText:@"图片发送失败"
                          detail:reason
                           color:t.recordingColor
                        duration:3.2
                      processing:NO];
    }
}

#pragma mark - ADPTTButtonTrackingDelegate (精准上滑取消状态机)

- (void)pttButtonDidBeginTouch:(ADPTTButton *)button {
    [self resetDimTimer];
    if (self.recording || self.pendingStart) {
        // Already recording (e.g. Home toggle): stop cleanly on tap.
        [self stopRecordingFrom:@"TouchStop"];
        return;
    }
    self.homeRecording = NO;
    self.touchRecording = YES;
    self.touchCancelArmed = NO;
    self.pttButton.cancelProgress = 0.0;
    [self startRecordingFrom:@"Touch"];

    if (self.touchRecording && (self.recording || self.pendingStart)) {
        self.cancelHUD.frame = self.view.bounds;
        [self.cancelHUD showHintAboveFrame:self.pttButton.frame];
    }
}

- (void)pttButton:(ADPTTButton *)button didSlideWithVerticalDistance:(CGFloat)dy {
    if (!self.touchRecording || (!self.recording && !self.pendingStart)) return;

    BOOL nextArmed = self.touchCancelArmed;
    if (!self.touchCancelArmed && dy >= ADCancelEnterDy) {
        nextArmed = YES;
    } else if (self.touchCancelArmed && dy <= ADCancelExitDy) {
        nextArmed = NO;
    }

    CGFloat progress = (dy - ADCancelPullStartDy) / (ADCancelEnterDy - ADCancelPullStartDy);
    if (progress < 0.0) progress = 0.0;
    if (progress > 1.0) progress = 1.0;
    self.pttButton.cancelProgress = nextArmed ? 1.0 : progress;

    if (nextArmed != self.touchCancelArmed) {
        self.touchCancelArmed = nextArmed;
        if (nextArmed) {
            // Edge-triggered crisp snap + short blip ONLY when crossing the 58pt line.
            [[ADFeedbackManager sharedManager] playCancelThresholdFeedbackAllowSound:YES];
            [self setPTTVisualState:ADPTTVisualCancelArmed];
        } else {
            [self setPTTVisualState:ADPTTVisualRecording];
        }
        [self updateStatus];
    }

    [self.cancelHUD updateWithVerticalDistance:dy armed:self.touchCancelArmed];
}

- (void)pttButtonDidEndTouch:(ADPTTButton *)button withVerticalDistance:(CGFloat)dy {
    if (!self.touchRecording) return;
    if (self.touchCancelArmed || dy >= ADCancelEnterDy) {
        [self cancelRecording];
    } else {
        self.touchRecording = NO;
        self.touchCancelArmed = NO;
        [self stopRecordingFrom:@"Touch"];
    }
}

- (void)pttButtonDidCancelTouch:(ADPTTButton *)button {
    if (!self.touchRecording) return;
    if (self.touchCancelArmed) {
        [self cancelRecording];
    } else {
        self.touchRecording = NO;
        self.touchCancelArmed = NO;
        [self stopRecordingFrom:@"TouchCancel"];
    }
}

#pragma mark - 记录管理

- (void)appendEntryKind:(NSString *)kind text:(NSString *)text meta:(NSString *)meta {
    if (text.length == 0) return;
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateFormatter alloc] init];
        [formatter setDateFormat:@"HH:mm:ss"];
    });
    NSString *stamp = [formatter stringFromDate:[NSDate date]] ?: @"";
    NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                  kind ?: @"sys", @"kind",
                                  text, @"text",
                                  stamp, @"time", nil];
    if (meta.length > 0) [entry setObject:meta forKey:@"meta"];

    [self.historyEntries addObject:entry];
    while (self.historyEntries.count > AD_MAX_HISTORY) {
        [self.historyEntries removeObjectAtIndex:0];
    }
    [self refreshCollapsedRows];
    if (self.logExpanded) {
        [self.historyTable reloadData];
    }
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
