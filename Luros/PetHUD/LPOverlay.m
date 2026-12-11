// SPDX-License-Identifier: MIT
#import "LPCharacter.h"
#import "LPContextMenu.h"
#import "LPFont.h"
#import "LPMarqueeBubble.h"
#import "LPPetWindow.h"
#import "LPSession.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <math.h>
#import <notify.h>
#import <os/log.h>
#import <unistd.h>

@protocol LPDrawingContext <NSObject>
+ (instancetype)remoteContextWithOptions:(NSDictionary *)options;
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic, readonly) unsigned contextId;
@property (nonatomic) float level;
- (BOOL)valid;
- (void)invalidate;
- (void)orderAbove:(unsigned)contextId;
@end

@protocol LPWindowHost <NSObject>
- (void)registerWindowWithContextID:(unsigned)contextId atLevel:(double)level;
- (void)unregisterWindowWithContextID:(unsigned)contextId;
@end

@protocol LPOrientationUpdate <NSObject>
- (NSInteger)orientation;
@end

@protocol LPOrientationSource <NSObject>
- (NSInteger)activeInterfaceOrientation;
- (void)setHandler:(void (^)(id<LPOrientationUpdate> update))handler;
- (void)invalidate;
@end

@protocol LPAXEvent <NSObject>
+ (instancetype)representationWithHIDEvent:(void *)event hidStreamIdentifier:(NSString *)stream;
- (CGPoint)location;
- (BOOL)isTouchDown;
- (BOOL)isMove;
- (BOOL)isLift;
- (BOOL)isCancel;
@end

static LPResolveDataRootBlock gDataRootBlock = nil;
static LPResolveSnapshotBlock gSnapshotBlock = nil;
static LPStopSessionBlock gStopSessionBlock = nil;
static LPListAvatarIDsBlock gListAvatarsBlock = nil;
static LPResolveLocalizedBlock gLocalizedBlock = nil;
static LPSubmitApprovalBlock gSubmitApprovalBlock = nil;
static LPRunPluginActionBlock gRunPluginActionBlock = nil;

void LPPetHUDRegisterCallbacks(
    LPResolveDataRootBlock dataRootBlock,
    LPResolveSnapshotBlock snapshotBlock,
    LPStopSessionBlock stopSessionBlock,
    LPListAvatarIDsBlock listAvatarsBlock,
    LPResolveLocalizedBlock localizedBlock
) {
    gDataRootBlock = [dataRootBlock copy];
    gSnapshotBlock = [snapshotBlock copy];
    gStopSessionBlock = [stopSessionBlock copy];
    gListAvatarsBlock = [listAvatarsBlock copy];
    gLocalizedBlock = [localizedBlock copy];
}

void LPPetHUDRegisterApprovalCallback(LPSubmitApprovalBlock submitApprovalBlock) {
    gSubmitApprovalBlock = [submitApprovalBlock copy];
}

void LPPetHUDRegisterPluginActionCallback(LPRunPluginActionBlock runPluginActionBlock) {
    gRunPluginActionBlock = [runPluginActionBlock copy];
}

@implementation LPHUDPluginAction
@end

@implementation LPHUDMenuSessionItem
@end

@implementation LPHUDQuestionOption
@end

@implementation LPHUDPendingApproval
@end

@implementation LPHUDResolvedSnapshot
@end

@class LPOverlay;
static LPOverlay *gActiveOverlay = nil;
static void (*gRegisterTouchCallback)(void (*)(void *, void *, void *, void *)) = NULL;
static void LPTouchEventCallback(void *target, void *refcon, void *service, void *event);

static NSString *LPCAOption(const char *name) {
    CFStringRef const *address = dlsym(RTLD_DEFAULT, name);
    return address ? (__bridge NSString *)*address : nil;
}

typedef struct {
    CGSize fixed, canvas;
    CGRect pet;
    CGRect hit;
    CGFloat angle, scale;
    CGAffineTransform toFixed;
} LPGeometry;

static const CGFloat kEdgeInset = 4.0;
static const CGFloat kDockedHitPad = 4.0;

static LPGeometry ComputePetGeometry(LPSettings s, UIInterfaceOrientation orientation, CGRect visibleNormalized) {
    UIScreen *screen = UIScreen.mainScreen;
    LPGeometry g = {.fixed = screen.fixedCoordinateSpace.bounds.size, .scale = screen.scale};
    if (g.fixed.width <= 0 || g.fixed.height <= 0 || g.scale <= 0) return g;
    g.canvas = UIInterfaceOrientationIsLandscape(orientation) ? CGSizeMake(g.fixed.height, g.fixed.width) : g.fixed;
    switch (orientation) {
        case UIInterfaceOrientationLandscapeLeft: g.angle = -M_PI_2; break;
        case UIInterfaceOrientationLandscapeRight: g.angle = M_PI_2; break;
        case UIInterfaceOrientationPortraitUpsideDown: g.angle = M_PI; break;
        default: break;
    }
    CGFloat side = MIN(s.size, MIN(g.canvas.width, g.canvas.height) - 2 * kEdgeInset);
    if (side <= 0) return g;
    CGFloat x = kEdgeInset + s.x * (g.canvas.width - side - 2 * kEdgeInset);
    if (s.edge > 0.5) x = (s.edge < 1.5) ? 0 : MAX(0, g.canvas.width - side);
    CGFloat y = kEdgeInset + s.y * (g.canvas.height - side - 2 * kEdgeInset);
    g.pet = CGRectMake(round(x * g.scale) / g.scale, round(y * g.scale) / g.scale, side, side);
    g.hit = g.pet;
    if (s.edge > 0.5) {
        if (CGRectIsEmpty(visibleNormalized) ||
            !isfinite(visibleNormalized.origin.x) || !isfinite(visibleNormalized.origin.y) ||
            !isfinite(visibleNormalized.size.width) || !isfinite(visibleNormalized.size.height)) {
            visibleNormalized = CGRectMake(0, 0, 1, 1);
        }
        CGRect vis = CGRectMake(g.pet.origin.x + visibleNormalized.origin.x * side,
                                g.pet.origin.y + visibleNormalized.origin.y * side,
                                visibleNormalized.size.width * side,
                                visibleNormalized.size.height * side);
        CGFloat minW = MIN(side, 22.0);
        CGFloat minH = MIN(side, 26.0);
        CGFloat hitLeft, hitRight;
        if (s.edge < 1.5) {
            hitLeft = CGRectGetMinX(g.pet);
            hitRight = CGRectGetMaxX(vis) + kDockedHitPad;
            if (hitRight - hitLeft < minW) hitRight = hitLeft + minW;
        } else {
            hitRight = CGRectGetMaxX(g.pet);
            hitLeft = CGRectGetMinX(vis) - kDockedHitPad;
            if (hitRight - hitLeft < minW) hitLeft = hitRight - minW;
        }
        CGFloat hitTop = CGRectGetMinY(vis) - kDockedHitPad;
        CGFloat hitBottom = CGRectGetMaxY(vis) + kDockedHitPad;
        if (hitBottom - hitTop < minH) {
            CGFloat extra = (minH - (hitBottom - hitTop)) * 0.5;
            hitTop -= extra;
            hitBottom += extra;
        }
        hitLeft = MAX(CGRectGetMinX(g.pet), MIN(hitLeft, CGRectGetMaxX(g.pet) - minW));
        hitRight = MIN(CGRectGetMaxX(g.pet), MAX(hitRight, hitLeft + minW));
        hitTop = MAX(CGRectGetMinY(g.pet), MIN(hitTop, CGRectGetMaxY(g.pet) - minH));
        hitBottom = MIN(CGRectGetMaxY(g.pet), MAX(hitBottom, hitTop + minH));

        hitLeft = MAX(CGRectGetMinX(g.pet), floor(hitLeft * g.scale) / g.scale);
        hitRight = MIN(CGRectGetMaxX(g.pet), ceil(hitRight * g.scale) / g.scale);
        hitTop = MAX(CGRectGetMinY(g.pet), floor(hitTop * g.scale) / g.scale);
        hitBottom = MIN(CGRectGetMaxY(g.pet), ceil(hitBottom * g.scale) / g.scale);
        if (hitRight > hitLeft && hitBottom > hitTop) {
            g.hit = CGRectMake(hitLeft, hitTop, hitRight - hitLeft, hitBottom - hitTop);
        }
    }
    CGAffineTransform t = CGAffineTransformMakeTranslation(g.fixed.width / 2, g.fixed.height / 2);
    t = CGAffineTransformRotate(t, g.angle);
    g.toFixed = CGAffineTransformTranslate(t, -g.canvas.width / 2, -g.canvas.height / 2);
    return g;
}

