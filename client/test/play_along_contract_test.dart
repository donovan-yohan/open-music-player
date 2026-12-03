import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/play_along/play_along_client.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/core/storage/token_storage_backend.dart';

import 'support/fake_voice.dart';
import 'support/mock_dio_client.dart';

final _a = List.filled(64, 'a').join();
final _b = List.filled(64, 'b').join();
final _lyric = List.filled(64, 'c').join();
const _track = {'id': 42, 'title': 'Fixture', 'duration': 10};
const _other = {'id': 43, 'title': 'Same duration', 'duration': 10};

void main() {
  test(
      'signed descriptor reaches the exact voice; explicit read, poll, write and seek',
      () async {
    final f = await _Fixture.create();
    await f.start();
    final selected = f.playback.capturePlayAlongSource()!;
    expect(selected.sourceRevision, _a);
    expect(f.voice.loads.single.path, '/immutable-42');
    final read = await f.client.resolveLyrics(selected);
    expect(f.calls.single.url.queryParameters,
        {'lyrics': 'resolve', 'source_revision': _a});
    expect(read.document.lyrics.cues!.lines.single.words.single.text, 'la');
    expect(read.document.chords.chart!.segments.single.symbol, 'C');

    for (var i = 0; i < 10; i++) {
      f.now = f.now.add(const Duration(milliseconds: 20));
      f.clock.tickForTest();
      await _drain();
    }
    await f.playback.pause();
    expect(f.playback.snapshot.localPosition, greaterThan(Duration.zero));
    expect(f.playback.capturePlayAlongSource()!.sameLifetime(selected), isTrue);
    expect(f.calls, hasLength(1));
    final passive = await f.client.read(selected);
    expect(f.calls.last.url.query, isEmpty);
    expect(passive.retainLyricsFrom(read).document.lyrics.status,
        PlayAlongLyricStatus.ready);
    f.lyricRevision = '';
    final updated = (await f.client.read(selected)).retainLyricsFrom(read);
    expect(updated.document.lyrics.cues, isNull);
    expect(updated.document.chords.chart, isNotNull);

    final ack = await f.client.requestChords(selected);
    expect(ack.status, ChordRequestStatus.pending);
    expect(f.calls.last.method, 'POST');
    expect(f.calls.last.url.path, '/api/v1/tracks/42/play-along/chords');
    expect(jsonDecode(f.calls.last.body), {'source_revision': _a});
    expect(
        f.calls.every(
            (r) => r.headers['Authorization'] == 'Bearer fixture-access'),
        isTrue);
    expect(await read.seek(const Duration(milliseconds: 2000)), isTrue);
    await _drain();
    expect(f.voice.seeks.last, 2000);
    expect(f.playback.snapshot.localPosition.inMilliseconds, 2000);
    expect(selected.sourcePosition?.inMilliseconds, 2000);
    expect(f.playback.capturePlayAlongSource()!.sameLifetime(selected), isTrue);
    expect(await selected.seek(const Duration(seconds: 10)), isFalse);
    expect(f.calls, hasLength(4));
  });

  test(
      'legacy and malformed revisions play; library metadata grants no authority',
      () async {
    final f = await _Fixture.create();
    for (final revision in [null, 'invalid', 7]) {
      f.revision = revision;
      await f.start(tracks: [
        {..._track, 'sourceRevision': _a, 'source_revision': _a}
      ]);
      expect(f.playback.snapshot.playing, isTrue);
      expect(f.playback.capturePlayAlongSource(), isNull);
    }
    expect(f.calls, isEmpty);
  });

  test(
      'downloaded local audio, overlapping queue, and unsupported pitch stay ineligible',
      () async {
    final local = await _Fixture.create(localResolver: _LocalAudio());
    await local.start(tracks: [
      {..._track, 'sourceRevision': _a}
    ]);
    expect(local.voice.loads.single.toFilePath(), '/fixture/download.mp3');
    expect(local.signedCalls, 0);
    expect(local.playback.capturePlayAlongSource(), isNull);
    expect(local.playback.snapshot.playing, isTrue);

    final overlap = await _Fixture.create();
    await overlap.playback.applyAudioDefaults(
        const AudioPlaybackDefaults(defaultCrossfadeMs: 2000));
    await overlap.start(tracks: [_track, _other]);
    expect(overlap.playback.capturePlayAlongSource(), isNull);
    expect(overlap.playback.snapshot.playing, isTrue);

    final pitch = await _Fixture.create(pitchSupported: false);
    await pitch.start();
    expect(pitch.playback.capturePlayAlongSource(), isNull);
    expect(pitch.playback.snapshot.playing, isTrue);
    expect([local, overlap, pitch].expand((f) => f.calls), isEmpty);
  });

  test('write waiting after auth interception is checked again at dispatch',
      () async {
    final f = await _Fixture.create();
    await f.start(tracks: [_track, _other]);
    final old = f.playback.capturePlayAlongSource()!;
    final entered = Completer<void>();
    final release = Completer<void>();
    f.dio.interceptors
        .add(InterceptorsWrapper(onRequest: (options, handler) async {
      if (options.path.endsWith('/chords')) {
        entered.complete();
        await release.future;
      }
      handler.next(options);
    }));
    final pending = f.client.requestChords(old);
    // Observe completion even if the fixture fails before checking its result.
    final settled =
        pending.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    try {
      await _atGate(entered.future, release, 'chord POST interceptor',
          () async {
        await f.playback.skipToNext();
        await _drain();
        expect(f.playback.capturePlayAlongSource()!.trackId, 43);
      });
      await expectLater(pending, throwsA(_error(PlayAlongFailure.retired)));
      expect(f.calls, isEmpty);
    } finally {
      await settled;
    }
  });

  for (final (name, interrupted, retired) in [
    ('interrupted body', true, false),
    ('interrupted body after visit retirement', true, true),
    ('malformed complete body', false, false),
    ('valid complete pending body', false, false),
  ]) {
    test('native Dio streamed 202: $name', () async {
      final f = await _Fixture.create();
      await f.start();
      final source = f.playback.capturePlayAlongSource()!;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final dio = Dio();
      addTearDown(() => dio.close(force: true));
      final client = PlayAlongClient(ApiClient(storage: f.storage, dio: dio));
      dio.options.baseUrl = 'http://127.0.0.1:${server.port}/api/v1';

      final firstChunk = Completer<void>();
      dio.interceptors.add(InterceptorsWrapper(onResponse: (response, handler) {
        final body = response.data as ResponseBody;
        body.stream = body.stream.map((chunk) {
          if (!firstChunk.isCompleted) firstChunk.complete();
          return chunk;
        });
        handler.next(response);
      }));
      var current = true;
      final requests = <HttpRequest>[];
      final entered = Completer<HttpRequest>();
      server.listen((request) {
        requests.add(request);
        if (!entered.isCompleted) {
          entered.complete(request);
        } else {
          request.response.statusCode = 500;
          unawaited(request.response.close());
        }
      });
      final received =
          client.requestChords(source, stillCurrent: () => current);
      final isPending = name == 'valid complete pending body';
      final expected = expectLater(
          received,
          isPending
              ? completion(isA<ChordRequestReceipt>().having(
                  (r) => r.status, 'status', ChordRequestStatus.pending))
              : throwsA(_error(retired
                  ? PlayAlongFailure.retired
                  : interrupted
                      ? PlayAlongFailure.service
                      : PlayAlongFailure.invalidResponse)));
      final request = await entered.future.timeout(const Duration(seconds: 3));
      expect(request.method, 'POST');
      expect(request.uri.path, '/api/v1/tracks/42/play-along/chords');
      expect(request.headers.value('authorization'), 'Bearer fixture-access');
      expect(jsonDecode(await utf8.decoder.bind(request).join()),
          {'source_revision': _a});
      final body = isPending ? '{"status":"pending"}' : '{"status":';
      final reply = request.response;
      reply.statusCode = 202;
      reply.headers.contentType = ContentType.json;
      reply.headers.set('cache-control', 'private, no-store');
      reply.contentLength = interrupted ? 20 : body.length;
      if (interrupted) {
        final socket = await reply.detachSocket();
        try {
          socket.write(body);
          await socket.flush();
          await firstChunk.future.timeout(const Duration(seconds: 3));
          if (retired) current = false;
        } finally {
          socket.destroy();
        }
      } else {
        reply.write(body);
        await reply.close();
      }
      await expected;
      expect(requests, hasLength(1));
    });
  }

  test('seek waiting on the transport lane cannot override a newer selection',
      () async {
    final f = await _Fixture.create();
    await f.start(tracks: [_track, _other]);
    final old = f.playback.capturePlayAlongSource()!;
    final outgoing = f.voice;
    final pause = outgoing.holdNextPause();
    final pausing = f.playback.pause();
    late final Future<bool> seeking;
    late final Future<void> skipping;
    try {
      await _atGate(pause.entered.future, pause.release, 'fake voice Pause',
          () async {
        expect(old.isCurrent, isTrue);
        seeking = old.seek(const Duration(milliseconds: 3000));
        skipping = f.playback.skipToNext();
      });
    } finally {
      await pausing;
    }
    expect(await seeking, isFalse);
    await skipping;
    await _drain();
    expect(f.playback.capturePlayAlongSource()!.trackId, 43);
    expect(f.voices.expand((v) => v.seeks), isNot(contains(3000)));
  });

  test('Dio body programmer errors are not classified as lost replies',
      () async {
    final f = await _Fixture.create();
    await f.start();
    final source = f.playback.capturePlayAlongSource()!;
    final fault = StateError('fixture body programmer error');
    f.dio.interceptors.add(InterceptorsWrapper(onResponse: (response, handler) {
      final body = response.data as ResponseBody;
      body.stream = body.stream.map((_) => throw fault);
      handler.next(response);
    }));
    await expectLater(f.client.requestChords(source), throwsA(same(fault)));
    expect(f.calls.single.method, 'POST');
  });

  test('wire fixture rejects an unexpected GET instead of serving a document',
      () async {
    final f = await _Fixture.create();
    await expectLater(
        f.dio.get<Object?>('/tracks/42/play-along/chords'),
        throwsA(isA<DioException>()
            .having((e) => e.error, 'cause', isA<StateError>())));
    expect(f.calls, isEmpty);
  });

  test('same-URI Queue renewal needs a new load before admitting the revision',
      () async {
    final f = await _Fixture.create();
    await f.start();
    final old = f.playback.capturePlayAlongSource()!;
    final callsBefore = f.signedCalls;
    final loadsBefore = f.voices.expand((v) => v.loads).length;
    final uri = f.voice.loads.last;
    // Near-expiry forces refresh; the wire deliberately keeps the exact URI.
    f.revision = _b;
    await f.playback.play();
    await _drain();
    expect(f.signedCalls, callsBefore + 1);
    expect(f.voices.expand((v) => v.loads), hasLength(loadsBefore + 1));
    expect(f.voice.loads.last, uri);
    expect(old.isCurrent, isFalse);
    final renewed = f.playback.capturePlayAlongSource()!;
    expect(renewed.sourceRevision, _b);
    expect(renewed.sameLifetime(old), isFalse);
    await expectLater(
        f.client.requestChords(old), throwsA(_error(PlayAlongFailure.retired)));
    expect(await old.seek(const Duration(seconds: 1)), isFalse);
    expect(f.calls, isEmpty);
  });

  test('response after same-track ABA is refused; fresh request wins',
      () async {
    final f = await _Fixture.create();
    await f.start(tracks: [_track, _other]);
    final old = f.playback.capturePlayAlongSource()!;
    final entered = Completer<void>();
    final release = Completer<http.Response>();
    f.reply = (request) {
      entered.complete();
      return release.future;
    };
    final pending = f.client.read(old);
    final rejected =
        expectLater(pending, throwsA(_error(PlayAlongFailure.retired)));
    await entered.future;
    await f.playback.skipToNext();
    await _drain();
    expect(f.playback.capturePlayAlongSource()!.trackId, 43);
    await f.playback.skipToPrevious();
    await _drain();
    final fresh = f.playback.capturePlayAlongSource()!;
    expect(fresh.trackId, 42);
    expect(fresh.sourceRevision, old.sourceRevision);
    expect(fresh.sameLifetime(old), isFalse);
    release.complete(_json(_document()));
    await rejected;
    expect(await old.seek(const Duration(seconds: 2)), isFalse);
    f.reply = null;
    expect((await f.client.read(fresh)).document.sourceRevision, _a);
    expect(f.calls, hasLength(2));
  });

  test('token retirement fences entered response and future source actions',
      () async {
    final f = await _Fixture.create();
    await f.start();
    final source = f.playback.capturePlayAlongSource()!;
    final entered = Completer<void>();
    final release = Completer<http.Response>();
    f.reply = (_) {
      entered.complete();
      return release.future;
    };
    final rejected = expectLater(f.client.resolveLyrics(source),
        throwsA(_error(PlayAlongFailure.retired)));
    await entered.future;
    await f.storage.saveTokens(
        accessToken: 'fixture-next', refreshToken: 'fixture-refresh');
    release.complete(_json(_document(resolve: true)));
    await rejected;
    expect(f.playback.capturePlayAlongSource(), isNull);
    expect(await source.seek(const Duration(seconds: 2)), isFalse);
    await expectLater(f.client.requestChords(source),
        throwsA(_error(PlayAlongFailure.retired)));
    expect(f.calls, hasLength(1));
  });

  test(
      'wire rejects changed source, preserves independent lanes, and bounds bodies',
      () async {
    final f = await _Fixture.create();
    await f.start();
    final source = f.playback.capturePlayAlongSource()!;
    final badRead = _document()..['source_revision'] = _b;
    f.reply = (_) async => _json(badRead);
    await expectLater(
        f.client.read(source), throwsA(_error(PlayAlongFailure.sourceChanged)));
    f.reply = (_) async =>
        _json(_document(resolve: true)..['chords'] = _chart(duration: 12000));
    final badChart = (await f.client.resolveLyrics(source)).document;
    expect(badChart.chords.status, PlayAlongChordStatus.invalid);
    expect(badChart.lyrics.status, PlayAlongLyricStatus.ready);
    f.reply = (_) async =>
        _json(_document(resolve: true)..['lyric_revision'] = 'invalid');
    final badLyrics = (await f.client.resolveLyrics(source)).document;
    expect(badLyrics.lyrics.status, PlayAlongLyricStatus.invalid);
    expect(badLyrics.chords.status, PlayAlongChordStatus.ready);
    f.reply = (_) async => _json({'ignored': List.filled(2000000, 'x').join()});
    await expectLater(f.client.read(source),
        throwsA(_error(PlayAlongFailure.invalidResponse)));
    f.reply = (_) async =>
        _json({'code': 'CHORD_WORKER_BUSY'}, status: 503, retry: '3');
    final ack = await f.client.requestChords(source);
    expect(ack.status, ChordRequestStatus.busy);
    expect(ack.retryAfter, const Duration(seconds: 3));
    f.reply = (_) async => _json({'code': 'SOURCE_CHANGED'}, status: 409);
    await expectLater(f.client.requestChords(source),
        throwsA(_error(PlayAlongFailure.sourceChanged)));
    f.reply = (_) async => _json(_chart());
    expect((await f.client.requestChords(source)).status,
        ChordRequestStatus.alreadyReady);
  });
}

