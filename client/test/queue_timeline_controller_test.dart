import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/queue_timeline_controller.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/tempo_automation.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/transition_diagnostics.dart';

import 'support/fake_voice.dart';

void main() {
  group('QueueTimelineController', () {
    for (final (removeLast, freshMeasured, label) in [
      (true, false, 'retires with its Queue'),
      (false, false, 'still floors its nonempty Queue'),
      (true, true, 'cannot erase the new Queue’s own measured extent'),
    ]) {
      test('provisional EOF $label', () async {
        final voices = <FakeVoice>[];
        final h = _Harness(voiceFactory: () {
          final voice = FakeVoice('receipt-${voices.length}');
          voices.add(voice);
          return voice;
        });
        addTearDown(h.dispose);
        final c = h.controller;
        MediaItem measuredItem(String id, int durationMs) {
          final item =
              _item(id).copyWith(duration: Duration(milliseconds: durationMs));
          bindMeasuredQueueRendition(item, (
            source: SignedAudioDescriptor(
              trackId: int.parse(id),
              url: item.extras!['url'] as String,
              expiresAt: DateTime.utc(2027),
              sourceDurationMs: durationMs,
            ),
            catalogDuration: const Duration(seconds: 5),
          ));
          return item;
        }

        final measured = measuredItem('41', 5125);
        await c.setDefaultCrossfadeMs(2000);
        await c.setQueue([measured]);
        final oldId = c.session.clips.single.queueItemId;
        expect(c.session.clips.single.provisionalSourceExtent, isTrue);
        expect(c.canPersistQueueGeometry, isFalse);
        final event = c.queueExhaustedStream.first;
        await c.play();
        h.advance(const Duration(milliseconds: 5125));
        final exhausted = await event.timeout(const Duration(seconds: 1));
        expect(c.timelinePositionMs, 5125);
        expect(c.isCurrentRadioExhaustion(exhausted), isTrue);
        c.beginContinuation(exhausted);
        final release = Completer<void>();
        final lateContinuation = release.future.then((_) =>
            c.continueExhaustedQueue(exhausted, [_item('99')],
                stillCurrent: () => true));
        try {
          if (removeLast) await c.removeFromQueue(0);
          final fresh = freshMeasured ? measuredItem('42', 5375) : _item('42');
          final freshUri = Uri.parse(fresh.extras!['url'] as String);
          await c.appendToQueue([fresh]);
          final clip = c.session.clips.last;
          expect(clip.queueItemId, isNot(oldId));
          expect(clip.timelineStartMs, removeLast ? 0 : 5125);
          expect(clip.timelineEndMs,
              freshMeasured ? 5375 : (removeLast ? 5000 : 10125));
          expect(clip.provisionalTimelineStart, !removeLast);
          expect(clip.provisionalSourceExtent, freshMeasured);
          expect(c.canPersistQueueGeometry, removeLast && !freshMeasured);
          expect(c.isCurrentExhaustion(exhausted), !removeLast);
          if (removeLast) {
            release.complete();
            await lateContinuation;
            expect(c.queue, [same(fresh)]);
            expect(c.snapshot.currentQueueIndex, 0);
            expect(c.timelinePositionMs, 0);
            await c.play();
            final voice = voices.singleWhere((voice) => voice.isPlaying);
            expect(voice.loads.last, freshUri);
            expect(voice.currentLocalPositionMs, 0);
            final freshEvent = c.queueExhaustedStream.first;
            h.advance(fresh.duration!);
            final freshExhausted =
                await freshEvent.timeout(const Duration(seconds: 1));
            expect(freshExhausted, isNot(same(exhausted)));
            expect(c.isCurrentRadioExhaustion(freshExhausted), isTrue);
            expect(c.canPersistQueueGeometry, !freshMeasured);
          }
        } finally {
          if (!release.isCompleted) release.complete();
          await lateContinuation;
        }
      });
    }

    test(
        'Queue follow-up: a runtime-refined default stays automatic on later analysis',
        () async {
      final h = _Harness();
      addTearDown(h.dispose);
      final c = h.controller;
      final f = _Harness();
      addTearDown(f.dispose);
      MediaItem timed(String id, int offset, int bpm) => _item(id,
          seconds: 30,
          analysisSummary: _analysisSummary(
              bpm: bpm.toDouble(),
              downbeatsMs: List<int>.generate(
                  15, (i) => offset + (240000 * i / bpm).round())),
          hasManualTimingAuthority: true);
      final a = timed('A', 0, 120);
      final b = timed('B', 125, 112);
      final updated = timed('B', 375, 112);
      await c.setDefaultCrossfadeMs(8000);
      await f.controller.setDefaultCrossfadeMs(8000);
      await c.setQueue([a, b]);
      await f.controller.setQueue([a, updated]);
      final before = c.session.clips[1].timelineStartMs;
      final target = f.controller.session.clips[1].timelineStartMs;
      expect(before, 21875);
      expect(target, 21625);
      final coldUnrefined = MixSession.fromQueue(
              sessionId: 'cold', queue: [a, b], defaultCrossfadeMs: 8000)
          .clips[1]
          .timelineStartMs;
      expect(coldUnrefined, 21883);
      await c.refreshQueueAnalysis(
          (_, captured, live) => identical(captured, b) ? updated : null,
          guard: () => true);
      expect(c.queue[1], same(updated));
      expect(c.session.clips[1].timelineStartMs, target,
          reason:
              'default $before (unrefined $coldUnrefined) must realign to $target');
    });

    for (final perturbation in [
      'none',
      'crossfade setting',
      'Play before final tick'
    ]) {
      test('Queue follow-up: preserve genuine EOF after $perturbation',
          () async {
        final h = _Harness();
        addTearDown(h.dispose);
        final c = h.controller;
        await c.setQueue([_item('42')]);
        await c.play();
        if (perturbation == 'Play before final tick') {
          h.now = h.now.add(const Duration(seconds: 5));
          expect(h.engine.isPlaying, isTrue);
          expect(h.engine.positionMs, 5000);
          await c.play();
          expect(h.engine.isPlaying, isTrue);
          h.advance(Duration.zero);
        } else {
          h.advance(const Duration(seconds: 5));
        }
        await _waitUntil(() =>
            c.snapshot.processingState == ProcessingState.completed &&
            h.engine.activeVoiceCount == 0);
        final before = h.engine.model;
        if (perturbation == 'crossfade setting') {
          await c.setDefaultCrossfadeMs(3000);
          expect(h.engine.model, isNot(same(before)));
          expect(h.engine.model.clips.single.placement,
              before.clips.single.placement);
          expect(h.engine.model.clips.single.rateAutomation,
              before.clips.single.rateAutomation);
          expect(c.snapshot.processingState, ProcessingState.completed);
        }
        expect(h.engine.positionMs, 5000);
        final result = await c.renewQueueItemSource(
            0,
            (live) => (
                  item: live.copyWith(extras: {
                    ...live.extras!,
                    'url': 'https://example.com/renewed.mp3'
                  }),
                  differentRendition: false
                ),
            guard: () => true,
            canPublish: () => true);
        expect(result, isNotNull);
        expect(h.engine.positionMs, 0);
        expect(c.snapshot.currentMediaItem!.extras!['url'],
            'https://example.com/renewed.mp3');
        await c.play();
        expect(h.engine.isPlaying, isTrue);
      });
    }

    for (final offsetMs in [0, 1]) {
      test(
          'Queue follow-up: explicit B at refined default + $offsetMs ms stays authored',
          () async {
        final h = _Harness();
        addTearDown(h.dispose);
        final c = h.controller;
        MediaItem timedB(int offset) => _item('B',
            seconds: 30,
            analysisSummary: _analysisSummary(
                bpm: 112,
                downbeatsMs: List.generate(
                    15, (i) => offset + (240000 * i / 112).round())),
            hasManualTimingAuthority: true);
        final a = _item('A',
            seconds: 30,
            analysisSummary: _analysisSummary(
                bpm: 120, downbeatsMs: List.generate(15, (i) => 2000 * i)),
            hasManualTimingAuthority: true);
        final b = timedB(125);
        final updated = timedB(375);
        await c.setDefaultCrossfadeMs(8000);
        await c.setQueue([a, b]);
        expect(c.session.clips[1].timelineStartMs, 21875);
        await c.setTimelineStartMs(1, 21875 + offsetMs, snapToDownbeat: false);
        final authored = c.session.clips[1].placement;
        await c.refreshQueueAnalysis(
            (_, captured, live) => identical(captured, b) ? updated : null,
            guard: () => true);
        expect(c.queue[1], same(updated));
        expect(c.session.clips[1].placement, authored);
      });
    }

    test(
        'invalid replacement session leaves accepted playback and queue unchanged',
        () async {
      final voices = <_CountingVoice>[];
      final harness = _Harness(voiceFactory: () {
        final voice = _CountingVoice('v${voices.length}');
        voices.add(voice);
        return voice;
      });
      addTearDown(harness.dispose);
      await harness.controller.setQueue([_item('accepted')]);
      await harness.controller.play();
      await harness.controller.seek(const Duration(milliseconds: 750));
      await Future<void>.delayed(Duration.zero);
      final beforeQueue = harness.controller.queue;
      final beforeSession = harness.controller.session;
      final beforeSnapshot = harness.controller.snapshot;
      final beforeModel = harness.engine.model;
      for (final voice in voices) {
        voice.clearInteractionLog();
      }
      final items = [for (var i = 0; i < 5; i++) _item('same')];
      final invalid = _sessionWithStarts(items, [0, 0, 0, 0, 0]);
      await expectLater(harness.controller.setQueue(items, session: invalid),
          throwsStateError);
      expect(harness.controller.queue, same(beforeQueue));
      expect(harness.controller.session, same(beforeSession));
      expect(harness.controller.snapshot, same(beforeSnapshot));
      expect(harness.engine.model, same(beforeModel));
      expect(harness.engine.positionMs, 750);
      expect(harness.engine.isPlaying, isTrue);
      expect(
          voices.every((v) =>
              v.seekLog.isEmpty && v.pauseCount == 0 && v.releaseCount == 0),
          isTrue);
      await harness.controller.setQueue([_item('next')]);
      expect(harness.controller.snapshot.sessionId, 'session_2');
    });

    test('global seek cannot cross a queued replacement of the same mix ID',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final controller = harness.controller;
      final items = [_item('first'), _item('second')];
      final session = _sessionWithStarts(items, [0, 5000], saved: true);
      await controller.setQueue(items, session: session, initialIndex: 1);
      await controller.seekSessionTimeline(controller.snapshot, 2000,
          stillCurrent: () => true);
      expect(harness.engine.positionMs, 2000);
      final shown = controller.snapshot;
      final replacing = controller.setQueue(items, session: session);
      final seek =
          controller.seekSessionTimeline(shown, 7500, stillCurrent: () => true);
      await Future.wait([replacing, seek]);
      expect(harness.engine.positionMs, 0);
    });

    test('global seek cannot cross an in-place placement edit', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final controller = harness.controller;
      final items = [_item('first'), _item('second')];
      final session = _sessionWithStarts(items, [0, 5000], saved: true);
      await controller.setQueue(items, session: session);
      final shown = controller.snapshot;
      final moving =
          controller.setTimelineStartMs(1, 6500, snapToDownbeat: false);
      final seek =
          controller.seekSessionTimeline(shown, 7500, stillCurrent: () => true);
      await Future.wait([moving, seek]);
      expect(controller.snapshot.cues[1].timelineStart.inMilliseconds, 6500);
      expect(harness.engine.positionMs, 0);
    });

    test('global seek cannot use a placement still loading in the voices',
        () async {
      final barrier = _PauseBarrier();
      final harness =
          _Harness(voiceFactory: () => _PauseBarrierVoice('v', barrier));
      addTearDown(harness.dispose);
      final controller = harness.controller;
      final items = [_item('first'), _item('second')];
      final session = _sessionWithStarts(items, [0, 5000], saved: true);
      await controller.setQueue(items, session: session);
      await controller.play();
      final shown = controller.snapshot;
      barrier.arm();
      final moving =
          controller.setTimelineStartMs(0, 1000, snapToDownbeat: false);
      try {
        await barrier.entered.timeout(const Duration(seconds: 2));
        final seek = controller.seekSessionTimeline(shown, 7500,
            stillCurrent: () => true);
        barrier.release();
        await Future.wait([moving, seek]);
        expect(harness.engine.positionMs, 1000);
      } finally {
        barrier.release();
      }
    });

    test('4792423863 authored gap resumes and advances without buffering',
        () async {
      final voices = <FakeVoice>[];
      final harness = _Harness(voiceFactory: () {
        final voice = FakeVoice('v${voices.length}');
        voices.add(voice);
        return voice;
      });
      addTearDown(harness.dispose);
      final controller = harness.controller;
      final items = [_item('A', seconds: 10), _item('B', seconds: 10)];
      await controller.setQueue(items,
          session: _sessionWithStarts(items, [0, 20000], saved: true));
      await controller.seekSessionTimeline(controller.snapshot, 15000,
          stillCurrent: () => true);
      expect(controller.snapshot.playing, isFalse);
      expect(controller.snapshot.globalPosition.inMilliseconds, 15000);
      final loadsAtResume = voices.expand((voice) => voice.loads).length;
      await controller.play(guard: () => true);
      expect(harness.engine.isPlaying, isTrue);

      for (final positionMs in [16000, 17000]) {
        harness.advance(const Duration(seconds: 1));
        await _waitUntil(() =>
            controller.snapshot.globalPosition.inMilliseconds == positionMs);
        expect(harness.clock.isBufferingHeld, isFalse);
        expect(harness.engine.model.activeClipsAt(positionMs), isEmpty);
        expect(harness.engine.activeVoiceCount, 0);
        expect(voices.expand((voice) => voice.loads), hasLength(loadsAtResume));
        expect(controller.snapshot.playing, isTrue);
        expect(controller.snapshot.processingState, ProcessingState.ready);
        final player = await controller.playerStateStream.first;
        expect(player.playing, isTrue);
        expect(player.processingState, ProcessingState.ready);
      }

      harness.advance(const Duration(milliseconds: 3500));
      final incoming = controller.snapshot.cues.last.cueId;
      await _waitUntil(() => harness.engine.hasStartedCue(incoming));
      expect(controller.snapshot.globalPosition.inMilliseconds, 20500);
      expect(controller.snapshot.currentCueId, incoming);
      expect(controller.snapshot.processingState, ProcessingState.ready);
      expect(
          voices.expand((voice) => voice.loads), hasLength(loadsAtResume + 1));
    });

    test('4792423863 demanded overlap still buffers before its Play ACK',
        () async {
      final outgoingVoice = FakeVoice('outgoing');
      final incomingVoice = _DelayedStartVoice('incoming');
      var voiceCreations = 0;
      final harness = _Harness(
          voiceFactory: () => switch (voiceCreations++) {
                0 => outgoingVoice,
                1 => incomingVoice,
                final i => FakeVoice('v$i'),
              });
      addTearDown(harness.dispose);
      final controller = harness.controller;
      final items = [_item('A', seconds: 10), _item('B', seconds: 10)];
      await controller.setQueue(items,
          session: _sessionWithStarts(items, [0, 8000], saved: true));
      final outgoing = controller.snapshot.cues.first.cueId;
      final incoming = controller.snapshot.cues.last.cueId;
      await controller.play(guard: () => true);
      expect(harness.engine.hasStartedCue(outgoing), isTrue);
      try {
        harness.advance(const Duration(milliseconds: 9500));
        await incomingVoice.playStarted.future
            .timeout(const Duration(seconds: 1));
        expect(harness.engine.model.activeClipsAt(9500).map((clip) => clip.id),
            unorderedEquals([outgoing, incoming]));
        expect(controller.snapshot.currentCueId, incoming);
        expect(harness.engine.hasStartedCue(outgoing), isTrue);
        expect(harness.engine.hasStartedCue(incoming), isFalse);
        expect(controller.snapshot.playing, isTrue);
        expect(controller.snapshot.processingState, ProcessingState.buffering);
        expect((await controller.playerStateStream.first).processingState,
            ProcessingState.buffering);
      } finally {
        incomingVoice.acknowledgePlay();
      }
      await _waitUntil(() => harness.engine.hasStartedCue(incoming));
      expect(controller.snapshot.processingState, ProcessingState.ready);
      expect((await controller.playerStateStream.first).processingState,
          ProcessingState.ready);
    });

    test('last queue row finishing early does not complete the arrangement',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final controller = harness.controller;
      final items = [_item('later'), _item('earlier')];
      await controller.setQueue(items,
          initialIndex: 1,
          session: _sessionWithStarts(items, [5000, 0], saved: true));
      await controller.play();
      harness.advance(const Duration(milliseconds: 6000));
      await Future<void>.delayed(Duration.zero);
      await controller.pause();
      expect(controller.snapshot.processingState, ProcessingState.ready);
      expect(controller.snapshot.currentQueueIndex, 0);
      await controller.play();
      expect(harness.engine.positionMs, 6000);
    });

    test('fifth-overlap edit fails explicitly and retains all four instances',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final items = [for (var i = 0; i < 5; i++) _item('same')];
      await harness.controller.setQueue(items,
          session: _sessionWithStarts(items, [0, 0, 0, 0, 5000]));
      await harness.controller.play();
      final beforeSession = harness.controller.session;
      final beforeModel = harness.engine.model;
      await expectLater(
          harness.controller.setTimelineStartMs(4, 0, snapToDownbeat: false),
          throwsStateError);
      expect(harness.controller.session, same(beforeSession));
      expect(harness.engine.model, same(beforeModel));
      expect(harness.engine.model.clips, hasLength(5));
      expect(harness.engine.model.activeClipsAt(0), hasLength(4));
      expect(harness.engine.isPlaying, isTrue);
    });

    test('invalid bulk insertion preserves canonical queue and session',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final items = [for (var i = 0; i < 4; i++) _item('same')];
      final authored = _sessionWithStarts(items, [0, 0, 0, 0]);
      final slow = MixSession(
        sessionId: authored.sessionId,
        transitionSnapMode: BeatSnapMode.free,
        clips: [
          for (final clip in authored.clips)
            MixSessionClip(
              clipId: clip.clipId,
              queueItemId: clip.queueItemId,
              trackId: clip.trackId,
              sourceDurationMs: 5000,
              sourceStartMs: 0,
              sourceEndMs: 5000,
              timelineStartMs: 0,
              playbackRate: 0.5,
            )
        ],
      );
      await harness.controller.setQueue(items, session: slow);
      await harness.controller.play();
      final beforeQueue = harness.controller.queue;
      final beforeSession = harness.controller.session;
      final beforeModel = harness.engine.model;
      await expectLater(
          harness.controller.appendToQueue([_item('extra')]), throwsStateError);
      expect(harness.controller.queue, same(beforeQueue));
      expect(harness.controller.session, same(beforeSession));
      expect(harness.engine.model, same(beforeModel));
      expect(harness.engine.isPlaying, isTrue);
    });

    test('invalid removal reflow leaves playback queue and controls unchanged',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final items = [for (var i = 0; i < 6; i++) _item('same')];
      final slow = MixSession(
        sessionId: 'slow',
        transitionSnapMode: BeatSnapMode.free,
        defaultCrossfadeMs: 2500,
        clips: [
          for (var i = 0; i < items.length; i++)
            MixSessionClip(
              clipId: 'clip-$i',
              queueItemId: 'item-$i',
              trackId: 'same',
              sourceDurationMs: 5000,
              sourceStartMs: 0,
              sourceEndMs: 5000,
              timelineStartMs: i < 4 ? 0 : (i - 3) * 10000,
              playbackRate: 0.5,
            )
        ],
      );
      await harness.controller.setQueue(items, session: slow);
      await harness.controller.play();
      final beforeQueue = harness.controller.queue;
      final beforeSession = harness.controller.session;
      final beforeModel = harness.engine.model;
      await expectLater(
          harness.controller.removeFromQueue(3), throwsStateError);
      expect(harness.controller.queue, same(beforeQueue));
      expect(harness.controller.session, same(beforeSession));
      expect(harness.engine.model, same(beforeModel));
      expect(harness.controller.currentIndex, 0);
      expect(harness.engine.isPlaying, isTrue);
    });

    test(
        'long authored session preserves every repeated recording and empty cue',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final items = [
        for (var i = 0; i < 150; i++) _item('same', seconds: i % 5 == 4 ? 0 : 5)
      ];
      final starts = [for (var i = 0; i < items.length; i++) (i ~/ 5) * 5000];
      await harness.controller
          .setQueue(items, session: _sessionWithStarts(items, starts));
      expect(harness.controller.queue, hasLength(150));
      expect(harness.controller.snapshot.cues, hasLength(150));
      expect(harness.engine.model.clips, hasLength(150));
      expect(harness.engine.model.clips.map((clip) => clip.id).toSet(),
          hasLength(150));
      expect(harness.engine.model.clips.map((clip) => clip.queueItemId).toSet(),
          hasLength(150));
      expect(harness.engine.model.overlapDepthAt(5000), 4);
      expect(harness.engine.durationMs, 150000);
    });

    test(
        'invalid initial session does not start the engine or consume a session ID',
        () async {
      var voiceCreations = 0;
      final harness = _Harness(voiceFactory: () {
        voiceCreations++;
        return FakeVoice('v');
      });
      addTearDown(harness.dispose);
      final items = [for (var i = 0; i < 5; i++) _item('same')];
      final beforeModel = harness.engine.model;
      final beforeSnapshot = harness.controller.snapshot;
      await expectLater(
          harness.controller.setQueue(items,
              session: _sessionWithStarts(items, [0, 0, 0, 0, 0])),
          throwsStateError);
      expect(harness.controller.queue, isEmpty);
      expect(harness.controller.snapshot, same(beforeSnapshot));
      expect(harness.engine.model, same(beforeModel));
      expect(voiceCreations, 0);
      await harness.controller.setQueue([_item('valid')]);
      expect(harness.controller.snapshot.sessionId, 'session_1');
    });

    test('invalid trim expansion leaves accepted source range unchanged',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final items = [
        _item('long', seconds: 10),
        for (var i = 0; i < 4; i++) _item('same')
      ];
      var authored = _sessionWithStarts(items, [0, 5000, 5000, 5000, 5000]);
      authored = authored.withPlacementAt(
          0,
          authored.clips[0].placement
              .withSourceRange(sourceStartMs: 0, sourceEndMs: 5000));
      await harness.controller.setQueue(items, session: authored);
      final beforeSession = harness.controller.session;
      final beforeModel = harness.engine.model;
      await expectLater(
          harness.controller.setSourceEndMs(0, 10000), throwsStateError);
      expect(harness.controller.session, same(beforeSession));
      expect(harness.engine.model, same(beforeModel));
      expect(harness.controller.session.clips.first.sourceEndMs, 5000);
    });

    test('queue projection and skip boundaries stay sequential', () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item('1'),
        _item('2'),
        _item('3'),
      ], initialIndex: 1);

      expect(harness.controller.currentIndex, 1);
      expect(harness.engine.model.clips.map((clip) => clip.queueItemId), [
        'session_1_item_0',
        'session_1_item_1',
        'session_1_item_2',
      ]);
      expect(harness.engine.model.clips.map((clip) => clip.id), [
        'session_1_clip_0',
        'session_1_clip_1',
        'session_1_clip_2',
      ]);
      expect(harness.engine.positionMs, 5000);

      await harness.controller.skipToPrevious();
      expect(harness.controller.currentIndex, 0);
      expect(harness.engine.positionMs, 0);

      await harness.controller.seek(const Duration(seconds: 2));
      await harness.controller.skipToPrevious();
      expect(harness.controller.currentIndex, 0);
      expect(harness.engine.positionMs, 0);

      await harness.dispose();
    });

    test('setQueue creates a canonical replacement session snapshot', () async {
      final harness = _Harness();
      await harness.controller.setQueue([_item('a')]);
      await harness.controller.play();

      final firstSession = harness.controller.snapshot.sessionId;
      expect(harness.controller.snapshot.currentMediaItem?.id, 'a');
      expect(harness.engine.model.clips.single.trackId, 'a');

      await harness.controller.setQueue([_item('b', seconds: 7)]);
      await Future<void>.delayed(Duration.zero);

      final snapshot = harness.controller.snapshot;
      expect(snapshot.sessionId, isNot(firstSession));
      expect(snapshot.currentMediaItem?.id, 'b');
      expect(snapshot.currentQueueIndex, 0);
      expect(snapshot.localPosition, Duration.zero);
      expect(snapshot.localDuration, const Duration(seconds: 7));
      expect(snapshot.globalPosition, Duration.zero);
      expect(snapshot.globalDuration, const Duration(seconds: 7));
      expect(snapshot.cues.single.cueId, '${snapshot.sessionId}_clip_0');
      expect(harness.engine.model.clips.map((clip) => clip.trackId), ['b']);
      expect(
          harness.engine.model.clips.single.id, '${snapshot.sessionId}_clip_0');

      await harness.dispose();
    });

    test('live crossfade update protects every sounding overlap clip',
        () async {
      final harness = _Harness();
      await harness.controller.setDefaultCrossfadeMs(3000);
      await harness.controller.setQueue([
        _item('1', seconds: 10),
        _item('2', seconds: 10),
        _item('3', seconds: 10),
      ]);
      await harness.controller.play();
      await harness.controller.seek(const Duration(seconds: 8));

      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        [0, 7000, 14000],
      );
      expect(harness.controller.currentIndex, 0);
      expect(harness.engine.model.activeClipsAt(8000), hasLength(2));

      await harness.controller.setDefaultCrossfadeMs(5000);

      expect(harness.controller.currentIndex, 0);
      expect(harness.engine.positionMs, 8000);
      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        [0, 7000, 12000],
      );
      expect(harness.engine.model.activeClipsAt(8000), hasLength(2));
      expect(harness.engine.model.clips[0].envelope.fadeOutMs, 3000);
      expect(harness.engine.model.clips[1].envelope.fadeInMs, 3000);
      expect(harness.engine.model.clips[1].envelope.fadeOutMs, 5000);
      expect(harness.engine.model.clips[2].envelope.fadeInMs, 5000);

      await harness.dispose();
    });

    test('live crossfade increase defers a newly elapsed transition', () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item('1', seconds: 10),
        _item('2', seconds: 10),
        _item('3', seconds: 10),
      ]);
      await harness.controller.play();
      await harness.controller.seek(
        const Duration(milliseconds: 8500),
      );

      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        [0, 10000, 20000],
      );
      expect(harness.engine.model.activeClipsAt(8500), hasLength(1));

      await harness.controller.setDefaultCrossfadeMs(3000);

      expect(harness.engine.positionMs, 8500);
      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        [0, 10000, 17000],
      );
      expect(harness.engine.model.activeClipsAt(8500), hasLength(1));
      expect(harness.engine.model.clips[0].envelope.fadeOutMs, 0);
      expect(harness.engine.model.clips[1].envelope.fadeInMs, 0);
      expect(harness.engine.model.clips[1].envelope.fadeOutMs, 3000);
      expect(harness.engine.model.clips[2].envelope.fadeInMs, 3000);

      await harness.controller.setDefaultCrossfadeMs(5000);

      expect(harness.engine.positionMs, 8500);
      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        [0, 10000, 15000],
      );
      expect(harness.engine.model.activeClipsAt(8500), hasLength(1));
      expect(harness.engine.model.clips[0].envelope.fadeOutMs, 0);
      expect(harness.engine.model.clips[1].envelope.fadeInMs, 0);
      expect(harness.engine.model.clips[1].envelope.fadeOutMs, 5000);
      expect(harness.engine.model.clips[2].envelope.fadeInMs, 5000);

      await harness.dispose();
    });

    test('shuffled live update defers placement reflow', () async {
      final harness = _Harness();
      await harness.controller.setDefaultCrossfadeMs(3000);
      await harness.controller.setQueue([
        _item('1', seconds: 10),
        _item('2', seconds: 10),
        _item('3', seconds: 10),
      ]);
      await harness.controller.setShuffleMode(true);
      final placementsBefore = [
        for (final clip in harness.controller.session.clips)
          clip.timelineStartMs,
      ];

      await harness.controller.setDefaultCrossfadeMs(5000);

      expect(harness.controller.shuffleEnabled, isTrue);
      expect(harness.controller.session.defaultCrossfadeMs, 5000);
      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        placementsBefore,
      );

      await harness.dispose();
    });

    for (final authored in [false, true]) {
      test('shuffled analysis refresh follows C/A/B (authored A: $authored)',
          () async {
        final harness = _Harness();
        addTearDown(harness.dispose);
        final controller = harness.controller;
        final timing = _analysisSummary(
            bpm: 120, downbeatsMs: [0, 4000, 8000, 12000, 16000]);
        final a = _item('A', seconds: 20);
        final b = _item('B', seconds: 20);
        final c = _item('C',
            seconds: 20,
            analysisSummary: timing,
            hasManualTimingAuthority: true);
        final analyzedA = _item('A',
            seconds: 20,
            analysisSummary: timing,
            hasManualTimingAuthority: true);
        await controller.setDefaultCrossfadeMs(3000);
        await controller.setQueue([b, c], initialIndex: 1);
        await controller.seek(const Duration(seconds: 8));
        await controller.setShuffleMode(true);
        // With two rows Shuffle keeps C first. Inserting A before the physical
        // B also inserts it before B in play order, without reshuffling C.
        await controller.insertIntoQueue(0, a);
        expect(controller.queue, [same(a), same(b), same(c)]);
        expect(controller.snapshot.cues.map((cue) => cue.trackId),
            ['C', 'A', 'B']);
        expect(controller.session.clips.map((clip) => clip.timelineStartMs),
            [17000, 34000, 0]);
        if (authored) {
          await controller.setTimelineStartMs(0, 15000, snapToDownbeat: false);
          expect(controller.session.clipAt(0)!.timelineStartMs, 15000);
        }
        final before =
            controller.session.clips.map((clip) => clip.placement).toList();
        await controller.seek(const Duration(milliseconds: 2400));
        await controller.play();
        await controller.refreshQueueAnalysis(
            (_, captured, live) => identical(captured, a) ? analyzedA : null,
            guard: () => true);

        expect(controller.queue, [same(analyzedA), same(b), same(c)]);
        expect(controller.snapshot.cues.map((cue) => cue.trackId),
            ['C', 'A', 'B']);
        expect(controller.session.clipAt(0)!.tempo.nativeBpm, 120);
        expect(controller.session.clipAt(1)!.tempo.nativeBpm, isNull);
        expect(controller.currentIndex, 2);
        expect(controller.livePosition, const Duration(milliseconds: 2400));
        expect(harness.engine.positionMs, 2400);
        expect(harness.engine.isPlaying, isTrue);
        if (authored) {
          expect(
              controller.session.clips.map((clip) => clip.placement), before);
        } else {
          expect(controller.session.clips.map((clip) => clip.timelineStartMs),
              [12000, 29000, 0]);
          expect(harness.engine.model.clips.map((clip) => clip.timelineStartMs),
              [0, 12000, 29000]);
        }
      });
    }

    test(
      'shuffle keeps current item in place and reorders upcoming clips',
      () async {
        final harness = _Harness();
        await harness.controller.setQueue([
          _item('1'),
          _item('2'),
          _item('3'),
        ], initialIndex: 1);

        await harness.controller.setShuffleMode(true);

        expect(harness.controller.shuffleEnabled, isTrue);
        expect(harness.controller.currentIndex, 1);
        expect(harness.controller.currentMediaItem?.id, '2');
        expect(harness.controller.canSkipNext, isTrue);
        expect(harness.controller.canSkipPrevious, isFalse);
        expect(
          harness.engine.model.clips.first.queueItemId,
          'session_1_item_1',
        );
        expect(harness.engine.model.clips.map((clip) => clip.queueItemId), [
          'session_1_item_1',
          'session_1_item_2',
          'session_1_item_0',
        ]);

        await harness.dispose();
      },
    );

    test('ordinary replacement starts the live Shuffle traversal at selection',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final controller = harness.controller;
      await controller.setQueue([_item('old')]);
      await controller.setShuffleMode(true);
      await controller
          .setQueue([_item('a'), _item('b'), _item('c')], initialIndex: 2);

      expect(controller.shuffleEnabled, isTrue);
      expect(controller.currentMediaItem?.id, 'c');
      final next = controller.nextQueueIndexInPlayOrder(2);
      expect(next, anyOf(0, 1));
      expect(controller.timelineModel.clips.first.placement.trackId, 'c');
      await controller.skipToNext();
      expect(controller.currentMediaItem?.id, controller.queue[next!].id);
    });

    test('handback retirement sees the committed cursor, model and traversal',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final controller = harness.controller;
      await controller.setQueue([_item('a'), _item('b'), _item('c')],
          initialIndex: 1, initialPosition: const Duration(seconds: 3));
      await controller.setShuffleMode(true);
      final saved = controller.timelinePositionMs;
      final order = controller.checkpointShuffleTraversal;
      final loan = await controller.captureQueueForMixPreview();
      late int preview;
      await controller.installMixPreviewQueue([_item('preview')],
          guard: () => true, onInstall: (incarnation) => preview = incarnation);
      expect(controller.timelinePositionMs, isNot(saved));
      var installed = false;
      final seen = <Object?>[];
      final retired = controller.queueRetirements.listen((incarnation) {
        if (incarnation != preview) return;
        seen.addAll([
          installed,
          controller.queue.map((item) => item.id).toList(),
          controller.timelineModel.clips
              .map((clip) => clip.placement.trackId)
              .toSet(),
          controller.timelinePositionMs,
          controller.checkpointShuffleTraversal,
        ]);
      });
      addTearDown(retired.cancel);
      expect(
        await controller.returnQueueFromMixPreview(loan,
            installedIncarnation: preview,
            guard: () => true,
            installedCurrent: () => installed,
            onInstall: () => installed = true),
        isTrue,
      );
      expect(seen, [
        true,
        ['a', 'b', 'c'],
        {'a', 'b', 'c'},
        saved,
        order
      ]);
    });

    test('shuffle skip capability follows play order, not queue index',
        () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item('1'),
        _item('2'),
        _item('3'),
      ], initialIndex: 2);

      expect(harness.controller.canSkipNext, isFalse);
      await harness.controller.setShuffleMode(true);

      expect(harness.controller.currentIndex, 2);
      expect(harness.controller.canSkipNext, isTrue);
      expect(harness.controller.canSkipPrevious, isFalse);

      await harness.dispose();
    });

    test('nextQueueIndexInPlayOrder answers play order, not queue order',
        () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item('1'),
        _item('2'),
        _item('3'),
      ], initialIndex: 2);

      expect(harness.controller.nextQueueIndexInPlayOrder(0), 1);
      expect(harness.controller.nextQueueIndexInPlayOrder(2), isNull);
      expect(harness.controller.nextQueueIndexInPlayOrder(9), isNull);

      await harness.controller.setShuffleMode(true);

      // The last queue index still has a successor once play order stops
      // tracking queue order, which is the whole reason callers must ask.
      expect(harness.controller.nextQueueIndexInPlayOrder(2), isNotNull);
      expect(harness.controller.nextQueueIndexInPlayOrder(2), isNot(2));

      await harness.dispose();
    });

    test(
      'previous capability is loop-independent and follows shuffled play order',
      () async {
        final harness = _Harness();
        await harness.controller.setQueue([_item('only')]);
        await harness.controller.setLoopMode(LoopMode.all);

        expect(harness.controller.canSkipPrevious, isTrue);
        expect(harness.controller.hasPreviousInPlayOrder, isFalse);

        await harness.controller.setQueue([
          _item('0'),
          _item('1'),
          _item('2'),
        ], initialIndex: 1);
        await harness.controller.setShuffleMode(true);
        await harness.controller.skipToIndex(0);

        expect(harness.controller.currentIndex, 0);
        expect(harness.controller.hasPreviousInPlayOrder, isTrue);

        await harness.dispose();
      },
    );

    test(
      'insert, remove, skipToIndex, and loop mode update playback model',
      () async {
        final harness = _Harness();
        await harness.controller.setQueue([_item('1'), _item('3')]);
        await harness.controller.insertIntoQueue(1, _item('2'));

        expect(harness.controller.queue.map((item) => item.id), [
          '1',
          '2',
          '3',
        ]);
        await harness.controller.skipToIndex(2);
        expect(harness.controller.currentIndex, 2);
        expect(harness.engine.positionMs, 10000);

        await harness.controller.setLoopMode(LoopMode.all);
        await harness.controller.skipToNext();
        expect(harness.controller.currentIndex, 0);

        await harness.controller.removeFromQueue(0);
        expect(harness.controller.queue.map((item) => item.id), ['2', '3']);
        expect(harness.controller.currentIndex, 0);

        await harness.controller.removeFromQueue(0);
        await harness.controller.removeFromQueue(0);
        expect(harness.controller.queue, isEmpty);
        expect(harness.engine.isPlaying, isFalse);
        expect(harness.controller.snapshot.cues, isEmpty);
        expect(harness.controller.snapshot.currentMediaItem, isNull);
        expect(harness.controller.snapshot.playing, isFalse);

        await harness.controller.setQueue([_item('z')]);
        await harness.controller.play();
        expect(harness.engine.isPlaying, isTrue);
        await harness.controller.setQueue(const []);
        expect(harness.engine.isPlaying, isFalse);
        expect(harness.controller.snapshot.cues, isEmpty);
        await harness.dispose();
      },
    );

    test('future insert preserves the active playing voice', () async {
      final voices = <_CountingVoice>[];
      final harness = _Harness(
        voiceFactory: () {
          final voice = _CountingVoice('v${voices.length}');
          voices.add(voice);
          return voice;
        },
      );
      await harness.controller.setQueue([_item('1')]);
      await harness.controller.play();

      final currentVoice = voices.first;
      currentVoice.clearInteractionLog();
      await harness.controller.insertIntoQueue(1, _item('2'));

      expect(harness.controller.queue.map((item) => item.id), ['1', '2']);
      expect(harness.controller.currentIndex, 0);
      expect(harness.engine.model.clips.map((clip) => clip.queueItemId), [
        'session_1_item_0',
        'session_1_item_1',
      ]);
      expect(currentVoice.isPlaying, isTrue);
      expect(currentVoice.pauseCount, 0);
      expect(currentVoice.seekLog, isEmpty);
      expect(currentVoice.releaseCount, 0);

      await harness.dispose();
    });

    test('future remove preserves the active playing voice', () async {
      final voices = <_CountingVoice>[];
      final harness = _Harness(
        voiceFactory: () {
          final voice = _CountingVoice('v${voices.length}');
          voices.add(voice);
          return voice;
        },
      );
      await harness.controller.setQueue([
        _item('1'),
        _item('2'),
        _item('3'),
      ]);
      await harness.controller.play();

      final currentVoice = voices.first;
      currentVoice.clearInteractionLog();
      await harness.controller.removeFromQueue(1);

      expect(harness.controller.queue.map((item) => item.id), ['1', '3']);
      expect(harness.controller.currentIndex, 0);
      expect(harness.engine.model.clips.map((clip) => clip.queueItemId), [
        'session_1_item_0',
        'session_1_item_2',
      ]);
      expect(currentVoice.isPlaying, isTrue);
      expect(currentVoice.pauseCount, 0);
      expect(currentVoice.seekLog, isEmpty);
      expect(currentVoice.releaseCount, 0);

      await harness.dispose();
    });

    test('pitch mode update preserves the active playing voice', () async {
      final voices = <_CountingVoice>[];
      final harness = _Harness(
        voiceFactory: () {
          final voice = _CountingVoice('v${voices.length}');
          voices.add(voice);
          return voice;
        },
      );
      await harness.controller.setQueue([_item('1')]);
      await harness.controller.play();

      final currentVoice = voices.first;
      currentVoice.clearInteractionLog();
      await harness.controller.setPitchMode(0, pitchModeFollowTempo);

      expect(harness.controller.session.clips.single.pitchMode,
          pitchModeFollowTempo);
      expect(harness.controller.snapshot.cues.single.pitchMode,
          pitchModeFollowTempo);
      expect(harness.engine.model.clips.single.rateAutomation.pitchMode,
          pitchModeFollowTempo);
      expect(currentVoice.isPlaying, isTrue);
      expect(currentVoice.pauseCount, 0);
      expect(currentVoice.seekLog, isEmpty);
      expect(currentVoice.releaseCount, 0);

      await harness.dispose();
    });

    test('session timeline edits rebuild the live mix with crossfades',
        () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item('1', seconds: 10),
        _item('2', seconds: 10),
      ]);

      await harness.controller.setTimelineStartMs(1, 8000);

      expect(harness.engine.model.clips[0].timelineEndMs, 10000);
      expect(harness.engine.model.clips[0].envelope.fadeOutMs, 2000);
      expect(harness.engine.model.clips[1].timelineStartMs, 8000);
      expect(harness.engine.model.clips[1].envelope.fadeInMs, 2000);
      expect(
        harness.controller.snapshot.globalDuration,
        const Duration(seconds: 18),
      );

      await harness.controller.setSourceStartMs(1, 2000);
      await harness.controller.setSourceEndMs(1, 9000);

      final second = harness.engine.model.clips[1].placement;
      expect(second.sourceStartMs, 2000);
      expect(second.sourceEndMs, 9000);
      expect(second.selectedDurationMs, 7000);

      await harness.dispose();
    });

    test('timeline start edits snap incoming clips to analyzed downbeats',
        () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item(
          '1',
          seconds: 10,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000],
          ),
          hasManualTimingAuthority: true,
        ),
        _item(
          '2',
          seconds: 10,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000],
          ),
          hasManualTimingAuthority: true,
        ),
      ]);

      await harness.controller.setTimelineStartMs(1, 7600);

      expect(harness.controller.timelineClipForIndex(1)?.timelineStartMs, 8000);
      expect(harness.engine.model.clips[1].timelineStartMs, 8000);
      expect(harness.engine.model.clips[0].envelope.fadeOutMs, 2000);
      expect(harness.engine.model.clips[1].envelope.fadeInMs, 2000);

      await harness.dispose();
    });

    test('timeline start edits can bypass automatic downbeat snap', () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item(
          '1',
          seconds: 10,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000],
          ),
        ),
        _item(
          '2',
          seconds: 10,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000],
          ),
        ),
      ]);

      await harness.controller.setTimelineStartMs(
        1,
        7600,
        snapToDownbeat: false,
      );

      expect(harness.controller.timelineClipForIndex(1)?.timelineStartMs, 7600);
      expect(harness.engine.model.clips[1].timelineStartMs, 7600);

      await harness.dispose();
    });

    test('setQueue applies analyzed phrase/downbeat transition defaults',
        () async {
      final harness = _Harness();
      await harness.controller.setDefaultCrossfadeMs(8000);
      await harness.controller.setQueue([
        _item(
          '1',
          seconds: 20,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000, 12000, 16000],
          ),
          hasManualTimingAuthority: true,
        ),
        _item(
          '2',
          seconds: 20,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000, 12000],
          ),
          hasManualTimingAuthority: true,
        ),
      ]);

      expect(
          harness.controller.timelineClipForIndex(1)?.timelineStartMs, 12000);
      expect(harness.engine.model.clips[0].envelope.fadeOutMs, 8000);
      expect(harness.engine.model.clips[1].envelope.fadeInMs, 8000);
      expect(harness.engine.model.overlapDepthAt(15000), 2);

      await harness.dispose();
    });

    test('setQueue keeps analyzed pairs end-to-start at zero crossfade',
        () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item(
          '1',
          seconds: 20,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000, 12000, 16000],
          ),
          hasManualTimingAuthority: true,
        ),
        _item(
          '2',
          seconds: 20,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000, 12000],
          ),
          hasManualTimingAuthority: true,
        ),
      ]);

      expect(
          harness.controller.timelineClipForIndex(1)?.timelineStartMs, 20000);
      expect(harness.engine.model.clips[0].envelope.fadeOutMs, 0);
      expect(harness.engine.model.clips[1].envelope.fadeInMs, 0);
      expect(harness.engine.model.overlapDepthAt(15000), 1);

      await harness.dispose();
    });

    test('restored zero-crossfade session heals to end-to-start', () async {
      final harness = _Harness();
      final items = [
        _item(
          '1',
          seconds: 20,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000, 12000, 16000],
          ),
          hasManualTimingAuthority: true,
        ),
        _item(
          '2',
          seconds: 20,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000, 12000],
          ),
          hasManualTimingAuthority: true,
        ),
      ];
      // Snapshot written by a build where analysis metadata owned the zero
      // default: overlapped auto-managed clips with a stored zero crossfade.
      final legacyJson = MixSession.fromQueue(
        sessionId: 'session_restore_zero_overlap',
        queue: items,
        defaultCrossfadeMs: 8000,
      ).toJson()
        ..['defaultCrossfadeMs'] = 0;

      await harness.controller.setQueue(
        items,
        session: MixSession.fromJson(legacyJson),
      );

      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        [0, 20000],
      );
      expect(harness.engine.model.clips[0].envelope.fadeOutMs, 0);
      expect(harness.engine.model.clips[1].envelope.fadeInMs, 0);

      await harness.dispose();
    });

    test('transition beat-lock selection rebuilds canonical queue timing',
        () async {
      final harness = _Harness();
      final downbeats = List<int>.generate(16, (index) => index * 2000);
      await harness.controller.setDefaultCrossfadeMs(8000);
      await harness.controller.setQueue([
        _item(
          '1',
          seconds: 30,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: downbeats,
          ),
          hasManualTimingAuthority: true,
        ),
        _item(
          '2',
          seconds: 30,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: downbeats,
          ),
          hasManualTimingAuthority: true,
        ),
      ]);

      expect(harness.controller.transitionSnapMode, BeatSnapMode.downbeat);
      expect(
          harness.controller.timelineClipForIndex(1)?.timelineStartMs, 22000);

      await harness.controller.setTransitionSnapMode(BeatSnapMode.beat16);

      expect(harness.controller.transitionSnapMode, BeatSnapMode.beat16);
      expect(
          harness.controller.session.transitionSnapMode, BeatSnapMode.beat16);
      expect(
          harness.controller.timelineClipForIndex(1)?.timelineStartMs, 24000);
      expect(harness.engine.model.overlapDepthAt(27000), 2);

      await harness.dispose();
    });

    test('removing the last item preserves the transition snap mode', () async {
      final harness = _Harness();
      await harness.controller.setQueue([_item('1')]);
      await harness.controller.setTransitionSnapMode(BeatSnapMode.beat16);

      await harness.controller.removeFromQueue(0);

      expect(harness.controller.queue, isEmpty);
      expect(harness.controller.transitionSnapMode, BeatSnapMode.beat16);
      await harness.controller.addToQueue(_item('2'));
      expect(harness.controller.transitionSnapMode, BeatSnapMode.beat16);

      await harness.dispose();
    });

    test('removing the last item preserves the configured crossfade', () async {
      final harness = _Harness();
      await harness.controller.setDefaultCrossfadeMs(3000);
      await harness.controller.setQueue([_item('1', seconds: 10)]);

      await harness.controller.removeFromQueue(0);

      expect(harness.controller.queue, isEmpty);
      expect(harness.controller.defaultCrossfadeMs, 3000);

      await harness.controller.addToQueue(_item('2', seconds: 10));
      await harness.controller.addToQueue(_item('3', seconds: 10));

      expect(harness.controller.defaultCrossfadeMs, 3000);
      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        [0, 7000],
      );

      await harness.dispose();
    });

    test('unsafe tempo pull keeps native rates and aligns the offset anchor',
        () async {
      final harness = _Harness();
      await harness.controller.setDefaultCrossfadeMs(8000);
      await harness.controller.setQueue([
        _item(
          '1',
          seconds: 24,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000, 12000, 16000, 20000],
          ),
          hasManualTimingAuthority: true,
        ),
        _item(
          '2',
          seconds: 24,
          analysisSummary: _analysisSummary(
            bpm: 150,
            downbeatsMs: [2000, 3600, 5200, 6800],
          ),
          hasManualTimingAuthority: true,
        ),
      ]);

      expect(
        harness.controller.timelineClipForIndex(1)?.timelineStartMs,
        14000,
      );
      final outgoing = harness.engine.model.clips[0];
      final incoming = harness.engine.model.clips[1];
      final incomingAnchor = incoming.tempo.downbeatsMs.first;
      expect(outgoing.playbackRateAt(incoming.timelineStartMs), 1);
      expect(incoming.playbackRateAt(incoming.timelineStartMs), 1);
      final incomingGlobal = incoming.timelineMsForSourcePosition(
        incomingAnchor,
      );
      final nearestDelta = outgoing.tempo.downbeatsMs
          .map(outgoing.timelineMsForSourcePosition)
          .map((globalMs) => (globalMs - incomingGlobal).abs())
          .reduce(math.min);
      expect(nearestDelta, lessThanOrEqualTo(1));
      final diagnostics = diagnoseTransition(
        outgoing,
        incoming,
      );
      final codes = diagnostics.diagnostics.map((item) => item.code).toList();
      expect(codes, contains(TransitionDiagnosticCode.beatLocked));
      expect(codes, isNot(contains(TransitionDiagnosticCode.downbeatOffset)));

      await harness.dispose();
    });

    test('bulk refinement keeps a long analyzed queue beat locked', () async {
      final harness = _Harness();
      await harness.controller.setDefaultCrossfadeMs(8000);
      final items = List<MediaItem>.generate(24, (index) {
        final firstDownbeatMs = (index % 4) * 125;
        return _item(
          'bulk-$index',
          seconds: 30,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: List<int>.generate(
              15,
              (beat) => firstDownbeatMs + beat * 2000,
            ),
          ),
          hasManualTimingAuthority: true,
        );
      });

      await harness.controller.setQueue(items);

      final clips = harness.engine.model.clips;
      expect(clips, hasLength(items.length));
      for (var index = 1; index < clips.length; index++) {
        final codes = diagnoseTransition(
          clips[index - 1],
          clips[index],
        ).diagnostics.map((item) => item.code);
        expect(
          codes,
          contains(TransitionDiagnosticCode.beatLocked),
          reason: 'transition ${index - 1} -> $index should be beat locked',
        );
        expect(
          codes,
          isNot(contains(TransitionDiagnosticCode.downbeatOffset)),
        );
      }

      await harness.dispose();
    });

    test('manual move refines trimmed clips onto the runtime downbeat grid',
        () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item(
          '1',
          seconds: 24,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000, 12000, 16000, 20000],
          ),
          hasManualTimingAuthority: true,
        ),
        _item(
          '2',
          seconds: 24,
          analysisSummary: _analysisSummary(
            bpm: 150,
            downbeatsMs: [500, 2100, 3700, 5300, 6900, 8500, 10100],
          ),
          hasManualTimingAuthority: true,
        ),
      ]);

      await harness.controller.setSourceStartMs(1, 100);
      await harness.controller.setTimelineStartMs(1, 15400);

      final outgoing = harness.engine.model.clips[0];
      final incoming = harness.engine.model.clips[1];
      final incomingAnchor = incoming.tempo.downbeatsMs.firstWhere(
        (sourceMs) => sourceMs >= incoming.placement.sourceStartMs,
      );
      final incomingGlobal = incoming.timelineMsForSourcePosition(
        incomingAnchor,
      );
      final nearestDelta = outgoing.tempo.downbeatsMs
          .where(
            (sourceMs) =>
                sourceMs >= outgoing.placement.sourceStartMs &&
                sourceMs <= outgoing.placement.sourceEndMs,
          )
          .map(outgoing.timelineMsForSourcePosition)
          .map((globalMs) => (globalMs - incomingGlobal).abs())
          .reduce(math.min);

      expect(nearestDelta, lessThanOrEqualTo(1));
      final diagnostics = diagnoseTransition(outgoing, incoming);
      expect(
        diagnostics.diagnostics.map((item) => item.code),
        contains(TransitionDiagnosticCode.beatLocked),
      );

      await harness.dispose();
    });

    test('manual moves keep offset production downbeats runtime-aligned',
        () async {
      final harness = _Harness();
      await harness.controller.setDefaultCrossfadeMs(8000);
      await harness.controller.setQueue([
        _item(
          'still-here',
          seconds: 184,
          analysisSummary: _analysisSummary(
            bpm: 72.73,
            downbeatsMs: List<int>.generate(56, (index) => 112 + index * 3300),
          ),
          hasManualTimingAuthority: true,
        ),
        _item(
          'csirac',
          seconds: 202,
          analysisSummary: _analysisSummary(
            bpm: 72.73,
            downbeatsMs: List<int>.generate(62, (index) => 562 + index * 3300),
          ),
          hasManualTimingAuthority: true,
        ),
      ]);

      final initialStart =
          harness.controller.timelineClipForIndex(1)!.timelineStartMs;
      // The widget preview snaps against global zero, which is 112ms earlier
      // than this outgoing track's analyzed downbeat grid.
      await harness.controller.setTimelineStartMs(1, initialStart + 3300 - 112);

      final diagnostics = diagnoseTransition(
        harness.engine.model.clips[0],
        harness.engine.model.clips[1],
      );
      expect(
        diagnostics.diagnostics.map((item) => item.code),
        contains(TransitionDiagnosticCode.beatLocked),
      );
      expect(
        diagnostics.diagnostics.map((item) => item.code),
        isNot(contains(TransitionDiagnosticCode.downbeatOffset)),
      );

      await harness.dispose();
    });

    test('refreshed manual analysis preserves existing volume-only intent',
        () async {
      final harness = _Harness();
      await harness.controller.setDefaultCrossfadeMs(8000);
      await harness.controller.setQueue([
        _item('1', seconds: 20),
        _item('2', seconds: 20),
      ]);

      expect(harness.engine.model.clips.map((clip) => clip.tempo.isEmpty), [
        isTrue,
        isTrue,
      ]);

      await harness.controller.setQueue(
        [
          _item(
            '1',
            seconds: 20,
            analysisSummary: _analysisSummary(
              bpm: 120,
              downbeatsMs: [0, 4000, 8000, 12000, 16000],
            ),
            analysisOverrides: {
              'bpm': {'value': 120, 'confidence': 1.0},
              'beat_grid': {
                'bpm': 120,
                'beats_ms': [0, 500, 1000, 1500, 2000],
              },
              'downbeats': {
                'positions_ms': [0, 4000, 8000, 12000, 16000],
              },
            },
          ),
          _item(
            '2',
            seconds: 20,
            analysisSummary: _analysisSummary(
              bpm: 141.18,
              downbeatsMs: [87, 1787, 3487, 5187, 6887, 8587, 10287, 11987],
            ),
            analysisOverrides: {
              'bpm': {'value': 141.18, 'confidence': 1.0},
              'beat_grid': {
                'bpm': 141.18,
                'beats_ms': [87, 512, 937, 1362, 1787],
              },
              'downbeats': {
                'positions_ms': [
                  87,
                  1787,
                  3487,
                  5187,
                  6887,
                  8587,
                  10287,
                  11987,
                ],
              },
            },
          ),
        ],
        preserveTimelineEdits: true,
      );

      final clips = harness.engine.model.clips;
      expect(clips[0].tempo.nativeBpm, 120);
      expect(clips[1].tempo.nativeBpm, 141.18);
      expect(clips[1].tempo.downbeatsMs.first, 87);
      expect(clips[1].timelineStartMs, lessThan(clips[0].timelineEndMs));
      final overlapEndMs = clips[0].timelineEndMs < clips[1].timelineEndMs
          ? clips[0].timelineEndMs
          : clips[1].timelineEndMs;
      expect(clips[0].playbackRateAt(overlapEndMs - 1), 1);
      expect(clips[1].playbackRateAt(clips[1].timelineStartMs), 1);
      expect(clips.map((clip) => clip.tempoPolicy),
          everyElement(TempoPolicy.volumeOnly));
      expect(
          clips.every((clip) => clip.rateAutomation.segments.isEmpty), isTrue);

      final diagnostics = diagnoseTransition(clips[0], clips[1]);
      final codes = diagnostics.diagnostics.map((item) => item.code).toList();
      expect(codes, isNot(contains(TransitionDiagnosticCode.missingBpm)));
      expect(codes, isNot(contains(TransitionDiagnosticCode.missingDownbeats)));

      await harness.dispose();
    });

    test(
        'hydrated metadata with identical placements does not resync the engine',
        () async {
      final voices = <_RecordingVoice>[];
      final harness = _Harness(
        voiceFactory: () {
          final voice = _RecordingVoice('v${voices.length}');
          voices.add(voice);
          return voice;
        },
      );
      await harness.controller.setQueue([
        _item('1', seconds: 20),
        _item('2', seconds: 20),
        _item('3', seconds: 20),
      ]);
      await harness.controller.setTimelineStartMs(
        1,
        23000,
        snapToDownbeat: false,
      );
      await harness.controller.setTimelineStartMs(
        2,
        46000,
        snapToDownbeat: false,
      );
      await harness.controller.play();
      final voice = voices.first;
      final generation = harness.engine.pool.generation;
      final pauseCalls = voice.pauseCalls;
      final muteCalls = voice.muteCalls;
      final seekCalls = voice.seekCalls;

      await harness.controller.setQueue(
        [
          _item(
            '1',
            seconds: 20,
            analysisSummary: _analysisSummary(
              bpm: 120,
              downbeatsMs: [0, 4000, 8000, 12000, 16000],
            ),
          ),
          _item(
            '2',
            seconds: 20,
            analysisSummary: _analysisSummary(
              bpm: 120,
              downbeatsMs: [0, 4000, 8000, 12000, 16000],
            ),
          ),
          _item(
            '3',
            seconds: 20,
            analysisSummary: _analysisSummary(
              bpm: 120,
              downbeatsMs: [0, 4000, 8000, 12000, 16000],
            ),
          ),
        ],
        preserveCurrentTransport: true,
        preserveTimelineEdits: true,
        reflowDefaultTransitionsFromIndex: 0,
      );
      await Future<void>.delayed(Duration.zero);

      expect(harness.engine.pool.generation, generation);
      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        [0, 23000, 46000],
      );
      expect(harness.engine.model.clips.map((clip) => clip.tempo.nativeBpm), [
        120,
        120,
        120,
      ]);
      expect(voice.pauseCalls, pauseCalls);
      expect(voice.muteCalls, muteCalls);
      expect(voice.seekCalls, seekCalls);
      expect(voice.isPlaying, isTrue);

      await harness.dispose();
    });

    test('metadata replacement preserves an advancing clock', () async {
      final harness = _Harness();
      await harness.controller.setQueue([_item('1', seconds: 20)]);
      await harness.controller.play();
      harness.now = harness.now.add(const Duration(seconds: 3));
      final generation = harness.engine.pool.generation;

      expect(harness.engine.positionMs, 3000);

      await harness.controller.setQueue(
        [
          _item(
            '1',
            seconds: 20,
            analysisSummary: _bpmOnlyAnalysis(bpm: 120),
          ),
        ],
        preserveCurrentTransport: true,
        preserveTimelineEdits: true,
      );

      expect(harness.engine.positionMs, 3000);
      expect(harness.engine.pool.generation, generation);

      await harness.dispose();
    });

    test('same-timeline index change remains a transport command', () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item('1', seconds: 20),
        _item('2', seconds: 20),
      ]);
      await harness.controller.play();
      final generation = harness.engine.pool.generation;

      await harness.controller.setQueue(
        harness.controller.queue,
        initialIndex: 1,
        preserveTimelineEdits: true,
      );

      expect(harness.controller.currentIndex, 1);
      expect(harness.engine.positionMs, 20000);
      expect(harness.engine.pool.generation, greaterThan(generation));

      await harness.dispose();
    });

    test(
        'placement-changing hydration resyncs once without seeking an unmoved active clip',
        () async {
      final voices = <_RecordingVoice>[];
      final harness = _Harness(
        voiceFactory: () {
          final voice = _RecordingVoice('v${voices.length}');
          voices.add(voice);
          return voice;
        },
      );
      // A configured crossfade below the analyzed phrase makes hydration a
      // placement change: the pair moves from the configured overlap onto the
      // analysis-derived one.
      await harness.controller.setDefaultCrossfadeMs(3000);
      await harness.controller.setQueue([
        _item(
          '1',
          seconds: 20,
          analysisSummary: _analysisSummary(
            bpm: 120,
            downbeatsMs: [0, 4000, 8000, 12000, 16000],
          ),
          hasManualTimingAuthority: true,
        ),
        _item('2', seconds: 20),
      ]);
      await harness.controller.play();
      final voice = voices.first;
      final generation = harness.engine.pool.generation;
      final pauseCalls = voice.pauseCalls;
      final muteCalls = voice.muteCalls;
      final seekCalls = voice.seekCalls;

      await harness.controller.setQueue(
        [
          _item(
            '1',
            seconds: 20,
            analysisSummary: _analysisSummary(
              bpm: 120,
              downbeatsMs: [0, 4000, 8000, 12000, 16000],
            ),
            hasManualTimingAuthority: true,
          ),
          _item(
            '2',
            seconds: 20,
            analysisSummary: _analysisSummary(
              bpm: 120,
              downbeatsMs: [0, 4000, 8000, 12000, 16000],
            ),
            hasManualTimingAuthority: true,
          ),
        ],
        preserveCurrentTransport: true,
        preserveTimelineEdits: true,
        reflowDefaultTransitionsFromIndex: 1,
      );

      expect(harness.engine.pool.generation, generation + 1);
      expect(harness.controller.session.clips[1].timelineStartMs, 12000);
      expect(voice.pauseCalls, pauseCalls);
      expect(voice.muteCalls, muteCalls);
      expect(voice.seekCalls, seekCalls);
      expect(voice.isPlaying, isTrue);

      await harness.dispose();
    });

    for (final rate in [1.0, 2.0]) {
      test('signed renewal maps a trimmed source offset at rate $rate',
          () async {
        final voice = FakeVoice('renewal');
        final harness = _Harness(voiceFactory: () => voice);
        addTearDown(harness.dispose);
        final controller = harness.controller;
        final item = _item('1', seconds: 20);
        final session = MixSession(
          sessionId: 'trimmed-renewal',
          clips: [
            MixSessionClip(
              clipId: 'trimmed',
              queueItemId: 'exact-occurrence',
              trackId: '1',
              sourceDurationMs: 20000,
              sourceStartMs: 3000,
              sourceEndMs: 15000,
              timelineStartMs: 5000,
              playbackRate: rate,
            ),
          ],
        );
        await controller.setQueue([item], session: session);
        await controller.seek(const Duration(milliseconds: 4000));
        final expectedGlobal = rate == 1 ? 9000 : 7000;
        expect(harness.engine.positionMs, expectedGlobal);
        expect(controller.livePosition.inMilliseconds, 4000);
        await _waitUntil(() => voice.currentLocalPositionMs == 7000);
        expect(voice.currentLocalPositionMs, 7000);
        final replacement =
            item.copyWith(extras: {'url': 'https://example.com/renewed.mp3'});
        final installed = await controller.renewQueueItemSource(
          0,
          (live) {
            expect(live, same(item));
            return (item: replacement, differentRendition: false);
          },
          guard: () => true,
          canPublish: () => true,
        );
        expect(installed, controller.queueSourceGeneration);
        expect(controller.snapshot.currentMediaItem, same(replacement));
        expect(controller.snapshot.currentCueId, 'trimmed');
        expect(
            controller.snapshot.globalPosition.inMilliseconds, expectedGlobal);
        expect(controller.snapshot.localPosition.inMilliseconds, 4000);
        expect(voice.currentLocalPositionMs, 7000);
        expect(voice.isPlaying, isFalse);
      });
    }

    test('active legacy restore defers adoption until playback is idle',
        () async {
      final voices = <_RecordingVoice>[];
      final harness = _Harness(
        voiceFactory: () {
          final voice = _RecordingVoice('v${voices.length}');
          voices.add(voice);
          return voice;
        },
      );
      final first = _item('1', seconds: 10);
      final second = _item('2', seconds: 10);
      await harness.controller.setQueue([first]);
      await harness.controller.play();
      await harness.controller.setDefaultCrossfadeMs(3000);

      final inserted = harness.controller.session.insertAt(1, second);
      final legacyJson = inserted
          .withPlacementAt(
            1,
            inserted.clips[1].placement.withTimelineStartMs(10000),
            markExplicit: false,
          )
          .toJson()
        ..['schemaVersion'] = 1
        ..remove('defaultCrossfadeMs');
      final legacySession = MixSession.fromJson(legacyJson);
      final activeVoice = voices.first;
      final pauseCalls = activeVoice.pauseCalls;
      final muteCalls = activeVoice.muteCalls;
      final seekCalls = activeVoice.seekCalls;

      await harness.controller.setQueue(
        [first, second],
        session: legacySession,
      );

      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        [0, 10000],
      );
      expect(activeVoice.pauseCalls, pauseCalls);
      expect(activeVoice.muteCalls, muteCalls);
      expect(activeVoice.seekCalls, seekCalls);
      expect(activeVoice.isPlaying, isTrue);

      await harness.controller.pause();

      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        [0, 7000],
      );
      expect(harness.engine.isPlaying, isFalse);

      await harness.dispose();
    });

    test('BPM-only clips retain native windows in snapshot and current index',
        () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item(
          '1',
          seconds: 10,
          analysisSummary: _bpmOnlyAnalysis(bpm: 100),
        ),
        _item(
          '2',
          seconds: 10,
          analysisSummary: _bpmOnlyAnalysis(bpm: 125),
        ),
      ]);

      await harness.controller.setTimelineStartMs(1, 5000);

      final outgoing = harness.engine.model.clips[0];
      final incoming = harness.engine.model.clips[1];
      expect(outgoing.timelineEndMs, 10000);
      expect(incoming.timelineEndMs, 15000);
      expect(outgoing.rateAutomation.segments, isEmpty);
      expect(incoming.rateAutomation.segments, isEmpty);
      expect(
        harness.controller.snapshot.globalDuration.inMilliseconds,
        harness.engine.model.durationMs,
      );

      await harness.engine.seek(7500);
      await Future<void>.delayed(Duration.zero);
      await _waitUntil(
        () => harness.controller.snapshot.clipTempoStates.keys
            .toSet()
            .containsAll([outgoing.id, incoming.id]),
      );
      final expectedIncomingSpeed = incoming.playbackRateAt(7500);
      final expectedLocalPosition =
          incoming.sourcePositionAt(7500) - incoming.placement.sourceStartMs;

      expect(harness.controller.currentIndex, 1);
      expect(
        harness.controller.snapshot.playbackSpeed,
        closeTo(expectedIncomingSpeed, 0.0001),
      );
      expect(
        harness.controller.snapshot.localPosition.inMilliseconds,
        closeTo(expectedLocalPosition, 1),
      );
      final tempoStates = harness.controller.snapshot.clipTempoStates;
      expect(tempoStates.keys, containsAll([outgoing.id, incoming.id]));
      expect(
        tempoStates[outgoing.id]?.effectiveBpm,
        100,
      );
      expect(
        tempoStates[incoming.id]?.effectiveBpm,
        125,
      );
      expect(
        tempoStates[incoming.id]?.effectiveSpeed,
        closeTo(expectedIncomingSpeed, 0.0001),
      );

      final probeMs = outgoing.timelineEndMs + 50;
      expect(probeMs, 10050);

      await harness.engine.seek(probeMs);
      await Future<void>.delayed(Duration.zero);

      expect(harness.controller.currentIndex, 1);
      expect(harness.controller.snapshot.currentQueueIndex, 1);
      expect(
        harness.controller.snapshot.globalDuration.inMilliseconds,
        harness.engine.model.durationMs,
      );

      await harness.dispose();
    });

    test('live queue reorder preserves the selected current item', () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item('1'),
        _item('2'),
        _item('3'),
      ], initialIndex: 1);
      final queueItemIdByTrack = {
        for (final cue in harness.controller.snapshot.cues)
          cue.trackId: cue.queueItemId,
      };

      await harness.controller.reorderQueue(2, 0);

      expect(harness.controller.queue.map((item) => item.id), [
        '3',
        '1',
        '2',
      ]);
      expect(harness.controller.currentIndex, 2);
      expect(harness.controller.currentMediaItem?.id, '2');
      expect(
        harness.controller.snapshot.cues.map((cue) => cue.queueItemId),
        [
          queueItemIdByTrack['3'],
          queueItemIdByTrack['1'],
          queueItemIdByTrack['2'],
        ],
      );
      expect(
        harness.controller.snapshot.cues.map((cue) => cue.queueIndex),
        [0, 1, 2],
      );
      expect(
        harness.engine.model.clips.map((clip) => clip.queueItemId),
        [
          queueItemIdByTrack['3'],
          queueItemIdByTrack['1'],
          queueItemIdByTrack['2'],
        ],
      );

      await harness.dispose();
    });

    test('duplicate library tracks retain distinct occurrence IDs on reorder',
        () async {
      final harness = _Harness();
      await harness.controller.setQueue([
        _item('duplicate', title: 'First occurrence'),
        _item('duplicate', title: 'Second occurrence'),
      ]);
      final queueItemIdByTitle = {
        for (final cue in harness.controller.snapshot.cues)
          cue.mediaItem.title: cue.queueItemId,
      };

      expect(queueItemIdByTitle.values.toSet(), hasLength(2));

      await harness.controller.reorderQueue(1, 0);

      expect(harness.controller.queue.map((item) => item.title), [
        'Second occurrence',
        'First occurrence',
      ]);
      expect(
        harness.controller.snapshot.cues.map((cue) => cue.queueItemId),
        [
          queueItemIdByTitle['Second occurrence'],
          queueItemIdByTitle['First occurrence'],
        ],
      );
      expect(
        harness.controller.snapshot.cues.map((cue) => cue.trackId),
        ['duplicate', 'duplicate'],
      );
      expect(
        harness.engine.model.clips.map((clip) => clip.queueItemId),
        [
          queueItemIdByTitle['Second occurrence'],
          queueItemIdByTitle['First occurrence'],
        ],
      );

      await harness.controller.setTimelineStartMsByQueueItemId(
        queueItemIdByTitle['Second occurrence']!,
        1234,
        snapToDownbeat: false,
      );

      expect(
        harness.controller.session.clips
            .singleWhere(
              (clip) =>
                  clip.queueItemId == queueItemIdByTitle['Second occurrence'],
            )
            .timelineStartMs,
        1234,
      );
      expect(
        harness.controller.session.clips
            .singleWhere(
              (clip) =>
                  clip.queueItemId == queueItemIdByTitle['First occurrence'],
            )
            .timelineStartMs,
        isNot(1234),
      );

      await harness.controller.removeFromQueueByQueueItemId(
        queueItemIdByTitle['Second occurrence']!,
      );

      expect(harness.controller.queue.map((item) => item.title), [
        'First occurrence',
      ]);
      expect(
        harness.controller.snapshot.cues.single.queueItemId,
        queueItemIdByTitle['First occurrence'],
      );

      await harness.dispose();
    });

    test('queue-item placement resolves after a queued reorder', () async {
      final pauseBarrier = _PauseBarrier();
      final voices = <_PauseBarrierVoice>[];
      final harness = _Harness(
        voiceFactory: () {
          final voice = _PauseBarrierVoice(
            'v${voices.length}',
            pauseBarrier,
          );
          voices.add(voice);
          return voice;
        },
      );
      addTearDown(() async {
        pauseBarrier.release();
        await harness.dispose();
      });
      await harness.controller.setQueue([
        _item('1'),
        _item('2'),
        _item('3'),
      ]);
      await harness.controller.play();
      final queueItemId = harness.controller.snapshot.cues[1].queueItemId;

      pauseBarrier.arm();
      final pause = harness.controller.pause();
      await pauseBarrier.entered.timeout(const Duration(seconds: 1));
      final reorder = harness.controller.reorderQueue(1, 2);
      pauseBarrier.release();
      await pause.timeout(const Duration(seconds: 1));
      final edit = harness.controller.setTimelineStartMsByQueueItemId(
        queueItemId,
        1234,
        snapToDownbeat: false,
      );

      await Future.wait([reorder, edit]).timeout(const Duration(seconds: 1));

      expect(harness.controller.queue.map((item) => item.id), ['1', '3', '2']);
      expect(harness.controller.session.clips[2].queueItemId, queueItemId);
      expect(harness.controller.session.clips[2].timelineStartMs, 1234);
      expect(
        harness.controller.session.clips
            .where((clip) => clip.queueItemId != queueItemId)
            .map((clip) => clip.timelineStartMs),
        isNot(contains(1234)),
      );
    });

    test('removed queue-item placement is a no-op on the command chain',
        () async {
      final pauseBarrier = _PauseBarrier();
      final harness = _Harness(
        voiceFactory: () => _PauseBarrierVoice('v', pauseBarrier),
      );
      addTearDown(() async {
        pauseBarrier.release();
        await harness.dispose();
      });
      await harness.controller.setQueue([
        _item('1'),
        _item('2'),
        _item('3'),
      ]);
      await harness.controller.play();
      final removedQueueItemId =
          harness.controller.snapshot.cues[1].queueItemId;

      pauseBarrier.arm();
      final pause = harness.controller.pause();
      await pauseBarrier.entered.timeout(const Duration(seconds: 1));
      final remove = harness.controller.removeFromQueue(1);
      pauseBarrier.release();
      await pause.timeout(const Duration(seconds: 1));
      final edit = harness.controller.setTimelineStartMsByQueueItemId(
        removedQueueItemId,
        1234,
        snapToDownbeat: false,
      );

      await Future.wait([remove, edit]).timeout(const Duration(seconds: 1));

      expect(harness.controller.queue.map((item) => item.id), ['1', '3']);
      expect(
        harness.controller.session.clips.map((clip) => clip.queueItemId),
        isNot(contains(removedQueueItemId)),
      );
      expect(
        harness.controller.session.clips.map((clip) => clip.timelineStartMs),
        isNot(contains(1234)),
      );
    });

    test('queue-item trim pitch and move serialize without nested commands',
        () async {
      final pauseBarrier = _PauseBarrier();
      final harness = _Harness(
        voiceFactory: () => _PauseBarrierVoice('v', pauseBarrier),
      );
      addTearDown(() async {
        pauseBarrier.release();
        await harness.dispose();
      });
      await harness.controller.setQueue([
        _item('1'),
        _item('2'),
        _item('3'),
      ]);
      await harness.controller.play();
      final queueItemId = harness.controller.snapshot.cues[1].queueItemId;

      pauseBarrier.arm();
      final pause = harness.controller.pause();
      await pauseBarrier.entered.timeout(const Duration(seconds: 1));
      final reorder = harness.controller.reorderQueue(1, 2);
      pauseBarrier.release();
      await pause.timeout(const Duration(seconds: 1));

      final trimStart = harness.controller.setSourceStartMsByQueueItemId(
        queueItemId,
        500,
      );
      final trimEnd = harness.controller.setSourceEndMsByQueueItemId(
        queueItemId,
        4500,
      );
      final pitch = harness.controller.setPitchModeByQueueItemId(
        queueItemId,
        pitchModeFollowTempo,
      );
      final move = harness.controller.moveQueueItemByQueueItemId(
        queueItemId,
        -1,
      );

      await Future.wait([
        reorder,
        trimStart,
        trimEnd,
        pitch,
        move,
      ]).timeout(const Duration(seconds: 1));

      expect(harness.controller.queue.map((item) => item.id), ['1', '2', '3']);
      final clip = harness.controller.session.clips.singleWhere(
        (clip) => clip.queueItemId == queueItemId,
      );
      expect(harness.controller.session.clips.indexOf(clip), 1);
      expect(clip.sourceStartMs, 500);
      expect(clip.sourceEndMs, 4500);
      expect(clip.pitchMode, pitchModeFollowTempo);
    });

    test('loop one repeats a non-last item on natural completion', () async {
      final harness = _Harness();
      await harness.controller.setQueue([_item('1'), _item('2')]);
      await harness.controller.setLoopMode(LoopMode.one);
      await harness.controller.play();

      harness.advance(const Duration(seconds: 5));
      await Future<void>.delayed(Duration.zero);

      expect(harness.controller.currentIndex, 0);
      expect(harness.engine.positionMs, 0);
      expect(harness.engine.isPlaying, isTrue);
      await harness.dispose();
    });

    test('position ticks do not republish static current index', () async {
      final harness = _Harness();
      await harness.controller.setQueue([_item('1'), _item('2')]);
      await harness.controller.play();
      final indices = <int?>[];
      final sub = harness.controller.currentIndexStream.listen(indices.add);
      await Future<void>.delayed(Duration.zero);
      indices.clear();

      harness.advance(const Duration(seconds: 1));
      await Future<void>.delayed(Duration.zero);

      expect(indices, isEmpty);
      await sub.cancel();
      await harness.dispose();
    });

    test('local scrub previews position and commits once on end', () async {
      final voices = <_RecordingVoice>[];
      final harness = _Harness(
        voiceFactory: () {
          final voice = _RecordingVoice('v${voices.length}');
          voices.add(voice);
          return voice;
        },
      );
      await harness.controller.setQueue([_item('1')]);
      await harness.controller.play();
      final commits = <int>[];
      final sub = harness.clock.scrubCommittedStream.listen(commits.add);
      int totalSeekCalls() =>
          voices.fold(0, (total, voice) => total + voice.seekCalls);
      final initialSeekCalls = totalSeekCalls();

      harness.controller.beginLocalScrub();
      harness.controller.updateLocalScrub(const Duration(seconds: 2));
      harness.controller.updateLocalScrub(
        const Duration(milliseconds: 2500),
      );
      await Future<void>.delayed(Duration.zero);

      expect(harness.clock.isScrubbing, isTrue);
      expect(
        harness.controller.position,
        const Duration(milliseconds: 2500),
      );
      expect(commits, isEmpty);
      expect(
        totalSeekCalls(),
        initialSeekCalls,
        reason: 'interim scrub feedback must not hard-seek native playback',
      );
      harness.advance(const Duration(seconds: 1));
      await Future<void>.delayed(Duration.zero);
      expect(
        harness.controller.position,
        const Duration(milliseconds: 2500),
        reason: 'the canonical clock stays held during the active scrub',
      );

      await harness.controller.endLocalScrub(const Duration(seconds: 3));
      await Future<void>.delayed(Duration.zero);
      await _waitUntil(() => !harness.clock.isBufferingHeld);

      expect(harness.clock.isScrubbing, isFalse);
      expect(harness.controller.position, const Duration(seconds: 3));
      expect(commits, [3000]);
      expect(
        totalSeekCalls(),
        initialSeekCalls + 1,
        reason: 'scrub end commits exactly one native seek',
      );
      harness.advance(const Duration(seconds: 1));
      await Future<void>.delayed(Duration.zero);
      expect(
        harness.controller.position,
        const Duration(seconds: 4),
        reason: 'releasing scrub ownership must resume canonical clock ticks',
      );

      await sub.cancel();
      await harness.dispose();
    });

    test('play command returns while native play future stays active',
        () async {
      final voices = <_BlockingPlayVoice>[];
      final harness = _Harness(
        voiceFactory: () {
          final voice = _BlockingPlayVoice('v${voices.length}');
          voices.add(voice);
          return voice;
        },
      );
      await harness.controller.setQueue([_item('1')]);

      final play = harness.controller.play();
      await voices.first.playStarted.future.timeout(
        const Duration(milliseconds: 50),
      );

      await expectLater(
        play.timeout(const Duration(milliseconds: 50)),
        completes,
      );
      expect(harness.engine.isPlaying, isTrue);
      expect(voices.first.isPlaying, isTrue);

      await harness.controller.pause().timeout(
            const Duration(milliseconds: 50),
          );

      expect(harness.engine.isPlaying, isFalse);
      expect(voices.first.isPlaying, isFalse);
      await harness.dispose();
    });
  });
}