@interface LPOverlay : NSObject
@property (readonly) unsigned contextID;
@property (nonatomic, copy) void (^onRequestPassThroughSwitch)(void);
- (BOOL)openInteractive:(BOOL)interactive;
- (void)handleHIDEvent:(void *)event;
- (BOOL)handle:(LPOperation)op settings:(LPSettings)settings fields:(LPFieldMask)fields report:(LPReport *)report;
- (void)reloadAppearance;
- (void)refreshState;
- (void)close;
@end

@implementation LPOverlay {
    id<LPDrawingContext> _context;
    id<LPWindowHost> _host;
    id<LPOrientationSource> _orientationObserver;
    LPPetWindow *_petWindow;
    LPMarqueeBubble *_bubble;
    LPContextMenu *_contextMenu;
    CALayer *_root, *_plane, *_petLayer;
    CALayer *_badgeBg;
    CATextLayer *_badgeText;
    UIInterfaceOrientation _orientation;
    LPSettings _settings;
    LPGeometry _geometry;
    unsigned _registeredID;
    uint32_t _drops;
    CGPoint _dragOrigin;
    BOOL _dragging, _closed;

    // Touch state machine (canvas coordinates)
    BOOL _touchActive, _touchMoved, _longPressFired;
    CGPoint _touchStartCanvas;
    NSUInteger _touchGeneration;
    NSTimeInterval _lastInteractionAt;

    // Appearance & arbitration state
    NSString *_avatarID;
    NSString *_petsRoot;
    LPHUDResolvedSnapshot *_snapshot;
    NSString *_pinnedSessionID;
    NSString *_currentFocusID;
    NSString *_lastAnimatedAvatar;
    LPMood _lastAnimatedMood;
    LPEdge _lastAnimatedEdge;
    double _lastAnimatedFPS;
    BOOL _lastReduceMotion;
    size_t _lastAnimatedPixels;
    NSUInteger _appearanceEpoch;
    NSUInteger _renderedEpoch;

    // Bubble visibility state
    BOOL _bubbleUserExpanded;
    NSTimeInterval _bubbleAutoHideDeadline;
    NSTimeInterval _smartFlashDeadline;
    LPMood _lastSmartFlashMood;
    NSString *_lastSmartFlashSession;
    NSString *_optimisticallyResolvedApprovalID;
    NSTimeInterval _optimisticallyResolvedAt;

    // Observers & timer
    int _appearanceToken, _stateToken, _pluginToken, _lockToken, _blankToken;
    BOOL _observingAppearance, _observingState, _observingPlugin, _observingLock, _observingBlank;
    NSString *_lastPluginBubbleID;
    NSString *_activePluginBubbleText;
    NSTimeInterval _pluginBubbleDeadline;
    BOOL _isLocked, _isBlanked, _needsRebindAfterUnlock;
    NSUInteger _rebindGeneration;
    double _lastFocusCompletedAt;
    dispatch_source_t _heartbeatTimer;
}

- (unsigned)contextID {
    if (_petWindow) return _petWindow.contextID;
    if ([_context respondsToSelector:@selector(valid)] && ![_context valid]) return 0;
    return _context.contextId;
}

- (LPEdge)currentEdge {
    if (_settings.edge > 0.5) return _settings.edge < 1.5 ? LPEdgeLeft : LPEdgeRight;
    return LPEdgeFree;
}

- (LPGeometry)currentGeometry {
    LPEdge edge = [self currentEdge];
    CGRect visible = CGRectMake(0, 0, 1, 1);
    if (edge != LPEdgeFree) {
        LPMood mood = _snapshot ? _snapshot.mood : (LPMood)(NSInteger)_settings.action;
        NSString *avatar = _avatarID.length ? _avatarID : @"builtin.cat";
        visible = LPCharacterVisibleBoundsForAvatar(avatar, mood, edge, [self petsRootPath]);
    }
    return ComputePetGeometry(_settings, _orientation, visible);
}

- (NSString *)petsRootPath {
    if (!_petsRoot.length && gDataRootBlock) {
        NSString *root = gDataRootBlock();
        if (root.length) _petsRoot = [root stringByAppendingPathComponent:@"Pets"];
    }
    return _petsRoot;
}

