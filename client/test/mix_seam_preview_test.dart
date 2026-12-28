import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show LoopMode;
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_context.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/playback_session.dart'
    show MixSession, PlaybackSnapshot;
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/queue_timeline_controller.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/cache/playback_cache_entry.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/engine_audio_source_resolver.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/models/mix_plan.dart';
import 'package:open_music_player/models/timeline_clip.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire, client, reply;
import 'support/catalog_playback_fixture.dart' show CatalogPlaybackFixture;
import 'support/fake_playback_cache_store.dart';
import 'support/fake_voice.dart';

/// Seam preview borrows the one playback session and must hand it back
/// untouched. These tests drive the real [PlaybackState] against the real
/// queue timeline controller so "no state leaks after dismissal" is asserted
/// against actual queue/transport state rather than a spy.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final command in ['Preview', 'Library', 'Pause']) {
    test('$command wins during radio exit for a seam preview', () async {
      final f = CatalogPlaybackFixture();
      addTearDown(f.dispose);
      final p = f.player;
      await p.playTrack(_track(7, seconds: 120));
      final cue = p.snapshot.currentCueId;
      expect(await f.start(), isTrue);
      final starts = f.plays.length;
      final preview = _pendingTakeoverPreview(p);
      if (command == 'Library') await p.playTrack(_track(8, seconds: 120));
      if (command == 'Pause') await p.pause();
      await preview;
      await pumpEventQueue();
      expect(p.isPreviewingMixSeam, command == 'Preview');
      if (command == 'Library') {
        expect(f.plays.skip(starts), [Uri.file('/fixture/8.mp3')]);
        expect(p.currentItem?.id, '8');
        expect(p.isPlaying, isTrue);
      } else {
        if (command == 'Preview') {
          expect(p.isPlaying, isTrue);
          await p.endMixSeamPreview();
        } else {
          expect(f.plays.skip(starts), isEmpty);
        }
        expect(p.snapshot.currentCueId, cue);
        expect(p.isPlaying, isFalse);
      }
    });
  }

  test('held resolver sends callback failures to its caller', () async {
    final source = Uri.parse('/fixture/offline/7.wav');
    final entered = Completer<void>();
    final result = Completer<Object?>();
    final uncaught = <Object>[];
    runZonedGuarded(() {
      // Direct resolution turns a scheme-less local path into a file URI.
      final placement = TimelineClip.clamped(
          id: 'clip',
          trackId: '7',
          sourceDurationMs: 2000,
          sourceStartMs: 0,
          sourceEndMs: 2000,
          timelineStartMs: 0);
      _IssuerHeldResolver(source, entered, Completer<void>())
          .resolve(
            MixClip(placement: placement, audioSourceRef: source.toString()),
          )
          .then<void>(result.complete,
              onError: (Object error) => result.complete(error));
    }, (error, _) => uncaught.add(error));
    await Future<void>.delayed(Duration.zero);
    expect(result.isCompleted, isTrue,
        reason: 'the waiting caller was stranded; uncaught: $uncaught');
    expect(await result.future, isA<TestFailure>());
    expect(uncaught, isEmpty);
    expect(entered.isCompleted, isFalse);
  });

  for (final edit in [
    'remove while Close waits',
    'remove before Close',
    'reorder'
  ]) {
    test('pending preview keeps ordinary edit: $edit', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final clock = _PauseGateClock();
      final playback = _playbackState(
          clock: clock, localResolver: _TakeoverResolver(entered, release));
      addTearDown(playback.dispose);
      await playback.restore();
      await playback.playQueue([
        for (final id in [7, 8, 9]) _track(id, seconds: 120)
      ]);
      await playback.seek(const Duration(seconds: 17));
      final cue = playback.snapshot.currentCueId;
      final preview = _pendingTakeoverPreview(playback);
      try {
        await entered.future.timeout(_deadline);
        expect(clock.isPlaying, isFalse);
        final int plays = clock.playCalls;
        if (edit == 'remove while Close waits') {
          clock.holdSeek = true;
          final removal = playback.removeFromQueue(1);
          try {
            expect(await clock.seekDispatched.future.timeout(_deadline), 17000);
            final close = playback.endMixSeamPreview();
            clock.releaseSeek.complete();
            await removal.timeout(_deadline);
            await close.timeout(_deadline);
          } finally {
            if (!clock.releaseSeek.isCompleted) clock.releaseSeek.complete();
            await removal.timeout(_deadline);
          }
        } else {
          if (edit == 'reorder') {
            await playback.reorderPlaybackQueue(1, 2);
          } else {
            await playback.removeFromQueue(1);
          }
          await playback.endMixSeamPreview().timeout(_deadline);
        }
        expect(playback.queue.map((row) => row.id),
            edit == 'reorder' ? ['7', '9', '8'] : ['7', '9']);
        expect(playback.snapshot.currentCueId, cue);
        expect(playback.snapshot.localPosition.inSeconds, 17);
        expect(clock.playCalls, plays + 1);
        expect(clock.isPlaying, isTrue);
        expect(playback.isPreviewingMixSeam, isFalse);
      } finally {
        release.complete();
        await preview.timeout(_deadline);
      }
    });
  }

  for (final retire in [false, true]) {
    test('pending preview signer reply (retired=$retire)', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final (storage, signer, wire) = _authenticatedSigner(
          rollover: true,
          beforeFreshReply: () {
            entered.complete();
            return release.future;
          });
      final loads = <Uri>[];
      final playback = _playbackState(
          signer: signer,
          localResolver: _OfflinePreviewTracks(onlyTrack: 7),
          voiceFactory: () => _RecordingPreviewVoice(loads));
      addTearDown(playback.dispose);
      await playback.playQueue([_track(7, seconds: 120)]);
      await storage.saveTokens(
          accessToken: 'rollover-owner', refreshToken: 'rollover-refresh');
      final scope = storage.captureSession();
      final pending = _pendingTakeoverPreview(playback)
          .then<Object?>((_) => null, onError: (Object e) => e);
      try {
        await entered.future.timeout(_deadline);
        expect(wire.requests, hasLength(1));
        expect(scope.isCurrent, isTrue);
        expect(playback.queue.single.id, '7');
        if (retire) storage.beginAuthIntent();
      } finally {
        release.complete();
      }
      expect(await pending.timeout(_deadline), isNull);
      expect(playback.queue.map((row) => row.id), retire ? ['7'] : ['3', '4']);
      expect(loads.any((uri) => uri.host == 'example.com'), !retire);
      await playback.endMixSeamPreview();
      expect(playback.queue.single.id, '7');
      expect(playback.isPlaying, isTrue);
    });
  }

  test('pending preview treats retired empty resolution as cancellation',
      () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final (storage, signer, wire) = _authenticatedSigner();
    final playback = _playbackState(
        signer: signer, localResolver: _TakeoverResolver(entered, release));
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 120)]);
    final pending = _pendingTakeoverPreview(playback)
        .then<Object?>((_) => null, onError: (Object e) => e);
    try {
      await entered.future.timeout(_deadline);
      expect(playback.isPlaying, isFalse);
      storage.beginAuthIntent();
    } finally {
      release.complete();
    }
    expect(await pending.timeout(_deadline), isNull);
    expect(wire.requests, hasLength(1));
    await playback.endMixSeamPreview();
    expect(playback.queue.single.id, '7');
    expect(playback.isPreviewingMixSeam, isFalse);
    expect(playback.isPlaying, isFalse);
  });

  for (final partial in [true, false]) {
    test('current preview reports audio availability (partial=$partial)',
        () async {
      final signer = SignedAudioUrlService.withRequester((_) async => {
            'urls': [
              if (partial)
                {
                  'trackId': 3,
                  'url': 'https://objects.test/3.wav',
                  'expiresAt': DateTime.now()
                      .add(const Duration(hours: 1))
                      .toIso8601String(),
                }
            ],
            'unavailable': [
              if (!partial) {'trackId': 3, 'code': 'artifact_missing'},
              {'trackId': 4, 'code': 'artifact_missing'},
            ],
          });
      final playback = _playbackState(signer: signer);
      addTearDown(playback.dispose);
      if (partial) {
        await _pendingTakeoverPreview(playback);
        expect(playback.queue.map((row) => row.id), ['3', '4']);
        expect(playback.snapshot.cues.last.audioUnavailable, isTrue);
        expect(playback.isPlaying, isTrue);
      } else {
        await expectLater(
            _pendingTakeoverPreview(playback),
            throwsA(isA<SignedAudioUrlException>()
                .having((error) => error.code, 'code', 'AUDIO_UNAVAILABLE')));
        expect(playback.queue, isEmpty);
      }
      await playback.endMixSeamPreview();
      expect(playback.isPreviewingMixSeam, isFalse);
    });
  }

  test('pending preview Close does not retire a newer signing Play', () async {
    final previewEntered = Completer<void>();
    final releasePreview = Completer<void>();
    final playEntered = Completer<void>();
    final releasePlay = Completer<void>();
    final wire = Wire((request) async {
      final ids = (request.data as Map)['trackIds'] as List<int>;
      final renew = ids.singleOrNull == 7 &&
          !playEntered.isCompleted &&
          previewEntered.isCompleted;
      if (renew) {
        playEntered.complete();
        await releasePlay.future;
      }
      return reply({
        'urls': [
          for (final id in ids)
            {
              'trackId': id,
              'url': 'https://example.com/$id.mp3?renewed=$renew',
              'expiresAt': DateTime.now()
                  .add(Duration(seconds: renew ? 1200 : 30))
                  .toIso8601String(),
              'sourceRevision': List.filled(64, 'a').join(),
            }
        ],
        'unavailable': []
      });
    });
    final clock = _PauseGateClock();
    final playback = _playbackState(
        clock: clock,
        signer: SignedAudioUrlService(
            client(SecureStorage(tokenStorage: MemoryTokens()), wire)),
        localResolver: _TakeoverResolver(previewEntered, releasePreview));
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 120)]);
    await playback.pause();
    final preview = _pendingTakeoverPreview(playback);
    Future<void>? play;
    try {
      await previewEntered.future.timeout(_deadline);
      expect(clock.isPlaying, isFalse);
      final plays = clock.playCalls;
      play = playback.play();
      await playEntered.future.timeout(_deadline);
      final intent = playback.transportCommandGeneration;
      await playback.endMixSeamPreview().timeout(_deadline);
      expect(clock.playCalls, plays);
      releasePlay.complete();
      await play.timeout(_deadline);
      expect(playback.isPlaying, isTrue);
      expect(clock.playCalls, plays + 1);
      expect(playback.transportCommandGeneration, intent);
      expect(playback.currentItem?.extras?['url'], contains('renewed=true'));
      expect(playback.isPreviewingMixSeam, isFalse);
    } finally {
      if (!releasePlay.isCompleted) releasePlay.complete();
      releasePreview.complete();
      await play?.timeout(_deadline);
      await preview.timeout(_deadline);
    }
    expect(playback.queue.single.id, '7');
  });

  for (final initial in [false, true]) {
    for (final rejectFresh in [false, true]) {
      test(
          'authored start rejects demanded cues (initial=$initial, repeat=$rejectFresh)',
          () async {
        final requests = <List<int>>[];
        final rejected = <(String, String)>[];
        final storage = SecureStorage(tokenStorage: MemoryTokens());
        final wire = Wire((request) {
          final ids = (request.data as Map)['trackIds'] as List<int>;
          requests.add(List.of(ids));
          return reply({
            'urls': [
              for (final id in ids)
                {
                  'trackId': id,
                  'url':
                      'https://example.com/$id.mp3?sig=${requests.length == 1 ? 'initial' : 'fresh'}',
                  'expiresAt': DateTime.now()
                      .add(const Duration(hours: 1))
                      .toIso8601String(),
                  'sourceRevision': List.filled(64, 'a').join(),
                  'etag': 'same',
                  'sizeBytes': 512,
                }
            ],
            'unavailable': []
          });
        });
        final plays = <Uri>[];
        var armed = initial;
        final clock = _PauseGateClock();
        final playback = _playbackState(
            clock: clock,
            signer: SignedAudioUrlService(client(storage, wire)),
            voiceFactory: () => _RecordingPreviewVoice([], plays)
              ..onSeek = (uri) {
                if (!armed ||
                    (uri.query == 'sig=fresh' &&
                        !(rejectFresh && uri.path == '/1.mp3'))) {
                  return;
                }
                rejected.add((uri.path, uri.query));
                throw StateError('Object HTTP 403');
              });
        addTearDown(playback.dispose);
        final tracks = [_track(1, seconds: 200), _track(2, seconds: 200)];
        Future<void> start() => playback.playMixPlan(
            tracks, _plan(overlapMs: initial ? 200000 : 10000));
        int? position;
        if (!initial) {
          await start();
          await playback.pause();
          await playback.seekSessionTimeline(playback.snapshot, 195000);
          position = playback.snapshot.globalPosition.inMilliseconds;
          expect(position, 195000);
          armed = true;
          plays.clear();
        }
        final result = await (initial ? start() : playback.play())
            .then<Object?>((_) => null, onError: (Object e) => e);
        if (rejectFresh) {
          expect(result, isA<AuthoredSeekRejection>());
          expect(requests, [
            [1, 2],
            [1]
          ]);
          expect(rejected.toSet().toList(),
              [('/1.mp3', 'sig=initial'), ('/1.mp3', 'sig=fresh')]);
          expect(clock.isPlaying, isFalse);
          expect(plays, isEmpty);
        } else {
          expect(result, isNull);
          expect(requests, [
            [1, 2],
            [1],
            [2]
          ]);
          expect(rejected.toSet().toList(),
              [('/1.mp3', 'sig=initial'), ('/2.mp3', 'sig=initial')]);
          expect(clock.isPlaying, isTrue);
          expect(
              plays.map((uri) => (uri.path, uri.query)),
              unorderedEquals(
                  [('/1.mp3', 'sig=fresh'), ('/2.mp3', 'sig=fresh')]));
        }
        expect(playback.snapshot.globalPosition.inMilliseconds, position ?? 0);
      });
    }
  }

  for (final missing in [false, true]) {
    test('authored checkpoint catalog extent (explicit missing=$missing)',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final tracks = [
        _track(1, seconds: 200),
        {..._track(2, seconds: 200), 'playlistDurationMs': 200500}
      ];
      final session =
          MixSession.fromMixPlan(plan: _plan(overlapMs: 10000), queue: const [
        MediaItem(id: '1', title: 'Track 1', duration: Duration(seconds: 200)),
        MediaItem(
            id: '2',
            title: 'Track 2',
            duration: Duration(milliseconds: 200500)),
      ]);
      final store = QueuePersistenceStore();
      await store.save(QueueSnapshot(
          tracks: tracks,
          session: session,
          positionMs: 33000,
          globalPositionMs: 33000));
      final bytes = await _readCheckpointBytes();
      final signer = SignedAudioUrlService.withRequester((_) async => {
            'urls': [
              for (final id in (missing ? [1] : [1, 2]))
                {
                  'trackId': id,
                  'url': 'https://objects.test/$id.wav',
                  'expiresAt': DateTime.now()
                      .add(const Duration(hours: 1))
                      .toIso8601String(),
                }
            ],
            'unavailable': [
              if (missing) {'trackId': 2, 'code': 'AUDIO_UNAVAILABLE'}
            ],
          });
      final clock = _PauseGateClock();
      final playback =
          _playbackState(clock: clock, signer: signer, store: store);
      addTearDown(playback.dispose);
      await playback.restore();
      expect(clock.playCalls, 0);
      expect(await _readCheckpointBytes(), bytes);
      if (missing) {
        expect(playback.queue.map((row) => row.id), ['1', '2']);
        expect(playback.snapshot.currentCueId, 'clip-1');
        expect(playback.snapshot.globalPosition.inMilliseconds, 33000);
        expect(playback.snapshot.cues[1].sourceDuration.inMilliseconds, 200500);
        expect(playback.snapshot.cues[1].audioUnavailable, isTrue);
      } else {
        expect(playback.queue, isEmpty);
      }
    });
  }

  for (final fromPosition in [false, true]) {
    test(
        'Close cancels a fresh capture on ordinary row 9 (position callback: '
        '$fromPosition)', () async {
      final (storage, signer, wire) = _authenticatedSigner();
      final oldEntered = Completer<void>();
      final releaseOld = Completer<void>();
      final freshEntered = Completer<void>();
      final releaseFresh = Completer<void>();
      final clock = _TakeoverClock();
      final loads = <Uri>[];
      final plays = <Uri>[];
      final playback = _playbackState(
        clock: clock,
        signer: signer,
        localResolver: _PositionCloseResolver(
            oldEntered, releaseOld, freshEntered, releaseFresh),
        voiceFactory: () => _RecordingPreviewVoice(loads, plays),
      );
      addTearDown(playback.dispose);
      await playback.restore();
      await playback.playQueue([_track(7, seconds: 120)]);
      final issuer = issuedRemoteUrlForItem(playback.currentItem!)!;
      await _startHandbackPreview(playback);
      storage.beginAuthIntent();
      expect(issuer.isCurrent(), isFalse);
      await playback.endMixSeamPreview().timeout(_deadline);
      expect(playback.queue, isEmpty);
      expect(playback.isPreviewingMixSeam, isFalse);
      await storage.saveTokens(
          accessToken: 'fixture-owner', refreshToken: 'fixture-refresh');

      Future<void> retarget() => playback.previewMixSeam(
            [_track(5, seconds: 200), _track(6, seconds: 200)],
            _plan(overlapMs: 10000, trackIds: ['5', '6']),
            seamIndex: 0,
          );
      final old = _pendingTakeoverPreview(playback);
      final dispatched = Completer<void>();
      Future<void>? fresh, close, later;
      StreamSubscription<Duration>? positions;
      var armed = false;
      late final PlaybackSnapshot ordinary;
      late final (int, int, int) ordinaryCalls;
      late final List<Uri> ordinaryLoads, ordinaryPlays;
      late final int intent, signCount;
      void startThenClose() {
        if (dispatched.isCompleted || playback.currentItem?.id != '9') return;
        ordinary = playback.snapshot;
        ordinaryCalls = clock.calls;
        ordinaryLoads = List.of(loads);
        ordinaryPlays = List.of(plays);
        signCount = wire.requests.length;
        fresh = retarget();
        intent = playback.transportCommandGeneration;
        close = playback.endMixSeamPreview();
        dispatched.complete();
      }

      try {
        await oldEntered.future.timeout(_deadline);
        expect(playback.isPreviewingMixSeam, isTrue);
        clock.holdSeek = true;
        final inserted = playback.enqueueAll([_track(9, seconds: 120)]);
        expect(await clock.seekDispatched.future.timeout(_deadline), 0);
        if (fromPosition) {
          positions = playback.positionStream.listen((_) {
            if (armed) startThenClose();
          });
        }
        // Drain the position seed before the real insertion seek publishes.
        await Future<void>.delayed(Duration.zero);
        expect(dispatched.isCompleted, isFalse);
        armed = true;
        clock.releaseSeek.complete();
        expect(await inserted.timeout(_deadline), 1);
        if (!fromPosition) {
          await Future<void>.delayed(Duration.zero);
          startThenClose();
        }
        await dispatched.future.timeout(_deadline);
        await close!.timeout(_deadline);
        await Future.any([freshEntered.future, fresh!]).timeout(_deadline);
        expect(releaseOld.isCompleted, isFalse);
        releaseFresh.complete();
        await fresh!.timeout(_deadline);

        expect(playback.queue.map((item) => item.id), ['9'],
            reason: 'Close must cancel the fresh capture before it can '
                'replace the accepted ordinary row');
        expect(freshEntered.isCompleted, isFalse);
        expect(playback.currentItem, same(ordinary.currentMediaItem));
        expect(playback.snapshot.currentCueId, ordinary.currentCueId);
        expect(playback.snapshot.localPosition, ordinary.localPosition);
        expect(playback.isPreviewingMixSeam, isFalse);
        expect(playback.isPlaying, isFalse);
        expect(playback.transportCommandGeneration, intent);
        expect(clock.calls, ordinaryCalls);
        expect(loads, ordinaryLoads);
        expect(plays, ordinaryPlays);
        expect(wire.requests, hasLength(signCount));
        // Let the zero-debounce checkpoint timer submit the insertion save.
        await Future<void>.delayed(Duration.zero);
        final bytes = await _readCheckpointBytes();
        expect(QueueSnapshot.decode(bytes).tracks.single['id'].toString(), '9');

        // Only a new, deliberate Retarget may now play the seam. The obsolete
        // resolver is still held when the new preview takes ownership.
        later = retarget();
        await later.timeout(_deadline);
        expect(playback.queue.map((item) => item.id), ['5', '6']);
        expect(playback.isPlaying, isTrue);
        expect(playback.isPreviewingMixSeam, isTrue);
        expect(plays.skip(ordinaryPlays.length),
            [Uri.file('/fixture/offline/5.wav')]);
        final laterCalls = clock.calls;
        final laterLoads = List<Uri>.of(loads);
        final laterPlays = List<Uri>.of(plays);
        releaseOld.complete();
        await old.timeout(_deadline);
        expect(playback.queue.map((item) => item.id), ['5', '6']);
        expect(playback.isPlaying, isTrue);
        expect(playback.isPreviewingMixSeam, isTrue);
        expect(clock.calls, laterCalls);
        expect(loads, laterLoads);
        expect(plays, laterPlays);
        expect(wire.requests, hasLength(signCount));
        expect(await _readCheckpointBytes(), bytes);

        await playback.endMixSeamPreview().timeout(_deadline);
        expect(playback.queue.map((item) => item.id), ['9']);
        expect(playback.isPlaying, isFalse);
        expect(playback.isPreviewingMixSeam, isFalse);
        expect(await _readCheckpointBytes(), bytes);
      } finally {
        await positions?.cancel();
        if (!clock.releaseSeek.isCompleted) clock.releaseSeek.complete();
        if (!releaseOld.isCompleted) releaseOld.complete();
        if (!releaseFresh.isCompleted) releaseFresh.complete();
        await old.timeout(_deadline);
        await fresh?.timeout(_deadline);
        await later?.timeout(_deadline);
      }
    });
  }

  test('Close still returns the installed preview during a fresh Retarget',
      () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final playback =
        _playbackState(localResolver: _TakeoverResolver(entered, release));
    addTearDown(playback.dispose);
    await playback.restore();
    await playback.playQueue([_track(9, seconds: 120)]);
    await playback.seek(const Duration(seconds: 17));
    await _startHandbackPreview(playback);
    final bytes = await _readCheckpointBytes();
    expect(playback.queue.map((item) => item.id), ['1', '2']);
    expect(playback.isPlaying, isTrue);
    final retarget = _pendingTakeoverPreview(playback);
    final close = playback.endMixSeamPreview();
    try {
      await close.timeout(_deadline);
      expect(playback.queue.map((item) => item.id), ['9']);
      expect(playback.snapshot.localPosition, const Duration(seconds: 17));
      expect(playback.isPlaying, isTrue);
      expect(playback.isPreviewingMixSeam, isFalse);
      expect(await _readCheckpointBytes(), bytes);
      await retarget.timeout(_deadline);
      expect(entered.isCompleted, isFalse);
    } finally {
      release.complete();
      await retarget.timeout(_deadline);
    }
  });

  for (final order in [
    'before capture',
    'before Close',
    'before resolution',
    'before queued Close admission'
  ]) {
    test('ordinary enqueue ownership: $order', () async {
      final (storage, signer, wire) = _authenticatedSigner();
      final entered = Completer<void>();
      final release = Completer<void>();
      final clock = _TakeoverClock();
      final loads = <Uri>[];
      final plays = <Uri>[];
      final playback = _playbackState(
          clock: clock,
          signer: signer,
          localResolver: _TakeoverResolver(entered, release),
          voiceFactory: () => _RecordingPreviewVoice(loads, plays));
      addTearDown(playback.dispose);
      await playback.restore();
      await playback.playQueue([_track(7, seconds: 120)]);
      final issuer = issuedRemoteUrlForItem(playback.currentItem!)!;
      await _startHandbackPreview(playback);
      storage.beginAuthIntent();
      expect(issuer.isCurrent(), isFalse);
      await playback.endMixSeamPreview().timeout(_deadline);
      expect(playback.queue, isEmpty);
      expect(playback.isPreviewingMixSeam, isFalse);
      await storage.saveTokens(
          accessToken: 'fixture-owner', refreshToken: 'fixture-refresh');
      Future<void> insert() async {
        expect(await playback.enqueueAll([_track(9, seconds: 120)]), 1);
      }

      if (order == 'before capture') await insert();
      final pending = _pendingTakeoverPreview(playback);
      final insertAtSeek = Completer<void>();
      final releaseInsert = Completer<void>();
      final laneHeld = Completer<void>();
      final releaseLane = Completer<void>();
      Future<void>? insertion, barrier, closing;
      var closeSettled = false;
      try {
        await entered.future.timeout(_deadline);
        expect(playback.isPreviewingMixSeam, isTrue);
        expect(playback.queue.map((x) => x.id),
            order == 'before capture' ? ['9'] : isEmpty);
        if (order == 'before queued Close admission') {
          clock.beforeSeek = (ms) async {
            expect(ms, 0);
            insertAtSeek.complete();
            await releaseInsert.future;
          };
          insertion = insert();
          await insertAtSeek.future.timeout(_deadline);
          clock.beforeSeek = (ms) async {
            expect(ms, 0);
            laneHeld.complete();
            await releaseLane.future;
          };
          barrier = playback.seek(Duration.zero);
          expect(playback.isPreviewingMixSeam, isTrue);
          closing = playback.endMixSeamPreview().then<void>((_) {
            closeSettled = true;
          });
          releaseInsert.complete();
          await insertion.timeout(_deadline);
          await laneHeld.future.timeout(_deadline);
          expect(closeSettled, isFalse);
        } else if (order != 'before capture') {
          await insert();
        }
        await Future<void>.delayed(Duration.zero);
        final before = playback.snapshot;
        final rows = playback.queue.toList();
        expect(rows.map((x) => x.id), ['9']);
        expect(before.currentMediaItem, same(rows.single));
        expect(before.currentQueueIndex, 0);
        expect(before.localPosition, Duration.zero);
        expect(before.playing, isFalse);
        expect(playback.playbackContext, isNull);
        final bytes = await _readCheckpointBytes();
        final saved = QueueSnapshot.decode(bytes);
        expect(saved.tracks.single['id'].toString(), '9');
        expect(saved.session!.clips.single.queueItemId,
            before.cues.single.queueItemId);
        final calls = clock.calls;
        final voiceLoads = List<Uri>.of(loads);
        final voicePlays = List<Uri>.of(plays);
        final signerCalls = wire.requests.length;
        if (order == 'before resolution') {
          release.complete();
          await pending.timeout(_deadline);
          print(
              'takeover $order after resolve: rows=${playback.queue.map((x) => x.id).toList()} playing=${playback.isPlaying} loads=${loads.skip(voiceLoads.length).toList()}');
          expect(playback.queue, orderedEquals(rows),
              reason:
                  'resolution alone must not adopt the obsolete preview sources');
          expect(playback.isPreviewingMixSeam, isFalse);
        }
        if (closing == null) {
          await playback.endMixSeamPreview().timeout(_deadline);
        } else {
          releaseLane.complete();
          await barrier!.timeout(_deadline);
          await closing.timeout(_deadline);
        }
        if (!release.isCompleted) release.complete();
        await pending.timeout(_deadline);
        final after = await _readCheckpointBytes();
        print(
            'takeover $order after Close: rows=${playback.queue.map((x) => x.id).toList()} durableEqual=${after == bytes} transport=${clock.calls} baseline=$calls');
        expect(playback.queue, orderedEquals(rows),
            reason: 'Close must not erase an accepted ordinary occurrence');
        expect(playback.snapshot.currentCueId, before.currentCueId);
        expect(playback.snapshot.cues.single.queueItemId,
            before.cues.single.queueItemId);
        expect(playback.snapshot.sessionId, before.sessionId);
        expect(playback.snapshot.localPosition, before.localPosition);
        expect(playback.snapshot.globalPosition, before.globalPosition);
        expect(playback.currentIndex, 0);
        expect(
            localArtifactPath(playback.currentItem!), '/fixture/offline/9.wav');
        expect(playback.playbackContext, isNull);
        expect(playback.isPlaying, isFalse);
        expect(playback.isPreviewingMixSeam, isFalse);
        expect(after, bytes);
        expect(wire.requests, hasLength(signerCalls));
        if (order != 'before capture') {
          expect(playback.currentItem, same(rows.single));
          expect(clock.calls, calls);
          expect(loads, voiceLoads);
          expect(plays, voicePlays);
        }
      } finally {
        if (!releaseInsert.isCompleted) releaseInsert.complete();
        if (!releaseLane.isCompleted) releaseLane.complete();
        if (!release.isCompleted) release.complete();
        await insertion?.timeout(_deadline);
        await barrier?.timeout(_deadline);
        await closing?.timeout(_deadline);
        await pending.timeout(_deadline);
      }
    });
  }

  for (final newer in [
    'none',
    'initially paused',
    'Pause',
    'Stop',
    'seek',
    'replacement',
    'Play',
    'Close during insertion',
    'Pause after Close during insertion',
  ]) {
    test('pending preview pause after bulk enqueue: $newer', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final clock = _TakeoverClock();
      final store = _CountingCheckpoint();
      final loads = <Uri>[];
      final plays = <Uri>[];
      final requests = <List<int>>[];
      final a = Uri.file('/fixture/offline/7.wav');
      final playback = _playbackState(
        clock: clock,
        store: store,
        localResolver: _ListeningArtifacts(),
        voiceFactory: () => _RecordingPreviewVoice(loads, plays),
        beforeResolve: (ids) async {
          requests.add(List.of(ids));
          if (ids.contains(3)) {
            entered.complete();
            await release.future;
          }
        },
      );
      addTearDown(playback.dispose);
      await playback.restore();
      await playback.playQueue([_track(7, seconds: 120)]);
      await playback.seek(const Duration(seconds: 17));
      expect(playback.isPlaying, isTrue);
      expect(plays, isNotEmpty);
      expect(plays.last, a);
      if (newer == 'initially paused') await playback.pause();
      final beforePreview = clock.calls;
      final pending = _pendingTakeoverPreview(playback);
      Future<void>? close;
      Future<void>? pause;
      Future<int>? insertion;
      try {
        await entered.future.timeout(_deadline);
        expect(requests, [
          [3, 4]
        ]);
        expect(playback.isPreviewingMixSeam, isTrue);
        expect(playback.isPlaying, isFalse);
        expect(clock.calls,
            (beforePreview.$1 + 1, beforePreview.$2, beforePreview.$3));
        final closeWhileInserting = newer.endsWith('during insertion');
        if (closeWhileInserting) clock.holdSeek = true;
        insertion = playback.enqueueAll([_track(9, seconds: 120)]);
        if (closeWhileInserting) {
          expect(await clock.seekDispatched.future.timeout(_deadline), 17000);
          close = playback.endMixSeamPreview();
          if (newer.startsWith('Pause')) pause = playback.pause();
          clock.releaseSeek.complete();
        }
        expect(await insertion.timeout(_deadline), 1);
        await pause?.timeout(_deadline);
        expect(playback.queue.map((row) => row.id), ['7', '9']);
        switch (newer) {
          case 'Pause':
            await playback.pause();
          case 'Stop':
            await playback.stop();
          case 'seek':
            await playback.seek(const Duration(seconds: 21));
          case 'replacement':
            await playback.playQueue([_track(8, seconds: 120)]);
            expect(playback.currentItem?.id, '8');
          case 'Play':
            await playback.play();
        }
        await Future<void>.delayed(Duration.zero);
        final before = playback.snapshot;
        final rows = List.of(playback.queue);
        final bytes = await _readCheckpointBytes();
        final writes = store.writes;
        final calls = clock.calls;
        final played = plays.length;
        final loaded = loads.length;
        expect(QueueSnapshot.decode(bytes).tracks.map((row) => '${row['id']}'),
            rows.map((row) => row.id));
        final userStartedPlayback = newer == 'Play' || newer == 'replacement';
        if (!closeWhileInserting) {
          expect(before.playing, userStartedPlayback);
          expect(playback.isPreviewingMixSeam, isFalse);
        }
        await (close ?? playback.endMixSeamPreview()).timeout(_deadline);
        expect(release.isCompleted, isFalse);
        release.complete();
        await pending.timeout(_deadline);
        await playback.endMixSeamPreview().timeout(_deadline);
        await Future<void>.delayed(Duration.zero);
        final resumes = newer == 'none' || newer == 'Close during insertion';
        expect(playback.queue, orderedEquals(rows));
        expect(playback.currentItem, same(before.currentMediaItem));
        expect(playback.snapshot.currentCueId, before.currentCueId);
        expect(playback.snapshot.cues.map((cue) => cue.queueItemId),
            before.cues.map((cue) => cue.queueItemId));
        expect(playback.snapshot.sessionId, before.sessionId);
        expect(playback.snapshot.globalPosition, before.globalPosition);
        expect(playback.snapshot.localPosition, before.localPosition);
        expect(playback.isPreviewingMixSeam, isFalse);
        expect(
          playback.isPlaying,
          resumes || userStartedPlayback,
          reason: 'Close must release only the preview-caused pause',
        );
        if (!closeWhileInserting) {
          expect(
              clock.calls, (calls.$1, calls.$2 + (resumes ? 1 : 0), calls.$3));
          expect(plays.skip(played), resumes ? [a] : isEmpty);
          expect(store.writes, writes);
        }
        expect(loads.skip(loaded), isEmpty);
        expect(loads.any((uri) => uri.host == 'example.com'), isFalse);
        expect(await _readCheckpointBytes(), bytes);
        expect(requests, [
          [3, 4]
        ]);
      } finally {
        if (!clock.releaseSeek.isCompleted) clock.releaseSeek.complete();
        if (!release.isCompleted) release.complete();
        await insertion?.timeout(_deadline);
        await pause?.timeout(_deadline);
        await close?.timeout(_deadline);
        await pending.timeout(_deadline);
      }
    });
  }

  for (final action in ['Add to queue', 'Play next', 'Jam append']) {
    test('ordinary enqueue ownership: populated $action', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final clock = _TakeoverClock();
      final loads = <Uri>[];
      final plays = <Uri>[];
      final playback = _playbackState(
          clock: clock,
          localResolver: _TakeoverResolver(entered, release),
          voiceFactory: () => _RecordingPreviewVoice(loads, plays));
      addTearDown(playback.dispose);
      await playback.restore();
      const context = PlaybackContext(
          kind: PlaybackContextKind.playlist,
          id: 'ordinary',
          label: 'Ordinary');
      await playback.playQueue(
          [_track(7, seconds: 120), _track(8, seconds: 120)],
          context: context);
      await playback.seek(const Duration(seconds: 17));
      // Queue edits alone must not start intentionally paused playback.
      await playback.pause();
      final pending = _pendingTakeoverPreview(playback);
      try {
        await entered.future.timeout(_deadline);
        String? jamReceipt;
        switch (action) {
          case 'Play next':
            await playback.playNext(_track(9, seconds: 120));
          case 'Add to queue':
            await playback.enqueue(_track(9, seconds: 120));
          case 'Jam append':
            jamReceipt = await playback.admitJamRequest(
                jamId: 'fixture-jam',
                requestId: 'fixture-request',
                track: _track(9, seconds: 120),
                expectedSessionId: playback.snapshot.sessionId,
                stillCurrent: () => true);
            expect(jamReceipt, isNotEmpty);
        }
        await Future<void>.delayed(Duration.zero);
        final before = playback.snapshot;
        final rows = playback.queue.toList();
        final bytes = await _readCheckpointBytes();
        final saved = QueueSnapshot.decode(bytes);
        final expectedRows =
            action == 'Jam append' ? ['7', '8', '9'] : ['7', '9', '8'];
        expect(rows.map((x) => x.id), expectedRows);
        expect(saved.tracks.map((x) => x['id'].toString()), expectedRows);
        if (jamReceipt != null) {
          expect(before.cues.last.queueItemId, jamReceipt);
        }
        expect(saved.session!.clips.map((x) => x.queueItemId),
            before.cues.map((x) => x.queueItemId));
        expect(before.localPosition.inSeconds, 17);
        final calls = clock.calls;
        final voiceLoads = List<Uri>.of(loads);
        final voicePlays = List<Uri>.of(plays);
        await playback.endMixSeamPreview().timeout(_deadline);
        release.complete();
        await pending.timeout(_deadline);
        print(
            'takeover populated $action rows=${playback.queue.map((x) => x.id).toList()} transport=${clock.calls} baseline=$calls');
        expect(playback.queue, orderedEquals(rows));
        expect(playback.currentItem, same(rows.first));
        expect(playback.snapshot.cues.map((x) => x.queueItemId),
            before.cues.map((x) => x.queueItemId));
        expect(playback.snapshot.currentCueId, before.currentCueId);
        expect(playback.snapshot.currentQueueIndex, 0);
        expect(playback.snapshot.globalPosition, before.globalPosition);
        expect(playback.snapshot.localPosition, before.localPosition);
        expect(playback.playbackContext, same(context));
        expect(playback.isPlaying, isFalse);
        expect(playback.isPreviewingMixSeam, isFalse);
        expect(clock.calls, calls);
        expect(loads, voiceLoads);
        expect(plays, voicePlays);
        expect(await _readCheckpointBytes(), bytes);
      } finally {
        if (!release.isCompleted) release.complete();
        await pending.timeout(_deadline);
      }
    });
  }

  test(
      'ordinary enqueue ownership: no-op and refused insertion preserve handback',
      () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final clock = _TakeoverClock();
    final playback = _playbackState(
        clock: clock, localResolver: _TakeoverResolver(entered, release));
    addTearDown(playback.dispose);
    await playback.restore();
    await playback.playQueue([_track(7, seconds: 120)]);
    await playback.seek(const Duration(seconds: 17));
    final original = playback.snapshot;
    final pending = _pendingTakeoverPreview(playback);
    final jamResolved = Completer<void>();
    final laneHeld = Completer<void>();
    final releaseLane = Completer<void>();
    Future<void>? held, refusal;
    try {
      await entered.future.timeout(_deadline);
      expect(await playback.enqueueAll([]), 0);
      expect(await playback.enqueueAll([_track(7, seconds: 120)]), 0);
      clock.beforeSeek = (_) {
        laneHeld.complete();
        return releaseLane.future;
      };
      // The barrier does not move the parked incumbent's cursor.
      held = playback.seek(const Duration(seconds: 17));
      await laneHeld.future.timeout(_deadline);
      var checks = 0;
      var eligible = true;
      refusal = expectLater(
          playback.admitJamRequest(
              jamId: 'fixture-jam',
              requestId: 'fixture-request',
              track: _track(9, seconds: 120),
              expectedSessionId: original.sessionId,
              stillCurrent: () {
                if (++checks == 2) jamResolved.complete();
                return eligible;
              }),
          throwsA(isA<StateError>().having((error) => error.message, 'message',
              'Jam admission is no longer current')));
      await jamResolved.future.timeout(_deadline);
      eligible = false;
      releaseLane.complete();
      await held.timeout(_deadline);
      await refusal.timeout(_deadline);
      expect(checks, 3,
          reason:
              'refusal must occur on the controller lane after source resolution');
      expect(playback.queue.map((x) => x.id), ['7']);
      expect(playback.isPreviewingMixSeam, isTrue);
      final bytes = await _readCheckpointBytes();
      final playCount = clock.playCalls;
      await playback.endMixSeamPreview().timeout(_deadline);
      expect(playback.isPreviewingMixSeam, isFalse);
      expect(playback.isPlaying, isTrue);
      expect(clock.playCalls, playCount + 1);
      expect(playback.snapshot.currentCueId, original.currentCueId);
      expect(playback.snapshot.localPosition.inSeconds, 17);
      expect(await _readCheckpointBytes(), bytes);
    } finally {
      if (!releaseLane.isCompleted) releaseLane.complete();
      release.complete();
      await held?.timeout(_deadline);
      await refusal?.timeout(_deadline);
      await pending.timeout(_deadline);
    }
  });

  test('ordinary enqueue ownership: source renewal is not an insertion',
      () async {
    final clock = _TakeoverClock();
    final controller = QueueTimelineController(PlaybackEngine.withClock(
        clock: clock, voiceFactory: () => FakeVoice('renewal')));
    addTearDown(controller.dispose);
    const row = MediaItem(
        id: '7',
        title: 'Track 7',
        duration: Duration(minutes: 2),
        extras: {'url': 'https://example.com/7.mp3'});
    await controller.setQueue([row]);
    await controller.seek(const Duration(seconds: 17));
    final loan = await controller.captureQueueForMixPreview();
    final source = controller.queueSourceGeneration;
    final incarnation = controller.queueIncarnation;
    final before = controller.snapshot;
    final renewed =
        row.copyWith(extras: {'url': 'https://example.com/7-renewed.mp3'});
    expect(
        await controller.renewQueueItemSource(
            0, (live) => (item: renewed, differentRendition: false),
            guard: () => true, canPublish: () => true),
        greaterThan(source));
    expect(controller.queueIncarnation, incarnation);
    expect(controller.snapshot.currentMediaItem, same(renewed));
    expect(controller.snapshot.currentCueId, before.currentCueId);
    expect(controller.snapshot.localPosition, before.localPosition);
    expect(controller.ownsMixPreviewIncumbent(loan, installedIncarnation: null),
        isTrue);
  });

  test(
      'ordinary enqueue ownership: an installed preview splice stays transient across Retarget',
      () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final clock = _TakeoverClock();
    final playback = _playbackState(
        clock: clock, localResolver: _TakeoverResolver(entered, release));
    addTearDown(playback.dispose);
    await playback.restore();
    const context = PlaybackContext(
        kind: PlaybackContextKind.playlist, id: 'ordinary', label: 'Ordinary');
    await playback.playQueue([_track(7, seconds: 120)], context: context);
    await playback.seek(const Duration(seconds: 17));
    await playback.pause();
    final bytes = await _readCheckpointBytes();
    await _startHandbackPreview(playback);
    final retarget = _pendingTakeoverPreview(playback);
    try {
      await entered.future.timeout(_deadline);
      expect(await playback.enqueueAll([_track(9, seconds: 120)]), 1);
      expect(playback.queue.map((x) => x.id), ['1', '9', '2']);
      expect(playback.isPreviewingMixSeam, isTrue);
      expect(await _readCheckpointBytes(), bytes);
      release.complete();
      await retarget.timeout(_deadline);
      expect(playback.queue.map((x) => x.id), ['3', '4']);
      expect(playback.isPlaying, isTrue);
      expect(await _readCheckpointBytes(), bytes);
      await playback.endMixSeamPreview().timeout(_deadline);
      expect(playback.queue.map((x) => x.id), ['7']);
      expect(playback.snapshot.localPosition.inSeconds, 17);
      expect(playback.playbackContext, same(context));
      expect(playback.isPlaying, isFalse);
      expect(await _readCheckpointBytes(), bytes);
    } finally {
      if (!release.isCompleted) release.complete();
      await retarget.timeout(_deadline);
    }
  });

  for (final newerPause in [false, true]) {
    test(
        'independent close after installed clear: Pause during unload=$newerPause',
        () async {
      final clock = _PauseGateClock();
      final (storage, signer, wire) = _authenticatedSigner();
      final entered = Completer<void>();
      final release = Completer<void>();
      final loads = <Uri>[];
      final plays = <Uri>[];
      final unloads = <Uri>[];
      final preview = Uri.file('/fixture/offline/1.wav');
      bool watchUnload = false;
      final playback = _playbackState(
        clock: clock,
        signer: signer,
        localResolver: _OfflinePreviewTracks(exceptTrack: 7),
        voiceFactory: () =>
            _IndependentHeldUnloadVoice(loads, plays, (uri) async {
          if (!watchUnload || uri != preview) return;
          unloads.add(uri);
          if (!entered.isCompleted) entered.complete();
          await release.future;
        }),
      );
      addTearDown(playback.dispose);
      await playback.restore();
      await playback.playQueue([_track(7, seconds: 220)]);
      final issuer = issuedRemoteUrlForItem(playback.currentItem!)!;
      await playback.previewMixSeam(
        [_track(1, seconds: 200), _track(2, seconds: 200)],
        _plan(overlapMs: 10000),
        seamIndex: 0,
        context: const PlaybackContext(
            kind: PlaybackContextKind.playlist,
            id: 'preview',
            label: 'Preview'),
      );
      expect(plays.last, preview);
      expect(clock.isPlaying, isTrue);
      expect(issuer.isCurrent(), isTrue);
      storage.beginAuthIntent();
      expect(issuer.isCurrent(), isFalse);
      final before = await _readCheckpointBytes();
      final requestCount = wire.requests.length;
      loads.clear();
      plays.clear();
      watchUnload = true;
      final closing = playback.endMixSeamPreview();
      Future<void>? pause;
      try {
        await entered.future.timeout(_deadline);
        expect(clock.isPlaying, isFalse);
        expect(unloads, [preview]);
        expect(playback.queue, isEmpty);
        if (newerPause) pause = playback.pause();
      } finally {
        release.complete();
        await closing.timeout(_deadline);
        await pause?.timeout(_deadline);
      }
      expect(playback.queue, isEmpty);
      expect(playback.snapshot.cues, isEmpty);
      expect(clock.isPlaying, isFalse);
      expect(unloads, [preview]);
      expect(loads, isEmpty);
      expect(plays, isEmpty);
      expect(wire.requests, hasLength(requestCount));
      expect(await _readCheckpointBytes(), before);
      expect(playback.isPreviewingMixSeam, isFalse,
          reason:
              'a committed empty Queue has no installed preview, even if Pause arrived during unload');
      expect(playback.playbackContext, isNull);
    });
  }

  for (final retire in [false, true]) {
    test('independent newer ordinary incumbent: old issuer retired=$retire',
        () async {
      final clock = _PauseGateClock();
      final (storage, signer, _) = _authenticatedSigner();
      final store = QueuePersistenceStore();
      final playback = _playbackState(
          clock: clock,
          signer: signer,
          store: store,
          localResolver: _OfflinePreviewTracks(exceptTrack: 7));
      addTearDown(playback.dispose);
      await playback.restore();
      await playback.playQueue([_track(7, seconds: 120)]);
      final issuer = issuedRemoteUrlForItem(playback.currentItem!)!;
      await _startHandbackPreview(playback);
      await playback.pause();
      await store.save(QueueSnapshot(tracks: [_track(9, seconds: 120)]));
      // Startup restore cannot replace a populated Queue, even paused.
      await playback.restore();
      expect(playback.queue.map((item) => item.id), ['1', '2']);
      await _replaceIncumbentWithoutClearingLoan(playback);
      await playback.play();
      expect(playback.isPreviewingMixSeam, isTrue); // Old loan still retained.
      expect(playback.isPlaying, isTrue);
      expect(playback.currentItem?.id, '9');
      if (retire) storage.beginAuthIntent();
      expect(issuer.isCurrent(), !retire);
      final snapshot = playback.snapshot;
      final pauses = clock.pauseCalls;
      final plays = clock.playCalls;
      await playback.endMixSeamPreview().timeout(_deadline);
      expect(playback.snapshot.sessionId, snapshot.sessionId);
      expect(playback.currentItem?.id, '9');
      expect(clock.pauseCalls, pauses,
          reason:
              'handback permission cannot authorize Pause on a different incumbent');
      expect(clock.playCalls, plays);
      expect(playback.isPlaying, isTrue);
    });
  }

  for (final tearDownPreview in [false, true]) {
    test(
        'independent final ordinary removal persists after preview=$tearDownPreview',
        () async {
      final clock = _PauseGateClock();
      final (storage, signer, _) = _authenticatedSigner();
      final playback = _playbackState(
          clock: clock,
          signer: signer,
          localResolver: _OfflinePreviewTracks(exceptTrack: 7));
      addTearDown(playback.dispose);
      await playback.restore();
      if (tearDownPreview) {
        await playback.playQueue([_track(7, seconds: 120)]);
        await _startHandbackPreview(playback);
        storage.beginAuthIntent();
        await playback.endMixSeamPreview().timeout(_deadline);
        expect(playback.isPreviewingMixSeam, isFalse);
        expect(playback.queue, isEmpty);
        expect(
            QueueSnapshot.decode(await _readCheckpointBytes())
                .tracks
                .single['id']
                .toString(),
            '7');
        await storage.saveTokens(
            accessToken: 'fixture-owner', refreshToken: 'fixture-refresh');
      }
      expect(await playback.enqueueAll([_track(9, seconds: 120)]), 1);
      await playback.play();
      await playback.pause();
      expect(
          QueueSnapshot.decode(await _readCheckpointBytes())
              .tracks
              .single['id']
              .toString(),
          '9');
      await playback.removeFromQueue(0);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(playback.queue, isEmpty);
      expect(playback.snapshot.cues, isEmpty);
      final accepted = await QueuePersistenceStore().load();
      final pref = (await SharedPreferences.getInstance())
          .getString(QueuePersistenceStore.storageKey);
      final reopened = _playbackState(
          clock: _PauseGateClock(),
          signer: signer,
          localResolver: _OfflinePreviewTracks(exceptTrack: 7));
      addTearDown(reopened.dispose);
      await reopened.restore();
      expect(accepted.isEmpty, isTrue,
          reason: 'last ordinary row removed, not a preview teardown');
      expect(pref, isNull);
      expect(reopened.queue, isEmpty);
    });
  }

  for (final retireLoan in [false, true]) {
    test(
        'independent close pending preview resolver: issuer retired=$retireLoan',
        () async {
      final clock = _PauseGateClock();
      final (storage, signer, wire) = _authenticatedSigner();
      final resolveEntered = Completer<void>();
      final releaseResolve = Completer<void>();
      final loads = <Uri>[];
      final plays = <Uri>[];
      final playback = _playbackState(
        clock: clock,
        signer: signer,
        localResolver:
            _IndependentHeldPreviewResolver(resolveEntered, releaseResolve),
        voiceFactory: () => _RecordingPreviewVoice(loads, plays),
      );
      addTearDown(playback.dispose);
      await playback.restore();
      await playback.playQueue([_track(7, seconds: 120)]);
      final issuer = issuedRemoteUrlForItem(playback.currentItem!)!;
      Object? previewError;
      final previewWork = playback.previewMixSeam(
          [_track(1, seconds: 200), _track(2, seconds: 200)],
          _plan(overlapMs: 10000),
          seamIndex: 0).then<void>((_) {}, onError: (Object e, StackTrace _) {
        previewError = e;
      });
      int? pausesBeforeClose;
      int? playsBeforeClose;
      try {
        await resolveEntered.future.timeout(_deadline);
        expect(playback.currentItem?.id, '7');
        expect(playback.isPreviewingMixSeam, isTrue);
        expect(clock.isPlaying, isFalse);
        if (retireLoan) storage.beginAuthIntent();
        expect(issuer.isCurrent(), !retireLoan);
        pausesBeforeClose = clock.pauseCalls;
        playsBeforeClose = clock.playCalls;
        await playback.endMixSeamPreview().timeout(_deadline);
      } finally {
        releaseResolve.complete();
        await previewWork.timeout(_deadline);
      }
      final previewLoads =
          loads.where((u) => u.path.startsWith('/fixture/offline/')).length;
      final previewPlays =
          plays.where((u) => u.path.startsWith('/fixture/offline/')).length;
      expect(previewError, isNull,
          reason:
              'dismissed pending preview request must not reach plan installation');
      expect(previewLoads, 0);
      expect(previewPlays, 0);
      expect(playback.isPreviewingMixSeam, isFalse);
      expect(wire.requests, hasLength(1));
      expect(playback.isResolvingSignedUrl, isFalse);
      if (retireLoan) {
        expect(clock.pauseCalls, pausesBeforeClose);
        expect(playback.currentItem?.id, '7');
        expect(playback.isPlaying, isFalse);
        expect(clock.playCalls, playsBeforeClose);
      } else {
        expect(playback.currentItem?.id, '7');
        expect(playback.isPlaying, isTrue);
      }
    });
  }
  test('installed preview Close cannot pause the ordinary playQueue winner',
      () async {
    final clock = _PauseGateClock();
    final (_, signer, _) = _authenticatedSigner();
    final playback = _playbackState(
      clock: clock,
      signer: signer,
      localResolver: _OfflinePreviewTracks(exceptTrack: 7),
    );
    addTearDown(playback.dispose);
    await playback.restore();
    await playback.playQueue([_track(7, seconds: 120)]);
    final issuer = issuedRemoteUrlForItem(playback.currentItem!)!;
    await _startHandbackPreview(playback);
    final previewSession = playback.snapshot.sessionId;
    const context = PlaybackContext(
        kind: PlaybackContextKind.playlist, id: 'winner', label: 'Winner');
    await playback.playQueue([_track(9, seconds: 120)], context: context);
    final winner = playback.snapshot;
    expect(winner.sessionId, isNot(previewSession));
    expect(issuer.isCurrent(), isTrue);
    expect(playback.isPlaying, isTrue);
    final pauses = clock.pauseCalls;
    final plays = clock.playCalls;
    await playback.endMixSeamPreview().timeout(_deadline);
    expect(playback.snapshot.sessionId, winner.sessionId);
    expect(playback.currentItem?.id, '9');
    expect(playback.playbackContext, same(context));
    expect(playback.isPreviewingMixSeam, isFalse);
    expect(playback.isPlaying, isTrue);
    expect(clock.pauseCalls, pauses);
    expect(clock.playCalls, plays);
  });

  test('Close before loan capture never pauses the playing incumbent',
      () async {
    final clock = _PauseGateClock();
    final playback = _playbackState(clock: clock);
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 120)]);
    expect(clock.isPlaying, isTrue);
    final incumbent = playback.snapshot;
    final pauses = clock.pauseCalls;
    final plays = clock.playCalls;
    final preview = playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
    );
    expect(playback.isPreviewingMixSeam, isFalse);
    await playback.endMixSeamPreview().timeout(_deadline);
    await preview.timeout(_deadline);
    expect(playback.snapshot.sessionId, incumbent.sessionId);
    expect(playback.currentItem?.id, '7');
    expect(playback.isPreviewingMixSeam, isFalse);
    expect(clock.isPlaying, isTrue);
    expect(clock.pauseCalls, pauses);
    expect(clock.playCalls, plays);
  });

  test('first installed preview publication already owns reentrant Close',
      () async {
    final clock = _PauseGateClock();
    final (storage, signer, wire) = _authenticatedSigner();
    final playback = _playbackState(
      clock: clock,
      signer: signer,
      localResolver: _OfflinePreviewTracks(exceptTrack: 7),
    );
    addTearDown(playback.dispose);
    await playback.restore();
    await playback.playQueue([_track(7, seconds: 120)]);
    final issuer = issuedRemoteUrlForItem(playback.currentItem!)!;
    await playback.pause();
    final checkpoint = await _readCheckpointBytes();
    expect(checkpoint, isNotNull);
    await playback.play();
    final plays = clock.playCalls;
    const context = PlaybackContext(
        kind: PlaybackContextKind.playlist, id: 'preview', label: 'Preview');
    final close = Completer<void>();
    PlaybackContext? observedContext;
    final sub = playback.snapshotStream.listen((sample) {
      if (sample.currentMediaItem?.id != '1' || close.isCompleted) return;
      observedContext = playback.playbackContext;
      storage.beginAuthIntent();
      close.complete(playback.endMixSeamPreview());
    });
    addTearDown(sub.cancel);
    await playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
      context: context,
    ).timeout(_deadline);
    await close.future.timeout(_deadline);
    expect(observedContext, same(context));
    expect(issuer.isCurrent(), isFalse);
    expect(playback.isPreviewingMixSeam, isFalse);
    expect(playback.playbackContext, isNull);
    expect(playback.queue, isEmpty);
    expect(clock.playCalls, plays);
    expect(wire.requests, hasLength(1));
    expect(await _readCheckpointBytes(), checkpoint);
  });

  test('a new preview during a committed clear borrows the empty Queue',
      () async {
    final (storage, signer, wire) = _authenticatedSigner();
    final entered = Completer<void>();
    final release = Completer<void>();
    final preview = Uri.file('/fixture/offline/1.wav');
    var watchUnload = false;
    final playback = _playbackState(
      signer: signer,
      localResolver: _OfflinePreviewTracks(exceptTrack: 7),
      voiceFactory: () => _IndependentHeldUnloadVoice([], [], (uri) async {
        if (!watchUnload || uri != preview || entered.isCompleted) return;
        entered.complete();
        await release.future;
      }),
    );
    addTearDown(playback.dispose);
    await playback.restore();
    await playback.playQueue([_track(7, seconds: 120)]);
    await _startHandbackPreview(playback);
    final checkpoint = await _readCheckpointBytes();
    storage.beginAuthIntent();
    watchUnload = true;
    final closing = playback.endMixSeamPreview();
    Future<void>? next;
    bool? hadLoanDuringRelease;
    try {
      await entered.future.timeout(_deadline);
      expect(playback.queue, isEmpty);
      hadLoanDuringRelease = playback.isPreviewingMixSeam;
      await storage.saveTokens(
          accessToken: 'fixture-owner', refreshToken: 'fixture-refresh');
      next = playback.previewMixSeam(
        [_track(3, seconds: 200), _track(4, seconds: 200)],
        _plan(overlapMs: 10000, trackIds: ['3', '4']),
        seamIndex: 0,
      );
    } finally {
      release.complete();
      await closing.timeout(_deadline);
      await next?.timeout(_deadline);
    }
    expect(hadLoanDuringRelease, isFalse);
    expect(playback.queue.map((item) => item.id), ['3', '4']);
    expect(playback.isPlaying, isTrue);
    await playback.endMixSeamPreview().timeout(_deadline);
    expect(playback.queue, isEmpty);
    expect(playback.isPlaying, isFalse);
    expect(playback.isPreviewingMixSeam, isFalse);
    expect(wire.requests, hasLength(1));
    expect(await _readCheckpointBytes(), checkpoint);
  });

  test('preview seeks the lead-in before the seam and plays the plan',
      () async {
    final playback = _playbackState();
    addTearDown(playback.dispose);

    await playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
      leadIn: const Duration(seconds: 6),
    );
    await Future<void>.delayed(Duration.zero);

    expect(playback.isPreviewingMixSeam, isTrue);
    expect(playback.queue.map((item) => item.id), ['1', '2']);
    expect(playback.currentIndex, 0);
    // Outgoing clip is 200 s; the overlap starts at 190 s, so a 6 s lead-in
    // starts at 184 s.
    expect(playback.position, const Duration(seconds: 184));
    expect(playback.isPlaying, isTrue);
  });

  test('dismissing the preview restores the queue, position, and transport',
      () async {
    final clock = _PauseGateClock();
    final playback = _playbackState(clock: clock);
    addTearDown(playback.dispose);

    const listeningContext = PlaybackContext(
      kind: PlaybackContextKind.album,
      label: 'Some album',
      id: '42',
    );
    await playback.playQueue(
      [
        _track(7, seconds: 120),
        _track(8, seconds: 120),
        _track(9, seconds: 120)
      ],
      startIndex: 1,
      context: listeningContext,
    );
    await Future<void>.delayed(Duration.zero);
    await playback.seek(const Duration(seconds: 33));
    await Future<void>.delayed(Duration.zero);

    expect(playback.isPlaying, isTrue);

    await playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
      context: const PlaybackContext(
        kind: PlaybackContextKind.playlist,
        label: 'Mix QA',
        id: '7',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(playback.queue.map((item) => item.id), ['1', '2']);
    expect(playback.playbackContext?.id, '7');

    final previousPlayCalls = clock.playCalls;
    final first = playback.snapshotStream.firstWhere(
      (sample) => sample.currentMediaItem?.id == '8',
    );
    await playback.endMixSeamPreview();
    final returned = await first.timeout(const Duration(seconds: 5));
    expect(returned.localPosition, const Duration(seconds: 33));
    expect(returned.playing, isFalse);
    expect(clock.playCalls, previousPlayCalls + 1);
    await Future<void>.delayed(Duration.zero);

    expect(playback.isPreviewingMixSeam, isFalse);
    expect(playback.queue.map((item) => item.id), ['7', '8', '9']);
    expect(playback.currentIndex, 1);
    expect(playback.currentItem?.id, '8');
    expect(playback.position, const Duration(seconds: 33));
    expect(playback.isPlaying, isTrue);
    expect(playback.playbackContext?.id, '42');
    expect(playback.playbackContext?.label, 'Some album');
  });

  test('a preview started while paused hands back a paused queue', () async {
    final playback = _playbackState();
    addTearDown(playback.dispose);

    await playback.playQueue([_track(7, seconds: 120)]);
    await Future<void>.delayed(Duration.zero);
    await playback.pause();
    await Future<void>.delayed(Duration.zero);
    expect(playback.isPlaying, isFalse);

    await playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
    );
    await Future<void>.delayed(Duration.zero);
    expect(playback.isPlaying, isTrue);

    await playback.endMixSeamPreview();
    await Future<void>.delayed(Duration.zero);

    expect(playback.queue.map((item) => item.id), ['7']);
    expect(playback.isPlaying, isFalse);
  });

  test('first handback publication keeps the exact silent authored cursor',
      () async {
    final clock = _PauseGateClock();
    final playback = _playbackState(clock: clock);
    addTearDown(playback.dispose);
    await playback.playMixPlan(_handbackTracks, _gappedListeningPlan());
    await playback.pause();
    await playback.beginTimelineScrub();
    await playback.updateTimelineScrub(15000);
    await playback.endTimelineScrub(15000);
    final before = playback.snapshot;
    expect((
      before.currentCueId,
      before.localPosition.inMilliseconds,
      before.globalPosition.inMilliseconds
    ), (
      'listening-0',
      10000,
      15000
    ));
    expect(playback.timelineModel.overlapDepthAt(15000), 0);
    await _startHandbackPreview(playback);
    final playCalls = clock.playCalls;

    final firstReturn = playback.snapshotStream.firstWhere(
      (s) => s.sessionId == before.sessionId,
    );
    await playback.endMixSeamPreview();
    final first = await firstReturn.timeout(const Duration(seconds: 5));
    for (final sample in [first, playback.snapshot]) {
      expect(
        (
          sample.currentCueId,
          sample.localPosition.inMilliseconds,
          sample.globalPosition.inMilliseconds,
          sample.playing
        ),
        ('listening-0', 10000, 15000, false),
      );
    }
    expect(playback.timelineModel.overlapDepthAt(15000), 0);
    expect(clock.playCalls, playCalls);
  });

  test('handback and durable reopen keep the accepted duplicate traversal',
      () async {
    final playback = _playbackState();
    addTearDown(playback.dispose);
    await playback.restore();
    await playback.playMixPlan(_handbackTracks, _gappedListeningPlan());
    await playback.pause();
    await playback.setShuffleEnabled(true);
    await playback.setQueueTimelineStartMs(1, 30000, snapToDownbeat: false);
    await playback.setQueueTimelineStartMs(2, 45000, snapToDownbeat: false);
    final geometry = {
      for (final cue in playback.snapshot.cues) cue.queueItemId: cue.placement,
    };
    await playback.skipToNext();
    expect(playback.snapshot.currentCueId, 'listening-2');
    expect(playback.currentItem?.id, '7');
    await playback.skipToIndex(0);
    await playback.seek(const Duration(seconds: 4));
    await playback.play();
    await playback.pause();
    final before = QueueSnapshot.decode(await _readCheckpointBytes());
    expect(before.shuffleTraversal,
        ['occurrence-0', 'occurrence-2', 'occurrence-1']);
    expect((before.currentIndex, before.positionMs), (0, 4000));

    await _startHandbackPreview(playback);
    await playback.endMixSeamPreview();
    expect(playback.shuffleEnabled, isTrue);
    expect({
      for (final cue in playback.snapshot.cues) cue.queueItemId: cue.placement,
    }, geometry);
    await playback.play();
    await playback.pause(); // Flush the returned Queue before exercising Next.
    final returned = QueueSnapshot.decode(await _readCheckpointBytes());
    expect(returned.shuffleTraversal, before.shuffleTraversal);
    expect((returned.currentIndex, returned.positionMs), (0, 4000));
    final clock = _PauseGateClock();
    final reopened = _playbackState(clock: clock);
    addTearDown(reopened.dispose);
    await reopened.restore();
    expect(reopened.snapshot.currentCueId, 'listening-0');
    expect(reopened.position.inMilliseconds, 4000);
    expect(reopened.isPlaying, isFalse);
    expect(clock.playCalls, 0);
    for (final listening in [playback, reopened]) {
      await listening.skipToNext();
      expect(listening.snapshot.currentCueId, 'listening-2');
      expect(listening.currentItem?.id, '7');
    }
  });

  test('a legacy checkpoint keeps only its actually accepted live fallback',
      () async {
    final seed = _playbackState();
    addTearDown(seed.dispose);
    await seed.restore();
    await seed.playQueue(_handbackTracks);
    await seed.setShuffleEnabled(true);
    await seed.setLoopMode(LoopMode.all);
    await seed.seek(const Duration(seconds: 4));
    await seed.pause();
    final raw =
        jsonDecode((await _readCheckpointBytes())!) as Map<String, dynamic>;
    expect(raw.remove('shuffleTraversal'), isNotNull);
    raw.remove('globalPositionMs');
    final bytes = jsonEncode(raw);
    expect(QueueSnapshot.decode(bytes).shuffleTraversal, isNull);
    final checkpoints = QueuePersistenceStore();
    await checkpoints.save(QueueSnapshot.decode(bytes));
    // Verify the checkpoint that the new PlaybackState will actually load.
    final accepted = await QueuePersistenceStore().load();
    expect(accepted.shuffleTraversal, isNull);
    expect(accepted.globalPositionMs, isNull);

    final clock = _PauseGateClock();
    final listening = _playbackState(clock: clock);
    addTearDown(listening.dispose);
    await listening.restore();
    expect(listening.isPlaying, isFalse);
    expect(clock.playCalls, 0);
    expect(listening.position.inMilliseconds, 4000);
    final selected = listening.snapshot.currentCueId;
    final placements =
        listening.snapshot.cues.map((cue) => cue.placement).toList();
    await listening.skipToNext();
    final acceptedNext = listening.snapshot.currentCueId;
    expect(acceptedNext, isNot(selected));
    await listening.skipToIndex(0);
    await listening.seek(const Duration(seconds: 4));

    await _startHandbackPreview(listening);
    await listening.setShuffleEnabled(false);
    await listening.setLoopMode(LoopMode.off);
    final previousPlayCalls = clock.playCalls;
    await listening.endMixSeamPreview();
    expect(listening.snapshot.currentCueId, selected);
    expect(listening.position.inMilliseconds, 4000);
    expect(listening.snapshot.cues.map((cue) => cue.placement), placements);
    expect(listening.shuffleEnabled, isTrue);
    expect(listening.loopMode, LoopMode.all);
    expect(clock.playCalls, previousPlayCalls);
    // Compare with the witnessed fallback, not a fabricated pre-legacy order.
    await listening.skipToNext();
    expect(listening.snapshot.currentCueId, acceptedNext);
  });

  test('Pause on a held handback seek leaves the preview installed until retry',
      () async {
    final clock = _PauseGateClock();
    final playback = _playbackState(clock: clock);
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 120)]);
    await playback.seek(const Duration(seconds: 33));
    await _startHandbackPreview(playback);
    final playCalls = clock.playCalls;
    final publishedListening = <String>[];
    final sub = playback.snapshotStream.listen((snapshot) {
      if (snapshot.currentMediaItem?.id == '7') {
        publishedListening.add(snapshot.sessionId);
      }
    });
    addTearDown(sub.cancel);
    clock.holdSeek = true;
    final closing = playback.endMixSeamPreview();
    Future<void>? pause;
    try {
      final target =
          await clock.seekDispatched.future.timeout(const Duration(seconds: 5));
      expect(playback.queue.map((item) => item.id), ['1', '2']);
      expect(publishedListening, isEmpty);
      expect(target, 33000);
      pause = playback.pause();
    } finally {
      clock.releaseSeek.complete();
      await closing;
      await pause;
    }
    expect(publishedListening, isEmpty);
    expect(playback.isPreviewingMixSeam, isTrue);
    expect(playback.queue.map((item) => item.id), ['1', '2']);
    expect(clock.playCalls, playCalls);
    await playback.endMixSeamPreview();
    expect(playback.currentItem?.id, '7');
    expect(playback.position.inMilliseconds, 33000);
    expect(playback.isPlaying, isFalse);
    expect(clock.playCalls, playCalls);
  });

  for (final wasPlaying in [false, true]) {
    test(
        'handback refuses credential-only retirement before Seek ACK '
        '(resume=$wasPlaying)', () async {
      final clock = _PauseGateClock();
      final store = _CountingCheckpoint();
      final (storage, signer, wire) = _authenticatedSigner();
      final loads = <Uri>[];
      final voicePlays = <Uri>[];
      final playback = _playbackState(
          clock: clock,
          signer: signer,
          store: store,
          voiceFactory: () => _RecordingPreviewVoice(loads, voicePlays));
      addTearDown(playback.dispose);
      await playback.restore();
      await playback.playQueue([_track(7, seconds: 220)]);
      await playback.seek(const Duration(seconds: 33));
      if (!wasPlaying) await playback.pause();
      final originalScope =
          signedSourceBindingForItem(playback.currentItem!)!.authScope;
      expect(storage.accepts(originalScope), isTrue);
      await _startHandbackPreview(playback);
      final before = await _readCheckpointBytes();
      final writes = store.writes;
      expect(before, isNotNull);
      expect(writes, greaterThan(0));
      final plays = clock.playCalls;
      final requests = wire.requests.length;
      final loadsBefore = loads.length;
      final voicePlaysBefore = voicePlays.length;
      final publications = <String>[];
      final subscription = playback.snapshotStream.listen((sample) {
        if (sample.currentMediaItem?.id == '7') {
          publications.add(sample.sessionId);
        }
      });
      addTearDown(subscription.cancel);
      clock.holdSeek = true;
      final closing = playback.endMixSeamPreview();
      try {
        expect(await clock.seekDispatched.future.timeout(_deadline), 33000);
        expect(clock.isPlaying, isFalse);
        expect(clock.positionMs, 184000);
        await storage.saveTokens(
            accessToken: 'fresh', refreshToken: 'fresh-refresh');
        expect(originalScope.isCurrent, isFalse);
        expect(storage.captureSession().isCurrent, isTrue);
      } finally {
        clock.releaseSeek.complete();
        await closing.timeout(_deadline);
      }
      await Future<void>.delayed(Duration.zero);
      expect(clock.playCalls, plays);
      expect(publications, isEmpty);
      expect(await _readCheckpointBytes(), before);
      expect(store.writes, writes);
      expect(wire.requests, hasLength(requests));
      expect(loads.skip(loadsBefore).map((uri) => uri.path),
          isNot(contains('/7.mp3')));
      expect(voicePlays, hasLength(voicePlaysBefore));
      expect(playback.isPreviewingMixSeam, isFalse);
      expect(playback.queue, isEmpty);
      expect(playback.isPlaying, isFalse);

      // Dismissing again cannot adopt this loan's old sources.
      await playback.endMixSeamPreview();
      expect(playback.isPreviewingMixSeam, isFalse);
      expect(clock.playCalls, plays);
      await storage.saveTokens(
          accessToken: 'new-queue', refreshToken: 'new-refresh');
      await playback.playQueue([_track(7, seconds: 220)]);
      await _startHandbackPreview(playback);
      final healthyPlays = clock.playCalls;
      await playback.endMixSeamPreview();
      expect(wire.requests.last.headers['Authorization'], 'Bearer new-queue');
      expect(playback.currentItem?.id, '7');
      expect(clock.playCalls, healthyPlays + 1);
      expect(voicePlays.last.path, '/7.mp3');
    });
  }

  for (final duringPause in [false, true]) {
    test(
        'ends an owned preview when only the return issuer retires '
        '(during Pause ACK=$duringPause)', () async {
      final clock = _PauseGateClock();
      final store = _CountingCheckpoint();
      final (storage, signer, wire) = _authenticatedSigner();
      final loads = <Uri>[];
      final plays = <Uri>[];
      final releases = <Uri>[];
      final voices = <_RecordingPreviewVoice>[];
      final playback = _playbackState(
        clock: clock,
        store: store,
        signer: signer,
        localResolver: _OfflinePreviewTracks(exceptTrack: 7),
        voiceFactory: () {
          final voice = _RecordingPreviewVoice(loads, plays)
            ..onRelease = releases.add;
          voices.add(voice);
          return voice;
        },
      );
      addTearDown(() async {
        playback.dispose();
        await clock.dispose();
      });
      await playback.restore();
      await playback.playQueue([_track(7, seconds: 220)]);
      await playback.seek(const Duration(seconds: 33));
      final listening = playback.snapshot;
      final issuer = issuedRemoteUrlForItem(playback.currentItem!)!;
      expect(issuer.isCurrent(), isTrue);
      await playback.previewMixSeam(
        [_track(1, seconds: 200), _track(2, seconds: 200)],
        _plan(overlapMs: 10000),
        seamIndex: 0,
        context: const PlaybackContext(
          kind: PlaybackContextKind.playlist,
          label: 'Preview',
          id: 'preview',
        ),
      );
      final preview = Uri.file('/fixture/offline/1.wav');
      expect(playback.isPreviewingMixSeam, isTrue);
      expect(playback.isPlaying, isTrue);
      expect(clock.isPlaying, isTrue);
      expect(voices.any((voice) => voice.isPlaying), isTrue);
      expect(plays.last, preview);
      expect(playback.queue.map(localArtifactPath),
          ['/fixture/offline/1.wav', '/fixture/offline/2.wav']);
      expect(playback.queue.map(playbackSourceAuthorityForItem),
          everyElement(isNull));
      expect(playback.playbackContext?.id, 'preview');
      final checkpoint = await _readCheckpointBytes();
      expect(
          QueueSnapshot.decode(checkpoint).tracks.single['id'].toString(), '7');
      final writes = store.writes;
      final requests = wire.requests.length;
      final playCalls = clock.playCalls;
      final pauseCalls = clock.pauseCalls;
      loads.clear();
      plays.clear();
      releases.clear();
      final restored = <String>[];
      final subscription = playback.snapshotStream.listen((sample) {
        if (sample.sessionId == listening.sessionId) {
          restored.add(sample.sessionId);
        }
      });
      addTearDown(subscription.cancel);

      if (duringPause) {
        clock.holdPauseAck = true;
      } else {
        storage.beginAuthIntent();
        expect(issuer.isCurrent(), isFalse);
        expect(clock.isPlaying, isTrue);
        expect(voices.any((voice) => voice.isPlaying), isTrue);
      }
      final closing = playback.endMixSeamPreview();
      try {
        if (duringPause) {
          await clock.pauseDispatched.future.timeout(_deadline);
          expect(clock.isPlaying, isFalse);
          expect(playback.currentItem?.id, '1');
          expect(restored, isEmpty);
          storage.beginAuthIntent();
          expect(issuer.isCurrent(), isFalse);
        }
      } finally {
        if (duringPause) clock.releasePause.complete();
        await closing.timeout(_deadline);
      }
      expect(clock.isPlaying, isFalse,
          reason: 'dismissal must stop the preview');
      expect(playback.isPreviewingMixSeam, isFalse,
          reason: 'dismissal must retire the loan');
      expect(playback.isPlaying, isFalse);
      expect(voices.any((voice) => voice.isPlaying), isFalse);
      expect(releases.where((uri) => uri == preview), [preview]);
      expect(playback.queue, isEmpty);
      expect(playback.snapshot.cues, isEmpty);
      expect(playback.currentItem, isNull);
      expect(playback.playbackContext, isNull);
      expect(restored, isEmpty);
      expect(loads, isEmpty);
      expect(plays, isEmpty);
      expect(clock.playCalls, playCalls);
      expect(wire.requests, hasLength(requests));
      expect(store.writes, writes);
      expect(await _readCheckpointBytes(), checkpoint);

      final settledPauseCalls = clock.pauseCalls;
      expect(settledPauseCalls, greaterThan(pauseCalls));
      await playback.endMixSeamPreview();
      expect(clock.pauseCalls, settledPauseCalls);

      // The synthetic empty queue is not durable, but an ordinary bulk add
      // to it must establish a new durable listening queue without Play Queue.
      await storage.saveTokens(
          accessToken: 'next-owner', refreshToken: 'next-refresh');
      expect(await playback.enqueueAll([_track(9, seconds: 120)]), 1);
      await playback.play();
      expect(playback.isPlaying, isTrue);
      await playback.pause();
      final next = QueueSnapshot.decode(await _readCheckpointBytes());
      expect(next.tracks.single['id'].toString(), '9');
    });
  }

  test('retired loan cannot pause a newer incumbent outside the preview',
      () async {
    final clock = _PauseGateClock();
    final (storage, signer, _) = _authenticatedSigner();
    final playback = _playbackState(
      clock: clock,
      signer: signer,
      localResolver: _OfflinePreviewTracks(exceptTrack: 7),
    );
    addTearDown(playback.dispose);
    await playback.restore();
    await playback.playQueue([_track(7, seconds: 120)]);
    await _startHandbackPreview(playback);
    await playback.pause();
    await _replaceIncumbentWithoutClearingLoan(playback);
    await playback.play();
    expect(playback.isPreviewingMixSeam, isTrue);
    expect(playback.isPlaying, isTrue);
    expect(playback.currentItem?.id, '9');
    await storage.saveTokens(
        accessToken: 'fresh', refreshToken: 'fresh-refresh');
    final incumbent = playback.snapshot;
    final plays = clock.playCalls;
    final pauses = clock.pauseCalls;
    await playback.endMixSeamPreview();
    expect(playback.isPreviewingMixSeam, isTrue);
    expect(playback.isPlaying, isTrue);
    expect(playback.snapshot.sessionId, incumbent.sessionId);
    expect(playback.queue.map((item) => item.id), ['9']);
    expect(clock.playCalls, plays);
    expect(clock.pauseCalls, pauses);
  });

  test('a newer seek revokes a retired close before Pause admission', () async {
    final clock = _PauseGateClock();
    final (storage, signer, _) = _authenticatedSigner();
    final releases = <Uri>[];
    final playback = _playbackState(
      clock: clock,
      signer: signer,
      localResolver: _OfflinePreviewTracks(exceptTrack: 7),
      voiceFactory: () => _RecordingPreviewVoice([])..onRelease = releases.add,
    );
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 220)]);
    final issuer = issuedRemoteUrlForItem(playback.currentItem!)!;
    await _startHandbackPreview(playback);
    final incumbent = playback.snapshot;
    final pauses = clock.pauseCalls;
    releases.clear();
    clock.holdSeek = true;
    final held = playback.seek(const Duration(seconds: 183));
    Future<void>? closing;
    Future<void>? newer;
    try {
      expect(await clock.seekDispatched.future.timeout(_deadline), 183000);
      expect(clock.isPlaying, isTrue);
      storage.beginAuthIntent();
      expect(issuer.isCurrent(), isFalse);
      closing = playback.endMixSeamPreview();
      newer = playback.seek(const Duration(seconds: 182));
    } finally {
      clock.releaseSeek.complete();
      await held.timeout(_deadline);
      await closing?.timeout(_deadline);
      await newer?.timeout(_deadline);
    }
    expect(clock.pauseCalls, pauses);
    expect(releases, isEmpty);
    expect(playback.isPlaying, isTrue);
    expect(playback.isPreviewingMixSeam, isTrue);
    expect(playback.snapshot.sessionId, incumbent.sessionId);
    expect(playback.position.inSeconds, 182);
  });

  for (final action in ['seek', 'retarget', 'replacement', 'account']) {
    test('a newer $action owns playback after the retired close pauses',
        () async {
      final clock = _PauseGateClock();
      final store = _CountingCheckpoint();
      final (storage, signer, _) = _authenticatedSigner();
      final loads = <Uri>[];
      final plays = <Uri>[];
      final playback = _playbackState(
        clock: clock,
        store: store,
        signer: signer,
        localResolver: _OfflinePreviewTracks(exceptTrack: 7),
        voiceFactory: () => _RecordingPreviewVoice(loads, plays),
      );
      addTearDown(playback.dispose);
      await playback.restore();
      await playback.playQueue([_track(7, seconds: 220)]);
      final issuer = issuedRemoteUrlForItem(playback.currentItem!)!;
      await _startHandbackPreview(playback);
      final checkpoint = await _readCheckpointBytes();
      final writes = store.writes;
      final pauses = clock.pauseCalls;
      final oldPlayCalls = clock.playCalls;
      final samples = <String?>[];
      final sub = playback.snapshotStream.listen((sample) {
        samples.add(sample.currentMediaItem?.id);
      });
      addTearDown(sub.cancel);
      loads.clear();
      plays.clear();
      clock.holdPauseAck = true;
      final closing = playback.endMixSeamPreview();
      Future<void>? newer;
      try {
        await clock.pauseDispatched.future.timeout(_deadline);
        expect(clock.isPlaying, isFalse);
        expect(playback.currentItem?.id, '1');
        await storage.saveTokens(
            accessToken: 'replacement', refreshToken: 'replacement-refresh');
        expect(issuer.isCurrent(), isFalse);
        newer = switch (action) {
          'seek' => playback.seek(const Duration(seconds: 180)),
          'retarget' => playback.previewMixSeam(
              [_track(3, seconds: 200), _track(4, seconds: 200)],
              _plan(overlapMs: 10000, trackIds: ['3', '4']),
              seamIndex: 0,
            ),
          'replacement' => playback.playQueue([_track(9, seconds: 120)]),
          _ => playback.retireAccount(),
        };
      } finally {
        clock.releasePause.complete();
        await closing.timeout(_deadline);
        await newer?.timeout(_deadline);
      }
      expect(samples, isNot(contains('7')));
      expect(loads.map((uri) => uri.path), isNot(contains('/7.mp3')));
      expect(plays.map((uri) => uri.path), isNot(contains('/7.mp3')));
      switch (action) {
        case 'seek':
          expect(samples, isNot(contains(null)));
          expect(playback.isPreviewingMixSeam, isTrue);
          expect(playback.currentItem?.id, '1');
          expect(playback.position.inSeconds, 180);
          expect(clock.pauseCalls, pauses + 1);
          expect(clock.playCalls, oldPlayCalls);
        case 'retarget':
          expect(samples, isNot(contains(null)));
          expect(playback.isPreviewingMixSeam, isTrue);
          expect(playback.queue.map((item) => item.id), ['3', '4']);
          expect(playback.isPlaying, isTrue);
          expect(clock.pauseCalls, pauses + 2);
          expect(clock.playCalls, oldPlayCalls + 1);
        case 'replacement':
          expect(playback.isPreviewingMixSeam, isFalse);
          expect(playback.currentItem?.id, '9');
          expect(playback.isPlaying, isTrue);
          expect(clock.pauseCalls, pauses + 3);
          expect(clock.playCalls, oldPlayCalls + 1);
        case 'account':
          expect(playback.isPreviewingMixSeam, isFalse);
          expect(playback.queue, isEmpty);
          expect(playback.isPlaying, isFalse);
          expect(clock.pauseCalls, pauses + 3);
          expect(clock.playCalls, oldPlayCalls);
          expect(store.writes, writes);
          expect(await _readCheckpointBytes(), checkpoint);
      }
    });
  }

  test('offline loan hands back without signing after credential retirement',
      () async {
    final clock = _PauseGateClock();
    final (storage, signer, wire) = _authenticatedSigner();
    final playback = _playbackState(
        clock: clock, signer: signer, localResolver: _OfflinePreviewTracks());
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 120)]);
    await playback.seek(const Duration(seconds: 33));
    await _startHandbackPreview(playback);
    final scope = storage.captureSession();
    final plays = clock.playCalls;
    clock.holdSeek = true;
    final closing = playback.endMixSeamPreview();
    try {
      expect(await clock.seekDispatched.future.timeout(_deadline), 33000);
      // Leave the signer itself unavailable; no fresh network session is needed.
      storage.beginAuthIntent();
      expect(scope.isCurrent, isFalse);
      expect(storage.captureSession().isCurrent, isFalse);
    } finally {
      clock.releaseSeek.complete();
      await closing.timeout(_deadline);
    }
    expect(wire.requests, isEmpty);
    expect(playback.currentItem?.id, '7');
    expect(playback.position.inMilliseconds, 33000);
    expect(clock.playCalls, plays + 1);
  });

  for (final wasPlaying in [false, true]) {
    test(
        'published handback rechecks credentials before lazy Load and Play '
        '(resume=$wasPlaying)', () async {
      final clock = _PauseGateClock();
      final loads = <Uri>[];
      final (storage, signer, _) = _authenticatedSigner();
      final playback = _playbackState(
          clock: clock,
          signer: signer,
          voiceFactory: () => _RecordingPreviewVoice(loads));
      addTearDown(playback.dispose);
      await playback.playQueue([_track(7, seconds: 220)]);
      await playback.seek(const Duration(seconds: 33));
      if (!wasPlaying) await playback.pause();
      await _startHandbackPreview(playback);
      final scope = storage.captureSession();
      final played = clock.playCalls;
      loads.clear();
      final retired = Completer<void>();
      final sub = playback.snapshotStream.listen((sample) {
        if (sample.currentMediaItem?.id == '7' && !retired.isCompleted) {
          expect(sample.localPosition.inMilliseconds, 33000);
          expect(sample.playing, isFalse);
          storage.beginAuthIntent();
          retired.complete();
        }
      });
      addTearDown(sub.cancel);
      await playback.endMixSeamPreview();
      await retired.future.timeout(_deadline);
      expect(scope.isCurrent, isFalse);
      expect(playback.currentItem?.id, '7');
      expect(playback.isPreviewingMixSeam, isFalse);
      expect(loads.map((uri) => uri.path), isNot(contains('/7.mp3')));
      expect(clock.playCalls, played);
    });
  }

  for (final (boundary, legacy) in [
    ('lazy resolver (signed binding)', false),
    ('lazy resolver', true),
    ('forced autoplay resolver', true),
    ('native Load dispatch', true),
    ('Load ACK', true),
  ]) {
    for (final retire in [false, true]) {
      test('handback owns $boundary (retire=$retire)', () async {
        final clock = _PauseGateClock();
        // A legacy URI has no rendition binding. It can only rely on the
        // exact signer scope captured with the preview loan.
        final (storage, signer, wire) = _authenticatedSigner(legacy: legacy);
        final resolver = _HandbackResolver();
        final loads = <Uri>[];
        final plays = <Uri>[];
        final unloads = <Uri>[];
        final entered = Completer<void>();
        final release = Completer<void>();
        var holdLoad = false;
        final engine = PlaybackEngine.withClock(
          clock: clock,
          resolver: resolver,
          voiceFactory: () => _RecordingPreviewVoice(loads, plays)
            ..onLoad = (uri) async {
              if (holdLoad && uri.path == '/7.mp3') {
                holdLoad = false;
                entered.complete();
                await release.future;
              }
            }
            ..onRelease = unloads.add,
        );
        final playback = PlaybackState(engine, signedAudioUrlService: signer);
        addTearDown(() async {
          playback.dispose();
          await clock.dispose();
        });
        await playback.playQueue([_track(7, seconds: 220)]);
        final binding = signedSourceBindingForItem(playback.currentItem!);
        expect(binding, legacy ? isNull : isNotNull);
        await playback.seek(const Duration(seconds: 33));
        await _startHandbackPreview(playback);
        final requests = wire.requests.length;
        final scope = storage.captureSession();
        final clockPlays = clock.playCalls;
        loads.clear();
        plays.clear();
        unloads.clear();
        if (boundary == 'Load ACK') {
          holdLoad = true;
        } else {
          resolver.hold = release.future;
          resolver.failFirst = boundary == 'forced autoplay resolver';
          if (retire && boundary == 'native Load dispatch') {
            resolver.afterResolution = storage.beginAuthIntent;
          }
        }
        final closing = playback.endMixSeamPreview();
        late MixClip target;
        try {
          final remote = Uri.parse('https://example.com/7.mp3');
          if (boundary == 'Load ACK') {
            await entered.future.timeout(_deadline);
            expect(loads, [remote], reason: 'the old Load already entered');
          } else {
            final (clip, uri) =
                await resolver.entered.future.timeout(_deadline);
            expect(uri, remote,
                reason: 'actually resolved through the VoicePool');
            expect(loads, isEmpty);
            expect(resolver.attempts,
                boundary == 'forced autoplay resolver' ? 2 : 1);
            expect(clip, same(engine.model.clips.single));
          }
          target = engine.model.clips.single;
          expect(target.trackId, '7');
          expect(playback.currentItem?.id, '7');
          expect(playback.timelinePositionMs, 33000);
          expect(playback.isPreviewingMixSeam, isFalse);
          expect(plays, isEmpty);
          final dispatch = boundary == 'native Load dispatch';
          if (retire && !dispatch) storage.beginAuthIntent();
          expect(scope.isCurrent, !retire || dispatch);
        } finally {
          release.complete();
          await closing.timeout(_deadline);
        }
        final remote = Uri.parse('https://example.com/7.mp3');
        expect(scope.isCurrent, !retire);
        expect(engine.model.clips.single, same(target));
        expect(loads, retire && boundary != 'Load ACK' ? isEmpty : [remote]);
        expect(plays, retire ? isEmpty : [remote]);
        expect(clock.playCalls, clockPlays + (retire ? 0 : 1));
        expect(wire.requests, hasLength(requests));
        final read = engine.pool.captureSingleSourceRead(
            target.id, target.queueItemId, target.trackId);
        if (retire) {
          expect(read, isNull,
              reason: 'an old receipt cannot admit source reads');
          expect(engine.pool.activeVoices, isEmpty);
          expect(unloads.where((uri) => uri == remote),
              boundary == 'Load ACK' ? [remote] : isEmpty);
          await storage.saveTokens(
              accessToken: 'next-owner', refreshToken: 'next-refresh');
          await playback.playQueue([_track(7, seconds: 220)]);
          expect(
              wire.requests.last.headers['Authorization'], 'Bearer next-owner');
          expect(plays, [remote], reason: 'the fresh Queue can start normally');
          expect(loads.last, remote);
        } else {
          expect(read, isNotNull);
          expect(engine.pool.activeVoices[target.id]?.isPlaying, isTrue);
        }
      });
    }
  }

  for (final source in [
    'live signed cache',
    'retired signed cache',
    'retired cache copy',
    'unselected copy of a cleared cache row',
    'cache copy retired while selection settles',
    'cache copy retired during controller start',
    'live cache copy superseded by selection',
    'live cache copy after selection settles',
    'offline'
  ]) {
    test('handback preserves provenance for $source at the same local path',
        () async {
      final root = await Directory.systemTemp.createTemp('preview-cache-');
      addTearDown(() => root.delete(recursive: true));
      final path = '${root.path}/7.mp3';
      final offline = source == 'offline';
      final staleCopy = source == 'retired cache copy';
      final rowCleared = source == 'unselected copy of a cleared cache row';
      final retireWhileQueued =
          source == 'cache copy retired while selection settles';
      final retireDuringStart =
          source == 'cache copy retired during controller start';
      final selectionWins = source == 'live cache copy superseded by selection';
      final liveWhileQueued =
          source == 'live cache copy after selection settles';
      final selectionRace =
          retireWhileQueued || liveWhileQueued || selectionWins;
      final alreadyRetired = source == 'retired signed cache' || staleCopy;
      final (storage, signer, wire) = _authenticatedSigner(cached: true);
      final store = FakePlaybackCacheStore();
      await File(path).writeAsBytes(List.filled(512, 1));
      await store.upsertEntry(PlaybackCacheEntry(
          trackId: 7,
          localPath: path,
          fileSizeBytes: 512,
          expectedSizeBytes: 512,
          etag: 'a' * 32,
          lastAccessedAt: DateTime.utc(2026)));
      final cache = PlaybackCacheManager(
          store: store,
          cacheDirectoryProvider: () async => root.path,
          downloader: (url, path, {cancelToken, onProgress}) async {
            throw StateError('cache provenance test may not fetch new bytes');
          });
      final clock = _PauseGateClock();
      final loads = <Uri>[];
      final plays = <Uri>[];
      final playback = PlaybackState(
        PlaybackEngine.withClock(
            clock: clock,
            voiceFactory: () => _RecordingPreviewVoice(loads, plays)),
        signedAudioUrlService: signer,
        cacheManager: offline ? null : cache,
        localResolver: offline ? _OfflinePreviewTracks(path: path) : null,
      );
      addTearDown(() async {
        playback.dispose();
        await clock.dispose();
      });
      await playback.playQueue([_track(7, seconds: 220)]);
      await playback.seek(const Duration(seconds: 33));
      final item = playback.currentItem!;
      expect(localArtifactPath(item), path);
      final grant = cachedQueueMp3GrantFor(item);
      expect(grant, offline ? isNull : isNotNull);
      expect(loads.last, Uri.file(path));
      expect(plays.last, Uri.file(path));
      if (alreadyRetired) {
        await storage.saveTokens(accessToken: 'fresh', refreshToken: 'fresh-r');
        expect(grant!.authorizationCurrent, isFalse);
        expect(cachedQueueMp3GrantFor(item), isNull);
      }
      if (retireDuringStart) {
        final copy =
            copyPlaybackSourceBinding(item, item.copyWith(title: 'Copy'));
        final copyClock = _PauseGateClock();
        final copyLoads = <Uri>[];
        var started = false;
        final engine = PlaybackEngine.withClock(
            clock: copyClock,
            voiceFactory: () {
              if (!started) {
                started = true;
                storage.beginAuthIntent();
              }
              return _RecordingPreviewVoice(copyLoads);
            });
        final queue = QueueTimelineController(engine);
        addTearDown(() async {
          await queue.dispose();
          await copyClock.dispose();
        });
        expect(issuedCachedQueueMp3Source(copy), same(grant));
        expect(grant!.localReadCurrent, isTrue);
        await expectLater(queue.setQueue([copy]), throwsStateError);
        expect(started, isTrue);
        expect(grant.localReadCurrent, isFalse);
        expect(queue.queue, isEmpty,
            reason: 'start can retire authority before the Queue commits');
        expect(queue.queueIncarnation, 0);
        expect(engine.model.clips, isEmpty);
        expect(queue.timelinePositionMs, 0);
        expect(copyClock.playCalls, 0);
        expect(copyLoads, isEmpty);
        return;
      }
      if (staleCopy || rowCleared || selectionRace) {
        final copy =
            copyPlaybackSourceBinding(item, item.copyWith(title: 'Copy'));
        final copyClock = _PauseGateClock();
        final copyLoads = <Uri>[];
        final copyPlays = <Uri>[];
        const secondUrl = 'https://example.com/82.mp3';
        final secondPlayed = Completer<void>();
        final engine = PlaybackEngine.withClock(
            clock: copyClock,
            voiceFactory: () => _RecordingPreviewVoice(copyLoads, copyPlays)
              ..onPlay = (uri) {
                if (uri == Uri.parse(secondUrl) && !secondPlayed.isCompleted) {
                  secondPlayed.complete();
                }
              });
        final queue = QueueTimelineController(engine);
        addTearDown(() async {
          await queue.dispose();
          await copyClock.dispose();
        });
        const first = MediaItem(
            id: '81',
            title: 'First',
            duration: Duration(seconds: 90),
            extras: {'url': 'https://example.com/81.mp3'});
        const second = MediaItem(
            id: '82',
            title: 'Second',
            duration: Duration(seconds: 90),
            extras: {'url': secondUrl});
        await queue.setDefaultCrossfadeMs(0);
        expect(await queue.setQueue([first, second]), isTrue);
        await queue.play();
        await queue.seek(const Duration(seconds: 17));
        // An ordinary Seek acknowledges its clock before the passive Voice
        // synchronization settles. Freeze the actually playing incumbent.
        await Future<void>.delayed(Duration.zero);

        final before = queue.queue;
        final session = queue.session;
        final model = engine.model;
        final firstVoice = engine.pool.activeVoices[model.clips.first.id];
        expect(firstVoice?.isPlaying, isTrue);
        final beforeLoads = List.of(copyLoads);
        final beforePlays = List.of(copyPlays);
        final beforeIncarnation = queue.queueIncarnation;
        final beforeSource = queue.queueSourceGeneration;
        final beforePlay = copyClock.playCalls;
        final beforePause = copyClock.pauseCalls;
        final publishedRows = <List<MediaItem>>[];
        final retirements = <int>[];
        final rowsSub = queue.queueStream.listen(publishedRows.add);
        final retirementsSub = queue.queueRetirements.listen(retirements.add);
        addTearDown(rowsSub.cancel);
        addTearDown(retirementsSub.cancel);
        expect(issuedCachedQueueMp3Source(copy), same(grant));
        expect(grant!.localReadCurrent, !staleCopy);
        if (rowCleared) {
          expect((await cache.clear()).deferredFiles, 1);
          expect(await File(path).exists(), isTrue,
              reason: 'the original voice still holds the old bytes');
          expect(grant.authorizationCurrent, isTrue);
          expect(grant.localReadCurrent, isFalse);
        }

        const target = Duration(milliseconds: 12345);
        final selectedAtRequest = queue.snapshot.currentCueId;
        Future<bool> replace() =>
            queue.setQueue(rowCleared ? [first, copy] : [copy],
                initialPosition: target,
                guard: selectionRace
                    ? () =>
                        !selectionWins ||
                        queue.snapshot.currentCueId == selectedAtRequest
                    : null);
        final expectedGlobal =
            selectionRace ? session.clipAt(1)!.timelineStartMs : 17000;
        if (selectionRace) {
          copyClock.holdSeek = true;
          final selecting = queue.skipToIndex(1);
          try {
            expect(await copyClock.seekDispatched.future.timeout(_deadline),
                expectedGlobal);
            final replacing = replace();
            final result = expectLater(
                replacing,
                retireWhileQueued
                    ? throwsStateError
                    : completion(!selectionWins));
            if (retireWhileQueued) {
              await storage.saveTokens(
                  accessToken: 'fresh', refreshToken: 'fresh-r');
              expect(grant.localReadCurrent, isFalse);
            }
            copyClock.releaseSeek.complete();
            await selecting.timeout(_deadline);
            await result.timeout(_deadline);
          } finally {
            if (!copyClock.releaseSeek.isCompleted) {
              copyClock.releaseSeek.complete();
            }
            await selecting.timeout(_deadline);
          }
        } else {
          await expectLater(replace(), throwsStateError);
        }

        if (!liveWhileQueued) {
          final expectedIndex = selectionRace ? 1 : 0;
          final expectedItem = before[expectedIndex];
          final expectedUri = Uri.parse(expectedItem.extras!['url'] as String);
          expect(queue.queue, same(before),
              reason: 'a rejected source must not replace the Queue');
          expect(queue.session, same(session));
          expect(queue.queueIncarnation, beforeIncarnation);
          expect(queue.queueSourceGeneration, beforeSource);
          expect(queue.currentIndex, expectedIndex);
          expect(queue.snapshot.currentMediaItem, same(expectedItem));
          expect(queue.snapshot.currentCueId, model.clips[expectedIndex].id);
          expect(queue.snapshot.localPosition,
              Duration(seconds: selectionRace ? 0 : 17));
          expect(queue.timelinePositionMs, expectedGlobal);
          expect(engine.model, same(model));
          expect(engine.isPlaying, isTrue);
          if (selectionRace) await secondPlayed.future.timeout(_deadline);
          final selectedVoice =
              engine.pool.activeVoices[model.clips[expectedIndex].id];
          expect(selectedVoice?.isPlaying, isTrue);
          if (!selectionRace) {
            expect(selectedVoice, same(firstVoice));
            expect(copyLoads, beforeLoads);
            expect(copyPlays, beforePlays);
          }
          expect(copyPlays.last, expectedUri);
          expect(copyClock.playCalls, beforePlay);
          expect(copyClock.pauseCalls, beforePause);
          expect(copyLoads, isNot(contains(Uri.file(path))));
          expect(publishedRows, isNotEmpty);
          expect(publishedRows, everyElement(same(before)));
          expect(retirements, isEmpty);

          if (rowCleared) return;
          var retry = copy;
          if (!selectionWins) {
            await playback.playQueue([_track(7, seconds: 220)]);
            retry = playback.currentItem!;
            final freshGrant = issuedCachedQueueMp3Source(retry);
            expect(freshGrant, isNot(same(grant)));
            expect(freshGrant?.localReadCurrent, isTrue);
            expect(freshGrant?.path, path);
            expect(grant.localReadCurrent, isFalse);
            expect(wire.requests.last.headers['Authorization'], 'Bearer fresh');
          }
          expect(
              await queue.setQueue([retry], initialPosition: target), isTrue);
          expect(queue.queue.single, same(retry));
          expect(queue.snapshot.currentMediaItem, same(retry));
        } else {
          expect(queue.queue.single, same(copy));
          expect(queue.snapshot.currentMediaItem, same(copy));
        }
        expect(queue.queueIncarnation, beforeIncarnation + 1);
        expect(queue.snapshot.localPosition, target);
        expect(engine.model.clips.single.cachedQueueMp3Source,
            same(issuedCachedQueueMp3Source(queue.queue.single)));
        expect(copyLoads.last, Uri.file(path));
        expect(copyPlays.last, Uri.file(path));
        expect(
            engine.pool.activeVoices[engine.model.clips.single.id]?.isPlaying,
            isTrue);
        return;
      }
      await _startHandbackPreview(playback);
      final requestCount = wire.requests.length;
      final clockPlays = clock.playCalls;
      loads.clear();
      plays.clear();
      if (!alreadyRetired) storage.beginAuthIntent();
      await playback.endMixSeamPreview();
      expect(wire.requests, hasLength(requestCount));
      if (offline) {
        expect(wire.requests, isEmpty);
        expect(playback.currentItem?.id, '7');
        expect(playback.timelinePositionMs, 33000);
        expect(clock.playCalls, clockPlays + 1);
        expect(loads, [Uri.file(path)]);
        expect(plays, [Uri.file(path)]);
      } else {
        expect(playback.isPreviewingMixSeam, isFalse);
        expect(playback.queue, isEmpty);
        expect(playback.isPlaying, isFalse);
        expect(clock.playCalls, clockPlays);
        expect(loads, isEmpty);
        expect(plays, isEmpty);
      }
    });
  }

  for (final (retire, repeat) in [
    (false, false),
    (true, false),
    (true, true)
  ]) {
    test(
        'paused handback buffering timer must not re-admit retired Load (retire=$retire${repeat ? ", repeated wake" : ""})',
        () async {
      final clock = _RepeatedTimeoutClock();
      final (storage, signer, wire) = _authenticatedSigner(legacy: true);
      final loads = <Uri>[];
      final plays = <Uri>[];
      final unloads = <Uri>[];
      final source = Uri.parse('https://example.com/7.mp3');
      final entered = Completer<void>();
      final release = Completer<void>();
      final retiredAck = Completer<void>();
      var returning = false;
      _TimeoutBufferingPreviewVoice? trial;
      final engine = PlaybackEngine.withClock(
        clock: clock,
        voiceFactory: () {
          final voice = _TimeoutBufferingPreviewVoice(loads, plays);
          return voice
            ..onLoad = (uri) async {
              if (returning && uri == source && !entered.isCompleted) {
                trial = voice;
                entered.complete();
                await release.future;
              }
            }
            ..onRelease = (uri) {
              unloads.add(uri);
              if (returning && uri == source && !retiredAck.isCompleted) {
                retiredAck.complete();
              }
            };
        },
      );
      final playback = PlaybackState(engine, signedAudioUrlService: signer);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        playback.dispose();
        await clock.dispose();
      });
      await playback.playQueue([_track(7, seconds: 220)]);
      expect(signedSourceBindingForItem(playback.currentItem!), isNull);
      await playback.seek(const Duration(seconds: 33));
      await playback.pause();
      expect(clock.isPlaying, isFalse);
      await _startHandbackPreview(playback);
      final requests = wire.requests.length;
      final scope = storage.captureSession();
      loads.clear();
      plays.clear();
      unloads.clear();
      returning = true;
      await playback.endMixSeamPreview();
      await entered.future.timeout(_deadline);
      await Future<void>.delayed(Duration.zero);
      expect(clock.isPlaying, isFalse);
      expect(clock.isBufferingHeld, isTrue,
          reason:
              'JustAudio-shaped buffering event started real clock timeout');
      expect(loads, [source]);
      expect(playback.currentItem?.id, '7');
      final target = engine.model.clips.single;
      if (retire) storage.beginAuthIntent();
      expect(scope.isCurrent, !retire);
      clock.repeatNextWake = repeat;
      var timeoutDelivered = false;
      final clockWake = retire
          ? clock.voiceSyncPositionMsStream.first.then((position) {
              timeoutDelivered = true;
              return position;
            })
          : null;
      release.complete();
      if (retire) {
        await retiredAck.future.timeout(_deadline);
        expect(timeoutDelivered, isFalse,
            reason:
                'the stale Load ACK must unload before any passive cleanup');
        expect(engine.pool.activeVoices, isEmpty);
        expect(
            engine.pool.captureSingleSourceRead(
                target.id, target.queueItemId, target.trackId),
            isNull);
        if (repeat) trial!.lateReady();
        expect(await clockWake!.timeout(_deadline), 33000);
        if (repeat) {
          expect(clock.extraWakes, 2,
              reason: 'only the authentic timeout publication is repeated');
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 650));
      expect(wire.requests, hasLength(requests));
      expect(plays, isEmpty);
      final readable = engine.pool.captureSingleSourceRead(
              target.id, target.queueItemId, target.trackId) !=
          null;
      print(
          'paused-timeout retire=$retire loads=${loads.length} exactUnloads=${unloads.where((uri) => uri == source).length} plays=${plays.length} readable=$readable clockPlaying=${clock.isPlaying} signerDelta=${wire.requests.length - requests}');
      expect(loads, [source],
          reason:
              'real paused buffering timeout must not re-open the legacy URI');
      if (retire) {
        expect(unloads.where((uri) => uri == source), [source]);
        expect(
            engine.pool.captureSingleSourceRead(
                target.id, target.queueItemId, target.trackId),
            isNull);
      } else {
        expect(
            engine.pool.captureSingleSourceRead(
                target.id, target.queueItemId, target.trackId),
            isNotNull);
      }
      if (repeat) {
        expect(engine.pool.activeVoices, isEmpty);
        await storage.saveTokens(
            accessToken: 'fresh-queue', refreshToken: 'fresh-refresh');
        await playback.playQueue([_track(7, seconds: 220)]);
        expect(loads, [source, source]);
        expect(plays, [source]);
        expect(
            wire.requests.last.headers['Authorization'], 'Bearer fresh-queue');
      }
    });
  }

  test('borrowed handback can Play while live and retires retained readback',
      () async {
    final clock = _PauseGateClock();
    final (storage, signer, wire) = _authenticatedSigner(legacy: true);
    final loads = <Uri>[];
    final plays = <Uri>[];
    final lateVoice = Completer<_TimeoutBufferingPreviewVoice>();
    var returning = false;
    final engine = PlaybackEngine.withClock(
        clock: clock,
        voiceFactory: () {
          final voice = _TimeoutBufferingPreviewVoice(loads, plays);
          return voice
            ..onLoad = (uri) async {
              if (returning && uri.path == '/7.mp3' && !lateVoice.isCompleted) {
                lateVoice.complete(voice);
              }
            };
        });
    final playback = PlaybackState(engine, signedAudioUrlService: signer);
    addTearDown(() async {
      playback.dispose();
      await clock.dispose();
    });
    await playback.playQueue([_track(7, seconds: 220)]);
    await playback.seek(const Duration(seconds: 33));
    await playback.pause();
    await _startHandbackPreview(playback);
    loads.clear();
    plays.clear();
    final requests = wire.requests.length;
    returning = true;
    final admitted = engine.pool.voiceStatusStream.firstWhere((_) {
      final clip = engine.model.clips.singleOrNull;
      return clip != null &&
          clip.trackId == '7' &&
          engine.pool.captureSingleSourceRead(
                  clip.id, clip.queueItemId, clip.trackId) !=
              null;
    });
    await playback.endMixSeamPreview();
    await admitted.timeout(_deadline);
    final voice = await lateVoice.future.timeout(_deadline);
    final target = engine.model.clips.single;
    await playback.play();
    final source = Uri.parse('https://example.com/7.mp3');
    expect(loads, [source]);
    expect(plays, [source]);
    expect(clock.isPlaying, isTrue);
    await playback.pause();
    final retained = engine.pool
        .captureSingleSourceRead(target.id, target.queueItemId, target.trackId);
    expect(retained, isNotNull);
    storage.beginAuthIntent();
    await expectLater(retained!.read((_) async => fail('retired read entered')),
        throwsStateError);
    voice.lateReady();
    final scrubbed = clock.scrubCommittedStream.first;
    await clock.seek(33100);
    expect(await scrubbed.timeout(_deadline), 33100);
    await Future<void>.delayed(Duration.zero);
    expect(engine.pool.activeVoices, isEmpty);
    await playback.play();
    expect(clock.isPlaying, isFalse);
    expect(
        engine.pool.captureSingleSourceRead(
            target.id, target.queueItemId, target.trackId),
        isNull);
    expect(wire.requests, hasLength(requests));
    expect(loads, [source]);
    expect(plays, [source]);
  });

  for (final retireDuringRenewal in [true, false]) {
    test(
        'reviewer legacy rollover issuer custody (during ACK=$retireDuringRenewal)',
        () async {
      final clock = _PauseGateClock();
      final (storage, signer, wire) =
          _authenticatedSigner(legacy: true, rollover: true);
      final loads = <Uri>[];
      final plays = <Uri>[];
      final unloads = <Uri>[];
      final fresh = Uri.parse('https://example.com/7.mp3?fresh=1');
      final entered = Completer<void>();
      final allow = Completer<void>();
      final engine = PlaybackEngine.withClock(
          clock: clock,
          voiceFactory: () => _RecordingPreviewVoice(loads, plays)
            ..onRelease = unloads.add
            ..onLoad = (uri) async {
              if (uri == fresh && !entered.isCompleted) {
                entered.complete();
                await allow.future;
              }
            });
      final playback = PlaybackState(engine, signedAudioUrlService: signer);
      addTearDown(() async {
        if (!allow.isCompleted) allow.complete();
        playback.dispose();
        await clock.dispose();
      });
      await playback.playQueue([_track(7, seconds: 220)]);
      await playback.seek(const Duration(seconds: 33));
      await playback.pause();
      await _startHandbackPreview(playback);
      await playback.endMixSeamPreview();
      expect(playback.isPreviewingMixSeam, isFalse);
      final requestCount = wire.requests.length;
      await storage.saveTokens(
          accessToken: 'rollover-owner', refreshToken: 'rollover-refresh');
      final issuer = storage.captureSession();
      final rollover =
          playback.play().then<Object?>((_) => null, onError: (Object e) => e);
      await entered.future.timeout(_deadline);
      expect(wire.requests, hasLength(requestCount + 1));
      expect(issuer.isCurrent, isTrue);
      expect(loads.where((uri) => uri == fresh), [fresh]);
      expect(plays.where((uri) => uri == fresh), isEmpty);
      if (retireDuringRenewal) storage.beginAuthIntent();
      allow.complete();
      final result = await rollover.timeout(_deadline);
      if (retireDuringRenewal) {
        expect(issuer.isCurrent, isFalse);
        final clip = engine.model.clips.single;
        final readable = engine.pool.captureSingleSourceRead(
                clip.id, clip.queueItemId, clip.trackId) !=
            null;
        print(
            'rollover-retired plays=${plays.where((uri) => uri == fresh).length} unloads=${unloads.where((uri) => uri == fresh).length} readable=$readable');
        expect(plays.where((uri) => uri == fresh), isEmpty,
            reason: 'the fresh URL belongs to the retired renewal issuer');
        expect(unloads.where((uri) => uri == fresh), [fresh]);
        expect(readable, isFalse);
      } else {
        expect(result, isNull);
        expect(clock.isPlaying, isTrue);
        expect(
            engine.pool.activeVoices[engine.model.clips.single.id]?.isPlaying,
            isTrue);
        expect(plays.where((uri) => uri == fresh), [fresh]);
        expect(signedSourceBindingForItem(playback.currentItem!), isNull,
            reason: 'the renewal is actually legacy');
        await playback.pause();
        await storage.saveTokens(
            accessToken: 'third-issuer', refreshToken: 'third-refresh');
        expect(issuer.isCurrent, isFalse);
        await _startHandbackPreview(playback);
        final requestsAfterPreview = wire.requests.length;
        loads.clear();
        plays.clear();
        await playback.endMixSeamPreview();
        if (!playback.isPreviewingMixSeam) {
          final committed = clock.scrubCommittedStream.first;
          await clock.seek(clock.positionMs);
          await committed.timeout(_deadline);
        }
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(wire.requests, hasLength(requestsAfterPreview),
            reason:
                'handback did not sign the legacy row under the third issuer');
        final clip =
            engine.model.clips.where((clip) => clip.trackId == '7').firstOrNull;
        final readable = clip != null &&
            engine.pool.captureSingleSourceRead(
                    clip.id, clip.queueItemId, clip.trackId) !=
                null;
        print(
            'rollover-reborrow loads=${loads.where((uri) => uri == fresh).length} readable=$readable preview=${playback.isPreviewingMixSeam}');
        expect(loads.where((uri) => uri == fresh), isEmpty,
            reason:
                'reborrow must not relabel the renewed URL under the unrelated third issuer');
        expect(readable, isFalse);
      }
    });
  }

  for (final phase in [
    'wire reply',
    'source resolution',
    'native dispatch',
    'entered Load ACK'
  ]) {
    test(
        'legacy rollover issuer withdrawal at $phase never publishes the candidate',
        () async {
      final clock = _PauseGateClock();
      final entered = Completer<void>();
      final allow = Completer<void>();
      final (storage, signer, wire) = _authenticatedSigner(
        legacy: true,
        rollover: true,
        beforeFreshReply: phase == 'wire reply'
            ? () {
                entered.complete();
                return allow.future;
              }
            : null,
      );
      final fresh = Uri.parse('https://example.com/7.mp3?fresh=1');
      final loads = <Uri>[];
      final plays = <Uri>[];
      final unloads = <Uri>[];
      final engine = PlaybackEngine.withClock(
        clock: clock,
        resolver: phase == 'source resolution' || phase == 'native dispatch'
            ? _IssuerHeldResolver(fresh, entered, allow,
                afterResolution:
                    phase == 'native dispatch' ? storage.beginAuthIntent : null)
            : const DirectEngineAudioSourceResolver(),
        voiceFactory: () => _RecordingPreviewVoice(loads, plays)
          ..onRelease = unloads.add
          ..onLoad = (uri) async {
            if (phase == 'entered Load ACK' &&
                uri == fresh &&
                !entered.isCompleted) {
              entered.complete();
              await allow.future;
            }
          },
      );
      final playback = PlaybackState(engine, signedAudioUrlService: signer);
      addTearDown(() async {
        if (!allow.isCompleted) allow.complete();
        playback.dispose();
        await clock.dispose();
      });
      await playback.playQueue([_track(7, seconds: 220)]);
      await playback.seek(const Duration(seconds: 33));
      await playback.pause();
      await _startHandbackPreview(playback);
      await playback.endMixSeamPreview();
      final incumbent = playback.currentItem;
      final requests = wire.requests.length;
      final published = <String?>[];
      final sub = playback.snapshotStream.listen((sample) =>
          published.add(sample.currentMediaItem?.extras?['url'] as String?));
      addTearDown(sub.cancel);
      await storage.saveTokens(
          accessToken: 'rollover-owner', refreshToken: 'rollover-refresh');
      final issuer = storage.captureSession();
      final play = playback.play();
      try {
        await entered.future.timeout(_deadline);
        expect(wire.requests, hasLength(requests + 1));
        expect(wire.requests.last.headers['Authorization'],
            'Bearer rollover-owner');
        expect(issuer.isCurrent, isTrue);
        expect(loads.where((uri) => uri == fresh),
            phase == 'entered Load ACK' ? [fresh] : isEmpty);
        expect(plays.where((uri) => uri == fresh), isEmpty);
        if (phase != 'native dispatch') storage.beginAuthIntent();
        expect(issuer.isCurrent, phase == 'native dispatch');
      } finally {
        allow.complete();
        await play.timeout(_deadline);
      }
      expect(issuer.isCurrent, isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(published, isNot(contains(fresh.toString())));
      expect(playback.currentItem, same(incumbent));
      expect(loads.where((uri) => uri == fresh),
          phase == 'entered Load ACK' ? [fresh] : isEmpty);
      expect(unloads.where((uri) => uri == fresh),
          phase == 'entered Load ACK' ? [fresh] : isEmpty);
      expect(plays.where((uri) => uri == fresh), isEmpty);
      expect(clock.isPlaying, isFalse);
      final clip = engine.model.clips.single;
      expect(
          engine.pool
              .captureSingleSourceRead(clip.id, clip.queueItemId, clip.trackId),
          isNull);
      expect(wire.requests, hasLength(requests + 1));
    });
  }

  test('legacy rollover retires an entered read and refuses a later Play',
      () async {
    final clock = _PauseGateClock();
    final (storage, signer, wire) =
        _authenticatedSigner(legacy: true, rollover: true);
    final loads = <Uri>[];
    final plays = <Uri>[];
    final engine = PlaybackEngine.withClock(
      clock: clock,
      voiceFactory: () => _RecordingPreviewVoice(loads, plays),
    );
    final playback = PlaybackState(engine, signedAudioUrlService: signer);
    addTearDown(() async {
      playback.dispose();
      await clock.dispose();
    });
    await playback.playQueue([_track(7, seconds: 220)]);
    await playback.seek(const Duration(seconds: 33));
    await playback.pause();
    await _startHandbackPreview(playback);
    await playback.endMixSeamPreview();
    await storage.saveTokens(
        accessToken: 'rollover-owner', refreshToken: 'rollover-refresh');
    await playback.play();
    final fresh = Uri.parse('https://example.com/7.mp3?fresh=1');
    expect(plays.where((uri) => uri == fresh), [fresh]);
    final clip = engine.model.clips.single;
    final read = engine.pool
        .captureSingleSourceRead(clip.id, clip.queueItemId, clip.trackId);
    expect(read, isNotNull);
    final entered = Completer<void>();
    final ready = Completer<void>();
    final outcome = read!.read((voice) async {
      expect(voice, same(engine.pool.activeVoices[clip.id]));
      entered.complete();
      await ready.future;
      return 7;
    }).then<Object?>((value) => value, onError: (Object error) => error);
    try {
      await entered.future.timeout(_deadline);
      storage.beginAuthIntent();
      expect(
          engine.pool
              .captureSingleSourceRead(clip.id, clip.queueItemId, clip.trackId),
          isNull);
    } finally {
      ready.complete();
    }
    expect(await outcome.timeout(_deadline), isA<StateError>());
    final requests = wire.requests.length;
    await playback.pause();
    await playback.play();
    expect(clock.isPlaying, isFalse);
    expect(plays.where((uri) => uri == fresh), [fresh]);
    expect(loads.where((uri) => uri == fresh), [fresh]);
    expect(wire.requests, hasLength(requests));
  });

  test('borrowed handback can explicitly renew an expiring legacy source',
      () async {
    final clock = _PauseGateClock();
    final (storage, signer, wire) =
        _authenticatedSigner(legacy: true, rollover: true);
    final loads = <Uri>[];
    final plays = <Uri>[];
    final playback = _playbackState(
        clock: clock,
        signer: signer,
        voiceFactory: () => _RecordingPreviewVoice(loads, plays));
    addTearDown(() async {
      playback.dispose();
      await clock.dispose();
    });
    await playback.playQueue([_track(7, seconds: 220)]);
    await playback.seek(const Duration(seconds: 33));
    await playback.pause();
    await _startHandbackPreview(playback);
    loads.clear();
    plays.clear();
    await playback.endMixSeamPreview();
    final requests = wire.requests.length;
    final oldScope = storage.captureSession();
    await storage.saveTokens(
        accessToken: 'rollover-owner', refreshToken: 'rollover-refresh');
    expect(oldScope.isCurrent, isFalse);
    final beforePlay = loads.length;
    await playback.play();
    expect(wire.requests, hasLength(requests + 1));
    expect(
        wire.requests.last.headers['Authorization'], 'Bearer rollover-owner');
    final fresh = Uri.parse('https://example.com/7.mp3?fresh=1');
    expect(loads.skip(beforePlay), [fresh]);
    expect(plays, [fresh]);
  });

  test(
      'borrowed overlap keeps its independent offline peer after issuer retirement',
      () async {
    final clock = _PauseGateClock();
    final (storage, signer, wire) = _authenticatedSigner(legacy: true);
    final loads = <Uri>[];
    final plays = <Uri>[];
    final engine = PlaybackEngine.withClock(
        clock: clock, voiceFactory: () => _RecordingPreviewVoice(loads, plays));
    final playback = PlaybackState(engine,
        signedAudioUrlService: signer,
        localResolver: _OfflinePreviewTracks(onlyTrack: 9));
    addTearDown(() async {
      playback.dispose();
      await clock.dispose();
    });
    await playback.applyAudioDefaults(
        const AudioPlaybackDefaults(defaultCrossfadeMs: 10000));
    await playback.playQueue([_track(7, seconds: 60), _track(9, seconds: 60)]);
    await playback.seek(const Duration(seconds: 52));
    expect(
        engine.model
            .activeClipsAt(clock.positionMs)
            .map((clip) => clip.trackId),
        unorderedEquals(['7', '9']));
    await _startHandbackPreview(playback);
    loads.clear();
    plays.clear();
    final requests = wire.requests.length;
    final retired = Completer<void>();
    final sub = playback.snapshotStream.listen((sample) {
      if (sample.currentMediaItem?.id == '7' && !retired.isCompleted) {
        storage.beginAuthIntent();
        retired.complete();
      }
    });
    addTearDown(sub.cancel);
    await playback.endMixSeamPreview();
    await retired.future.timeout(_deadline);
    final offline = Uri.file('/fixture/offline/9.wav');
    expect(loads, [offline]);
    expect(plays, [offline]);
    expect(wire.requests, hasLength(requests));
    expect(clock.positionMs, 52000);
    expect(engine.pool.activeClips.values.single.trackId, '9');
  });

  test('retired borrowed clip cannot release the offline peer first-start hold',
      () async {
    var now = DateTime.utc(2026);
    final clock = _PauseGateClock(now: () => now);
    final (storage, signer, wire) = _authenticatedSigner(legacy: true);
    final loads = <Uri>[];
    final plays = <Uri>[];
    final offline = Uri.file('/fixture/offline/9.wav');
    final entered = Completer<void>();
    final loadAck = Completer<void>();
    _TimeoutBufferingPreviewVoice? pending;
    var holdOffline = false;
    final pool = VoicePool(
      clock: clock,
      prepareTimeout: const Duration(milliseconds: 20),
      voiceFactory: () {
        final voice = _TimeoutBufferingPreviewVoice(loads, plays);
        voice.onLoad = (uri) async {
          if (uri != offline || !holdOffline) return;
          pending = voice;
          voice.awaitingProcessingReady = true;
          if (!entered.isCompleted) entered.complete();
          await loadAck.future;
        };
        return voice;
      },
    );
    final engine = PlaybackEngine(clock: clock, voicePool: pool);
    final playback = PlaybackState(engine,
        signedAudioUrlService: signer,
        localResolver: _OfflinePreviewTracks(onlyTrack: 9));
    final retired = Completer<void>();
    StreamSubscription<PlaybackSnapshot>? sub;
    try {
      await playback.applyAudioDefaults(
          const AudioPlaybackDefaults(defaultCrossfadeMs: 10000));
      await playback
          .playQueue([_track(7, seconds: 60), _track(9, seconds: 60)]);
      await playback.seek(const Duration(seconds: 52));
      await _startHandbackPreview(playback);
      loads.clear();
      plays.clear();
      final requests = wire.requests.length;
      holdOffline = true;
      sub = playback.snapshotStream.listen((sample) {
        if (sample.currentMediaItem?.id == '7' && !retired.isCompleted) {
          storage.beginAuthIntent();
          retired.complete();
        }
      });
      final returning = playback.endMixSeamPreview();
      await retired.future.timeout(_deadline,
          onTimeout: () => throw StateError('no issuer retirement'));
      await entered.future.timeout(_deadline,
          onTimeout: () => throw StateError('no offline Load entry'));
      expect(pending!.isLoaded, isFalse);
      loadAck.complete();
      await returning.timeout(_deadline,
          onTimeout: () => throw StateError('no handback settlement'));
      final clip = pool.activeClips.values.single;
      expect(clip.trackId, '9');
      expect(pool.activeVoices[clip.id], same(pending));
      expect(pending!.isLoaded, isTrue);
      expect(pending!.isReady, isFalse);
      expect(loads, [offline]);
      expect(plays, isEmpty);
      expect(clock.isPlaying, isTrue);
      final held = clock.isBufferingHeld;
      now = now.add(const Duration(milliseconds: 300));
      final heldPosition = clock.positionMs;

      final released = held
          ? clock.isBufferingHeldStream.firstWhere((held) => !held)
          : Future<bool>.value(false);
      pending!.lateReady();
      await pool.voiceStatusStream
          .firstWhere((_) => pool.hasStartedCue(clip.id))
          .timeout(_deadline,
              onTimeout: () =>
                  throw StateError('no offline Play: $loads $plays'));
      expect(plays, [offline]);
      expect(wire.requests, hasLength(requests));
      await released.timeout(_deadline);
      expect(clock.isBufferingHeld, isFalse);
      final startedPosition = clock.positionMs;
      now = now.add(const Duration(milliseconds: 300));
      expect(clock.positionMs, startedPosition + 300);
      expect(held, isTrue, reason: 'offline start still owned the hold');
      expect(heldPosition, 52000);
    } finally {
      if (!loadAck.isCompleted) loadAck.complete();
      await sub?.cancel();
      playback.dispose();
      await engine.dispose();
      await clock.dispose();
    }
  });

  test('coincident preview cursor never Loads a superseded handback target',
      () async {
    final clock = _PauseGateClock();
    final loads = <Uri>[];
    final playback = _playbackState(
        clock: clock, voiceFactory: () => _RecordingPreviewVoice(loads));
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 200)]);
    await playback.seek(const Duration(seconds: 33));
    await _startHandbackPreview(playback);
    expect(clock.positionMs, 184000); // Inside the borrowed 200-second range.
    expect(loads.map((uri) => uri.path), contains('/7.mp3'));
    loads.clear();
    final publications = <String>[];
    final sub = playback.snapshotStream.listen((sample) {
      if (sample.currentMediaItem?.id == '7') {
        publications.add(sample.sessionId);
      }
    });
    addTearDown(sub.cancel);
    clock.holdSeek = true;
    final closing = playback.endMixSeamPreview();
    Future<void>? replacement;
    try {
      expect(await clock.seekDispatched.future.timeout(_deadline), 33000);
      replacement = playback.playQueue([_track(9, seconds: 25)]);
    } finally {
      clock.releaseSeek.complete();
      await closing.timeout(_deadline);
      await replacement?.timeout(_deadline);
    }
    expect(loads.map((uri) => uri.path), contains('/9.mp3'));
    expect(loads.map((uri) => uri.path), isNot(contains('/7.mp3')));
    expect(publications, isEmpty);
    expect(playback.currentItem?.id, '9');
  });

  test('a preview started with nothing playing leaves an empty queue behind',
      () async {
    final playback = _playbackState();
    addTearDown(playback.dispose);

    expect(playback.queue, isEmpty);

    await playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
    );
    await Future<void>.delayed(Duration.zero);
    expect(playback.queue, hasLength(2));

    await playback.endMixSeamPreview();
    await Future<void>.delayed(Duration.zero);

    expect(playback.queue, isEmpty);
    expect(playback.isPlaying, isFalse);
    expect(playback.isPreviewingMixSeam, isFalse);
  });

  test('re-targeting a preview keeps the original listening snapshot',
      () async {
    final playback = _playbackState();
    addTearDown(playback.dispose);

    await playback
        .playQueue([_track(7, seconds: 120), _track(8, seconds: 120)]);
    await Future<void>.delayed(Duration.zero);

    final tracks = [
      _track(1, seconds: 200),
      _track(2, seconds: 200),
      _track(3, seconds: 200),
    ];
    final plan = _plan(overlapMs: 10000, trackIds: const ['1', '2', '3']);

    await playback.previewMixSeam(tracks, plan, seamIndex: 0);
    await Future<void>.delayed(Duration.zero);
    await playback.previewMixSeam(tracks, plan, seamIndex: 1);
    await Future<void>.delayed(Duration.zero);

    expect(playback.currentIndex, 1);

    await playback.endMixSeamPreview();
    await Future<void>.delayed(Duration.zero);

    // The second preview must not have snapshotted the first preview's queue.
    expect(playback.queue.map((item) => item.id), ['7', '8']);
    expect(playback.currentIndex, 0);
  });

  test('retargeting a playing preview cannot replace the durable Queue',
      () async {
    final dispatched = Completer<void>();
    final release = Completer<void>();
    final playback = _playbackState(beforeResolve: (ids) async {
      if (ids.contains(3)) {
        dispatched.complete();
        await release.future;
      }
    });
    addTearDown(playback.dispose);
    await playback.restore(); // Open the store before the listening intent.
    final listening = [_track(7, seconds: 200), _track(8, seconds: 200)];
    await playback.playMixPlan(
      listening,
      _plan(overlapMs: 11000, trackIds: ['7', '8']),
    );
    await playback.seek(const Duration(seconds: 23));
    await playback.pause();
    final before = await _readCheckpointBytes();
    final saved = QueueSnapshot.decode(before);
    expect(saved.tracks.map((track) => track['id'].toString()), ['7', '8']);
    expect(saved.currentIndex, 0);
    expect(saved.positionMs, 23000);
    expect(saved.session!.clips[1].placement.timelineStartMs, 189000);
    await playback.play();
    await playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
    );
    expect(playback.queue.map((item) => item.id), ['1', '2']);
    expect(playback.isPlaying, isTrue);

    final retarget = playback.previewMixSeam(
      [_track(3, seconds: 200), _track(4, seconds: 200)],
      _plan(overlapMs: 8000, trackIds: ['3', '4']),
      seamIndex: 0,
    );
    try {
      await dispatched.future.timeout(const Duration(seconds: 5));
      expect(playback.queue.map((item) => item.id), ['1', '2']);
      expect(playback.isPlaying, isFalse);
      expect(await _readCheckpointBytes(), before,
          reason: 'the first preview paused while the new signer was held');

      final reopened = _playbackState();
      addTearDown(reopened.dispose);
      await reopened.restore();
      expect(reopened.queue.map((item) => item.id), ['7', '8']);
      expect(reopened.currentIndex, 0);
      expect(reopened.position, const Duration(seconds: 23));
      expect(reopened.isPlaying, isFalse);

      await playback.endMixSeamPreview();
      expect(playback.queue.map((item) => item.id), ['7', '8']);
      expect(playback.isPlaying, isTrue);
    } finally {
      release.complete();
      await retarget;
    }
    await playback.pause();
    expect(await _readCheckpointBytes(), before);
  });

  test('Stop and disposal preserve the pending listening edit, not the preview',
      () async {
    final disposed = Completer<void>();
    final playback = _playbackState(
      persistenceDebounce: const Duration(hours: 1),
      voiceFactory: () => _DisposalVoice(disposed),
    );
    var disposalStarted = false;
    addTearDown(() {
      if (!disposalStarted) playback.dispose();
    });
    await playback.restore();
    await playback
        .playQueue([_track(7, seconds: 120), _track(8, seconds: 120)]);
    await playback.pause();
    final before = await _readCheckpointBytes();
    expect(QueueSnapshot.decode(before).currentIndex, 0);
    await playback.skipToIndex(1);
    expect(playback.currentItem?.id, '8');
    // The legitimate paused edit is still debounced when the preview starts.
    expect(await _readCheckpointBytes(), before);
    await playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
    );
    expect(playback.isPlaying, isTrue);
    final borrowed = await _readCheckpointBytes();
    final saved = QueueSnapshot.decode(borrowed);
    expect(saved.tracks.map((track) => track['id'].toString()), ['7', '8']);
    expect(saved.currentIndex, 1);

    await playback.stop();
    expect(playback.isPreviewingMixSeam, isFalse);
    expect(playback.isPlaying, isFalse);
    expect(playback.queue.map((item) => item.id), ['1', '2']);
    expect(await _readCheckpointBytes(), borrowed);
    // Even when borrowed again, the stopped preview cannot gain persistence
    // authority by being reinstalled as a return snapshot.
    await playback.previewMixSeam(
      [_track(3, seconds: 200), _track(4, seconds: 200)],
      _plan(overlapMs: 10000, trackIds: ['3', '4']),
      seamIndex: 0,
    );
    await playback.endMixSeamPreview();
    expect(playback.isPlaying, isFalse);
    disposalStarted = true;
    playback.dispose();
    await disposed.future.timeout(const Duration(seconds: 5));
    expect(await _readCheckpointBytes(), borrowed);
  });

  test('retargeting a held Close cannot adopt a preview as listening',
      () async {
    final clock = _PauseGateClock();
    final playback = _playbackState(clock: clock);
    addTearDown(playback.dispose);
    await playback.restore();
    await playback.playQueue([_track(7, seconds: 120)]);
    await playback.pause();
    final before = await _readCheckpointBytes();
    expect(QueueSnapshot.decode(before).tracks.single['id'].toString(), '7');
    await playback.play();
    await playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
    );
    expect(playback.isPlaying, isTrue);
    clock.holdPause = true;
    final closing = playback.endMixSeamPreview();
    Future<void>? retarget;
    try {
      await clock.pauseDispatched.future.timeout(const Duration(seconds: 5));
      expect(playback.queue.map((item) => item.id), ['1', '2']);
      retarget = playback.previewMixSeam(
        [_track(3, seconds: 200), _track(4, seconds: 200)],
        _plan(overlapMs: 10000, trackIds: ['3', '4']),
        seamIndex: 0,
      );
      // Advance intent admission while the actual older pause remains held.
      await Future<void>.delayed(Duration.zero);
      expect(playback.queue.map((item) => item.id), ['1', '2']);
    } finally {
      clock.releasePause.complete();
      await closing;
      await retarget;
    }
    expect(playback.isPlaying, isTrue);
    expect(playback.queue.map((item) => item.id), ['3', '4']);
    await playback.endMixSeamPreview();
    expect(playback.queue.map((item) => item.id), ['7']);
    expect(playback.isPlaying, isTrue);
    await playback.pause();
    expect(await _readCheckpointBytes(), before);
  });

  test('Pause during a held Close revokes listening autoplay on retry',
      () async {
    final clock = _PauseGateClock();
    final playback = _playbackState(clock: clock);
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 120)]);
    expect(playback.isPlaying, isTrue);
    await playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
    );
    expect(playback.isPlaying, isTrue);
    clock.holdPause = true;
    final closing = playback.endMixSeamPreview();
    Future<void>? pause;
    try {
      await clock.pauseDispatched.future.timeout(const Duration(seconds: 5));
      pause = playback.pause();
    } finally {
      clock.releasePause.complete();
      await closing;
      await pause;
    }
    expect(playback.isPlaying, isFalse);
    final previouslyPlayed = clock.playCalls;
    await playback.endMixSeamPreview();
    expect(playback.queue.map((item) => item.id), ['7']);
    expect(playback.isPlaying, isFalse);
    expect(clock.playCalls, previouslyPlayed);
  });

  test('ending a preview that never started is a no-op', () async {
    final playback = _playbackState();
    addTearDown(playback.dispose);

    await playback.playQueue([_track(7, seconds: 120)]);
    await Future<void>.delayed(Duration.zero);

    await playback.endMixSeamPreview();
    await Future<void>.delayed(Duration.zero);

    expect(playback.queue.map((item) => item.id), ['7']);
    expect(playback.isPreviewingMixSeam, isFalse);
  });

  test('an out-of-range seam is refused without touching playback', () async {
    final playback = _playbackState();
    addTearDown(playback.dispose);

    await playback.playQueue([_track(7, seconds: 120)]);
    await Future<void>.delayed(Duration.zero);

    await playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 1,
    );
    await Future<void>.delayed(Duration.zero);

    expect(playback.isPreviewingMixSeam, isFalse);
    expect(playback.queue.map((item) => item.id), ['7']);
  });

  test('closing while preview resolution is pending cannot revive preview',
      () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final playback = _playbackState(beforeResolve: (ids) async {
      if (ids.contains(1)) {
        if (!started.isCompleted) started.complete();
        await release.future;
      }
    });
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 120)]);
    final preview = playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
    );
    await started.future;
    await playback.endMixSeamPreview();
    release.complete();
    await preview;
    expect(playback.isPreviewingMixSeam, isFalse);
    expect(playback.queue.map((item) => item.id), ['7']);
  });

  test('stop abandons a pending preview without resuming its snapshot',
      () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final playback = _playbackState(beforeResolve: (ids) async {
      if (ids.contains(1)) {
        if (!started.isCompleted) started.complete();
        await release.future;
      }
    });
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 120)]);
    final preview = playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
    );
    await started.future;
    await playback.stop();
    release.complete();
    await preview;
    await playback.endMixSeamPreview();
    expect(playback.queue.map((item) => item.id), ['7']);
    expect(playback.isPlaying, isFalse);
    expect(playback.isPreviewingMixSeam, isFalse);
  });

  test('normal replacement abandons the preview restore snapshot', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final playback = _playbackState(beforeResolve: (ids) async {
      if (ids.contains(1)) {
        if (!started.isCompleted) started.complete();
        await release.future;
      }
    });
    addTearDown(playback.dispose);
    await playback.playQueue([_track(7, seconds: 120)]);
    final preview = playback.previewMixSeam(
      [_track(1, seconds: 200), _track(2, seconds: 200)],
      _plan(overlapMs: 10000),
      seamIndex: 0,
    );
    await started.future;
    await playback.playQueue([_track(9, seconds: 120)]);
    release.complete();
    await preview;
    await playback.endMixSeamPreview();
    expect(playback.queue.map((item) => item.id), ['9']);
    expect(playback.isPreviewingMixSeam, isFalse);
  });
}

