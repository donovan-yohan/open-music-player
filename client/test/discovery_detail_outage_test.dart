import 'dart:async';

import 'package:dio/dio.dart' show ResponseBody;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart' show EditionId;
import 'package:open_music_player/features/discovery/screens/album_detail_screen.dart';
import 'package:open_music_player/features/discovery/screens/artist_detail_screen.dart';

import 'support/catalog_fixture.dart';

void main() {
  for (final kind in ['artist', 'album']) {
    Future<void> open(WidgetTester tester, CatalogWire wire) async {
      await tester.pumpWidget(const MaterialApp(home: Text('Discover')));
      Navigator.of(tester.element(find.text('Discover')))
          .push(MaterialPageRoute(
        builder: (_) => kind == 'artist'
            ? ArtistDetailScreen(artistMbid: artistId, apiClient: wire.api)
            : AlbumDetailScreen(
                edition: EditionId(albumId), apiClient: wire.api),
      ));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(wire.requests.single.path,
          kind == 'artist' ? '/artists/$artistId' : '/albums/$albumId');
    }

    testWidgets('$kind ignores a failed response after system Back',
        (tester) async {
      final held = Completer<ResponseBody>();
      await open(tester, CatalogWire((_) => held.future));
      await tester.binding.handlePopRoute();
      await settleCatalog(tester);
      expect(find.text('Discover'), findsOneWidget);
      held.complete(jsonReply({}, 503));
      await settleCatalog(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('$kind has desktop Back on error and during retry',
        (tester) async {
      final held = Completer<ResponseBody>();
      var failed = false;
      final wire = CatalogWire((_) {
        if (failed) return held.future;
        failed = true;
        return jsonReply({}, 503);
      });
      await open(tester, wire);
      await settleCatalog(tester);
      expect(find.text('Retry'), findsOneWidget);
      expect(find.byTooltip('Back'), findsOneWidget);
      await tester.tap(find.text('Retry'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(wire.requests, hasLength(2));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await tester.tap(find.byTooltip('Back'));
      await settleCatalog(tester);
      expect(find.text('Discover'), findsOneWidget);
      held.complete(jsonReply(kind == 'artist'
          ? {'id': artistId, 'name': 'Circuit'}
          : {'id': albumId, 'title': 'Voltage'}));
      await settleCatalog(tester);
      expect(tester.takeException(), isNull);
    });
  }
}
