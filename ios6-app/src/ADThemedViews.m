//
//  ADThemedViews.m
//

#import "ADThemedViews.h"
#import <QuartzCore/QuartzCore.h>
#import <math.h>

static void ADAddRoundedRect(CGContextRef ctx, CGRect r, CGFloat radius) {
    CGPathRef p = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:radius].CGPath;
    CGContextAddPath(ctx, p);
}

UIBezierPath *ADChamferedRectPath(CGRect r, CGFloat tl, CGFloat tr, CGFloat br, CGFloat bl) {
    CGFloat x0 = CGRectGetMinX(r), x1 = CGRectGetMaxX(r);
    CGFloat y0 = CGRectGetMinY(r), y1 = CGRectGetMaxY(r);
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(x0 + tl, y0)];
    [p addLineToPoint:CGPointMake(x1 - tr, y0)];
    if (tr > 0.0) [p addLineToPoint:CGPointMake(x1, y0 + tr)];
    [p addLineToPoint:CGPointMake(x1, y1 - br)];
    if (br > 0.0) [p addLineToPoint:CGPointMake(x1 - br, y1)];
    [p addLineToPoint:CGPointMake(x0 + bl, y1)];
    if (bl > 0.0) [p addLineToPoint:CGPointMake(x0, y1 - bl)];
    [p addLineToPoint:CGPointMake(x0, y0 + tl)];
    [p closePath];
    return p;
}

static UIColor *ADBlendColor(UIColor *a, UIColor *b, CGFloat t) {
    if (t <= 0.001) return a;
    if (t >= 0.999) return b;
    CGFloat r1 = 0, g1 = 0, b1 = 0, a1 = 1;
    CGFloat r2 = 0, g2 = 0, b2 = 0, a2 = 1;
    [a getRed:&r1 green:&g1 blue:&b1 alpha:&a1];
    [b getRed:&r2 green:&g2 blue:&b2 alpha:&a2];
    return [UIColor colorWithRed:r1 + (r2 - r1) * t
                           green:g1 + (g2 - g1) * t
                            blue:b1 + (b2 - b1) * t
                           alpha:a1 + (a2 - a1) * t];
}

/// Draws razor-sharp optically centered vector glyphs so Chinese comma/period
/// and hardware icons never sit off-center inside font em-boxes.
static void ADDrawVectorGlyph(CGContextRef ctx, ADVectorGlyph glyph, CGPoint center,
                              CGFloat size, UIColor *color) {
    if (glyph == ADVectorGlyphNone || color == nil) return;
    CGContextSaveGState(ctx);
    [color setFill];
    [color setStroke];
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    CGFloat cx = center.x;
    CGFloat cy = center.y;
    CGFloat half = size * 0.5;

    switch (glyph) {
        case ADVectorGlyphPeriod: {
            // Centered hollow ideographic full stop ring (。).
            CGFloat ringR = size * 0.34;
            CGFloat lw = MAX(1.8, size * 0.16);
            CGContextSetLineWidth(ctx, lw);
            CGContextAddArc(ctx, cx, cy, ringR, 0.0, M_PI * 2.0, 0);
            CGContextStrokePath(ctx);
            break;
        }
        case ADVectorGlyphComma: {
            // Centered curved comma teardrop (，), balanced optically around (cx, cy).
            CGFloat r = size * 0.20;
            CGFloat dotX = cx + r * 0.15;
            CGFloat dotY = cy - size * 0.16;
            CGContextFillEllipseInRect(ctx, CGRectMake(dotX - r, dotY - r, r * 2.0, r * 2.0));
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, dotX + r * 0.85, dotY + r * 0.05);
            CGContextAddQuadCurveToPoint(ctx,
                                         dotX + r * 1.15, cy + size * 0.22,
                                         cx - size * 0.20, cy + size * 0.38);
            CGContextAddQuadCurveToPoint(ctx,
                                         cx - size * 0.28, cy + size * 0.36,
                                         cx - size * 0.23, cy + size * 0.28);
            CGContextAddQuadCurveToPoint(ctx,
                                         dotX - r * 0.15, cy + size * 0.14,
                                         dotX - r * 0.15, dotY + r * 0.45);
            CGContextClosePath(ctx);
            CGContextFillPath(ctx);
            break;
        }
        case ADVectorGlyphReconnect: {
            // Crisp 270° circular arrow centered on (cx, cy).
            CGFloat rr = size * 0.36;
            CGFloat lw = MAX(1.6, size * 0.14);
            CGContextSetLineWidth(ctx, lw);
            CGFloat startA = -M_PI * 0.20;
            CGFloat endA = M_PI * 1.32;
            CGContextAddArc(ctx, cx, cy, rr, startA, endA, 0);
            CGContextStrokePath(ctx);
            // Arrowhead at startA pointing clockwise-forward.
            CGFloat ax = cx + cosf(startA) * rr;
            CGFloat ay = cy + sinf(startA) * rr;
            CGFloat tip = size * 0.20;
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, ax + tip * 0.45, ay + tip * 0.65);
            CGContextAddLineToPoint(ctx, ax + tip * 0.55, ay - tip * 0.85);
            CGContextAddLineToPoint(ctx, ax - tip * 0.90, ay - tip * 0.25);
            CGContextClosePath(ctx);
            CGContextFillPath(ctx);
            break;
        }
        case ADVectorGlyphBackspace: {
            // Left-pointing delete tag + centered X.
            CGFloat w = size * 1.12;
            CGFloat h = size * 0.72;
            CGFloat x0 = cx - w * 0.5;
            CGFloat x1 = cx + w * 0.5;
            CGFloat y0 = cy - h * 0.5;
            CGFloat y1 = cy + h * 0.5;
            CGFloat nose = size * 0.30;
            CGContextSetLineWidth(ctx, MAX(1.5, size * 0.105));
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, x0, cy);
            CGContextAddLineToPoint(ctx, x0 + nose, y0);
            CGContextAddLineToPoint(ctx, x1, y0);
            CGContextAddLineToPoint(ctx, x1, y1);
            CGContextAddLineToPoint(ctx, x0 + nose, y1);
            CGContextClosePath(ctx);
            CGContextStrokePath(ctx);

            CGFloat ix = cx + nose * 0.26;
            CGFloat xd = size * 0.16;
            CGContextMoveToPoint(ctx, ix - xd, cy - xd);
            CGContextAddLineToPoint(ctx, ix + xd, cy + xd);
            CGContextMoveToPoint(ctx, ix + xd, cy - xd);
            CGContextAddLineToPoint(ctx, ix - xd, cy + xd);
            CGContextStrokePath(ctx);
            break;
        }
        case ADVectorGlyphEnter: {
            // Crisp L-shaped return arrow.
            CGFloat lw = MAX(1.8, size * 0.125);
            CGContextSetLineWidth(ctx, lw);
            CGFloat topY = cy - half * 0.48;
            CGFloat botY = cy + half * 0.30;
            CGFloat leftX = cx - half * 0.55;
            CGFloat rightX = cx + half * 0.62;
            CGContextMoveToPoint(ctx, rightX, topY);
            CGContextAddLineToPoint(ctx, rightX, botY);
            CGContextAddLineToPoint(ctx, leftX, botY);
            CGContextStrokePath(ctx);

            CGFloat wing = size * 0.24;
            CGContextMoveToPoint(ctx, leftX + wing, botY - wing * 0.90);
            CGContextAddLineToPoint(ctx, leftX, botY);
            CGContextAddLineToPoint(ctx, leftX + wing, botY + wing * 0.90);
            CGContextStrokePath(ctx);
            break;
        }
        case ADVectorGlyphArrowUp:
        case ADVectorGlyphArrowDown:
        case ADVectorGlyphArrowLeft:
        case ADVectorGlyphArrowRight: {
            // Balanced vector directional arrow rotated cleanly around (cx, cy).
            CGContextSaveGState(ctx);
            CGContextTranslateCTM(ctx, cx, cy);
            CGFloat angle = 0.0;
            if (glyph == ADVectorGlyphArrowDown) angle = M_PI;
            else if (glyph == ADVectorGlyphArrowLeft) angle = -M_PI_2;
            else if (glyph == ADVectorGlyphArrowRight) angle = M_PI_2;
            if (angle != 0.0) CGContextRotateCTM(ctx, angle);

            CGFloat lw = MAX(2.0, size * 0.145);
            CGFloat tipY = -size * 0.38;
            CGFloat tailY = size * 0.38;
            CGFloat wingX = size * 0.30;
            CGFloat wingY = -size * 0.07;

            CGContextSetLineWidth(ctx, lw);
            CGContextMoveToPoint(ctx, 0.0, tailY);
            CGContextAddLineToPoint(ctx, 0.0, tipY + 0.5);
            CGContextStrokePath(ctx);

            CGContextMoveToPoint(ctx, -wingX, wingY);
            CGContextAddLineToPoint(ctx, 0.0, tipY);
            CGContextAddLineToPoint(ctx, wingX, wingY);
            CGContextStrokePath(ctx);
            CGContextRestoreGState(ctx);
            break;
        }
        case ADVectorGlyphCamera: {
            // Crisp outline camera icon: rounded body + top bump + lens + flash dot.
            CGFloat lw = MAX(1.5, size * 0.105);
            CGFloat bw = size * 1.12;
            CGFloat bh = size * 0.74;
            CGFloat bx = cx - bw * 0.5;
            CGFloat by = cy - bh * 0.5 + size * 0.08;
            CGContextSetLineWidth(ctx, lw);

            // Body with flat top shoulder into viewfinder bump.
            CGFloat bumpW = bw * 0.36;
            CGFloat bumpH = size * 0.16;
            CGFloat r = size * 0.12;
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, bx + r, by);
            CGContextAddLineToPoint(ctx, cx - bumpW * 0.62, by);
            CGContextAddLineToPoint(ctx, cx - bumpW * 0.38, by - bumpH);
            CGContextAddLineToPoint(ctx, cx + bumpW * 0.38, by - bumpH);
            CGContextAddLineToPoint(ctx, cx + bumpW * 0.62, by);
            CGContextAddLineToPoint(ctx, bx + bw - r, by);
            CGContextAddArcToPoint(ctx, bx + bw, by, bx + bw, by + r, r);
            CGContextAddLineToPoint(ctx, bx + bw, by + bh - r);
            CGContextAddArcToPoint(ctx, bx + bw, by + bh, bx + bw - r, by + bh, r);
            CGContextAddLineToPoint(ctx, bx + r, by + bh);
            CGContextAddArcToPoint(ctx, bx, by + bh, bx, by + bh - r, r);
            CGContextAddLineToPoint(ctx, bx, by + r);
            CGContextAddArcToPoint(ctx, bx, by, bx + r, by, r);
            CGContextClosePath(ctx);
            CGContextStrokePath(ctx);

            // Center lens ring.
            CGFloat lensR = bh * 0.27;
            CGContextAddArc(ctx, cx, by + bh * 0.52, lensR, 0.0, M_PI * 2.0, 0);
            CGContextStrokePath(ctx);

            // Subtle flash dot.
            CGFloat fr = MAX(1.1, size * 0.065);
            CGContextFillEllipseInRect(ctx, CGRectMake(bx + bw - size * 0.22 - fr, by + size * 0.15 - fr, fr * 2.0, fr * 2.0));
            break;
        }
        case ADVectorGlyphUndo: {
            // Clean curved counter-clockwise undo arrow (↶).
            CGFloat lw = MAX(1.7, size * 0.125);
            CGContextSetLineWidth(ctx, lw);
            CGFloat ar = size * 0.34;
            CGFloat acx = cx + size * 0.06;
            CGFloat acy = cy + size * 0.12;
            CGContextAddArc(ctx, acx, acy, ar, -M_PI * 0.92, M_PI * 0.12, 0);
            CGContextStrokePath(ctx);

            // Arrowhead at left-top arc endpoint pointing down-left.
            CGFloat startA = -M_PI * 0.92;
            CGFloat ax = acx + cosf(startA) * ar;
            CGFloat ay = acy + sinf(startA) * ar;
            CGFloat wing = size * 0.22;
            CGContextMoveToPoint(ctx, ax - wing * 0.18, ay - wing * 0.96);
            CGContextAddLineToPoint(ctx, ax, ay);
            CGContextAddLineToPoint(ctx, ax + wing * 0.98, ay - wing * 0.10);
            CGContextStrokePath(ctx);
            break;
        }
        default:
            break;
    }
    CGContextRestoreGState(ctx);
}

