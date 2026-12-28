//
//  ADTheme.h — visual tokens, layout archetypes, and CoreGraphics assets
//  for the 4 heterogeneous AgentDeck skins (iOS 6.1.3 safe).
//

#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, ADThemeLayoutStyle) {
    ADThemeLayoutClassic = 0,     // Stacked iOS 6 voice memo layout
    ADThemeLayoutTapeDeck = 1,    // TE TP-7 / Braun T3 central dial + dual vertical paddles + micro switches
    ADThemeLayoutCyberDeck = 2,   // Asymmetric 45-degree chamfered HUD polygons + scope + launch trigger
    ADThemeLayoutAuroraOrb = 3,   // Borderless translucent header + stadium pills + orb + satellite bubbles
    ADThemeLayoutClassicPlus = 4, // Classic iOS 6 chrome with 3x2 D-pad, undo, photo send & compact PTT
};

typedef NS_ENUM(NSInteger, ADKeyButtonStyle) {
    ADKeyButtonStyleSkeuo = 0,      // Classic iOS 6 glossy convex keycap
    ADKeyButtonStyleWire = 1,       // Cyber terminal sharp wireframe + glow
    ADKeyButtonStyleMechanical = 2, // Braun / TE tactile keycap with hard offset shadow
    ADKeyButtonStyleGlass = 3,      // Midnight aurora soft translucent rounded glass
};

typedef NS_ENUM(NSInteger, ADMeterStyle) {
    ADMeterStyleSmooth = 0,         // Classic recessed smooth gradient bar
    ADMeterStyleSegmentedLED = 1,   // Cyber terminal discrete vertical spectrum bars
    ADMeterStyleRing = 2,           // TapeDeck circular segmented LED ring around rotary dial
    ADMeterStyleGlowPill = 3,       // Aurora thin cyan->indigo->rose glowing hairline
};

typedef NS_ENUM(NSInteger, ADCardStyle) {
    ADCardStyleSkeuo = 0,
    ADCardStyleWire = 1,
    ADCardStyleMechanical = 2,
    ADCardStyleGlass = 3,
};

@interface ADTheme : NSObject

@property (nonatomic, copy) NSString *themeId;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *summary;        // Concise 10-12 chars so 320pt never truncates
@property (nonatomic, strong) NSArray *previewColors; // 4 UIColors: bg, card, primary, accent

@property (nonatomic, assign) BOOL isDark;
@property (nonatomic, assign) UIStatusBarStyle statusBarStyle;
@property (nonatomic, assign) ADThemeLayoutStyle layoutStyle;
@property (nonatomic, assign) ADCardStyle cardStyle;
@property (nonatomic, assign) ADKeyButtonStyle keyStyle;
@property (nonatomic, assign) ADMeterStyle meterStyle;

// Background
@property (nonatomic, strong) UIColor *bgTopColor;
@property (nonatomic, strong) UIColor *bgBottomColor;

// Navigation bar
@property (nonatomic, strong) UIColor *navTopColor;
@property (nonatomic, strong) UIColor *navMidColor;
@property (nonatomic, strong) UIColor *navBottomColor;
@property (nonatomic, strong) UIColor *navBorderColor;
@property (nonatomic, strong) UIColor *navHighlightColor;
@property (nonatomic, strong) UIColor *navTitleColor;
@property (nonatomic, strong) UIColor *navTitleShadowColor;
@property (nonatomic, strong) UIColor *navButtonTint;
@property (nonatomic, strong) UIColor *navDoneButtonTint;
@property (nonatomic, strong) UIColor *navButtonTextColor;
@property (nonatomic, assign) BOOL navGlossy;

// Cards
@property (nonatomic, strong) UIColor *cardBgColor;
@property (nonatomic, strong) UIColor *cardAltBgColor;
@property (nonatomic, strong) UIColor *cardBorderColor;
@property (nonatomic, assign) CGFloat cardCornerRadius;
@property (nonatomic, assign) CGFloat cardBorderWidth;
@property (nonatomic, assign) CGFloat cardShadowOpacity;
@property (nonatomic, assign) CGFloat cardShadowRadius;
@property (nonatomic, assign) CGSize cardShadowOffset;
@property (nonatomic, strong) UIColor *cardShadowColor;
@property (nonatomic, strong) UIColor *dividerColor;

// TapeDeck recessed LCD panel tokens (unused by other layouts)
@property (nonatomic, strong) UIColor *lcdBgColor;
@property (nonatomic, strong) UIColor *lcdBorderColor;
@property (nonatomic, strong) UIColor *lcdTextColor;
@property (nonatomic, strong) UIColor *lcdMutedColor;