MediaItem _item(
  String id, {
  int seconds = 5,
  String? title,
  Map<String, dynamic>? analysisSummary,
  Map<String, dynamic>? analysisOverrides,
  bool hasManualTimingAuthority = false,
}) =>
    MediaItem(
      id: id,
      title: title ?? 'Track $id',
      duration: Duration(seconds: seconds),
      extras: {
        'url': 'https://example.com/$id.mp3',
        if (analysisSummary != null) 'analysisSummary': analysisSummary,
        if (analysisOverrides != null || hasManualTimingAuthority)
          'analysisOverrides':
              analysisOverrides ?? _manualTimingAuthorityOverrides(),
      },
    );

Map<String, dynamic> _analysisSummary({
  required double bpm,
  required List<int> downbeatsMs,
}) =>
    {
      'bpm': {'value': bpm, 'confidence': 0.95},
      'beat_grid': {
        'bpm': bpm,
        'beats_ms': _beatsForDownbeats(downbeatsMs),
      },
      'downbeats': {'positions_ms': downbeatsMs},
    };

Map<String, dynamic> _manualTimingAuthorityOverrides() => {
      'manual_timing_v2': {
        'schema_version': 2,
        'beats_per_bar': 4,
        'downbeat_phase_index': 0,
      },
    };