- (BOOL)makePassiveCanvas {
    Class<LPDrawingContext> cls = (Class)NSClassFromString(@"CAContext");
    NSString *ignoreHit = LPCAOption("kCAContextIgnoresHitTest");
    NSString *displayable = LPCAOption("kCAContextDisplayable");
    if (!ignoreHit || !displayable || ![cls respondsToSelector:@selector(remoteContextWithOptions:)]) return NO;
    BOOL directDisplay = (_host == nil);
    _context = [cls remoteContextWithOptions:@{ignoreHit: @YES, displayable: @(directDisplay)}];
    if (![_context respondsToSelector:@selector(setLayer:)] || ![_context respondsToSelector:@selector(contextId)]) return NO;
    if (directDisplay) {
        if ([_context respondsToSelector:@selector(setLevel:)]) {
            _context.level = (float)(UIWindowLevelStatusBar + 100.0);
        }
        if ([_context respondsToSelector:@selector(orderAbove:)]) {
            [_context orderAbove:0];
        }
    }
    _root = [CALayer layer];
    _root.anchorPoint = CGPointZero;
    _root.position = CGPointZero;
    _root.masksToBounds = NO;
    _plane = [CALayer layer];
    _petLayer = LPNewPreviewLayer();
    [_root addSublayer:_plane];
    [_plane addSublayer:_petLayer];

    _badgeBg = [CALayer layer];
    _badgeBg.hidden = YES;
    _badgeBg.borderWidth = 1.5;
    _badgeBg.borderColor = [UIColor colorWithWhite:1 alpha:0.95].CGColor;
    [_plane addSublayer:_badgeBg];

    _badgeText = [CATextLayer layer];
    _badgeText.alignmentMode = kCAAlignmentCenter;
    _badgeText.wrapped = NO;
    UIFont *font = LPPixelFont(10, YES);
    _badgeText.font = (__bridge CFTypeRef)font;
    _badgeText.fontSize = 10;
    _badgeText.foregroundColor = UIColor.whiteColor.CGColor;
    [_badgeBg addSublayer:_badgeText];

    _context.layer = _root;
    return _petLayer.contents != nil;
}

- (BOOL)openInteractive:(BOOL)interactive {
    if (interactive && ![LPPetWindow prepareApplication]) return NO;
    _orientation = UIInterfaceOrientationPortrait;
    _settings = LPLoadSettings();
    _avatarID = LPLoadAvatarID();
    _appearanceEpoch = 1;
    (void)[self petsRootPath];

    __weak LPOverlay *weakOwner = self;
    _observingAppearance = notify_register_dispatch(
        "com.fluoxetine.luros/pet-appearance-changed", &_appearanceToken,
        dispatch_get_main_queue(), ^(int token) {
            (void)token;
            [weakOwner reloadAppearance];
        }) == NOTIFY_STATUS_OK;

    _observingState = notify_register_dispatch(
        "com.fluoxetine.luros/pet-state-changed", &_stateToken,
        dispatch_get_main_queue(), ^(int token) {
            (void)token;
            [weakOwner refreshState];
        }) == NOTIFY_STATUS_OK;

    _observingPlugin = notify_register_dispatch(
        "com.fluoxetine.luros.plugins.pet-actions", &_pluginToken,
        dispatch_get_main_queue(), ^(int token) {
            (void)token;
            [weakOwner refreshState];
        }) == NOTIFY_STATUS_OK;

    _observingLock = notify_register_dispatch(
        "com.apple.springboard.lockstate", &_lockToken,
        dispatch_get_main_queue(), ^(int token) {
            uint64_t state = 0;
            notify_get_state(token, &state);
            [weakOwner handleLockState:state != 0];
        }) == NOTIFY_STATUS_OK;
    if (_observingLock) {
        uint64_t initialLock = 0;
        notify_get_state(_lockToken, &initialLock);
        _isLocked = (initialLock != 0);
    }

    _observingBlank = notify_register_dispatch(
        "com.apple.springboard.hasBlankedScreen", &_blankToken,
        dispatch_get_main_queue(), ^(int token) {
            uint64_t state = 0;
            notify_get_state(token, &state);
            [weakOwner handleBlankedState:state != 0];
        }) == NOTIFY_STATUS_OK;
    if (_observingBlank) {
        uint64_t initialBlank = 0;
        notify_get_state(_blankToken, &initialBlank);
        _isBlanked = (initialBlank != 0);
    }

    dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY | RTLD_LOCAL);
    Class cls = NSClassFromString(@"SBSAccessibilityWindowHostingController");
    if ([cls instancesRespondToSelector:@selector(registerWindowWithContextID:atLevel:)]) {
        _host = [[cls alloc] init];
    }

    if (interactive) {
        LPGeometry g = [self currentGeometry];
        if (CGRectIsEmpty(g.hit)) return NO;
        _petWindow = [[LPPetWindow alloc] initWithFrame:CGRectApplyAffineTransform(g.hit, g.toFixed)];
        if (!_petWindow) return NO;
        _petLayer = _petWindow.petLayer;
        _petWindow.move = ^(CGPoint center, UIGestureRecognizerState phase) {
            LPOverlay *s = weakOwner;
            if (s && !s->_touchActive) {
                [s moveToFixedCenter:center phase:phase];
            }
        };
    } else if (![self makePassiveCanvas]) {
        return NO;
    }

    _bubble = [[LPMarqueeBubble alloc] initWithHost:_host];
    if (interactive) {
        _contextMenu = [[LPContextMenu alloc] initWithHost:_host localizer:gLocalizedBlock];
        [self wireContextMenuActions];
    }

    [self fetchArbitratedState];
    if (![self layoutPet]) return NO;

    dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_LAZY | RTLD_LOCAL);
    Class orientationClass = NSClassFromString(@"FBSOrientationObserver");
    if ([orientationClass instancesRespondToSelector:@selector(setHandler:)]) {
        _orientationObserver = [[orientationClass alloc] init];
        [_orientationObserver setHandler:^(id<LPOrientationUpdate> update) {
            if (![update respondsToSelector:@selector(orientation)]) return;
            NSInteger value = update.orientation;
            dispatch_async(dispatch_get_main_queue(), ^{ [weakOwner useOrientation:value]; });
        }];
        if ([_orientationObserver respondsToSelector:@selector(activeInterfaceOrientation)]) {
            [self useOrientation:_orientationObserver.activeInterfaceOrientation];
        }
    }

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(screenChanged:) name:UIScreenModeDidChangeNotification object:nil];
    [center addObserver:self selector:@selector(screenChanged:) name:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];

    if (_petWindow) [self installTouchMonitor];
    [self startHeartbeat];
    return self.contextID != 0;
}

