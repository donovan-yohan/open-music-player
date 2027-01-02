import 'dart:async';
import 'package:dio/dio.dart' show ResponseBody, CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'catalog_discover_test.dart' show discover, type;
import 'support/catalog_fixture.dart';
import 'support/podcast_fixture.dart';

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });
  testWidgets('unconfigured servers receive only existing music requests',
      (tester) async {
    final wire = CatalogWire((_) => page([song()]));
    await discover(tester, wire);
    await type(tester, 'CSB june');
    expect(find.text('Signal · Live'), findsOneWidget);
    expect(find.text('Podcasts'), findsNothing);
    expect(find.text('Searching podcasts…'), findsNothing);
    expect(wire.podcastRequests, isEmpty);
  });

  testWidgets('All waits for the first podcast search after empty music',
      (tester) async {
    final wire = CatalogWire((_) => page([]));
    await discover(tester, wire);
    final held = Completer<ResponseBody>();
    wire.podcasts = (_) => held.future;
    await type(tester, 'harbour');
    expect(wire.podcastRequests.single.queryParameters['q'], 'harbour');
    expect(find.text('No matches'), findsNothing);
    expect(find.text('Searching podcasts…'), findsOneWidget);

    held.complete(episodes([1]));
    await settleCatalog(tester);
    expect(find.text('Searching podcasts…'), findsNothing);
    expect(find.text('Episode 1'), findsOneWidget);
    expect(find.text('No matches'), findsNothing);
  });

  testWidgets('All only reports no matches after a complete empty search',
      (tester) async {
    final wire = CatalogWire((_) => page([]));
    await discover(tester, wire);
    wire.podcasts = (_) => jsonReply({}, 503);
    await type(tester, 'june');
    expect(find.text('Could not load episodes'), findsOneWidget);
    expect(find.text('No matches'), findsNothing);

    wire.podcasts = (_) => episodes([], partial: true);
    await tester.tap(find.text('Retry'));
    await settleCatalog(tester);
    expect(find.text('Some shows are unavailable'), findsOneWidget);
    expect(find.text('No matches'), findsNothing);

    wire.podcasts = (_) => episodes([]);
    await tester.tap(find.text('Retry'));
    await settleCatalog(tester);
    expect(find.text('No episodes for June 2026'), findsOneWidget);
    expect(find.text('No matches'), findsOneWidget);
  });

  testWidgets('All keeps music visible while podcasts load', (tester) async {
    final wire = CatalogWire((_) => page([song()]));
    await discover(tester, wire);
    final held = Completer<ResponseBody>();
    wire.podcasts = (_) => held.future;
    await type(tester, 'signal');
    expect(find.text('Signal · Live'), findsOneWidget);
    expect(find.text('Searching podcasts…'), findsOneWidget);
    held.complete(jsonReply({'enabled': false}));
    await settleCatalog(tester);
    expect(find.text('Searching podcasts…'), findsNothing);
    expect(find.text('Podcasts'), findsNothing);
    expect(find.text('Signal · Live'), findsOneWidget);
  });

  for (final missing in [true, false]) {
    testWidgets(
        'one check with the first words, then music alone when missing=$missing',
        (tester) async {
      final wire = CatalogWire((_) => page([song()]),
          podcasts: (_) =>
              missing ? oldCatalogRoute() : jsonReply({'enabled': false}));
      await discover(tester, wire);
      await type(tester, 'CSB june');
      await type(tester, 'Castle Super Beast june 2026');
      expect(find.text('Podcasts'), findsNothing);
      expect(find.text('Signal · Live'), findsOneWidget);
      expect(wire.podcastRequests.single.queryParameters,
          {'q': 'CSB june', 'limit': 20, 'offset': 0});
    });
  }
  testWidgets(
      'All shares the real term, paging retries only episodes, notes and publisher are explicit',
      (tester) async {
    var fail = true;
    final opened = <Uri>[];
    final wire = CatalogWire((_) => page([song()]), podcasts: (request) {
      if (request.queryParameters['offset'] == 4) {
        if (fail) {
          fail = false;
          return jsonReply({}, 503);
        }
        return episodes([4, 5]);
      }
      return episodes([1, 2, 3, 4], more: true);
    });
    await discover(tester, wire, open: (uri) async {
      opened.add(uri);
      return true;
    });
    // Podcasts are asked only once their tab or an older server's search is open.
    expect(wire.podcastRequests, isEmpty);
    expect(find.text('Podcasts'), findsOneWidget);
    await type(tester, 'CSB june');
    expect(find.text('Search music and podcasts'), findsOneWidget);
    expect(wire.podcastRequests.last.queryParameters,
        {'q': 'CSB june', 'offset': 0, 'limit': 20});
    expect(wire.requests.last.queryParameters['q'], 'CSB june');
    expect(find.text('June 2026'), findsOneWidget);
    expect(find.text('Castle Super Beast · 2026-06-30 · 02:02:03 · 119.1 MB'),
        findsOneWidget);
    expect(find.text('Episode 4'), findsOneWidget);
    await tester.tap(find.text('Songs'));
    await settleCatalog(tester);
    expect(find.text('Episode 1'), findsNothing);
    await tester.tap(find.text('All'));
    await settleCatalog(tester);
    await tester.tap(find.text('View all episodes'));
    await settleCatalog(tester);
    await tester.tap(find.text('Show more'));
    await settleCatalog(tester);
    expect(find.text('Could not load episodes').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Retry').hitTestable());
    await settleCatalog(tester);
    final list = find.byType(Dialog);
    for (final n in [4, 5]) {
      expect(find.descendant(of: list, matching: find.text('Episode $n')),
          findsOneWidget);
    }
    expect(wire.podcastRequests.map((r) => r.queryParameters['offset']),
        [0, 4, 4]);
    await tester
        .tap(find.descendant(of: list, matching: find.text('Episode 1')));
    await settleCatalog(tester);
    expect(find.text('Notes about the harbour.'), findsOneWidget);
    expect(opened, isEmpty);
    await tester.tap(find.text('Publisher page'));
    await settleCatalog(tester);
    expect(opened.single.toString(), episode(1)['pageUrl']);
    expect(
        wire.podcastRequests.every((r) =>
            r.path == '/discovery/podcasts' &&
            r.method == 'GET' &&
            !r.followRedirects &&
            r.headers['Authorization'] == 'Bearer catalog-fixture'),
        isTrue);
    wire.storage.beginAuthIntent();
    await settleCatalog(tester);
    expect(find.text('Notes about the harbour.'), findsNothing);
    expect(find.text('Publisher page'), findsNothing);
  });
  testWidgets('cancels held query, ignores stale result and skips link drafts',
      (tester) async {
    final held = Completer<ResponseBody>();
    final wire = CatalogWire((_) => page([]),
        podcasts: (o) => o.queryParameters['q'] == 'CSB june'
            ? held.future
            : Future.value(episodes([2])));
    await discover(tester, wire);
    await type(tester, 'CSB june');
    final stale = wire.podcastRequests.last;
    await type(tester, 'Castle Super Beast june 2026');
    expect(stale.cancelToken!.isCancelled, isTrue);
    held.complete(episodes([1]));
    await settleCatalog(tester);
    expect(find.text('Episode 1'), findsNothing);
    expect(find.text('Episode 2'), findsOneWidget);
    expect(find.text('No matches'), findsNothing);
    await type(tester, 'https://example.invalid/a');
    expect(wire.podcastRequests.map((r) => r.queryParameters['q']),
        ['CSB june', 'Castle Super Beast june 2026']);
  });
  testWidgets(
      'unpublished catalog fallback retains partial podcast search and retry',
      (tester) async {
    var partial = true;
    final wire = CatalogWire(
        (o) => o.path.startsWith('/catalog/')
            ? oldCatalogRoute()
            : jsonReply({}, 503),
        podcasts: (o) => episodes([1], partial: partial));
    await discover(tester, wire);
    await type(tester, 'harbour');
    expect(find.text('Some shows are unavailable'), findsOneWidget);
    expect(find.text('Episode 1'), findsOneWidget);
    expect(wire.podcastRequests.last.queryParameters['q'], 'harbour');
    final before = wire.requests.length;
    partial = false;
    await tester.tap(find.text('Retry').first);
    await settleCatalog(tester);
    expect(find.text('Some shows are unavailable'), findsNothing);
    expect(wire.requests, hasLength(before));
  });
  test('rejects malformed identity and refuses unsafe page links', () async {
    final item = episode(1);
    final wire = CatalogWire((_) => page([]),
        podcasts: (_) => jsonReply({
              'enabled': true,
              'hasMore': false,
              'partial': false,
              'results': [item]
            }));
    Future<PodcastPage?> load() =>
        PodcastPage.load(CatalogApi(wire.api), '', 0, CancelToken());
    for (final page in [
      'http://bad.invalid',
      'https://name@bad.invalid',
      'file:///tmp',
      'https://example.invalid:8443/episode',
      'https://example.invalid/episode?subscriber=private',
      'https://127.0.0.1/episode',
      'https://show.local/episode',
      'https://show.internal/episode',
      'https://show.localhost/episode',
      'https://example.invalid/episode#fragment'
    ]) {
      item['pageUrl'] = page;
      expect((await load())!.episodes.single.page, isNull);
    }
    item['id'] = '../audio';
    await expectLater(load(), throwsFormatException);
  });
}
