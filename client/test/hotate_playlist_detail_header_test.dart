import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' as riverpod;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:open_music_player/core/download/download_state.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/audio/playback_context.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_source_resolver.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:open_music_player/core/providers/settings_provider.dart';
import 'package:open_music_player/shared/models/models.dart';
import 'package:open_music_player/features/playlists/add_tracks_sheet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';
import 'package:open_music_player/app/desktop_theme.dart';
import 'package:open_music_player/app/router.dart';
import 'package:open_music_player/app/theme.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/features/playlists/playlist_detail_screen.dart';

import 'flight_theme_typography_test.dart' show loadFlightFonts;
import 'song_row_presentation_test.dart' show FakePlayback;

final _capture = GlobalKey();
final _macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
const _longName =
    'Night ferry — quiet recordings for the long journey home across the harbour';

void main() {
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await SecureStorage()
        .saveTokens(accessToken: 'fixture-A', refreshToken: 'fixture-R');
  });
  tearDown(() => HttpOverrides.global = null);

  testWidgets(
      'Song radio uses the full playlist without DJ or automatic changes',
      (tester) async {
    final http =
        await _pump(tester, width: 1200, empty: false, djModeEnabled: false);
    final playback = tester
        .element(find.byType(PlaylistDetailScreen))
        .read<PlaybackState>() as _Playback;
    expect(find.byTooltip('Find harmonic matches'), findsNothing);
    http.radio = (mode) => _radioReply(mode);
    expect(find.text('Song radio'), findsOneWidget);
    await tester.tap(find.text('Song radio'));
    await tester.pumpAndSettle();
    expect(jsonDecode(http.requests.last.body), {
      'mode': 'playlist',
      'context': 'playlist',
      'variation': isA<int>(),
      'sources': 'all',
      'playlistId': 7,
      'limit': 5,
    });
    expect(find.text('Recommended songs'), findsOneWidget);
    expect(tester.getTopLeft(find.text('Night crossing')).dy,
        lessThan(tester.getTopLeft(find.text('Tide pools')).dy));
    expect(find.textContaining('Similar vibe'), findsOneWidget);
    await _save(tester, 'song-radio-playlist');
    await tester.tap(find.text('Mix compatibility'));
    await tester.pumpAndSettle();
    expect(jsonDecode(http.requests.last.body)['mode'], 'mix');
    expect(find.text('Night crossing'), findsNothing);
    expect(find.textContaining('121 BPM • Close tempo'), findsOneWidget);
    expect(http.requests.map((call) => call.uri.path), [
      '/api/v1/playlists/7',
      '/api/v1/radio/recommendations',
      '/api/v1/radio/recommendations'
    ]);
    expect(http.ids, [101, 102]);
    expect(playback.plays, isEmpty);
    expect(playback.inserts, isEmpty);
    await _save(tester, 'song-radio-mix');
    await tester.tap(find.text('Add to playlist'));
    await tester.pumpAndSettle();
    expect(http.ids, [101, 102, 105]);
    expect(http.requests.reversed.elementAt(1).uri.path, '/api/v1/playlists/7');
    expect(http.requests.reversed.elementAt(1).method, 'GET');
    expect(jsonDecode(http.requests.last.body)['mode'], 'mix');
    expect(find.text('Harbour recording 105'), findsOneWidget);
    expect(playback.plays, isEmpty);
    expect(playback.inserts, isEmpty);
  }, variant: _macOS);

  testWidgets('empty playlist recommendations close back to Library Add',
      (tester) async {
    final http = await _pump(tester);
    final button = find.text('Recommended songs');
    final add = find.byKey(const ValueKey('playlist_empty_add_tracks'));
    expect(add.hitTestable(), findsOneWidget);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(add, findsNothing);
    expect(find.text('Night crossing'), findsOneWidget);
    expect(http.requests.last.uri.path, '/api/v1/radio/recommendations');
    final calls = http.requests.length;
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(add.hitTestable(), findsOneWidget);
    expect(find.text('Night crossing'), findsNothing);
    expect(http.requests, hasLength(calls));
  }, variant: _macOS);

  test('a playlist copy cannot carry permission to a different owner or list',
      () {
    final detail = Playlist.fromJson({
      'id': 7,
      'userId': 2,
      'name': 'Harbour',
      'isPublic': false,
      'canManage': true,
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-01-01T00:00:00Z',
    });
    expect(detail.copyWith(tracks: const []).canManage, isTrue);
    expect(detail.copyWith(id: 8).canManage, isFalse);
    expect(detail.copyWith(userId: 3).canManage, isFalse);
    expect(detail.copyWith(isPublic: true).copyWith(isPublic: false).canManage,
        isFalse);
  });

  testWidgets('manual reorder retains the page shared with Queue',
      (tester) async {
    final http = await _pump(tester, empty: false);
    final playback = tester
        .element(find.byType(PlaylistDetailScreen))
        .read<PlaybackState>() as _Playback;
    final play = find.widgetWithText(FilledButton, 'Play');
    await tester.tap(play);
    await tester.pumpAndSettle();
    final page = playback.contexts.single!.recommendations!;
    final revision = page.revision;
    await tester.tap(find.byTooltip('Edit mode'));
    await tester.pumpAndSettle();
    tester
        .widget<SliverReorderableList>(find.byType(SliverReorderableList))
        .onReorderItem!(0, 1);
    await tester.pumpAndSettle();
    expect(http.ids, [102, 101]);
    expect(page.current, isTrue);
    expect(page.revision, isNot(same(revision)));
    await tester.tap(find.byTooltip('Done editing'));
    await tester.pumpAndSettle();
    expect(find.text('Recommended songs'), findsOneWidget);
    await tester.tap(play);
    await tester.pumpAndSettle();
    expect(playback.contexts.last!.recommendations, same(page));
    expect(playback.requests.last, ['102', '101']);
  }, variant: _macOS);

  testWidgets('Hiding a suggestion is reversible and confined to this browse',
      (tester) async {
    final http = await _pump(tester, width: 1200, empty: false);
    http.radio = _radioReply;
    await tester.tap(find.text('Song radio'));
    await tester.pumpAndSettle();
    final reads = http.requests.length;
    await tester.tap(find.byTooltip('Hide Night crossing'));
    await tester.pumpAndSettle();
    expect(find.text('Night crossing'), findsNothing);
    expect(find.text('Tide pools'), findsOneWidget);
    await tester.tap(find.byTooltip('Hide Tide pools'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show hidden (2)'));
    await tester.pumpAndSettle();
    expect(find.text('Night crossing'), findsOneWidget);
    expect(find.text('Tide pools'), findsOneWidget);
    expect(http.requests.length, reads);
    expect(http.ids, [101, 102]);
  }, variant: _macOS);

  testWidgets('Mix renders vibe and harmonic reasons from the radio API',
      (tester) async {
    final http = await _pump(tester, empty: false);
    http.radio = (mode) => mode == 'playlist'
        ? _radioReply(mode)
        : {
            'algorithmVersion': 'context-radio-v3',
            'recommendations': [
              {
                'track': {
                  'id': 105,
                  'title': 'Eastbound',
                  'durationMs': 180000
                },
                'reason': 'similar_vibe',
                'bpm': 120.9,
              },
              {
                'track': {'id': 106, 'title': 'Sunrise', 'durationMs': 180000},
                'reason': 'harmonic_tempo',
                'bpm': 122,
              },
            ],
          };
    await tester.tap(find.text('Song radio'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mix compatibility'));
    await tester.pumpAndSettle();
    expect(find.text('Eastbound'), findsOneWidget);
    expect(find.text('121 BPM • Similar vibe'), findsOneWidget);
    expect(find.text('122 BPM • Compatible key and tempo'), findsOneWidget);
    expect(http.ids, [101, 102]);
  }, variant: _macOS);

  testWidgets('Song radio ignores late mode results and closed requests',
      (tester) async {
    final first = Completer<Object>();
    final http = await _pump(tester,
        empty: false,
        heldRadio: true,
        initialRadio: (mode) =>
            mode == 'playlist' ? first.future : _radioReply(mode));
    await tester.tap(find.text('Song radio'));
    await _waitForRadio(tester, http, 2);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(jsonDecode(http.requests.last.body)['mode'], 'playlist');
    await tester.tap(find.text('Mix compatibility'));
    await tester.pumpAndSettle();
    expect(find.text('Eastbound'), findsOneWidget);
    first.complete(_radioReply('playlist'));
    await tester.pumpAndSettle();
    expect(find.text('Eastbound'), findsOneWidget);
    expect(find.text('Night crossing'), findsNothing);
    final held = Completer<Object>();
    http.radio = (_) => held.future;
    await tester.tap(find.text('Song similarity'));
    await _waitForRadio(tester, http, 4);
    expect(find.text('Add to playlist'), findsNothing);
    expect(jsonDecode(http.requests.last.body)['mode'], 'playlist');
    await tester.tap(find.text('Recommended songs'));
    await tester.pumpAndSettle();
    held.complete(_radioReply('playlist'));
    await tester.pumpAndSettle();
    expect(find.text('Night crossing'), findsNothing);
    expect(http.ids, [101, 102]);
  }, variant: _macOS);

  testWidgets('Song radio retry, empty result and compact Add', (tester) async {
    final http = await _pump(tester,
        width: 390,
        empty: false,
        djModeEnabled: false,
        initialRadio: (_) => _radioReply('mix'));
    await tester.tap(find.text('Song radio'));
    await tester.pumpAndSettle();
    expect(find.text('Could not load suggestions.'), findsOneWidget);
    http.radio = (mode) => {..._radioReply(mode), 'recommendations': []};
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('No new matches found.'), findsOneWidget);
    http.radio = _radioReply;
    await tester.tap(find.text('Mix compatibility'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Add Eastbound to playlist'));
    await tester.pumpAndSettle();
    expect(http.ids, [101, 102, 105]);
  }, variant: _macOS);

  Future<void> removeFirst(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Edit mode'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.remove_circle_outline).first);
    await tester.pumpAndSettle();
  }

  Future<void> replacePlaylist(WidgetTester tester) async {
    GoRouter.of(tester.element(find.byType(PlaylistDetailScreen)))
        .go('/playlists/8');
    await tester.pumpAndSettle();
    expect(find.text('Morning ferry'), findsOneWidget);
    expect(find.text('Harbour recording 202'), findsOneWidget);
  }

  testWidgets('Playlist replacement retires a held track removal',
      (tester) async {
    final http = await _pump(tester, empty: false);
    http.holdRemove = Completer<void>();
    await removeFirst(tester);
    expect(http.ids, [102]);
    await replacePlaylist(tester);
    http.holdRemove!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Morning ferry'), findsOneWidget);
    expect(find.text('Harbour recording 202'), findsOneWidget);
    expect(find.text('Undo'), findsNothing);
  }, variant: _macOS);

  testWidgets('Playlist replacement retires the previous Undo action',
      (tester) async {
    final http = await _pump(tester, empty: false);
    await removeFirst(tester);
    expect(http.ids, [102]);
    final undo = tester.widget<SnackBarAction>(find.byType(SnackBarAction));
    await replacePlaylist(tester);
    undo.onPressed();
    await tester.pumpAndSettle();
    expect(http.requests.map((call) => call.uri.path), [
      '/api/v1/playlists/7',
      '/api/v1/radio/recommendations',
      '/api/v1/playlists/7/tracks/batch-remove',
      '/api/v1/radio/recommendations',
      '/api/v1/playlists/8',
      '/api/v1/radio/recommendations',
    ]);
    expect(find.text('Harbour recording 202'), findsOneWidget);
  }, variant: _macOS);

  testWidgets('Playlist replacement does not reload after a held Undo',
      (tester) async {
    final http = await _pump(tester, empty: false);
    await removeFirst(tester);
    http.holdAdd = Completer<void>();
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(http.requests.last.uri.path, '/api/v1/playlists/7/tracks');
    expect(http.ids, [102, 101]);
    await replacePlaylist(tester);
    http.holdAdd!.complete();
    await tester.pumpAndSettle();
    expect(http.requests.where((r) => r.uri.path == '/api/v1/playlists/8'),
        hasLength(1));
    expect(find.text('Harbour recording 202'), findsOneWidget);
  }, variant: _macOS);

  testWidgets('Playlist replacement retires a held AutoMix', (tester) async {
    final http = await _pump(tester, empty: false);
    http.holdMix = Completer<void>();
    await tester.tap(find.byKey(const ValueKey('mix_toggle')));
    await _waitForWrite(tester, http, 3, '/api/v1/playlists/7/auto-mix');
    await replacePlaylist(tester);
    http.holdMix!.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('Blended '), findsNothing);
    expect(find.byKey(const ValueKey('mix_reorder_button')), findsNothing);
    expect(find.text('Harbour recording 202'), findsOneWidget);
  }, variant: _macOS);

  testWidgets('Account replacement retires the previous Undo action',
      (tester) async {
    final http = await _pump(tester, empty: false);
    await removeFirst(tester);
    expect(http.ids, [102]);
    await SecureStorage().saveTokens(
        accessToken: 'replacement-fixture', refreshToken: 'fixture');
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(http.requests.map((c) => c.uri.path), [
      '/api/v1/playlists/7',
      '/api/v1/radio/recommendations',
      '/api/v1/playlists/7/tracks/batch-remove',
      '/api/v1/radio/recommendations'
    ]);
    expect(http.ids, [102]);
  }, variant: _macOS);

  Future<PlaylistFixtureHttp> startRadioAdd(WidgetTester tester) async {
    final http = await _pump(tester, empty: false);
    http.radio = _radioReply;
    http.holdAdd = Completer<void>();
    await tester.tap(find.text('Song radio'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add to playlist').first);
    await tester.pumpAndSettle();
    expect(http.ids, [101, 102, 104]);
    expect(find.text('Adding…'), findsOneWidget);
    return http;
  }

  testWidgets('Smart reorder recovers the persisted order after a details edit',
      (tester) async {
    final http = await _pump(tester, empty: false);
    await tester.tap(find.byKey(const ValueKey('mix_toggle')));
    await tester.pumpAndSettle();
    http.failSmartReorder = Completer<void>();
    await tester.tap(find.byKey(const ValueKey('mix_reorder_button')));
    await _waitForWrite(tester, http, 4, '/api/v1/playlists/7/smart-reorder');
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Edit details'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.enterText(
        find.widgetWithText(TextFormField, 'Name'), 'Harbour lights');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(http.name, 'Harbour lights');
    http.failSmartReorder!.complete();
    await tester.pumpAndSettle();
    expect(http.requests.last.method, 'GET');
    expect(find.text('Harbour lights'), findsOneWidget);
    expect(tester.getTopLeft(find.text('Harbour recording 102')).dy,
        lessThan(tester.getTopLeft(find.text('Harbour recording 101')).dy));
  }, variant: _macOS);

  for (final reorderFirst in [true, false]) {
    testWidgets(
        'Held radio Add reconciles when reorder finishes ${reorderFirst ? 'first' : 'last'}',
        (tester) async {
      final http = await startRadioAdd(tester);
      if (!reorderFirst) http.deferReorder = Completer<void>();
      await tester.tap(find.byTooltip('Edit mode'));
      await tester.pumpAndSettle();
      tester
          .widget<SliverReorderableList>(find.byType(SliverReorderableList))
          .onReorderItem!(0, 1);
      // The invalidated footer animates until both edits settle. Waiting for
      // all animations here would time out the intentionally held request.
      await _waitForWrite(tester, http, 4, '/api/v1/playlists/7/tracks/reorder',
          method: 'PUT');
      if (reorderFirst) expect(http.ids, [102, 101, 104]);
      http.holdAdd!.complete();
      if (!reorderFirst) {
        await _pumpUntil(tester,
            () => find.text('Harbour recording 104').evaluate().isNotEmpty);
        expect(http.ids, [101, 102, 104]);
        expect(find.text('Harbour recording 104'), findsOneWidget);
        http.deferReorder!.complete();
      }
      await tester.pumpAndSettle();
      expect(http.ids, [102, 101, 104]);
      expect(http.requests.reversed.elementAt(1).method, 'GET');
      expect(
          http.requests.reversed.elementAt(1).uri.path, '/api/v1/playlists/7');
      expect(http.requests.last.uri.path, '/api/v1/radio/recommendations');
      expect(find.text('Harbour recording 104'), findsOneWidget);
      expect(tester.getTopLeft(find.text('Harbour recording 102')).dy,
          lessThan(tester.getTopLeft(find.text('Harbour recording 101')).dy));
      await tester.tap(find.text('Song radio'));
      await tester.pumpAndSettle();
      expect(jsonDecode(http.requests.last.body)['playlistId'], 7);
    }, variant: _macOS);
  }

  testWidgets('Held radio Add cannot reload a replacement playlist',
      (tester) async {
    final http = await startRadioAdd(tester);
    await replacePlaylist(tester);
    http.holdAdd!.complete();
    await tester.pumpAndSettle();
    expect(http.requests, hasLength(5));
    expect(http.requests.last.uri.path, '/api/v1/radio/recommendations');
    expect(find.text('Harbour recording 202'), findsOneWidget);
    expect(find.text('Harbour recording 104'), findsNothing);
    expect(find.textContaining('Added to'), findsNothing);
  }, variant: _macOS);

  testWidgets('Held radio Add cannot reload a replacement account',
      (tester) async {
    final http = await startRadioAdd(tester);
    await SecureStorage().saveTokens(
        accessToken: 'replacement-fixture', refreshToken: 'fixture');
    http.holdAdd!.complete();
    await tester.pumpAndSettle();
    expect(http.requests, hasLength(3));
    expect(find.text('Song radio'), findsNothing);
    expect(find.textContaining('Added to'), findsNothing);
  }, variant: _macOS);

  testWidgets('An earlier removal response cannot erase a radio Add reload',
      (tester) async {
    final http = await _pump(tester, empty: false);
    http.holdRemove = Completer<void>();
    await removeFirst(tester);
    expect(http.ids, [102]);
    http.radio = _radioReply;
    await tester.tap(find.text('Song radio'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add to playlist').first);
    await tester.pumpAndSettle();
    expect(find.text('Harbour recording 104'), findsOneWidget);
    http.holdRemove!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Harbour recording 104'), findsOneWidget);
    expect(find.text('Harbour recording 101'), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('Undo'), findsOneWidget);
  }, variant: _macOS);

  Future<PlaylistFixtureHttp> startFailedRefresh(WidgetTester tester) async {
    await SecureStorage()
        .saveTokens(accessToken: 'expired-fixture', refreshToken: 'fixture');
    final http = await startRadioAdd(tester);
    http.rejectRefresh = Completer<void>();
    http.holdAdd!.complete();
    await _waitForWrite(tester, http, 5, '/api/v1/auth/refresh');
    expect(http.requests[3].method, 'GET');
    expect(http.requests[3].uri.path, '/api/v1/playlists/7');
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    return http;
  }

  testWidgets(
      'Playlist GET failed refresh ends loading and permits a fresh retry',
      (tester) async {
    final http = await startFailedRefresh(tester);
    final scope = SecureStorage().captureSession();
    http.rejectRefresh!.complete();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(scope.wasRetiredByFailedRefresh, isTrue);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('Sign in'), findsOneWidget);
    expect(find.text('Harbour recording 104'), findsNothing);
    http.rejectRefresh = null;
    await SecureStorage()
        .saveTokens(accessToken: 'renewed-fixture', refreshToken: 'fixture');
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(http.requests, hasLength(7));
    expect(http.requests.reversed.elementAt(1).method, 'GET');
    expect(http.requests.reversed.elementAt(1).uri.path, '/api/v1/playlists/7');
    expect(http.requests.last.uri.path, '/api/v1/radio/recommendations');
    expect(find.text('Harbour recording 104'), findsOneWidget);
  }, variant: _macOS);

  testWidgets('Playlist GET failed refresh does not replace the new route',
      (tester) async {
    final http = await startFailedRefresh(tester);
    await replacePlaylist(tester);
    http.rejectRefresh!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Morning ferry'), findsOneWidget);
    expect(find.textContaining('Sign in'), findsNothing);
    expect(find.text('Retry'), findsNothing);
  }, variant: _macOS);

  testWidgets('Song radio retires on a routed playlist replacement',
      (tester) async {
    final held = Completer<Object>();
    final http = await _pump(tester,
        empty: false, heldRadio: true, initialRadio: (_) => held.future);
    http.radio = (_) => {..._radioReply('playlist'), 'recommendations': []};
    await tester.tap(find.text('Song radio'));
    await _waitForRadio(tester, http, 2);
    expect(jsonDecode(http.requests.last.body)['playlistId'], 7);
    final router =
        GoRouter.of(tester.element(find.byType(PlaylistDetailScreen)));
    router.go('/playlists/8');
    await tester.pumpAndSettle();
    expect(find.text('Morning ferry'), findsOneWidget);
    held.complete(_radioReply('playlist'));
    await tester.pumpAndSettle();
    expect(find.text('Night crossing'), findsNothing);
    http.radio = _radioReply;
    await tester.tap(find.text('Refresh suggestions'));
    await tester.pumpAndSettle();
    expect(jsonDecode(http.requests.last.body)['playlistId'], 8);
    expect(find.text('Night crossing'), findsOneWidget);
  }, variant: _macOS);

  testWidgets(
      'Song radio retires visible results and captured Add on account replacement',
      (tester) async {
    final http = await _pump(tester, empty: false);
    http.radio = _radioReply;
    await tester.tap(find.text('Song radio'));
    await tester.pumpAndSettle();
    final add = tester
        .widget<TextButton>(
            find.widgetWithText(TextButton, 'Add to playlist').first)
        .onPressed!;
    final storage = SecureStorage();
    await storage.saveTokens(
        accessToken: 'replacement-fixture', refreshToken: 'fixture');
    add();
    await tester.pumpAndSettle();
    expect(find.text('Night crossing'), findsNothing);
    expect(find.text('Song radio'), findsNothing);
    expect(http.requests, hasLength(2));
    expect(http.ids, [101, 102]);
  }, variant: _macOS);

  testWidgets('Song radio reflows with enlarged desktop text', (tester) async {
    final http = await _pump(tester,
        width: 960,
        childWidth: 390,
        scale: 2,
        empty: false,
        djModeEnabled: false);
    http.radio = _radioReply;
    await tester.tap(find.text('Song radio'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Add Night crossing to playlist'), findsOneWidget);
    await _save(tester, 'song-radio-compact');
    expect(tester.takeException(), isNull);
  }, variant: _macOS);

  testWidgets('Manual Library Add still works on a public playlist',
      (tester) async {
    final http = await _pump(tester, empty: false, isPublic: true);
    await tester.tap(find.byKey(const ValueKey('playlist_add_tracks_action')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(addTracksRowKey(103)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(addTracksConfirmKey));
    await tester.pumpAndSettle();
    final write = http.requests.singleWhere((call) => call.method == 'POST');
    expect(write.uri.path, '/api/v1/playlists/7/tracks');
    expect(http.ids, [101, 102, 103]);
    expect(find.text('Harbour recording 103'), findsOneWidget);
  }, variant: _macOS);

  testWidgets('Song radio admits a single Add until the authoritative reload',
      (tester) async {
    final http = await _pump(tester, empty: false);
    http.radio = _radioReply;
    http.holdAdd = Completer<void>();
    await tester.tap(find.text('Song radio'));
    await tester.pumpAndSettle();
    final adds = find.widgetWithText(TextButton, 'Add to playlist');
    final stale = tester.widget<TextButton>(adds.last).onPressed!;
    await tester.tap(adds.first);
    await tester.pumpAndSettle();
    expect(find.text('Adding…'), findsOneWidget);
    expect(tester.widget<TextButton>(adds).onPressed, isNull);
    expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, 'Song radio'))
            .onPressed,
        isNull);
    stale();
    await tester.pumpAndSettle();
    expect(http.ids, [101, 102, 104]);
    expect(http.requests.last.uri.path, '/api/v1/playlists/7/private-tracks');
    http.holdAdd!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Harbour recording 104'), findsOneWidget);
    expect(http.requests.where((r) => r.uri.path.endsWith('/private-tracks')),
        hasLength(1));
    await tester.tap(find.text('Song radio'));
    await tester.pumpAndSettle();
    expect(jsonDecode(http.requests.last.body)['playlistId'], 7);
    expect(find.text('Night crossing'), findsNothing);
    expect(find.text('Tide pools'), findsOneWidget);
  }, variant: _macOS);

  testWidgets(
      'desktop detail replaces decorative hero with a flat ruled header',
      (tester) async {
    await _pump(tester);
    final detail = find.byType(PlaylistDetailScreen);
    expect(find.descendant(of: detail, matching: find.byType(FlexibleSpaceBar)),
        findsNothing);
    expect(
        tester.widget<SliverAppBar>(find.byType(SliverAppBar)).pinned, isTrue);
    final gradients = tester
        .widgetList<DecoratedBox>(
            find.descendant(of: detail, matching: find.byType(DecoratedBox)))
        .where((box) =>
            box.decoration is BoxDecoration &&
            (box.decoration as BoxDecoration).gradient != null);
    expect(gradients, isEmpty);
    final title = _paragraph(tester, find.text('Night ferry'));
    expect(title.text.style?.shadows, isNull);
    final rule = find.byKey(const ValueKey('playlist_detail_header'));
    expect(rule, findsOneWidget);
    final decoration =
        tester.widget<DecoratedBox>(rule).decoration as BoxDecoration;
    expect(decoration.borderRadius, isNull);
    expect((decoration.border! as Border).bottom.width, 1);
    expect(tester.getRect(rule).left,
        tester.getRect(find.byType(CustomScrollView)).left);
    expect(tester.getRect(rule).right,
        tester.getRect(find.byType(CustomScrollView)).right);
    expect(tester.getRect(find.byType(AppBar)).height, lessThan(100));
    expect(tester.takeException(), isNull);
  }, variant: _macOS);

  for (final width in [960.0, 1440.0]) {
    for (final scale in [1.0, 2.0]) {
      for (final empty in [true, false]) {
        testWidgets(
            'routed detail intrinsic title and actions $width ${scale}x empty=$empty',
            (tester) async {
          await _pump(tester,
              width: width, scale: scale, empty: empty, name: _longName);
          expect(find.text(_longName), findsOneWidget);
          final semantics = tester.ensureSemantics();
          try {
            await tester.pump();
            expect(find.bySemanticsLabel(_longName), findsOneWidget);
          } finally {
            semantics.dispose();
          }
          _expectTextFits(tester, find.text(_longName));
          final title = _paragraph(tester, find.text(_longName));
          expect(title.textScaler.scale(20), scale * 20);
          expect(title.maxLines, isNull);
          final header = find.byKey(const ValueKey('playlist_detail_header'));
          final bounds = tester.getRect(header);
          expect(
              bounds.left, tester.getRect(find.byType(CustomScrollView)).left);
          expect(bounds.right, width);
          expect(tester.getRect(find.text(_longName)).left, bounds.left + 16);
          expect(find.text(empty ? '0 tracks • 0m' : '2 tracks • 6m'),
              findsOneWidget);
          final play = find.widgetWithText(FilledButton, 'Play');
          final shuffle = find.widgetWithText(OutlinedButton, 'Shuffle');
          expect(tester.widget<FilledButton>(play).onPressed,
              empty ? isNull : isNotNull);
          expect(tester.widget<OutlinedButton>(shuffle).onPressed,
              empty ? isNull : isNotNull);
          for (final control in [
            play,
            shuffle,
            find.byKey(const ValueKey('playlist_add_tracks_action')),
            find.byTooltip('Edit mode'),
            find.byType(PopupMenuButton<String>),
            if (!empty) find.byKey(const ValueKey('playlist_download_all')),
          ]) {
            final rect = tester.getRect(_surface(control));
            expect(rect.height, greaterThanOrEqualTo(40));
            expect(rect.left, greaterThanOrEqualTo(bounds.left));
            expect(rect.right, lessThanOrEqualTo(width));
            expect(rect.bottom, lessThanOrEqualTo(932));
          }
          _expectTextFits(tester, find.text('Play'));
          _expectTextFits(tester, find.text('Shuffle'));
          if (!empty) _expectTextFits(tester, find.text('Download all'));
          await _expectRulePixels(tester, bounds);
          await _save(tester,
              'detail-${width.toInt()}-${scale.toInt()}x-${empty ? 'empty' : 'populated'}');
          expect(tester.takeException(), isNull);
        }, variant: _macOS);
      }
    }
  }

  testWidgets(
      'desktop playback actions reflow inside a narrow routed pane at 2x',
      (tester) async {
    await _pump(tester, scale: 2, empty: false, childWidth: 280);
    expect(tester.takeException(), isNull);
    for (final label in ['Play', 'Shuffle', 'Download all']) {
      _expectTextFits(tester, find.text(label));
    }
    final play =
        tester.getRect(_surface(find.widgetWithText(FilledButton, 'Play')));
    final shuffle = tester
        .getRect(_surface(find.widgetWithText(OutlinedButton, 'Shuffle')));
    expect(shuffle.top, greaterThan(play.bottom));
  }, variant: _macOS);

  for (final width in [960.0, 1440.0]) {
    testWidgets('native menu edit save and library add requests $width at 2x',
        (tester) async {
      final http = await _pump(tester, width: width, scale: 2);
      final more = find.byType(PopupMenuButton<String>);
      await _tabTo(tester, more);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      for (final label in ['Select tracks', 'Edit details', 'Delete']) {
        expect(find.text(label), findsOneWidget);
        _expectTextFits(tester, find.text(label));
      }
      await tester.tap(find.text('Edit details'));
      await tester.pumpAndSettle();
      expect(find.text('Edit Playlist'), findsOneWidget);
      await tester.enterText(
          find.widgetWithText(TextFormField, 'Name'), 'Harbour lights');
      final save = find.widgetWithText(FilledButton, 'Save');
      await _tabTo(tester, save);
      expect(save.hitTestable(), findsOneWidget);
      _expectTextFits(tester, find.text('Save'));
      expect(tester.getRect(save).bottom, lessThan(932));
      await _save(tester, 'detail-edit-${width.toInt()}-2x');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      final put = http.requests.singleWhere((call) => call.method == 'PUT');
      expect(put.uri.path, '/api/v1/playlists/7');
      expect(jsonDecode(put.body), {
        'name': 'Harbour lights',
        'description': 'Field recordings and late-night sessions',
        'coverUrl': '',
        'isPublic': false,
      });
      expect(find.text('Harbour lights'), findsOneWidget);
      await tester
          .tap(find.byKey(const ValueKey('playlist_add_tracks_action')));
      await tester.pumpAndSettle();
      expect(find.byKey(addTracksSheetKey), findsOneWidget);
      final library = http.requests
          .singleWhere((call) => call.uri.path == '/api/v1/library');
      expect(library.method, 'GET');
      expect(library.uri.queryParameters, containsPair('limit', '20'));
      await tester.tap(find.byKey(addTracksRowKey(103)));
      await tester.pumpAndSettle();
      final add = find.byKey(addTracksConfirmKey);
      await _tabTo(tester, add);
      expect(add.hitTestable(), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      final post = http.requests.singleWhere((call) =>
          call.method == 'POST' &&
          call.uri.path != '/api/v1/radio/recommendations');
      expect(post.uri.path, '/api/v1/playlists/7/tracks');
      expect(jsonDecode(post.body), {
        'trackIds': [103]
      });
      expect(
          http.requests.where((call) =>
              call.uri.path == '/api/v1/playlists/7' && call.method == 'GET'),
          hasLength(2));
      expect(find.text('1 track • 3m'), findsOneWidget);
      expect(find.text('Harbour recording 103'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: _macOS);
  }

  testWidgets(
      'desktop play shuffle downloads edit selection and pinned scroll retain owners',
      (tester) async {
    final http = await _pump(tester, scale: 2, empty: false);
    final context = tester.element(find.byType(PlaylistDetailScreen));
    final playback = context.read<PlaybackState>() as _Playback;
    final downloads = context.read<DownloadState>() as _Downloads;
    await tester.tap(find.widgetWithText(FilledButton, 'Play'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(OutlinedButton, 'Shuffle'));
    await tester.pumpAndSettle();
    expect(playback.requests.first, ['101', '102']);
    expect(playback.requests.last, unorderedEquals(['101', '102']));
    expect(
        playback.contexts.every((c) =>
            c?.id == '7' &&
            c?.label == 'Night ferry' &&
            c?.kind == PlaybackContextKind.playlist),
        isTrue);
    await tester.tap(find.byKey(const ValueKey('playlist_download_all')));
    await tester.pumpAndSettle();
    expect(downloads.requests, [
      [101, 102]
    ]);
    await tester.tap(find.byKey(const ValueKey('mix_toggle')));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<OutlinedButton>(
                find.widgetWithText(OutlinedButton, 'Shuffle'))
            .onPressed,
        isNull);
    final mixPost = http.requests.last;
    expect('${mixPost.method} ${mixPost.uri.path}',
        'POST /api/v1/playlists/7/auto-mix');
    expect(jsonDecode(mixPost.body), <String, dynamic>{});
    final reorder = find.byKey(const ValueKey('mix_reorder_button'));
    expect(tester.getRect(_surface(reorder)).height, greaterThanOrEqualTo(40));
    await tester.tap(reorder);
    await tester.pumpAndSettle();
    final reorderPost = http.requests.reversed.elementAt(1);
    expect(reorderPost.uri.path, '/api/v1/playlists/7/smart-reorder');
    expect(jsonDecode(reorderPost.body), {'regeneratePlan': true});
    expect(http.requests.last.uri.path, '/api/v1/radio/recommendations');
    expect(jsonDecode(http.requests.last.body)['playlistId'], 7);
    expect(playback.contexts.first!.recommendations!.current, isTrue);
    // An order-only response retires the held blended plan, as before.
    expect(find.byKey(const ValueKey('mix_reorder_button')), findsNothing);
    expect(
        find.byKey(const ValueKey('harmonic_discovery_action')).hitTestable(),
        findsOneWidget);
    await tester.tap(find.byTooltip('Edit mode'));
    await tester.pumpAndSettle();
    expect(find.byType(SliverReorderableList), findsOneWidget);
    await tester.tap(find.byTooltip('Done editing'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select tracks'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Cancel selection'), findsOneWidget);
    expect(find.byType(Checkbox), findsNWidgets(2));
    await tester.tap(find.byTooltip('Cancel selection'));
    await tester.pumpAndSettle();
    final scrollable = tester.state<ScrollableState>(find
        .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable))
        .first);
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(
        find.byKey(const ValueKey('playlist_add_tracks_action')).hitTestable(),
        findsOneWidget);
    expect(
        tester.widget<SliverAppBar>(find.byType(SliverAppBar)).pinned, isTrue);
    expect(http.requests, hasLength(5),
        reason: 'smart reorder refreshes recommendations once');
    expect(tester.takeException(), isNull);
  }, variant: _macOS);

  for (final action in ['playlist Play', 'row Play', 'row swipe']) {
    testWidgets('$action preserves ordinary playlist Queue duration hints',
        (tester) async {
      final http = await _pump(tester,
          empty: false,
          djModeEnabled: false,
          durations: {101: 200731, 102: null});
      final playback = tester
          .element(find.byType(PlaylistDetailScreen))
          .read<PlaybackState>() as _Playback;
      expect(playback.plays, isEmpty);
      expect(playback.inserts, isEmpty);

      switch (action) {
        case 'playlist Play':
          await tester.tap(find.widgetWithText(FilledButton, 'Play'));
        case 'row Play':
          await tester.tap(find.text('Harbour recording 102'));
        case 'row swipe':
          await tester.drag(
              find.text('Harbour recording 101'), const Offset(320, 0));
      }
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(http.requests.map((call) => '${call.method} ${call.uri.path}'),
          ['GET /api/v1/playlists/7', 'POST /api/v1/radio/recommendations']);
      expect(find.text('Harbour recording 101'), findsOneWidget);
      expect(find.text('Harbour recording 102'), findsOneWidget);

      final Map<String, dynamic> track;
      if (action == 'row swipe') {
        expect(playback.plays, isEmpty);
        final insert = playback.inserts.single;
        expect(insert.mode, QueueInsertMode.addToQueue);
        track = insert.track;
      } else {
        expect(playback.inserts, isEmpty);
        final play = playback.plays.single;
        expect(play.startIndex, action == 'row Play' ? 1 : 0);
        expect(play.context?.kind, PlaybackContextKind.playlist);
        expect(play.context?.id, '7');
        expect(play.context?.label, 'Night ferry');
        expect(play.tracks.map((track) => track['id']), [101, 102]);
        expect(play.tracks.last['duration'], 0);
        expect(play.tracks.last.containsKey('duration_ms'), isFalse);
        track = play.tracks.first;
      }
      expect(track['id'], 101);
      expect(track['duration'], 200);
      expect(track['duration_ms'], 200731);
      // Hand off the same map from the mounted control to the real resolver.
      final resolver = PlaybackSourceResolver(
        signedAudioUrlService: SignedAudioUrlService.withRequester((_) async {
          fail('Playlist fixture tracks are all downloaded');
        }),
        localResolver: _PlaylistDownloads(),
      );
      final item = action == 'row swipe'
          ? await resolver.resolveTrack(track)
          : (await resolver.resolveQueue(playback.plays.single.tracks)).first;
      expect(item.duration?.inMilliseconds, 200731);
    }, variant: _macOS);
  }

  testWidgets('959 preserves literal mobile flexible hero layout',
      (tester) async {
    await _pump(tester, width: 959);
    final appBar = tester.widget<SliverAppBar>(find.byType(SliverAppBar));
    expect(appBar.expandedHeight, 200);
    expect(appBar.pinned, isTrue);
    expect(find.byType(FlexibleSpaceBar), findsOneWidget);
    expect(find.byKey(const ValueKey('playlist_detail_header')), findsNothing);
    final title = _paragraph(tester, find.text('Night ferry'));
    expect(title.text.style!.shadows!.single.blurRadius, 4);
    final wash = tester
        .widgetList<DecoratedBox>(find.byType(DecoratedBox))
        .map((box) => box.decoration)
        .whereType<BoxDecoration>()
        .where((decoration) => decoration.gradient != null)
        .single;
    final gradient = wash.gradient! as LinearGradient;
    expect(gradient.colors.first,
        AppTheme.darkTheme.colorScheme.primary.withValues(alpha: .6));
    expect(find.byIcon(Icons.queue_music), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: _macOS);
}

Future<void> _tabTo(WidgetTester tester, Finder target) async {
  bool focused() {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null) return false;
    return target.evaluate().any((element) {
      var found = identical(context, element);
      context.visitAncestorElements((ancestor) {
        if (identical(ancestor, element)) found = true;
        return !found;
      });
      return found;
    });
  }

  for (var i = 0; i < 60 && !focused(); i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
  }
  expect(focused(), isTrue,
      reason: 'native keyboard focus reaches the actual action');
}

Finder _surface(Finder control) {
  final inside = find.descendant(of: control, matching: find.byType(Material));
  return inside.evaluate().isNotEmpty
      ? inside.first
      : find.ancestor(of: control, matching: find.byType(Material)).first;
}

void _expectTextFits(WidgetTester tester, Finder text) {
  final paragraph = _paragraph(tester, text);
  expect(paragraph.didExceedMaxLines, isFalse);
  final painter = TextPainter(
      text: paragraph.text,
      textDirection: paragraph.textDirection,
      textScaler: paragraph.textScaler,
      maxLines: paragraph.maxLines)
    ..layout(maxWidth: paragraph.size.width);
  expect(paragraph.size.height + .01, greaterThanOrEqualTo(painter.height));
  final boxes = paragraph.getBoxesForSelection(TextSelection(
      baseOffset: 0, extentOffset: paragraph.text.toPlainText().length));
  for (final box in boxes) {
    expect(box.left, greaterThanOrEqualTo(-.01));
    expect(box.right, lessThanOrEqualTo(paragraph.size.width + .01));
    expect(box.bottom, lessThanOrEqualTo(paragraph.size.height + .01));
  }
  painter.dispose();
}

Future<void> _expectRulePixels(WidgetTester tester, Rect rect) async {
  final colors =
      Theme.of(tester.element(find.byType(PlaylistDetailScreen))).colorScheme;
  await tester.runAsync(() async {
    final render =
        _capture.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await render.toImage();
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    Color pixel(double x, double y) {
      final i = (y.floor() * image.width + x.floor()) * 4;
      return Color.fromARGB(bytes.getUint8(i + 3), bytes.getUint8(i),
          bytes.getUint8(i + 1), bytes.getUint8(i + 2));
    }

    for (final x in [
      rect.left,
      rect.left + 16,
      rect.center.dx,
      rect.right - 1
    ]) {
      expect(pixel(x, rect.bottom - 1), colors.outline);
      if (x > rect.left && x < rect.right - 1) {
        expect(pixel(x, rect.bottom - 2), colors.surface);
      }
    }
    image.dispose();
  });
}

RenderParagraph _paragraph(WidgetTester tester, Finder text) =>
    tester.renderObject<RenderParagraph>(
        find.descendant(of: text, matching: find.byType(RichText)));

Future<PlaylistFixtureHttp> _pump(WidgetTester tester,
    {double width = 960,
    double scale = 1,
    bool empty = true,
    bool isPublic = false,
    bool djModeEnabled = true,
    Map<int, int?> durations = const {},
    String name = 'Night ferry',
    Object Function(String)? initialRadio,
    bool heldRadio = false,
    double? childWidth}) async {
  expect(defaultTargetPlatform, TargetPlatform.macOS);
  await loadFlightFonts(tester);
  tester.view
    ..physicalSize = Size(width, 932)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final http = PlaylistFixtureHttp(
      empty: empty, name: name, durationOverrides: durations)
    ..isPublic = isPublic
    ..radio = initialRadio ?? _radioReply;
  HttpOverrides.global = http;
  final playback = _Playback();
  final downloads = _Downloads();
  addTearDown(playback.dispose);
  addTearDown(downloads.dispose);
  SharedPreferences.setMockInitialValues({
    'app_settings': jsonEncode({'djModeEnabled': djModeEnabled}),
  });
  final prefs = await SharedPreferences.getInstance();
  final router = GoRouter(initialLocation: '/playlists/7', routes: [
    ShellRoute(
      builder: (_, __, child) => ScaffoldWithNavBar(
          miniPlayer: const SizedBox.shrink(),
          child: childWidth == null
              ? child
              : Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(width: childWidth, child: child))),
      routes: [
        GoRoute(path: '/playlists', builder: (_, __) => const Scaffold()),
        GoRoute(
            path: '/playlists/:id',
            builder: (_, state) => PlaylistDetailScreen(
                playlistId: int.parse(state.pathParameters['id']!))),
      ],
    ),
  ]);
  addTearDown(router.dispose);
  await tester.pumpWidget(riverpod.ProviderScope(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      child: MultiProvider(
        providers: [
          Provider<ApiClient>.value(value: ApiClient(storage: SecureStorage())),
          ListenableProvider<PlaybackState>.value(value: playback),
          ChangeNotifierProvider<DownloadState>.value(value: downloads),
        ],
        child: MaterialApp.router(
          theme: AppTheme.darkTheme,
          routerConfig: router,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: SoundQDesktopTheme(
                child: RepaintBoundary(key: _capture, child: child!)),
          ),
        ),
      )));
  if (heldRadio) {
    await _waitForRadio(tester, http, 2);
  } else {
    await tester.pumpAndSettle();
  }
  expect(router.routeInformationProvider.value.uri.path, '/playlists/7');
  expect(http.requests.map((c) => '${c.method} ${c.uri.path}'), [
    'GET /api/v1/playlists/7',
    if (!empty && !isPublic) 'POST /api/v1/radio/recommendations'
  ]);
  return http;
}

Future<void> _save(WidgetTester tester, String name) async {
  const output = String.fromEnvironment('HOTATE_DETAIL_CAPTURE_DIR');
  if (output.isEmpty) return;
  await tester.runAsync(() async {
    final render =
        _capture.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await render.toImage();
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    await File('$output/$name.png').create(recursive: true);
    await File('$output/$name.png').writeAsBytes(bytes.buffer.asUint8List());
    image.dispose();
  });
}

class _Playback extends FakePlayback {
  final plays = <({
    List<Map<String, dynamic>> tracks,
    int startIndex,
    PlaybackContext? context,
  })>[];
  final inserts = <({Map<String, dynamic> track, QueueInsertMode mode})>[];

  Iterable<List<String>> get requests =>
      plays.map((play) => [for (final track in play.tracks) '${track['id']}']);
  Iterable<PlaybackContext?> get contexts => plays.map((play) => play.context);

  @override
  Future<void> playQueue(List<Map<String, dynamic>> tracks,
      {int startIndex = 0, PlaybackContext? context}) async {
    plays.add((tracks: tracks, startIndex: startIndex, context: context));
  }

  @override
  QueueInsertMode get swipeQueueMode => QueueInsertMode.addToQueue;

  @override
  Future<void> queueTrack(Map<String, dynamic> track,
      {required QueueInsertMode mode}) async {
    inserts.add((track: track, mode: mode));
  }
}

class _Downloads extends ChangeNotifier implements DownloadState {
  final requests = <List<int>>[];
  @override
  Set<int> get downloadedTrackIds => {};
  @override
  List<DownloadedTrack> get downloads => [];
  @override
  bool isDownloading(int id) => false;
  @override
  Future<void> downloadTracks(Iterable<Track> tracks) async {
    requests.add(tracks.map((track) => track.id).toList());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PlaylistDownloads implements LocalAudioArtifactResolver {
  @override
  Future<String?> localAudioPath(int trackId) async => '/fixture/$trackId.mp3';
}

Future<void> _waitForRadio(
        WidgetTester tester, PlaylistFixtureHttp http, int count) =>
    _waitForWrite(tester, http, count, '/api/v1/radio/recommendations');

Future<void> _pumpUntil(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (ready()) return;
  }
  fail('Expected playlist update did not arrive');
}

Future<void> _waitForWrite(
    WidgetTester tester, PlaylistFixtureHttp http, int count, String path,
    {String method = 'POST'}) async {
  await _pumpUntil(
      tester,
      () =>
          http.requests.length == count && http.requests.last.body.isNotEmpty);
  expect(http.requests, hasLength(count));
  expect(http.requests.last.method, method);
  expect(http.requests.last.uri.path, path);
  expect(http.requests.last.body, isNotEmpty);
}

Map<String, Object> _radioReply(String mode) {
  Map<String, Object> song(int id, String title, String reason) => {
        'track': {
          'id': id,
          'title': title,
          'artist': 'Field ensemble',
          'durationMs': 201000
        },
        'reason': reason,
      };
  return {
    'algorithmVersion': 'context-radio-v3',
    'recommendations': mode == 'mix'
        ? [
            {...song(105, 'Eastbound', 'close_tempo'), 'bpm': 121}
          ]
        : [
            song(104, 'Night crossing', 'similar_vibe'),
            song(103, 'Tide pools', 'same_artist')
          ],
  };
}

class PlaylistFixtureCall {
  PlaylistFixtureCall(this.method, this.uri);
  final String method;
  final Uri uri;
  String body = '';
  int statusCode = 200;
}

// Controlled transport only: actual route, PlaylistService, ApiClient and JSON
// decoder are production. This is widget evidence, not backend/native proof.
class PlaylistFixtureHttp extends HttpOverrides {
  PlaylistFixtureHttp(
      {required this.empty,
      required this.name,
      this.tracks = const {},
      this.durationOverrides = const {}})
      : ids = tracks.keys.toList();
  final bool empty;
  final Map<int, int?> durationOverrides;
  final Map<int, ({String title, int durationMs})> tracks;
  String name;
  final requests = <PlaylistFixtureCall>[];
  final List<int> ids;
  bool isPublic = false;
  Map<String, Object> get playlist => {
        'id': 7,
        'isPublic': isPublic,
        'canManage': true,
        'name': name,
        'description': 'Field recordings and late-night sessions',
        'track_count': ids.length,
        'tracks': [for (final id in ids) track(id)],
        'created_at': '2026-01-01T00:00:00Z',
        'updated_at': '2026-01-01T00:00:00Z',
      };
  Map<String, Object> track(int id) => {
        'id': id,
        'identity_hash': 'fixture-$id',
        'title': tracks[id]?.title ?? 'Harbour recording $id',
        'artist': 'Field ensemble',
        if (!durationOverrides.containsKey(id))
          'duration_ms': tracks[id]?.durationMs ?? 200000,
        if (durationOverrides[id] case final int ms) 'duration_ms': ms,
        'created_at': '2026-01-01T00:00:00Z',
        'updated_at': '2026-01-01T00:00:00Z',
      };
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    if (!empty && ids.isEmpty) ids.addAll([101, 102]);
    return _Http(this);
  }

  Object Function(String mode)? radio;
  Completer<void>? holdAdd;
  Completer<void>? holdRemove;
  Completer<void>? deferReorder;
  Completer<void>? holdMix;
  Completer<void>? failSmartReorder;
  Completer<void>? rejectRefresh;
  Object respond(PlaylistFixtureCall call) {
    if (call.method == 'POST' &&
        call.uri.path == '/api/v1/radio/recommendations') {
      return radio!(jsonDecode(call.body)['mode'] as String);
    }
    if (call.method == 'GET' && call.uri.path == '/api/v1/playlists') {
      return {
        'playlists': [playlist],
        'total': 1
      };
    }
    if (call.method == 'GET' && call.uri.path == '/api/v1/playlists/8') {
      return {
        ...playlist,
        'id': 8,
        'name': 'Morning ferry',
        'tracks': [track(202)],
        'track_count': 1
      };
    }
    if (call.method == 'POST' && call.uri.path == '/api/v1/auth/refresh') {
      call.statusCode = 401;
      return rejectRefresh!.future.then((_) => {'code': 'UNAUTHORIZED'});
    }
    if (call.method == 'GET' && call.uri.path == '/api/v1/playlists/7') {
      if (rejectRefresh != null) {
        call.statusCode = 401;
        return {'code': 'UNAUTHORIZED'};
      }
      return playlist;
    }
    if (call.method == 'PUT' && call.uri.path == '/api/v1/playlists/7') {
      name = (jsonDecode(call.body) as Map<String, dynamic>)['name'] as String;
      return playlist;
    }
    if (call.method == 'GET' && call.uri.path == '/api/v1/library') {
      return {
        'tracks': [track(103)],
        'total': 1,
        'limit': 20,
        'offset': 0
      };
    }
    if (call.method == 'PUT' &&
        call.uri.path == '/api/v1/playlists/7/tracks/reorder') {
      final body = jsonDecode(call.body) as Map<String, dynamic>;
      Object reorder() {
        final track = ids.removeAt(ids.indexOf(body['trackId'] as int));
        ids.insert(body['newPosition'] as int, track);
        return playlist;
      }

      return deferReorder?.future.then((_) => reorder()) ?? reorder();
    }
    if (call.method == 'POST' &&
        call.uri.path == '/api/v1/playlists/7/tracks/batch-remove') {
      final removed = List<int>.from(jsonDecode(call.body)['trackIds'] as List);
      ids.removeWhere(removed.contains);
      final result = playlist;
      return holdRemove?.future.then((_) => result) ?? result;
    }
    if (call.method == 'POST' &&
        (call.uri.path == '/api/v1/playlists/7/tracks' ||
            call.uri.path == '/api/v1/playlists/7/private-tracks')) {
      final added = List<int>.from(jsonDecode(call.body)['trackIds'] as List);
      ids.addAll(added);
      final result = {'added': added, 'skipped': <int>[], 'playlist': playlist};
      return holdAdd?.future.then((_) => result) ?? result;
    }
    if (call.method == 'POST' &&
        call.uri.path == '/api/v1/playlists/7/auto-mix') {
      final result = {'transitions': <Object>[]};
      return holdMix?.future.then((_) => result) ?? result;
    }
    if (call.method == 'POST' &&
        call.uri.path == '/api/v1/playlists/7/smart-reorder') {
      if (failSmartReorder != null) {
        call.statusCode = 500;
        return failSmartReorder!.future.then((_) {
          ids.setAll(0, ids.reversed.toList());
          return {'code': 'REORDER_FAILED'};
        });
      }
      return {
        'order': ids.reversed.toList(),
        'editedSeamsKept': 0,
        'seamsRegenerated': 0
      };
    }
    throw StateError('Unexpected ${call.method} ${call.uri}');
  }
}

class _Http extends Fake implements HttpClient {
  _Http(this.fixture);
  final PlaylistFixtureHttp fixture;
  @override
  set idleTimeout(Duration value) {}
  @override
  set connectionTimeout(Duration? value) {}
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final call = PlaylistFixtureCall(method, url);
    fixture.requests.add(call);
    return _Request(call, () => fixture.respond(call));
  }

  @override
  void close({bool force = false}) {}
}

class _Headers extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  void forEach(void Function(String, List<String>) action) =>
      action('content-type', ['application/json']);
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.call, this.response);
  final PlaylistFixtureCall call;
  final FutureOr<Object> Function() response;
  @override
  final headers = _Headers();
  @override
  set followRedirects(bool value) {}
  @override
  set maxRedirects(int value) {}
  @override
  set persistentConnection(bool value) {}
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    call.body = utf8.decode(await stream.expand((bytes) => bytes).toList());
  }

  @override
  Future<HttpClientResponse> close() async =>
      _Response(await response(), call.statusCode);
  @override
  void abort([Object? exception, StackTrace? stackTrace]) {}
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response(Object body, this.statusCode)
      : bytes = utf8.encode(jsonEncode(body));
  final List<int> bytes;
  @override
  StreamSubscription<List<int>> listen(void Function(List<int>)? onData,
          {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      Stream.value(bytes).listen(onData,
          onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  @override
  HttpHeaders get headers => _Headers();
  @override
  final int statusCode;
  @override
  bool get isRedirect => false;
  @override
  List<RedirectInfo> get redirects => [];
  @override
  String get reasonPhrase => 'Controlled detail fixture';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