List<Map<String, dynamic>> get _handbackTracks => [
      for (final id in [7, 8, 7]) _track(id, seconds: 25),
    ];

MixPlan _gappedListeningPlan() => MixPlan(
      id: 'gapped-listening',
      schemaVersion: 1,
      name: 'Gapped listening Queue',
      clips: [
        for (final (index, id) in ['7', '8', '7'].indexed)
          MixPlanClip(
            clipId: 'listening-$index',
            queueItemId: 'occurrence-$index',
            trackId: id,
            sourceStartMs: 3000,
            sourceEndMs: 13000,
            timelineStartMs: index * 25000,
          ),
      ],
      summary: const MixPlanSummary(
        clipCount: 3,
        trackIds: ['7', '8', '7'],
        durationMs: 60000,
      ),
      version: 1,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );

Future<void> _startHandbackPreview(PlaybackState playback) async {
  await playback.previewMixSeam(
    [_track(1, seconds: 200), _track(2, seconds: 200)],
    _plan(overlapMs: 10000),
    seamIndex: 0,
  );
  expect(playback.queue.map((item) => item.id), ['1', '2']);
  expect(playback.isPlaying, isTrue);
}

Future<void> _replaceIncumbentWithoutClearingLoan(
    PlaybackState playback) async {
  // Exercise the ordinary Queue install without playQueue's loan reset.
  const items = [
    MediaItem(
      id: '9',
      title: 'Track 9',
      duration: Duration(minutes: 2),
      extras: {'localPath': '/fixture/offline/9.wav'},
    ),
  ];
  expect(
      await playback.installResolvedQueueForTesting(items,
          MixSession.fromQueue(sessionId: 'new-incumbent', queue: items)),
      isTrue);
}

