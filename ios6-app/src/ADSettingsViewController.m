//
//  ADSettingsViewController.m — complete iOS 6 themed grouped settings screen
//  with live connection banner, heterogeneous skin picker, native switches,
//  descriptive audio pickers, validated inputs, feedback test, and diagnostics.
//

#import "ADSettingsViewController.h"
#import "ADSettings.h"
#import "ADRootViewController.h"
#import "ADNetClient.h"
#import "ADFeedbackManager.h"
#import "ADThemeManager.h"
#import "ADThemedViews.h"
#import <QuartzCore/QuartzCore.h>

typedef NS_ENUM(NSInteger, ADSettingsSection) {
    ADSettingsSectionTheme = 0,
    ADSettingsSectionConnection = 1,
    ADSettingsSectionTrigger = 2,
    ADSettingsSectionInteraction = 3,
    ADSettingsSectionTweak = 4,
    ADSettingsSectionDiagnostics = 5,
    ADSettingsSectionCount = 6,
};

typedef NS_ENUM(NSInteger, ADActionSheetTag) {
    ADSheetLANServers = 1,
    ADSheetMicGain = 2,
    ADSheetAudioMode = 3,
};

typedef NS_ENUM(NSInteger, ADAlertTag) {
    ADAlertEditText = 1,
    ADAlertResetConfirm = 2,
};

typedef NS_ENUM(NSInteger, ADSwitchTag) {
    ADSwitchAlwaysOn = 201,
    ADSwitchDimIdle = 202,
    ADSwitchHaptic = 203,
    ADSwitchSound = 204,
    ADSwitchTweak = 205,
};

static NSString *const ADCellValueId = @"ADSettingsValueCell";
static NSString *const ADCellSubtitleId = @"ADSettingsSubtitleCell";
static NSString *const ADCellSwitchId = @"ADSettingsSwitchCell";
static NSString *const ADThemeCellId = @"ADThemeCell";

#pragma mark - Custom iOS 6 CoreGraphics Chrome Helpers

/// Crisp disclosure chevron tinted to match dark and light skins seamlessly.
@interface ADChevronAccessoryView : UIView
@property (nonatomic, strong) UIColor *strokeColor;
@end

@implementation ADChevronAccessoryView

- (id)initWithColor:(UIColor *)color {
    self = [super initWithFrame:CGRectMake(0, 0, 12, 16)];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        _strokeColor = color ?: [UIColor grayColor];
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSetStrokeColorWithColor(ctx, self.strokeColor.CGColor);
    CGContextSetLineWidth(ctx, 2.0);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextMoveToPoint(ctx, 3.0, 3.0);
    CGContextAddLineToPoint(ctx, 8.5, 8.0);
    CGContextAddLineToPoint(ctx, 3.0, 13.0);
    CGContextStrokePath(ctx);
}

@end

/// Draws grouped cell chrome for non-classic themes with clean outer borders
/// and soft inset inner dividers (eliminating thick double horizontal lines).
@interface ADGroupedRowBgView : UIView
@property (nonatomic, strong) UIColor *fillColor;
@property (nonatomic, strong) UIColor *borderColor;
@property (nonatomic, strong) UIColor *dividerColor;
@property (nonatomic, assign) CGFloat cornerRadius;
@property (nonatomic, assign) BOOL roundTop;
@property (nonatomic, assign) BOOL roundBottom;
@property (nonatomic, assign) BOOL accentHighlight;
@end

@implementation ADGroupedRowBgView

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.contentMode = UIViewContentModeRedraw;
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    UIRectCorner corners = 0;
    if (self.roundTop) corners |= (UIRectCornerTopLeft | UIRectCornerTopRight);
    if (self.roundBottom) corners |= (UIRectCornerBottomLeft | UIRectCornerBottomRight);

    CGRect box = CGRectMake(10.0, 0.0, self.bounds.size.width - 20.0, self.bounds.size.height);
    if (self.roundTop) {
        box.origin.y += 0.5;
        box.size.height -= 0.5;
    }
    if (self.roundBottom) {
        box.size.height -= 0.5;
    }

    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:box
                                               byRoundingCorners:corners
                                                     cornerRadii:CGSizeMake(self.cornerRadius, self.cornerRadius)];
    CGContextAddPath(ctx, path.CGPath);
    CGContextSetFillColorWithColor(ctx, (self.fillColor ?: [UIColor whiteColor]).CGColor);
    CGContextFillPath(ctx);

    UIColor *bd = self.borderColor ?: [UIColor grayColor];
    CGContextSetStrokeColorWithColor(ctx, bd.CGColor);
    CGContextSetLineWidth(ctx, 1.0);

    if (self.roundTop && self.roundBottom) {
        CGContextAddPath(ctx, path.CGPath);
        CGContextStrokePath(ctx);
    } else {
        CGFloat x0 = CGRectGetMinX(box), x1 = CGRectGetMaxX(box);
        CGFloat y0 = CGRectGetMinY(box), y1 = CGRectGetMaxY(box);
        CGFloat r = self.cornerRadius;

        CGContextBeginPath(ctx);
        if (self.roundTop) {
            CGContextMoveToPoint(ctx, x0, y1);
            CGContextAddLineToPoint(ctx, x0, y0 + r);
            CGContextAddArcToPoint(ctx, x0, y0, x0 + r, y0, r);
            CGContextAddLineToPoint(ctx, x1 - r, y0);
            CGContextAddArcToPoint(ctx, x1, y0, x1, y0 + r, r);
            CGContextAddLineToPoint(ctx, x1, y1);
        } else if (self.roundBottom) {
            CGContextMoveToPoint(ctx, x0, y0);
            CGContextAddLineToPoint(ctx, x0, y1 - r);
            CGContextAddArcToPoint(ctx, x0, y1, x0 + r, y1, r);
            CGContextAddLineToPoint(ctx, x1 - r, y1);
            CGContextAddArcToPoint(ctx, x1, y1, x1, y1 - r, r);
            CGContextAddLineToPoint(ctx, x1, y0);
        } else {
            CGContextMoveToPoint(ctx, x0, y0);
            CGContextAddLineToPoint(ctx, x0, y1);
            CGContextMoveToPoint(ctx, x1, y0);
            CGContextAddLineToPoint(ctx, x1, y1);
        }
        CGContextStrokePath(ctx);

        if (!self.roundBottom && self.dividerColor != nil) {
            CGContextSetFillColorWithColor(ctx, self.dividerColor.CGColor);
            CGContextFillRect(ctx, CGRectMake(x0 + 12.0, y1 - 1.0, (x1 - x0) - 24.0, 1.0));
        }
    }

    // Subtle left accent bar clipped cleanly inside active skin row's corners.
    if (self.accentHighlight) {
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, path.CGPath);
        CGContextClip(ctx);
        CGContextSetFillColorWithColor(ctx, bd.CGColor);
        CGContextFillRect(ctx, CGRectMake(CGRectGetMinX(box), CGRectGetMinY(box), 3.5, box.size.height));
        CGContextRestoreGState(ctx);
    }
}

@end

/// Keeps labels symmetrically padded inside custom grouped card borders
/// (`x = 10..w-10`) on iOS 6 across all 4 skins.
@interface ADSettingsCell : UITableViewCell
@property (nonatomic, assign) BOOL padSubtitleStyle;
@end