#pragma mark - ADStatusDotView

@implementation ADStatusDotView

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        _dotColor = [UIColor grayColor];
    }
    return self;
}

- (void)setDotColor:(UIColor *)dotColor {
    if (_dotColor == dotColor) return;
    _dotColor = dotColor;
    [self setNeedsDisplay];
}

- (void)setShowGlow:(BOOL)showGlow {
    if (_showGlow == showGlow) return;
    _showGlow = showGlow;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    UIColor *c = self.dotColor ?: [UIColor grayColor];
    if (self.showGlow) {
        CGContextSetFillColorWithColor(ctx, [c colorWithAlphaComponent:0.30].CGColor);
        CGContextFillEllipseInRect(ctx, CGRectInset(rect, 0.5, 0.5));
        CGContextSetFillColorWithColor(ctx, c.CGColor);
        CGContextFillEllipseInRect(ctx, CGRectInset(rect, 2.3, 2.3));
    } else {
        CGContextSetFillColorWithColor(ctx, c.CGColor);
        CGContextFillEllipseInRect(ctx, CGRectInset(rect, 1.5, 1.5));
    }
}

@end

#pragma mark - ADThemedCardView

@implementation ADThemedCardView

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
    }
    return self;
}

- (void)setTheme:(ADTheme *)theme {
    _theme = theme;
    [self setNeedsDisplay];
}

- (void)setCardRole:(ADCardRole)cardRole {
    if (_cardRole == cardRole) return;
    _cardRole = cardRole;
    [self setNeedsDisplay];
}

- (void)setFrame:(CGRect)frame {
    BOOL changed = !CGSizeEqualToSize(self.bounds.size, frame.size);
    [super setFrame:frame];
    if (changed) [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    ADTheme *t = self.theme;
    if (t == nil) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGRect bounds = self.bounds;
    if (bounds.size.width < 4.0 || bounds.size.height < 4.0) return;

    // AuroraOrb top header is intentionally borderless and transparent.
    if (t.layoutStyle == ADThemeLayoutAuroraOrb && self.cardRole == ADCardRoleStatus) {
        return;
    }

    if (t.layoutStyle == ADThemeLayoutCyberDeck) {
        CGFloat bw = t.cardBorderWidth;
        CGRect face = CGRectInset(bounds, bw * 0.5 + 0.5, bw * 0.5 + 0.5);
        CGFloat tl = self.chamferTL, tr = self.chamferTR, br = self.chamferBR, bl = self.chamferBL;
        if (tl == 0 && tr == 0 && br == 0 && bl == 0) {
            if (self.cardRole == ADCardRoleStatus) { tr = 12.0; bl = 12.0; }
            else if (self.cardRole == ADCardRoleLog) { tl = 8.0; br = 8.0; }
            else { tl = 10.0; tr = 10.0; br = 10.0; bl = 10.0; }
        }
        UIBezierPath *poly = ADChamferedRectPath(face, tl, tr, br, bl);
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, poly.CGPath);
        CGContextSetFillColorWithColor(ctx, t.cardBgColor.CGColor);
        CGContextFillPath(ctx);

        // Subtle CRT scanlines inside log/overlay panels.
        if (self.cardRole == ADCardRoleLog || self.cardRole == ADCardRoleOverlay) {
            CGContextAddPath(ctx, poly.CGPath);
            CGContextClip(ctx);
            CGContextSetFillColorWithColor(ctx, [t.connectedColor colorWithAlphaComponent:0.04].CGColor);
            for (CGFloat y = 2.0; y < bounds.size.height; y += 3.0) {
                CGContextFillRect(ctx, CGRectMake(0, y, bounds.size.width, 1.0));
            }
        }
        CGContextRestoreGState(ctx);

        // Divider between telemetry text and spectrum scope on status bar.
        if (self.cardRole == ADCardRoleStatus) {
            CGFloat divX = bounds.size.width - 100.0;
            CGContextSetFillColorWithColor(ctx, t.dividerColor.CGColor);
            CGContextFillRect(ctx, CGRectMake(divX, 9.0, 1.0, bounds.size.height - 18.0));
        }

        // Crisp glowing chamfer outline + tiny corner accent bar.
        CGContextAddPath(ctx, poly.CGPath);
        CGContextSetStrokeColorWithColor(ctx, t.cardBorderColor.CGColor);
        CGContextSetLineWidth(ctx, bw);
        CGContextStrokePath(ctx);

        CGContextSetFillColorWithColor(ctx, t.accentColor.CGColor);
        CGContextFillRect(ctx, CGRectMake(face.origin.x + tl + 4.0, face.origin.y, 18.0, 2.0));
        return;
    }

    if (t.layoutStyle == ADThemeLayoutTapeDeck) {
        CGRect shFace = CGRectMake(0.75, 0.75, bounds.size.width - 3.0, bounds.size.height - 3.0);
        // Hard offset shadow beneath matte Braun casing.
        ADAddRoundedRect(ctx, CGRectOffset(shFace, 2.0, 2.0), t.cardCornerRadius);
        CGContextSetFillColorWithColor(ctx, t.cardShadowColor.CGColor);
        CGContextFillPath(ctx);

        ADAddRoundedRect(ctx, shFace, t.cardCornerRadius);
        CGContextSetFillColorWithColor(ctx, t.cardBgColor.CGColor);
        CGContextFillPath(ctx);

        ADAddRoundedRect(ctx, shFace, t.cardCornerRadius);
        CGContextSetStrokeColorWithColor(ctx, t.cardBorderColor.CGColor);
        CGContextSetLineWidth(ctx, t.cardBorderWidth);
        CGContextStrokePath(ctx);

        if (self.cardRole == ADCardRoleStatus) {
            // Recessed dark monochrome LCD screen inside the warm gray bezel.
            CGRect lcd = CGRectInset(shFace, 5.5, 5.0);
            ADAddRoundedRect(ctx, lcd, 3.5);
            CGContextSetFillColorWithColor(ctx, (t.lcdBgColor ?: [UIColor blackColor]).CGColor);
            CGContextFillPath(ctx);

            // Subtle upper LCD glass sheen.
            CGContextSaveGState(ctx);
            ADAddRoundedRect(ctx, lcd, 3.5);
            CGContextClip(ctx);
            CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.05].CGColor);
            CGContextFillRect(ctx, CGRectMake(lcd.origin.x, lcd.origin.y, lcd.size.width, lcd.size.height * 0.42));
            CGContextRestoreGState(ctx);

            ADAddRoundedRect(ctx, lcd, 3.5);
            CGContextSetStrokeColorWithColor(ctx, (t.lcdBorderColor ?: [UIColor blackColor]).CGColor);
            CGContextSetLineWidth(ctx, 1.2);
            CGContextStrokePath(ctx);
        } else {
            // Tiny corner hardware rivets on the tape log window.
            CGContextSetFillColorWithColor(ctx, [t.cardBorderColor colorWithAlphaComponent:0.25].CGColor);
            CGContextFillEllipseInRect(ctx, CGRectMake(shFace.origin.x + 4.0, shFace.origin.y + 4.0, 2.5, 2.5));
            CGContextFillEllipseInRect(ctx, CGRectMake(CGRectGetMaxX(shFace) - 6.5, shFace.origin.y + 4.0, 2.5, 2.5));
        }
        return;
    }

    // Classic Skeuo & Aurora Glass cards.
    BOOL isClassic = (t.layoutStyle == ADThemeLayoutClassic || t.layoutStyle == ADThemeLayoutClassicPlus);
    CGFloat radius = t.cardCornerRadius;
    CGFloat bw = t.cardBorderWidth;
    CGRect face = isClassic
        ? CGRectMake(0.5, 0.5, bounds.size.width - 1.0, bounds.size.height - 2.0)
        : CGRectInset(bounds, bw * 0.5, bw * 0.5);

    if (isClassic) {
        ADAddRoundedRect(ctx, CGRectOffset(face, 0.0, 1.0), radius);
        CGContextSetFillColorWithColor(ctx, [t.cardShadowColor colorWithAlphaComponent:t.cardShadowOpacity].CGColor);
        CGContextFillPath(ctx);
    }

    CGContextSaveGState(ctx);
    ADAddRoundedRect(ctx, face, radius);
    CGContextClip(ctx);
    CGContextSetFillColorWithColor(ctx, t.cardBgColor.CGColor);
    CGContextFillRect(ctx, face);
    if (t.layoutStyle == ADThemeLayoutAuroraOrb) {
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.06].CGColor);
        CGContextFillRect(ctx, CGRectMake(face.origin.x, face.origin.y, face.size.width, face.size.height * 0.36));
    }
    CGContextRestoreGState(ctx);

    ADAddRoundedRect(ctx, face, radius);
    CGContextSetStrokeColorWithColor(ctx, t.cardBorderColor.CGColor);
    CGContextSetLineWidth(ctx, bw);
    CGContextStrokePath(ctx);
}

