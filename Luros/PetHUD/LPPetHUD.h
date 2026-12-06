// SPDX-License-Identifier: MIT
#pragma once

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <stdbool.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LPMood) {
    LPMoodIdle = 0,
    LPMoodThinking,
    LPMoodTyping,
    LPMoodHappy,
    LPMoodSad,
    LPMoodSleeping,
    LPMoodToolUse,
    LPMoodWaitingTool,
    LPMoodNeedsInput,
    LPMoodRetrying,
    LPMoodCount
};

typedef NS_ENUM(NSInteger, LPBuiltinAvatar) {
    LPBuiltinCat = 0,
    LPBuiltinGirl,
    LPBuiltinPony,
    LPBuiltinWhale,
    LPBuiltinCount
};

typedef NS_ENUM(NSInteger, LPEdge) {
    LPEdgeFree = 0,
    LPEdgeLeft,
    LPEdgeRight
};

typedef NS_ENUM(NSInteger, LPBubbleMode) {
    LPBubbleSmartTap = 0,     // Tap toggles; auto-flash on approval/done/failed
    LPBubbleManualOnly = 1,   // Tap toggles; never auto-popup
    LPBubbleTapAutoHide = 2,  // Tap shows; auto-hides after scroll/5s
    LPBubbleAlwaysWorking = 3 // Visible whenever a session is working/waiting
};

typedef NS_ENUM(NSInteger, LPTapAction) {
    LPTapToggleBubble = 0, // Toggle marquee bubble (default)
    LPTapOpenMenu = 1,     // Open quick context menu
    LPTapOpenLuros = 2,    // Jump back to Luros / current chat
    LPTapToggleDock = 3    // Dock to nearest edge or undock
};

typedef struct {
    double size;         // 32..144 pt
    double x;            // 0..1
    double y;            // 0..1
    double fps;          // 4..16
    double action;       // LPMood manual preview
    double edge;         // 0 free, 1 left, 2 right
    double bubbleMode;   // LPBubbleMode (0..3)
    double idleOpacity;  // 0.3..1.0 (faded opacity while idle)
    double edgeDocking;  // 0 off, 1 on (auto-dock near screen edge)
    double lockPosition; // 0 off, 1 on (prevent drag)
    double tapAction;    // LPTapAction (0..3)
    double suppressed;   // 0 visible, 1 hidden (runtime in-app suppression)
} LPSettings;

typedef struct {
    uint32_t contextID;
    int32_t pid;
    LPSettings settings;
    double left, top, width, height;
    double canvasWidth, canvasHeight;
    uint32_t frames;
    uint32_t interactive;
    uint32_t taps;
    uint32_t drags;
    uint32_t dragging;
    uint32_t agentState;
} LPReport;

/// Snapshot of a single session handed from Swift arbiter to the HUD menu/bubble.
@interface LPHUDMenuSessionItem : NSObject
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy, nullable) NSString *project;
@property (nonatomic, copy) NSString *statusLabel;
@property (nonatomic) BOOL waitingApproval;
@property (nonatomic) BOOL isWorking;
@property (nonatomic) BOOL isFailed;
@end

/// Option inside a pending `AskUserQuestion` card in the HUD context menu.
@interface LPHUDQuestionOption : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy, nullable) NSString *detail;
@end

/// Pending approval or `AskUserQuestion` request surfaced on the HUD.
@interface LPHUDPendingApproval : NSObject
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *approvalID;
@property (nonatomic, copy) NSString *sessionTitle;
@property (nonatomic, copy) NSString *tool;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic) BOOL allowsSessionScope;
@property (nonatomic) BOOL requiresRoot;
@property (nonatomic, copy, nullable) NSString *questionText;
@property (nonatomic, copy) NSArray<LPHUDQuestionOption *> *questionOptions;
@property (nonatomic) BOOL questionMultiple;
@end

/// Dynamic quick action injected into the pet HUD context menu by a JS plugin.
@interface LPHUDPluginAction : NSObject
@property (nonatomic, copy) NSString *pluginID;
@property (nonatomic, copy) NSString *actionID;
@property (nonatomic, copy) NSString *title;
@end

/// Resolved presentation snapshot handed from Swift arbiter to ObjC HUD overlay.
@interface LPHUDResolvedSnapshot : NSObject
@property (nonatomic) LPMood mood;
@property (nonatomic, copy) NSString *headline;
@property (nonatomic, copy) NSString *marqueeText;
@property (nonatomic, copy, nullable) NSString *badgeText;
@property (nonatomic) BOOL badgeUrgent;
@property (nonatomic) BOOL celebrationFlash;
@property (nonatomic) double focusCompletedAt;
@property (nonatomic, copy, nullable) NSString *focusSessionID;
@property (nonatomic, copy) NSArray<LPHUDMenuSessionItem *> *activeSessions;
@property (nonatomic, strong, nullable) LPHUDPendingApproval *pendingApproval;
@property (nonatomic, copy) NSArray<LPHUDPluginAction *> *pluginActions;
@property (nonatomic, copy, nullable) NSString *pluginBubbleID;
@property (nonatomic, copy, nullable) NSString *pluginBubbleText;
@property (nonatomic) double pluginBubbleDuration;
@end

