import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart' show CatalogAudio;
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/audio/song_row_presentation.dart';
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
  testWidgets('hard resync targets the live offset after a held mute ACK',
      (tester) async {
    final f = _Fixture(tester,
        clock: _HeldSeekDeliveryClock(tester.binding.clock.now));
    final mute = _ResyncGate();
    try {
      await f.run(f.playback.playQueue([_track(1)]));
      final voice = f.activeVoice;
      final cue = f.engine.pool.activeVoices.keys.single;
      final plays = voice.playCalls;
      voice.nextMute = mute;
      voice.offsetMs = 650;
      await tester.pump(_checkInterval);
      expect(mute.entered, isTrue);
      expect(mute.returned, isFalse);
      expect(voice.resyncs, isEmpty);
      final detectedPosition = f.clock.positionMs;
      await tester.pump(const Duration(milliseconds: 700));
      final livePosition = f.clock.positionMs;
      expect(livePosition, detectedPosition + 700);
      mute.open();
      await tester.pump();
      expect(mute.returned, isTrue);
      expect(voice.resyncs, [livePosition]);
      expect(f.engine.pool.hasStartedCue(cue), isTrue);
      expect(voice.playCalls, plays);
      expect(voice.loads, hasLength(1));
      await tester.pump(_checkInterval);
      expect(voice.resyncs, [livePosition], reason: 'cooldown still applies');
    } finally {
      mute.open();
      await f.dispose();
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  for (final readyBeforeAck in [true, false]) {
    testWidgets(
        'solo hard resync preserves the started row and moving clock '
        '(Ready ${readyBeforeAck ? 'before' : 'after'} ACK)', (tester) async {
      final f = _Fixture(tester);
      try {
        await f.run(f.playback.playQueue([_track(1)]));
        final voice = f.activeVoice;
        final cue = f.engine.pool.activeVoices.keys.single;
        expect(f.row('1'), SongRowPresentation.playing);
        expect(voice.playCalls, 1);

        final resync = await f.beginHardResync(voice);
        final generation = f.engine.pool.generation;
        await f.run(f.engine.pool.syncAt(f.clock.positionMs));
        expect(f.engine.pool.generation, greaterThan(generation),
            reason: 'ordinary tick reconciliation keeps the same assignment');
        expect(f.engine.pool.activeVoices[cue], same(voice));
        voice.processing(VoiceEventKind.buffering);
        await tester.pump();
        expect(f.clock.isBufferingHeld, isTrue);
        expect(f.row('1'), SongRowPresentation.selected);
        expect(voice.isPlaying, isTrue,
            reason: 'the backend still has the original Play intent');

        if (readyBeforeAck) {
          voice.processing(VoiceEventKind.ready);
          await tester.pump();
          expect(f.row('1'), SongRowPresentation.selected,
              reason: 'processing Ready cannot acknowledge the held seek');
          expect(f.clock.isBufferingHeld, isTrue);
        }
        await f.finishHardResync(resync);
        if (!readyBeforeAck) {
          expect(f.row('1'), SongRowPresentation.selected);
          expect(f.clock.isBufferingHeld, isTrue,
              reason: 'the seek ACK is not processing Ready');
          voice.processing(VoiceEventKind.ready);
          await tester.pump();
        }
        final cursor = f.clock.positionMs;
        await f.tick(const Duration(milliseconds: 600));
        expect(f.clock.positionMs, cursor + 600,
            reason: 'the original start still authorizes real clock progress');
        expect(f.clock.isBufferingHeld, isFalse);
        expect(f.row('1'), SongRowPresentation.playing);
        expect(f.engine.pool.activeVoices[cue], same(voice));
        expect(voice.loads, hasLength(1));
        expect(voice.playCalls, 1);
        expect(voice.resyncs, hasLength(1));
      } finally {
        await f.dispose();
      }
    });
  }

  for (final offset in [0, 250]) {
    testWidgets(
        'final hard-resync gain cannot acknowledge a newer '
        'clock seek before its event (offset=$offset)', (tester) async {
      final clock = _HeldSeekDeliveryClock(tester.binding.clock.now);
      final f = _Fixture(tester, clock: clock);
      final gain = _ResyncGate();
      try {
        await f.run(f.playback.playQueue([_track(1)]));
        final voice = f.activeVoice;
        final cue = f.engine.pool.activeVoices.keys.single;
        expect(f.engine.pool.hasStartedCue(cue), isTrue);
        final resync = await f.beginHardResync(voice);
        voice.nextPositiveGain = gain;
        await f.finishHardResync(resync);
        expect(gain.entered, isTrue, reason: 'restoring gain actually entered');
        expect(gain.returned, isFalse);
        expect(f.engine.pool.hasStartedCue(cue), isFalse);
        final generation = f.engine.pool.generation;
        final cursor = clock.positionMs + offset;
        clock.holdDelivery = true;
        final Future<void> seek;
        if (offset == 0) {
          seek = clock.seek(cursor);
        } else {
          clock.beginScrub();
          seek = clock.endScrub(cursor);
        }
        expect(clock.positionMs, cursor);
        expect(clock.isScrubbing, isFalse);
        expect(clock.isPlaying, isTrue);
        await f.run(seek);
        expect(clock.withheldCursor, cursor);
        expect(f.engine.pool.generation, generation);
        gain.open();
        await tester.pump();
        expect(gain.returned, isTrue);
        expect(f.engine.pool.generation, generation,
            reason: 'the newer seek has not reached the pool stream');
        expect(f.engine.pool.hasStartedCue(cue), isFalse,
            reason: 'old gain receipt must not stamp a start past clock seek');
        expect(voice.playCalls, 1);

        clock.delivery.complete();
        await tester.pump();
        expect(voice.seeks.last, cursor);
        expect(f.engine.pool.hasStartedCue(cue), isTrue);
        expect(voice.playCalls, 2);
        expect(voice.loads, hasLength(1));
        expect(voice.speeds.every((rate) => rate == 1), isTrue);
      } finally {
        gain.open();
        if (!clock.delivery.isCompleted) clock.delivery.complete();
        await f.dispose();
      }
    });
  }

  testWidgets('old hard resync cannot replace a new start on the same Voice',
      (tester) async {
    final f = _Fixture(tester);
    try {
      await f.run(f.playback.playQueue([_track(1)]));
      final voice = f.activeVoice;
      final cue = f.engine.pool.activeVoices.keys.single;
      final resync = await f.beginHardResync(voice);
      // This force-seek advances the Voice traversal, not the clock's seek revision.
      final target = f.clock.positionMs;
      await f.run(f.engine.pool.syncAt(target, forceSeek: true));
      expect(f.engine.pool.activeVoices[cue], same(voice));
      expect(voice.loads, hasLength(1));
      expect(voice.seeks.last, target);
      expect(voice.playCalls, 2);
      expect(f.row('1'), SongRowPresentation.playing);
      final gains = voice.gains.length;
      await f.finishHardResync(resync);
      expect(voice.gains.length, gains,
          reason: 'the newer seek owns gain, not the old resync');
      final cursor = f.clock.positionMs;
      await f.tick(const Duration(milliseconds: 600));
      expect(f.clock.positionMs, cursor + 600);
      expect(f.row('1'), SongRowPresentation.playing);
      expect(voice.currentLocalPositionMs, target);
      expect(voice.playCalls, 2);
    } finally {
      await f.dispose();
    }
  });

  for (final resume in [false, true]) {
    testWidgets(
        'held hard resync respects Pause '
        '(${resume ? 'with' : 'without'} a new Play)', (tester) async {
      final f = _Fixture(tester);
      try {
        await f.run(f.playback.playQueue([_track(1)]));
        final voice = f.activeVoice;
        final resync = await f.beginHardResync(voice);
        await f.run(f.playback.pause());
        expect(voice.isPlaying, isFalse);
        expect(f.row('1'), SongRowPresentation.paused);
        if (resume) await f.run(f.playback.play());
        final gains = voice.gains.length;
        await f.finishHardResync(resync);
        expect(voice.gains.length, gains);
        final cursor = f.clock.positionMs;
        await f.tick(const Duration(milliseconds: 600));
        expect(f.clock.positionMs, cursor + (resume ? 600 : 0));
        expect(f.row('1'),
            resume ? SongRowPresentation.playing : SongRowPresentation.paused);
        expect(voice.playCalls, resume ? 2 : 1);
      } finally {
        await f.dispose();
      }
    });
  }

  testWidgets('clock scrub revokes hard resync before the next seek enters',
      (tester) async {
    final f = _Fixture(tester);
    try {
      await f.run(f.playback.playQueue([_track(1)]));
      final voice = f.activeVoice;
      final cue = f.engine.pool.activeVoices.keys.single;
      final resync = await f.beginHardResync(voice);
      final seeks = voice.seeks.length;
      f.engine.beginScrub();
      f.engine.updateScrub(12000);
      await tester.pump();
      expect(f.clock.isScrubbing, isTrue);
      expect(voice.seeks.length, seeks);
      await f.finishHardResync(resync);
      expect(f.engine.pool.hasStartedCue(cue), isFalse);
      expect(voice.playCalls, 1);

      await f.run(f.engine.endScrub(12000));
      await tester.pump();
      expect(voice.seeks.last, 12000);
      expect(voice.playCalls, 2);
      expect(f.engine.pool.hasStartedCue(cue), isTrue);
      final cursor = f.clock.positionMs;
      await f.tick(const Duration(milliseconds: 600));
      expect(f.clock.positionMs, cursor + 600);
      expect(f.row('1'), SongRowPresentation.playing);
    } finally {
      await f.dispose();
    }
  });

  testWidgets('hard resync cannot claim the replacement queue Voice',
      (tester) async {
    final f = _Fixture(tester);
    try {
      await f.run(f.playback.playQueue([_track(1)]));
      final old = f.activeVoice;
      final resync = await f.beginHardResync(old);
      await f.run(f.playback.playQueue([_track(2)]));
      final replacement = f.activeVoice;
      final replacementCue = f.engine.pool.activeVoices.keys.single;
      final oldGains = old.gains.length;
      final replacementGains = replacement.gains.length;
      final replacementPlays = replacement.playCalls;
      await f.finishHardResync(resync);
      expect(old.gains.length, oldGains);
      expect(replacement.gains.length, replacementGains);
      expect(replacement.playCalls, replacementPlays);
      expect(replacement.loads.last.path, '/2.wav');
      expect(f.engine.pool.activeVoices[replacementCue], same(replacement));
      expect(f.row('2'), SongRowPresentation.playing);
      final cursor = f.clock.positionMs;
      await f.tick(const Duration(milliseconds: 600));
      expect(f.clock.positionMs, cursor + 600);
    } finally {
      await f.dispose();
    }
  });

  testWidgets('hard resync cannot borrow Ready from an unstarted Voice',
      (tester) async {
    final playGate = Completer<void>();
    final f = _Fixture(tester, playGate: playGate);
    try {
      await f.run(f.playback.playQueue([_track(1)]));
      final voice = f.activeVoice;
      expect(voice.playCalls, 1);
      expect(voice.isReady, isTrue);
      expect(voice.isPlaying, isFalse);
      final cursor = f.clock.positionMs;
      voice.offsetMs = 650;
      await f.tick(_checkInterval);
      expect(f.clock.positionMs, cursor);
      expect(f.row('1'), SongRowPresentation.selected);
      expect(voice.resyncs, isEmpty);
      voice.offsetMs = 0;
      playGate.complete();
      await tester.pump();
      await f.tick(const Duration(milliseconds: 600));
      expect(f.clock.positionMs, cursor + 600);
      expect(f.row('1'), SongRowPresentation.playing);
      expect(voice.playCalls, 1);
    } finally {
      if (!playGate.isCompleted) playGate.complete();
      await f.dispose();
    }
  });

  testWidgets('EOF during held hard resync cannot restore start or gain',
      (tester) async {
    final f = _Fixture(tester);
    try {
      await f.run(f.playback.playQueue([_track(1)]));
      final voice = f.activeVoice;
      final cue = f.engine.pool.activeVoices.keys.single;
      final resync = await f.beginHardResync(voice);
      // JustAudioVoice retains its previous isReady / Play intent at EOF.
      voice.processing(VoiceEventKind.completed);
      await tester.pump();
      expect(f.engine.pool.hasStartedCue(cue), isFalse);
      final gains = voice.gains.length;
      await f.finishHardResync(resync);
      expect(voice.gains.length, gains);
      expect(f.engine.pool.hasStartedCue(cue), isFalse);
      expect(f.row('1'), isNot(SongRowPresentation.playing));
      expect(voice.playCalls, 1);
    } finally {
      await f.dispose();
    }
  });

  testWidgets('healthy overlap advances while the other hard resync is held',
      (tester) async {
    final f = _Fixture(tester);
    try {
      await f.run(f.playback.applyAudioDefaults(
        const AudioPlaybackDefaults(defaultCrossfadeMs: 10000),
      ));
      await f.run(f.playback.playQueue([_track(1), _track(2)]));
      await f.run(f.playback.seek(const Duration(seconds: 52)));
      final assigned = f.engine.pool.activeVoices.entries.toList();
      expect(assigned, hasLength(2));
      final corrected = assigned.first.value as _DriftVoice;
      final peer = assigned.last.value as _DriftVoice;
      final plays = (corrected.playCalls, peer.playCalls);
      final resync = await f.beginHardResync(corrected);
      corrected.processing(VoiceEventKind.buffering);
      await tester.pump();
      final cursor = f.clock.positionMs;
      await f.tick(const Duration(milliseconds: 600));
      expect(f.clock.positionMs, cursor + 600);
      expect(f.engine.pool.hasStartedCue(assigned.last.key), isTrue);
      expect(f.engine.pool.hasStartedCue(assigned.first.key), isFalse);
      await f.finishHardResync(resync);
      corrected.processing(VoiceEventKind.ready);
      await tester.pump();
      expect(f.engine.pool.hasStartedCue(assigned.first.key), isTrue);
      expect((corrected.playCalls, peer.playCalls), plays);
      expect(corrected.resyncs, hasLength(1));
      expect(peer.resyncs, isEmpty);
    } finally {
      await f.dispose();
    }
  });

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
      {bool avPlayerVoice = true,
      DefaultTimelineClock? clock,
      QueuePersistenceStore? persistence,
      Completer<void>? playGate}) {
    this.clock = clock ??
        DefaultTimelineClock(
          now: tester.binding.clock.now,
          uiTickInterval: const Duration(hours: 1),
        );
    Voice createVoice() =>
        (avPlayerVoice ? _AvPlayerVoice() : _DriftVoice())..playGate = playGate;
    engine = clock == null
        ? _TrackingEngine(clock: this.clock, voiceFactory: createVoice)
        : PlaybackEngine(
            clock: this.clock,
            voicePool: VoicePool(
                clock: this.clock,
                voiceFactory: createVoice,
                // Keep the periodic level refresh from preempting the exact
                // restoring gain under test while Voice.resync is held.
                gainUpdateInterval: const Duration(hours: 1)),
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
  late final PlaybackEngine engine;
  late final PlaybackState playback;
  final corrections = <DriftCorrectionEvent>[];
  final _resyncGates = <_ResyncGate>[];

  SongRowPresentation row(String trackId) =>
      songRowPresentationFor(playback.snapshot, trackId: trackId);

  Future<void> tick(Duration elapsed) async {
    await tester.pump(elapsed);
    clock.tickForTest();
    await tester.pump();
  }

  Future<_ResyncGate> beginHardResync(_DriftVoice voice) async {
    final gate = _ResyncGate();
    _resyncGates.add(gate);
    voice.resyncGate = gate;
    voice.offsetMs = 650;
    await tester.pump(_checkInterval);
    expect(gate.entered, isTrue, reason: 'actual Voice.resync must enter');
    expect(gate.returned, isFalse);
    expect(voice.resyncs, [
      clock.positionMs -
          engine.pool.activeClips.entries
              .singleWhere(
                (e) => identical(engine.pool.activeVoices[e.key], voice),
              )
              .value
              .timelineStartMs
    ]);
    voice.offsetMs = 0;
    return gate;
  }

  Future<void> finishHardResync(_ResyncGate gate) async {
    gate.open();
    await tester.pump();
    expect(gate.returned, isTrue, reason: 'actual Voice.resync must return');
  }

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
    for (final gate in _resyncGates) {
      gate.open();
    }
    await tester.pump();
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

class _HeldSeekDeliveryClock extends DefaultTimelineClock {
  _HeldSeekDeliveryClock(DateTime Function() now)
      : super(now: now, uiTickInterval: const Duration(hours: 1));

  final delivery = Completer<void>();
  bool holdDelivery = false;
  int? withheldCursor;

  @override
  late final Stream<int> scrubCommittedStream =
      super.scrubCommittedStream.asyncMap((cursor) async {
    if (holdDelivery) {
      withheldCursor = cursor;
      await delivery.future;
    }
    return cursor;
  });
}

class _ResyncGate {
  final release = Completer<void>();
  bool entered = false;
  bool returned = false;

  void open() {
    if (!release.isCompleted) release.complete();
  }
}

class _DriftVoice extends FakeVoice {
  _DriftVoice() : super('fixture-voice');

  int offsetMs = 0;
  int driftReads = 0;
  final resyncs = <int>[];
  final gains = <double>[];
  final _processing = StreamController<VoiceEvent>.broadcast();
  _ResyncGate? resyncGate;
  _ResyncGate? nextPositiveGain;
  _ResyncGate? nextMute;
  Completer<void>? playGate;
  int playCalls = 0;
  bool _buffering = false;

  @override
  bool get isReady => super.isReady && !_buffering;

  @override
  Stream<VoiceEvent> get events => _processing.stream;

  void processing(VoiceEventKind kind) {
    if (kind == VoiceEventKind.buffering || kind == VoiceEventKind.ready) {
      _buffering = kind == VoiceEventKind.buffering;
    }
    _processing.add(VoiceEvent(kind));
  }

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
    processing(VoiceEventKind.ready);
  }

  @override
  Future<void> play() async {
    playCalls++;
    final gate = playGate;
    playGate = null;
    if (gate != null) await gate.future;
    await super.play();
  }

  @override
  Future<void> setVolume(double gain) async {
    gains.add(gain);
    final gate = gain > 0 ? nextPositiveGain : nextMute;
    if (gain > 0) {
      nextPositiveGain = null;
    } else {
      nextMute = null;
    }
    if (gate == null) return;
    gate.entered = true;
    await gate.release.future;
    gate.returned = true;
  }

  @override
  int? driftMs(int expectedLocalPositionMs) {
    driftReads++;
    return offsetMs;
  }

  @override
  Future<void> resync(int expectedLocalPositionMs) async {
    resyncs.add(expectedLocalPositionMs);
    final gate = resyncGate;
    resyncGate = null;
    await super.resync(expectedLocalPositionMs);
    if (gate != null) {
      gate.entered = true;
      await gate.release.future;
      gate.returned = true;
    }
  }

  @override
  Future<void> dispose() async {
    await _processing.close();
    await super.dispose();
  }
}

class _AvPlayerVoice extends _DriftVoice implements JustAudioVoice {
  @override
  Future<void> loadCatalog(CatalogAudio audio,
          {required int initialLocalPositionMs}) =>
      throw UnsupportedError('Not a catalog playback fixture');

  @override
  bool? get observedPlaybackStart => null;

  @override
  void resetPlaybackStartObservation({bool resample = false}) {}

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
