import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' as riverpod;
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:open_music_player/core/providers/settings_provider.dart';
import 'package:open_music_player/core/services/library_service.dart';
import 'package:open_music_player/core/services/liked_tracks_state.dart';
import 'package:open_music_player/screens/queue_screen.dart';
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
