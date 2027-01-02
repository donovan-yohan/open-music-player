import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/features/discovery/artist_screen.dart';
import 'package:open_music_player/features/discovery/discover_copy.dart';
import 'package:open_music_player/features/discovery/discover_navigation.dart';
import 'package:open_music_player/features/discovery/release_screen.dart';

import 'support/catalog_fixture.dart' show jsonReply;
import 'support/discover_fixture.dart';

/// MusicBrainz merged this release into [whyGroup]. Older rows still name it.
const retired = '99999999-b3c4-45f9-9c9c-3e7dffe3eff6';
const other = '88888888-b3c4-45f9-9c9c-3e7dffe3eff6';

FutureOr<ResponseBody> server(RequestOptions request) {
  final path = request.path;
  if (path.startsWith('/discover/releases/')) {
    return release(
        id: request.queryParameters['edition'] as String? ?? whyEdition);
  }
  return music([musicAlbum('WhyKiiiKiii', id: retired, date: '2026-08-10')]);
}

List<String> releasesAsked(DiscoverBench bench) => [
      for (final request in bench.wire.requests)
        if (request.path.startsWith('/discover/releases/'))
          '${request.path.split('/').last} '
                  '${request.queryParameters['edition'] ?? ''}'
              .trim()
    ];

Future<void> tapAlbum(WidgetTester tester) async {
  await searchMusic(tester, 'whykiiikiii');
  await tester.tap(find.text('WhyKiiiKiii').last);
  await rest(tester);
}

void main() {
  for (final size in [phone, desktop]) {
    final at = '${size.width.toInt()} wide';

    testWidgets('$at: a merged release opens as the one it became',
        (tester) async {
      final bench = await openDiscover(tester, server, size: size);
      await tapAlbum(tester);
      expect(find.text('Hey Hi'), findsOneWidget);
      expect(find.text(DiscoverCopy.tracksFailed), findsNothing);
      expect(bench.place, '/search/release/$whyGroup');
      // The address changed around the page. It was not read again.
      expect(releasesAsked(bench), [retired]);
      // From here on only the surviving release is asked for.
      await tester.tap(find.text('Digital · Worldwide · 10 Aug 2026'));
      await rest(tester);
      await tester.tap(find.text('CD · South Korea'));
      await rest(tester);
      expect(releasesAsked(bench), [retired, '$whyGroup $whyCd']);
      // One step back is where it was opened.
      await tester.tap(find.byTooltip(DiscoverCopy.back));
      await rest(tester);
      expect(bench.place, '/search');
      expect(find.byType(ReleaseScreen), findsNothing);
      expect(find.text('WhyKiiiKiii'), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('$at: its old address turns into the new one', (tester) async {
      final bench = await openDiscover(tester, server, size: size);
      bench.router.go('/search/release/$retired');
      await rest(tester);
      expect(find.text('Hey Hi'), findsOneWidget);
      expect(bench.router.routerDelegate.currentConfiguration.uri.path,
          '/search/release/$whyGroup');
      expect(releasesAsked(bench), [retired]);
      await tester.tap(find.byTooltip(DiscoverCopy.back));
      await rest(tester);
      expect(bench.place, '/search');
      await closeDiscover(tester);
    });
  }

  testWidgets('a page opened since then is left alone', (tester) async {
    final held = Completer<void>();
    final bench = await openDiscover(tester, (request) async {
      if (request.path.startsWith('/discover/releases/')) await held.future;
      return server(request);
    });
    await tapAlbum(tester);
    unawaited(openArtist(
        tester.element(find.byType(ReleaseScreen)), bench.wire.api, kiiikiii));
    await rest(tester);
    held.complete();
    await rest(tester);
    expect(bench.place, '/search/artist/$kiiikiii');
    expect(find.byType(ArtistScreen), findsOneWidget);
    await tester.tap(find.byTooltip(DiscoverCopy.back));
    await rest(tester);
    expect(find.text('Hey Hi'), findsOneWidget);
    expect(bench.place, '/search/release/$whyGroup');
    expect(releasesAsked(bench), [retired]);
    await closeDiscover(tester);
  });

  testWidgets('a saved edition of a merged release opens too', (tester) async {
    final bench = await openDiscover(tester, (request) {
      return request.path == '/albums/$whyCd/tracklist'
          ? jsonReply({'releaseMbid': whyCd, 'releaseGroupMbid': retired})
          : server(request);
    });
    unawaited(openRelease(tester.element(find.byType(Scaffold)), bench.wire.api,
        ReleaseByEdition(EditionId(whyCd))));
    await rest(tester);
    expect(find.text('Hey Hi'), findsOneWidget);
    // The edition is what was asked for, and is still its address.
    expect(bench.place, '/search/edition/$whyCd');
    await closeDiscover(tester);
  });

  for (final (what, reply) in [
    ('another edition', () => release(id: whyCd)),
    (
      'no release at all',
      () => jsonReply({
            'releaseGroupMbid': 'unknown',
            'title': 'WhyKiiiKiii',
            'edition': edition(whyEdition),
            'tracks': <Object>[],
          })
    ),
  ]) {
    testWidgets('$what is refused', (tester) async {
      final bench = await openDiscover(
          tester,
          (request) => request.path == '/albums/$whyEdition/tracklist'
              ? jsonReply(
                  {'releaseMbid': whyEdition, 'releaseGroupMbid': retired})
              : reply());
      unawaited(openRelease(tester.element(find.byType(Scaffold)),
          bench.wire.api, ReleaseByEdition(EditionId(whyEdition))));
      await rest(tester);
      expect(find.text('Hey Hi'), findsNothing);
      expect(find.text(DiscoverCopy.tracksFailed), findsOneWidget);
      await closeDiscover(tester);
    });
  }

  testWidgets('an address typed over an open release opens that one',
      (tester) async {
    final bench = await openDiscover(tester, server);
    bench.router.go('/search/release/$whyGroup');
    await rest(tester);
    bench.router.go('/search/release/$other');
    await rest(tester);
    expect(releasesAsked(bench), [whyGroup, other]);
    await closeDiscover(tester);
  });
}
