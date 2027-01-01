import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/cache/playback_cache_entry.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/engine/engine_audio_source_resolver.dart';
import 'package:open_music_player/core/engine/gain_envelope.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/tempo_automation.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/models/timeline_clip.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire, client, reply;
import 'support/fake_playback_cache_store.dart';

void main() {
  late DateTime now;
  late DefaultTimelineClock clock;
  late List<FakeVoice> voices;
  late FakeResolver resolver;
  late Set<String> capacityFailures;
  late VoicePool pool;

  setUp(() async {
    now = DateTime.utc(2026, 1, 1);
    clock = DefaultTimelineClock(
      now: () => now,
      uiTickInterval: const Duration(hours: 1),
    );
    voices = [];
    resolver = FakeResolver();
    capacityFailures = {};
    pool = VoicePool(
      clock: clock,
      maxVoices: 4,
      warmSpareVoices: 1,
      prepareTimeout: const Duration(milliseconds: 30),
      gainUpdateInterval: const Duration(hours: 1),
      driftCheckInterval: const Duration(hours: 1),
      voiceFactory: () {
        final voice = FakeVoice('v${voices.length}', capacityFailures);
        voices.add(voice);
        return voice;
      },
      resolver: resolver,
    );
    await pool.start();
  });

  tearDown(() async {
    await pool.dispose();
    await clock.dispose();
  });

  test(
      'diffs active clips, reuses stable voices, and releases before acquiring',
      () async {
    await pool.loadMix(_model(['a', 'b']));
    expect(pool.activeVoices.keys, ['a']);
    final voiceForA = pool.activeVoices['a'];

    await pool.syncAt(6000, forceSeek: true);
    final voiceForB = pool.activeVoices['b'];
    expect(pool.activeVoices['a'], same(voiceForA));
    expect(voiceForB, isNotNull);
    expect(voices.where((voice) => voice.loadedSources.isNotEmpty).length, 2);

    await pool.syncAt(7000);
    expect(pool.activeVoices['a'], same(voiceForA));
    expect(pool.activeVoices['b'], same(voiceForB));
    expect((voiceForA as FakeVoice).loadedSources.length, 1);

    await pool.syncAt(11000, forceSeek: true);
    expect(pool.activeVoices.keys, ['b']);
    expect(voiceForA.releaseCount, 1);
    expect(pool.activeVoices['b'], same(voiceForB));
  });

  test('enforces a four active voice cap while keeping a warm spare idle',
      () async {
    await pool.loadMix(_fourAtZero());
    expect(pool.activeVoices.length, 4);
    expect(voices.length, 5);
    expect(pool.activeVoices.length,
        lessThanOrEqualTo(TimelineModel.maxConcurrentVoices));
  });

  test('scrub commit starts all ready active layers together', () async {
    await pool.loadMix(_model(['a', 'b']));
    await _play(clock, pool);
    await pool.syncAt(6000, forceSeek: true);
    await _waitUntil(() => pool.activeVoices.containsKey('b'));

    final a = pool.activeVoices['a'] as FakeVoice;
    final b = pool.activeVoices['b'] as FakeVoice;
    expect(a.playOrder, isNotNull);
    expect(b.playOrder, isNotNull);
    expect(a.seekLog.last, 6000);
    expect(b.currentLocalPositionMs, 1000);
  });

  test('scrub updates do not delay the final committed seek', () async {
    resolver.delayByClip['b'] = const Duration(milliseconds: 80);
    await pool.loadMix(_model(['a', 'b']));
    await _play(clock, pool);

    final a = pool.activeVoices['a'] as FakeVoice;
    clock.beginScrub();
    clock.updateScrub(6000);
    await clock.endScrub(1000);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(pool.activeVoices.keys, ['a']);
    expect(a.seekLog, contains(1000));
  });

  test('force scrub commit holds clock until active voices seek', () async {
    await pool.loadMix(_model(['a']));
    await _play(clock, pool);

    final a = pool.activeVoices['a'] as FakeVoice;
    final gate = Completer<void>();
    final seekStarted = a.blockNextSeek(gate);

    clock.beginScrub();
    await clock.endScrub(2000);
    await seekStarted;

    expect(clock.isBufferingHeld, isTrue);
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(a.seekLog, contains(2000));
    expect(clock.isBufferingHeld, isFalse);
  });

  test('play realigns ready voices to the clock before resuming', () async {
    await pool.loadMix(_model(['a']));
    await clock.seek(4000);
    await Future<void>.delayed(Duration.zero);

    final a = pool.activeVoices['a'] as FakeVoice;
    await a.seekLocal(0);
    expect(a.currentLocalPositionMs, 0);

    await _play(clock, pool);
    await _waitUntil(() => a.isPlaying && a.currentLocalPositionMs == 4000);

    expect(a.seekLog, contains(4000));
  });

  test('preserved mix update keeps the active voice playing', () async {
    await pool.loadMix(TimelineModel(clips: [_clip('a', 0)]));
    await _play(clock, pool);

    final a = pool.activeVoices['a'] as FakeVoice;
    await _waitUntil(() => a.isPlaying);
    a.seekLog.clear();
    a.volumeLog.clear();
    final pauseCount = a.pauseCount;

    await pool.loadMix(
      TimelineModel(clips: [_clip('a', 0), _clip('b', 10000)]),
      preserveActivePlayback: true,
    );

    expect(pool.activeVoices['a'], same(a));
    expect(a.isPlaying, isTrue);
    expect(a.pauseCount, pauseCount);
    expect(a.seekLog, isEmpty);
    expect(a.releaseCount, 0);
    expect(pool.model.clips.map((clip) => clip.id), ['a', 'b']);
  });

  test('preserved metadata update skips unchanged source resolution', () async {
    await pool.loadMix(TimelineModel(clips: [_clip('a', 0)]));
    await _play(clock, pool);
    final resolveCalls = resolver.resolvedClipIds.length;

    await pool.loadMix(
      TimelineModel(
        clips: [
          _clip('a', 0, nativeBpm: 120),
        ],
      ),
      preserveActivePlayback: true,
    );

    expect(resolver.resolvedClipIds, hasLength(resolveCalls));
    expect(pool.activeClips['a']?.tempo.nativeBpm, 120);
  });

  test('unchanged tempo tuning is not resent on steady sync ticks', () async {
    await pool.loadMix(
      TimelineModel(
        clips: [
          _clip(
            'a',
            0,
            rateAutomation: const PlaybackRateAutomation(baseRate: 1.25),
          ),
        ],
      ),
    );

    final a = pool.activeVoices['a'] as FakeVoice;
    final speedCalls = a.speedLog.length;
    final pitchCalls = a.pitchLog.length;

    await pool.syncAt(0);
    await pool.syncAt(0);

    expect(a.speedLog.length, speedCalls);
    expect(a.pitchLog.length, pitchCalls);
  });

  test('small tempo ramp changes accumulate against the last applied rate',
      () async {
    await pool.loadMix(
      TimelineModel(
        clips: [
          _clip(
            'a',
            0,
            rateAutomation: const PlaybackRateAutomation(
              segments: [
                PlaybackRateSegment(
                  startMs: 0,
                  endMs: 4000,
                  startRate: 1,
                  endRate: 1.004,
                ),
              ],
            ),
          ),
        ],
      ),
    );

    final a = pool.activeVoices['a'] as FakeVoice;
    final speedCalls = a.speedLog.length;

    await pool.syncAt(500);
    expect(a.speedLog.length, speedCalls);

    await pool.syncAt(1500);
    expect(a.speedLog.length, speedCalls + 1);
    expect(a.speedLog.last, closeTo(1.0015, 0.0001));
  });

  test('applies per-voice BPM transition rates during an overlap', () async {
    await pool.loadMix(
      TimelineModel(
        clips: [
          _clip('a', 0, fadeOutMs: 5000, nativeBpm: 100),
          _clip('b', 5000, fadeInMs: 5000, nativeBpm: 125),
        ],
      ),
    );

    await pool.syncAt(7500, forceSeek: true);

    final a = pool.activeVoices['a'] as FakeVoice;
    final b = pool.activeVoices['b'] as FakeVoice;
    final aClip = pool.model.clips.firstWhere((clip) => clip.id == 'a');
    final bClip = pool.model.clips.firstWhere((clip) => clip.id == 'b');
    expect(a.speedLog.last, closeTo(aClip.playbackRateAt(7500), 0.0001));
    expect(a.pitchLog.last, closeTo(1, 0.0001));
    expect(b.speedLog.last, closeTo(bClip.playbackRateAt(7500), 0.0001));
    expect(b.pitchLog.last, closeTo(1, 0.0001));
    expect(
      b.currentLocalPositionMs,
      closeTo(bClip.sourcePositionAt(7500), 1),
    );
  });

  test('prepares both BPM-matched decks concurrently before resume', () async {
    await clock.seek(7500);
    final speedGate = Completer<void>();
    final firstSpeedStarted = voices.first.blockNextSetSpeed(speedGate);
    final load = pool.loadMix(
      TimelineModel(
        clips: [
          _clip('a', 0, fadeOutMs: 5000, nativeBpm: 100),
          _clip('b', 5000, fadeInMs: 5000, nativeBpm: 125),
        ],
      ),
    );

    await firstSpeedStarted;
    await Future<void>.delayed(Duration.zero);
    expect(
      voices[1].speedLog,
      isNotEmpty,
      reason: 'one slow deck must not hold back the peer tempo update',
    );
    speedGate.complete();
    await load;

    final a = pool.activeVoices['a'] as FakeVoice;
    final b = pool.activeVoices['b'] as FakeVoice;
    final seekGate = Completer<void>();
    final firstSeekStarted = a.blockNextSeek(seekGate);
    final play = _play(clock, pool);

    await firstSeekStarted;
    await Future<void>.delayed(Duration.zero);
    final bClip = pool.model.clips.firstWhere((clip) => clip.id == 'b');
    expect(b.seekLog.last, closeTo(bClip.sourcePositionAt(7500), 1));
    expect(a.isPlaying, isFalse);
    expect(b.isPlaying, isFalse);

    seekGate.complete();
    await play;
    await _waitUntil(() => a.isPlaying && b.isPlaying);
  });

  test('follow-tempo pitch mode shifts pitch with playback rate', () async {
    await pool.loadMix(
      TimelineModel(
        clips: [
          _clip(
            'a',
            0,
            pitchMode: pitchModeFollowTempo,
            rateAutomation: const PlaybackRateAutomation(
              baseRate: 1.25,
              pitchMode: pitchModeFollowTempo,
            ),
          ),
        ],
      ),
    );

    final a = pool.activeVoices['a'] as FakeVoice;
    expect(a.speedLog.last, closeTo(1.25, 0.0001));
    expect(a.pitchLog.last, closeTo(1.25, 0.0001));
  });

  test('reports pitch fallback when key lock is unavailable', () async {
    for (final voice in voices) {
      voice.pitchSupported = false;
    }
    final fallbackEvents = <Set<String>>[];
    final fallbackSub =
        pool.pitchFallbackClipIdsStream.listen(fallbackEvents.add);

    await pool.loadMix(
      TimelineModel(
        clips: [
          _clip(
            'a',
            0,
            rateAutomation: const PlaybackRateAutomation(baseRate: 1.25),
          ),
        ],
      ),
    );

    expect(pool.hasPitchFallback, isTrue);
    expect(pool.pitchFallbackClipIds, {'a'});
    expect(fallbackEvents.last, {'a'});

    await pool.syncAt(12000, forceSeek: true);

    expect(pool.hasPitchFallback, isFalse);
    expect(fallbackEvents.last, isEmpty);

    await fallbackSub.cancel();
  });

  test('release resets playback speed and pitch before voice reuse', () async {
    await pool.loadMix(
      TimelineModel(
        clips: [
          _clip(
            'a',
            0,
            pitchMode: pitchModeFollowTempo,
            rateAutomation: const PlaybackRateAutomation(
              baseRate: 1.25,
              pitchMode: pitchModeFollowTempo,
            ),
          ),
        ],
      ),
    );

    final a = pool.activeVoices['a'] as FakeVoice;
    expect(a.pitchLog.last, closeTo(1.25, 0.0001));

    await pool.syncAt(12000, forceSeek: true);

    expect(a.releaseCount, 1);
    expect(a.speedLog.last, closeTo(1, 0.0001));
    expect(a.pitchLog.last, closeTo(1, 0.0001));
  });

  for (final first in ['gain', 'clock', 'completed']) {
    test('$first first at a contiguous boundary admits and plays B once',
        () async {
      await pool.loadMix(
        TimelineModel(clips: [_clip('a', 0), _clip('b', 10000)]),
      );
      await _play(clock, pool);
      final a = pool.activeVoices['a'] as FakeVoice;
      final published = <int>[];
      final sub = clock.voiceSyncPositionMsStream.listen(published.add);
      addTearDown(sub.cancel);
      expect(a.playCount, 1);
      expect(resolver.resolvedClipIds, ['a']);

      // Advance the real clock without running its publication callback yet.
      // Run the competing callbacks explicitly rather than racing wall timers.
      now = now.add(const Duration(milliseconds: 10031));
      if (first == 'gain') {
        pool.scheduleActiveVoiceLevelsForTest(clock.positionMs);
        await Future<void>.delayed(Duration.zero);
      } else if (first == 'completed') {
        a.completeFromReady(10000);
        await Future<void>.delayed(Duration.zero);
      }
      expect(published, isEmpty);
      expect(resolver.resolvedClipIds, ['a']);
      final heldBeforeClockTick = clock.isBufferingHeld;

      clock.tickForTest();
      await Future<void>.delayed(Duration.zero);
      if (first == 'clock') {
        pool.scheduleActiveVoiceLevelsForTest(clock.positionMs);
        await Future<void>.delayed(Duration.zero);
      }

      expect(resolver.resolvedClipIds, ['a', 'b'],
          reason: 'B admission after clock tick (held=$heldBeforeClockTick, '
              'sync publications=$published, cursor=${clock.positionMs})');
      expect(heldBeforeClockTick, isFalse);
      expect(published, contains(10031));
      expect(pool.activeVoices.keys, ['b']);
      final b = pool.activeVoices['b'] as FakeVoice;
      expect(b.currentLocalPositionMs, 31);
      expect(b.playCount, 1);
      expect(a.releaseCount, 1);
      expect(a.playCount, 1);
      expect(clock.isBufferingHeld, isFalse);

      clock.tickForTest();
      await Future<void>.delayed(Duration.zero);
      expect(b.playCount, 1);
    });
  }

  test('buffering holds for the admitted voice when an overlap exceeds the cap',
      () async {
    await pool.dispose();
    pool = VoicePool(
      clock: clock,
      maxVoices: 1,
      voiceFactory: () => FakeVoice('capped', capacityFailures),
      resolver: resolver,
    );
    await pool.start();
    await pool.loadMix(TimelineModel(clips: [_clip('a', 0), _clip('b', 5000)]));
    await _play(clock, pool);

    now = now.add(const Duration(milliseconds: 6000));
    await pool.syncAt(6000);
    final a = pool.activeVoices['a'] as FakeVoice;
    expect(pool.activeVoices.keys, ['a']);
    expect(a.isPlaying, isTrue);
    expect(clock.positionMs, 6000);
    expect(clock.isBufferingHeld, isFalse);

    a.setBuffering(true);
    await Future<void>.delayed(Duration.zero);
    expect(clock.isBufferingHeld, isTrue);
    now = now.add(const Duration(milliseconds: 100));
    expect(clock.positionMs, 6000);
    expect(resolver.resolvedClipIds, ['a']);

    a.setBuffering(false);
    await Future<void>.delayed(Duration.zero);
    expect(clock.isBufferingHeld, isFalse);
    now = now.add(const Duration(milliseconds: 50));
    expect(clock.positionMs, 6050);
    expect(pool.activeVoices['a'], same(a));
    expect(a.playCount, 1);
  });

  group('buffering hold settlement', () {
    Future<void> startPool({int maxVoices = 4}) async {
      await pool.dispose();
      pool = VoicePool(
        clock: clock,
        maxVoices: maxVoices,
        voiceFactory: () => FakeVoice('race', capacityFailures),
        resolver: resolver,
        gainUpdateInterval: const Duration(hours: 1),
        driftCheckInterval: const Duration(hours: 1),
      );
      await pool.start();
    }

    test('settled gain cannot hold capped A after demand moves to B', () async {
      await startPool(maxVoices: 1);
      await pool.loadMix(TimelineModel(
        clips: [_clip('a', 0, fadeOutMs: 2000), _clip('b', 5000)],
      ));
      await _play(clock, pool);
      await Future<void>.delayed(Duration.zero);
      final a = pool.activeVoices['a'] as FakeVoice;
      final published = <int>[];
      addTearDown(clock.voiceSyncPositionMsStream.listen(published.add).cancel);
      final statuses = <Map<String, VoiceEventKind>>[];
      addTearDown(pool.voiceStatusStream.listen(statuses.add).cancel);

      final gainGate = Completer<void>();
      final gainEntered = a.blockNextSetVolume(gainGate);
      try {
        now = now.add(const Duration(milliseconds: 9999));
        expect(clock.positionMs, 9999);
        pool.scheduleActiveVoiceLevelsForTest(clock.positionMs);
        await gainEntered.timeout(const Duration(seconds: 1));
        expect(a.volumeLog.last, inExclusiveRange(0.0, 0.01));
        expect(a.playCount, 1);

        // Playback crosses the boundary while the native gain ACK is pending.
        // A's processing event arrives before the clock's next publication.
        now = now.add(const Duration(milliseconds: 1));
        expect(clock.positionMs, 10000);
        a.setBuffering(true);
        await Future<void>.delayed(Duration.zero);
        expect(statuses.last['a'], VoiceEventKind.buffering);
        expect(clock.isBufferingHeld, isFalse);
        expect(published, isEmpty);
        expect(resolver.resolvedClipIds, ['a']);
        expect(pool.activeVoices['a'], same(a));
      } finally {
        gainGate.complete();
      }
      await Future<void>.delayed(Duration.zero);
      final heldAfterGain = clock.isBufferingHeld;
      expect(published, isEmpty);
      expect(resolver.resolvedClipIds, ['a']);
      clock.tickForTest();
      await Future<void>.delayed(Duration.zero);

      expect(published, [10000],
          reason: 'settled gain must not suppress the next clock tick '
              '(held after ACK: $heldAfterGain)');
      expect(heldAfterGain, isFalse);
      expect(resolver.resolvedClipIds, ['a', 'b']);
      expect(pool.activeVoices.keys, ['b']);
      final b = pool.activeVoices['b'] as FakeVoice;
      expect(b.currentLocalPositionMs, 5000);
      expect(b.playCount, 1);
      expect(a.playCount, 1);
      expect(a.releaseCount, 1);
    });

    test('EOF from buffering releases the frozen cursor before adjoining B',
        () async {
      await startPool();
      await pool.loadMix(
        TimelineModel(clips: [_clip('a', 0), _clip('b', 10000)]),
      );
      await _play(clock, pool);
      await Future<void>.delayed(Duration.zero);
      final a = pool.activeVoices['a'] as FakeVoice;
      final published = <int>[];
      addTearDown(clock.voiceSyncPositionMsStream.listen(published.add).cancel);
      final statuses = <Map<String, VoiceEventKind>>[];
      addTearDown(pool.voiceStatusStream.listen(statuses.add).cancel);

      now = now.add(const Duration(milliseconds: 9900));
      a.setBuffering(true);
      await Future<void>.delayed(Duration.zero);
      expect(statuses.last['a'], VoiceEventKind.buffering);
      expect(clock.isBufferingHeld, isTrue);
      now = now.add(const Duration(milliseconds: 300));
      clock.tickForTest();
      await Future<void>.delayed(Duration.zero);
      expect(clock.positionMs, 9900);
      expect(published, isEmpty);
      expect(resolver.resolvedClipIds, ['a']);

      a.completeFromBuffering(10000);
      await Future<void>.delayed(Duration.zero);
      expect(statuses.map((state) => state['a']),
          [VoiceEventKind.buffering, VoiceEventKind.completed]);
      expect(a.isReady, isFalse, reason: 'native EOF does not require Ready');
      expect(clock.isBufferingHeld, isFalse,
          reason: 'terminal A is no longer waiting for data');
      expect(clock.positionMs, 9900);
      expect(resolver.resolvedClipIds, ['a']);
      expect(a.playCount, 1);

      now = now.add(const Duration(milliseconds: 40));
      clock.tickForTest();
      await Future<void>.delayed(Duration.zero);
      expect(published, [9940]);
      expect(clock.isBufferingHeld, isFalse);
      expect(pool.activeVoices['a'], same(a));
      expect(resolver.resolvedClipIds, ['a']);
      expect(a.playCount, 1);

      now = now.add(const Duration(milliseconds: 91));
      clock.tickForTest();
      await Future<void>.delayed(Duration.zero);
      expect(published, [9940, 10031]);
      expect(resolver.resolvedClipIds, ['a', 'b']);
      expect(pool.activeVoices.keys, ['b']);
      final b = pool.activeVoices['b'] as FakeVoice;
      expect(b.currentLocalPositionMs, 31);
      expect(b.playCount, 1);
      expect(a.playCount, 1);
      expect(a.releaseCount, 1);
    });

    for (final (aBuffers, bCompletes) in [
      (true, false),
      (true, true),
      (false, false),
    ]) {
      final aState = aBuffers ? 'buffering' : 'ready';
      final bSettlement = bCompletes ? 'EOF' : 'Ready';
      test('A EOF from $aState leaves buffering B held until $bSettlement',
          () async {
        await startPool();
        await pool.loadMix(
          TimelineModel(
              clips: [_clip('a', 0), _clip('b', 0), _clip('c', 10000)]),
        );
        await _play(clock, pool);
        await Future<void>.delayed(Duration.zero);
        final a = pool.activeVoices['a'] as FakeVoice;
        final b = pool.activeVoices['b'] as FakeVoice;
        expect(a.playCount, 1);
        expect(b.playCount, 1);
        final statuses = <Map<String, VoiceEventKind>>[];
        addTearDown(pool.voiceStatusStream.listen(statuses.add).cancel);

        now = now.add(const Duration(milliseconds: 9900));
        b.setBuffering(true);
        if (aBuffers) a.setBuffering(true);
        await Future<void>.delayed(Duration.zero);
        expect(statuses.last['b'], VoiceEventKind.buffering);
        expect(clock.isBufferingHeld, aBuffers);
        if (aBuffers) {
          a.completeFromBuffering(10000);
        } else {
          a.completeFromReady(10000);
        }
        await Future<void>.delayed(Duration.zero);
        expect(statuses.last['a'], VoiceEventKind.completed);
        expect(statuses.last['b'], VoiceEventKind.buffering);
        expect(clock.isBufferingHeld, isTrue,
            reason: 'terminal A cannot satisfy demand for buffering B');
        now = now.add(const Duration(milliseconds: 300));
        clock.tickForTest();
        await Future<void>.delayed(Duration.zero);
        expect(clock.positionMs, 9900);
        expect(resolver.resolvedClipIds, ['a', 'b']);

        if (bCompletes) {
          b.completeFromBuffering(10000);
        } else {
          b.setBuffering(false);
        }
        await Future<void>.delayed(Duration.zero);
        expect(statuses.last['b'],
            bCompletes ? VoiceEventKind.completed : VoiceEventKind.ready);
        expect(clock.isBufferingHeld, isFalse);
        expect(clock.positionMs, 9900);
        expect(resolver.resolvedClipIds, ['a', 'b']);

        now = now.add(const Duration(milliseconds: 131));
        clock.tickForTest();
        await Future<void>.delayed(Duration.zero);
        expect(resolver.resolvedClipIds, ['a', 'b', 'c']);
        expect(pool.activeVoices.keys, ['c']);
        final c = pool.activeVoices['c'] as FakeVoice;
        expect(c.currentLocalPositionMs, 31);
        expect(c.playCount, 1);
        expect(a.playCount, 1);
        expect(b.playCount, 1);
        expect(a.releaseCount, 1);
        expect(b.releaseCount, 1);
      });
    }
  });

  group('transport hold ownership', () {
    late PlaybackEngine engine;

    setUp(() {
      engine = PlaybackEngine(clock: clock, voicePool: pool);
      addTearDown(engine.dispose);
    });

    test('old EOF cannot release a forced rewind before its seek ACK',
        () async {
      await engine.loadMix(
        TimelineModel(clips: [_clip('a', 0), _clip('b', 10000)]),
      );
      await engine.play();
      final a = pool.activeVoices['a'] as FakeVoice;
      final statuses = <VoiceEventKind?>[];
      addTearDown(
        pool.voiceStatusStream.listen((map) => statuses.add(map['a'])).cancel,
      );
      now = now.add(const Duration(milliseconds: 9900));
      a.setBuffering(true);
      await Future<void>.delayed(Duration.zero);
      expect(clock.isBufferingHeld, isTrue);

      final seekGate = Completer<void>();
      final seekEntered = a.blockNextSeek(seekGate);
      try {
        await engine.seek(2000);
        await seekEntered.timeout(const Duration(seconds: 1));
        expect(a.seekLog.last, 2000);
        expect(a.isPlaying, isFalse);
        expect(clock.isBufferingHeld, isTrue);
        // A paused JustAudio voice can still forward the old traversal's EOF.
        a._complete(10000);
        await Future<void>.delayed(Duration.zero);
        pool.scheduleActiveVoiceLevelsForTest(clock.positionMs);
        await Future<void>.delayed(Duration.zero);
        now = now.add(const Duration(milliseconds: 300));
        clock.tickForTest();
        expect((clock.isBufferingHeld, clock.positionMs, statuses.last),
            (true, 2000, VoiceEventKind.completed));
      } finally {
        seekGate.complete();
      }

      await Future<void>.delayed(Duration.zero);
      expect(a.currentLocalPositionMs, 2000);
      expect(clock.isBufferingHeld, isTrue,
          reason: 'after Seek, the new traversal still needs real Ready');
      expect(statuses.last, VoiceEventKind.buffering);
      expect(a.playCount, 1);
      a.emitReadiness(true);
      await _waitUntil(() => a.playCount == 2);
      expect(clock.isBufferingHeld, isFalse);
      expect(clock.positionMs, 2000);
      now = now.add(const Duration(milliseconds: 50));
      clock.tickForTest();
      expect(clock.positionMs, 2050);
      expect(a.playCount, 2);
      expect(resolver.resolvedClipIds, ['a']);
    });

    test(
        'old EOF and Ready cannot release coordinated Play before its seek ACK',
        () async {
      await engine.loadMix(
        TimelineModel(clips: [_clip('a', 0), _clip('b', 10000)]),
      );
      final a = pool.activeVoices['a'] as FakeVoice;
      final statuses = <VoiceEventKind?>[];
      addTearDown(
        pool.voiceStatusStream.listen((map) => statuses.add(map['a'])).cancel,
      );
      final preflightGate = Completer<void>();
      final preflightEntered = a.blockNextSeek(preflightGate);
      final resumeGate = Completer<void>();
      final play = engine.play();
      try {
        await preflightEntered.timeout(const Duration(seconds: 1));
        final resumeEntered = a.blockNextSeek(resumeGate);
        preflightGate.complete();
        await resumeEntered.timeout(const Duration(seconds: 1));
        expect(clock.isPlaying, isTrue);
        expect(clock.isBufferingHeld, isTrue);
        expect(a.playCount, 0);

        a.emitReadiness(false);
        a._complete(10000);
        await Future<void>.delayed(Duration.zero);
        now = now.add(const Duration(milliseconds: 300));
        clock.tickForTest();
        expect((clock.isBufferingHeld, clock.positionMs, a.playCount),
            (true, 0, 0));
        expect(statuses.last, VoiceEventKind.completed);

        a.emitReadiness(true);
        await Future<void>.delayed(Duration.zero);
        expect(statuses.last, VoiceEventKind.ready);
        expect((clock.isBufferingHeld, clock.positionMs, a.playCount),
            (true, 0, 0));
      } finally {
        if (!preflightGate.isCompleted) preflightGate.complete();
        a.emitReadiness(true);
        resumeGate.complete();
        await play;
      }

      expect((clock.isBufferingHeld, clock.positionMs, a.playCount),
          (false, 0, 1));
      expect(a.currentLocalPositionMs, 0);
      now = now.add(const Duration(milliseconds: 50));
      clock.tickForTest();
      expect(clock.positionMs, 50);
      expect(a.playCount, 1);
    });

    test('late-join gain ACK cannot overwrite a newer EOF', () async {
      final resolveGate = Completer<void>();
      addTearDown(() {
        if (!resolveGate.isCompleted) resolveGate.complete();
      });
      resolver.gatedResolutions['b'] = resolveGate.future;
      await engine.loadMix(TimelineModel(clips: [
        _clip('a', 0),
        _clip('b', 10000),
        _clip('c', 20000),
      ]));
      await engine.play();
      final a = pool.activeVoices['a'] as FakeVoice;
      now = now.add(const Duration(milliseconds: 10000));
      clock.tickForTest();
      await _waitUntil(() => clock.isBufferingHeld);
      expect(resolver.resolvedClipIds, ['a', 'b']);
      final b = pool.activeVoices['b'] as FakeVoice;
      expect(b.isReady, isFalse);
      final statuses = <VoiceEventKind?>[];
      addTearDown(
        pool.voiceStatusStream.listen((map) => statuses.add(map['b'])).cancel,
      );
      final seekGate = Completer<void>();
      final seekEntered = b.blockNextSeek(seekGate);
      final gainGate = Completer<void>();
      late (VoiceEventKind?, bool) observedAtEof;
      try {
        resolveGate.complete();
        await seekEntered.timeout(const Duration(seconds: 1));
        final gainEntered = b.blockNextSetVolume(gainGate);
        seekGate.complete();
        await gainEntered.timeout(const Duration(seconds: 1));
        expect(b.playCount, 1);
        expect(b.volumeLog.last, 1.0);

        now = now.add(const Duration(milliseconds: 9900));
        b.setBuffering(true);
        await Future<void>.delayed(Duration.zero);
        expect(statuses.last, VoiceEventKind.buffering);
        expect(clock.isBufferingHeld, isTrue);
        b.completeFromBuffering(10000);
        await Future<void>.delayed(Duration.zero);
        observedAtEof = (statuses.last, clock.isBufferingHeld);
      } finally {
        if (!seekGate.isCompleted) seekGate.complete();
        gainGate.complete();
      }

      await Future<void>.delayed(Duration.zero);
      expect(observedAtEof, (VoiceEventKind.completed, false));
      expect((statuses.last, clock.isBufferingHeld),
          (VoiceEventKind.completed, false));
      expect(clock.positionMs, 19900);
      now = now.add(const Duration(milliseconds: 131));
      clock.tickForTest();
      await Future<void>.delayed(Duration.zero);
      expect(pool.activeVoices.keys, ['c']);
      final c = pool.activeVoices['c'] as FakeVoice;
      expect(c.currentLocalPositionMs, 31);
      expect((a.playCount, b.playCount, c.playCount), (1, 1, 1));
      expect((a.releaseCount, b.releaseCount), (1, 1));
    });

    test('an old Play failure cannot change the same voice after rewind',
        () async {
      await engine.loadMix(TimelineModel(clips: [_clip('a', 0)]));
      final a = pool.activeVoices['a'] as FakeVoice;
      final playGate = Completer<void>();
      a.nextPlayGate = playGate.future;
      final statuses = <VoiceEventKind?>[];
      addTearDown(
        pool.voiceStatusStream.listen((map) => statuses.add(map['a'])).cancel,
      );
      try {
        await engine.play();
        expect(a.playCount, 1);
        expect(a.nextPlayGate, isNull);
        await engine.seek(2000);
        await _waitUntil(() => a.playCount == 2);
        expect(pool.activeVoices['a'], same(a));
        expect(a.currentLocalPositionMs, 2000);
        expect(clock.isBufferingHeld, isFalse);
      } finally {
        playGate.completeError(StateError('old Play failed after rewind'));
      }
      await Future<void>.delayed(Duration.zero);
      expect(statuses, isNot(contains(VoiceEventKind.error)));
      final currentRead = pool.captureSingleSourceRead('a', null, 'a');
      expect(currentRead, isNotNull);
      expect(
          await currentRead!
              .read((voice) async => voice.currentLocalPositionMs),
          2000);
    });

    test('failed coordinated Play releases its hold and can be retried',
        () async {
      await engine.loadMix(TimelineModel(clips: [_clip('a', 0)]));
      final a = pool.activeVoices['a'] as FakeVoice;
      final preflightGate = Completer<void>();
      final preflightEntered = a.blockNextSeek(preflightGate);
      final resumeGate = Completer<void>();
      final error = StateError('resume seek rejected');
      final failed = expectLater(engine.play(), throwsA(same(error)));
      try {
        await preflightEntered.timeout(const Duration(seconds: 1));
        final resumeEntered = a.blockNextSeek(resumeGate);
        preflightGate.complete();
        await resumeEntered.timeout(const Duration(seconds: 1));
        expect(clock.isBufferingHeld, isTrue);
        a.nextSeekError = error;
      } finally {
        if (!preflightGate.isCompleted) preflightGate.complete();
        resumeGate.complete();
        await failed;
      }

      expect((clock.isBufferingHeld, engine.isPlaying, a.playCount),
          (false, false, 0));
      await engine.play();
      expect((clock.isBufferingHeld, engine.isPlaying, a.playCount),
          (false, true, 1));
      now = now.add(const Duration(milliseconds: 50));
      clock.tickForTest();
      expect(clock.positionMs, 50);
    });
  });

  test('stop releases all teardown state after a level update fails', () async {
    for (final voice in voices) {
      voice.pitchSupported = false;
    }
    await pool.loadMix(
      TimelineModel(
        clips: [
          _clip(
            'a',
            0,
            // A fade means the envelope gain actually moves as the clock
            // advances, so the periodic level update has real work to do.
            // Level updates that would re-send an unchanged gain are skipped.
            fadeInMs: 8000,
            rateAutomation: const PlaybackRateAutomation(baseRate: 1.25),
          ),
        ],
      ),
    );
    final voice = pool.activeVoices['a'] as FakeVoice;
    expect(pool.hasPitchFallback, isTrue);
    final gate = Completer<void>();
    final levelUpdateStarted = voice.blockNextSetVolume(gate);
    voice.nextSetVolumeError = StateError('level update failed');
    // 200ms into the fade the envelope gain differs from the gain the voice
    // already holds, so the level update really does reach the player.
    pool.scheduleActiveVoiceLevelsForTest(200);
    await levelUpdateStarted.timeout(const Duration(milliseconds: 500));
    clock.holdForBuffering();

    final stop = pool.stop();
    gate.complete();

    await expectLater(stop, throwsA(isA<StateError>()));
    expect(voice.releaseCount, 1);
    expect(pool.activeVoices, isEmpty);
    expect(pool.pitchFallbackClipIds, isEmpty);
    expect(clock.isBufferingHeld, isFalse);
  });

  test('prepare timeout starts ready voices and late-joins slow layer muted',
      () async {
    resolver.delayByClip['b'] = const Duration(milliseconds: 80);
    await pool.loadMix(_model(['a', 'b']));
    await pool.syncAt(6000, forceSeek: true);

    expect(pool.activeVoices.containsKey('a'), isTrue);
    expect(pool.activeVoices['b']?.isReady ?? false, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(pool.activeVoices.containsKey('b'), isTrue);
    final b = pool.activeVoices['b'] as FakeVoice;
    expect(b.volumeLog.first, 0);
  });

  for (final (readyDuringRebind, whileSeeking, label) in [
    (true, null, 'starts with Ready during metadata rebind'),
    (false, null, 'starts with Ready after metadata rebind'),
    (false, 'metadata', 'keeps its held Seek through another metadata rebind'),
    (false, 'source', 'cannot play a retired URI after a source rebind'),
  ]) {
    test('ordinary late join $label', () async {
      final loadEntered = Completer<void>();
      final loadAck = Completer<void>();
      final a = _clip('a', 0, fadeOutMs: 6000);
      final b = _clip('b', 5000);
      await pool.loadMix(TimelineModel(clips: [a, b]));
      await _play(clock, pool);
      await Future<void>.delayed(Duration.zero);
      final peer = pool.activeVoices['a'] as FakeVoice;
      for (final voice in voices.where((voice) => voice != peer)) {
        voice.onLoad = (voice) async {
          if (voice.loadedSources.last != Uri.parse(b.audioSourceRef)) {
            voice.emitReadiness(true);
            return;
          }
          voice.emitReadiness(false);
          loadEntered.complete();
          await loadAck.future;
        };
      }
      final gainAck = Completer<void>();
      final seekAck = Completer<void>();
      Future<void>? rebind;
      Future<void>? successor;
      try {
        now = now.add(const Duration(milliseconds: 6000));
        clock.tickForTest();
        await loadEntered.future.timeout(const Duration(seconds: 1));
        // Drain the initial clock sync behind its preparation timeout. B's
        // actual Load return is still held.
        await pool.syncAt(clock.positionMs);
        final joining = pool.activeVoices['b'] as FakeVoice;
        expect(joining.isLoaded, isTrue);
        expect(joining.isReady, isFalse);
        expect(joining.playCount, 0);
        loadAck.complete();
        await Future<void>.delayed(Duration.zero);
        expect(joining.isReady, isFalse);

        final rebound = _clip('b', 5000, nativeBpm: 123);
        expect(rebound.placement, b.placement);
        // Make rebind issue a real gain correction on A. Change only A's
        // sampled gain, not the clock or either clip's accepted geometry.
        final gainSamples = peer.volumeLog.length;
        pool.scheduleActiveVoiceLevelsForTest(6250);
        await _waitUntil(() => peer.volumeLog.length > gainSamples);
        final gainEntered = peer.blockNextSetVolume(gainAck);
        rebind = pool.loadMix(TimelineModel(clips: [a, rebound]),
            preserveActivePlayback: true);
        await gainEntered.timeout(const Duration(seconds: 1));
        expect(pool.model.clips.last, same(rebound));
        expect(pool.activeClips['b'], same(rebound));
        expect(pool.activeVoices['b'], same(joining));
        if (readyDuringRebind) {
          joining.emitReadiness(true);
          await Future<void>.delayed(Duration.zero);
        }
        gainAck.complete();
        await rebind;
        final seekEntered =
            whileSeeking == null ? null : joining.blockNextSeek(seekAck);
        if (!readyDuringRebind) joining.emitReadiness(true);
        if (seekEntered != null) {
          await seekEntered.timeout(const Duration(seconds: 1));
          expect(joining.playCount, 0);
          final replace = whileSeeking == 'source';
          final next = _clip('b', 5000,
              nativeBpm: 124,
              audioSourceRef: replace ? 'https://example.com/fresh.mp3' : null);
          successor = pool.loadMix(TimelineModel(clips: [a, next]),
              preserveActivePlayback: true);
          if (replace) {
            await _waitUntil(() => !pool.activeVoices.containsKey('b'));
            expect(joining.playCount, 0);
            seekAck.complete();
            await successor;
            final fresh = pool.activeVoices['b']! as FakeVoice;
            expect(fresh, isNot(same(joining)));
            expect(fresh.loadedSources, [Uri.parse(next.audioSourceRef)]);
            expect(fresh.currentLocalPositionMs, 1000);
            expect(fresh.playCount, 1);
            expect(joining.playCount, 0);
            expect(peer.playCount, 1);
            return;
          }
          await successor;
          expect(pool.activeClips['b'], same(next));
          expect(pool.activeVoices['b'], same(joining));
          expect(joining.playCount, 0);
          seekAck.complete();
        }
        await Future<void>.delayed(Duration.zero);
        expect(peer.playCount, 1);
        expect(joining.loadedSources, [Uri.parse(b.audioSourceRef)]);
        expect(joining.playCount, 1,
            reason: 'Ready must complete the late join without another sync');
        expect(joining.seekLog, [1000]);
        expect(joining.currentLocalPositionMs, 1000);
        expect(joining.volumeLog.last, 1);
      } finally {
        if (!loadAck.isCompleted) loadAck.complete();
        if (!gainAck.isCompleted) gainAck.complete();
        if (!seekAck.isCompleted) seekAck.complete();
        await rebind;
        await successor;
      }
    });
  }

  test('ordinary late join samples clock after the held mute ACK', () async {
    final loadEntered = Completer<void>();
    final loadAck = Completer<void>();
    final muteAck = Completer<void>();
    final seekAck = Completer<void>();
    final b = _clip('b', 5000,
        fadeInMs: 4000,
        rateAutomation: const PlaybackRateAutomation(segments: [
          PlaybackRateSegment(
              startMs: 5000, endMs: 9000, startRate: 1, endRate: 1.4),
        ]));
    await pool.loadMix(TimelineModel(clips: [_clip('a', 0), b]));
    await _play(clock, pool);
    final peer = pool.activeVoices['a'] as FakeVoice;
    expect(peer.playCount, 1);
    for (final voice in voices.where((voice) => voice != peer)) {
      voice.onLoad = (voice) async {
        expect(voice.loadedSources.last, Uri.parse(b.audioSourceRef));
        voice.emitReadiness(false);
        loadEntered.complete();
        await loadAck.future;
      };
    }
    try {
      now = now.add(const Duration(milliseconds: 6000));
      clock.tickForTest();
      await loadEntered.future.timeout(const Duration(seconds: 1));
      // Settle the grace period with actual Load and Ready still pending.
      await pool.syncAt(clock.positionMs);
      final joining = pool.activeVoices['b'] as FakeVoice;
      expect(joining.isReady, isFalse);
      final muteEntered = joining.blockNextSetVolume(muteAck);
      final seekEntered = joining.blockNextSeek(seekAck);
      loadAck.complete();
      await Future<void>.delayed(Duration.zero);
      joining.emitReadiness(true);
      await muteEntered.timeout(const Duration(seconds: 1));
      expect(joining.volumeLog.last, 0);
      expect(joining.seekLog, isEmpty);
      expect(joining.playCount, 0);
      expect(clock.positionMs, 6000);

      now = now.add(const Duration(milliseconds: 1500));
      clock.tickForTest();
      await Future<void>.delayed(Duration.zero);
      expect(clock.positionMs, 7500);
      expect(pool.activeVoices['b'], same(joining));
      expect(peer.isPlaying, isTrue);
      expect(joining.seekLog, isEmpty);
      muteAck.complete();
      await seekEntered.timeout(const Duration(seconds: 1));
      expect(joining.playCount, 0);
      expect(joining.seekLog, [b.sourcePositionAt(7500)],
          reason: 'the seek must use the cursor after mute, not at submission');
      seekAck.complete();
      await _waitUntil(
          () => joining.playCount == 1 && joining.volumeLog.last > 0);
      expect(joining.currentLocalPositionMs, b.sourcePositionAt(7500));
      expect(joining.speedLog.last, closeTo(1.25, 0.0001));
      expect(joining.volumeLog.last, closeTo(b.gainAt(7500), 0.0001));
      expect(peer.playCount, 1);
    } finally {
      for (final gate in [loadAck, muteAck, seekAck]) {
        if (!gate.isCompleted) gate.complete();
      }
    }
  });

  for (final heldControl in [
    'Seek',
    'tuning',
    '150ms',
    '151ms',
    'EOF',
    'two stale Seeks'
  ]) {
    test('ordinary late join revalidates the cursor: $heldControl', () async {
      final loadEntered = Completer<void>();
      final loadAck = Completer<void>();
      final firstAck = Completer<void>();
      final retryAck = Completer<void>();
      final exhausted = heldControl == 'two stale Seeks';
      final ended = heldControl == 'EOF';
      final inTolerance = heldControl == '150ms';
      final fixedRate = inTolerance || heldControl == '151ms';
      final b = _clip('b', 5000,
          sourceEndMs: ended ? 3000 : 10000,
          fadeInMs: 4000,
          rateAutomation: fixedRate
              ? null
              : const PlaybackRateAutomation(segments: [
                  PlaybackRateSegment(
                      startMs: 5000, endMs: 9000, startRate: 1, endRate: 1.4),
                ]));
      await pool.loadMix(TimelineModel(clips: [_clip('a', 0), b]));
      await _play(clock, pool);
      final peer = pool.activeVoices['a'] as FakeVoice;
      for (final voice in voices.where((voice) => voice != peer)) {
        voice.onLoad = (voice) async {
          expect(voice.loadedSources.last, Uri.parse(b.audioSourceRef));
          voice.emitReadiness(false);
          loadEntered.complete();
          await loadAck.future;
        };
      }
      try {
        now = now.add(const Duration(milliseconds: 6000));
        clock.tickForTest();
        await loadEntered.future.timeout(const Duration(seconds: 1));
        await pool.syncAt(clock.positionMs);
        final joining = pool.activeVoices['b'] as FakeVoice;
        final entered = switch (heldControl) {
          'tuning' => joining.blockNextSetSpeed(firstAck),
          _ => joining.blockNextSeek(firstAck),
        };
        loadAck.complete();
        await Future<void>.delayed(Duration.zero);
        joining.emitReadiness(true);
        await entered.timeout(const Duration(seconds: 1));
        final start = b.sourcePositionAt(6000);
        expect(joining.seekLog, [start]);
        expect(joining.playPositions, isEmpty,
            reason: 'no Play may cross the held $heldControl ACK');
        expect(joining.seekAcknowledgements,
            heldControl == 'tuning' ? [start] : isEmpty);

        final liveMs = ended
            ? b.timelineEndMs
            : switch (heldControl) {
                '150ms' => 6150,
                '151ms' => 6151,
                _ => 7900,
              };
        now = now.add(Duration(milliseconds: liveMs - 6000));
        // In the ended case do not publish a clock tick until after ACK. This
        // distinguishes late-join admission from another sync detaching B.
        if (!ended) {
          clock.tickForTest();
          await pool.syncAt(clock.positionMs);
          expect(pool.activeVoices['b'], same(joining));
        }
        expect(clock.positionMs, liveMs);
        expect(peer.isPlaying, isTrue);
        expect(b.isActiveAt(liveMs), !ended);
        if (heldControl == 'Seek') {
          pool.scheduleActiveVoiceLevelsForTest(liveMs);
          await Future<void>.delayed(Duration.zero);
        }
        final gainBeforeAck = joining.volumeLog.last;
        final generationBeforeAck = pool.generation;
        final retryEntered = exhausted ? joining.blockNextSeek(retryAck) : null;
        firstAck.complete();
        await Future<void>.delayed(Duration.zero);
        expect(pool.generation, generationBeforeAck,
            reason: 'the ACK is not rescued by another synchronization');
        if (ended) {
          expect(joining.seekAcknowledgements, [start]);
          expect(joining.playPositions, isEmpty);
          expect(joining.seekLog, [start]);
          clock.tickForTest();
          await pool.syncAt(clock.positionMs);
          expect(pool.activeVoices.keys, ['a']);
        } else if (exhausted) {
          expect(joining.playPositions, isEmpty);
          await retryEntered!.timeout(const Duration(seconds: 1));
          expect(joining.seekAcknowledgements, [start]);
          now = now.add(const Duration(milliseconds: 400));
          clock.tickForTest();
          await pool.syncAt(clock.positionMs);
          expect(clock.positionMs, 8300);
          retryAck.complete();
          await Future<void>.delayed(Duration.zero);
          await pool.syncAt(clock.positionMs);
          expect(joining.seekAcknowledgements,
              [start, b.sourcePositionAt(liveMs)]);
          expect(joining.playPositions, isEmpty);
          expect(joining.volumeLog.last, 0);
          expect(peer.playCount, 1);
          await pool.playActiveFromClock();
          expect(joining.playPositions, [b.sourcePositionAt(8300)]);
          return;
        } else {
          final expected = inTolerance ? start : b.sourcePositionAt(liveMs);
          expect(joining.playPositions, [expected]);
          expect(joining.seekAcknowledgements,
              inTolerance ? [start] : [start, expected]);
          expect(gainBeforeAck, 0);
          expect(joining.volumeLog.last, closeTo(b.gainAt(liveMs), 0.0001));
          expect(
              joining.speedLog.last, closeTo(b.playbackRateAt(liveMs), 0.0001));
        }
        expect(peer.playCount, 1);
        expect(peer.releaseCount, 0);
        expect(joining.loadedSources, [Uri.parse(b.audioSourceRef)]);
      } finally {
        for (final gate in [loadAck, firstAck, retryAck]) {
          if (!gate.isCompleted) gate.complete();
        }
      }
    });
  }

  for (final outcome in [
    'reject tuning',
    'rebind controls',
    'reject old tuning'
  ]) {
    test('ordinary late join keeps alignment custody: $outcome', () async {
      await pool.dispose();
      voices.clear();
      final detachedErrors = <Object>[];
      final scenario = Completer<void>();
      runZonedGuarded(() {
        () async {
          pool = VoicePool(
            clock: clock,
            resolver: resolver,
            prepareTimeout: const Duration(milliseconds: 30),
            gainUpdateInterval: const Duration(hours: 1),
            driftCheckInterval: const Duration(hours: 1),
            voiceFactory: () {
              final voice = FakeVoice('v${voices.length}', capacityFailures);
              voices.add(voice);
              return voice;
            },
          );
          await pool.start();
          final a = _clip('a', 0);
          final b = _clip('b', 5000,
              fadeInMs: 4000,
              rateAutomation: const PlaybackRateAutomation(segments: [
                PlaybackRateSegment(
                    startMs: 5000, endMs: 9000, startRate: 1, endRate: 1.4),
              ]));
          await pool.loadMix(TimelineModel(clips: [a, b]));
          await _play(clock, pool);
          final peer = pool.activeVoices['a'] as FakeVoice;
          final loadEntered = Completer<void>();
          final loadAck = Completer<void>();
          final tuningAck = Completer<void>();
          final recoveryAck = Completer<void>();
          Future<void>? recovery;
          final failure =
              StateError('late-join speed rejected without a processing event');
          for (final voice in voices.where((voice) => voice != peer)) {
            voice.onLoad = (voice) async {
              expect(voice.loadedSources.last, Uri.parse(b.audioSourceRef));
              voice.emitReadiness(false);
              loadEntered.complete();
              await loadAck.future;
            };
          }
          try {
            now = now.add(const Duration(milliseconds: 6000));
            clock.tickForTest();
            await loadEntered.future.timeout(const Duration(seconds: 1));
            await pool.syncAt(clock.positionMs);
            final joining = pool.activeVoices['b'] as FakeVoice;
            final tuningEntered = joining.blockNextSetSpeed(tuningAck);
            loadAck.complete();
            await Future<void>.delayed(Duration.zero);
            joining.emitReadiness(true);
            await tuningEntered.timeout(const Duration(seconds: 1));
            final oldOffset = b.sourcePositionAt(6000);
            expect(joining.seekAcknowledgements, [oldOffset]);
            expect(joining.playPositions, isEmpty);
            expect(joining.volumeLog.last, 0);

            now = now.add(const Duration(milliseconds: 1900));
            clock.tickForTest();
            await pool.syncAt(clock.positionMs);
            expect(peer.isPlaying, isTrue);
            expect(clock.positionMs, 7900);
            expect(b.sourcePositionAt(7900) - oldOffset, greaterThan(150));
            expect(joining.playPositions, isEmpty);
            final changedControls = outcome == 'rebind controls';
            final superseded = outcome == 'reject old tuning';
            if (changedControls) {
              final rebound =
                  b.withEnvelope(const GainEnvelope(baseGainDb: -3));
              await pool.loadMix(TimelineModel(clips: [a, rebound]),
                  preserveActivePlayback: true);
              expect(pool.activeClips['b'], same(rebound));
              expect(pool.activeVoices['b'], same(joining));
              tuningAck.complete();
            } else {
              if (superseded) {
                await pool.playActiveFromClock();
                expect(joining.playPositions, [b.sourcePositionAt(7900)]);
              }
              tuningAck.completeError(failure);
            }
            await Future<void>.delayed(Duration.zero);
            expect(joining.isReady, isTrue,
                reason: 'native tuning did not emit a processing error');
            final beforeTick = pool.generation;
            now = now.add(const Duration(milliseconds: 100));
            clock.tickForTest();
            await _waitUntil(() => pool.generation > beforeTick);
            await Future<void>.delayed(Duration.zero);
            expect(clock.positionMs, 8000);
            expect(peer.isPlaying, isTrue);
            if (changedControls) {
              expect(joining.playPositions, [b.sourcePositionAt(8000)]);
              expect(joining.seekAcknowledgements,
                  [oldOffset, b.sourcePositionAt(8000)]);
              expect(detachedErrors, isEmpty);
            } else if (superseded) {
              expect(joining.playPositions, [b.sourcePositionAt(7900)]);
              expect(pool.isCueStartRefused('b'), isFalse);
              expect(detachedErrors, isEmpty);
            } else {
              expect(joining.playPositions, isEmpty,
                  reason:
                      'a passive tick must not start the rejected alignment');
              expect(joining.seekAcknowledgements, [oldOffset]);
              expect(pool.isCueStartRefused('b'), isTrue);
              expect(joining.volumeLog.last, 0);
              expect(detachedErrors, [same(failure)]);
              expect(peer.playCount, 1);
              final recoveryEntered = joining.blockNextSeek(recoveryAck);
              recovery = pool.playActiveFromClock();
              await recoveryEntered.timeout(const Duration(seconds: 1));
              expect(joining.playPositions, isEmpty);
              expect(pool.isCueStartRefused('b'), isTrue);
              recoveryAck.complete();
              await recovery;
              expect(joining.playPositions, [b.sourcePositionAt(8000)]);
              expect(pool.isCueStartRefused('b'), isFalse);
            }
            expect(joining.loadedSources, [Uri.parse(b.audioSourceRef)]);
            expect(peer.releaseCount, 0);
          } finally {
            for (final gate in [loadAck, tuningAck, recoveryAck]) {
              if (!gate.isCompleted) gate.complete();
            }
            await recovery;
          }
        }()
            .then<void>((_) => scenario.complete(),
                onError: scenario.completeError);
      }, (error, _) => detachedErrors.add(error));
      await scenario.future;
    });
  }

  test('ordinary late join still aligns Ready during a held peer commit',
      () async {
    final peerGainAck = Completer<void>();
    final loadEntered = Completer<void>();
    final loadAck = Completer<void>();
    final a = _clip('a', 0, fadeOutMs: 6000);
    final b = _clip('b', 5000);
    await pool.loadMix(TimelineModel(clips: [a, b]));
    await _play(clock, pool);
    final peer = pool.activeVoices['a'] as FakeVoice;
    final peerGainEntered = peer.blockNextSetVolume(peerGainAck);
    for (final voice in voices.where((voice) => voice != peer)) {
      voice.onLoad = (voice) async {
        voice.emitReadiness(false);
        loadEntered.complete();
        await loadAck.future;
        voice.emitReadiness(true);
      };
    }
    try {
      now = now.add(const Duration(milliseconds: 6000));
      clock.tickForTest();
      await loadEntered.future.timeout(const Duration(seconds: 1));
      await peerGainEntered.timeout(const Duration(seconds: 1));
      final joining = pool.activeVoices['b'] as FakeVoice;
      expect(joining.isReady, isFalse);
      expect(joining.seekAcknowledgements, isEmpty);
      now = now.add(const Duration(milliseconds: 1900));
      loadAck.complete();
      await Future<void>.delayed(Duration.zero);
      expect(joining.isReady, isTrue);
      expect(joining.playPositions, isEmpty);
      expect(clock.positionMs, 7900);
      expect(peer.isPlaying, isTrue);
      peerGainAck.complete();
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(milliseconds: 100));
      clock.tickForTest();
      await pool.syncAt(clock.positionMs);
      await Future<void>.delayed(Duration.zero);
      expect(joining.playPositions.single, greaterThanOrEqualTo(2900),
          reason:
              'Ready before end-of-commit cannot authorize the 1000ms Load offset');
      expect(joining.seekAcknowledgements, joining.playPositions);
      expect(peer.playCount, 1);
    } finally {
      if (!loadAck.isCompleted) loadAck.complete();
      if (!peerGainAck.isCompleted) peerGainAck.complete();
    }
  });

  for (final (neededSlots, rejectSecond, replacementSlots) in [
    (1, false, null),
    (2, false, null),
    (1, true, null),
    (2, false, 1),
    (2, false, 2),
  ]) {
    final label = replacementSlots != null
        ? 'before a $replacementSlots-slot model supersedes the wait'
        : rejectSecond
            ? 'after a rejected unload'
            : 'as capacity settles';
    test('parked drain admits $neededSlots slot(s) only $label', () async {
      await pool.dispose();
      voices.clear();
      pool = VoicePool(
        clock: clock,
        maxVoices: 2,
        warmSpareVoices: 0,
        prepareTimeout: const Duration(milliseconds: 30),
        gainUpdateInterval: const Duration(hours: 1),
        driftCheckInterval: const Duration(hours: 1),
        resolver: resolver,
        voiceFactory: () {
          final voice = FakeVoice('v${voices.length}', capacityFailures);
          voices.add(voice);
          return voice;
        },
      );
      await pool.start();
      final aLoadAck = Completer<void>();
      final bLoadAck = Completer<void>();
      final aUnloadAck = Completer<void>();
      final bUnloadAck = Completer<void>();
      final bLeaseEntered = Completer<void>();
      final bLeaseAck = Completer<void>();
      var aLeaseReleases = 0;
      final a = _clip('a', 0);
      final b = _clip('b', 0);
      final c = _clip('c', 10000);
      final d = _clip('d', 10000);
      resolver.localSourceByClipId['a'] = ResolvedAudioSource.local(
          Uri.file('/fixture/a.mp3'), onRelease: () async {
        aLeaseReleases++;
      });
      resolver.localSourceByClipId['b'] = ResolvedAudioSource.local(
          Uri.file('/fixture/b.mp3'), onRelease: () async {
        bLeaseEntered.complete();
        await bLeaseAck.future;
      });
      for (final (voice, gate) in [
        (voices[0], aLoadAck),
        (voices[1], bLoadAck)
      ]) {
        voice.onLoad = (voice) async {
          voice.emitReadiness(false);
          await gate.future;
        };
      }
      Future<void>? replacement;
      try {
        await pool
            .loadMix(TimelineModel(clips: [a, b, c, if (neededSlots == 2) d]));
        final first = pool.activeVoices['a'] as FakeVoice;
        final second = pool.activeVoices['b'] as FakeVoice;
        expect(first.loadedSources, [Uri.file('/fixture/a.mp3')]);
        expect(second.loadedSources, [Uri.file('/fixture/b.mp3')]);
        final aUnload = first.blockNextRelease(aUnloadAck);
        final bUnload = second.blockNextRelease(bUnloadAck);
        await clock.seek(10000);
        await _waitUntil(() => pool.activeVoices.isEmpty);
        bLoadAck.complete();
        await bUnload.timeout(const Duration(seconds: 1));
        expect(bLeaseEntered.isCompleted, isFalse);
        expect(pool.activeVoices, isEmpty);
        if (rejectSecond) {
          bUnloadAck.completeError(StateError('decoder refused unload'));
        } else {
          bUnloadAck.complete();
          await bLeaseEntered.future.timeout(const Duration(seconds: 1));
          expect(pool.activeVoices, isEmpty);
          expect(resolver.resolvedClipIds, ['a', 'b']);
          bLeaseAck.complete();
        }

        if (replacementSlots != null) {
          // B's exact lease has settled; A has entered unload but not ACKed.
          // The old sync needs both slots and cannot spend B's receipt yet.
          aLoadAck.complete();
          await aUnload.timeout(const Duration(seconds: 1));
          await Future<void>.delayed(Duration.zero);
          expect(aLeaseReleases, 0);
          expect(resolver.resolvedClipIds, ['a', 'b']);
          final oldGeneration = pool.generation;
          final e = _clip('e', 10000);
          final f = _clip('f', 10000);
          replacement = pool
              .loadMix(TimelineModel(clips: [e, if (replacementSlots == 2) f]));
          expect(pool.model.clips.first, same(e));
          await Future<void>.delayed(Duration.zero);
          expect(pool.generation, greaterThan(oldGeneration),
              reason: 'replacement must reach the lane without A’s unload ACK');
          if (replacementSlots == 2) {
            expect(resolver.resolvedClipIds, ['a', 'b'],
                reason: 'the new two-slot model still needs both receipts');
            aUnloadAck.complete();
          }
          await replacement.timeout(const Duration(seconds: 1));
          expect(pool.activeVoices['e'], same(second));
          expect(second.loadedSources.last, Uri.parse(e.audioSourceRef));
          if (replacementSlots == 1) {
            await _play(clock, pool).timeout(const Duration(seconds: 1));
            expect(second.playPositions, [0]);
            expect(first.loadedSources, [Uri.file('/fixture/a.mp3')]);
            expect(aLeaseReleases, 0);
          } else {
            expect(pool.activeVoices['f'], same(first));
            expect(aLeaseReleases, 1);
          }
          expect(resolver.resolvedClipIds,
              ['a', 'b', 'e', if (replacementSlots == 2) 'f']);
          return;
        }

        if (neededSlots == 2 || rejectSecond) {
          await Future<void>.delayed(Duration.zero);
          expect(resolver.resolvedClipIds, ['a', 'b']);
          aLoadAck.complete();
          await aUnload.timeout(const Duration(seconds: 1));
          expect(aLeaseReleases, 0);
          expect(pool.activeVoices, isEmpty);
          aUnloadAck.complete();
        }
        final reusable = rejectSecond ? first : second;
        await _waitUntil(
            () => reusable.loadedSources.contains(Uri.parse(c.audioSourceRef)),
            reason: 'successor must load on the first reusable slot');
        expect(pool.activeVoices['c'], same(reusable));
        if (rejectSecond) {
          expect(bLeaseEntered.isCompleted, isFalse);
          expect(second.loadedSources, [Uri.file('/fixture/b.mp3')]);
          expect(aLeaseReleases, 1);
        } else if (neededSlots == 1) {
          expect(first.releaseCount, 0);
          expect(aLeaseReleases, 0);
        } else {
          expect(first.loadedSources.last, Uri.parse(d.audioSourceRef));
          expect(aLeaseReleases, 1);
        }
      } finally {
        for (final gate in [
          aLoadAck,
          bLoadAck,
          aUnloadAck,
          bUnloadAck,
          bLeaseAck
        ]) {
          if (!gate.isCompleted) gate.complete();
        }
        await replacement;
        await pool.playActiveFromClock();
      }
    });
  }

  for (final (passive, retire, label) in [
    (true, true, 'settles retired cache preparation without an uncaught error'),
    (
      false,
      true,
      'returns retired cache preparation errors to explicit callers'
    ),
    (true, false, 'loads a current cache grant'),
  ]) {
    test('ordinary cache preparation $label', () async {
      await pool.dispose();
      voices.clear();
      final uncaught = <Object>[];
      final cacheDirectory =
          await Directory.systemTemp.createTemp('voice-cache-');
      addTearDown(() => cacheDirectory.delete(recursive: true));
      final path = '${cacheDirectory.path}/7.mp3';
      final bytes = List.filled(512, 1);
      await File(path).writeAsBytes(bytes);
      final etag = md5.convert(bytes).toString();
      final store = FakePlaybackCacheStore();
      await store.upsertEntry(PlaybackCacheEntry(
          trackId: 7,
          localPath: path,
          fileSizeBytes: bytes.length,
          expectedSizeBytes: bytes.length,
          etag: etag,
          lastAccessedAt: DateTime.now()));
      final cache = PlaybackCacheManager(
          store: store,
          cacheDirectoryProvider: () async => cacheDirectory.path,
          downloader: (_, __, {cancelToken, onProgress}) async {
            fail('cache fixture may not download bytes');
          });
      final storage = SecureStorage(tokenStorage: MemoryTokens());
      await storage.saveTokens(
          accessToken: 'fixture', refreshToken: 'fixture-r');
      final signer = SignedAudioUrlService(client(
          storage,
          Wire((_) => reply({
                'urls': [
                  {
                    'trackId': 7,
                    'url': 'https://example.com/7.mp3',
                    'expiresAt': DateTime.now()
                        .toUtc()
                        .add(const Duration(days: 1))
                        .toIso8601String(),
                    'etag': etag,
                    'sizeBytes': bytes.length,
                  }
                ],
              }))));
      final descriptor = await signer.requireDescriptor(7);
      final row = (await cache.lookupQueueMp3(7, descriptor))!;
      final item =
          MediaItem(id: '7', title: 'cached', extras: {'localPath': path});
      bindCachedQueueMp3(item, descriptor, row);
      final grant = issuedCachedQueueMp3Source(item)!;
      expect(grant.localReadCurrent, isTrue);
      final clip = MixClip(
          placement: _clip('7', 5000).placement,
          audioSourceRef: path,
          cachedQueueMp3Source: grant);
      final heldResolver = _HeldLocalResolver(clip.id);
      pool = VoicePool(
          clock: clock,
          resolver: heldResolver,
          gainUpdateInterval: const Duration(hours: 1),
          driftCheckInterval: const Duration(hours: 1),
          voiceFactory: () {
            final voice = FakeVoice('v${voices.length}', capacityFailures);
            voices.add(voice);
            return voice;
          });
      await runZonedGuarded(pool.start, (error, _) => uncaught.add(error));
      await pool.loadMix(TimelineModel(clips: [_clip('peer', 0), clip]));
      await _play(clock, pool);
      final peer = pool.activeVoices['peer'] as FakeVoice;
      expect(peer.isPlaying, isTrue);
      final statuses = <VoiceEventKind?>[];
      addTearDown(pool.voiceStatusStream
          .listen((map) => statuses.add(map[clip.id]))
          .cancel);

      final unloadAck = Completer<void>();
      VoiceEventKind? duringUnload;
      Future<void>? explicitFailure;
      try {
        if (passive) {
          now = now.add(const Duration(milliseconds: 6000));
          clock.tickForTest();
        } else {
          explicitFailure = expectLater(
              pool.syncAt(6000),
              throwsA(isA<StateError>().having((e) => e.message, 'message',
                  contains('retired before Load'))));
        }
        final resolved = await heldResolver.entered.future
            .timeout(const Duration(seconds: 1));
        expect(resolved.uri, Uri.file(path));
        expect(voices.expand((voice) => voice.loadedSources),
            isNot(contains(resolved.uri)));
        if (retire) {
          expect((await cache.clear()).deferredFiles, 1);
          expect(grant.authorizationCurrent, isTrue);
          expect(grant.localReadCurrent, isFalse);
          expect(await File(path).exists(), isTrue);
        }
        final voice = pool.activeVoices[clip.id] as FakeVoice;
        final unload =
            passive && retire ? voice.blockNextRelease(unloadAck) : null;
        heldResolver.ack.complete();
        if (unload != null) {
          await unload.timeout(const Duration(seconds: 1));
          expect(await File(path).exists(), isTrue);
          expect(pool.activeVoices.containsKey(clip.id), isFalse);
          final count = statuses.length;
          peer.emitReadiness(true);
          await _waitUntil(() => statuses.length > count);
          duringUnload = statuses.last;
          unloadAck.complete();
        }
        await explicitFailure;
        if (retire) {
          await _waitUntil(() =>
              statuses.isNotEmpty && statuses.last == VoiceEventKind.error);
        } else {
          await _waitUntil(() => pool.activeVoices[clip.id]?.isPlaying == true);
        }
        await Future<void>.delayed(Duration.zero);
        expect(peer.playCount, 1);
        if (retire) {
          expect(statuses.last, VoiceEventKind.error);
          expect(pool.activeVoices.containsKey(clip.id), isFalse);
          expect(voices.expand((voice) => voice.loadedSources),
              isNot(contains(resolved.uri)));
          await _waitUntil(() => !File(path).existsSync(),
              reason: 'refusal must release the real lease');
          expect(uncaught, isEmpty, reason: 'the clock has no awaiting caller');
          if (passive) {
            expect(clock.isBufferingHeld, isFalse);
            final generation = pool.generation;
            now = now.add(const Duration(milliseconds: 500));
            clock.tickForTest();
            expect(clock.positionMs, 6500);
            await _waitUntil(() => pool.generation > generation);
            await Future<void>.delayed(Duration.zero);
            expect((duringUnload, heldResolver.requests),
                (VoiceEventKind.error, 1),
                reason:
                    'the refusal must survive native drain and not prepare again');
            expect(statuses.last, VoiceEventKind.error);
            expect(uncaught, isEmpty);
          }
        } else {
          expect(pool.activeVoices[clip.id], same(voice));
          expect(voice.loadedSources, [resolved.uri]);
          expect(voice.playCount, 1);
          expect(uncaught, isEmpty);
        }
      } finally {
        if (!heldResolver.ack.isCompleted) heldResolver.ack.complete();
        if (!unloadAck.isCompleted) unloadAck.complete();
        await explicitFailure;
      }
    });
  }

  test('stale generation load completion cannot mutate newer assignment',
      () async {
    resolver.delayByClip['b'] = const Duration(milliseconds: 80);
    await pool.loadMix(_model(['a', 'b']));
    unawaited(pool.syncAt(6000, forceSeek: true));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await pool.syncAt(0, forceSeek: true);
    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(pool.activeVoices.keys, ['a']);
    expect(pool.activeVoices.containsKey('b'), isFalse);
  });

  test('late join stops if voice is released after mute yield', () async {
    resolver.delayByClip['b'] = const Duration(milliseconds: 80);
    await pool.loadMix(_model(['a', 'b']));
    await _play(clock, pool);
    await pool.syncAt(6000, forceSeek: true);
    await _waitUntil(() => pool.activeVoices.containsKey('b'));

    final b = pool.activeVoices['b'] as FakeVoice;
    final muteGate = Completer<void>();
    final muteStarted = b.blockNextSetVolume(muteGate);
    await muteStarted;

    final release = pool.syncAt(0, forceSeek: true);
    await Future<void>.delayed(Duration.zero);
    muteGate.complete();
    await release;
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(pool.activeVoices.keys, ['a']);
    expect(b.seekLog, isEmpty);
    expect(b.playOrder, isNull);
  });

  test('starvation hold releases when any active voice becomes ready',
      () async {
    final ready = Completer<void>();
    addTearDown(() {
      if (!ready.isCompleted) ready.complete();
    });
    resolver.gatedResolutions['a'] = ready.future;
    unawaited(pool.loadMix(_model(['a'])));
    await _waitUntil(() => clock.isBufferingHeld);
    ready.complete();
    await _waitUntil(() => !clock.isBufferingHeld);
  });

  test('decoder exhaustion drops the lowest-gain active voice fallback',
      () async {
    final quiet = _clip('quiet', 0, gainDb: -24);
    final loud = _clip('loud', 0);
    final mid = _clip('mid', 0, gainDb: -6);
    await pool.loadMix(TimelineModel(clips: [quiet, loud, mid]));
    final quietVoice = pool.activeVoices['quiet'] as FakeVoice;
    capacityFailures.add('enter');
    await pool
        .loadMix(TimelineModel(clips: [quiet, loud, mid, _clip('enter', 0)]));

    expect(pool.activeVoices.containsKey('enter'), isTrue);
    expect(pool.activeVoices.containsKey('quiet'), isFalse);
    expect(quietVoice.releaseCount, 1);
    expect(pool.activeVoices.length, lessThanOrEqualTo(4));
  });

  test('permanent entering source failure does not evict active voices',
      () async {
    final quiet = _clip('quiet', 0, gainDb: -24);
    final loud = _clip('loud', 0);
    final mid = _clip('mid', 0, gainDb: -6);
    await pool.loadMix(TimelineModel(clips: [quiet, loud, mid]));
    final quietVoice = pool.activeVoices['quiet'] as FakeVoice;
    resolver.permanentFailClipIds.add('enter');

    await expectLater(
      pool.loadMix(TimelineModel(clips: [quiet, loud, mid, _clip('enter', 0)])),
      throwsA(isA<StateError>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(pool.activeVoices.keys, containsAll(['quiet', 'loud', 'mid']));
    expect(pool.activeVoices.containsKey('enter'), isFalse);
    expect(quietVoice.releaseCount, 0);
  });

  test('same clip id reloads when audio source changes', () async {
    const first = 'https://example.com/first.mp3';
    const second = 'https://example.com/second.mp3';
    await pool.loadMix(
      TimelineModel(clips: [_clip('a', 0, audioSourceRef: first)]),
    );
    final voice = pool.activeVoices['a'] as FakeVoice;
    expect(voice.loadedSources.map((uri) => uri.toString()), [first]);

    await pool.loadMix(
      TimelineModel(clips: [_clip('a', 0, audioSourceRef: second)]),
    );

    final newVoice = pool.activeVoices['a'] as FakeVoice;
    expect(voice.releaseCount, 1);
    expect(newVoice.loadedSources.map((uri) => uri.toString()), [second]);
  });

  test('same clip id reloads when resolved source identity changes', () async {
    const ref = 'track-a';
    final first = Uri.parse('https://example.com/first.mp3');
    final second = Uri.parse('https://example.com/second.mp3');
    final firstClip = _clip('a', 0, audioSourceRef: ref);
    final secondClip = _clip('a', 0, audioSourceRef: ref);
    expect(secondClip, firstClip);

    resolver.sourceByClipId['a'] = first;

    await pool.loadMix(
      TimelineModel(clips: [firstClip]),
    );
    final voice = pool.activeVoices['a'] as FakeVoice;
    expect(voice.loadedSources, [first]);

    resolver.sourceByClipId['a'] = second;
    await pool.loadMix(
      TimelineModel(clips: [secondClip]),
    );

    final newVoice = pool.activeVoices['a'] as FakeVoice;
    expect(voice.releaseCount, 1);
    expect(newVoice.loadedSources, [second]);
  });

  test('same descriptor-backed signed URL refresh keeps active voice',
      () async {
    const ref = '1';
    final first = Uri.parse('https://cdn.example/audio/1.mp3?sig=old#old');
    final refreshed = Uri.parse('https://cdn.example/audio/1.mp3?sig=new#new');

    resolver.sourceByClipId['a'] = first;
    resolver.descriptorByClipId['a'] = _descriptor(url: first.toString());
    await pool.loadMix(
      TimelineModel(clips: [_clip('a', 0, audioSourceRef: ref)]),
    );

    final voice = pool.activeVoices['a'] as FakeVoice;
    expect(voice.loadedSources, [first]);

    resolver.sourceByClipId['a'] = refreshed;
    resolver.descriptorByClipId['a'] = _descriptor(url: refreshed.toString());
    await pool.loadMix(
      TimelineModel(clips: [_clip('a', 0, audioSourceRef: ref)]),
    );

    expect(pool.activeVoices['a'], same(voice));
    expect(voice.releaseCount, 0);
    expect(voice.loadedSources, [first]);
  });

  test(
      'same descriptor-backed URL path reloads when descriptor metadata changes',
      () async {
    const ref = '1';
    final first = Uri.parse('https://cdn.example/audio/1.mp3?sig=old#old');
    final changed = Uri.parse('https://cdn.example/audio/1.mp3?sig=new#new');

    resolver.sourceByClipId['a'] = first;
    resolver.descriptorByClipId['a'] = _descriptor(url: first.toString());
    await pool.loadMix(
      TimelineModel(clips: [_clip('a', 0, audioSourceRef: ref)]),
    );

    final voice = pool.activeVoices['a'] as FakeVoice;

    resolver.sourceByClipId['a'] = changed;
    resolver.descriptorByClipId['a'] = _descriptor(
      url: changed.toString(),
      etag: 'etag-2',
    );
    await pool.loadMix(
      TimelineModel(clips: [_clip('a', 0, audioSourceRef: ref)]),
    );

    final newVoice = pool.activeVoices['a'] as FakeVoice;
    expect(voice.releaseCount, 1);
    expect(newVoice, isNot(same(voice)));
    expect(newVoice.loadedSources, [changed]);
  });

  test('drift monitor ignores small player jitter before hard resyncing',
      () async {
    await pool.dispose();
    await clock.dispose();

    var now = DateTime.utc(2026, 1, 1);
    clock = DefaultTimelineClock(
      now: () => now,
      uiTickInterval: const Duration(hours: 1),
    );
    voices = [];
    resolver = FakeResolver();
    capacityFailures = {};
    pool = VoicePool(
      clock: clock,
      maxVoices: 4,
      warmSpareVoices: 0,
      prepareTimeout: const Duration(milliseconds: 30),
      driftCheckInterval: const Duration(milliseconds: 10),
      driftCorrectionThreshold: const Duration(milliseconds: 500),
      driftCorrectionCooldown: const Duration(seconds: 8),
      voiceFactory: () {
        final voice = FakeVoice('v${voices.length}', capacityFailures);
        voices.add(voice);
        return voice;
      },
      resolver: resolver,
    );
    await pool.start();
    final corrections = <DriftCorrectionEvent>[];
    final correctionSub = pool.driftCorrectionStream.listen(corrections.add);
    await pool.loadMix(TimelineModel(clips: [_clip('a', 0), _clip('b', 0)]));
    await _play(clock, pool);

    final voice = pool.activeVoices['a'] as FakeVoice;
    await _waitUntil(() => voice.seekLog.isNotEmpty);
    voice.seekLog.clear();
    now = now.add(const Duration(milliseconds: 300));
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(voice.seekLog, isEmpty);
    expect(voice.speedLog, contains(1.02));
    expect(
      corrections.map((event) => event.kind),
      contains(DriftCorrectionKind.speedNudge),
    );

    now = now.add(const Duration(milliseconds: 500));
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(voice.seekLog, isNotEmpty);
    expect(
      corrections.map((event) => event.kind),
      contains(DriftCorrectionKind.hardSeek),
    );
    await correctionSub.cancel();
  });

  test('drift monitor resyncs a single active clip', () async {
    await pool.dispose();
    await clock.dispose();

    var now = DateTime.utc(2026, 1, 1);
    clock = DefaultTimelineClock(
      now: () => now,
      uiTickInterval: const Duration(hours: 1),
    );
    voices = [];
    resolver = FakeResolver();
    capacityFailures = {};
    pool = VoicePool(
      clock: clock,
      maxVoices: 4,
      warmSpareVoices: 0,
      prepareTimeout: const Duration(milliseconds: 30),
      driftCheckInterval: const Duration(milliseconds: 10),
      driftCorrectionThreshold: const Duration(milliseconds: 50),
      driftCorrectionCooldown: const Duration(seconds: 8),
      gainUpdateInterval: const Duration(hours: 1),
      voiceFactory: () {
        final voice = FakeVoice('v${voices.length}', capacityFailures);
        voices.add(voice);
        return voice;
      },
      resolver: resolver,
    );
    await pool.start();
    await pool.loadMix(TimelineModel(clips: [_clip('a', 0)]));
    await _play(clock, pool);

    final voice = pool.activeVoices['a'] as FakeVoice;
    await _waitUntil(() => voice.seekLog.isNotEmpty);
    voice.seekLog.clear();
    now = now.add(const Duration(milliseconds: 1000));
    await _waitUntil(() => voice.seekLog.contains(1000));

    expect(voice.seekLog.last, 1000);
  });

  test('drift correction stops if voice is released after mute yield',
      () async {
    await pool.dispose();
    await clock.dispose();

    var now = DateTime.utc(2026, 1, 1);
    clock = DefaultTimelineClock(
      now: () => now,
      uiTickInterval: const Duration(hours: 1),
    );
    voices = [];
    resolver = FakeResolver();
    capacityFailures = {};
    pool = VoicePool(
      clock: clock,
      maxVoices: 4,
      warmSpareVoices: 0,
      prepareTimeout: const Duration(milliseconds: 30),
      driftCheckInterval: const Duration(milliseconds: 10),
      driftCorrectionThreshold: const Duration(milliseconds: 50),
      driftCorrectionCooldown: const Duration(seconds: 8),
      gainUpdateInterval: const Duration(hours: 1),
      voiceFactory: () {
        final voice = FakeVoice('v${voices.length}', capacityFailures);
        voices.add(voice);
        return voice;
      },
      resolver: resolver,
    );
    await pool.start();
    await pool.loadMix(TimelineModel(clips: [_clip('a', 0), _clip('b', 0)]));
    await _play(clock, pool);
    await pool.syncAt(0);

    final a = pool.activeVoices['a'] as FakeVoice;
    await _waitUntil(() => a.seekLog.isNotEmpty);
    a.seekLog.clear();
    final muteGate = Completer<void>();
    final muteStarted = a.blockNextSetVolume(muteGate);
    now = now.add(const Duration(milliseconds: 1000));
    await muteStarted;

    final release = pool.syncAt(20000, forceSeek: true);
    await Future<void>.delayed(Duration.zero);
    muteGate.complete();
    await release;
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(pool.activeVoices.containsKey('a'), isFalse);
    expect(a.seekLog, isEmpty);
  });
}

TimelineModel _model(List<String> ids) => TimelineModel(
      clips: [
        if (ids.contains('a')) _clip('a', 0, fadeOutMs: 6000),
        if (ids.contains('b')) _clip('b', 5000, fadeInMs: 6000),
      ],
    );

TimelineModel _fourAtZero() => TimelineModel(
      clips: [
        for (final id in ['a', 'b', 'c', 'd']) _clip(id, 0)
      ],
    );

MixClip _clip(
  String id,
  int startMs, {
  int sourceEndMs = 10000,
  int fadeInMs = 0,
  int fadeOutMs = 0,
  double gainDb = 0,
  String? audioSourceRef,
  double? nativeBpm,
  String pitchMode = pitchModePreserve,
  PlaybackRateAutomation? rateAutomation,
}) {
  return MixClip(
    placement: TimelineClip.clamped(
      id: id,
      trackId: id,
      sourceDurationMs: 20000,
      sourceStartMs: 0,
      sourceEndMs: sourceEndMs,
      timelineStartMs: startMs,
    ),
    audioSourceRef: audioSourceRef ?? 'https://example.com/$id.mp3',
    pitchMode: pitchMode,
    rateAutomation: rateAutomation,
    envelope: GainEnvelope(
        fadeInMs: fadeInMs, fadeOutMs: fadeOutMs, baseGainDb: gainDb),
    tempo: ClipTempoMetadata(
      nativeBpm: nativeBpm,
      bpmConfidence: nativeBpm == null ? null : 0.95,
    ),
  );
}

class FakeResolver implements EngineAudioSourceResolver {
  final delayByClip = <String, Duration>{};
  final gatedResolutions = <String, Future<void>>{};
  final failClipIds = <String>{};
  final permanentFailClipIds = <String>{};
  final sourceByClipId = <String, Uri>{};
  final descriptorByClipId = <String, SignedAudioDescriptor>{};
  final localSourceByClipId = <String, ResolvedAudioSource>{};
  final warmed = <String>[];
  final resolvedClipIds = <String>[];

  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) async {
    resolvedClipIds.add(clip.id);
    final gate = gatedResolutions[clip.id];
    if (gate != null) await gate;
    final delay = delayByClip[clip.id];
    if (delay != null) await Future<void>.delayed(delay);
    if (permanentFailClipIds.contains(clip.id)) {
      throw StateError('source unavailable for ${clip.id}');
    }
    if (failClipIds.remove(clip.id)) {
      throw StateError('decoder exhausted for ${clip.id}');
    }
    return localSourceByClipId[clip.id] ??
        ResolvedAudioSource.remote(
          sourceByClipId[clip.id] ?? Uri.parse(clip.audioSourceRef),
          descriptorByClipId[clip.id],
        );
  }

  @override
  Future<void> warm(String audioSourceRef,
      {required Set<String> protect}) async {
    warmed.add(audioSourceRef);
  }
}

class _HeldLocalResolver extends DirectEngineAudioSourceResolver {
  _HeldLocalResolver(this.clipId);

  final String clipId;
  final entered = Completer<ResolvedAudioSource>();
  final ack = Completer<void>();
  int requests = 0;

  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) async {
    if (clip.id != clipId) return super.resolve(clip);
    requests++;
    final source = await super.resolve(clip);
    if (!entered.isCompleted) entered.complete(source);
    await ack.future;
    return source;
  }
}

