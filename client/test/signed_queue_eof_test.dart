import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/core/api/radio_recommendations.dart'
    show OwnedPick;
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/cache/playback_cache_entry.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/core/models/settings_model.dart';

import 'support/catalog_fixture.dart' show CatalogWire, page;
import 'support/fake_playback_cache_store.dart';
import 'support/fake_voice.dart';
import 'support/radio_request_fixture.dart';
import 'support/signed_queue_build.dart';
import 'support/signed_queue_legacy_prepare_replay.dart';

const _channel = MethodChannel('soundq/signed_queue_transport');
const _seek = Duration(milliseconds: 350);
const _deadline = Duration(seconds: 3);
const _rate = 48000;
const _frames = _rate;

enum _Intent { next, seek, uncanceled }

enum _Next { playing, paused, drainRefused, pauseDuringDrain, pauseDuringLoad }

enum _RapidNext {
  playing,
  paused,
  tail,
  noSuccessor,
  drainRefused,
  pause,
  stop,
  seek,
  refusedSlider,
  account,
  queue,
}

enum _Tail { natural, endpointSeek, manualDuringSigning }

typedef _Submission = ({Uri source, int at});

void main() {
  const enabled = signedQueueInBuild;
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test(
      'off-profile Next plays the ordinary successor without signed or Radio wire',
      () async {
    if (enabled) debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final radio = RadioRequestFixture();
    final f = await _fixture(messenger, count: 2, radio: radio);
    final state = f.state;
    final successor = state.snapshot.cues[1].cueId;
    expect(state.signedQueueTransportAvailable, isFalse);
    expect(await state.activateSignedQueueTransport(() => true), isFalse);
    f.load.release();

    await state.skipToNext().timeout(_deadline);
    await f.pool.syncAt(f.engine.positionMs).timeout(_deadline);
    expect(state.snapshot.currentCueId, successor);
    expect(f.engine.isPlaying, isTrue);
    expect(f.plays, [
      (source: f.files[0].uri, at: 0),
      (source: f.files[1].uri, at: 0),
    ]);

    await state.skipToNext().timeout(_deadline); // Deliberate Next at the tail.
    expect(state.snapshot.currentCueId, successor);
    expect(f.engine.hasSignedQueueLease, isFalse);
    expect(f.signedEnds, isEmpty);
    expect(f.wire.calls, isEmpty);
    expect(radio.radioRequests, isEmpty);
  });

  test('withdrawn stereo crossing in the drained snapshot cannot start Radio',
      () async {
    final radio = RadioRequestFixture();
    final f = await _fixture(messenger, count: 1, radio: radio);
    f.wire.straightCue = true;
    expect(await f.state.activateSignedQueueTransport(() => true), isTrue);
    f.wire.atEnd = true;
    await _until(() => f.wire.probes > 0, 'exact deferred crossing');
    f.wire.withdrawEof = f.wire.released = true;
    await _until(() => !f.engine.hasSignedQueueLease, 'confirmed native drain');
    await _until(() => f.clock.positionMs == 999,
        'ordinary clock rebased to the non-EOF snapshot');
    await Future<void>.delayed(Duration.zero);
    expect(f.wire.reservations, hasLength(2));
    expect(
        f.state.snapshot.continuationDisposition, ContinuationDisposition.none);
    expect(radio.radioRequests, isEmpty);
    expect(f.plays, hasLength(1));
  }, skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');

  for (final failure in ['first Close', 'retry probe', 'retry Close']) {
    test('uncertain stereo $failure waits for explicit cleanup', () async {
      final f = await _fixture(messenger, count: 1);
      f.wire.straightCue = true;
      f.wire.failReservation = failure;
      expect(await f.state.activateSignedQueueTransport(() => true), isTrue);
      final error = f.engine.playbackErrors.first;
      f.wire.atEnd = true;
      if (failure == 'retry Close') {
        await _until(() => f.wire.probes > 0, 'held raw Down was probed');
        f.wire.released = true;
      }
      await error.timeout(_deadline);
      expect(f.engine.hasSignedQueueLease, true);
      expect(f.engine.acceptsSignedQueueInput, false);
      expect(f.wire.calls, isNot(contains('park')));
      expect(f.wire.calls.where((m) => m == 'close'),
          hasLength(failure == 'retry Close' ? 2 : 1));
      expect(f.plays, hasLength(1));
      await f.state.returnToLegacyQueueBackend();
      expect(f.engine.hasSignedQueueLease, false);
      expect(f.wire.calls.last, 'close');
      expect(f.plays, hasLength(1));
    }, skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');
  }

  test('stereo straight tail reserves the tagged A crossing before Radio',
      () async {
    final signing = Completer<void>();
    final radio = RadioRequestFixture(signingGate: signing);
    final f = await _fixture(messenger, count: 1, radio: radio);
    f.wire.straightCue = true;
    try {
      expect(await f.state.activateSignedQueueTransport(() => true), isTrue);
      f.wire.atEnd = true;
      await _until(() => f.wire.probes > 1 || f.wire.calls.contains('park'),
          'original tail reservation reaches its CUE probe');
      expect(f.wire.reservations, [
        {
          'token': _Runner._identity['token'],
          'terminalObservation': true,
          'observedCutoffSequence': 4
        }
      ]);
      expect(f.wire.calls, isNot(contains('park')));
      expect(radio.radioRequests, isEmpty);
      expect(f.engine.hasSignedQueueLease, true);
      f.wire.released = true;
      await _until(() => radio.signingRequests.isNotEmpty,
          'Radio after one acknowledged drain');
      expect(f.wire.reservations.skip(1), [
        {
          'token': _Runner._identity['token'],
          'terminalObservation': true,
          'deferredCutoffSequence': 4
        }
      ]);
      expect(radio.radioRequests, hasLength(1));
      expect(radio.radioRequests.single.headers['authorization'],
          'Bearer fixture-A');
      expect(radio.signingRequests.single.headers['authorization'],
          'Bearer fixture-A');
      expect(jsonDecode(radio.radioRequests.single.body), {
        'context': 'song',
        'sources': 'library',
        'mode': 'playlist',
        'seedTrackIds': [1],
        'excludeTrackIds': [1],
        'limit': 5,
      });
      expect(radio.signingBatches, [
        [91]
      ]);
      expect(f.plays, [(source: f.files.first.uri, at: 0)]);
      signing.complete();
      await _until(() => f.plays.length == 2, 'one ordinary Radio Play');
      expect(f.state.queue[f.state.currentIndex!].id, '91');
    } finally {
      if (!signing.isCompleted) signing.complete();
    }
  }, skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');

  for (final intent in _Intent.values) {
    test('signed natural EOF: ${intent.name} during ordinary successor Load',
        () async {
      final (
        :files,
        :wire,
        clock: _,
        :load,
        :plays,
        :voice,
        :pool,
        :engine,
        :state,
        :signedEnds
      ) = await _fixture(messenger);
      final cues = state.snapshot.cues;
      expect(plays, [(source: files.first.uri, at: 0)]);
      expect(await state.activateSignedQueueTransport(() => true), isTrue);
      expect(state.signedQueueTransportInUse, isTrue);
      expect(engine.isPlaying, isTrue);

      // Use the real signed transport's poll and completion validation. The
      // synthetic Runner reports exact same-assignment natural EOF, not Seek.
      wire.atEnd = true;
      Future<void>? deliberate;
      try {
        expect(await load.entered.future.timeout(_deadline),
            (source: files[1].uri, at: 0));
        expect(signedEnds, [cues[0].queueItemId]);
        expect(wire.calls.skip(wire.calls.indexOf('eof')),
            ['eof', 'park', 'close']);
        expect(state.signedQueueTransportInUse, isFalse);
        expect(state.snapshot.currentCueId, cues[1].cueId);
        expect(engine.positionMs, 1000);
        expect(engine.isPlaying, isFalse);
        expect(plays.skip(1), isEmpty);

        // These actual public commands cancel continuation now, but their
        // lane work cannot start until the old automatic Play leaves Load.
        deliberate = switch (intent) {
          _Intent.next => state.skipToNext(),
          _Intent.seek => state.seek(_seek),
          _Intent.uncanceled => null,
        };
      } finally {
        load.release();
      }
      if (deliberate == null) {
        // This no-op Queue lane barrier settles the automatic handoff.
        await state.returnToLegacyQueueBackend().timeout(_deadline);
        expect(state.snapshot.currentCueId, cues[1].cueId);
        expect(plays.skip(1), [(source: files[1].uri, at: 0)]);
        expect(engine.isPlaying, isTrue);
        // Once autoplay was accepted, ordinary Next and Seek keep playing
        // from their own targets; these submissions are not EOF autoplay.
        await state.skipToNext().timeout(_deadline);
        await pool.syncAt(engine.positionMs).timeout(_deadline);
        await state.seek(_seek).timeout(_deadline);
        await pool.syncAt(engine.positionMs).timeout(_deadline);
        expect(plays.skip(1), [
          (source: files[1].uri, at: 0),
          (source: files[2].uri, at: 0),
          (source: files[2].uri, at: _seek.inMilliseconds),
        ]);
      } else {
        await deliberate.timeout(_deadline);
        await pool.syncAt(engine.positionMs).timeout(_deadline);
        final submissions = plays.skip(1).toList();
        expect(
            submissions.where((play) => play == (source: files[1].uri, at: 0)),
            hasLength(0),
            reason: 'Superseded EOF must not submit Voice.play on the old '
                'successor at zero. All submissions: $submissions');
        expect(submissions, isEmpty);
        expect(engine.isPlaying, isFalse);
        expect(voice.isPlaying, isFalse);
        final index = intent == _Intent.next ? 2 : 1;
        final local = intent == _Intent.next ? 0 : _seek.inMilliseconds;
        expect(state.snapshot.currentCueId, cues[index].cueId);
        expect(engine.positionMs, index * 1000 + local);
        await state.play().timeout(_deadline);
        expect(plays.skip(1), [(source: files[index].uri, at: local)],
            reason:
                'Only the new deliberate Play may start the selected source');
        expect(engine.isPlaying, isTrue);
      }
      expect(state.playbackError, isNull);
      expect(wire.calls.where((call) => call == 'play'), ['play']);
    }, skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');
  }

  for (final mode in _Next.values) {
    test('ordinary Next from signed A: ${mode.name}', () async {
      final f = await _fixture(messenger, count: 2);
      final state = f.state;
      if (mode == _Next.paused) await state.pause();
      final cues = state.snapshot.cues;
      expect(await state.activateSignedQueueTransport(() => true), isTrue);
      expect(f.engine.isPlaying, mode != _Next.paused);
      f.wire.holdClose = true;
      f.wire.drain = mode != _Next.drainRefused;
      final next = state.skipToNext();
      final refusal = mode == _Next.drainRefused
          ? expectLater(next, throwsStateError)
          : null;
      Future<void>? pause;
      try {
        await f.wire.closeEntered.future.timeout(_deadline);
        expect(f.engine.hasSignedQueueLease, isTrue);
        expect(state.snapshot.currentCueId, cues[0].cueId);
        expect(f.voice.loads, [f.files[0].uri]);
        expect(f.plays, [(source: f.files[0].uri, at: 0)]);
        if (mode == _Next.pauseDuringDrain) pause = state.pause();
        f.wire.releaseClose();
        if (mode == _Next.pauseDuringLoad) {
          expect(
              await Future.any<_Submission?>([
                f.load.entered.future,
                next.then((_) => null),
              ]).timeout(_deadline),
              (source: f.files[1].uri, at: 0));
          expect(f.engine.hasSignedQueueLease, isFalse);
          expect(state.snapshot.currentCueId, cues[1].cueId);
          expect(f.plays, [(source: f.files[0].uri, at: 0)]);
          pause = state.pause();
        }
      } finally {
        f.load.release();
        f.wire.releaseClose();
      }
      await (refusal ?? next).timeout(_deadline);
      await pause?.timeout(_deadline);
      await f.pool.syncAt(f.engine.positionMs).timeout(_deadline);
      expect(f.wire.calls.where((call) => call == 'close'), ['close']);
      expect(f.signedEnds, isEmpty);
      if (refusal != null) {
        expect(f.engine.hasSignedQueueLease, isTrue);
        expect(state.snapshot.currentCueId, cues[0].cueId);
        expect(f.voice.loads, [f.files[0].uri]);
      } else {
        expect(f.engine.hasSignedQueueLease, isFalse);
        expect(state.snapshot.currentCueId, cues[1].cueId);
        expect(f.engine.positionMs, 1000);
        expect(f.engine.isPlaying, mode == _Next.playing);
      }
      expect(f.plays, [
        (source: f.files[0].uri, at: 0),
        if (mode == _Next.playing) (source: f.files[1].uri, at: 0),
      ]);
    }, skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');
  }

  for (final mode in _RapidNext.values) {
    test('consecutive signed Next during Close: ${mode.name}', () async {
      final tail = mode == _RapidNext.tail;
      final noSuccessor = mode == _RapidNext.noSuccessor;
      final refusal = mode == _RapidNext.drainRefused;
      final refusedSlider = mode == _RapidNext.refusedSlider;
      final keepPlaying = mode == _RapidNext.playing || tail || refusedSlider;
      final duringLoad = mode == _RapidNext.pause || mode == _RapidNext.stop;
      final radio = tail || noSuccessor ? RadioRequestFixture() : null;
      final f = await _fixture(messenger,
          count: noSuccessor ? 1 : (tail ? 2 : 3),
          holdLoadIndex: tail ? 1 : 2,
          radio: radio);
      final state = f.state;
      if (mode == _RapidNext.paused) await state.pause();
      final cues = state.snapshot.cues;
      expect(await state.activateSignedQueueTransport(() => true), isTrue);
      expect(f.engine.isPlaying, mode != _RapidNext.paused);
      final selections = <String?>[];
      final sub = state.snapshotStream
          .map((snapshot) => snapshot.currentCueId)
          .distinct()
          .listen(selections.add);
      addTearDown(sub.cancel);
      final clockPositions = <int>[];
      final clockSub = f.clock.positionMsStream.listen(clockPositions.add);
      addTearDown(clockSub.cancel);
      f.wire.holdClose = true;
      f.wire.refuseFirstClose = refusal;
      final target = (source: f.files[tail ? 1 : 2].uri, at: 0);
      final initialNext = state.skipToNext();
      final first =
          refusal ? expectLater(initialNext, throwsStateError) : initialNext;
      late Future<void> second;
      Future<void>? newer;
      Future<bool>? slider;
      try {
        await f.wire.closeEntered.future.timeout(_deadline);
        expect(f.engine.hasSignedQueueLease, isTrue);
        expect(state.snapshot.currentCueId, cues[0].cueId);
        expect(f.plays, [(source: f.files[0].uri, at: 0)]);
        if (refusedSlider) {
          slider = state.seekDesktopSlider(_seek, state.snapshot,
              transportGeneration: state.transportCommandGeneration,
              stillCurrent: () => true);
        }
        newer = switch (mode) {
          _RapidNext.seek => state.seek(_seek),
          _RapidNext.account => state.retireAccount(),
          _RapidNext.queue => state.reorderPlaybackQueue(0, 1),
          _ => null,
        };
        second = state.skipToNext();
        expect(f.wire.calls.where((call) => call == 'close'), ['close']);
        f.wire.releaseClose();
        if (duringLoad) {
          expect(
              await Future.any<_Submission?>([
                f.load.entered.future,
                second.then((_) => null),
              ]).timeout(_deadline),
              target);
          expect(f.engine.hasSignedQueueLease, isFalse);
          expect(state.snapshot.currentCueId, cues[2].cueId);
          expect(f.plays, [(source: f.files[0].uri, at: 0)]);
          newer = mode == _RapidNext.pause ? state.pause() : state.stop();
        }
      } finally {
        f.load.release();
        f.wire.releaseClose();
      }
      await Future.wait([first, second, if (newer != null) newer])
          .timeout(_deadline);
      if (slider != null) expect(await slider.timeout(_deadline), isFalse);
      await f.pool.syncAt(f.engine.positionMs).timeout(_deadline);
      expect(f.signedEnds, isEmpty);
      expect(radio?.radioRequests ?? [], isEmpty);
      expect(radio?.signingRequests ?? [], isEmpty);
      expect(f.engine.hasSignedQueueLease, isFalse);
      expect(f.wire.calls.where((call) => call == 'close'),
          ['close', if (refusal) 'close']);
      if (mode == _RapidNext.account) {
        expect(state.queue, isEmpty);
      } else {
        final expected = mode == _RapidNext.queue
            ? [cues[0], cues[1], cues[0]]
            : refusal
                ? cues.take(2).toList()
                : cues;
        expect(state.snapshot.currentCueId, expected.last.cueId);
        // The lane is settled, but its asynchronous stream can still have
        // earlier same-cue snapshots ahead of the final selection delivery.
        await Future<void>.delayed(Duration.zero);
        expect(selections, expected.map((cue) => cue.cueId));
        if (refusedSlider) {
          expect(clockPositions, everyElement(isIn([0, 1000, 2000])));
          expect(f.engine.positionMs, 2000);
        }
        if (mode == _RapidNext.seek) {
          expect(clockPositions, contains(1000 + _seek.inMilliseconds));
        }
        if (mode == _RapidNext.queue) {
          expect(state.queue.map((item) => item.id), ['2', '1', '3']);
        }
      }
      expect(f.plays, [
        (source: f.files[0].uri, at: 0),
        if (keepPlaying) target,
      ]);
      expect(f.engine.isPlaying, keepPlaying);
    }, skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');
  }

  test('fresh ordinary Play renews expired selection after signed drain',
      () async {
    final expired = Uri.parse('https://example.com/expired-2.mp3');
    final fresh = Uri.parse('https://example.com/fresh-2.mp3');
    final requests = <List<int>>[];
    late DateTime expiresAt;
    final f = await _fixture(messenger, count: 2, remote: 2,
        signedUrls: SignedAudioUrlService.withRequester((body) async {
      requests.add((body['trackIds'] as List).cast<int>());
      final first = requests.length == 1;
      if (first) expiresAt = DateTime.now().add(const Duration(seconds: 2));
      return {
        'urls': [
          {
            'trackId': 2,
            'url': (first ? expired : fresh).toString(),
            'expiresAt':
                (first ? expiresAt : DateTime.utc(2100)).toIso8601String(),
          }
        ],
        'unavailable': [],
      };
    }));
    final state = f.state;
    expect(await state.activateSignedQueueTransport(() => true), isTrue);
    await state.returnToLegacyQueueBackend();
    await state.skipToNext();
    await state.seek(_seek);
    final cue = state.snapshot.cues[1];
    expect(state.snapshot.currentCueId, cue.cueId);
    expect(f.engine.positionMs, 1000 + _seek.inMilliseconds);
    expect(f.engine.isPlaying, isFalse);
    expect(f.plays, [(source: f.files[0].uri, at: 0)]);
    final loadsBeforePlay = f.voice.loads.length;
    expect(requests, [
      [2]
    ]);
    expect(state.snapshot.currentMediaItem?.extras?['url'], expired.toString());
    // The real descriptor parser requires a live URL on initial admission.
    await _until(() => !DateTime.now().isBefore(expiresAt),
        'Initially valid selected descriptor expires');

    await state.play().timeout(_deadline);
    expect(requests, [
      [2],
      [2]
    ]);
    expect(f.wire.calls.where((call) => call == 'close'), ['close']);
    expect(f.engine.hasSignedQueueLease, isFalse);
    expect(state.snapshot.currentCueId, cue.cueId);
    expect(f.voice.loads.skip(loadsBeforePlay), [fresh]);
    expect(f.plays, [
      (source: f.files[0].uri, at: 0),
      (source: fresh, at: _seek.inMilliseconds),
    ]);
    expect(f.engine.isPlaying, isTrue);
  }, skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');

  Future<void> verifyNoStreams(EndOfQueueMode mode) async {
    final catalog = CatalogWire((_) => page([]));
    final radio = RadioRequestFixture();
    final f = await _fixture(messenger,
        count: 1, radio: radio, signedUrls: SignedAudioUrlService(catalog.api));
    final state = f.state
      ..setDiscoveryRadioSource(CatalogApi(catalog.api))
      ..setEndOfQueueMode(mode);
    final cue = state.snapshot.cues.single;
    expect(await state.activateSignedQueueTransport(() => true), isTrue);
    f.wire.atEnd = true;
    await f.wire.closeEntered.future.timeout(_deadline);
    await _until(
        () =>
            !f.engine.hasSignedQueueLease &&
            state.snapshot.continuationDisposition ==
                ContinuationDisposition.completed,
        'signed completion reached the ordinary queue');
    await pumpEventQueue();
    expect(f.signedEnds, [cue.queueItemId]);
    expect(state.snapshot.currentCueId, cue.cueId);
    expect(state.isPlaying, isFalse);
    expect(f.plays, hasLength(1));
    expect(catalog.requests, isEmpty);
    expect(radio.radioRequests, isEmpty);
  }

  test('a signed DJ tail cannot start Discovery radio after the lease drains',
      () => verifyNoStreams(EndOfQueueMode.discoveryRadio),
      skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');
  test('a signed DJ tail cannot start mixed-source radio after lease drain',
      () => verifyNoStreams(EndOfQueueMode.contextRadio),
      skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');

  for (final mode in _Tail.values) {
    test('signed natural EOF at Queue tail: ${mode.name}', () async {
      final signing = Completer<void>();
      final radio = RadioRequestFixture(signingGate: signing);
      final f = await _fixture(messenger, count: 1, radio: radio);
      final state = f.state;
      void releaseSigning() {
        if (!signing.isCompleted) signing.complete();
      }

      final cue = state.snapshot.cues.single;
      expect(await state.activateSignedQueueTransport(() => true), isTrue);
      try {
        if (mode == _Tail.endpointSeek) {
          // Public Queue Seek drains signed output and positions the stopped
          // ordinary clock. An explicit Play then produces a clock EOF, not
          // a traversal of the selected source.
          await state.seek(cue.sourceDuration);
          await state.play();
          await f.pool.syncAt(f.engine.positionMs);
          expect(f.engine.isPlaying, isTrue);
          final completed = f.engine.completedStream.first;
          f.clock.tickForTest();
          await completed.timeout(_deadline);
          await state.returnToLegacyQueueBackend().timeout(_deadline);
          expect(f.signedEnds, isEmpty);
          expect(f.engine.positionMs, 1000);
          expect(f.engine.isPlaying, isFalse);
          expect(radio.radioRequests, isEmpty);
          expect(radio.signingRequests, isEmpty);
          expect(state.snapshot.cues.single.cueId, cue.cueId);
          return;
        }

        f.wire.atEnd = true;
        await f.wire.closeEntered.future.timeout(_deadline);
        // A user-issued Return is not a passive barrier while Close is live:
        // it would revoke this EOF before the completion can be published.
        await _until(
            () =>
                !f.engine.hasSignedQueueLease &&
                state.snapshot.continuationDisposition !=
                    ContinuationDisposition.none,
            'Signed EOF publishes exhausted Queue after exact drain');
        expect(f.signedEnds, [cue.queueItemId]);
        expect(f.wire.calls.skip(f.wire.calls.indexOf('eof')),
            ['eof', 'park', 'close']);
        expect(f.engine.hasSignedQueueLease, isFalse);
        expect(f.engine.positionMs, 1000);
        expect(f.engine.isPlaying, isFalse);
        expect(state.snapshot.cues.single.cueId, cue.cueId);
        // The Queue lane has processed the actual signed EOF. Wait for the
        // authenticated client to reach signing while the response is held.
        await _until(() => radio.signingRequests.isNotEmpty,
            'Signed natural tail must reach Radio signing');
        final rank = radio.radioRequests.single;
        expect(rank.headers['authorization'], 'Bearer fixture-A');
        expect(jsonDecode(rank.body), {
          'context': 'song',
          'sources': 'library',
          'mode': 'playlist',
          'seedTrackIds': [1],
          'excludeTrackIds': [1],
          'limit': 5,
        });
        expect(radio.signingRequests.single.headers['authorization'],
            'Bearer fixture-A');
        expect(radio.signingBatches, [
          [91]
        ]);
        final nativeCalls = List<String>.of(f.wire.calls);
        final initial = (source: f.files[0].uri, at: 0);
        expect(f.plays, [initial]);
        final manual = mode == _Tail.manualDuringSigning;
        String? manualCue;
        if (manual) {
          await state.enqueue({'id': 90, 'title': 'Manual 90', 'duration': 5});
          manualCue = state.snapshot.cues.last.cueId;
          expect(state.snapshot.cues.first.cueId, cue.cueId);
        }
        releaseSigning();
        final nextId = manual ? 90 : 91;
        final nextPlay =
            (source: Uri.parse('https://example.com/$nextId.mp3'), at: 0);
        await _until(
            () =>
                state.snapshot.continuationDisposition ==
                ContinuationDisposition.none,
            'Ordinary Radio successor settles');
        expect(f.plays, [initial, nextPlay]);
        expect(f.engine.isPlaying, isTrue);
        expect(state.snapshot.cues.first.cueId, cue.cueId);
        expect(state.queue.map((item) => item.id), ['1', '$nextId']);
        expect(
            state.recommendations!.rows!
                .cast<OwnedPick>()
                .map((p) => p.track.id),
            [if (manual) 91, 90]);
        if (manual) expect(state.snapshot.currentCueId, manualCue);
        expect(f.wire.calls, nativeCalls,
            reason: 'Radio must stay on the ordinary engine');
        expect(radio.radioRequests, hasLength(1));
        expect(radio.signingBatches, [
          [91],
          if (manual) [90]
        ]);
      } finally {
        releaseSigning();
      }
    }, skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');
  }
}

Future<void> _until(bool Function() done, String reason) async {
  final elapsed = Stopwatch()..start();
  while (!done() && elapsed.elapsed < _deadline) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(done(), isTrue, reason: reason);
}

Future<
        ({
          List<File> files,
          _Runner wire,
          DefaultTimelineClock clock,
          _Load load,
          List<_Submission> plays,
          _Voice voice,
          VoicePool pool,
          PlaybackEngine engine,
          PlaybackState state,
          List<String?> signedEnds,
        })>
    _fixture(TestDefaultBinaryMessenger messenger,
        {int count = 3,
        int holdLoadIndex = 1,
        int? remote,
        RadioRequestFixture? radio,
        SignedAudioUrlService? signedUrls}) async {
  final temp = await Directory.systemTemp.createTemp('signed-queue-eof-');
  addTearDown(() => temp.delete(recursive: true));
  final path = await temp.resolveSymbolicLinks();
  final files = [
    for (final name in ['native', 'successor', 'next']) File('$path/$name.wav')
  ];
  for (final file in files.take(count)) {
    await file.writeAsBytes(_pcmWave());
  }
  final wire = _Runner(files.first.path);
  messenger.setMockMethodCallHandler(_channel, wire.handle);
  final store = FakePlaybackCacheStore();
  await store.upsertEntry(PlaybackCacheEntry(
    trackId: 1,
    localPath: files.first.path,
    fileSizeBytes: files.first.lengthSync(),
    lastAccessedAt: DateTime.utc(2026),
  ));
  final clock = DefaultTimelineClock(
      now: () => DateTime.utc(2026), uiTickInterval: const Duration(hours: 1));
  final load = _Load(files[holdLoadIndex].uri);
  final plays = <_Submission>[];
  final voice = _Voice(load, plays);
  final pool = VoicePool(
      clock: clock,
      voiceFactory: () => voice,
      maxVoices: 1,
      warmSpareVoices: 0);
  final engine = PlaybackEngine(clock: clock, voicePool: pool);
  final state = PlaybackState(engine,
      cacheManager: PlaybackCacheManager(
          store: store,
          cacheDirectoryProvider: () async => path,
          downloader: (_, __, {cancelToken, onProgress}) async =>
              throw StateError('No network download in signed EOF fixture')),
      localResolver: _Paths(files, remote),
      accountIdProvider: radio == null ? null : () async => 'same-account',
      signedAudioUrlService: signedUrls ??
          (radio == null
              ? SignedAudioUrlService.withRequester((_) async =>
                  throw StateError('No remote source in EOF fixture'))
              : SignedAudioUrlService(radio.api)));
  final signedEnds = <String?>[];
  final ends =
      engine.signedQueueEnds.listen((clip) => signedEnds.add(clip.queueItemId));
  addTearDown(() async {
    load.release();
    wire.drain = true;
    wire.releaseClose();
    await ends.cancel();
    await state.retireAccount();
    state.dispose();
    await engine.dispose();
    await clock.dispose();
  });
  await state.restore();
  if (radio != null) {
    state.setDiscoveryRadioSource(CatalogApi(radio.api));
    state.setEndOfQueueMode(EndOfQueueMode.similarRadio);
  }
  await state.playQueue([
    for (var i = 0; i < count; i++)
      {'id': i + 1, 'title': 'Track ${i + 1}', 'duration': 1},
  ]);
  return (
    files: files,
    wire: wire,
    clock: clock,
    load: load,
    plays: plays,
    voice: voice,
    pool: pool,
    engine: engine,
    state: state,
    signedEnds: signedEnds,
  );
}

final class _Paths implements LocalAudioArtifactResolver {
  _Paths(this.files, this.remote);
  final List<File> files;
  final int? remote;

  @override
  Future<String?> localAudioPath(int trackId) async =>
      trackId == remote || trackId > files.length
          ? null
          : files[trackId - 1].path;
}

final class _Load {
  _Load(this.target);
  final Uri target;
  final entered = Completer<_Submission>();
  final _released = Completer<void>();

  void release() {
    if (!_released.isCompleted) _released.complete();
  }
}

final class _Voice extends FakeVoice {
  _Voice(this.heldLoad, this.plays) : super('signed-eof-ordinary');
  final _Load heldLoad;
  final List<_Submission> plays;

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    if (source == heldLoad.target && !heldLoad.entered.isCompleted) {
      heldLoad.entered.complete((source: source, at: initialLocalPositionMs));
      await heldLoad._released.future;
    }
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> play() {
    plays.add((source: loads.last, at: currentLocalPositionMs!));
    return super.play();
  }
}

// Only the Runner boundary is synthetic. The validated Dart transport, clock,
// engine and VoicePool are the same owners used by the application's Queue.
final class _Runner {
  _Runner(this.incumbent);
  final String incumbent;
  final calls = <String>[];
  bool atEnd = false;
  bool holdClose = false;
  bool drain = true;
  bool refuseFirstClose = false;
  bool straightCue = false, released = false, withdrawEof = false;
  int probes = 0;
  String? failReservation;
  final reservations = <Map<Object?, Object?>>[];
  bool _playing = false;
  final closeEntered = Completer<void>();
  final _closeReleased = Completer<void>();

  void releaseClose() {
    if (!_closeReleased.isCompleted) _closeReleased.complete();
  }

  static const _identity = {
    'token': 'signed-eof-test',
    'sourceId': 1,
    'generation': 1
  };
  static const _extent = {'sourceFrames': _frames, 'sourceRateHz': _rate};

  Map<String, Object> _sample(int sequence, double frame,
          {bool playing = false, bool eof = false}) =>
      {
        ..._identity,
        ..._extent,
        'assignmentSequence': 1,
        'outputEpoch': 1,
        'traversalRevision': 2,
        'structuralSequence': sequence,
        'sourceFrame': frame,
        'renderedFrames': frame.toInt(),
        'naturalEndCount': eof ? 1 : 0,
        'eof': eof,
        'playing': playing,
        'rendererPlaying': playing,
        'ready': true,
        'missingPcm': false,
      };

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method == 'snapshot' && atEnd ? 'eof' : call.method);
    if (call.method == 'prepare') {
      final args = Map<String, Object?>.from(call.arguments as Map);
      expectCapturedPrepareKey(call.method, args);
      expect(args, {
        'path': incumbent,
        'localFileAuthorized': true,
        'sourceId': 1,
        'generation': 1,
        'baseRate': 1.0,
      });
      return {..._identity, ..._extent};
    }
    final args = Map<Object?, Object?>.from(call.arguments as Map);
    if (straightCue &&
        call.method == 'snapshot' &&
        args.containsKey('deferredCutoffSequence')) {
      expect(args, {'token': _identity['token'], 'deferredCutoffSequence': 4});
      probes++;
      if (failReservation == 'retry probe') {
        throw PlatformException(code: 'lost_reply');
      }
      return {
        ..._sample(4, _frames.toDouble(), eof: true),
        'deferredCutoffReady': released
      };
    }
    if (straightCue &&
        call.method == 'close' &&
        args['terminalObservation'] == true) {
      reservations.add(args);
      if (failReservation == 'first Close' ||
          released && failReservation == 'retry Close') {
        return {'drained': true, 'token': 'other-lease'};
      }
      return {
        'token': _identity['token'],
        'drained': released,
        if (released)
          'snapshot': {
            ..._sample(4, _frames.toDouble(), eof: true),
            if (withdrawEof) 'eof': false
          },
        if (!released) ...{'status': 'deferred', 'deferredCutoffSequence': 4}
      };
    }
    expect(call.arguments, {
      'token': _identity['token'],
      if (call.method == 'activate') 'sourceFrame': 0.0,
    });
    if (call.method == 'play') _playing = true;
    if (call.method == 'close') {
      final first = !closeEntered.isCompleted;
      if (first) closeEntered.complete();
      if (holdClose) await _closeReleased.future;
      return {
        'token': _identity['token'],
        'drained': drain && !(first && refuseFirstClose),
      };
    }
    return switch (call.method) {
      'activate' => {
          ..._sample(2, 0.0),
          'acceptedSourceFrame': 0.0,
          if (straightCue) ...{
            'transportCueVersion': 1,
            'straightPlayWithReceipt': true
          }
        },
      'play' => _sample(3, 1.0, playing: true),
      'snapshot' => atEnd
          ? _sample(4, _frames.toDouble(), eof: true)
          : _playing
              ? _sample(3, 1.0, playing: true)
              : _sample(2, 0.0),
      'park' => <String, Object>{},
      _ => throw StateError('Unexpected signed Runner call: ${call.method}'),
    };
  }
}

Uint8List _pcmWave() {
  const pcmBytes = _frames * 2;
  final bytes = Uint8List(44 + pcmBytes);
  final fields = ByteData.sublistView(bytes);
  void text(int offset, String value) =>
      bytes.setRange(offset, offset + value.length, value.codeUnits);
  void word(int offset, int value) =>
      fields.setUint32(offset, value, Endian.little);
  void short(int offset, int value) =>
      fields.setUint16(offset, value, Endian.little);
  text(0, 'RIFF');
  word(4, bytes.length - 8);
  text(8, 'WAVEfmt ');
  word(16, 16);
  short(20, 1);
  short(22, 1);
  word(24, _rate);
  word(28, _rate * 2);
  short(32, 2);
  short(34, 16);
  text(36, 'data');
  word(40, pcmBytes);
  return bytes;
}