const int _clipDurationMs = 200000;

/// A generator-shaped plan: fades equal the placement overlap at every seam.
MixPlan _plan({
  required int overlapMs,
  List<String> trackIds = const ['1', '2'],
}) {
  final clips = <MixPlanClip>[];
  var timelineStartMs = 0;
  for (var index = 0; index < trackIds.length; index++) {
    clips.add(
      MixPlanClip(
        clipId: 'clip-${index + 1}',
        queueItemId: 'queue-${index + 1}',
        trackId: trackIds[index],
        sourceStartMs: 0,
        sourceEndMs: _clipDurationMs,
        timelineStartMs: timelineStartMs,
        fadeInMs: index > 0 ? overlapMs : null,
        fadeOutMs: index < trackIds.length - 1 ? overlapMs : null,
      ),
    );
    timelineStartMs += _clipDurationMs - overlapMs;
  }
  final now = DateTime.utc(2026, 8, 24);
  return MixPlan(
    id: 'preview-plan',
    schemaVersion: 1,
    name: 'Preview mix',
    clips: clips,
    summary: MixPlanSummary(
      clipCount: clips.length,
      trackIds: trackIds,
      durationMs: timelineStartMs + overlapMs,
    ),
    version: 1,
    createdAt: now,
    updatedAt: now,
  );
}