List<int> _beatsForDownbeats(List<int> downbeatsMs) {
  if (downbeatsMs.isEmpty) return const [];
  final barLengthMs =
      downbeatsMs.length > 1 ? downbeatsMs[1] - downbeatsMs.first : 2000;
  final beatLengthMs = math.max(1, barLengthMs ~/ 4);
  return [
    for (final downbeatMs in downbeatsMs)
      for (var beat = 0; beat < 4; beat++) downbeatMs + beat * beatLengthMs,
  ];
}

Map<String, dynamic> _bpmOnlyAnalysis({required double bpm}) => {
      'bpm': {'value': bpm, 'confidence': 0.95},
      'beat_grid': {
        'bpm': bpm,
        'confidence': 0.95,
      },
    };

MixSession _sessionWithStarts(List<MediaItem> items, List<int> starts,
    {bool saved = false}) {
  var session = MixSession.fromQueue(
      sessionId: 'authored',
      queue: items,
      transitionSnapMode: BeatSnapMode.free);
  for (var i = 0; i < starts.length; i++) {
    session = session.withPlacementAt(
        i, session.clips[i].placement.withTimelineStartMs(starts[i]));
  }
  return saved
      ? MixSession.fromJson({...session.toJson(), 'continuationAllowed': false})
      : session;
}

