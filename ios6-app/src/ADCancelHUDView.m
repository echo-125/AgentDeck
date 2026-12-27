//
//  ADCancelHUDView.m
//

#import "ADCancelHUDView.h"
#import <QuartzCore/QuartzCore.h>

static const CGFloat kADPullStartDy = 12.0;
static const CGFloat kADCancelEnterDy = 58.0;

#pragma mark - Vector Glyph Helper Views

@interface ADChevronPairView : UIView
@end

@implementation ADChevronPairView

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGFloat cx = CGRectGetMidX(self.bounds);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineWidth(ctx, 1.8);

    // Upper chevron (softer)
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.55].CGColor);
    CGContextMoveToPoint(ctx, cx - 5.0, 7.5);
    CGContextAddLineToPoint(ctx, cx, 3.0);
    CGContextAddLineToPoint(ctx, cx + 5.0, 7.5);
    CGContextStrokePath(ctx);

    // Lower chevron (brighter)
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.95].CGColor);
    CGContextMoveToPoint(ctx, cx - 5.0, 13.0);
    CGContextAddLineToPoint(ctx, cx, 8.5);
    CGContextAddLineToPoint(ctx, cx + 5.0, 13.0);
    CGContextStrokePath(ctx);
}

@end

@interface ADCancelIconView : UIView
@property (nonatomic, assign) BOOL armed;
@end

@implementation ADCancelIconView

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
    }
    return self;
}

- (void)setArmed:(BOOL)armed {
    if (_armed == armed) return;
    _armed = armed;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGFloat cx = CGRectGetMidX(self.bounds);
    CGFloat cy = CGRectGetMidY(self.bounds);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    if (self.armed) {
        // Bold crisp white X.
        CGContextSetStrokeColorWithColor(ctx, [UIColor whiteColor].CGColor);
        CGContextSetLineWidth(ctx, 3.6);
        CGFloat d = 10.5;
        CGContextMoveToPoint(ctx, cx - d, cy - d);
        CGContextAddLineToPoint(ctx, cx + d, cy + d);
        CGContextMoveToPoint(ctx, cx + d, cy - d);
        CGContextAddLineToPoint(ctx, cx - d, cy + d);
        CGContextStrokePath(ctx);
    } else {
        // Crisp vector trash / discard icon.
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.92].CGColor);
        CGContextSetLineWidth(ctx, 2.0);
        // Lid bar + handle
        CGContextMoveToPoint(ctx, cx - 10.0, cy - 6.0);
        CGContextAddLineToPoint(ctx, cx + 10.0, cy - 6.0);
        CGContextMoveToPoint(ctx, cx - 4.0, cy - 6.0);
        CGContextAddLineToPoint(ctx, cx - 3.5, cy - 9.5);
        CGContextAddLineToPoint(ctx, cx + 3.5, cy - 9.5);
        CGContextAddLineToPoint(ctx, cx + 4.0, cy - 6.0);
        // Bucket body
        CGContextMoveToPoint(ctx, cx - 7.5, cy - 4.0);
        CGContextAddLineToPoint(ctx, cx - 6.0, cy + 10.0);
        CGContextAddLineToPoint(ctx, cx + 6.0, cy + 10.0);
        CGContextAddLineToPoint(ctx, cx + 7.5, cy - 4.0);
        // Vertical ribs
        CGContextMoveToPoint(ctx, cx - 2.6, cy - 1.0);
        CGContextAddLineToPoint(ctx, cx - 2.2, cy + 6.5);
        CGContextMoveToPoint(ctx, cx + 2.6, cy - 1.0);
        CGContextAddLineToPoint(ctx, cx + 2.2, cy + 6.5);
        CGContextStrokePath(ctx);
    }
}

@end

#pragma mark - ADCancelHUDView

@interface ADCancelHUDView ()
@property (nonatomic, assign) ADCancelHUDState hudState;
@property (nonatomic, strong) UIView *hintPill;
@property (nonatomic, strong) ADChevronPairView *chevronView;
@property (nonatomic, strong) UILabel *hintLabel;

@property (nonatomic, strong) UIView *targetContainer;
@property (nonatomic, strong) CAShapeLayer *pulseRingLayer;
@property (nonatomic, strong) UIView *targetDisc;
@property (nonatomic, strong) CAShapeLayer *trackLayer;
@property (nonatomic, strong) CAShapeLayer *progressLayer;
@property (nonatomic, strong) ADCancelIconView *iconView;
@property (nonatomic, strong) UIView *captionPill;
@property (nonatomic, strong) UILabel *captionLabel;
@property (nonatomic, assign) NSUInteger animEpoch;
@end

