//
//  ADThemedViews.h — lightweight CoreGraphics / QuartzCore controls supporting
//  the 4 heterogeneous AgentDeck layout skins (iOS 6.1.3 / A5 60fps safe).
//

#import <UIKit/UIKit.h>
#import "ADTheme.h"

typedef NS_ENUM(NSInteger, ADPTTVisualState) {
    ADPTTVisualIdle = 0,
    ADPTTVisualRecording = 1,
    ADPTTVisualCancelArmed = 2,
};

typedef NS_ENUM(NSInteger, ADPTTShape) {
    ADPTTShapeBar = 0,      // Classic glossy convex bar
    ADPTTShapeDial = 1,     // TapeDeck circular orange rotary dial
    ADPTTShapeTrigger = 2,  // CyberDeck double-chamfered tactical trigger
    ADPTTShapeOrb = 3,      // Aurora luminous breathing orb
};

typedef NS_ENUM(NSInteger, ADKeyShape) {
    ADKeyShapeRounded = 0,        // Classic raised rounded keycap
    ADKeyShapeCircle = 1,         // TapeDeck 34pt concave micro-switch / Aurora 46pt bubble
    ADKeyShapeVerticalPaddle = 2, // TapeDeck 66x136pt mechanical paddle with top LED dot
    ADKeyShapeChamfer = 3,        // CyberDeck 45-degree chamfered polygon
    ADKeyShapeCapsule = 4,        // Aurora full-rounded stadium pill
    ADKeyShapeSegmentLeft = 5,    // Classic slim 3-segment toolbar left
    ADKeyShapeSegmentMid = 6,     // Classic slim 3-segment toolbar middle
    ADKeyShapeSegmentRight = 7,   // Classic slim 3-segment toolbar right
};

typedef NS_ENUM(NSInteger, ADVectorGlyph) {
    ADVectorGlyphNone = 0,
    ADVectorGlyphComma = 1,
    ADVectorGlyphPeriod = 2,
    ADVectorGlyphReconnect = 3,
    ADVectorGlyphBackspace = 4,
    ADVectorGlyphEnter = 5,
    ADVectorGlyphArrowUp = 6,
    ADVectorGlyphArrowDown = 7,
    ADVectorGlyphArrowLeft = 8,
    ADVectorGlyphArrowRight = 9,
    ADVectorGlyphCamera = 10,
    ADVectorGlyphUndo = 11,
};

typedef NS_ENUM(NSInteger, ADCardRole) {
    ADCardRoleStatus = 0,
    ADCardRoleLog = 1,
    ADCardRoleOverlay = 2,
};

@class ADPTTButton;

@protocol ADPTTButtonTrackingDelegate <NSObject>
- (void)pttButtonDidBeginTouch:(ADPTTButton *)button;
- (void)pttButton:(ADPTTButton *)button didSlideWithVerticalDistance:(CGFloat)dy;
- (void)pttButtonDidEndTouch:(ADPTTButton *)button withVerticalDistance:(CGFloat)dy;
- (void)pttButtonDidCancelTouch:(ADPTTButton *)button;
@end

/// Shared helper to construct arbitrary 45-degree chamfered polygons.
UIBezierPath *ADChamferedRectPath(CGRect rect, CGFloat tl, CGFloat tr, CGFloat br, CGFloat bl);

@interface ADStatusDotView : UIView
@property (nonatomic, strong) UIColor *dotColor;
@property (nonatomic, assign) BOOL showGlow;
@end

@interface ADThemedCardView : UIView
@property (nonatomic, strong) ADTheme *theme;
@property (nonatomic, assign) ADCardRole cardRole;
@property (nonatomic, assign) CGFloat chamferTL;
@property (nonatomic, assign) CGFloat chamferTR;
@property (nonatomic, assign) CGFloat chamferBR;
@property (nonatomic, assign) CGFloat chamferBL;
@end

@interface ADMeterView : UIView
@property (nonatomic, strong) ADTheme *theme;
@property (nonatomic, assign) float level;      // 0.0 .. 1.0
@property (nonatomic, assign) BOOL peakWarning; // YES on clip / hot peak
@property (nonatomic, assign) BOOL active;      // YES while recording
@end

@interface ADKeyButton : UIButton
@property (nonatomic, strong) ADTheme *theme;
@property (nonatomic, assign) ADKeyShape keyShape;
@property (nonatomic, assign) ADVectorGlyph vectorGlyph;
@property (nonatomic, assign) BOOL primaryKey;    // Backspace / Enter emphasis
@property (nonatomic, assign) BOOL accentKey;     // Extra confirm weight (e.g. CyberDeck Enter)
@property (nonatomic, assign) BOOL mutedKey;      // Quieter chrome (e.g. reconnect)
@property (nonatomic, assign) BOOL verticalLayout;// Icon stacked above label (TapeDeck paddles)
@property (nonatomic, assign) BOOL symbolOnly;    // Pure centered vector glyph (micro switches / bubbles)
@property (nonatomic, copy) NSString *tagPrefix;  // Optional prefix tag (e.g. "F1", "F2", "SYNC")
@property (nonatomic, copy) NSString *labelText;  // Label beside/below glyph
@property (nonatomic, assign) CGFloat glyphSize;
@property (nonatomic, assign) CGFloat labelSize;
@property (nonatomic, assign) CGFloat chamferTL;
@property (nonatomic, assign) CGFloat chamferTR;
@property (nonatomic, assign) CGFloat chamferBR;
@property (nonatomic, assign) CGFloat chamferBL;
@end

@interface ADPTTButton : UIButton
@property (nonatomic, weak) id<ADPTTButtonTrackingDelegate> trackingDelegate;
@property (nonatomic, strong) ADTheme *theme;
@property (nonatomic, assign) ADPTTShape pttShape;
@property (nonatomic, assign) ADPTTVisualState visualState;
@property (nonatomic, copy) NSString *mainText;
@property (nonatomic, copy) NSString *subText;
@property (nonatomic, assign) CGFloat cancelProgress; // 0.0 .. 1.0 tint toward danger red
@property (nonatomic, assign) float audioLevel;       // 0.0 .. 1.0 drives orb ripples
@property (nonatomic, assign) BOOL recordingActive;
- (void)startAmbientAnimationIfNeeded;
- (void)stopAmbientAnimations;
@end

@interface ADThemeSwatchView : UIView
@property (nonatomic, assign) ADThemeLayoutStyle layoutStyle;
@property (nonatomic, strong) NSArray *colors;
@property (nonatomic, assign) CGFloat cornerRadius;
@property (nonatomic, strong) UIColor *borderColor;
@end
