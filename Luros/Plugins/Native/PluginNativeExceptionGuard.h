#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Swift cannot `@catch` Objective-C exceptions. Arbitrary selector invocation,
/// KVC and instantiation driven by plugins go through this guard so a thrown
/// NSException becomes a returned error instead of tearing down the app.
@interface PluginNativeExceptionGuard : NSObject
+ (nullable id)catching:(id _Nonnull (^ _Nonnull)(void))block
                  error:(NSString *_Nullable *_Nullable)error;

/// Invokes an arbitrary Objective-C instance or class selector on `target`
/// using `NSInvocation`, marshalling primitives, structs (`NSValue`), `SEL`
/// strings, objects, and `NSNull` (`nil`) according to the method's runtime
/// `NSMethodSignature`. Any thrown `NSException` is caught and returned via
/// `error`.
+ (nullable id)invokeTarget:(id)target
                   selector:(SEL)selector
                  arguments:(NSArray *)arguments
             hasReturnValue:(BOOL *_Nullable)hasReturnValue
                      error:(NSString *_Nullable *_Nullable)error;

/// Resolves a `UIDeferredMenuElement` if it exposes `elementProvider`, invoking
/// `completion` with its materialized children (or `nil` if unavailable).
+ (BOOL)fulfillDeferredMenuElement:(UIMenuElement *)element
                        completion:(void (^)(NSArray<UIMenuElement *> *_Nullable elements))completion;
@end

NS_ASSUME_NONNULL_END