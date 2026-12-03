import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/analysis/track_analysis_store.dart';
import 'package:open_music_player/core/analysis/waveform_peak_cache.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/models/track.dart';
import 'package:open_music_player/models/track_analysis.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire, reply;

const _cooldown = Duration(milliseconds: 5);
const _retryWindow = Duration(milliseconds: 75);
const _wireTimeout = Duration(seconds: 2);

QueueTrack _track({String id = '42'}) => QueueTrack(
      id: id,
      title: 'Held track',
      artist: 'Fixture',
      duration: 24,
      addedAt: DateTime.utc(2026, 11, 29),
    );

Map<String, Object?> _analysis({int bpm = 120, bool detailed = true}) => {
      'status': 'analyzed',
      'updated_at': '2026-11-29T12:00:00Z',
      'override_revision': 0,
      'summary': {
        'bpm': {'value': bpm},
        if (detailed)
          'waveform': {
            'peaks': [0.2, 0.8]
          },
      },
    };

class _Exchange {
  _Exchange(this.method, this.path, this.bearer, this.body);

  final String method;
  final String path;
  final Object? bearer;
  final Object? body;
  final response = Completer<ResponseBody>();

  void settle(Object data, [int status = 200]) =>
      response.complete(reply(data, status));
}

// Do not mock the auth scope or transport logic. A thin completion observer
// lets the tests distinguish an ignored receipt from a still-running GET.
class _ObservedApi extends ApiClient {
  _ObservedApi(SecureStorage storage, Dio dio)
      : super(storage: storage, dio: dio);

  final settled = StreamController<int>(sync: true);

  @override
  Future<TrackAnalysis> getTrackAnalysis(int trackId) =>
      super.getTrackAnalysis(trackId).whenComplete(() => settled.add(trackId));
}

class _Fixture {
  _Fixture() {
    final dio = Dio()
      ..httpClientAdapter = Wire((request) {
        // Copy at adapter entry: Dio reuses RequestOptions on its 401 retry.
        final exchange = _Exchange(request.method, request.path,
            request.headers['Authorization'], request.data);
        exchanges.add(exchange);
        entered.add(exchange);
        return exchange.response.future;
      });
    api = _ObservedApi(storage, dio);
    store = TrackAnalysisStore(api,
        waveforms: WaveformPeakCache(),
        retryCooldown: _cooldown,
        onChanged: () => publications++);
    settlements = StreamIterator(api.settled.stream);
    addTearDown(() async {
      store.dispose();
      dio.close(force: true);
      await arrivals.cancel();
      await settlements.cancel();
      unawaited(entered.close());
      unawaited(api.settled.close());
    });
  }

  final storage = SecureStorage(tokenStorage: MemoryTokens());
  final track = _track();
  final exchanges = <_Exchange>[];
  final entered = StreamController<_Exchange>(sync: true);
  late final arrivals = StreamIterator(entered.stream);
  late final StreamIterator<int> settlements;
  late final _ObservedApi api;
  late final TrackAnalysisStore store;
  int publications = 0;

  TrackAnalysis? get cached =>
      store.trackWithAnalysis(track, requestHydration: false).analysis;

  void retain() => store.retainDefault([track]);

  Future<_Exchange> next(String method, String path, String? token) async {
    expect(await arrivals.moveNext().timeout(_wireTimeout), isTrue);
    final request = arrivals.current;
    expect((request.method, request.path, request.bearer),
        (method, path, token == null ? null : 'Bearer $token'));
    return request;
  }

  Future<_Exchange> nextAnalysis([String? token = 'old']) =>
      next('GET', '/tracks/42/analysis', token);