@end

#pragma mark - ADMeterView

@implementation ADMeterView

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        _level = 0.0f;
    }
    return self;
}

- (void)setTheme:(ADTheme *)theme {
    _theme = theme;
    [self setNeedsDisplay];
}

- (void)setLevel:(float)level {
    float clamped = level;
    if (clamped < 0.0f) clamped = 0.0f;
    if (clamped > 1.0f) clamped = 1.0f;
    if (fabsf(_level - clamped) < 0.012f) return;
    _level = clamped;
    [self setNeedsDisplay];
}

- (void)setPeakWarning:(BOOL)peakWarning {
    if (_peakWarning == peakWarning) return;
    _peakWarning = peakWarning;
    [self setNeedsDisplay];
}

- (void)setActive:(BOOL)active {
    if (_active == active) return;
    _active = active;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    ADTheme *t = self.theme;
    if (t == nil) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGRect bounds = self.bounds;
    float lvl = self.active ? self.level : 0.0f;

    if (t.meterStyle == ADMeterStyleRing) {
        // TapeDeck 148x148pt circular segmented LED level ring around rotary dial.
        CGPoint c = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
        CGFloat outerR = MIN(bounds.size.width, bounds.size.height) * 0.5 - 1.0;
        CGFloat innerR = outerR - 5.5;
        const int segs = 36;
        // Start from bottom-left (135 deg) sweeping clockwise 270 deg + faint lower ticks.
        int lit = (int)roundf(lvl * segs);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        for (int i = 0; i < segs; i++) {
            // Full circle starting at top (-90 deg) sweeping clockwise symmetrically.
            CGFloat angle = -M_PI_2 + (M_PI * 2.0) * ((CGFloat)i / (CGFloat)segs);
            BOOL major = (i % 9 == 0);
            CGFloat r0 = major ? innerR - 1.5 : innerR;
            CGFloat r1 = outerR;
            UIColor *col = t.meterTrackBg;
            CGFloat lw = major ? 2.6 : 1.9;
            if (self.active && i < lit) {
                if (self.peakWarning || i >= 30) col = t.meterPeakColor;
                else if (i >= 21) col = t.meterMidColor;
                else col = t.meterLowColor;
                lw = 2.8;
            } else if (!self.active && major) {
                col = [t.cardBorderColor colorWithAlphaComponent:0.55];
            }
            CGContextSetStrokeColorWithColor(ctx, col.CGColor);
            CGContextSetLineWidth(ctx, lw);
            CGContextMoveToPoint(ctx, c.x + cosf(angle) * r0, c.y + sinf(angle) * r0);
            CGContextAddLineToPoint(ctx, c.x + cosf(angle) * r1, c.y + sinf(angle) * r1);
            CGContextStrokePath(ctx);
        }
        return;
    }

    if (t.meterStyle == ADMeterStyleSegmentedLED) {
        // CyberDeck vertical spectrum oscilloscope inside top HUD bay.
        const int cols = 10;
        const int rows = 7;
        const CGFloat gapX = 2.5;
        const CGFloat gapY = 2.0;
        CGFloat colW = (bounds.size.width - gapX * (cols - 1)) / (CGFloat)cols;
        CGFloat rowH = (bounds.size.height - gapY * (rows - 1)) / (CGFloat)rows;
        if (colW < 2.0) colW = 2.0;
        if (rowH < 1.5) rowH = 1.5;

        // Deterministic bell/harmonic envelope so bars look alive during speech.
        static const float weights[10] = { 0.45f, 0.72f, 0.90f, 1.00f, 0.85f, 0.96f, 0.80f, 0.65f, 0.52f, 0.38f };
        for (int c = 0; c < cols; c++) {
            float barLvl = self.active ? MIN(1.0f, lvl * (weights[c] * 1.18f)) : 0.0f;
            int litRows = (int)roundf(barLvl * rows);
            for (int r = 0; r < rows; r++) {
                int invR = rows - 1 - r;
                CGFloat x = c * (colW + gapX);
                CGFloat y = r * (rowH + gapY);
                UIColor *fill = [t.meterTrackBg colorWithAlphaComponent:0.85];
                if (invR < litRows) {
                    if (self.peakWarning || invR >= 6) fill = t.meterPeakColor;
                    else if (invR >= 4) fill = t.meterMidColor;
                    else fill = t.meterLowColor;
                }
                CGContextSetFillColorWithColor(ctx, fill.CGColor);
                CGContextFillRect(ctx, CGRectMake(x, y, colW, rowH));
            }
        }
        return;
    }

    if (t.meterStyle == ADMeterStyleGlowPill) {
        // Aurora ultra-thin glowing cyan -> indigo -> rose hairline.
        CGFloat radius = bounds.size.height * 0.5;
        ADAddRoundedRect(ctx, bounds, radius);
        CGContextSetFillColorWithColor(ctx, t.meterTrackBg.CGColor);
        CGContextFillPath(ctx);

        CGFloat drawRatio = self.active ? MAX(0.06f, lvl) : 0.28f;
        CGFloat fillW = bounds.size.width * drawRatio;
        CGRect fillRect = CGRectMake(0, 0, fillW, bounds.size.height);
        CGContextSaveGState(ctx);
        ADAddRoundedRect(ctx, fillRect, radius);
        CGContextClip(ctx);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        UIColor *c0 = self.peakWarning ? t.meterPeakColor : t.meterLowColor;
        UIColor *c1 = self.peakWarning ? t.meterPeakColor : t.meterMidColor;
        UIColor *c2 = self.active ? t.meterPeakColor : [t.meterMidColor colorWithAlphaComponent:0.35];
        NSArray *cols = self.active
            ? @[ (id)c0.CGColor, (id)c1.CGColor, (id)c2.CGColor ]
            : @[ (id)[c0 colorWithAlphaComponent:0.55].CGColor, (id)[c1 colorWithAlphaComponent:0.15].CGColor ];
        CGFloat locs3[3] = { 0.0, 0.65, 1.0 };
        CGFloat locs2[2] = { 0.0, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cols,
                                                     self.active ? locs3 : locs2);
        CGContextDrawLinearGradient(ctx, g, CGPointMake(0, 0), CGPointMake(fillW, 0), 0);
        CGGradientRelease(g);
        CGColorSpaceRelease(cs);
        CGContextRestoreGState(ctx);
        return;
    }

    // Classic smooth recessed capsule.
    CGFloat radius = bounds.size.height * 0.5;
    CGRect track = CGRectInset(bounds, 0.5, 0.5);
    ADAddRoundedRect(ctx, track, radius);
    CGContextSetFillColorWithColor(ctx, t.meterTrackBg.CGColor);
    CGContextFillPath(ctx);

    if (lvl > 0.01f) {
        CGFloat fillW = MAX(bounds.size.height, bounds.size.width * lvl);
        if (fillW > bounds.size.width) fillW = bounds.size.width;
        CGRect fillRect = CGRectMake(0.5, 0.5, fillW - 1.0, bounds.size.height - 1.0);
        if (fillRect.size.width > 1.0) {
            CGContextSaveGState(ctx);
            ADAddRoundedRect(ctx, fillRect, radius);
            CGContextClip(ctx);
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            UIColor *c1 = self.peakWarning ? t.meterPeakColor : t.meterLowColor;
            UIColor *c2 = self.peakWarning ? t.meterPeakColor : (lvl > 0.65f ? t.meterMidColor : t.meterLowColor);
            NSArray *cols = @[ (id)c1.CGColor, (id)c2.CGColor ];
            CGFloat locs[2] = { 0.0, 1.0 };
            CGGradientRef g = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cols, locs);
            CGContextDrawLinearGradient(ctx, g, CGPointMake(0, 0), CGPointMake(bounds.size.width, 0), 0);
            CGGradientRelease(g);
            CGColorSpaceRelease(cs);

            CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.25].CGColor);
            CGContextFillRect(ctx, CGRectMake(0, 0.5, fillW, bounds.size.height * 0.42));
            CGContextRestoreGState(ctx);
        }
    }

    ADAddRoundedRect(ctx, track, radius);
    CGContextSetStrokeColorWithColor(ctx, t.meterTrackBorder.CGColor);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextStrokePath(ctx);
}

@end

#pragma mark - ADKeyButton

@implementation ADKeyButton

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.adjustsImageWhenHighlighted = NO;
        _glyphSize = 18.0;
        _labelSize = 15.0;
    }
    return self;
}

- (void)setTheme:(ADTheme *)theme { _theme = theme; [self setNeedsDisplay]; }
- (void)setKeyShape:(ADKeyShape)keyShape { _keyShape = keyShape; [self setNeedsDisplay]; }
- (void)setVectorGlyph:(ADVectorGlyph)vectorGlyph { _vectorGlyph = vectorGlyph; [self setNeedsDisplay]; }
- (void)setPrimaryKey:(BOOL)primaryKey { _primaryKey = primaryKey; [self setNeedsDisplay]; }
- (void)setAccentKey:(BOOL)accentKey { _accentKey = accentKey; [self setNeedsDisplay]; }
- (void)setMutedKey:(BOOL)mutedKey { _mutedKey = mutedKey; [self setNeedsDisplay]; }
- (void)setVerticalLayout:(BOOL)verticalLayout { _verticalLayout = verticalLayout; [self setNeedsDisplay]; }
- (void)setSymbolOnly:(BOOL)symbolOnly { _symbolOnly = symbolOnly; [self setNeedsDisplay]; }
- (void)setTagPrefix:(NSString *)tagPrefix { _tagPrefix = [tagPrefix copy]; [self setNeedsDisplay]; }
- (void)setLabelText:(NSString *)labelText { _labelText = [labelText copy]; [self setNeedsDisplay]; }
- (void)setGlyphSize:(CGFloat)glyphSize { _glyphSize = glyphSize; [self setNeedsDisplay]; }
- (void)setLabelSize:(CGFloat)labelSize { _labelSize = labelSize; [self setNeedsDisplay]; }

