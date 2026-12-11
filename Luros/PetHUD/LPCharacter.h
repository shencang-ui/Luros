// SPDX-License-Identifier: MIT
#pragma once

#import "LPCat.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT void LPDrawWorkCue(CGContextRef ctx, LPMood mood, unsigned frame, int x, int y);
FOUNDATION_EXPORT void LPDrawPeekWorkMark(CGContextRef ctx, LPMood mood, unsigned frame, int x, int y);
FOUNDATION_EXPORT size_t LPSpritePixelSide(CALayer *layer);
FOUNDATION_EXPORT NSArray *LPCharacterFramesForAvatar(NSString * _Nullable avatarID,
                                                      LPMood mood,
                                                      LPEdge edge,
                                                      NSString * _Nullable petsRootPath,
                                                      BOOL * _Nullable outLinearFilter,
                                                      double * _Nullable outPreferredFPS);
FOUNDATION_EXPORT CGRect LPCharacterVisibleBoundsForAvatar(NSString * _Nullable avatarID,
                                                           LPMood mood,
                                                           LPEdge edge,
                                                           NSString * _Nullable petsRootPath);

NS_ASSUME_NONNULL_END
