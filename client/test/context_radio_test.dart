import 'package:open_music_player/core/services/liked_tracks_state.dart';
import 'package:open_music_player/core/audio/mix_audio_handler.dart';
import 'package:open_music_player/core/audio/playback_state.dart'
    show AudioPlaybackDefaults;
import 'package:open_music_player/core/services/library_service.dart';
import 'package:open_music_player/core/services/playlist_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' as riverpod;
import 'package:open_music_player/core/providers/settings_provider.dart';
import 'package:open_music_player/screens/queue_screen.dart';
import 'catalog_journey_test.dart' show mount, tap, finish;
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/playback_context.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

import 'package:open_music_player/core/api/recommendation_page.dart';
import 'package:open_music_player/core/api/radio_recommendations.dart';
import 'package:open_music_player/shared/models/playlist.dart';

Map<String, dynamic> owned(int id) => {
      'reason': 'your_taste',
      'track': {'id': id, 'title': 'Owned $id', 'durationMs': 60000}
    };
Map<String, dynamic> stream() => {'reason': 'new_release', 'recording': song()};
Map<String, dynamic> ranked(List<Object> rows) =>
    {'algorithmVersion': 'context-radio-v3', 'recommendations': rows};
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final skip in [false, true]) {
    test('manual requests during automatic stream keep the loan, skip=$skip',
        () async {
      final f = CatalogPlaybackFixture(
          remote: skip,
          override: (o) => o.path == '/radio/recommendations'
              ? jsonReply(ranked([owned(11), stream(), owned(12), owned(13)]))
              : null)
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      if (skip) await p.setShuffleEnabled(true);
      await p.playQueue([local(7)]);
      for (final id in ['11', 'catalog:$songId']) {
        f.advance(60001);
        await pumpEventQueue();
        expect(p.currentItem?.id, id);
      }
      final page = p.recommendations;
      final current = p.currentItem;
      final audio = catalogAudioForItem(current)!;
      final starts = f.plays.length;
      await p.playNext(local(12));
      expect(p.currentItem, same(current));
      await p.enqueue(local(14));
      await p.enqueue(local(12));
      await p.playNext(local(15));
      f.advance(500);
      await pumpEventQueue();
      expect(p.currentItem, same(current));
      expect(p.isPlaying, isTrue);
      expect(audio.available, isTrue);
      expect(f.plays, hasLength(starts));
      final cues = <String?>{};
      for (final id in ['15', '12', '14', '12', '13']) {
        if (skip && id == '15') {
          await p.skipToNext();
        } else {
          f.advance(60001);
        }
        await pumpEventQueue();
        expect(p.currentItem?.id, id);
        expect(p.isPlaying, isTrue);
        expect(p.shuffleEnabled, skip);
        expect(p.recommendations, same(page));
        expect(audio.available, isFalse);
        expect(cues.add(p.snapshot.currentCueId), isTrue);
      }
      expect(f.wire.requests.where((o) => o.path == '/radio/recommendations'),
          hasLength(1));
      expect(f.streamed, [copyId]);
    });
  }

  for (final action in ['off', 'streams', 'replace', 'account']) {
    test('manual signer held through stream end: $action', () async {
      final entered = Completer<void>(), release = Completer<void>();
      final f = CatalogPlaybackFixture(
          remote: true,
          override: (o) async {
            if (o.path == '/radio/recommendations') {
              return jsonReply(
                  ranked([stream(), if (action != 'streams') owned(12)]));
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
        ..setEndOfQueueMode(action == 'streams'
            ? EndOfQueueMode.discoveryRadio
            : EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      f.advance(60001);
      await pumpEventQueue();
      final audio = catalogAudioForItem(p.currentItem)!;
      final edit = p.enqueue(local(9));
      await entered.future.timeout(const Duration(seconds: 2));
      final stale = action == 'replace' || action == 'account';
      try {
        expect(p.isPlaying, isTrue);
        expect(p.radioLoan!.requests, isEmpty);
        if (action == 'off') p.setEndOfQueueMode(EndOfQueueMode.off);
        f.advance(60001);
        await pumpEventQueue();
        if (action == 'replace') await p.playQueue([local(21)]);
        if (action == 'account') await p.retireAccount();
      } finally {
        release.complete();
      }
      await edit;
      await pumpEventQueue();
      expect(audio.available, isFalse);
      expect(
          p.currentItem?.id, stale ? (action == 'account' ? null : '21') : '9');
      expect(p.isPlaying, action != 'account');
      expect(p.queue.any((i) => i.id == '9'), !stale);
    });
  }

  for (final exit in ['leave', 'off', 'pause']) {
    test('automatic stream returns admitted batch only: $exit', () async {
      final f = CatalogPlaybackFixture(
          override: (o) => o.path == '/radio/recommendations'
              ? jsonReply(ranked([stream(), owned(12)]))
              : null)
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      final parked = p.snapshot.currentCueId;
      f.advance(60001);
      await pumpEventQueue();
      final audio = catalogAudioForItem(p.currentItem)!;
      expect(await p.enqueueAll([local(7), local(9), local(9)]), 1);
      expect(audio.available, isTrue);
      expect(p.isPlaying, isTrue);
      if (exit == 'off') {
        p.setEndOfQueueMode(EndOfQueueMode.off);
        p.setDiscoveryRadioSource(null);
        expect(p.canSkipNext, isTrue);
        f.advance(60001);
        await pumpEventQueue();
        expect(p.currentItem?.id, '9');
        expect(p.isPlaying, isTrue);
        f.advance(60001);
        await pumpEventQueue();
        expect(p.currentItem?.id, '9');
      } else {
        if (exit == 'pause') {
          final returning = p.skipToNext();
          await p.pause();
          await returning;
        }
        await p.leaveCatalog();
        expect(p.snapshot.currentCueId, parked);
      }
      expect(audio.available, isFalse);
      expect(p.isPlaying, isFalse);
      expect(p.queue.map((e) => e.id), ['7', '9']);
      expect(f.plays.where((u) => u.path.endsWith('/12.mp3')), isEmpty);
    });
  }

  testWidgets('Queue shows requests once before playlist and radio',
      (tester) async {
    final f = CatalogPlaybackFixture(
        override: (o) => switch (o.path) {
              '/playlists/14' => jsonReply(playlistDetail(tracks: [7, 8])),
              '/radio/recommendations' => jsonReply(ranked(
                  [owned(9), owned(11), stream(), owned(12), owned(13)])),
              _ => null,
            })
      ..accountId = 'A';
    final p = f.player
      ..setEndOfQueueMode(EndOfQueueMode.contextRadio)
      ..setDiscoveryRadioSource(f.catalog);
    await mount(tester, f, playlist: true);
    try {
      await tap(tester, find.text('Play').first);
      final page = p.recommendations!;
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
      expect(find.text('Owned 9'), findsOneWidget);
      final first = p.playNext(local(9));
      await settleCatalog(tester);
      await first;
      expect(find.text('Owned 9'), findsOneWidget);
      expect(find.text('Queued by you'), findsOneWidget);
      expect(tester.getTopLeft(find.text('Owned 9')).dy,
          lessThan(tester.getTopLeft(find.text('Track 8')).dy));
      for (final id in ['9', '8', '11', 'catalog:$songId']) {
        f.advance(60001);
        await settleCatalog(tester);
        expect(p.currentItem?.id, id);
      }
      final edits = Future.wait([p.enqueue(local(12)), p.playNext(local(14))]);
      await settleCatalog(tester);
      await edits;
      expect(find.text('Queued by you'), findsNWidgets(2));
      final labels = [
        'Signal · Live',
        'Owned 14',
        'Owned 12',
        'Radio after queue',
        'Owned 13'
      ];
      final positions = [
        for (final label in labels) tester.getTopLeft(find.text(label)).dy
      ];
      expect(positions, orderedEquals(positions.toList()..sort()));
      expect(p.recommendations, same(page));
      expect(f.wire.requests.where((o) => o.path == '/radio/recommendations'),
          hasLength(1));
    } finally {
      await finish(tester, f);
    }
  });

  test('explicit radio Next does not restart outgoing cue under crossfade',
      () async {
    final f = CatalogPlaybackFixture(
        override: (o) => o.path == '/radio/recommendations'
            ? jsonReply(ranked([owned(11)]))
            : null)
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player
      ..setDiscoveryRadioSource(f.catalog)
      ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
    await p.applyAudioDefaults(
        const AudioPlaybackDefaults(defaultCrossfadeMs: 3000));
    await p.playQueue([local(7)]);
    f.advance(1000);
    await pumpEventQueue();
    await p.skipToNext();
    expect(p.currentItem?.id, '11');
    expect(f.plays.map((u) => u.pathSegments.last), ['7.mp3', '11.mp3']);
  });
  for (final stage in ['rank', 'sign', 'stream', 'empty', 'pause', 'stop']) {
    test('handler Next with held radio $stage', () async {
      final entered = Completer<void>(), release = Completer<void>();
      final empty = const {'empty', 'pause', 'stop'}.contains(stage);
      final f = CatalogPlaybackFixture(
          remote: true,
          override: (o) async {
            final rank = o.path == '/radio/recommendations';
            if ((rank && (stage == 'rank' || empty)) ||
                (stage == 'sign' &&
                    o.path == '/playback/urls' &&
                    o.data['trackIds'].single == 11) ||
                (stage == 'stream' && o.path.endsWith('/stream'))) {
              entered.complete();
              await release.future;
            }
            if (rank) {
              return jsonReply(ranked([
                if (!empty) ...[if (stage == 'stream') stream(), owned(11)]
              ]));
            }
            return null;
          })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      final handler = MixAudioHandler(playbackState: p);
      addTearDown(handler.dispose);
      await p.playQueue([local(7)]);
      f.advance(1500);
      await pumpEventQueue();
      final cue = p.snapshot.currentCueId;
      final first = handler.skipToNext();
      Future<void>? second;
      try {
        await entered.future.timeout(const Duration(seconds: 2));
        await pumpEventQueue();
        expect(p.isPlaying, isFalse);
        expect(p.canSkipNext, isFalse);
        if (!empty) second = handler.skipToNext();
        if (stage == 'pause') await handler.pause();
        if (stage == 'stop') await handler.stop();
      } finally {
        release.complete();
      }
      await first;
      await second;
      await pumpEventQueue();
      expect(p.currentItem?.id,
          empty ? '7' : (stage == 'stream' ? 'catalog:$songId' : '11'));
      expect(p.isPlaying, !empty || stage == 'empty');
      if (empty) {
        expect(p.snapshot.currentCueId, cue);
        if (stage == 'empty') {
          f.advance(500);
          await pumpEventQueue();
          expect(p.position.inMilliseconds, 2000);
        }
      }
      expect(f.wire.requests.where((o) => o.path == '/radio/recommendations'),
          hasLength(1));
      expect(f.streamed, [if (stage == 'stream') copyId]);
      expect(f.plays, hasLength(p.isPlaying ? 2 : 1));
    });
  }

  test('empty warm page does not park the playing tail', () async {
    final f = CatalogPlaybackFixture(
        override: (o) =>
            o.path == '/radio/recommendations' ? jsonReply(ranked([])) : null)
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player
      ..setDiscoveryRadioSource(f.catalog)
      ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
    await p.playQueue([local(7)]);
    f.advance(1000);
    await pumpEventQueue();
    expect(p.recommendations?.rows, isEmpty);
    expect(p.canSkipNext, isFalse);
    await p.skipToNext();
    expect(p.isPlaying, isTrue);
  });
  for (final action in [
    'pause',
    'seek',
    'off',
    'offline',
    'manual',
    'replace',
    'auth'
  ]) {
    test('held warm rank cannot resume superseded Next: $action', () async {
      final release = Completer<void>();
      final entered = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path != '/radio/recommendations') return null;
        entered.complete();
        await release.future;
        return jsonReply(ranked([owned(11), owned(12)]));
      })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      f.advance(1000);
      await entered.future.timeout(const Duration(seconds: 2));
      expect(p.isPlaying, isTrue);
      final skip = p.skipToNext();
      try {
        await pumpEventQueue();
        expect(p.isPlaying, isFalse);
        expect(p.queue.single.id, '7');
        switch (action) {
          case 'pause':
            await p.pause();
          case 'seek':
            await p.seek(const Duration(seconds: 2));
          case 'off':
            p.setEndOfQueueMode(EndOfQueueMode.off);
            p.setEndOfQueueMode(EndOfQueueMode.contextRadio);
          case 'offline':
            p.setDiscoveryRadioSource(null);
            p.setDiscoveryRadioSource(f.catalog);
          case 'manual':
            await p.playNext(local(9));
          case 'replace':
            await p.playQueue([local(8)]);
          case 'auth':
            f.wire.storage.beginAuthIntent();
            await p.retireAccount();
        }
      } finally {
        release.complete();
      }
      await skip.timeout(const Duration(seconds: 2));
      expect(
          f.loads.where(
              (u) => u.path.endsWith('/11.mp3') || u.path.endsWith('/12.mp3')),
          isEmpty);
      expect(
          p.queue.map((i) => i.id),
          switch (action) {
            'replace' => ['8'],
            'manual' => ['7', '9'],
            'auth' => <String>[],
            _ => ['7']
          });
      expect(p.isPlaying, action == 'replace');
    });
  }
  test('deliberate Library list excludes unplayed prefix on late enable',
      () async {
    final f = CatalogPlaybackFixture(
        override: (o) => o.path == '/radio/recommendations'
            ? jsonReply(ranked([owned(7), owned(11)]))
            : null)
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player..setDiscoveryRadioSource(f.catalog);
    await p.playQueue([local(7), local(8)],
        startIndex: 1,
        context: const PlaybackContext(
            kind: PlaybackContextKind.library, label: 'Liked'));
    p.setEndOfQueueMode(EndOfQueueMode.contextRadio);
    f.advance(1000);
    await pumpEventQueue();
    expect(f.wire.requests.single.data['excludeTrackIds'], containsAll([7, 8]));
    f.advance(59001);
    await pumpEventQueue();
    expect(p.currentItem?.id, '11');
  });
  for (final playlist in [false, true]) {
    test(
        'variation follows preview and offsets, changes on restart playlist=$playlist',
        () async {
      final wire = <Map>[];
      final f = CatalogPlaybackFixture(override: (o) {
        if (o.path != '/radio/recommendations') return null;
        wire.add(o.data as Map);
        return jsonReply(ranked([
          for (var i = 0; i < 5; i++)
            owned(11 + i + (o.data['offset'] as int? ?? 0))
        ]));
      })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      RecommendationPage visit() => RecommendationPage.playlist(
          f.catalog, Playlist.fromJson(playlistDetail(tracks: [7])))!;
      final page = playlist ? visit() : null;
      await page?.read(queue: List.generate(140, (i) => 200 + i));
      Future<void> start() => p.playQueue([local(7)],
          context: playlist
              ? PlaybackContext(
                  kind: PlaybackContextKind.playlist,
                  label: 'Test',
                  id: '14',
                  recommendations: page)
              : null);
      await start();
      await p.recommendations!.read();
      expect(wire.single['variation'], isA<int>());
      if (playlist) expect(visit(), same(page));
      for (var id = 11; id < 16; id++) {
        f.advance(60001);
        await pumpEventQueue();
        expect(p.currentItem?.id, '$id');
      }
      f.advance(1000);
      await pumpEventQueue();
      expect(wire, hasLength(2));
      if (playlist) expect(wire.last['offset'], 5);
      expect(wire.last['variation'], wire.first['variation']);
      await start();
      await p.recommendations!.read();
      expect(wire, hasLength(3));
      expect(wire.last['variation'], isNot(wire.first['variation']));
      expect(wire.last['offset'], isNull);
    });
  }
  for (final skip in [false, true]) {
    test('failed candidate Load advances only the same page skip=$skip',
        () async {
      final f = CatalogPlaybackFixture(
          override: (o) => o.path == '/radio/recommendations'
              ? jsonReply(ranked([owned(11), owned(12), owned(13)]))
              : null)
        ..accountId = 'A'
        ..rejectLoad = Uri.file('/fixture/11.mp3');
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      if (skip) {
        await p.skipToNext();
      } else {
        f.advance(60001);
      }
      await pumpEventQueue();
      expect(f.loads, contains(f.rejectLoad));
      expect(p.queue.map((i) => i.id), ['7', '12']);
      expect(p.isPlaying, isTrue);
      expect(f.plays.map((u) => u.pathSegments.last), ['7.mp3', '12.mp3']);
      expect((p.recommendations!.rows!.single as OwnedPick).track.id, 13);
    });
  }
  for (final useStream in [false, true]) {
    test(
        'tail Next uses active order without waiting for EOF stream=$useStream',
        () async {
      final f = CatalogPlaybackFixture(
          override: (o) => o.path == '/radio/recommendations'
              ? jsonReply(
                  ranked([if (useStream) stream(), owned(11), owned(12)]))
              : null)
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7), local(8)]);
      await p.playNext(local(9));
      for (final id in [
        '9',
        '8',
        if (useStream) 'catalog:$songId',
        '11',
        '12'
      ]) {
        f.advance(1000);
        await pumpEventQueue();
        expect(p.canSkipNext, isTrue, reason: id);
        await p.skipToNext();
        await pumpEventQueue();
        expect(p.currentItem?.id, id);
        expect(p.isPlaying, isTrue);
      }
      await p.pause();
      expect(p.canSkipNext, isFalse);
    });
  }
  for (final action in ['next', 'end', 'offline', 'ended', 'returning']) {
    test('mixed stream re-enable admits only a fresh handoff: $action',
        () async {
      final f = CatalogPlaybackFixture(
          override: (o) => o.path == '/radio/recommendations'
              ? jsonReply(ranked([stream(), owned(11), owned(12)]))
              : null)
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      f.advance(60001);
      await pumpEventQueue();
      final page = p.recommendations!..hide(11);
      final audio = catalogAudioForItem(p.currentItem)!;
      f.advance(500);
      await pumpEventQueue();
      final pending = action == 'returning' ? p.skipToNext() : null;
      if (action == 'ended') f.advance(2401);
      if (action != 'offline') p.setEndOfQueueMode(EndOfQueueMode.off);
      p.setDiscoveryRadioSource(null);
      expect(p.canSkipNext, isFalse);
      if (action == 'next') p.setDiscoveryRadioSource(f.catalog);
      p.setEndOfQueueMode(EndOfQueueMode.contextRadio);
      p.setDiscoveryRadioSource(f.catalog);
      final fresh = action == 'next' || action == 'end';
      expect(p.canSkipNext, fresh);
      if (fresh) {
        expect(p.recommendations, same(page));
        expect(audio.available, isTrue);
        expect(p.isPlaying, isTrue);
      }
      if (action == 'next') {
        await p.skipToNext();
      } else if (action == 'end' || action == 'offline') {
        f.advance(2401);
      }
      await pending;
      await pumpEventQueue();
      expect(p.currentItem?.id, fresh ? '12' : '7');
      expect(p.isPlaying, fresh);
      expect(f.streamed, [copyId]);
      expect(f.wire.requests.where((o) => o.path == '/radio/recommendations'),
          hasLength(1));
    });
  }

  for (final action in [
    'next',
    'end',
    'off',
    'manual',
    'empty',
    'toggle',
    'pause',
  ]) {
    test('last mixed stream warms one shared next page: $action', () async {
      final release = Completer<void>();
      var reads = 0;
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path != '/radio/recommendations') return null;
        if (++reads == 1) return jsonReply(ranked([stream()]));
        await release.future;
        if (action == 'empty') return jsonReply(ranked([]));
        return jsonReply(ranked([owned(11), owned(12)]));
      })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      f.advance(60001);
      await pumpEventQueue();
      final audio = catalogAudioForItem(p.currentItem)!;
      f.advance(500);
      await pumpEventQueue();
      f.advance(500);
      await pumpEventQueue();
      final ranks =
          f.wire.requests.where((o) => o.path == '/radio/recommendations');
      expect(ranks, hasLength(2));
      expect(ranks.last.data['variation'], ranks.first.data['variation']);
      expect(ranks.last.data['excludeMbids'], [songId]);
      expect(ranks.last.data['excludeTrackIds'], contains(7));
      expect(audio.available, isTrue);
      expect(p.isPlaying, isTrue);
      if (action == 'manual') await p.playNext(local(11));
      if (action == 'off') p.setEndOfQueueMode(EndOfQueueMode.off);
      final early = const {'next', 'empty', 'toggle', 'pause'}.contains(action);
      final pending = early ? p.skipToNext() : null;
      if (pending == null) f.advance(2401);
      await pumpEventQueue();
      if (action == 'manual') expect(p.currentItem?.id, '11');
      if (action == 'pause') await p.pause();
      if (action == 'next') await p.skipToNext();
      if (action == 'toggle') {
        p.setEndOfQueueMode(EndOfQueueMode.off);
        p.setEndOfQueueMode(EndOfQueueMode.contextRadio);
      }
      release.complete();
      await pending;
      await pumpEventQueue();
      if (action == 'pause') {
        expect(p.currentItem?.id, 'catalog:$songId');
        expect(p.isPlaying, isFalse);
        return;
      }
      if (action == 'empty' || action == 'toggle') {
        expect(p.currentItem?.id, 'catalog:$songId');
        expect(audio.available, isTrue);
        expect(p.isPlaying, isTrue);
        expect(p.canSkipNext, action == 'toggle');
        await p.skipToNext();
        if (action == 'empty') {
          expect(p.currentItem?.id, 'catalog:$songId');
          expect(p.isPlaying, isTrue);
          expect(reads, 2);
          return;
        }
      }
      expect(p.currentItem?.id, action == 'off' ? '7' : '11');
      expect(p.isPlaying, action != 'off');
      if (action == 'manual') {
        await p.skipToNext();
        expect(p.currentItem?.id, '12');
      }
      expect(reads, 2);
      expect(f.streamed, [copyId]);
    });
  }

  test('warm rank during playback and again after consumption without Queue UI',
      () async {
    var reads = 0;
    final f = CatalogPlaybackFixture(
        override: (o) => o.path == '/radio/recommendations'
            ? jsonReply(ranked([owned(10 + ++reads)]))
            : null)
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player..setDiscoveryRadioSource(f.catalog);
    await p.playQueue([local(7)]);
    await p.pause();
    p.setEndOfQueueMode(EndOfQueueMode.contextRadio);
    await pumpEventQueue();
    expect(reads, 0);
    await p.play();
    f.advance(1000);
    await pumpEventQueue();
    expect(reads, 1);
    expect(p.queue.single.id, '7');
    expect(f.plays.last.path, endsWith('7.mp3'));
    f.advance(59001);
    await pumpEventQueue();
    expect(p.currentItem?.id, '11');
    f.advance(1000);
    await pumpEventQueue();
    expect(reads, 2);
    p.setEndOfQueueMode(EndOfQueueMode.off);
    f.advance(60001);
    await pumpEventQueue();
    expect(p.isPlaying, isFalse);
    expect(p.queue.last.id, '11');
  });
  for (final filtered in [false, true]) {
    testWidgets(
        'late Queue toggle preserves Library remainder, filtered=$filtered',
        (tester) async {
      final f = CatalogPlaybackFixture(
          override: (o) => switch (o.path) {
                '/library' => jsonReply({
                    'total': 4,
                    'tracks': [
                      for (final id in [7, 8, 9, 10])
                        {'id': id, 'title': 'Owned $id', 'duration_ms': 60000}
                    ]
                  }),
                '/radio/recommendations' => jsonReply(ranked(
                    [owned(9), owned(7), owned(8), owned(11), owned(12)])),
                _ => null,
              })
        ..accountId = 'A';
      final p = f.player..setEndOfQueueMode(EndOfQueueMode.off);
      final likes = LikedTracksState(LibraryService(f.wire.api));
      addTearDown(likes.dispose);
      await mount(tester, f, library: true, likes: likes);
      try {
        if (filtered) await tap(tester, find.text('Rock'));
        await tap(tester, find.text('Owned 9'));
        expect(p.queue.map((i) => i.id), ['7', '8', '9', '10']);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('app_settings', '{"endOfQueueMode":"off"}');
        final container = riverpod.ProviderContainer(
            overrides: [sharedPreferencesProvider.overrideWithValue(prefs)]);
        addTearDown(container.dispose);
        container.listen(settingsProvider.select((s) => s.endOfQueueMode),
            (_, mode) {
          p.setEndOfQueueMode(mode);
          p.setDiscoveryRadioSource(
              mode == EndOfQueueMode.contextRadio ? f.catalog : null);
        });
        Navigator.of(tester.element(find.text('Owned 7'))).push(
            MaterialPageRoute<void>(
                builder: (_) => riverpod.UncontrolledProviderScope(
                    container: container, child: const QueueScreen())));
        await settleCatalog(tester);
        await tap(tester, find.text('Radio after queue'));
        expect(p.endOfQueueMode, EndOfQueueMode.contextRadio);
        expect(find.byTooltip('Hide Owned 9'), findsNothing);
        expect(find.byTooltip('Hide Owned 7'),
            filtered ? findsNothing : findsOneWidget);
        expect(find.byTooltip('Hide Owned 11'), findsOneWidget);
        for (final id in [
          '10',
          if (filtered) ...['11', '12'] else ...['7', '8']
        ]) {
          f.advance(60001);
          await settleCatalog(tester);
          expect(p.currentItem?.id, id);
          expect(p.isPlaying, isTrue);
        }
      } finally {
        await finish(tester, f);
      }
    });
  }
  test(
      'empty personal pages are coalesced, with a fresh variation per Library start',
      () async {
    final f = CatalogPlaybackFixture(
        override: (o) =>
            o.path == '/radio/recommendations' ? jsonReply(ranked([])) : null)
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player
      ..setDiscoveryRadioSource(f.catalog)
      ..setEndOfQueueMode(EndOfQueueMode.similarRadio);
    for (var start = 0; start < 2; start++) {
      await p.playQueue([local(7)],
          context: const PlaybackContext(
              kind: PlaybackContextKind.library, label: 'Library'));
      final first = p.recommendations!;
      await Future.wait([first.read(), p.recommendations!.read()]);
      expect(first.rows, isEmpty);
      f.advance(60001);
      await pumpEventQueue(times: 50);
      expect(p.isPlaying, isFalse);
      expect(f.wire.requests, hasLength(start + 1));
      expect(f.wire.requests.last.data, {
        'context': 'library',
        'mode': 'playlist',
        'sources': 'library',
        'seedTrackIds': [7],
        'variation': isA<int>(),
        'limit': 5
      });
    }
    expect(f.wire.requests.first.data['variation'],
        isNot(f.wire.requests.last.data['variation']));
  });
  test(
      'an Add outside detail fences the playing origin, including order-only edits and a later return',
      () async {
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == '/playlists/14/tracks') {
        return jsonReply({
          'added': [11],
          'skipped': []
        });
      }
      if (o.path == '/radio/recommendations') {
        return jsonReply(ranked([owned(11), owned(12), owned(13)]));
      }
      return null;
    })
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player
      ..setDiscoveryRadioSource(f.catalog)
      ..setEndOfQueueMode(EndOfQueueMode.similarRadio);
    RecommendationPage visit(List<int> ids) => RecommendationPage.playlist(
        f.catalog, Playlist.fromJson(playlistDetail(tracks: ids)))!;
    final page = visit([7, 8]);
    await page.read();
    page.hide(12);
    page.refresh();
    await page.read();
    expect(f.wire.requests.last.data['excludeTrackIds'], [12]);
    await p.playQueue([local(7)],
        context: PlaybackContext(
            kind: PlaybackContextKind.playlist,
            id: '14',
            label: 'Test',
            recommendations: page));
    final before = page.revision;
    await PlaylistService(api: f.wire.api).addTracks(14, [11]);
    expect(page.revision, isNot(same(before)));
    await page.read();
    final changed = page.revision;
    expect(visit([7, 8, 11]), same(page));
    expect(page.revision, same(changed));
    expect(visit([11, 8, 7]), same(page));
    expect(page.revision, isNot(same(changed)));
    await page.read();
    expect(page.rows!.whereType<OwnedPick>().map((row) => row.track.id), [13]);
    f.advance(60001);
    await pumpEventQueue(times: 50);
    expect(p.currentItem?.id, '13');
    expect(f.wire.requests.where((r) => r.path == '/radio/recommendations'),
        hasLength(4));
  });
  test(
      'refresh replaces an empty stream prefetch without replacing the station',
      () async {
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path != '/radio/recommendations') return null;
      if (o.data['mode'] == 'mix') {
        return jsonReply(ranked([
          {
            'reason': 'close_tempo',
            'recording': song(id: nextId, source: nextCopy),
            'bpm': 123
          }
        ]));
      }
      return jsonReply(ranked([if (o.data['excludeMbids'] == null) stream()]));
    })
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player
      ..setEndOfQueueMode(EndOfQueueMode.discoveryRadio)
      ..setDiscoveryRadioSource(f.catalog);
    await p.playTrack(local(7));
    final page = p.recommendations!;
    f.advance(60001);
    await pumpEventQueue(times: 60);
    expect(p.currentItem?.id, 'catalog:$songId');
    expect(page.rows, isEmpty);
    page.refresh(mode: SongRadioMode.mix);
    await page.read();
    expect(page.rows, hasLength(1));
    f.advance(2401);
    await pumpEventQueue(times: 60);
    expect(p.currentItem?.id, 'catalog:$nextId');
    expect(f.streamed, [copyId, nextCopy]);
    expect(
        f.wire.requests
            .where((r) => r.path == '/radio/recommendations')
            .map((r) => r.data['mode']),
        ['playlist', 'playlist', 'mix', 'mix']);
  });
  for (final saved in [true, false]) {
    test('mixed radio skips once to the next rank, saved=$saved', () async {
      final f = CatalogPlaybackFixture(
          override: (o) => o.path == '/radio/recommendations'
              ? jsonReply(ranked([
                  stream(),
                  if (saved)
                    owned(12)
                  else
                    {
                      'reason': 'new_release',
                      'recording': song(id: nextId, source: nextCopy)
                    }
                ]))
              : null)
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      f.advance(60001);
      await pumpEventQueue();
      expect(p.currentItem?.id, 'catalog:$songId');
      final audio = catalogAudioForItem(p.currentItem)!;
      expect(p.currentItem?.extras?['discoveryRadio'], isTrue);
      expect(p.canSkipNext, isTrue);
      await Future.wait([p.skipToNext(), p.skipToNext()]);
      await pumpEventQueue();
      expect(audio.available, isFalse);
      expect(p.currentItem?.id, saved ? '12' : 'catalog:$nextId');
      expect(p.isPlaying, isTrue);
      expect(f.streamed, [copyId, if (!saved) nextCopy]);
      if (!saved) await p.leaveCatalog();
      expect(p.queue.map((item) => item.id), ['7', if (saved) '12']);
    });
  }
  for (final saved in [true, false]) {
    test('Next while a mixed song is starting is kept, saved=$saved', () async {
      final f = CatalogPlaybackFixture(
          override: (o) => o.path == '/radio/recommendations'
              ? jsonReply(ranked([
                  stream(),
                  if (saved)
                    owned(12)
                  else
                    {
                      'reason': 'new_release',
                      'recording': song(id: nextId, source: nextCopy)
                    }
                ]))
              : null)
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      final starting = Completer<void>(), release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      f.playGate = () {
        if (!starting.isCompleted) starting.complete();
        return release.future;
      };
      f.advance(60001);
      await starting.future.timeout(const Duration(seconds: 2));
      expect(p.currentItem?.id, 'catalog:$songId');
      expect(p.canSkipNext, isTrue);
      final skipped = p.skipToNext();
      await pumpEventQueue();
      f.playGate = null;
      release.complete();
      await skipped;
      await pumpEventQueue();
      // The skipped song is spent, so it cannot come straight back.
      expect(p.currentItem?.id, saved ? '12' : 'catalog:$nextId');
      expect(p.isPlaying, isTrue);
      expect(f.streamed, [copyId, if (!saved) nextCopy]);
    });
  }
  for (final (command, skip) in [
    for (final command in ['pause', 'stop', 'exit', 'replace'])
      for (final skip in [false, true]) (command, skip),
  ]) {
    test('$command during mixed stream return supersedes autoplay, skip=$skip',
        () async {
      final f = CatalogPlaybackFixture(
          override: (o) => o.path == '/radio/recommendations'
              ? jsonReply(ranked([stream(), owned(12)]))
              : null)
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      final cue = p.snapshot.currentCueId;
      f.advance(60001);
      await pumpEventQueue();
      expect(p.currentItem?.id, 'catalog:$songId');
      final audio = catalogAudioForItem(p.currentItem)!;
      final before = f.plays.length;

      // The queue publishes its restored row before the catalog loan settles.
      final restored =
          p.currentMediaItemStream.firstWhere((item) => item?.id == '7');
      final advancing = skip ? p.skipToNext() : null;
      if (!skip) f.advance(60001);
      await restored.timeout(const Duration(seconds: 2));
      expect(audio.available, isTrue);
      await switch (command) {
        'pause' => p.pause(),
        'stop' => p.stop(),
        'exit' => p.leaveCatalog(),
        _ => p.playTrack(local(21)),
      };
      await advancing;
      await pumpEventQueue();
      expect(audio.available, isFalse);
      final replaced = command == 'replace';
      expect(f.plays.skip(before), [if (replaced) Uri.file('/fixture/21.mp3')]);
      expect(p.queue.map((item) => item.id), [replaced ? '21' : '7']);
      expect(p.isPlaying, replaced);
      if (!replaced) expect(p.snapshot.currentCueId, cue);
    });
  }
  for (final remote in [false, true]) {
    test(
        'same playlist page: manual then explicit then owned stream owned, remote=$remote',
        () async {
      final f = CatalogPlaybackFixture(
          remote: remote,
          override: (o) {
            if (o.path == '/radio/recommendations') {
              return jsonReply(
                  ranked([owned(9), owned(11), stream(), owned(12)]));
            }
            return null;
          })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      final page = RecommendationPage.playlist(
          f.catalog, Playlist.fromJson(playlistDetail(tracks: [7, 8])))!;
      await page.read();
      expect(page.rows, hasLength(4));
      expect(f.wire.requests.single.data, {
        'context': 'playlist',
        'variation': isA<int>(),
        'mode': 'playlist',
        'sources': 'all',
        'limit': 5,
        'playlistId': 14
      });
      expect(p.queue, isEmpty);
      await p.playQueue([local(7), local(8)],
          context: PlaybackContext(
              kind: PlaybackContextKind.playlist,
              id: '14',
              label: 'Test',
              recommendations: page));
      await p.playNext(local(9));
      for (final id in ['9', '8', '11', 'catalog:$songId', '12']) {
        f.advance(60001);
        await pumpEventQueue();
        expect(p.currentItem?.id, id,
            reason:
                '${f.wire.requests.map((r) => r.path)} ${p.queue.map((e) => e.id)}');
        expect(p.isPlaying, isTrue);
      }
      final requests =
          f.wire.requests.where((r) => r.path == '/radio/recommendations');
      expect(requests, hasLength(1));
      f.advance(1000);
      await pumpEventQueue();
      // A second POST warms the next page only after rank 12 starts.
      expect(requests, hasLength(2));
      expect(requests.last.data['variation'], requests.first.data['variation']);
      expect(requests.last.data['excludeTrackIds'], containsAll([9, 11, 12]));
      expect(page.rows, isEmpty);
      expect(p.queue.map((e) => e.id), ['7', '9', '8', '11', '12']);
    });
  }
  for (final mode in [
    EndOfQueueMode.similarRadio,
    EndOfQueueMode.contextRadio,
    EndOfQueueMode.discoveryRadio,
  ]) {
    test('Mix takes over an in-flight automatic ranking: $mode', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final streams = mode == EndOfQueueMode.discoveryRadio;
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path != '/radio/recommendations') return null;
        if (o.data['mode'] == 'mix') {
          if (o.data['excludeMbids'] != null) return jsonReply(ranked([]));
          return jsonReply(ranked([
            if (streams)
              {
                'reason': 'close_tempo',
                'recording': song(id: nextId, source: nextCopy),
                'bpm': 123
              }
            else
              {...owned(23), 'bpm': 125},
          ]));
        }
        entered.complete();
        await release.future;
        return jsonReply(ranked([streams ? stream() : owned(15)]));
      })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(mode);
      await p.playTrack(local(7));
      final page = p.recommendations!;
      f.advance(60001);
      await entered.future.timeout(const Duration(seconds: 2));
      try {
        page.refresh(mode: SongRadioMode.mix);
        await page.read();
        await pumpEventQueue(times: 60);
        expect(p.currentItem?.id, streams ? 'catalog:$nextId' : '23');
      } finally {
        release.complete();
        await pumpEventQueue(times: 60);
      }
      expect(f.plays, hasLength(2));
      expect(f.streamed, streams ? [nextCopy] : isEmpty);
      expect(p.queue.any((item) => item.id == '15'), isFalse);
    });
  }
  for (final cause in [
    'mode',
    'off',
    'account',
    'membership',
    'membership then mode',
    'manual'
  ]) {
    test('held recommendation cannot survive $cause', () async {
      final release = Completer<void>();
      final entered = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path != '/radio/recommendations') return null;
        if (o.data['mode'] == 'mix') {
          return jsonReply(ranked([
            {...owned(23), 'bpm': 125}
          ]));
        }
        entered.complete();
        await release.future;
        return jsonReply(ranked([owned(15)]));
      })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio)
        ..setDiscoveryRadioSource(f.catalog);
      final page = RecommendationPage.playlist(
          f.catalog, Playlist.fromJson(playlistDetail(tracks: [7])))!;
      await p.playQueue([local(7)],
          context: PlaybackContext(
              kind: PlaybackContextKind.playlist,
              id: '14',
              label: 'Test',
              recommendations: page));
      f.advance(60001);
      await entered.future.timeout(const Duration(seconds: 2));
      switch (cause) {
        case 'mode':
          page.refresh(mode: SongRadioMode.mix);
          await page.read();
        case 'off':
          p.setEndOfQueueMode(EndOfQueueMode.off);
          p.setEndOfQueueMode(EndOfQueueMode.contextRadio);
        case 'account':
          f.wire.storage.beginAuthIntent();
          await p.retireAccount();
        case 'membership':
        case 'membership then mode':
          RecommendationPage.playlist(
              f.catalog, Playlist.fromJson(playlistDetail(tracks: [7, 15])));
          if (cause == 'membership then mode') {
            page.refresh(mode: SongRadioMode.mix);
            await page.read();
          }
        case 'manual':
          await p.playNext(local(45));
      }
      release.complete();
      await pumpEventQueue();
      expect(p.queue.any((item) => item.id == '15'), isFalse);
      if (cause == 'mode') {
        expect(p.currentItem?.id, '23');
        expect(f.plays, hasLength(2));
        expect(page.rows, isEmpty);
      } else {
        expect(f.plays, hasLength(1));
      }
      if (cause == 'account' || cause == 'membership') {
        expect(page.rows, isNull);
      }
      if (cause == 'manual') expect(p.queue.last.id, '45');
    });
  }
  test('a later queue end retries a failed preview once', () async {
    var reads = 0;
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path != '/radio/recommendations') return null;
      if (++reads == 1) return jsonReply({'message': 'unavailable'}, 503);
      return jsonReply(ranked([owned(15)]));
    })
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player
      ..setDiscoveryRadioSource(f.catalog)
      ..setEndOfQueueMode(EndOfQueueMode.similarRadio);
    await p.playQueue([local(7)]);
    final page = p.recommendations!;
    await page.read();
    expect(page.failed, isTrue);
    await page.read();
    expect(reads, 1);
    f.advance(60001);
    await pumpEventQueue(times: 60);
    expect(p.currentItem?.id, '15');
    expect(reads, 2);
  });

  test('a page of too-short songs is depleted, not a terminal empty result',
      () async {
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path != '/radio/recommendations') return null;
      if (o.data['excludeTrackIds'] != null) {
        return jsonReply(ranked([owned(15)]));
      }
      return jsonReply(ranked([
        {
          'reason': 'your_taste',
          'track': {'id': 12, 'title': 'Too short', 'durationMs': 500}
        }
      ]));
    })
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player
      ..setDiscoveryRadioSource(f.catalog)
      ..setEndOfQueueMode(EndOfQueueMode.similarRadio);
    await p.playQueue([local(7)]);
    await p.recommendations!.read();
    f.advance(60001);
    await pumpEventQueue();
    expect(p.currentItem?.id, '15');
    expect(f.wire.requests.last.data['excludeTrackIds'], contains(12));
  });
  for (final outcome in ['play', 'empty', 'repeat', 'off', 'cap']) {
    test('depleted page at manual EOF: $outcome', () async {
      final release = Completer<void>();
      final reads = <List<int>>[];
      final f = CatalogPlaybackFixture(
          remote: true,
          override: (o) async {
            if (o.path == '/radio/recommendations') {
              reads.add(List<int>.from(o.data['excludeTrackIds'] ?? []));
              if (reads.length == 1 || outcome == 'repeat') {
                return jsonReply(ranked([owned(9), owned(10), owned(11)]));
              }
              if (outcome == 'empty') return jsonReply(ranked([]));
              if (outcome == 'off') await release.future;
              return jsonReply(ranked([owned(10 + reads.length)]));
            }
            if (o.path == '/playback/urls') {
              final id = o.data['trackIds'].single as int;
              if (id >= 11 && (id <= 12 || outcome == 'cap')) {
                return jsonReply({
                  'urls': [],
                  'unavailable': [
                    {'trackId': id, 'code': 'audio_unavailable'}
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
        ..setEndOfQueueMode(EndOfQueueMode.similarRadio);
      await p.playQueue([local(7)]);
      final page = p.recommendations!;
      await page.read();
      page.hide(10);
      await p.playNext(local(9));
      f.advance(60001);
      await pumpEventQueue();
      expect(p.currentItem?.id, '9');
      expect(reads, hasLength(1));
      f.advance(60001);
      await pumpEventQueue(times: 60);
      if (outcome == 'off') {
        p.setEndOfQueueMode(EndOfQueueMode.off);
        release.complete();
        await pumpEventQueue();
      }
      final third = outcome == 'play' || outcome == 'cap';
      expect(reads, hasLength(third ? 3 : 2));
      expect(reads[1].toSet(), {7, 9, 10, 11});
      if (third) expect(reads[2].toSet(), {7, 9, 10, 11, 12});
      expect(p.queue.map((e) => e.id), ['7', '9', if (outcome == 'play') '13']);
      expect(p.isPlaying, outcome == 'play');
      expect(
          f.wire.requests
              .where((r) => r.path == '/playback/urls')
              .expand((r) => r.data['trackIds'] as List),
          [
            7,
            9,
            11,
            if (third) ...[12, 13]
          ]);
    });
  }
  test('hidden and signer-refused ranks never enter the ordinary queue',
      () async {
    final f = CatalogPlaybackFixture(
        remote: true,
        override: (o) {
          if (o.path == '/radio/recommendations') {
            return jsonReply(ranked([owned(14), owned(15), owned(16)]));
          }
          if (o.path == '/playback/urls' && o.data['trackIds'].contains(15)) {
            return jsonReply({
              'urls': [],
              'unavailable': [
                {'trackId': 15, 'code': 'audio_unavailable'}
              ]
            });
          }
          return null;
        })
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player
      ..setEndOfQueueMode(EndOfQueueMode.contextRadio)
      ..setDiscoveryRadioSource(f.catalog);
    await p.playQueue([local(7)],
        context: const PlaybackContext(
            kind: PlaybackContextKind.library, label: 'Library'));
    final page = p.recommendations!;
    await page.read();
    page.hide(14);
    f.advance(60001);
    await pumpEventQueue();
    expect(p.queue.map((e) => e.id), ['7', '16']);
    expect(p.isPlaying, isTrue);
    expect(
        f.wire.requests
            .where((r) => r.path == '/playback/urls')
            .expand((r) => r.data['trackIds'] as List),
        isNot(contains(14)));
  });
  for (final mode in [
    EndOfQueueMode.discoveryRadio,
    EndOfQueueMode.contextRadio,
  ]) {
    for (final cold in ['ranking', 'stream', 'expired stream']) {
      testWidgets('$mode: waiting for $cold at queue end', (tester) async {
        final held = Completer<void>();
        final ranking = cold == 'ranking';
        final f = CatalogPlaybackFixture(override: (o) async {
          if (ranking
              ? o.path == '/radio/recommendations'
              : o.path.endsWith('/stream')) {
            await held.future;
          }
          return null;
        })
          ..accountId = 'A';
        final p = f.player
          ..setDiscoveryRadioSource(f.catalog)
          ..setEndOfQueueMode(mode);
        try {
          final start = p.playTrack(local(1));
          await settleCatalog(tester);
          await start;
          f.advance(60001);
          await settleCatalog(tester);
          expect(p.snapshot.continuationDisposition,
              ContinuationDisposition.waiting);
          expect(f.streamed, ranking ? isEmpty : equals([nextCopy]));
          await tester.pump(const Duration(seconds: 25));
          if (cold == 'expired stream') {
            await tester.pump(const Duration(seconds: 66));
          }
          await settleCatalog(tester);
          final resumes = cold == 'stream';
          expect(
              p.snapshot.continuationDisposition,
              resumes
                  ? ContinuationDisposition.waiting
                  : ContinuationDisposition.completed);
          held.complete();
          await settleCatalog(tester);
          expect(p.currentItem?.id, resumes ? 'catalog:$nextId' : '1');
          expect(p.isPlaying, resumes);
          if (ranking) expect(f.streamed, isEmpty);
        } finally {
          if (!held.isCompleted) held.complete();
          await settleCatalog(tester);
          await finish(tester, f);
        }
      });
    }
  }

  for (final advancing in [false, true]) {
    test('streams only refills a revoked page at handoff: advancing=$advancing',
        () async {
      final candidates = [
        if (advancing) song(),
        song(id: nextId, source: nextCopy),
        song(id: lastId, source: lastCopy),
      ];
      final pages = <List<String>>[];
      final f = CatalogPlaybackFixture(override: (o) {
        if (o.path == '/radio/recommendations') {
          final excluded = List<String>.from(o.data['excludeMbids'] ?? []);
          pages.add(excluded);
          final rows = candidates.where((s) => !excluded.contains(s['mbid']));
          return jsonReply(ranked([
            if (rows.isNotEmpty)
              {'reason': 'new_release', 'recording': rows.first},
          ]));
        }
        if (o.path.endsWith('/$nextId/sources')) {
          return copies(song(id: nextId, source: null), []);
        }
        return null;
      })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setEndOfQueueMode(EndOfQueueMode.discoveryRadio)
        ..setDiscoveryRadioSource(f.catalog);
      await p.playTrack(local(7));
      f.advance(60001);
      await pumpEventQueue(times: 60);
      if (advancing) {
        expect(p.currentItem?.id, 'catalog:$songId');
        f.advance(2401);
        await pumpEventQueue(times: 60);
      }
      expect(p.currentItem?.id, 'catalog:$lastId');
      expect(p.isPlaying, isTrue);
      expect(f.streamed, [if (advancing) copyId, nextCopy, lastCopy]);
      expect(pages, [
        <String>[],
        if (advancing) [songId],
        [if (advancing) songId, nextId],
        [if (advancing) songId, nextId, lastId],
      ]);
      f.advance(2401);
      await pumpEventQueue(times: 60);
      expect(pages, hasLength(candidates.length + 1));
      expect(p.isPlaying, isFalse);
      expect(f.wire.requests.where((r) => r.path.endsWith('/save')), isEmpty);
    });
  }

  test('streams only stops after three declined pages', () async {
    final rows = [
      song(),
      song(id: nextId, source: nextCopy),
      song(id: lastId, source: lastCopy),
      song(id: artistId, source: albumId),
    ];
    var reads = 0;
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == '/radio/recommendations') {
        return jsonReply(ranked([
          {'reason': 'new_release', 'recording': rows[reads++]},
        ]));
      }
      if (o.path.endsWith('/sources')) {
        final id = o.uri.pathSegments[o.uri.pathSegments.length - 2];
        return copies(song(id: id, source: null), []);
      }
      return null;
    })
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player
      ..setEndOfQueueMode(EndOfQueueMode.discoveryRadio)
      ..setDiscoveryRadioSource(f.catalog);
    await p.playTrack(local(7));
    f.advance(60001);
    await pumpEventQueue(times: 60);
    expect(reads, 3);
    expect(f.streamed, [copyId, nextCopy, lastCopy]);
    expect(p.currentItem?.id, '7');
    expect(p.isPlaying, isFalse);
  });
  test('revoked stream is skipped without installing or saving its bytes',
      () async {
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == '/radio/recommendations') {
        return jsonReply(ranked([stream(), owned(15)]));
      }
      if (o.path.endsWith('/sources')) return copies(song(source: null), []);
      return null;
    })
      ..accountId = 'A';
    addTearDown(f.dispose);
    final p = f.player
      ..setEndOfQueueMode(EndOfQueueMode.contextRadio)
      ..setDiscoveryRadioSource(f.catalog);
    await p.playQueue([local(7)],
        context: const PlaybackContext(
            kind: PlaybackContextKind.library, label: 'Library'));
    f.advance(60001);
    await pumpEventQueue();
    expect(p.currentItem?.id, '15');
    expect(p.isPlaying, isTrue);
    expect(f.wire.requests.first.data['context'], 'library');
    expect(f.wire.requests.first.data['seedTrackIds'], [7]);
    expect(f.streamed, [copyId]);
    expect(f.plays.where((u) => u.scheme == 'soundq-catalog'), isEmpty);
    expect(f.wire.requests.where((r) => r.path.endsWith('/save')), isEmpty);
  });
  for (final mode in [
    EndOfQueueMode.similarRadio,
    EndOfQueueMode.discoveryRadio
  ]) {
    final library = mode == EndOfQueueMode.similarRadio;
    testWidgets(
        'restricted $mode reuses the visible playlist Mix without expanding scope',
        (tester) async {
      final f = CatalogPlaybackFixture(override: (o) {
        if (o.path == '/playlists/14') {
          return jsonReply(playlistDetail(tracks: [7]));
        }
        if (o.path == '/radio/recommendations') {
          if (o.data['excludeMbids'] != null) return jsonReply(ranked([]));
          return jsonReply(ranked([
            {
              ...(library ? owned(31) : stream()),
              if (o.data['mode'] == 'mix') 'bpm': 122
            }
          ]));
        }
        return null;
      })
        ..accountId = 'A';
      final p = f.player
        ..setEndOfQueueMode(mode)
        ..setDiscoveryRadioSource(f.catalog);
      await mount(tester, f, playlist: true);
      try {
        await tap(tester, find.text('Mix compatibility'));
        await tap(tester, find.text('Play').first);
        final page = p.recommendations!;
        expect(page.mode, SongRadioMode.mix);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
            'app_settings', '{"endOfQueueMode":"${mode.name}"}');
        final container = riverpod.ProviderContainer(
            overrides: [sharedPreferencesProvider.overrideWithValue(prefs)]);
        addTearDown(container.dispose);
        Navigator.of(tester.element(find.text('Recommended songs'))).push(
            MaterialPageRoute<void>(
                builder: (_) => riverpod.UncontrolledProviderScope(
                    container: container, child: const QueueScreen())));
        await settleCatalog(tester);
        expect(
            tester
                .widget<SwitchListTile>(
                    find.widgetWithText(SwitchListTile, 'Radio after queue'))
                .value,
            isTrue);
        expect(find.text(library ? 'Library only' : 'Available streams only'),
            findsOneWidget);
        expect(
            find.text(library ? 'Owned 31' : 'Signal · Live'), findsOneWidget);
        Navigator.of(tester.element(find.text('Radio after queue'))).pop();
        await settleCatalog(tester);
        expect(
            find.text(library ? 'Owned 31' : 'Signal · Live'), findsOneWidget);
        expect(f.streamed, isEmpty);
        f.advance(35001);
        await settleCatalog(tester);
        expect(p.currentItem?.id, library ? '31' : 'catalog:$songId');
        expect(p.isPlaying, isTrue);
        final reads =
            f.wire.requests.where((o) => o.path == '/radio/recommendations');
        expect(
            reads.where((o) => o.data['excludeMbids'] == null), hasLength(2));
        for (final request in reads) {
          expect(request.data['context'], 'playlist');
          expect(request.data['playlistId'], 14);
          expect(request.data['sources'], library ? 'library' : 'catalog');
          expect(request.data.containsKey('seedTrackIds'), isFalse);
        }
        expect(reads.last.data['mode'], 'mix');
        expect(f.streamed, library ? isEmpty : [copyId]);
        expect(p.queue.map((row) => row.id),
            library ? ['7', '31'] : ['catalog:$songId']);
      } finally {
        await finish(tester, f);
      }
    });
    test('$mode rejects a response from a wider source', () async {
      final f = CatalogPlaybackFixture(
          override: (o) => o.path == '/radio/recommendations'
              ? jsonReply(ranked([library ? stream() : owned(31)]))
              : null)
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setEndOfQueueMode(mode)
        ..setDiscoveryRadioSource(f.catalog);
      await p.playTrack(local(7));
      f.advance(60001);
      await pumpEventQueue(times: 50);
      expect(f.wire.requests.single.data['sources'],
          library ? 'library' : 'catalog');
      expect(p.currentItem?.id, '7');
      expect(p.isPlaying, isFalse);
      expect(p.recommendations!.failed, isTrue);
      expect(f.streamed, isEmpty);
    });
  }
  testWidgets('Song radio jumps to the lazy list tail without reranking',
      (tester) async {
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == '/playlists/14') {
        return jsonReply(
            playlistDetail(tracks: List.generate(180, (i) => 100 + i)));
      }
      if (o.path == '/radio/recommendations') {
        return jsonReply(ranked([owned(31)]));
      }
      return null;
    });
    await mount(tester, f, playlist: true);
    try {
      expect(find.text('Owned 31').hitTestable(), findsNothing);
      await tap(tester, find.text('Song radio'));
      await tester.pumpAndSettle();
      expect(find.text('Owned 31').hitTestable(), findsOneWidget);
      expect(find.text('Recommended songs').hitTestable(), findsOneWidget);
      expect(f.wire.requests.where((r) => r.path == '/radio/recommendations'),
          hasLength(1));
    } finally {
      await finish(tester, f);
    }
  });
  test('private Add fences autoplay before playlist readback finishes',
      () async {
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path.endsWith('/private-tracks')) {
        return jsonReply({
          'added': [21],
          'skipped': []
        });
      }
      if (o.path == '/radio/recommendations') {
        return jsonReply(ranked([owned(21), owned(22)]));
      }
      return null;
    });
    addTearDown(f.dispose);
    final page = RecommendationPage.playlist(
        f.catalog, Playlist.fromJson(playlistDetail(tracks: [7])))!;
    page.addListener(() {});
    await page.read();
    final reads =
        f.wire.requests.where((o) => o.path == '/radio/recommendations');
    final service = PlaylistService(api: f.wire.api);
    await page.withPlaylistReadback(() async {
      await service.addPrivateTracks(14, [21]);
      await pumpEventQueue();
      expect(page.rows, isNull);
      expect(reads, hasLength(1));
      await page.read(next: true);
      expect((page.rows!.single as OwnedPick).track.id, 22);
    });
    await pumpEventQueue();
    expect(reads, hasLength(2));
  });
  test('private Add rejects invalid skipped IDs', () async {
    for (final id in [22, 21.5, '21', 0, -1]) {
      final wire = CatalogWire((o) => jsonReply({
            'added': [],
            'skipped': [id],
          }));
      await expectLater(
          PlaylistService(api: wire.api)
              .addPrivateTracks(14, [id is int && id <= 0 ? id : 21]),
          throwsFormatException);
    }
  });
  test('private receipts cannot add extra occurrences', () async {
    final wire = CatalogWire((o) => jsonReply({
          'added': [21, 22],
          'skipped': [21],
        }));
    final service = PlaylistService(api: wire.api);
    await expectLater(
        service.addPrivateTracks(14, [21]), throwsFormatException);
  });
  for (final change in ['sources', 'add', 're-add', 'account']) {
    test('held batch removal after $change', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path.endsWith('/batch-remove')) {
          entered.complete();
          await release.future;
          return jsonReply(playlistDetail(tracks: [7]));
        }
        if (o.path.endsWith('/private-tracks')) {
          return jsonReply({
            'added': [change == 're-add' ? 21 : 22],
            'skipped': [],
          });
        }
        if (o.path == '/radio/recommendations') {
          return jsonReply(ranked([owned(21), owned(22), owned(23)]));
        }
        return null;
      });
      addTearDown(f.dispose);
      final service = PlaylistService(api: f.wire.api);
      final page = RecommendationPage.playlist(
          f.catalog, Playlist.fromJson(playlistDetail(tracks: [7, 21])))!;
      final removal = service.batchRemoveTracks(14, [21]);
      await entered.future.timeout(const Duration(seconds: 2));
      switch (change) {
        case 'sources':
          page.restrict(RadioSources.library);
        case 'add':
        case 're-add':
          await service.addPrivateTracks(14, [change == 're-add' ? 21 : 22]);
        case 'account':
          f.wire.storage.beginAuthIntent();
      }
      release.complete();
      await removal;
      if (change == 'account') {
        expect(page.current, isFalse);
        return;
      }
      await page.read();
      expect(page.rows!.whereType<OwnedPick>().map((e) => e.track.id), [
        if (change == 'sources') 21,
        if (change != 'add') 22,
        23,
      ]);
    });
  }
  test('sibling writes update only the confirmed private origin', () async {
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path.endsWith('/private-tracks')) {
        return jsonReply({
          'added': [21],
          'skipped': [21, 22],
        });
      }
      if (o.path.endsWith('/batch-remove')) {
        return jsonReply(playlistDetail(tracks: [7]));
      }
      if (o.path == '/playlists/14') {
        return jsonReply(playlistDetail(public: true));
      }
      if (o.path == '/radio/recommendations') {
        return jsonReply(ranked([owned(21), owned(22)]));
      }
      return null;
    });
    addTearDown(f.dispose);
    final service = PlaylistService(api: f.wire.api);
    final page = RecommendationPage.playlist(
        f.catalog, Playlist.fromJson(playlistDetail(tracks: [7])))!;
    await service.addPrivateTracks(14, [21, 21, 22]);
    await page.read();
    expect(page.rows, isEmpty);
    await service.batchRemoveTracks(14, [21, 22]);
    await page.read();
    expect(page.rows!.whereType<OwnedPick>().map((e) => e.track.id), [21, 22]);
    await service.updatePlaylist(14, isPublic: true);
    expect(page.current, isFalse);
  });
  for (final result in ['added', 'skipped', 'account', 'catalog', 'deleted']) {
    testWidgets('held playlist Add after leaving detail: $result',
        (tester) async {
      final release = Completer<void>();
      final catalog = result == 'catalog' || result == 'deleted';
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path == '/playlists/14') {
          if (o.method == 'DELETE') return jsonReply({});
          return jsonReply(
              playlistDetail(tracks: [7, if (release.isCompleted) 21]));
        }
        if (o.path == '/radio/recommendations') {
          return jsonReply(ranked([
            if (!release.isCompleted) catalog ? stream() : owned(21),
            if (release.isCompleted) owned(31),
          ]));
        }
        if (o.path == '/playlists/14/private-tracks') {
          await release.future;
          return jsonReply({
            'added': [if (result != 'skipped') 21],
            'skipped': [if (result == 'skipped') 21],
          });
        }
        if (o.path.endsWith('/save')) {
          await release.future;
          return jsonReply({
            'trackId': 21,
            'mbid': songId,
            'playlistId': 14,
            'saved': true,
            'added': true,
          });
        }
        if (o.path == '/library') return libraryTrack(21);
        return null;
      })
        ..accountId = 'A';
      final p = f.player
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio)
        ..setDiscoveryRadioSource(f.catalog);
      await mount(tester, f, playlist: true);
      try {
        await tap(tester, find.text('Play').first);
        final page = p.recommendations!;
        final before = page.revision;
        await tester.tap(catalog
            ? find.byTooltip('Save and add')
            : find.text('Add to playlist'));
        await tester.idle();
        expect(
            f.wire.requests.last.path,
            catalog
                ? '/catalog/recordings/$songId/save'
                : '/playlists/14/private-tracks');
        await tester.pumpWidget(const SizedBox.shrink());
        if (result == 'account') f.wire.storage.beginAuthIntent();
        if (result == 'deleted') {
          final deletion = PlaylistService(api: f.wire.api).deletePlaylist(14);
          await settleCatalog(tester);
          await deletion;
          expect(page.current, isFalse);
        }
        release.complete();
        await settleCatalog(tester);
        if (result == 'deleted') {
          expect(page.current, isFalse);
          expect(RecommendationPage.existing(f.catalog, 14), isNull);
          expect(p.recommendations, isNull);
        } else if (result == 'account') {
          expect(page.current, isFalse);
          expect(page.revision, same(before));
        } else {
          expect(p.recommendations, same(page));
          expect(page.revision, isNot(same(before)));
          f.advance(35001);
          await settleCatalog(tester);
          expect(p.queue.map((item) => item.id), ['7', '31']);
          expect(f.streamed, isEmpty);
        }
      } finally {
        if (!release.isCompleted) release.complete();
        await finish(tester, f);
      }
    });
  }
  testWidgets(
      'a confirmed Add updates the playing page and preserves Mix through the complete loan',
      (tester) async {
    final tracks = [7];
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == '/playlists/14') {
        return jsonReply(playlistDetail(tracks: tracks));
      }
      if (o.path == '/playlists/14/private-tracks') {
        tracks.addAll((o.data['trackIds'] as List).cast<int>());
        return jsonReply({
          'added': [21],
          'skipped': []
        });
      }
      if (o.path == '/radio/recommendations') {
        return jsonReply(ranked([
          for (final row in (tracks.length == 1
              ? [owned(21)]
              : [owned(31), stream(), owned(32)]))
            {...row, if (o.data['mode'] == 'mix') 'bpm': 122}
        ]));
      }
      return null;
    })
      ..accountId = 'A';
    final p = f.player
      ..setEndOfQueueMode(EndOfQueueMode.contextRadio)
      ..setDiscoveryRadioSource(f.catalog);
    await mount(tester, f, playlist: true);
    try {
      await tap(tester, find.text('Mix compatibility'));
      await tap(tester, find.text('Play').first);
      final page = p.recommendations!;
      final before = page.revision;
      await tap(tester, find.text('Add to playlist'));
      expect(tracks, [7, 21]);
      expect(p.recommendations, same(page));
      expect(page.revision, isNot(same(before)));
      expect(page.mode, SongRadioMode.mix);
      expect(find.text('Owned 31'), findsOneWidget);
      expect(p.queue.map((item) => item.id), ['7']);
      for (final (ms, id) in [
        (35001, '31'),
        (60001, 'catalog:$songId'),
        (2401, '32')
      ]) {
        f.advance(ms);
        await settleCatalog(tester);
        expect(p.currentItem?.id, id);
        expect(p.isPlaying, isTrue);
      }
      expect(
          f.wire.requests
              .where((o) => o.path == '/radio/recommendations')
              .map((o) => o.data['mode']),
          ['playlist', 'mix', 'mix']);
      expect(f.streamed, [copyId]);
      expect(p.queue.map((item) => item.id), ['7', '31', '32']);
      expect(tracks, [7, 21]);
    } finally {
      await finish(tester, f);
    }
  });
  testWidgets(
      'playlist bottom and Queue reuse one accepted mix before natural handoff',
      (tester) async {
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == '/playlists/14') {
        return jsonReply(playlistDetail(tracks: [7]));
      }
      if (o.path == '/radio/recommendations') {
        return jsonReply(ranked(o.data['mode'] == 'mix'
            ? [
                {...owned(31), 'bpm': 121},
                {...stream(), 'bpm': 122}
              ]
            : [owned(21)]));
      }
      return null;
    })
      ..accountId = 'A';
    final p = f.player..setEndOfQueueMode(EndOfQueueMode.off);
    await mount(tester, f, playlist: true);
    try {
      expect(tester.getTopLeft(find.text('Recommended songs')).dy,
          greaterThan(tester.getTopLeft(find.text('Track 7')).dy));
      expect(find.text('Song similarity'), findsOneWidget);
      expect(find.text('Owned 21'), findsOneWidget);
      expect(p.queue, isEmpty);
      await tap(tester, find.text('Mix compatibility'));
      expect(find.text('Owned 31'), findsOneWidget);
      expect(f.streamed, isEmpty);
      await tap(tester, find.text('Play').first);
      expect(p.currentItem?.id, '7');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('app_settings', '{"endOfQueueMode":"off"}');
      final container = riverpod.ProviderContainer(
          overrides: [sharedPreferencesProvider.overrideWithValue(prefs)]);
      addTearDown(container.dispose);
      container.listen(settingsProvider.select((s) => s.endOfQueueMode),
          (_, mode) {
        p.setEndOfQueueMode(mode);
        p.setDiscoveryRadioSource(
            mode == EndOfQueueMode.contextRadio ? f.catalog : null);
      });
      Navigator.of(tester.element(find.text('Recommended songs'))).push(
          MaterialPageRoute<void>(
              builder: (_) => riverpod.UncontrolledProviderScope(
                  container: container, child: const QueueScreen())));
      await settleCatalog(tester);
      await tap(tester, find.text('Radio after queue'));
      expect(find.text('Owned 31'), findsOneWidget);
      expect(f.wire.requests.where((r) => r.path == '/radio/recommendations'),
          hasLength(2));
      expect(p.recommendations?.mode, SongRadioMode.mix);
      expect(f.streamed, isEmpty);
      f.advance(35001);
      await settleCatalog(tester);
      expect(p.currentItem?.id, '31');
      expect(p.isPlaying, isTrue);
      await tap(tester, find.text('Radio after queue'));
      expect(p.endOfQueueMode, EndOfQueueMode.off);
      f.advance(60001);
      await settleCatalog(tester);
      expect(f.streamed, isEmpty);
    } finally {
      await finish(tester, f);
    }
  });
}