  Future<void> settled() async {
    expect(await settlements.moveNext().timeout(_wireTimeout), isTrue);
    expect(settlements.current, 42);
    // `whenComplete` precedes the caller's finally/settlement continuations.
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> quiet(int wireCount) async {
    await Future<void>.delayed(_retryWindow);
    expect(exchanges.length, wireCount);
  }
}

void main() {
  test('same-revision replacement data survives last hydration release',
      () async {
    final f = _Fixture();
    f.retain();
    (await f.nextAnalysis()).settle(_analysis());
    await f.settled();
    expect(f.cached?.effectiveTiming.bpm?.value, 120);

    final refresh = f.store.refreshAuthoritatively(f.track);
    (await f.nextAnalysis()).settle(_analysis(bpm: 125, detailed: false));
    final latest = await refresh;
    await f.settled();
    expect(latest.effectiveTiming.bpm?.value, 125);
    expect(f.cached, same(latest));
    f.store.clearDefault();
    expect(f.cached?.summary?.waveform, isNull);
    expect(f.cached?.effectiveTiming.bpm?.value, 125);
    expect(f.exchanges.length, 2);
  });

  group('entered hydration auth custody', () {
    test('401 rotation preserves scope and same-generation backoff', () async {
      final f = _Fixture();
      final auth = f.storage.captureSession();
      f.retain();
      final initial = await f.nextAnalysis();
      expect(f.api.acceptsAuthSession(auth), isTrue);
      f.retain();
      await f.quiet(1); // Same track/root while entered does not duplicate GET.
      initial.settle({}, 401);
      final refresh = await f.next('POST', '/auth/refresh', null);
      expect(refresh.body, {'refreshToken': 'old-refresh'});
      refresh.settle({
        'access_token': 'rotated',
        'refresh_token': 'rotated-refresh',
      });
      final replay = await f.nextAnalysis('rotated');
      expect(f.storage.sessionEpoch, auth.epoch);
      expect(f.api.acceptsAuthSession(auth), isTrue);
      replay.settle({}, 503);
      await f.settled();
      expect(f.publications, 0);
      (await f.nextAnalysis('rotated')).settle(_analysis());
      await f.settled();
      expect(f.publications, 1);
      expect(f.cached?.summary?.waveform?.peaks, [0.2, 0.8]);
      await f.quiet(4);
    });

    test('unchanged current scope retains the four-transport-attempt cap',
        () async {
      final f = _Fixture();
      final auth = f.storage.captureSession();
      f.retain();
      for (var i = 0; i < 4; i++) {
        (await f.nextAnalysis()).settle({}, 503);
        await f.settled();
        expect(f.api.acceptsAuthSession(auth), isTrue);
      }
      await f.quiet(4);
      expect(f.publications, 0);
    });

    test('failed 401 refresh retires old scope, not a current rotation',
        () async {
      final f = _Fixture();
      final auth = f.storage.captureSession();
      f.retain();
      (await f.nextAnalysis()).settle({}, 401);
      final refresh = await f.next('POST', '/auth/refresh', null);
      expect(refresh.body, {'refreshToken': 'old-refresh'});
      refresh.settle({}, 401);
      await f.settled();
      expect(f.api.acceptsAuthSession(auth), isFalse);
      expect(f.storage.sessionEpoch, isNot(auth.epoch));
      expect(await f.storage.getAccessToken(), isNull);
      await f.quiet(2);
      expect(f.publications, 0);
      expect(f.cached, isNull);
    });

    test('a second 401 is terminal even with a current rotated scope',
        () async {
      final f = _Fixture();
      final auth = f.storage.captureSession();
      f.retain();
      (await f.nextAnalysis()).settle({}, 401);
      (await f.next('POST', '/auth/refresh', null)).settle({
        'access_token': 'rotated',
        'refresh_token': 'rotated-refresh',
      });
      (await f.nextAnalysis('rotated')).settle({}, 401);
      await f.settled();
      expect(f.api.acceptsAuthSession(auth), isTrue);
      await f.quiet(3);
      expect(f.publications, 0);
    });

    for (final status in [200, 503]) {
      test('changed account ignores late $status at the same generation',
          () async {
        final f = _Fixture();
        final auth = f.storage.captureSession();
        f.retain();
        final initial = await f.nextAnalysis();
        // Leave the only claim intact. No generation change will excuse an
        // old completion or auto-authorize a GET under the new credentials.
        await f.storage
            .saveTokens(accessToken: 'other', refreshToken: 'other-refresh');
        expect(f.api.acceptsAuthSession(auth), isFalse);
        expect(f.storage.sessionEpoch, isNot(auth.epoch));
        initial.settle(status == 200 ? _analysis() : {}, status);
        await f.settled();
        await f.quiet(1);
        expect(f.publications, 0);
        expect(f.cached, isNull);
        f.store.clearDefault();
        f.retain(); // A new claim can request the track under the new scope.
        (await f.nextAnalysis('other')).settle(_analysis(bpm: 125));
        await f.settled();
        expect(f.publications, 1);
        expect(f.cached?.effectiveTiming.bpm?.value, 125);
      });
    }

    test('same-account release and reacquire wait for the entered request',
        () async {
      final f = _Fixture();
      final auth = f.storage.captureSession();
      f.retain();
      final initial = await f.nextAnalysis();
      f.store.clearDefault();
      f.retain();
      await f.quiet(1);
      initial.settle(_analysis(bpm: 99));
      await f.settled();
      expect(f.api.acceptsAuthSession(auth), isTrue);
      expect(f.publications, 0);
      expect(f.cached, isNull);
      (await f.nextAnalysis()).settle(_analysis());
      await f.settled();
      expect(f.publications, 1);
      expect(f.cached?.effectiveTiming.bpm?.value, 120);
      await f.quiet(2);
    });

    for (final retirement in ['release', 'dispose']) {
      test('$retirement stops retry after an entered transient error',
          () async {
        final f = _Fixture();
        f.retain();
        final initial = await f.nextAnalysis();
        if (retirement == 'release') {
          f.store.clearDefault();
        } else {
          f.store.dispose();
        }
        initial.settle({}, 503);
        await f.settled();
        await f.quiet(1);
        expect(f.publications, 0);
      });
    }
  });
}
