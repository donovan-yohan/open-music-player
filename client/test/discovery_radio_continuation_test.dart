import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show LoopMode;
import 'package:open_music_player/core/audio/play_recorder_service.dart';
import 'package:open_music_player/core/audio/playback_context.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/engine/voice.dart' show VoiceEventKind;
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

enum _Override {
  pause,
  stop,
  skip,
  seek,
  replace,
  add,
  next,
  reorder,
  remove,
  mode,
  context,
  account,
  exit
}

PlaybackState _optIn(CatalogPlaybackFixture f, {String? owner = 'A'}) {
  addTearDown(f.dispose);
  f.accountId = owner;
  return f.player
    ..setDiscoveryRadioSource(f.catalog)
    ..setEndOfQueueMode(EndOfQueueMode.discoveryRadio);
}

Future<void> _expectReplay(CatalogPlaybackFixture f, int id,
    {int offsetMs = 0, bool toggle = false}) async {
  final p = f.player;
  final before = f.plays.length;
  final cue = p.snapshot.currentCueId!;
  if (toggle) {
    await p.togglePlayPause();
  } else {
    await p.play();
  }
  f.advance(1000);
  await pumpEventQueue();
  expect(f.plays.skip(before), [Uri.file('/fixture/$id.mp3')]);
  expect(f.engine.pool.activeVoices[cue]?.currentLocalPositionMs, offsetMs);
  expect(f.engine.hasStartedCue(cue), isTrue);
  expect(p.snapshot.currentCueId, cue);
  expect(p.isPlaying, isTrue);
  expect(p.position, Duration(milliseconds: offsetMs + 1000));
}

final class _HeldRejection {
  _HeldRejection({this.target});

  final String? target;
  bool get owned => target == 'owned';
  final rejecting = Completer<void>(), rejected = Completer<void>();
  final opening = Completer<void>(), release = Completer<void>();

  late final fixture = CatalogPlaybackFixture(override: (o) async {
    if (o.path.endsWith('$nextId/reject')) {
      rejecting.complete();
      await rejected.future;
      return jsonReply(
          {'mbid': nextId, 'sourceId': nextCopy, 'rejected': true});
    }
    if (o.path.endsWith('$nextId/sources') && rejected.isCompleted) {
      return copies(song(id: nextId, source: null), []);
    }
    if (o.path == '/catalog/search' && owned && rejecting.isCompleted) {
      return page([song(trackId: 11, source: null)]);
    }
    if (target != null &&
        (owned ? o.path == '/library' : o.path.endsWith('$songId/stream'))) {
      opening.complete();
      await release.future;
      if (owned) return libraryTrack(11);
      if (target == 'unavailable') return jsonReply({}, 503);
    }
    return null;
  });

  Future<void> rejectPlaying() async {
    final first = catalogAudioForItem(fixture.player.currentItem)!;
    final sources = await fixture.catalog.sources(first.song);
    await fixture.catalog.reject(sources.sources.single, current: () => true);
    expect(first.available, isFalse);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
      'the selected Library context seeds Discovery radio and returns paused at its end',
      () async {
    final store = QueuePersistenceStore(accountIdProvider: () async => 'A');
    final f = CatalogPlaybackFixture(remote: true, store: store);
    final p = _optIn(f);
    await p.restore();
    const context =
        PlaybackContext(kind: PlaybackContextKind.library, label: 'Library');
    await p.playQueue([local(7), local(8)], context: context);
    f.advance(60000);
    await pumpEventQueue();
    expect(p.currentItem?.id, '8');
    expect(p.isPlaying, isTrue);
    expect(f.wire.requests.single.path, '/playback/urls');
    final cue = p.snapshot.currentCueId;
    final session = p.snapshot.sessionId;
    f.advance(60001);
    await pumpEventQueue(times: 50);
    final radio =
        f.wire.requests.where((o) => o.path == '/radio/recommendations');
    expect(radio, hasLength(1));
    expect(radio.single.data, {
      'context': 'library',
      'variation': isA<int>(),
      'sources': 'catalog',
      'mode': 'playlist',
      'seedTrackIds': [7],
      'limit': 5
    });
    expect(p.currentItem?.id, 'catalog:$nextId');
    expect(p.isPlaying, isTrue);
    expect(p.playbackContext?.label, 'Discovery radio');
    expect(f.plays.last.scheme, 'soundq-catalog');
    expect(f.streamed, [nextCopy, lastCopy]);
    final first = catalogAudioForItem(p.currentItem)!;
    expect((await store.load()).tracks.map((row) => row['id'].toString()),
        ['7', '8']);
    f.advance(2401);
    await pumpEventQueue();
    expect(p.currentItem?.id, 'catalog:$lastId');
    expect(first.available, isFalse);
    expect(f.streamed, [nextCopy, lastCopy, albumId]);
    await p.skipToNext();
    await pumpEventQueue();
    expect(p.currentItem?.id, 'catalog:$artistId');
    expect(radio.last.data, {
      'context': 'library',
      'variation': isA<int>(),
      'sources': 'catalog',
      'mode': 'playlist',
      'seedTrackIds': [7],
      'limit': 5,
      'excludeMbids': [nextId, lastId, artistId],
    });
    final last = catalogAudioForItem(p.currentItem)!;
    await p.leaveCatalog();
    f.advance(1);
    await pumpEventQueue();
    expect(last.available, isFalse);
    expect(p.playbackContext, context);
    expect(p.snapshot.sessionId, session);
    expect(p.queue.map((e) => e.id), ['7', '8']);
    expect(p.currentIndex, 1);
    expect(p.snapshot.currentCueId, cue);
    expect(p.position, const Duration(seconds: 60));
    expect(p.isPlaying, isFalse);
    expect(f.clock.isPlaying, isFalse);
    expect(f.wire.requests.map((o) => '${o.method} ${o.path}'), [
      'POST /playback/urls',
      'POST /radio/recommendations',
      'GET /catalog/recordings/$nextId/stream',
      'GET /catalog/recordings/$nextId/sources',
      'GET /catalog/recordings/$lastId/stream',
      'GET /catalog/recordings/$lastId/sources',
      'GET /catalog/recordings/$artistId/stream',
      'GET /catalog/recordings/$artistId/sources',
      'POST /radio/recommendations',
    ]);
  });