- (void)wireContextMenuActions {
    __weak LPOverlay *weakSelf = self;
    _contextMenu.onOpenApp = ^{
        LPOpenDeepLink(@"lurosdev://");
    };
    _contextMenu.onRunPluginAction = ^(NSString *pluginID, NSString *actionID) {
        if (gRunPluginActionBlock) gRunPluginActionBlock(pluginID, actionID);
    };
    _contextMenu.onOpenSession = ^(NSString *sessionID) {
        NSString *escaped = [sessionID stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet] ?: sessionID;
        LPOpenDeepLink([NSString stringWithFormat:@"lurosdev://conversation/%@", escaped]);
    };
    _contextMenu.onPinSession = ^(NSString *sessionID) {
        LPOverlay *s = weakSelf;
        if (!s) return;
        if ([s->_pinnedSessionID isEqualToString:sessionID]) {
            s->_pinnedSessionID = nil;
        } else {
            s->_pinnedSessionID = sessionID.copy;
        }
        [s refreshState];
    };
    _contextMenu.onStopSession = ^(NSString *sessionID) {
        if (gStopSessionBlock) gStopSessionBlock(sessionID);
    };
    _contextMenu.onToggleEdge = ^{
        LPOverlay *s = weakSelf;
        if (!s) return;
        if (s->_settings.edge != 0) {
            s->_settings.edge = 0;
        } else {
            s->_settings.edge = s->_settings.x < 0.5 ? 1.0 : 2.0;
        }
        LPSaveFields(s->_settings, LPFieldEdge);
        (void)[s layoutPet];
    };
    _contextMenu.onNextAvatar = ^{
        LPOverlay *s = weakSelf;
        if (!s) return;
        NSArray<NSString *> *list = gListAvatarsBlock ? gListAvatarsBlock() : @[@"builtin.cat", @"builtin.girl", @"builtin.pony", @"builtin.whale"];
        if (!list.count) return;
        NSUInteger idx = [list indexOfObject:s->_avatarID ?: @"builtin.cat"];
        NSString *next = (idx == NSNotFound) ? list.firstObject : list[(idx + 1) % list.count];
        s->_avatarID = next.copy;
        LPSaveAvatarID(next);
        [s reloadAppearance];
    };
    _contextMenu.onSwitchPassThrough = ^{
        LPOverlay *s = weakSelf;
        if (!s) return;
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"petHUD.interactive"];
        [NSUserDefaults.standardUserDefaults synchronize];
        [s persistDesiredEnabled:YES interactive:NO];
        if (s.onRequestPassThroughSwitch) s.onRequestPassThroughSwitch();
    };
    _contextMenu.onOpenSettings = ^{
        LPOpenDeepLink(@"lurosdev://pet-settings");
    };
    _contextMenu.onQuitHUD = ^{
        LPOverlay *s = weakSelf;
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"petHUD.enabled"];
        [NSUserDefaults.standardUserDefaults synchronize];
        [s persistDesiredEnabled:NO interactive:(s ? (s->_petWindow != nil) : YES)];
        CFRunLoopStop(CFRunLoopGetMain());
    };
    _contextMenu.onSubmitApproval = ^(NSString *sessionID,
                                      NSString *approvalID,
                                      BOOL approved,
                                      BOOL sessionScope,
                                      NSArray<NSString *> *selectedOptions) {
        LPOverlay *s = weakSelf;
        if (!s) return;
        s->_optimisticallyResolvedApprovalID = approvalID.copy;
        s->_optimisticallyResolvedAt = CFAbsoluteTimeGetCurrent();
        if (gSubmitApprovalBlock) {
            gSubmitApprovalBlock(sessionID, approvalID, approved, sessionScope, selectedOptions);
        }
        [s->_petWindow celebrate];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [s refreshState];
        });
    };
}

- (void)persistDesiredEnabled:(BOOL)enabled interactive:(BOOL)interactive {
    if (!gDataRootBlock) return;
    NSString *root = gDataRootBlock();
    if (!root.length) return;
    NSString *path = [root stringByAppendingPathComponent:@"pet-hud-desired.json"];
    NSDictionary *payload = @{
        @"enabled": @(enabled),
        @"interactive": @(interactive),
        @"updatedAt": @(NSDate.date.timeIntervalSince1970)
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (data) {
        [data writeToFile:path atomically:YES];
    }
    notify_post("com.fluoxetine.luros/pet-hud-control");
}

- (void)startHeartbeat {
    _heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_heartbeatTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
    __weak LPOverlay *weakSelf = self;
    dispatch_source_set_event_handler(_heartbeatTimer, ^{
        LPOverlay *s = weakSelf;
        if (!s || s->_closed) return;
        [s refreshState];
    });
    dispatch_resume(_heartbeatTimer);
}

- (void)reloadAppearance {
    if (_closed) return;
    _avatarID = LPLoadAvatarID();
    LPClearExternalAvatarCache();
    _appearanceEpoch++;
    (void)[self layoutPet];
}

- (void)fetchArbitratedState {
    if (!gSnapshotBlock) return;
    LPHUDResolvedSnapshot *previous = _snapshot;
    LPHUDResolvedSnapshot *resolved = gSnapshotBlock(_pinnedSessionID, _currentFocusID);
    _snapshot = resolved;
    _currentFocusID = resolved.focusSessionID.copy;

    // Clear stale pin when the pinned conversation is no longer active/present.
    if (_pinnedSessionID.length) {
        BOOL stillActive = NO;
        for (LPHUDMenuSessionItem *item in resolved.activeSessions) {
            if ([item.sessionID isEqualToString:_pinnedSessionID]) {
                stillActive = YES;
                break;
            }
        }
        if (!stillActive) _pinnedSessionID = nil;
    }

    if (resolved.celebrationFlash && (!previous || !previous.celebrationFlash)) {
        [_petWindow celebrate];
    }
    if (resolved.focusCompletedAt > 0 && resolved.focusCompletedAt != _lastFocusCompletedAt) {
        _lastFocusCompletedAt = resolved.focusCompletedAt;
        [_petWindow celebrate];
    } else if (resolved.focusCompletedAt <= 0) {
        _lastFocusCompletedAt = 0;
    }

    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    BOOL criticalChanged = (resolved.mood != _lastSmartFlashMood ||
                            ![resolved.focusSessionID ?: @"" isEqualToString:_lastSmartFlashSession ?: @""]);
    if (criticalChanged && (resolved.mood == LPMoodNeedsInput || resolved.mood == LPMoodHappy || resolved.mood == LPMoodSad)) {
        _lastSmartFlashMood = resolved.mood;
        _lastSmartFlashSession = resolved.focusSessionID.copy;
        _smartFlashDeadline = now + 4.5;
    } else if (resolved.mood != LPMoodNeedsInput && resolved.mood != LPMoodHappy && resolved.mood != LPMoodSad) {
        _lastSmartFlashMood = resolved.mood;
        _lastSmartFlashSession = resolved.focusSessionID.copy;
    }

    if (resolved.pluginBubbleID.length && resolved.pluginBubbleText.length &&
        ![resolved.pluginBubbleID isEqualToString:_lastPluginBubbleID ?: @""]) {
        _lastPluginBubbleID = resolved.pluginBubbleID.copy;
        _activePluginBubbleText = resolved.pluginBubbleText.copy;
        double dur = resolved.pluginBubbleDuration > 0.5 ? resolved.pluginBubbleDuration : 4.0;
        _pluginBubbleDeadline = now + dur;
        _smartFlashDeadline = fmax(_smartFlashDeadline, _pluginBubbleDeadline);
    }
}

- (void)handleLockState:(BOOL)locked {
    if (_closed) return;
    _isLocked = locked;
    if (locked) {
        _needsRebindAfterUnlock = YES;
        _rebindGeneration++;
    } else if (!_isBlanked) {
        [self scheduleDisplayRebind];
    }
}

- (void)handleBlankedState:(BOOL)blanked {
    if (_closed) return;
    _isBlanked = blanked;
    if (blanked) {
        _needsRebindAfterUnlock = YES;
        _rebindGeneration++;
    } else if (!_isLocked) {
        [self scheduleDisplayRebind];
    }
}

- (void)scheduleDisplayRebind {
    if (_closed) return;
    NSUInteger gen = ++_rebindGeneration;
    __weak LPOverlay *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        LPOverlay *s = weakSelf;
        if (!s || s->_closed || s->_rebindGeneration != gen || s->_isLocked || s->_isBlanked) return;
        [s rebindAllDisplayContexts];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1000 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        LPOverlay *s = weakSelf;
        if (!s || s->_closed || s->_rebindGeneration != gen || s->_isLocked || s->_isBlanked) return;
        if (s.contextID == 0) {
            [s rebindAllDisplayContexts];
        } else if (s->_host != nil) {
            [s reregisterHostedContexts];
        }
    });
}