class _Harness {
  _Harness({FakeVoice Function()? voiceFactory}) {
    clock = DefaultTimelineClock(
      now: () => now,
      uiTickInterval: const Duration(hours: 1),
    );
    engine = PlaybackEngine.withClock(
      clock: clock,
      voiceFactory: voiceFactory ?? () => FakeVoice('v'),
    );
    controller = QueueTimelineController(engine);
  }

  late final DefaultTimelineClock clock;
  late final PlaybackEngine engine;
  late final QueueTimelineController controller;
  DateTime now = DateTime.utc(2026);

  void advance(Duration duration) {
    now = now.add(duration);
    clock.tickForTest();
  }

  Future<void> dispose() async {
    await controller.dispose();
    await clock.dispose();
  }
}

class _RecordingVoice extends FakeVoice {
  _RecordingVoice(super.debugId);

  int pauseCalls = 0;
  int muteCalls = 0;
  int seekCalls = 0;

  @override
  Future<void> pause() async {
    pauseCalls += 1;
    await super.pause();
  }

  @override
  Future<void> seekLocal(int localPositionMs) async {
    seekCalls += 1;
    await super.seekLocal(localPositionMs);
  }

  @override
  Future<void> setVolume(double linearGain) async {
    if (linearGain == 0) muteCalls += 1;
    await super.setVolume(linearGain);
  }
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(milliseconds: 500),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('condition not met within $timeout');
}

