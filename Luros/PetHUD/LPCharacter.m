// SPDX-License-Identifier: MIT
#import "LPCharacter.h"
#import <UIKit/UIKit.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>

static NSUInteger gExternalCacheGeneration = 1;
static NSCache<NSString *, NSDictionary *> *gManifestCache = nil;
static NSCache<NSString *, NSArray *> *gExternalFramesCache = nil;
static NSCache<NSString *, NSArray *> *gScaledFramesCache = nil;
static NSCache<NSString *, NSValue *> *gVisibleBoundsCache = nil;

static void LPEnsureCaches(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gManifestCache = [NSCache new];
        gManifestCache.countLimit = 8;
        gExternalFramesCache = [NSCache new];
        gExternalFramesCache.countLimit = 32;
        gScaledFramesCache = [NSCache new];
        gScaledFramesCache.countLimit = 8;
        gScaledFramesCache.totalCostLimit = 16 * 1024 * 1024;
        gVisibleBoundsCache = [NSCache new];
        gVisibleBoundsCache.countLimit = 64;
    });
}

void LPClearExternalAvatarCache(void) {
    LPEnsureCaches();
    gExternalCacheGeneration++;
    [gManifestCache removeAllObjects];
    [gExternalFramesCache removeAllObjects];
    [gScaledFramesCache removeAllObjects];
    [gVisibleBoundsCache removeAllObjects];
}

static void LPReleasePixels(void *info, const void *bytes, size_t count) {
    (void)info; (void)count; free((void *)bytes);
}

static CGImageRef LPCopyPixelFrame(CGImageRef src, size_t side, BOOL mirrored) CF_RETURNS_RETAINED {
    if (!src || CGImageGetWidth(src) != 32 || CGImageGetHeight(src) != 32 ||
        CGImageGetBitsPerPixel(src) != 32 || CGImageGetBitsPerComponent(src) != 8 ||
        !side || side > 1024) return NULL;
    if (side == 32 && !mirrored) return CGImageRetain(src);
    size_t stride = CGImageGetBytesPerRow(src);
    CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(src));
    if (!data) return NULL;
    if (stride < 128 || (size_t)CFDataGetLength(data) / 32 < stride) { CFRelease(data); return NULL; }
    size_t length = side * side * 4;
    uint8_t *out = malloc(length);
    if (!out) { CFRelease(data); return NULL; }
    const uint8_t *in = CFDataGetBytePtr(data);
    uint8_t map[1024];
    for (size_t x = 0; x < side; x++) map[x] = (uint8_t)((2 * x + 1) * 32 / (2 * side));
    size_t previous = SIZE_MAX;
    for (size_t y = 0; y < side; y++) {
        uint8_t *row = out + y * side * 4;
        size_t sy = map[y];
        if (sy == previous) { memcpy(row, row - side * 4, side * 4); continue; }
        previous = sy;
        const uint8_t *sourceRow = in + sy * stride;
        for (size_t x = 0; x < side; x++) {
            size_t sx = mirrored ? 31 - map[side - 1 - x] : map[x];
            memcpy(row + x * 4, sourceRow + sx * 4, 4);
        }
    }
    CFRelease(data);
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, out, length, LPReleasePixels);
    if (!provider) { free(out); return NULL; }
    CGImageRef image = CGImageCreate(side, side, 8, 32, side * 4, CGImageGetColorSpace(src),
        CGImageGetBitmapInfo(src), provider, NULL, false, CGImageGetRenderingIntent(src));
    CGDataProviderRelease(provider);
    return image;
}

static CGImageRef LPCopyMirroredImage(CGImageRef src) CF_RETURNS_RETAINED {
    if (!src) return NULL;
    size_t w = CGImageGetWidth(src), h = CGImageGetHeight(src);
    if (!w || !h || w > 2048 || h > 2048) return NULL;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, space,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) return NULL;
    CGContextTranslateCTM(ctx, (CGFloat)w, 0);
    CGContextScaleCTM(ctx, -1, 1);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), src);
    CGImageRef result = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return result;
}

size_t LPSpritePixelSide(CALayer *layer) {
    CGFloat pixels = round(CGRectGetWidth(layer.bounds) * layer.contentsScale);
    return isfinite(pixels) && pixels >= 1 && pixels <= 1024 ? (size_t)pixels : 32;
}

static const uint32_t palette[128] = {
    ['#']=0x342E49, ['v']=0x51436B, ['h']=0x8560AE, ['l']=0xB28DDA,
    ['i']=0xD9BDEF, ['n']=0x434F7F, ['k']=0x6377AC, ['s']=0xFFDFC8,
    ['a']=0xEABAA5, ['p']=0xF5A2AC, ['r']=0xEC7787, ['o']=0xF5AA6B,
    ['y']=0xF6D67F, ['g']=0x82D6B1, ['u']=0x66C9D6, ['t']=0x347E9F,
    ['b']=0x65AAD5, ['d']=0x467AA9, ['e']=0xA1DCF0, ['c']=0xECF3E9,
    ['m']=0xB3CBD9, ['w']=0xFFFAEC
};

