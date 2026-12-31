import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'catalog_journey_test.dart' show finish, mount, tap;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

void main() {
  for (final held in [false, true]) {
    testWidgets(
        'Keep from the player changes the open suggestion to Add, pending read: $held',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final release = Completer<void>();
      var reads = 0;
      var added = false;
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path == '/playlists/14') {
          return jsonReply(playlistDetail(tracks: [7, if (added) 16]));
        }
        if (o.path == '/radio/recommendations') {
          reads++;
          if (added) return radioPage([]);
          if (held && reads == 2) await release.future;
          return radioPage([
            {...song(), 'reason': 'Shared artist'},
            song(id: nextId, source: nextCopy, title: 'Other'),
          ]);
        }
        if (o.path.endsWith('/save')) {
          added = o.data['playlistId'] == 14;
          return jsonReply({
            'trackId': 16,
            'mbid': songId,
            'saved': !added,
            'added': added,
            if (added) 'playlistId': 14,
          });
        }
        if (o.path == '/library') return libraryTrack(16);
        return null;
      });
      await mount(tester, f, playlist: true);
      try {
        expect(find.text('Song similarity'), findsOneWidget);
        await tap(tester, find.byTooltip('Dismiss suggestion').last);
        expect(find.byTooltip('Save and add'), findsOneWidget);
        await tap(tester, find.text('Signal · Live'));
        if (held) {
          await tester.tap(find.text('Refresh suggestions'));
          await tester.pump();
          await tester.idle();
          expect(f.wire.requests.last.path, '/radio/recommendations');
          expect(find.byTooltip('Save and add'), findsNothing);
          expect(reads, 2);
        }
        await tester.tap(find.byTooltip('Keep in Library'));
        await tester.idle();
        expect(f.catalog.changes.value?.entry.trackId, 16);
        expect(added, isFalse);
        release.complete();
        await settleCatalog(tester);
        expect(find.byTooltip('Add to playlist'), findsOneWidget);
        expect(find.textContaining('Shared artist'), findsOneWidget);
        expect(find.text('Other · Live'), findsNothing);
        await tap(tester, find.byTooltip('Add to playlist'));
        expect(find.text('Track 16'), findsOneWidget);
        expect(find.byTooltip('Add to playlist'), findsNothing);
        expect(
            f.wire.requests
                .where((o) => o.path.endsWith('/save'))
                .map((o) => o.data),
            [
              {'sourceId': copyId},
              {'trackId': 16, 'playlistId': 14},
            ]);
        expect(reads, held ? 3 : 2);
      } finally {
        if (!release.isCompleted) release.complete();
        await finish(tester, f);
      }
    });
  }

  testWidgets('two additions rebind the page to each confirmed membership',
      (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    final kept = <int>[7];
    const releases = {songId: 16, nextId: 17, lastId: 18};
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == '/playlists/14') {
        return jsonReply(playlistDetail(tracks: kept));
      }
      if (o.path == '/radio/recommendations') {
        return radioPage([
          if (!kept.contains(16)) song(),
          if (o.data['excludeMbids']?.contains(nextId) != true)
            song(id: nextId, source: nextCopy, title: 'Second'),
          if (!kept.contains(18))
            song(id: lastId, source: lastCopy, title: 'Third')
        ]);
      }
      if (o.path.endsWith('/save')) {
        final mbid = o.path.split('/')[3];
        final id = releases[mbid]!;
        expect(o.data['playlistId'], 14);
        expect(kept, isNot(contains(id)));
        kept.add(id);
        return jsonReply({
          'trackId': id,
          'mbid': mbid,
          'saved': true,
          'added': true,
          'playlistId': 14
        });
      }
      if (o.path == '/library') {
        return libraryTrack(kept.last,
            mbid:
                releases.entries.singleWhere((e) => e.value == kept.last).key);
      }
      return null;
    });
    await mount(tester, f, playlist: true);
    try {
      expect(find.text('Song similarity'), findsOneWidget);
      await tap(tester, find.byTooltip('Dismiss suggestion').at(1));
      expect(kept, [7]);
      await tap(tester, find.byTooltip('Save and add').first);
      expect(find.text('Track 16'), findsOneWidget);
      expect(find.text('Song similarity'), findsOneWidget);
      expect(find.text('Third · Live'), findsOneWidget);
      expect(find.text('Second · Live'), findsNothing);
      expect(find.text('Signal · Live'), findsNothing);
      await tap(tester, find.byTooltip('Save and add'));
      expect(kept, [7, 16, 18]);
      expect(find.text('Track 18'), findsOneWidget);
      expect(find.text('Song similarity'), findsOneWidget);
      expect(find.text('No new matches found.'), findsOneWidget);
      expect(f.wire.requests.where((o) => o.path == '/radio/recommendations'),
          hasLength(3));
      expect(f.player.queue, isEmpty);
    } finally {
      await finish(tester, f);
    }
  });
}
