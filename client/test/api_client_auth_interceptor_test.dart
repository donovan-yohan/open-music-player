import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/core/storage/token_storage_backend.dart';

void main() {
  for (final joinedDirectRefresh in [false, true]) {
    test(
        'guarded refresh retired before wire ${joinedDirectRefresh ? 'releases a direct joiner' : 'keeps credentials'}',
        () async {
      final tokens = _MemoryTokenStorage(
          accessToken: 'fixture-a', refreshToken: 'fixture-r');
      final storage = SecureStorage(tokenStorage: tokens);
      final scope = storage.captureSession();
      final entered = Completer<void>(), release = Completer<void>();
      var current = true;
      final guardedRefreshesOnWire = <bool>[];
      const guardedFixture = 'fixtureHeldGuardedRefresh';
      final adapter = _DioAdapter((options) {
        if (options.uri.path.endsWith('/playback/urls')) {
          return const _JsonReply({'code': 'UNAUTHORIZED'}, 401);
        }
        expect(options.uri.path, endsWith('/auth/refresh'));
        guardedRefreshesOnWire.add(options.extra[guardedFixture] == true);
        expect(options.data, {'refreshToken': 'fixture-r'});
        return const _JsonReply({
          'accessToken': 'fresh-a',
          'refreshToken': 'fresh-r',
        });
      });
      final dio = Dio()..httpClientAdapter = adapter;
      final api = ApiClient(storage: storage, dio: dio);
      dio.interceptors
          .add(InterceptorsWrapper(onRequest: (options, handler) async {
        if (options.uri.path.endsWith('/auth/refresh') &&
            !entered.isCompleted) {
          // The refresh passed the 401 handler and token read, but hasn't hit
          // the production _SessionGuardAdapter yet.
          options.extra[guardedFixture] = true;
          entered.complete();
          await release.future;
        }
        handler.next(options);
      }));
      final signer = api.sessionRequest(scope, '/playback/urls',
          method: 'POST', stillCurrent: () => current, guardAuthRefresh: true);
      final observed = expectLater(
          signer,
          throwsA(isA<DioException>()
              .having((error) => error.response?.statusCode, 'status', 401)
              .having(
                  ApiClient.failedRefreshRetirementFor, 'retirement', isNull)));
      Future<bool>? direct;
      try {
        await entered.future.timeout(const Duration(seconds: 5));
        expect(adapter.requests, [endsWith('/playback/urls')]);
        current = false;
        if (joinedDirectRefresh) direct = api.refreshSession();
      } finally {
        release.complete();
        await observed;
      }
      if (direct != null) expect(await direct, isTrue);
      expect(adapter.requests, [
        endsWith('/playback/urls'),
        if (joinedDirectRefresh) endsWith('/auth/refresh')
      ]);
      expect(guardedRefreshesOnWire, [if (joinedDirectRefresh) false]);
      expect(scope.isCurrent, isTrue);
      expect(tokens.accessToken, joinedDirectRefresh ? 'fresh-a' : 'fixture-a');
      expect(
          tokens.refreshToken, joinedDirectRefresh ? 'fresh-r' : 'fixture-r');
    });
  }

  test('does not refresh or retry auth endpoint 401 responses', () async {
    final storage = _MemoryTokenStorage(
      accessToken: 'expired-access-token',
      refreshToken: 'valid-refresh-token',
    );
    final adapter = _DioAdapter((options) {
      if (options.uri.path.endsWith('/auth/login')) {
        return const _JsonReply({
          'error': {'message': 'invalid email or password'},
        }, 401);
      }
      if (options.uri.path.endsWith('/auth/refresh')) {
        return const _JsonReply({
          'accessToken': 'fresh-access-token',
          'refreshToken': 'fresh-refresh-token',
        });
      }
      fail('unexpected request to ${options.uri.path}');
    });
    final api = _apiClient(storage: storage, adapter: adapter);

    await expectLater(
      api.post(
        '/auth/login',
        data: {'email': 'user@example.com', 'password': 'wrong-password'},
      ),
      throwsA(isA<DioException>()),
    );

    expect(
      adapter.requests.where((path) => path.endsWith('/auth/login')),
      hasLength(1),
    );
    expect(
      adapter.requests.where((path) => path.endsWith('/auth/refresh')),
      isEmpty,
    );
  });

  test(
    'sends the access token to logout without refreshing a logout 401',
    () async {
      final storage = _MemoryTokenStorage(
        accessToken: 'expired-access-token',
        refreshToken: 'valid-refresh-token',
      );
      final adapter = _DioAdapter((options) {
        if (options.uri.path.endsWith('/auth/logout')) {
          expect(
            options.headers['Authorization'],
            'Bearer expired-access-token',
          );
          return const _JsonReply({
            'error': {'message': 'not authenticated'},
          }, 401);
        }
        if (options.uri.path.endsWith('/auth/refresh')) {
          fail('logout 401s should not refresh');
        }
        fail('unexpected request to ${options.uri.path}');
      });
      final api = _apiClient(storage: storage, adapter: adapter);

      await expectLater(api.post('/auth/logout'), throwsA(isA<DioException>()));

      expect(
        adapter.requests.where((path) => path.endsWith('/auth/logout')),
        hasLength(1),
      );
      expect(
        adapter.requests.where((path) => path.endsWith('/auth/refresh')),
        isEmpty,
      );
    },
  );

  test(
    'refreshes a non-auth 401 once and retries with the fresh access token',
    () async {
      final storage = _MemoryTokenStorage(
        accessToken: 'expired-access-token',
        refreshToken: 'valid-refresh-token',
      );
      var libraryAttempts = 0;
      final seenAuthorizationHeaders = <String?>[];
      final adapter = _DioAdapter((options) {
        if (options.uri.path.endsWith('/library')) {
          libraryAttempts += 1;
          seenAuthorizationHeaders.add(
            options.headers['Authorization'] as String?,
          );
          if (libraryAttempts == 1) {
            return const _JsonReply({
              'error': {'message': 'expired token'},
            }, 401);
          }
          return const _JsonReply({'tracks': []});
        }
        if (options.uri.path.endsWith('/auth/refresh')) {
          expect(options.data, {'refreshToken': 'valid-refresh-token'});
          return const _JsonReply({
            'accessToken': 'fresh-access-token',
            'refreshToken': 'fresh-refresh-token',
          });
        }
        fail('unexpected request to ${options.uri.path}');
      });
      final api = _apiClient(storage: storage, adapter: adapter);

      final response = await api.get('/library');

      expect(response.statusCode, 200);
      expect(libraryAttempts, 2);
      expect(seenAuthorizationHeaders, [
        'Bearer expired-access-token',
        'Bearer fresh-access-token',
      ]);
      expect(storage.accessToken, 'fresh-access-token');
      expect(storage.refreshToken, 'fresh-refresh-token');
      expect(
        adapter.requests.where((path) => path.endsWith('/auth/refresh')),
        hasLength(1),
      );
    },
  );

  test('preserves custom headers across an auth refresh retry', () async {
    final storage = _MemoryTokenStorage(
      accessToken: 'expired-access-token',
      refreshToken: 'valid-refresh-token',
    );
    var researchAttempts = 0;
    final seenHeaders = <Map<String, dynamic>>[];
    final adapter = _DioAdapter((options) {
      if (options.uri.path.endsWith('/research-jobs')) {
        researchAttempts += 1;
        seenHeaders.add(Map<String, dynamic>.from(options.headers));
        if (researchAttempts == 1) {
          return const _JsonReply({
            'error': {'message': 'expired token'},
          }, 401);
        }
        return const _JsonReply({'ok': true}, 201);
      }
      if (options.uri.path.endsWith('/auth/refresh')) {
        return const _JsonReply({
          'accessToken': 'fresh-access-token',
          'refreshToken': 'fresh-refresh-token',
        });
      }
      fail('unexpected request to ${options.uri.path}');
    });
    final api = _apiClient(storage: storage, adapter: adapter);

    final response = await api.post<Map<String, dynamic>>(
      '/research-jobs',
      headers: {
        'Idempotency-Key': 'research-create-1',
        'X-OMP-Test': 'kept',
      },
      data: {'query': 'find shelter'},
    );

    expect(response.statusCode, 201);
    expect(researchAttempts, 2);
    expect(
      seenHeaders.map((headers) => headers['Idempotency-Key']),
      everyElement('research-create-1'),
    );
    expect(
      seenHeaders.map((headers) => headers['X-OMP-Test']),
      everyElement('kept'),
    );
    expect(seenHeaders.map((headers) => headers['Authorization']), [
      'Bearer expired-access-token',
      'Bearer fresh-access-token',
    ]);
  });

  test('failed refresh receipt belongs to the rejected epoch and expires',
      () async {
    final tokens = _MemoryTokenStorage(
      accessToken: 'expired-access-token',
      refreshToken: 'revoked-refresh-token',
    );
    final storage = SecureStorage(tokenStorage: tokens);
    final adapter = _DioAdapter((options) {
      if (options.uri.path.endsWith('/library')) {
        return const _JsonReply({'message': 'expired access token'}, 401);
      }
      if (options.uri.path.endsWith('/auth/refresh')) {
        expect(options.data, {'refreshToken': 'revoked-refresh-token'});
        return const _JsonReply({'message': 'refresh refused'}, 401);
      }
      fail('unexpected request to ${options.uri.path}');
    });
    final api = _apiClient(storage: tokens, adapter: adapter);
    final original = api.captureAuthSession();
    expect(original.wasRetiredByFailedRefresh, isFalse);
    await expectLater(
      api.get('/library'),
      throwsA(isA<DioException>().having((error) => error.response?.statusCode,
          'status from original request', 401)),
    );
    expect(adapter.requests.map((path) => path.split('/').last),
        ['library', 'refresh']);
    expect(original.isCurrent, isFalse);
    expect(original.wasRetiredByFailedRefresh, isTrue);
    expect(api.captureAuthSession().wasRetiredByFailedRefresh, isFalse);
    expect(await storage.accessTokenFor(original), isNull);
    final newer = storage.beginAuthIntent();
    expect(original.wasRetiredByFailedRefresh, isFalse);
    expect(
        await storage.saveTokensForIntent(newer,
            accessToken: 'expired-access-token',
            refreshToken: 'revoked-refresh-token'),
        isTrue);
    expect(original.wasRetiredByFailedRefresh, isFalse);
    expect(newer.wasRetiredByFailedRefresh, isFalse);
    expect(newer.isCurrent, isTrue);
  });

  test('coalesces concurrent non-auth 401 refresh attempts', () async {
    final storage = _MemoryTokenStorage(
      accessToken: 'expired-access-token',
      refreshToken: 'valid-refresh-token',
    );
    var libraryAttempts = 0;
    var refreshAttempts = 0;
    final seenAuthorizationHeaders = <String?>[];
    final adapter = _DioAdapter((options) async {
      if (options.uri.path.endsWith('/library')) {
        libraryAttempts += 1;
        seenAuthorizationHeaders.add(
          options.headers['Authorization'] as String?,
        );
        if (libraryAttempts <= 2) {
          return const _JsonReply({
            'error': {'message': 'expired token'},
          }, 401);
        }
        return const _JsonReply({'tracks': []});
      }
      if (options.uri.path.endsWith('/auth/refresh')) {
        refreshAttempts += 1;
        expect(options.data, {'refreshToken': 'valid-refresh-token'});
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return const _JsonReply({
          'accessToken': 'fresh-access-token',
          'refreshToken': 'fresh-refresh-token',
        });
      }
      fail('unexpected request to ${options.uri.path}');
    });
    final api = _apiClient(storage: storage, adapter: adapter);

    final responses = await Future.wait([
      api.get('/library'),
      api.get('/library'),
    ]);

    expect(responses.map((response) => response.statusCode), [200, 200]);
    expect(libraryAttempts, 4);
    expect(refreshAttempts, 1);
    expect(seenAuthorizationHeaders, [
      'Bearer expired-access-token',
      'Bearer expired-access-token',
      'Bearer fresh-access-token',
      'Bearer fresh-access-token',
    ]);
    expect(storage.accessToken, 'fresh-access-token');
    expect(storage.refreshToken, 'fresh-refresh-token');
    expect(
      adapter.requests.where((path) => path.endsWith('/auth/refresh')),
      hasLength(1),
    );
  });

  test(
    'does not clear tokens rotated by another refresh when stale refresh fails',
    () async {
      final storage = _MemoryTokenStorage(
        accessToken: 'expired-access-token',
        refreshToken: 'stale-refresh-token',
      );
      final adapter = _DioAdapter((options) async {
        if (options.uri.path.endsWith('/auth/refresh')) {
          expect(options.data, {'refreshToken': 'stale-refresh-token'});
          await storage.saveTokens(
            accessToken: 'fresh-access-token',
            refreshToken: 'fresh-refresh-token',
          );
          return const _JsonReply({
            'error': {'message': 'refresh token revoked'},
          }, 401);
        }
        fail('unexpected request to ${options.uri.path}');
      });
      final api = _apiClient(storage: storage, adapter: adapter);

      final refreshed = await api.refreshSession();

      expect(refreshed, isFalse);
      expect(storage.accessToken, 'fresh-access-token');
      expect(storage.refreshToken, 'fresh-refresh-token');
      expect(
        adapter.requests.where((path) => path.endsWith('/auth/refresh')),
        hasLength(1),
      );
    },
  );
}