static void Fill(CGContextRef c, char mark, int x, int y, int width, int height) {
    uint32_t rgb = palette[(unsigned char)mark];
    CGContextSetRGBFillColor(c, (rgb >> 16) / 255., ((rgb >> 8) & 255) / 255.,
                             (rgb & 255) / 255., 1.0);
    CGContextFillRect(c, CGRectMake(x, y, width, height));
}

static void Stamp(CGContextRef c, const char *const *rows, int x, int y) {
    for (int row = 0; rows[row]; row++) {
        const char *line = rows[row];
        for (int col = 0; line[col];) {
            int start = col++;
            while (line[col] && line[col] == line[start]) col++;
            if (line[start] != '.') Fill(c, line[start], x + start, y + row, col - start, 1);
        }
    }
}

void LPDrawWorkCue(CGContextRef c, LPMood mood, unsigned f, int x, int y) {
    static const char *const wrenchRaised[] = {
        ".....##..#", "....#ec#.##", "....#me##e#", "....#mmemm#", "....##mmd#",
        "...#eb###", "..#eb#", ".#eb#", "#bm#", ".##", NULL
    };
    static const char *const wrenchTurned[] = {
        "...##.#", "..#ec#m#", "..#em#e#", "..#mmee#", "...#mm#",
        "...#bd#", "..#eb#", ".#eb#", "#bm#", ".##", NULL
    };
    static const char *const glass[] = {
        "#########", "#wwcccwc#", ".#eccce#", "..#ece#", "...#e#",
        "..#ece#", ".#eccce#", "#wccccwc#", "#########", NULL
    };
    static const char *const question[] = {
        ".######", "#wwwwww#", "#wc##cw#", "#wcwc#w#", "#www#ww#",
        "#ww#www#", "#wwwwww#", "#ww#www#", ".#ww###", ".###", NULL
    };
    static const char *const retry[] = {
        "...####", "..#gggg#", ".#gg##gg#", "#gg#..#gg#", "#gg#.#ggg#",
        "#gg#..#gg#", ".#gg#..#g#", "..#gg###.#", "...#gggg#", "....####", NULL
    };
    switch (mood) {
        case LPMoodToolUse:
            Stamp(c, f % 6 < 3 ? wrenchRaised : wrenchTurned, x, y);
            break;
        case LPMoodWaitingTool: {
            Stamp(c, glass, x, y);
            unsigned phase = (f / 2) % 3;
            if (phase == 0) Fill(c, 'o', x + 2, y + 2, 5, 1);
            if (phase < 2) Fill(c, 'y', x + 3, y + 3, 3, 1);
            Fill(c, 'o', x + 4, y + 4 + (int)(f % 3), 1, 1);
            Fill(c, 'y', x + 3 - (int)phase, y + 7, 3 + (int)phase * 2, 1);
            break;
        }
        case LPMoodNeedsInput:
            Stamp(c, question, x, y + (f % 6 == 3 || f % 6 == 4));
            break;
        case LPMoodRetrying: {
            static const int glint[][2] = {{4,1},{7,2},{8,5},{5,8},{2,6},{1,3}};
            Stamp(c, retry, x, y);
            Fill(c, 'w', x + glint[f % 6][0], y + glint[f % 6][1], 1, 1);
            break;
        }
        default: break;
    }
}

void LPDrawPeekWorkMark(CGContextRef c, LPMood mood, unsigned frame, int x, int y) {
    static const char *const tool[]    = {"..#.#", "..###", ".#u#", "#u#", "##", NULL};
    static const char *const waiting[] = {"#####", ".#y#", "..#", ".#y#", "#####", NULL};
    static const char *const input[]   = {".###", ".#y#", "..#", "...", "..#", NULL};
    static const char *const retry[]   = {".###", "#g.#", "#..##", "#...#", ".###", NULL};
    const char *const *mark;
    switch (mood) {
        case LPMoodToolUse: mark = tool; break;
        case LPMoodWaitingTool: mark = waiting; break;
        case LPMoodNeedsInput: mark = input; break;
        case LPMoodRetrying: mark = retry; break;
        default: return;
    }
    CGContextSaveGState(c);
    CGContextSetBlendMode(c, kCGBlendModeSourceAtop);
    Stamp(c, mark, x, y);
    if (frame >= 3) Fill(c, 'w', x + 2, y + 1, 1, 1);
    CGContextRestoreGState(c);
}