@implementation ADSettingsCell

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat pad = 10.0;
    CGFloat contentW = self.contentView.bounds.size.width;
    CGFloat maxRight = contentW - pad;

    if (self.textLabel != nil && self.textLabel.frame.origin.x < 18.0) {
        CGRect tf = self.textLabel.frame;
        tf.origin.x += pad;
        if (self.padSubtitleStyle || self.accessoryView != nil) {
            if (CGRectGetMaxX(tf) > maxRight) {
                tf.size.width = MAX(20.0, maxRight - tf.origin.x);
            }
        } else if (self.detailTextLabel != nil && self.detailTextLabel.text.length > 0) {
            CGFloat detailLimit = self.detailTextLabel.frame.origin.x - pad - 8.0;
            if (CGRectGetMaxX(tf) > detailLimit) {
                tf.size.width = MAX(20.0, detailLimit - tf.origin.x);
            }
        } else if (CGRectGetMaxX(tf) > maxRight) {
            tf.size.width = MAX(20.0, maxRight - tf.origin.x);
        }
        self.textLabel.frame = tf;
    }

    if (self.detailTextLabel != nil) {
        CGRect df = self.detailTextLabel.frame;
        if (self.padSubtitleStyle) {
            if (df.origin.x < 18.0) {
                df.origin.x += pad;
                if (CGRectGetMaxX(df) > maxRight) {
                    df.size.width = MAX(20.0, maxRight - df.origin.x);
                }
                self.detailTextLabel.frame = df;
            }
        } else if (self.accessoryView == nil && CGRectGetMaxX(df) > maxRight) {
            df.origin.x -= (CGRectGetMaxX(df) - maxRight);
            self.detailTextLabel.frame = df;
        }
    }

    if (self.accessoryView != nil && CGRectGetMaxX(self.accessoryView.frame) > self.bounds.size.width - 14.0) {
        CGRect af = self.accessoryView.frame;
        af.origin.x -= 8.0;
        self.accessoryView.frame = af;
    }
}

@end

#pragma mark - ADSettingsViewController

@interface ADSettingsViewController () <UITextFieldDelegate, UIAlertViewDelegate, UIActionSheetDelegate>
@property (nonatomic, strong) NSMutableDictionary *prefs;
@property (nonatomic, copy) NSString *editingKey;
@property (nonatomic, strong) NSArray *discoveredServers;
@property (nonatomic, assign) BOOL scanning;
@property (nonatomic, copy) NSString *lastBgThemeId;
@property (nonatomic, assign) CGSize lastBgSize;
@property (nonatomic, strong) NSTimer *statusRefreshTimer;
@property (nonatomic, assign) NSTimeInterval deviceIdFlashUntil;
@property (nonatomic, assign) NSTimeInterval diagFlashUntil;
@property (nonatomic, assign) NSTimeInterval feedbackTestFlashUntil;

// Live connection status header card
@property (nonatomic, strong) UIView *bannerWrap;
@property (nonatomic, strong) ADThemedCardView *bannerCard;
@property (nonatomic, strong) ADStatusDotView *bannerDot;
@property (nonatomic, strong) UILabel *bannerTitle;
@property (nonatomic, strong) UILabel *bannerDetail;
@property (nonatomic, strong) UIButton *bannerReconnectBtn;
@end

@implementation ADSettingsViewController

- (id)init {
    return [self initWithStyle:UITableViewStyleGrouped];
}

- (id)initWithStyle:(UITableViewStyle)style {
    return [super initWithStyle:UITableViewStyleGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"设置";
    self.prefs = [NSMutableDictionary dictionaryWithDictionary:ADLoadPrefs()];
    self.tableView.sectionFooterHeight = UITableViewAutomaticDimension;
    [self buildStatusBanner];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onThemeDidChange:)
                                                 name:ADThemeDidChangeNotification
                                               object:nil];
    [self applyTheme];
    [self refreshStatusBanner];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.prefs = [NSMutableDictionary dictionaryWithDictionary:ADLoadPrefs()];
    [self applyTheme];
    [self refreshStatusBanner];
    [self.tableView reloadData];
    [self startStatusTimer];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopStatusTimer];
}

- (void)dealloc {
    [self stopStatusTimer];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)onThemeDidChange:(NSNotification *)note {
    [self applyTheme];
    [self refreshStatusBanner];
    [self.tableView reloadData];
}

#pragma mark - 顶部实时连接状态横幅

- (void)buildStatusBanner {
    CGFloat w = self.tableView.bounds.size.width;
    if (w < 100.0) w = [UIScreen mainScreen].bounds.size.width;

    UIView *wrap = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 66.0)];
    wrap.backgroundColor = [UIColor clearColor];

    ADThemedCardView *card = [[ADThemedCardView alloc] initWithFrame:CGRectMake(10.0, 10.0, w - 20.0, 52.0)];
    card.cardRole = ADCardRoleLog;
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [wrap addSubview:card];

    self.bannerDot = [[ADStatusDotView alloc] initWithFrame:CGRectMake(12.0, 15.0, 10.0, 10.0)];
    [card addSubview:self.bannerDot];

    self.bannerTitle = [[UILabel alloc] initWithFrame:CGRectMake(28.0, 8.0, w - 128.0, 20.0)];
    self.bannerTitle.backgroundColor = [UIColor clearColor];
    self.bannerTitle.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [card addSubview:self.bannerTitle];

    self.bannerDetail = [[UILabel alloc] initWithFrame:CGRectMake(28.0, 28.0, w - 128.0, 15.0)];
    self.bannerDetail.backgroundColor = [UIColor clearColor];
    self.bannerDetail.lineBreakMode = NSLineBreakByTruncatingTail;
    self.bannerDetail.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [card addSubview:self.bannerDetail];

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = CGRectMake(card.bounds.size.width - 70.0, 12.0, 58.0, 28.0);
    btn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    btn.layer.borderWidth = 1.0;
    [btn setTitle:@"重连" forState:UIControlStateNormal];
    [btn addTarget:self action:@selector(onBannerReconnect:)
          forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:btn];

    self.bannerWrap = wrap;
    self.bannerCard = card;
    self.bannerReconnectBtn = btn;
    self.tableView.tableHeaderView = wrap;
}

- (ADRootViewController *)rootController {
    for (UIViewController *vc in self.navigationController.viewControllers) {
        if ([vc isKindOfClass:[ADRootViewController class]]) {
            return (ADRootViewController *)vc;
        }
    }
    return nil;
}

- (void)startStatusTimer {
    if (self.statusRefreshTimer != nil) return;
    self.statusRefreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                               target:self
                                                             selector:@selector(refreshStatusBanner)
                                                             userInfo:nil
                                                              repeats:YES];
}

- (void)stopStatusTimer {
    if (self.statusRefreshTimer != nil) {
        [self.statusRefreshTimer invalidate];
        self.statusRefreshTimer = nil;
    }
}

