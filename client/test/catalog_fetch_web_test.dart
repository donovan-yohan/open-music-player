@TestOn('browser')
library;

import 'dart:convert';
import 'dart:js_interop';

import 'package:dio/browser.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/download/download_service.dart';
import 'package:open_music_player/core/storage/offline_database.dart';
import 'package:web/web.dart' as web;

import 'support/catalog_fixture.dart';

@JS('window.fetch')
external JSFunction get _fetch;
@JS('window.fetch')
external set _fetch(JSFunction value);

// A regression to XHR must fail, not dispatch to a configured API host.
class _NoXHR extends Fake implements BrowserHttpClientAdapter {}

void main() {
  test('a saved song can fall through to signing without native storage',
      () async {
    final wire = CatalogWire((_) => fail('local resolution cannot sign'));
    final downloads = DownloadService(
      db: OfflineDatabase(
          databaseProvider: () async => fail('no native DB on web')),
      signedAudioUrlService: SignedAudioUrlService(wire.api),
    );
    addTearDown(downloads.dispose);
    expect(await downloads.localAudioPath(17), isNull);
    expect(wire.requests, isEmpty);
  });

  test('browser keeps the optional source advertisement on catalog reads',
      () async {
    final prior = _fetch;
    addTearDown(() => _fetch = prior);
    final calls = <String>[];
    _fetch = ((JSString url, web.RequestInit options) {
      calls.add(Uri.parse(url.toDart).path);
      final headers = web.Headers()..set('content-type', 'application/json');
      if (calls.length == 1) headers.set('x-soundq-sources', 'rss');
      return Future.value(web.Response(
              jsonEncode({
                'sequence': 12,
                'asOf': '2026-12-24T08:00:00Z',
                'hasMore': false,
                'results': []
              }).toJS,
              web.ResponseInit(headers: headers, status: 200)))
          .toJS;
    }).toJS;
    final storage =
        CatalogWire((_) => throw StateError('Unexpected transport')).storage;
    final api = CatalogApi(
        ApiClient(storage: storage, dio: Dio()..httpClientAdapter = _NoXHR()));
    await api.browse(releases: true);
    expect(api.podcastsConfigured.value, isTrue);
    await api.browse(query: 'night');
    expect(api.podcastsConfigured.value, isFalse);
    expect(calls, ['/api/v1/catalog/releases', '/api/v1/catalog/search']);
  });

  test(
      'browser wire checks identity, avoids redirect/cache and carries authenticated JSON and MP3',
      () async {
    final prior = _fetch;
    addTearDown(() => _fetch = prior);
    final calls = <(Uri, web.RequestInit)>[];
    _fetch = ((JSString url, web.RequestInit options) {
      final target = Uri.parse(url.toDart);
      calls.add((target, options));
      final media = target.path.endsWith('/stream');
      final headers = web.Headers();
      if (media) {
        fullHeaders().forEach((name, value) => headers.set(name, value.single));
      } else {
        headers.set('content-type', 'application/json');
      }
      final body = media
          ? silence().toJS
          : jsonEncode({
              'sequence': 12,
              'asOf': '2026-12-24T08:00:00Z',
              'hasMore': false,
              'results': [song()]
            }).toJS;
      return Future.value(web.Response(
              body, web.ResponseInit(headers: headers, status: 200)))
          .toJS;
    }).toJS;
    final storage =
        CatalogWire((_) => throw StateError('Unexpected transport')).storage;
    final api = CatalogApi(
        ApiClient(storage: storage, dio: Dio()..httpClientAdapter = _NoXHR()));
    final entry = (await api.radio(tracks: [8], current: () => true)).single;
    final audio = await api.stream(entry, current: () => true);
    expect(await audio.range(0, audio.length).single, silence());
    audio.release();
    expect(calls, hasLength(2));
    for (final (_, options) in calls) {
      expect(options.redirect, 'error');
      expect(options.cache, 'no-store');
      expect(options.credentials, 'omit');
      expect(options.referrerPolicy, 'no-referrer');
      expect((options.headers as web.Headers).get('authorization'),
          'Bearer catalog-fixture');
    }
    expect(calls.first.$2.method, 'POST');
    expect(
        jsonDecode(utf8.decode((calls.first.$2.body! as JSUint8Array).toDart)),
        {
          'mode': 'radio',
          'limit': 8,
          'seedTrackIds': [8]
        });
    expect(calls.last.$2.method, 'GET');
    expect(calls.last.$2.body, isNull);
    expect(calls.last.$1.queryParameters, {'sourceId': copyId});
  });
}