Map<String, dynamic> _track(int id, {required int seconds}) => {
      'id': id,
      'title': 'Track $id',
      'artist': 'Artist $id',
      'duration': seconds,
    };

Future<String?> _readCheckpointBytes() async {
  await QueuePersistenceStore().load(); // Drain submitted saves.
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload(); // Read the backing preferences, not their cache.
  return prefs.getString(QueuePersistenceStore.storageKey);
}

class _DisposalVoice extends FakeVoice {
  _DisposalVoice(this.disposed) : super('disposal');

  final Completer<void> disposed;

  @override
  Future<void> dispose() async {
    await super.dispose();
    if (!disposed.isCompleted) disposed.complete();
  }
}

class _PauseGateClock extends DefaultTimelineClock {
  _PauseGateClock({
    Duration holdTimeout = const Duration(seconds: 15),
    DateTime Function()? now,
  }) : super(
            bufferingHoldTimeout: holdTimeout,
            now: now ?? (() => DateTime.utc(2026)),
            uiTickInterval: const Duration(hours: 1));

  bool holdPause = false;
  bool holdPauseAck = false;
  int pauseCalls = 0;
  int playCalls = 0;
  final pauseDispatched = Completer<void>();
  final releasePause = Completer<void>();

  bool holdSeek = false;
  final seekDispatched = Completer<int>();
  final releaseSeek = Completer<void>();