- (void)onBannerReconnect:(id)sender {
    [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
    [self triggerRootReconnect];
    [self refreshStatusBanner];
}

- (void)refreshStatusBanner {
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    ADRootViewController *root = [self rootController];
    NSDictionary *snap = root ? [root connectionStatusSnapshot] : nil;

    NSInteger state = snap ? [[snap objectForKey:@"state"] integerValue] : ADNetStateOffline;
    NSString *detail = [snap objectForKey:@"detail"] ?: @"";
    NSString *host = [snap objectForKey:@"host"] ?: [self stringForKey:ADKeyPCHost fallback:@"192.168.1.100"];
    NSInteger port = snap ? [[snap objectForKey:@"port"] integerValue]
                          : ADSanitizePort([[self.prefs objectForKey:ADKeyPCPort] integerValue]);
    double rttMs = snap ? [[snap objectForKey:@"rttMs"] doubleValue] : -1.0;

    NSString *title = @"未连接 PC";
    UIColor *stateCol = t.recordingColor;
    switch (state) {
        case ADNetStateConnected:
            title = @"已连接 PC";
            stateCol = t.connectedColor;
            break;
        case ADNetStateConnecting:
            title = [detail isEqualToString:@"handshaking"] ? @"正在握手…" : @"正在连接…";
            stateCol = t.warningColor;
            break;
        case ADNetStateStopped:
            title = [detail isEqualToString:@"wifi_off"] ? @"Wi-Fi 未连接" : @"重连已暂停";
            stateCol = t.warningColor;
            break;
        default:
            break;
    }

    NSString *sub = [NSString stringWithFormat:@"%@:%ld", host, (long)port];
    if (state == ADNetStateConnected && rttMs >= 0.0) {
        sub = [NSString stringWithFormat:@"%@ · RTT %.0fms", sub, rttMs];
    }

    self.bannerDot.dotColor = stateCol;
    self.bannerDot.showGlow = t.isDark || state == ADNetStateConnected;
    self.bannerTitle.text = title;
    self.bannerTitle.textColor = (state == ADNetStateConnected) ? stateCol : t.textPrimary;
    self.bannerTitle.font = [t statusFont:14.0 bold:YES];
    self.bannerDetail.text = sub;
    self.bannerDetail.textColor = t.textMuted;
    self.bannerDetail.font = [t monoFont:11.0 bold:NO];

    self.bannerCard.theme = t;
    [self.bannerCard setNeedsDisplay];

    self.bannerReconnectBtn.backgroundColor = (t.layoutStyle == ADThemeLayoutClassic || t.layoutStyle == ADThemeLayoutClassicPlus)
        ? t.pillOkBg : t.keyTopColor;
    self.bannerReconnectBtn.layer.borderColor = t.accentColor.CGColor;
    self.bannerReconnectBtn.layer.cornerRadius = (t.layoutStyle == ADThemeLayoutCyberDeck) ? 2.0
                                               : (t.layoutStyle == ADThemeLayoutAuroraOrb ? 14.0 : 6.0);
    self.bannerReconnectBtn.titleLabel.font = [t bodyFont:12.0 bold:YES];
    [self.bannerReconnectBtn setTitleColor:t.accentColor forState:UIControlStateNormal];
    [self.bannerReconnectBtn setTitleColor:t.textMuted forState:UIControlStateHighlighted];
}

#pragma mark - 主题应用

- (void)applyTheme {
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    [t applyToNavigationController:self.navigationController navigationItem:self.navigationItem];

    CGSize sz = self.tableView.bounds.size;
    if (sz.width < 1.0 || sz.height < 1.0) sz = [UIScreen mainScreen].bounds.size;
    if (![self.lastBgThemeId isEqualToString:t.themeId] || !CGSizeEqualToSize(self.lastBgSize, sz)) {
        UIImage *bgImg = [t renderBackgroundImageForSize:sz];
        UIImageView *bg = [[UIImageView alloc] initWithImage:bgImg];
        bg.frame = self.tableView.bounds;
        bg.contentMode = UIViewContentModeScaleToFill;
        self.tableView.backgroundView = bg;
        self.lastBgThemeId = t.themeId;
        self.lastBgSize = sz;
    }
    self.tableView.backgroundColor = t.bgBottomColor;
    // Always use ADGroupedRowBgView across all 4 skins so iOS 6 never drops
    // the private grouped cell background when switching back to Classic.
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.separatorColor = [UIColor clearColor];
}

#pragma mark - 数据

- (NSString *)stringForKey:(NSString *)key fallback:(NSString *)fallback {
    id v = [self.prefs objectForKey:key];
    if ([v isKindOfClass:[NSString class]] && [v length] > 0) return v;
    return fallback;
}

- (BOOL)boolForKey:(NSString *)key {
    return [[self.prefs objectForKey:key] boolValue];
}

- (void)setBool:(BOOL)value forKey:(NSString *)key {
    [self.prefs setObject:@(value) forKey:key];
    ADMergePrefs(@{ key: @(value) });
}

- (void)setObject:(id)value forKey:(NSString *)key {
    [self.prefs setObject:value forKey:key];
    ADMergePrefs(@{ key: value });
}

- (NSString *)appVersionString {
    NSString *v = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (![v isKindOfClass:[NSString class]] || v.length == 0) v = @"1.0.0";
    return v;
}

- (void)showInfoAlert:(NSString *)title message:(NSString *)message {
    UIAlertView *alert = [[UIAlertView alloc] initWithTitle:title
                                                    message:message
                                                   delegate:nil
                                          cancelButtonTitle:@"知道了"
                                          otherButtonTitles:nil];
    [alert show];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return ADSettingsSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case ADSettingsSectionTheme:       return (NSInteger)[ADThemeManager sharedManager].allThemes.count;
        case ADSettingsSectionConnection:  return 4;
        case ADSettingsSectionTrigger:     return 3;
        case ADSettingsSectionInteraction: return 7;
        case ADSettingsSectionTweak:       return 1;
        case ADSettingsSectionDiagnostics: return 4;
    }
    return 0;
}

- (NSString *)headerTextForSection:(NSInteger)section {
    switch (section) {
        case ADSettingsSectionTheme:       return @"界面皮肤";
        case ADSettingsSectionConnection:  return @"连接配置";
        case ADSettingsSectionTrigger:     return @"唤起方式";
        case ADSettingsSectionInteraction: return @"交互与音频";
        case ADSettingsSectionTweak:       return @"Home 键接管";
        case ADSettingsSectionDiagnostics: return @"关于与诊断";
    }
    return nil;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    NSString *title = [self headerTextForSection:section];
    if (title == nil) return nil;
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    UIView *wrap = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 30.0)];
    wrap.backgroundColor = [UIColor clearColor];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(18.0, 9.0, tableView.bounds.size.width - 36.0, 18.0)];
    label.backgroundColor = [UIColor clearColor];
    label.text = title;
    label.font = [t statusFont:13.5 bold:YES];
    label.textColor = t.tableHeaderColor;
    if (t.layoutStyle == ADThemeLayoutClassic || t.layoutStyle == ADThemeLayoutClassicPlus) {
        label.shadowColor = [UIColor colorWithWhite:1.0 alpha:0.75];
        label.shadowOffset = CGSizeMake(0.0, 1.0);
    }
    [wrap addSubview:label];
    return wrap;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 30.0;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return nil;
}

