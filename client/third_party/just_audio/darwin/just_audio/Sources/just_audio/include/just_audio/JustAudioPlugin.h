#import <AVFoundation/AVFoundation.h>
#if TARGET_OS_OSX
#import <FlutterMacOS/FlutterMacOS.h>
#else
#import <Flutter/Flutter.h>
#endif

@interface JustAudioPlugin : NSObject<FlutterPlugin>
#if TARGET_OS_OSX
// Native-only, on Main with the registered player owner. Not a method-channel API.
- (BOOL)soundqConsumeRetiredOutputForToken:(NSString * _Nonnull)token owner:(uint64_t)owner
    NS_SWIFT_NAME(consumeRetiredOutput(token:owner:));
- (void)soundqReleaseRetiredOutputForToken:(NSString * _Nonnull)token owner:(uint64_t)owner
    NS_SWIFT_NAME(releaseRetiredOutput(token:owner:));
#endif
@end
