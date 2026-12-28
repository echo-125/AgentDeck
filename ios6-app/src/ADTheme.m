//
//  ADTheme.m — 4 heterogeneous layout themes built solely with iOS 6
//  CoreGraphics / UIKit primitives.
//

#import "ADTheme.h"

static UIColor *ADHex(uint32_t hex, CGFloat alpha) {
    CGFloat r = ((hex >> 16) & 0xFF) / 255.0;
    CGFloat g = ((hex >> 8) & 0xFF) / 255.0;
    CGFloat b = (hex & 0xFF) / 255.0;
    return [UIColor colorWithRed:r green:g blue:b alpha:alpha];
}

static UIFont *ADSafeMonoFont(CGFloat size, BOOL bold) {
    NSString *name = bold ? @"Menlo-Bold" : @"Menlo-Regular";
    UIFont *f = [UIFont fontWithName:name size:size];
    if (f == nil) {
        f = [UIFont fontWithName:(bold ? @"Courier-Bold" : @"Courier") size:size];
    }
    if (f == nil) {
        f = bold ? [UIFont boldSystemFontOfSize:size] : [UIFont systemFontOfSize:size];
    }
    return f;
}

static UIFont *ADSafeSansFont(CGFloat size, BOOL bold) {
    NSString *name = bold ? @"HelveticaNeue-Bold" : @"HelveticaNeue";
    UIFont *f = [UIFont fontWithName:name size:size];
    if (f == nil) {
        f = bold ? [UIFont boldSystemFontOfSize:size] : [UIFont systemFontOfSize:size];
    }
    return f;
}

@implementation ADTheme

- (UIFont *)statusFont:(CGFloat)size bold:(BOOL)bold {
    return self.useMonospaceStatus ? ADSafeMonoFont(size, bold) : ADSafeSansFont(size, bold);
}

- (UIFont *)bodyFont:(CGFloat)size bold:(BOOL)bold {
    return ADSafeSansFont(size, bold);
}

- (UIFont *)monoFont:(CGFloat)size bold:(BOOL)bold {
    return ADSafeMonoFont(size, bold);
}

- (UIFont *)keyFont:(CGFloat)size bold:(BOOL)bold {
    return self.useMonospaceKeys ? ADSafeMonoFont(size, bold) : ADSafeSansFont(size, bold);
}

- (UIImage *)navigationBarBackgroundImage {
    CGSize sz = CGSizeMake(1.0, 44.0);
    UIGraphicsBeginImageContextWithOptions(sz, YES, 0.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();

    NSArray *colors = nil;
    CGFloat locs[3];
    if (self.navMidColor != nil) {
        colors = @[
            (id)self.navTopColor.CGColor,
            (id)self.navMidColor.CGColor,
            (id)self.navBottomColor.CGColor,
        ];
        locs[0] = 0.0; locs[1] = 0.5; locs[2] = 1.0;
    } else {
        colors = @[
            (id)self.navTopColor.CGColor,
            (id)self.navBottomColor.CGColor,
        ];
        locs[0] = 0.0; locs[1] = 1.0;
    }

    CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, locs);
    CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(0, sz.height), 0);
    CGGradientRelease(grad);
    CGColorSpaceRelease(cs);

    if (self.navGlossy) {
        CGContextSetFillColorWithColor(ctx, ADHex(0xFFFFFF, 0.14).CGColor);
        CGContextFillRect(ctx, CGRectMake(0, 0, sz.width, sz.height * 0.48));
    }

    if (self.navHighlightColor != nil) {
        CGContextSetFillColorWithColor(ctx, self.navHighlightColor.CGColor);
        CGContextFillRect(ctx, CGRectMake(0, 0, sz.width, 1.0));
    }

    CGFloat borderH = (self.layoutStyle == ADThemeLayoutTapeDeck) ? 1.5 : 1.0;
    CGContextSetFillColorWithColor(ctx, self.navBorderColor.CGColor);
    CGContextFillRect(ctx, CGRectMake(0, sz.height - borderH, sz.width, borderH));

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img resizableImageWithCapInsets:UIEdgeInsetsMake(0, 0, 0, 0)];
}

