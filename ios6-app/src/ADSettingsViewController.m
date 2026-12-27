//
//  ADSettingsViewController.m — themed iOS 6 grouped settings table with live
//  skin switching and feedback toggles.
//

#import "ADSettingsViewController.h"
#import "ADSettings.h"
#import "ADRootViewController.h"
#import "ADNetClient.h"
#import "ADFeedbackManager.h"
#import "ADThemeManager.h"
#import "ADThemedViews.h"

typedef NS_ENUM(NSInteger, ADSettingsSection) {
    ADSettingsSectionTheme = 0,
    ADSettingsSectionConnection = 1,
    ADSettingsSectionTrigger = 2,
    ADSettingsSectionInteraction = 3,
    ADSettingsSectionTweak = 4,
    ADSettingsSectionCount = 5,
};

static NSString *const ADCellIdentifier = @"ADSettingsCell";
static NSString *const ADThemeCellIdentifier = @"ADThemeCell";

/// Draws grouped cell backgrounds for non-classic themes without white bezels
/// or offscreen mask blending on A5.
@interface ADGroupedRowBgView : UIView
@property (nonatomic, strong) UIColor *fillColor;
@property (nonatomic, strong) UIColor *borderColor;
@property (nonatomic, assign) CGFloat cornerRadius;
@property (nonatomic, assign) BOOL roundTop;
@property (nonatomic, assign) BOOL roundBottom;
@end

@implementation ADGroupedRowBgView

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    UIRectCorner corners = 0;
    if (self.roundTop) corners |= (UIRectCornerTopLeft | UIRectCornerTopRight);
    if (self.roundBottom) corners |= (UIRectCornerBottomLeft | UIRectCornerBottomRight);
    CGRect box = CGRectInset(self.bounds, 10.0, 0.0);
    // Overlap vertical borders slightly by 0.5pt to prevent double thick lines.
    box.origin.y += (self.roundTop ? 0.5 : 0.0);
    box.size.height -= ((self.roundTop ? 0.5 : 0.0) + (self.roundBottom ? 0.5 : 0.0));
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:box
                                               byRoundingCorners:corners
                                                     cornerRadii:CGSizeMake(self.cornerRadius, self.cornerRadius)];
    CGContextAddPath(ctx, path.CGPath);
    CGContextSetFillColorWithColor(ctx, (self.fillColor ?: [UIColor whiteColor]).CGColor);
    CGContextFillPath(ctx);

    CGContextAddPath(ctx, path.CGPath);
    CGContextSetStrokeColorWithColor(ctx, (self.borderColor ?: [UIColor grayColor]).CGColor);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextStrokePath(ctx);
}

@end

@interface ADSettingsViewController () <UITextFieldDelegate, UIAlertViewDelegate, UIActionSheetDelegate>
@property (nonatomic, strong) NSMutableDictionary *prefs;
@property (nonatomic, copy) NSString *editingKey;
@property (nonatomic, strong) NSArray *discoveredServers;
@property (nonatomic, assign) BOOL scanning;
@property (nonatomic, copy) NSString *lastBgThemeId;
@property (nonatomic, assign) CGSize lastBgSize;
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
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onThemeDidChange:)
                                                 name:ADThemeDidChangeNotification
                                               object:nil];
    [self applyTheme];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.prefs = [NSMutableDictionary dictionaryWithDictionary:ADLoadPrefs()];
    [self applyTheme];
    [self.tableView reloadData];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)onThemeDidChange:(NSNotification *)note {
    [self applyTheme];
    [self.tableView reloadData];
}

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
    self.tableView.separatorColor = t.tableSeparatorColor;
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

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return ADSettingsSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case ADSettingsSectionTheme:       return (NSInteger)[ADThemeManager sharedManager].allThemes.count;
        case ADSettingsSectionConnection:  return 5;
        case ADSettingsSectionTrigger:     return 3;
        case ADSettingsSectionInteraction: return 6;
        case ADSettingsSectionTweak:       return 1;
    }
    return 0;
}

