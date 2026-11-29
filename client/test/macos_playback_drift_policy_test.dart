import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/tempo_automation.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/models/mix_plan.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_voice.dart';

const _checkInterval = Duration(seconds: 2);
const _restoreInterval = Duration(milliseconds: 400);

void main() {
  testWidgets('ordinary macOS queue stays at 1x but still seeks',
      (tester) async {
    final fixture = _Fixture(tester);
    try {
      await fixture.run(fixture.playback.playQueue([_track(1), _track(2)]));
      expect(fixture.playback.isPlaying, isTrue);
      final voice = fixture.activeVoice;
      expect(voice.isPlaying, isTrue);
      expect(voice.speeds, [1.0]);
      expect(voice.pitches, [1.0]);
      final before = voice.seeks.length;

      voice.offsetMs = 200;
      await tester.pump(_checkInterval);
      await tester.pump(_restoreInterval);
      expect(voice.driftReads, 1);
      expect(voice.speeds, [1.0]);
      expect(voice.seeks.length, before);
      expect(voice.resyncs, isEmpty);
      expect(fixture.corrections, isEmpty);

      voice.offsetMs = 650;
      await tester.pump(_checkInterval);
      expect(voice.resyncs, [4000]);
      expect(fixture.corrections.map((event) => event.kind),
          [DriftCorrectionKind.hardSeek]);
      await tester.pump(_checkInterval);
      expect(voice.driftReads, 3);
      expect(voice.resyncs, [4000],
          reason: 'the hard-seek cooldown still holds');
      expect(voice.speeds, [1.0], reason: 'no rate fallback during cooldown');

      voice.offsetMs = 0;
      await fixture.run(fixture.playback.seek(const Duration(seconds: 12)));
      expect(voice.seeks.last, 12000);
      expect(fixture.playback.isPlaying, isTrue);
      expect(voice.speeds, [1.0]);
    } finally {
      await fixture.dispose();
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  for (final platform in [TargetPlatform.android, TargetPlatform.macOS]) {
    testWidgets('ordinary corrections stay enabled outside macOS AVPlayer',
        (tester) async {
      final fixture =
          _Fixture(tester, avPlayerVoice: platform == TargetPlatform.android);
      try {
        await fixture.run(fixture.playback.playQueue([_track(1), _track(2)]));
        await fixture.expectNudges([fixture.activeVoice]);
      } finally {
        await fixture.dispose();
      }
    }, variant: TargetPlatformVariant({platform}));
  }

  testWidgets('saved flat single-clip mix still corrects on macOS',
      (tester) async {
    final fixture = _Fixture(tester);
    try {
      final timestamp = DateTime.utc(2026);
      await fixture.run(fixture.playback.playMixPlan(
        [_track(1)],
        MixPlan(
          id: 'flat',
          schemaVersion: 1,
          name: 'Flat mix',
          clips: [
            MixPlanClip(
              clipId: 'clip-1',
              queueItemId: 'occurrence-1',
              trackId: '1',
              sourceStartMs: 0,
              sourceEndMs: 60000,
              timelineStartMs: 0,
              tempoPolicy: TempoPolicy.volumeOnly,
            ),
          ],
          summary: const MixPlanSummary(
              clipCount: 1, trackIds: ['1'], durationMs: 60000),
          version: 1,
          createdAt: timestamp,
          updatedAt: timestamp,
        ),
      ));
      await fixture.expectNudges([fixture.activeVoice]);
    } finally {
      await fixture.dispose();
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('explicit placement in a flat queue still corrects on macOS',
      (tester) async {
    final fixture = _Fixture(tester);
    try {
      await fixture.run(fixture.playback.playQueue([_track(1), _track(2)]));
      // Record explicit placement without changing the contiguous geometry.
      await fixture.run(fixture.playback.setQueueTimelineStartMs(
        1,
        60000,
        snapToDownbeat: false,
      ));
      expect(fixture.playback.timelineClipForQueueIndex(1)?.timelineStartMs,
          60000);
      await fixture.expectNudges([fixture.activeVoice]);
    } finally {
      await fixture.dispose();
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('queue crossfade still corrects before and during overlap',
      (tester) async {
    final fixture = _Fixture(tester);
    try {
      await fixture.run(fixture.playback.applyAudioDefaults(
        const AudioPlaybackDefaults(defaultCrossfadeMs: 10000),
      ));
      await fixture.run(fixture.playback.playQueue([_track(1), _track(2)]));
      await fixture.expectNudges([fixture.activeVoice]);

      await fixture.run(fixture.playback.seek(const Duration(seconds: 52)));
      final voices =
          fixture.engine.pool.activeVoices.values.cast<_DriftVoice>().toList();
      expect(voices.length, 2);
      await fixture.expectNudges(voices);
    } finally {
      await fixture.dispose();
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('requested queue rate and pitch still dispatch and correct',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final fixture = _Fixture(tester, persistence: _RatedQueueStore());
    try {
      await fixture.run(fixture.playback.restore());
      expect(fixture.playback.isPlaying, isFalse);
      await fixture.run(fixture.playback.play());
      final voice = fixture.activeVoice;
      expect(voice.speeds.last, 1.25);
      expect(voice.pitches.last, 1.25);
      final pitchCount = voice.pitches.length;
      await fixture.expectNudges([voice], baseRate: 1.25);
      expect(voice.pitches.skip(pitchCount), [1.23, 1.25]);
    } finally {
      await fixture.dispose();
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));
}

class _Fixture {
  _Fixture(this.tester,
      {bool avPlayerVoice = true, QueuePersistenceStore? persistence}) {
    clock = DefaultTimelineClock(
      now: tester.binding.clock.now,
      uiTickInterval: const Duration(hours: 1),
    );
    engine = _TrackingEngine(
      clock: clock,
      voiceFactory: avPlayerVoice ? _AvPlayerVoice.new : _DriftVoice.new,
    );
    playback = PlaybackState(engine,
        persistence: persistence,
        signedAudioUrlService:
            SignedAudioUrlService.withRequester((body) async => {
                  'urls': [
                    for (final id in body['trackIds'] as List)
                      {
                        'trackId': id,
                        'url': 'https://fixture.invalid/$id.wav',
                        'expiresAt': DateTime.utc(2040).toIso8601String(),
                      },
                  ],
                  'unavailable': <Map<String, dynamic>>[],
                }));
    engine.pool.driftCorrectionStream.listen(corrections.add);
  }

  final WidgetTester tester;
  late final DefaultTimelineClock clock;
  late final _TrackingEngine engine;
  late final PlaybackState playback;
  final corrections = <DriftCorrectionEvent>[];

  _DriftVoice get activeVoice =>
      engine.pool.activeVoices.values.single as _DriftVoice;

  Future<void> run(Future<void> command, {bool drainRealEvents = false}) async {
    var settled = false;
    AsyncError? failure;
    unawaited(command.then<void>((_) => settled = true,
        onError: (Object error, StackTrace stack) {
      failure = AsyncError(error, stack);
      settled = true;
    }));
    for (var i = 0; !settled && i < 10; i++) {
      await tester.pump(Duration.zero);
      if (!settled && drainRealEvents) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
    }
    expect(settled, isTrue,
        reason: 'command must settle without advancing time');
    if (failure case final error?) {
      Error.throwWithStackTrace(error.error, error.stackTrace);
    }
  }

  Future<void> expectNudges(List<_DriftVoice> voices,
      {double baseRate = 1}) async {
    final correctionCount = corrections.length;
    for (final voice in voices) {
      expect(voice.isPlaying, isTrue);
      voice.speeds.clear();
      voice.offsetMs = 200;
    }
    await tester.pump(_checkInterval);
    await tester.pump(_restoreInterval);
    for (final voice in voices) {
      expect(voice.speeds, [baseRate - 0.02, baseRate]);
      expect(voice.resyncs, isEmpty);
    }
    final emitted = corrections.skip(correctionCount).toList();
    expect(emitted.map((event) => event.kind),
        List.filled(voices.length, DriftCorrectionKind.speedNudge));
    expect(emitted.map((event) => event.clipId).toSet().length, voices.length);
  }

  Future<void> dispose() async {
    playback.dispose();
    // Stream cancellation can settle on the real event loop in a widget test.
    await run(engine.dispose(), drainRealEvents: true);
    await run(clock.dispose(), drainRealEvents: true);
  }
}

class _TrackingEngine extends PlaybackEngine {
  _TrackingEngine({required super.clock, required super.voiceFactory})
      : super.withClock();

  Future<void>? _disposal;

  @override
  Future<void> dispose() => _disposal ??= super.dispose();
}

class _RatedQueueStore extends QueuePersistenceStore {
  @override
  Future<QueueSnapshot> load() async => QueueSnapshot(
        tracks: [_track(1)],
        session: const MixSession(sessionId: 'restored-queue', clips: [
          MixSessionClip(
            clipId: 'clip-1',
            queueItemId: 'occurrence-1',
            trackId: '1',
            sourceDurationMs: 60000,
            sourceStartMs: 0,
            sourceEndMs: 60000,
            timelineStartMs: 0,
            playbackRate: 1.25,
            pitchMode: pitchModeFollowTempo,
            tempoPolicy: TempoPolicy.volumeOnly,
          ),
        ]),
      );

  @override
  Future<void> save(QueueSnapshot snapshot) async {}
}

class _DriftVoice extends FakeVoice {
  _DriftVoice() : super('fixture-voice');

  int offsetMs = 0;
  int driftReads = 0;
  final resyncs = <int>[];

  @override
  int? driftMs(int expectedLocalPositionMs) {
    driftReads++;
    return offsetMs;
  }

  @override
  Future<void> resync(int expectedLocalPositionMs) async {
    resyncs.add(expectedLocalPositionMs);
    await super.resync(expectedLocalPositionMs);
  }
}

class _AvPlayerVoice extends _DriftVoice implements JustAudioVoice {
  @override
  Future<Map<String, dynamic>> soundqNativeReadback(
          {required String capability}) =>
      throw UnsupportedError('Fixture only captures commands');
}

Map<String, dynamic> _track(int id) => {
      'id': id,
      'title': 'Track $id',
      'duration': 60,
      'audio_url': 'https://fixture.invalid/$id.wav',
    };
