// SPDX-License-Identifier: MIT
#import "LPPetWindow.h"
#import "LPCat.h"
#import "LPFont.h"
#import <dlfcn.h>
#import <math.h>

@interface LPPetApplication : UIApplication
@end
@implementation LPPetApplication
+ (BOOL)usesScenes { return NO; }
@end

@interface LPPetAppDelegate : NSObject <UIApplicationDelegate>
@end
@implementation LPPetAppDelegate
@end

@interface UIApplication (LPPetPlugin)
- (void)__completeAndRunAsPlugin;
@end

@interface UIWindow (LPPetContext)
- (unsigned)_contextId;
@end

@protocol LPCatalystContext <NSObject>
+ (instancetype)remoteContextWithOptions:(NSDictionary *)options;
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic) float level;
- (unsigned)contextId;
- (BOOL)valid;
- (void)invalidate;
- (void)orderAbove:(unsigned)contextId;
@end

static BOOL LPInvokeClassBOOL(Class cls, NSString *name, BOOL value) {
    SEL sel = NSSelectorFromString(name);
    if (![cls respondsToSelector:sel]) return NO;
    NSMethodSignature *signature = [cls methodSignatureForSelector:sel];
    if (signature.numberOfArguments != 3) return NO;
    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    invocation.target = cls;
    invocation.selector = sel;
    [invocation setArgument:&value atIndex:2];
    [invocation invoke];
    return YES;
}

static BOOL LPInvokeObject(id object, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    if (![object respondsToSelector:sel]) return NO;
    NSMethodSignature *signature = [object methodSignatureForSelector:sel];
    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    invocation.target = object;
    invocation.selector = sel;
    [invocation invoke];
    return YES;
}

static BOOL LPInvokeObjectBOOL(id object, NSString *name, BOOL value) {
    SEL sel = NSSelectorFromString(name);
    if (![object respondsToSelector:sel]) return NO;
    NSMethodSignature *signature = [object methodSignatureForSelector:sel];
    if (signature.numberOfArguments != 3) return NO;
    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    invocation.target = object;
    invocation.selector = sel;
    [invocation setArgument:&value atIndex:2];
    [invocation invoke];
    return YES;
}

@interface LPPetUIKitWindow : UIWindow
@end
@implementation LPPetUIKitWindow
+ (BOOL)_isSystemWindow { return YES; }
+ (BOOL)_allowsContextsInBackground { return YES; }
- (BOOL)_isWindowServerHostingManaged { return NO; }
- (BOOL)_isSecure { return NO; }
- (BOOL)_shouldCreateContextAsSecure { return NO; }
- (BOOL)_ignoresHitTest { return NO; }
- (BOOL)_alwaysGetsContexts { return YES; }
@end

@interface LPPetBody : UIView
@property (nonatomic, copy) void (^petAction)(void);
@end
@implementation LPPetBody
- (BOOL)accessibilityActivate {
    if (!self.petAction) return NO;
    self.petAction();
    return YES;
}
@end

@implementation LPPetWindow {
    UIWindow *_window;
    id<LPCatalystContext> _context;
    CALayer *_hostLayer;
    LPPetBody *_body;
    CALayer *_art;
    CAShapeLayer *_heart;
    CALayer *_badgeBg;
    CATextLayer *_badgeText;
    UIPanGestureRecognizer *_pan;
    CGPoint _fingerOffset;
    NSUInteger _reaction;
    BOOL _clipped;
}

static NSString *gWindowDiagnostic = @"not started";
+ (NSString *)diagnostic { return gWindowDiagnostic; }