class _BlockingPlayVoice extends FakeVoice {
  _BlockingPlayVoice(super.debugId);

  final Completer<void> playStarted = Completer<void>();
  final Completer<void> _playReleased = Completer<void>();

  @override
  Future<void> play() async {
    await super.play();
    if (!playStarted.isCompleted) playStarted.complete();
    return _playReleased.future;
  }

  @override
  Future<void> pause() async {
    await super.pause();
    if (!_playReleased.isCompleted) _playReleased.complete();
  }

  @override
  Future<void> release() async {
    await pause();
    await super.release();
  }
}

class _DelayedStartVoice extends FakeVoice {
  _DelayedStartVoice(super.debugId);

  final playStarted = Completer<void>();
  final _canStart = Completer<void>();

  void acknowledgePlay() => _canStart.complete();

  @override
  Future<void> play() async {
    if (!playStarted.isCompleted) playStarted.complete();
    await _canStart.future;
    await super.play();
  }
}

class _PauseBarrier {
  Completer<void>? _entered;
  Completer<void>? _released;

  void arm() {
    if (_released != null) throw StateError('pause barrier already armed');
    _entered = Completer<void>();
    _released = Completer<void>();
  }

  Future<void> get entered {
    final entered = _entered;
    if (entered == null) throw StateError('pause barrier is not armed');
    return entered.future;
  }

