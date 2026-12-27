//
//  ADThemeManager.m
//

#import "ADThemeManager.h"

NSString *const ADThemeDidChangeNotification = @"com.he2000.agentdeck.theme.changed";
NSString *const ADUserDefaultsThemeKey = @"ADSelectedThemeId";

@interface ADThemeManager ()
@property (nonatomic, strong) ADTheme *currentTheme;
@end

@implementation ADThemeManager

+ (instancetype)sharedManager {
    static ADThemeManager *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[ADThemeManager alloc] init];
    });
    return shared;
}

- (id)init {
    self = [super init];
    if (self) {
        NSString *savedId = [[NSUserDefaults standardUserDefaults] stringForKey:ADUserDefaultsThemeKey];
        _currentTheme = [ADTheme themeWithId:savedId];
    }
    return self;
}

- (NSArray *)allThemes {
    return [ADTheme allThemes];
}

- (void)selectThemeWithId:(NSString *)themeId {
    ADTheme *next = [ADTheme themeWithId:themeId];
    if ([next.themeId isEqualToString:self.currentTheme.themeId]) return;
    self.currentTheme = next;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:next.themeId forKey:ADUserDefaultsThemeKey];
    // Synchronize immediately because the top-right Escape Hatch calls exit(0).
    [defaults synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:ADThemeDidChangeNotification
                                                        object:next];
}

@end