@implementation ADCancelHUDView

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        self.hidden = YES;
        _hudState = ADCancelHUDHidden;
        [self buildHintPill];
        [self buildTargetContainer];
    }
    return self;
}

- (void)buildHintPill {
    UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 118, 28)];
    pill.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.84];
    pill.layer.cornerRadius = 14.0;
    pill.layer.borderWidth = 1.0;
    pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    pill.alpha = 0.0;
    self.hintPill = pill;

    self.chevronView = [[ADChevronPairView alloc] initWithFrame:CGRectMake(12, 6, 18, 16)];
    [pill addSubview:self.chevronView];

    self.hintLabel = [[UILabel alloc] initWithFrame:CGRectMake(32, 0, 76, 28)];
    self.hintLabel.backgroundColor = [UIColor clearColor];
    self.hintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.95];
    self.hintLabel.font = [UIFont boldSystemFontOfSize:12.5];
    self.hintLabel.text = @"上滑取消";
    [pill addSubview:self.hintLabel];

    [self addSubview:pill];
}

- (void)buildTargetContainer {
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 148, 122)];
    box.backgroundColor = [UIColor clearColor];
    box.alpha = 0.0;
    self.targetContainer = box;

    CGPoint discCenter = CGPointMake(74.0, 44.0);
    CGFloat discSize = 78.0;

    // Expanding pulse ring behind the target disc when armed.
    UIBezierPath *pulsePath = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(0, 0, discSize, discSize)];
    self.pulseRingLayer = [CAShapeLayer layer];
    self.pulseRingLayer.bounds = CGRectMake(0, 0, discSize, discSize);
    self.pulseRingLayer.position = discCenter;
    self.pulseRingLayer.path = pulsePath.CGPath;
    self.pulseRingLayer.fillColor = [UIColor colorWithRed:0.898 green:0.224 blue:0.208 alpha:0.42].CGColor;
    self.pulseRingLayer.opacity = 0.0;
    [box.layer addSublayer:self.pulseRingLayer];

    UIView *disc = [[UIView alloc] initWithFrame:CGRectMake(discCenter.x - discSize * 0.5,
                                                            discCenter.y - discSize * 0.5,
                                                            discSize, discSize)];
    disc.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.14 alpha:0.90];
    disc.layer.cornerRadius = discSize * 0.5;
    disc.layer.borderWidth = 1.0;
    disc.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    self.targetDisc = disc;
    [box addSubview:disc];

    // Circular track + progress arc around the inner perimeter.
    CGFloat arcR = discSize * 0.5 - 4.0;
    CGPoint innerCenter = CGPointMake(discSize * 0.5, discSize * 0.5);
    UIBezierPath *arcPath = [UIBezierPath bezierPathWithArcCenter:innerCenter
                                                           radius:arcR
                                                       startAngle:-M_PI_2
                                                         endAngle:(M_PI * 1.5)
                                                        clockwise:YES];
    self.trackLayer = [CAShapeLayer layer];
    self.trackLayer.frame = disc.bounds;
    self.trackLayer.path = arcPath.CGPath;
    self.trackLayer.fillColor = [UIColor clearColor].CGColor;
    self.trackLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    self.trackLayer.lineWidth = 3.2;
    [disc.layer addSublayer:self.trackLayer];

    self.progressLayer = [CAShapeLayer layer];
    self.progressLayer.frame = disc.bounds;
    self.progressLayer.path = arcPath.CGPath;
    self.progressLayer.fillColor = [UIColor clearColor].CGColor;
    self.progressLayer.strokeColor = [UIColor colorWithRed:1.0 green:0.44 blue:0.26 alpha:1.0].CGColor;
    self.progressLayer.lineWidth = 3.6;
    self.progressLayer.lineCap = kCALineCapRound;
    self.progressLayer.strokeEnd = 0.0;
    [disc.layer addSublayer:self.progressLayer];

    self.iconView = [[ADCancelIconView alloc] initWithFrame:CGRectMake(20, 20, 38, 38)];
    [disc addSubview:self.iconView];

    UIView *cap = [[UIView alloc] initWithFrame:CGRectMake(6, 92, 136, 26)];
    cap.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.14 alpha:0.90];
    cap.layer.cornerRadius = 13.0;
    cap.layer.borderWidth = 1.0;
    cap.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    self.captionPill = cap;

    self.captionLabel = [[UILabel alloc] initWithFrame:cap.bounds];
    self.captionLabel.backgroundColor = [UIColor clearColor];
    self.captionLabel.textAlignment = NSTextAlignmentCenter;
    self.captionLabel.textColor = [UIColor whiteColor];
    self.captionLabel.font = [UIFont boldSystemFontOfSize:12.5];
    self.captionLabel.text = @"继续上滑取消";
    [cap addSubview:self.captionLabel];

    [box addSubview:cap];
    [self addSubview:box];
}