static const char *const girlHead[] = {
    "..........##", ".........#h#", ".....#####h####", "...##hllllllhhh##",
    "..#hlliilllhhhhhhh#", ".#hlllhhhhhlhhhhhh#", ".#hllhhhllhhhhlhyh#",
    "#hhlhhhlhhhlhhhywyh#", "#hhhhhahhhahhhahyhh#", "#hhhsaaahassssashhh#",
    "#hhlsssssssssssslhh#", "#hhlsssssssssssslhh#", "#hvlsppsssssssppshv#",
    "#hvhsssssssssssshhv#", "#hvv#asssssssssa#vh#", ".#vhv##aaaaaaa##vh#",
    "..#vh#.#######.#vh#", "...##...........##", NULL
};
static const char *const girlBody[] = {
    ".....##aa##", "...##wcaacw##", "..#wwwbccbwww#", ".#ccwkbrrbkwcc#",
    ".#ccw#nprrn#wc#", ".#ss#nkrrkn#ss#", "..##.######.##",
    "....#kkllkk#", "...#kknkklnk#", "..#kknkkklnkk#", "..#cccccccccc#",
    "...##########", "....#ss#.#ss#", "....#vn#.#nv#", "...#vvv#.#vvv#",
    "...#####.#####", NULL
};
static const char *const ponyHead[] = {
    ".....##....#", ".....#c#..#c#", "....#ca###cc#", "...#rrooyygc#",
    "..#rrooyygggc#", ".#rooygguuwcc#", ".#royguuccccc#", "#roygubccccccc#",
    "#oygublccccccc##", "#ygublccccccwwcc#", ".#ubl#cccccccsaa#",
    "..#l#cccccccaa#s#", "...#cccccc#sssss#", "...#cmccc##aaaa#",
    "....#mmm#..####", ".....###", NULL
};
static const char *const ponyBody[] = {
    ".........#####", ".......##wwww#", "...####cwwwwcc#", ".##wwwwwcccccc#",
    "#wcccccccccccca#", "#ccccyccccccccm#", "#cccywyccccccmm#", "#ccccyccccccmmm#",
    ".#ccccccmmmmmm#", ".#cc#mm#####cc##", ".#cc#mc#...#cc#m#",
    ".#cm#.m#...#cm#mm#", "#cm#.#d#...#cm#.dd#", "#dd#..##..#dd#..##",
    "####......####", NULL
};
static const char *const ponyTail[] = {
    "..####", ".#rroy##", "#royyggo#", "#oyyguug#", "#yygubll#",
    "#ygubl#.#", "#gubl#", "#ubl#", ".#l#", "..#", NULL
};
static const char *const whaleBody[] = {
    "..........########", ".......###ebbbbbbb##", ".....##beeebbbbbbbbb##",
    "....#beewwebbbbbbbbbbb#", "...#dbbebbbbbbbbbbbbbbb#", "..#dbbbbbbbbbbbbbbbbbbb#",
    ".#ddbbbbbbbbbbbbbbbbbbbb#", "#ddbbbbbbbbbbbbbbbbbbbbb#", "#ddbbbbbbbbbbbbbbbbbbbbb#",
    ".#ddbbbbbbbbbbbbbbbbeeec#", "..#ddbbbbbbbbbbbbbeccccc#", "...#ddbbbbbbbbeeecccccc#",
    "....##ddbbbeeecccccccc#", "......##dmeccccwcccc##", "........##mccccccc##",
    "..........########", NULL
};
static const char *const whaleTail[] = {
    "##.....##", "#b#...#b#", "#eb#.#be#", ".#bb#bd#", "..#bbb#", "...#bd#",
    "....#bd#", "....#bbd#", ".....#bbd#", "......####", NULL
};
static const char *const whaleFin[] = {
    "###", "#bb##", ".#bdb#", "..#bdb#", "...##dd#", ".....##", NULL
};

static int BodyLift(LPMood mood, unsigned frame) {
    static const int hop[] = {0, 1, 2, 2, 1, 0};
    if (mood == LPMoodHappy) return hop[frame % 6];
    if (mood == LPMoodIdle) return (frame == 3 || frame == 4);
    if (mood == LPMoodSleeping) return (frame == 2 || frame == 3);
    return 0;
}

static void Eye(CGContextRef c, int x, int y, LPMood mood, unsigned frame, char iris) {
    if (mood == LPMoodHappy) {
        Fill(c, '#', x, y + 1, 1, 1); Fill(c, '#', x + 1, y, 1, 1); Fill(c, '#', x + 2, y + 1, 1, 1);
        return;
    }
    if (mood == LPMoodSleeping || mood == LPMoodSad || (mood == LPMoodIdle && frame == 6)) {
        Fill(c, '#', x, y + 1, 3, 1);
        if (mood == LPMoodSad) {
            Fill(c, '#', x + 2, y, 1, 1);
            Fill(c, 'e', x + 1, y + 2 + (int)(frame / 2), 1, 2);
        }
        return;
    }
    if (mood == LPMoodWaitingTool && frame == 4) {
        Fill(c, '#', x, y + 1, 3, 1);
        return;
    }
    if (mood == LPMoodThinking || mood == LPMoodToolUse || (mood == LPMoodRetrying && frame >= 3)) x++;
    if (mood == LPMoodTyping || (mood == LPMoodToolUse && frame >= 3)) y++;
    if (mood == LPMoodNeedsInput && (frame == 3 || frame == 4)) y--;
    Fill(c, '#', x, y, 3, 2);
    Fill(c, iris, x + 1, y + 2, 2, 1);
    Fill(c, 'w', x, y + 1, 1, 1);
}