- (void)reregisterHostedContexts {
    if (_closed || _host == nil) return;
    unsigned currentID = self.contextID;
    if (currentID) {
        if (_registeredID && [_host respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
            [_host unregisterWindowWithContextID:_registeredID];
        }
        _registeredID = currentID;
        [_host registerWindowWithContextID:_registeredID atLevel:UIWindowLevelStatusBar - 1.0];
    }
    [_bubble reregisterWithHost];
    [_contextMenu reregisterWithHost];
    [CATransaction flush];
}

- (void)rebindAllDisplayContexts {
    if (_closed) return;
    _needsRebindAfterUnlock = NO;

    @try {
        if (_host != nil) {
            if (_registeredID && [_host respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
                [_host unregisterWindowWithContextID:_registeredID];
            }
            _registeredID = 0;
            Class cls = NSClassFromString(@"SBSAccessibilityWindowHostingController");
            if ([cls instancesRespondToSelector:@selector(registerWindowWithContextID:atLevel:)]) {
                _host = [[cls alloc] init];
            }
        }

        if (_petWindow) {
            [_petWindow rebindDisplayContext];
            if (_petWindow.contextID == 0) {
                LPGeometry g = [self currentGeometry];
                if (!CGRectIsEmpty(g.hit)) {
                    LPPetWindow *replacement = [[LPPetWindow alloc] initWithFrame:CGRectApplyAffineTransform(g.hit, g.toFixed)];
                    if (replacement) {
                        [_petWindow close];
                        _petWindow = replacement;
                        _petLayer = _petWindow.petLayer;
                        __weak LPOverlay *weakOwner = self;
                        _petWindow.move = ^(CGPoint center, UIGestureRecognizerState phase) {
                            LPOverlay *s = weakOwner;
                            if (s && !s->_touchActive) {
                                [s moveToFixedCenter:center phase:phase];
                            }
                        };
                    }
                }
            }
        } else if (_root) {
            Class<LPDrawingContext> cls = (Class)NSClassFromString(@"CAContext");
            NSString *ignoreHit = LPCAOption("kCAContextIgnoresHitTest");
            NSString *displayable = LPCAOption("kCAContextDisplayable");
            if (ignoreHit && displayable && [cls respondsToSelector:@selector(remoteContextWithOptions:)]) {
                if ([_context respondsToSelector:@selector(setLayer:)]) _context.layer = nil;
                if ([_context respondsToSelector:@selector(invalidate)]) [_context invalidate];
                BOOL directDisplay = (_host == nil);
                _context = [cls remoteContextWithOptions:@{ignoreHit: @YES, displayable: @(directDisplay)}];
                if (_context) {
                    if (directDisplay) {
                        if ([_context respondsToSelector:@selector(setLevel:)]) {
                            _context.level = (float)(UIWindowLevelStatusBar + 100.0);
                        }
                        if ([_context respondsToSelector:@selector(orderAbove:)]) {
                            [_context orderAbove:0];
                        }
                    }
                    _context.layer = _root;
                }
            }
        }

        [_bubble rebindWithHost:_host];
        [_contextMenu rebindWithHost:_host];
        _appearanceEpoch++;
        (void)[self layoutPet];
        [CATransaction flush];
    } @catch (NSException *exception) {
        os_log_error(OS_LOG_DEFAULT, "Luros PetHUD rebind error: %{public}@ %{public}@", exception.name, exception.reason);
    }
}

- (void)refreshState {
    if (_closed) return;
    [self fetchArbitratedState];
    if (!_isLocked && !_isBlanked && (_needsRebindAfterUnlock || self.contextID == 0)) {
        [self rebindAllDisplayContexts];
        return;
    }
    (void)[self layoutPet];
}

- (void)installTouchMonitor {
    if (!gRegisterTouchCallback) {
        void *board = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LOCAL | RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/AccessibilityUtilities.framework/AccessibilityUtilities", RTLD_LOCAL | RTLD_LAZY);
        gRegisterTouchCallback = board ? dlsym(board, "BKSHIDEventRegisterEventCallback") : NULL;
        if (!gRegisterTouchCallback) return;
        gRegisterTouchCallback(LPTouchEventCallback);
    }
    gActiveOverlay = self;
}

- (void)handleHIDEvent:(void *)event {
    Class<LPAXEvent> repClass = (Class)NSClassFromString(@"AXEventRepresentation");
    if (!repClass || !event) return;
    id<LPAXEvent> rep = [repClass representationWithHIDEvent:event hidStreamIdentifier:@"UIApplicationEvents"];
    if (!rep) return;
    CGPoint location = [rep location];
    BOOL down = [rep isTouchDown], move = [rep isMove];
    BOOL up = [rep isLift] || [rep isCancel];
    if (!down && !move && !up) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        CGPoint fixedPt = location;
        if (self->_host == nil && self->_geometry.scale > 1.0) {
            fixedPt.x /= self->_geometry.scale;
            fixedPt.y /= self->_geometry.scale;
        }
        [self handleTouchAtFixedPoint:fixedPt down:down move:move up:up];
    });
}