SignedAudioDescriptor _descriptor({
  required String url,
  String etag = 'etag-1',
}) {
  return SignedAudioDescriptor(
    trackId: 1,
    url: url,
    expiresAt: DateTime.utc(2026, 1, 1, 0, 5),
    contentType: 'audio/mpeg',
    sizeBytes: 1024,
    etag: etag,
    storageKeyVersion: 'v1',
  );
}

class FakeVoice implements Voice {
  FakeVoice(this.debugId, this.capacityFailures);

  static int _playCounter = 0;

  @override
  final String debugId;
  final Set<String> capacityFailures;
  final loadedSources = <Uri>[];
  final seekLog = <int>[];
  final seekAcknowledgements = <int>[];
  final playPositions = <int?>[];
  final volumeLog = <double>[];
  final speedLog = <double>[];
  final pitchLog = <double>[];
  final _events = StreamController<VoiceEvent>.broadcast();
  int releaseCount = 0;
  int pauseCount = 0;
  int playCount = 0;
  int? playOrder;
  int? _positionMs;
  bool _loaded = false;
  bool _ready = false;
  bool _playing = false;
  Completer<void>? _setVolumeGate;
  Completer<void>? _setVolumeStarted;
  Completer<void>? _seekGate;
  Completer<void>? _seekStarted;
  Completer<void>? _releaseGate;
  Completer<void>? _releaseStarted;
  Completer<void>? _setSpeedGate;
  Completer<void>? _setSpeedStarted;
  Object? nextSetVolumeError;
  Object? nextSeekError;
  Future<void>? nextPlayGate;
  Future<void> Function(FakeVoice)? onLoad;