  @override
  Future<void> seek(int globalMs) async {
    if (holdSeek) {
      holdSeek = false;
      seekDispatched.complete(globalMs);
      await releaseSeek.future;
    }
    await super.seek(globalMs);
  }

  @override
  Future<void> play() async {
    playCalls++;
    await super.play();
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    if (holdPause) {
      holdPause = false;
      pauseDispatched.complete();
      await releasePause.future;
    }
    await super.pause();
    if (holdPauseAck) {
      holdPauseAck = false;
      pauseDispatched.complete();
      await releasePause.future;
    }
  }
}

const _deadline = Duration(seconds: 5);

(SecureStorage, SignedAudioUrlService, Wire) _authenticatedSigner({
  bool legacy = false,
  bool rollover = false,
  Future<void> Function()? beforeFreshReply,
  bool cached = false,
}) {
  final storage = SecureStorage(tokenStorage: MemoryTokens());
  final wire = Wire((request) {
    final body = request.data as Map<String, dynamic>;
    final ids = (body['trackIds'] as List).cast<int>();
    final fresh = request.headers['Authorization'] == 'Bearer rollover-owner';
    final response = reply({
      'urls': [
        for (final id in ids)
          {
            'trackId': id,
            'url':
                'https://example.com/$id.mp3${rollover && fresh ? '?fresh=1' : ''}',
            'expiresAt': DateTime.now()
                .toUtc()
                .add(rollover && id == 7 && !fresh
                    ? const Duration(seconds: 30)
                    : const Duration(days: 1))
                .toIso8601String(),
            if (!legacy) 'sourceRevision': List.filled(64, 'a').join(),
            if (cached) 'etag': List.filled(32, 'a').join(),
            if (cached) 'sizeBytes': 512,
          },
      ],
      'unavailable': <Object>[],
    });
    final gate = beforeFreshReply;
    if (rollover && fresh && gate != null) return gate().then((_) => response);
    return response;
  });
  return (storage, SignedAudioUrlService(client(storage, wire)), wire);
}

