import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:open_music_player/app/theme.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/core/audio/playback_context.dart';
import 'package:open_music_player/core/audio/playback_session.dart'
    show PlaybackSnapshot;
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/features/discovery/discover_navigation.dart';
import 'package:open_music_player/features/discovery/discover_widgets.dart';
import 'package:open_music_player/features/search/search_screen.dart';
import 'package:open_music_player/providers/queue_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'catalog_fixture.dart';
import 'mock_dio_client.dart';

// Public MusicBrainz identities, checked 2027-01-02.
const kiiikiii = 'bdbc7927-6ff5-4a64-a2dd-9756323008e1';
const whyGroup = '6555cfde-b3c4-45f9-9c9c-3e7dffe3eff6';
const whyEdition = '2025d2a5-4cc6-4f17-aedf-39a8823cb398';
const whyCd = 'e25de900-626f-4e69-b31b-3c8ad2d13bbf';
const popOff = '04894c82-6127-463c-85d2-e3ef9965c513';
String uuid(int n) => '00000000-0000-4000-8000-${'$n'.padLeft(12, '0')}';

const whyTracks = [
  ('a62c6981-a72a-4eea-b81d-b3b082eed48c', 'Ever2Late!', 152597),
  ('6b40f472-325f-4f6b-ae5a-43e010866c21', 'Hey Hi', 170654),
  (popOff, 'Pop Off Pop Off', 141285),
  ('0bb3a5d7-d0da-4062-af6c-43d6caedf805', 'SWEET SOUR', 177396),
  (
    '0d67f132-8d04-4f92-9883-bca891eca3f8',
    'Candy Pink Magic Hole Flip Phone',
    166150
  ),
  ('5dc1e2b7-2d62-45d8-9442-5fa07f777572', 'Blue Hour', 129605),
];

Map<String, dynamic> musicSong(String title,
        {String? id,
        String artist = 'KiiiKiii',
        String artistMbid = kiiikiii,
        String? album,
        String? group,
        String version = '',
        int? ms,
        int? trackId,
        Map<String, dynamic> more = const {}}) =>
    {
      'kind': 'song',
      'mbid': id ?? uuid(title.hashCode % 1000000),
      'title': title,
      'artist': artist,
      'artistMbids': [artistMbid],
      'version': version,
      if (album != null) 'album': album,
      if (group != null) ...{'albumMbid': group, 'coverGroupMbid': group},
      if (ms != null) 'durationMs': ms,
      if (trackId != null) 'trackId': trackId,
      ...more,
    };
Map<String, dynamic> musicAlbum(String title,
        {String? id,
        String artist = 'KiiiKiii',
        String artistMbid = kiiikiii,
        String? type,
        String? date,
        bool cover = true}) =>
    {
      'kind': 'album',
      'mbid': id ?? uuid(title.hashCode % 1000000),
      'title': title,
      'artist': artist,
      'artistMbids': [artistMbid],
      'version': '',
      if (date != null) 'releaseDate': date,
      if (type != null) 'releaseType': type,
      if (cover) 'coverGroupMbid': id ?? uuid(title.hashCode % 1000000),
    };
Map<String, dynamic> musicArtist(String name,
        {String? id, String about = ''}) =>
    {
      'kind': 'artist',
      'mbid': id ?? uuid(name.hashCode % 1000000),
      'title': name,
      'version': about,
    };
Map<String, dynamic> popOffRow({int? trackId}) => musicSong('Pop Off Pop Off',
    id: popOff,
    album: 'WhyKiiiKiii',
    group: whyGroup,
    ms: 141285,
    trackId: trackId,
    more: {'indexRef': '${'a' * 64}.${'b' * 16}'});

ResponseBody music(List<Map<String, dynamic>> results,
        {String source = 'index',
        String match = 'strong',
        bool live = true,
        bool partial = false,
        bool more = false}) =>
    jsonReply({
      'source': source,
      if (source == 'index') 'asOf': '2026-12-29T00:25:59Z',
      'match': results.isEmpty ? 'none' : match,
      'liveAvailable': live,
      'partial': partial,
      'hasMore': more,
      'results': results,
    });

/// As the server answers, including the error shape of a busy MusicBrainz.
ResponseBody refusal(int status, String code) => jsonReply({
      'error': {'code': code, 'message': 'fixture'}
    }, status);

Map<String, dynamic> edition(String id,
        {String date = '2026-08-10',
        String country = 'XW',
        List<String> formats = const ['Digital Media'],
        String note = '',
        int discs = 1,
        int tracks = 6}) =>
    {
      'releaseMbid': id,
      'date': date,
      'country': country,
      'formats': formats,
      'disambiguation': note,
      'discCount': discs,
      'trackCount': tracks,
    };