  Future<void> waitIfArmed() async {
    final released = _released;
    if (released == null) return;
    final entered = _entered!;
    if (!entered.isCompleted) entered.complete();
    await released.future;
    if (identical(_released, released)) {
      _entered = null;
      _released = null;
    }
  }

  void release() {
    final released = _released;
    if (released != null && !released.isCompleted) released.complete();
  }
}

class _PauseBarrierVoice extends FakeVoice {
  _PauseBarrierVoice(super.debugId, this.pauseBarrier);

  final _PauseBarrier pauseBarrier;

  @override
  Future<void> pause() async {
    await super.pause();
    await pauseBarrier.waitIfArmed();
  }
}

class _CountingVoice extends FakeVoice {
  _CountingVoice(super.debugId);

  final seekLog = <int>[];
  int pauseCount = 0;
  int releaseCount = 0;

  void clearInteractionLog() {
    seekLog.clear();
    pauseCount = 0;
    releaseCount = 0;
  }

  @override
  Future<void> seekLocal(int localPositionMs) async {
    seekLog.add(localPositionMs);
    await super.seekLocal(localPositionMs);
  }

  @override
  Future<void> pause() async {
    pauseCount++;
    await super.pause();
  }

  @override
  Future<void> release() async {
    releaseCount++;
    await super.release();
  }
}