class _CountingCheckpoint extends QueuePersistenceStore {
  int writes = 0;

  @override
  Future<void> save(QueueSnapshot snapshot) {
    writes++;
    return super.save(snapshot);
  }
}

class _OfflinePreviewTracks implements LocalAudioArtifactResolver {
  _OfflinePreviewTracks({
    this.extension = 'wav',
    this.onlyTrack,
    this.exceptTrack,
    this.path,
  });

  final String extension;
  final String? path;
  final int? onlyTrack;
  final int? exceptTrack;

  @override
  Future<String?> localAudioPath(int id) async =>
      id != exceptTrack && (onlyTrack == null || id == onlyTrack)
          ? path ?? '/fixture/offline/$id.$extension'
          : null;
}

class _IssuerHeldResolver extends DirectEngineAudioSourceResolver {
  _IssuerHeldResolver(this.source, this.entered, this.allow,
      {this.afterResolution});

  final Uri source;
  final Completer<void> entered;
  final Completer<void> allow;
  final void Function()? afterResolution;

  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) {
    final resolved = super.resolve(clip);
    if (clip.audioSourceRef != source.toString() || entered.isCompleted) {
      return resolved;
    }
    final result = Completer<ResolvedAudioSource>();
    unawaited(resolved.then<void>((value) async {
      expect(value.uri, source);
      entered.complete();
      await allow.future;
      result.complete(value);
      // Resolve and enqueue first; withdraw before the per-voice native tail.
      if (afterResolution case final withdraw?) scheduleMicrotask(withdraw);
    }).catchError(result.completeError));
    return result.future;
  }
}