- (UIImage *)renderBackgroundImageForSize:(CGSize)size {
    if (size.width < 1.0 || size.height < 1.0) return nil;
    UIGraphicsBeginImageContextWithOptions(size, YES, 0.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();

    NSArray *colors = @[
        (id)self.bgTopColor.CGColor,
        (id)self.bgBottomColor.CGColor,
    ];
    CGFloat locs[2] = { 0.0, 1.0 };
    CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, locs);
    CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(0, size.height), 0);
    CGGradientRelease(grad);

    if (self.layoutStyle == ADThemeLayoutClassic || self.layoutStyle == ADThemeLayoutClassicPlus) {
        // Subtle iOS 6 vertical pinstripe texture.
        CGContextSetFillColorWithColor(ctx, ADHex(0x6D7C93, 0.065).CGColor);
        for (CGFloat x = 0; x < size.width; x += 7.0) {
            CGContextFillRect(ctx, CGRectMake(x, 0, 2.0, size.height));
        }
    } else if (self.layoutStyle == ADThemeLayoutCyberDeck) {
        // OLED black tactical grid + crisp CRT scanlines + faint corner glow.
        NSArray *glow = @[ (id)ADHex(0x00E676, 0.09).CGColor, (id)ADHex(0x00E676, 0.0).CGColor ];
        CGGradientRef gg = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)glow, locs);
        CGPoint gp = CGPointMake(size.width * 0.5, size.height * 0.85);
        CGContextDrawRadialGradient(ctx, gg, gp, 0, gp, size.width * 0.85, 0);
        CGGradientRelease(gg);

        CGContextSetFillColorWithColor(ctx, ADHex(0x00E676, 0.036).CGColor);
        for (CGFloat y = 0; y < size.height; y += 3.0) {
            CGContextFillRect(ctx, CGRectMake(0, y, size.width, 1.0));
        }
        CGContextSetStrokeColorWithColor(ctx, ADHex(0x00E676, 0.065).CGColor);
        CGContextSetLineWidth(ctx, 1.0);
        for (CGFloat x = 0; x < size.width; x += 40.0) {
            CGContextMoveToPoint(ctx, x + 0.5, 0);
            CGContextAddLineToPoint(ctx, x + 0.5, size.height);
        }
        for (CGFloat y = 0; y < size.height; y += 40.0) {
            CGContextMoveToPoint(ctx, 0, y + 0.5);
            CGContextAddLineToPoint(ctx, size.width, y + 0.5);
        }
        CGContextStrokePath(ctx);
    } else if (self.layoutStyle == ADThemeLayoutTapeDeck) {
        // Braun / TE warm matte dot grid + machined deck recess line.
        CGContextSetFillColorWithColor(ctx, ADHex(0x1F2124, 0.06).CGColor);
        for (CGFloat y = 10.0; y < size.height; y += 14.0) {
            for (CGFloat x = 10.0; x < size.width; x += 14.0) {
                CGContextFillRect(ctx, CGRectMake(x, y, 1.0, 1.0));
            }
        }
        // Subtle horizontal panel seam separating micro switches from console deck.
        CGFloat seamY = 191.5;
        if (size.height > seamY + 60.0) {
            CGContextSetFillColorWithColor(ctx, ADHex(0x1F2124, 0.14).CGColor);
            CGContextFillRect(ctx, CGRectMake(10.0, seamY, size.width - 20.0, 1.0));
            CGContextSetFillColorWithColor(ctx, ADHex(0xFFFFFF, 0.45).CGColor);
            CGContextFillRect(ctx, CGRectMake(10.0, seamY + 1.0, size.width - 20.0, 1.0));
        }
    } else if (self.layoutStyle == ADThemeLayoutAuroraOrb) {
        // Deep indigo-to-midnight-violet atmospheric aurora blooms behind orb stage.
        NSArray *c1 = @[ (id)ADHex(0x22D3EE, 0.24).CGColor, (id)ADHex(0x22D3EE, 0.0).CGColor ];
        CGGradientRef g1 = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)c1, locs);
        CGPoint p1 = CGPointMake(size.width * 0.82, size.height * 0.12);
        CGContextDrawRadialGradient(ctx, g1, p1, 0, p1, size.width * 0.72, 0);
        CGGradientRelease(g1);

        NSArray *c2 = @[ (id)ADHex(0x8B5CF6, 0.28).CGColor, (id)ADHex(0x8B5CF6, 0.0).CGColor ];
        CGGradientRef g2 = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)c2, locs);
        CGPoint p2 = CGPointMake(size.width * 0.16, size.height * 0.68);
        CGContextDrawRadialGradient(ctx, g2, p2, 0, p2, size.width * 0.76, 0);
        CGGradientRelease(g2);

        NSArray *c3 = @[ (id)ADHex(0x38BDF8, 0.22).CGColor, (id)ADHex(0x38BDF8, 0.0).CGColor ];
        CGGradientRef g3 = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)c3, locs);
        CGPoint p3 = CGPointMake(size.width * 0.50, size.height * 0.73);
        CGContextDrawRadialGradient(ctx, g3, p3, 0, p3, size.width * 0.58, 0);
        CGGradientRelease(g3);
    }

    CGColorSpaceRelease(cs);
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