static void DrawGirl(CGContextRef c, LPMood mood, unsigned f, BOOL headOnly) {
    if (!headOnly) Stamp(c, girlBody, 8, 15);
    Stamp(c, girlHead, 6, 2);
    Eye(c, 11, 12, mood, f, 'u'); Eye(c, 18, 12, mood, f, 'u');
    Fill(c, mood == LPMoodHappy ? 'r' : 'a', 15, 16, 2, 1);
    if (mood == LPMoodHappy) Fill(c, 'p', 15, 17, 2, 1);
    if (!headOnly && mood == LPMoodTyping) {
        Fill(c, '#', 10, 23 + (int)(f % 2), 4, 3); Fill(c, 's', 11, 24 + (int)(f % 2), 2, 1);
        Fill(c, '#', 18, 24 - (int)(f % 2), 4, 3); Fill(c, 's', 19, 25 - (int)(f % 2), 2, 1);
    } else if (!headOnly && mood == LPMoodToolUse) {
        int y = 13 + (f >= 3);
        LPDrawWorkCue(c, mood, f, 20, y);
        Fill(c, '#', 19, y + 7, 5, 3); Fill(c, 's', 20, y + 7, 3, 2);
    }
}

static void DrawPony(CGContextRef c, LPMood mood, unsigned f, BOOL headOnly) {
    if (!headOnly) {
        int swing = (f == 2 || f == 3);
        Stamp(c, ponyTail, 1, 13 - swing);
        Stamp(c, ponyBody, 7, 14);
    }
    Stamp(c, ponyHead, 14, 4);
    Eye(c, 23, 10, mood, f, 'h');
    if (!headOnly && mood == LPMoodTyping) {
        int tip = 24 + (int)(f % 2);
        Fill(c, '#', 21, tip - 1, 4, 3); Fill(c, 'm', 22, tip, 2, 1);
    } else if (!headOnly && mood == LPMoodToolUse) {
        int y = 16 + (f >= 3);
        LPDrawWorkCue(c, mood, f, 20, y);
        Fill(c, '#', 20, y + 6, 4, 3); Fill(c, 'm', 21, y + 7, 2, 1);
    }
}

static void DrawWhale(CGContextRef c, LPMood mood, unsigned f, BOOL headOnly) {
    if (!headOnly) Stamp(c, whaleTail, 1, 9 + (int)(f == 2 || f == 3));
    Stamp(c, whaleBody, 6, 9);
    Eye(c, 23, 15, mood, f, 'd');
    Fill(c, 'p', 25, 19, 2, 1);
    Fill(c, 't', 27, 19, 2, 1); Fill(c, 't', 29, 18, 1, 1);
    if (!headOnly) {
        if (mood == LPMoodToolUse) {
            CGContextSaveGState(c);
            CGContextTranslateCTM(c, 19, 0);
            CGContextScaleCTM(c, -1, 1);
            LPDrawWorkCue(c, mood, f, 0, 15 + (f >= 3));
            CGContextRestoreGState(c);
        }
        Stamp(c, whaleFin, 12, 19 + (int)(mood == LPMoodTyping ? (f % 2) * 2 : f / 3 == 1));
        if (mood == LPMoodIdle || mood == LPMoodHappy) {
            int rise = (int)(f % 4);
            Fill(c, 'u', 20, 7 - rise, 1, 2 + rise);
            Fill(c, 'e', 18, 6 - rise, 2, 2); Fill(c, 'b', 17, 7 - rise, 1, 2);
            Fill(c, 'e', 21, 5 - rise, 2, 2); Fill(c, 'u', 23, 6 - rise, 1, 2);
        }
    }
}

static void DrawMoodCue(CGContextRef c, LPMood mood, unsigned f) {
    if (mood == LPMoodTyping) {
        Fill(c, '#', 6, 26, 20, 4); Fill(c, 'k', 7, 27, 18, 2);
        for (int key = 0; key < 6; key++) Fill(c, key == (int)f + 1 ? 'y' : 'e', 8 + 3 * key, 27, 2, 1);
        Fill(c, 'c', 13, 28, 6, 1);
    } else if (mood == LPMoodThinking) {
        for (int dot = 0; dot <= (int)f / 2; dot++) {
            Fill(c, 'v', 25 + dot * 2, 8 - dot * 3, 2, 2);
            Fill(c, 'c', 25 + dot * 2, 8 - dot * 3, 1, 1);
        }
    } else if (mood == LPMoodSleeping) {
        int y = 5 - (int)(f / 2);
        Fill(c, 't', 26, y, 4, 1); Fill(c, 't', 28, y + 1, 1, 1);
        Fill(c, 't', 27, y + 2, 1, 1); Fill(c, 't', 26, y + 3, 4, 1);
    } else if (mood == LPMoodHappy && f >= 2) {
        Fill(c, 'y', 28, 3, 1, 5); Fill(c, 'y', 26, 5, 5, 1); Fill(c, 'w', 28, 5, 1, 1);
    }
}