- (void)startChevronAnimation {
    [self.chevronView.layer removeAllAnimations];
    CAKeyframeAnimation *move = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.y"];
    move.values = @[ @3.0, @-3.5, @-3.5 ];
    move.keyTimes = @[ @0.0, @0.75, @1.0 ];
    move.duration = 1.05;
    move.repeatCount = HUGE_VALF;

    CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    fade.values = @[ @0.25, @1.0, @0.12 ];
    fade.keyTimes = @[ @0.0, @0.45, @1.0 ];
    fade.duration = 1.05;
    fade.repeatCount = HUGE_VALF;

    [self.chevronView.layer addAnimation:move forKey:@"ad_chev_move"];
    [self.chevronView.layer addAnimation:fade forKey:@"ad_chev_fade"];
}

- (void)stopChevronAnimation {
    [self.chevronView.layer removeAllAnimations];
}

- (void)startPulseRingAnimation {
    [self.pulseRingLayer removeAllAnimations];
    CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    scale.fromValue = @0.96;
    scale.toValue = @1.52;

    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue = @0.62;
    fade.toValue = @0.0;

    CAAnimationGroup *group = [CAAnimationGroup animation];
    group.animations = @[ scale, fade ];
    group.duration = 0.85;
    group.repeatCount = HUGE_VALF;
    group.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [self.pulseRingLayer addAnimation:group forKey:@"ad_cancel_pulse"];
}

- (void)stopPulseRingAnimation {
    [self.pulseRingLayer removeAllAnimations];
    self.pulseRingLayer.opacity = 0.0;
}

- (void)positionTargetDefault {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat targetY = MAX(72.0, MIN(h * 0.25, 118.0));
    self.targetContainer.center = CGPointMake(w * 0.5, targetY + 56.0);
}

- (void)showHintAboveFrame:(CGRect)pttFrame {
    self.animEpoch++;
    self.hidden = NO;
    [self.superview bringSubviewToFront:self];
    self.hudState = ADCancelHUDHint;

    CGFloat cx = CGRectGetMidX(pttFrame);
    CGFloat pillY = CGRectGetMinY(pttFrame) - 22.0;
    if (pillY < 26.0) pillY = 26.0;
    self.hintPill.center = CGPointMake(cx, pillY);
    [self positionTargetDefault];

    [self stopPulseRingAnimation];
    self.targetContainer.alpha = 0.0;
    self.targetContainer.transform = CGAffineTransformMakeScale(0.88, 0.88);
    self.iconView.armed = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.progressLayer.strokeEnd = 0.0;
    [CATransaction commit];

    self.hintPill.transform = CGAffineTransformMakeTranslation(0, 6.0);
    [UIView animateWithDuration:0.16 animations:^{
        self.hintPill.alpha = 1.0;
        self.hintPill.transform = CGAffineTransformIdentity;
    }];
    [self startChevronAnimation];
}