  Future<void> blockNextSetVolume(Completer<void> gate) {
    _setVolumeGate = gate;
    final started = Completer<void>();
    _setVolumeStarted = started;
    return started.future;
  }

  Future<void> blockNextSeek(Completer<void> gate) {
    _seekGate = gate;
    final started = Completer<void>();
    _seekStarted = started;
    return started.future;
  }

  Future<void> blockNextSetSpeed(Completer<void> gate) {
    _setSpeedGate = gate;
    final started = Completer<void>();
    _setSpeedStarted = started;
    return started.future;
  }

  Future<void> blockNextRelease(Completer<void> gate) {
    _releaseGate = gate;
    final started = Completer<void>();
    _releaseStarted = started;
    return started.future;
  }

  @override
  bool get isLoaded => _loaded;
  @override
  bool get isReady => _ready;
  @override
  bool get isPlaying => _playing;
  @override
  Stream<VoiceEvent> get events => _events.stream;

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    String? exhaustedClipId;
    for (final clipId in capacityFailures) {
      if (source.toString().contains('/$clipId.mp3')) {
        exhaustedClipId = clipId;
        break;
      }
    }
    if (exhaustedClipId != null) {
      capacityFailures.remove(exhaustedClipId);
      throw VoiceCapacityException('decoder exhausted for $exhaustedClipId');
    }
    loadedSources.add(source);
    _positionMs = initialLocalPositionMs;
    _loaded = true;
    _ready = true;
    final load = onLoad;
    if (load == null) {
      _events.add(const VoiceEvent(VoiceEventKind.ready));
    } else {
      onLoad = null;
      await load(this);
    }
  }

  @override
  Future<void> seekLocal(int localPositionMs) async {
    seekLog.add(localPositionMs);
    final gate = _seekGate;
    if (gate != null) {
      _seekGate = null;
      _seekStarted?.complete();
      await gate.future;
    }
    final error = nextSeekError;
    nextSeekError = null;
    if (error != null) throw error;
    _positionMs = localPositionMs;
    seekAcknowledgements.add(localPositionMs);
  }

  @override
  Future<void> setVolume(double linearGain) async {
    volumeLog.add(linearGain);
    final gate = _setVolumeGate;
    if (gate != null) {
      _setVolumeGate = null;
      _setVolumeStarted?.complete();
      await gate.future;
    }
    final error = nextSetVolumeError;
    nextSetVolumeError = null;
    if (error != null) throw error;
  }

  @override
  Future<void> setSpeed(double rate) async {
    speedLog.add(rate);
    final gate = _setSpeedGate;
    if (gate != null) {
      _setSpeedGate = null;
      _setSpeedStarted?.complete();
      await gate.future;
    }
  }

  bool pitchSupported = true;

  @override
  Future<bool> setPitch(double factor) async {
    pitchLog.add(factor);
    return pitchSupported;
  }

  void setBuffering(bool buffering) {
    assert(_loaded && _playing);
    emitReadiness(!buffering);
  }

  void emitReadiness(bool ready) {
    _ready = ready;
    _events.add(VoiceEvent(
      ready ? VoiceEventKind.ready : VoiceEventKind.buffering,
    ));
  }

  // JustAudio retains logical playing and the previous ready bit at native EOF.
  void completeFromReady(int localMs) {
    assert(_ready && _playing);
    _complete(localMs);
  }

  void completeFromBuffering(int localMs) {
    assert(_loaded && !_ready && _playing);
    _complete(localMs);
  }

  void _complete(int localMs) {
    _positionMs = localMs;
    _events.add(const VoiceEvent(VoiceEventKind.completed));
  }

  @override
  Future<void> play() async {
    playCount++;
    playPositions.add(_positionMs);
    _playing = true;
    playOrder ??= ++_playCounter;
    final gate = nextPlayGate;
    nextPlayGate = null;
    if (gate != null) await gate;
  }

  @override
  Future<void> pause() async {
    pauseCount++;
    _playing = false;
    playOrder = null;
  }

  @override
  Future<void> release() async {
    releaseCount++;
    final gate = _releaseGate;
    if (gate != null) {
      _releaseGate = null;
      _releaseStarted?.complete();
      await gate.future;
    }
    _loaded = false;
    _ready = false;
    _playing = false;
    playOrder = null;
  }

  @override
  Future<void> dispose() async => _events.close();

  @override
  int? get currentLocalPositionMs => _positionMs;

  @override
  int? get currentDurationMs => reportedDurationMs;

  /// What this fake claims the loaded audio is worth, or null for unknown.
  int? reportedDurationMs;

  @override
  int? driftMs(int expectedLocalPositionMs) {
    final position = _positionMs;
    if (position == null) return null;
    return position - expectedLocalPositionMs;
  }

  @override
  Future<void> resync(int expectedLocalPositionMs) =>
      seekLocal(expectedLocalPositionMs);
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(milliseconds: 500),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail(reason ?? 'condition not met within $timeout');
}

Future<void> _play(DefaultTimelineClock clock, VoicePool pool) async {
  pool.beginCoordinatedResume();
  try {
    await clock.play();
    await pool.playActiveFromClock();
  } finally {
    pool.endCoordinatedResume();
  }
}
