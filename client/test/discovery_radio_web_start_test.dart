@TestOn('browser')
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:just_audio_web/just_audio_web.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/engine_audio_source_resolver.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/models/settings_model.dart';

import 'support/catalog_fixture.dart';

class _Plugin extends JustAudioPlugin {
  _Plugin(this.held, this.bound);
  final bool held, bound;
  final started = Completer<_Endpoint>();
  final release = Completer<void>();
  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final endpoint = _Endpoint(request.id, this);
    if (bound) players[request.id] = endpoint;
    return endpoint;
  }
}

class _Endpoint extends Html5AudioPlayer {
  _Endpoint(String id, this.plugin) : super(id: id);
  final _Plugin plugin;
  // Headless Chrome normally disallows autoplay. With autoplay explicitly
  // enabled the same test reads the real decoder instead of driving it.
  static const realPlayback =
      bool.fromEnvironment('SOUNDQ_TEST_CHROME_AUTOPLAY');
  var progress = Duration.zero;
  @override
  Duration getCurrentPosition() => super.getCurrentPosition() + progress;

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    if (!plugin.started.isCompleted) plugin.started.complete(this);
    if (!plugin.held && realPlayback) return super.play(request);
    await plugin.release.future;
    return PlayResponse();
  }
}

class _Silence implements EngineAudioSourceResolver {
  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) async =>
      ResolvedAudioSource.local(
          Uri.dataFromBytes(silence(2500), mimeType: 'audio/mpeg'));
  @override
  Future<void> warm(String audioSourceRef,
      {required Set<String> protect}) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const session = MethodChannel('com.ryanheise.audio_session');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() => messenger.setMockMethodCallHandler(session, (_) async => null));
  tearDown(() => messenger.setMockMethodCallHandler(session, null));
  const limit = Duration(seconds: 4);
  for (final (held, bound) in [(true, true), (true, false), (false, true)]) {
    test(
        'Discovery requires a running web decoder after seek: Play held $held, bound $bound',
        () async {
      final prior = JustAudioPlatform.instance;
      final plugin = _Plugin(held, bound);
      JustAudioPlatform.instance = plugin;
      addTearDown(() => JustAudioPlatform.instance = prior);
      var now = DateTime.utc(2026);
      final clock = DefaultTimelineClock(
          now: () => now, uiTickInterval: const Duration(hours: 1));
      final engine = PlaybackEngine.withClock(
          clock: clock,
          resolver: _Silence(),
          voiceFactory: () => JustAudioVoice(
              debugId: 'web',
              player: AudioPlayer(
                  handleAudioSessionActivation: false,
                  handleInterruptions: false)));
      final wire = CatalogWire((o) => o.path == '/playback/urls'
          ? jsonReply({
              'urls': [
                {
                  'trackId': 8,
                  'url': 'https://fixture.invalid/8.mp3',
                  'expiresAt': '2099-01-01T00:00:00Z'
                }
              ]
            })
          : page([]));
      final p = PlaybackState(engine,
          signedAudioUrlService: SignedAudioUrlService(wire.api),
          accountIdProvider: () async => 'A')
        ..setDiscoveryRadioSource(CatalogApi(wire.api))
        ..setEndOfQueueMode(EndOfQueueMode.discoveryRadio);
      addTearDown(() async {
        plugin.release.complete();
        if (!bound && plugin.started.isCompleted) {
          final endpoint = await plugin.started.future;
          plugin.players[endpoint.id] = endpoint;
        }
        final closed = engine.playbackErrors.drain<void>();
        p.dispose();
        await closed.timeout(limit);
        await clock.dispose();
      });
      await p.playTrack({'id': 8, 'title': 'Owned 8', 'duration': 60}).timeout(
          limit);
      final endpoint = await plugin.started.future.timeout(limit);
      final cue = p.snapshot.currentCueId!;
      await p.seek(const Duration(seconds: 58)).timeout(limit);
      await pumpEventQueue();
      expect(endpoint.getCurrentPosition().inMilliseconds,
          greaterThanOrEqualTo(58000));
      final voice = engine.pool.activeVoices[cue]!;
      expect(voice.isReady, isTrue);
      expect(voice.isPlaying, isTrue);
      if (held) {
        // Drive the master to EOF independently of this voice's hold. A
        // healthy overlap peer can release it without starting this deck.
        expect(endpoint.getCurrentPosition().inMilliseconds, 58000);
        expect(clock.isBufferingHeld, bound);
        clock.releaseHold(syncVoices: false);
      } else {
        if (!_Endpoint.realPlayback) {
          endpoint.progress = const Duration(milliseconds: 50);
        }
        if (clock.isBufferingHeld) {
          await clock.isBufferingHeldStream
              .firstWhere((held) => !held)
              .timeout(limit);
        }
        expect(
            endpoint.getCurrentPosition().inMilliseconds, greaterThan(58000));
        expect(engine.hasStartedCue(cue), isTrue);
      }
      now = now.add(const Duration(seconds: 3));
      clock.tickForTest();
      expect(clock.positionMs, 60000);
      await pumpEventQueue();
      expect(wire.requests.map((o) => o.path),
          ['/playback/urls', if (!held) '/catalog/recommendations']);
      if (held) expect(engine.hasStartedCue(cue), isFalse);
    });
  }
}