- (void)applyToNavigationController:(UINavigationController *)nav
                     navigationItem:(UINavigationItem *)item {
    if (nav == nil) return;
    UINavigationBar *bar = nav.navigationBar;
    bar.barStyle = self.isDark ? UIBarStyleBlack : UIBarStyleDefault;
    bar.tintColor = self.navButtonTint;
    UIImage *bg = [self navigationBarBackgroundImage];
    [bar setBackgroundImage:bg forBarMetrics:UIBarMetricsDefault];

    if ([bar respondsToSelector:@selector(setShadowImage:)]) {
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(1, 1), NO, 0);
        UIImage *empty = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        [bar setShadowImage:empty];
    }

    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    [attrs setObject:self.navTitleColor forKey:UITextAttributeTextColor];
    [attrs setObject:[self statusFont:18.0 bold:YES] forKey:UITextAttributeFont];
    if (self.navTitleShadowColor != nil) {
        [attrs setObject:self.navTitleShadowColor forKey:UITextAttributeTextShadowColor];
        BOOL classicBar = (self.layoutStyle == ADThemeLayoutClassic || self.layoutStyle == ADThemeLayoutClassicPlus);
        CGFloat offY = self.isDark ? 0.0 : (classicBar ? -1.0 : 0.0);
        [attrs setObject:[NSValue valueWithUIOffset:UIOffsetMake(0.0, offY)]
                  forKey:UITextAttributeTextShadowOffset];
    } else {
        [attrs setObject:[UIColor clearColor] forKey:UITextAttributeTextShadowColor];
        [attrs setObject:[NSValue valueWithUIOffset:UIOffsetZero]
                  forKey:UITextAttributeTextShadowOffset];
    }
    bar.titleTextAttributes = attrs;

    // On iOS 6, changing titleTextAttributes on a live bar does not always
    // recolor the existing title label immediately; keep an explicit titleView
    // label so switching Classic (white) <-> Studio (dark charcoal) updates instantly.
    if (item != nil && item.title.length > 0) {
        UILabel *titleLbl = [item.titleView isKindOfClass:[UILabel class]]
            ? (UILabel *)item.titleView
            : [[UILabel alloc] initWithFrame:CGRectZero];
        titleLbl.backgroundColor = [UIColor clearColor];
        titleLbl.textAlignment = NSTextAlignmentCenter;
        titleLbl.text = item.title;
        titleLbl.font = [self statusFont:18.0 bold:YES];
        titleLbl.textColor = self.navTitleColor;
        if (self.navTitleShadowColor != nil) {
            titleLbl.shadowColor = self.navTitleShadowColor;
            BOOL classicBar = (self.layoutStyle == ADThemeLayoutClassic || self.layoutStyle == ADThemeLayoutClassicPlus);
            CGFloat offY = self.isDark ? 0.0 : (classicBar ? -1.0 : 0.0);
            titleLbl.shadowOffset = CGSizeMake(0.0, offY);
        } else {
            titleLbl.shadowColor = [UIColor clearColor];
            titleLbl.shadowOffset = CGSizeZero;
        }
        [titleLbl sizeToFit];
        item.titleView = titleLbl;
    }

    NSDictionary *btnAttrs = @{
        UITextAttributeTextColor: self.navButtonTextColor,
        UITextAttributeTextShadowColor: self.navTitleShadowColor ?: [UIColor clearColor],
        UITextAttributeTextShadowOffset: [NSValue valueWithUIOffset:UIOffsetMake(0.0, self.isDark ? 0.0 : -0.5)],
        UITextAttributeFont: [self bodyFont:12.0 bold:YES],
    };
    if (item != nil) {
        if (item.leftBarButtonItem != nil) {
            item.leftBarButtonItem.tintColor = self.navButtonTint;
            [item.leftBarButtonItem setTitleTextAttributes:btnAttrs forState:UIControlStateNormal];
        }
        if (item.rightBarButtonItem != nil) {
            item.rightBarButtonItem.tintColor = self.navDoneButtonTint ?: self.navButtonTint;
            [item.rightBarButtonItem setTitleTextAttributes:btnAttrs forState:UIControlStateNormal];
        }
    }

    [[UIApplication sharedApplication] setStatusBarStyle:self.statusBarStyle animated:YES];
}

#pragma mark - 4 Built-in Heterogeneous Themes