- (void)setHighlighted:(BOOL)highlighted {
    if (self.highlighted == highlighted) return;
    [super setHighlighted:highlighted];
    [self setNeedsDisplay];
}

- (void)setEnabled:(BOOL)enabled {
    if (self.enabled == enabled) return;
    [super setEnabled:enabled];
    self.alpha = enabled ? 1.0 : 0.48;
    [self setNeedsDisplay];
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.keyShape == ADKeyShapeCircle) {
        // Generous hit area (+6pt around circle) for comfortable blind tapping.
        CGFloat cx = CGRectGetMidX(self.bounds);
        CGFloat cy = CGRectGetMidY(self.bounds);
        CGFloat dx = point.x - cx;
        CGFloat dy = point.y - cy;
        CGFloat r = MIN(self.bounds.size.width, self.bounds.size.height) * 0.5 + 6.0;
        return (dx * dx + dy * dy) <= (r * r);
    }
    return [super pointInside:point withEvent:event];
}

- (UIBezierPath *)shapePathForRect:(CGRect)face {
    switch (self.keyShape) {
        case ADKeyShapeCircle:
            return [UIBezierPath bezierPathWithOvalInRect:face];
        case ADKeyShapeCapsule:
            return [UIBezierPath bezierPathWithRoundedRect:face
                                              cornerRadius:face.size.height * 0.5];
        case ADKeyShapeChamfer: {
            CGFloat tl = self.chamferTL, tr = self.chamferTR, br = self.chamferBR, bl = self.chamferBL;
            if (tl == 0 && tr == 0 && br == 0 && bl == 0) {
                tl = 7.0; br = 7.0;
            }
            return ADChamferedRectPath(face, tl, tr, br, bl);
        }
        case ADKeyShapeSegmentLeft:
            return [UIBezierPath bezierPathWithRoundedRect:face
                                         byRoundingCorners:(UIRectCornerTopLeft | UIRectCornerBottomLeft)
                                               cornerRadii:CGSizeMake(7.0, 7.0)];
        case ADKeyShapeSegmentMid:
            return [UIBezierPath bezierPathWithRect:face];
        case ADKeyShapeSegmentRight:
            return [UIBezierPath bezierPathWithRoundedRect:face
                                         byRoundingCorners:(UIRectCornerTopRight | UIRectCornerBottomRight)
                                               cornerRadii:CGSizeMake(7.0, 7.0)];
        case ADKeyShapeVerticalPaddle:
            return [UIBezierPath bezierPathWithRoundedRect:face cornerRadius:10.0];
        default:
            return [UIBezierPath bezierPathWithRoundedRect:face cornerRadius:self.theme.keyCornerRadius];
    }
}

- (void)drawRect:(CGRect)rect {
    ADTheme *t = self.theme;
    if (t == nil) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    BOOL pressed = self.highlighted;
    CGRect bounds = self.bounds;
    CGFloat bw = self.accentKey ? (t.keyBorderWidth + 0.8) : t.keyBorderWidth;

    BOOL isSeg = (self.keyShape == ADKeyShapeSegmentLeft ||
                  self.keyShape == ADKeyShapeSegmentMid ||
                  self.keyShape == ADKeyShapeSegmentRight);
    CGRect face = bounds;
    if (t.keyStyle == ADKeyButtonStyleMechanical) {
        CGFloat shOff = (self.keyShape == ADKeyShapeCircle) ? 2.5 : 3.0;
        face = CGRectMake(0.75, 0.75, bounds.size.width - shOff - 1.5, bounds.size.height - shOff - 1.5);
        UIBezierPath *shPath = [self shapePathForRect:CGRectOffset(face, shOff * 0.85, shOff * 0.85)];
        CGContextAddPath(ctx, shPath.CGPath);
        CGContextSetFillColorWithColor(ctx, t.keyShadowColor.CGColor);
        CGContextFillPath(ctx);
        if (pressed) {
            face = CGRectOffset(face, shOff * 0.6, shOff * 0.6);
        }
    } else if (t.keyStyle == ADKeyButtonStyleSkeuo) {
        if (isSeg) {
            face = CGRectMake(0.5, 0.5, bounds.size.width - 0.5, bounds.size.height - 1.5);
            if (self.keyShape == ADKeyShapeSegmentRight) face.size.width -= 0.5;
        } else {
            face = CGRectMake(0.5, 0.5, bounds.size.width - 1.0, bounds.size.height - 2.0);
            if (!pressed) {
                UIBezierPath *sh = [self shapePathForRect:CGRectOffset(face, 0.0, 1.2)];
                CGContextAddPath(ctx, sh.CGPath);
                CGContextSetFillColorWithColor(ctx, t.keyShadowColor.CGColor);
                CGContextFillPath(ctx);
            } else {
                face = CGRectOffset(face, 0.0, 0.8);
            }
        }
    } else {
        face = CGRectInset(bounds, bw * 0.5 + 0.5, bw * 0.5 + 0.5);
    }

    UIBezierPath *path = [self shapePathForRect:face];
    UIColor *top = pressed ? t.keyHighlightTopColor : (self.mutedKey ? t.keyMutedTopColor : t.keyTopColor);
    UIColor *bot = pressed ? t.keyHighlightBottomColor : (self.mutedKey ? t.keyMutedBottomColor : t.keyBottomColor);
    if (self.accentKey && t.layoutStyle == ADThemeLayoutCyberDeck && !pressed) {
        top = [t.keyHighlightTopColor colorWithAlphaComponent:0.85];
        bot = t.keyTopColor;
    } else if (self.accentKey && t.layoutStyle == ADThemeLayoutTapeDeck && !pressed) {
        top = [UIColor colorWithRed:0.17 green:0.18 blue:0.20 alpha:1.0];
        bot = [UIColor colorWithRed:0.12 green:0.13 blue:0.14 alpha:1.0];
    }

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    NSArray *cols = @[ (id)top.CGColor, (id)bot.CGColor ];
    CGFloat locs[2] = { 0.0, 1.0 };
    CGGradientRef g = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cols, locs);
    CGContextDrawLinearGradient(ctx, g, CGPointMake(0, CGRectGetMinY(face)),
                                CGPointMake(0, CGRectGetMaxY(face)), 0);
    CGGradientRelease(g);
    CGColorSpaceRelease(cs);

    if (self.keyShape == ADKeyShapeCircle && t.keyStyle == ADKeyButtonStyleMechanical) {
        // Subtle concave dimple highlight inside Braun/TE micro-switch.
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:0.0 alpha:0.14].CGColor);
        CGContextSetLineWidth(ctx, 1.0);
        CGContextAddEllipseInRect(ctx, CGRectInset(face, 4.0, 4.0));
        CGContextStrokePath(ctx);
    } else if (t.keyStyle == ADKeyButtonStyleSkeuo && !pressed) {
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.55].CGColor);
        CGContextFillRect(ctx, CGRectMake(face.origin.x, face.origin.y + 1.0, face.size.width, 1.0));
    } else if (t.keyStyle == ADKeyButtonStyleGlass) {
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:pressed ? 0.18 : 0.11].CGColor);
        CGContextFillRect(ctx, CGRectMake(face.origin.x, face.origin.y, face.size.width, face.size.height * 0.44));
    }
    CGContextRestoreGState(ctx);

    UIColor *borderCol = t.keyBorderColor;
    if (t.keyStyle == ADKeyButtonStyleWire) {
        if (self.accentKey) borderCol = t.accentColor;
        else if (self.mutedKey) borderCol = t.cardBorderColor;
        if (pressed) borderCol = t.accentColor;
    } else if (self.accentKey && t.layoutStyle == ADThemeLayoutTapeDeck) {
        borderCol = [UIColor colorWithRed:0.12 green:0.13 blue:0.14 alpha:1.0];
    }

    CGContextAddPath(ctx, path.CGPath);
    CGContextSetStrokeColorWithColor(ctx, borderCol.CGColor);
    CGContextSetLineWidth(ctx, bw);
    CGContextStrokePath(ctx);

    // Hardware LED indicator dot near the top edge of TapeDeck vertical paddles.
    if (self.keyShape == ADKeyShapeVerticalPaddle) {
        UIColor *ledCol = self.accentKey ? t.accentColor : [t.textSecondary colorWithAlphaComponent:0.55];
        if (pressed) ledCol = t.accentColor;
        CGContextSetFillColorWithColor(ctx, ledCol.CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(CGRectGetMidX(face) - 3.0, face.origin.y + 13.0, 6.0, 6.0));
        // Subtle tactile horizontal grip line near bottom.
        CGContextSetFillColorWithColor(ctx, (self.accentKey ? [UIColor colorWithWhite:1.0 alpha:0.20]
                                                            : [t.cardBorderColor colorWithAlphaComponent:0.25]).CGColor);
        CGContextFillRect(ctx, CGRectMake(CGRectGetMidX(face) - 10.0, CGRectGetMaxY(face) - 14.0, 20.0, 2.0));
    }

    // Determine ink colors.
    UIColor *labelCol = t.keyTextColor;
    UIColor *symCol = self.mutedKey ? t.textSecondary : t.keySymbolColor;
    if (self.accentKey && t.layoutStyle == ADThemeLayoutTapeDeck) {
        labelCol = [UIColor colorWithWhite:0.96 alpha:1.0];
        symCol = t.accentColor;
    } else if (self.accentKey && t.layoutStyle == ADThemeLayoutCyberDeck) {
        labelCol = [UIColor colorWithRed:0.86 green:1.0 blue:0.96 alpha:1.0];
        symCol = t.accentColor;
    }

    CGFloat cx = CGRectGetMidX(face);
    CGFloat cy = CGRectGetMidY(face);

    if (self.symbolOnly) {
        ADDrawVectorGlyph(ctx, self.vectorGlyph, CGPointMake(cx, cy), self.glyphSize, symCol);
        return;
    }

    if (self.verticalLayout && self.labelText.length > 0) {
        UIFont *lblFont = [t keyFont:self.labelSize bold:YES];
        CGSize lblSz = [self.labelText sizeWithFont:lblFont];
        CGFloat gap = 10.0;
        CGFloat blockH = self.glyphSize + gap + lblSz.height;
        CGFloat topY = cy - blockH * 0.5 + 3.0;
        ADDrawVectorGlyph(ctx, self.vectorGlyph,
                          CGPointMake(cx, topY + self.glyphSize * 0.5),
                          self.glyphSize, symCol);
        [labelCol setFill];
        CGRect lblRect = CGRectMake(face.origin.x + 2.0, topY + self.glyphSize + gap,
                                    face.size.width - 4.0, lblSz.height);
        [self.labelText drawInRect:lblRect withFont:lblFont
                     lineBreakMode:NSLineBreakByClipping alignment:NSTextAlignmentCenter];
        return;
    }

    // Horizontal layout: optional [tagPrefix] + [vectorGlyph] + [labelText]
    UIFont *prefixFont = [t monoFont:10.5 bold:YES];
    UIFont *lblFont = [t keyFont:self.labelSize bold:YES];
    BOOL hasPrefix = (self.tagPrefix.length > 0);
    BOOL hasGlyph = (self.vectorGlyph != ADVectorGlyphNone);
    BOOL hasLabel = (self.labelText.length > 0);
    CGSize preSz = hasPrefix ? [self.tagPrefix sizeWithFont:prefixFont] : CGSizeZero;
    CGSize lblSz = hasLabel ? [self.labelText sizeWithFont:lblFont] : CGSizeZero;
    CGFloat gW = hasGlyph ? self.glyphSize : 0.0;
    CGFloat gap1 = (hasPrefix && (hasGlyph || hasLabel)) ? 5.0 : 0.0;
    CGFloat gap2 = (hasGlyph && hasLabel) ? 6.0 : 0.0;
    CGFloat totalW = preSz.width + gap1 + gW + gap2 + lblSz.width;
    CGFloat curX = cx - totalW * 0.5;

    if (hasPrefix) {
        [[labelCol colorWithAlphaComponent:0.86] setFill];
        [self.tagPrefix drawInRect:CGRectMake(curX, cy - preSz.height * 0.5, preSz.width, preSz.height)
                          withFont:prefixFont lineBreakMode:NSLineBreakByClipping alignment:NSTextAlignmentLeft];
        curX += preSz.width + gap1;
    }
    if (hasGlyph) {
        ADDrawVectorGlyph(ctx, self.vectorGlyph, CGPointMake(curX + gW * 0.5, cy), self.glyphSize, symCol);
        curX += gW + gap2;
    }
    if (hasLabel) {
        [labelCol setFill];
        [self.labelText drawInRect:CGRectMake(curX, cy - lblSz.height * 0.5, lblSz.width, lblSz.height)
                          withFont:lblFont lineBreakMode:NSLineBreakByClipping alignment:NSTextAlignmentLeft];
    }
}