// Text
@property (nonatomic, strong) UIColor *textPrimary;
@property (nonatomic, strong) UIColor *textSecondary;
@property (nonatomic, strong) UIColor *textMuted;
@property (nonatomic, assign) BOOL useMonospaceStatus;
@property (nonatomic, assign) BOOL useMonospaceKeys;

// Semantic accents
@property (nonatomic, strong) UIColor *connectedColor;
@property (nonatomic, strong) UIColor *recordingColor;
@property (nonatomic, strong) UIColor *warningColor;
@property (nonatomic, strong) UIColor *offlineColor;
@property (nonatomic, strong) UIColor *accentColor;

// Badges (connection pill + mode tag)
@property (nonatomic, strong) UIColor *pillOkBg;
@property (nonatomic, strong) UIColor *pillOkBorder;
@property (nonatomic, strong) UIColor *pillWarnBg;
@property (nonatomic, strong) UIColor *pillWarnBorder;
@property (nonatomic, strong) UIColor *pillOffBg;
@property (nonatomic, strong) UIColor *pillOffBorder;

// Meter
@property (nonatomic, strong) UIColor *meterTrackBg;
@property (nonatomic, strong) UIColor *meterTrackBorder;
@property (nonatomic, strong) UIColor *meterLowColor;
@property (nonatomic, strong) UIColor *meterMidColor;
@property (nonatomic, strong) UIColor *meterPeakColor;

// Key buttons
@property (nonatomic, strong) UIColor *keyTopColor;
@property (nonatomic, strong) UIColor *keyBottomColor;
@property (nonatomic, strong) UIColor *keyHighlightTopColor;
@property (nonatomic, strong) UIColor *keyHighlightBottomColor;
@property (nonatomic, strong) UIColor *keyBorderColor;
@property (nonatomic, strong) UIColor *keyTextColor;
@property (nonatomic, strong) UIColor *keySymbolColor;
@property (nonatomic, strong) UIColor *keyShadowColor;
@property (nonatomic, strong) UIColor *keyMutedTopColor;
@property (nonatomic, strong) UIColor *keyMutedBottomColor;
@property (nonatomic, assign) CGFloat keyCornerRadius;
@property (nonatomic, assign) CGFloat keyBorderWidth;

// PTT button
@property (nonatomic, strong) UIColor *pttIdleTop;
@property (nonatomic, strong) UIColor *pttIdleBottom;
@property (nonatomic, strong) UIColor *pttIdleBorder;
@property (nonatomic, strong) UIColor *pttIdleText;
@property (nonatomic, strong) UIColor *pttIdleGlow;
@property (nonatomic, strong) UIColor *pttRecTop;
@property (nonatomic, strong) UIColor *pttRecBottom;
@property (nonatomic, strong) UIColor *pttRecBorder;
@property (nonatomic, strong) UIColor *pttRecText;
@property (nonatomic, strong) UIColor *pttCancelTop;
@property (nonatomic, strong) UIColor *pttCancelBottom;
@property (nonatomic, strong) UIColor *pttCancelBorder;
@property (nonatomic, strong) UIColor *pttCancelText;
@property (nonatomic, assign) CGFloat pttCornerRadius;
@property (nonatomic, assign) CGFloat pttBorderWidth;
@property (nonatomic, assign) CGFloat pttShadowOpacity;
@property (nonatomic, assign) CGFloat pttShadowRadius;
@property (nonatomic, assign) CGSize pttShadowOffset;

// Table settings chrome
@property (nonatomic, strong) UIColor *tableSeparatorColor;
@property (nonatomic, strong) UIColor *tableCellSelectedColor;
@property (nonatomic, strong) UIColor *tableHeaderColor;
@property (nonatomic, strong) UIColor *tableFooterColor;

// Font helpers (iOS 6 safe)
- (UIFont *)statusFont:(CGFloat)size bold:(BOOL)bold;
- (UIFont *)bodyFont:(CGFloat)size bold:(BOOL)bold;
- (UIFont *)monoFont:(CGFloat)size bold:(BOOL)bold;
- (UIFont *)keyFont:(CGFloat)size bold:(BOOL)bold;

// Rendered reusable assets (iOS 6 CoreGraphics, low memory)
- (UIImage *)navigationBarBackgroundImage;
- (UIImage *)renderBackgroundImageForSize:(CGSize)size;

// Applies nav bar & status bar styling cleanly on iOS 6.
- (void)applyToNavigationController:(UINavigationController *)nav
                 navigationItem:(UINavigationItem *)item;

// Factories for the 5 built-in themes.
+ (NSArray *)allThemes;
+ (ADTheme *)themeWithId:(NSString *)themeId;
+ (ADTheme *)classicTheme;
+ (ADTheme *)classicPlusTheme;
+ (ADTheme *)studioTheme;
+ (ADTheme *)terminalTheme;
+ (ADTheme *)auroraTheme;

@end
