//
//  ADSettingsViewController.m — standard iOS 6 grouped settings table.
//
//  Deliberately a plain `UITableViewStyleGrouped` controller: the system draws
//  the rounded group backgrounds, so this screen never sets `cornerRadius` +
//  `masksToBounds` on an off-screen view (the pattern that made the PoC's
//  scroll stutter on a 4s).
//

#import "ADSettingsViewController.h"
#import "ADSettings.h"
#import "ADRootViewController.h"
#import "ADNetClient.h"

typedef NS_ENUM(NSInteger, ADSettingsSection) {
    ADSettingsSectionConnection = 0,
    ADSettingsSectionTrigger = 1,
    ADSettingsSectionInteraction = 2,
    ADSettingsSectionTweak = 3,
    ADSettingsSectionCount = 4,
};

static NSString *const ADCellIdentifier = @"ADSettingsCell";

@interface ADSettingsViewController () <UITextFieldDelegate, UIAlertViewDelegate, UIActionSheetDelegate>
@property (nonatomic, strong) NSMutableDictionary *prefs;
/// Which key the IP / port / name editor is currently editing.
@property (nonatomic, copy) NSString *editingKey;
@property (nonatomic, strong) NSArray *discoveredServers;
@property (nonatomic, assign) BOOL scanning;
@end

@implementation ADSettingsViewController

/// `UITableViewController` defaults to `UITableViewStylePlain` when it builds its
/// own table view, which is why this screen rendered as full-width white rows
/// with grey separators instead of the grouped cards. The style can only be set
/// at construction time, so both initialisers are overridden.
- (id)init {
    return [self initWithStyle:UITableViewStyleGrouped];
}

- (id)initWithStyle:(UITableViewStyle)style {
    // Force Grouped regardless of what the caller asked for: this screen is a
    // settings list and only reads correctly as grouped cards.
    return [super initWithStyle:UITableViewStyleGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"设置";
    self.prefs = [NSMutableDictionary dictionaryWithDictionary:ADLoadPrefs()];
    self.tableView.backgroundView = nil;
    self.tableView.backgroundColor = [UIColor groupTableViewBackgroundColor];
    // Grouped tables need a real height for their footer text; without this the
    // system measures the footer before the text is laid out and clips it.
    self.tableView.sectionFooterHeight = UITableViewAutomaticDimension;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Pick up changes other components made while this screen was hidden (for
    // example a freshly persisted `deviceId`); never write this snapshot back
    // wholesale on exit.
    self.prefs = [NSMutableDictionary dictionaryWithDictionary:ADLoadPrefs()];
    [self.tableView reloadData];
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
    // Merge only this key into the latest file so keys owned elsewhere survive.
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

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case ADSettingsSectionConnection:  return @"连接";
        case ADSettingsSectionTrigger:     return @"唤起方式";
        case ADSettingsSectionInteraction: return @"交互与音频";
        case ADSettingsSectionTweak:       return @"Home 键接管";
    }
    return nil;
}

/// Footer text.
///
/// iOS 6 does not word-wrap a grouped table's footer by itself: it lays the text
/// out on one line inside a fixed-height band, which is why the old footer read
/// "唤起方式由本 App 与 SpringBoar..." and sat on top of the next header.
/// `viewForFooterInSection` below draws a real multi-line label instead, and
/// `heightForFooterInSection` measures it.
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return nil;
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    NSString *text = [self footerTextForSection:section];
    if (text == nil) return nil;

    CGFloat width = tableView.bounds.size.width;
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, width, 10)];
    label.backgroundColor = [UIColor clearColor];
    label.textColor = [UIColor colorWithWhite:0.42 alpha:1.0];
    label.font = [UIFont systemFontOfSize:13];
    label.numberOfLines = 0;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    label.text = text;
    label.textAlignment = NSTextAlignmentCenter;
    return label;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    NSString *text = [self footerTextForSection:section];
    if (text == nil) return 0.0;
    CGFloat width = tableView.bounds.size.width - 20.0;
    CGSize size = [text sizeWithFont:[UIFont systemFontOfSize:13]
                   constrainedToSize:CGSizeMake(width, CGFLOAT_MAX)
                       lineBreakMode:NSLineBreakByWordWrapping];
    // 8 pt above and below keeps the text clear of the group it belongs to and
    // of the next group's header.
    return size.height + 16.0;
}