- (void)handleTouchAtFixedPoint:(CGPoint)fixedPoint down:(BOOL)down move:(BOOL)move up:(BOOL)up {
    if (_closed || !_petWindow || _settings.suppressed > 0.5) return;
    CGPoint canvasPt = CGPointApplyAffineTransform(fixedPoint, CGAffineTransformInvert(_geometry.toFixed));

    if (_longPressFired) {
        if (up) _longPressFired = NO;
        return;
    }

    if (_contextMenu.visible) {
        _lastInteractionAt = CFAbsoluteTimeGetCurrent();
        [_contextMenu handleTouchAtCanvasPoint:canvasPt down:down up:up];
        return;
    }

    if (down) {
        if (!CGRectContainsPoint(_geometry.hit, canvasPt)) return;
        _lastInteractionAt = CFAbsoluteTimeGetCurrent();
        _touchActive = YES;
        _touchMoved = NO;
        _longPressFired = NO;
        _touchStartCanvas = canvasPt;
        _dragOrigin = CGPointMake(_settings.x, _settings.y);
        NSUInteger gen = ++_touchGeneration;
        (void)[self layoutPet];

        __weak LPOverlay *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            LPOverlay *s = weakSelf;
            if (!s || s->_closed || !s->_touchActive || s->_touchMoved || s->_touchGeneration != gen) return;
            s->_longPressFired = YES;
            s->_touchActive = NO;
            // Restore original position so long-press doesn't count as a drag.
            s->_dragging = NO;
            s->_settings.x = s->_dragOrigin.x;
            s->_settings.y = s->_dragOrigin.y;
            [s openContextMenu];
        });
        return;
    }

    if (!_touchActive) return;

    if (move) {
        _lastInteractionAt = CFAbsoluteTimeGetCurrent();
        if (!_touchMoved && hypot(canvasPt.x - _touchStartCanvas.x, canvasPt.y - _touchStartCanvas.y) > 6.0) {
            _touchMoved = YES;
            _touchGeneration++;
            if (_settings.lockPosition < 0.5) {
                [self moveToFixedCenter:fixedPoint phase:UIGestureRecognizerStateBegan];
            }
        } else if (_touchMoved && _settings.lockPosition < 0.5) {
            [self moveToFixedCenter:fixedPoint phase:UIGestureRecognizerStateChanged];
        }
        return;
    }

    if (!up) return;
    _lastInteractionAt = CFAbsoluteTimeGetCurrent();
    _touchActive = NO;
    _touchGeneration++;

    if (_touchMoved && _settings.lockPosition < 0.5) {
        [self moveToFixedCenter:fixedPoint phase:UIGestureRecognizerStateEnded];
    } else if (_touchMoved) {
        _dragging = NO;
        (void)[self layoutPet];
    } else if (_settings.edge != 0) {
        _dragging = NO;
        _settings.edge = 0;
        LPSaveFields(_settings, LPFieldEdge);
        (void)[self layoutPet];
        [_petWindow celebrate];
    } else {
        _dragging = NO;
        _settings.x = _dragOrigin.x;
        _settings.y = _dragOrigin.y;
        [self handlePetTap];
    }
}

- (LPHUDPendingApproval *)effectivePendingApproval {
    LPHUDPendingApproval *pending = _snapshot.pendingApproval;
    if (!pending) return nil;
    if (_optimisticallyResolvedApprovalID.length &&
        [pending.approvalID isEqualToString:_optimisticallyResolvedApprovalID] &&
        (CFAbsoluteTimeGetCurrent() - _optimisticallyResolvedAt) < 5.0) {
        return nil;
    }
    return pending;
}

- (void)handlePetTap {
    _lastInteractionAt = CFAbsoluteTimeGetCurrent();
    if ([self effectivePendingApproval] != nil) {
        [self openContextMenu];
        [_petWindow celebrate];
        return;
    }
    LPTapAction tapAction = (LPTapAction)(NSInteger)_settings.tapAction;
    if (tapAction == LPTapOpenMenu) {
        [self openContextMenu];
        [_petWindow celebrate];
        return;
    }
    if (tapAction == LPTapOpenLuros) {
        if (_currentFocusID.length) {
            NSString *escaped = [_currentFocusID stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet] ?: _currentFocusID;
            LPOpenDeepLink([NSString stringWithFormat:@"lurosdev://conversation/%@", escaped]);
        } else {
            LPOpenDeepLink(@"lurosdev://");
        }
        [_petWindow celebrate];
        return;
    }
    if (tapAction == LPTapToggleDock) {
        if (_settings.edge != 0) {
            _settings.edge = 0;
        } else {
            _settings.edge = _settings.x < 0.5 ? 1.0 : 2.0;
        }
        LPSaveFields(_settings, LPFieldEdge);
        (void)[self layoutPet];
        [_petWindow celebrate];
        return;
    }
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    LPBubbleMode mode = (LPBubbleMode)(NSInteger)_settings.bubbleMode;
    if (mode == LPBubbleTapAutoHide) {
        if (_bubble.visible && now < _bubbleAutoHideDeadline) {
            _bubbleUserExpanded = NO;
            _bubbleAutoHideDeadline = 0;
        } else {
            _bubbleUserExpanded = YES;
            _bubbleAutoHideDeadline = now + 5.5;
        }
    } else {
        _bubbleUserExpanded = !_bubbleUserExpanded;
        if (!_bubbleUserExpanded) _smartFlashDeadline = 0;
    }
    (void)[self layoutPet];
    [_petWindow celebrate];
}

- (void)openContextMenu {
    [_bubble hide];
    [self fetchArbitratedState];
    [self layoutPet];
    [_contextMenu showWithSessions:_snapshot.activeSessions ?: @[]
                   pendingApproval:[self effectivePendingApproval]
                     pluginActions:_snapshot.pluginActions ?: @[]
                   pinnedSessionID:_pinnedSessionID
                            tucked:_settings.edge != 0
                       anchorFrame:_geometry.hit
                        canvasSize:_geometry.canvas
                             scale:_geometry.scale
                             angle:_geometry.angle
                             fixed:_geometry.fixed];
}

- (BOOL)shouldShowBubbleAtTime:(NSTimeInterval)now {
    if (_contextMenu.visible || _dragging || _settings.edge != 0) return NO;
    LPBubbleMode mode = (LPBubbleMode)(NSInteger)_settings.bubbleMode;
    BOOL hasActive = _snapshot.activeSessions.count > 0;
    BOOL hasWaiting = NO;
    for (LPHUDMenuSessionItem *item in _snapshot.activeSessions) {
        if (item.waitingApproval) { hasWaiting = YES; break; }
    }
    switch (mode) {
        case LPBubbleManualOnly:
            return _bubbleUserExpanded;
        case LPBubbleTapAutoHide:
            if (_bubbleUserExpanded && now >= _bubbleAutoHideDeadline) {
                _bubbleUserExpanded = NO;
            }
            return _bubbleUserExpanded || hasWaiting || (now < _smartFlashDeadline);
        case LPBubbleAlwaysWorking:
            return _bubbleUserExpanded || hasActive || hasWaiting || (now < _smartFlashDeadline);
        case LPBubbleSmartTap:
        default:
            return _bubbleUserExpanded || hasWaiting || (now < _smartFlashDeadline);
    }
}

