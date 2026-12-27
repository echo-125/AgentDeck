//
//  ADThemeManager.h — singleton managing the active skin and persisting it via
//  NSUserDefaults.
//

#import <Foundation/Foundation.h>
#import "ADTheme.h"

extern NSString *const ADThemeDidChangeNotification;
extern NSString *const ADUserDefaultsThemeKey;

@interface ADThemeManager : NSObject

+ (instancetype)sharedManager;

@property (nonatomic, readonly) ADTheme *currentTheme;
@property (nonatomic, readonly) NSArray *allThemes;

- (void)selectThemeWithId:(NSString *)themeId;

@end
