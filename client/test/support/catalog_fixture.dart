import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show ValueKey, kIsWeb;
import 'package:flutter_test/flutter_test.dart' show WidgetTester, fail, find;
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/core/storage/token_storage_backend.dart';

const songId = '11111111-1111-4111-a111-111111111111';
const artistId = '22222222-2222-4222-a222-222222222222';
const albumId = '33333333-3333-4333-a333-333333333333';
const copyId = '44444444-4444-4444-a444-444444444444';
const nextId = '55555555-5555-4555-a555-555555555555';
const nextCopy = '66666666-6666-4666-a666-666666666666';
const lastId = '77777777-7777-4777-a777-777777777777';
const lastCopy = '88888888-8888-4888-a888-888888888888';

Map<String, dynamic> song(
        {String id = songId,
        String? source = copyId,
        String title = 'Signal',
        int? trackId,
        bool save = true}) =>
    {
      'mbid': id,
      'kind': 'song',
      'title': title,
      'artist': 'Circuit',
      'artistMbids': [artistId],
      'version': 'Live',
      'durationMs': 2400,
      if (trackId != null) 'trackId': trackId,
      if (source != null) 'sourceId': source,
      'canSave': trackId == null && source != null && save,
    };
const artist = {
  'mbid': artistId,
  'kind': 'artist',
  'title': 'Circuit',
  'version': 'Montreal',
  'canSave': false
};
const album = {
  'mbid': albumId,
  'kind': 'album',
  'title': 'Voltage',
  'artist': 'Circuit',
  'artistMbids': [artistId],
  'releaseDate': '2026-12',
  'canSave': false
};
ResponseBody oldCatalogRoute() =>
    ResponseBody.fromString('404 page not found\n', 404, headers: {
      'content-type': ['text/plain; charset=utf-8'],
      'x-request-id': ['router'],
    });
ResponseBody jsonReply(Object body, [int status = 200]) =>
    ResponseBody.fromString(jsonEncode(body), status, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType]
    });
Map<String, dynamic> radioPageJson(List<Map<String, dynamic>> entries) => {
      'algorithmVersion': 'context-radio-v3',
      'recommendations': [
        for (final entry in entries)
          {'reason': 'related_song', 'recording': entry}
      ]
    };
ResponseBody radioPage(List<Map<String, dynamic>> entries) =>
    jsonReply(radioPageJson(entries));
ResponseBody page(List<Map<String, dynamic>> entries,
        {bool more = false, int sequence = 42, bool offers = false}) =>
    jsonReply({
      'sequence': sequence,
      'asOf': '2026-12-27T10:00:00Z',
      'results': entries,
      'hasMore': more,
      if (offers) 'offersEnabled': true,
    });
// Generated MPEG-1 layer III silence: 48 kHz stereo, 32 kbps,
// 1152 zero samples per packet. No provider media or filesystem input.
Uint8List silence([int packets = 100]) {
  final bytes = Uint8List(96 * packets);
  for (var at = 0; at < bytes.length; at += 96) {
    bytes.setRange(at, at + 4, [0xff, 0xfb, 0x14, 0]);
  }
  return bytes;
}

Map<String, List<String>> fullHeaders(
        {String id = songId, String source = copyId, int packets = 100}) =>
    {
      'content-type': ['audio/mpeg'],
      'content-length': ['${packets * 96}'],
      'cache-control': ['private, no-store'],
      'x-soundq-preview-length': ['full'],
      'x-soundq-recording-id': [id],
      'x-soundq-source-id': [source],
      'x-soundq-preview-sample-rate': ['48000'],
      'x-soundq-preview-frames': ['${packets * 1152}']
    };
ResponseBody fullSong(
        {String id = songId, String source = copyId, int packets = 100}) =>
    ResponseBody.fromBytes(silence(packets), 200,
        headers: fullHeaders(id: id, source: source, packets: packets));
Map<String, dynamic> authorized(String id, {bool save = true}) => {
      'sourceId': id,
      'provider': 'catalog',
      'match': 'authorized',
      'canSave': save
    };