@end

#pragma mark - ADPTTButton

@interface ADPTTButton () {
    CGFloat _touchStartWindowY;
    BOOL _trackingActive;
}
@property (nonatomic, strong) CAShapeLayer *orbHaloLayer;
@property (nonatomic, strong) CAShapeLayer *orbRipple0;
@property (nonatomic, strong) CAShapeLayer *orbRipple1;
@property (nonatomic, strong) CAShapeLayer *orbRipple2;
@property (nonatomic, strong) CALayer *scanLineLayer;
@end

@implementation ADPTTButton

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.adjustsImageWhenHighlighted = NO;
        _visualState = ADPTTVisualIdle;
        _mainText = @"按住说话";
        self.layer.masksToBounds = NO;
    }
    return self;
}

- (void)setFrame:(CGRect)frame {
    BOOL changed = !CGSizeEqualToSize(self.bounds.size, frame.size);
    [super setFrame:frame];
    if (changed) {
        [self syncEffectLayers];
        [self setNeedsDisplay];
    }
}

- (void)setTheme:(ADTheme *)theme {
    _theme = theme;
    [self syncEffectLayers];
    [self setNeedsDisplay];
}

- (void)setPttShape:(ADPTTShape)pttShape {
    if (_pttShape == pttShape) return;
    _pttShape = pttShape;
    [self stopAmbientAnimations];
    [self syncEffectLayers];
    [self setNeedsDisplay];
}

- (void)setVisualState:(ADPTTVisualState)visualState {
    if (_visualState == visualState) return;
    _visualState = visualState;
    [self updateScanLineColor];
    [self setNeedsDisplay];
}

- (void)setMainText:(NSString *)mainText {
    if ([_mainText isEqualToString:mainText]) return;
    _mainText = [mainText copy];
    [self setNeedsDisplay];
}

- (void)setSubText:(NSString *)subText {
    if ((_subText == nil && subText == nil) || [_subText isEqualToString:subText]) return;
    _subText = [subText copy];
    [self setNeedsDisplay];
}

- (void)setCancelProgress:(CGFloat)cancelProgress {
    CGFloat clamped = MAX(0.0, MIN(1.0, cancelProgress));
    if (fabs(_cancelProgress - clamped) < 0.02) return;
    _cancelProgress = clamped;
    [self setNeedsDisplay];
}

- (void)setAudioLevel:(float)audioLevel {
    float clamped = MAX(0.0f, MIN(1.0f, audioLevel));
    _audioLevel = clamped;
    if (self.pttShape == ADPTTShapeOrb && self.recordingActive) {
        [self updateOrbRipplesForLevel:clamped];
    }
}

- (void)setRecordingActive:(BOOL)recordingActive {
    if (_recordingActive == recordingActive) return;
    _recordingActive = recordingActive;
    [self startAmbientAnimationIfNeeded];
    [self setNeedsDisplay];
}

- (void)setHighlighted:(BOOL)highlighted {
    if (self.highlighted == highlighted) return;
    [super setHighlighted:highlighted];
    [self setNeedsDisplay];
}

#pragma mark - Precision Hit Testing & Slide-Up Tracking

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.pttShape == ADPTTShapeDial || self.pttShape == ADPTTShapeOrb) {
        CGFloat cx = CGRectGetMidX(self.bounds);
        CGFloat cy = CGRectGetMidY(self.bounds);
        CGFloat dx = point.x - cx;
        CGFloat dy = point.y - cy;
        CGFloat r = MIN(self.bounds.size.width, self.bounds.size.height) * 0.5 + 8.0;
        return (dx * dx + dy * dy) <= (r * r);
    }
    return [super pointInside:point withEvent:event];
}

- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    _trackingActive = YES;
    _touchStartWindowY = [touch locationInView:self.window].y;
    if ([self.trackingDelegate respondsToSelector:@selector(pttButtonDidBeginTouch:)]) {
        [self.trackingDelegate pttButtonDidBeginTouch:self];
    }
    return YES;
}

- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    if (!_trackingActive) return NO;
    CGFloat curY = [touch locationInView:self.window].y;
    CGFloat dy = _touchStartWindowY - curY; // Positive = slid UP
    if ([self.trackingDelegate respondsToSelector:@selector(pttButton:didSlideWithVerticalDistance:)]) {
        [self.trackingDelegate pttButton:self didSlideWithVerticalDistance:dy];
    }
    // Always return YES so dragging far above the button never drops tracking.
    return YES;
}

- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    if (!_trackingActive) return;
    _trackingActive = NO;
    CGFloat curY = [touch locationInView:self.window].y;
    CGFloat dy = _touchStartWindowY - curY;
    if ([self.trackingDelegate respondsToSelector:@selector(pttButtonDidEndTouch:withVerticalDistance:)]) {
        [self.trackingDelegate pttButtonDidEndTouch:self withVerticalDistance:dy];
    }
}

- (void)cancelTrackingWithEvent:(UIEvent *)event {
    if (!_trackingActive) return;
    _trackingActive = NO;
    if ([self.trackingDelegate respondsToSelector:@selector(pttButtonDidCancelTouch:)]) {
        [self.trackingDelegate pttButtonDidCancelTouch:self];
    }
}

#pragma mark - Lightweight Ambient & Reactive CoreAnimation Layers

- (void)ensureOrbLayers {
    CGPoint c = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    CGFloat d = MIN(self.bounds.size.width, self.bounds.size.height);
    if (d < 10.0) return;

    if (self.orbHaloLayer == nil) {
        self.orbHaloLayer = [CAShapeLayer layer];
        self.orbRipple0 = [CAShapeLayer layer];
        self.orbRipple1 = [CAShapeLayer layer];
        self.orbRipple2 = [CAShapeLayer layer];
        [self.layer insertSublayer:self.orbRipple2 atIndex:0];
        [self.layer insertSublayer:self.orbRipple1 atIndex:0];
        [self.layer insertSublayer:self.orbRipple0 atIndex:0];
        [self.layer insertSublayer:self.orbHaloLayer atIndex:0];
    }

    CGRect box = CGRectMake(0, 0, d, d);
    CGPathRef circle = [UIBezierPath bezierPathWithOvalInRect:box].CGPath;
    NSArray *all = @[ self.orbHaloLayer, self.orbRipple0, self.orbRipple1, self.orbRipple2 ];
    for (CAShapeLayer *l in all) {
        l.bounds = box;
        l.position = c;
        l.path = circle;
    }
    UIColor *glow = self.theme ? self.theme.pttIdleGlow : [UIColor cyanColor];
    self.orbHaloLayer.fillColor = [glow colorWithAlphaComponent:0.22].CGColor;
    self.orbRipple0.fillColor = [UIColor clearColor].CGColor;
    self.orbRipple1.fillColor = [UIColor clearColor].CGColor;
    self.orbRipple2.fillColor = [UIColor clearColor].CGColor;
    self.orbRipple0.strokeColor = [glow colorWithAlphaComponent:0.50].CGColor;
    self.orbRipple1.strokeColor = [glow colorWithAlphaComponent:0.35].CGColor;
    self.orbRipple2.strokeColor = [glow colorWithAlphaComponent:0.22].CGColor;
    self.orbRipple0.lineWidth = 1.6;
    self.orbRipple1.lineWidth = 1.3;
    self.orbRipple2.lineWidth = 1.0;
}

- (void)ensureScanLineLayer {
    if (self.scanLineLayer == nil) {
        self.scanLineLayer = [CALayer layer];
        self.scanLineLayer.opacity = 0.0;
        [self.layer addSublayer:self.scanLineLayer];
    }
    self.scanLineLayer.frame = CGRectMake(14.0, 14.0, MAX(10.0, self.bounds.size.width - 28.0), 2.0);
    [self updateScanLineColor];
}

- (void)updateScanLineColor {
    if (self.scanLineLayer == nil) return;
    UIColor *col = (self.visualState == ADPTTVisualCancelArmed)
        ? [UIColor colorWithRed:1.0 green:0.35 blue:0.35 alpha:0.95]
        : (self.theme ? self.theme.recordingColor : [UIColor redColor]);
    self.scanLineLayer.backgroundColor = col.CGColor;
}

