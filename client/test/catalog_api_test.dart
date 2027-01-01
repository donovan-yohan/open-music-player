import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/core/api/radio_recommendations.dart';
import 'package:open_music_player/core/api/recommendation_page.dart';
import 'package:open_music_player/shared/models/playlist.dart';

import 'support/catalog_fixture.dart';

void main() {
  test('only a typed unpublished station can suppress catalog playback',
      () async {
    final wire = CatalogWire((o) {
      expect(o.path, '/radio/recommendations');
      return jsonReply({'code': 'CATALOG_NOT_PUBLISHED'}, 404);
    });
    final api = CatalogApi(wire.api);
    await expectLater(
        api.radio(tracks: [7], current: () => true),
        throwsA(isA<ApiException>().having(
            (e) => e.errorCode, 'specific absence', 'CATALOG_NOT_PUBLISHED')));
    final page = RecommendationPage.song(api, 7)
      ..restrict(RadioSources.catalog);
    await page.read();
    expect(page.rows, isEmpty);
    expect(page.failed, isFalse);
    page.restrict(RadioSources.library);
    await page.read();
    expect(page.failed, isTrue);
    expect(wire.requests, hasLength(3));
  });

  test('router, proxy and oversize 404s keep radio retryable', () async {
    for (final reply in [
      oldCatalogRoute(),
      jsonReply({'code': 'NOT_FOUND'}, 404),
      jsonReply({'code': 'CATALOG_NOT_PUBLISHED', 'extra': 'x' * 512}, 404),
    ]) {
      final wire = CatalogWire((o) => reply);
      final page = RecommendationPage.song(CatalogApi(wire.api), 7)
        ..restrict(RadioSources.catalog);
      await page.read();
      expect(page.failed, isTrue);
      expect(page.rows, isNull);
      expect(wire.requests, hasLength(1));
    }
  });

  test('a held search and station cannot replace confirmed Library actions',
      () async {
    final start = Completer<void>();
    final release = Completer<void>();
    var pending = 0;
    final wire = CatalogWire((o) async {
      if (o.queryParameters['q'] == 'first') {
        return page([song(), song(id: nextId, source: nextCopy)]);
      }
      if (o.path.endsWith('/save')) {
        final other = o.data['sourceId'] == nextCopy;
        return jsonReply({
          'trackId': other ? 17 : 16,
          'mbid': other ? nextId : songId,
          'saved': true,
          'added': false
        });
      }
      if (o.path == '/library') {
        final other = o.queryParameters['track_id'] == '17';
        return libraryTrack(other ? 17 : 16, mbid: other ? nextId : songId);
      }
      if (++pending == 2) start.complete();
      await release.future;
      return (o.path == '/radio/recommendations' ? radioPage : page)([
        song(title: 'Panel'),
        song(id: nextId, source: nextCopy, title: 'Next'),
        song(id: lastId, source: lastCopy, title: 'Unchanged')
      ]);
    });
    final api = CatalogApi(wire.api);
    final edits = (await api.browse(query: 'first')).results;
    final browse = api.browse(query: 'album');
    final radio = api.radio(tracks: [7], current: () => true);
    await start.future;
    for (final entry in edits) {
      await api.save(entry, current: () => true);
    }
    release.complete();
    final rows = (await browse).results;
    expect(rows.map((r) => r.title), ['Panel', 'Next', 'Unchanged']);
    expect(rows.map((r) => r.trackId), [16, 17, null]);
    expect(rows.map((r) => r.canSave), [false, false, true]);
    expect((await radio).map((r) => r.mbid), [lastId]);
    expect((await api.browse(query: 'fresh')).results.first.trackId, isNull);
  });

  test('hidden copy, recording and upload evidence must be consistent',
      () async {
    const hidden = {
      'sourceId': nextCopy,
      'rejectionId': lastId,
      'label': 'Catalog copy'
    };
    final body = <String, dynamic>{
      'recording': song(),
      'sources': [authorized(copyId)],
      'partial': false,
      'hiddenSources': [hidden],
    };
    final wire = CatalogWire(
        (o) => o.path.endsWith('/search') ? page([song()]) : jsonReply(body));
    final api = CatalogApi(wire.api);
    final entry = (await api.browse(query: 'signal')).results.single;
    expect((await api.sources(entry)).sources.single.id, copyId);
    for (final invalid in [
      [
        {...hidden, 'sourceId': copyId}
      ],
      [hidden, hidden],
      [
        {...hidden, 'rejectionId': 'unknown'}
      ],
      [
        {...hidden, 'label': 'a' * 193}
      ],
      [
        {...hidden, 'label': ' '}
      ],
      [
        {...hidden, 'label': 'b\u0085c'}
      ],
    ]) {
      body['hiddenSources'] = invalid;
      await expectLater(api.sources(entry), throwsFormatException);
    }
    body['hiddenSources'] = [hidden];
    body['sources'] = [
      {...authorized(copyId), 'uploadTitle': 'Other song'}
    ];
    await expectLater(api.sources(entry), throwsFormatException);
  });

  test(
      'lost Undo reply clears only a confirmed hide and never revives old audio',
      () async {
    var hidden = false, allowed = true;
    var generation = lastId;
    var conflicts = true;
    final wire = CatalogWire((o) {
      if (o.path.endsWith('/search')) return page([song()]);
      if (o.path.endsWith('/stream')) return fullSong();
      if (o.path.endsWith('/reject')) {
        hidden = true;
        return jsonReply({}, 503);
      }
      if (o.path.endsWith('/restore')) {
        if (conflicts) {
          generation = nextId;
        } else {
          hidden = false;
        }
        return jsonReply({}, 503);
      }
      expect(o.path, '/catalog/recordings/$songId/sources');
      expect(o.queryParameters, isEmpty);
      return jsonReply({
        'recording': song(source: !hidden && allowed ? copyId : null),
        'sources': [if (!hidden && allowed) authorized(copyId)],
        'partial': false,
        'hiddenSources': [
          if (hidden)
            {
              'sourceId': copyId,
              'rejectionId': generation,
              'label': 'Catalog copy'
            }
        ],
      });
    });
    final api = CatalogApi(wire.api);
    final songRow = (await api.browse(query: 'signal')).results.single;
    final held = await api.stream(songRow, current: () => true);
    addTearDown(held.release);
    expect(held.available, isTrue);
    final source = (await api.sources(songRow)).sources.single;
    final after = await api.reject(source, current: () => true);
    expect(held.available, isFalse);
    final original = after.hidden!.single;
    await expectLater(
        api.restore(original, current: () => false), throwsStateError);
    await expectLater(
        api.restore(original, current: () => true), throwsFormatException);
    expect(api.allows(songRow), isFalse);
    final next = (await api.sources(songRow)).hidden!.single;
    expect(next.rejectionId, nextId);
    conflicts = false;
    final fresh = await api.restore(next, current: () => true);
    expect(fresh.sources.single.selection?.sourceId, copyId);
    expect(api.allows(fresh.recording), isTrue);
    expect(held.available, isFalse);
    final again = await api.reject(fresh.sources.single, current: () => true);
    allowed = false;
    final withdrawn =
        await api.restore(again.hidden!.single, current: () => true);
    expect(withdrawn.recording.playable, isFalse);
    expect(withdrawn.sources, isEmpty);
    expect(held.available, isFalse);
    final posts = wire.requests.where((o) => o.method == 'POST');
    expect(posts.map((o) => o.path.split('/').last),
        ['reject', 'restore', 'restore', 'reject', 'restore']);
    expect(
        wire.requests.where((o) => o.path.endsWith('/stream')), hasLength(1));
    await wire.storage
        .saveTokens(accessToken: 'catalog-fixture', refreshToken: 'same');
    await expectLater(
        CatalogApi(wire.api).restore(original, current: () => true),
        throwsStateError);
    expect(posts, hasLength(5));
  });

  test('a stale Undo cannot clear a later decision or substitute its receipt',
      () async {
    var status = 409;
    final wire = CatalogWire((o) {
      if (o.path.endsWith('/search')) return page([song(source: null)]);
      if (o.path.endsWith('/restore')) {
        return jsonReply({
          'mbid': songId,
          'sourceId': copyId,
          'rejectionId': nextId,
          'rejected': false
        }, status);
      }
      return jsonReply({
        'recording': song(source: null),
        'sources': [],
        'partial': false,
        'hiddenSources': [
          {'sourceId': copyId, 'rejectionId': lastId, 'label': 'One copy'}
        ],
      });
    });
    final api = CatalogApi(wire.api);
    final row = (await api.browse(query: 'signal')).results.single;
    final hidden = (await api.sources(row)).hidden!.single;
    await expectLater(
        api.restore(hidden, current: () => true), throwsA(anything));
    expect(api.changes.value, isNull);
    status = 200;
    await expectLater(
        api.restore(hidden, current: () => true), throwsFormatException);
    expect(api.changes.value, isNull);
    expect(wire.requests.map((o) => o.method), ['GET', 'GET', 'POST', 'POST']);
    expect(api.writing(songId), isFalse);
  });

  test('only supported external song pages survive source parsing', () async {
    var url = '';
    var provider = 'youtube';
    final wire = CatalogWire((o) => o.path == '/catalog/search'
        ? page([song()])
        : copies(song(), [
            authorized(copyId),
            {
              'sourceId': nextCopy,
              'provider': provider,
              'match': 'linked',
              'url': url,
              'canSave': false,
            }
          ]));
    final api = CatalogApi(wire.api);
    final entry = (await api.browse(query: 'signal')).results.single;
    for (final valid in [
      'https://music.youtube.com/watch?v=abcdefghijk',
      'https://www.youtube.com/watch?v=abcdefghijk',
      'https://soundcloud.com/artist/title'
    ]) {
      url = valid;
      provider = valid.contains('youtube') ? 'youtube' : 'soundcloud';
      final rows = (await api.sources(entry)).sources;
      expect(rows.first.selection?.sourceId, copyId);
      expect(rows.last.url.toString(), valid);
      expect(rows.last.selection, isNull);
    }
    for (final invalid in [
      'https://music.youtube.com/watch?v=abcdefghijk&list=wrong',
      'https://music.youtube.com.example/watch?v=abcdefghijk',
      'https://api.soundcloud.com/tracks/42',
      'https://soundcloud.com/artist/likes',
      'https://soundcloud.com/discover/title',
      'https://soundcloud.com/a/b'
    ]) {
      url = invalid;
      provider = invalid.contains('youtube') ? 'youtube' : 'soundcloud';
      await expectLater(api.sources(entry), throwsFormatException);
    }
  });

  test(
      'typed ranking and exact artist scope survive the unified authenticated wire',
      () async {
    final wire = CatalogWire((o) => o.queryParameters['kind'] == 'artist'
        ? page([artist])
        : page([song()]));
    final api = CatalogApi(wire.api);
    final result = await api.browse(query: 'Círcuit', kind: CatalogKind.artist);
    expect(result.sequence, 42);
    final songs = await api.browse(
        within: result.results.single, kind: CatalogKind.song, offset: 20);
    expect(songs.results.single.displayTitle, 'Signal · Live');
    expect(wire.requests.last.queryParameters,
        {'artistMbid': artistId, 'kind': 'song', 'limit': 20, 'offset': 20});
    for (final request in wire.requests) {
      expect(request.followRedirects, isFalse);
      expect(request.headers['Authorization'], 'Bearer catalog-fixture');
      expect(request.uri.path, '/api/v1/catalog/search');
    }
  });
  test(
      'reject invalid IDs, kind, source capability and missing results, not empty',
      () async {
    for (final entry in [
      {...song(), 'mbid': '$songId/..'},
      {...song(), 'sourceId': '00000000-0000-0000-0000-000000000000'},
      {...song(), 'trackId': 1.5},
      {...song(), 'sourceId': null},
      {...artist, 'trackId': 7},
      {...song(source: null), 'canSave': true}
    ]) {
      final wire = CatalogWire((_) => page([entry]));
      await expectLater(
          CatalogApi(wire.api).browse(query: 'circuit'), throwsA(anything));
    }
  });
  test(
      'stale same account lifetime cannot publish or dispatch captured actions',
      () async {
    final entered = Completer<void>(), release = Completer<void>();
    final wire = CatalogWire((_) async {
      entered.complete();
      await release.future;
      return page([song()]);
    });
    final api = CatalogApi(wire.api);
    final pending = expectLater(api.browse(query: 'old'), throwsA(anything));
    await entered.future;
    await wire.storage
        .saveTokens(accessToken: 'catalog-fixture', refreshToken: 'same');
    release.complete();
    await pending;
    expect(api.isCurrent, isFalse);
    await expectLater(api.browse(query: 'stale'), throwsStateError);
    expect(wire.requests, hasLength(1));
  });
  testWidgets('cold radio headers can follow a full preparation window',
      (tester) async {
    final audioReply = Completer<ResponseBody>();
    final saveReply = Completer<ResponseBody>();
    final wire = CatalogWire((o) async => switch (o.path) {
          '/catalog/search' => page([song()]),
          '/catalog/recordings/$songId/stream' => await audioReply.future,
          '/catalog/recordings/$songId/save' => await saveReply.future,
          '/library' => libraryTrack(16, liked: true),
          _ => jsonReply({}, 404)
        });
    final api = CatalogApi(wire.api);
    final browsing = api.browse(query: 'signal');
    await settleCatalog(tester);
    final entry = (await browsing).results.single;
    expect(wire.requests.last.receiveTimeout, const Duration(seconds: 10));
    Future<void> waitForHeaders(String route) async {
      await settleCatalog(tester);
      final request = wire.requests.last;
      expect(request.path, '/catalog/recordings/$songId/$route');
      await tester.pump(const Duration(seconds: 46));
      expect(request.cancelToken?.isCancelled, isFalse);
      expect(request.receiveTimeout, greaterThan(const Duration(seconds: 65)));
    }

    final stream = api.stream(entry, current: () => true);
    await waitForHeaders('stream');
    audioReply.complete(fullSong());
    await settleCatalog(tester);
    final audio = await stream;
    expect(audio.available, isTrue);
    audio.release();
    final saving = api.save(entry, like: true, current: () => true);
    await waitForHeaders('save');
    saveReply.complete(jsonReply({
      'mbid': songId,
      'trackId': 16,
      'saved': true,
      'added': false,
      'liked': true,
    }));
    await settleCatalog(tester);
    expect((await saving).trackId, 16);
    expect(wire.requests.where((r) => r.method == 'POST'), hasLength(1));
  });

  test(
      'only the indicated full stereo copy can be consumed; release revokes all ranges',
      () async {
    final wire = CatalogWire(
        (o) => o.path.endsWith('/stream') ? fullSong() : page([song()]));
    final api = CatalogApi(wire.api);
    final entry = (await api.browse(query: 'signal')).results.single;
    final audio = await api.stream(entry, current: () => true);
    expect(audio.duration, const Duration(milliseconds: 2400));
    expect(await audio.range(94, 101).single, [0, 0, 255, 251, 20, 0, 0]);
    expect(wire.requests.last.queryParameters, {'sourceId': copyId});
    expect(wire.requests.last.path, '/catalog/recordings/$songId/stream');
    audio.release();
    expect(audio.length, 0);
    await expectLater(audio.range(0, 1).single, throwsStateError);
  });
  for (final fault in [
    'excerpt',
    'wrong song',
    'wrong copy',
    'oversized',
    'short',
    'extra bytes',
    'not mp3',
    'invalid rate',
    'mono',
    'frame count',
    'too long',
    'not private',
    'redirect',
    'partial'
  ]) {
    test('full-song refusal: $fault', () async {
      final wire = CatalogWire((o) {
        if (!o.path.endsWith('/stream')) return page([song()]);
        final h = fullHeaders();
        final bytes = silence();
        switch (fault) {
          case 'excerpt':
            h['x-soundq-preview-length'] = ['excerpt'];
          case 'wrong song':
            h['x-soundq-recording-id'] = [nextId];
          case 'wrong copy':
            h['x-soundq-source-id'] = [nextCopy];
          case 'oversized':
            h['content-length'] = ['10000001'];
          case 'short':
            return ResponseBody.fromBytes(
                bytes.sublist(0, bytes.length - 1), 200,
                headers: h);
          case 'extra bytes':
            h['content-length'] = ['2'];
          case 'not mp3':
            bytes[0] = 0;
          case 'invalid rate':
            h['x-soundq-preview-sample-rate'] = ['44100'];
          case 'mono':
            bytes[99] = 192;
          case 'frame count':
            h['x-soundq-preview-frames'] = ['115199'];
          case 'too long':
            h['x-soundq-preview-frames'] = ['28800001'];
          case 'not private':
            h.remove('cache-control');
          case 'redirect':
            return ResponseBody.fromBytes(bytes, 200,
                headers: h, isRedirect: true);
          case 'partial':
            return ResponseBody.fromBytes(bytes, 206, headers: h);
        }
        return ResponseBody.fromBytes(bytes, 200, headers: h);
      });
      final api = CatalogApi(wire.api);
      final entry = (await api.browse(query: 'signal')).results.single;
      await expectLater(
          api.stream(entry, current: () => true), throwsFormatException);
      expect(wire.requests, hasLength(2));
    });
  }
  for (final scenario in [
    'missing',
    'false',
    'unliked',
    'lost',
    'lost-unliked'
  ]) {
    test('Like needs a confirmed favorite without replay: $scenario', () async {
      final wire = CatalogWire((o) => switch (o.path) {
            '/catalog/search' => page([song()]),
            '/catalog/recordings/$songId/save' => scenario.startsWith('lost')
                ? jsonReply({}, 502)
                : jsonReply({
                    'mbid': songId,
                    'trackId': 16,
                    'saved': true,
                    'added': false,
                    if (scenario != 'missing') 'liked': scenario != 'false',
                  }),
            '/catalog/recordings/$songId/sources' =>
              copies(song(trackId: 16, source: null), []),
            '/library' =>
              libraryTrack(16, liked: !scenario.endsWith('unliked')),
            _ => jsonReply({}, 404)
          });
      final api = CatalogApi(wire.api);
      final entry = (await api.browse(query: 'signal')).results.single;
      final target = api.privatePlaylist(
          Playlist.fromJson(playlistDetail()), api.scope, () => true)!;
      await expectLater(
          api.save(entry, target: target, like: true, current: () => true),
          throwsStateError);
      final result = api.save(entry, like: true, current: () => true);
      if (scenario == 'lost') {
        expect((await result).trackId, 16);
        expect(api.changes.value?.entry.trackId, 16);
      } else {
        await expectLater(result, throwsFormatException);
        expect(api.changes.value, isNull);
      }
      expect(wire.requests.where((r) => r.method == 'POST').single.data,
          {'sourceId': copyId, 'like': true});
    });
  }
  test(
      'lost save receipt reconciles exact Library and private playlist, never replays',
      () async {
    final wire = CatalogWire((o) => switch (o.path) {
          '/catalog/search' => page([song()]),
          '/catalog/recordings/$songId/save' => jsonReply({}, 502),
          '/catalog/recordings/$songId/sources' =>
            copies(song(trackId: 16, source: null), []),
          '/library' => libraryTrack(16),
          '/playlists/14' => jsonReply(playlistDetail(tracks: [7, 8, 16])),
          _ => jsonReply({}, 404)
        });
    final api = CatalogApi(wire.api);
    final entry = (await api.browse(query: 'signal')).results.single;
    final target = api.privatePlaylist(
        Playlist.fromJson(playlistDetail()), api.scope, () => true)!;
    final result = await api.save(entry, target: target, current: () => true);
    expect(result.trackId, 16);
    expect(result.saved, isFalse);
    expect(result.added, isFalse);
    expect(result.playlist!.tracks!.last.id, 16);
    expect(wire.requests.where((r) => r.method == 'POST').single.data,
        {'sourceId': copyId, 'playlistId': 14});
    expect(wire.requests[3].queryParameters['track_id'], '16');
  });
  test('reject cross-account, public, malformed or unowned playlist detail',
      () async {
    final wire = CatalogWire((o) => page([]));
    final api = CatalogApi(wire.api);
    for (final data in [
      playlistDetail(public: true),
      playlistDetail(owner: false),
      playlistDetail()..remove('isPublic'),
      playlistDetail()..remove('canManage'),
      {...playlistDetail(), 'id': 14.5}
    ]) {
      expect(
          api.privatePlaylist(Playlist.fromJson(data), api.scope, () => true),
          isNull);
    }
    final p = Playlist.fromJson(playlistDetail());
    expect(
        api.privatePlaylist(p,
            CatalogWire((_) => page([])).api.captureAuthSession(), () => true),
        isNull);
    final target = api.privatePlaylist(p, api.scope, () => true)!;
    wire.storage.beginAuthIntent();
    expect(target.isCurrent, isFalse);
    await expectLater(api.tasteStarters(target), throwsStateError);
    expect(wire.requests, isEmpty);
  });
  test(
      'revoked URLs, metadata-only rows and unverified Library duplicates cannot become media',
      () async {
    final wire = CatalogWire((o) => switch (o.path) {
          '/catalog/search' => page([
              song(source: null),
              song(id: nextId, trackId: 17, source: null)
            ]),
          '/library' => libraryTrack(17, mbid: nextId, verified: false),
          _ => copies(song(), [
              {
                'sourceId': copyId,
                'provider': 'youtube',
                'match': 'linked',
                'url': 'https://***@attacker.invalid/watch?v=12345678901',
                'canSave': false
              }
            ])
        });
    final api = CatalogApi(wire.api);
    final entries = (await api.browse(query: 'signal')).results;
    await expectLater(api.sources(entries.first), throwsFormatException);
    await expectLater(
        api.stream(entries.first, current: () => true), throwsStateError);
    await expectLater(
        api.save(entries.first, current: () => true), throwsStateError);
    await expectLater(api.ownedTrack(entries.last, current: () => true),
        throwsFormatException);
    expect(wire.requests.map((r) => r.method), ['GET', 'GET', 'GET']);
  });
  test(
      'a ready credential store without an account never sends a catalog query',
      () async {
    final wire = CatalogWire((_) => page([]));
    await wire.storage.saveTokens(accessToken: '', refreshToken: '');
    await expectLater(
        CatalogApi(wire.api).browse(query: 'private'), throwsA(anything));
    expect(wire.requests, isEmpty);
  });
  test(
      'another target receipt cannot grant a saved state even if there was a prior membership',
      () async {
    final wire = CatalogWire((o) => switch (o.path) {
          '/catalog/search' => page([song()]),
          '/catalog/recordings/$songId/save' => jsonReply(
              {'mbid': nextId, 'trackId': 16, 'saved': true, 'added': false}),
          '/catalog/recordings/$songId/sources' =>
            copies(song(trackId: 16, source: null), []),
          '/library' => libraryTrack(16),
          _ => jsonReply({}, 404)
        });
    final api = CatalogApi(wire.api);
    final entry = (await api.browse(query: 'signal')).results.single;
    await expectLater(
        api.save(entry, current: () => true), throwsFormatException);
    expect(api.changes.value, isNull);
    expect(wire.requests.where((r) => r.method == 'POST'), hasLength(1));
  });
  test(
      'private add cannot accept a changed, unowned or missing playlist target',
      () async {
    for (final detail in [
      playlistDetail(tracks: [16], id: 17),
      playlistDetail(tracks: [16], owner: false),
      playlistDetail(tracks: [16], public: true),
      playlistDetail()
    ]) {
      final wire = CatalogWire((o) => switch (o.path) {
            '/catalog/search' => page([song()]),
            '/catalog/recordings/$songId/save' => jsonReply({
                'mbid': songId,
                'playlistId': 14,
                'trackId': 16,
                'saved': true,
                'added': true
              }),
            '/library' => libraryTrack(16),
            '/playlists/14' => jsonReply(detail),
            _ => jsonReply({}, 404)
          });
      final api = CatalogApi(wire.api);
      final entry = (await api.browse(query: 'signal')).results.single;
      final target = api.privatePlaylist(
          Playlist.fromJson(playlistDetail()), api.scope, () => true)!;
      await expectLater(api.save(entry, target: target, current: () => true),
          throwsFormatException);
      expect(api.changes.value, isNull);
      expect(wire.requests.where((r) => r.method == 'POST'), hasLength(1));
    }
  });
}
