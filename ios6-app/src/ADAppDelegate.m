//
//  ADAppDelegate.m
//

#import "ADAppDelegate.h"
#import "ADRootViewController.h"
#import "ADSettingsViewController.h"
#import "ADSettings.h"
#import "ADThemeManager.h"
#import "ADFeedbackManager.h"

@implementation ADAppDelegate

- (BOOL)application:(UIApplication *)application
didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    ADTheme *theme = [ADThemeManager sharedManager].currentTheme;
    // Warm up feedback manager early so the first tap has zero WAV generation lag.
    [ADFeedbackManager sharedManager];

    self.window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    self.window.backgroundColor = theme.bgBottomColor;

    ADRootViewController *root = [[ADRootViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    [theme applyToNavigationController:nav navigationItem:root.navigationItem];
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES;
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    // A backgrounded voice app has nothing to do; the tweak only acts while it
    // is frontmost, and iOS 6 would suspend us anyway.
}

- (void)applicationWillEnterForeground:(UIApplication *)application {
    // Re-apply settings: the user may have changed the trigger mode while the
    // app was away.
    UINavigationController *nav = (UINavigationController *)self.window.rootViewController;
    UIViewController *top = nav.topViewController;
    if ([top respondsToSelector:@selector(applySettings)]) {
        [top performSelector:@selector(applySettings)];
    }
}

/// Deep links, so the settings screen can be opened without a tap.
///
/// `agentdeck://` opens the main screen and `agentdeck://settings` pushes
/// settings. The debug-only verbs (`rec`, `nohaptic`, `mode*`, `capture`) are
/// compiled out of release packages entirely: they mutate settings or start
/// recording without any authentication and must never ship.
- (BOOL)application:(UIApplication *)application
            openURL:(NSURL *)url
  sourceApplication:(NSString *)sourceApplication
         annotation:(id)annotation {
    UINavigationController *nav = (UINavigationController *)self.window.rootViewController;
    if (nav == nil) return NO;

    NSString *host = url.host;
    if ([host isEqualToString:@"settings"]) {
        ADRootViewController *root = [nav.viewControllers objectAtIndex:0];
        [nav popToRootViewControllerAnimated:NO];
        if ([root respondsToSelector:@selector(onSettings:)]) {
            [root performSelector:@selector(onSettings:) withObject:nil];
        }
        return YES;
    }
#if AD_DEBUG
    if ([host hasPrefix:@"mode"]) {
        // `agentdeck://mode0|mode1|mode2` sets the trigger mode for checks.
        NSInteger mode = [[host substringFromIndex:4] integerValue];
        NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithDictionary:ADLoadPrefs()];
        [prefs setObject:@(ADSanitizeTriggerMode(mode)) forKey:ADKeyTriggerMode];
        ADSavePrefs(prefs);
        return YES;
    }
    if ([host isEqualToString:@"rec"]) {
        ADRootViewController *root = [nav.viewControllers objectAtIndex:0];
        [nav popToRootViewControllerAnimated:NO];
        [root performSelector:@selector(forceStartRecording)];
        return YES;
    }
    if ([host isEqualToString:@"nohaptic"]) {
        NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithDictionary:ADLoadPrefs()];
        [prefs setObject:@NO forKey:ADKeyHapticOnStart];
        [prefs setObject:@NO forKey:ADKeySoundOnStart];
        ADSavePrefs(prefs);
        return YES;
    }
    if ([host isEqualToString:@"capture"]) {
        ADRootViewController *root = [nav.viewControllers objectAtIndex:0];
        if ([root respondsToSelector:@selector(captureScreenshot)]) {
            [root performSelector:@selector(captureScreenshot)];
        }
        return YES;
    }
    if ([host isEqualToString:@"cancelhud"]) {
        ADRootViewController *root = [nav.viewControllers objectAtIndex:0];
        [nav popToRootViewControllerAnimated:NO];
        if ([root respondsToSelector:@selector(debugPreviewCancelArmed)]) {
            [root performSelector:@selector(debugPreviewCancelArmed)];
        }
        return YES;
    }
    if ([host isEqualToString:@"photosheet"]) {
        ADRootViewController *root = [nav.viewControllers objectAtIndex:0];
        [nav popToRootViewControllerAnimated:NO];
        if ([root respondsToSelector:@selector(debugPreviewPhotoSheet)]) {
            [root performSelector:@selector(debugPreviewPhotoSheet)];
        }
        return YES;
    }
    if ([host hasPrefix:@"theme_"]) {
        NSString *tid = [host substringFromIndex:6];
        [[ADThemeManager sharedManager] selectThemeWithId:tid];
        [nav popToRootViewControllerAnimated:NO];
        return YES;
    }
    if ([host isEqualToString:@"settings_mid"] || [host isEqualToString:@"settings_bot"]) {
        UIViewController *top = nav.topViewController;
        if (![top isKindOfClass:[ADSettingsViewController class]]) {
            ADRootViewController *root = [nav.viewControllers objectAtIndex:0];
            [nav popToRootViewControllerAnimated:NO];
            [root onSettings:nil];
            top = nav.topViewController;
        }
        SEL sel = [host isEqualToString:@"settings_bot"] ? NSSelectorFromString(@"debugScrollToBottom")
                                                         : NSSelectorFromString(@"debugScrollToMiddle");
        if ([top respondsToSelector:sel]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                               if ([top respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                                   [top performSelector:sel];
#pragma clang diagnostic pop
                               }
                           });
        }
        return YES;
    }
#endif
    [nav popToRootViewControllerAnimated:NO];
    return YES;
}

/// iOS 6 also calls this older variant; forward it to the same handler.
- (BOOL)application:(UIApplication *)application handleOpenURL:(NSURL *)url {
    return [self application:application
                     openURL:url
           sourceApplication:nil
                  annotation:nil];
}

@end