  for (final manual in [false, true]) {
    test(
        'pause at ${manual ? 'manual' : 'automatic'} radio EOF wins before delivery',
        () async {
      final f = CatalogPlaybackFixture();
      final p = _optIn(f);
      await p.playTrack(local(7));
      if (manual) {
        expect(await f.start(), isTrue);
      } else {
        f.advance(60001);
      }
      await pumpEventQueue(times: 50);
      expect(p.currentItem?.id, 'catalog:$nextId');
      expect(f.streamed, [nextCopy, lastCopy]);
      expect(f.plays.last.scheme, 'soundq-catalog');
      final starts = f.plays.length;
      f.advance(2401);
      await p.pause();
      await pumpEventQueue();
      expect(
          f.wire.requests
              .where((o) => o.path.endsWith('/sources'))
              .map((o) => o.path),
          manual ? isEmpty : ['/catalog/recordings/$nextId/sources']);
      expect(f.plays, hasLength(starts));
      expect(p.currentItem?.id, 'catalog:$nextId');
      expect(p.isPlaying, isFalse);
      expect(p.snapshot.continuationDisposition,
          isNot(ContinuationDisposition.waiting));
    });
  }

  for (final atDecoder in [false, true]) {
    for (final action in _Override.values) {
      test(
          '${action.name} wins while the automatic ${atDecoder ? 'Load' : 'recommendation'} is held',
          () async {
        final entered = Completer<void>(), release = Completer<void>();
        Future<void> hold() async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        }

        final f = CatalogPlaybackFixture(override: (o) async {
          if (!atDecoder && o.path == '/radio/recommendations') await hold();
          return null;
        });
        if (atDecoder) f.loadGate = hold;
        final p = _optIn(f);
        final published = <String?>[];
        final sub =
            p.currentMediaItemStream.listen((item) => published.add(item?.id));
        addTearDown(sub.cancel);
        await p.playQueue([local(7), local(8), local(9)], startIndex: 2);
        final cue = p.snapshot.currentCueId;
        f.advance(60001);
        Future<void>? pending;
        try {
          await entered.future.timeout(const Duration(seconds: 2));
          expect(p.snapshot.continuationDisposition,
              ContinuationDisposition.waiting);
          expect(p.currentItem?.id, '9');
          expect(p.isPlaying, isFalse);
          expect(f.streamed, atDecoder ? [nextCopy] : isEmpty);
          switch (action) {
            case _Override.pause:
              pending = p.pause();
            case _Override.stop:
              pending = p.stop();
            case _Override.skip:
              pending = p.skipToNext();
            case _Override.seek:
              pending = p.seek(const Duration(seconds: 11));
            case _Override.replace:
              pending = p.playTrack(local(10));
            case _Override.add:
              pending = p.enqueue(local(11));
            case _Override.next:
              pending = p.playNext(local(11));
            case _Override.reorder:
              pending = p.reorderPlaybackQueue(0, 1);
            case _Override.remove:
              pending = p.removeFromQueue(0);
            case _Override.mode:
              p.setEndOfQueueMode(EndOfQueueMode.off);
              p.setEndOfQueueMode(EndOfQueueMode.discoveryRadio);
            case _Override.context:
              p.setDiscoveryRadioSource(null);
              p.setDiscoveryRadioSource(f.catalog);
            case _Override.account:
              f.wire.storage.beginAuthIntent();
              pending = p.retireAccount();
            case _Override.exit:
              pending = p.leaveCatalog();
          }
        } finally {
          release.complete();
          await pending;
        }
        await pumpEventQueue();
        f.advance(1);
        await pumpEventQueue();
        expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), isEmpty);
        expect(
            published
                .whereType<String>()
                .where((id) => id.startsWith('catalog:')),
            isEmpty);
        expect(
            p.queue.map((item) => item.id),
            switch (action) {
              _Override.replace => ['10'],
              _Override.add || _Override.next => ['7', '8', '9', '11'],
              _Override.reorder => ['8', '7', '9'],
              _Override.remove => ['8', '9'],
              _Override.account => <String>[],
              _ => ['7', '8', '9'],
            });
        if (action != _Override.replace && action != _Override.account) {
          expect(p.snapshot.currentCueId, cue);
        }
        expect(p.isPlaying, action == _Override.replace);
        expect(p.snapshot.continuationDisposition,
            isNot(ContinuationDisposition.waiting));
        expect(f.wire.requests.map((o) => o.path), [
          '/radio/recommendations',
          if (atDecoder) ...[
            '/catalog/recordings/$nextId/stream',
            '/catalog/recordings/$nextId/sources'
          ]
        ]);
        if (action == _Override.pause) {
          expect(p.position, p.duration);
          await _expectReplay(f, 9);
          expect(f.streamed, atDecoder ? [nextCopy] : isEmpty);
        }
      });
    }
  }

  test('manual audition wins before a blocked full stream returns', () async {
    final entered = Completer<void>(), release = Completer<void>();
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path.endsWith('$nextId/stream')) {
        entered.complete();
        await release.future;
      }
      return null;
    });
    final p = _optIn(f);
    final selected = await f.seed();
    await p.playTrack(local(7));
    f.advance(60001);
    try {
      await entered.future.timeout(const Duration(seconds: 2));
      expect(await p.playCatalogSong(selected, current: () => true), isTrue);
      expect(p.currentItem?.id, 'catalog:$songId');
    } finally {
      release.complete();
    }
    await pumpEventQueue();
    expect(f.streamed, [nextCopy, copyId]);
    expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), hasLength(1));
    expect(p.currentItem?.id, 'catalog:$songId');
    await p.leaveCatalog();
    expect(p.currentItem?.id, '7');
    expect(p.isPlaying, isFalse);
  });

  for (final response in [
    'empty',
    'unavailable',
    'already owned',
    'excerpt',
    'rejected',
    'decoder'
  ]) {
    test('$response cannot start playback or fall back after an earned end',
        () async {
      final f = CatalogPlaybackFixture(override: (o) {
        if (o.path == '/radio/recommendations') {
          return switch (response) {
            'empty' => radioPage([]),
            'unavailable' => jsonReply({}, 503),
            'already owned' => radioPage([song(trackId: 7)]),
            _ => null,
          };
        }
        if (o.path.endsWith('/stream') && response != 'decoder') {
          if (response == 'rejected') return jsonReply({}, 409);
          final id = o.uri.pathSegments[o.uri.pathSegments.length - 2];
          final copy = o.queryParameters['sourceId'] as String;
          return fullSong(id: id, source: copy)
            ..headers['x-soundq-preview-length'] = ['excerpt'];
        }
        return null;
      });
      final p = _optIn(f);
      if (response == 'decoder') {
        f.loadGate = () async => throw StateError('Load refused');
      }
      await p.playTrack(local(7));
      final cue = p.snapshot.currentCueId;
      f.advance(60001);
      await pumpEventQueue(times: 50);
      f.advance(1);
      await pumpEventQueue(times: 50);
      expect(p.snapshot.currentCueId, cue);
      expect(p.position, const Duration(seconds: 60));
      expect(p.currentItem?.id, '7');
      expect(p.snapshot.continuationDisposition,
          ContinuationDisposition.completed);
      expect(p.playbackError, isNull);
      expect(p.isPlaying, isFalse);
      expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), isEmpty);
      expect(f.wire.requests.map((o) => o.path), [
        '/radio/recommendations',
        if (response == 'excerpt' ||
            response == 'rejected' ||
            response == 'decoder') ...[
          for (final id in [nextId, lastId, artistId]) ...[
            '/catalog/recordings/$id/stream',
            if (response == 'decoder') '/catalog/recordings/$id/sources'
          ],
          '/radio/recommendations',
        ]
      ]);
      if (f.wire.requests.length > 1) {
        expect(f.wire.requests.last.data['excludeMbids'],
            [nextId, lastId, artistId]);
      }
    });
  }

  for (final action in [
    'pause',
    'stop',
    'next',
    'manual',
    'mode',
    'context',
    'enqueue'
  ]) {
    test('$action between clock EOF and event delivery supersedes Discovery',
        () async {
      final f = CatalogPlaybackFixture();
      final p = _optIn(f);
      await p.playTrack(local(7));
      f.advance(60001);
      switch (action) {
        case 'pause':
          await p.pause();
        case 'stop':
          await p.stop();
        case 'next':
          await p.skipToNext();
        case 'manual':
          await p.playTrack(local(10));
        case 'enqueue':
          await p.enqueue(local(11));
        case 'mode':
          p.setEndOfQueueMode(EndOfQueueMode.off);
          p.setEndOfQueueMode(EndOfQueueMode.discoveryRadio);
        case 'context':
          p.setDiscoveryRadioSource(null);
          p.setDiscoveryRadioSource(f.catalog);
      }
      await pumpEventQueue();
      expect(f.wire.requests, isEmpty);
      expect(p.currentItem?.id, action == 'manual' ? '10' : '7');
      expect(p.isPlaying, action == 'manual');
    });
  }

  for (final condition in [
    'skip',
    'seek',
    'repeat one',
    'repeat all',
    'no account',
    'changed account',
    'expired session',
    'offline',
    'saved mix'
  ]) {
    test('$condition cannot enter Discovery radio', () async {
      final f = CatalogPlaybackFixture();

      final p = _optIn(f, owner: condition == 'no account' ? null : 'A');
      await p.playTrack(local(7));
      switch (condition) {
        case 'skip':
          await p.skipToNext();
        case 'seek':
          await p.seek(p.duration);
        case 'repeat one':
          await p.setLoopMode(LoopMode.one);
        case 'repeat all':
          await p.setLoopMode(LoopMode.all);
        case 'changed account':
          f.accountId = 'B';
        case 'expired session':
          f.wire.storage.beginAuthIntent();
        case 'offline':
          p.setDiscoveryRadioSource(null);
        case 'saved mix':
          await p.pause();
          final ordinary =
              MixSession.fromQueue(sessionId: 'mix', queue: p.queue);
          final mix = MixSession(
              sessionId: 'mix',
              clips: ordinary.clips,
              nextClipOrdinal: 1,
              continuationAllowed: false);
          expect(await p.installResolvedQueueForTesting(p.queue, mix), isTrue);
          await p.play();
      }
      await pumpEventQueue();
      expect(p.isPlaying, isTrue);
      f.advance(condition == 'skip' || condition == 'seek' ? 1 : 60001);
      await pumpEventQueue();
      expect(f.wire.requests, isEmpty);
      expect(p.currentItem?.id, '7');
      expect(
          p.isPlaying, condition == 'skip' || condition.startsWith('repeat'));
    });
  }

  test('a failed held audition yields only its still-earned Library end',
      () async {
    final entered = Completer<void>(), release = Completer<void>();
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path.endsWith('$songId/stream')) {
        entered.complete();
        await release.future;
        return jsonReply({}, 404);
      }
      return null;
    });
    final p = _optIn(f);
    await p.playTrack(local(7));
    final pending = p.playCatalogSong(await f.seed(), current: () => true);
    final requests =
        f.wire.requests.where((o) => o.path == '/radio/recommendations');
    try {
      await entered.future.timeout(const Duration(seconds: 2));
      f.advance(60001);
      await pumpEventQueue();
      expect(requests, isEmpty);
      expect(p.snapshot.continuationDisposition,
          ContinuationDisposition.completed);
    } finally {
      release.complete();
      expect(await pending, isFalse);
    }
    await pumpEventQueue(times: 50);
    expect(requests.single.data['seedTrackIds'], [7]);
    expect(f.streamed, [copyId, nextCopy, lastCopy]);
    expect(p.currentItem?.id, 'catalog:$nextId');
    expect(p.isPlaying, isTrue);
  });

  for (final action in ['enqueue', 'bulk', 'next', 'Jam']) {
    test('$action submitted at EOF owns the queue even before signing returns',
        () async {
      final held = Completer<void>(), release = Completer<void>();
      final f = CatalogPlaybackFixture(
          remote: true,
          override: (o) async {
            if (o.path == '/playback/urls' && o.data['trackIds'].contains(11)) {
              held.complete();
              await release.future;
            }
            return null;
          });
      final p = _optIn(f);
      await p.playTrack(local(7));
      if (action != 'next') f.advance(60001);
      final pending = switch (action) {
        'enqueue' => p.enqueue(local(11)),
        'next' => p.playNext(local(11)),
        'bulk' => p.enqueueAll([local(11)]),
        _ => p.admitJamRequest(
            jamId: 'session',
            requestId: 'entry',
            track: local(11),
            expectedSessionId: p.snapshot.sessionId,
            stillCurrent: () => true),
      };
      try {
        await held.future.timeout(const Duration(seconds: 2));
        if (action == 'next') f.advance(60001);
        await pumpEventQueue();
        expect(f.wire.requests.map((o) => o.path),
            ['/playback/urls', '/playback/urls']);
      } finally {
        release.complete();
        await pending;
      }
      expect(p.queue.map((item) => item.id), ['7', '11']);
      expect(p.isPlaying, isFalse);
    });
  }

  test(
      'explicit play after leaving an ended queue replays its last occurrence, not the station',
      () async {
    final f = CatalogPlaybackFixture();
    final p = _optIn(f);
    await p.playQueue([local(7), local(8)], startIndex: 1);
    f.advance(60001);
    await pumpEventQueue(times: 50);
    expect(p.currentItem?.id, 'catalog:$nextId');
    await p.leaveCatalog();
    expect(p.currentItem?.id, '8');
    expect(p.position, p.duration);
    await _expectReplay(f, 8);
    expect(f.streamed, [nextCopy, lastCopy]);
  });

  for (final seek in [
    'none',
    'before',
    'after',
    'endpoint before',
    'endpoint after'
  ]) {
    test(
        'manual radio from a completed Queue preserves replay unless repositioned: $seek',
        () async {
      final f = CatalogPlaybackFixture();
      final p = _optIn(f)..setEndOfQueueMode(EndOfQueueMode.off);
      await p.playQueue([local(7), local(8)], startIndex: 1);
      final cue = p.snapshot.currentCueId;
      f.advance(60001);
      await pumpEventQueue();
      expect(p.currentItem?.id, '8');
      expect(p.position, p.duration);
      expect(p.isPlaying, isFalse);
      expect(f.wire.requests, isEmpty);
      final endpoint = seek.startsWith('endpoint');
      final target = endpoint ? p.duration : const Duration(seconds: 11);
      if (seek.endsWith('before')) await p.seek(target);
      expect(
          await p.startLibraryDiscoveryRadio(f.catalog, [8],
              current: () => true),
          isTrue);
      await pumpEventQueue(times: 50);
      expect(p.currentItem?.id, 'catalog:$nextId');
      expect(f.streamed, [nextCopy, lastCopy]);
      await p.leaveCatalog();
      expect(p.currentItem?.id, '8');
      expect(p.snapshot.currentCueId, cue);
      expect(p.position, seek.endsWith('before') ? target : p.duration);
      expect(p.isPlaying, isFalse);
      if (seek.endsWith('after')) await p.seek(target);
      if (endpoint) {
        final before = f.plays.length;
        await p.play();
        f.advance(1000);
        await pumpEventQueue();
        expect(f.plays, hasLength(before));
        expect(p.position, p.duration);
        expect(p.isPlaying, isFalse);
      } else {
        await _expectReplay(f, 8, offsetMs: seek == 'none' ? 0 : 11000);
      }
      expect(f.wire.requests.map((o) => o.path), [
        '/radio/recommendations',
        '/catalog/recordings/$nextId/stream',
        '/catalog/recordings/$lastId/stream',
      ]);
    });
  }

  test(
      'opting out on Catalog publication vetoes Play and returns the paused queue',
      () async {
    final f = CatalogPlaybackFixture();
    final p = _optIn(f);
    await p.playTrack(local(7));
    final sub = p.currentMediaItemStream.listen((item) {
      if (item?.id == 'catalog:$nextId') {
        p.setEndOfQueueMode(EndOfQueueMode.off);
      }
    });
    addTearDown(sub.cancel);
    f.advance(60001);
    await pumpEventQueue(times: 50);
    expect(p.endOfQueueMode, EndOfQueueMode.off);
    expect(f.streamed, [nextCopy]);
    expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), isEmpty);
    expect(p.currentItem?.id, '7');
    expect(p.isPlaying, isFalse);
  });

  for (final rejected in [true, false]) {
    test('${rejected ? 'rejected' : 'started'} final Library voice at EOF',
        () async {
      final f = CatalogPlaybackFixture();
      final p = _optIn(f);
      final uri = Uri.file('/fixture/8.mp3');
      if (rejected) f.rejectPlay = uri;
      final statuses = <Map<String, VoiceEventKind>>[];
      final sub = f.engine.pool.voiceStatusStream.listen(statuses.add);
      addTearDown(sub.cancel);
      await p.playQueue([local(7), local(8)], startIndex: 1);
      await pumpEventQueue();
      final cue = p.snapshot.currentCueId!;
      expect(f.plays, [uri]);
      expect(statuses.last[cue],
          rejected ? VoiceEventKind.error : VoiceEventKind.ready);
      expect(f.engine.hasStartedCue(cue), !rejected);
      expect(f.clock.isBufferingHeld, isFalse);
      f.advance(60001);
      expect(f.clock.positionMs, 120000);
      await pumpEventQueue();
      final radio =
          f.wire.requests.where((o) => o.path == '/radio/recommendations');
      if (rejected) {
        expect(radio, isEmpty);
        expect(f.streamed, isEmpty);
        expect(f.plays, [uri]);
        expect(p.currentItem?.id, '8');
        expect(p.isPlaying, isFalse);
      } else {
        expect(radio.single.data['seedTrackIds'], [8]);
        expect(p.currentItem?.id, 'catalog:$nextId');
        expect(f.plays.last.scheme, 'soundq-catalog');
      }
    });
  }

  test('a coarse tick over an unplayed tail cannot nominate that song',
      () async {
    final f = CatalogPlaybackFixture();
    final p = _optIn(f);
    await p.playQueue([local(7), local(8)]);
    f.advance(120001);
    await pumpEventQueue();
    expect(f.plays.where((u) => u.path.endsWith('/8.mp3')), isEmpty);
    expect(p.currentItem?.id, '8');
    expect(f.wire.requests, isEmpty);
    expect(p.isPlaying, isFalse);
  });

  test('a new auth lifetime cannot adopt a held Load before app retirement',
      () async {
    final entered = Completer<void>(), release = Completer<void>();
    final f = CatalogPlaybackFixture();
    f.loadGate = () async {
      entered.complete();
      await release.future;
    };
    final p = _optIn(f);
    await p.playTrack(local(7));
    f.advance(60001);
    try {
      await entered.future.timeout(const Duration(seconds: 2));
      f.wire.storage.beginAuthIntent();
    } finally {
      release.complete();
    }
    await pumpEventQueue();
    expect(f.streamed, [nextCopy]);
    expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), isEmpty);
    expect(p.currentItem?.id, '7');
    expect(p.isPlaying, isFalse);
  });

  for (final manual in [true, false]) {
    test(
        'mode change during a held handoff respects ${manual ? 'manual' : 'automatic'} radio',
        () async {
      final entered = Completer<void>(), release = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path.endsWith('$lastId/sources')) {
          entered.complete();
          await release.future;
        }
        return null;
      });
      final p = _optIn(f);
      await p.playTrack(local(7));
      if (manual) {
        expect(await f.start(), isTrue);
      } else {
        f.advance(60001);
      }
      await pumpEventQueue(times: 50);
      expect(f.streamed, [nextCopy, lastCopy]);
      expect(p.currentItem?.id, 'catalog:$nextId');
      f.advance(2401);
      try {
        await entered.future.timeout(const Duration(seconds: 2));
        p.setEndOfQueueMode(EndOfQueueMode.off);
        p.setDiscoveryRadioSource(null);
        p.setEndOfQueueMode(EndOfQueueMode.discoveryRadio);
        p.setDiscoveryRadioSource(f.catalog);
      } finally {
        release.complete();
      }
      await pumpEventQueue();
      expect(p.currentItem?.id, manual ? 'catalog:$lastId' : '7');
      expect(p.isPlaying, manual);
      expect(f.plays.where((u) => u.scheme == 'soundq-catalog'),
          hasLength(manual ? 2 : 1));
    });
  }

  test('disabling Discovery during successor Load survives a superseding seek',
      () async {
    final f = CatalogPlaybackFixture();
    final p = _optIn(f);
    await p.playTrack(local(7));
    f.advance(60001);
    await pumpEventQueue(times: 50);
    final first = catalogAudioForItem(p.currentItem)!;
    final entered = Completer<void>(), release = Completer<void>();
    f.loadGate = () async {
      f.loadGate = null;
      entered.complete();
      await release.future;
    };
    f.advance(2401);
    late Future<void> seek;
    try {
      await entered.future.timeout(const Duration(seconds: 2));
      expect(f.wire.requests.last.path, '/catalog/recordings/$lastId/sources');
      p.setEndOfQueueMode(EndOfQueueMode.off);
      seek = p.seek(const Duration(milliseconds: 500));
    } finally {
      release.complete();
    }
    await seek;
    expect(p.currentItem?.id, 'catalog:$nextId');
    expect(first.available, isTrue);
    await p.play();
    expect(p.isPlaying, isTrue);
    f.advance(2401);
    await pumpEventQueue();
    expect(f.streamed, [nextCopy, lastCopy]);
    expect(p.currentItem?.id, '7');
    expect(first.available, isFalse);
    expect(p.isPlaying, isFalse);
  });

  for (final target in ['catalog', 'Library']) {
    for (final action in ['Play', 'Pause', 'Stop']) {
      test('$action after a $target tap during a rejected copy return',
          () async {
        final gate = _HeldRejection(target: 'unsaved');
        final f = gate.fixture;
        final p = _optIn(f);
        await p.playTrack(local(7));
        final cue = p.snapshot.currentCueId;
        final first = await f.seed();
        final latest =
            (await f.catalog.radio(seed: first, current: () => true)).last;
        expect(await f.start(), isTrue);
        final reply = gate.rejectPlaying();
        final entered = Completer<void>(), release = Completer<void>();
        f.loadGate = () async {
          f.loadGate = null;
          entered.complete();
          await release.future;
        };
        final starts = f.plays.length;
        late Future<bool> older;
        Future<bool>? chosen;
        Future<void>? library, cancel;
        try {
          await gate.rejecting.future.timeout(const Duration(seconds: 2));
          // Keep the return behind a decoder Load already in progress.
          f.advance(2401);
          await entered.future.timeout(const Duration(seconds: 2));
          older = p.playCatalogSong(first, current: () => true);
          await gate.opening.future.timeout(const Duration(seconds: 2));
          gate.rejected.complete();
          await reply;
          if (target == 'catalog') {
            chosen = p.playCatalogSong(latest, current: () => true);
          } else {
            library = p.playTrack(local(11));
          }
          await pumpEventQueue();
          if (action == 'Pause') cancel = p.pause();
          if (action == 'Stop') cancel = p.stop();
        } finally {
          if (!gate.rejected.isCompleted) gate.rejected.complete();
          gate.release.complete();
          release.complete();
        }
        final firstPlayed = await older;
        await library;
        await cancel;
        final lastPlayed = await chosen;
        await pumpEventQueue();
        expect(firstPlayed, isFalse);
        expect(p.isResolvingSignedUrl, isFalse);
        if (target == 'catalog') expect(lastPlayed, action == 'Play');
        if (action != 'Play') {
          expect(f.plays.skip(starts), isEmpty);
        } else if (target == 'Library') {
          expect(f.plays.skip(starts), [Uri.file('/fixture/11.mp3')]);
          expect(p.currentItem?.id, '11');
          expect(p.isPlaying, isTrue);
          return;
        } else {
          expect(f.plays.skip(starts).single.scheme, 'soundq-catalog');
          expect(p.currentItem?.id, 'catalog:${latest.mbid}');
          expect(p.isPlaying, isTrue);
          await p.leaveCatalog();
        }
        expect(p.snapshot.currentCueId, cue);
        expect(p.isPlaying, isFalse);
        await _expectReplay(f, 7, toggle: true);
      });
    }
  }

  for (final action in ['catalog', 'playlist', 'row removed', 'sign out']) {
    test('$action after two rapid taps during an ordinary radio exit',
        () async {
      final f = CatalogPlaybackFixture();
      final p = _optIn(f);
      await p.playTrack(local(7));
      final cue = p.snapshot.currentCueId;
      expect(await f.start(), isTrue);
      final seed = await f.seed();
      final starts = f.plays.length;
      final exit = p.leaveCatalog();
      var visible = true;
      final first = p.playTrack(local(11));
      final chosen = p.playCatalogSong(seed, current: () => visible);
      if (action == 'row removed') visible = false;
      if (action == 'playlist') await p.playQueue([local(12), local(13)]);
      if (action == 'sign out') await p.retireAccount();
      await Future.wait([exit, first]);
      expect(await chosen, action == 'catalog');
      await pumpEventQueue();
      expect(p.isResolvingSignedUrl, isFalse);
      expect(f.streamed.where((id) => id == copyId).length,
          action == 'catalog' ? 1 : 0);
      if (action == 'catalog') {
        expect(f.plays.skip(starts).single.scheme, 'soundq-catalog');
        expect(p.currentItem?.id, 'catalog:$songId');
        await p.leaveCatalog();
        expect(p.snapshot.currentCueId, cue);
      } else if (action == 'playlist') {
        expect(f.plays.skip(starts), [Uri.file('/fixture/12.mp3')]);
        expect(p.queue.map((item) => item.id), ['12', '13']);
      } else {
        expect(f.plays.skip(starts), isEmpty);
        expect(p.isPlaying, isFalse);
        expect(p.currentItem?.id, action == 'sign out' ? null : '7');
      }
    });
  }

  for (final target in ['owned', 'unsaved', 'unavailable', 'cancelled']) {
    test('late Wrong version during a newer $target catalog selection',
        () async {
      final gate = _HeldRejection(target: target);
      final f = gate.fixture;
      final p = _optIn(f);
      await p.playTrack(local(7));
      final cue = p.snapshot.currentCueId;
      expect(await f.start(), isTrue);
      final reply = gate.rejectPlaying();
      late Future<bool> selected;
      final starts = f.plays.length;
      try {
        await gate.rejecting.future.timeout(const Duration(seconds: 2));
        selected = p.playCatalogSong(await f.seed(), current: () => true);
        await gate.opening.future.timeout(const Duration(seconds: 2));
        gate.rejected.complete();
        await reply;
        await pumpEventQueue();
        expect(p.isPlaying, isFalse);
        expect(p.snapshot.currentCueId, cue);
        expect(p.currentItem?.id, '7');
        if (target == 'cancelled') await p.pause();
      } finally {
        if (!gate.rejected.isCompleted) gate.rejected.complete();
        gate.release.complete();
      }
      final playable = gate.owned || target == 'unsaved';
      expect(await selected, playable);
      await pumpEventQueue();
      expect(p.isPlaying, playable);
      if (gate.owned) {
        expect(p.currentItem?.id, '11');
        expect(f.plays.skip(starts), [Uri.file('/fixture/11.mp3')]);
      } else {
        if (playable) {
          expect(p.currentItem?.id, 'catalog:$songId');
          expect(f.plays.skip(starts).single.scheme, 'soundq-catalog');
          await p.leaveCatalog();
        } else {
          expect(f.plays.skip(starts), isEmpty);
        }
        expect(p.snapshot.currentCueId, cue);
        expect(p.currentItem?.id, '7');
        expect(p.isPlaying, isFalse);
      }
    });
  }

  for (final action in [
    'one tap',
    'Pause',
    'Stop',
    'no tap',
    'later tap',
    'replace again'
  ]) {
    test('late Wrong version during radio successor Load: $action', () async {
      final gate = _HeldRejection();
      final f = gate.fixture;
      final entered = Completer<void>(), release = Completer<void>();
      final p = _optIn(f);
      await p.playTrack(local(7));
      final cue = p.snapshot.currentCueId;
      expect(await f.start(), isTrue);
      final reply = gate.rejectPlaying();
      final starts = f.plays.length;
      f.loadGate = () async {
        f.loadGate = null;
        entered.complete();
        await release.future;
      };
      Future<void>? selected, following;
      try {
        await gate.rejecting.future.timeout(const Duration(seconds: 2));
        f.advance(2401);
        await entered.future.timeout(const Duration(seconds: 2));
        if (action != 'no tap' && action != 'later tap') {
          selected = p.playTrack(local(11));
          await pumpEventQueue();
          expect(p.isResolvingSignedUrl, isTrue);
        }
        gate.rejected.complete();
        await reply;
        if (action == 'later tap') selected = p.playTrack(local(11));
        if (action == 'replace again') following = p.playTrack(local(12));
        if (action == 'Pause') following = p.pause();
        if (action == 'Stop') following = p.stop();
      } finally {
        if (!gate.rejected.isCompleted) gate.rejected.complete();
        release.complete();
      }
      await selected;
      await following;
      await pumpEventQueue();
      expect(p.isResolvingSignedUrl, isFalse);
      final winner = switch (action) {
        'replace again' => 12,
        'one tap' || 'later tap' => 11,
        _ => null,
      };
      if (winner != null) {
        expect(p.currentItem?.id, '$winner');
        expect(f.plays.skip(starts), [Uri.file('/fixture/$winner.mp3')]);
        expect(p.isPlaying, isTrue);
      } else {
        expect(f.plays.skip(starts), isEmpty);
        expect(p.snapshot.currentCueId, cue);
        expect(p.isPlaying, isFalse);
        await _expectReplay(f, 7, toggle: true);
      }
    });
  }

  for (final action in ['Pause', 'Stop', 'Leave radio']) {
    test('$action during a Library replacement held behind successor Load',
        () async {
      final f = CatalogPlaybackFixture();
      final p = _optIn(f);
      await p.playTrack(local(7));
      final cue = p.snapshot.currentCueId;
      f.advance(60001);
      await pumpEventQueue();
      final first = catalogAudioForItem(p.currentItem)!;
      final entered = Completer<void>(), release = Completer<void>();
      f.loadGate = () async {
        f.loadGate = null;
        entered.complete();
        await release.future;
      };
      f.advance(2401);
      late Future<void> replacement, cancel;
      try {
        await entered.future.timeout(const Duration(seconds: 2));
        expect(
            f.wire.requests.last.path, '/catalog/recordings/$lastId/sources');
        replacement = p.playTrack(local(11));
        await pumpEventQueue();
        expect(p.isResolvingSignedUrl, isTrue);
        cancel = switch (action) {
          'Pause' => p.pause(),
          'Stop' => p.stop(),
          _ => p.leaveCatalog(),
        };
      } finally {
        release.complete();
      }
      await Future.wait([replacement, cancel]);
      expect(p.isResolvingSignedUrl, isFalse);
      if (action == 'Pause') {
        expect(p.currentItem?.id, 'catalog:$nextId');
        expect(p.isPlaying, isFalse);
        expect(first.available, isTrue);
        expect(p.playbackContext?.label, 'Discovery radio');
        final starts = f.plays.length;
        await p.play();
        f.advance(500);
        await pumpEventQueue();
        expect(f.plays.skip(starts).single.scheme, 'soundq-catalog');
        expect(p.position, const Duration(milliseconds: 500));
        await p.leaveCatalog();
      }
      expect(first.available, isFalse);
      expect(p.snapshot.currentCueId, cue);
      expect(p.currentItem?.id, '7');
      expect(p.isPlaying, isFalse);
      await _expectReplay(f, 7, toggle: action != 'Pause');
    });
  }

  test('Play next keeps the EOF placement floor while Discovery is waiting',
      () async {
    final entered = Completer<void>(), release = Completer<void>();
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path == '/radio/recommendations') {
        entered.complete();
        await release.future;
      }
      return null;
    });
    final p = _optIn(f);
    await p.applyAudioDefaults(
        const AudioPlaybackDefaults(defaultCrossfadeMs: 3000));
    await p.playTrack(local(7));
    f.advance(60001);
    try {
      await entered.future.timeout(const Duration(seconds: 2));
      expect(
          p.snapshot.continuationDisposition, ContinuationDisposition.waiting);
      await p.playNext(local(11));
    } finally {
      release.complete();
    }
    await pumpEventQueue();
    expect(f.streamed, isEmpty);
    expect(p.queue.map((item) => item.id), ['7', '11']);
    expect(p.timelineModel.clips.last.timelineStartMs, 60000);
    expect(p.isPlaying, isFalse);
  });

  test(
      'after automatic entry, losing eligibility drops prefetch without cutting off the current song',
      () async {
    final f = CatalogPlaybackFixture();
    final p = _optIn(f);
    await p.playTrack(local(7));
    f.advance(60001);
    await pumpEventQueue(times: 50);
    expect(f.streamed, [nextCopy, lastCopy]);
    p.setDiscoveryRadioSource(null);
    p.setDiscoveryRadioSource(f.catalog);
    await pumpEventQueue();
    expect(p.currentItem?.id, 'catalog:$nextId');
    expect(p.isPlaying, isTrue);
    f.advance(2401);
    await pumpEventQueue();
    expect(
        f.wire.requests
            .where((o) => o.path.endsWith('/sources'))
            .map((o) => o.path),
        ['/catalog/recordings/$nextId/sources']);
    expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), hasLength(1));
    expect(p.currentItem?.id, '7');
    expect(p.isPlaying, isFalse);
  });

  for (final action in ['advance', 'exhaust', 'pause', 'defaults', 'retire']) {
    test('reject the revalidated successor during decoder Load: $action',
        () async {
      final entered = Completer<void>(), release = Completer<void>();
      var rejected = false;
      final f = CatalogPlaybackFixture(override: (o) {
        if (o.path == '/catalog/search') {
          return page([song(id: lastId, source: lastCopy)]);
        }
        if (o.path == '/radio/recommendations' && action == 'exhaust') {
          if (o.data['excludeMbids'] != null) return radioPage([]);
          return radioPage([
            song(id: nextId, source: nextCopy),
            song(id: lastId, source: lastCopy),
          ]);
        }
        if (o.path.endsWith('$lastId/reject')) {
          rejected = true;
          return jsonReply(
              {'mbid': lastId, 'sourceId': lastCopy, 'rejected': true});
        }
        if (rejected && o.path.endsWith('$lastId/sources')) {
          return copies(song(id: lastId, source: null), []);
        }
        return null;
      });
      final p = _optIn(f);
      final source = (await f.catalog.sources(await f.seed())).sources.single;
      expect(source.id, lastCopy);
      await p.playTrack(local(7));
      f.advance(60001);
      await pumpEventQueue(times: 50);
      final first = catalogAudioForItem(p.currentItem)!;
      expect(first.song.mbid, nextId);
      expect(f.streamed, [nextCopy, lastCopy]);
      final starts = f.plays.length;
      final loads = f.loads.length;
      f.loadGate = () async {
        f.loadGate = null;
        entered.complete();
        await release.future;
      };
      f.advance(2401);
      Future<void>? command;
      late Uri trial;
      try {
        await entered.future.timeout(const Duration(seconds: 2));
        expect(
            f.wire.requests.last.path, '/catalog/recordings/$lastId/sources');
        trial = f.loads.skip(loads).single;
        expect(trial.scheme, 'soundq-catalog');
        expect(p.snapshot.continuationDisposition,
            ContinuationDisposition.waiting);
        final refreshed = await f.catalog.reject(source, current: () => true);
        expect(refreshed.sources, isEmpty);
        expect(
            f.wire.requests.singleWhere((o) => o.path.endsWith('/reject')).data,
            {'sourceId': lastCopy});
        expect(f.streamed, [nextCopy, lastCopy]);
        expect(first.available, isTrue);
        if (action == 'pause') command = p.pause();
        if (action == 'defaults') {
          command = p.applyAudioDefaults(
              const AudioPlaybackDefaults(defaultCrossfadeMs: 1000));
        }
        if (action == 'retire') {
          f.wire.storage.beginAuthIntent();
          command = p.accountRetirement;
        }
      } finally {
        release.complete();
        await command;
      }
      await pumpEventQueue();
      f.advance(1);
      await pumpEventQueue();
      expect(f.plays, isNot(contains(trial)));
      expect(p.snapshot.continuationDisposition,
          isNot(ContinuationDisposition.waiting));
      expect(
          p.currentItem?.id,
          switch (action) {
            'advance' => 'catalog:$artistId',
            'exhaust' => '7',
            'pause' || 'defaults' => 'catalog:$nextId',
            _ => null,
          });
      expect(first.available, action == 'pause' || action == 'defaults');
      expect(p.isPlaying, action == 'advance');
      expect(f.plays.skip(starts), [if (action == 'advance') f.loads.last]);
      expect(
          f.streamed, [nextCopy, lastCopy, if (action == 'advance') albumId]);
      expect(
          f.wire.requests.where((o) => o.method == 'POST').map((o) => o.path), [
        '/radio/recommendations',
        '/catalog/recordings/$lastId/reject',
        // Advance prefetches. Exhaustion confirms there is no other playable page.
        if (action == 'advance' || action == 'exhaust')
          '/radio/recommendations',
      ]);
      if (action == 'exhaust') {
        expect(f.wire.requests.last.data['excludeMbids'], [nextId, lastId]);
      }
    });
  }

  for (final selection in [
    'during radio',
    'after Exit',
    'before the manual song'
  ]) {
    test('shuffle carries only unplayed manual songs: $selection', () async {
      final f = CatalogPlaybackFixture();
      final p = _optIn(f);
      await p.playTrack(local(7));
      await p.enqueue(local(8));
      final upcoming = selection == 'before the manual song';
      if (upcoming) {
        await p.reorderPlaybackQueue(1, 0);
      } else {
        await p.skipToIndex(1);
      }
      await p.setShuffleEnabled(true);
      await pumpEventQueue();
      expect(
          p.queue.map((item) => item.id), upcoming ? ['8', '7'] : ['7', '8']);
      expect(p.snapshot.cues.map((cue) => cue.trackId),
          upcoming ? ['7', '8'] : ['8', '7']);
      if (upcoming) {
        expect(await f.start(), isTrue);
      } else {
        expect(f.plays.last, Uri.file('/fixture/8.mp3'));
        f.advance(60000);
        await pumpEventQueue();
        expect(f.plays.last, Uri.file('/fixture/7.mp3'));
        expect(p.currentItem?.id, '7');
        f.advance(60001);
      }
      await pumpEventQueue();
      expect(p.currentItem?.id, 'catalog:$nextId');
      expect(f.plays.last.scheme, 'soundq-catalog');
      if (selection == 'after Exit') await p.leaveCatalog();
      await p.playTrack(local(9));
      expect(p.queue.map((item) => item.id), ['9', if (upcoming) '8']);
      expect(f.plays.last, Uri.file('/fixture/9.mp3'));
    });
  }

  test('returning a completed Library row writes no extra listening history',
      () async {
    final f = CatalogPlaybackFixture(
        override: (o) => o.path == '/me/plays' ? jsonReply({}, 201) : null);
    final p = _optIn(f);
    final recorder = PlayRecorderService(p, ApiPlayEventSink(f.wire.api))
      ..start();
    addTearDown(recorder.dispose);
    await p.playTrack(local(7));
    f.advance(60001);
    await pumpEventQueue(times: 50);
    expect(p.currentItem?.id, 'catalog:$nextId');
    f.advance(2401);
    await pumpEventQueue();
    expect(p.currentItem?.id, 'catalog:$lastId');
    await p.leaveCatalog();
    await pumpEventQueue();
    expect(p.currentItem?.id, '7');
    expect(
        f.wire.requests.where((o) => o.path == '/me/plays').map((o) => o.data),
        [
          {'trackId': 7}
        ]);
  });
}