Matcher _error(PlayAlongFailure cause) =>
    isA<PlayAlongException>().having((e) => e.failure, 'failure', cause);
Future<void> _atGate(Future<void> entered, Completer<void> release,
    String label, Future<void> Function() whileHeld) async {
  const deadline = Duration(seconds: 3);
  try {
    await entered.timeout(deadline,
        onTimeout: () =>
            throw TimeoutException('Did not enter $label', deadline));
    await whileHeld();
  } finally {
    release.complete();
  }
}

Future<void> _drain() => Future<void>.delayed(Duration.zero);

class _Fixture {
  _Fixture(
      {LocalAudioArtifactResolver? localResolver,
      required bool pitchSupported}) {
    storage = SecureStorage(tokenStorage: _Tokens());
    dio = mockQueueDio((request) async {
      final route = (request.method, request.url.path);
      if (route == ('POST', '/api/v1/playback/urls')) {
        signedCalls++;
        final ids = (jsonDecode(request.body)['trackIds'] as List).cast<int>();
        return _json({
          'urls': [
            for (final id in ids)
              {
                'trackId': id,
                'url':
                    'https://objects.example/immutable-$id?signature=fixture',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(seconds: 40))
                    .toIso8601String(),
                if (revision != null) 'sourceRevision': revision,
              },
          ]
        });
      }
      final write = route == ('POST', '/api/v1/tracks/42/play-along/chords');
      if (!write && route != ('GET', '/api/v1/tracks/42/play-along')) {
        throw StateError('Unexpected Play Along fixture request: $route');
      }
      calls.add(request);
      final custom = reply;
      if (custom != null) return custom(request);
      if (write) {
        return _json({'status': 'pending'}, status: 202);
      }
      return _json(_document(
          resolve: request.url.query.isNotEmpty, lyricRevision: lyricRevision));
    });
    final api = ApiClient(storage: storage, dio: dio);
    final engine = PlaybackEngine.withClock(
        clock: clock,
        voiceFactory: () {
          final voice =
              _Voice('voice-${voices.length}', pitchSupported: pitchSupported)
                ..reportedDurationMs = 10000;
          voices.add(voice);
          return voice;
        });
    playback = PlaybackState(engine,
        signedAudioUrlService: SignedAudioUrlService(api),
        localResolver: localResolver);
    client = PlayAlongClient(api);
    addTearDown(() async {
      playback.dispose();
      await clock.dispose();
    });
  }

  static Future<_Fixture> create(
      {LocalAudioArtifactResolver? localResolver,
      bool pitchSupported = true}) async {
    final fixture =
        _Fixture(localResolver: localResolver, pitchSupported: pitchSupported);
    await fixture.storage.saveTokens(
        accessToken: 'fixture-access', refreshToken: 'fixture-refresh');
    return fixture;
  }

  DateTime now = DateTime.utc(2036);
  late final clock = DefaultTimelineClock(now: () => now);
  late final SecureStorage storage;
  late final Dio dio;
  late final PlaybackState playback;
  late final PlayAlongClient client;
  final voices = <_Voice>[];
  _Voice get voice => voices.singleWhere((v) => v.isLoaded);
  final calls = <http.Request>[];
  int signedCalls = 0;
  Object? revision = _a;
  String lyricRevision = _lyric;
  Future<http.Response> Function(http.Request)? reply;

  Future<void> start(
      {List<Map<String, dynamic>> tracks = const [_track]}) async {
    await playback.playQueue(tracks);
    await _drain();
  }
}