class _HandbackResolver extends DirectEngineAudioSourceResolver {
  Future<void>? hold;
  bool failFirst = false;
  int attempts = 0;
  void Function()? afterResolution;
  final entered = Completer<(MixClip, Uri)>();

  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) {
    final resolved = super.resolve(clip);
    final gate = hold;
    if (gate == null || clip.trackId != '7') return resolved;
    attempts++;
    if (failFirst && attempts == 1) {
      return resolved.then((_) => throw StateError(
          'first lazy resolution failed; autoplay must prepare'));
    }
    hold = null;
    final result = Completer<ResolvedAudioSource>();
    unawaited(resolved.then((source) async {
      entered.complete((clip, source.uri));
      await gate;
      result.complete(source);
      // The caller's resolver continuation runs first and queues its native
      // mutation. Retirement runs before the separate per-voice tail callback.
      if (afterResolution case final retire?) scheduleMicrotask(retire);
    }, onError: result.completeError));
    return result.future;
  }
}

class _RecordingPreviewVoice extends FakeVoice {
  _RecordingPreviewVoice(this.recorded, [this.played])
      : super('preview recorder');

  final List<Uri> recorded;
  final List<Uri>? played;
  Uri? _loaded;
  Future<void> Function(Uri)? onLoad;
  void Function(Uri)? onPlay;
  void Function(Uri)? onSeek;
  void Function(Uri)? onRelease;