+ (BOOL)prepareApplication {
    static BOOL ready;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gWindowDiagnostic = @"loading frameworks";
        void *gs = dlopen("/System/Library/PrivateFrameworks/GraphicsServices.framework/GraphicsServices", RTLD_LOCAL | RTLD_LAZY);
        void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LOCAL | RTLD_LAZY);
        void (*initializeGraphics)(void) = gs ? dlsym(gs, "GSInitialize") : NULL;
        void (*startDisplay)(void) = bks ? dlsym(bks, "BKSDisplayServicesStart") : NULL;
        void (*initializeApp)(void) = dlsym(RTLD_DEFAULT, "UIApplicationInitialize");
        void (*instantiate)(Class) = dlsym(RTLD_DEFAULT, "UIApplicationInstantiateSingleton");
        void (*initializeEvents)(int) = gs ? dlsym(gs, "GSEventInitialize") : NULL;
        void (*addMode)(CFStringRef) = gs ? dlsym(gs, "GSEventPushRunLoopMode") : NULL;
        if (!initializeGraphics || !startDisplay || !initializeApp || !instantiate ||
            !initializeEvents || !addMode ||
            ![LPPetApplication instancesRespondToSelector:@selector(__completeAndRunAsPlugin)]) {
            gWindowDiagnostic = @"missing plugin runtime symbols";
            return;
        }
        (void)[UIScreen class];
        (void)CFRunLoopGetMain();
        initializeGraphics();
        startDisplay();
        initializeApp();
        instantiate(LPPetApplication.class);
        UIApplication *app = UIApplication.sharedApplication;
        if (![app isKindOfClass:LPPetApplication.class]) {
            gWindowDiagnostic = @"application subclass not instantiated";
            return;
        }
        static LPPetAppDelegate *delegate;
        delegate = [LPPetAppDelegate new];
        app.delegate = delegate;
        LPInvokeObjectBOOL(app, @"_accessibilityInit", YES);
        initializeEvents(0);
        addMode(kCFRunLoopDefaultMode);
        [app __completeAndRunAsPlugin];
        LPInvokeClassBOOL(UIWindow.class, @"_setAllWindowsKeepContextInBackground:", YES);
        gWindowDiagnostic = @"ready";
        ready = YES;
    });
    return ready;
}

- (instancetype)initWithFrame:(CGRect)fixedFrame {
    if (!(self = [super init])) return nil;
    if (![UIApplication.sharedApplication isKindOfClass:LPPetApplication.class]) {
        gWindowDiagnostic = @"UIApplication is not plugin";
        return nil;
    }
    dlopen("/System/Library/PrivateFrameworks/AccessibilityUIUtilities.framework/AccessibilityUIUtilities", RTLD_LOCAL | RTLD_LAZY);
    Class windowClass = NSClassFromString(@"AXUIDaemonWindow");
    if (![windowClass isSubclassOfClass:UIWindow.class]) windowClass = LPPetUIKitWindow.class;

    _window = [[windowClass alloc] initWithFrame:[self screenRectForFixed:fixedFrame]];
    LPInvokeObjectBOOL(_window, @"_setAlwaysGetsContexts:", YES);
    _window.hidden = YES;
    _window.backgroundColor = UIColor.clearColor;
    _window.opaque = NO;
    _window.windowLevel = UIWindowLevelStatusBar - 1;

    UIViewController *controller = [UIViewController new];
    _body = [[LPPetBody alloc] initWithFrame:(CGRect){CGPointZero, fixedFrame.size}];
    _body.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _body.backgroundColor = UIColor.clearColor;
    _body.opaque = NO;
    _body.clipsToBounds = NO;
    _body.isAccessibilityElement = YES;
    _body.accessibilityIdentifier = @"luros.pethud";
    _body.accessibilityLabel = @"Luros Pet";
    _body.accessibilityTraits = UIAccessibilityTraitButton;
    controller.view = _body;
    _window.rootViewController = controller;

    _art = [CALayer layer];
    [_body.layer addSublayer:_art];
    _petLayer = LPNewPreviewLayer();
    [_art addSublayer:_petLayer];

    _heart = [CAShapeLayer layer];
    _heart.fillColor = [UIColor colorWithRed:1 green:.34 blue:.46 alpha:1].CGColor;
    _heart.strokeColor = [UIColor colorWithRed:.31 green:.13 blue:.19 alpha:1].CGColor;
    _heart.lineWidth = .55;
    _heart.opacity = 0;
    CGMutablePathRef path = CGPathCreateMutable();
    const CGPoint pts[] = {{0,1},{1,1},{1,0},{3,0},{3,1},{4,1},{4,0},{6,0},{6,1},{7,1},{7,3},{4,6},{3,6},{0,3}};
    CGPathAddLines(path, NULL, pts, sizeof(pts)/sizeof(pts[0]));
    CGPathCloseSubpath(path);
    _heart.path = path;
    CGPathRelease(path);
    _heart.bounds = CGRectMake(-.5, -.5, 8, 7);
    [_art addSublayer:_heart];

    _badgeBg = [CALayer layer];
    _badgeBg.hidden = YES;
    _badgeBg.borderWidth = 1.5;
    _badgeBg.borderColor = [UIColor colorWithWhite:1 alpha:0.95].CGColor;
    _badgeBg.cornerRadius = 0; // crisp pixel box
    [_art addSublayer:_badgeBg];

    _badgeText = [CATextLayer layer];
    _badgeText.alignmentMode = kCAAlignmentCenter;
    _badgeText.wrapped = NO;
    UIFont *font = LPPixelFont(10, YES);
    _badgeText.font = (__bridge CFTypeRef)font;
    _badgeText.fontSize = 10;
    _badgeText.foregroundColor = UIColor.whiteColor.CGColor;
    [_badgeBg addSublayer:_badgeText];

    __weak LPPetWindow *weakSelf = self;
    _body.petAction = ^{ [weakSelf celebrate]; };
    _pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panned:)];
    _pan.maximumNumberOfTouches = 1;
    [_body addGestureRecognizer:_pan];

    if (![self placeInFrame:[self screenRectForFixed:fixedFrame] rotation:0]) {
        return nil;
    }
    _window.hidden = NO;
    [_window makeKeyAndVisible];
    [_window layoutIfNeeded];
    [CATransaction flush];
    BOOL placed = [self placeInFrame:[self screenRectForFixed:fixedFrame] rotation:0];
    unsigned context = 0;
    if (NSClassFromString(@"SBSAccessibilityWindowHostingController") == nil) {
        context = [self attachOwnContext];
    } else {
        context = [_window _contextId];
        if (!context && [_window respondsToSelector:NSSelectorFromString(@"_orderFrontWithoutMakingKey")]) {
            LPInvokeObject(_window, @"_orderFrontWithoutMakingKey");
            [CATransaction flush];
            context = [_window _contextId];
        }
        if (!context) context = [self attachOwnContext];
    }
    if (!placed || !context) {
        [self close];
        return nil;
    }
    gWindowDiagnostic = @"window ready";
    return self;
}