static CGImageRef MakeCharacterFrame(LPBuiltinAvatar character, LPMood mood, unsigned f, LPEdge edge) CF_RETURNS_RETAINED {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(NULL, 32, 32, 8, 128, space,
                           kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!c) return NULL;
    CGContextClearRect(c, CGRectMake(0, 0, 32, 32));
    CGContextTranslateCTM(c, 0, 32);
    CGContextScaleCTM(c, 1, -1);
    CGContextSetShouldAntialias(c, false);
    BOOL tucked = edge != LPEdgeFree;
    if (edge == LPEdgeRight) {
        CGContextTranslateCTM(c, 32, 0);
        CGContextScaleCTM(c, -1, 1);
    }
    CGContextSaveGState(c);
    if (tucked) {
        static const int faceCut[] = {0, 15, 22, 21};
        CGContextTranslateCTM(c, -faceCut[character], character == LPBuiltinGirl ? 4 : 2);
    } else {
        CGContextTranslateCTM(c, 0, -BodyLift(mood, f));
    }
    switch (character) {
        case LPBuiltinGirl:  DrawGirl(c, mood, f, tucked); break;
        case LPBuiltinPony:  DrawPony(c, mood, f, tucked); break;
        case LPBuiltinWhale: DrawWhale(c, mood, f, tucked); break;
        default: break;
    }
    if (tucked) {
        static const int markX[] = {0, 17, 22, 21}, markY[] = {0, 5, 13, 10};
        LPDrawPeekWorkMark(c, mood, f, markX[character], markY[character]);
    }
    CGContextRestoreGState(c);
    if (!tucked) {
        DrawMoodCue(c, mood, f);
        if (mood != LPMoodToolUse) LPDrawWorkCue(c, mood, f, 1, 1);
    }
    CGImageRef result = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    return result;
}

static NSArray *LPBuiltinCharacterFrames(LPBuiltinAvatar character, LPMood mood, LPEdge edge) {
    if (mood < 0 || mood >= LPMoodCount) mood = LPMoodIdle;
    if (edge < LPEdgeFree || edge > LPEdgeRight) edge = LPEdgeFree;
    if (character <= LPBuiltinCat || character >= LPBuiltinCount) {
        return edge == LPEdgeFree ? LPCatFramesForMood(mood) : LPCatPeekFrames(mood, edge == LPEdgeLeft);
    }
    static NSArray *cache[LPBuiltinCount][LPMoodCount][3];
    static dispatch_once_t once[LPBuiltinCount][LPMoodCount][3];
    dispatch_once(&once[character][mood][edge], ^{
        NSMutableArray *poses = [NSMutableArray array];
        for (unsigned f = 0; f < LPFrameCountForMood(mood); f++) {
            CGImageRef image = MakeCharacterFrame(character, mood, f, edge);
            if (image) [poses addObject:CFBridgingRelease(image)];
        }
        cache[character][mood][edge] = poses.copy;
    });
    return cache[character][mood][edge];
}

static BOOL LPParseBuiltinAvatar(NSString *avatarID, LPBuiltinAvatar *outBuiltin) {
    if (!avatarID.length || [avatarID isEqualToString:@"builtin.cat"]) {
        if (outBuiltin) *outBuiltin = LPBuiltinCat;
        return YES;
    }
    if ([avatarID isEqualToString:@"builtin.girl"]) {
        if (outBuiltin) *outBuiltin = LPBuiltinGirl;
        return YES;
    }
    if ([avatarID isEqualToString:@"builtin.pony"]) {
        if (outBuiltin) *outBuiltin = LPBuiltinPony;
        return YES;
    }
    if ([avatarID isEqualToString:@"builtin.whale"]) {
        if (outBuiltin) *outBuiltin = LPBuiltinWhale;
        return YES;
    }
    return NO;
}

