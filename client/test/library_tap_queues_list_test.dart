import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/commands/command_registry.dart';
import 'package:open_music_player/core/download/download_state.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:open_music_player/core/network/connectivity_service.dart';
import 'package:open_music_player/core/services/liked_tracks_state.dart';
import 'package:open_music_player/core/services/services.dart' as services;
import 'package:open_music_player/core/storage/offline_database.dart';
import 'package:open_music_player/features/library/library_screen.dart';
import 'package:open_music_player/shared/models/track.dart';
import 'package:open_music_player/shared/models/verification_filter.dart';

import 'catalog_journey_test.dart' show finish;
import 'support/catalog_playback_fixture.dart';

void main() {
  for (final mode in EndOfQueueMode.values) {
    testWidgets('offline Library keeps the visible order with ${mode.name}',
        (tester) async {
      final f = await _mount(tester, mode);
      try {
        await _playThird(tester);
        expect(f.player.queue.map((t) => t.id), ['1', '2', '3', '4']);
        expect(f.player.currentIndex, 2);
        expect(f.player.playbackContext?.label, 'Library');
        expect(f.player.endOfQueueMode, mode);
        expect(f.wire.requests, isEmpty);
      } finally {
        await finish(tester, f);
      }
    });
  }

  testWidgets('a restored radio source starts a station from the tapped row',
      (tester) async {
    final f = await _mount(tester, EndOfQueueMode.contextRadio);
    try {
      f.player.setDiscoveryRadioSource(f.catalog);
      await _playThird(tester);
      expect(f.player.queue.map((t) => t.id), ['3']);
      expect(f.player.currentIndex, 0);
      expect(f.player.recommendations, isNotNull);
    } finally {
      await finish(tester, f);
    }
  });
}

Future<void> _playThird(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('library_track_row_3')));
  await tester.pumpAndSettle();
}

Future<CatalogPlaybackFixture> _mount(
    WidgetTester tester, EndOfQueueMode mode) async {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({});
  final f = CatalogPlaybackFixture()..accountId = 'A';
  final playback = f.player..setEndOfQueueMode(mode);
  final liked = LikedTracksState(services.LibraryService(f.wire.api));
  final registry = CommandRegistry(playbackState: playback);
  addTearDown(liked.dispose);
  addTearDown(registry.dispose);
  await tester.pumpWidget(MultiProvider(
    providers: [
      ListenableProvider<PlaybackState>.value(value: playback),
      ListenableProvider<DownloadState>(create: (_) => _FakeDownloads()),
      ChangeNotifierProvider<LikedTracksState>.value(value: liked),
      Provider<CommandRegistry>.value(value: registry),
      Provider<OfflineDatabase>.value(value: _Database()),
      ChangeNotifierProvider<ConnectivityService>(create: (_) => _Offline()),
    ],
    child: const MaterialApp(home: LibraryScreen()),
  ));
  await tester.pumpAndSettle();
  return f;
}

class _Offline extends Fake with ChangeNotifier implements ConnectivityService {
  @override
  bool get isOnline => false;
}

class _Database extends Fake implements OfflineDatabase {
  @override
  Future<({List<Track> tracks, int total})> getLibraryTracksWithCount({
    bool downloadedOnly = false,
    VerificationFilter verificationFilter = VerificationFilter.all,
    int limit = 20,
    int offset = 0,
  }) async =>
      (tracks: [for (var i = 1; i <= 4; i++) _track(i)], total: 4);

  @override
  Future<Map<VerificationFilter, int>> getLibraryTrackCounts() async =>
      {VerificationFilter.all: 4, VerificationFilter.verifiedOnly: 4};
}

Track _track(int id) => Track(
      id: id,
      identityHash: 'track-$id',
      title: 'Track $id',
      artist: 'Artist $id',
      durationMs: 180000,
      artworkKind: TrackArtworkKind.none,
      mbVerified: true,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );

class _FakeDownloads extends ChangeNotifier implements DownloadState {
  @override
  DownloadProgress? getProgress(int trackId) => null;

  @override
  Future<bool> isDownloaded(int trackId) async => true;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} is not stubbed');
}