+ (ADTheme *)classicTheme {
    ADTheme *t = [[ADTheme alloc] init];
    t.themeId = @"classic";
    t.name = @"经典拟物";
    t.summary = @"经典蓝灰栏与立体堆叠布局";
    t.previewColors = @[ ADHex(0xDCE1E8, 1), ADHex(0xFFFFFF, 1), ADHex(0x2878DB, 1), ADHex(0x32A852, 1) ];

    t.isDark = NO;
    t.statusBarStyle = UIStatusBarStyleDefault;
    t.layoutStyle = ADThemeLayoutClassic;
    t.cardStyle = ADCardStyleSkeuo;
    t.keyStyle = ADKeyButtonStyleSkeuo;
    t.meterStyle = ADMeterStyleSmooth;

    t.bgTopColor = ADHex(0xE8ECF2, 1.0);
    t.bgBottomColor = ADHex(0xD3DAE4, 1.0);

    t.navTopColor = ADHex(0xB2BFD0, 1.0);
    t.navMidColor = ADHex(0x889AB2, 1.0);
    t.navBottomColor = ADHex(0x6D83A1, 1.0);
    t.navHighlightColor = ADHex(0xD4DCE6, 1.0);
    t.navBorderColor = ADHex(0x2D3642, 1.0);
    t.navTitleColor = ADHex(0xFFFFFF, 1.0);
    t.navTitleShadowColor = ADHex(0x2F3B4D, 0.75);
    t.navButtonTint = ADHex(0x5E7796, 1.0);
    t.navDoneButtonTint = ADHex(0x3673C9, 1.0);
    t.navButtonTextColor = ADHex(0xFFFFFF, 1.0);
    t.navGlossy = YES;

    t.cardBgColor = ADHex(0xFFFFFF, 1.0);
    t.cardAltBgColor = ADHex(0xF6F8FA, 1.0);
    t.cardBorderColor = ADHex(0xC2C8D2, 1.0);
    t.cardCornerRadius = 10.0;
    t.cardBorderWidth = 1.0;
    t.cardShadowOpacity = 0.14;
    t.cardShadowRadius = 1.5;
    t.cardShadowOffset = CGSizeMake(0.0, 1.0);
    t.cardShadowColor = ADHex(0x2B374A, 1.0);
    t.dividerColor = ADHex(0xE2E6EC, 1.0);

    t.textPrimary = ADHex(0x1E2530, 1.0);
    t.textSecondary = ADHex(0x4E5A6A, 1.0);
    t.textMuted = ADHex(0x707C8C, 1.0);
    t.useMonospaceStatus = NO;
    t.useMonospaceKeys = NO;

    t.connectedColor = ADHex(0x24914A, 1.0);
    t.recordingColor = ADHex(0xD63830, 1.0);
    t.warningColor = ADHex(0xD47B15, 1.0);
    t.offlineColor = ADHex(0x7E8794, 1.0);
    t.accentColor = ADHex(0x2878DB, 1.0);

    t.pillOkBg = ADHex(0xE6F6EC, 1.0);
    t.pillOkBorder = ADHex(0x9CD4AF, 1.0);
    t.pillWarnBg = ADHex(0xFDF3E3, 1.0);
    t.pillWarnBorder = ADHex(0xE8C48B, 1.0);
    t.pillOffBg = ADHex(0xF0F2F5, 1.0);
    t.pillOffBorder = ADHex(0xCFD5DE, 1.0);

    t.meterTrackBg = ADHex(0xE2E6EC, 1.0);
    t.meterTrackBorder = ADHex(0xC5CCD6, 1.0);
    t.meterLowColor = ADHex(0x2DA656, 1.0);
    t.meterMidColor = ADHex(0xE09C24, 1.0);
    t.meterPeakColor = ADHex(0xD93832, 1.0);

    t.keyTopColor = ADHex(0xFFFFFF, 1.0);
    t.keyBottomColor = ADHex(0xE4E8EE, 1.0);
    t.keyHighlightTopColor = ADHex(0xD8E4F4, 1.0);
    t.keyHighlightBottomColor = ADHex(0xBFD0E8, 1.0);
    t.keyBorderColor = ADHex(0xAEB6C2, 1.0);
    t.keyTextColor = ADHex(0x223044, 1.0);
    t.keySymbolColor = ADHex(0x1E5FB4, 1.0);
    t.keyShadowColor = ADHex(0x1C2738, 0.16);
    t.keyMutedTopColor = ADHex(0xF4F6F9, 1.0);
    t.keyMutedBottomColor = ADHex(0xE3E7ED, 1.0);
    t.keyCornerRadius = 8.0;
    t.keyBorderWidth = 1.0;

    t.pttIdleTop = ADHex(0x4D8EE8, 1.0);
    t.pttIdleBottom = ADHex(0x1F61C0, 1.0);
    t.pttIdleBorder = ADHex(0x184B96, 1.0);
    t.pttIdleText = ADHex(0xFFFFFF, 1.0);
    t.pttIdleGlow = ADHex(0x1F61C0, 1.0);
    t.pttRecTop = ADHex(0xE35449, 1.0);
    t.pttRecBottom = ADHex(0xB82B22, 1.0);
    t.pttRecBorder = ADHex(0x8E1E17, 1.0);
    t.pttRecText = ADHex(0xFFFFFF, 1.0);
    t.pttCancelTop = ADHex(0xE53935, 1.0);
    t.pttCancelBottom = ADHex(0xB71C1C, 1.0);
    t.pttCancelBorder = ADHex(0x7F1010, 1.0);
    t.pttCancelText = ADHex(0xFFFFFF, 1.0);
    t.pttCornerRadius = 10.0;
    t.pttBorderWidth = 1.0;
    t.pttShadowOpacity = 0.25;
    t.pttShadowRadius = 3.0;
    t.pttShadowOffset = CGSizeMake(0.0, 2.0);

    t.tableSeparatorColor = ADHex(0xD4D8DF, 1.0);
    t.tableCellSelectedColor = ADHex(0xD4E3FA, 1.0);
    t.tableHeaderColor = ADHex(0x4A576A, 1.0);
    t.tableFooterColor = ADHex(0x5B6675, 1.0);
    return t;
}

