import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/radio_recommendations.dart';
import 'package:open_music_player/core/api/recommendation_page.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:open_music_player/core/services/playlist_service.dart';
import 'package:open_music_player/shared/models/playlist.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'catalog_journey_test.dart' show mount, tap, finish;
import 'context_radio_test.dart' show owned, ranked;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets(
      'a confirmed reorder after leaving detail changes the playing Mix anchor',
      (tester) async {
    final release = Completer<void>();
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path == '/playlists/14') return jsonReply(playlistDetail());
      if (o.path == '/playlists/14/tracks/reorder') {
        await release.future;
        return jsonReply({});
      }
      if (o.path == '/radio/recommendations') {
        return jsonReply(ranked([
          {
            ...owned(release.isCompleted ? 31 : 21),
            if (o.data['mode'] == 'mix') 'bpm': 122
          },
        ]));
      }
      return null;
    })
      ..accountId = 'A';
    final player = f.player
      ..setEndOfQueueMode(EndOfQueueMode.contextRadio)
      ..setDiscoveryRadioSource(f.catalog);
    await mount(tester, f, playlist: true);
    try {
      await tap(tester, find.text('Mix compatibility'));
      await tap(tester, find.text('Play').first);
      final page = player.recommendations!;
      final before = page.revision;
      expect((page.rows!.single as OwnedPick).track.id, 21);
      await tap(tester, find.byTooltip('Edit mode'));
      tester
          .widget<SliverReorderableList>(find.byType(SliverReorderableList))
          .onReorderItem!(0, 1);
      await tester.idle();
      expect(f.wire.requests.last.path, '/playlists/14/tracks/reorder');
      expect(page.revision, same(before));
      await tester.pumpWidget(const SizedBox.shrink());
      release.complete();
      await settleCatalog(tester);
      expect(player.recommendations, same(page));
      expect(page.revision, isNot(same(before)));
      expect(page.mode, SongRadioMode.mix);
      expect(player.queue.map((item) => item.id), ['7', '8']);
      for (final id in ['8', '31']) {
        f.advance(35001);
        await settleCatalog(tester);
        expect(player.currentItem?.id, id);
      }
    } finally {
      if (!release.isCompleted) release.complete();
      await finish(tester, f);
    }
  });

  for (final action in ['smart', 'account', 'rejected']) {
    test('reorder receipt is scoped to the playlist and account: $action',
        () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path == '/radio/recommendations') {
          return jsonReply(ranked([owned(31)]));
        }
        if (o.path.startsWith('/playlists/14/')) {
          started.complete();
          await release.future;
          if (action == 'rejected') return jsonReply({}, 409);
          return jsonReply({
            'order': [8, 7]
          });
        }
        return null;
      });
      addTearDown(f.dispose);
      final service = PlaylistService(api: f.wire.api);
      final page = RecommendationPage.playlist(
          f.catalog, Playlist.fromJson(playlistDetail()))!;
      await page.read();
      final before = page.revision;
      final result = action == 'smart'
          ? service.smartReorder(14)
          : service.reorderTrack(14, trackId: 7, newPosition: 1);
      await started.future;
      if (action == 'account') f.wire.storage.beginAuthIntent();
      expect(page.revision, same(before));
      release.complete();
      if (action == 'rejected') {
        await expectLater(result, throwsA(isA<Exception>()));
      } else {
        await result;
      }
      expect(page.revision,
          action == 'smart' ? isNot(same(before)) : same(before));
    });
  }

  for (final kind in ['queue', 'explicit']) {
    test(
        '$kind radio crosses 32 exclusions without repeating the first streams',
        () async {
      final ids = List.generate(100,
          (i) => '${songId.substring(0, 33)}${i.toString().padLeft(3, '0')}');
      final f = CatalogPlaybackFixture(override: (o) {
        if (o.path != '/radio/recommendations') return null;
        final blocked = List<String>.from(o.data['excludeMbids'] ?? []);
        expect(blocked.length, lessThanOrEqualTo(32));
        final offset = o.data['offset'] as int? ?? 0;
        return jsonReply(ranked([
          for (final id in ids
              .where((id) => !blocked.contains(id))
              .skip(offset)
              .take(o.data['limit'] as int))
            {'reason': 'new_release', 'recording': song(id: id)},
        ]));
      });
      addTearDown(f.dispose);
      if (kind == 'explicit') {
        final window = RadioWindow();
        final played = <String>[];
        while (played.length < ids.length) {
          final rows = await f.catalog.radio(
              tracks: [7],
              exclude: played,
              window: window,
              current: () => true);
          expect(rows, isNotEmpty);
          played.addAll(rows.map((e) => e.mbid));
        }
        expect(played, ids);
        return;
      }
      final page = RecommendationPage.song(f.catalog, 7)
        ..restrict(RadioSources.catalog);
      for (final id in ids) {
        await page.read(next: true);
        final row = page.rows?.firstOrNull as StreamPick?;
        expect(row?.recording.mbid, id);
        page.consume(row!);
      }
      await page.read(next: true);
      expect(page.rows, isEmpty);
      final count = f.wire.requests.length;
      expect(count, lessThanOrEqualTo(24));
      await page.read(next: true);
      expect(f.wire.requests, hasLength(count));
    });
  }

  test('a page hidden entirely by a long queue advances without replaying it',
      () async {
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path != '/radio/recommendations') return null;
      final offset = o.data['offset'] as int? ?? 0;
      return jsonReply(
          ranked([for (var i = 0; i < 5; i++) owned(129 + offset + i)]));
    });
    addTearDown(f.dispose);
    final page = RecommendationPage.song(f.catalog, 7)
      ..restrict(RadioSources.library);
    await page.read(next: true, queue: [for (var i = 1; i <= 133; i++) i]);
    expect(page.rows?.whereType<OwnedPick>().firstOrNull?.track.id, 134);
    expect(f.wire.requests.last.data['offset'], 5);
    expect(f.wire.requests.last.data['excludeTrackIds'], hasLength(128));
  });
}