- (NSString *)footerTextForSection:(NSInteger)section {
    switch (section) {
        case ADSettingsSectionTheme:
            return @"切换皮肤立即改变整套布局与配色，重启后自动保留。";
        case ADSettingsSectionConnection:
            return @"PC 地址需与电脑端监听一致；修改 IP 或端口后自动重连。";
        case ADSettingsSectionTrigger:
            return @"唤起方式与 Home 键插件实时共享，无需重启 App。";
        case ADSettingsSectionInteraction:
            return @"精准短脉冲震动；音效在录音前/后播放，避免串入麦克风。";
        case ADSettingsSectionTweak:
            return @"关闭后不介入 Home 键，右上角「退出」始终可用。";
        case ADSettingsSectionDiagnostics:
            return @"恢复默认会保留设备标识，避免 PC 端重复建档。";
    }
    return nil;
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    NSString *text = [self footerTextForSection:section];
    if (text == nil) return nil;
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    CGFloat width = tableView.bounds.size.width;
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, width, 10)];
    label.backgroundColor = [UIColor clearColor];
    label.textColor = t.tableFooterColor;
    label.font = [t bodyFont:11.5 bold:NO];
    label.numberOfLines = 0;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    label.text = text;
    label.textAlignment = NSTextAlignmentCenter;
    return label;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    NSString *text = [self footerTextForSection:section];
    if (text == nil) return 0.0;
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    CGFloat width = tableView.bounds.size.width - 28.0;
    CGSize size = [text sizeWithFont:[t bodyFont:11.5 bold:NO]
                   constrainedToSize:CGSizeMake(width, CGFLOAT_MAX)
                       lineBreakMode:NSLineBreakByWordWrapping];
    return size.height + 14.0;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == ADSettingsSectionTheme) return 62.0;
    if (indexPath.section == ADSettingsSectionTrigger) return 52.0;
    if (indexPath.section == ADSettingsSectionInteraction && indexPath.row == 1) return 48.0;
    if (indexPath.section == ADSettingsSectionTweak) return 50.0;
    return 44.0;
}

- (void)applyCellChrome:(UITableViewCell *)cell
              tableView:(UITableView *)tableView
              indexPath:(NSIndexPath *)indexPath
                  theme:(ADTheme *)t
        accentHighlight:(BOOL)accentHighlight {
    NSInteger rows = [self tableView:tableView numberOfRowsInSection:indexPath.section];
    BOOL isFirst = (indexPath.row == 0);
    BOOL isLast = (indexPath.row == rows - 1);
    BOOL isClassic = (t.layoutStyle == ADThemeLayoutClassic || t.layoutStyle == ADThemeLayoutClassicPlus);

    // Always render explicit rounded grouped chrome via ADGroupedRowBgView on
    // iOS 6: setting cell.backgroundView = nil after assigning a custom view
    // prevents UIKit from restoring UIGroupTableViewCellBackground, which
    // makes card backgrounds vanish when switching back to Classic.
    CGFloat radius = (t.layoutStyle == ADThemeLayoutCyberDeck) ? 2.0
                   : (isClassic ? 10.0 : MIN(10.0, t.cardCornerRadius));
    BOOL showSideAccent = (!isClassic && accentHighlight);

    ADGroupedRowBgView *bg = [cell.backgroundView isKindOfClass:[ADGroupedRowBgView class]]
        ? (ADGroupedRowBgView *)cell.backgroundView
        : [[ADGroupedRowBgView alloc] initWithFrame:cell.bounds];
    bg.fillColor = isClassic ? [UIColor whiteColor] : t.cardBgColor;
    bg.borderColor = showSideAccent ? t.accentColor : t.cardBorderColor;
    bg.dividerColor = t.dividerColor;
    bg.cornerRadius = radius;
    bg.roundTop = isFirst;
    bg.roundBottom = isLast;
    bg.accentHighlight = showSideAccent;
    [bg setNeedsDisplay];
    cell.backgroundView = bg;

    ADGroupedRowBgView *sel = [cell.selectedBackgroundView isKindOfClass:[ADGroupedRowBgView class]]
        ? (ADGroupedRowBgView *)cell.selectedBackgroundView
        : [[ADGroupedRowBgView alloc] initWithFrame:cell.bounds];
    sel.fillColor = t.tableCellSelectedColor;
    sel.borderColor = isClassic ? t.cardBorderColor : t.accentColor;
    sel.dividerColor = nil;
    sel.cornerRadius = radius;
    sel.roundTop = isFirst;
    sel.roundBottom = isLast;
    sel.accentHighlight = NO;
    [sel setNeedsDisplay];
    cell.selectedBackgroundView = sel;

    cell.backgroundColor = [UIColor clearColor];
    cell.contentView.backgroundColor = [UIColor clearColor];
    cell.textLabel.backgroundColor = [UIColor clearColor];
    cell.detailTextLabel.backgroundColor = [UIColor clearColor];
}

- (UIView *)themedCheckmarkForTheme:(ADTheme *)t {
    UILabel *chk = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 22, 22)];
    chk.backgroundColor = [UIColor clearColor];
    chk.textAlignment = NSTextAlignmentRight;
    chk.text = @"✓";
    chk.font = [t statusFont:17.0 bold:YES];
    chk.textColor = t.accentColor;
    return chk;
}

- (UIView *)themedChevronForTheme:(ADTheme *)t {
    return [[ADChevronAccessoryView alloc] initWithColor:t.textMuted];
}

