#import "PluginNativeExceptionGuard.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <string.h>

static const char *luros_strip_qualifiers(const char *type) {
    if (!type) return "";
    while (*type == 'r' || *type == 'n' || *type == 'N' ||
           *type == 'o' || *type == 'O' || *type == 'R' || *type == 'V') {
        type++;
    }
    return type;
}

@implementation PluginNativeExceptionGuard

+ (id)catching:(id (^)(void))block error:(NSString **)error {
    @try {
        return block();
    } @catch (NSException *exception) {
        if (error) {
            *error = exception.reason ?: exception.name;
        }
        return nil;
    }
}

+ (nullable id)invokeTarget:(id)target
                   selector:(SEL)selector
                  arguments:(NSArray *)arguments
             hasReturnValue:(BOOL *)hasReturnValue
                      error:(NSString **)error {
    @try {
        NSMethodSignature *sig = [target methodSignatureForSelector:selector];
        if (!sig) {
            if (error) {
                *error = [NSString stringWithFormat:@"Does not respond to %@", NSStringFromSelector(selector)];
            }
            return nil;
        }
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.target = target;
        inv.selector = selector;

        NSUInteger paramCount = sig.numberOfArguments > 2 ? sig.numberOfArguments - 2 : 0;
        // Retain decoded object arguments for the duration of the invocation.
        NSMutableArray *retained = [NSMutableArray arrayWithCapacity:paramCount];

        for (NSUInteger i = 0; i < paramCount; i++) {
            const char *type = luros_strip_qualifiers([sig getArgumentTypeAtIndex:i + 2]);
            id val = (i < arguments.count) ? arguments[i] : [NSNull null];
            BOOL isNull = (val == nil || val == [NSNull null]);

            switch (type[0]) {
                case '@':
                case '#': {
                    id obj = isNull ? nil : val;
                    if (obj) [retained addObject:obj];
                    [inv setArgument:&obj atIndex:i + 2];
                    break;
                }
                case ':': {
                    SEL selVal = (!isNull && [val isKindOfClass:[NSString class]])
                        ? NSSelectorFromString((NSString *)val)
                        : NULL;
                    [inv setArgument:&selVal atIndex:i + 2];
                    break;
                }
                case 'B': {
                    bool v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val boolValue] : false;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'c': {
                    char v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val charValue] : 0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'C': {
                    unsigned char v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val unsignedCharValue] : 0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 's': {
                    short v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val shortValue] : 0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'S': {
                    unsigned short v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val unsignedShortValue] : 0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'i': {
                    int v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val intValue] : 0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'I': {
                    unsigned int v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val unsignedIntValue] : 0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'l': {
                    long v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val longValue] : 0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'L': {
                    unsigned long v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val unsignedLongValue] : 0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'q': {
                    long long v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val longLongValue] : 0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'Q': {
                    unsigned long long v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val unsignedLongLongValue] : 0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'f': {
                    float v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val floatValue] : 0.0f;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case 'd': {
                    double v = (!isNull && [val isKindOfClass:[NSNumber class]]) ? [val doubleValue] : 0.0;
                    [inv setArgument:&v atIndex:i + 2];
                    break;
                }
                case '{': {
                    if (strncmp(type, "{CGRect=", 8) == 0) {
                        CGRect v = (!isNull && [val isKindOfClass:[NSValue class]]) ? [val CGRectValue] : CGRectZero;
                        [inv setArgument:&v atIndex:i + 2];
                    } else if (strncmp(type, "{CGPoint=", 9) == 0) {
                        CGPoint v = (!isNull && [val isKindOfClass:[NSValue class]]) ? [val CGPointValue] : CGPointZero;
                        [inv setArgument:&v atIndex:i + 2];
                    } else if (strncmp(type, "{CGSize=", 8) == 0) {
                        CGSize v = (!isNull && [val isKindOfClass:[NSValue class]]) ? [val CGSizeValue] : CGSizeZero;
                        [inv setArgument:&v atIndex:i + 2];
                    } else if (strncmp(type, "{UIEdgeInsets=", 14) == 0) {
                        UIEdgeInsets v = (!isNull && [val isKindOfClass:[NSValue class]]) ? [val UIEdgeInsetsValue] : UIEdgeInsetsZero;
                        [inv setArgument:&v atIndex:i + 2];
                    } else if (strncmp(type, "{_NSRange=", 10) == 0) {
                        NSRange v = (!isNull && [val isKindOfClass:[NSValue class]]) ? [val rangeValue] : NSMakeRange(0, 0);
                        [inv setArgument:&v atIndex:i + 2];
                    } else if (strncmp(type, "{CGAffineTransform=", 19) == 0) {
                        CGAffineTransform v = (!isNull && [val isKindOfClass:[NSValue class]]) ? [val CGAffineTransformValue] : CGAffineTransformIdentity;
                        [inv setArgument:&v atIndex:i + 2];
                    } else {
                        if (error) {
                            *error = [NSString stringWithFormat:@"Unsupported struct argument type %s at index %lu", type, (unsigned long)i];
                        }
                        return nil;
                    }
                    break;
                }
                case '^':
                case '?': {
                    void *ptr = NULL;
                    [inv setArgument:&ptr atIndex:i + 2];
                    break;
                }
                default: {
                    if (error) {
                        *error = [NSString stringWithFormat:@"Unsupported argument type %s at index %lu", type, (unsigned long)i];
                    }
                    return nil;
                }
            }
        }

        [inv invoke];

        const char *retType = luros_strip_qualifiers(sig.methodReturnType);
        if (retType[0] == 'v') {
            if (hasReturnValue) *hasReturnValue = NO;
            return nil;
        }
        if (hasReturnValue) *hasReturnValue = YES;

        switch (retType[0]) {
            case '@':
            case '#': {
                __unsafe_unretained id raw = nil;
                [inv getReturnValue:&raw];
                id strongObj = raw;
                return strongObj;
            }
            case ':': {
                SEL selVal = NULL;
                [inv getReturnValue:&selVal];
                return selVal ? NSStringFromSelector(selVal) : nil;
            }
            case 'B': {
                bool v = false;
                [inv getReturnValue:&v];
                return @(v ? YES : NO);
            }
            case 'c': {
                char v = 0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 'C': {
                unsigned char v = 0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 's': {
                short v = 0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 'S': {
                unsigned short v = 0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 'i': {
                int v = 0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 'I': {
                unsigned int v = 0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 'l': {
                long v = 0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 'L': {
                unsigned long v = 0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 'q': {
                long long v = 0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 'Q': {
                unsigned long long v = 0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 'f': {
                float v = 0.0f;
                [inv getReturnValue:&v];
                return @(v);
            }
            case 'd': {
                double v = 0.0;
                [inv getReturnValue:&v];
                return @(v);
            }
            case '{': {
                if (strncmp(retType, "{CGRect=", 8) == 0) {
                    CGRect v = CGRectZero;
                    [inv getReturnValue:&v];
                    return [NSValue valueWithCGRect:v];
                } else if (strncmp(retType, "{CGPoint=", 9) == 0) {
                    CGPoint v = CGPointZero;
                    [inv getReturnValue:&v];
                    return [NSValue valueWithCGPoint:v];
                } else if (strncmp(retType, "{CGSize=", 8) == 0) {
                    CGSize v = CGSizeZero;
                    [inv getReturnValue:&v];
                    return [NSValue valueWithCGSize:v];
                } else if (strncmp(retType, "{UIEdgeInsets=", 14) == 0) {
                    UIEdgeInsets v = UIEdgeInsetsZero;
                    [inv getReturnValue:&v];
                    return [NSValue valueWithUIEdgeInsets:v];
                } else if (strncmp(retType, "{_NSRange=", 10) == 0) {
                    NSRange v = NSMakeRange(0, 0);
                    [inv getReturnValue:&v];
                    return [NSValue valueWithRange:v];
                } else if (strncmp(retType, "{CGAffineTransform=", 19) == 0) {
                    CGAffineTransform v = CGAffineTransformIdentity;
                    [inv getReturnValue:&v];
                    return [NSValue valueWithCGAffineTransform:v];
                }
                return nil;
            }
            default:
                return nil;
        }
    } @catch (NSException *exception) {
        if (error) {
            *error = exception.reason ?: exception.name;
        }
        return nil;
    }
}

+ (BOOL)fulfillDeferredMenuElement:(UIMenuElement *)element
                        completion:(void (^)(NSArray<UIMenuElement *> *_Nullable))completion {
    @try {
        id raw = nil;
        SEL providerSel = NSSelectorFromString(@"elementProvider");
        if ([element respondsToSelector:providerSel]) {
            raw = ((id (*)(id, SEL))objc_msgSend)(element, providerSel);
        }
        if (!raw) {
            for (Class cls = [element class]; cls && cls != [NSObject class]; cls = class_getSuperclass(cls)) {
                Ivar ivar = class_getInstanceVariable(cls, "_elementProvider");
                if (ivar) {
                    raw = object_getIvar(element, ivar);
                    if (raw) break;
                }
            }
        }
        if (!raw) {
            @try {
                raw = [element valueForKey:@"elementProvider"];
            } @catch (NSException *ignored) {
                raw = nil;
            }
        }
        if (!raw) {
            return NO;
        }
        typedef void (^LurosDeferredCompletion)(NSArray<UIMenuElement *> *);
        typedef void (^LurosDeferredProvider)(LurosDeferredCompletion);
        LurosDeferredProvider provider = (LurosDeferredProvider)raw;
        provider(^(NSArray<UIMenuElement *> *items) {
            if (completion) {
                completion(items);
            }
        });
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

@end