http.Response _json(Object value, {int status = 200, String? retry}) =>
    http.Response(jsonEncode(value), status, headers: {
      'content-type': 'application/json',
      'cache-control': 'private, no-store',
      if (retry != null) 'retry-after': retry,
    });

Map<String, Object?> _document({bool resolve = false, String? lyricRevision}) =>
    {
      'track_id': 42,
      'source_revision': _a,
      'lyric_revision': lyricRevision ?? _lyric,
      'duration_ms': 10000,
      'lyrics': resolve
          ? {
              'status': 'ready',
              'cues': {
                'provider': 'amll',
                'provider_id': '7',
                'match': 'isrc',
                'timing': 'word',
                'lines': [
                  {
                    'start_ms': 400,
                    'end_ms': 1200,
                    'text': 'la',
                    'words': [
                      {'start_ms': 400, 'end_ms': 700, 'text': 'la'}
                    ]
                  }
                ],
              },
            }
          : {'status': 'not_requested'},
      'chords': _chart(),
    };
Map<String, Object?> _chart({int duration = 10000}) => {
      'status': 'ready',
      'chart': {
        'analyzer': 'chordino',
        'analyzer_version': '1.0',
        'duration_ms': duration,
        'segments': [
          {'start_ms': 0, 'end_ms': 2000, 'symbol': 'C'}
        ],
      },
    };