- (NSString *)footerTextForSection:(NSInteger)section {
    switch (section) {
        case ADSettingsSectionConnection:
            return @"PC 地址和端口要与电脑端顶部显示的「监听」一致。";
        case ADSettingsSectionTrigger:
            return @"唤起方式由本 App 与 Home 键插件共享，改完立即生效，无需重启。";
        case ADSettingsSectionTweak:
            return @"关闭后插件完全不介入 Home 键；右上角「退出」始终可用。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case ADSettingsSectionConnection:  return 5; // host, port, name, scan, reconnect
        case ADSettingsSectionTrigger:     return 3; // hold, toggle, touch
        case ADSettingsSectionInteraction: return 6; // always-on, dim, haptic, sound, gain, mode
        case ADSettingsSectionTweak:       return 1; // master switch
    }
    return 0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:ADCellIdentifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                      reuseIdentifier:ADCellIdentifier];
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.detailTextLabel.text = nil;
    cell.textLabel.textColor = [UIColor blackColor];

    switch (indexPath.section) {
        case ADSettingsSectionConnection: {
            if (indexPath.row == 0) {
                cell.textLabel.text = @"PC 地址";
                cell.detailTextLabel.text = [self stringForKey:ADKeyPCHost fallback:@"192.168.1.100"];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            } else if (indexPath.row == 1) {
                cell.textLabel.text = @"端口";
                cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld",
                    (long)[[self.prefs objectForKey:ADKeyPCPort] integerValue]];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            } else if (indexPath.row == 2) {
                cell.textLabel.text = @"设备名称";
                cell.detailTextLabel.text = [self stringForKey:ADKeyDeviceName fallback:@"iPhone 4s"];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            } else if (indexPath.row == 3) {
                cell.textLabel.text = self.scanning ? @"正在扫描局域网…" : @"扫描局域网 PC";
                cell.textLabel.textColor = self.scanning
                    ? [UIColor grayColor]
                    : [UIColor colorWithRed:0.16 green:0.47 blue:0.86 alpha:1.0];
                cell.selectionStyle = UITableViewCellSelectionStyleBlue;
            } else {
                cell.textLabel.text = @"重新连接";
                cell.textLabel.textColor = [UIColor colorWithRed:0.16 green:0.47 blue:0.86 alpha:1.0];
                cell.selectionStyle = UITableViewCellSelectionStyleBlue;
            }
            break;
        }
        case ADSettingsSectionTrigger: {
            NSInteger current = [[self.prefs objectForKey:ADKeyTriggerMode] integerValue];
            ADTriggerMode mode = (ADTriggerMode)indexPath.row;
            cell.textLabel.text = ADTriggerModeTitle(mode);
            cell.detailTextLabel.text = nil;
            cell.accessoryType = (current == (NSInteger)mode)
                ? UITableViewCellAccessoryCheckmark
                : UITableViewCellAccessoryNone;
            cell.selectionStyle = UITableViewCellSelectionStyleBlue;
            break;
        }
        case ADSettingsSectionInteraction: {
            if (indexPath.row <= 3) {
                NSString *key = nil;
                NSString *title = nil;
                switch (indexPath.row) {
                    case 0: key = ADKeyScreenAlwaysOn; title = @"屏幕常亮"; break;
                    case 1: key = ADKeyDimWhenIdle;    title = @"常亮暗屏防误触"; break;
                    case 2: key = ADKeyHapticOnStart;  title = @"开始/错误震动"; break;
                    default: key = ADKeySoundOnStart;  title = @"提示音反馈"; break;
                }
                cell.textLabel.text = title;
                cell.accessoryType = [self boolForKey:key]
                    ? UITableViewCellAccessoryCheckmark
                    : UITableViewCellAccessoryNone;
                cell.selectionStyle = UITableViewCellSelectionStyleBlue;
            } else if (indexPath.row == 4) {
                NSInteger gain = ADSanitizeMicGainDb([[self.prefs objectForKey:ADKeyMicGainDb] integerValue]);
                cell.textLabel.text = @"麦克风增益";
                cell.detailTextLabel.text = [NSString stringWithFormat:@"+%ld dB", (long)gain];
                cell.selectionStyle = UITableViewCellSelectionStyleBlue;
            } else {
                NSInteger mode = ADSanitizeAudioSessionMode(
                    [[self.prefs objectForKey:ADKeyAudioSessionMode] integerValue]);
                cell.textLabel.text = @"音频会话模式";
                cell.detailTextLabel.text = ADAudioSessionModeTitle(mode);
                cell.selectionStyle = UITableViewCellSelectionStyleBlue;
            }
            break;
        }
        case ADSettingsSectionTweak: {
            BOOL on = [self boolForKey:ADKeyTweakEnabled];
            cell.textLabel.text = on ? @"Home 键接管: 开" : @"Home 键接管: 关";
            cell.textLabel.textColor = on
                ? [UIColor blackColor]
                : [UIColor grayColor];
            cell.accessoryType = on ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
            cell.selectionStyle = UITableViewCellSelectionStyleBlue;
            break;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    switch (indexPath.section) {
        case ADSettingsSectionConnection:
            if (indexPath.row == 0) [self editText:ADKeyPCHost title:@"PC 地址" keyboard:UIKeyboardTypeNumbersAndPunctuation];
            else if (indexPath.row == 1) [self editText:ADKeyPCPort title:@"端口" keyboard:UIKeyboardTypeNumberPad];
            else if (indexPath.row == 2) [self editText:ADKeyDeviceName title:@"设备名称" keyboard:UIKeyboardTypeDefault];
            else if (indexPath.row == 3) [self scanLAN];
            else {
                // Force an actual reconnect even if host/port did not change.
                [self triggerRootReconnect];
            }
            break;

        case ADSettingsSectionTrigger: {
            // A single tap sets the mode. The checkmark moves; the tweak sees it
            // on the next Home-key event via the shared defaults.
            [self setObject:@(indexPath.row) forKey:ADKeyTriggerMode];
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
                [self setBool:![self boolForKey:key] forKey:key];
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
        NSString *host = ADSanitizeHost(raw);
        [self setObject:host forKey:ADKeyPCHost];
    } else if ([self.editingKey isEqualToString:ADKeyPCPort]) {
        NSInteger port = ADSanitizePort([raw integerValue]);
        [self setObject:@(port) forKey:ADKeyPCPort];
    } else if ([self.editingKey isEqualToString:ADKeyDeviceName]) {
        NSString *name = ADSanitizeDeviceName(raw);
        [self setObject:name forKey:ADKeyDeviceName];
    } else {
        return;
    }
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionConnection]
                  withRowAnimation:UITableViewRowAnimationNone];
}

@end
