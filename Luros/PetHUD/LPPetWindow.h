// SPDX-License-Identifier: MIT
#pragma once

#import "LPPetHUD.h"
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LPPetWindow : NSObject
@property (nonatomic, readonly) unsigned contextID;
@property (nonatomic, readonly) CALayer *petLayer;
@property (nonatomic, readonly) NSUInteger tapCount;
@property (nonatomic, copy, nullable) void (^move)(CGPoint fixedCenter, UIGestureRecognizerState phase);

+ (BOOL)prepareApplication;
+ (NSString *)diagnostic;
- (instancetype)initWithFrame:(CGRect)fixedFrame;
- (BOOL)placeInFrame:(CGRect)fixedFrame rotation:(CGFloat)rotation;
- (BOOL)placeInFrame:(CGRect)fixedFrame
          canvasSize:(CGSize)canvasSize
         spriteFrame:(CGRect)spriteFrame
                edge:(LPEdge)edge
            rotation:(CGFloat)rotation;
- (void)setBadgeText:(nullable NSString *)text urgent:(BOOL)urgent;
- (void)setSuppressed:(BOOL)suppressed opacity:(CGFloat)opacity;
- (void)celebrate;
- (void)cancelDrag;
- (void)rebindDisplayContext;
- (void)close;
@end

NS_ASSUME_NONNULL_END