- (BOOL)layoutPet {
    if (_closed) return NO;
    LPGeometry g = [self currentGeometry];
    if (CGRectIsEmpty(g.pet) || CGRectIsEmpty(g.hit)) return NO;
    _geometry = g;

    LPMood mood = _snapshot ? _snapshot.mood : (LPMood)(NSInteger)_settings.action;
    LPEdge edge = [self currentEdge];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    BOOL placed = YES;
    if (_petWindow) {
        CGRect spriteFrame = CGRectMake(g.pet.origin.x - g.hit.origin.x,
                                        g.pet.origin.y - g.hit.origin.y,
                                        g.pet.size.width,
                                        g.pet.size.height);
        placed = [_petWindow placeInFrame:CGRectApplyAffineTransform(g.hit, g.toFixed)
                               canvasSize:g.hit.size
                              spriteFrame:spriteFrame
                                     edge:edge
                                 rotation:g.angle];
        [_petWindow setBadgeText:_snapshot.badgeText urgent:_snapshot.badgeUrgent];
    } else {
        _root.bounds = (CGRect){CGPointZero, g.fixed};
        _root.affineTransform = (_host == nil) ? CGAffineTransformMakeScale(g.scale, g.scale) : CGAffineTransformIdentity;
        _root.contentsScale = _plane.contentsScale = _petLayer.contentsScale = g.scale;
        _badgeBg.contentsScale = _badgeText.contentsScale = g.scale;
        _plane.bounds = (CGRect){CGPointZero, g.canvas};
        _plane.position = CGPointMake(g.fixed.width / 2, g.fixed.height / 2);
        _plane.affineTransform = CGAffineTransformMakeRotation(g.angle);
        _petLayer.frame = g.pet;
        if (_snapshot.badgeText.length) {
            CGFloat badgeSize = 18.0;
            _badgeBg.hidden = NO;
            if (edge == LPEdgeLeft) {
                _badgeBg.frame = CGRectMake(MAX(CGRectGetMinX(g.hit), CGRectGetMaxX(g.hit) - badgeSize),
                                            CGRectGetMinY(g.hit), badgeSize, badgeSize);
            } else if (edge == LPEdgeRight) {
                _badgeBg.frame = CGRectMake(CGRectGetMinX(g.hit), CGRectGetMinY(g.hit), badgeSize, badgeSize);
            } else {
                _badgeBg.frame = CGRectMake(CGRectGetMaxX(g.pet) - badgeSize + 2, CGRectGetMinY(g.pet) - 2, badgeSize, badgeSize);
            }
            _badgeBg.backgroundColor = _snapshot.badgeUrgent
                ? [UIColor colorWithRed:0.95 green:0.35 blue:0.22 alpha:1.0].CGColor
                : [UIColor colorWithRed:0.20 green:0.49 blue:0.92 alpha:1.0].CGColor;
            _badgeText.frame = CGRectMake(0, 2, badgeSize, badgeSize - 3);
            _badgeText.string = _snapshot.badgeText;
        } else {
            _badgeBg.hidden = YES;
        }
    }

    BOOL reduce = UIAccessibilityIsReduceMotionEnabled();
    size_t pixels = LPSpritePixelSide(_petLayer);
    NSString *avatar = _avatarID.length ? _avatarID : @"builtin.cat";

    if (_renderedEpoch != _appearanceEpoch ||
        ![_lastAnimatedAvatar isEqualToString:avatar] ||
        _lastAnimatedMood != mood ||
        _lastAnimatedEdge != edge ||
        fabs(_lastAnimatedFPS - _settings.fps) > 0.1 ||
        _lastReduceMotion != reduce ||
        _lastAnimatedPixels != pixels) {
        _renderedEpoch = _appearanceEpoch;
        _lastAnimatedAvatar = avatar.copy;
        _lastAnimatedMood = mood;
        _lastAnimatedEdge = edge;
        _lastAnimatedFPS = _settings.fps;
        _lastReduceMotion = reduce;
        _lastAnimatedPixels = pixels;
        LPAnimateLayerWithAvatar(_petLayer, avatar, mood, _settings.fps, reduce, edge, [self petsRootPath]);
    }
    [CATransaction commit];

    unsigned currentID = self.contextID;
    if (!placed || !currentID) return NO;
    if (_registeredID != currentID) {
        [CATransaction flush];
        if (_registeredID && [_host respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
            [_host unregisterWindowWithContextID:_registeredID];
        }
        [_host registerWindowWithContextID:currentID atLevel:UIWindowLevelStatusBar - 1.0];
        _registeredID = currentID;
    }

    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    BOOL suppressed = (_settings.suppressed > 0.5);
    BOOL isActive = _dragging
        || _touchActive
        || _contextMenu.visible
        || _bubble.visible
        || [self effectivePendingApproval] != nil
        || _snapshot.badgeUrgent
        || (now - _lastInteractionAt) < 5.0;
    CGFloat targetOpacity = isActive ? 1.0 : (CGFloat)_settings.idleOpacity;
    if (_petWindow) {
        [_petWindow setSuppressed:suppressed opacity:targetOpacity];
    } else if (_root) {
        _root.opacity = suppressed ? 0.0f : (float)targetOpacity;
    }
    if (suppressed) {
        [_bubble hide];
        if (_contextMenu.visible) [_contextMenu hide];
        return YES;
    }

    BOOL showPluginBubble = (_activePluginBubbleText.length > 0 && now < _pluginBubbleDeadline);
    if (showPluginBubble || [self shouldShowBubbleAtTime:now]) {
        [_bubble showWithHeadline:showPluginBubble ? @"Plugin" : (_snapshot.headline ?: @"Luros")
                          marquee:showPluginBubble ? _activePluginBubbleText : (_snapshot.marqueeText ?: @"")
                             mood:mood
                      anchorFrame:g.pet
                       canvasSize:g.canvas
                            scale:g.scale
                            angle:g.angle
                            fixed:g.fixed
                        badgeText:_snapshot.badgeText
                      badgeUrgent:_snapshot.badgeUrgent];
    } else {
        [_bubble hide];
    }

    return YES;
}

- (void)moveToFixedCenter:(CGPoint)fixedCenter phase:(UIGestureRecognizerState)phase {
    if (_closed || _settings.lockPosition > 0.5) return;
    _lastInteractionAt = CFAbsoluteTimeGetCurrent();
    if (phase == UIGestureRecognizerStateBegan && !_dragging) {
        _dragOrigin = CGPointMake(_settings.x, _settings.y);
        _dragging = YES;
        if (_settings.edge != 0) _settings.edge = 0;
    }
    if (!_dragging) return;
    if (phase == UIGestureRecognizerStateCancelled || phase == UIGestureRecognizerStateFailed) {
        _settings.x = _dragOrigin.x;
        _settings.y = _dragOrigin.y;
        _dragging = NO;
    } else {
        CGPoint p = CGPointApplyAffineTransform(fixedCenter, CGAffineTransformInvert(_geometry.toFixed));
        CGFloat side = _geometry.pet.size.width;
        CGFloat dx = _geometry.canvas.width - side - 2 * kEdgeInset;
        CGFloat dy = _geometry.canvas.height - side - 2 * kEdgeInset;
        if (dx > 0) _settings.x = (p.x - side / 2 - kEdgeInset) / dx;
        if (dy > 0) _settings.y = (p.y - side / 2 - kEdgeInset) / dy;
        _settings = LPSanitizeSettings(_settings);
        if (phase == UIGestureRecognizerStateEnded) {
            _dragging = NO;
            if (_settings.edgeDocking > 0.5) {
                if (p.x < side * 0.5) _settings.edge = 1;
                else if (p.x > _geometry.canvas.width - side * 0.5) _settings.edge = 2;
                else _settings.edge = 0;
            } else {
                _settings.edge = 0;
            }
            ++_drops;
            LPSaveFields(_settings, LPFieldPosition | LPFieldEdge);
        }
    }
    (void)[self layoutPet];
}

- (void)useOrientation:(NSInteger)value {
    UIInterfaceOrientation orientation = (UIInterfaceOrientation)value;
    if (_closed || orientation == _orientation ||
        !(UIInterfaceOrientationIsPortrait(orientation) || UIInterfaceOrientationIsLandscape(orientation))) return;
    if (_dragging) [_petWindow cancelDrag];
    [_contextMenu hide];
    _orientation = orientation;
    (void)[self layoutPet];
}

- (void)screenChanged:(NSNotification *)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_closed) (void)[self layoutPet];
    });
}

