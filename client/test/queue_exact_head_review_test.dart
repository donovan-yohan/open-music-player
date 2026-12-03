import 'dart:async';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/queue_timeline_controller.dart';
import 'package:open_music_player/core/engine/native_mix_renderer.dart';
import 'package:open_music_player/core/engine/native_mix_schedule.dart';
import 'package:open_music_player/core/engine/native_playback_backend.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';

import 'support/fake_voice.dart';

void main() {
  for (final (label, cursor, paused, expectedStart) in [
    ('elapsed', 8500, false, 10000),
    ('exactly at cursor', 7000, false, 10000),
    ('future', 6500, false, 7000),
    ('paused', 8500, true, 7000),
  ]) {
    test('4744027752 deferred default analysis: $label', () async {
      final h = _Harness();
      final c = h.controller;
      final items = [_item('1', 10), _item('2', 10), _item('3', 10)];
      await c.setQueue(items);
      await c.play();
      await c.seek(const Duration(milliseconds: 8500));
      await c.setDefaultCrossfadeMs(3000);
      expect(c.session.clips.map((clip) => clip.timelineStartMs),
          [0, 10000, 17000]);
      await c.seek(Duration(milliseconds: cursor));
      if (paused) await c.pause();
      final next = _item('2', 10, bpm: 120);
      final plays = h.clock.plays;
      await c.refreshQueueAnalysis(
          (_, captured, __) => captured.id == '2' ? next : null,
          guard: () => true);
      expect(c.queue[1], same(next));
      expect(c.session.clips[1].tempo.nativeBpm, 120);
      expect(h.engine.positionMs, cursor);
      expect(h.clock.plays, plays);
      expect(h.engine.isPlaying, !paused);
      expect(c.session.clips.map((clip) => clip.timelineStartMs),
          [0, expectedStart, expectedStart + 7000]);
      expect(h.engine.model.activeClipsAt(cursor).map((clip) => clip.trackId),
          paused ? ['1', '2'] : ['1']);
      if (label == 'elapsed') {
        // An unrelated authored edit does not heal B. Its deferral must still
        // be eligible on a later analysis receipt strictly before the target.
        await c.setTimelineStartMs(2, 17001, snapToDownbeat: false);
        expect(h.engine.model.activeClipsAt(cursor).map((clip) => clip.trackId),
            ['1']);
        expect(c.session.clips[1].timelineStartMs, 10000);
        await c.seek(const Duration(milliseconds: 6500));
        final newer = _item('2', 10, bpm: 121);
        await c.refreshQueueAnalysis(
            (_, captured, __) => identical(captured, next) ? newer : null,
            guard: () => true);
        expect(c.queue[1], same(newer));
        expect(c.session.clips.map((clip) => clip.timelineStartMs),
            [0, 7000, 17001]);
      }
    });
  }

  for (final playing in [true, false]) {
    test('4744027760 same raw cues change compiled rate: playing=$playing',
        () async {
      final h = _Harness();
      final c = h.controller;
      final a = _item('1', 30, bpm: 120, manualGrid: true);
      final b = _item('2', 30, bpm: 112, manualGrid: true);
      final refreshed = _item('2', 30, bpm: 120, manualGrid: true);
      await c.setDefaultCrossfadeMs(8000);
      await c.setQueue([a, b]);
      final before = h.engine.model.clips[1];
      // Authored at the existing runtime start: timing refresh cannot move it.
      await c.setTimelineStartMs(1, before.timelineStartMs,
          snapToDownbeat: false);
      await c.beginLocalScrub();
      await c.endTimelineScrub(before.timelineStartMs + 11200);
      await _drain();
      expect(c.currentIndex, 1);
      if (playing) await c.play();
      await _drain();
      final local = c.livePosition;
      final global = h.engine.positionMs;
      expect(local.inMilliseconds, 12000);
      expect(global - before.timelineStartMs, 11200);
      expect(before.playbackRateAt(global), closeTo(120 / 112, 1e-9));
      expect(h.engine.model.activeClipsAt(global).map((clip) => clip.trackId),
          ['2']);
      final clockPlays = h.clock.plays;
      final generation = c.queueSourceGeneration;
      final voice = h.voices.singleWhere(
          (voice) => voice.isLoaded && voice.loads.last.path == '/2.mp3');
      final voicePlays = voice.plays;
      final seeks = voice.seeks.length;
      await c.refreshQueueAnalysis(
          (_, captured, __) => captured.id == '2' ? refreshed : null,
          guard: () => true);
      await _drain();
      final after = h.engine.model.clips[1];
      expect(c.queue[1], same(refreshed));
      expect(after.placement, before.placement);
      expect(after.playbackRate, before.playbackRate);
      expect(after.rateAutomation, isNot(before.rateAutomation));
      expect(after.playbackRateAt(global), 1);
      expect(c.queueSourceGeneration, greaterThan(generation));
      expect(h.clock.plays, clockPlays);
      expect(h.engine.isPlaying, playing);
      if (!playing) expect(voice.plays, voicePlays);
      expect(c.livePosition, local,
          reason: 'replacement must keep the selected source coordinate');
      expect(h.engine.positionMs, before.timelineStartMs + 12000);
      final mappedSeeks = voice.seeks.skip(seeks).toList();
      expect(mappedSeeks, isNotEmpty);
      expect(mappedSeeks, everyElement(12000));
      expect(voice.speeds.last, 1);
    });
  }

  test('4744027760 prepared capture retires only on admitted schedule',
      () async {
    final backend = _PreparedCompilerBackend();
    final h = _Harness(prepared: backend);
    final c = h.controller;
    final initial = [
      _item('1', 30, bpm: 120, manualGrid: true),
      _item('2', 30, bpm: 141.18, manualGrid: true),
    ];
    final base = MixSession.fromQueue(
        sessionId: 'prepared-test', queue: initial, defaultCrossfadeMs: 8000);
    final session = base.withPlacementAt(
        1, base.clips[1].placement.withTimelineStartMs(22000));
    await h.engine.selectPreparedBackend();
    await c.setQueue(initial,
        initialIndex: 1,
        initialPosition: const Duration(seconds: 12),
        session: session);
    final firstCapture = c.capturePreparedPlayTarget()!;
    expect(firstCapture(), isTrue);

    final sameTiming = initial[1].copyWith(title: 'Updated name');
    await c.refreshQueueAnalysis(
        (_, captured, __) => captured.id == '2' ? sameTiming : null,
        guard: () => true);
    final accepted = h.engine.model;
    final acceptedCapture = c.capturePreparedPlayTarget()!;
    expect(firstCapture(), isFalse);
    expect(acceptedCapture(), isTrue);
    expect(c.queue[1], same(sameTiming));
    expect(backend.attempts.last.clips.last.rateAutomation.segments, isEmpty);
    final generation = c.queueSourceGeneration;

    final changed = _item('2', 30, bpm: 112, manualGrid: true);
    await expectLater(
      c.refreshQueueAnalysis(
          (_, captured, __) => captured.id == '2' ? changed : null,
          guard: () => true),
      throwsA(isA<UnsupportedError>().having((e) => e.message, 'message',
          'Native renderer supports constant rate 1 only')),
    );
    expect(backend.attempts, hasLength(3));
    expect(backend.attempts.last.clips.last.placement,
        accepted.clips.last.placement);
    expect(
        backend.attempts.last.clips.last.rateAutomation.segments, isNotEmpty);
    expect(h.engine.model, same(accepted));
    expect(c.queue[1], same(sameTiming));
    expect(c.queueSourceGeneration, generation);
    expect(acceptedCapture(), isTrue);
    expect(c.livePosition, const Duration(seconds: 12));
    expect(h.engine.positionMs, 34000);
    expect(h.engine.isPlaying, isFalse);
    expect(backend.plays, 0);
  });

  for (final (label, loop, terminal) in [
    ('terminal off', LoopMode.off, true),
    ('terminal Repeat One', LoopMode.one, true),
    ('terminal Repeat All', LoopMode.all, true),
    ('interior Repeat One', LoopMode.one, false),
  ]) {
    for (final scrub in [true, false]) {
      test('4744027771 held completion: $label, scrub=$scrub', () async {
        final h = _Harness();
        final c = h.controller;
        await c.setQueue([_item('1', 5), if (!terminal) _item('2', 5)]);
        await c.setLoopMode(loop);
        await c.play();
        final exhausted = <Object>[];
        final states = <ProcessingState>[];
        final exhaustionSub = c.queueExhaustedStream.listen(exhausted.add);
        final stateSub = c.playerStateStream
            .listen((value) => states.add(value.processingState));
        addTearDown(exhaustionSub.cancel);
        addTearDown(stateSub.cancel);
        final hold = h.clock.holdPause();
        addTearDown(hold.release);
        final heldCommand = c.pause();
        await hold.entered.future.timeout(const Duration(seconds: 2));
        final completion = terminal
            ? h.engine.completedStream.first
            : h.engine.clipCompletionStream.first.then((event) {
                expect(event.wasSkipped, isFalse);
                expect(event.trackId, '1');
              });
        h.advance(const Duration(seconds: 5));
        await completion.timeout(const Duration(seconds: 2));
        await _drain(); // controller observed the event; its command cannot run.
        expect(exhausted, isEmpty);
        expect(states, isNot(contains(ProcessingState.completed)));
        final plays = h.clock.plays;
        if (scrub) {
          await c.beginLocalScrub();
          expect(h.clock.isScrubbing, isTrue);
        }
        hold.release();
        await heldCommand;
        await c.setLoopMode(loop); // FIFO barrier behind completion.
        await _drain();
        if (scrub) {
          expect(h.clock.plays, plays,
              reason: 'stale repeat must not dispatch');
          expect(exhausted, isEmpty);
          expect(states, isNot(contains(ProcessingState.completed)));
          expect(h.engine.positionMs, 5000);
          await c.endLocalScrub(const Duration(seconds: 3));
          await c.play();
          await _drain();
          final genuine = terminal
              ? h.engine.completedStream.first
              : h.engine.clipCompletionStream.firstWhere((e) => !e.wasSkipped);
          h.advance(const Duration(seconds: 2));
          await genuine.timeout(const Duration(seconds: 2));
          await c.setLoopMode(loop);
          await _drain();
        }
        if (loop == LoopMode.off) {
          expect(exhausted, hasLength(1));
          expect(c.snapshot.processingState, ProcessingState.completed);
          expect(h.engine.isPlaying, isFalse);
        } else {
          expect(exhausted, isEmpty);
          expect(h.clock.plays, plays + (scrub ? 2 : 1));
          expect(h.engine.positionMs, 0);
          expect(h.engine.isPlaying, isTrue);
        }
      });
    }
  }
  for (final (label, loop, terminal, beginBeforeCallback) in [
    ('terminal off', LoopMode.off, true, true),
    ('terminal off already delivered', LoopMode.off, true, false),
    ('terminal Repeat One', LoopMode.one, true, true),
    ('terminal Repeat All', LoopMode.all, true, true),
    ('interior Repeat One already delivered', LoopMode.one, false, false),
  ]) {
    test('4744027771 PlaybackState timeline scrub: $label', () async {
      final h = _Harness(routed: true);
      final p = h.playback!;
      await p.playQueue([
        {'id': 1, 'title': '1', 'duration': 5},
        if (!terminal) {'id': 2, 'title': '2', 'duration': 5},
      ]);
      await p.setLoopMode(loop);
      expect(h.engine.durationMs, terminal ? 5000 : 10000);
      final hold = h.clock.holdPause();
      addTearDown(hold.release);
      final pause = p.pause();
      await hold.entered.future.timeout(const Duration(seconds: 2));
      final signal = terminal
          ? h.engine.completedStream.first
          : h.engine.clipCompletionStream.firstWhere((e) => !e.wasSkipped);
      final plays = h.clock.plays;
      h.advance(const Duration(seconds: 5));
      if (beginBeforeCallback) await p.beginTimelineScrub();
      await signal.timeout(const Duration(seconds: 2));
      await _drain();
      if (!beginBeforeCallback) await p.beginTimelineScrub();
      hold.release();
      await pause;
      // A same-value snap command drains FIFO without cancelling continuation.
      await p.setTransitionSnapMode(p.transitionSnapMode);
      await _drain();
      expect(p.snapshot.processingState, isNot(ProcessingState.completed));
      expect(h.engine.positionMs, 5000);
      expect(h.clock.plays, plays);
    });
  }
}

