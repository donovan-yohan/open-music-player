import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show LoopMode;
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/play_recorder_service.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

class _History implements PlayEventSink {
  final ids = <int>[];
  @override
  Future<void> recordPlay(
      {required int trackId, String? contextType, String? contextId}) async {
    ids.add(trackId);
  }
}

Future<void> waitFor(bool Function() ready) async {
  for (var i = 0; i < 100 && !ready(); i++) {
    await Future<void>.delayed(Duration.zero);
  }
  expect(ready(), isTrue);
}

enum _Incumbent { radio, single, library, libraryRadio }

enum _Outcome {
  unavailable,
  accepted,
  pause,
  exit,
  replacement,
  reselect,
  logout,
  changeMode
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
      'radio has one future copy, natural handoff, skip and paused return to the exact parked queue',
      () async {
    final store = QueuePersistenceStore(accountIdProvider: () async => 'A');
    final f = CatalogPlaybackFixture(store: store);
    addTearDown(f.dispose);
    final p = f.player;
    await p.restore();
    await p.playQueue([local(7), local(8)], startIndex: 1);
    await p.setLoopMode(LoopMode.one);
    await p.seek(const Duration(seconds: 11));
    final cue = p.snapshot.currentCueId;
    expect(await f.start(), isTrue);
    await waitFor(() => f.streamed.length == 2);
    expect(p.currentItem!.title, 'Pulse · Live');
    expect(p.queue, hasLength(1));
    expect(p.loopMode, LoopMode.off);
    expect(p.canSkipNext, isTrue);
    expect(p.duration.inMilliseconds, 2400);
    expect(f.streamed, [nextCopy, lastCopy]);
    expect(f.plays.last.scheme, 'soundq-catalog');
    final audio = catalogAudioForItem(p.currentItem)!;
    expect(p.currentItem!.extras!.toString(), isNot(contains(nextCopy)));
    final decoder = CatalogStreamSource(audio);
    final range = await decoder.request(96, 101);
    expect(await range.stream.single, [255, 251, 20, 0, 0]);
    expect(
        (await store.load()).tracks.map((e) => e['id'].toString()), ['7', '8']);
    f.advance(2401);
    await waitFor(() => f.streamed.length == 3);
    expect(f.streamed, [nextCopy, lastCopy, albumId]);
    expect(p.currentItem!.title, 'Relay · Live');
    expect(p.isPlaying, isTrue);
    expect(audio.available, isFalse);
    await expectLater(decoder.request(), throwsStateError);
    expect(
        f.wire.requests.where((o) => o.path.endsWith('/sources')).single.path,
        '/catalog/recordings/$lastId/sources');
    await p.skipToNext();
    expect(p.currentItem!.title, 'Echo · Live');
    expect(p.isPlaying, isTrue);
    expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), hasLength(3));
    final last = catalogAudioForItem(p.currentItem)!;
    await p.leaveCatalog();
    expect(last.available, isFalse);
    expect(p.queue.map((e) => e.id), ['7', '8']);
    expect(p.snapshot.currentCueId, cue);
    expect(p.position.inMilliseconds, 11000);
    expect(p.loopMode, LoopMode.one);
    expect(p.isPlaying, isFalse);
    expect(
        f.wire.requests
            .where((o) => o.method != 'GET')
            .every((o) => o.path == '/radio/recommendations'),
        isTrue);
    expect(f.wire.requests[1].data, {
      'context': 'song',
      'sources': 'catalog',
      'mode': 'playlist',
      'seedMbid': songId,
      'limit': 8
    });
  });
  test('deliberate endpoint positioning cannot consume a radio successor',
      () async {
    final f = CatalogPlaybackFixture();
    addTearDown(f.dispose);
    expect(await f.start(), isTrue);
    await waitFor(() => f.streamed.length == 2);
    await f.player.seek(f.player.duration);
    f.advance(1);
    await Future<void>.delayed(Duration.zero);
    await f.player.pause();
    expect(f.player.currentItem!.title, 'Pulse · Live');
    expect(f.wire.requests.where((o) => o.path.endsWith('/sources')), isEmpty);
  });
  test('a failed explicit audition does not interrupt the incumbent or save',
      () async {
    final f = CatalogPlaybackFixture(
        override: (o) =>
            o.path.endsWith('/stream') ? jsonReply({}, 404) : null);
    addTearDown(f.dispose);
    await f.player.playTrack(local(7));
    expect(await f.player.playCatalogSong(await f.seed(), current: () => true),
        isFalse);
    expect(f.player.currentItem!.id, '7');
    expect(f.clock.isPlaying, isTrue);
    expect(f.wire.requests.where((o) => o.method == 'POST'), isEmpty);
  });
  for (final mode in _Incumbent.values) {
    for (final outcome in _Outcome.values) {
      final library =
          mode == _Incumbent.library || mode == _Incumbent.libraryRadio;
      if (!library && outcome == _Outcome.changeMode) continue;
      test('${mode.name} ends during a held audition: ${outcome.name}',
          () async {
        final entered = Completer<void>(), release = Completer<void>();
        final f = CatalogPlaybackFixture(override: (o) async {
          if (o.path == '/catalog/search') {
            return page(
                [song(), song(id: nextId, source: nextCopy, title: 'Pulse')]);
          }
          if (o.path == '/catalog/recordings/$songId/stream') {
            entered.complete();
            await release.future;
            return outcome == _Outcome.accepted
                ? fullSong()
                : jsonReply({}, 404);
          }
          if (o.path == '/library') return libraryTrack(18);
          if (o.path == '/radio/recommendations' &&
              o.data['sources'] == 'library') {
            return jsonReply({
              'algorithmVersion': 'context-radio-v3',
              'recommendations': [
                {
                  'reason': 'same_artist',
                  'track': {'id': 18, 'title': 'Owned 18', 'durationMs': 60000}
                }
              ]
            });
          }
          return null;
        });
        if (mode == _Incumbent.libraryRadio) f.accountId = 'A';
        addTearDown(f.dispose);
        final p = f.player;
        if (mode == _Incumbent.libraryRadio) {
          p.setDiscoveryRadioSource(f.catalog);
        }
        final preferred = mode == _Incumbent.library
            ? EndOfQueueMode.shuffleLibrary
            : EndOfQueueMode.similarRadio;
        p.setEndOfQueueMode(preferred);
        final songs = (await f.catalog.browse(query: 'circuit')).results;
        await p.playTrack(local(7));
        final parked = p.snapshot.currentCueId;
        if (mode == _Incumbent.radio) {
          expect(await p.startDiscoveryRadio(songs.first, current: () => true),
              isTrue);
          await waitFor(() => f.streamed.length == 2);
        } else if (mode == _Incumbent.single) {
          expect(
              await p.playCatalogSong(songs.last, current: () => true), isTrue);
        }
        final incumbent = p.currentItem;
        final audio = catalogAudioForItem(incumbent);
        expect(audio?.available, library ? isNull : isTrue);
        final starts = f.plays.length;
        final loads = f.loads.length;
        final pending = p.playCatalogSong(songs.first, current: () => true);
        final handoffs = f.wire.requests.where((o) =>
            o.path.endsWith('/sources') ||
            (o.path == '/radio/recommendations' &&
                o.data['sources'] == 'library') ||
            o.path == '/library');
        try {
          await entered.future.timeout(const Duration(seconds: 2));
          expect(p.isPlaying, isTrue);
          f.advance(p.duration.inMilliseconds + 1);
          await pumpEventQueue();
          expect(p.snapshot.continuationDisposition,
              ContinuationDisposition.completed);
          expect(p.currentItem, same(incumbent));
          expect(p.isPlaying, isFalse);
          expect(handoffs, isEmpty);
          expect(f.plays, hasLength(starts));
          switch (outcome) {
            case _Outcome.pause:
              await p.pause();
            case _Outcome.exit:
              await p.leaveCatalog();
            case _Outcome.replacement:
              await p.playTrack(local(19));
            case _Outcome.reselect:
              expect(await p.playCatalogSong(songs.last, current: () => true),
                  isTrue);
            case _Outcome.changeMode:
              p.setEndOfQueueMode(EndOfQueueMode.off);
              p.setEndOfQueueMode(preferred);
            case _Outcome.logout:
              f.wire.storage.beginAuthIntent();
              await p.accountRetirement;
            case _Outcome.accepted:
              if (library) p.setEndOfQueueMode(EndOfQueueMode.off);
            case _Outcome.unavailable:
              break;
          }
        } finally {
          release.complete();
          expect(await pending, outcome == _Outcome.accepted);
        }
        await pumpEventQueue();
        f.advance(1);
        await pumpEventQueue();
        expect(f.streamed.where((s) => s == copyId), hasLength(1));
        if (outcome == _Outcome.unavailable && mode != _Incumbent.single) {
          final radio = mode == _Incumbent.radio;
          expect(p.currentItem?.id, radio ? 'catalog:$lastId' : '18');
          if (radio) {
            expect(handoffs.single.path, '/catalog/recordings/$lastId/sources');
            expect(f.streamed, [nextCopy, lastCopy, copyId, lastCopy, albumId]);
          } else {
            expect(
                handoffs.single.path,
                mode == _Incumbent.library
                    ? '/library'
                    : '/radio/recommendations');
            expect(p.queue.map((item) => item.id), ['7', '18']);
          }
          expect(f.plays, hasLength(starts + 1));
          expect(p.isPlaying, isTrue);
          expect(audio?.available, isNot(true));
        } else {
          expect(handoffs, isEmpty);
          final playing = outcome == _Outcome.replacement ||
              outcome == _Outcome.accepted ||
              outcome == _Outcome.reselect;
          expect(f.plays, hasLength(starts + (playing ? 1 : 0)));
          expect(p.isPlaying, playing);
          switch (outcome) {
            case _Outcome.unavailable:
            case _Outcome.exit:
              expect(p.currentItem?.id, '7');
              expect(p.snapshot.currentCueId, parked);
              expect(audio?.available, isNot(true));
              if (!library) {
                expect(f.loads.skip(loads), [Uri.file('/fixture/7.mp3')]);
              }
            case _Outcome.accepted:
              expect(p.currentItem?.id, 'catalog:$songId');
            case _Outcome.replacement:
              expect(p.currentItem?.id, '19');
            case _Outcome.reselect:
              expect(p.currentItem?.id, 'catalog:$nextId');
              expect(p.currentItem, isNot(same(incumbent)));
            case _Outcome.changeMode:
            case _Outcome.pause:
              expect(p.currentItem, same(incumbent));
            case _Outcome.logout:
              expect(audio?.available, isNot(true));
          }
        }
      });
    }
  }
  test(
      'skip refuses a revoked prefetched copy, then selects another without replay',
      () async {
    final f = CatalogPlaybackFixture(
        override: (o) => o.path.endsWith('$lastId/sources')
            ? copies(song(id: lastId, source: null), [])
            : null);
    addTearDown(f.dispose);
    expect(await f.start(), isTrue);
    await waitFor(() => f.streamed.length == 2);
    await f.player.skipToNext();
    expect(f.player.currentItem!.title, 'Echo · Live');
    expect(f.streamed, [nextCopy, lastCopy, albumId]);
    expect(f.plays, hasLength(2));
  });
  for (final action in ['manual', 'exit', 'pause', 'account']) {
    test('$action wins while a prefetched successor awaits exact revalidation',
        () async {
      final held = Completer<void>(), release = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path.endsWith('$lastId/sources')) {
          held.complete();
          await release.future;
        }
        return null;
      });
      addTearDown(f.dispose);
      final p = f.player;
      await p.playTrack(local(7));
      expect(await f.start(), isTrue);
      final prior = catalogAudioForItem(p.currentItem)!;
      final pending = p.skipToNext();
      try {
        await held.future.timeout(const Duration(seconds: 2));
        switch (action) {
          case 'manual':
            await p.playTrack(local(19));
          case 'exit':
            await p.leaveCatalog();
          case 'pause':
            await p.pause();
          case 'account':
            f.wire.storage.beginAuthIntent();
            await p.accountRetirement;
        }
      } finally {
        release.complete();
        await pending;
      }
      expect(prior.available, action == 'pause');
      expect(
          p.currentItem?.id,
          switch (action) {
            'manual' => '19',
            'exit' => '7',
            'pause' => 'catalog:$nextId',
            _ => null
          });
      expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), hasLength(1));
      expect(f.clock.isPlaying, action == 'manual');
    });
  }
  test(
      'retirement during decoder load never publishes or starts an unaccepted item',
      () async {
    final held = Completer<void>(), release = Completer<void>();
    final f = CatalogPlaybackFixture();
    addTearDown(f.dispose);
    final p = f.player;
    await p.playTrack(local(7));
    final published = <String?>[];
    final sub = p.currentMediaItemStream.listen((e) => published.add(e?.id));
    addTearDown(sub.cancel);
    f.loadGate = () async {
      held.complete();
      await release.future;
    };
    final start = f.start();
    await held.future.timeout(const Duration(seconds: 2));
    final pause = p.pause();
    release.complete();
    expect(await start, isFalse);
    await pause;
    expect(published, isNot(contains('catalog:$nextId')));
    expect(p.currentItem!.id, '7');
    expect(p.isPlaying, isFalse);
    expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), isEmpty);
  });
  test('leaving radio does not duplicate a parked track play event', () async {
    final f = CatalogPlaybackFixture();
    addTearDown(f.dispose);
    final history = _History();
    final service = PlayRecorderService(f.player, history)..start();
    addTearDown(service.dispose);
    await f.player.playTrack(local(21));
    await f.player.seek(const Duration(seconds: 38));
    await waitFor(() => history.ids.isNotEmpty);
    expect(await f.start(), isTrue);
    await f.player.skipToNext();
    await f.player.leaveCatalog();
    await pumpEventQueue();
    expect(history.ids, [21]);
  });
  test(
      'Exit and immediate Pause do not leave a retired catalog item in the queue',
      () async {
    final f = CatalogPlaybackFixture();
    addTearDown(f.dispose);
    await f.player.playTrack(local(17));
    expect(await f.start(), isTrue);
    await Future.wait([f.player.leaveCatalog(), f.player.pause()]);
    expect(f.player.currentItem?.id, '17');
    expect(f.player.isPlaying, isFalse);
  });
  test(
      'a source rejection retires active song and prefetch, not the other copy',
      () async {
    var rejected = false;
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path.endsWith('$nextId/reject')) {
        rejected = true;
        return jsonReply(
            {'mbid': nextId, 'sourceId': nextCopy, 'rejected': true});
      }
      if (o.path.endsWith('$nextId/sources')) {
        return copies(song(id: nextId, source: rejected ? copyId : nextCopy),
            [if (!rejected) authorized(nextCopy), authorized(copyId)]);
      }
      if (o.path.endsWith('$nextId/stream') &&
          o.queryParameters['sourceId'] == copyId) {
        return fullSong(id: nextId, source: copyId);
      }
      return null;
    });
    addTearDown(f.dispose);
    await f.player.playTrack(local(7));
    expect(await f.start(), isTrue);
    await waitFor(() => f.streamed.length == 2);
    final audio = catalogAudioForItem(f.player.currentItem)!;
    final sources = await f.catalog.sources(audio.song);
    final remaining =
        await f.catalog.reject(sources.sources.first, current: () => true);
    await waitFor(() => f.player.currentItem?.id == '7');
    expect(audio.available, isFalse);
    expect(f.player.isPlaying, isFalse);
    expect(
        await f.player.playCatalogSong(remaining.sources.single.selection!,
            current: () => true),
        isTrue);
    expect(f.streamed, [nextCopy, lastCopy, copyId]);
    expect(f.wire.requests.where((r) => r.path.endsWith('/save')), isEmpty);
  });
  test(
      'three refused copies end radio without replacing an incumbent or requesting an excerpt',
      () async {
    final f = CatalogPlaybackFixture(
        override: (o) =>
            o.path.endsWith('/stream') ? jsonReply({}, 409) : null);
    addTearDown(f.dispose);
    await f.player.playTrack(local(7));
    expect(await f.start(), isFalse);
    expect(f.player.currentItem!.id, '7');
    expect(f.player.isPlaying, isTrue);
    expect(f.streamed, hasLength(3));
    expect(
        f.wire.requests
            .any((o) => o.path.contains('preview') || o.path.contains('save')),
        isFalse);
  });
  test(
      'real exhaustion publishes waiting and Cancel retires that continuation before its source reply',
      () async {
    final entered = Completer<void>(), release = Completer<void>();
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path.endsWith('$lastId/sources')) {
        entered.complete();
        await release.future;
      }
      return null;
    });
    addTearDown(f.dispose);
    expect(await f.start(), isTrue);
    await waitFor(() => f.streamed.length == 2);
    f.advance(2401);
    try {
      await entered.future.timeout(const Duration(seconds: 2));
      expect(f.player.snapshot.continuationDisposition,
          ContinuationDisposition.waiting);
      await f.player.pause();
      expect(f.player.snapshot.continuationDisposition,
          ContinuationDisposition.none);
    } finally {
      release.complete();
      await pumpEventQueue();
    }
    expect(f.plays, hasLength(1));
    expect(f.player.isPlaying, isFalse);
    expect(f.player.currentItem!.id, 'catalog:$nextId');
    await f.player.leaveCatalog();
    expect(f.player.queue, isEmpty);
  });
  test('a rejected trial load never consumes or selects the incumbent Queue',
      () async {
    final f = CatalogPlaybackFixture();
    addTearDown(f.dispose);
    await f.player.playTrack(local(9));
    await f.player.seek(const Duration(seconds: 16));
    final original = f.player.snapshot.currentCueId;
    f.loadGate = () async => throw StateError('test decoder refused');
    expect(await f.player.playCatalogSong(await f.seed(), current: () => true),
        isFalse);
    expect(f.player.snapshot.currentCueId, original);
    expect(f.player.position.inMilliseconds, 16000);
    expect(f.player.currentItem!.id, '9');
    expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), isEmpty);
    await f.player.play();
    expect(f.player.isPlaying, isTrue);
  });
  test(
      'an uncertain rejection reconciles only the original local copy before resuming',
      () async {
    var sent = false;
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path.endsWith('/reject')) {
        sent = true;
        return jsonReply({}, 502);
      }
      if (sent && o.path.endsWith('/sources')) {
        return copies(
            song(id: nextId, source: lastCopy), [authorized(lastCopy)]);
      }
      return null;
    });
    addTearDown(f.dispose);
    await f.player.playTrack(local(7));
    expect(await f.start(), isTrue);
    final current = catalogAudioForItem(f.player.currentItem)!;
    final sources = await f.catalog.sources(current.song);
    final fresh =
        await f.catalog.reject(sources.sources.single, current: () => true);
    await waitFor(() => f.player.currentItem?.id == '7');
    expect(current.available, isFalse);
    expect(fresh.sources.single.id, lastCopy);
    expect(
        f.wire.requests.where((r) => r.path.endsWith('/reject')), hasLength(1));
  });
}
