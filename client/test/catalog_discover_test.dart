import 'dart:async';

import 'package:dio/dio.dart'
    show DioException, DioExceptionType, RequestOptions, ResponseBody;
import 'package:flutter/material.dart';
import 'package:open_music_player/shared/widgets/song_list_item.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/features/search/search_screen.dart';
import 'package:open_music_player/providers/queue_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/catalog_fixture.dart';
import 'support/mock_dio_client.dart';

Future<void> discover(WidgetTester tester, CatalogWire wire,
    {Future<bool> Function(Uri)? open}) async {
  tester.view.physicalSize = const Size(1200, 760);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(MultiProvider(providers: [
    Provider<ApiClient>.value(value: wire.api),
    ChangeNotifierProvider(create: (_) => QueueProvider(EmptyQueueApiClient()))
  ], child: MaterialApp(home: SearchScreen(externalUrlLauncher: open))));
  await settleCatalog(tester);
}

Future<void> type(WidgetTester tester, String query) async {
  await tester.enterText(
      find.byKey(const ValueKey('search_assist_input')), query);
  await tester.pump(const Duration(milliseconds: 350));
  await settleCatalog(tester);
}

/// What Discover asked for. The account's own downloads are read by themselves
/// when it opens, and say nothing about a search.
Iterable<RequestOptions> asked(CatalogWire wire) =>
    wire.requests.where((request) => request.path != '/downloads');

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });
  testWidgets(
      'recordings on the same release stay distinguishable by running time',
      (tester) async {
    final wire = CatalogWire((o) => o.path.endsWith('/releases')
        ? page([])
        : page([
            {...song(), 'album': 'At the Club', 'durationMs': 247120},
            {
              ...song(id: nextId, source: nextCopy),
              'album': 'At the Club',
              'durationMs': 299810
            },
            {
              ...song(id: lastId, source: lastCopy),
              'album': 'At the Club',
              'durationMs': 0
            },
          ]));
    await discover(tester, wire);
    await type(tester, 'signal');
    expect(find.text('Signal · Live'), findsNWidgets(3));
    expect(find.textContaining('4:07'), findsOneWidget);
    expect(find.textContaining('4:59'), findsOneWidget);
    expect(find.textContaining('0:00'), findsNothing);
    expect(find.textContaining('At the Club'), findsNWidgets(3));
  });

  testWidgets(
      'blank releases then a single flat ranked result per identity without provider traffic',
      (tester) async {
    final wire = CatalogWire((request) => request.path == '/catalog/releases'
        ? page([album])
        : page([song(), artist, song(), album]));
    await discover(tester, wire);
    expect(find.text('New releases'), findsOneWidget);
    expect(find.text('Voltage'), findsOneWidget);
    await type(tester, 'circuit');
    expect(find.text('Signal · Live'), findsOneWidget);
    expect(tester.getTopLeft(find.text('Signal · Live')).dy,
        lessThan(tester.getTopLeft(find.text('Circuit · Montreal')).dy));
    expect(find.byType(Card), findsNothing);
    expect(asked(wire).map((r) => r.path),
        ['/catalog/releases', '/me/discovery/picks', '/catalog/search']);
    expect(asked(wire).last.queryParameters,
        {'q': 'circuit', 'kind': 'all', 'limit': 20, 'offset': 0});
  });
  testWidgets('ready results paint on the first frame after a stable draft',
      (tester) async {
    final wire = CatalogWire((request) =>
        request.path == '/catalog/releases' ? page([album]) : page([song()]));
    await discover(tester, wire);
    final editor = find.byType(TextField);
    await tester.enterText(editor, 'sig');
    await tester.pump(const Duration(milliseconds: 30));
    expect(asked(wire), hasLength(2));
    await tester.enterText(editor, 'signal');
    // Let a fast response finish between frames. There should be no
    // intermediate frame with a placeholder for already accepted data.
    await tester.pump(const Duration(milliseconds: 70));
    expect(asked(wire), hasLength(3));
    expect(asked(wire).last.queryParameters['q'], 'signal');
    expect(find.text('Signal · Live'), findsOneWidget);
    await settleCatalog(tester);
    expect(asked(wire), hasLength(3));
  });
  testWidgets(
      'stable draft is debounced; late A, B, A and retired account cannot replace results',
      (tester) async {
    final old = Completer<ResponseBody>();
    var hits = 0;
    final wire = CatalogWire((o) {
      if (o.path == '/catalog/releases') return page([]);
      if (o.queryParameters['q'] == 'A' && hits++ == 0) return old.future;
      return page([song(title: 'Fresh')]);
    });
    await discover(tester, wire);
    final editor = find.byType(TextField);
    await tester.enterText(editor, 'A');
    await tester.pump(const Duration(milliseconds: 100));
    expect(asked(wire), hasLength(2));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(asked(wire), hasLength(3));
    await tester.enterText(editor, 'B');
    await tester.pump();
    expect(asked(wire).last.cancelToken!.isCancelled, isTrue);
    await type(tester, 'A');
    expect(find.text('Fresh · Live'), findsOneWidget);
    old.complete(page([song(title: 'Stale')]));
    await settleCatalog(tester);
    expect(find.text('Stale · Live'), findsNothing);
    expect(asked(wire), hasLength(4));
    wire.storage.beginAuthIntent();
    await settleCatalog(tester);
    expect(find.text('Fresh · Live'), findsNothing);
    expect(find.text('Sign in again'), findsOneWidget);
  });
  testWidgets(
      'typed tab is reused and overlapping pages advance by raw count; a new sequence requires a refresh',
      (tester) async {
    var tries = 0;
    final wire = CatalogWire((o) {
      if (o.path == '/catalog/releases') return page([]);
      if (o.queryParameters['kind'] == 'all') return page([artist, song()]);
      return switch (o.queryParameters['offset']) {
        0 => page([song()], more: true),
        1 => tries++ == 0
            ? jsonReply({}, 500)
            : page([song(), song(id: nextId, title: 'Echo', source: nextCopy)],
                more: true),
        _ => page([song(id: lastId, title: 'Later', source: lastCopy)],
            sequence: 43),
      };
    });
    await discover(tester, wire);
    await type(tester, 'signal');
    final first = tester.getTopLeft(find.text('Signal · Live'));
    await tester.tap(find.text('Songs'));
    await settleCatalog(tester);
    await tester.tap(find.text('Show more'));
    await settleCatalog(tester);
    expect(find.text('Signal · Live'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await settleCatalog(tester);
    expect(find.text('Signal · Live'), findsOneWidget);
    expect(find.text('Echo · Live'), findsOneWidget);
    await tester.tap(find.text('Show more'));
    await settleCatalog(tester);
    expect(find.text('Catalog updated'), findsOneWidget);
    expect(find.text('Later · Live'), findsNothing);
    await tester.tap(find.text('All'));
    await settleCatalog(tester);
    expect(tester.getTopLeft(find.text('Signal · Live')), first);
    await tester.tap(find.text('Songs'));
    await settleCatalog(tester);
    expect(asked(wire).skip(2).map((o) => o.queryParameters['offset']),
        [0, 0, 1, 1, 3]);
  });
  testWidgets(
      'artist scope, album group and explicit offer metadata use different identities',
      (tester) async {
    final wire = CatalogWire((o) {
      if (o.path == '/catalog/releases') return page([album]);
      if (o.path.endsWith('/offers')) {
        return jsonReply({
          'partial': false,
          'offers': [
            {'title': 'Voltage EP', 'sizeBytes': 1024, 'indexer': 'Local index'}
          ]
        });
      }
      if (o.queryParameters.containsKey('albumMbid')) {
        return page([song(source: null)]);
      }
      if (o.queryParameters.containsKey('artistMbid')) {
        return o.queryParameters['kind'] == 'album'
            ? page([album], offers: true)
            : page([song()]);
      }
      return page([artist]);
    });
    await discover(tester, wire);
    await tester.tap(find.text('Voltage'));
    await settleCatalog(tester);
    expect(find.text('Find release'), findsNothing);
    expect(asked(wire).last.queryParameters,
        {'albumMbid': albumId, 'kind': 'song', 'offset': 0, 'limit': 20});
    await tester.pageBack();
    await settleCatalog(tester);
    await type(tester, 'circuit');
    await tester.tap(find.text('Circuit · Montreal'));
    await settleCatalog(tester);
    expect(asked(wire).last.queryParameters['artistMbid'], artistId);
    await tester.enterText(find.byType(TextField), 'voltage');
    await tester.pump(const Duration(milliseconds: 200));
    await settleCatalog(tester);
    await tester.tap(find.text('Albums'));
    await settleCatalog(tester);
    expect(asked(wire).last.queryParameters, {
      'artistMbid': artistId,
      'q': 'voltage',
      'kind': 'album',
      'limit': 20,
      'offset': 0
    });
    await tester.tap(find.text('Voltage'));
    await settleCatalog(tester);
    expect(asked(wire).where((r) => r.path.endsWith('/offers')), isEmpty);
    await tester.tap(find.text('Find release'));
    await settleCatalog(tester);
    expect(asked(wire).last.path, '/catalog/release-groups/$albumId/offers');
    expect(find.text('Voltage EP'), findsOneWidget);
    expect(find.text('Local index · 1.0 KB'), findsOneWidget);
    await tester.pageBack();
    await settleCatalog(tester);
    await tester.pageBack();
    await settleCatalog(tester);
    expect(find.text('voltage'), findsOneWidget);
    expect(find.text('Voltage'), findsOneWidget);
    await tester.pageBack();
    await settleCatalog(tester);
    expect(find.text('Signal · Live'), findsOneWidget);
    expect(find.text('voltage'), findsNothing);
    await tester.pageBack();
    await settleCatalog(tester);
    expect(find.text('circuit'), findsOneWidget);
    expect(asked(wire).every((r) => r.method == 'GET'), isTrue);
  });
  testWidgets(
      'one recording owns linked and candidate copies; only Find more invokes lookup, rejection refetches local copies',
      (tester) async {
    const original = 'https://www.youtube.com/watch?v=X1Y2Z3A4B5c';
    const link = {
      'provider': 'youtube',
      'sourceId': nextCopy,
      'match': 'linked',
      'url': original,
      'canSave': false
    };
    const candidate = {
      'provider': 'soundcloud',
      'sourceId': lastCopy,
      'match': 'candidate',
      'url': 'https://soundcloud.com/studio/pulse',
      'uploadTitle': 'Signal on stage',
      'uploader': 'Festival channel',
      'durationMs': 130000,
      'canSave': false
    };
    final opened = <Uri>[];
    var rejected = false;
    final wire = CatalogWire((o) {
      if (o.path == '/catalog/releases') return page([]);
      if (o.path.endsWith('/reject')) {
        rejected = true;
        return jsonReply(
            {'mbid': songId, 'sourceId': copyId, 'rejected': true});
      }
      if (o.path.endsWith('/sources')) {
        final more = o.queryParameters['lookup'] == 'providers';
        return jsonReply({
          'recording': song(source: rejected ? null : copyId),
          'sources': [
            if (!rejected) authorized(copyId),
            link,
            if (more) candidate
          ],
          'partial': more,
          'hiddenSources': [
            if (rejected)
              {
                'sourceId': copyId,
                'rejectionId': lastId,
                'label': 'Catalog copy · demo'
              }
          ],
        });
      }
      if (o.path.endsWith('/restore')) {
        rejected = false;
        return jsonReply({
          'mbid': songId,
          'sourceId': copyId,
          'rejectionId': lastId,
          'rejected': false
        });
      }
      return page([song()]);
    });
    await discover(tester, wire, open: (url) async {
      opened.add(url);
      return true;
    });
    await type(tester, 'signal');
    await tester.tap(find.byTooltip('Sources'));
    await settleCatalog(tester);
    expect(asked(wire).last.queryParameters, isEmpty);
    expect(find.text('YouTube · Linked'), findsOneWidget);
    await tester.tap(find.byTooltip('Open YouTube'));
    await settleCatalog(tester);
    expect(opened.map((u) => u.toString()), [original]);
    expect(asked(wire), hasLength(4));
    await tester.tap(find.text('Find more'));
    await settleCatalog(tester);
    expect(find.text('SoundCloud · Possible match'), findsOneWidget);
    expect(find.textContaining('Signal on stage · Festival channel · 2:10'),
        findsOneWidget);
    expect(find.text('Some sources are unavailable'), findsOneWidget);
    expect(asked(wire).last.queryParameters, {'lookup': 'providers'});
    await tester.tap(find.byTooltip('Wrong version').first);
    await settleCatalog(tester);
    expect(asked(wire).where((o) => o.method == 'POST').single.data,
        {'sourceId': copyId});
    expect(asked(wire).last.path, '/catalog/recordings/$songId/sources');
    expect(asked(wire).last.queryParameters, isEmpty);
    expect(find.byTooltip('Keep in Library'), findsNothing);
    expect(find.text('YouTube · Linked'), findsOneWidget);
    await tester.pageBack();
    await settleCatalog(tester);
    expect(find.text('Signal · Live'), findsOneWidget);
    expect(find.byTooltip('Keep in Library'), findsNothing);
    await tester.tap(find.byTooltip('Sources'));
    await settleCatalog(tester);
    expect(find.text('Catalog copy · demo'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await settleCatalog(tester);
    expect(find.text('Catalog copy · demo'), findsNothing);
    expect(find.byTooltip('Keep in Library'), findsOneWidget);
    final writes = asked(wire).where((o) => o.method == 'POST');
    expect(writes.map((o) => o.path), [
      '/catalog/recordings/$songId/reject',
      '/catalog/recordings/$songId/restore'
    ]);
    expect(writes.last.data, {'sourceId': copyId, 'rejectionId': lastId});
    expect(asked(wire).where((o) => o.queryParameters.containsKey('lookup')),
        hasLength(1));
    expect(asked(wire).last.path, '/catalog/recordings/$songId/sources');
    await tester.pageBack();
    await settleCatalog(tester);
    expect(find.byTooltip('Keep in Library'), findsOneWidget);
  });
  testWidgets('old catalog says when it was refreshed and stays searchable',
      (tester) async {
    final wire = CatalogWire((o) => jsonReply({
          'sequence': 8,
          'asOf': '2020-01-02T05:06:07Z',
          'results': [if (o.path.endsWith('/releases')) album else song()],
          'hasMore': false,
        }));
    await discover(tester, wire);
    expect(find.text('Catalog as of 2020-01-02 UTC'), findsOneWidget);
    expect(find.text('Voltage'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'sig');
    await tester.pump(const Duration(milliseconds: 120));
    await settleCatalog(tester);
    expect(find.text('Signal · Live'), findsOneWidget);
    expect(find.text('Catalog as of 2020-01-02 UTC'), findsOneWidget);
    expect(asked(wire).map((o) => o.path),
        ['/catalog/releases', '/me/discovery/picks', '/catalog/search']);
  });
  for (final status in [200, 404, 503, 500]) {
    testWidgets(
        'a published snapshot never sends a $status search to other providers automatically',
        (tester) async {
      final wire = CatalogWire((o) => switch (o.path) {
            '/catalog/releases' => page([album]),
            '/catalog/search' =>
              status == 200 ? page([]) : jsonReply({}, status),
            _ => jsonReply({'query': 'rare', 'results': [], 'providers': []}),
          });
      await discover(tester, wire);
      await type(tester, 'rare');
      expect(asked(wire), hasLength(3));
      expect(find.text(status == 200 ? 'No matches' : 'Catalog unavailable'),
          findsOneWidget);
      await tester.tap(find.text('Other uploads'));
      await settleCatalog(tester);
      expect(asked(wire).last.path, '/discovery/search');
      expect(asked(wire).last.queryParameters['q'], 'rare');
      expect(find.text('Back to catalog'), findsOneWidget);
    });
  }
  testWidgets('a temporary outage never sends the first query to providers',
      (tester) async {
    final wire = CatalogWire((o) => jsonReply({}, 503));
    await discover(tester, wire);
    await type(tester, 'rare');
    expect(asked(wire).map((o) => o.path),
        ['/catalog/releases', '/me/discovery/picks', '/catalog/search']);
    expect(find.text('Catalog unavailable'), findsOneWidget);
    expect(find.text('Other uploads'), findsOneWidget);
  });
  for (final bad in ['empty', 'other', 'proxy', 'oversized']) {
    testWidgets('an unrelated $bad 404 never forwards the first query',
        (tester) async {
      final wire = CatalogWire((o) => switch (bad) {
            'other' => jsonReply({'code': 'NOT_FOUND'}, 404),
            'proxy' =>
              ResponseBody.fromString('404 page not found\n', 404, headers: {
                'content-type': ['text/plain']
              }),
            'oversized' => jsonReply(
                {'code': 'CATALOG_NOT_PUBLISHED', 'message': 'x' * 512}, 404),
            _ => jsonReply({}, 404),
          });
      await discover(tester, wire);
      await type(tester, 'rare');
      expect(asked(wire).map((o) => o.path),
          ['/catalog/releases', '/me/discovery/picks', '/catalog/search']);
      expect(find.text('Catalog unavailable'), findsOneWidget);
      expect(find.text('Other uploads'), findsOneWidget);
    });
  }
  const originalSession = '11111111-1111-4111-8111-111111111111';
  const retrySession = '22222222-2222-4222-8222-222222222222';

  Future<void> expectSongChoice(
      WidgetTester tester, CatalogWire wire, String sessionId) async {
    final choices = asked(wire).where((r) => r.path == '/source-selections');
    expect(choices, isEmpty);
    await tester.tap(find.byIcon(Icons.queue_music));
    await settleCatalog(tester);
    expect(choices.single.method, 'POST');
    expect(choices.single.data, {
      'sessionId': sessionId,
      'candidateId': 'youtube:rare',
      'action': 'selected',
    });
  }

  for (final tab in ['artist', 'album']) {
    testWidgets('legacy $tab outage retries only metadata and keeps songs',
        (tester) async {
      var attempts = 0;
      final wire = CatalogWire((o) {
        if (o.path == '/me/discovery/picks') return oldCatalogRoute();
        if (o.path == '/downloads') return jsonReply({'jobs': []});
        if (o.path.startsWith('/catalog/')) {
          return jsonReply({'code': 'CATALOG_NOT_PUBLISHED'}, 404);
        }
        if (o.path == '/source-selections') return jsonReply({}, 409);
        if (++attempts == 2) return jsonReply({}, 503);
        return jsonReply({
          'query': 'rare',
          'selectionSessionId': attempts == 1 ? originalSession : retrySession,
          'selectionExpiresAt': '2099-01-01T00:00:00Z',
          if (attempts == 3 && tab == 'album')
            'sections': [
              {
                'kind': 'albums',
                'items': [
                  {'kind': 'album', 'id': albumId, 'title': 'Rare edition'},
                ],
              },
            ],
          if (attempts == 1)
            'results': [
              {
                'candidateId': 'youtube:rare',
                'provider': 'youtube',
                'sourceId': 'rare',
                'sourceUrl': 'https://youtube.com/watch?v=rare',
                'title': 'Rare recording',
                'downloadable': true,
              }
            ],
          'providers': [
            if (attempts == 1) {'provider': 'youtube', 'status': 'ok'},
            {
              'provider': 'musicbrainz',
              'status': attempts == 1 ? 'timeout' : 'ok'
            },
          ],
        });
      });
      await discover(tester, wire);
      await type(tester, 'rare');
      expect(find.text('Rare recording'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('search_result_tab_$tab')));
      await settleCatalog(tester);
      expect(find.text('No $tab matches'), findsNothing);
      expect(attempts, 1);
      for (final attempt in [2, 3]) {
        expect(
            find.text(
                '${tab == 'artist' ? 'Artist' : 'Album'} search unavailable'),
            findsOneWidget);
        await tester.tap(find.text('Retry'));
        await settleCatalog(tester);
        expect(attempts, attempt);
        expect(asked(wire).last.path, '/discovery/search');
        expect(asked(wire).last.queryParameters,
            {'q': 'rare', 'limit': 12, 'providers': 'musicbrainz'});
      }
      expect(find.text(tab == 'album' ? 'Rare edition' : 'No artist matches'),
          findsOneWidget);
      expect(find.text('Retry'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('search_result_tab_song')));
      await settleCatalog(tester);
      expect(find.text('Rare recording'), findsOneWidget);
      expect(find.text('2/2 sources available'), findsOneWidget);
      await expectSongChoice(tester, wire, originalSession);
    });
  }

  for (final tab in ['artist', 'album']) {
    testWidgets('a song metadata timeout does not fail an empty $tab search',
        (tester) async {
      final wire = CatalogWire((request) {
        if (request.path.startsWith('/catalog/')) {
          return jsonReply({'code': 'CATALOG_NOT_PUBLISHED'}, 404);
        }
        return jsonReply({
          'query': 'rare',
          'results': [
            {
              'candidateId': 'youtube:rare',
              'provider': 'youtube',
              'sourceId': 'rare',
              'sourceUrl': 'https://youtube.com/watch?v=rare',
              'title': 'Rare recording',
              'downloadable': true,
            }
          ],
          'providers': [
            {'provider': 'youtube', 'status': 'ok'},
            {
              'provider': 'musicbrainz',
              'status': 'timeout',
              'error': {
                'failedSections': ['tracks'],
              },
            },
          ],
        });
      });
      await discover(tester, wire);
      await type(tester, 'rare');
      await tester.tap(find.byKey(ValueKey('search_result_tab_$tab')));
      await settleCatalog(tester);
      expect(find.text('No $tab matches'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
    });
  }

  testWidgets('failed song provider retries without dropping the album',
      (tester) async {
    var attempts = 0;
    final wire = CatalogWire((o) {
      if (o.path == '/me/discovery/picks') return oldCatalogRoute();
      if (o.path == '/downloads') return jsonReply({'jobs': []});
      if (o.path.startsWith('/catalog/')) {
        return jsonReply({'code': 'CATALOG_NOT_PUBLISHED'}, 404);
      }
      if (o.path == '/source-selections') return jsonReply({}, 409);
      attempts++;
      if (attempts == 2) return jsonReply({}, 503);
      return jsonReply({
        'query': 'rare',
        'selectionSessionId': attempts == 1 ? originalSession : retrySession,
        'selectionExpiresAt': '2099-01-01T00:00:00Z',
        if (attempts == 1)
          'sections': [
            {
              'kind': 'albums',
              'items': [
                {'kind': 'album', 'id': albumId, 'title': 'Rare edition'},
              ],
            },
          ],
        if (attempts == 3)
          'results': [
            {
              'candidateId': 'youtube:rare',
              'provider': 'youtube',
              'sourceId': 'rare',
              'sourceUrl': 'https://youtube.com/watch?v=rare',
              'title': 'Rare recording',
              'downloadable': true,
            },
          ],
        'providers': [
          if (attempts == 1) ...[
            {'provider': 'musicbrainz', 'status': 'ok'},
            {'provider': 'soundcloud', 'status': 'ok'},
          ],
          {'provider': 'youtube', 'status': attempts == 1 ? 'timeout' : 'ok'},
        ],
      });
    });
    await discover(tester, wire);
    await type(tester, 'rare');
    for (final attempt in [2, 3]) {
      expect(find.text('No downloadable sources'), findsNothing);
      expect(find.text('Song search unavailable'), findsOneWidget);
      await tester.tap(find.text('Retry'));
      await settleCatalog(tester);
      expect(attempts, attempt);
      expect(asked(wire).last.queryParameters,
          {'q': 'rare', 'limit': 12, 'providers': 'youtube'});
    }
    expect(find.text('Rare recording'), findsOneWidget);
    expect(find.text('3/3 sources available'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('search_result_tab_album')));
    await settleCatalog(tester);
    expect(find.text('Rare edition'), findsOneWidget);
    expect(attempts, 3);
    await tester.tap(find.byKey(const ValueKey('search_result_tab_song')));
    await settleCatalog(tester);
    await expectSongChoice(tester, wire, retrySession);
  });

  for (final failure in ['503', 'timeout']) {
    testWidgets('legacy $failure is not a successful empty search',
        (tester) async {
      var failed = false;
      final wire = CatalogWire((o) {
        if (o.path == '/me/discovery/picks') return oldCatalogRoute();
        if (o.path == '/downloads') return jsonReply({'jobs': []});
        if (o.path.startsWith('/catalog/')) {
          return jsonReply({'code': 'CATALOG_NOT_PUBLISHED'}, 404);
        }
        if (failed) return jsonReply({'query': 'rare', 'results': []});
        failed = true;
        if (failure == 'timeout') {
          throw DioException(
              requestOptions: o, type: DioExceptionType.receiveTimeout);
        }
        return jsonReply({'message': 'Search unavailable'}, 503);
      });
      await discover(tester, wire);
      await type(tester, 'rare');
      expect(find.text('Retry'), findsOneWidget);
      expect(find.text('No results'), findsNothing);
      await tester.tap(find.text('Retry'));
      await settleCatalog(tester);
      expect(asked(wire).last.queryParameters,
          asked(wire).elementAt(3).queryParameters);
      expect(find.text('Retry'), findsNothing);
      expect(find.text('No results'), findsOneWidget);
    });
  }

  testWidgets('an absent catalog keeps uploads and rechecks the next query',
      (tester) async {
    var indexed = false;
    final wire = CatalogWire((o) => o.path.startsWith('/catalog/')
        ? (indexed
            ? page([song()])
            : jsonReply({'code': 'CATALOG_NOT_PUBLISHED'}, 404))
        : jsonReply({'query': 'old', 'results': [], 'providers': []}));
    await discover(tester, wire);
    await type(tester, 'old');
    expect(find.text('External search · No local catalog'), findsOneWidget);
    expect(find.textContaining('Catalog unavailable'), findsNothing);
    expect(asked(wire).last.path, '/discovery/search');
    indexed = true;
    await type(tester, 'new');
    expect(find.textContaining('External search'), findsNothing);
    expect(find.text('Signal · Live'), findsOneWidget);
    expect(
        asked(wire).where((r) => r.path == '/discovery/search'), hasLength(1));
  });
  testWidgets(
      'normal and compact media cells touch at full height with a single square artwork column',
      (tester) async {
    final wire = CatalogWire((o) =>
        o.path == '/catalog/releases' ? page([]) : page([song(), album]));
    await discover(tester, wire);
    await type(tester, 'circuit');
    for (final width in [1440.0, 1200.0, 960.0, 360.0]) {
      tester.view.physicalSize = Size(width, 740);
      await settleCatalog(tester);
      final list = find.byType(SongListItem);
      final first = tester.getRect(list.first),
          second = tester.getRect(list.last);
      expect(first.bottom, second.top);
      expect(first.width, width);
      expect(first.left, 0);
      final square = find
          .descendant(of: list.first, matching: find.byType(ColoredBox))
          .first;
      expect(tester.getRect(square),
          Rect.fromLTWH(0, first.top, first.height, first.height));
      expect(tester.takeException(), isNull);
    }
  });
}
