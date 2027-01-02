import 'dart:async';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'catalog_discover_test.dart' show discover, type;
import 'catalog_journey_test.dart' show finish, mount;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

final ref = '${'ab' * 32}.${'cd' * 8}';
final snapshot = {...song(source: null), 'indexRef': ref};
const listing = {
  'format': 'flac',
  'sizeBytes': 23177123,
  'durationMs': 183000,
  'sampleRateHz': 44100,
  'bitDepth': 16
};
const peers = {
  'recordingMbid': songId,
  'searchId': lastId,
  'partial': false,
  'listings': [listing]
};
ResponseBody absent() => jsonReply({'code': 'CATALOG_NOT_PUBLISHED'}, 404)
  ..headers['x-soundq-sources'] = ['recordings'];
ResponseBody sources({bool published = false}) => jsonReply({
      'recording': published ? song() : snapshot,
      'partial': false,
      'soulseekSearchId': lastId,
      'sources': [
        {
          'provider': 'library',
          'match': 'owned',
          'sourceId': nextCopy,
          'trackId': 45,
          'canSave': false,
          'audio': {
            'format': 'mp3',
            'origin': 'youtube',
            'durationMs': 185000,
            'bitrateKbps': 256,
            'sampleRateHz': 48000,
            'sizeBytes': 5242880
          }
        },
        if (published)
          {
            ...authorized(copyId),
            'audio': {
              'format': 'opus',
              'origin': 'catalog',
              'durationMs': 184000
            }
          },
        {
          'provider': 'youtube',
          'match': 'linked',
          'sourceId': lastCopy,
          'url': 'https://www.youtube.com/watch?v=abcdefghijk',
          'canSave': false,
          'audio': listing
        }
      ]
    });
Future<void> tap(WidgetTester tester, String text) async {
  await tester.tap(find.text(text));
  await settleCatalog(tester);
}

Future<void> openPublished(WidgetTester tester, CatalogWire wire) async {
  await discover(tester, wire);
  await type(tester, 'signal');
  await tester.tap(find.byTooltip('Sources'));
  await settleCatalog(tester);
}

CatalogWire published(FutureOr<ResponseBody> Function() reply) =>
    CatalogWire((o) {
      if (o.path.endsWith('/soulseek')) return reply();
      if (o.path.endsWith('/sources')) return sources(published: true);
      return page(o.path.endsWith('/search') ? [song()] : []);
    });