Future<void> _drain() => Future<void>.delayed(Duration.zero);

MediaItem _item(String id, int seconds,
    {double? bpm, bool manualGrid = false}) {
  final period = bpm == null ? 0 : 60000 / bpm;
  return MediaItem(
    id: id,
    title: 'Track $id',
    duration: Duration(seconds: seconds),
    extras: {
      'url': 'https://example.com/$id.mp3',
      if (bpm != null)
        'analysisSummary': {
          'bpm': {'value': bpm, 'confidence': 0.95},
          if (manualGrid)
            'beat_grid': {
              'bpm': bpm,
              'beats_ms': List.generate(56, (i) => (i * period).round()),
            },
          if (manualGrid)
            'downbeats': {
              'positions_ms':
                  List.generate(14, (i) => (4 * i * period).round()),
            },
        },
      if (manualGrid)
        'analysisOverrides': {
          'manual_timing_v2': {
            'schema_version': 2,
            'beats_per_bar': 4,
            'downbeat_phase_index': 0,
          },
        },
    },
  );
}

class _Harness {
  _Harness({bool routed = false, _PreparedCompilerBackend? prepared}) {
    clock = _Clock(() => now);
    engine = PlaybackEngine(
      clock: clock,
      nativeBackendFactory: prepared == null ? null : () => prepared,
      voiceFactory: () {
        final voice = _Voice('v${voices.length}');
        voices.add(voice);
        return voice;
      },
    );
    if (routed) {
      playback = PlaybackState(engine,
          signedAudioUrlService:
              SignedAudioUrlService.withRequester((body) async => {
                    'urls': [
                      for (final id in body['trackIds'] as List)
                        {
                          'trackId': id,
                          'url': 'https://example.com/$id.mp3',
                          'expiresAt': DateTime.utc(2099).toIso8601String(),
                        },
                    ],
                    'unavailable': <Map<String, dynamic>>[],
                  }));
    } else {
      controller = QueueTimelineController(engine);
    }
    addTearDown(() async {
      if (routed) {
        playback!.dispose();
        await _drain();
      } else {
        await controller.dispose();
      }
      await clock.dispose();
    });
  }