- (void)syncEffectLayers {
    BOOL isOrb = (self.pttShape == ADPTTShapeOrb);
    BOOL isTrig = (self.pttShape == ADPTTShapeTrigger);

    if (isOrb) {
        [self ensureOrbLayers];
        self.orbHaloLayer.hidden = NO;
        self.orbRipple0.hidden = NO;
        self.orbRipple1.hidden = NO;
        self.orbRipple2.hidden = NO;
    } else if (self.orbHaloLayer != nil) {
        self.orbHaloLayer.hidden = YES;
        self.orbRipple0.hidden = YES;
        self.orbRipple1.hidden = YES;
        self.orbRipple2.hidden = YES;
    }

    if (isTrig) {
        [self ensureScanLineLayer];
        self.scanLineLayer.hidden = NO;
    } else if (self.scanLineLayer != nil) {
        self.scanLineLayer.hidden = YES;
    }
    [self startAmbientAnimationIfNeeded];
}

- (void)updateOrbRipplesForLevel:(float)lvl {
    if (self.orbRipple0 == nil) return;
    UIColor *ringCol = (self.visualState == ADPTTVisualCancelArmed)
        ? [UIColor colorWithRed:0.95 green:0.30 blue:0.30 alpha:1.0]
        : (self.theme ? self.theme.pttRecTop : [UIColor cyanColor]);
    CGFloat s0 = 1.04 + lvl * 0.16;
    CGFloat s1 = 1.12 + lvl * 0.30;
    CGFloat s2 = 1.20 + lvl * 0.44;
    [CATransaction begin];
    [CATransaction setAnimationDuration:0.08];
    self.orbRipple0.strokeColor = [ringCol colorWithAlphaComponent:0.55].CGColor;
    self.orbRipple1.strokeColor = [ringCol colorWithAlphaComponent:0.38].CGColor;
    self.orbRipple2.strokeColor = [ringCol colorWithAlphaComponent:0.24].CGColor;
    self.orbRipple0.opacity = 0.85;
    self.orbRipple1.opacity = (lvl > 0.08f) ? 0.72 : 0.35;
    self.orbRipple2.opacity = (lvl > 0.25f) ? 0.60 : 0.18;
    self.orbRipple0.transform = CATransform3DMakeScale(s0, s0, 1.0);
    self.orbRipple1.transform = CATransform3DMakeScale(s1, s1, 1.0);
    self.orbRipple2.transform = CATransform3DMakeScale(s2, s2, 1.0);
    [CATransaction commit];
}

- (void)startAmbientAnimationIfNeeded {
    [self stopAmbientAnimations];
    if (self.pttShape == ADPTTShapeOrb && self.orbHaloLayer != nil) {
        if (self.recordingActive) {
            self.orbHaloLayer.opacity = 0.55;
            self.orbHaloLayer.fillColor = [(self.theme ? self.theme.pttRecTop : [UIColor redColor]) colorWithAlphaComponent:0.24].CGColor;
            [self updateOrbRipplesForLevel:MAX(0.12f, self.audioLevel)];
        } else {
            self.orbRipple0.opacity = 0.0;
            self.orbRipple1.opacity = 0.0;
            self.orbRipple2.opacity = 0.0;
            self.orbHaloLayer.fillColor = [(self.theme ? self.theme.pttIdleGlow : [UIColor cyanColor]) colorWithAlphaComponent:0.22].CGColor;
            CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            scale.fromValue = @0.98;
            scale.toValue = @1.16;
            CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
            fade.fromValue = @0.30;
            fade.toValue = @0.68;
            CAAnimationGroup *g = [CAAnimationGroup animation];
            g.animations = @[ scale, fade ];
            g.duration = 2.3;
            g.autoreverses = YES;
            g.repeatCount = HUGE_VALF;
            g.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [self.orbHaloLayer addAnimation:g forKey:@"ad_orb_breathe"];
        }
    } else if (self.pttShape == ADPTTShapeTrigger && self.scanLineLayer != nil) {
        if (self.recordingActive) {
            self.scanLineLayer.opacity = 0.85;
            CGFloat minY = 16.0;
            CGFloat maxY = MAX(minY + 10.0, self.bounds.size.height - 16.0);
            CABasicAnimation *sweep = [CABasicAnimation animationWithKeyPath:@"position.y"];
            sweep.fromValue = @(minY);
            sweep.toValue = @(maxY);
            sweep.duration = 1.25;
            sweep.autoreverses = YES;
            sweep.repeatCount = HUGE_VALF;
            sweep.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [self.scanLineLayer addAnimation:sweep forKey:@"ad_trig_scan"];
        } else {
            self.scanLineLayer.opacity = 0.0;
        }
    }
}

- (void)stopAmbientAnimations {
    [self.orbHaloLayer removeAllAnimations];
    [self.scanLineLayer removeAllAnimations];
    if (self.scanLineLayer != nil) self.scanLineLayer.opacity = 0.0;
}

#pragma mark - Drawing 4 Distinct PTT Geometries

- (void)drawMicOrStopIconAt:(CGPoint)c color:(UIColor *)col scale:(CGFloat)sc {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSaveGState(ctx);
    [col setFill];
    [col setStroke];
    if (self.visualState == ADPTTVisualRecording) {
        CGFloat sq = 13.0 * sc;
        ADAddRoundedRect(ctx, CGRectMake(c.x - sq * 0.5, c.y - sq * 0.5, sq, sq), 2.4 * sc);
        CGContextFillPath(ctx);
    } else if (self.visualState == ADPTTVisualCancelArmed) {
        CGFloat d = 6.5 * sc;
        CGContextSetLineWidth(ctx, 2.8 * sc);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextMoveToPoint(ctx, c.x - d, c.y - d);
        CGContextAddLineToPoint(ctx, c.x + d, c.y + d);
        CGContextMoveToPoint(ctx, c.x + d, c.y - d);
        CGContextAddLineToPoint(ctx, c.x - d, c.y + d);
        CGContextStrokePath(ctx);
    } else {
        CGFloat bw = 8.0 * sc, bh = 13.5 * sc;
        ADAddRoundedRect(ctx, CGRectMake(c.x - bw * 0.5, c.y - 10.5 * sc, bw, bh), bw * 0.5);
        CGContextFillPath(ctx);
        CGContextSetLineWidth(ctx, 2.0 * sc);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextAddArc(ctx, c.x, c.y - 0.5 * sc, 7.0 * sc, 0.0, M_PI, 0);
        CGContextStrokePath(ctx);
        CGContextMoveToPoint(ctx, c.x, c.y + 6.5 * sc);
        CGContextAddLineToPoint(ctx, c.x, c.y + 10.5 * sc);
        CGContextMoveToPoint(ctx, c.x - 4.2 * sc, c.y + 10.5 * sc);
        CGContextAddLineToPoint(ctx, c.x + 4.2 * sc, c.y + 10.5 * sc);
        CGContextStrokePath(ctx);
    }
    CGContextRestoreGState(ctx);
}

- (void)resolveColorsTop:(UIColor **)outTop bot:(UIColor **)outBot
                  border:(UIColor **)outBorder text:(UIColor **)outText {
    ADTheme *t = self.theme;
    UIColor *top = t.pttIdleTop, *bot = t.pttIdleBottom, *bd = t.pttIdleBorder, *tx = t.pttIdleText;
    if (self.visualState == ADPTTVisualRecording) {
        top = t.pttRecTop; bot = t.pttRecBottom; bd = t.pttRecBorder; tx = t.pttRecText;
        if (self.cancelProgress > 0.02) {
            UIColor *dangerTop = [UIColor colorWithRed:0.90 green:0.22 blue:0.21 alpha:1.0];
            UIColor *dangerBot = [UIColor colorWithRed:0.68 green:0.11 blue:0.11 alpha:1.0];
            top = ADBlendColor(top, dangerTop, self.cancelProgress * 0.65);
            bot = ADBlendColor(bot, dangerBot, self.cancelProgress * 0.65);
            bd = ADBlendColor(bd, dangerTop, self.cancelProgress * 0.70);
        }
    } else if (self.visualState == ADPTTVisualCancelArmed) {
        top = t.pttCancelTop; bot = t.pttCancelBottom; bd = t.pttCancelBorder; tx = t.pttCancelText;
    }
    *outTop = top; *outBot = bot; *outBorder = bd; *outText = tx;
}