  @override
  Future<void> play() {
    played?.add(_loaded!);
    final result = super.play();
    onPlay?.call(_loaded!);
    return result;
  }

  @override
  Future<void> seekLocal(int localPositionMs) async {
    onSeek?.call(_loaded!);
    await super.seekLocal(localPositionMs);
  }

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    recorded.add(source);
    _loaded = source;
    await onLoad?.call(source);
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> release() async {
    await super.release();
    final uri = _loaded;
    _loaded = null;
    if (uri != null) onRelease?.call(uri);
  }
}

PlaybackState _playbackState({
  SignedAudioUrlService? signer,
  QueuePersistenceStore? store,
  LocalAudioArtifactResolver? localResolver,
  Future<void> Function(List<int>)? beforeResolve,
  Duration persistenceDebounce = Duration.zero,
  FakeVoice Function()? voiceFactory,
  TimelineClock? clock,
}) {
  final engine = PlaybackEngine.withClock(
    clock: clock ??
        DefaultTimelineClock(
          now: () => DateTime.utc(2026),
          uiTickInterval: const Duration(hours: 1),
        ),
    voiceFactory: voiceFactory ?? () => FakeVoice('v'),
  );
  return PlaybackState(
    engine,
    localResolver: localResolver,
    signedAudioUrlService: signer ??
        SignedAudioUrlService.withRequester((body) async {
          final ids = (body['trackIds'] as List).cast<int>();
          await beforeResolve?.call(ids);
          return {
            'urls': [
              for (final id in ids)
                {
                  'trackId': id,
                  'url': 'https://example.com/$id.mp3',
                  'expiresAt': DateTime.utc(2027, 1, 1).toIso8601String(),
                },
            ],
            'unavailable': <Map<String, dynamic>>[],
          };
        }),
    persistence: store ?? QueuePersistenceStore(),
    persistenceDebounce: persistenceDebounce,
  );
}

class _RepeatedTimeoutClock extends _PauseGateClock {
  _RepeatedTimeoutClock()
      : super(holdTimeout: const Duration(milliseconds: 500));

  bool repeatNextWake = false;
  int extraWakes = 0;

  @override
  late final Stream<int> voiceSyncPositionMsStream =
      super.voiceSyncPositionMsStream.expand((position) {
    if (!repeatNextWake) return [position];
    repeatNextWake = false;
    extraWakes += 2;
    return [position, position, position];
  });
}

class _TimeoutBufferingPreviewVoice extends _RecordingPreviewVoice {
  _TimeoutBufferingPreviewVoice(super.recorded, super.played) {
    _feed = super.events.listen((event) {
      if (event.kind != VoiceEventKind.ready || !awaitingProcessingReady) {
        _events.add(event);
      }
    });
  }
  final _events = StreamController<VoiceEvent>.broadcast();
  late final StreamSubscription<VoiceEvent> _feed;
  bool awaitingProcessingReady = false;

  @override
  bool get isReady => super.isReady && !awaitingProcessingReady;

  void lateReady() {
    awaitingProcessingReady = false;
    _events.add(const VoiceEvent(VoiceEventKind.ready));
  }

  @override
  Stream<VoiceEvent> get events => _events.stream;
  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) {
    _events.add(const VoiceEvent(VoiceEventKind.buffering));
    return super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> dispose() async {
    await _feed.cancel();
    await _events.close();
    await super.dispose();
  }
}

class _IndependentHeldUnloadVoice extends _RecordingPreviewVoice {
  _IndependentHeldUnloadVoice(super.recorded, super.played, this.beforeRelease);
  final Future<void> Function(Uri) beforeRelease;
  @override
  Future<void> release() async {
    final uri = _loaded;
    if (uri != null) await beforeRelease(uri);
    await super.release();
  }
}

class _IndependentHeldPreviewResolver extends _OfflinePreviewTracks {
  _IndependentHeldPreviewResolver(this.entered, this.release)
      : super(exceptTrack: 7);
  final Completer<void> entered;
  final Completer<void> release;
  @override
  Future<String?> localAudioPath(int id) async {
    if (id != 7 && !release.isCompleted) {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    }
    return super.localAudioPath(id);
  }
}

Future<void> _pendingTakeoverPreview(PlaybackState playback) =>
    playback.previewMixSeam([_track(3, seconds: 200), _track(4, seconds: 200)],
        _plan(overlapMs: 10000, trackIds: ['3', '4']),
        seamIndex: 0,
        context: const PlaybackContext(
            kind: PlaybackContextKind.playlist,
            id: 'obsolete-preview',
            label: 'Obsolete Preview'));

class _ListeningArtifacts implements LocalAudioArtifactResolver {
  @override
  Future<String?> localAudioPath(int id) async =>
      id >= 7 ? '/fixture/offline/$id.wav' : null;
}

class _TakeoverResolver extends _OfflinePreviewTracks {
  _TakeoverResolver(this.entered, this.release) : super(exceptTrack: 7);
  final Completer<void> entered, release;
  @override
  Future<String?> localAudioPath(int id) async {
    if (id == 3 && !release.isCompleted) {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    }
    return super.localAudioPath(id);
  }
}

class _PositionCloseResolver extends _TakeoverResolver {
  _PositionCloseResolver(
      super.entered, super.release, this.freshEntered, this.releaseFresh);
  final Completer<void> freshEntered, releaseFresh;

  @override
  Future<String?> localAudioPath(int id) async {
    if (id == 5 && !releaseFresh.isCompleted) {
      if (!freshEntered.isCompleted) freshEntered.complete();
      await releaseFresh.future;
    }
    return super.localAudioPath(id);
  }
}

class _TakeoverClock extends _PauseGateClock {
  Future<void> Function(int)? beforeSeek;
  int seekCalls = 0;
  (int, int, int) get calls => (pauseCalls, playCalls, seekCalls);

  @override
  Future<void> seek(int globalMs) async {
    seekCalls++;
    final hook = beforeSeek;
    beforeSeek = null;
    await hook?.call(globalMs);
    await super.seek(globalMs);
  }
}