class _LocalAudio implements LocalAudioArtifactResolver {
  @override
  Future<String?> localAudioPath(int trackId) async => '/fixture/download.mp3';
}

class _PauseHold {
  final entered = Completer<void>();
  final release = Completer<void>();
}

class _Voice extends FakeVoice {
  _Voice(super.debugId, {required super.pitchSupported});

  _PauseHold? _pause;
  _PauseHold holdNextPause() => _pause = _PauseHold();

  @override
  Future<void> pause() async {
    final held = _pause;
    if (held != null) {
      _pause = null;
      held.entered.complete();
      await held.release.future;
    }
    await super.pause();
  }
}

class _Tokens implements TokenStorageBackend {
  String? access;
  String? refresh;
  @override
  Future<void> saveTokens(
      {required String accessToken, required String refreshToken}) async {
    access = accessToken;
    refresh = refreshToken;
  }

  @override
  Future<String?> getAccessToken() async => access;
  @override
  Future<String?> getRefreshToken() async => refresh;
  @override
  Future<void> clearTokens() async {
    access = null;
    refresh = null;
  }

  @override
  Future<bool> hasTokens() async => access != null;
  @override
  Future<bool> isBiometricUnlockEnabled() async => false;
  @override
  Future<void> setBiometricUnlockEnabled(bool enabled) async {}
}