ApiClient _apiClient({
  required _MemoryTokenStorage storage,
  required HttpClientAdapter adapter,
}) {
  return ApiClient(
    storage: SecureStorage(tokenStorage: storage),
    dio: Dio()..httpClientAdapter = adapter,
  );
}

class _MemoryTokenStorage implements TokenStorageBackend {
  _MemoryTokenStorage({this.accessToken, this.refreshToken});

  String? accessToken;
  String? refreshToken;
  bool biometricUnlockEnabled = false;

  @override
  Future<void> saveTokens({
    required String accessToken,
    required String refreshToken,
  }) async {
    this.accessToken = accessToken;
    this.refreshToken = refreshToken;
  }

  @override
  Future<String?> getAccessToken() async => accessToken;

  @override
  Future<String?> getRefreshToken() async => refreshToken;

  @override
  Future<void> clearTokens() async {
    accessToken = null;
    refreshToken = null;
    biometricUnlockEnabled = false;
  }

  @override
  Future<bool> hasTokens() async {
    return refreshToken != null && refreshToken!.isNotEmpty;
  }

  @override
  Future<void> setBiometricUnlockEnabled(bool enabled) async {
    biometricUnlockEnabled = enabled;
  }

  @override
  Future<bool> isBiometricUnlockEnabled() async {
    return biometricUnlockEnabled;
  }
}

class _JsonReply {
  const _JsonReply(this.body, [this.statusCode = 200]);

  final Map<String, dynamic> body;
  final int statusCode;
}

class _DioAdapter implements HttpClientAdapter {
  _DioAdapter(this.responder);

  final FutureOr<_JsonReply> Function(RequestOptions options) responder;
  final List<String> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options.uri.path);
    final reply = await responder(options);
    return ResponseBody.fromString(
      jsonEncode(reply.body),
      reply.statusCode,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
