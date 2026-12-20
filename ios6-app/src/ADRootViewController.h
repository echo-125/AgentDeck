//
//  ADRootViewController.h
//

#import <UIKit/UIKit.h>

@interface ADRootViewController : UIViewController

/// Saves the current screen to /var/mobile/agentdeck_screenshot.png.
- (void)captureScreenshot;
/// Pushes the settings screen. Also reachable through `agentdeck://settings`.
- (void)onSettings:(id)sender;
/// Re-reads preferences and applies the trigger mode, idle timer and endpoint.
- (void)applySettings;
/// Starts a recording directly, for headless checks (`agentdeck://rec`).
- (void)forceStartRecording;

@end
