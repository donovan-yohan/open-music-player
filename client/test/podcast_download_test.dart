@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/core/api/podcast_download_io.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'catalog_journey_test.dart' show mount, capture, finish, tap;
import 'catalog_discover_test.dart' show type;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';
import 'support/podcast_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.dir);
  final Directory dir;
  @override
  Future<String> getDownloadsPath() async => dir.path;
}

void main() {
  final id = episode(1)['id'] as String;
  late Directory dir;
  late CatalogWire wire;
  late PodcastEpisode selected;
  late ResponseBody Function() audio;
  ResponseBody body(Stream<Uint8List> stream, int length,
          {int status = 200, Map<String, String> headers = const {}}) =>
      ResponseBody(stream, status, headers: {
        'content-type': ['audio/mpeg'],
        'content-length': ['$length'],
        'x-soundq-episode-id': [id],
        for (final h in headers.entries) h.key: [h.value],
      });
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('podcast-');
    wire = CatalogWire((_) => throw StateError('unexpected request'),
        podcasts: (r) => r.path.endsWith('/audio') ? audio() : episodes([1]));
    selected =
        (await PodcastPage.load(CatalogApi(wire.api), '', 0, CancelToken()))!
            .episodes
            .single;
  });
  tearDown(() async {
    await dir.delete(recursive: true);
  });
  test('complete file, no clobber on collision, exact authenticated GET',
      () async {
    final bytes = silence(5000);
    audio = () => body(Stream.value(bytes), bytes.length);
    Future<String> save() =>
        downloadPodcast(selected, CancelToken(), downloads: dir);
    final name = await save();
    final file = File(p.join(dir.path, name));
    expect(name, endsWith('.mp3'));
    expect(await file.readAsBytes(), bytes);
    await file.writeAsString('existing');
    final next = await save();
    expect(next, isNot(name));
    expect(await file.readAsString(), 'existing');
    expect(dir.listSync(), hasLength(2));
    final request = wire.podcastRequests.last;
    expect(request.path, '/discovery/podcasts/$id/audio');
    expect(request.method, 'GET');
    expect(request.followRedirects, isFalse);
    expect(request.responseType, ResponseType.stream);
    expect(request.headers['Authorization'], 'Bearer catalog-fixture');
    expect(request.headers['Accept-Encoding'], 'identity');
    // A chunked publisher may need the full budget before the server knows the length.
    expect(request.receiveTimeout, const Duration(minutes: 30));
    expect(wire.podcastRequests.first.receiveTimeout,
        lessThan(const Duration(minutes: 1)));
  });
  test(
      'bad identity, type, encoding, length, redirect, short and excess bodies leave nothing',
      () async {
    for (final res in [
      body(Stream.value(silence()), 9600,
          headers: {'x-soundq-episode-id': 'a' * 64}),
      body(Stream.value(silence()), 9600,
          headers: {'content-type': 'text/html'}),
      body(Stream.value(silence()), 9600,
          headers: {'content-encoding': 'gzip'}),
      body(Stream.value(silence()), 9600,
          status: 302, headers: {'location': 'https://example.invalid'}),
      body(Stream.value(silence()), 0),
      body(Stream.value(silence()), 2147483649),
      body(Stream.value(silence()), 9601),
      body(Stream.value(silence()), 9599),
    ]) {
      audio = () => res;
      await expectLater(
          downloadPodcast(selected, CancelToken(), downloads: dir),
          throwsA(anything));
      expect(dir.listSync(), isEmpty);
    }
  });
  test('desktop writer backpressures the adapter with bounded blocks',
      () async {
    var emitted = 0, received = 0;
    final bytes = silence(2048);
    Stream<Uint8List> packets() async* {
      for (var i = 0; i < 12; i++) {
        emitted++;
        yield bytes;
      }
    }

    audio = () => body(packets(), bytes.length * 12);
    await selected.writeAudio(CancelToken(), (chunk) async {
      expect(chunk.length, lessThanOrEqualTo(65536));
      if (received == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(emitted, lessThanOrEqualTo(2));
      }
      received += chunk.length;
    });
    expect(received, bytes.length * 12);
  });
  test('a long generated episode commits once after the final packet',
      () async {
    final bytes = silence(1024);
    const count = 1400;
    Stream<Uint8List> packets() async* {
      for (var i = 0; i < count; i++) {
        if (i == count - 1) expect(dir.listSync().whereType<File>(), isEmpty);
        yield bytes;
      }
    }

    audio = () => body(packets(), bytes.length * count);
    final name = await downloadPodcast(selected, CancelToken(), downloads: dir);
    expect(dir.listSync(), hasLength(1));
    expect(File(p.join(dir.path, name)).lengthSync(), bytes.length * count);
  });
  test('retiring credentials cancels a held body and cleans staging', () async {
    final stream = StreamController<Uint8List>();
    final started = Completer<void>();
    stream.onListen = () {
      stream.add(silence());
      started.complete();
    };
    audio = () => body(stream.stream, 19200);
    final cancel = CancelToken();
    final failed = expectLater(
        downloadPodcast(selected, cancel, downloads: dir), throwsA(anything));
    await started.future;
    wire.storage.beginAuthIntent();
    expect(cancel.isCancelled, isTrue);
    await failed.timeout(const Duration(seconds: 2));
    expect(dir.listSync(), isEmpty);
    await stream.close();
  });
  testWidgets('Discover episode details leave current playback alone',
      (tester) async {
    final f = CatalogPlaybackFixture();
    final old = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(dir);
    addTearDown(() => PathProviderPlatform.instance = old);
    var fail = true;
    f.wire.podcasts = (r) => r.path.endsWith('/audio')
        ? body(Stream.value(silence()), fail ? 9601 : 9600)
        : episodes([1, 2, 3, 4]);
    Future<void> download() async {
      await tester.tap(find.text('Download episode'));
      await tester.pump();
      for (var i = 0;
          i < 100 && find.text('Downloading…').evaluate().isNotEmpty;
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump(const Duration(milliseconds: 10));
      }
    }

    await mount(tester, f);
    try {
      await type(tester, 'CSB june');
      await capture(tester, 'podcasts');
      await tap(tester, find.text('Episode 1'));
      expect(find.text('Download episode'), findsOneWidget);
      await capture(tester, 'podcast-detail');

      expect(
          f.wire.podcastRequests.every((r) => r.path == '/discovery/podcasts'),
          isTrue);
      await download();
      expect(find.textContaining('Could not save'), findsOneWidget);
      expect(dir.listSync(), isEmpty);
      fail = false;
      await download();
      expect(find.textContaining('Saved to Downloads:'), findsOneWidget);
      expect((dir.listSync().single as File).readAsBytesSync(), silence());
      expect(f.wire.podcastRequests.where((r) => r.path.endsWith('/audio')),
          hasLength(2));
      await tap(tester, find.byType(CloseButton));
      expect(f.loads, isEmpty);
      expect(f.plays, isEmpty);
    } finally {
      await finish(tester, f);
    }
  });
}
