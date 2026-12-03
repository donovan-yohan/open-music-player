#import "./include/just_audio/JustAudioPlugin.h"
#import "./include/just_audio/AudioPlayer.h"
#import <AVFoundation/AVFoundation.h>
#include <TargetConditionals.h>

@implementation JustAudioPlugin {
    NSObject<FlutterPluginRegistrar>* _registrar;
    NSMutableDictionary<NSString *, AudioPlayer *> *_players;
#if TARGET_OS_OSX
    NSHashTable<AudioPlayer *> *_retiredOwners;
    NSHashTable<AVQueuePlayer *> *_retiredOutputs;
    NSString *_signedQueueToken;
    uint64_t _signedQueueOwner;
#endif
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
    FlutterMethodChannel* channel = [FlutterMethodChannel
        methodChannelWithName:@"com.ryanheise.just_audio.methods"
              binaryMessenger:[registrar messenger]];
    JustAudioPlugin* instance = [[JustAudioPlugin alloc] initWithRegistrar:registrar];
    [registrar addMethodCallDelegate:instance channel:channel];
#if TARGET_OS_OSX
    [registrar publish:instance];
#endif
}

- (instancetype)initWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
    self = [super init];
    NSAssert(self, @"super init cannot be nil");
    _registrar = registrar;
    _players = [[NSMutableDictionary alloc] init];
#if TARGET_OS_OSX
    NSPointerFunctionsOptions weakIdentity = NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality;
    _retiredOwners = [NSHashTable hashTableWithOptions:weakIdentity];
    _retiredOutputs = [NSHashTable hashTableWithOptions:weakIdentity];
#endif
    return self;
}

#if TARGET_OS_OSX
- (BOOL)soundqConsumeRetiredOutputForToken:(NSString *)token owner:(uint64_t)owner {
    // Registry, admission, and consume are serialized with the actual native
    // plugin entrypoints. No Dart assertion or paused state can issue a seal.
    if (!NSThread.isMainThread || token.length == 0 || owner == 0 || _signedQueueToken ||
        _players.count != 0 || _retiredOwners.allObjects.count != 0 || _retiredOutputs.allObjects.count != 0) {
        return NO;
    }
    _signedQueueToken = [token copy];
    _signedQueueOwner = owner;
    return YES;
}

- (void)soundqReleaseRetiredOutputForToken:(NSString *)token owner:(uint64_t)owner {
    if (!NSThread.isMainThread || _signedQueueOwner != owner || ![_signedQueueToken isEqualToString:token]) return;
    _signedQueueToken = nil;
    _signedQueueOwner = 0;
}
#endif

- (void)disposePlayer:(AudioPlayer *)player {
#if TARGET_OS_OSX
    if (player) {
        // Stop unregisters synchronously, but an entered AVFoundation seek
        // completion retains its AudioPlayer and may outlive the Stop reply.
        // Watch both exact lifetimes without extending either one ourselves.
        [_retiredOwners addObject:player];
        AVQueuePlayer *output = player.player;
        if (output) [_retiredOutputs addObject:output];
    }
#endif
    [player dispose:NO];
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
    //NSLog(@"plugin method: %@", call.method);
    if ([@"init" isEqualToString:call.method]) {
#if TARGET_OS_OSX
        if (_signedQueueToken) {
            result([FlutterError errorWithCode:@"output_owned" message:nil details:nil]);
            return;
        }
#endif
        NSDictionary *request = (NSDictionary *)call.arguments;
        NSString *playerId = (NSString *)request[@"id"];
        NSDictionary *loadConfiguration = (NSDictionary *)request[@"audioLoadConfiguration"];
        BOOL useLazyPreparation = [((NSNumber *)request[@"useLazyPreparation"]) boolValue];
        if ([_players objectForKey:playerId] != nil) {
            FlutterError *flutterError = [FlutterError errorWithCode:@"error" message:@"Platform player already exists" details:nil];
            result(flutterError);
        } else {
            AudioPlayer* player = [[AudioPlayer alloc] initWithRegistrar:_registrar playerId:playerId loadConfiguration:loadConfiguration useLazyPreparation:useLazyPreparation];
            [_players setValue:player forKey:playerId];
            result(nil);
        }
    } else if ([@"disposePlayer" isEqualToString:call.method]) {
        NSDictionary *request = (NSDictionary *)call.arguments;
        NSString *playerId = request[@"id"];
        [self disposePlayer:_players[playerId]];
        [_players setValue:nil forKey:playerId];
        result(@{});
    } else if ([@"disposeAllPlayers" isEqualToString:call.method]) {
        for (NSString *playerId in _players) {
            [self disposePlayer:_players[playerId]];
        }
        [_players removeAllObjects];
        result(@{});
    } else {
        result(FlutterMethodNotImplemented);
    }
}

- (void)dealloc {
    for (NSString *playerId in _players) {
        [_players[playerId] dispose:YES];
    }
    [_players removeAllObjects];
}

@end