- (UISwitch *)makeSwitchWithTag:(ADSwitchTag)tag on:(BOOL)on enabled:(BOOL)enabled theme:(ADTheme *)t {
    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectZero];
    sw.tag = tag;
    sw.on = on;
    sw.enabled = enabled;
    sw.alpha = enabled ? 1.0 : 0.45;
    if ([sw respondsToSelector:@selector(setOnTintColor:)]) {
        sw.onTintColor = t.accentColor;
    }
    [sw addTarget:self action:@selector(onSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    return sw;
}

- (UITableViewCell *)dequeueSwitchCell:(UITableView *)tableView {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:ADCellSwitchId];
    if (cell == nil) {
        ADSettingsCell *sc = [[ADSettingsCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                   reuseIdentifier:ADCellSwitchId];
        sc.padSubtitleStyle = YES;
        sc.selectionStyle = UITableViewCellSelectionStyleNone;
        sc.textLabel.backgroundColor = [UIColor clearColor];
        sc.detailTextLabel.backgroundColor = [UIColor clearColor];
        cell = sc;
    }
    return cell;
}

- (UITableViewCell *)dequeueSubtitleCell:(UITableView *)tableView {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:ADCellSubtitleId];
    if (cell == nil) {
        ADSettingsCell *sc = [[ADSettingsCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                   reuseIdentifier:ADCellSubtitleId];
        sc.padSubtitleStyle = YES;
        sc.textLabel.backgroundColor = [UIColor clearColor];
        sc.detailTextLabel.backgroundColor = [UIColor clearColor];
        cell = sc;
    }
    return cell;
}

- (UITableViewCell *)dequeueValueCell:(UITableView *)tableView {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:ADCellValueId];
    if (cell == nil) {
        ADSettingsCell *sc = [[ADSettingsCell alloc] initWithStyle:UITableViewCellStyleValue1
                                                   reuseIdentifier:ADCellValueId];
        sc.padSubtitleStyle = NO;
        sc.textLabel.backgroundColor = [UIColor clearColor];
        sc.detailTextLabel.backgroundColor = [UIColor clearColor];
        cell = sc;
    }
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;

    if (indexPath.section == ADSettingsSectionTheme) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:ADThemeCellId];
        if (cell == nil) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:ADThemeCellId];
            cell.selectionStyle = UITableViewCellSelectionStyleBlue;

            ADThemeSwatchView *sw = [[ADThemeSwatchView alloc] initWithFrame:CGRectMake(14, 11, 68, 40)];
            sw.tag = 101;
            [cell.contentView addSubview:sw];

            UILabel *nameLbl = [[UILabel alloc] initWithFrame:CGRectMake(92, 11, 170, 20)];
            nameLbl.tag = 102;
            nameLbl.backgroundColor = [UIColor clearColor];
            [cell.contentView addSubview:nameLbl];

            UILabel *descLbl = [[UILabel alloc] initWithFrame:CGRectMake(92, 33, 170, 16)];
            descLbl.tag = 103;
            descLbl.backgroundColor = [UIColor clearColor];
            descLbl.lineBreakMode = NSLineBreakByTruncatingTail;
            [cell.contentView addSubview:descLbl];

            UILabel *chk = [[UILabel alloc] initWithFrame:CGRectMake(268, 19, 24, 24)];
            chk.tag = 104;
            chk.backgroundColor = [UIColor clearColor];
            chk.textAlignment = NSTextAlignmentRight;
            chk.text = @"✓";
            [cell.contentView addSubview:chk];
        }

        ADTheme *candidate = [[ADThemeManager sharedManager].allThemes objectAtIndex:(NSUInteger)indexPath.row];
        BOOL selected = [candidate.themeId isEqualToString:t.themeId];
        [self applyCellChrome:cell tableView:tableView indexPath:indexPath theme:t accentHighlight:selected];

        ADThemeSwatchView *sw = (ADThemeSwatchView *)[cell.contentView viewWithTag:101];
        sw.layoutStyle = candidate.layoutStyle;
        sw.colors = candidate.previewColors;
        sw.cornerRadius = (candidate.cardStyle == ADCardStyleWire) ? 2.0 : 4.0;
        sw.borderColor = selected ? t.accentColor : t.cardBorderColor;
        [sw setNeedsDisplay];

        UILabel *nameLbl = (UILabel *)[cell.contentView viewWithTag:102];
        nameLbl.text = candidate.name;
        nameLbl.font = [candidate statusFont:15.0 bold:YES];
        nameLbl.textColor = selected ? t.accentColor : t.textPrimary;

        UILabel *descLbl = (UILabel *)[cell.contentView viewWithTag:103];
        descLbl.text = candidate.summary;
        descLbl.font = [t bodyFont:11.0 bold:NO];
        descLbl.textColor = t.textMuted;

        UILabel *chk = (UILabel *)[cell.contentView viewWithTag:104];
        chk.textColor = t.accentColor;
        chk.font = [t statusFont:18.0 bold:YES];
        chk.hidden = !selected;
        CGFloat contentW = tableView.bounds.size.width - 20.0;
        chk.frame = CGRectMake(contentW - 34.0, 19.0, 22.0, 24.0);
        descLbl.frame = CGRectMake(92.0, 33.0, contentW - 128.0, 16.0);
        nameLbl.frame = CGRectMake(92.0, 11.0, contentW - 128.0, 20.0);
        return cell;
    }

    if (indexPath.section == ADSettingsSectionTrigger) {
        UITableViewCell *cell = [self dequeueSubtitleCell:tableView];
        [self applyCellChrome:cell tableView:tableView indexPath:indexPath theme:t accentHighlight:NO];
        NSInteger current = [[self.prefs objectForKey:ADKeyTriggerMode] integerValue];
        ADTriggerMode mode = (ADTriggerMode)indexPath.row;
        cell.selectionStyle = UITableViewCellSelectionStyleBlue;
        cell.textLabel.text = ADTriggerModeTitle(mode);
        cell.textLabel.font = [t bodyFont:14.5 bold:(current == (NSInteger)mode)];
        cell.textLabel.textColor = (current == (NSInteger)mode) ? t.accentColor : t.textPrimary;
        cell.detailTextLabel.text = ADTriggerModeDetail(mode);
        cell.detailTextLabel.font = [t bodyFont:11.0 bold:NO];
        cell.detailTextLabel.textColor = t.textMuted;
        cell.accessoryView = (current == (NSInteger)mode) ? [self themedCheckmarkForTheme:t] : nil;
        return cell;
    }

    if (indexPath.section == ADSettingsSectionInteraction && indexPath.row <= 3) {
        UITableViewCell *cell = [self dequeueSwitchCell:tableView];
        [self applyCellChrome:cell tableView:tableView indexPath:indexPath theme:t accentHighlight:NO];
        BOOL alwaysOn = [self boolForKey:ADKeyScreenAlwaysOn];
        NSString *title = nil;
        NSString *sub = nil;
        ADSwitchTag swTag = ADSwitchAlwaysOn;
        BOOL val = NO;
        BOOL enabled = YES;
        switch (indexPath.row) {
            case 0:
                title = @"屏幕常亮";
                swTag = ADSwitchAlwaysOn;
                val = alwaysOn;
                break;
            case 1:
                title = @"常亮暗屏防误触";
                sub = alwaysOn ? @"空闲 20 秒自动压暗防误触" : @"需先开启「屏幕常亮」";
                swTag = ADSwitchDimIdle;
                val = [self boolForKey:ADKeyDimWhenIdle];
                enabled = alwaysOn;
                break;
            case 2:
                title = @"按键震动";
                swTag = ADSwitchHaptic;
                val = [self boolForKey:ADKeyHapticOnStart];
                break;
            default:
                title = @"按键音效";
                swTag = ADSwitchSound;
                val = [self boolForKey:ADKeySoundOnStart];
                break;
        }
        cell.textLabel.text = title;
        cell.textLabel.font = [t bodyFont:14.5 bold:NO];
        cell.textLabel.textColor = enabled ? t.textPrimary : t.textMuted;
        cell.detailTextLabel.text = sub;
        cell.detailTextLabel.font = [t bodyFont:10.5 bold:NO];
        cell.detailTextLabel.textColor = t.textMuted;
        cell.accessoryView = [self makeSwitchWithTag:swTag on:val enabled:enabled theme:t];
        return cell;
    }

    if (indexPath.section == ADSettingsSectionTweak) {
        UITableViewCell *cell = [self dequeueSwitchCell:tableView];
        [self applyCellChrome:cell tableView:tableView indexPath:indexPath theme:t accentHighlight:NO];
        BOOL on = [self boolForKey:ADKeyTweakEnabled];
        cell.textLabel.text = @"Home 键接管";
        cell.textLabel.font = [t bodyFont:14.5 bold:NO];
        cell.textLabel.textColor = on ? t.textPrimary : t.textMuted;
        cell.detailTextLabel.text = on ? @"按当前唤起方式接管实体 Home 键" : @"已关闭，插件不介入 Home 键";
        cell.detailTextLabel.font = [t bodyFont:10.5 bold:NO];
        cell.detailTextLabel.textColor = t.textMuted;
        cell.accessoryView = [self makeSwitchWithTag:ADSwitchTweak on:on enabled:YES theme:t];
        return cell;
    }

    UITableViewCell *cell = [self dequeueValueCell:tableView];
    [self applyCellChrome:cell tableView:tableView indexPath:indexPath theme:t accentHighlight:NO];
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleBlue;
    cell.detailTextLabel.text = nil;
    cell.textLabel.textColor = t.textPrimary;
    cell.textLabel.font = [t bodyFont:14.5 bold:NO];
    cell.detailTextLabel.textColor = t.textSecondary;
    cell.detailTextLabel.font = [t bodyFont:13.0 bold:NO];

    switch (indexPath.section) {
        case ADSettingsSectionConnection: {
            if (indexPath.row == 0) {
                cell.textLabel.text = @"PC 地址";
                cell.detailTextLabel.text = [self stringForKey:ADKeyPCHost fallback:@"192.168.1.100"];
                cell.detailTextLabel.font = [t monoFont:12.5 bold:NO];
                cell.accessoryView = [self themedChevronForTheme:t];
            } else if (indexPath.row == 1) {
                cell.textLabel.text = @"端口";
                cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld",
                    (long)ADSanitizePort([[self.prefs objectForKey:ADKeyPCPort] integerValue])];
                cell.detailTextLabel.font = [t monoFont:12.5 bold:NO];
                cell.accessoryView = [self themedChevronForTheme:t];
            } else if (indexPath.row == 2) {
                cell.textLabel.text = @"设备名称";
                cell.detailTextLabel.text = [self stringForKey:ADKeyDeviceName fallback:@"iPhone 4s"];
                cell.accessoryView = [self themedChevronForTheme:t];
            } else {
                cell.textLabel.text = self.scanning ? @"正在扫描局域网…" : @"扫描局域网 PC";
                cell.textLabel.textColor = self.scanning ? t.textMuted : t.accentColor;
                cell.textLabel.font = [t bodyFont:14.5 bold:YES];
                if (self.scanning) {
                    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc]
                                                     initWithActivityIndicatorStyle:(t.isDark ? UIActivityIndicatorViewStyleWhite
                                                                                              : UIActivityIndicatorViewStyleGray)];
                    [spin startAnimating];
                    cell.accessoryView = spin;
                }
            }
            break;
        }
        case ADSettingsSectionInteraction: {
            if (indexPath.row == 4) {
                NSInteger gain = ADSanitizeMicGainDb([[self.prefs objectForKey:ADKeyMicGainDb] integerValue]);
                cell.textLabel.text = @"麦克风增益";
                cell.detailTextLabel.text = (gain == 0) ? @"0 dB（默认）" : [NSString stringWithFormat:@"+%ld dB", (long)gain];
                cell.detailTextLabel.font = [t monoFont:12.5 bold:NO];
                cell.accessoryView = [self themedChevronForTheme:t];
            } else if (indexPath.row == 5) {
                NSInteger mode = ADSanitizeAudioSessionMode(
                    [[self.prefs objectForKey:ADKeyAudioSessionMode] integerValue]);
                cell.textLabel.text = @"音频会话模式";
                cell.detailTextLabel.text = ADAudioSessionModeTitle(mode);
                cell.accessoryView = [self themedChevronForTheme:t];
            } else {
                BOOL flashed = ([NSDate timeIntervalSinceReferenceDate] < self.feedbackTestFlashUntil);
                cell.textLabel.text = flashed ? @"已触发试听 ✓" : @"试听震动与音效";
                cell.textLabel.textColor = flashed ? t.connectedColor : t.accentColor;
                cell.textLabel.font = [t bodyFont:14.5 bold:YES];
            }
            break;
        }
        case ADSettingsSectionDiagnostics: {
            if (indexPath.row == 0) {
                BOOL flashed = ([NSDate timeIntervalSinceReferenceDate] < self.deviceIdFlashUntil);
                cell.textLabel.text = @"设备标识";
                cell.detailTextLabel.text = flashed ? @"已复制 ✓" : ADEnsureDeviceId();
                cell.detailTextLabel.font = [t monoFont:10.5 bold:NO];
                cell.detailTextLabel.textColor = flashed ? t.connectedColor : t.textSecondary;
            } else if (indexPath.row == 1) {
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                cell.textLabel.text = @"版本 / 协议";
                cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@ · v2 16kHz/1ch", [self appVersionString]];
                cell.detailTextLabel.font = [t monoFont:11.0 bold:NO];
            } else if (indexPath.row == 2) {
                BOOL flashed = ([NSDate timeIntervalSinceReferenceDate] < self.diagFlashUntil);
                cell.textLabel.text = flashed ? @"诊断信息已复制 ✓" : @"复制诊断信息";
                cell.textLabel.textColor = flashed ? t.connectedColor : t.accentColor;
                cell.textLabel.font = [t bodyFont:14.5 bold:YES];
            } else {
                cell.textLabel.text = @"恢复默认设置";
                cell.textLabel.textColor = t.recordingColor;
                cell.textLabel.font = [t bodyFont:14.5 bold:YES];
            }
            break;
        }
    }
    return cell;
}