static BOOL LPIsSafeRelativeComponent(NSString *name) {
    if (![name isKindOfClass:NSString.class] || !name.length || name.length > 255) return NO;
    if ([name isEqualToString:@"."] || [name isEqualToString:@".."] || [name containsString:@"/"]) return NO;
    return [name rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location == NSNotFound;
}

static NSDictionary *LPLoadExternalManifest(NSString *avatarID, NSString *petsRootPath) {
    if (!LPIsSafeRelativeComponent(avatarID) || !petsRootPath.length) return nil;
    LPEnsureCaches();
    NSString *cacheKey = [NSString stringWithFormat:@"%lu:%@:%@",
                          (unsigned long)gExternalCacheGeneration, petsRootPath, avatarID];
    NSDictionary *cached = [gManifestCache objectForKey:cacheKey];
    if (cached) return [cached isKindOfClass:NSDictionary.class] ? cached : nil;

    NSString *packDir = [petsRootPath stringByAppendingPathComponent:avatarID];
    NSString *manifestPath = [packDir stringByAppendingPathComponent:@"manifest.json"];
    NSData *data = [NSData dataWithContentsOfFile:manifestPath];
    if (!data) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *dict = json;
    if (![dict[@"states"] isKindOfClass:NSDictionary.class]) return nil;
    [gManifestCache setObject:dict forKey:cacheKey];
    return dict;
}

static NSArray *LPSliceSpriteSheet(NSString *packDir,
                                   NSDictionary *manifest,
                                   NSString *stateKey,
                                   BOOL mirror,
                                   double *outFPS) {
    NSDictionary *states = manifest[@"states"];
    NSDictionary *entry = [states[stateKey] isKindOfClass:NSDictionary.class] ? states[stateKey] : nil;
    if (!entry) return nil;

    NSString *sheetName = entry[@"sheet"];
    if (!LPIsSafeRelativeComponent(sheetName)) return nil;
    NSString *sheetPath = [packDir stringByAppendingPathComponent:sheetName];
    UIImage *image = [UIImage imageWithContentsOfFile:sheetPath];
    CGImageRef cg = image.CGImage;
    if (!cg) return nil;

    size_t imgW = CGImageGetWidth(cg);
    size_t imgH = CGImageGetHeight(cg);
    NSNumber *fwNum = [entry[@"frameWidth"] isKindOfClass:NSNumber.class] ? entry[@"frameWidth"] : manifest[@"frameWidth"];
    NSNumber *fhNum = [entry[@"frameHeight"] isKindOfClass:NSNumber.class] ? entry[@"frameHeight"] : manifest[@"frameHeight"];
    size_t fw = fwNum ? (size_t)[fwNum integerValue] : imgH;
    size_t fh = fhNum ? (size_t)[fhNum integerValue] : imgH;
    if (fw < 8 || fh < 8 || fw > imgW || fh > imgH) return nil;

    NSInteger declaredFrames = [entry[@"frames"] isKindOfClass:NSNumber.class] ? [entry[@"frames"] integerValue] : 0;
    size_t maxFrames = imgW / fw;
    size_t frameCount = declaredFrames > 0 ? MIN((size_t)declaredFrames, maxFrames) : maxFrames;
    if (frameCount == 0 || frameCount > 120) return nil;

    if (outFPS) {
        NSNumber *fpsNum = [entry[@"fps"] isKindOfClass:NSNumber.class] ? entry[@"fps"] : manifest[@"fps"];
        if (fpsNum && [fpsNum doubleValue] > 0) *outFPS = [fpsNum doubleValue];
    }

    NSMutableArray *frames = [NSMutableArray arrayWithCapacity:frameCount];
    for (size_t i = 0; i < frameCount; i++) {
        CGRect crop = CGRectMake((CGFloat)(i * fw), 0, (CGFloat)fw, (CGFloat)fh);
        CGImageRef sub = CGImageCreateWithImageInRect(cg, crop);
        if (!sub) continue;
        if (mirror) {
            CGImageRef flipped = LPCopyMirroredImage(sub);
            CGImageRelease(sub);
            sub = flipped;
        }
        if (sub) {
            [frames addObject:CFBridgingRelease(sub)];
        }
    }
    return frames.count ? frames.copy : nil;
}

static NSArray *LPLoadExternalFrames(NSString *avatarID,
                                     LPMood mood,
                                     LPEdge edge,
                                     NSString *petsRootPath,
                                     BOOL *outLinear,
                                     double *outFPS) {
    NSDictionary *manifest = LPLoadExternalManifest(avatarID, petsRootPath);
    if (!manifest) return nil;

    NSString *filter = [manifest[@"filter"] isKindOfClass:NSString.class] ? manifest[@"filter"] : @"nearest";
    if (outLinear) *outLinear = [filter isEqualToString:@"linear"];

    LPEnsureCaches();
    NSString *stateKey = @"idle";
    BOOL mirror = NO;
    if (edge == LPEdgeLeft) {
        stateKey = @"peek_left";
    } else if (edge == LPEdgeRight) {
        stateKey = @"peek_right";
    } else {
        const char *k = LPAgentStateKey(mood);
        if (k) stateKey = [NSString stringWithUTF8String:k];
    }

    NSString *cacheKey = [NSString stringWithFormat:@"%lu:%@:%@:%ld:%ld",
                          (unsigned long)gExternalCacheGeneration, petsRootPath, avatarID, (long)mood, (long)edge];
    NSArray *cached = [gExternalFramesCache objectForKey:cacheKey];
    if (cached) {
        NSDictionary *entry = manifest[@"states"][stateKey];
        NSNumber *fpsNum = ([entry isKindOfClass:NSDictionary.class] && [entry[@"fps"] isKindOfClass:NSNumber.class])
            ? entry[@"fps"] : ([manifest[@"fps"] isKindOfClass:NSNumber.class] ? manifest[@"fps"] : nil);
        if (outFPS && fpsNum && [fpsNum doubleValue] > 0) *outFPS = [fpsNum doubleValue];
        return cached;
    }

    NSString *packDir = [petsRootPath stringByAppendingPathComponent:avatarID];
    double resolvedFPS = 0;
    NSArray *frames = LPSliceSpriteSheet(packDir, manifest, stateKey, NO, &resolvedFPS);
    if (!frames.count && edge == LPEdgeRight) {
        frames = LPSliceSpriteSheet(packDir, manifest, @"peek_left", YES, &resolvedFPS);
    }
    if (!frames.count) {
        frames = LPSliceSpriteSheet(packDir, manifest, @"idle", NO, &resolvedFPS);
    }
    if (frames.count) {
        [gExternalFramesCache setObject:frames forKey:cacheKey];
        if (outFPS && resolvedFPS > 0) *outFPS = resolvedFPS;
    }
    return frames;
}

NSArray *LPCharacterFramesForAvatar(NSString *avatarID,
                                    LPMood mood,
                                    LPEdge edge,
                                    NSString *petsRootPath,
                                    BOOL *outLinearFilter,
                                    double *outPreferredFPS) {
    if (outLinearFilter) *outLinearFilter = NO;
    if (outPreferredFPS) *outPreferredFPS = 0;

    LPBuiltinAvatar builtin = LPBuiltinCat;
    BOOL isBuiltin = LPParseBuiltinAvatar(avatarID, &builtin);
    NSString *resolvedID = avatarID.length ? avatarID : @"builtin.cat";

    NSArray *ext = LPLoadExternalFrames(resolvedID, mood, edge, petsRootPath, outLinearFilter, outPreferredFPS);
    if (ext.count) return ext;

    if (outLinearFilter) *outLinearFilter = NO;
    if (outPreferredFPS) *outPreferredFPS = 0;
    return LPBuiltinCharacterFrames(isBuiltin ? builtin : LPBuiltinCat, mood, edge);
}

static CGRect LPUnionVisibleBounds(NSArray *frames) {
    if (!frames.count) return CGRectMake(0, 0, 1, 1);
    CGImageRef first = (__bridge CGImageRef)frames.firstObject;
    size_t imgW = first ? CGImageGetWidth(first) : 0;
    size_t imgH = first ? CGImageGetHeight(first) : 0;
    if (!imgW || !imgH) return CGRectMake(0, 0, 1, 1);

    size_t sampleSide = MIN(MAX(imgW, imgH), (size_t)64);
    size_t bufSize = sampleSide * sampleSide * 4;
    uint8_t *buf = calloc(1, bufSize);
    if (!buf) return CGRectMake(0, 0, 1, 1);

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, sampleSide, sampleSide, 8, sampleSide * 4, space,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) {
        free(buf);
        return CGRectMake(0, 0, 1, 1);
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);

    CGFloat scale = MIN((CGFloat)sampleSide / (CGFloat)imgW, (CGFloat)sampleSide / (CGFloat)imgH);
    CGFloat drawW = (CGFloat)imgW * scale;
    CGFloat drawH = (CGFloat)imgH * scale;
    CGRect drawRect = CGRectMake(((CGFloat)sampleSide - drawW) * 0.5,
                                 ((CGFloat)sampleSide - drawH) * 0.5,
                                 drawW, drawH);

    size_t minX = sampleSide, minY = sampleSide, maxX = 0, maxY = 0;
    BOOL found = NO;
    for (id obj in frames) {
        CGImageRef img = (__bridge CGImageRef)obj;
        if (!img) continue;
        memset(buf, 0, bufSize);
        CGContextDrawImage(ctx, drawRect, img);
        for (size_t y = 0; y < sampleSide; y++) {
            const uint8_t *row = buf + y * sampleSide * 4;
            for (size_t x = 0; x < sampleSide; x++) {
                if (row[x * 4 + 3] > 8) {
                    if (x < minX) minX = x;
                    if (y < minY) minY = y;
                    if (x + 1 > maxX) maxX = x + 1;
                    if (y + 1 > maxY) maxY = y + 1;
                    found = YES;
                }
            }
        }
    }

    CGContextRelease(ctx);
    free(buf);
    if (!found || maxX <= minX || maxY <= minY) return CGRectMake(0, 0, 1, 1);

    return CGRectMake((CGFloat)minX / (CGFloat)sampleSide,
                      (CGFloat)minY / (CGFloat)sampleSide,
                      (CGFloat)(maxX - minX) / (CGFloat)sampleSide,
                      (CGFloat)(maxY - minY) / (CGFloat)sampleSide);
}

