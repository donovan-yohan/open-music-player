import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/shared/models/playlist.dart';

import 'support/catalog_fixture.dart';

const sample = {'artist': 'Circuit', 'title': 'Rain', 'weight': 72};
const coast = {'artist': 'Paper Moons', 'title': 'Skyline', 'weight': 36};
Map<String, Object> selection(List<Map<String, Object>> samples) => {
      'songCount': samples.length,
      'artistCount': samples.length,
      'samples': samples,
    };

Map<String, Object> status(
        {String revision = 'none',
        bool saved = false,
        bool spotify = false,
        bool canMatch = false,
        int linked = 0}) =>
    {
      'revision': revision,
      ...selection([if (saved) sample, if (spotify) coast]),
      'onlineArtistCount': linked,
      'canMatch': canMatch,
      'imports': {
        'youtube': selection([if (saved) sample]),
        'spotify': selection([if (spotify) coast]),
      },
    };

void main() {
  test('only reviewed titles, artists and weights cross the account boundary',
      () async {
    final wire = CatalogWire((o) {
      if (o.method == 'GET') return jsonReply(status());
      if (o.path.endsWith('/match')) {
        return jsonReply(status(revision: nextId, saved: true, linked: 1));
      }
      if (o.data['remove'] == true) return jsonReply(status(revision: lastId));
      return jsonReply(status(revision: songId, saved: true, canMatch: true));
    });
    final api = CatalogApi(wire.api);
    final profile = await api.taste();
    final selected = TasteSong.parse(sample);
    final saved = await profile.replace(TasteSource.youtube, [selected],
        current: () => true);
    expect(saved.samples.single.title, 'Rain');
    final linked = await saved.match(true, current: () => true);
    final cleared =
        await linked.remove(TasteSource.youtube, current: () => true);
    expect(cleared.songCount, 0);
    expect(wire.requests.map((o) => [o.method, o.path, o.data]), [
      ['GET', '/me/discovery/taste/imports', null],
      [
        'POST',
        '/me/discovery/taste/imports',
        {
          'revision': 'none',
          'source': 'youtube',
          'songs': [sample]
        }
      ],
      [
        'POST',
        '/me/discovery/taste/imports/match',
        {'revision': songId, 'enabled': true}
      ],
      [
        'POST',
        '/me/discovery/taste/imports',
        {'revision': nextId, 'source': 'youtube', 'remove': true}
      ],
    ]);
    for (final request in wire.requests) {
      expect(request.followRedirects, isFalse);
      expect(request.queryParameters, isEmpty);
      expect(request.headers.containsKey('Authorization'), isTrue);
    }
    expect(() => TasteSong.parse({...sample, 'titleUrl': 'private'}),
        throwsFormatException);
    expect(
        () => TasteSong.parse({...sample, 'weight': 0}), throwsFormatException);
    await expectLater(
        profile.match(true, current: () => true), throwsStateError);
    await expectLater(
        saved.replace(TasteSource.youtube, [], current: () => true),
        throwsStateError);
    expect(wire.requests, hasLength(4));
  });

  test('Spotify receipt keeps YouTube, even when the same song ranks higher',
      () async {
    final higher = {...sample, 'weight': 92};
    final original = status(revision: songId, saved: true, linked: 1);
    final both = {
      ...status(revision: nextId),
      ...selection([higher]),
      'imports': {
        'youtube': selection([sample]),
        'spotify': selection([higher])
      },
    };
    var reply = both;
    final wire =
        CatalogWire((o) => jsonReply(o.method == 'GET' ? original : reply));
    final profile = await CatalogApi(wire.api).taste();
    Future<TasteProfile> save() =>
        profile.replace(TasteSource.spotify, [TasteSong.parse(higher)],
            current: () => true);
    final updated = await save();
    expect(updated.songCount, 1);
    expect(updated.samples.single.weight, 92);
    expect(updated.selection(TasteSource.youtube).samples.single.weight, 72);
    expect(updated.onlineArtistCount, 0);
    expect(wire.requests.last.data, {
      'source': 'spotify',
      'revision': songId,
      'songs': [higher]
    });
    reply = {
      ...both,
      'imports': {
        'youtube': selection([]),
        'spotify': selection([higher])
      }
    };
    await expectLater(save(), throwsFormatException);
    reply = status(revision: lastId);
    await expectLater(updated.remove(TasteSource.spotify, current: () => true),
        throwsFormatException);
    reply = status(revision: lastId, saved: true);
    final restored =
        await updated.remove(TasteSource.spotify, current: () => true);
    expect(restored.samples.single.weight, 72);
    expect(wire.requests.last.data,
        {'revision': nextId, 'source': 'spotify', 'remove': true});
  });

  test('two full imports fit, impossible totals and legacy replies do not',
      () async {
    final both = status(revision: songId, saved: true, spotify: true);
    final groups = both['imports'] as Map;
    for (final group in groups.values) {
      group['songCount'] = 2048;
    }
    both['songCount'] = 4096;
    final wire = CatalogWire((o) => jsonReply(both));
    final api = CatalogApi(wire.api);
    expect((await api.taste()).songCount, 4096);
    for (final count in [2047, 4097]) {
      both['songCount'] = count;
      await expectLater(api.taste(), throwsFormatException);
    }
    both['songCount'] = 2048;
    both.remove('imports');
    await expectLater(api.taste(), throwsFormatException);
    expect(wire.requests.map((o) => o.path).toSet(),
        {'/me/discovery/taste/imports'});
  });

  test('a write cannot substitute songs or grant unreviewed matching',
      () async {
    final original = status(revision: songId, saved: true, canMatch: true);
    var reply = status(revision: nextId, saved: true);
    final api = CatalogApi(
        CatalogWire((o) => jsonReply(o.method == 'GET' ? original : reply))
            .api);
    final profile = await api.taste();
    final selection = [TasteSong.parse(sample)];
    Future<TasteProfile> save() =>
        profile.replace(TasteSource.youtube, selection, current: () => true);
    reply['samples'] = [
      {...sample, 'title': 'Unreviewed'}
    ];
    await expectLater(save(), throwsFormatException);
    await expectLater(
        profile.match(true, current: () => true), throwsFormatException);
    reply = status(revision: nextId, saved: true, linked: 1);
    await expectLater(save(), throwsFormatException);
    reply = status(revision: songId, saved: true, linked: 1);
    await expectLater(
        profile.match(true, current: () => true), throwsFormatException);
    reply = original;
    expect((await save()).revision, songId);
    reply = status(revision: nextId, saved: true, canMatch: true);
    expect(
        (await profile.match(true, current: () => true)).onlineArtistCount, 0);
  });

  test('a stale revision is not retried or sent with new credentials',
      () async {
    final wire = CatalogWire((o) => o.method == 'GET'
        ? jsonReply(status(revision: songId, saved: true, canMatch: true))
        : jsonReply({'code': 'SELECTION_CHANGED'}, 409));
    final profile = await CatalogApi(wire.api).taste();
    await expectLater(
        profile.match(false, current: () => true),
        throwsA(
            isA<ApiException>().having((e) => e.statusCode, 'status', 409)));
    expect(wire.requests.last.data, {'revision': songId, 'enabled': false});
    await expectLater(profile.remove(TasteSource.youtube, current: () => false),
        throwsStateError);
    await wire.storage
        .saveTokens(accessToken: 'another', refreshToken: 'fixture');
    await expectLater(
        profile.replace(TasteSource.youtube, [TasteSong.parse(sample)],
            current: () => true),
        throwsStateError);
    expect(wire.requests, hasLength(2));
  });

  test('only online discovery requests allow the full 15s server budget',
      () async {
    final wire = CatalogWire((o) {
      if (o.path == '/me/discovery/picks') {
        return jsonReply({
          'revision': nextId,
          'status': 'empty',
          'source': 'musicbrainz',
          'songs': [],
          'releases': []
        });
      }
      return jsonReply(o.method == 'GET'
          ? status(revision: songId, saved: true, canMatch: true)
          : status(revision: nextId, saved: true, linked: 1));
    });
    final api = CatalogApi(wire.api);
    final profile = await api.taste();
    await profile.match(true, current: () => true);
    await api.personalPicks();
    expect(wire.requests.first.receiveTimeout, const Duration(seconds: 10));
    for (final request in wire.requests.skip(1)) {
      expect(request.receiveTimeout, greaterThan(const Duration(seconds: 15)),
          reason: request.path);
      expect(request.receiveTimeout,
          lessThanOrEqualTo(const Duration(seconds: 30)));
    }
  });

  test('removal retires only the old read, never the next pending picks',
      () async {
    final old = Completer<void>(), fresh = Completer<void>();
    final first = Completer<void>(), second = Completer<void>();
    final wire = CatalogWire((o) async {
      if (o.path == '/me/discovery/taste/imports') {
        return jsonReply(o.method == 'GET'
            ? status(revision: songId, saved: true)
            : status(revision: nextId));
      }
      if (!first.isCompleted) {
        first.complete();
        await old.future;
        return jsonReply({
          'revision': songId,
          'source': 'catalog',
          'status': 'ready',
          'songs': [song()],
          'releases': []
        });
      }
      second.complete();
      await fresh.future;
      return jsonReply({
        'revision': nextId,
        'source': 'none',
        'status': 'no_profile',
        'songs': [],
        'releases': []
      });
    });
    final api = CatalogApi(wire.api);
    final profile = await api.taste();
    final retired = expectLater(api.personalPicks(), throwsStateError);
    await first.future;
    await profile.remove(TasteSource.youtube, current: () => true);
    // The server can have admitted the read after committing the change but
    // before the response arrived. Ignore its result without cancelling it.
    final reads = wire.requests.where((o) => o.path.endsWith('/picks'));
    expect(reads.single.cancelToken!.isCancelled, isFalse);
    final pending = api.personalPicks();
    await second.future;
    old.complete();
    await retired;
    final joined = api.personalPicks();
    fresh.complete();
    for (final picks in await Future.wait([pending, joined])) {
      expect(picks.status, PickStatus.noProfile);
      expect(picks.songs, isEmpty);
    }
    expect(reads, hasLength(2));
  });

  test('a delayed pick never crosses a session boundary', () async {
    final started = Completer<void>(), resume = Completer<void>();
    final wire = CatalogWire((o) async {
      started.complete();
      await resume.future;
      return jsonReply({
        'revision': songId,
        'source': 'catalog',
        'status': 'ready',
        'songs': [song()],
        'releases': []
      });
    });
    final pending = CatalogApi(wire.api).personalPicks();
    final refused = expectLater(pending, throwsStateError);
    await started.future;
    await wire.storage
        .saveTokens(accessToken: 'another', refreshToken: 'fixture');
    resume.complete();
    await refused;
    expect(wire.requests, hasLength(1));
  });

  test('only ready nonempty index picks carry a valid UTC timestamp', () async {
    const stamp = '2026-12-28T00:01:02Z';
    final body = <String, Object?>{
      'revision': songId,
      'source': 'index',
      'status': 'ready',
      'songs': [song(source: null)],
      'releases': []
    };
    final api = CatalogApi(CatalogWire((o) => jsonReply(body)).api);
    Future<void> reject() =>
        expectLater(api.personalPicks(), throwsFormatException);
    await reject();
    for (final bad in [
      null,
      42,
      '2026-12-28',
      '2026-12-28T00:01:02',
      '2026-12-28T00:01:02-05:00',
      '2026-02-29T00:01:02Z',
      '2026-12-28T24:01:02Z',
      '2026-12-28T00:01:02.Z'
    ]) {
      body['indexAsOf'] = bad;
      await reject();
    }
    body['indexAsOf'] = stamp;
    final picks = await api.personalPicks();
    expect(picks.indexAsOf, DateTime.utc(2026, 12, 28, 0, 1, 2));
    expect(picks.online, isFalse);
    final ref = '${'ab' * 32}.0000000000000001';
    expect(picks.songs.single.indexRef, isNull);
    for (final invalid in [
      null,
      3,
      {},
      {nextId: ref},
      {songId: 'bad'},
      {songId: ref, nextId: ref}
    ]) {
      body['indexRefs'] = invalid;
      await reject();
    }
    body['indexRefs'] = {songId: ref};
    expect((await api.personalPicks()).songs.single.indexRef, ref);
    body.remove('indexRefs');
    for (final source in ['musicbrainz', 'catalog']) {
      body['source'] = source;
      await reject();
    }
    body['source'] = 'index';
    for (final row in [
      song(),
      song(save: false),
      song(trackId: 7, source: null),
      {...song(source: null), 'canSave': true}
    ]) {
      body['songs'] = [row];
      await reject();
    }
    body['songs'] = [];
    await reject();
    body['status'] = 'empty';
    await reject();
    body['status'] = 'ready';
    body['releases'] = [
      {...song(source: null), 'releaseDate': '2026-12-27'}
    ];
    expect((await api.personalPicks()).releases.single.playable, isFalse);
  });

  test('index metadata ignores catalog saves during the read', () async {
    final api = CatalogApi(CatalogWire((o) => o.path == '/catalog/search'
        ? page([song(trackId: 7, source: null)])
        : jsonReply({
            'revision': songId,
            'source': 'index',
            'indexAsOf': '2026-12-28T00:01:02.123456789Z',
            'status': 'ready',
            'songs': [song(source: null)],
            'releases': []
          })).api);
    final owned = (await api.browse(query: 'circuit')).results.single;
    expect(owned.trackId, 7);
    final pending = api.personalPicks();
    api.changes.value = (entry: owned, changedSource: null, playlistId: null);
    final entry = (await pending).songs.single;
    expect(entry.playable, isFalse);
    expect(entry.canSave, isFalse);
  });

  test(
      'external metadata cannot grant playback, retention or fake new releases',
      () async {
    final body = <String, Object>{
      'revision': songId,
      'source': 'musicbrainz',
      'status': 'ready',
      'songs': [song()],
      'releases': []
    };
    final api = CatalogApi(CatalogWire((o) => jsonReply(body)).api);
    await expectLater(api.personalPicks(), throwsFormatException);
    body['songs'] = [song(source: null)];
    expect((await api.personalPicks()).songs.single.playable, isFalse);
    body['releases'] = [song(id: nextId, source: null)];
    await expectLater(api.personalPicks(), throwsFormatException);
    body['releases'] = [
      {...song(id: nextId, source: null), 'releaseDate': '2026-02-31'}
    ];
    await expectLater(api.personalPicks(), throwsFormatException);
    body['releases'] = [
      {...song(source: null), 'releaseDate': '2026-02-02'}
    ];
    await expectLater(api.personalPicks(), throwsFormatException);
    body['releases'] = [
      {...song(id: nextId, source: null), 'releaseDate': '2026-02-02'}
    ];
    expect(
        (await api.personalPicks()).releases.single.releaseDate, '2026-02-02');
  });

  test('only a current empty private playlist can request owned starters',
      () async {
    final wire = CatalogWire((o) => jsonReply({
          'tracks': [
            {'id': 7, 'title': 'Starter', 'artist': 'Circuit'}
          ]
        }));
    final api = CatalogApi(wire.api);
    var active = true;
    CatalogPlaylist target(List<int> ids) => api.privatePlaylist(
        Playlist.fromJson(playlistDetail(tracks: ids)),
        api.scope,
        () => active)!;
    await expectLater(api.tasteStarters(target([7])), throwsStateError);
    final visit = target([]);
    expect((await api.tasteStarters(visit)).single.id, 7);
    active = false;
    await expectLater(api.tasteStarters(visit), throwsStateError);
    expect(wire.requests.single.path, '/me/discovery/starters');
    expect(wire.requests.single.queryParameters, isEmpty);
  });
}