#pragma mark - 开关 & 行点击交互

- (void)onSwitchChanged:(UISwitch *)sw {
    BOOL nextVal = sw.on;
    switch (sw.tag) {
        case ADSwitchAlwaysOn:
            [self setBool:nextVal forKey:ADKeyScreenAlwaysOn];
            [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:1 inSection:ADSettingsSectionInteraction]]
                                  withRowAnimation:UITableViewRowAnimationNone];
            break;
        case ADSwitchDimIdle:
            [self setBool:nextVal forKey:ADKeyDimWhenIdle];
            break;
        case ADSwitchHaptic:
            [self setBool:nextVal forKey:ADKeyHapticOnStart];
            [[ADFeedbackManager sharedManager] setHapticEnabled:nextVal];
            if (nextVal) [[ADFeedbackManager sharedManager] playCommaFeedbackAllowSound:NO];
            break;
        case ADSwitchSound:
            [self setBool:nextVal forKey:ADKeySoundOnStart];
            [[ADFeedbackManager sharedManager] setSoundEnabled:nextVal];
            if (nextVal) [[ADFeedbackManager sharedManager] playCommaFeedbackAllowSound:YES];
            break;
        case ADSwitchTweak:
            [self setBool:nextVal forKey:ADKeyTweakEnabled];
            [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionTweak]
                          withRowAnimation:UITableViewRowAnimationNone];
            break;
        default:
            break;
    }
}