+ (ADTheme *)studioTheme {
    ADTheme *t = [[ADTheme alloc] init];
    t.themeId = @"studio";
    t.name = @"工业随身听";
    t.summary = @"暖灰转盘与竖向双拨片";
    t.previewColors = @[ ADHex(0xE6E3DB, 1), ADHex(0x212722, 1), ADHex(0xE84A27, 1), ADHex(0x1F2124, 1) ];

    t.isDark = NO;
    t.statusBarStyle = UIStatusBarStyleDefault;
    t.layoutStyle = ADThemeLayoutTapeDeck;
    t.cardStyle = ADCardStyleMechanical;
    t.keyStyle = ADKeyButtonStyleMechanical;
    t.meterStyle = ADMeterStyleRing;

    t.bgTopColor = ADHex(0xE7E4DC, 1.0);
    t.bgBottomColor = ADHex(0xD8D3C7, 1.0);

    t.navTopColor = ADHex(0xDBD7CC, 1.0);
    t.navMidColor = nil;
    t.navBottomColor = ADHex(0xCFCAB8, 1.0);
    t.navHighlightColor = ADHex(0xF3F1EB, 1.0);
    t.navBorderColor = ADHex(0x1F2124, 1.0);
    t.navTitleColor = ADHex(0x1F2124, 1.0);
    t.navTitleShadowColor = nil;
    t.navButtonTint = ADHex(0x636058, 1.0);
    t.navDoneButtonTint = ADHex(0xE84A27, 1.0);
    t.navButtonTextColor = ADHex(0xFFFFFF, 1.0);
    t.navGlossy = NO;

    t.cardBgColor = ADHex(0xF4F2EC, 1.0);
    t.cardAltBgColor = ADHex(0xEAE7DF, 1.0);
    t.cardBorderColor = ADHex(0x232528, 1.0);
    t.cardCornerRadius = 5.0;
    t.cardBorderWidth = 1.5;
    t.cardShadowOpacity = 1.0;
    t.cardShadowRadius = 0.0;
    t.cardShadowOffset = CGSizeMake(2.0, 2.0);
    t.cardShadowColor = ADHex(0xBDB8AA, 1.0);
    t.dividerColor = ADHex(0xC6C0B2, 1.0);

    t.lcdBgColor = ADHex(0x1E2520, 1.0);
    t.lcdBorderColor = ADHex(0x0E120F, 1.0);
    t.lcdTextColor = ADHex(0xD5ECC9, 1.0);
    t.lcdMutedColor = ADHex(0x95B88E, 1.0);

    t.textPrimary = ADHex(0x1F2124, 1.0);
    t.textSecondary = ADHex(0x4D4B45, 1.0);
    t.textMuted = ADHex(0x6F6B62, 1.0);
    t.useMonospaceStatus = YES;
    t.useMonospaceKeys = NO;

    t.connectedColor = ADHex(0x36B363, 1.0);
    t.recordingColor = ADHex(0xE84A27, 1.0);
    t.warningColor = ADHex(0xE09C24, 1.0);
    t.offlineColor = ADHex(0x7A7770, 1.0);
    t.accentColor = ADHex(0xE84A27, 1.0);

    t.pillOkBg = ADHex(0x1A3323, 1.0);
    t.pillOkBorder = ADHex(0x4ADE80, 0.85);
    t.pillWarnBg = ADHex(0x382A12, 1.0);
    t.pillWarnBorder = ADHex(0xF5B700, 0.85);
    t.pillOffBg = ADHex(0x2B2320, 1.0);
    t.pillOffBorder = ADHex(0xE86A4A, 0.85);

    t.meterTrackBg = ADHex(0xB8B2A4, 0.65);
    t.meterTrackBorder = ADHex(0x232528, 0.35);
    t.meterLowColor = ADHex(0x34A853, 1.0);
    t.meterMidColor = ADHex(0xF0A500, 1.0);
    t.meterPeakColor = ADHex(0xE84A27, 1.0);

    t.keyTopColor = ADHex(0xFAF9F5, 1.0);
    t.keyBottomColor = ADHex(0xEAE7DE, 1.0);
    t.keyHighlightTopColor = ADHex(0xDFDBD1, 1.0);
    t.keyHighlightBottomColor = ADHex(0xD3CFC4, 1.0);
    t.keyBorderColor = ADHex(0x232528, 1.0);
    t.keyTextColor = ADHex(0x1F2124, 1.0);
    t.keySymbolColor = ADHex(0xE84A27, 1.0);
    t.keyShadowColor = ADHex(0x232528, 1.0);
    t.keyMutedTopColor = ADHex(0xDDDAD1, 1.0);
    t.keyMutedBottomColor = ADHex(0xCECAC0, 1.0);
    t.keyCornerRadius = 6.0;
    t.keyBorderWidth = 1.5;

    t.pttIdleTop = ADHex(0xF25C38, 1.0);
    t.pttIdleBottom = ADHex(0xD83D1B, 1.0);
    t.pttIdleBorder = ADHex(0x1F2124, 1.0);
    t.pttIdleText = ADHex(0xFFFFFF, 1.0);
    t.pttIdleGlow = ADHex(0x1F2124, 1.0);
    t.pttRecTop = ADHex(0x2E3136, 1.0);
    t.pttRecBottom = ADHex(0x1B1D20, 1.0);
    t.pttRecBorder = ADHex(0xE84A27, 1.0);
    t.pttRecText = ADHex(0xFF704D, 1.0);
    t.pttCancelTop = ADHex(0xE53935, 1.0);
    t.pttCancelBottom = ADHex(0xB71C1C, 1.0);
    t.pttCancelBorder = ADHex(0x1F2124, 1.0);
    t.pttCancelText = ADHex(0xFFFFFF, 1.0);
    t.pttCornerRadius = 66.0;
    t.pttBorderWidth = 2.0;
    t.pttShadowOpacity = 1.0;
    t.pttShadowRadius = 0.0;
    t.pttShadowOffset = CGSizeMake(0.0, 3.0);

    t.tableSeparatorColor = ADHex(0xCBC6BA, 1.0);
    t.tableCellSelectedColor = ADHex(0xF4DDD6, 1.0);
    t.tableHeaderColor = ADHex(0x232528, 1.0);
    t.tableFooterColor = ADHex(0x636058, 1.0);
    return t;
}