- (void)drawRect:(CGRect)rect {
    ADTheme *t = self.theme;
    if (t == nil) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    BOOL pressed = self.highlighted;
    CGRect bounds = self.bounds;
    UIColor *top, *bot, *border, *textCol;
    [self resolveColorsTop:&top bot:&bot border:&border text:&textCol];

    if (self.pttShape == ADPTTShapeDial) {
        // TapeDeck circular orange rotary dial (132x132pt) with TP-7 concentric grooves.
        CGFloat inset = pressed ? 3.5 : 2.0;
        CGRect outer = CGRectInset(bounds, inset, inset);
        // Hard bottom offset shadow for tactile physical height.
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithRed:0.12 green:0.13 blue:0.14 alpha:0.95].CGColor);
        CGContextFillEllipseInRect(ctx, CGRectOffset(outer, 0.0, pressed ? 1.5 : 4.0));

        CGContextSaveGState(ctx);
        CGContextAddEllipseInRect(ctx, outer);
        CGContextClip(ctx);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        NSArray *cols = pressed ? @[ (id)bot.CGColor, (id)top.CGColor ] : @[ (id)top.CGColor, (id)bot.CGColor ];
        CGFloat locs[2] = { 0.0, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cols, locs);
        CGPoint c = CGPointMake(CGRectGetMidX(outer), CGRectGetMidY(outer));
        CGContextDrawRadialGradient(ctx, g, CGPointMake(c.x, c.y - 16.0), 4.0, c, outer.size.width * 0.56, 0);
        CGGradientRelease(g);
        CGColorSpaceRelease(cs);

        // Concentric machined reel grooves.
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.13].CGColor);
        CGContextSetLineWidth(ctx, 1.0);
        for (CGFloat r = 28.0; r <= 56.0; r += 9.0) {
            CGContextAddArc(ctx, c.x, c.y, r, 0.0, M_PI * 2.0, 0);
            CGContextStrokePath(ctx);
        }
        // Rotating index dimple dot on the top rim.
        CGContextSetFillColorWithColor(ctx, [textCol colorWithAlphaComponent:0.85].CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(c.x - 2.5, outer.origin.y + 10.0, 5.0, 5.0));
        CGContextRestoreGState(ctx);

        CGContextAddEllipseInRect(ctx, outer);
        CGContextSetStrokeColorWithColor(ctx, border.CGColor);
        CGContextSetLineWidth(ctx, 2.2);
        CGContextStrokePath(ctx);

        CGPoint center = CGPointMake(CGRectGetMidX(outer), CGRectGetMidY(outer) - 10.0);
        [self drawMicOrStopIconAt:center color:textCol scale:1.25];

        UIFont *f = [t statusFont:13.0 bold:YES];
        NSString *lbl = self.mainText ?: @"按住说话";
        [textCol setFill];
        [lbl drawInRect:CGRectMake(outer.origin.x + 12.0, center.y + 20.0, outer.size.width - 24.0, 18.0)
               withFont:f lineBreakMode:NSLineBreakByClipping alignment:NSTextAlignmentCenter];
        return;
    }

    if (self.pttShape == ADPTTShapeOrb) {
        // Aurora luminous breathing sphere (136x136pt).
        CGRect face = CGRectInset(bounds, pressed ? 4.0 : 1.5, pressed ? 4.0 : 1.5);
        CGPoint c = CGPointMake(CGRectGetMidX(face), CGRectGetMidY(face));

        CGContextSaveGState(ctx);
        CGContextAddEllipseInRect(ctx, face);
        CGContextClip(ctx);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        NSArray *cols = pressed ? @[ (id)bot.CGColor, (id)top.CGColor ] : @[ (id)top.CGColor, (id)bot.CGColor ];
        CGFloat locs[2] = { 0.0, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cols, locs);
        CGContextDrawLinearGradient(ctx, g, CGPointMake(c.x - 30.0, CGRectGetMinY(face)),
                                    CGPointMake(c.x + 30.0, CGRectGetMaxY(face)), 0);
        CGGradientRelease(g);
        // Inner soft glass dome specular highlight (startRadius=0 prevents a pinhole gap).
        NSArray *gl = @[ (id)[UIColor colorWithWhite:1.0 alpha:0.32].CGColor,
                         (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor ];
        CGGradientRef gg = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)gl, locs);
        CGContextDrawRadialGradient(ctx, gg, CGPointMake(c.x - 18.0, c.y - 26.0), 0.0,
                                    CGPointMake(c.x - 10.0, c.y - 18.0), face.size.width * 0.48, 0);
        CGGradientRelease(gg);
        CGColorSpaceRelease(cs);
        CGContextRestoreGState(ctx);

        CGContextAddEllipseInRect(ctx, face);
        CGContextSetStrokeColorWithColor(ctx, border.CGColor);
        CGContextSetLineWidth(ctx, 1.6);
        CGContextStrokePath(ctx);

        CGPoint ic = CGPointMake(c.x, c.y - 11.0);
        [self drawMicOrStopIconAt:ic color:textCol scale:1.25];
        UIFont *f = [t bodyFont:13.5 bold:YES];
        [textCol setFill];
        [(self.mainText ?: @"按住说话") drawInRect:CGRectMake(face.origin.x + 12.0, ic.y + 20.0, face.size.width - 24.0, 18.0)
                                        withFont:f lineBreakMode:NSLineBreakByClipping alignment:NSTextAlignmentCenter];
        if (self.subText.length > 0) {
            [[textCol colorWithAlphaComponent:0.80] setFill];
            [self.subText drawInRect:CGRectMake(face.origin.x + 10.0, ic.y + 37.0, face.size.width - 20.0, 14.0)
                            withFont:[t bodyFont:9.5 bold:NO]
                       lineBreakMode:NSLineBreakByTruncatingTail alignment:NSTextAlignmentCenter];
        }
        return;
    }

    if (self.pttShape == ADPTTShapeTrigger) {
        // CyberDeck double-chamfered wide launch trigger with crosshairs & diagonal hatch.
        CGRect face = CGRectInset(bounds, 3.0, 3.0);
        UIBezierPath *poly = ADChamferedRectPath(face, 16.0, 16.0, 16.0, 16.0);

        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, poly.CGPath);
        CGContextClip(ctx);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        NSArray *cols = @[ (id)top.CGColor, (id)bot.CGColor ];
        CGFloat locs[2] = { 0.0, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cols, locs);
        CGContextDrawLinearGradient(ctx, g, CGPointMake(0, CGRectGetMinY(face)),
                                    CGPointMake(0, CGRectGetMaxY(face)), 0);
        CGGradientRelease(g);
        CGColorSpaceRelease(cs);

        // Tactical diagonal hazard hatch bands along left/right edges.
        CGContextSetStrokeColorWithColor(ctx, [border colorWithAlphaComponent:0.16].CGColor);
        CGContextSetLineWidth(ctx, 2.0);
        for (CGFloat y = -30.0; y < face.size.height + 30.0; y += 12.0) {
            CGContextMoveToPoint(ctx, face.origin.x - 4.0, face.origin.y + y);
            CGContextAddLineToPoint(ctx, face.origin.x + 28.0, face.origin.y + y + 28.0);
            CGContextMoveToPoint(ctx, CGRectGetMaxX(face) - 28.0, face.origin.y + y + 28.0);
            CGContextAddLineToPoint(ctx, CGRectGetMaxX(face) + 4.0, face.origin.y + y);
        }
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);

        // Outer glowing chamfer frame.
        CGContextAddPath(ctx, poly.CGPath);
        CGContextSetStrokeColorWithColor(ctx, border.CGColor);
        CGContextSetLineWidth(ctx, 1.8);
        CGContextStrokePath(ctx);

        // Corner targeting crosshairs inside trigger.
        CGContextSetStrokeColorWithColor(ctx, [t.accentColor colorWithAlphaComponent:0.75].CGColor);
        CGContextSetLineWidth(ctx, 1.2);
        CGFloat x0 = face.origin.x + 24.0, x1 = CGRectGetMaxX(face) - 24.0;
        CGFloat y0 = face.origin.y + 18.0, y1 = CGRectGetMaxY(face) - 18.0;
        CGFloat arm = 6.0;
        CGPoint pts[4] = { {x0, y0}, {x1, y0}, {x0, y1}, {x1, y1} };
        for (int i = 0; i < 4; i++) {
            CGContextMoveToPoint(ctx, pts[i].x - arm, pts[i].y);
            CGContextAddLineToPoint(ctx, pts[i].x + arm, pts[i].y);
            CGContextMoveToPoint(ctx, pts[i].x, pts[i].y - arm);
            CGContextAddLineToPoint(ctx, pts[i].x, pts[i].y + arm);
        }
        CGContextStrokePath(ctx);

        // Center micro label + icon + title.
        CGFloat midX = CGRectGetMidX(face), midY = CGRectGetMidY(face);
        UIFont *mainFont = [t statusFont:22.0 bold:YES];
        NSString *title = self.mainText ?: @"按住说话";
        CGSize titleSz = [title sizeWithFont:mainFont];
        CGFloat rowW = 24.0 + 10.0 + titleSz.width;
        CGFloat startX = midX - rowW * 0.5;
        CGFloat textY = self.subText.length > 0 ? midY - 22.0 : midY - titleSz.height * 0.5;
        [self drawMicOrStopIconAt:CGPointMake(startX + 10.0, textY + titleSz.height * 0.5) color:textCol scale:1.05];
        [textCol setFill];
        [title drawInRect:CGRectMake(startX + 34.0, textY, titleSz.width, titleSz.height)
                 withFont:mainFont lineBreakMode:NSLineBreakByClipping alignment:NSTextAlignmentLeft];
        if (self.subText.length > 0) {
            [[textCol colorWithAlphaComponent:0.80] setFill];
            [self.subText drawInRect:CGRectMake(face.origin.x + 20.0, textY + titleSz.height + 6.0, face.size.width - 40.0, 14.0)
                            withFont:[t monoFont:10.5 bold:NO]
                       lineBreakMode:NSLineBreakByTruncatingTail alignment:NSTextAlignmentCenter];
        }
        return;
    }

    // Classic glossy full-width convex bar (300x140pt).
    CGFloat radius = t.pttCornerRadius;
    CGRect face = CGRectMake(1.0, 1.0, bounds.size.width - 2.0, bounds.size.height - 4.0);
    if (!pressed) {
        ADAddRoundedRect(ctx, CGRectOffset(face, 0.0, 2.0), radius);
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0.0 alpha:0.22].CGColor);
        CGContextFillPath(ctx);
    } else {
        face = CGRectOffset(face, 0.0, 1.5);
    }

    CGContextSaveGState(ctx);
    ADAddRoundedRect(ctx, face, radius);
    CGContextClip(ctx);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    NSArray *cols = pressed ? @[ (id)bot.CGColor, (id)top.CGColor ] : @[ (id)top.CGColor, (id)bot.CGColor ];
    CGFloat locs[2] = { 0.0, 1.0 };
    CGGradientRef g = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cols, locs);
    CGContextDrawLinearGradient(ctx, g, CGPointMake(0, CGRectGetMinY(face)),
                                CGPointMake(0, CGRectGetMaxY(face)), 0);
    CGGradientRelease(g);
    CGColorSpaceRelease(cs);

    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:pressed ? 0.06 : 0.18].CGColor);
    CGContextFillRect(ctx, CGRectMake(face.origin.x, face.origin.y, face.size.width, face.size.height * 0.44));
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.35].CGColor);
    CGContextFillRect(ctx, CGRectMake(face.origin.x, face.origin.y + 1.0, face.size.width, 1.0));
    CGContextRestoreGState(ctx);

    ADAddRoundedRect(ctx, face, radius);
    CGContextSetStrokeColorWithColor(ctx, border.CGColor);
    CGContextSetLineWidth(ctx, t.pttBorderWidth);
    CGContextStrokePath(ctx);

    UIFont *mainFont = [t statusFont:24.0 bold:YES];
    NSString *title = self.mainText ?: @"按住说话";
    CGSize titleSz = [title sizeWithFont:mainFont];
    BOOL hasSub = (self.subText.length > 0);
    UIFont *subFont = [t statusFont:11.5 bold:NO];
    CGSize subSz = hasSub ? [self.subText sizeWithFont:subFont] : CGSizeZero;
    CGFloat contentH = titleSz.height + (hasSub ? (5.0 + subSz.height) : 0.0);
    CGFloat topY = CGRectGetMidY(face) - contentH * 0.5;
    CGFloat rowW = 20.0 + 10.0 + titleSz.width;
    CGFloat rowX = face.origin.x + (face.size.width - rowW) * 0.5;
    [self drawMicOrStopIconAt:CGPointMake(rowX + 9.0, topY + titleSz.height * 0.5) color:textCol scale:1.10];

    CGRect titleRect = CGRectMake(rowX + 30.0, topY, titleSz.width, titleSz.height);
    [[UIColor colorWithWhite:0.0 alpha:0.32] setFill];
    [title drawInRect:CGRectOffset(titleRect, 0.0, -1.0) withFont:mainFont
        lineBreakMode:NSLineBreakByClipping alignment:NSTextAlignmentLeft];
    [textCol setFill];
    [title drawInRect:titleRect withFont:mainFont
        lineBreakMode:NSLineBreakByClipping alignment:NSTextAlignmentLeft];
    if (hasSub) {
        [[textCol colorWithAlphaComponent:0.86] setFill];
        [self.subText drawInRect:CGRectMake(face.origin.x + 12.0, topY + titleSz.height + 5.0,
                                            face.size.width - 24.0, subSz.height)
                        withFont:subFont lineBreakMode:NSLineBreakByTruncatingTail alignment:NSTextAlignmentCenter];
    }
}