- (void)tableView:(UITableView *)tableView
  willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    cell.backgroundColor = [UIColor clearColor];
    cell.contentView.backgroundColor = [UIColor clearColor];
    cell.textLabel.backgroundColor = [UIColor clearColor];
    cell.detailTextLabel.backgroundColor = [UIColor clearColor];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    switch (indexPath.section) {
        case ADSettingsSectionTheme: {
            ADTheme *selected = [[ADThemeManager sharedManager].allThemes objectAtIndex:(NSUInteger)indexPath.row];
            [[ADThemeManager sharedManager] selectThemeWithId:selected.themeId];
            [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
            break;
        }
        case ADSettingsSectionConnection:
            if (indexPath.row == 0) [self editText:ADKeyPCHost title:@"PC 地址（IPv4）" keyboard:UIKeyboardTypeNumbersAndPunctuation];
            else if (indexPath.row == 1) [self editText:ADKeyPCPort title:@"端口（1–65535）" keyboard:UIKeyboardTypeNumberPad];
            else if (indexPath.row == 2) [self editText:ADKeyDeviceName title:@"设备名称" keyboard:UIKeyboardTypeDefault];
            else [self scanLAN];
            break;

        case ADSettingsSectionTrigger: {
            [self setObject:@(indexPath.row) forKey:ADKeyTriggerMode];
            [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionTrigger]
                          withRowAnimation:UITableViewRowAnimationNone];
            break;
        }

        case ADSettingsSectionInteraction:
            if (indexPath.row == 4) {
                [self presentMicGainSheet];
            } else if (indexPath.row == 5) {
                [self presentAudioModeSheet];
            } else if (indexPath.row == 6) {
                [self runFeedbackPreview];
            }
            break;

        case ADSettingsSectionDiagnostics:
            if (indexPath.row == 0) {
                [UIPasteboard generalPasteboard].string = ADEnsureDeviceId();
                [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
                self.deviceIdFlashUntil = [NSDate timeIntervalSinceReferenceDate] + 1.4;
                [self reloadDiagnosticsRow:0 afterDelay:1.45];
            } else if (indexPath.row == 2) {
                [self copyDiagnosticsSummary];
            } else if (indexPath.row == 3) {
                UIAlertView *confirm = [[UIAlertView alloc] initWithTitle:@"恢复默认设置"
                                                                  message:@"将重置地址、端口、唤起方式、音频选项及皮肤（保留本机设备标识）。"
                                                                 delegate:self
                                                        cancelButtonTitle:@"取消"
                                                        otherButtonTitles:@"恢复默认", nil];
                confirm.tag = ADAlertResetConfirm;
                [confirm show];
            }
            break;

        default:
            break;
    }
}

- (void)reloadDiagnosticsRow:(NSInteger)row afterDelay:(NSTimeInterval)delay {
    [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:row inSection:ADSettingsSectionDiagnostics]]
                          withRowAnimation:UITableViewRowAnimationNone];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       if (self.isViewLoaded && self.view.window != nil) {
                           [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:row inSection:ADSettingsSectionDiagnostics]]
                                                 withRowAnimation:UITableViewRowAnimationNone];
                       }
                   });
}

- (void)runFeedbackPreview {
    ADFeedbackManager *fb = [ADFeedbackManager sharedManager];
    if (!fb.hapticEnabled && !fb.soundEnabled) {
        [self showInfoAlert:@"反馈已关闭" message:@"请先开启「按键震动」或「按键音效」后再试听。"];
        return;
    }
    [fb playCommaFeedbackAllowSound:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(240 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
                       [[ADFeedbackManager sharedManager] playRecordStartFeedback];
                   });
    self.feedbackTestFlashUntil = [NSDate timeIntervalSinceReferenceDate] + 1.2;
    NSIndexPath *ip = [NSIndexPath indexPathForRow:6 inSection:ADSettingsSectionInteraction];
    [self.tableView reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       if (self.isViewLoaded && self.view.window != nil) {
                           [self.tableView reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
                       }
                   });
}

- (void)copyDiagnosticsSummary {
    ADRootViewController *root = [self rootController];
    NSDictionary *snap = root ? [root connectionStatusSnapshot] : nil;
    NSInteger state = snap ? [[snap objectForKey:@"state"] integerValue] : -1;
    double rttMs = snap ? [[snap objectForKey:@"rttMs"] doubleValue] : -1.0;
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;
    NSString *summary = [NSString stringWithFormat:
                         @"AgentDeck iOS6 v%@\n"
                         @"deviceId: %@\n"
                         @"deviceName: %@\n"
                         @"endpoint: %@:%ld\n"
                         @"netState: %ld (rtt=%.1fms)\n"
                         @"triggerMode: %@\n"
                         @"micGainDb: +%ld dB\n"
                         @"audioSessionMode: %@\n"
                         @"haptic: %@ | sound: %@\n"
                         @"alwaysOn: %@ | dimIdle: %@ | tweak: %@\n"
                         @"theme: %@ (%@)",
                         [self appVersionString],
                         ADEnsureDeviceId(),
                         [self stringForKey:ADKeyDeviceName fallback:@"iPhone 4s"],
                         [self stringForKey:ADKeyPCHost fallback:@"192.168.1.100"],
                         (long)ADSanitizePort([[self.prefs objectForKey:ADKeyPCPort] integerValue]),
                         (long)state, rttMs,
                         ADTriggerModeTitle(ADSanitizeTriggerMode([[self.prefs objectForKey:ADKeyTriggerMode] integerValue])),
                         (long)ADSanitizeMicGainDb([[self.prefs objectForKey:ADKeyMicGainDb] integerValue]),
                         ADAudioSessionModeTitle(ADSanitizeAudioSessionMode([[self.prefs objectForKey:ADKeyAudioSessionMode] integerValue])),
                         [self boolForKey:ADKeyHapticOnStart] ? @"on" : @"off",
                         [self boolForKey:ADKeySoundOnStart] ? @"on" : @"off",
                         [self boolForKey:ADKeyScreenAlwaysOn] ? @"on" : @"off",
                         [self boolForKey:ADKeyDimWhenIdle] ? @"on" : @"off",
                         [self boolForKey:ADKeyTweakEnabled] ? @"on" : @"off",
                         t.name, t.themeId];
    [UIPasteboard generalPasteboard].string = summary;
    [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
    self.diagFlashUntil = [NSDate timeIntervalSinceReferenceDate] + 1.5;
    [self reloadDiagnosticsRow:2 afterDelay:1.55];
}

#pragma mark - 音频参数选择表 (ActionSheet)

- (void)presentMicGainSheet {
    NSInteger current = ADSanitizeMicGainDb([[self.prefs objectForKey:ADKeyMicGainDb] integerValue]);
    UIActionSheet *sheet = [[UIActionSheet alloc] initWithTitle:@"选择麦克风软件增益"
                                                       delegate:self
                                              cancelButtonTitle:nil
                                         destructiveButtonTitle:nil
                                              otherButtonTitles:nil];
    sheet.tag = ADSheetMicGain;
    NSArray *descs = @[
        @"0 dB（默认，原始音量）",
        @"+3 dB",
        @"+6 dB（适合轻声说话）",
        @"+9 dB",
        @"+12 dB（较远拾音）",
        @"+15 dB（最大，注意防爆音）",
    ];
    for (NSUInteger i = 0; i < descs.count; i++) {
        NSInteger db = (NSInteger)i * 3;
        NSString *title = (db == current) ? [NSString stringWithFormat:@"✓ %@", [descs objectAtIndex:i]]
                                          : [descs objectAtIndex:i];
        [sheet addButtonWithTitle:title];
    }
    sheet.cancelButtonIndex = [sheet addButtonWithTitle:@"取消"];
    [sheet showInView:self.view];
}

- (void)presentAudioModeSheet {
    NSInteger current = ADSanitizeAudioSessionMode([[self.prefs objectForKey:ADKeyAudioSessionMode] integerValue]);
    UIActionSheet *sheet = [[UIActionSheet alloc] initWithTitle:@"选择音频会话模式"
                                                       delegate:self
                                              cancelButtonTitle:nil
                                         destructiveButtonTitle:nil
                                              otherButtonTitles:nil];
    sheet.tag = ADSheetAudioMode;
    NSArray *descs = @[
        @"Default（默认平衡）",
        @"Measurement（原始电平，无增益）",
        @"VoiceChat（通话降噪，适合嘈杂环境）",
    ];
    for (NSUInteger i = 0; i < descs.count; i++) {
        NSString *title = ((NSInteger)i == current) ? [NSString stringWithFormat:@"✓ %@", [descs objectAtIndex:i]]
                                                    : [descs objectAtIndex:i];
        [sheet addButtonWithTitle:title];
    }
    sheet.cancelButtonIndex = [sheet addButtonWithTitle:@"取消"];
    [sheet showInView:self.view];
}

#pragma mark - 局域网扫描

- (void)triggerRootReconnect {
    ADRootViewController *root = [self rootController];
    if (root != nil) {
        [root requestReconnect];
    } else {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)ADNotifySettingsChanged,
                                             NULL, NULL, true);
    }
}