- (CGRect)screenRectForFixed:(CGRect)fixedRect {
    UIScreen *screen = _window.screen ?: UIScreen.mainScreen;
    return [screen.coordinateSpace convertRect:fixedRect fromCoordinateSpace:screen.fixedCoordinateSpace];
}

- (void)syncHostLayer {
    if (!_hostLayer || !_window) return;
    CGFloat scale = (_window.screen ?: UIScreen.mainScreen).scale;
    if (!isfinite(scale) || scale <= 0) scale = 1.0;
    CGRect f = _window.frame;
    _hostLayer.anchorPoint = CGPointZero;
    _hostLayer.bounds = f;
    _hostLayer.position = CGPointMake(f.origin.x * scale, f.origin.y * scale);
    _hostLayer.masksToBounds = _clipped;
    _hostLayer.affineTransform = CGAffineTransformMakeScale(scale, scale);
}

- (void)rebindDisplayContext {
    if (!_window) return;
    if (NSClassFromString(@"SBSAccessibilityWindowHostingController") == nil) {
        if (!_hostLayer) return;
        Class contextClass = NSClassFromString(@"CAContext");
        CFStringRef const *display = dlsym(RTLD_DEFAULT, "kCAContextDisplayable");
        CFStringRef const *ignore = dlsym(RTLD_DEFAULT, "kCAContextIgnoresHitTest");
        if (!display || !ignore || ![contextClass respondsToSelector:@selector(remoteContextWithOptions:)]) return;

        if (_context) {
            _context.layer = nil;
            [_context invalidate];
            _context = nil;
        }
        _context = [(Class<LPCatalystContext>)contextClass remoteContextWithOptions:@{
            (__bridge NSString *)*display: @YES,
            (__bridge NSString *)*ignore: @NO
        }];
        if (!_context) return;
        if ([_context respondsToSelector:@selector(setLevel:)]) {
            _context.level = (float)(UIWindowLevelStatusBar + 100.0);
        }
        if ([_context respondsToSelector:@selector(orderAbove:)]) {
            [_context orderAbove:0];
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [self syncHostLayer];
        _context.layer = _hostLayer;
        [CATransaction commit];
        [_window layoutIfNeeded];
        [CATransaction flush];
        return;
    }

    if (_context) {
        Class contextClass = NSClassFromString(@"CAContext");
        CFStringRef const *display = dlsym(RTLD_DEFAULT, "kCAContextDisplayable");
        CFStringRef const *ignore = dlsym(RTLD_DEFAULT, "kCAContextIgnoresHitTest");
        if (!display || !ignore || ![contextClass respondsToSelector:@selector(remoteContextWithOptions:)]) return;
        _context.layer = nil;
        [_context invalidate];
        _context = [(Class<LPCatalystContext>)contextClass remoteContextWithOptions:@{
            (__bridge NSString *)*display: @NO,
            (__bridge NSString *)*ignore: @NO
        }];
        if (_context) {
            _context.layer = _window.layer;
        }
        [_window layoutIfNeeded];
        [CATransaction flush];
        return;
    }

    _window.hidden = NO;
    [_window makeKeyAndVisible];
    if ([_window respondsToSelector:NSSelectorFromString(@"_orderFrontWithoutMakingKey")]) {
        LPInvokeObject(_window, @"_orderFrontWithoutMakingKey");
    }
    [_window layoutIfNeeded];
    [CATransaction flush];
}

- (unsigned)attachOwnContext {
    Class contextClass = NSClassFromString(@"CAContext");
    if (![contextClass respondsToSelector:@selector(remoteContextWithOptions:)]) return 0;
    CFStringRef const *display = dlsym(RTLD_DEFAULT, "kCAContextDisplayable");
    CFStringRef const *ignore = dlsym(RTLD_DEFAULT, "kCAContextIgnoresHitTest");
    if (!display || !ignore) return 0;
    BOOL directDisplay = (NSClassFromString(@"SBSAccessibilityWindowHostingController") == nil);
    _context = [(Class<LPCatalystContext>)contextClass remoteContextWithOptions:
                @{(__bridge NSString *)*display: @(directDisplay),
                  (__bridge NSString *)*ignore: @NO}];
    if (!_context) return 0;
    if (directDisplay) {
        if ([_context respondsToSelector:@selector(setLevel:)]) {
            _context.level = (float)(UIWindowLevelStatusBar + 100.0);
        }
        if ([_context respondsToSelector:@selector(orderAbove:)]) {
            [_context orderAbove:0];
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _hostLayer = [CALayer layer];
        [_hostLayer addSublayer:_window.layer];
        [self syncHostLayer];
        _context.layer = _hostLayer;
        [CATransaction commit];
    } else {
        _context.layer = _window.layer;
    }
    [_window layoutIfNeeded];
    [CATransaction flush];
    return [_context contextId];
}

- (unsigned)contextID {
    if (_window.hidden) return 0;
    unsigned own = 0;
    if (_context) {
        BOOL valid = ![_context respondsToSelector:@selector(valid)] || [_context valid];
        if (valid) own = [_context contextId];
    }
    return own ? own : [_window _contextId];
}

- (BOOL)placeInFrame:(CGRect)screenRect rotation:(CGFloat)rotation {
    return [self placeInFrame:screenRect
                   canvasSize:screenRect.size
                  spriteFrame:(CGRect){CGPointZero, screenRect.size}
                         edge:LPEdgeFree
                     rotation:rotation];
}

- (BOOL)placeInFrame:(CGRect)screenRect
          canvasSize:(CGSize)canvasSize
         spriteFrame:(CGRect)spriteFrame
                edge:(LPEdge)edge
            rotation:(CGFloat)rotation {
    if (!_window || CGRectIsEmpty(screenRect) || !isfinite(screenRect.origin.x) || !isfinite(screenRect.origin.y)) return NO;
    CGFloat scale = (_window.screen ?: UIScreen.mainScreen).scale;
    if (!isfinite(scale) || scale <= 0) return NO;
    CGRect frame = CGRectMake(round(screenRect.origin.x * scale) / scale,
                              round(screenRect.origin.y * scale) / scale,
                              round(screenRect.size.width * scale) / scale,
                              round(screenRect.size.height * scale) / scale);
    _art.contentsScale = _petLayer.contentsScale = scale;
    _badgeBg.contentsScale = _badgeText.contentsScale = scale;
    if (!CGRectEqualToRect(_window.frame, frame)) _window.frame = frame;
    CGRect actual = _window.frame;
    if (!CGRectIsEmpty(actual) && (fabs(CGRectGetWidth(actual) - frame.size.width) > 1 ||
                                    fabs(CGRectGetHeight(actual) - frame.size.height) > 1 ||
                                    fabs(actual.origin.x - frame.origin.x) > 1 ||
                                    fabs(actual.origin.y - frame.origin.y) > 1)) return NO;
    CGRect bodyFrame = (CGRect){CGPointZero, frame.size};
    if (!CGRectEqualToRect(_body.frame, bodyFrame)) {
        _body.frame = bodyFrame;
    }
    BOOL clipped = (edge != LPEdgeFree);
    _clipped = clipped;
    _window.clipsToBounds = clipped;
    _body.clipsToBounds = clipped;
    _art.masksToBounds = clipped;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self syncHostLayer];
    CGSize artSize = (canvasSize.width > 0 && canvasSize.height > 0) ? canvasSize : frame.size;
    CGRect effectiveSprite = CGRectIsEmpty(spriteFrame) ? (CGRect){CGPointZero, artSize} : spriteFrame;
    _art.bounds = (CGRect){CGPointZero, artSize};
    _art.position = CGPointMake(frame.size.width / 2, frame.size.height / 2);
    _art.affineTransform = CGAffineTransformMakeRotation(rotation);
    _petLayer.frame = effectiveSprite;
    _heart.position = CGPointMake(CGRectGetMinX(effectiveSprite) + effectiveSprite.size.width * .78,
                                  CGRectGetMinY(effectiveSprite) + effectiveSprite.size.height * .18);
    _heart.affineTransform = CGAffineTransformMakeScale(effectiveSprite.size.width / 32.,
                                                        effectiveSprite.size.height / 32.);
    CGFloat badgeSize = 18.0;
    if (edge == LPEdgeLeft) {
        _badgeBg.frame = CGRectMake(MAX(0, artSize.width - badgeSize), 0, badgeSize, badgeSize);
    } else if (edge == LPEdgeRight) {
        _badgeBg.frame = CGRectMake(0, 0, badgeSize, badgeSize);
    } else {
        _badgeBg.frame = CGRectMake(artSize.width - badgeSize + 2, -2, badgeSize, badgeSize);
    }
    _badgeText.frame = CGRectMake(0, 2, badgeSize, badgeSize - 3);
    [CATransaction commit];
    return YES;
}

- (void)setBadgeText:(NSString *)text urgent:(BOOL)urgent {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!text.length) {
        _badgeBg.hidden = YES;
    } else {
        _badgeBg.hidden = NO;
        _badgeBg.backgroundColor = urgent
            ? [UIColor colorWithRed:0.95 green:0.35 blue:0.22 alpha:1.0].CGColor
            : [UIColor colorWithRed:0.20 green:0.49 blue:0.92 alpha:1.0].CGColor;
        _badgeText.string = text;
    }
    [CATransaction commit];
}

