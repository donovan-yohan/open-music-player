import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:just_audio/just_audio.dart' show LoopMode;
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/click_audition_projection.dart';
import 'package:open_music_player/core/engine/click_auditioner.dart';
import 'package:open_music_player/core/engine/native_playback_backend.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/tempo_automation.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/models/mix_plan.dart';
import 'package:open_music_player/models/stem_edits.dart';
import 'package:open_music_player/models/timeline_clip.dart';
import 'package:open_music_player/models/track_analysis.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_voice.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PlaybackState engine cutover', () {
    test('click audition facade returns the engine-owned lease', () async {
      SharedPreferences.setMockInitialValues({});
      final engine = PlaybackEngine.withClock(
        clock: DefaultTimelineClock(
          now: () => DateTime.utc(2026),
          uiTickInterval: const Duration(hours: 1),
        ),
        voiceFactory: () => FakeVoice('v'),
      );
      final playback = _playbackState(engine: engine);

      final lease = playback.openClickAudition(
        ClickAuditionRequest(
          queueItemId: 'queue-occurrence-7',
          sourceBeatsMs: const [100, 600],
          sourceDownbeatsMs: const [100],
          beatClicksEnabled: false,
          downbeatAccentsEnabled: false,
        ),
      );
      await lease.settled;

      expect(lease.isCurrent, isTrue);
      expect(engine.clickAuditionState.status, ClickAuditionStatus.disabled);
      expect(engine.clickAuditionState.queueItemId, 'queue-occurrence-7');

      await lease.dispose();
      expect(lease.isCurrent, isFalse);
      playback.dispose();
    });

    test('empty queue keeps the configured crossfade facade value', () async {
      SharedPreferences.setMockInitialValues({});
      final playback = _playbackState();
      await playback.applyAudioDefaults(
        const AudioPlaybackDefaults(defaultCrossfadeMs: 3000),
      );
      await playback.playQueue([_track(1, seconds: 10)]);

      await playback.removeFromQueue(0);

      expect(playback.hasTrack, isFalse);
      expect(playback.defaultCrossfadeMs, 3000);
      playback.dispose();
    });

    test('#595 queued ruler seek survives a natural cue crossover', () async {
      SharedPreferences.setMockInitialValues({});
      var now = DateTime.utc(2026);
      final clock = _GateableTimelineClock(now: () => now);
      final playback = _playbackState(
        engine:
            PlaybackEngine(clock: clock, voiceFactory: () => FakeVoice('v')),
      );
      addTearDown(() async {
        playback.dispose();
        await clock.dispose();
      });
      await playback.playMixPlan(
        [_track(1, seconds: 10), _track(2, seconds: 10)],
        _checkpointPlan([0, 10000]),
      );
      final arrangement = playback.snapshot;
      expect(arrangement.currentQueueIndex, 0);
      expect(arrangement.playing, isTrue);
      clock.delayNextSeek();
      final first = playback.seekSessionTimeline(arrangement, 1100);
      await clock.waitForDelayedSeek().timeout(const Duration(seconds: 2));
      final pending = playback.seekSessionTimeline(arrangement, 3471);
      final crossed = playback.snapshotStream.firstWhere(
        (snapshot) => snapshot.currentQueueIndex == 1,
      );
      try {
        now = now.add(const Duration(milliseconds: 11234));
        clock.tickForTest();
        final natural = await crossed.timeout(const Duration(seconds: 2));
        expect(natural.globalPosition.inMilliseconds, 11234);
        expect(natural.cues, same(arrangement.cues));
        expect(natural.playing, isTrue);
        expect(clock.seekCalls.last, 1100);
      } finally {
        clock.releaseDelayedSeek();
        await Future.wait([first, pending]);
      }
      expect(clock.seekCalls.last, 3471);
      expect(playback.timelinePositionMs, 3471);
    });

    for (final change in [
      'newer ruler',
      'selection',
      'geometry',
      'replacement'
    ]) {
      test('#595 queued ruler refuses $change on the same command lane',
          () async {
        SharedPreferences.setMockInitialValues({});
        final clock = _GateableTimelineClock();
        final playback = _playbackState(
          engine:
              PlaybackEngine(clock: clock, voiceFactory: () => FakeVoice('v')),
        );
        addTearDown(() async {
          playback.dispose();
          await clock.dispose();
        });
        await playback.playMixPlan(
          [_track(1, seconds: 10), _track(2, seconds: 10)],
          _checkpointPlan([0, 10000]),
        );
        final arrangement = playback.snapshot;
        clock.delayNextSeek();
        final first = playback.seekSessionTimeline(arrangement, 1100);
        final queued = <Future<void>>[first];
        try {
          await clock.waitForDelayedSeek().timeout(const Duration(seconds: 2));
          // Selection/geometry are already ahead of the ruler at admission;
          // the newer ruler is submitted later and instead retires its intent.
          if (change == 'selection') queued.add(playback.skipToIndex(0));
          if (change == 'geometry') {
            queued.add(playback.setQueueTimelineStartMs(1, 20000,
                snapToDownbeat: false));
          }
          queued.add(playback.seekSessionTimeline(arrangement, 3471));
          if (change == 'newer ruler') {
            queued.add(playback.seekSessionTimeline(arrangement, 6002));
          }
          if (change == 'replacement') {
            queued.add(playback.playQueue([_track(3, seconds: 10)]));
          }
        } finally {
          clock.releaseDelayedSeek();
          await Future.wait(queued);
        }
        expect(clock.seekCalls, isNot(contains(3471)));
        if (change == 'newer ruler') expect(playback.timelinePositionMs, 6002);
        if (change == 'selection') expect(playback.timelinePositionMs, 0);
        if (change == 'replacement') expect(playback.currentItem?.id, '3');
        if (change == 'geometry') {
          expect(playback.timelineClipForQueueIndex(1)?.timelineStartMs, 20000);
        }
      });
    }

    test('#595 reopens the exact authored gap from saved bytes, paused',
        () async {
      SharedPreferences.setMockInitialValues({});
      final store = QueuePersistenceStore();
      final active = _playbackState(persistence: store);
      int? selected;
      try {
        await active.restore();
        await active.playMixPlan(
          [_track(1, seconds: 10), _track(2, seconds: 10)],
          _checkpointPlan([0, 20000]),
        );
        await active.pause();
        final arrived = active.snapshotStream.firstWhere(
          (s) => s.globalPosition.inMilliseconds == 15000,
        );
        await active.seekSessionTimeline(active.snapshot, 15000);
        selected = (await arrived.timeout(const Duration(seconds: 2)))
            .currentQueueIndex;
        expect(active.timelineModel.overlapDepthAt(15000), 0);
        expect(active.timelinePositionMs, 15000);
      } finally {
        active.dispose(); // Flush the ordinary debounced save on close.
      }
      await store.load(); // Drain acknowledgement of the real preference write.
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(QueuePersistenceStore.storageKey);
      expect(raw, isNotNull);
      SharedPreferences.setMockInitialValues(
          {QueuePersistenceStore.storageKey: raw!});

      final clock = _GateableTimelineClock();
      final reopened = _playbackState(
        engine:
            PlaybackEngine(clock: clock, voiceFactory: () => FakeVoice('v')),
      );
      addTearDown(() async {
        reopened.dispose();
        await clock.dispose();
      });
      final published = <PlaybackSnapshot>[];
      final samples = <int>[];
      final snapshots = reopened.snapshotStream.listen(published.add);
      final positions = reopened.timelinePositionMsStream.listen(samples.add);
      addTearDown(snapshots.cancel);
      addTearDown(positions.cancel);
      clock.delayNextSeek();
      final restore = reopened.restore();
      try {
        await clock.waitForDelayedSeek().timeout(const Duration(seconds: 2));
        expect(reopened.queue, isEmpty);
        expect(reopened.timelineModel.clips, isEmpty);
        expect(samples, everyElement(0));
      } finally {
        clock.releaseDelayedSeek();
        await restore;
      }
      expect(reopened.timelinePositionMs, 15000);
      expect(reopened.timelineModel.overlapDepthAt(15000), 0);
      expect(reopened.isPlaying, isFalse);
      expect(clock.playCalls, 0);
      expect(published.where((s) => s.cues.isNotEmpty), isNotEmpty);
      expect(
          published
              .where((s) => s.cues.isNotEmpty)
              .map((s) => (
                    s.globalPosition.inMilliseconds,
                    s.currentQueueIndex,
                    s.playing
                  ))
              .toSet(),
          {(15000, selected, false)});
      expect(samples.where((ms) => ms != 0), isNotEmpty);
      expect(samples.where((ms) => ms != 0), everyElement(15000));
    });

    test(
        '#595 authored shuffle reopens saved nonchronological geometry and Next',
        () async {
      SharedPreferences.setMockInitialValues({});
      final store = QueuePersistenceStore();
      final active = _playbackState(persistence: store);
      addTearDown(active.dispose);
      await active.restore();
      await active.playMixPlan(
        [
          _track(1, seconds: 10),
          _track(2, seconds: 10),
          _track(1, seconds: 10)
        ],
        _checkpointPlan([0, 10000, 20000], trackIds: ['1', '2', '1']),
      );
      await active.pause();
      await active.setShuffleEnabled(true);
      expect(_timelinePlayOrder(active), [0, 2, 1]);
      // The exact accepted Next must not be recreated from the Free layout.
      await active.setQueueTimelineStartMs(1, 30000, snapToDownbeat: false);
      await active.setQueueTimelineStartMs(2, 45000, snapToDownbeat: false);
      await Future<void>.delayed(Duration.zero);
      final accepted = active.snapshot.cues;
      final geometry = {
        for (final cue in accepted) cue.queueItemId: cue.placement
      };
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(QueuePersistenceStore.storageKey);
      expect(raw, isNotNull);
      await active.skipToNext();
      expect(active.snapshot.currentCueId, 'checkpoint-clip-2');
      SharedPreferences.setMockInitialValues(
          {QueuePersistenceStore.storageKey: raw!});

      final reopened = _playbackState();
      addTearDown(reopened.dispose);
      await reopened.restore();
      expect(reopened.shuffleEnabled, isTrue);
      expect(reopened.isPlaying, isFalse);
      expect(reopened.snapshot.cues.map((c) => c.queueItemId),
          accepted.map((c) => c.queueItemId));
      expect({
        for (final cue in reopened.snapshot.cues) cue.queueItemId: cue.placement
      }, geometry);
      await reopened.skipToNext();
      expect(reopened.snapshot.currentCueId, 'checkpoint-clip-2');
    });

    for (final (replace, refuseClose) in [
      (false, false),
      (true, false),
      (true, true)
    ]) {
      test(
          '#595 held prepared checkpoint publishes only after ACK (replace=$replace, refuseClose=$refuseClose)',
          () async {
        final plan = _checkpointPlan([0], trackIds: ['1'], prepared: true);
        final session = MixSession.fromMixPlan(plan: plan, queue: const [
          MediaItem(id: '1', title: 'A', duration: Duration(seconds: 10)),
        ]);
        SharedPreferences.setMockInitialValues({
          QueuePersistenceStore.storageKey: QueueSnapshot(
            tracks: [_track(1, seconds: 10)],
            positionMs: 780,
            session: session,
          ).encode(),
        });
        final clock = _GateableTimelineClock();
        final held = _PreparedHold();
        final native = _PreparedTestBackend()
          ..nextLoad = held
          ..closeRefusals = refuseClose ? 1 : 0;
        final playback = _playbackState(
            engine: PlaybackEngine(
          clock: clock,
          voiceFactory: () => FakeVoice('legacy'),
          nativeBackendFactory: () => native,
        ));
        addTearDown(() async {
          playback.dispose();
          await clock.dispose();
        });
        final projected = <PlaybackSnapshot>[];
        final sub = playback.snapshotStream.listen(projected.add);
        addTearDown(sub.cancel);
        final samples = <int>[];
        final positionSub =
            playback.timelinePositionMsStream.listen(samples.add);
        addTearDown(positionSub.cancel);
        final restore = playback.restore();
        Future<void>? replacement;
        try {
          await held.entered.future.timeout(const Duration(seconds: 2));
          expect(playback.queue, isEmpty);
          expect(playback.usesNativePreparedPlayback, isFalse);
          expect(native.playPositions, isEmpty);
          if (replace) {
            replacement = playback.playQueue([_track(2, seconds: 10)]);
          }
        } finally {
          held.release.complete();
          await restore;
          await replacement;
        }
        expect(native.loads, hasLength(1));
        expect(native.closeCalls, replace ? (refuseClose ? 2 : 1) : 0);
        expect(samples, isNot(contains(2222)));
        expect(native.playPositions, isEmpty);
        final nonempty = projected.where((s) => s.cues.isNotEmpty);
        expect(nonempty, isNotEmpty);
        if (replace) {
          expect(nonempty.map((s) => s.currentMediaItem?.id).toSet(), {'2'});
          expect(playback.currentItem?.id, '2');
          expect(playback.usesNativePreparedPlayback, isFalse);
        } else {
          expect(
              nonempty
                  .map((s) => (
                        s.currentMediaItem?.id,
                        s.globalPosition.inMilliseconds,
                        s.playing
                      ))
                  .toSet(),
              {('1', 780, false)});
          expect(playback.usesNativePreparedPlayback, isTrue);
          expect(clock.playCalls, 0);
        }
      });
    }

    test('#595 older authored snapshot preserves selected trim within overlap',
        () async {
      const items = [
        MediaItem(id: '1', title: 'A', duration: Duration(seconds: 10)),
        MediaItem(id: '2', title: 'B', duration: Duration(seconds: 10)),
      ];
      final session = MixSession.fromMixPlan(
          plan: _checkpointPlan([0, 4000], secondSourceStart: 2000),
          queue: items);
      final old = QueueSnapshot(
        tracks: [_track(1, seconds: 10), _track(2, seconds: 10)],
        currentIndex: 1,
        positionMs: 711,
        session: session,
      );
      final oldWire = old.toJson();
      expect(oldWire, isNot(contains('globalPositionMs')));
      expect(oldWire, isNot(contains('shuffleTraversal')));
      oldWire['session'] = {...session.toJson(), 'schemaVersion': 1};
      SharedPreferences.setMockInitialValues({
        QueuePersistenceStore.storageKey: jsonEncode(oldWire),
      });
      final clock = _GateableTimelineClock();
      final playback = _playbackState(
        engine:
            PlaybackEngine(clock: clock, voiceFactory: () => FakeVoice('v')),
      );
      addTearDown(() async {
        playback.dispose();
        await clock.dispose();
      });
      await playback.restore();
      expect(
          playback.timelineModel.dominantClipAt(4711)?.id, 'checkpoint-clip-0');
      expect(playback.snapshot.currentCueId, 'checkpoint-clip-1');
      expect(playback.position.inMilliseconds, 711);
      expect(playback.timelinePositionMs, 4711);
      expect(playback.isPlaying, isFalse);
      expect(clock.playCalls, 0);
      final duplicate = playback.timelinePositionMsStream.first;
      clock.durationMs = clock.durationMs; // A passive identical paused sample.
      await duplicate.timeout(const Duration(seconds: 2));
      expect(playback.snapshot.currentCueId, 'checkpoint-clip-1');
    });

    for (final badGlobal in [22000, 1000000000, 15000.5, -1]) {
      test('#595 rejects invalid checkpoint global coordinate $badGlobal',
          () async {
        final session = MixSession.fromMixPlan(
            plan: _checkpointPlan([0, 20000]),
            queue: const [
              MediaItem(id: '1', title: 'A', duration: Duration(seconds: 10)),
              MediaItem(id: '2', title: 'B', duration: Duration(seconds: 10)),
            ]);
        final old = QueueSnapshot(
          tracks: [_track(1, seconds: 10), _track(2, seconds: 10)],
          positionMs: 10000,
          session: session,
        );
        SharedPreferences.setMockInitialValues({
          QueuePersistenceStore.storageKey: jsonEncode({
            ...old.toJson(),
            'globalPositionMs': badGlobal,
          }),
        });
        final playback = _playbackState();
        addTearDown(playback.dispose);
        await playback.restore();
        expect(playback.timelinePositionMs, 10000);
        expect(playback.currentIndex, 0);
        expect(playback.position.inMilliseconds, 10000);
        expect(playback.isPlaying, isFalse);
      });
    }

    test('restore rebuilds queue paused at saved index and position', () async {
      SharedPreferences.setMockInitialValues({
        QueuePersistenceStore.storageKey: QueueSnapshot(
          tracks: [_track(1, seconds: 30), _track(2, seconds: 45)],
          currentIndex: 1,
          positionMs: 12000,
        ).encode(),
      });
      final playback = _playbackState();

      await playback.restore();
      await Future<void>.delayed(Duration.zero);

      expect(playback.hasTrack, isTrue);
      expect(playback.currentIndex, 1);
      expect(playback.currentItem?.id, '2');
      expect(playback.position, const Duration(seconds: 12));
      expect(playback.duration, const Duration(seconds: 45));
      expect(playback.isPlaying, isFalse);
      playback.dispose();
    });

    test('restore reapplies persisted shuffle and repeat modes', () async {
      SharedPreferences.setMockInitialValues({
        QueuePersistenceStore.storageKey: QueueSnapshot(
          tracks: [
            _track(1, seconds: 30),
            _track(2, seconds: 30),
            _track(3, seconds: 30),
            _track(4, seconds: 30),
          ],
          currentIndex: 0,
          shuffleEnabled: true,
          loopMode: LoopMode.all,
        ).encode(),
      });
      final playback = _playbackState();

      await playback.restore();
      await Future<void>.delayed(Duration.zero);

      expect(playback.shuffleEnabled, isTrue);
      expect(playback.loopMode, LoopMode.all);
      // shufflePermutation keeps the current item first and guarantees a
      // non-linear upcoming order for more than two tracks.
      final order = _timelinePlayOrder(playback);
      expect(order.first, 0);
      expect(order, isNot([0, 1, 2, 3]));
      expect(order.toSet(), {0, 1, 2, 3});
      playback.dispose();
    });

    test('restore keeps the saved track current when shuffle is reapplied',
        () async {
      SharedPreferences.setMockInitialValues({
        QueuePersistenceStore.storageKey: QueueSnapshot(
          tracks: [
            _track(1, seconds: 30),
            _track(2, seconds: 30),
            _track(3, seconds: 30),
            _track(4, seconds: 30),
          ],
          currentIndex: 2,
          positionMs: 9000,
          shuffleEnabled: true,
          loopMode: LoopMode.all,
        ).encode(),
      });
      final playback = _playbackState();

      await playback.restore();
      await Future<void>.delayed(Duration.zero);

      // Shuffle is reapplied after setQueue, which resets the play order to
      // linear. The permutation has to be built around the restored item, so
      // the saved track stays current and the saved position stays on it —
      // never rebased onto whichever track shuffle put first.
      expect(playback.shuffleEnabled, isTrue);
      expect(playback.loopMode, LoopMode.all);
      expect(playback.currentIndex, 2);
      expect(playback.currentItem?.id, '3');
      expect(playback.position, const Duration(seconds: 9));
      expect(playback.isPlaying, isFalse);
      final order = _timelinePlayOrder(playback);
      expect(order.first, 2);
      expect(order, isNot([0, 1, 2, 3]));
      expect(order.toSet(), {0, 1, 2, 3});
      playback.dispose();
    });

    test('restore keeps shuffle-off queues in linear order', () async {
      SharedPreferences.setMockInitialValues({
        QueuePersistenceStore.storageKey: QueueSnapshot(
          tracks: [
            _track(1, seconds: 30),
            _track(2, seconds: 30),
            _track(3, seconds: 30),
            _track(4, seconds: 30),
          ],
        ).encode(),
      });
      final playback = _playbackState();

      await playback.restore();
      await Future<void>.delayed(Duration.zero);

      expect(playback.shuffleEnabled, isFalse);
      expect(playback.loopMode, LoopMode.off);
      expect(_timelinePlayOrder(playback), [0, 1, 2, 3]);
      playback.dispose();
    });

    test('shuffle and repeat changes are persisted for the next launch',
        () async {
      SharedPreferences.setMockInitialValues({});
      final store = QueuePersistenceStore();
      final playback = _playbackState(persistence: store);
      await playback.restore();
      await playback.playQueue([
        _track(1, seconds: 30),
        _track(2, seconds: 30),
        _track(3, seconds: 30),
      ]);
      await Future<void>.delayed(Duration.zero);

      await playback.toggleShuffle();
      await playback.cycleLoopMode();
      await Future<void>.delayed(Duration.zero);

      final saved = await store.load();
      expect(saved.shuffleEnabled, isTrue);
      expect(saved.loopMode, LoopMode.all);
      playback.dispose();
    });

    test('seeded mode emissions never erase the durable snapshot', () async {
      final stored = QueueSnapshot(
        tracks: [_track(1, seconds: 30), _track(2, seconds: 30)],
        currentIndex: 1,
        positionMs: 9000,
        shuffleEnabled: true,
        loopMode: LoopMode.one,
      );
      SharedPreferences.setMockInitialValues({
        QueuePersistenceStore.storageKey: stored.encode(),
      });
      final store = QueuePersistenceStore();
      final playback = _playbackState(persistence: store);

      // The shuffle/loop subjects replay their seeded "off" values before
      // startup gets to call restore().
      await Future<void>.delayed(Duration.zero);
      final beforeRestore = await store.load();
      expect(beforeRestore.shuffleEnabled, isTrue);
      expect(beforeRestore.loopMode, LoopMode.one);

      await playback.restore();
      await Future<void>.delayed(Duration.zero);

      expect(playback.shuffleEnabled, isTrue);
      expect(playback.loopMode, LoopMode.one);
      final afterRestore = await store.load();
      expect(afterRestore.shuffleEnabled, isTrue);
      expect(afterRestore.loopMode, LoopMode.one);
      playback.dispose();
    });

    test('restore preserves canonical mix-session timing metadata', () async {
      final session = MixSession.fromQueue(
        sessionId: 'session_restore',
        queue: [
          const MediaItem(
            id: '1',
            title: 'Track 1',
            duration: Duration(seconds: 30),
          ),
          const MediaItem(
            id: '2',
            title: 'Track 2',
            duration: Duration(seconds: 45),
          ),
        ],
      ).withPlacementAt(
        1,
        TimelineClip.clamped(
          id: 'ignored',
          trackId: '2',
          sourceDurationMs: 45000,
          sourceStartMs: 5000,
          sourceEndMs: 40000,
          timelineStartMs: 25000,
        ),
      );
      SharedPreferences.setMockInitialValues({
        QueuePersistenceStore.storageKey: QueueSnapshot(
          tracks: [_track(1, seconds: 30), _track(2, seconds: 45)],
          currentIndex: 1,
          positionMs: 12000,
          session: session,
        ).encode(),
      });
      final playback = _playbackState();

      await playback.restore();
      await Future<void>.delayed(Duration.zero);

      final restoredClip = playback.timelineModel.clips[1].placement;
      expect(restoredClip.sourceStartMs, 5000);
      expect(restoredClip.sourceEndMs, 40000);
      expect(restoredClip.timelineStartMs, 25000);
      expect(playback.position, const Duration(seconds: 12));
      expect(playback.timelinePositionMs, 37000);
      expect(playback.isPlaying, isFalse);
      playback.dispose();
    });

    test('legacy authored shuffle keeps layout without inferring traversal',
        () async {
      const starts = [2500, 5000, 0];
      var session = MixSession.fromQueue(
        sessionId: 'authored_shuffle_restore',
        queue: [
          for (var id = 1; id <= 3; id++)
            MediaItem(
                id: '$id',
                title: 'Track $id',
                duration: const Duration(seconds: 2)),
        ],
      );
      for (final (index, ms) in starts.indexed) {
        session = session.withPlacementAt(
            index, session.clips[index].placement.withTimelineStartMs(ms));
      }
      final snapshot = QueueSnapshot(
        tracks: [for (var id = 1; id <= 3; id++) _track(id, seconds: 2)],
        currentIndex: 0,
        positionMs: 400,
        shuffleEnabled: true,
        session: session,
      );
      SharedPreferences.setMockInitialValues({
        QueuePersistenceStore.storageKey: jsonEncode({
          ...snapshot.toJson(),
          'shuffleTraversal': [
            session.clips[2].queueItemId,
            session.clips[2].queueItemId,
            session.clips[1].queueItemId
          ],
        }),
      });
      final playback = _playbackState();
      addTearDown(playback.dispose);
      await playback.restore();
      expect(playback.queue.map((item) => item.id), ['1', '2', '3']);
      // The legacy policy generates a fallback around the selected row. It
      // must not infer [2, 0, 1] from chronology or reflow the saved gaps.
      expect(playback.snapshot.cues.map((cue) => cue.queueIndex), [0, 2, 1]);
      expect(
          playback.snapshot.cues.map((cue) => cue.timelineStart.inMilliseconds),
          [2500, 0, 5000]);
      expect(playback.snapshot.currentCueId, session.clips[0].clipId);
      expect(playback.position.inMilliseconds, 400);
      expect(playback.timelinePositionMs, 2900);
      expect(playback.isPlaying, isFalse);
      expect(playback.shuffleEnabled, isTrue);

      await playback.setShuffleEnabled(false);
      expect(playback.snapshot.cues.map((cue) => cue.queueIndex), [0, 1, 2]);
      expect(
          playback.snapshot.cues.map((cue) => cue.timelineStart.inMilliseconds),
          [0, 2000, 4000]);
    });

    test(
        'checked checkpoint bytes restore nonchronological duplicate traversal',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final active = _playbackState(
          persistence: QueuePersistenceStore(
              prefs: Future.value(prefs),
              accountIdProvider: () async => 'owner'));
      addTearDown(active.dispose);
      await active.restore();
      await active.playQueue([
        _track(1, seconds: 2), // A (physical 0)
        _track(2, seconds: 2), // C (physical 1)
        _track(1, seconds: 2), // B (physical 2, same track as A)
      ]);
      await active.pause();
      await active.setShuffleEnabled(true);
      final [a, b, c] = active.snapshot.cues;
      expect([a.queueIndex, b.queueIndex, c.queueIndex], [0, 2, 1]);
      expect(a.trackId, b.trackId);
      expect(a.queueItemId, isNot(b.queueItemId));
      expect(b.timelineStart.inMilliseconds, 2000);
      await active.setTransitionSnapMode(BeatSnapMode.free);
      await active.setQueueTimelineStartMsByQueueItemId(b.queueItemId, 6000,
          snapToDownbeat: true);
      expect(_timelinePlayOrder(active), [0, 1, 2]);
      expect(active.nextQueueIndexInPlayOrder(0), b.queueIndex);
      expect(active.nextQueueIndexInPlayOrder(b.queueIndex), c.queueIndex);
      await active.skipToNext();
      expect(active.snapshot.currentCueId, b.cueId);
      await active.skipToIndex(a.queueIndex);
      await active.seek(const Duration(milliseconds: 300));
      await active.setLoopMode(LoopMode.all); // Persist the settled cursor.
      await Future<void>.delayed(Duration.zero);
      final expectedOrder = [a.queueItemId, b.queueItemId, c.queueItemId];
      await prefs.reload();
      final raw = prefs.getString(QueuePersistenceStore.storageKey)!;
      final wire = jsonDecode(raw) as Map<String, dynamic>;
      expect(wire['accountId'], 'owner');
      expect(wire['shuffleTraversal'], expectedOrder);
      expect(wire['currentIndex'], 0);
      expect(wire['positionMs'], 300);
      SharedPreferences.setMockInitialValues(
          {QueuePersistenceStore.storageKey: raw});
      final fresh = _playbackState(
          persistence:
              QueuePersistenceStore(accountIdProvider: () async => 'owner'));
      addTearDown(fresh.dispose);
      await fresh.restore();
      expect(fresh.shuffleEnabled, isTrue);
      expect(fresh.transitionSnapMode, BeatSnapMode.free);
      expect(fresh.snapshot.currentCueId, a.cueId);
      expect(fresh.position.inMilliseconds, 300);
      expect(fresh.snapshot.cues.map((cue) => cue.queueItemId), expectedOrder);
      expect(fresh.snapshot.cues.map((cue) => cue.timelineStart.inMilliseconds),
          [0, 6000, 4000]);
      expect(fresh.nextQueueIndexInPlayOrder(0), b.queueIndex);
      expect(fresh.isPlaying, isFalse);
      await fresh.skipToNext();
      expect(fresh.snapshot.currentCueId, b.cueId);
      await fresh.skipToNext();
      expect(fresh.snapshot.currentCueId, c.cueId);
      expect(fresh.isPlaying, isFalse);
    });

    for (final prepared in [false, true]) {
      for (final position in [100, 700]) {
        test(
            'restore commits selected trim and traversal paused '
            '(prepared=$prepared, local=$position)', () async {
          final session =
              _overlapCheckpoint(prepared: prepared, position: position);
          final clock = _GateableTimelineClock();
          final backend = prepared ? _PreparedTestBackend() : null;
          final hold = _PreparedHold();
          backend?.nextLoad = hold;
          if (!prepared) clock.delayNextSeek();
          final engine = PlaybackEngine(
            clock: clock,
            voiceFactory: () => FakeVoice('restore'),
            nativeBackendFactory: backend == null ? null : () => backend,
          );
          final playback = _playbackState(engine: engine);
          final published = <PlaybackSnapshot>[];
          final modes = <(bool, LoopMode)>[];
          final timelinePositions = <int>[];
          final timelineSub =
              playback.timelinePositionMsStream.listen(timelinePositions.add);
          final sub = playback.snapshotStream.listen((snapshot) {
            published.add(snapshot);
            if (snapshot.cues.isNotEmpty) {
              modes.add((playback.shuffleEnabled, playback.loopMode));
            }
          });
          addTearDown(() async {
            await sub.cancel();
            await timelineSub.cancel();
            await playback.stop();
            playback.dispose();
            await clock.dispose();
          });
          final restoring = playback.restore();
          try {
            await (prepared ? hold.entered.future : clock.waitForDelayedSeek())
                .timeout(const Duration(seconds: 3));
            expect(playback.snapshot.cues, isEmpty);
            expect(playback.timelineModel.clips, isEmpty);
            expect(
                published.every((snapshot) => snapshot.cues.isEmpty), isTrue);
          } finally {
            if (prepared) {
              hold.release.complete();
            } else {
              clock.releaseDelayedSeek();
            }
            await restoring;
          }
          await Future<void>.delayed(Duration.zero);
          final b = session.clips[1];
          final installed =
              published.where((snapshot) => snapshot.cues.isNotEmpty);
          expect(installed, isNotEmpty);
          expect(modes, everyElement((true, LoopMode.all)));
          for (final snapshot in installed) {
            expect(snapshot.currentCueId, b.clipId);
            expect(snapshot.currentQueueIndex, 1);
            expect(snapshot.localPosition.inMilliseconds, position);
            expect(snapshot.globalPosition.inMilliseconds, 1500 + position);
            expect(snapshot.cues.map((cue) => cue.queueIndex), [0, 2, 1]);
            expect(snapshot.playing, isFalse);
          }
          expect(playback.snapshot.currentCueId, b.clipId);
          expect(playback.snapshot.currentQueueIndex, 1);
          expect(playback.position.inMilliseconds, position);
          expect(playback.timelinePositionMs, 1500 + position);
          expect(timelinePositions.last, 1500 + position);
          final restored =
              playback.snapshot.cues.singleWhere((c) => c.cueId == b.clipId);
          expect(restored.sourceStart.inMilliseconds, 400);
          expect(restored.sourceEnd.inMilliseconds, 2400);
          expect(playback.shuffleEnabled, isTrue);
          expect(playback.loopMode, LoopMode.all);
          expect(clock.playCalls, 0);
          expect(clock.seekPositions, prepared ? isEmpty : [1500 + position]);
          if (backend != null) {
            expect(backend.loadPositions, [1500 + position]);
            expect(backend.seekPositions, isEmpty);
            expect(backend.playPositions, isEmpty);
          }
        });
      }
    }

    test('replacement during a held prepared restore never publishes it',
        () async {
      final session = _overlapCheckpoint(prepared: true, position: 700);
      final backend = _PreparedTestBackend();
      final hold = backend.nextLoad = _PreparedHold();
      final engine = PlaybackEngine(
        voiceFactory: () => FakeVoice('replacement'),
        nativeBackendFactory: () => backend,
      );
      final playback = _playbackState(engine: engine);
      final installed = <String>[];
      final sub = playback.snapshotStream.listen((snapshot) {
        if (snapshot.cues.isNotEmpty) installed.add(snapshot.sessionId);
      });
      addTearDown(() async {
        await sub.cancel();
        await playback.stop();
        playback.dispose();
      });
      final restoring = playback.restore();
      Future<void>? replacement;
      try {
        await hold.entered.future.timeout(const Duration(seconds: 3));
        replacement = playback.playQueue([_track(99, seconds: 2)]);
        expect(playback.snapshot.cues, isEmpty);
      } finally {
        hold.release.complete();
        await restoring;
        await replacement;
      }
      expect(installed, isNot(contains(session.sessionId)));
      expect(playback.snapshot.cues.single.trackId, '99');
      expect(playback.currentItem!.id, '99');
      expect(playback.shuffleEnabled, isFalse);
      expect(playback.loopMode, LoopMode.off);
      expect(playback.isPlaying, isTrue);
      expect(backend.playPositions, isEmpty);
    });

    for (final refusesReplacement in [false, true]) {
      test(
          'refused prepared restore stays hidden until retirement '
          '(replacement refuses=$refusesReplacement)', () async {
        _overlapCheckpoint(prepared: true, position: 700);
        final clock = _GateableTimelineClock();
        final backend = _PreparedTestBackend()
          ..closeRefusals = refusesReplacement ? 2 : 1;
        final load = backend.nextLoad = _PreparedHold();
        final close = backend.nextClose = _PreparedHold();
        final engine = PlaybackEngine(
          clock: clock,
          voiceFactory: () => FakeVoice('replacement'),
          nativeBackendFactory: () => backend,
        );
        final store = QueuePersistenceStore();
        final playback = _playbackState(engine: engine, persistence: store);
        final incumbent = playback.timelineModel;
        final incarnation = playback.sessionGeneration;
        final saved = (await store.load()).encode();
        final snapshots = <PlaybackSnapshot>[];
        final globals = <int>[], resumedGlobals = <int>[], rawGlobals = <int>[];
        final locals = <Duration>[];
        final items = <String?>[];
        final playing = <bool>[];
        final paused = playback.timelinePositionMsStream
            .listen(resumedGlobals.add)
          ..pause();
        final subscriptions = [
          paused,
          playback.snapshotStream.listen(snapshots.add),
          playback.timelinePositionMsStream.listen(globals.add),
          engine.positionMsStream.listen(rawGlobals.add),
          playback.positionStream.listen(locals.add),
          playback.currentMediaItemStream.listen((item) => items.add(item?.id)),
          playback.playerStateStream
              .listen((state) => playing.add(state.playing)),
        ];
        addTearDown(() async {
          for (final subscription in subscriptions) {
            await subscription.cancel();
          }
          await playback.stop();
          playback.dispose();
          await clock.dispose();
        });

        void expectIncumbent() {
          expect(playback.timelineModel, same(incumbent));
          expect(playback.timelineModel.clips, isEmpty);
          expect(playback.timelinePositionMs, 0);
          expect(playback.position, Duration.zero);
          expect(playback.sessionGeneration, incarnation);
          expect(playback.usesNativePreparedPlayback, isFalse);
          expect(playback.queue, isEmpty);
          expect(playback.currentIndex, isNull);
          expect(playback.currentItem, isNull);
          expect(playback.shuffleEnabled, isFalse);
          expect(playback.loopMode, LoopMode.off);
          expect(playback.signedQueuePlayedOccurrences, isEmpty);
          expect(playback.snapshot.playing, isFalse);
          expect(globals, everyElement(0));
          expect(locals, everyElement(Duration.zero));
          expect(items, everyElement(isNull));
          expect(playing, everyElement(false));
          for (final value in [...snapshots, playback.snapshot]) {
            expect(value.cues, isEmpty);
            expect(value.globalPosition, Duration.zero);
            expect(value.globalDuration, Duration.zero);
            expect(value.currentCueId, isNull);
            expect(value.activeVoiceCount, 0);
            expect(value.playing, isFalse);
          }
          expect(backend.playPositions, isEmpty);
          expect(backend.seekPositions, isEmpty);
          expect(clock.playCalls, 0);
        }

        final restoring = playback.restore();
        Future<Object?>? replacing;
        try {
          await load.entered.future.timeout(const Duration(seconds: 3));
          replacing = playback
              .playQueue([_track(99, seconds: 2)]).then<Object?>((_) => null,
                  onError: (Object error, StackTrace _) => error);
          load.release
              .complete(); // Successful candidate Load, not a load error.
          await restoring;
          if (refusesReplacement) {
            expect(
                await replacing,
                isA<StateError>().having((error) => error.message, 'message',
                    'prepared close refused'));
          } else {
            await close.entered.future.timeout(const Duration(seconds: 3));
          }
          expect(backend.closeCalls, 2);
          expect(backend.closed, isFalse);
          expect(backend.loadPositions, [2200]);
          expect(engine.clock, same(backend.clock));
          expect(engine.model, same(backend.loads.single));
          expect(engine.positionMs, 2200);
          // Witness a late candidate clock sample with Close refused or held.
          backend.clock.reanchor(2300);
          await Future<void>.delayed(Duration.zero);
          expect(rawGlobals, contains(2300));
          expectIncumbent();
          expect((await store.load()).encode(), saved);

          if (!refusesReplacement) {
            // The switch sets the legacy clock before restoring the admitted
            // model and cursor. Close alone does not lift the read mask.
            clock.delayNextSeek();
            close.release.complete();
            try {
              await clock
                  .waitForDelayedSeek()
                  .timeout(const Duration(seconds: 3));
              expect(backend.closed, isTrue);
              expect(engine.clock, same(clock));
              expect(engine.model, same(backend.loads.single));
              expectIncumbent();
            } finally {
              clock.releaseDelayedSeek();
            }
          }
        } finally {
          if (!load.release.isCompleted) load.release.complete();
          if (!close.release.isCompleted) close.release.complete();
          await restoring;
          await replacing;
        }

        if (refusesReplacement) {
          // Neither refusal installed a Queue. A fresh deliberate intent can
          // retire the still-owned backend and start real ordinary playback.
          await playback.playQueue([_track(100, seconds: 2)]);
        } else {
          expect(await replacing, isNull);
        }
        paused.resume();
        await Future<void>.delayed(Duration.zero);
        final successor = refusesReplacement ? '100' : '99';
        expect(backend.closed, isTrue);
        expect(backend.closeCalls, refusesReplacement ? 3 : 2);
        expect(engine.clock, same(clock));
        expect(playback.timelineModel.clips.single.trackId, successor);
        expect(playback.snapshot.currentMediaItem?.id, successor);
        expect(playback.timelinePositionMs, 0);
        expect(playback.isPlaying, isTrue);
        expect(clock.playCalls, 1);
        expect(backend.playPositions, isEmpty);
        expect(backend.seekPositions, isEmpty);
        expect(resumedGlobals, isNotEmpty);
        expect(resumedGlobals, everyElement(0));
        expect(globals, everyElement(0));
        expect(items.whereType<String>().toSet(), {successor});
        expect(
            snapshots.expand((value) => value.cues).map((cue) => cue.trackId),
            everyElement(successor));
      });
    }

    test('restore protects persisted session from seeded emissions', () async {
      final session = MixSession.fromQueue(
        sessionId: 'session_startup_gate',
        queue: [
          const MediaItem(
            id: '1',
            title: 'Track 1',
            duration: Duration(seconds: 30),
          ),
          const MediaItem(
            id: '2',
            title: 'Track 2',
            duration: Duration(seconds: 45),
          ),
        ],
      ).withPlacementAt(
        1,
        TimelineClip.clamped(
          id: 'ignored',
          trackId: '2',
          sourceDurationMs: 45000,
          sourceStartMs: 5000,
          sourceEndMs: 40000,
          timelineStartMs: 25000,
        ),
      );
      final storedSnapshot = QueueSnapshot(
        tracks: [_track(1, seconds: 30), _track(2, seconds: 45)],
        currentIndex: 1,
        positionMs: 12000,
        session: session,
      );
      SharedPreferences.setMockInitialValues({
        QueuePersistenceStore.storageKey: storedSnapshot.encode(),
      });
      final store = QueuePersistenceStore();
      final playback = _playbackState(persistence: store);

      // Queue and index streams emit their seeded empty values before startup
      // calls restore. They must not erase the durable snapshot.
      await Future<void>.delayed(Duration.zero);
      final beforeRestore = await store.load();
      expect(beforeRestore.tracks, hasLength(2));
      expect(beforeRestore.session?.sessionId, 'session_startup_gate');

      await playback.restore();
      await Future<void>.delayed(Duration.zero);

      final afterRestore = await store.load();
      expect(playback.queue.map((item) => item.id), ['1', '2']);
      expect(playback.currentIndex, 1);
      expect(playback.position, const Duration(seconds: 12));
      expect(playback.timelineModel.clips[1].placement.sourceStartMs, 5000);
      expect(afterRestore.tracks, hasLength(2));
      expect(afterRestore.session?.sessionId, 'session_startup_gate');
      expect(afterRestore.session?.clips[1].placement.timelineStartMs, 25000);

      await playback.removeFromQueue(1);
      await playback.removeFromQueue(0);
      await Future<void>.delayed(Duration.zero);

      expect((await store.load()).isEmpty, isTrue);
      playback.dispose();
    });

    test('queue mutation during restore resolve wins and is persisted',
        () async {
      final session = MixSession.fromQueue(
        sessionId: 'session_delayed_restore',
        queue: [
          const MediaItem(
            id: '1',
            title: 'Track 1',
            duration: Duration(seconds: 30),
          ),
          const MediaItem(
            id: '2',
            title: 'Track 2',
            duration: Duration(seconds: 45),
          ),
        ],
      ).withPlacementAt(
        1,
        TimelineClip.clamped(
          id: 'ignored',
          trackId: '2',
          sourceDurationMs: 45000,
          sourceStartMs: 5000,
          sourceEndMs: 40000,
          timelineStartMs: 25000,
        ),
      );
      final store = _ControllableQueuePersistenceStore();
      final signed = _DelayedSignedRequester();
      final playback = _playbackState(
        signedAudioUrlService: signed.service,
        persistence: store,
      );

      final restore = playback.restore();
      await store.waitForLoad();
      store.completeLoad(
        QueueSnapshot(
          tracks: [_track(1, seconds: 30), _track(2, seconds: 45)],
          currentIndex: 1,
          positionMs: 12000,
          session: session,
        ),
      );
      await signed.waitForRequestCount(1);

      final mutation = playback.playQueue([_track(3, seconds: 60)]);
      await signed.waitForRequestCount(2);
      signed.completeRequest(1);
      await mutation;

      expect(playback.queue.map((item) => item.id), ['3']);
      expect(store.savedSnapshots, isEmpty);

      signed.completeRequest(0);
      await restore;
      await Future<void>.delayed(Duration.zero);

      expect(playback.queue.map((item) => item.id), ['3']);
      expect(store.savedSnapshots, isNotEmpty);
      expect(store.savedSnapshots.last.tracks.single['id'], 3);
      expect(store.savedSnapshots.last.session?.sessionId,
          isNot('session_delayed_restore'));
      playback.dispose();
    });

    test('empty restore opens persistence without replaying startup seeds',
        () async {
      final store = _ControllableQueuePersistenceStore();
      final playback = _playbackState(persistence: store);

      final restore = playback.restore();
      await store.waitForLoad();
      store.completeLoad(const QueueSnapshot());
      await restore;

      expect(store.savedSnapshots, isEmpty);

      await playback.playQueue([_track(4, seconds: 30)]);
      await Future<void>.delayed(Duration.zero);

      expect(store.savedSnapshots.last.tracks.single['id'], 4);
      playback.dispose();
    });

    test('restore failure opens persistence for later queue changes', () async {
      final store = _ControllableQueuePersistenceStore();
      final playback = _playbackState(persistence: store);

      final restore = playback.restore();
      await store.waitForLoad();
      store.failLoad(StateError('test load failure'));
      await restore;

      expect(store.savedSnapshots, isEmpty);

      await playback.playQueue([_track(5, seconds: 30)]);
      await Future<void>.delayed(Duration.zero);

      expect(store.savedSnapshots.last.tracks.single['id'], 5);
      playback.dispose();
    });

    test('a failed checkpoint save leaves playback and later saves usable',
        () async {
      SharedPreferences.setMockInitialValues({});
      final store = _ControllableQueuePersistenceStore();
      final playback = _playbackState(
        persistence: store,
        persistenceDebounce: const Duration(hours: 1),
      );
      addTearDown(playback.dispose);
      final restore = playback.restore();
      await store.waitForLoad();
      store.completeLoad(const QueueSnapshot());
      await restore;

      await playback.playQueue([_track(1, seconds: 30)]);
      await Future<void>.delayed(Duration.zero);
      expect(playback.isPlaying, isTrue);
      expect(store.savedSnapshots, isEmpty);

      // Pause flushes immediately. The long debounce keeps unrelated saves out.
      store.nextSaveFailure = StateError('platform rejected the checkpoint');
      await playback.pause();
      await Future<void>.delayed(Duration.zero);
      expect(store.nextSaveFailure, isNull);
      expect(store.savedSnapshots, isEmpty);
      expect(playback.currentItem?.id, '1');
      expect(playback.isPlaying, isFalse);

      await playback.setLoopMode(LoopMode.one);
      await playback.play();
      await Future<void>.delayed(Duration.zero);
      expect(playback.currentItem?.id, '1');
      expect(playback.isPlaying, isTrue);
      await playback.pause();
      await Future<void>.delayed(Duration.zero);
      final accepted = store.savedSnapshots.single;
      expect(accepted.tracks.single['id'], 1);
      expect(accepted.loopMode, LoopMode.one);
    });

    test('rapid queue emissions debounce to one persistence save', () async {
      final store = _ControllableQueuePersistenceStore();
      final playback = _playbackState(
        persistence: store,
        persistenceDebounce: const Duration(milliseconds: 20),
      );

      final restore = playback.restore();
      await store.waitForLoad();
      store.completeLoad(const QueueSnapshot());
      await restore;

      await playback.playQueue([
        _track(1, seconds: 30),
        _track(2, seconds: 30),
        _track(3, seconds: 30),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(store.savedSnapshots, hasLength(1));
      expect(store.savedSnapshots.single.tracks, hasLength(3));
      playback.dispose();
    });

    test('dispose flushes one pending trailing persistence save', () async {
      final store = _ControllableQueuePersistenceStore();
      final playback = _playbackState(
        persistence: store,
        persistenceDebounce: const Duration(hours: 1),
      );

      final restore = playback.restore();
      await store.waitForLoad();
      store.completeLoad(const QueueSnapshot());
      await restore;
      await playback.playQueue([_track(9, seconds: 30)]);

      expect(store.savedSnapshots, isEmpty);
      playback.dispose();

      expect(store.savedSnapshots, hasLength(1));
      expect(store.savedSnapshots.single.tracks.single['id'], 9);
    });

    test('playQueue start index exposes local position and current media item',
        () async {
      final playback = _playbackState();

      await playback.playQueue([
        _track(1, seconds: 30),
        _track(2, seconds: 45),
      ], startIndex: 1);
      await playback.seek(const Duration(seconds: 7));
      await Future<void>.delayed(Duration.zero);

      expect(playback.currentIndex, 1);
      expect(playback.currentItem?.id, '2');
      expect(playback.position, const Duration(seconds: 7));
      expect(playback.duration, const Duration(seconds: 45));
      expect(playback.isPlaying, isTrue);
      playback.dispose();
    });

    test('playMixPlan preserves plan order, geometry, gain, and fades',
        () async {
      final playback = _playbackState();
      final now = DateTime.utc(2026, 8, 24);
      final plan = MixPlan(
        id: 'auto-plan',
        schemaVersion: 1,
        name: 'Auto mix',
        clips: [
          MixPlanClip(
            clipId: 'clip-2',
            queueItemId: 'queue-2',
            trackId: '2',
            sourceStartMs: 0,
            sourceEndMs: 45400,
            timelineStartMs: 0,
            gainDb: -2,
            fadeOutMs: 6000,
          ),
          MixPlanClip(
            clipId: 'clip-1',
            queueItemId: 'queue-1',
            trackId: '1',
            sourceStartMs: 0,
            sourceEndMs: 30000,
            timelineStartMs: 39400,
            fadeInMs: 4000,
          ),
        ],
        summary: const MixPlanSummary(
          clipCount: 2,
          trackIds: ['2', '1'],
          durationMs: 69400,
        ),
        version: 3,
        createdAt: now,
        updatedAt: now,
      );

      await expectLater(
        playback.playMixPlan(
          [_track(1, seconds: 30), _track(2, seconds: 45)],
          plan,
        ),
        throwsFormatException,
      );
      expect(playback.queue, isEmpty);

      await playback.playMixPlan(
        [_track(2, seconds: 45), _track(1, seconds: 30)],
        plan,
      );
      await Future<void>.delayed(Duration.zero);

      expect(playback.queue.map((item) => item.id), ['2', '1']);
      expect(playback.currentIndex, 0);
      expect(playback.currentItem?.id, '2');
      expect(
        playback.snapshot.cues.map((cue) => cue.queueItemId),
        ['queue-2', 'queue-1'],
      );
      expect(playback.timelineClipForQueueIndex(0)?.timelineStartMs, 0);
      expect(playback.timelineClipForQueueIndex(0)?.sourceEndMs, 45400);
      expect(playback.timelineClipForQueueIndex(1)?.timelineStartMs, 39400);

      final outgoing = playback.timelineModel.clips
          .firstWhere((clip) => clip.id == 'clip-2');
      final incoming = playback.timelineModel.clips
          .firstWhere((clip) => clip.id == 'clip-1');
      expect(outgoing.envelope.baseGainDb, -2);
      expect(outgoing.envelope.fadeOutMs, 6000);
      expect(incoming.envelope.fadeInMs, 4000);
      expect(playback.timelineModel.overlapDepthAt(40000), 2);
      playback.dispose();
    });

    test(
        'queue-item playback selects exact current, noncurrent, duplicate, and missing occurrences',
        () async {
      final playback = _playbackState();
      await playback.playQueue([
        _track(1, seconds: 30),
        _track(2, seconds: 45),
        _track(1, seconds: 30),
      ]);
      final cues = playback.snapshot.cues;
      expect(cues, hasLength(3));
      expect(cues.map((cue) => cue.queueIndex), [0, 1, 2]);
      expect(cues.map((cue) => cue.mediaItem.id), ['1', '2', '1']);
      expect(cues.map((cue) => cue.queueItemId).toSet(), hasLength(3));
      expect(
        playback.sourcePositionMsForQueueItemId(cues[0].queueItemId),
        0,
      );
      expect(
        playback.sourcePositionMsForQueueItemId(cues[2].queueItemId),
        isNull,
      );

      await playback.pause();
      expect(
        await playback.playQueueItemByQueueItemId('missing-occurrence'),
        isFalse,
      );
      expect(playback.currentIndex, 0);
      expect(playback.isPlaying, isFalse);

      expect(
        await playback.playQueueItemByQueueItemId(cues[0].queueItemId),
        isTrue,
      );
      expect(playback.currentIndex, 0);
      expect(playback.isPlaying, isTrue);

      await playback.pause();
      expect(
        await playback.playQueueItemByQueueItemId(cues[1].queueItemId),
        isTrue,
      );
      expect(playback.currentIndex, 1);
      expect(playback.currentItem?.id, '2');
      expect(playback.currentItem?.extras?['url'], 'https://example.com/2.mp3');

      await playback.pause();
      expect(
        await playback.playQueueItemByQueueItemId(cues[2].queueItemId),
        isTrue,
      );
      expect(playback.currentIndex, 2);
      expect(playback.currentItem?.id, '1');
      expect(playback.snapshot.cues[2].queueItemId, cues[2].queueItemId);
      expect(playback.snapshot.cues[0].queueItemId, cues[0].queueItemId);
      expect(
        playback.sourcePositionMsForQueueItemId(cues[2].queueItemId),
        0,
      );
      expect(
        playback.sourcePositionMsForQueueItemId(cues[0].queueItemId),
        isNull,
      );
      playback.dispose();
    });

    test('paused current queue occurrence refreshes an expired signed URL',
        () async {
      SharedPreferences.setMockInitialValues({});
      var descriptorCalls = 0;
      final playback = _playbackState(
        signedAudioUrlService:
            SignedAudioUrlService.withRequester((body) async {
          descriptorCalls++;
          final id = (body['trackIds'] as List).cast<int>().single;
          return {
            'urls': [
              {
                'trackId': id,
                'url': 'https://example.com/$id-v$descriptorCalls.mp3',
                'expiresAt': (descriptorCalls == 1
                        ? DateTime.now()
                            .toUtc()
                            .subtract(const Duration(minutes: 1))
                        : DateTime.now().toUtc().add(const Duration(hours: 1)))
                    .toIso8601String(),
              },
            ],
            'unavailable': <Map<String, dynamic>>[],
          };
        }),
      );
      await playback.playQueue([_track(1, seconds: 60)]);
      await playback.seek(const Duration(seconds: 11));
      await playback.pause();
      final queueItemId = playback.snapshot.cues.single.queueItemId;

      expect(
        await playback.playQueueItemByQueueItemId(queueItemId),
        isTrue,
      );

      expect(descriptorCalls, 2);
      expect(playback.isPlaying, isTrue);
      expect(playback.currentIndex, 0);
      expect(playback.position, const Duration(seconds: 11));
      expect(
        playback.currentItem?.extras?['url'],
        'https://example.com/1-v2.mp3',
      );
      expect(playback.snapshot.cues.single.queueItemId, queueItemId);
      playback.dispose();
    });

    test('pause wins while exact queue occurrence selection is pending',
        () async {
      SharedPreferences.setMockInitialValues({});
      final clock = _GateableTimelineClock();
      final playback = _playbackState(
        engine: PlaybackEngine.withClock(
          clock: clock,
          voiceFactory: () => FakeVoice('v'),
        ),
      );
      await playback.playQueue([
        _track(1, seconds: 30),
        _track(2, seconds: 45),
      ]);
      await playback.pause();
      final targetQueueItemId = playback.snapshot.cues[1].queueItemId;
      final playCallsBeforeSelection = clock.playCalls;

      clock.delayNextSeek();
      final pendingSelection =
          playback.playQueueItemByQueueItemId(targetQueueItemId);
      await clock.waitForDelayedSeek();
      final pendingPause = playback.pause();
      clock.releaseDelayedSeek();

      expect(await pendingSelection, isFalse);
      await pendingPause;
      expect(playback.currentIndex, 1);
      expect(playback.isPlaying, isFalse);
      expect(clock.playCalls, playCallsBeforeSelection);
      playback.dispose();
    });

    for (final intent in [
      'seek',
      'local-begin',
      'local-update',
      'local-end',
      'timeline-begin',
      'timeline-update',
      'timeline-end'
    ]) {
      test('$intent invalidates pending recording intent synchronously',
          () async {
        SharedPreferences.setMockInitialValues({});
        final playback = _playbackState();
        await playback.playQueue([_track(1, seconds: 30)]);
        final before = playback.transportCommandGeneration;
        Future<void>? pending;
        switch (intent) {
          case 'seek':
            pending = playback.seek(const Duration(seconds: 2));
          case 'local-begin':
            playback.beginLocalScrub();
          case 'local-update':
            playback.updateLocalScrub(const Duration(seconds: 2));
          case 'local-end':
            pending = playback.endLocalScrub(const Duration(seconds: 2));
          case 'timeline-begin':
            playback.beginTimelineScrub();
          case 'timeline-update':
            playback.updateTimelineScrub(2000);
          case 'timeline-end':
            pending = playback.endTimelineScrub(2000);
        }
        final immediateEpoch = playback.transportCommandGeneration;
        await pending;
        playback.dispose();
        expect(immediateEpoch, greaterThan(before),
            reason:
                'The intent must revoke an old recording lease before queued transport work.');
      });
    }

    test('replacements and skips advance focus transport generation', () async {
      final playback = _playbackState();

      expect(playback.transportCommandGeneration, 0);

      await playback.playQueue([
        _track(1, seconds: 30),
        _track(2, seconds: 45),
      ]);
      expect(playback.transportCommandGeneration, 1);

      await playback.skipToNext();
      expect(playback.transportCommandGeneration, 2);

      await playback.skipToPrevious();
      expect(playback.transportCommandGeneration, 3);

      await playback.skipToIndex(1);
      expect(playback.transportCommandGeneration, 4);

      await playback.playTrack(_track(3, seconds: 20));
      expect(playback.transportCommandGeneration, 5);

      await playback.removeFromQueue(0);
      await playback.playNext(_track(4, seconds: 15));
      expect(playback.transportCommandGeneration, 6);
      playback.dispose();
    });

    test('audio defaults facade reaches the current mix session', () async {
      SharedPreferences.setMockInitialValues({});
      final playback = _playbackState();

      await playback.playQueue([
        _track(1, seconds: 10),
        _track(2, seconds: 10),
      ]);
      await playback.applyAudioDefaults(
        const AudioPlaybackDefaults(defaultCrossfadeMs: 3000),
      );

      expect(playback.defaultCrossfadeMs, 3000);
      expect(playback.timelineModel.clips[1].timelineStartMs, 7000);
      expect(playback.timelineModel.clips[0].envelope.fadeOutMs, 3000);
      playback.dispose();
    });

    for (final newestFirst in [false, true]) {
      test('#477 rapid taps start latest once (newestFirst=$newestFirst)',
          () async {
        SharedPreferences.setMockInitialValues({});
        final signed = _DelayedSignedRequester();
        final clock = _GateableTimelineClock();
        final playback = _playbackState(
          engine: PlaybackEngine.withClock(
              clock: clock, voiceFactory: () => FakeVoice('v')),
          signedAudioUrlService: signed.service,
        );
        addTearDown(playback.dispose);
        final a = playback.playQueue([_track(1, seconds: 60)]);
        await signed.waitForRequestCount(1);
        final b = playback.playTrack(_track(2, seconds: 60));
        await signed.waitForRequestCount(2);
        expect(playback.isPlaying, isFalse);
        expect(playback.isResolvingSignedUrl, isTrue);
        signed.completeRequest(newestFirst ? 1 : 0);
        await (newestFirst ? b : a);
        if (!newestFirst) {
          expect(clock.playCalls, 0);
          expect(playback.isResolvingSignedUrl, isTrue);
        }
        signed.completeRequest(newestFirst ? 0 : 1);
        await Future.wait([a, b]);
        expect(playback.currentItem?.id, '2');
        expect(playback.isPlaying, isTrue);
        expect(clock.playCalls, 1);
        expect(playback.playbackError, isNull);
        expect(playback.isResolvingSignedUrl, isFalse);
      });
    }

    for (final stop in [false, true]) {
      test('#477 cold pending tap cancelled by ${stop ? "stop" : "pause"}',
          () async {
        SharedPreferences.setMockInitialValues({});
        final signed = _DelayedSignedRequester();
        final clock = _GateableTimelineClock();
        final playback = _playbackState(
          engine: PlaybackEngine.withClock(
              clock: clock, voiceFactory: () => FakeVoice('v')),
          signedAudioUrlService: signed.service,
        );
        addTearDown(playback.dispose);
        final pending = playback.playQueue([_track(1, seconds: 60)]);
        await signed.waitForRequestCount(1);
        await (stop ? playback.stop() : playback.pause());
        signed.completeRequest(0);
        await pending;
        expect(clock.playCalls, 0);
        expect(playback.isPlaying, isFalse);
        expect(playback.isResolvingSignedUrl, isFalse);
      });
    }

    for (final stop in [false, true]) {
      test(
          '#477 cancellation during serialized initial clear (${stop ? "stop" : "pause"})',
          () async {
        SharedPreferences.setMockInitialValues({});
        final signed = _DelayedSignedRequester();
        final clock = _GateableTimelineClock();
        final playback = _playbackState(
          engine: PlaybackEngine.withClock(
              clock: clock, voiceFactory: () => FakeVoice('v')),
          signedAudioUrlService: signed.service,
        );
        addTearDown(playback.dispose);
        clock.delayNextSeek();
        final pending = playback.playQueue([_track(1, seconds: 60)]);
        await clock.waitForDelayedSeek();
        final cancellation = stop ? playback.stop() : playback.pause();
        clock.releaseDelayedSeek();
        await Future.wait([pending, cancellation]);
        expect(signed.requests, isEmpty);
        expect(clock.playCalls, 0);
        expect(playback.isPlaying, isFalse);
        expect(playback.isResolvingSignedUrl, isFalse);
      });
    }

    test('#477 expired first descriptor recovers without another tap',
        () async {
      SharedPreferences.setMockInitialValues({});
      final signed = _DelayedSignedRequester();
      final clock = _GateableTimelineClock();
      final playback = _playbackState(
        engine: PlaybackEngine.withClock(
            clock: clock, voiceFactory: () => FakeVoice('v')),
        signedAudioUrlService: signed.service,
      );
      addTearDown(playback.dispose);
      final pending = playback.playQueue([_track(1, seconds: 60)]);
      await signed.waitForRequestCount(1);
      signed.completeRequest(0, expiresAt: DateTime.utc(2000));
      await signed.waitForRequestCount(2);
      signed.completeRequest(1);
      await pending;
      expect(playback.currentItem?.id, '1');
      expect(playback.isPlaying, isTrue);
      expect(clock.playCalls, 1);
      expect(playback.playbackError, isNull);
    });

    test('direct replacement silences old audio while next URL resolves',
        () async {
      SharedPreferences.setMockInitialValues({});
      final signed = _DelayedSignedRequester();
      final playback = _playbackState(signedAudioUrlService: signed.service);

      final firstStart = playback.playQueue([_track(1, seconds: 60)]);
      await signed.waitForRequestCount(1);
      signed.completeRequest(0);
      await firstStart;
      await Future<void>.delayed(Duration.zero);

      expect(playback.currentItem?.id, '1');
      expect(playback.isPlaying, isTrue);

      final replacement = playback.playQueue([_track(2, seconds: 30)]);
      await signed.waitForRequestCount(2);
      await Future<void>.delayed(Duration.zero);

      expect(playback.hasTrack, isFalse);
      expect(playback.currentItem, isNull);
      expect(playback.isPlaying, isFalse);
      expect(playback.isResolvingSignedUrl, isTrue);

      signed.completeRequest(1);
      await replacement;
      await Future<void>.delayed(Duration.zero);

      expect(playback.currentItem?.id, '2');
      expect(playback.position, Duration.zero);
      expect(playback.isPlaying, isTrue);
      playback.dispose();
    });

    test('pause cancels a pending direct replacement autoplay', () async {
      SharedPreferences.setMockInitialValues({});
      final signed = _DelayedSignedRequester();
      final playback = _playbackState(signedAudioUrlService: signed.service);

      final firstStart = playback.playQueue([_track(1, seconds: 60)]);
      await signed.waitForRequestCount(1);
      signed.completeRequest(0);
      await firstStart;
      await Future<void>.delayed(Duration.zero);

      final replacement = playback.playQueue([_track(2, seconds: 30)]);
      await signed.waitForRequestCount(2);
      await playback.pause();

      expect(playback.isResolvingSignedUrl, isFalse);
      expect(playback.isPlaying, isFalse);

      signed.completeRequest(1);
      await replacement;
      await Future<void>.delayed(Duration.zero);

      expect(playback.hasTrack, isFalse);
      expect(playback.currentItem, isNull);
      expect(playback.isPlaying, isFalse);
      playback.dispose();
    });

    test('toggle cancels a pending direct replacement autoplay', () async {
      SharedPreferences.setMockInitialValues({});
      final signed = _DelayedSignedRequester();
      final playback = _playbackState(signedAudioUrlService: signed.service);

      final firstStart = playback.playQueue([_track(1, seconds: 60)]);
      await signed.waitForRequestCount(1);
      signed.completeRequest(0);
      await firstStart;
      await Future<void>.delayed(Duration.zero);

      final replacement = playback.playQueue([_track(2, seconds: 30)]);
      await signed.waitForRequestCount(2);
      await playback.togglePlayPause();

      expect(playback.isResolvingSignedUrl, isFalse);
      expect(playback.isPlaying, isFalse);

      signed.completeRequest(1);
      await replacement;
      await Future<void>.delayed(Duration.zero);

      expect(playback.hasTrack, isFalse);
      expect(playback.currentItem, isNull);
      expect(playback.isPlaying, isFalse);
      playback.dispose();
    });

    test('pause cancels play waiting for a signed URL refresh', () async {
      SharedPreferences.setMockInitialValues({});
      final signed = _DelayedSignedRequester();
      final playback = _playbackState(signedAudioUrlService: signed.service);

      final firstStart = playback.playQueue([_track(1, seconds: 60)]);
      await signed.waitForRequestCount(1);
      signed.completeRequest(
        0,
        expiresAt: DateTime.now().toUtc().add(const Duration(seconds: 30)),
      );
      await firstStart;
      await playback.pause();

      final pendingPlay = playback.play();
      await signed.waitForRequestCount(2);
      await playback.pause();

      signed.completeRequest(1);
      await pendingPlay;
      await Future<void>.delayed(Duration.zero);

      expect(playback.isPlaying, isFalse);
      playback.dispose();
    });

    test('late signed URL refresh cannot replace a newer queue', () async {
      SharedPreferences.setMockInitialValues({});
      final signed = _DelayedSignedRequester();
      final playback = _playbackState(signedAudioUrlService: signed.service);
      addTearDown(playback.dispose);
      final first = playback.playQueue([_track(1, seconds: 60)]);
      await signed.waitForRequestCount(1);
      signed.completeRequest(0,
          expiresAt: DateTime.now().toUtc().add(const Duration(seconds: 30)));
      await first;
      await playback.pause();
      final resuming = playback.play();
      await signed.waitForRequestCount(2);
      final replacement = playback.playQueue([_track(2, seconds: 60)]);
      await signed.waitForRequestCount(3);
      signed.completeRequest(2);
      await replacement;
      final replacementId = playback.snapshot.sessionId;
      signed.completeRequest(1);
      await resuming;
      expect(playback.snapshot.sessionId, replacementId);
      expect(playback.queue.single.id, '2');
    });

    test('signed URL refresh preserves active local position', () async {
      SharedPreferences.setMockInitialValues({});
      var descriptorCalls = 0;
      final playback = _playbackState(
        signedAudioUrlService:
            SignedAudioUrlService.withRequester((body) async {
          descriptorCalls++;
          final id = (body['trackIds'] as List).cast<int>().single;
          return {
            'urls': [
              {
                'trackId': id,
                'url': 'https://example.com/$id-v$descriptorCalls.mp3',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(seconds: 30))
                    .toIso8601String(),
                'codec': descriptorCalls == 1 ? 'unknown' : 'mp3',
                'bitrateKbps': descriptorCalls == 1 ? 1 : 137,
                'sampleRateHz': descriptorCalls == 1 ? 8000 : 44100,
                'channels': descriptorCalls == 1 ? 1 : 2,
              },
            ],
            'unavailable': <Map<String, dynamic>>[],
          };
        }),
      );

      await playback.playQueue([_track(1, seconds: 60)]);
      await playback.seek(const Duration(seconds: 15));
      await playback.play();
      await Future<void>.delayed(Duration.zero);

      expect(descriptorCalls, 2);
      expect(playback.position, const Duration(seconds: 15));
      expect(
        playback.currentItem?.extras?['url'],
        'https://example.com/1-v2.mp3',
      );
      expect(playback.currentItem?.extras?['codec'], 'mp3');
      expect(playback.currentItem?.extras?['bitrateKbps'], 137);
      expect(playback.currentItem?.extras?['sampleRateHz'], 44100);
      expect(playback.currentItem?.extras?['channels'], 2);
      playback.dispose();
    });

    test('analysis refresh preserves active volume-only tempo intent',
        () async {
      SharedPreferences.setMockInitialValues({});
      final playback = _playbackState();

      await playback.playQueue([
        _track(1, seconds: 20),
        _track(2, seconds: 20),
      ]);
      await playback.setQueueTimelineStartMs(
        1,
        12000,
        snapToDownbeat: false,
      );
      await Future<void>.delayed(Duration.zero);

      expect(playback.timelineModel.clips[0].tempo.nativeBpm, isNull);
      expect(playback.timelineModel.clips[1].tempo.nativeBpm, isNull);

      await playback.refreshTrackAnalysis(
        '1',
        _analysis(
          bpm: 100,
          downbeatsMs: [0, 8000, 16000],
          updatedAt: DateTime.utc(2026, 7, 10, 11, 0, 0, 123, 456),
        ),
      );
      await playback.refreshTrackAnalysis(
        '2',
        _analysis(
          bpm: 125,
          downbeatsMs: [0, 8000, 16000],
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final clips = playback.timelineModel.clips;
      expect(clips[0].tempo.nativeBpm, 100);
      expect(clips[1].tempo.nativeBpm, 125);
      expect(clips[1].timelineStartMs, 12000);
      expect(
        playback.queue[0].extras?['analysisUpdatedAt'],
        '2026-07-10T11:00:00.123456Z',
      );
      expect(clips[0].playbackRateAt(12000), 1);
      expect(clips[1].playbackRateAt(12000), 1);
      for (final clip in clips) {
        expect(clip.tempoPolicy, TempoPolicy.volumeOnly);
        expect(clip.rateAutomation.segments, isEmpty);
      }
      expect(playback.currentIndex, 0);
      playback.dispose();
    });

    test(
        'analysis refresh replaces override revision metadata across queue persistence',
        () async {
      SharedPreferences.setMockInitialValues({});
      final playback = _playbackState();
      final oldOverrideUpdatedAt = DateTime.utc(2026, 7, 26, 10);
      final newOverrideUpdatedAt =
          DateTime.utc(2026, 7, 26, 11, 0, 0, 123, 456);
      final summary = {
        'bpm': {'value': 120, 'confidence': 1.0},
        'beat_grid': {
          'bpm': 120,
          'offset_ms': 100,
          'beats_ms': [100, 600, 1100, 1600, 2100],
          'confidence': 1.0,
        },
        'downbeats': {
          'positions_ms': [100, 2100],
          'confidence': 1.0,
        },
      };

      await playback.playQueue([
        {
          ..._track(1, seconds: 20),
          'analysisStatus': 'analyzed',
          'analysisSummary': summary,
          'analysisOverrides': {
            'manual_timing_v2': {
              'schema_version': 2,
              'bpm': 120,
              'beat_anchor_ms': 100,
              'beats_per_bar': 4,
              'downbeat_phase_index': 0,
              'phrase_length_bars': 8,
              'revision': 1,
              'updated_at': oldOverrideUpdatedAt.toIso8601String(),
            },
          },
          'analysisOverrideRevision': 1,
          'analysisOverrideUpdatedAt': oldOverrideUpdatedAt.toIso8601String(),
        },
      ]);

      await playback.refreshTrackAnalysis(
        '1',
        TrackAnalysis.fromJson(
          status: 'analyzed',
          summary: summary,
          overrides: {
            'manual_timing_v2': {
              'schema_version': 2,
              'bpm': 120,
              'beat_anchor_ms': 100,
              'beats_per_bar': 4,
              'downbeat_phase_index': 0,
              'phrase_length_bars': 16,
              'revision': 2,
              'updated_at': newOverrideUpdatedAt.toIso8601String(),
            },
          },
          updatedAt: newOverrideUpdatedAt,
          overrideRevision: 2,
          overrideUpdatedAt: newOverrideUpdatedAt,
        ),
      );

      final refreshed = playback.queue.single;
      expect(refreshed.extras?['analysisOverrideRevision'], 2);
      expect(
        refreshed.extras?['analysisOverrideUpdatedAt'],
        newOverrideUpdatedAt.toIso8601String(),
      );
      expect(
        refreshed.extras,
        isNot(contains('analysis_override_revision')),
      );
      expect(
        refreshed.extras,
        isNot(contains('analysis_override_updated_at')),
      );

      final persisted = mediaItemToPlaybackJson(refreshed);
      expect(persisted['analysisOverrideRevision'], 2);
      expect(
        persisted['analysisOverrideUpdatedAt'],
        newOverrideUpdatedAt.toIso8601String(),
      );
      expect(
        (persisted['analysisOverrides']
            as Map<String, dynamic>)['manual_timing_v2']['schema_version'],
        2,
      );
      expect(
        (persisted['analysisOverrides']
            as Map<String, dynamic>)['manual_timing_v2']['revision'],
        2,
      );

      final restoredSession = MixSession.fromJson(
        MixSession.fromQueue(
          sessionId: 'override_revision_refresh',
          queue: [refreshed],
        ).toJson(),
      );
      expect(restoredSession.clips.single.tempo.overrideRevision, 2);
      expect(restoredSession.clips.single.tempo.phraseLengthBars, 16);
      playback.dispose();
    });

    test(
        'analysis refresh and persisted restore retain clears and generated reset identity',
        () async {
      SharedPreferences.setMockInitialValues({});
      final store = _MemoryQueuePersistenceStore();
      final active = _playbackState(
        persistence: store,
        persistenceDebounce: Duration.zero,
      );
      await active.restore();
      final corrected = TrackAnalysis.fromJson(
        status: 'analyzed',
        summary: const {
          'bpm': {'value': 120, 'confidence': 0.8},
          'beat_grid': {
            'bpm': 120,
            'offset_ms': 100,
            'beats_ms': [100, 600, 1100, 1600, 2100],
            'confidence': 0.8,
          },
          'downbeats': {
            'positions_ms': [100, 2100],
            'confidence': 0.8,
          },
        },
        overrides: const {
          'beat_grid': {'beats_ms': <int>[]},
          'downbeats': <int>[],
        },
      );

      await active.playQueue([_track(1, seconds: 20)]);
      await active.refreshTrackAnalysis('1', corrected);
      await Future<void>.delayed(Duration.zero);

      final activeAnalysis = trackAnalysisFromTrackJson(
        Map<String, dynamic>.from(active.queue.single.extras!),
      )!;
      expect(activeAnalysis.generatedSummary?.beatGrid?.beatsMs, [
        100,
        600,
        1100,
        1600,
        2100,
      ]);
      expect(activeAnalysis.summary?.beatGrid?.beatsMs, isEmpty);
      expect(activeAnalysis.summary?.downbeats?.positionsMs, isEmpty);

      for (var attempt = 0; attempt < 10 && store.snapshot.isEmpty; attempt++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(store.snapshot.isEmpty, isFalse);
      final persistedTrack = store.snapshot.tracks.single;
      expect(
        (persistedTrack['analysisSummary']
            as Map<String, dynamic>)['_omp_summary_contract'],
        {
          'version': 1,
          'projection': 'generated',
        },
      );
      expect(
        (persistedTrack['analysisOverrides']
            as Map<String, dynamic>)['beat_grid']['beats_ms'],
        isEmpty,
      );
      expect(
        (persistedTrack['analysisOverrides']
            as Map<String, dynamic>)['downbeats']['positions_ms'],
        isEmpty,
      );
      active.dispose();

      final restored = _playbackState(persistence: store);
      await restored.restore();
      await Future<void>.delayed(Duration.zero);

      final restoredAnalysis = trackAnalysisFromTrackJson(
        Map<String, dynamic>.from(restored.queue.single.extras!),
      )!;
      expect(restoredAnalysis.generatedSummary?.beatGrid?.beatsMs, [
        100,
        600,
        1100,
        1600,
        2100,
      ]);
      expect(restoredAnalysis.summary?.beatGrid?.beatsMs, isEmpty);
      expect(restoredAnalysis.summary?.downbeats?.positionsMs, isEmpty);

      final reset = TrackAnalysis.fromJson(
        status: restoredAnalysis.status.name,
        summary: restoredAnalysis.generatedSummary?.toJson(),
        overrides: const <String, dynamic>{},
        overridesPresent: true,
      );
      expect(reset.summary?.beatGrid?.beatsMs, [
        100,
        600,
        1100,
        1600,
        2100,
      ]);
      expect(reset.summary?.downbeats?.positionsMs, [100, 2100]);
      restored.dispose();
    });

    test('analysis refresh never puts waveform arrays in media extras',
        () async {
      SharedPreferences.setMockInitialValues({});
      final playback = _playbackState();
      await playback.playQueue([_track(1, seconds: 20)]);

      await playback.refreshTrackAnalysis(
        '1',
        TrackAnalysis.fromJson(
          status: 'analyzed',
          summary: {
            'bpm': {'value': 120},
            'beat_grid': {
              'bpm': 120,
              'beats_ms': [for (var beat = 0; beat < 500; beat++) beat * 500],
            },
            'downbeats': {
              'positions_ms': [
                for (var beat = 0; beat < 200; beat++) beat * 2000,
              ],
            },
            'waveform': {
              'peaks': List<double>.filled(4096, 0.5),
              'rms': List<double>.filled(4096, 0.25),
            },
          },
        ),
      );

      final compact = playback.queue.single.extras?['analysisSummary'] as Map;
      expect(compact, isNot(contains('waveform')));
      expect((compact['beat_grid'] as Map)['beats_ms'], hasLength(128));
      expect((compact['downbeats'] as Map)['positions_ms'], hasLength(64));
      playback.dispose();
    });

    test('analysis refresh keeps the default queue end-to-start', () async {
      SharedPreferences.setMockInitialValues({});
      final playback = _playbackState();

      await playback.playQueue([
        _track(1, seconds: 20),
        _track(2, seconds: 20),
      ]);
      await Future<void>.delayed(Duration.zero);

      expect(playback.timelineModel.clips[1].timelineStartMs, 20000);

      await playback.refreshTrackAnalysis(
        '1',
        _analysis(
          bpm: 120,
          downbeatsMs: [0, 4000, 8000, 12000, 16000],
          hasManualTimingAuthority: true,
        ),
      );
      await playback.refreshTrackAnalysis(
        '2',
        _analysis(
          bpm: 120,
          downbeatsMs: [0, 4000, 8000, 12000, 16000],
          hasManualTimingAuthority: true,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final clips = playback.timelineModel.clips;
      expect(clips[0].tempo.nativeBpm, 120);
      expect(clips[1].tempo.nativeBpm, 120);
      expect(clips[1].timelineStartMs, 20000);
      expect(clips[0].envelope.fadeOutMs, 0);
      expect(clips[1].envelope.fadeInMs, 0);
      playback.dispose();
    });

    test('analysis refresh backfills beat-aware overlap when crossfade is on',
        () async {
      SharedPreferences.setMockInitialValues({});
      final playback = _playbackState();
      await playback.applyAudioDefaults(
        const AudioPlaybackDefaults(defaultCrossfadeMs: 3000),
      );

      await playback.playQueue([
        _track(1, seconds: 20),
        _track(2, seconds: 20),
      ]);
      await Future<void>.delayed(Duration.zero);

      expect(playback.timelineModel.clips[1].timelineStartMs, 17000);

      await playback.refreshTrackAnalysis(
        '1',
        _analysis(
          bpm: 120,
          downbeatsMs: [0, 4000, 8000, 12000, 16000],
          hasManualTimingAuthority: true,
        ),
      );
      await playback.refreshTrackAnalysis(
        '2',
        _analysis(
          bpm: 120,
          downbeatsMs: [0, 4000, 8000, 12000, 16000],
          hasManualTimingAuthority: true,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final clips = playback.timelineModel.clips;
      expect(clips[0].tempo.nativeBpm, 120);
      expect(clips[1].tempo.nativeBpm, 120);
      expect(clips[1].timelineStartMs, 12000);
      expect(clips[0].playbackRateAt(12000), 1);
      expect(clips[1].playbackRateAt(12000), 1);
      playback.dispose();
    });

    test('analysis refresh preserves non-default timeline placement', () async {
      SharedPreferences.setMockInitialValues({});
      final playback = _playbackState();

      await playback.playQueue([
        _track(1, seconds: 20),
        _track(2, seconds: 20),
      ]);
      await playback.setQueueTimelineStartMs(
        1,
        23000,
        snapToDownbeat: false,
      );
      await Future<void>.delayed(Duration.zero);

      await playback.refreshTrackAnalysis(
        '1',
        _analysis(
          bpm: 120,
          downbeatsMs: [0, 4000, 8000, 12000, 16000],
        ),
      );
      await playback.refreshTrackAnalysis(
        '2',
        _analysis(
          bpm: 120,
          downbeatsMs: [0, 4000, 8000, 12000, 16000],
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(playback.timelineModel.clips[1].tempo.nativeBpm, 120);
      expect(playback.timelineModel.clips[1].timelineStartMs, 23000);
      playback.dispose();
    });

    test('cancelled prepared re-selection stays paused and fresh Play loads',
        () async {
      final f = await _PreparedPlayFixture.start();
      addTearDown(f.close);
      await f.playback.seek(const Duration(milliseconds: 1400));
      await f.playback.stop();
      expect(f.engine.usesNativeBackend, isFalse);
      expect(f.engine.positionMs, 1400);
      expect(f.playback.hasUnsupportedStemEdits, isTrue);
      final model = f.engine.model;
      final hold = f.clock.nextPause = _PreparedHold();
      Future<void>? pausing;
      final cancelled = f.playback.play();
      try {
        await hold.entered.future.timeout(const Duration(seconds: 2));
        expect(f.backends, hasLength(1));
        pausing = f.playback.pause();
      } finally {
        hold.release.complete();
        await cancelled;
        await pausing;
      }
      expect(f.backends.expand((b) => b.loads), [model]);
      expect(f.backends.expand((b) => b.playPositions), [0]);
      expect(f.engine.usesNativeBackend, isFalse,
          reason: 'an attached but unprepared backend cannot own Play');
      expect(f.engine.positionMs, 1400);
      expect(f.engine.isPlaying, isFalse);

      await f.playback.play();
      expect(f.backends.expand((b) => b.loads), [model, model]);
      expect(f.backends.expand((b) => b.playPositions), [0, 1400]);
      expect(f.engine.isPlaying, isTrue);
    });

    for (final retire in [false, true]) {
      test('installed prepared Play refuses a held edit; Stop=$retire',
          () async {
        final f = await _PreparedPlayFixture.start();
        addTearDown(f.close);
        await f.playback.pause();
        final backend = f.backends.single;
        final model = f.engine.model;
        final before = f.playback.transportCommandGeneration;
        final hold = backend.nextLoad = _PreparedHold();
        final edit =
            f.playback.setQueueTrimStartMsByQueueItemId('prepared-item', 600);
        Future<void>? stale, stopping;
        try {
          await hold.entered.future.timeout(const Duration(seconds: 2));
          expect(f.engine.model, same(model));
          stale = f.playback.play();
          expect(f.playback.transportCommandGeneration, before + 1);
          if (retire) stopping = f.playback.stop();
        } finally {
          hold.release.complete();
          await edit;
          await stale;
          await stopping;
        }
        expect(f.engine.model, isNot(same(model)));
        expect(f.engine.model.clips.single.placement.sourceStartMs, 600);
        expect(backend.playPositions, [0]);
        expect(f.engine.usesNativeBackend, !retire);
        expect(f.engine.isPlaying, isFalse);
        await f.playback.play();
        expect(f.backends.expand((b) => b.playPositions), hasLength(2));
        expect(f.backends.last.loads.last, same(f.engine.model));
        expect(f.engine.isPlaying, isTrue);
      });
    }

    test('queued hydration preserves advanced transport without engine reload',
        () async {
      SharedPreferences.setMockInitialValues({});
      var now = DateTime.utc(2026);
      final clock = DefaultTimelineClock(
        now: () => now,
        uiTickInterval: const Duration(hours: 1),
      );
      final engine = PlaybackEngine.withClock(
        clock: clock,
        voiceFactory: () => FakeVoice('v'),
      );
      final playback = _playbackState(engine: engine);

      await playback.playQueue([
        _track(1, seconds: 20),
        _track(2, seconds: 20),
      ]);
      await playback.setQueueTimelineStartMs(
        1,
        23000,
        snapToDownbeat: false,
      );
      now = now.add(const Duration(seconds: 5));
      expect(playback.timelinePositionMs, 5000);
      final generation = engine.pool.generation;

      final skip = playback.skipToIndex(1);
      final hydration = playback.refreshTrackAnalyses({
        '1': _analysis(
          bpm: 120,
          downbeatsMs: [0, 4000, 8000, 12000, 16000],
        ),
        '2': _analysis(
          bpm: 120,
          downbeatsMs: [0, 4000, 8000, 12000, 16000],
        ),
      });
      await Future.wait([skip, hydration]);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(playback.currentIndex, 1);
      expect(playback.timelinePositionMs, 23000);
      expect(engine.pool.generation, generation + 1);

      playback.dispose();
    });
  });
}

MixPlan _checkpointPlan(List<int> starts,
    {List<String> trackIds = const ['1', '2'],
    int secondSourceStart = 0,
    bool prepared = false}) {
  final now = DateTime.utc(2026);
  return MixPlan(
    id: 'checkpoint-595',
    schemaVersion: 1,
    version: 1,
    name: 'Authored checkpoint fixture',
    createdAt: now,
    updatedAt: now,
    summary: MixPlanSummary(
        clipCount: starts.length,
        trackIds: trackIds,
        durationMs:
            starts.last + 10000 - (starts.length == 2 ? secondSourceStart : 0)),
    clips: [
      for (final (index, start) in starts.indexed)
        MixPlanClip(
          clipId: 'checkpoint-clip-$index',
          queueItemId: 'checkpoint-item-$index',
          trackId: trackIds[index],
          sourceStartMs: index == 1 ? secondSourceStart : 0,
          sourceEndMs: 10000,
          timelineStartMs: start,
          gainDb: index == 1 ? -12 : 0,
          stemEdits: prepared
              ? StemEdits(
                  channelSet: StemChannelSet.stems5Hybrid,
                  sourceFileHash: 'sha256:${'a' * 64}',
                )
              : null,
        ),
    ],
  );
}

MixSession _overlapCheckpoint({required bool prepared, required int position}) {
  final tracks = [
    _track(1, seconds: 2),
    _track(2, seconds: 3),
    _track(1, seconds: 2)
  ];
  var session = MixSession.fromQueue(
    sessionId: 'overlap_checkpoint',
    queue: [
      for (final track in tracks)
        MediaItem(
            id: '${track['id']}',
            title: '${track['title']}',
            duration: Duration(seconds: track['duration'] as int)),
    ],
  );
  session = session.withPlacementAt(
      1,
      TimelineClip.clamped(
        id: 'ignored',
        trackId: '2',
        sourceDurationMs: 3000,
        sourceStartMs: 400,
        sourceEndMs: 2400,
        timelineStartMs: 1500,
      ));
  if (prepared) {
    for (var i = 0; i < tracks.length; i++) {
      session = session.withStemEditsAt(
          i,
          StemEdits(
            channelSet: StemChannelSet.stems5Hybrid,
            sourceFileHash: 'sha256:${'a' * 64}',
          ));
    }
  }
  SharedPreferences.setMockInitialValues({
    QueuePersistenceStore.storageKey: jsonEncode({
      ...QueueSnapshot(
              tracks: tracks,
              currentIndex: 1,
              positionMs: position,
              shuffleEnabled: true,
              loopMode: LoopMode.all,
              session: session)
          .toJson(),
      'shuffleTraversal': [
        for (final i in [0, 2, 1]) session.clips[i].queueItemId
      ],
    }),
  });
  return session;
}

class _PreparedPlayFixture {
  final clock = _PreparedSelectionClock();
  final backends = <_PreparedTestBackend>[];
  late final engine = PlaybackEngine(
    clock: clock,
    voiceFactory: () => FakeVoice('legacy'),
    nativeBackendFactory: () {
      final backend = _PreparedTestBackend();
      backends.add(backend);
      return backend;
    },
  );
  late final playback = _playbackState(engine: engine);

  static Future<_PreparedPlayFixture> start() async {
    SharedPreferences.setMockInitialValues({});
    final f = _PreparedPlayFixture();
    final now = DateTime.utc(2026);
    await f.playback.playMixPlan(
        [_track(1, seconds: 20)],
        MixPlan(
          id: 'prepared-transport',
          schemaVersion: 1,
          version: 1,
          name: 'Prepared transport',
          createdAt: now,
          updatedAt: now,
          summary: const MixPlanSummary(
              clipCount: 1, trackIds: ['1'], durationMs: 20000),
          clips: [
            MixPlanClip(
              clipId: 'prepared-clip',
              queueItemId: 'prepared-item',
              trackId: '1',
              sourceStartMs: 0,
              sourceEndMs: 20000,
              timelineStartMs: 0,
              stemEdits: StemEdits(
                channelSet: StemChannelSet.stems5Hybrid,
                sourceFileHash: 'sha256:${'a' * 64}',
              ),
            )
          ],
        ));
    expect(f.backends.single.playPositions, [0]);
    expect(f.engine.usesNativeBackend, isTrue);
    return f;
  }

  Future<void> close() async {
    await playback.stop();
    playback.dispose();
    await clock.dispose();
  }
}

class _PreparedHold {
  final entered = Completer<void>();
  final release = Completer<void>();

  Future<void> wait() {
    entered.complete();
    return release.future;
  }
}

class _PreparedSelectionClock extends DefaultTimelineClock {
  _PreparedSelectionClock() : super(now: () => DateTime.utc(2026));

  _PreparedHold? nextPause;

  @override
  Future<void> pause() async {
    final caught = nextPause;
    nextPause = null;
    await caught?.wait();
    await super.pause();
  }
}

// Substitute only the device/decoder boundary, not the engine selector,
// controller lane, Play admission or clock used by the native backend.
class _PreparedTestBackend extends Fake implements NativePlaybackBackend {
  _PreparedTestBackend() {
    clock = NativeTimelineClock(
      readFrames: () => 0,
      startDevice: () {
        expect(loads, isNotEmpty,
            reason: 'Play requires admitted native bytes');
        playPositions.add(clock.positionMs);
      },
      pauseDevice: () {},
      seekTransport: (ms) async {
        seekPositions.add(ms);
        clock.reanchor(ms);
      },
    );
  }

  @override
  late final NativeTimelineClock clock;
  final loads = <TimelineModel>[];
  final loadPositions = <int?>[];
  final playPositions = <int>[];
  final seekPositions = <int>[];
  _PreparedHold? nextLoad, nextClose;
  int closeRefusals = 0, closeCalls = 0;
  bool closed = false;

  @override
  Stream<Object> get errors => const Stream.empty();

  @override
  List<MixClip> get activeClips => loads.isEmpty
      ? const []
      : loads.last.clips.where((c) => c.isActiveAt(clock.positionMs)).toList();

  @override
  void cancelPreparation() {}

  @override
  Future<void> load(TimelineModel model,
      {bool preserveActivePlayback = false,
      Map<String, String> expectedSourceHashes = const {},
      int? initialPositionMs}) async {
    final caught = nextLoad;
    nextLoad = null;
    await caught?.wait();
    expect(model.clips.every((clip) => clip.stemEdits != null), isTrue);
    loads.add(model);
    loadPositions.add(initialPositionMs);
    clock.durationMs = model.durationMs;
    clock.reanchor(initialPositionMs ?? clock.positionMs);
  }

  @override
  Future<void> seek(int globalMs) => clock.seek(globalMs);

  @override
  Future<void> close() async {
    closeCalls++;
    if (closeRefusals > 0) {
      closeRefusals--;
      throw StateError('prepared close refused');
    }
    final caught = nextClose;
    nextClose = null;
    await caught?.wait();
    await clock.dispose();
    closed = true;
  }
}

PlaybackState _playbackState({
  PlaybackEngine? engine,
  SignedAudioUrlService? signedAudioUrlService,
  QueuePersistenceStore? persistence,
  Duration persistenceDebounce = Duration.zero,
}) {
  final playbackEngine = engine ??
      PlaybackEngine.withClock(
        clock: DefaultTimelineClock(
          now: () => DateTime.utc(2026),
          uiTickInterval: const Duration(hours: 1),
        ),
        voiceFactory: () => FakeVoice('v'),
      );
  return PlaybackState(
    playbackEngine,
    signedAudioUrlService: signedAudioUrlService ??
        SignedAudioUrlService.withRequester((body) async {
          final ids = (body['trackIds'] as List).cast<int>();
          return {
            'urls': [
              for (final id in ids)
                {
                  'trackId': id,
                  'url': 'https://example.com/$id.mp3',
                  'expiresAt': DateTime.now()
                      .toUtc()
                      .add(const Duration(days: 1))
                      .toIso8601String(),
                },
            ],
            'unavailable': <Map<String, dynamic>>[],
          };
        }),
    persistence: persistence ?? QueuePersistenceStore(),
    persistenceDebounce: persistenceDebounce,
  );
}

class _DelayedSignedRequester {
  final requests = <_SignedRequest>[];

  late final SignedAudioUrlService service =
      SignedAudioUrlService.withRequester((body) {
    final ids = (body['trackIds'] as List).cast<int>();
    final request = _SignedRequest(ids);
    requests.add(request);
    return request.completer.future;
  });

  Future<void> waitForRequestCount(int count) async {
    for (var attempt = 0; attempt < 20; attempt++) {
      if (requests.length >= count) return;
      await Future<void>.delayed(Duration.zero);
    }
    fail(
        'Timed out waiting for $count signed-url requests; saw ${requests.length}');
  }

  void completeRequest(int index, {DateTime? expiresAt}) {
    final request = requests[index];
    request.completer.complete({
      'urls': [
        for (final id in request.trackIds)
          {
            'trackId': id,
            'url': 'https://example.com/$id.mp3',
            'expiresAt': (expiresAt ??
                    DateTime.now().toUtc().add(const Duration(days: 1)))
                .toIso8601String(),
          },
      ],
      'unavailable': <Map<String, dynamic>>[],
    });
  }
}

class _SignedRequest {
  _SignedRequest(this.trackIds);

  final List<int> trackIds;
  final Completer<Map<String, dynamic>> completer = Completer();
}

class _GateableTimelineClock extends DefaultTimelineClock {
  _GateableTimelineClock({DateTime Function()? now})
      : super(
          now: now ?? (() => DateTime.utc(2026)),
          uiTickInterval: const Duration(hours: 1),
        );

  Completer<void>? _seekStarted;
  Completer<void>? _seekRelease;
  int playCalls = 0;
  final seekCalls = <int>[];
  List<int> get seekPositions => seekCalls;

  void delayNextSeek() {
    _seekStarted = Completer<void>();
    _seekRelease = Completer<void>();
  }

  Future<void> waitForDelayedSeek() => _seekStarted!.future;

  void releaseDelayedSeek() => _seekRelease!.complete();

  @override
  Future<void> play() async {
    playCalls++;
    await super.play();
  }

  @override
  Future<void> seek(int globalMs) async {
    seekCalls.add(globalMs);
    final started = _seekStarted;
    final release = _seekRelease;
    if (started != null && release != null) {
      started.complete();
      await release.future;
      _seekStarted = null;
      _seekRelease = null;
    }
    await super.seek(globalMs);
  }
}

class _ControllableQueuePersistenceStore extends QueuePersistenceStore {
  final Completer<void> _loadStarted = Completer<void>();
  final Completer<QueueSnapshot> _loadResult = Completer<QueueSnapshot>();
  final List<QueueSnapshot> savedSnapshots = <QueueSnapshot>[];
  Object? nextSaveFailure;

  @override
  Future<QueueSnapshot> load() {
    if (!_loadStarted.isCompleted) _loadStarted.complete();
    return _loadResult.future;
  }

  Future<void> waitForLoad() => _loadStarted.future;

  void completeLoad(QueueSnapshot snapshot) => _loadResult.complete(snapshot);

  void failLoad(Object error) => _loadResult.completeError(error);

  @override
  Future<void> save(QueueSnapshot snapshot) async {
    final failure = nextSaveFailure;
    nextSaveFailure = null;
    if (failure != null) throw failure;
    savedSnapshots.add(snapshot);
  }
}

class _MemoryQueuePersistenceStore extends QueuePersistenceStore {
  QueueSnapshot snapshot = const QueueSnapshot();

  @override
  Future<QueueSnapshot> load() async => snapshot;

  @override
  Future<void> save(QueueSnapshot value) async {
    snapshot = value;
  }
}

/// The queue indices ordered by where their clips sit on the mix timeline —
/// i.e. the order the restored queue will actually play in.
List<int> _timelinePlayOrder(PlaybackState playback) {
  final entries = <({int index, int startMs})>[
    for (var index = 0; index < playback.queue.length; index++)
      (
        index: index,
        startMs:
            playback.timelineClipForQueueIndex(index)?.timelineStartMs ?? index,
      ),
  ];
  entries.sort((left, right) => left.startMs.compareTo(right.startMs));
  return [for (final entry in entries) entry.index];
}

Map<String, dynamic> _track(int id, {required int seconds}) => {
      'id': id,
      'title': 'Track $id',
      'artist': 'Artist $id',
      'duration': seconds,
    };

TrackAnalysis _analysis({
  required double bpm,
  required List<int> downbeatsMs,
  DateTime? updatedAt,
  bool hasManualTimingAuthority = false,
}) =>
    TrackAnalysis.fromJson(
      status: 'analyzed',
      summary: {
        'bpm': {'value': bpm, 'confidence': 1.0},
        'beat_grid': {
          'bpm': bpm,
          'confidence': 1.0,
          if (hasManualTimingAuthority)
            'beats_ms': List<int>.generate(40, (index) => index * 500),
        },
        'downbeats': {'positions_ms': downbeatsMs},
      },
      overrides: hasManualTimingAuthority
          ? {
              'manual_timing_v2': {
                'schema_version': 2,
                'beats_per_bar': 4,
                'downbeat_phase_index': 0,
              },
            }
          : null,
      updatedAt: updatedAt,
    );