@end

#pragma mark - ADThemeSwatchView (Mini Layout Wireframe + Color Chips)

@implementation ADThemeSwatchView

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        _cornerRadius = 3.0;
    }
    return self;
}

- (void)setColors:(NSArray *)colors { _colors = colors; [self setNeedsDisplay]; }
- (void)setLayoutStyle:(ADThemeLayoutStyle)layoutStyle { _layoutStyle = layoutStyle; [self setNeedsDisplay]; }

- (void)drawRect:(CGRect)rect {
    if (self.colors.count < 4) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    UIColor *bg = [self.colors objectAtIndex:0];
    UIColor *card = [self.colors objectAtIndex:1];
    UIColor *primary = [self.colors objectAtIndex:2];
    UIColor *accent = [self.colors objectAtIndex:3];
    UIColor *border = self.borderColor ?: [UIColor colorWithWhite:0.5 alpha:0.5];

    // Left 36x40 mini phone layout wireframe.
    CGRect frame = CGRectMake(0.5, 0.5, 34.0, self.bounds.size.height - 1.0);
    ADAddRoundedRect(ctx, frame, (self.layoutStyle == ADThemeLayoutCyberDeck) ? 2.0 : 4.0);
    CGContextSetFillColorWithColor(ctx, bg.CGColor);
    CGContextFillPath(ctx);
    ADAddRoundedRect(ctx, frame, (self.layoutStyle == ADThemeLayoutCyberDeck) ? 2.0 : 4.0);
    CGContextSetStrokeColorWithColor(ctx, border.CGColor);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextStrokePath(ctx);

    CGFloat ix = frame.origin.x + 3.0;
    CGFloat iw = frame.size.width - 6.0;
    CGFloat iy = frame.origin.y + 3.0;
    CGFloat ih = frame.size.height - 6.0;

    switch (self.layoutStyle) {
        case ADThemeLayoutTapeDeck: {
            // Top dark LCD + 3 dots + left paddle + center orange dial + right paddle.
            CGContextSetFillColorWithColor(ctx, card.CGColor);
            CGContextFillRect(ctx, CGRectMake(ix, iy, iw, 6.0));
            CGContextSetFillColorWithColor(ctx, accent.CGColor);
            for (int i = 0; i < 3; i++) {
                CGContextFillEllipseInRect(ctx, CGRectMake(ix + i * 5.0, iy + 8.5, 3.0, 3.0));
            }
            CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.85].CGColor);
            CGContextFillRect(ctx, CGRectMake(ix, iy + 14.0, 6.0, ih - 15.0));
            CGContextSetFillColorWithColor(ctx, accent.CGColor);
            CGContextFillRect(ctx, CGRectMake(ix + iw - 6.0, iy + 14.0, 6.0, ih - 15.0));
            CGContextSetFillColorWithColor(ctx, primary.CGColor);
            CGContextFillEllipseInRect(ctx, CGRectMake(ix + iw * 0.5 - 6.5, iy + 14.5, 13.0, 13.0));
            break;
        }
        case ADThemeLayoutCyberDeck: {
            // Chamfered top bar + asymmetric chamfered keys + bottom wide trigger.
            CGContextSetFillColorWithColor(ctx, card.CGColor);
            CGContextAddPath(ctx, ADChamferedRectPath(CGRectMake(ix, iy, iw, 6.0), 0, 3, 0, 3).CGPath);
            CGContextFillPath(ctx);
            CGContextSetStrokeColorWithColor(ctx, primary.CGColor);
            CGContextSetLineWidth(ctx, 1.0);
            CGContextAddPath(ctx, ADChamferedRectPath(CGRectMake(ix, iy + 9.0, 11.0, 6.0), 3, 0, 0, 0).CGPath);
            CGContextStrokePath(ctx);
            CGContextSetStrokeColorWithColor(ctx, accent.CGColor);
            CGContextAddPath(ctx, ADChamferedRectPath(CGRectMake(ix + 13.0, iy + 9.0, iw - 13.0, 6.0), 0, 3, 0, 0).CGPath);
            CGContextStrokePath(ctx);
            CGContextSetFillColorWithColor(ctx, [primary colorWithAlphaComponent:0.35].CGColor);
            CGContextAddPath(ctx, ADChamferedRectPath(CGRectMake(ix, iy + 19.0, iw, ih - 19.0), 4, 4, 4, 4).CGPath);
            CGContextFillPath(ctx);
            break;
        }
        case ADThemeLayoutAuroraOrb: {
            // Thin top line + 2 capsule pills + centered orb + 2 tiny corner dots.
            CGContextSetFillColorWithColor(ctx, primary.CGColor);
            CGContextFillRect(ctx, CGRectMake(ix, iy + 3.0, iw, 1.5));
            CGContextSetFillColorWithColor(ctx, card.CGColor);
            ADAddRoundedRect(ctx, CGRectMake(ix, iy + 8.0, 12.5, 5.0), 2.5);
            CGContextFillPath(ctx);
            ADAddRoundedRect(ctx, CGRectMake(ix + 15.0, iy + 8.0, 12.5, 5.0), 2.5);
            CGContextFillPath(ctx);
            CGContextSetFillColorWithColor(ctx, primary.CGColor);
            CGContextFillEllipseInRect(ctx, CGRectMake(ix + iw * 0.5 - 6.5, iy + 16.0, 13.0, 13.0));
            CGContextSetFillColorWithColor(ctx, accent.CGColor);
            CGContextFillEllipseInRect(ctx, CGRectMake(ix + 1.0, iy + ih - 5.0, 4.0, 4.0));
            CGContextFillEllipseInRect(ctx, CGRectMake(ix + iw - 5.0, iy + ih - 5.0, 4.0, 4.0));
            break;
        }
        case ADThemeLayoutClassicPlus: {
            // Compact top bar + log card + left 3x2 D-pad + right dual keys + photo/undo row + compact PTT.
            CGContextSetFillColorWithColor(ctx, card.CGColor);
            CGContextFillRect(ctx, CGRectMake(ix, iy, iw, 4.5));
            CGContextFillRect(ctx, CGRectMake(ix, iy + 6.0, iw, 4.5));
            // Left 3x2 mini grid
            for (int r = 0; r < 2; r++) {
                for (int c = 0; c < 3; c++) {
                    CGContextFillRect(ctx, CGRectMake(ix + c * 4.5, iy + 12.0 + r * 4.5, 3.7, 3.6));
                }
            }
            // Right dual stacked primary keys
            CGContextFillRect(ctx, CGRectMake(ix + 15.0, iy + 12.0, iw - 15.0, 3.6));
            CGContextFillRect(ctx, CGRectMake(ix + 15.0, iy + 16.5, iw - 15.0, 3.6));
            // Photo/undo strip
            CGContextSetFillColorWithColor(ctx, accent.CGColor);
            CGContextFillRect(ctx, CGRectMake(ix, iy + 21.5, iw * 0.62, 3.2));
            CGContextSetFillColorWithColor(ctx, card.CGColor);
            CGContextFillRect(ctx, CGRectMake(ix + iw * 0.67, iy + 21.5, iw * 0.33, 3.2));
            // Compact bottom PTT bar
            CGContextSetFillColorWithColor(ctx, primary.CGColor);
            CGContextFillRect(ctx, CGRectMake(ix, iy + 26.0, iw, MAX(6.0, ih - 26.0)));
            break;
        }
        default: {
            // Classic stacked cards + 2 side-by-side keys + slim bar + bottom blue bar.
            CGContextSetFillColorWithColor(ctx, card.CGColor);
            CGContextFillRect(ctx, CGRectMake(ix, iy, iw, 6.0));
            CGContextFillRect(ctx, CGRectMake(ix, iy + 8.0, iw, 5.0));
            CGContextFillRect(ctx, CGRectMake(ix, iy + 15.0, 12.5, 4.5));
            CGContextFillRect(ctx, CGRectMake(ix + 15.0, iy + 15.0, 12.5, 4.5));
            CGContextSetFillColorWithColor(ctx, primary.CGColor);
            CGContextFillRect(ctx, CGRectMake(ix, iy + 22.0, iw, ih - 22.0));
            break;
        }
    }

    // Right column: 2x2 palette chips.
    CGFloat px = 40.0;
    CGFloat chipW = (self.bounds.size.width - px - 3.0) * 0.5;
    CGFloat chipH = (self.bounds.size.height - 5.0) * 0.5;
    for (NSUInteger i = 0; i < 4; i++) {
        CGFloat cx = px + (i % 2) * (chipW + 2.5);
        CGFloat cy = 1.0 + (i / 2) * (chipH + 2.5);
        CGRect cr = CGRectMake(cx, cy, chipW, chipH);
        ADAddRoundedRect(ctx, cr, 2.0);
        CGContextSetFillColorWithColor(ctx, ((UIColor *)[self.colors objectAtIndex:i]).CGColor);
        CGContextFillPath(ctx);
        ADAddRoundedRect(ctx, cr, 2.0);
        CGContextSetStrokeColorWithColor(ctx, border.CGColor);
        CGContextSetLineWidth(ctx, 0.7);
        CGContextStrokePath(ctx);
    }
}

@end