ResponseBody copies(
        Map<String, dynamic> recording, List<Map<String, dynamic>> sources,
        {bool partial = false}) =>
    jsonReply({'recording': recording, 'sources': sources, 'partial': partial});
ResponseBody libraryTrack(int id,
        {String mbid = songId, bool verified = true, bool? liked}) =>
    jsonReply({
      'total': 1,
      'tracks': [
        {
          'id': id,
          'title': 'Stored $id',
          'mb_verified': verified,
          if (liked != null) 'is_liked': liked,
          'mb_recording_id': mbid,
          'duration_ms': 220000
        }
      ]
    });
Map<String, dynamic> playlistDetail(
        {int id = 14,
        bool owner = true,
        bool public = false,
        List<int> tracks = const [7, 8]}) =>
    {
      'id': id,
      'name': 'Field notes',
      'canManage': owner,
      'isPublic': public,
      'trackCount': tracks.length,
      'tracks': [
        for (final id in tracks)
          {'id': id, 'title': 'Track $id', 'durationMs': 35000}
      ]
    };

/// Ask AI lives in Discover's More menu. A server without `/discover/music`
/// keeps its own button once the first search has shown that.
Future<void> askAi(WidgetTester tester) async {
  final ask = find.byKey(const ValueKey('search_ai_button'));
  if (ask.evaluate().isEmpty) {
    await tester.tap(find.byKey(const ValueKey('discover_more')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }
  await tester.tap(ask);
}

// On Chrome, interop stream completion can require a browser task even if
// no frame is scheduled yet. Pump real and fake turns, boundedly.
Future<void> settleCatalog(WidgetTester tester) async {
  if (!kIsWeb) {
    await tester.pumpAndSettle();
    return;
  }
  var quiet = 0;
  for (var n = 0; n < 60; n++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 50));
    if (tester.binding.hasScheduledFrame) {
      quiet = 0;
    } else if (++quiet == 4) {
      return;
    }
  }
  fail('Catalog surface did not settle');
}

class CatalogWire implements HttpClientAdapter {
  CatalogWire(this.respond, {this.podcasts, this.discover});

  /// Answers `/discover/…`. Without it the server is an older one that has no
  /// such route, and the older Discover takes over.
  final FutureOr<ResponseBody> Function(RequestOptions)? discover;
  FutureOr<ResponseBody> Function(RequestOptions)? podcasts;
  final podcastRequests = <RequestOptions>[];
  final FutureOr<ResponseBody> Function(RequestOptions) respond;
  final requests = <RequestOptions>[];
  final storage = SecureStorage(tokenStorage: _MemoryTokens());
  late final api =
      ApiClient(storage: storage, dio: Dio()..httpClientAdapter = this);
  @override
  Future<ResponseBody> fetch(
      RequestOptions o, Stream<Uint8List>? s, Future<void>? c) async {
    if (o.path.startsWith('/discovery/podcasts')) {
      podcastRequests.add(o);
      return podcasts?.call(o) ?? oldCatalogRoute();
    }
    if (o.path.startsWith('/discover/') && discover == null) {
      return oldCatalogRoute();
    }
    requests.add(o);
    if (o.path.startsWith('/discover/')) return discover!(o);
    final reply = await respond(o);
    if (podcasts != null &&
        (o.path == '/catalog/search' || o.path == '/catalog/releases')) {
      reply.headers['x-soundq-sources'] = ['rss'];
    }
    return reply;
  }

  @override
  void close({bool force = false}) {}
}

class _MemoryTokens implements TokenStorageBackend {
  String? _value = 'catalog-fixture';
  @override
  Future<String?> getAccessToken() async => _value;
  @override
  Future<String?> getRefreshToken() async => null;
  @override
  Future<void> saveTokens(
      {required String accessToken, required String refreshToken}) async {
    _value = accessToken;
  }

  @override
  Future<void> clearTokens() async {
    _value = null;
  }

  @override
  Future<bool> hasTokens() async => _value != null;
  @override
  Future<bool> isBiometricUnlockEnabled() async => false;
  @override
  Future<void> setBiometricUnlockEnabled(bool enabled) async {}
}
