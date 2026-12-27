//
//  ADCancelHUDView.h — non-interactive slide-up-to-cancel guide and animated
//  target overlay built solely with iOS 6 QuartzCore / CoreGraphics.
//

#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, ADCancelHUDState) {
    ADCancelHUDHidden = 0,
    ADCancelHUDHint = 1,      // dy < 12pt: upward animated "⌃ ⌃ 上滑取消"
    ADCancelHUDPulling = 2,   // 12pt <= dy < 58pt: circular progress target
    ADCancelHUDArmed = 3,     // dy >= 58pt: red pulsing X target + bounce
};

@interface ADCancelHUDView : UIView

@property (nonatomic, readonly) ADCancelHUDState hudState;

/// Shows the dynamic upward chevron hint directly above `pttFrame` (in this
/// view's coordinate space).
- (void)showHintAboveFrame:(CGRect)pttFrame;

/// Updates progress / armed state continuously during vertical drag.
- (void)updateWithVerticalDistance:(CGFloat)dy armed:(BOOL)armed;

/// Plays the 0.18s red shrink-out dismiss animation on confirmed cancel.
- (void)playCancelDismissAnimation;

/// Hides the HUD smoothly (for normal release or abort).
- (void)hideAnimated:(BOOL)animated;

@end