/// Swift runtime callbacks registered before `LPPetHUDRun`.
typedef NSString * _Nonnull (^LPResolveDataRootBlock)(void);
typedef LPHUDResolvedSnapshot * _Nonnull (^LPResolveSnapshotBlock)(NSString * _Nullable pinnedSessionID,
                                                                   NSString * _Nullable currentFocusID);
typedef void (^LPStopSessionBlock)(NSString *sessionID);
typedef NSArray<NSString *> * _Nonnull (^LPListAvatarIDsBlock)(void);
typedef NSString * _Nonnull (^LPResolveLocalizedBlock)(NSString *key);
typedef void (^LPSubmitApprovalBlock)(NSString *sessionID,
                                      NSString *approvalID,
                                      BOOL approved,
                                      BOOL sessionScope,
                                      NSArray<NSString *> *selectedOptions);
typedef void (^LPRunPluginActionBlock)(NSString *pluginID, NSString *actionID);

FOUNDATION_EXPORT void LPPetHUDRegisterCallbacks(
    LPResolveDataRootBlock dataRootBlock,
    LPResolveSnapshotBlock snapshotBlock,
    LPStopSessionBlock stopSessionBlock,
    LPListAvatarIDsBlock listAvatarsBlock,
    LPResolveLocalizedBlock localizedBlock
);
FOUNDATION_EXPORT void LPPetHUDRegisterApprovalCallback(LPSubmitApprovalBlock submitApprovalBlock);
FOUNDATION_EXPORT void LPPetHUDRegisterPluginActionCallback(LPRunPluginActionBlock runPluginActionBlock);

/// Entry point for the `--pet-hud` / `--pet-hud-touch` child process. Never returns via Swift `exit`.
FOUNDATION_EXPORT int LPPetHUDRun(BOOL interactive);

/// IPC client helpers used by `PetHUDController` in the main app.
FOUNDATION_EXPORT LPSettings LPDefaultSettings(void);
FOUNDATION_EXPORT LPSettings LPSanitizeSettings(LPSettings settings);
FOUNDATION_EXPORT LPSettings LPLoadSettings(void);
FOUNDATION_EXPORT void LPSaveSettings(LPSettings settings);
FOUNDATION_EXPORT NSString *LPLoadAvatarID(void);
FOUNDATION_EXPORT void LPSaveAvatarID(NSString *avatarID);
FOUNDATION_EXPORT BOOL LPSendQuery(LPReport * _Nullable outReport);
FOUNDATION_EXPORT BOOL LPSendApply(LPSettings settings, uint32_t fieldsMask, LPReport * _Nullable outReport);
FOUNDATION_EXPORT BOOL LPSendStop(void);
FOUNDATION_EXPORT BOOL LPSendReloadAppearance(void);
FOUNDATION_EXPORT int LPSpawnHUDProcess(BOOL interactive, pid_t * _Nullable outPID);

/// Character preview & pixel layer helpers for Settings preview card.
FOUNDATION_EXPORT CALayer *LPNewPreviewLayer(void);
FOUNDATION_EXPORT void LPAnimateLayerWithAvatar(CALayer *layer,
                                                NSString * _Nullable avatarID,
                                                LPMood mood,
                                                double fps,
                                                BOOL reduceMotion,
                                                LPEdge edge,
                                                NSString * _Nullable petsRootPath);
FOUNDATION_EXPORT void LPClearExternalAvatarCache(void);

typedef NS_OPTIONS(uint32_t, LPFieldMask) {
    LPFieldSize         = 1 << 0,
    LPFieldHorizontal   = 1 << 1,
    LPFieldVertical     = 1 << 2,
    LPFieldRate         = 1 << 3,
    LPFieldAction       = 1 << 4,
    LPFieldEdge         = 1 << 5,
    LPFieldBubbleMode   = 1 << 6,
    LPFieldIdleOpacity  = 1 << 7,
    LPFieldEdgeDocking  = 1 << 8,
    LPFieldLockPosition = 1 << 9,
    LPFieldTapAction    = 1 << 10,
    LPFieldSuppressed   = 1 << 11,
    LPFieldPosition     = LPFieldHorizontal | LPFieldVertical,
    LPFieldAll          = LPFieldSize | LPFieldPosition | LPFieldRate | LPFieldAction
                        | LPFieldEdge | LPFieldBubbleMode | LPFieldIdleOpacity
                        | LPFieldEdgeDocking | LPFieldLockPosition | LPFieldTapAction
                        | LPFieldSuppressed
};

NS_ASSUME_NONNULL_END