ResponseBody release(
        {String id = whyEdition,
        List<Map<String, dynamic>>? editions,
        List<Map<String, dynamic>>? tracks,
        Map<String, int> saved = const {},
        int? count,
        bool truncated = false}) =>
    jsonReply({
      'releaseGroupMbid': whyGroup,
      'title': 'WhyKiiiKiii',
      'artist': 'KiiiKiii',
      'artistCredits': [
        {'mbid': kiiikiii, 'name': 'KiiiKiii'}
      ],
      'releaseType': 'EP',
      'releaseDate': '2026-08-10',
      'edition': edition(id, tracks: count ?? 6),
      'editions': editions ??
          [
            edition(whyEdition),
            edition(whyCd, country: 'KR', formats: ['CD'])
          ],
      'editionsTruncated': truncated,
      'tracks': tracks ??
          [
            for (final (i, (mbid, title, ms)) in whyTracks.indexed)
              {
                'disc': 1,
                'position': i + 1,
                'number': '${i + 1}',
                'kind': 'track',
                'title': title,
                'artist': 'KiiiKiii',
                'recordingMbid': mbid,
                'durationMs': ms,
                if (saved[mbid] case final track?) 'trackId': track,
              }
          ],
    });

/// Discover inside a shell that keeps the player mounted, as the app has it.
class DiscoverBench {
  DiscoverBench(this.wire, this.playback);
  final CatalogWire wire;
  final RecordedPlayback playback;
  late final GoRouter router = GoRouter(initialLocation: '/search', routes: [
    ShellRoute(builder: (_, __, child) => child, routes: [
      GoRoute(
          path: '/search',
          pageBuilder: (_, __) => NoTransitionPage(
                  child: SearchScreen(externalUrlLauncher: (uri) async {
                opened.add(uri);
                return true;
              }))),
      ...discoverRoutes(),
    ])
  ]);
  final opened = <Uri>[];

  /// The page on top, which the browser's address does not show.
  String get place {
    final config = router.routerDelegate.currentConfiguration;
    RouteMatchBase match = config.matches.last;
    while (match is ShellRouteMatch) {
      match = match.matches.last;
    }
    return match is ImperativeRouteMatch
        ? match.matches.uri.path
        : config.uri.path;
  }

  Iterable<RequestOptions> asked(String path) =>
      wire.requests.where((request) => request.path == path);
  Iterable<RequestOptions> get musicRequests => asked('/discover/music');
  Iterable<RequestOptions> get uploadRequests => wire.requests.where((r) =>
      r.path.startsWith('/discovery/') ||
      r.path.endsWith('/uploads') ||
      r.path.endsWith('/add'));
}

/// Says what would have played. Nothing here makes a sound.
class RecordedPlayback extends Fake implements PlaybackState {
  final calls = <String>[];
  final _changes = ChangeNotifier();
  @override
  final snapshot = PlaybackSnapshot.empty();
  @override
  Future<void> playTrack(Map<String, dynamic> track) async =>
      calls.add('play ${track['id']} ${track['title']}');
  @override
  Future<void> playQueue(List<Map<String, dynamic>> tracks,
          {int startIndex = 0, PlaybackContext? context}) async =>
      calls.add('queue ${tracks.map((track) => track['id']).join(',')}');
  @override
  Future<void> playNext(Map<String, dynamic> track) async =>
      calls.add('next ${track['id']}');
  @override
  Future<bool> playCatalogSong(CatalogEntry song,
      {required bool Function() current}) async {
    calls.add('catalog ${song.mbid}');
    return true;
  }

  @override
  void addListener(VoidCallback listener) => _changes.addListener(listener);
  @override
  void removeListener(VoidCallback listener) =>
      _changes.removeListener(listener);
}

const phone = Size(360, 800), desktop = Size(1440, 900);

Future<DiscoverBench> openDiscover(
    WidgetTester tester, FutureOr<ResponseBody> Function(RequestOptions) reply,
    {Size size = phone,
    FutureOr<ResponseBody> Function(RequestOptions)? podcasts,
    RecordedPlayback? playback,
    double textScale = 1,
    Brightness brightness = Brightness.dark}) async {
  SharedPreferences.setMockInitialValues({});
  DiscoverCover.forgetMissing();
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  FutureOr<ResponseBody> answer(RequestOptions request) =>
      request.path == '/catalog/releases' || request.path == '/catalog/search'
          ? jsonReply({'code': 'CATALOG_NOT_PUBLISHED'}, 404)
          : reply(request);
  final wire = CatalogWire(answer, podcasts: podcasts, discover: reply);
  final bench = DiscoverBench(wire, playback ?? RecordedPlayback());
  addTearDown(bench.router.dispose);
  await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<ApiClient>.value(value: wire.api),
        ChangeNotifierProvider<QueueProvider>(
            create: (_) => QueueProvider(EmptyQueueApiClient())),
        ListenableProvider<PlaybackState>.value(value: bench.playback),
      ],
      child: MaterialApp.router(
          theme: brightness == Brightness.dark
              ? AppTheme.darkTheme
              : AppTheme.lightTheme,
          builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(textScale)),
              child: child!),
          routerConfig: bench.router)));
  await rest(tester);
  return bench;
}

/// Lets requests and short waits finish. Loading rows pulse for as long as
/// they show, so a held request never settles.
Future<void> rest(WidgetTester tester, [int ms = 700]) async {
  for (var at = 0; at < ms; at += 50) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> searchMusic(WidgetTester tester, String words) async {
  await tester.enterText(
      find.byKey(const ValueKey('search_assist_input')), words);
  await rest(tester);
}

/// Unmounts while pending timers can still be seen.
Future<void> closeDiscover(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}