- (void)setSuppressed:(BOOL)suppressed opacity:(CGFloat)opacity {
    if (!_window) return;
    CGFloat targetAlpha = suppressed ? 0.0 : MAX(0.0, MIN(1.0, opacity));
    if (fabs(_window.alpha - targetAlpha) > 0.005) {
        _window.alpha = targetAlpha;
    }
    _window.userInteractionEnabled = !suppressed;
}

- (void)celebrate {
    _tapCount++;
    NSUInteger generation = ++_reaction;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _heart.opacity = 1;
    [CATransaction commit];
    if (!UIAccessibilityIsReduceMotionEnabled()) {
        CAKeyframeAnimation *bounce = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.y"];
        CGFloat scale = _petLayer.contentsScale;
        NSMutableArray<NSNumber *> *offsets = [NSMutableArray arrayWithCapacity:19];
        for (int i = 0; i <= 18; i++) {
            CGFloat pixels = round(_petLayer.bounds.size.height * .10 * scale * sin(M_PI * i / 18.));
            [offsets addObject:@(-pixels / scale)];
        }
        bounce.values = offsets;
        bounce.calculationMode = kCAAnimationDiscrete;
        bounce.duration = .30;
        [_petLayer addAnimation:bounce forKey:@"pet.greeting"];
    }
    __weak LPPetWindow *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 900 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        LPPetWindow *s = weakSelf;
        if (!s || s->_reaction != generation) return;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        s->_heart.opacity = 0;
        [CATransaction commit];
    });
}