- (void)scanLAN {
    if (self.scanning) return;
    self.scanning = YES;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionConnection]
                  withRowAnimation:UITableViewRowAnimationNone];

    NSInteger port = ADSanitizePort([[self.prefs objectForKey:ADKeyPCPort] integerValue]);
    [ADNetClient discoverServersOnPort:port completion:^(NSArray *servers) {
        self.scanning = NO;
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionConnection]
                      withRowAnimation:UITableViewRowAnimationNone];
        if (servers.count == 0) {
            [self showInfoAlert:@"未发现 PC"
                        message:@"请确认电脑端 AgentDeck 已启动且在同一 Wi-Fi，或手动填写 IP。"];
            return;
        }
        if (servers.count == 1) {
            [self applyDiscoveredServer:[servers objectAtIndex:0]];
            return;
        }
        self.discoveredServers = servers;
        UIActionSheet *sheet = [[UIActionSheet alloc] initWithTitle:@"选择局域网 PC"
                                                           delegate:self
                                                  cancelButtonTitle:nil
                                             destructiveButtonTitle:nil
                                                  otherButtonTitles:nil];
        sheet.tag = ADSheetLANServers;
        for (NSDictionary *entry in servers) {
            NSString *label = [NSString stringWithFormat:@"%@ (%@:%@)",
                               [entry objectForKey:@"server"],
                               [entry objectForKey:@"host"],
                               [entry objectForKey:@"port"]];
            [sheet addButtonWithTitle:label];
        }
        sheet.cancelButtonIndex = [sheet addButtonWithTitle:@"取消"];
        [sheet showInView:self.view];
    }];
}

- (void)applyDiscoveredServer:(NSDictionary *)entry {
    NSString *host = ADSanitizeHost([entry objectForKey:@"host"]);
    NSInteger port = ADSanitizePort([[entry objectForKey:@"port"] integerValue]);
    [self setObject:host forKey:ADKeyPCHost];
    [self setObject:@(port) forKey:ADKeyPCPort];
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionConnection]
                  withRowAnimation:UITableViewRowAnimationNone];
    [self triggerRootReconnect];
    [self refreshStatusBanner];
}

- (void)actionSheet:(UIActionSheet *)actionSheet clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex == actionSheet.cancelButtonIndex || buttonIndex < 0) return;

    if (actionSheet.tag == ADSheetLANServers) {
        if ((NSUInteger)buttonIndex < self.discoveredServers.count) {
            [self applyDiscoveredServer:[self.discoveredServers objectAtIndex:(NSUInteger)buttonIndex]];
        }
    } else if (actionSheet.tag == ADSheetMicGain && buttonIndex <= 5) {
        NSInteger db = buttonIndex * 3;
        [self setObject:@(db) forKey:ADKeyMicGainDb];
        [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
        [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:4 inSection:ADSettingsSectionInteraction]]
                              withRowAnimation:UITableViewRowAnimationNone];
    } else if (actionSheet.tag == ADSheetAudioMode && buttonIndex <= 2) {
        [self setObject:@(buttonIndex) forKey:ADKeyAudioSessionMode];
        [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
        [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:5 inSection:ADSettingsSectionInteraction]]
                              withRowAnimation:UITableViewRowAnimationNone];
    }
}

#pragma mark - 文本编辑与恢复默认

- (void)editText:(NSString *)key title:(NSString *)title keyboard:(UIKeyboardType)keyboard {
    UIAlertView *alert = [[UIAlertView alloc] initWithTitle:title
                                                    message:nil
                                                   delegate:self
                                          cancelButtonTitle:@"取消"
                                          otherButtonTitles:@"保存", nil];
    alert.tag = ADAlertEditText;
    alert.alertViewStyle = UIAlertViewStylePlainTextInput;
    UITextField *field = [alert textFieldAtIndex:0];
    field.keyboardType = keyboard;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    id current = [self.prefs objectForKey:key];
    field.text = [current isKindOfClass:[NSString class]] ? current : [current description];
    self.editingKey = key;
    [alert show];
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex != alertView.firstOtherButtonIndex) return;

    if (alertView.tag == ADAlertResetConfirm) {
        NSString *devId = ADEnsureDeviceId();
        NSMutableDictionary *fresh = [NSMutableDictionary dictionaryWithDictionary:ADDefaultPrefs()];
        if (devId.length > 0) [fresh setObject:devId forKey:@"deviceId"];
        ADSavePrefs(fresh);
        self.prefs = fresh;
        [[ADFeedbackManager sharedManager] reloadPrefs];
        [[ADThemeManager sharedManager] selectThemeWithId:@"classic"];
        [self triggerRootReconnect];
        [self refreshStatusBanner];
        [self.tableView reloadData];
        return;
    }

    if (alertView.tag != ADAlertEditText) return;
    NSString *raw = [[alertView textFieldAtIndex:0].text
                     stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if ([self.editingKey isEqualToString:ADKeyPCHost]) {
        if (!ADIsValidIPv4Host(raw)) {
            [self showInfoAlert:@"IP 地址无效" message:@"请输入合法的 IPv4 地址，例如 192.168.1.100。"];
            return;
        }
        [self setObject:raw forKey:ADKeyPCHost];
        [self triggerRootReconnect];
        [self refreshStatusBanner];
    } else if ([self.editingKey isEqualToString:ADKeyPCPort]) {
        NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
        NSInteger portVal = [raw integerValue];
        if (raw.length == 0 || [raw rangeOfCharacterFromSet:nonDigits].location != NSNotFound ||
            portVal < 1 || portVal > 65535) {
            [self showInfoAlert:@"端口号无效" message:@"请输入 1 到 65535 之间的整数端口（默认 7801）。"];
            return;
        }
        [self setObject:@(portVal) forKey:ADKeyPCPort];
        [self triggerRootReconnect];
        [self refreshStatusBanner];
    } else if ([self.editingKey isEqualToString:ADKeyDeviceName]) {
        [self setObject:ADSanitizeDeviceName(raw) forKey:ADKeyDeviceName];
    } else {
        return;
    }
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionConnection]
                  withRowAnimation:UITableViewRowAnimationNone];
}

#if AD_DEBUG
- (void)debugScrollToBottom {
    CGFloat maxY = MAX(0.0, self.tableView.contentSize.height - self.tableView.bounds.size.height);
    [self.tableView setContentOffset:CGPointMake(0, maxY) animated:NO];
}
- (void)debugScrollToMiddle {
    CGFloat midY = MAX(0.0, (self.tableView.contentSize.height - self.tableView.bounds.size.height) * 0.48);
    [self.tableView setContentOffset:CGPointMake(0, midY) animated:NO];
}
#endif

@end