  DateTime now = DateTime.utc(2026);
  final voices = <_Voice>[];
  late final _Clock clock;
  late final PlaybackEngine engine;
  late final QueueTimelineController controller;
  PlaybackState? playback;

  void advance(Duration duration) {
    now = now.add(duration);
    clock.tickForTest();
  }
}

// Only the device boundary is substituted. The production arrangement
// compiler is run on every offered Queue model; no native library is opened.
class _PreparedCompilerBackend extends Fake implements NativePlaybackBackend {
  _PreparedCompilerBackend() {
    clock = NativeTimelineClock(
      readFrames: () => 0,
      startDevice: () => plays++,
      pauseDevice: () {},
      seekTransport: (ms) async => clock.reanchor(ms),
    );
  }

  @override
  late final NativeTimelineClock clock;
  final attempts = <TimelineModel>[];
  TimelineModel? _installed;
  int plays = 0;

  @override
  Stream<Object> get errors => const Stream.empty();

  @override
  List<MixClip> get activeClips =>
      _installed?.activeClipsAt(clock.positionMs) ?? const [];

  @override
  Future<void> load(TimelineModel model,
      {bool preserveActivePlayback = false,
      Map<String, String> expectedSourceHashes = const {},
      int? initialPositionMs}) async {
    attempts.add(model);
    NativeMixSchedule.compileArrangement(
      timeline: model,
      sampleRate: 48000,
      revision: attempts.length,
      inputs: {
        for (final (index, clip) in model.clips.indexed)
          clip.id: NativeArrangementClipInput(
            instanceId: index + 1,
            assetId: index + 1,
            sourceFrameCount: clip.placement.sourceDurationMs * 48,
            sourceFileHash: 'sha256:${'a' * 64}',
            buses: const [NativeMixBus()],
            windows: const [],
          ),
      },
    );
    _installed = model;
    clock.durationMs = model.durationMs;
    if (initialPositionMs != null) clock.reanchor(initialPositionMs);
  }

  @override
  Future<void> close() => clock.dispose();
}

class _Hold {
  final entered = Completer<void>();
  final _released = Completer<void>();

  void release() {
    if (!_released.isCompleted) _released.complete();
  }
}

class _Clock extends DefaultTimelineClock {
  _Clock(DateTime Function() now)
      : super(now: now, uiTickInterval: const Duration(hours: 1));

  _Hold? _pause;
  int plays = 0;

  _Hold holdPause() => _pause = _Hold();

  @override
  Future<void> pause() async {
    final hold = _pause;
    if (hold != null) {
      _pause = null;
      hold.entered.complete();
      await hold._released.future;
    }
    await super.pause();
  }

  @override
  Future<void> play() {
    plays++;
    return super.play();
  }
}

class _Voice extends FakeVoice {
  _Voice(super.debugId);

  int plays = 0;

  @override
  Future<void> play() {
    plays++;
    return super.play();
  }
}
