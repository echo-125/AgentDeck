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

typedef NS_ENUM(NSInteger, ADSettingsSection) {
    ADSettingsSectionConnection = 0,
    ADSettingsSectionTrigger = 1,
    ADSettingsSectionInteraction = 2,
    ADSettingsSectionTweak = 3,
    ADSettingsSectionCount = 4,
};

static NSString *const ADCellIdentifier = @"ADSettingsCell";

@interface ADSettingsViewController () <UITextFieldDelegate, UIAlertViewDelegate>
@property (nonatomic, strong) NSMutableDictionary *prefs;
/// Which field the IP / port / name editor is currently editing.
@property (nonatomic, assign) NSInteger editingField;
@property (nonatomic, strong) UITextField *alertField;
@end

@implementation ADSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"设置";
    self.prefs = [NSMutableDictionary dictionaryWithDictionary:ADLoadPrefs()];
    self.tableView.backgroundView = nil;
    self.tableView.backgroundColor = [UIColor groupTableViewBackgroundColor];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    ADSavePrefs(self.prefs);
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
    ADSavePrefs(self.prefs);
}

- (void)setObject:(id)value forKey:(NSString *)key {
    [self.prefs setObject:value forKey:key];
    ADSavePrefs(self.prefs);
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

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == ADSettingsSectionTrigger) {
        return @"唤起方式改完立即生效。";
    }
    if (section == ADSettingsSectionTweak) {
        return @"关闭后插件完全不介入 Home 键；右上角「退出」始终可用。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case ADSettingsSectionConnection:  return 4; // host, port, name, reconnect
        case ADSettingsSectionTrigger:     return 3; // hold, toggle, touch
        case ADSettingsSectionInteraction: return 4; // always-on, haptic, sound, keep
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
            NSString *key = nil;
            NSString *title = nil;
            switch (indexPath.row) {
                case 0: key = ADKeyScreenAlwaysOn;  title = @"屏幕常亮"; break;
                case 1: key = ADKeyHapticOnStart;   title = @"开始时震动"; break;
                case 2: key = ADKeySoundOnStart;    title = @"开始时提示音"; break;
                default: key = ADKeyKeepLastRecording; title = @"保留最近一条录音"; break;
            }
            cell.textLabel.text = title;
            cell.accessoryType = [self boolForKey:key]
                ? UITableViewCellAccessoryCheckmark
                : UITableViewCellAccessoryNone;
            cell.selectionStyle = UITableViewCellSelectionStyleBlue;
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
            else {
                // The app re-reads preferences on the next settings-changed
                // notification; posting one is enough to make the link retry.
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                     (__bridge CFStringRef)ADNotifySettingsChanged,
                                                     NULL, NULL, true);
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
            NSString *key = nil;
            switch (indexPath.row) {
                case 0: key = ADKeyScreenAlwaysOn; break;
                case 1: key = ADKeyHapticOnStart; break;
                case 2: key = ADKeySoundOnStart; break;
                default: key = ADKeyKeepLastRecording; break;
            }
            [self setBool:![self boolForKey:key] forKey:key];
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
    self.editingField = (key == ADKeyPCHost) ? 0 : ((key == ADKeyPCPort) ? 1 : 2);
    self.alertField = field;
    [alert show];
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex != alertView.firstOtherButtonIndex) return;
    NSString *raw = [[alertView textFieldAtIndex:0].text
                     stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if (self.editingField == 0) {
        NSString *host = ADSanitizeHost(raw);
        [self setObject:host forKey:ADKeyPCHost];
    } else if (self.editingField == 1) {
        NSInteger port = ADSanitizePort([raw integerValue]);
        [self setObject:@(port) forKey:ADKeyPCPort];
    } else {
        NSString *name = ADSanitizeDeviceName(raw);
        [self setObject:name forKey:ADKeyDeviceName];
    }
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:ADSettingsSectionConnection]
                  withRowAnimation:UITableViewRowAnimationNone];
}

@end