- (BOOL)handle:(LPOperation)op settings:(LPSettings)settings fields:(LPFieldMask)fields report:(LPReport *)out {
    if (op == LPOpReloadAppearance) {
        [self reloadAppearance];
    } else if (op == LPOpApply) {
        if (_dragging && (fields & (LPFieldSize | LPFieldPosition | LPFieldLockPosition))) [_petWindow cancelDrag];
        _settings = LPMergeFields(_settings, settings, fields);
        if ((fields & LPFieldHorizontal) && !(fields & LPFieldEdge) && _settings.edge != 0) {
            _settings.edge = 0;
            LPSaveFields(_settings, LPFieldEdge);
        }
        if ((fields & LPFieldEdgeDocking) && _settings.edgeDocking < 0.5 && _settings.edge != 0) {
            _settings.edge = 0;
            LPSaveFields(_settings, LPFieldEdge);
        }
        if (fields & LPFieldIdleOpacity) {
            // Preview the requested idle opacity right away while adjusting the slider.
            _lastInteractionAt = 0;
        } else if (fields & (LPFieldSize | LPFieldPosition | LPFieldSuppressed)) {
            _lastInteractionAt = CFAbsoluteTimeGetCurrent();
        }
        if (![self layoutPet]) return NO;
    }
    if (out) {
        CGRect frame = _geometry.hit;
        CAKeyframeAnimation *animation = (id)[_petLayer animationForKey:@"pet.frames"];
        *out = (LPReport){
            .contextID = self.contextID,
            .pid = getpid(),
            .settings = _settings,
            .left = frame.origin.x,
            .top = frame.origin.y,
            .width = frame.size.width,
            .height = frame.size.height,
            .canvasWidth = _geometry.canvas.width,
            .canvasHeight = _geometry.canvas.height,
            .frames = animation ? (uint32_t)animation.values.count : 1,
            .interactive = _petWindow != nil,
            .taps = (uint32_t)_petWindow.tapCount,
            .drags = _drops,
            .dragging = _dragging,
            .agentState = (uint32_t)(1 + (_snapshot ? _snapshot.mood : LPMoodIdle))
        };
    }
    return YES;
}

- (void)close {
    _closed = YES;
    if (_heartbeatTimer) {
        dispatch_source_cancel(_heartbeatTimer);
        _heartbeatTimer = nil;
    }
    if (_observingAppearance) {
        notify_cancel(_appearanceToken);
        _observingAppearance = NO;
    }
    if (_observingState) {
        notify_cancel(_stateToken);
        _observingState = NO;
    }
    if (_observingPlugin) {
        notify_cancel(_pluginToken);
        _observingPlugin = NO;
    }
    if (_observingLock) {
        notify_cancel(_lockToken);
        _observingLock = NO;
    }
    if (_observingBlank) {
        notify_cancel(_blankToken);
        _observingBlank = NO;
    }
    if (gActiveOverlay == self) gActiveOverlay = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_orientationObserver setHandler:nil];
    if ([_orientationObserver respondsToSelector:@selector(invalidate)]) [_orientationObserver invalidate];
    _orientationObserver = nil;
    if (_registeredID && [_host respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
        [_host unregisterWindowWithContextID:_registeredID];
    }
    _registeredID = 0;
    [_contextMenu close];
    _contextMenu = nil;
    [_bubble close];
    _bubble = nil;
    [_petWindow close];
    _petWindow = nil;
    if ([_context respondsToSelector:@selector(setLayer:)]) _context.layer = nil;
    if ([_context respondsToSelector:@selector(invalidate)]) [_context invalidate];
    _context = nil;
    _host = nil;
    [CATransaction flush];
}
@end

static void HoldRunLoop(void *unused) { (void)unused; }

static void LPTouchEventCallback(void *target, void *refcon, void *service, void *event) {
    (void)target; (void)refcon; (void)service;
    LPOverlay *overlay = gActiveOverlay;
    if (!overlay) return;
    [overlay handleHIDEvent:event];
}

static dispatch_source_t WatchOwnExecutable(void) {
    int fd = open(NSBundle.mainBundle.executablePath.fileSystemRepresentation, O_EVTONLY | O_CLOEXEC);
    if (fd < 0) return nil;
    dispatch_source_t watch = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_VNODE, fd,
        DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE,
        dispatch_get_main_queue());
    if (!watch) { close(fd); return nil; }
    dispatch_source_set_event_handler(watch, ^{ CFRunLoopStop(CFRunLoopGetMain()); });
    dispatch_source_set_cancel_handler(watch, ^{ close(fd); });
    dispatch_resume(watch);
    return watch;
}

int LPPetHUDRun(BOOL interactive) {
    NSError *error = nil;
    __block LPListener *listener = [[LPListener alloc] initWithError:&error];
    if (!listener) return error.code == EWOULDBLOCK ? 75 : 73;

    LPOverlay *overlay = [LPOverlay new];
    __block BOOL relaunchPassThrough = NO;
    overlay.onRequestPassThroughSwitch = ^{
        relaunchPassThrough = YES;
        // Release socket & lock first so the spawned pass-through HUD binds immediately.
        listener = nil;
        LPSpawnHUDProcess(NO, NULL);
        CFRunLoopStop(CFRunLoopGetMain());
    };

    @try {
        if (![overlay openInteractive:interactive]) return interactive ? 68 : 69;
        if (![listener listenWithHandler:^BOOL(LPOperation op, LPSettings s, LPFieldMask fields, LPReport *out) {
            return [overlay handle:op settings:s fields:fields report:out];
        } error:&error]) return 73;

        os_log(OS_LOG_DEFAULT, "Luros PetHUD ready: context=%{public}u interactive=%d", overlay.contextID, interactive);
        dispatch_source_t watch = WatchOwnExecutable();
        CFRunLoopSourceContext hold = {.perform = HoldRunLoop};
        CFRunLoopSourceRef source = CFRunLoopSourceCreate(NULL, 0, &hold);
        CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopDefaultMode);
        CFRunLoopRun();
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopDefaultMode);
        CFRelease(source);
        if (watch) dispatch_source_cancel(watch);
    } @catch (NSException *exception) {
        os_log_error(OS_LOG_DEFAULT, "Luros PetHUD error: %{public}@ %{public}@", exception.name, exception.reason);
        return interactive ? 68 : 69;
    } @finally {
        [overlay close];
    }
    (void)relaunchPassThrough;
    return 0;
}