- (NSString *)headerTextForSection:(NSInteger)section {
    switch (section) {
        case ADSettingsSectionTheme:       return @"界面皮肤";
        case ADSettingsSectionConnection:  return @"连接";
        case ADSettingsSectionTrigger:     return @"唤起方式";
        case ADSettingsSectionInteraction: return @"交互与音频";
        case ADSettingsSectionTweak:       return @"Home 键接管";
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
    label.font = [t statusFont:14.0 bold:YES];
    label.textColor = t.tableHeaderColor;
    if (!t.isDark && [t.themeId isEqualToString:@"classic"]) {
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
            return @"切换皮肤立即生效，重启后自动保留。";
        case ADSettingsSectionConnection:
            return @"PC 地址和端口要与电脑端顶部显示的「监听」一致。";
        case ADSettingsSectionTrigger:
            return @"唤起方式由本 App 与 Home 键插件共享，改完立即生效，无需重启。";
        case ADSettingsSectionInteraction:
            return @"按键震动使用精准短脉冲；音效在录音前/后播放，避免串入麦克风。";
        case ADSettingsSectionTweak:
            return @"关闭后插件完全不介入 Home 键；右上角「退出」始终可用。";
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
    label.font = [t bodyFont:12.0 bold:NO];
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
    CGSize size = [text sizeWithFont:[t bodyFont:12.0 bold:NO]
                   constrainedToSize:CGSizeMake(width, CGFLOAT_MAX)
                       lineBreakMode:NSLineBreakByWordWrapping];
    return size.height + 14.0;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == ADSettingsSectionTheme) {
        return 62.0;
    }
    return 44.0;
}

- (void)applyCellChrome:(UITableViewCell *)cell
              tableView:(UITableView *)tableView
              indexPath:(NSIndexPath *)indexPath
                  theme:(ADTheme *)t {
    NSInteger rows = [self tableView:tableView numberOfRowsInSection:indexPath.section];
    BOOL isFirst = (indexPath.row == 0);
    BOOL isLast = (indexPath.row == rows - 1);

    if ([t.themeId isEqualToString:@"classic"]) {
        cell.backgroundView = nil;
        cell.selectedBackgroundView = nil;
        cell.backgroundColor = [UIColor whiteColor];
    } else {
        ADGroupedRowBgView *bg = [[ADGroupedRowBgView alloc] initWithFrame:cell.bounds];
        bg.fillColor = t.cardBgColor;
        bg.borderColor = t.cardBorderColor;
        bg.cornerRadius = MIN(10.0, t.cardCornerRadius);
        bg.roundTop = isFirst;
        bg.roundBottom = isLast;
        cell.backgroundView = bg;

        ADGroupedRowBgView *sel = [[ADGroupedRowBgView alloc] initWithFrame:cell.bounds];
        sel.fillColor = t.tableCellSelectedColor;
        sel.borderColor = t.accentColor;
        sel.cornerRadius = MIN(10.0, t.cardCornerRadius);
        sel.roundTop = isFirst;
        sel.roundBottom = isLast;
        cell.selectedBackgroundView = sel;
        cell.backgroundColor = [UIColor clearColor];
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    ADTheme *t = [ADThemeManager sharedManager].currentTheme;

    if (indexPath.section == ADSettingsSectionTheme) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:ADThemeCellIdentifier];
        if (cell == nil) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:ADThemeCellIdentifier];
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

        [self applyCellChrome:cell tableView:tableView indexPath:indexPath theme:t];
        ADTheme *candidate = [[ADThemeManager sharedManager].allThemes objectAtIndex:(NSUInteger)indexPath.row];
        BOOL selected = [candidate.themeId isEqualToString:t.themeId];

        ADThemeSwatchView *sw = (ADThemeSwatchView *)[cell.contentView viewWithTag:101];
        sw.layoutStyle = candidate.layoutStyle;
        sw.colors = candidate.previewColors;
        sw.cornerRadius = (candidate.cardStyle == ADCardStyleWire) ? 2.0 : 4.0;
        sw.borderColor = t.cardBorderColor;
        [sw setNeedsDisplay];

        UILabel *nameLbl = (UILabel *)[cell.contentView viewWithTag:102];
        nameLbl.text = candidate.name;
        nameLbl.font = [candidate statusFont:15.0 bold:YES];
        nameLbl.textColor = t.textPrimary;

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

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:ADCellIdentifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                      reuseIdentifier:ADCellIdentifier];
        cell.textLabel.backgroundColor = [UIColor clearColor];
        cell.detailTextLabel.backgroundColor = [UIColor clearColor];
    }

    [self applyCellChrome:cell tableView:tableView indexPath:indexPath theme:t];
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleBlue;
    cell.detailTextLabel.text = nil;
    cell.textLabel.textColor = t.textPrimary;
    cell.textLabel.font = [t bodyFont:15.0 bold:NO];
    cell.detailTextLabel.textColor = t.textSecondary;
    cell.detailTextLabel.font = [t bodyFont:14.0 bold:NO];

    switch (indexPath.section) {
        case ADSettingsSectionConnection: {
            if (indexPath.row == 0) {
                cell.textLabel.text = @"PC 地址";
                cell.detailTextLabel.text = [self stringForKey:ADKeyPCHost fallback:@"192.168.1.100"];
                cell.detailTextLabel.font = [t monoFont:13.0 bold:NO];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            } else if (indexPath.row == 1) {
                cell.textLabel.text = @"端口";
                cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld",
                    (long)[[self.prefs objectForKey:ADKeyPCPort] integerValue]];
                cell.detailTextLabel.font = [t monoFont:13.0 bold:NO];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            } else if (indexPath.row == 2) {
                cell.textLabel.text = @"设备名称";
                cell.detailTextLabel.text = [self stringForKey:ADKeyDeviceName fallback:@"iPhone 4s"];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            } else if (indexPath.row == 3) {
                cell.textLabel.text = self.scanning ? @"正在扫描局域网…" : @"扫描局域网 PC";
                cell.textLabel.textColor = self.scanning ? t.textMuted : t.accentColor;
                cell.textLabel.font = [t bodyFont:15.0 bold:YES];
            } else {
                cell.textLabel.text = @"重新连接";
                cell.textLabel.textColor = t.accentColor;
                cell.textLabel.font = [t bodyFont:15.0 bold:YES];
            }
            break;
        }
        case ADSettingsSectionTrigger: {
            NSInteger current = [[self.prefs objectForKey:ADKeyTriggerMode] integerValue];
            ADTriggerMode mode = (ADTriggerMode)indexPath.row;
            cell.textLabel.text = ADTriggerModeTitle(mode);
            cell.accessoryView = (current == (NSInteger)mode) ? [self themedCheckmarkForTheme:t] : nil;
            break;
        }
        case ADSettingsSectionInteraction: {
            if (indexPath.row <= 3) {
                NSString *key = nil;
                NSString *title = nil;
                switch (indexPath.row) {
                    case 0: key = ADKeyScreenAlwaysOn; title = @"屏幕常亮"; break;
                    case 1: key = ADKeyDimWhenIdle;    title = @"常亮暗屏防误触"; break;
                    case 2: key = ADKeyHapticOnStart;  title = @"按键震动"; break;
                    default: key = ADKeySoundOnStart;  title = @"按键音效"; break;
                }
                cell.textLabel.text = title;
                cell.accessoryView = [self boolForKey:key] ? [self themedCheckmarkForTheme:t] : nil;
            } else if (indexPath.row == 4) {
                NSInteger gain = ADSanitizeMicGainDb([[self.prefs objectForKey:ADKeyMicGainDb] integerValue]);
                cell.textLabel.text = @"麦克风增益";
                cell.detailTextLabel.text = [NSString stringWithFormat:@"+%ld dB", (long)gain];
                cell.detailTextLabel.font = [t monoFont:13.0 bold:NO];
            } else {
                NSInteger mode = ADSanitizeAudioSessionMode(
                    [[self.prefs objectForKey:ADKeyAudioSessionMode] integerValue]);
                cell.textLabel.text = @"音频会话模式";
                cell.detailTextLabel.text = ADAudioSessionModeTitle(mode);
            }
            break;
        }
        case ADSettingsSectionTweak: {
            BOOL on = [self boolForKey:ADKeyTweakEnabled];
            cell.textLabel.text = on ? @"Home 键接管: 开" : @"Home 键接管: 关";
            cell.textLabel.textColor = on ? t.textPrimary : t.textMuted;
            cell.accessoryView = on ? [self themedCheckmarkForTheme:t] : nil;
            break;
        }
    }
    return cell;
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
            if (indexPath.row == 0) [self editText:ADKeyPCHost title:@"PC 地址" keyboard:UIKeyboardTypeNumbersAndPunctuation];
            else if (indexPath.row == 1) [self editText:ADKeyPCPort title:@"端口" keyboard:UIKeyboardTypeNumberPad];
            else if (indexPath.row == 2) [self editText:ADKeyDeviceName title:@"设备名称" keyboard:UIKeyboardTypeDefault];
            else if (indexPath.row == 3) [self scanLAN];
            else [self triggerRootReconnect];
            break;

        case ADSettingsSectionTrigger: {
            [self setObject:@(indexPath.row) forKey:ADKeyTriggerMode];
            [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionTrigger]
                          withRowAnimation:UITableViewRowAnimationNone];
            break;
        }

        case ADSettingsSectionInteraction: {
            if (indexPath.row <= 3) {
                NSString *key = nil;
                switch (indexPath.row) {
                    case 0: key = ADKeyScreenAlwaysOn; break;
                    case 1: key = ADKeyDimWhenIdle; break;
                    case 2: key = ADKeyHapticOnStart; break;
                    default: key = ADKeySoundOnStart; break;
                }
                BOOL nextVal = ![self boolForKey:key];
                [self setBool:nextVal forKey:key];
                if ([key isEqualToString:ADKeyHapticOnStart]) {
                    [[ADFeedbackManager sharedManager] setHapticEnabled:nextVal];
                    if (nextVal) [[ADFeedbackManager sharedManager] playCommaFeedbackAllowSound:NO];
                } else if ([key isEqualToString:ADKeySoundOnStart]) {
                    [[ADFeedbackManager sharedManager] setSoundEnabled:nextVal];
                    if (nextVal) [[ADFeedbackManager sharedManager] playCommaFeedbackAllowSound:YES];
                }
            } else if (indexPath.row == 4) {
                NSInteger gain = ADSanitizeMicGainDb([[self.prefs objectForKey:ADKeyMicGainDb] integerValue]);
                NSInteger next = (gain >= 15) ? 0 : (gain + 3);
                [self setObject:@(next) forKey:ADKeyMicGainDb];
            } else {
                NSInteger mode = ADSanitizeAudioSessionMode(
                    [[self.prefs objectForKey:ADKeyAudioSessionMode] integerValue]);
                NSInteger next = (mode + 1) % 3;
                [self setObject:@(next) forKey:ADKeyAudioSessionMode];
            }
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionInteraction]
                          withRowAnimation:UITableViewRowAnimationNone];
            break;
        }

        case ADSettingsSectionTweak: {
            [self setBool:![self boolForKey:ADKeyTweakEnabled] forKey:ADKeyTweakEnabled];
            [[ADFeedbackManager sharedManager] playFunctionKeyFeedbackAllowSound:YES];
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionTweak]
                          withRowAnimation:UITableViewRowAnimationNone];
            break;
        }
    }
}