+ (ADTheme *)terminalTheme {
    ADTheme *t = [[ADTheme alloc] init];
    t.themeId = @"terminal";
    t.name = @"赛博战术台";
    t.summary = @"纯黑切角台与荧光遥测面板";
    t.previewColors = @[ ADHex(0x050907, 1), ADHex(0x0D1914, 1), ADHex(0x00E676, 1), ADHex(0x00E5FF, 1) ];

    t.isDark = YES;
    t.statusBarStyle = UIStatusBarStyleBlackOpaque;
    t.layoutStyle = ADThemeLayoutCyberDeck;
    t.cardStyle = ADCardStyleWire;
    t.keyStyle = ADKeyButtonStyleWire;
    t.meterStyle = ADMeterStyleSegmentedLED;

    t.bgTopColor = ADHex(0x030705, 1.0);
    t.bgBottomColor = ADHex(0x08110C, 1.0);

    t.navTopColor = ADHex(0x09130E, 1.0);
    t.navMidColor = nil;
    t.navBottomColor = ADHex(0x060C09, 1.0);
    t.navHighlightColor = ADHex(0x185235, 0.65);
    t.navBorderColor = ADHex(0x00E676, 0.80);
    t.navTitleColor = ADHex(0x47FFA4, 1.0);
    t.navTitleShadowColor = ADHex(0x00E676, 0.45);
    t.navButtonTint = ADHex(0x133828, 1.0);
    t.navDoneButtonTint = ADHex(0x1B5439, 1.0);
    t.navButtonTextColor = ADHex(0x75FFBD, 1.0);
    t.navGlossy = NO;

    t.cardBgColor = ADHex(0x0B1611, 0.96);
    t.cardAltBgColor = ADHex(0x102018, 0.96);
    t.cardBorderColor = ADHex(0x1FB36F, 0.90);
    t.cardCornerRadius = 0.0;
    t.cardBorderWidth = 1.2;
    t.cardShadowOpacity = 0.30;
    t.cardShadowRadius = 4.0;
    t.cardShadowOffset = CGSizeZero;
    t.cardShadowColor = ADHex(0x00E676, 1.0);
    t.dividerColor = ADHex(0x1F6E48, 0.85);

    // Brightened OLED-friendly contrast for primary, secondary, and muted text.
    t.textPrimary = ADHex(0xDBFFED, 1.0);
    t.textSecondary = ADHex(0x88F0BD, 1.0);
    t.textMuted = ADHex(0x66BD92, 1.0);
    t.useMonospaceStatus = YES;
    t.useMonospaceKeys = YES;

    t.connectedColor = ADHex(0x00E676, 1.0);
    t.recordingColor = ADHex(0xFF4766, 1.0);
    t.warningColor = ADHex(0xFFC107, 1.0);
    t.offlineColor = ADHex(0x6D8C7D, 1.0);
    t.accentColor = ADHex(0x00E5FF, 1.0);

    t.pillOkBg = ADHex(0x09291B, 1.0);
    t.pillOkBorder = ADHex(0x00E676, 0.95);
    t.pillWarnBg = ADHex(0x2B1F07, 1.0);
    t.pillWarnBorder = ADHex(0xFFC107, 0.95);
    t.pillOffBg = ADHex(0x1A1012, 1.0);
    t.pillOffBorder = ADHex(0xFF5270, 0.85);

    t.meterTrackBg = ADHex(0x122A1F, 1.0);
    t.meterTrackBorder = ADHex(0x1F6B48, 1.0);
    t.meterLowColor = ADHex(0x00E676, 1.0);
    t.meterMidColor = ADHex(0x00E5FF, 1.0);
    t.meterPeakColor = ADHex(0xFF3D57, 1.0);

    t.keyTopColor = ADHex(0x0E1D16, 1.0);
    t.keyBottomColor = ADHex(0x09130E, 1.0);
    t.keyHighlightTopColor = ADHex(0x12472E, 1.0);
    t.keyHighlightBottomColor = ADHex(0x0B3321, 1.0);
    t.keyBorderColor = ADHex(0x00E676, 0.82);
    t.keyTextColor = ADHex(0xC2FFE0, 1.0);
    t.keySymbolColor = ADHex(0x00E5FF, 1.0);
    t.keyShadowColor = ADHex(0x00E676, 0.28);
    t.keyMutedTopColor = ADHex(0x0D1813, 1.0);
    t.keyMutedBottomColor = ADHex(0x09110D, 1.0);
    t.keyCornerRadius = 2.0;
    t.keyBorderWidth = 1.2;

    t.pttIdleTop = ADHex(0x0F2B1F, 1.0);
    t.pttIdleBottom = ADHex(0x071710, 1.0);
    t.pttIdleBorder = ADHex(0x00E676, 1.0);
    t.pttIdleText = ADHex(0x63FFB2, 1.0);
    t.pttIdleGlow = ADHex(0x00E676, 1.0);
    t.pttRecTop = ADHex(0x360E16, 1.0);
    t.pttRecBottom = ADHex(0x1F070C, 1.0);
    t.pttRecBorder = ADHex(0xFF3D57, 1.0);
    t.pttRecText = ADHex(0xFF8095, 1.0);
    t.pttCancelTop = ADHex(0x4F0E0E, 1.0);
    t.pttCancelBottom = ADHex(0x2D0707, 1.0);
    t.pttCancelBorder = ADHex(0xFF4444, 1.0);
    t.pttCancelText = ADHex(0xFFAAAA, 1.0);
    t.pttCornerRadius = 0.0;
    t.pttBorderWidth = 1.6;
    t.pttShadowOpacity = 0.45;
    t.pttShadowRadius = 6.0;
    t.pttShadowOffset = CGSizeZero;

    t.tableSeparatorColor = ADHex(0x1B573B, 1.0);
    t.tableCellSelectedColor = ADHex(0x14422D, 1.0);
    t.tableHeaderColor = ADHex(0x39FF9C, 1.0);
    t.tableFooterColor = ADHex(0x72C49B, 1.0);
    return t;
}

