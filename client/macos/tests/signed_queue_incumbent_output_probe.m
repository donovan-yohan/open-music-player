// No AppKit window, Flutter engine, AVPlayer, AudioUnit, or device is created.
// Use the real just_audio method handlers and hold the actual same-item seek
// completion at its AVFoundation boundary. A vended fake Runner image is separate.
#import <FlutterMacOS/FlutterMacOS.h>
#import <just_audio/AudioPlayer.h>
#import <just_audio/JustAudioPlugin.h>

@interface AudioPlayer (FixtureChannel)
- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result;
@end

@interface FixtureRegistrar : NSObject <FlutterPluginRegistrar, FlutterBinaryMessenger>
@property(nonatomic, strong) NSObject *published;
@property(nonatomic, strong) NSObject<FlutterPlugin> *plugin;
@end

@implementation FixtureRegistrar
- (id<FlutterBinaryMessenger>)messenger { return self; }
- (id<FlutterTextureRegistry>)textures { abort(); }
- (NSView *)view { return nil; }
- (NSViewController *)viewController { return nil; }
- (void)addApplicationDelegate:(NSObject<FlutterAppLifecycleDelegate> *)delegate { abort(); }
- (void)registerViewFactory:(NSObject<FlutterPlatformViewFactory> *)factory withId:(NSString *)factoryId { abort(); }
- (void)publish:(NSObject *)value { self.published = value; }
- (void)addMethodCallDelegate:(NSObject<FlutterPlugin> *)delegate channel:(FlutterMethodChannel *)channel {
    self.plugin = delegate;
}
- (FlutterBinaryMessengerConnection)setMessageHandlerOnChannel:(NSString *)channel binaryMessageHandler:(FlutterBinaryMessageHandler)handler { return 0; }
- (void)cleanUpConnection:(FlutterBinaryMessengerConnection)connection {}
- (void)sendOnChannel:(NSString *)channel message:(NSData *)message {}
- (void)sendOnChannel:(NSString *)channel message:(NSData *)message binaryReply:(FlutterBinaryReply)reply { if (reply) reply(nil); }
- (NSString *)lookupKeyForAsset:(NSString *)asset { return asset; }
- (NSString *)lookupKeyForAsset:(NSString *)asset fromPackage:(NSString *)package { return asset; }
@end

static int Detached, Disposed, SeekEntered, SeekAcknowledged, Restarts;

@interface FixtureOutput : NSObject
@property(nonatomic) float rate;
@end
@implementation FixtureOutput
- (void)pause {}
- (id)currentItem { return nil; }
- (void)removeObserver:(NSObject *)observer forKeyPath:(NSString *)keyPath {}
- (void)removeAllItems { ++Detached; }
- (void)setRate:(float)rate { ++Restarts; }
- (float)rate { return 0; }
- (void)dealloc { ++Disposed; }
@end

@interface FixtureSource : NSObject
@property(nonatomic, copy) void (^pending)(BOOL);
@end
@implementation FixtureSource
- (CMTime)position { return kCMTimeZero; }
- (CMTime)duration { return CMTimeMake(4096, 48000); }
- (CMTime)bufferedPosition { return self.duration; }
- (id)playerItem { return nil; }
- (id)playerItem2 { return nil; }
- (void)seek:(CMTime)position completionHandler:(void (^)(BOOL))completion {
    ++SeekEntered;
    self.pending = completion;
}
@end

static FixtureRegistrar *Registrar;
static FixtureSource *Source;
static FixtureOutput *HeldOutput;
static NSString *const PlayerId = @"fixture-incumbent";
static void Check(BOOL ok, const char *reason) {
    if (!ok) { fprintf(stderr, "FAIL %s\n", reason); exit(1); }
}
static id Call(NSString *method) {
    __block id reply;
    __block BOOL returned;
    [Registrar.plugin handleMethodCall:[FlutterMethodCall methodCallWithMethodName:method arguments:@{@"id": PlayerId}]
                                result:^(id value) { reply = value; returned = YES; }];
    Check(returned, "real plugin method returned");
    return reply;
}

NSObject *SQRFixtureInstall(void) {
    Registrar = [FixtureRegistrar new];
    [JustAudioPlugin registerWithRegistrar:Registrar];
    Check(Registrar.plugin != nil, "plugin delegate installed");
    Check(Registrar.published == Registrar.plugin, "published incumbent is the registered delegate");
    return Registrar.published;
}

void SQRFixtureEnterSeek(void) {
    @autoreleasepool {
        Check(Call(@"init") == nil, "legacy init accepted");
        AudioPlayer *owner = [Registrar.plugin valueForKey:@"players"][PlayerId];
        Check(owner != nil, "exact native owner installed");
        Source = [FixtureSource new];
        HeldOutput = [FixtureOutput new];
        [owner setValue:HeldOutput forKey:@"player"];
        [owner setValue:@[Source] forKey:@"indexedAudioSources"];
        [owner setValue:@(psReady) forKey:@"processingState"];
        [owner setValue:@YES forKey:@"playing"];
        [owner handleMethodCall:[FlutterMethodCall methodCallWithMethodName:@"seek"
                                   arguments:@{@"position": @1000, @"index": NSNull.null}]
                         result:^(id response) { ++SeekAcknowledged; }];
        Check(SeekEntered == 1 && SeekAcknowledged == 0 && Source.pending != nil,
              "fallback seek entered and its exact callback is held");
        [owner handleMethodCall:[FlutterMethodCall methodCallWithMethodName:@"pause" arguments:@{}] result:^(id value) {}];
        Check([Call(@"disposePlayer") isKindOfClass:NSDictionary.class], "ordinary native Stop acknowledged");
        Check([Registrar.plugin valueForKey:@"players"][PlayerId] == nil && SeekAcknowledged == 0,
              "Stop removed the registry entry, not the entered seek");
    }
}
void SQRFixtureDropOutput(void) {
    int acknowledged = SeekAcknowledged;
    Check(Detached == 1 && Disposed == 0, "Stop detached the exact AVQueuePlayer items before release");
    HeldOutput = nil;
    Check(Disposed == 1 && SeekAcknowledged == acknowledged, "backing player release is independent of seek ACK");
}
void SQRFixtureFinishSeek(void) {
    @autoreleasepool {
        void (^callback)(BOOL) = Source.pending;
        Source.pending = nil;
        callback(YES);
        Source = nil;
    }
    Check(SeekAcknowledged == 1 && Restarts == 0, "retired seek settled once without restarting output");
}
BOOL SQRFixtureLegacyInit(void) { return Call(@"init") == nil; }
void SQRFixtureLegacyStop(void) { Check([Call(@"disposePlayer") isKindOfClass:NSDictionary.class], "fresh ordinary Stop"); }
uint64_t SQRFixtureSealedOwner(void) { return [[Registrar.plugin valueForKey:@"signedQueueOwner"] unsignedLongLongValue]; }