#pragma mark - 局域网扫描

- (void)triggerRootReconnect {
    ADRootViewController *root = nil;
    for (UIViewController *vc in self.navigationController.viewControllers) {
        if ([vc isKindOfClass:[ADRootViewController class]]) {
            root = (ADRootViewController *)vc;
            break;
        }
    }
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
            UIAlertView *alert = [[UIAlertView alloc] initWithTitle:@"未发现 PC"
                                                            message:@"请确认电脑端 AgentDeck 已启动且在同一 Wi-Fi，或手动填写 IP。"
                                                           delegate:nil
                                                  cancelButtonTitle:@"知道了"
                                                  otherButtonTitles:nil];
            [alert show];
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
}

- (void)actionSheet:(UIActionSheet *)actionSheet clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex == actionSheet.cancelButtonIndex || buttonIndex < 0) return;
    if ((NSUInteger)buttonIndex < self.discoveredServers.count) {
        [self applyDiscoveredServer:[self.discoveredServers objectAtIndex:(NSUInteger)buttonIndex]];
    }
}

#pragma mark - 文本编辑

- (void)editText:(NSString *)key title:(NSString *)title keyboard:(UIKeyboardType)keyboard {
    UIAlertView *alert = [[UIAlertView alloc] initWithTitle:title
                                                    message:nil
                                                   delegate:self
                                          cancelButtonTitle:@"取消"
                                          otherButtonTitles:@"保存", nil];
    alert.alertViewStyle = UIAlertViewStylePlainTextInput;
    UITextField *field = [alert textFieldAtIndex:0];
    field.keyboardType = keyboard;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    id current = [self.prefs objectForKey:key];
    field.text = [current isKindOfClass:[NSString class]] ? current : [current description];
    self.editingKey = key;
    [alert show];
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex != alertView.firstOtherButtonIndex) return;
    NSString *raw = [[alertView textFieldAtIndex:0].text
                     stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if ([self.editingKey isEqualToString:ADKeyPCHost]) {
        [self setObject:ADSanitizeHost(raw) forKey:ADKeyPCHost];
    } else if ([self.editingKey isEqualToString:ADKeyPCPort]) {
        [self setObject:@(ADSanitizePort([raw integerValue])) forKey:ADKeyPCPort];
    } else if ([self.editingKey isEqualToString:ADKeyDeviceName]) {
        [self setObject:ADSanitizeDeviceName(raw) forKey:ADKeyDeviceName];
    } else {
        return;
    }
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionConnection]
                  withRowAnimation:UITableViewRowAnimationNone];
}

@end