+ (ADTheme *)auroraTheme {
    ADTheme *t = [[ADTheme alloc] init];
    t.themeId = @"aurora";
    t.name = @"极光光球";
    t.summary = @"深靛发光球与跑道胶囊按钮";
    t.previewColors = @[ ADHex(0x0B1130, 1), ADHex(0x1B2752, 1), ADHex(0x2CD4E8, 1), ADHex(0x8B5CF6, 1) ];

    t.isDark = YES;
    t.statusBarStyle = UIStatusBarStyleBlackOpaque;
    t.layoutStyle = ADThemeLayoutAuroraOrb;
    t.cardStyle = ADCardStyleGlass;
    t.keyStyle = ADKeyButtonStyleGlass;
    t.meterStyle = ADMeterStyleGlowPill;

    t.bgTopColor = ADHex(0x090F2D, 1.0);
    t.bgBottomColor = ADHex(0x1E1245, 1.0);

    t.navTopColor = ADHex(0x121A42, 1.0);
    t.navMidColor = nil;
    t.navBottomColor = ADHex(0x0D1334, 1.0);
    t.navHighlightColor = ADHex(0x6C92FF, 0.24);
    t.navBorderColor = ADHex(0x526ED4, 0.42);
    t.navTitleColor = ADHex(0xF5F9FF, 1.0);
    t.navTitleShadowColor = ADHex(0x060A1E, 0.65);
    t.navButtonTint = ADHex(0x2A3B7A, 1.0);
    t.navDoneButtonTint = ADHex(0x4C52C8, 1.0);
    t.navButtonTextColor = ADHex(0xF0F7FF, 1.0);
    t.navGlossy = NO;

    t.cardBgColor = ADHex(0x1B2754, 0.66);
    t.cardAltBgColor = ADHex(0x223168, 0.72);
    t.cardBorderColor = ADHex(0x80A2FF, 0.34);
    t.cardCornerRadius = 16.0;
    t.cardBorderWidth = 1.0;
    t.cardShadowOpacity = 0.24;
    t.cardShadowRadius = 6.0;
    t.cardShadowOffset = CGSizeMake(0.0, 2.0);
    t.cardShadowColor = ADHex(0x050818, 1.0);
    t.dividerColor = ADHex(0x7394F2, 0.26);

    t.textPrimary = ADHex(0xF4F8FF, 1.0);
    t.textSecondary = ADHex(0xBDD0F7, 1.0);
    t.textMuted = ADHex(0x90A7DB, 1.0);
    t.useMonospaceStatus = NO;
    t.useMonospaceKeys = NO;

    t.connectedColor = ADHex(0x34E8C6, 1.0);
    t.recordingColor = ADHex(0xFB7185, 1.0);
    t.warningColor = ADHex(0xFBBF24, 1.0);
    t.offlineColor = ADHex(0x899BC9, 1.0);
    t.accentColor = ADHex(0x38BDF8, 1.0);

    t.pillOkBg = ADHex(0x0F3344, 0.78);
    t.pillOkBorder = ADHex(0x34E8C6, 0.72);
    t.pillWarnBg = ADHex(0x3C2B18, 0.78);
    t.pillWarnBorder = ADHex(0xFBBF24, 0.72);
    t.pillOffBg = ADHex(0x212D58, 0.78);
    t.pillOffBorder = ADHex(0xFB7185, 0.65);

    t.meterTrackBg = ADHex(0x16224F, 0.85);
    t.meterTrackBorder = ADHex(0x6C8EFF, 0.24);
    t.meterLowColor = ADHex(0x22D3EE, 1.0);
    t.meterMidColor = ADHex(0x818CF8, 1.0);
    t.meterPeakColor = ADHex(0xFB7185, 1.0);

    t.keyTopColor = ADHex(0x2B3D78, 0.82);
    t.keyBottomColor = ADHex(0x1B2755, 0.82);
    t.keyHighlightTopColor = ADHex(0x2B72D6, 0.94);
    t.keyHighlightBottomColor = ADHex(0x324AB8, 0.94);
    t.keyBorderColor = ADHex(0x84A8FF, 0.50);
    t.keyTextColor = ADHex(0xF2F7FF, 1.0);
    t.keySymbolColor = ADHex(0x4EE8F8, 1.0);
    t.keyShadowColor = ADHex(0x05091F, 0.42);
    t.keyMutedTopColor = ADHex(0x223062, 0.72);
    t.keyMutedBottomColor = ADHex(0x18224A, 0.72);
    t.keyCornerRadius = 25.0;
    t.keyBorderWidth = 1.0;

    t.pttIdleTop = ADHex(0x22D3EE, 1.0);
    t.pttIdleBottom = ADHex(0x6D4AFF, 1.0);
    t.pttIdleBorder = ADHex(0xA6F2FF, 0.68);
    t.pttIdleText = ADHex(0xFFFFFF, 1.0);
    t.pttIdleGlow = ADHex(0x38BDF8, 1.0);
    t.pttRecTop = ADHex(0xFB7185, 1.0);
    t.pttRecBottom = ADHex(0x9333EA, 1.0);
    t.pttRecBorder = ADHex(0xFECDD3, 0.75);
    t.pttRecText = ADHex(0xFFFFFF, 1.0);
    t.pttCancelTop = ADHex(0xEF4444, 1.0);
    t.pttCancelBottom = ADHex(0xB91C1C, 1.0);
    t.pttCancelBorder = ADHex(0xFECACA, 0.85);
    t.pttCancelText = ADHex(0xFFFFFF, 1.0);
    t.pttCornerRadius = 68.0;
    t.pttBorderWidth = 1.2;
    t.pttShadowOpacity = 0.50;
    t.pttShadowRadius = 10.0;
    t.pttShadowOffset = CGSizeMake(0.0, 0.0);

    t.tableSeparatorColor = ADHex(0x5A74D1, 0.32);
    t.tableCellSelectedColor = ADHex(0x31458C, 0.85);
    t.tableHeaderColor = ADHex(0x7CE7FA, 1.0);
    t.tableFooterColor = ADHex(0xA2B7E8, 1.0);
    return t;
}

+ (ADTheme *)classicPlusTheme {
    ADTheme *t = [ADTheme classicTheme];
    t.themeId = @"classic_plus";
    t.name = @"经典增强";
    t.summary = @"经典风格含方向键与拍照传图";
    t.previewColors = @[ ADHex(0xDCE1E8, 1), ADHex(0xFFFFFF, 1), ADHex(0x2878DB, 1), ADHex(0x1E8FA8, 1) ];
    t.layoutStyle = ADThemeLayoutClassicPlus;
    return t;
}

+ (NSArray *)allThemes {
    static NSArray *themes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        themes = @[
            [ADTheme classicTheme],
            [ADTheme classicPlusTheme],
            [ADTheme studioTheme],
            [ADTheme terminalTheme],
            [ADTheme auroraTheme],
        ];
    });
    return themes;
}

+ (ADTheme *)themeWithId:(NSString *)themeId {
    if ([themeId isKindOfClass:[NSString class]]) {
        for (ADTheme *t in [ADTheme allThemes]) {
            if ([t.themeId isEqualToString:themeId]) return t;
        }
    }
    return [ADTheme classicTheme];
}

@end