CGRect LPCharacterVisibleBoundsForAvatar(NSString *avatarID,
                                         LPMood mood,
                                         LPEdge edge,
                                         NSString *petsRootPath) {
    LPEnsureCaches();
    NSString *resolvedID = avatarID.length ? avatarID : @"builtin.cat";
    NSString *cacheKey = [NSString stringWithFormat:@"%lu:%@:%@:%ld:%ld",
                          (unsigned long)gExternalCacheGeneration,
                          petsRootPath ?: @"",
                          resolvedID,
                          (long)mood,
                          (long)edge];
    NSValue *cached = [gVisibleBoundsCache objectForKey:cacheKey];
    if (cached) return cached.CGRectValue;

    NSArray *frames = LPCharacterFramesForAvatar(avatarID, mood, edge, petsRootPath, NULL, NULL);
    CGRect bounds = LPUnionVisibleBounds(frames);
    [gVisibleBoundsCache setObject:[NSValue valueWithCGRect:bounds] forKey:cacheKey];
    return bounds;
}

static NSArray *LPDisplayFrames(NSString *avatarID,
                                LPMood mood,
                                LPEdge edge,
                                size_t side,
                                BOOL still,
                                NSString *petsRootPath,
                                BOOL *outLinearFilter,
                                double *outPreferredFPS) {
    BOOL linear = NO;
    NSArray *source = LPCharacterFramesForAvatar(avatarID, mood, edge, petsRootPath, &linear, outPreferredFPS);
    if (outLinearFilter) *outLinearFilter = linear;
    if (!source.count) return @[];

    CGImageRef first = (__bridge CGImageRef)source.firstObject;
    size_t srcW = first ? CGImageGetWidth(first) : 0;
    size_t srcH = first ? CGImageGetHeight(first) : 0;
    BOOL canPixelScale = !linear && srcW == 32 && srcH == 32 && side != 32 && side >= 1 && side <= 1024;
    if (!canPixelScale) {
        return still ? @[source.firstObject] : source;
    }

    LPEnsureCaches();
    NSString *key = [NSString stringWithFormat:@"%lu:%@:%ld:%ld:%zu:%d",
                     (unsigned long)gExternalCacheGeneration,
                     avatarID.length ? avatarID : @"builtin.cat",
                     (long)mood, (long)edge, side, still];
    NSArray *cached = [gScaledFramesCache objectForKey:key];
    if (cached) return cached;

    NSUInteger count = still ? 1 : source.count;
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        CGImageRef image = LPCopyPixelFrame((__bridge CGImageRef)source[i], side, edge == LPEdgeRight);
        if (!image) return still ? @[source.firstObject] : source;
        [result addObject:CFBridgingRelease(image)];
    }
    NSArray *frames = result.copy;
    [gScaledFramesCache setObject:frames forKey:key cost:side * side * 4 * count];
    return frames;
}

