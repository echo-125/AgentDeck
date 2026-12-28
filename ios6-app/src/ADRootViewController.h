//
//  ADRootViewController.h
//

#import <UIKit/UIKit.h>

// Debug-only affordances (debug deep links, automatic startup screenshot) are
// compiled in only when Theos builds with its DEBUG schema (`make` debug
// build). Release packages (`make package` / FINALPACKAGE=1) carry no -DDEBUG,
// so these never reach a shipped binary.
#if defined(DEBUG)
#define AD_DEBUG 1
#else
#define AD_DEBUG 0
#endif

@interface ADRootViewController : UIViewController

#if AD_DEBUG
/// Saves the current screen to /var/mobile/agentdeck_screenshot.png.
/// Debug builds only (`agentdeck://capture`).
- (void)captureScreenshot;
/// Starts a recording directly, for headless checks (`agentdeck://rec`).
/// Debug builds only.
- (void)forceStartRecording;
/// Displays the recording + slide-up cancel threshold-crossed HUD for
/// headless visual verification (`agentdeck://cancelhud`). Debug builds only.
- (void)debugPreviewCancelArmed;
/// Opens the photo/album UIActionSheet for screenshot verification
/// (`agentdeck://photosheet`). Debug builds only.
- (void)debugPreviewPhotoSheet;
#endif

/// Pushes the settings screen. Also reachable through `agentdeck://settings`.
- (void)onSettings:(id)sender;
/// Re-reads preferences and applies the trigger mode, idle timer and endpoint.
- (void)applySettings;
/// Applies any pending endpoint change and forces an immediate reconnect
/// (even when host/port did not change).
- (void)requestReconnect;
/// Returns a lightweight live snapshot of the TCP session for the settings
/// status banner.
- (NSDictionary *)connectionStatusSnapshot;

@end