- (void)panned:(UIPanGestureRecognizer *)pan {
    if (!_move) return;
    id<UICoordinateSpace> fixed = _window.screen.fixedCoordinateSpace;
    CGPoint local = [pan locationInView:_window];
    CGPoint finger = [_window convertPoint:local toCoordinateSpace:fixed];
    if (pan.state == UIGestureRecognizerStateBegan) {
        CGPoint delta = [pan translationInView:_window];
        CGPoint down = [_window convertPoint:CGPointMake(local.x - delta.x, local.y - delta.y) toCoordinateSpace:fixed];
        CGPoint center = [_window convertPoint:CGPointMake(CGRectGetMidX(_window.bounds), CGRectGetMidY(_window.bounds)) toCoordinateSpace:fixed];
        _fingerOffset = CGPointMake(center.x - down.x, center.y - down.y);
    }
    _move(CGPointMake(finger.x + _fingerOffset.x, finger.y + _fingerOffset.y), pan.state);
}

- (void)cancelDrag {
    _pan.enabled = NO;
    _pan.enabled = YES;
}

- (void)close {
    _move = nil;
    _body.petAction = nil;
    [_window.layer removeFromSuperlayer];
    _hostLayer = nil;
    if (_context) {
        _context.layer = nil;
        [_context invalidate];
        _context = nil;
    }
    _window.hidden = YES;
    _window.rootViewController = nil;
    _window = nil;
}
@end