void LPAnimateLayerWithAvatar(CALayer *layer,
                              NSString *avatarID,
                              LPMood mood,
                              double fps,
                              BOOL reduceMotion,
                              LPEdge edge,
                              NSString *petsRootPath) {
    if (!layer) return;
    BOOL linear = NO;
    double preferredFPS = 0;
    size_t side = LPSpritePixelSide(layer);
    NSArray *frames = LPDisplayFrames(avatarID, mood, edge, side, reduceMotion, petsRootPath, &linear, &preferredFPS);
    if (!frames.count) return;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [layer removeAnimationForKey:@"pet.frames"];
    layer.contents = frames.firstObject;
    layer.minificationFilter = linear ? kCAFilterLinear : kCAFilterNearest;
    layer.magnificationFilter = linear ? kCAFilterLinear : kCAFilterNearest;
    layer.opacity = edge == LPEdgeFree ? 1.0f : 0.85f;
    if (!reduceMotion && frames.count > 1) {
        double rate = preferredFPS > 0 ? preferredFPS : fps;
        if (mood == LPMoodTyping && edge == LPEdgeFree) rate *= 1.5;
        else if (mood == LPMoodSleeping) rate *= 0.55;
        else if (mood == LPMoodWaitingTool || mood == LPMoodNeedsInput) rate *= 0.5;
        else if (mood == LPMoodThinking) rate *= 0.8;
        CAKeyframeAnimation *cycle = [CAKeyframeAnimation animationWithKeyPath:@"contents"];
        cycle.values = frames;
        cycle.calculationMode = kCAAnimationDiscrete;
        cycle.duration = frames.count / fmax(2.0, rate);
        cycle.repeatCount = HUGE_VALF;
        [layer addAnimation:cycle forKey:@"pet.frames"];
    }
    [CATransaction commit];
}
