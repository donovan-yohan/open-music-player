import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/app/desktop_theme.dart';
import 'package:open_music_player/app/theme.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/download/download_state.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:open_music_player/core/network/connectivity_service.dart';
import 'package:open_music_player/core/services/library_service.dart';
import 'package:open_music_player/core/services/liked_tracks_state.dart';
import 'package:open_music_player/core/storage/offline_database.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/features/discovery/discover_adds.dart';
import 'package:open_music_player/features/discovery/discover_song.dart';
import 'package:open_music_player/features/discovery/saved_copies_host.dart';
import 'package:open_music_player/features/library/library_screen.dart';
import 'package:open_music_player/features/player/player_screen.dart';
import 'package:open_music_player/core/commands/command_registry.dart';
import 'package:open_music_player/features/desktop/desktop_transport.dart';
import 'package:open_music_player/features/player/widgets/mini_player.dart';
import 'package:open_music_player/features/playlists/playlist_detail_screen.dart';
import 'package:open_music_player/features/search/search_screen.dart';
import 'package:open_music_player/providers/queue_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'flight_theme_typography_test.dart' show loadFlightFonts;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';
import 'support/mock_dio_client.dart';

const _output = String.fromEnvironment('CATALOG_CAPTURE_DIR');
final _boundary = GlobalKey();
Future<void> capture(WidgetTester tester, String name) async {
  if (_output.isEmpty) return;
  await tester.runAsync(() async {
    final render =
        _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await render.toImage();
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('$_output/$name.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

class _Downloads extends ChangeNotifier implements DownloadState {
  @override
  DownloadProgress? getProgress(int trackId) => null;
  @override
  Future<bool> isDownloaded(int trackId) async => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Online extends ChangeNotifier implements ConnectivityService {
  @override
  bool get isOnline => true;
  @override
  bool get isOffline => false;
  @override
  bool get isWifi => true;
  @override
  Future<bool> checkConnectivity() async => true;
}

Future<void> mount(WidgetTester tester, CatalogPlaybackFixture f,
    {bool playlist = false,
    bool library = false,
    LikedTracksState? likes,
    bool fullPlayer = false,
    bool followsAdds = false,
    double width = 1200}) async {
  if (_output.isNotEmpty) await loadFlightFonts(tester);
  tester.view.physicalSize = Size(width, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final registry = CommandRegistry(playbackState: f.player);
  await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<ApiClient>.value(value: f.wire.api),
        if (library) ...[
          ChangeNotifierProvider<ConnectivityService>(create: (_) => _Online()),
          ChangeNotifierProvider<DownloadState>(create: (_) => _Downloads()),
          Provider.value(
              value: OfflineDatabase(
                  databaseProvider: () async => throw StateError('no db'))),
        ],
        if (likes != null) ChangeNotifierProvider.value(value: likes),
        ChangeNotifierProvider(
            create: (_) => QueueProvider(EmptyQueueApiClient())),
        ChangeNotifierProvider.value(value: f.player),
        Provider.value(value: registry),
      ],
      child: MaterialApp(
          theme: AppTheme.darkTheme,
          builder: (context, child) => SoundQDesktopTheme(
              child: RepaintBoundary(
                  key: _boundary,
                  child: followsAdds
                      ? SavedCopiesHost(
                          client: f.wire.api, playback: f.player, child: child!)
                      : child!)),
          home: fullPlayer
              ? const PlayerScreen()
              : Scaffold(
                  body: Column(children: [
                  Expanded(
                      child: playlist
                          ? const PlaylistDetailScreen(playlistId: 14)
                          : library
                              ? const LibraryScreen()
                              : const SearchScreen()),
                  if (width >= 960)
                    const DesktopTransport()
                  else
                    const MiniPlayer()
                ])))));
  await settleCatalog(tester);
  addTearDown(registry.dispose);
}

Future<void> tap(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await settleCatalog(tester);
}

Future<void> query(WidgetTester tester) async {
  await tester.enterText(find.byType(TextField), 'circuit');
  await tester.pump(const Duration(milliseconds: 220));
  await settleCatalog(tester);
}

Future<void> finish(WidgetTester tester, CatalogPlaybackFixture f) async {
  await tester.pumpWidget(const SizedBox.shrink());
  // Engine cancellation crosses real and fake-async turns. Require its last
  // stream to close instead of accepting a still-running pool at teardown.
  var done = false;
  final drain = f.dispose().whenComplete(() => done = true);
  for (var n = 0; !done && n < 200; n++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 10));
  }
  expect(done, isTrue);
  await drain;
}

enum _KeepChange {
  fullPlayer,
  nextWithLostReply,
  openBeforeDispatch,
  replaceAccount
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });
  for (final owned in [false, true]) {
    testWidgets(
        'private playlist reads only until explicit ${owned ? 'add' : 'save and add'} with bound readback',
        (tester) async {
      var saved = false;
      final f = CatalogPlaybackFixture(
          override: (o) => switch (o.path) {
                '/playlists/14' =>
                  jsonReply(playlistDetail(tracks: [7, 8, if (saved) 16])),
                '/radio/recommendations' => jsonReply({
                    'algorithmVersion': 'context-radio-v3',
                    'recommendations': [
                      {
                        'reason': 'same_artist',
                        if (owned)
                          'track': {
                            'id': 16,
                            'title': 'Signal',
                            'durationMs': 35000
                          }
                        else
                          'recording': {...song(), 'reason': 'Same artist'}
                      },
                      {
                        'reason': 'similar_vibe',
                        'track': {
                          'id': 7,
                          'title': 'Already here',
                          'durationMs': 35000
                        }
                      },
                      {
                        'reason': 'related_song',
                        'recording':
                            song(id: lastId, source: lastCopy, title: 'Second')
                      },
                    ]
                  }),
                '/playlists/14/private-tracks' => jsonReply({
                    'added': [if (saved = true) 16],
                    'skipped': []
                  }),
                '/catalog/recordings/$songId/save' => jsonReply({
                    'trackId': 16,
                    'mbid': songId,
                    'playlistId': 14,
                    'saved': !owned,
                    'added': saved = true
                  }),
                '/library' => libraryTrack(16),
                _ => null
              });
      await mount(tester, f, playlist: true);
      try {
        expect(find.text('Song radio'), findsOneWidget);
        expect(f.wire.requests, hasLength(2));
        if (!owned) await capture(tester, 'private-playlist');
        expect(find.textContaining('Same artist'), findsOneWidget);
        expect(find.textContaining('Already here'), findsNothing);
        expect(f.wire.requests.last.data, {
          'context': 'playlist',
          'sources': 'all',
          'mode': 'playlist',
          'playlistId': 14,
          'variation': isA<int>(),
          'limit': 5
        });
        await tap(tester, find.byTooltip('Dismiss suggestion').last);
        expect(find.text('Second · Live'), findsNothing);
        expect(f.wire.requests, hasLength(2));
        await tap(tester, find.text('Refresh suggestions'));
        expect(f.wire.requests.last.data, {
          'context': 'playlist',
          'sources': 'all',
          'mode': 'playlist',
          'playlistId': 14,
          'limit': 5,
          'excludeMbids': [lastId],
          'variation': isA<int>()
        });
        expect(find.text('Second · Live'), findsNothing);
        await tap(tester, find.text('Reset'));
        expect(find.text('Second · Live'), findsOneWidget);
        expect(saved, isFalse);
        expect(f.player.queue, isEmpty);
        await tap(
            tester,
            owned
                ? find.text('Add to playlist')
                : find.byTooltip('Save and add').first);
        final save = f.wire.requests
            .where(
                (r) => r.method == 'POST' && r.path != '/radio/recommendations')
            .single;
        expect(
            save.path,
            owned
                ? '/playlists/14/private-tracks'
                : '/catalog/recordings/$songId/save');
        expect(
            save.data,
            owned
                ? {
                    'trackIds': [16]
                  }
                : {'playlistId': 14, 'sourceId': copyId});
        expect(f.wire.requests.map((o) => o.path).toList().reversed.take(2),
            ['/radio/recommendations', '/playlists/14']);
        expect(find.text('Track 16'), findsOneWidget);
        expect(f.player.queue, isEmpty);
      } finally {
        await finish(tester, f);
      }
    });
  }
  for (final reason in ['public', 'unowned', 'other id', 'retired']) {
    testWidgets('no catalog suggestions for $reason playlist', (tester) async {
      final f = CatalogPlaybackFixture(
          override: (o) => jsonReply(playlistDetail(
              public: reason == 'public',
              owner: reason != 'unowned',
              id: reason == 'other id' ? 15 : 14)));
      await mount(tester, f, playlist: true);
      try {
        if (reason == 'retired') {
          expect(find.text('Recommended songs'), findsOneWidget);
          f.wire.storage.beginAuthIntent();
          await settleCatalog(tester);
        }
        expect(find.text('Recommended songs'), findsNothing);
        expect(f.wire.requests, hasLength(reason == 'retired' ? 2 : 1));
      } finally {
        await finish(tester, f);
      }
    });
  }
  for (final width in [1200.0, 390.0]) {
    testWidgets(
        'Discover to unsaved playback, Keep without transport restart, Skip and Exit at $width',
        (tester) async {
      final f = CatalogPlaybackFixture(
          override: (o) => switch (o.path) {
                '/catalog/search' => page([song(), artist, album]),
                '/catalog/recordings/$nextId/save' => jsonReply({
                    'trackId': 16,
                    'mbid': nextId,
                    'saved': true,
                    'added': false
                  }),
                '/library' => libraryTrack(16, mbid: nextId),
                _ => null,
              });
      await mount(tester, f, width: width);
      try {
        await capture(tester, 'releases-${width.toInt()}');
        await query(tester);
        await tap(tester, find.byTooltip('Start discovery radio'));
        await capture(tester, 'discover-radio-${width.toInt()}');
        final dock = find.byType(width >= 960 ? DesktopTransport : MiniPlayer);
        Finder button(String text) =>
            find.descendant(of: dock, matching: find.byTooltip(text));
        expect(find.descendant(of: dock, matching: find.text('Pulse · Live')),
            findsOneWidget);
        expect(f.player.isPlaying, isTrue);
        expect(f.streamed, [nextCopy, lastCopy]);
        final item = f.player.currentItem;
        await tap(tester, button('Keep in Library'));
        expect(
            f.wire.requests.where((r) => r.path.endsWith('/save')).single.data,
            {'sourceId': nextCopy});
        expect(f.wire.requests.last.path, '/library');
        expect(f.player.currentItem, same(item));
        expect(f.plays, hasLength(1));
        expect(button('In Library'), findsOneWidget);
        await tap(tester, button('Next'));
        expect(f.player.currentItem!.title, 'Relay · Live');
        expect(f.plays, hasLength(2));
        await tap(tester, button('Leave radio'));
        expect(f.player.queue, isEmpty);
        expect(f.player.isPlaying, isFalse);
        expect(f.wire.requests.where((o) => o.path.endsWith('/save')),
            hasLength(1));
      } finally {
        await finish(tester, f);
      }
    });
  }
  // A held Library response can keep the progress indicator animating.
  Future<void> waitForRead(WidgetTester tester, bool Function() held) async {
    for (var turn = 0; turn < 40 && !held(); turn++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(held(), isTrue);
  }

  testWidgets('replacing an account retires the pending Library save reload',
      (tester) async {
    var kept = false;
    var replaced = false;
    final release = Completer<void>();
    var held = false;
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path == '/catalog/recordings/$nextId/save') {
        kept = true;
        return jsonReply({
          'trackId': 16,
          'mbid': nextId,
          'saved': true,
          'added': false,
        });
      }
      if (o.path != '/library') return null;
      if (o.queryParameters['track_id'] != null) {
        return libraryTrack(16, mbid: nextId);
      }
      if (replaced) return libraryTrack(25);
      if (!kept) return libraryTrack(7);
      held = true;
      await release.future;
      return libraryTrack(16, mbid: nextId, liked: true);
    });
    final likes = LikedTracksState(LibraryService(f.wire.api));
    addTearDown(likes.dispose);
    await mount(tester, f, library: true, likes: likes);
    try {
      final selected = f.player.playTrack(local(7));
      await settleCatalog(tester);
      await selected;
      await tap(tester, find.byTooltip('Start discovery radio'));
      expect(find.text('Stored 7'), findsOneWidget);
      await tester.tap(find.byTooltip('Keep in Library'));
      await waitForRead(tester, () => held);
      replaced = true;
      await f.wire.storage
          .saveTokens(accessToken: 'catalog-fixture', refreshToken: 'same');
      await settleCatalog(tester);
      expect(find.text('Stored 25'), findsOneWidget);
      release.complete();
      await settleCatalog(tester);
      expect(find.text('Stored 25'), findsOneWidget);
      expect(find.text('Stored 16'), findsNothing);
      expect(likes.isLiked(16), isNull);
    } finally {
      if (!release.isCompleted) release.complete();
      await finish(tester, f);
    }
  });
  testWidgets('the open Library and the player follow a replaced copy',
      (tester) async {
    var done = false;
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path == '/catalog/recordings/$nextId/add') {
        return jsonReply({'jobId': 'job', 'recordingMbid': nextId}, 201);
      }
      if (o.path == '/downloads/job') {
        return jsonReply({
          'status': done ? 'complete' : 'downloading',
          if (done) 'track_id': 16
        });
      }
      if (o.path != '/library') return null;
      return libraryTrack(done ? 16 : 7, liked: done ? null : true);
    });
    final likes = LikedTracksState(LibraryService(f.wire.api));
    addTearDown(likes.dispose);
    await mount(tester, f, library: true, likes: likes, followsAdds: true);
    try {
      final selected = f.player.playTrack(local(7));
      await settleCatalog(tester);
      await selected;
      expect(find.text('Stored 7'), findsOneWidget);
      final api = CatalogApi(f.wire.api);
      final adding = DiscoverAdds.of(api).add(
          DiscoverSong(api: api, mbid: nextId, title: 'Pulse', trackId: 7),
          url: 'https://youtu.be/x');
      await settleCatalog(tester);
      await adding;
      await tester.pump(const Duration(seconds: 2));
      await settleCatalog(tester);
      // The old copy is the copy until the server has another.
      expect(find.text('Stored 7'), findsOneWidget);
      expect(f.player.queue.single.id, '7');
      done = true;
      // No page of Discover is open, and it is still followed.
      await tester.pump(const Duration(seconds: 2));
      await settleCatalog(tester);
      expect(find.text('Stored 16'), findsOneWidget);
      expect(find.text('Stored 7'), findsNothing);
      expect(f.player.queue.single.id, '16');
      expect(f.player.snapshot.playing, isTrue);
      expect(likes.isLiked(16), isTrue);
    } finally {
      await finish(tester, f);
    }
  });
  for (final like in [false, true]) {
    testWidgets('open Library reflects confirmed radio save (Like: $like)',
        (tester) async {
      var kept = false;
      final release = Completer<void>();
      var holdRefresh = false;
      var waiting = false;
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path == '/catalog/recordings/$nextId/save') {
          kept = true;
          return jsonReply({
            'trackId': 16,
            'mbid': nextId,
            'saved': true,
            'added': false,
            if (like) 'liked': true,
          });
        }
        if (o.path != '/library') return null;
        if (o.queryParameters['track_id'] != null) {
          return libraryTrack(16, mbid: nextId, liked: like);
        }
        final data = jsonReply({
          'total': kept ? 2 : 1,
          'tracks': [
            if (kept) {'id': 16, 'title': 'Saved pulse', 'is_liked': like},
            {'id': 7, 'title': 'First pulse', 'is_liked': false},
          ]
        });
        if (holdRefresh && !kept && o.queryParameters.containsKey('sort')) {
          waiting = true;
          await release.future;
        }
        return data;
      });
      final likes = LikedTracksState(LibraryService(f.wire.api));
      addTearDown(likes.dispose);
      await mount(tester, f, library: true, likes: likes);
      try {
        final selected = f.player.playTrack(local(7));
        await settleCatalog(tester);
        await selected;
        await tap(tester, find.byTooltip('Start discovery radio'));
        final list = find.byType(LibraryScreen);
        Finder title(String s) =>
            find.descendant(of: list, matching: find.text(s));
        expect(title('First pulse'), findsOneWidget);
        expect(title('Saved pulse'), findsNothing);
        Future<void>? olderPage;
        if (like) {
          holdRefresh = true;
          olderPage = tester
              .widget<RefreshIndicator>(find.descendant(
                  of: list, matching: find.byType(RefreshIndicator)))
              .onRefresh();
          await waitForRead(tester, () => waiting);
        }
        await tap(
            tester,
            find.byTooltip(
                like ? 'Like and keep in Library' : 'Keep in Library'));
        expect(find.byTooltip('In Library'), findsOneWidget);
        expect(title('Saved pulse'), findsOneWidget);
        release.complete();
        await settleCatalog(tester);
        await olderPage;
        expect(title('Saved pulse'), findsOneWidget);
        expect(title('First pulse'), findsOneWidget);
        expect(likes.isLiked(16), like);
        expect(f.wire.requests.where((r) => r.path.endsWith('/save')),
            hasLength(1));
      } finally {
        if (!release.isCompleted) release.complete();
        await finish(tester, f);
      }
    });
  }
  for (final width in [320.0, 960.0]) {
    testWidgets('radio Like keeps the playing copy without restart at $width',
        (tester) async {
      final f = CatalogPlaybackFixture(
          override: (o) => switch (o.path) {
                '/catalog/recordings/$nextId/save' => jsonReply({
                    'trackId': 16,
                    'mbid': nextId,
                    'saved': true,
                    'added': false,
                    'liked': true,
                  }),
                '/library' => libraryTrack(16, mbid: nextId, liked: true),
                _ => null,
              });
      final likes = LikedTracksState(LibraryService(f.wire.api));
      addTearDown(likes.dispose);
      await mount(tester, f,
          fullPlayer: width < 960, width: width, likes: likes);
      try {
        final selected = f.player.playTrack(local(7));
        await settleCatalog(tester);
        await selected;
        final like = find.byTooltip('Like and keep in Library');
        expect(like, findsNothing);
        final dock = find.byType(width < 960 ? PlayerScreen : DesktopTransport);
        Finder button(String label) =>
            find.descendant(of: dock, matching: find.byTooltip(label));
        await tester.ensureVisible(button('Start discovery radio'));
        await tap(tester, button('Start discovery radio'));
        final item = f.player.currentItem;
        final plays = f.plays.length;
        expect(button('Keep in Library'), findsOneWidget);
        final beforeLike = likes.seedVersion;
        await tester.ensureVisible(like);
        await tap(tester, like);
        final save =
            f.wire.requests.where((r) => r.path.endsWith('/save')).single;
        expect(save.path, '/catalog/recordings/$nextId/save');
        expect(save.data, {'sourceId': nextCopy, 'like': true});
        expect(likes.isLiked(16), isTrue);
        // An earlier read of a copy kept on another device arrives last.
        likes.seedValue(16, false, responseToSeedVersion: beforeLike);
        expect(likes.isLiked(16), isTrue);
        expect(f.wire.requests.last.path, '/library');
        expect(f.player.currentItem, same(item));
        expect(f.plays, hasLength(plays));
        expect(button('In Library'), findsOneWidget);
        expect(like, findsNothing);
      } finally {
        await finish(tester, f);
      }
    });
  }
  for (final change in _KeepChange.values) {
    testWidgets('held Keep uses the original song and account: ${change.name}',
        (tester) async {
      final advance = change == _KeepChange.nextWithLostReply;
      final beforeDispatch = change == _KeepChange.openBeforeDispatch;
      final release = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path == '/catalog/recordings/$nextId/save') {
          await release.future;
          if (advance) return jsonReply({}, 502);
          return jsonReply(
              {'trackId': 16, 'mbid': nextId, 'saved': true, 'added': false});
        }
        if (o.path == '/catalog/recordings/$nextId/sources') {
          return copies(song(id: nextId, source: null, trackId: 16), []);
        }
        if (o.path == '/library') return libraryTrack(16, mbid: nextId);
        return null;
      });
      await mount(tester, f, width: 390);
      try {
        await query(tester);
        await tap(tester, find.byTooltip('Start discovery radio'));
        final mini = find.byType(MiniPlayer);
        void openPlayer() {
          Navigator.of(tester.element(mini)).push(
              MaterialPageRoute<void>(builder: (_) => const PlayerScreen()));
        }

        await tester.tap(find.descendant(
            of: mini, matching: find.byTooltip('Keep in Library')));
        if (beforeDispatch) {
          expect(f.catalog.writing(nextId), isTrue);
          expect(
              f.wire.requests.where((r) => r.path.endsWith('/save')), isEmpty);
          openPlayer();
        }
        await tester.idle();
        final save = f.wire.requests.last;
        expect(save.path, '/catalog/recordings/$nextId/save');
        expect(save.data, {'sourceId': nextCopy});
        expect(f.catalog.writing(nextId), isTrue);
        if (advance) {
          await tap(tester,
              find.descendant(of: mini, matching: find.byTooltip('Next')));
          expect(f.player.currentItem!.id, 'catalog:$lastId');
        } else {
          if (!beforeDispatch) openPlayer();
          await settleCatalog(tester);
          expect(find.byType(PlayerScreen), findsOneWidget);
        }
        final selected = f.player.currentItem;
        final before = f.wire.requests.length;
        if (change == _KeepChange.replaceAccount) {
          await f.wire.storage
              .saveTokens(accessToken: 'catalog-fixture', refreshToken: 'same');
          await settleCatalog(tester);
          await f.player.accountRetirement;
          expect(f.catalog.isCurrent, isFalse);
          expect(f.wire.api.captureAuthSession().isCurrent, isTrue);
          // Discover reloads for the new session before the old reply arrives.
          expect(
              f.wire.requests.skip(before).map((r) => r.path),
              unorderedEquals([
                '/catalog/releases',
                '/me/discovery/picks',
                // What this account is adding itself.
                '/downloads'
              ]));
        }
        final atRelease = f.wire.requests.length;
        release.complete();
        await settleCatalog(tester);
        expect(f.catalog.writing(nextId), isFalse);
        expect(find.textContaining('Could not confirm'), findsNothing);
        if (change == _KeepChange.replaceAccount) {
          expect(f.wire.requests.skip(atRelease), isEmpty);
          expect(f.catalog.changes.value, isNull);
          expect(f.player.currentItem, isNull);
          return;
        }
        expect(f.wire.requests.skip(before).map((r) => r.path),
            [if (advance) '/catalog/recordings/$nextId/sources', '/library']);
        expect(f.wire.requests.last.queryParameters['track_id'], '16');
        expect(f.wire.requests.where((r) => r.path.endsWith('/save')),
            hasLength(1));
        expect(f.catalog.changes.value!.entry.mbid, nextId);
        expect(f.catalog.changes.value!.entry.trackId, 16);
        expect(f.player.currentItem, same(selected));
        expect(f.plays, hasLength(advance ? 2 : 1));
        expect(
            find.descendant(
                of: advance ? mini : find.byType(PlayerScreen),
                matching:
                    find.byTooltip(advance ? 'Keep in Library' : 'In Library')),
            findsOneWidget);
      } finally {
        if (!release.isCompleted) release.complete();
        await finish(tester, f);
      }
    });
  }
  for (final owned in [true, false]) {
    testWidgets(
        'held Save and add checks the original playlist after closing suggestions, still owned: $owned',
        (tester) async {
      final release = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path == '/playlists/14') {
          return jsonReply(playlistDetail(
              owner: !release.isCompleted || owned,
              tracks: [7, 8, if (release.isCompleted) 16]));
        }
        if (o.path.endsWith('/recommendations')) return radioPage([song()]);
        if (o.path.endsWith('/save')) {
          await release.future;
          return jsonReply({
            'trackId': 16,
            'mbid': songId,
            'playlistId': 14,
            'saved': true,
            'added': true
          });
        }
        if (o.path == '/library') return libraryTrack(16);
        return null;
      });
      await mount(tester, f, playlist: true);
      try {
        expect(find.text('Song similarity'), findsOneWidget);
        await tester.tap(find.byTooltip('Save and add'));
        await tester.idle();
        expect(
            f.wire.requests.last.data, {'sourceId': copyId, 'playlistId': 14});
        await tap(tester, find.text('Recommended songs'));
        expect(find.byTooltip('Save and add'), findsNothing);
        release.complete();
        await settleCatalog(tester);
        expect(f.wire.requests.map((r) => r.path), [
          '/playlists/14',
          '/radio/recommendations',
          '/catalog/recordings/$songId/save',
          '/library',
          '/playlists/14'
        ]);
        expect(f.catalog.changes.value?.entry.trackId, owned ? 16 : null);
        expect(find.text('Added to Field notes'), findsNothing);
        expect(find.textContaining('Could not confirm'), findsNothing);
        expect(find.text('Track 16'), findsNothing);
      } finally {
        if (!release.isCompleted) release.complete();
        await finish(tester, f);
      }
    });
  }
  for (final alternate in [false, true]) {
    testWidgets(
        'held Wrong version after popping Sources ${alternate ? 'reconciles without stopping a new copy' : 'returns the queue paused'}',
        (tester) async {
      final release = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path == '/catalog/recordings/$songId/reject') {
          await release.future;
          if (alternate) return jsonReply({}, 502);
          return jsonReply(
              {'mbid': songId, 'sourceId': copyId, 'rejected': true});
        }
        if (o.path.endsWith('/sources')) {
          return copies(song(source: release.isCompleted ? nextCopy : copyId), [
            if (!release.isCompleted) authorized(copyId),
            authorized(nextCopy)
          ]);
        }
        if (o.path.endsWith('/stream') &&
            o.queryParameters['sourceId'] == nextCopy) {
          return fullSong(source: nextCopy);
        }
        return null;
      });
      await mount(tester, f);
      try {
        final parked = f.player.playTrack(local(7));
        await settleCatalog(tester);
        await parked;
        await f.player.seek(const Duration(seconds: 11));
        final cue = f.player.snapshot.currentCueId;
        await query(tester);
        await tap(tester, find.byTooltip('Sources'));
        await tap(tester, find.textContaining('Catalog copy 1'));
        final audio = catalogAudioForItem(f.player.currentItem)!;
        await tester.tap(find.byTooltip('Wrong version').first);
        await tester.idle();
        expect(f.wire.requests.last.path, '/catalog/recordings/$songId/reject');
        expect(f.wire.requests.last.data, {'sourceId': copyId});
        await tester.pageBack();
        await settleCatalog(tester);
        expect(
            find.byTooltip('Wrong version', skipOffstage: false), findsNothing);
        expect(audio.length, greaterThan(0));
        expect(f.player.isPlaying, isTrue);
        if (alternate) {
          await tap(tester, find.byTooltip('Sources'));
          await tap(tester, find.textContaining('Catalog copy 2'));
          expect(catalogAudioForItem(f.player.currentItem)!.song.sourceId,
              nextCopy);
        }
        final selected = f.player.currentItem;
        final plays = [...f.plays];
        final before = f.wire.requests.length;
        release.complete();
        await settleCatalog(tester);
        expect(audio.available, isFalse);
        expect(audio.length, 0);
        expect(f.catalog.allows(audio.song), isFalse);
        expect(f.catalog.changes.value!.changedSource, copyId);
        expect(f.wire.requests.skip(before).single.path,
            '/catalog/recordings/$songId/sources');
        expect(f.wire.requests.where((r) => r.path.endsWith('/reject')),
            hasLength(1));
        if (alternate) {
          expect(f.player.currentItem, same(selected));
          expect(catalogAudioForItem(selected)!.available, isTrue);
        } else {
          expect(f.player.currentItem!.id, '7');
          expect(f.player.snapshot.currentCueId, cue);
          expect(f.player.position.inSeconds, 11);
        }
        expect(f.player.isPlaying, alternate);
        expect(f.plays, plays);
        expect(find.textContaining('Could not confirm'), findsNothing);
      } finally {
        if (!release.isCompleted) release.complete();
        await finish(tester, f);
      }
    });
  }
  testWidgets(
      'a chosen alternate local copy, not the row default, owns Play and Keep',
      (tester) async {
    final f = CatalogPlaybackFixture(
        override: (o) => switch (o.path) {
              '/catalog/recordings/$songId/sources' =>
                copies(song(), [authorized(copyId), authorized(nextCopy)]),
              '/catalog/recordings/$songId/stream' =>
                fullSong(source: nextCopy),
              '/catalog/recordings/$songId/save' => jsonReply({
                  'mbid': songId,
                  'trackId': 11,
                  'saved': true,
                  'added': false
                }),
              '/library' => libraryTrack(11),
              _ => null
            });
    await mount(tester, f);
    try {
      await query(tester);
      await tap(tester, find.byTooltip('Sources'));
      await capture(tester, 'sources');
      await tap(tester, find.textContaining('Catalog copy 2'));
      expect(f.streamed, [nextCopy]);
      expect(f.player.isPlaying, isTrue);
      expect(f.wire.requests.where((r) => r.method == 'POST'), isEmpty);
      expect(find.byKey(const ValueKey('song_row_current')), findsOneWidget);
      await tester.pageBack();
      await settleCatalog(tester);
      final dock = find.byType(DesktopTransport);
      await tap(
          tester,
          find.descendant(
              of: dock, matching: find.byTooltip('Keep in Library')));
      expect(f.wire.requests.where((r) => r.method == 'POST').single.data,
          {'sourceId': nextCopy});
      expect(find.textContaining('In Library'), findsOneWidget);
      await tap(tester, find.byTooltip('End listening'));
      await tap(tester, find.text('Signal · Live'));
      expect(f.player.currentItem!.id, '11');
      expect(f.player.currentItem!.title, 'Stored 11');
      expect(f.streamed, [nextCopy]);
    } finally {
      await finish(tester, f);
    }
  });
  testWidgets(
      'account retirement during a pressed Add response does not read or mutate the new owner',
      (tester) async {
    final release = Completer<void>();
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path == '/playlists/14') return jsonReply(playlistDetail());
      if (o.path.endsWith('/recommendations')) return radioPage([song()]);
      if (o.path.endsWith('/save')) {
        await release.future;
        return jsonReply({
          'trackId': 16,
          'mbid': songId,
          'playlistId': 14,
          'saved': true,
          'added': true
        });
      }
      return null;
    });
    await mount(tester, f, playlist: true);
    try {
      expect(find.text('Song similarity'), findsOneWidget);
      await tester.tap(find.byTooltip('Save and add'));
      await tester.pump(const Duration(milliseconds: 20));
      expect(f.wire.requests.last.path, '/catalog/recordings/$songId/save');
      f.wire.storage.beginAuthIntent();
      release.complete();
      await settleCatalog(tester);
      expect(find.text('Track 16'), findsNothing);
      expect(f.wire.requests, hasLength(3));
    } finally {
      if (!release.isCompleted) release.complete();
      await finish(tester, f);
    }
  });
  for (final surface in [DesktopTransport, MiniPlayer, PlayerScreen]) {
    testWidgets(
        'explicit saved-song radio from $surface preserves end-of-queue preferences',
        (tester) async {
      final f = CatalogPlaybackFixture();
      final p = f.player;
      p.setEndOfQueueMode(EndOfQueueMode.similarRadio);
      await mount(tester, f,
          fullPlayer: surface == PlayerScreen,
          width: surface == DesktopTransport ? 1200 : 390);
      try {
        final selected = p.playTrack(local(7));
        await settleCatalog(tester);
        await selected;
        final dock = find.byType(surface);
        Finder action(String label) =>
            find.descendant(of: dock, matching: find.byTooltip(label));
        expect(f.streamed, isEmpty);
        await tester.ensureVisible(action('Start discovery radio'));
        await tap(tester, action('Start discovery radio'));
        expect(
            f.wire.requests
                .where((r) => r.path == '/radio/recommendations')
                .single
                .data,
            {
              'context': 'song',
              'sources': 'catalog',
              'mode': 'playlist',
              'seedTrackIds': [7],
              'limit': 8
            });
        expect(p.currentItem!.title, 'Pulse · Live');
        expect(f.streamed, [nextCopy, lastCopy]);
        expect(p.endOfQueueMode, EndOfQueueMode.similarRadio);
        f.advance(2401);
        await settleCatalog(tester);
        expect(p.currentItem!.title, 'Relay · Live');
        expect(p.isPlaying, isTrue);
        await tester.ensureVisible(action('Next'));
        await tap(tester, action('Next'));
        expect(p.currentItem!.title, 'Echo · Live');
        expect(action('Keep in Library'), findsOneWidget);
        await tap(tester, action('Leave radio'));
        expect(p.currentItem!.id, '7');
        expect(p.isPlaying, isFalse);
        expect(p.endOfQueueMode, EndOfQueueMode.similarRadio);
        expect(
            f.wire.requests
                .where((o) => o.method == 'POST')
                .every((o) => o.path == '/radio/recommendations'),
            isTrue);
      } finally {
        await finish(tester, f);
      }
    });
  }
  testWidgets(
      'private suggestion can add a deliberately selected alternate copy to its original playlist',
      (tester) async {
    var added = false;
    final f = CatalogPlaybackFixture(
        override: (o) => switch (o.path) {
              '/playlists/14' =>
                jsonReply(playlistDetail(tracks: [7, 8, if (added) 11])),
              '/radio/recommendations' => radioPage([song()]),
              '/catalog/recordings/$songId/sources' =>
                copies(song(), [authorized(copyId), authorized(nextCopy)]),
              '/catalog/recordings/$songId/save' => jsonReply({
                  'mbid': songId,
                  'playlistId': 14,
                  'trackId': 11,
                  'saved': true,
                  'added': added = true
                }),
              '/library' => libraryTrack(11),
              _ => null
            });
    await mount(tester, f, playlist: true);
    try {
      await tap(tester, find.byTooltip('Sources'));
      await tap(tester, find.byTooltip('Save and add').last);
      expect(f.wire.requests.where((r) => r.path.endsWith('/save')).single.data,
          {'sourceId': nextCopy, 'playlistId': 14});
      expect(f.wire.requests.map((o) => o.path).toList().reversed.take(2),
          ['/radio/recommendations', '/playlists/14']);
      expect(find.text('Track 11'), findsOneWidget);
      expect(f.streamed, isEmpty);
    } finally {
      await finish(tester, f);
    }
  });
}
