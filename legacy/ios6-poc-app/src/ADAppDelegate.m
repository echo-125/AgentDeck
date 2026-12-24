#import "ADAppDelegate.h"
#import "ADRootViewController.h"

@implementation ADAppDelegate

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    // 保留系统通知栏：UIStatusBarHidden = NO，App 从 y=20 开始布局。
    [application setStatusBarHidden:NO withAnimation:UIStatusBarAnimationNone];
    [application setStatusBarStyle:UIStatusBarStyleBlackOpaque];
    [application setIdleTimerDisabled:YES];

    self.window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    self.window.backgroundColor = [UIColor colorWithRed:0.09 green:0.11 blue:0.14 alpha:1.0];
    self.window.rootViewController = [[ADRootViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication *)application {
    [[NSNotificationCenter defaultCenter] postNotificationName:@"ADMemoryWarning" object:nil];
}

@end
