import 'package:dio/dio.dart' show ResponseBody;
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'catalog_journey_test.dart' show mount, capture, tap, finish, query;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';
import 'taste_api_test.dart' show status, sample, coast;

const _picks = '/me/discovery/picks';
const _taste = '/me/discovery/taste/imports';
const _channel = MethodChannel('soundq/takeout');
const _draft = {
  'songs': [
    sample,
    {'artist': 'Paper Moons', 'title': 'Skyline', 'weight': 36}
  ],
  'skipped': 7,
  'omitted': 0,
};
const _none = {
  'revision': 'none',
  'status': 'no_profile',
  'source': 'none',
  'songs': [],
  'releases': []
};
final _mac = TargetPlatformVariant.only(TargetPlatform.macOS);

void _picker(Future<Object?> Function(MethodCall) respond) {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, respond);
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
      'review stays local; save, discover and keep are distinct actions',
      (tester) async {
    var saved = false;
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == _taste) {
        if (o.method == 'POST') saved = true;
        return jsonReply(
            saved ? status(revision: songId, saved: true) : status());
      }
      if (o.path == _picks) {
        return jsonReply(!saved
            ? _none
            : {
                'revision': songId,
                'status': 'ready',
                'source': 'catalog',
                'songs': [song(title: 'Waxwing')],
                'releases': [
                  {
                    ...song(id: nextId, source: null, title: 'Lanterns'),
                    'releaseDate': '2026-12-24'
                  }
                ],
              });
      }
      if (o.path == '/catalog/recordings/$songId/save') {
        return jsonReply(
            {'trackId': 16, 'mbid': songId, 'saved': true, 'added': false});
      }
      if (o.path == '/library') return libraryTrack(16);
      return null;
    });
    _picker((call) async => _draft);
    await mount(tester, f);
    try {
      await tap(tester, find.text('Import preferences'));
      await capture(tester, 'mac-choose');
      await tap(tester, find.text('Import YouTube Music'));
      expect(find.text('Save preferences for 2 songs'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'moon');
      await tester.pumpAndSettle();
      expect(find.text('Rain'), findsNothing);
      await tap(tester, find.text('Deselect matches'));
      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();
      expect(f.wire.requests.every((o) => o.method == 'GET'), isTrue);
      await capture(tester, 'mac-review');
      await tap(tester, find.text('Save preferences for 1 song'));
      expect(f.wire.requests.where((o) => o.method == 'POST').single.data, {
        'revision': 'none',
        'source': 'youtube',
        'songs': [sample]
      });
      await capture(tester, 'mac-saved');
      await tap(tester, find.text('Open Discover'));
      expect(find.text('For you'), findsOneWidget);
      expect(find.text('Release radar'), findsOneWidget);
      expect(find.textContaining('2026-12-24'), findsOneWidget);
      expect(find.text('New releases'), findsOneWidget);
      await capture(tester, 'mac-discover');
      await tap(tester, find.byTooltip('Keep in Library'));
      expect(f.wire.requests.where((o) => o.path.endsWith('/save')).single.data,
          {'sourceId': copyId});
      expect(find.textContaining('In Library'), findsOneWidget);
      expect(f.plays, isEmpty);
      expect(f.loads, isEmpty);
      await query(tester);
      expect(find.text('For you'), findsNothing);
      expect(f.wire.requests.where((o) => o.path == _picks), hasLength(2));
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets('Spotify review adds to YouTube and removes just Spotify',
      (tester) async {
    var attempts = 0;
    _picker((call) async {
      expect(call.method, 'chooseSpotify');
      return switch (++attempts) {
        1 => null,
        2 => throw PlatformException(code: 'invalid', message: 'private path'),
        3 => {'songs': [], 'skipped': 4, 'omitted': 0},
        _ => _draft,
      };
    });
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == _picks) {
        return jsonReply(
            {..._none, 'revision': songId, 'status': 'no_catalog'});
      }
      if (o.path != _taste) return null;
      if (o.method == 'GET') {
        return jsonReply(status(revision: songId, saved: true, linked: 1));
      }
      return jsonReply(o.data['remove'] == true
          ? status(revision: lastId, saved: true)
          : status(revision: nextId, saved: true, spotify: true));
    });
    await mount(tester, f, width: 960);
    try {
      final writes = f.wire.requests.where((o) => o.method == 'POST');
      await tap(tester, find.text('Manage preferences'));
      await tap(tester, find.text('Import Spotify'));
      await tap(tester, find.text('Import Spotify'));
      expect(
          find.textContaining('Could not read this Spotify'), findsOneWidget);
      expect(find.textContaining('private path'), findsNothing);
      await tap(tester, find.text('Import Spotify'));
      expect(find.textContaining('No eligible songs'), findsOneWidget);
      await tap(tester, find.text('Import Spotify'));
      expect(find.text('Review Spotify songs'), findsOneWidget);
      expect(find.textContaining('Your YouTube Music import will stay'),
          findsOneWidget);
      expect(find.textContaining('turns off artist matching'), findsOneWidget);
      await tap(tester, find.text('Rain'));
      expect(writes, isEmpty);
      await capture(tester, 'mac-spotify-review');
      await tap(tester, find.text('Save preferences for 1 song'));
      expect(writes.single.data, {
        'revision': songId,
        'source': 'spotify',
        'songs': [coast]
      });
      expect(find.text('2 songs · 2 artists'), findsOneWidget);
      expect(find.text('Replace YouTube Music'), findsOneWidget);
      expect(find.text('Replace Spotify'), findsOneWidget);
      await capture(tester, 'mac-both');
      await tap(tester, find.text('Replace Spotify'));
      expect(
          find.textContaining('replaces your Spotify import'), findsOneWidget);
      await tap(tester, find.text('Cancel'));
      await tap(tester, find.text('Remove Spotify'));
      expect(find.textContaining('Your YouTube Music import will stay'),
          findsOneWidget);
      expect(writes, hasLength(1));
      await tap(tester, find.text('Confirm removal'));
      expect(writes.last.data,
          {'revision': nextId, 'source': 'spotify', 'remove': true});
      expect(find.text('1 song · 1 artist'), findsOneWidget);
      expect(find.text('Import Spotify'), findsOneWidget);
      expect(find.text('Replace YouTube Music'), findsOneWidget);
      expect(f.plays, isEmpty);
      expect(f.loads, isEmpty);
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets('an old server cannot receive a replace-all fallback',
      (tester) async {
    final f = CatalogPlaybackFixture(
        override: (o) => switch (o.path) {
              _picks => jsonReply(_none),
              _taste => jsonReply({}, 404),
              _ => null,
            });
    await mount(tester, f);
    try {
      await tap(tester, find.text('Import preferences'));
      expect(find.textContaining('Update your SoundQ server'), findsOneWidget);
      expect(find.text('Import Spotify'), findsNothing);
      expect(
          f.wire.requests.map((o) => o.path).where((p) => p.contains('/taste')),
          [_taste]);
      expect(f.wire.requests.every((o) => o.method == 'GET'), isTrue);
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets(
      'cancelled or corrupt replacements never overwrite a saved import; matching needs review',
      (tester) async {
    var call = 0;
    _picker((_) async => switch (++call) {
          1 => null,
          2 =>
            throw PlatformException(code: 'conflict', message: 'private path'),
          _ => _draft,
        });
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == _picks) {
        return jsonReply(
            {..._none, 'revision': songId, 'status': 'no_catalog'});
      }
      if (o.path == '$_taste/match') {
        return jsonReply(status(revision: nextId, saved: true, linked: 1));
      }
      if (o.path == _taste) {
        return jsonReply(o.method == 'GET'
            ? status(revision: songId, saved: true, canMatch: true)
            : status(revision: lastId));
      }
      return null;
    });
    await mount(tester, f, width: 960);
    try {
      await tap(tester, find.text('Manage preferences'));
      await tap(tester, find.text('Replace YouTube Music'));
      await tap(tester, find.text('Replace YouTube Music'));
      expect(find.textContaining('one export'), findsWidgets);
      expect(find.textContaining('private path'), findsNothing);
      await tap(tester, find.text('Replace YouTube Music'));
      await tester.enterText(find.byType(TextField), 'moon');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Review YouTube Music songs'), findsNothing);
      await tap(tester, find.text('Replace YouTube Music'));
      await tap(tester, find.text('Cancel'));
      await tap(tester, find.text('Review artist matching'));
      expect(find.textContaining('Rain'), findsWidgets);
      await capture(tester, 'mac-consent');
      final writes = f.wire.requests.where((o) => o.method == 'POST');
      expect(writes, isEmpty);
      await tap(tester, find.text('Match artists'));
      expect(writes.single.data, {'revision': songId, 'enabled': true});
      await tap(tester, find.text('Remove YouTube Music'));
      await tap(tester, find.text('Cancel'));
      expect(writes, hasLength(1));
      await tap(tester, find.text('Remove YouTube Music'));
      await tap(tester, find.text('Confirm removal'));
      expect(writes.last.data,
          {'revision': nextId, 'source': 'youtube', 'remove': true});
      expect(find.text('Import YouTube Music'), findsOneWidget);
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets(
      'session retirement cancels the exact open picker and discards late results',
      (tester) async {
    final file = Completer<Object?>();
    final calls = <MethodCall>[];
    _picker((call) async {
      calls.add(call);
      if (call.method == 'choose') return file.future;
      return null;
    });
    final f = CatalogPlaybackFixture(
        override: (o) => switch (o.path) {
              _picks => jsonReply(_none),
              _taste => jsonReply(status()),
              _ => null,
            });
    await mount(tester, f);
    try {
      await tap(tester, find.text('Import preferences'));
      await tester.tap(find.text('Import YouTube Music'));
      await tester.pump();
      await f.wire.storage
          .saveTokens(accessToken: 'new', refreshToken: 'fixture');
      await tester.pump();
      file.complete(_draft);
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), ['choose', 'cancel']);
      expect(calls.first.arguments, calls.last.arguments);
      expect(find.text('Rain'), findsNothing);
      expect(f.wire.requests.every((o) => o.method == 'GET'), isTrue);
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets(
      'a change from Android stops a pending replacement until the latest profile is read',
      (tester) async {
    var attempted = false;
    _picker((_) async => _draft);
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == _picks) return jsonReply(_none);
      if (o.path != _taste) return null;
      if (o.method == 'POST') {
        attempted = true;
        return jsonReply({'code': 'TASTE_CHANGED'}, 409);
      }
      return jsonReply(
          attempted ? status(revision: nextId, saved: true) : status());
    });
    await mount(tester, f);
    try {
      await tap(tester, find.text('Import preferences'));
      await tap(tester, find.text('Import Spotify'));
      await tap(tester, find.text('Save preferences for 2 songs'));
      expect(find.textContaining('changed on another device'), findsOneWidget);
      expect(find.text('Skyline'), findsNothing);
      await tap(tester, find.text('Check status'));
      expect(find.text('Replace YouTube Music'), findsOneWidget);
      expect(
          f.wire.requests
              .where((o) => o.method == 'POST')
              .single
              .data['revision'],
          'none');
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets('local index shelves show the UTC date and only search on tap',
      (tester) async {
    final f = CatalogPlaybackFixture(
        override: (o) => switch (o.path) {
              '/catalog/releases' => oldCatalogRoute(),
              _picks => jsonReply({
                  'revision': songId,
                  'source': 'index',
                  'indexAsOf': '2026-12-28T00:01:02.123456789Z',
                  'status': 'ready',
                  'songs': [song(source: null)],
                  'releases': [
                    {
                      ...song(id: nextId, source: null, title: 'Lanterns'),
                      'releaseDate': '2026-12-26'
                    }
                  ]
                }),
              '/discovery/search' => jsonReply({'results': []}),
              _ => null,
            });
    await mount(tester, f, width: 960);
    try {
      expect(find.text('Local index · Dec 28, 2026'), findsOneWidget);
      expect(find.textContaining('MusicBrainz'), findsNothing);
      expect(find.text('For you'), findsOneWidget);
      expect(find.text('Release radar'), findsOneWidget);
      expect(find.text('Find sources'), findsNWidgets(2));
      expect(find.byTooltip('Keep in Library'), findsNothing);
      expect(find.byTooltip('Start discovery radio'), findsNothing);
      expect(
          f.wire.requests.map((o) => o.path),
          // The last one is what this account is adding itself.
          unorderedEquals(['/catalog/releases', _picks, '/downloads']));
      await tap(tester, find.text('Find sources').last);
      final search =
          f.wire.requests.where((o) => o.path == '/discovery/search');
      expect(search.single.queryParameters['q'], 'Circuit Lanterns · Live');
      expect(f.loads, isEmpty);
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets(
      'catalog-free picks search only the selected recording and only on request',
      (tester) async {
    final f = CatalogPlaybackFixture(
        override: (o) => switch (o.path) {
              '/catalog/releases' => oldCatalogRoute(),
              _picks => jsonReply({
                  'revision': songId,
                  'source': 'musicbrainz',
                  'status': 'ready',
                  'songs': [song(source: null)],
                  'releases': []
                }),
              '/discovery/search' => jsonReply({'results': []}),
              _ => null,
            });
    await mount(tester, f, width: 960);
    try {
      final sources =
          f.wire.requests.where((o) => o.path == '/discovery/search');
      expect(f.wire.requests.where((o) => o.path == _picks), hasLength(1));
      expect(sources, isEmpty);
      expect(find.byTooltip('Keep in Library'), findsNothing);
      expect(find.byTooltip('Start discovery radio'), findsNothing);
      await capture(tester, 'mac-online');
      await tap(tester, find.text('Find sources'));
      expect(sources.single.queryParameters['q'], 'Circuit Signal · Live');
      expect(find.text('Back to catalog'), findsNothing);
      expect(f.wire.podcastRequests, isEmpty);
      await tap(tester, find.byTooltip('Clear search'));
      expect(find.text('Find sources'), findsOneWidget);
      expect(sources, hasLength(1));
      expect(f.loads, isEmpty);
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets('a new private playlist saves exactly the chosen catalog copy',
      (tester) async {
    var saved = false;
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == '/playlists/14') {
        return jsonReply(playlistDetail(tracks: [if (saved) 16]));
      }
      if (o.path == '/radio/recommendations') {
        return radioPage([if (!saved) song()]);
      }
      if (o.path == '/catalog/recordings/$songId/save') {
        saved = true;
        return jsonReply({
          'mbid': songId,
          'saved': true,
          'added': true,
          'playlistId': 14,
          'trackId': 16
        });
      }
      if (o.path == '/library') return libraryTrack(16);
      return null;
    });
    await mount(tester, f, playlist: true);
    try {
      await tap(tester, find.text('Recommended songs'));
      expect(saved, isFalse);
      expect(find.text('No tracks yet'), findsNothing);
      await tap(tester, find.byTooltip('Save and add'));
      expect(f.wire.requests.where((o) => o.path.endsWith('/save')).single.data,
          {'sourceId': copyId, 'playlistId': 14});
      expect(find.text('Track 16'), findsOneWidget);
      expect(find.text('Song radio'), findsOneWidget);
      expect(find.byTooltip('Save and add'), findsNothing);
      expect(f.loads, isEmpty);
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  for (final confirmed in [true, false]) {
    testWidgets(
        'Mix refreshes against the authoritative membership after Add: $confirmed',
        (tester) async {
      final tracks = [16];
      final f = CatalogPlaybackFixture(override: (o) {
        if (o.path == '/playlists/14') {
          return jsonReply(playlistDetail(tracks: tracks));
        }
        if (o.path == '/radio/recommendations') {
          return jsonReply({
            'algorithmVersion': 'context-radio-v3',
            'recommendations': [
              if (tracks.length == 1)
                {
                  'reason': 'close_tempo',
                  if (o.data['mode'] == 'mix') 'bpm': 125,
                  'track': {
                    'id': 17,
                    'title': 'Ridge',
                    'artist': 'Circuit',
                    'durationMs': 45000
                  }
                }
            ]
          });
        }
        if (o.path == '/playlists/14/private-tracks') {
          tracks.addAll((o.data['trackIds'] as List).cast<int>());
          if (!confirmed) tracks.add(18);
          return jsonReply({
            'added': [17],
            'skipped': []
          });
        }
        return null;
      });
      await mount(tester, f, playlist: true);
      try {
        await tap(tester, find.text('Song radio'));
        await tap(tester, find.text('Mix compatibility'));
        final mixes = f.wire.requests.where((o) =>
            o.path == '/radio/recommendations' && o.data['mode'] == 'mix');
        expect(mixes.single.data['playlistId'], 14);
        expect(tracks, [16]);
        if (confirmed) await capture(tester, 'mac-mix');
        await tap(tester, find.text('Add to playlist'));
        expect(tracks, [16, 17, if (!confirmed) 18]);
        expect(mixes, hasLength(2));
        if (confirmed) {
          expect(mixes.last.data['playlistId'], 14);
          expect(find.text('Track 17'), findsOneWidget);
        }
        expect(f.loads, isEmpty);
      } finally {
        await finish(tester, f);
      }
    }, variant: _mac);
  }

  testWidgets('a dismissed song stays out of the shared page until Reset',
      (tester) async {
    var firstPage = true;
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == '/playlists/14') {
        return jsonReply(playlistDetail(tracks: []));
      }
      if (o.path == '/radio/recommendations') {
        if (!firstPage) {
          return o.data['excludeMbids'] != null
              ? radioPage([])
              : _starterPage('Signal');
        }
        firstPage = false;
        return radioPage([song()]);
      }
      return null;
    });
    await mount(tester, f, playlist: true);
    try {
      await tap(tester, find.text('Recommended songs'));
      expect(find.text('Signal · Live'), findsOneWidget);
      await tap(tester, find.byTooltip('Dismiss suggestion'));
      await tap(tester, find.text('Refresh suggestions'));
      expect(find.textContaining('Signal'), findsNothing);
      expect(find.text('No more suggestions'), findsOneWidget);
      expect(f.wire.requests.last.data['excludeMbids'], [songId]);

      await tap(tester, find.text('Reset'));
      expect(find.text('Song similarity'), findsOneWidget);
      expect(find.text('Signal'), findsOneWidget);
      expect(f.wire.requests.where((o) => o.path == '/me/discovery/starters'),
          isEmpty);
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets(
      'an empty private playlist can start with an owned suggestion without a catalog',
      (tester) async {
    final tracks = <int>[];
    final f = CatalogPlaybackFixture(override: (o) {
      if (o.path == '/playlists/14') {
        return jsonReply(playlistDetail(tracks: tracks));
      }
      if (o.path == '/radio/recommendations') {
        return tracks.isEmpty ? _starterPage('Rain') : radioPage([]);
      }
      if (o.path == '/playlists/14/private-tracks') {
        tracks.addAll((o.data['trackIds'] as List).cast<int>());
        return jsonReply({
          'added': [7],
          'skipped': []
        });
      }
      return null;
    });
    await mount(tester, f, playlist: true);
    try {
      await tap(tester, find.text('Recommended songs'));
      expect(find.text('Song similarity'), findsOneWidget);
      expect(find.text('Discovery radio'), findsNothing);
      await capture(tester, 'mac-starters');
      await tap(tester, find.text('Add to playlist'));
      expect(tracks, [7]);
      expect(find.text('Song radio'), findsOneWidget);
      expect(find.text('Recommended songs'), findsOneWidget);
      expect(find.text('From your Library'), findsNothing);
      expect(f.loads, isEmpty);
    } finally {
      await finish(tester, f);
    }
  }, variant: _mac);

  for (final starter in [true, false]) {
    testWidgets(
        '${starter ? 'Starter' : 'Song radio'} Add stops when another device publishes the playlist',
        (tester) async {
      final tracks = [if (!starter) 16];
      var published = false;
      const song = {
        'id': 17,
        'title': 'Ridge',
        'artist': 'Circuit',
        'durationMs': 45000
      };
      final f = CatalogPlaybackFixture(override: (o) {
        if (o.path == '/playlists/14') {
          return jsonReply(playlistDetail(tracks: tracks, public: published));
        }
        if (o.path == '/radio/recommendations') {
          return jsonReply({
            'algorithmVersion': 'context-radio-v3',
            'recommendations': [
              {
                'reason': 'close_tempo',
                if (o.data['mode'] == 'mix') 'bpm': 125,
                'track': song
              }
            ]
          });
        }
        if (o.path == '/playlists/14/private-tracks' && published) {
          return jsonReply({'code': 'FORBIDDEN'}, 403);
        }
        if (o.path == '/playlists/14/tracks' ||
            o.path == '/playlists/14/private-tracks') {
          final added = (o.data['trackIds'] as List).cast<int>();
          tracks.addAll(added);
          return jsonReply({'added': added, 'skipped': []});
        }
        return null;
      });
      await mount(tester, f, playlist: true);
      try {
        await tap(
            tester, find.text(starter ? 'Recommended songs' : 'Song radio'));
        expect(find.text('Ridge'), findsOneWidget);
        final before = f.wire.requests.length;
        published = true;
        await tap(tester, find.text('Add to playlist'));
        expect(tracks, [if (!starter) 16]);
        final write = f.wire.requests.skip(before).single;
        expect(write.method, 'POST');
        expect(write.path, '/playlists/14/private-tracks');
        expect(write.data, {
          'trackIds': [17]
        });
        expect(find.text('Could not add to this playlist. Try again.'),
            findsOneWidget);
        expect(find.textContaining('Added to'), findsNothing);
        expect(find.text('Track 17'), findsNothing);
        expect(find.text('Ridge'), findsOneWidget);
      } finally {
        await finish(tester, f);
      }
    }, variant: _mac);
  }
}

ResponseBody _starterPage(String title) => jsonReply({
      'algorithmVersion': 'context-radio-v3',
      'recommendations': [
        {
          'reason': 'your_taste',
          'track': {
            'id': 7,
            'title': title,
            'artist': 'Circuit',
            'durationMs': 60000
          }
        }
      ]
    });