- (void)updateWithVerticalDistance:(CGFloat)dy armed:(BOOL)armed {
    if (self.hidden) return;
    [self.superview bringSubviewToFront:self];

    if (dy < kADPullStartDy && !armed) {
        if (self.hudState != ADCancelHUDHint) {
            self.hudState = ADCancelHUDHint;
            [self stopPulseRingAnimation];
            [self startChevronAnimation];
            [UIView animateWithDuration:0.16 animations:^{
                self.hintPill.alpha = 1.0;
                self.targetContainer.alpha = 0.0;
                self.targetContainer.transform = CGAffineTransformMakeTranslation(0, 10.0);
            }];
        }
        return;
    }

    CGFloat progress = (dy - kADPullStartDy) / (kADCancelEnterDy - kADPullStartDy);
    if (progress < 0.0) progress = 0.0;
    if (progress > 1.0) progress = 1.0;
    if (armed) progress = 1.0;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.progressLayer.strokeEnd = progress;
    [CATransaction commit];

    if (armed) {
        if (self.hudState != ADCancelHUDArmed) {
            self.hudState = ADCancelHUDArmed;
            [self stopChevronAnimation];
            self.iconView.armed = YES;
            self.captionLabel.text = @"松手取消发送";
            self.captionLabel.font = [UIFont boldSystemFontOfSize:13.0];

            UIColor *dangerRed = [UIColor colorWithRed:0.898 green:0.224 blue:0.208 alpha:0.96];
            self.progressLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.95].CGColor;
            self.trackLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;

            [UIView animateWithDuration:0.14 animations:^{
                self.hintPill.alpha = 0.0;
                self.targetContainer.alpha = 1.0;
                self.targetDisc.backgroundColor = dangerRed;
                self.targetDisc.layer.borderColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.78 alpha:0.9].CGColor;
                self.captionPill.backgroundColor = dangerRed;
                self.captionPill.layer.borderColor = [UIColor colorWithRed:1.0 green:0.80 blue:0.80 alpha:0.85].CGColor;
            }];

            // Elastic bounce 1.0 -> 1.18 -> 1.08 on threshold crossing.
            self.targetContainer.transform = CGAffineTransformMakeScale(1.08, 1.08);
            CAKeyframeAnimation *bounce = [CAKeyframeAnimation animationWithKeyPath:@"transform.scale"];
            bounce.values = @[ @1.0, @1.18, @1.08 ];
            bounce.keyTimes = @[ @0.0, @0.45, @1.0 ];
            bounce.duration = 0.24;
            bounce.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [self.targetContainer.layer addAnimation:bounce forKey:@"ad_cancel_bounce"];

            [self startPulseRingAnimation];
        }
    } else {
        BOOL enteringPull = (self.hudState != ADCancelHUDPulling);
        self.hudState = ADCancelHUDPulling;
        self.iconView.armed = NO;
        self.captionLabel.text = @"继续上滑取消";
        self.captionLabel.font = [UIFont boldSystemFontOfSize:12.5];
        self.progressLayer.strokeColor = [UIColor colorWithRed:1.0 green:0.44 blue:0.26 alpha:1.0].CGColor;
        self.trackLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;

        if (enteringPull) {
            [self stopChevronAnimation];
            [self stopPulseRingAnimation];
            [UIView animateWithDuration:0.16 animations:^{
                self.hintPill.alpha = 0.0;
                self.targetContainer.alpha = 1.0;
                self.targetContainer.transform = CGAffineTransformIdentity;
                self.targetDisc.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.14 alpha:0.90];
                self.targetDisc.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
                self.captionPill.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.14 alpha:0.90];
                self.captionPill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
            }];
        }
    }
}

- (void)playCancelDismissAnimation {
    NSUInteger epoch = ++self.animEpoch;
    self.hudState = ADCancelHUDHidden;
    [self stopChevronAnimation];
    [self stopPulseRingAnimation];
    [self.targetContainer.layer removeAnimationForKey:@"ad_cancel_bounce"];

    if (self.hidden) return;
    [UIView animateWithDuration:0.18
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseIn
                     animations:^{
                         self.hintPill.alpha = 0.0;
                         self.targetContainer.alpha = 0.0;
                         self.targetContainer.transform = CGAffineTransformMakeScale(0.45, 0.45);
                     }
                     completion:^(BOOL finished) {
                         if (epoch != self.animEpoch) return;
                         self.hidden = YES;
                         self.targetContainer.transform = CGAffineTransformIdentity;
                     }];
}

- (void)hideAnimated:(BOOL)animated {
    NSUInteger epoch = ++self.animEpoch;
    self.hudState = ADCancelHUDHidden;
    [self stopChevronAnimation];
    [self stopPulseRingAnimation];
    [self.targetContainer.layer removeAnimationForKey:@"ad_cancel_bounce"];

    if (self.hidden) return;
    if (!animated) {
        self.hintPill.alpha = 0.0;
        self.targetContainer.alpha = 0.0;
        self.targetContainer.transform = CGAffineTransformIdentity;
        self.hidden = YES;
        return;
    }
    [UIView animateWithDuration:0.15
                     animations:^{
                         self.hintPill.alpha = 0.0;
                         self.targetContainer.alpha = 0.0;
                     }
                     completion:^(BOOL finished) {
                         if (epoch != self.animEpoch) return;
                         self.hidden = YES;
                         self.targetContainer.transform = CGAffineTransformIdentity;
                     }];
}

@end
