import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' as riverpod;
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/recommendation_page.dart';
import 'package:open_music_player/core/audio/playback_context.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:open_music_player/core/providers/settings_provider.dart';
import 'package:open_music_player/core/services/library_service.dart';
import 'package:open_music_player/core/services/liked_tracks_state.dart';
import 'package:open_music_player/screens/queue_screen.dart';
import 'package:open_music_player/shared/models/playlist.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'catalog_journey_test.dart' show mount, tap, finish;
import 'context_radio_test.dart' show owned, stream, ranked;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final action in ['pause', 'off', 'toggle', 'leave']) {
    test('same loan edit and resume: $action', () async {
      final entered = Completer<void>(), release = Completer<void>();
      final f = CatalogPlaybackFixture(
          remote: true,
          override: (o) async {
            if (o.path == '/radio/recommendations') {
              return jsonReply(ranked([stream(), owned(11)]));
            }
            if (o.path == '/playback/urls' && o.data['trackIds'].single == 9) {
              entered.complete();
              await release.future;
            }
            return null;
          })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      f.advance(60001);
      await pumpEventQueue();
      f.advance(500);
      await pumpEventQueue();
      final current = p.currentItem;
      expect(current?.id, 'catalog:$songId');
      if (action == 'off') p.setEndOfQueueMode(EndOfQueueMode.off);
      if (action != 'toggle') {
        final edit = p.playNext(local(9));
        await entered.future.timeout(const Duration(seconds: 2));
        if (action == 'pause') await p.pause();
        if (action == 'leave') await p.leaveCatalog();
        release.complete();
        await edit;
        if (action == 'leave') {
          expect(p.queue.single.id, '7');
          expect(p.isPlaying, isFalse);
          return;
        }
        expect(p.radioLoan!.requests.single.item.id, '9');
      } else {
        await p.pause();
        p.setEndOfQueueMode(EndOfQueueMode.off);
        p.setDiscoveryRadioSource(null);
        p.setEndOfQueueMode(EndOfQueueMode.contextRadio);
        p.setDiscoveryRadioSource(f.catalog);
      }
      expect(p.currentItem, same(current));
      expect(p.isPlaying, action == 'off');
      if (!p.isPlaying) await p.play();
      f.advance(2401);
      await pumpEventQueue();
      if (action != 'toggle') {
        expect(p.currentItem?.id, '9');
        expect(p.isPlaying, isTrue);
        f.advance(60001);
        await pumpEventQueue();
      }
      expect(p.currentItem?.id, action == 'off' ? '9' : '11');
      expect(p.isPlaying, action != 'off');
    });
  }

  testWidgets('Queue Next keeps the stream when its only rank was hidden',
      (tester) async {
    var reads = 0;
    final f = CatalogPlaybackFixture(
        override: (o) => switch (o.path) {
              '/playlists/14' => jsonReply(playlistDetail(tracks: [7, 8])),
              '/radio/recommendations' =>
                jsonReply(ranked(++reads == 1 ? [stream(), owned(11)] : [])),
              _ => null,
            })
      ..accountId = 'A';
    final p = f.player
      ..setEndOfQueueMode(EndOfQueueMode.contextRadio)
      ..setDiscoveryRadioSource(f.catalog);
    await mount(tester, f, playlist: true);
    try {
      await tap(tester, find.text('Play').first);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          'app_settings', '{"endOfQueueMode":"contextRadio"}');
      final container = riverpod.ProviderContainer(
          overrides: [sharedPreferencesProvider.overrideWithValue(prefs)]);
      addTearDown(container.dispose);
      Navigator.of(tester.element(find.text('Recommended songs'))).push(
          MaterialPageRoute<void>(
              builder: (_) => riverpod.UncontrolledProviderScope(
                  container: container, child: const QueueScreen())));
      await settleCatalog(tester);
      for (final id in ['8', 'catalog:$songId']) {
        f.advance(60001);
        await settleCatalog(tester);
        expect(p.currentItem?.id, id);
      }
      final audio = catalogAudioForItem(p.currentItem)!;
      await tap(tester, find.byTooltip('Hide Owned 11'));
      expect(find.text('Owned 11'), findsNothing);
      await tap(tester, find.byTooltip('Next'));
      expect(reads, 2);
      expect(audio.available, isTrue);
      expect(p.currentItem?.id, 'catalog:$songId');
      expect(p.isPlaying, isTrue);
    } finally {
      await finish(tester, f);
    }
  });

  for (final stage in [
    'prepare',
    'sources',
    'eof',
    'load',
    'pause',
    'off',
    'next',
    'retire',
  ]) {
    test('manual edit during mixed stream Next: $stage', () async {
      const deadline = Duration(seconds: 2);
      final entered = Completer<void>(), release = Completer<void>();
      final loading = const {'load', 'pause', 'next', 'retire'}.contains(stage);
      final endpoint = stage == 'sources' ? 'sources' : 'stream';
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path == '/radio/recommendations') {
          return jsonReply(ranked([
            stream(),
            {
              'reason': 'new_release',
              'recording': song(id: nextId, source: nextCopy)
            },
            owned(11),
          ]));
        }
        if (!loading &&
            o.path.endsWith('$nextId/$endpoint') &&
            !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
        return null;
      })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      f.advance(60001);
      await pumpEventQueue();
      f.advance(500);
      await pumpEventQueue();
      final current = p.currentItem;
      expect(current?.id, 'catalog:$songId');
      final incumbent = f.plays.last;
      final before = f.plays.length;
      if (loading) {
        f.loadGate = () {
          if (!entered.isCompleted) entered.complete();
          return release.future;
        };
      }
      final skip = p.skipToNext();
      Future<void>? command;
      try {
        await entered.future.timeout(deadline);
        if (stage == 'eof') {
          f.advance(2401);
          await pumpEventQueue();
          expect(p.isPlaying, isFalse);
        }
        if (stage == 'prepare') {
          await p.playNext(local(9)).timeout(deadline);
        } else if (stage == 'load') {
          expect(await p.enqueueAll([local(9), local(9)]).timeout(deadline), 1);
        } else {
          final edit = p.enqueue(local(9));
          if (stage == 'off') p.setEndOfQueueMode(EndOfQueueMode.off);
          await edit.timeout(deadline);
        }
        if (stage != 'eof') {
          expect(p.radioLoan!.requests.map((row) => row.item.id), ['9']);
        }
        if (!loading) await skip.timeout(deadline);
        if (stage == 'pause') command = p.pause();
        if (stage == 'next') command = p.skipToNext();
        if (stage == 'retire') command = p.retireAccount();
      } finally {
        f.loadGate = null;
        release.complete();
      }
      await skip.timeout(deadline);
      await command?.timeout(deadline);
      await pumpEventQueue();
      if (stage == 'retire') {
        expect(p.currentItem, isNull);
        expect(p.isPlaying, isFalse);
        expect(f.plays.skip(before), isEmpty);
        expect(f.engine.activeVoiceCount, 0);
        return;
      }
      if (stage != 'eof' && stage != 'next') {
        expect(p.currentItem, same(current));
        expect(p.isPlaying, stage != 'pause');
        expect(p.position, const Duration(milliseconds: 500));
        expect(f.plays.skip(before), [if (stage == 'load') incumbent]);
        if (stage == 'pause') await p.play();
        f.advance(2401);
        await pumpEventQueue();
      }
      expect(p.currentItem?.id, '9');
      expect(p.isPlaying, isTrue);
      expect(f.engine.activeVoiceCount, 1);
      expect(f.plays.skip(before), [
        if (loading && stage != 'next') incumbent,
        Uri.file('/fixture/9.mp3'),
      ]);
      f.advance(60001);
      await pumpEventQueue();
      if (stage == 'off') {
        expect(p.currentItem?.id, '9');
        expect(p.isPlaying, isFalse);
        expect(f.streamed, [copyId, nextCopy]);
      } else {
        expect(p.currentItem?.id, 'catalog:$nextId');
        expect(p.isPlaying, isTrue);
        expect(f.streamed, [copyId, nextCopy, nextCopy]);
        expect(f.engine.activeVoiceCount, 1);
        expect(f.plays.length, before + (loading && stage != 'next' ? 3 : 2));
      }
    });
  }

  for (final audition in [false, true]) {
    test('preserve a pending selection: explicit audition=$audition', () async {
      const deadline = Duration(seconds: 2);
      final entered = Completer<void>(), release = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        final candidate = song(id: nextId, source: nextCopy);
        if (o.path == '/catalog/search') return page([candidate]);
        if (o.path == '/radio/recommendations') {
          return jsonReply(ranked([
            stream(),
            {'reason': 'new_release', 'recording': candidate},
          ]));
        }
        if (o.path.endsWith('$nextId/stream')) {
          entered.complete();
          await release.future;
        }
        return null;
      })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      f.advance(60001);
      await pumpEventQueue();
      expect(p.currentItem?.id, 'catalog:$songId');
      final pending = audition
          ? p.playCatalogSong(await f.seed(), current: () => true)
          : p.skipToNext();
      try {
        await entered.future.timeout(deadline);
        // An explicit selection owns playback. A fully deduplicated batch
        // must also leave an automatic selection alone.
        final added =
            await p.enqueueAll([local(audition ? 9 : 7)]).timeout(deadline);
        expect(added, 0);
      } finally {
        release.complete();
      }
      await pending.timeout(deadline);
      expect(p.currentItem?.id, 'catalog:$nextId');
      expect(p.isPlaying, isTrue);
      expect(p.isQueueRadioLoan, !audition);
      expect(f.streamed, [copyId, nextCopy]);
      await p.leaveCatalog();
      expect(p.queue.single.id, '7');
    });
  }

  for (final action in [
    'next',
    'bulk',
    'pause',
    'off',
    'retire',
    'signed',
    'leave',
    'owner',
    'unavailable',
    'eof'
  ]) {
    test('manual request during owned Load: $action', () async {
      const deadline = Duration(seconds: 2);
      final entered = Completer<void>(), release = Completer<void>();
      final signing = Completer<void>(), signed = Completer<void>();
      final f = CatalogPlaybackFixture(
          remote: true,
          override: (o) async {
            if (o.path == '/radio/recommendations') {
              return jsonReply(ranked([stream(), owned(11)]));
            }
            if (o.path == '/playback/urls' && o.data['trackIds'].contains(9)) {
              if (!signing.isCompleted) signing.complete();
              if (action == 'leave') await signed.future;
              if (action == 'unavailable') {
                return jsonReply({
                  'urls': [],
                  'unavailable': [
                    {'trackId': 9, 'code': 'audio_unavailable'}
                  ]
                });
              }
            }
            return null;
          })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      final page = RecommendationPage.playlist(
          f.catalog, Playlist.fromJson(playlistDetail(tracks: [7])))!;
      await p.playQueue([local(7)],
          context: PlaybackContext(
              kind: PlaybackContextKind.playlist,
              id: '14',
              label: 'Test',
              recommendations: page));
      f.advance(60001);
      await pumpEventQueue();
      expect(p.currentItem?.id, 'catalog:$songId');
      final before = f.plays.length;
      Uri url(int id) => Uri.parse('https://fixture.invalid/$id.mp3');
      f.sourceLoadGate = (source) async {
        if (source != url(11) || entered.isCompleted) return;
        entered.complete();
        await release.future;
      };
      final skip = action == 'eof'
          ? Future<void>.sync(() => f.advance(2401))
          : p.skipToNext();
      late final Future<int> edit;
      Future<void>? command;
      try {
        await entered.future.timeout(deadline);
        expect(p.queue.single.id, '7');
        if (action == 'unavailable') {
          await expectLater(p.enqueueAll([local(9), local(10)]),
              throwsA(isA<SignedAudioUrlException>()));
          edit = Future.value(0);
        } else {
          edit = switch (action) {
            'bulk' => p.enqueueAll([local(7), local(9), local(9), local(10)]),
            'next' => p.playNext(local(9)).then((_) => 0),
            _ => p.enqueue(local(9)).then((_) => 0),
          };
        }
        if (const {'signed', 'leave', 'owner'}.contains(action)) {
          await signing.future.timeout(deadline);
          if (action == 'leave') {
            command = p.leaveCatalog();
            release.complete();
            await command.timeout(deadline);
          }
          await pumpEventQueue();
          if (action == 'owner') f.accountId = 'B';
        }
        if (action == 'pause') command = p.pause();
        if (action == 'off') p.setEndOfQueueMode(EndOfQueueMode.off);
        if (action == 'retire') command = p.retireAccount();
      } finally {
        if (!release.isCompleted) release.complete();
        signed.complete();
      }
      await skip.timeout(deadline);
      await command?.timeout(deadline);
      expect(await edit.timeout(deadline), action == 'bulk' ? 2 : 0);
      await pumpEventQueue();
      if (action == 'leave' || action == 'owner') {
        expect(p.queue.map((item) => item.id), ['7']);
        expect(f.plays.skip(before), isEmpty);
        return;
      }
      if (action == 'unavailable') {
        expect(p.queue.map((i) => i.id), ['7', '11']);
        expect(f.plays.skip(before), [url(11)]);
        return;
      }
      if (action == 'retire') {
        expect(p.queue, isEmpty);
        expect(f.plays.skip(before), isEmpty);
        return;
      }
      expect(p.queue.map((i) => i.id), ['7', '9', if (action == 'bulk') '10']);
      if (action == 'eof') {
        expect(f.plays.skip(before), isEmpty);
        await p.play();
      }
      if (action == 'pause') {
        expect(p.isPlaying, isFalse);
        expect(f.plays.skip(before), isEmpty);
        return;
      }
      expect(f.plays.skip(before), [url(9)]);
      f.advance(60001);
      await pumpEventQueue();
      if (action == 'bulk') {
        expect(p.currentItem?.id, '10');
        f.advance(60001);
        await pumpEventQueue();
      }
      expect(f.plays.skip(before), [
        url(9),
        if (action == 'bulk') url(10),
        if (action != 'off') url(11)
      ]);
      expect(p.isPlaying, action != 'off');
      expect(f.streamed, [copyId]);
    });
  }

  for (final action in ['pause', 'request', 'retire']) {
    test('mixed Next signer yields to $action', () async {
      final entered = Completer<void>(), release = Completer<void>();
      final f = CatalogPlaybackFixture(
          remote: true,
          override: (o) async {
            if (o.path == '/radio/recommendations') {
              return jsonReply(ranked([stream(), owned(11), owned(12)]));
            }
            if (o.path == '/playback/urls' && o.data['trackIds'].single == 11) {
              if (!entered.isCompleted) entered.complete();
              await release.future;
            }
            return null;
          })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      f.advance(60001);
      await pumpEventQueue();
      final current = p.currentItem;
      final skip = p.skipToNext();
      try {
        await entered.future.timeout(const Duration(seconds: 2));
        if (action == 'pause') {
          await p.pause();
          p.setEndOfQueueMode(EndOfQueueMode.off);
          p.setEndOfQueueMode(EndOfQueueMode.contextRadio);
        }
        if (action == 'request') await p.playNext(local(9));
        if (action == 'retire') await p.retireAccount();
      } finally {
        release.complete();
      }
      await skip;
      await pumpEventQueue();
      if (action == 'retire') {
        expect(p.currentItem, isNull);
        return;
      }
      expect(p.currentItem, same(current));
      expect(p.isPlaying, action == 'request');
      if (action == 'pause') await p.play();
      f.advance(2401);
      await pumpEventQueue();
      expect(p.currentItem?.id, action == 'request' ? '9' : '11');
      expect(p.isPlaying, isTrue);
    });
  }

  for (final outcome in [
    'timeout',
    'cap',
    'unavailable',
    'failure',
    'load',
    'copy'
  ]) {
    test('early Next without a playable rank: $outcome', () async {
      final held = Completer<void>();
      final mixed = outcome != 'timeout' && outcome != 'cap';
      var reads = 0;
      final f = CatalogPlaybackFixture(
          remote: true,
          override: (o) async {
            if (o.path == '/radio/recommendations') {
              reads++;
              if (outcome == 'timeout') await held.future;
              if (mixed && reads > 1) return jsonReply(ranked([]));
              return jsonReply(ranked([
                if (mixed) stream(),
                if (outcome == 'copy')
                  {
                    'reason': 'new_release',
                    'recording': song(id: nextId, source: nextCopy)
                  }
                else
                  owned(10 + reads),
              ]));
            }
            if (o.path.endsWith('/stream') && o.path.contains(nextId)) {
              return jsonReply({}, 404);
            }
            if (o.path == '/playback/urls' && o.data['trackIds'].single != 7) {
              if (outcome == 'load') return null;
              if (outcome == 'failure') return jsonReply({}, 503);
              return jsonReply({
                'urls': [],
                'unavailable': [
                  {
                    'trackId': o.data['trackIds'].single,
                    'code': 'audio_unavailable'
                  }
                ]
              });
            }
            return null;
          })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      if (mixed) {
        f.advance(60001);
        await pumpEventQueue();
      }
      f.advance(500);
      await pumpEventQueue();
      final cue = p.snapshot.currentCueId;
      if (outcome == 'load') {
        f.rejectLoad = Uri.parse('https://fixture.invalid/11.mp3');
      }
      final current = p.currentItem;
      expect(current?.id, mixed ? 'catalog:$songId' : '7');
      await p.skipToNext();
      held.complete();
      await pumpEventQueue();
      expect(p.snapshot.currentCueId, cue);
      expect(p.currentItem, same(current));
      expect(p.isPlaying, isTrue);
      if (outcome == 'load') expect(f.loads, contains(f.rejectLoad));
      if (outcome == 'copy') expect(f.streamed, [copyId, nextCopy]);
      if (outcome == 'cap') expect(reads, 3);
      f.advance(500);
      await pumpEventQueue();
      expect(p.position.inMilliseconds, 1000);
    });
  }

  testWidgets('single Library tap seeds personal radio after manual requests',
      (tester) async {
    final f = CatalogPlaybackFixture(
        override: (o) => switch (o.path) {
              '/library' => jsonReply({
                  'total': 3,
                  'tracks': [
                    for (final id in [7, 8, 9])
                      {'id': id, 'title': 'Owned $id', 'duration_ms': 60000}
                  ]
                }),
              '/radio/recommendations' =>
                jsonReply(ranked([owned(9), owned(7)])),
              _ => null,
            })
      ..accountId = 'A';
    final p = f.player
      ..setDiscoveryRadioSource(f.catalog)
      ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
    final likes = LikedTracksState(LibraryService(f.wire.api));
    addTearDown(likes.dispose);
    await mount(tester, f, library: true, likes: likes);
    try {
      await tap(tester, find.text('Owned 8'));
      expect(p.queue.single.id, '8');
      final edit = p.playNext(local(9));
      await settleCatalog(tester);
      await edit;
      for (final id in ['9', '7']) {
        f.advance(60001);
        await settleCatalog(tester);
        expect(p.currentItem?.id, id);
      }
      final rank = f.wire.requests
          .singleWhere((o) => o.path == '/radio/recommendations');
      expect(rank.data['context'], 'library');
      expect(rank.data['seedTrackIds'], [8]);
    } finally {
      await finish(tester, f);
    }
  });
}