void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });
  testWidgets(
      'a local pick opens its exact recording before any provider search',
      (tester) async {
    const picks = '/me/discovery/picks';
    const selected = '/catalog/recordings/$songId';
    final f = CatalogPlaybackFixture(
        override: (o) => switch (o.path) {
              '/catalog/releases' => absent(),
              picks => jsonReply({
                  'revision': nextId,
                  'source': 'index',
                  'status': 'ready',
                  'indexAsOf': '2026-12-28T00:01:02Z',
                  'indexRefs': {songId: ref},
                  'songs': [song(source: null)],
                  'releases': []
                }),
              '$selected/sources' => sources(),
              '$selected/soulseek' => jsonReply(peers),
              _ => null,
            });
    await mount(tester, f, width: 960);
    try {
      expect(find.text('For you'), findsOneWidget);
      expect(find.byTooltip('Start discovery radio'), findsNothing);
      await tap(tester, 'Signal · Live');
      expect(find.text('Search Soulseek'), findsOneWidget);
      expect(
          f.wire.requests.map((o) => o.path),
          unorderedEquals([
            '/catalog/releases',
            picks,
            // What this account is adding itself.
            '/downloads',
            '$selected/sources'
          ]));
      expect(f.wire.requests.last.queryParameters, {'indexRef': ref});
      await tap(tester, 'Search Soulseek');
      expect(f.wire.requests.last.data, {'searchId': lastId, 'indexRef': ref});
      expect(find.text('FLAC'), findsOneWidget);
      expect(f.loads, isEmpty);
    } finally {
      await finish(tester, f);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('a late Live reply cannot change the Studio pick after Back',
      (tester) async {
    final lateLive = Completer<ResponseBody>();
    final studioRef = '${'ab' * 32}.0000000000000002';
    final studio = {...song(id: nextId, source: null), 'version': 'Studio'};
    const livePath = '/catalog/recordings/$songId/sources';
    const studioPath = '/catalog/recordings/$nextId/sources';
    final f = CatalogPlaybackFixture(
        override: (o) async => switch (o.path) {
              '/catalog/releases' => absent(),
              '/me/discovery/picks' => jsonReply({
                  'revision': lastId,
                  'source': 'index',
                  'status': 'ready',
                  'indexAsOf': '2026-12-28T00:01:02Z',
                  'indexRefs': {songId: ref, nextId: studioRef},
                  'songs': [song(source: null), studio],
                  'releases': []
                }),
              livePath =>
                lateLive.isCompleted ? sources() : await lateLive.future,
              studioPath => copies({...studio, 'indexRef': studioRef}, []),
              _ => jsonReply({}, 503),
            });
    await mount(tester, f, width: 960);
    try {
      await tester.tap(find.text('Signal · Live'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(f.wire.requests.last.path, livePath);
      expect(find.byType(LinearProgressIndicator), findsWidgets);
      await tester.pageBack();
      await settleCatalog(tester);
      await tap(tester, 'Signal · Studio');
      expect(f.wire.requests.last.path, studioPath);
      expect(f.wire.requests.last.queryParameters, {'indexRef': studioRef});
      expect(find.text('No sources found'), findsOneWidget);
      lateLive.complete(sources());
      await settleCatalog(tester);
      expect(find.text('Signal · Studio'), findsOneWidget);
      expect(find.text('No sources found'), findsOneWidget);
      expect(find.textContaining('256 kbps'), findsNothing);
      expect(find.text('Search Soulseek'), findsNothing);
      await tester.pageBack();
      await settleCatalog(tester);
      await tap(tester, 'Signal · Live');
      expect(find.textContaining('256 kbps'), findsOneWidget);
      expect(find.text('Search Soulseek'), findsOneWidget);
      expect(find.text('No sources found'), findsNothing);
      expect(
          f.wire.requests
              .map((o) => o.path)
              .where((path) => path != '/downloads')
              .skip(2),
          [livePath, studioPath, livePath]);
      expect(f.loads, isEmpty);
    } finally {
      await finish(tester, f);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
      'offers stay hidden without the page flag, and snapshots cannot grant account actions',
      (tester) async {
    final wire = CatalogWire((o) => switch (o.path) {
          '/catalog/releases' || '/catalog/search' => absent(),
          '/catalog/source-search' => page([snapshot]),
          '/catalog/recordings/$songId/sources' =>
            copies({...snapshot, 'indexRef': '${'ed' * 32}.${'cd' * 8}'}, []),
          _ => jsonReply({}, 503),
        });
    await discover(tester, wire);
    await type(tester, 'signal');
    await tap(tester, 'Find recordings');
    expect(find.text('Albums'), findsNothing);
    await tap(tester, 'Signal · Live');
    expect(find.text('Could not load sources'), findsOneWidget);
    expect(find.text('Search Soulseek'), findsNothing);
  });
  test('require both a server capability and an unpublished JSON response',
      () async {
    late ResponseBody reply;
    final wire = CatalogWire((o) => reply);
    final api = CatalogApi(wire.api);
    for (reply in [
      oldCatalogRoute()..headers['x-soundq-sources'] = ['recordings'],
      jsonReply({'code': 'CATALOG_NOT_PUBLISHED'}, 404),
      jsonReply({}, 404)..headers['x-soundq-sources'] = ['recordings']
    ]) {
      await expectLater(api.browse(query: 'signal'), throwsA(anything));
      expect(api.recordingsEnabled, isFalse);
    }
    reply = absent()..headers['x-soundq-sources'] = ['rss, recordings'];
    await expectLater(api.browse(query: 'signal'), throwsA(anything));
    expect(api.recordingsEnabled, isTrue);
    expect(api.podcastsConfigured.value, isTrue);
    Future<CatalogPage> search() => api.sourceSearch('signal',
        kind: CatalogKind.song,
        offset: 0,
        current: () => true,
        cancel: CancelToken());
    for (final row in [
      song(source: null),
      {...snapshot, 'indexRef': '123'},
      {...snapshot, 'indexRef': 9},
      {...snapshot, 'trackId': 45},
      {...snapshot, 'sourceId': copyId}
    ]) {
      reply = page([row]);
      await expectLater(search(), throwsA(anything));
    }
    reply = page([snapshot]);
    final songEntry = (await search()).results.single;
    reply = sources();
    final selection = (await api.sources(songEntry)).sources.first.selection!;
    expect(selection.trackId, 45);
    expect(selection.indexRef, ref);
    reply = libraryTrack(45);
    expect((await api.ownedTrack(selection, current: () => true)).id, 45);
    await expectLater(
        api.radio(seed: selection, current: () => true), throwsA(anything));
    expect(wire.requests.where((o) => o.method == 'POST'), isEmpty);
  });
  testWidgets(
      'unpublished index survives live outage and keeps recordings and release offers separate',
      (tester) async {
    final wire = CatalogWire((o) => switch (o.path) {
          '/catalog/releases' || '/catalog/search' => absent(),
          '/catalog/source-search' => page(
              o.queryParameters['kind'] == 'album'
                  ? [
                      {...album, 'indexRef': ref}
                    ]
                  : [snapshot, snapshot],
              offers: true),
          '/catalog/recordings/$songId/sources' => sources(),
          '/catalog/recordings/$songId/soulseek' => jsonReply(peers),
          '/catalog/release-groups/$albumId/offers' => jsonReply({
              'partial': false,
              'offers': [
                {
                  'title': 'Voltage Deluxe',
                  'indexer': 'Archive',
                  'sizeBytes': 98765432
                }
              ]
            }),
          _ => jsonReply({}, 503)
        });
    await discover(tester, wire);
    expect(find.text('Find recordings'), findsNothing);
    await type(tester, 'signal');
    expect(wire.requests.last.path, '/discovery/search');
    await tap(tester, 'Find recordings');
    expect(wire.requests.last.queryParameters,
        {'q': 'signal', 'kind': 'song', 'limit': 20, 'offset': 0});
    expect(find.byTooltip('Start discovery radio'), findsNothing);
    await tap(tester, 'Signal · Live');
    expect(wire.requests.last.queryParameters, {'indexRef': ref});
    expect(
        find.textContaining(
            'YouTube · MP3 · 256 kbps · 48 kHz · 5.2 MB · 3:05'),
        findsOneWidget);
    expect(find.textContaining('0:02'), findsNothing);
    expect(find.byTooltip('Wrong version'), findsNothing);
    expect(find.byTooltip('Keep in Library'), findsNothing);
    expect(find.textContaining('artist and title'), findsOneWidget);
    await tap(tester, 'Find more');
    expect(wire.requests.last.queryParameters,
        {'indexRef': ref, 'lookup': 'providers'});
    expect(wire.requests.where((o) => o.method == 'POST'), isEmpty);
    await tap(tester, 'Search Soulseek');
    final post = wire.requests.where((o) => o.method == 'POST').single;
    expect(post.data, {'searchId': lastId, 'indexRef': ref});
    expect(post.queryParameters, isEmpty);
    expect(find.textContaining('Reported by peers'), findsOneWidget);
    expect(find.textContaining('3:03 · 16-bit · 44.1 kHz · 23 MB'),
        findsOneWidget);
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    await tap(tester, 'FLAC');
    expect(wire.requests.last, same(post));
    await tester.pageBack();
    await settleCatalog(tester);
    await tap(tester, 'Albums');
    expect(wire.requests.last.queryParameters['kind'], 'album');
    expect(find.textContaining('to Prowlarr'), findsOneWidget);
    await tap(tester, 'Find release');
    expect(wire.requests.last.queryParameters, {'indexRef': ref});
    expect(find.text('Voltage Deluxe'), findsOneWidget);
    expect(find.text('Archive · 99 MB'), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow), findsNothing);
  });
  testWidgets(
      'published copy, explicit peer search, stale refresh, outage and partial are distinct',
      (tester) async {
    final replies = [
      jsonReply({}, 409),
      jsonReply({}, 503),
      jsonReply({...peers, 'partial': true, 'listings': []}),
      jsonReply({...peers, 'listings': []})
    ];
    final wire = published(() => replies.removeAt(0));
    await openPublished(tester, wire);
    expect(find.textContaining('OPUS · 3:04'), findsOneWidget);
    await tap(tester, 'Search Soulseek');
    expect(wire.requests.last.data, {'searchId': lastId});
    await tap(tester, 'Refresh sources');
    expect(wire.requests.last.method, 'GET');
    expect(wire.requests.last.queryParameters, isEmpty);
    await tap(tester, 'Search Soulseek');
    expect(find.text('Soulseek unavailable'), findsOneWidget);
    await tap(tester, 'Search Soulseek');
    expect(find.text('Partial Soulseek results'), findsOneWidget);
    expect(find.text('No Soulseek matches'), findsNothing);
    await tap(tester, 'Search Soulseek');
    expect(find.text('No Soulseek matches'), findsOneWidget);
    expect(wire.requests.where((o) => o.method == 'POST'), hasLength(4));
  });
  for (final retire in ['back', 'account', 'replacement']) {
    testWidgets('peer lookup cancels on $retire and drops a late reply',
        (tester) async {
      final held = Completer<ResponseBody>();
      final wire = published(() => held.future);
      await openPublished(tester, wire);
      await tester.tap(find.text('Search Soulseek'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 10));
      final post = wire.requests.last;
      expect(post.method, 'POST');
      expect(find.byTooltip('Open YouTube'), findsOneWidget);
      switch (retire) {
        case 'back':
          await tester.pageBack();
          break;
        case 'account':
          await wire.storage
              .saveTokens(accessToken: 'catalog-fixture', refreshToken: 'same');
          break;
        default:
          await tester.tap(find.text('Find more'));
      }
      await tester.pump();
      expect(post.cancelToken!.isCancelled, isTrue);
      held.complete(jsonReply(peers));
      await settleCatalog(tester);
      expect(find.text('FLAC'), findsNothing);
      expect(wire.requests.where((r) => r.method == 'POST'), hasLength(1));
    });
  }
  test(
      'rejects mismatched, duplicate and oversized listings and never retries 401',
      () async {
    final cases = [
      for (final invalid in [
        {...peers, 'searchId': copyId},
        {...peers, 'recordingMbid': copyId},
        {
          ...peers,
          'listings': [listing, listing]
        },
        {
          ...peers,
          'listings': List.generate(25, (n) => {...listing, 'sizeBytes': n + 1})
        },
        for (final bad in [
          {'sizeBytes': 0},
          {'sizeBytes': 1099511627777},
          {'format': 'exe'},
          {'durationMs': 86400001},
          {'bitrateKbps': 20001},
          {'sampleRateHz': 768001},
          {'bitDepth': 65}
        ])
          {
            ...peers,
            'listings': [
              {...listing, ...bad}
            ]
          }
      ])
        jsonReply(invalid),
      jsonReply({}, 401)
    ];
    late ResponseBody reply;
    final wire = published(() => reply);
    final api = CatalogApi(wire.api);
    final entry = (await api.browse(query: 'signal')).results.single;
    final result = await api.sources(entry);
    for (reply in cases) {
      await expectLater(
          api.searchSoulseek(result,
              current: () => true, cancel: CancelToken()),
          throwsA(anything));
    }
    expect(wire.requests.where((o) => o.method == 'POST'),
        hasLength(cases.length));
  });
}
