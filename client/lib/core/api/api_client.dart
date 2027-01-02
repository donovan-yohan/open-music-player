import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'api_endpoint.dart';
import 'catalog_fetch.dart'
    if (dart.library.js_interop) 'catalog_fetch_web.dart';
import '../auth/auth_tokens.dart';
import '../discovery/discovery_models.dart';
import '../storage/secure_storage.dart';
import '../../models/mix_plan.dart';
import '../../models/nearby_tracks.dart';
import '../../models/queue_state.dart';
import '../../models/track_analysis.dart';

class ApiClient {
  static String get baseUrl => ApiEndpoint.baseUrl;
  static String validateBaseUrl(String value) => ApiEndpoint.validate(value);

  final Dio _dio;
  final SecureStorage _storage;
  static const _logoutIntentKey = 'logoutAuthIntent';
  static const _scopeKey = 'capturedAuthSession';
  static const _catalogKey = 'catalogSameOrigin';
  static const _wireSettledKey = 'authWireSettled';
  static final _scopeZoneKey = Object();
  static final _failedRefreshRetirements = Expando<AuthSessionScope>();

  /// Read-only feedback custody for this particular failed request. A 401
  /// arriving after another request already retired the scope has no receipt.
  static AuthSessionScope? failedRefreshRetirementFor(DioException error) =>
      _failedRefreshRetirements[error];

  AuthSessionScope captureAuthSession() => _storage.captureSession();

  /// The scope this request would normally inherit, including an outer owner.
  AuthSessionScope captureRequestAuthSession() =>
      Zone.current[_scopeZoneKey] as AuthSessionScope? ?? captureAuthSession();
  Listenable get authSessionChanges => _storage.sessionChanges;
  bool acceptsAuthSession(AuthSessionScope scope) => _storage.accepts(scope);

  /// Captures before async data preparation. Every send/retry retains this scope.
  Future<T> inAuthSession<T>(
      AuthSessionScope scope, Future<T> Function() action) {
    return runZoned(action, zoneValues: {_scopeZoneKey: scope});
  }

  static const _dispatchGuardKey = 'authSessionDispatchGuard';
  static const _guardAuthRefreshKey = 'guardAuthRefresh';

  /// Opt in with [guardAuthRefresh] only when [stillCurrent] also owns
  /// admission of new refresh work; a sent refresh settles under auth scope.
  Future<Response<T>> sessionRequest<T>(AuthSessionScope scope, String path,
      {required String method,
      Object? data,
      Map<String, dynamic>? queryParameters,
      CancelToken? cancelToken,
      ResponseType? responseType,
      Duration? receiveTimeout,
      bool? followRedirects,
      bool Function()? stillCurrent,
      bool guardAuthRefresh = false,
      bool catalogRequest = false,
      bool boundedStream = false,
      bool readRefusals = false,
      bool retryAuthentication = true}) async {
    assert(!guardAuthRefresh || stillCurrent != null);
    final wire = _WireLifetime();
    if (boundedStream) {
      assert(responseType == ResponseType.stream && cancelToken != null);
      wire.window = _StreamWindow(cancelToken!);
    }
    final extra = <String, dynamic>{
      _scopeKey: scope,
      _wireSettledKey: wire,
      if (catalogRequest) _catalogKey: true,
      if (stillCurrent != null) _dispatchGuardKey: stillCurrent,
      if (guardAuthRefresh) _guardAuthRefreshKey: true,
      if (!retryAuthentication) _authRetryExtraKey: true,
    };
    try {
      final response = await _dio.request<T>(path,
          data: data,
          queryParameters: queryParameters,
          cancelToken: cancelToken,
          options: Options(
              method: method,
              responseType: responseType,
              receiveTimeout: receiveTimeout,
              headers: boundedStream ? {'Accept-Encoding': 'identity'} : null,
              followRedirects: catalogRequest ? false : followRedirects,
              receiveDataWhenStatusError: catalogRequest ? false : null,
              // The caller reads why a request was refused. A 401 still goes
              // to the interceptor, which alone may refresh the session.
              validateStatus: readRefusals
                  ? (status) => status != null && status != 401
                  : catalogRequest &&
                          ((method == 'GET' &&
                                  (path == '/catalog/search' ||
                                      path == '/catalog/releases')) ||
                              (method == 'POST' &&
                                  path == '/radio/recommendations' &&
                                  data is Map &&
                                  data['sources'] == 'catalog'))
                      ? (status) => status == 200 || status == 404
                      : null,
              extra: extra));
      if (wire.window case final window?) {
        final body = response.data as ResponseBody;
        body.stream = window.consume(body.stream);
      }
      return response;
    } finally {
      // Dio may complete cancellation before its adapter actually settles.
      // The shared mutable extra is copied by Dio; use a stable barrier holder.
      await wire.settled;
    }
  }

  static const _authRetryExtraKey = 'authRetryAttempted';
  static const _authRefreshBypassPaths = {
    '/auth/login',
    '/auth/register',
    '/auth/refresh',
    '/auth/logout',
  };
  static const _anonymousAuthPaths = {
    '/auth/login',
    '/auth/register',
    '/auth/refresh',
  };

  ApiClient({SecureStorage? storage, Dio? dio})
      : _storage = storage ?? SecureStorage(),
        _dio = dio ?? Dio() {
    _dio.httpClientAdapter =
        _SessionGuardAdapter(_dio.httpClientAdapter, _storage);
    _dio.options.baseUrl = baseUrl;
    _dio.options.connectTimeout = const Duration(seconds: 10);
    _dio.options.receiveTimeout = const Duration(seconds: 10);
    _dio.options.headers['Content-Type'] = 'application/json';

    _dio.interceptors.add(
      InterceptorsWrapper(onRequest: _onRequest, onError: _onError),
    );
  }

  Future<void> _onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    final logoutIntent = options.extra[_logoutIntentKey] as AuthSessionScope?;
    if (logoutIntent != null && _matchesAnyPath(options, {'/auth/logout'})) {
      final token = await _storage.getAccessToken();
      if (!_storage.ownsIntent(logoutIntent)) {
        return handler.reject(DioException(
            requestOptions: options,
            type: DioExceptionType.cancel,
            message: 'Logout superseded'));
      }
      options.headers.remove('Authorization');
      if (token != null && token.isNotEmpty) {
        options.headers['Authorization'] = 'Bearer $token';
      }
    } else if (!_matchesAnyPath(options, _anonymousAuthPaths)) {
      final scope = options.extra[_scopeKey] as AuthSessionScope? ??
          Zone.current[_scopeZoneKey] as AuthSessionScope? ??
          captureAuthSession();
      options.extra[_scopeKey] = scope;
      final token = await _storage.accessTokenFor(scope);
      if (!_storage.accepts(scope) ||
          (options.extra[_catalogKey] == true &&
              (token == null || token.isEmpty))) {
        return handler.reject(DioException(
            requestOptions: options,
            type: DioExceptionType.cancel,
            message: 'Authentication session changed'));
      }
      options.headers.remove('Authorization');
      if (token != null && token.isNotEmpty) {
        options.headers['Authorization'] = 'Bearer $token';
      }
    }
    handler.next(options);
  }

  Future<void> _onError(
    DioException error,
    ErrorInterceptorHandler handler,
  ) async {
    final requestOptions = error.requestOptions;
    final shouldRefresh = error.response?.statusCode == 401 &&
        !_isAuthEndpoint(requestOptions) &&
        requestOptions.extra[_authRetryExtraKey] != true;

    final scope = requestOptions.extra[_scopeKey] as AuthSessionScope?;
    final canStart = requestOptions.extra[_guardAuthRefreshKey] == true
        ? requestOptions.extra[_dispatchGuardKey] as bool Function()?
        : null;
    if (shouldRefresh &&
        scope != null &&
        _storage.accepts(scope) &&
        (canStart?.call() ?? true)) {
      final refreshed = await _refreshFor(scope, canStart: canStart);
      if (!refreshed && scope.wasRetiredByFailedRefresh) {
        _failedRefreshRetirements[error] = scope;
      }
      if (refreshed && _storage.accepts(scope) && (canStart?.call() ?? true)) {
        try {
          requestOptions.extra[_authRetryExtraKey] = true;
          return handler.resolve(await _dio.fetch(requestOptions));
        } on DioException catch (retryError) {
          return handler.next(retryError);
        }
      }
    }
    handler.next(error);
  }

  Future<void> logoutForIntent(AuthSessionScope intent) async {
    await _dio.post('/auth/logout',
        options: Options(extra: {_logoutIntentKey: intent}));
  }

  Future<bool> refreshSession() => _refreshFor(captureAuthSession());

  Future<bool> _refreshFor(AuthSessionScope scope,
          {bool Function()? canStart}) =>
      _storage.refreshSession(scope, (refreshToken) async {
        var refusedBeforeDispatch = false;
        bool checkDispatch() {
          refusedBeforeDispatch = !canStart!();
          return !refusedBeforeDispatch;
        }

        final Response<dynamic> response;
        try {
          response = await _dio.post('/auth/refresh',
              data: refreshTokenPayload(refreshToken),
              options: Options(extra: {
                _scopeKey: scope,
                if (canStart != null) _dispatchGuardKey: checkDispatch,
              }));
        } on DioException {
          if (refusedBeforeDispatch) throw const AuthRefreshNotDispatched();
          rethrow;
        }
        if (response.statusCode != 200) return null;
        final tokens = parseAuthTokens(response.data);
        return (
          accessToken: tokens.accessToken,
          refreshToken: tokens.refreshToken
        );
      }, canStart: canStart);

  bool _isAuthEndpoint(RequestOptions options) {
    return _matchesAnyPath(options, _authRefreshBypassPaths);
  }

  bool _matchesAnyPath(RequestOptions options, Set<String> paths) {
    final uriPath = options.uri.path;
    final rawPath = Uri.tryParse(options.path)?.path ?? options.path;
    return paths.any(
      (path) => uriPath.endsWith(path) || rawPath.endsWith(path),
    );
  }

  Future<Response<T>> get<T>(
    String path, {
    Map<String, dynamic>? queryParameters,
    Map<String, dynamic>? headers,
    Duration? receiveTimeout,
  }) {
    return _dio.get<T>(
      path,
      queryParameters: queryParameters,
      options: Options(
          headers: headers,
          receiveTimeout: receiveTimeout,
          extra: {
            _scopeKey: Zone.current[_scopeZoneKey] ?? captureAuthSession()
          }),
    );
  }

  Future<Response<T>> post<T>(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Map<String, dynamic>? headers,
    Duration? receiveTimeout,
  }) {
    return _dio.post<T>(
      path,
      data: data,
      queryParameters: queryParameters,
      options: Options(
          headers: headers,
          receiveTimeout: receiveTimeout,
          extra: {
            _scopeKey: Zone.current[_scopeZoneKey] ?? captureAuthSession()
          }),
    );
  }

  Future<Response<T>> put<T>(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Map<String, dynamic>? headers,
  }) {
    return _dio.put<T>(
      path,
      data: data,
      queryParameters: queryParameters,
      options: Options(headers: headers, extra: {
        _scopeKey: Zone.current[_scopeZoneKey] ?? captureAuthSession()
      }),
    );
  }

  Future<Response<T>> delete<T>(
    String path, {
    Map<String, dynamic>? queryParameters,
    Map<String, dynamic>? headers,
  }) {
    return _dio.delete<T>(
      path,
      queryParameters: queryParameters,
      options: Options(headers: headers, extra: {
        _scopeKey: Zone.current[_scopeZoneKey] ?? captureAuthSession()
      }),
    );
  }

  Future<Response<T>> _patch<T>(String path, {Object? data}) =>
      _dio.patch<T>(path,
          data: data,
          options: Options(extra: {
            _scopeKey: Zone.current[_scopeZoneKey] ?? captureAuthSession()
          }));

  // ---------------------------------------------------------------------------
  // Queue + mix-plan operations
  //
  // Migrated from the standalone `package:http` queue client so the whole app
  // shares one client — meaning the Bearer attach + refresh-on-401 rotation in
  // the interceptor above now covers queue and mix-plan calls too. Endpoint
  // paths, request bodies, accepted status codes, and response parsing are
  // preserved exactly; a failed (non-2xx) request surfaces the same
  // [ApiException] the queue client used to throw.
  // ---------------------------------------------------------------------------

  Future<QueueState> getQueue() async {
    try {
      final response = await get('/queue');
      return QueueState.fromJson(_asMap(response.data));
    } on DioException catch (e) {
      final data = e.response?.data;
      final body = data is Map ? Map<String, dynamic>.from(data) : null;
      final error = body?['error'];
      final errorMap = error is Map
          ? Map<String, dynamic>.from(error)
          : const <String, dynamic>{};
      throw ApiException(
        'Failed to get queue',
        _statusCodeOf(e),
        errorCode: (errorMap['code'] ?? body?['code']) as String?,
      );
    }
  }

  Future<QueueState> addToQueue({
    required List<String> trackIds,
    String position = 'last',
  }) async {
    if (trackIds.isEmpty) {
      throw ApiException('No track IDs supplied', 400);
    }

    final parsedTrackIds = <int>[];
    for (final trackId in trackIds) {
      final parsedTrackId = int.tryParse(trackId);
      if (parsedTrackId == null) {
        throw ApiException('Track ID must be numeric', 400);
      }
      parsedTrackIds.add(parsedTrackId);
    }

    final scope = Zone.current[_scopeZoneKey] as AuthSessionScope? ??
        captureAuthSession();
    QueueState? latest;
    for (var i = 0; i < parsedTrackIds.length; i++) {
      try {
        final response = await inAuthSession(
            scope,
            () => post(
                  '/queue/items',
                  data: {
                    'trackId': parsedTrackIds[i],
                    'position': i == 0 ? position : 'last',
                  },
                ));
        latest = QueueState.fromJson(_asMap(response.data));
      } on DioException catch (e) {
        throw ApiException('Failed to add to queue', _statusCodeOf(e));
      }
    }

    return latest!;
  }

  Future<SourceSelectionDecision> createSourceSelection({
    required String sessionId,
    required String candidateId,
    required SourceSelectionAction action,
    String? reason,
  }) async {
    try {
      final response = await post(
        '/source-selections',
        data: {
          'sessionId': sessionId,
          'candidateId': candidateId,
          'action': action.jsonValue,
          if (reason != null && reason.trim().isNotEmpty)
            'reason': reason.trim(),
        },
      );
      return SourceSelectionDecision.fromJson(_asMap(response.data));
    } on DioException catch (e) {
      throw ApiException('Failed to save source selection', _statusCodeOf(e));
    }
  }

  Future<SourceSelectionListResponse> listSourceSelections({
    int limit = 20,
    int offset = 0,
  }) async {
    try {
      final response = await get(
        '/source-selections',
        queryParameters: {'limit': limit, 'offset': offset},
      );
      return SourceSelectionListResponse.fromJson(_asMap(response.data));
    } on DioException catch (e) {
      throw ApiException('Failed to load source selections', _statusCodeOf(e));
    }
  }

  Future<SourceSelectionDecision> getSourceSelection(String id) async {
    try {
      final response = await get(
        '/source-selections/${Uri.encodeComponent(id)}',
      );
      return SourceSelectionDecision.fromJson(_asMap(response.data));
    } on DioException catch (e) {
      throw ApiException('Failed to load source selection', _statusCodeOf(e));
    }
  }

  /// Queues a chosen source. [playlistId] hands the server the playlist the
  /// user picked for a result that is not in the library yet: the download job
  /// carries the target, and the track lands in the playlist when the download
  /// completes. The server rejects it alongside a library track id, which
  /// already has its own playlist endpoints.
  Future<SourceDecisionQueueResponse> addSourceDecisionToQueue({
    required String sourceDecisionId,
    String position = 'last',
    int? playlistId,
  }) async {
    try {
      final response = await post(
        '/queue/items',
        data: {
          'position': position,
          'sourceDecisionId': sourceDecisionId,
          if (playlistId != null) 'playlistId': playlistId,
        },
      );
      return SourceDecisionQueueResponse.fromJson(_asMap(response.data));
    } on DioException catch (e) {
      // Carries the server's error code through so a rejected playlist target
      // can be told apart from a queue that is simply unavailable.
      throw _apiExceptionFrom(e, 'Failed to queue selected source');
    }
  }

  Future<DownloadJobResponse> createDownload({
    required String url,
    required String sourceType,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    try {
      final response = await post('/downloads',
          data: {'url': url, 'source_type': sourceType}).timeout(timeout);
      return DownloadJobResponse.fromJson(_asMap(response.data));
    } on TimeoutException {
      throw ApiException('Download request timeout', 408);
    } on DioException catch (e) {
      throw ApiException('Failed to add download to library', _statusCodeOf(e));
    }
  }

  Future<QueueState> removeQueueItem(String queueItemId) async {
    if (queueItemId.isEmpty) {
      throw ApiException('Queue item ID is required', 400);
    }

    try {
      final response = await delete(
        '/queue/items/${Uri.encodeComponent(queueItemId)}',
      );
      return QueueState.fromJson(_asMap(response.data));
    } on DioException catch (e) {
      throw ApiException('Failed to remove from queue', _statusCodeOf(e));
    }
  }

  Future<QueueState> retryQueueItem(String queueItemId) async {
    if (queueItemId.isEmpty) {
      throw ApiException('Queue item ID is required', 400);
    }

    try {
      final response = await post(
        '/queue/items/${Uri.encodeComponent(queueItemId)}/retry',
      );
      return QueueState.fromJson(_asMap(response.data));
    } on DioException catch (e) {
      throw ApiException('Failed to retry queue item', _statusCodeOf(e));
    }
  }

  Future<QueueState> reorderQueue({
    required String queueItemId,
    required int toPosition,
  }) async {
    if (queueItemId.isEmpty) {
      throw ApiException('Queue item ID is required', 400);
    }

    try {
      final response = await put(
        '/queue/reorder',
        data: {'queueItemId': queueItemId, 'toPosition': toPosition},
      );
      return QueueState.fromJson(_asMap(response.data));
    } on DioException catch (e) {
      throw ApiException('Failed to reorder queue', _statusCodeOf(e));
    }
  }

  Future<void> clearQueue() async {
    try {
      await delete('/queue');
    } on DioException catch (e) {
      throw ApiException('Failed to clear queue', _statusCodeOf(e));
    }
  }

  Future<TrackAnalysis> getTrackAnalysis(int trackId) async {
    if (trackId <= 0) {
      throw ApiException('Track ID must be positive', 400);
    }

    try {
      final response = await get('/tracks/$trackId/analysis');
      final data = _asMap(response.data);
      return TrackAnalysis.fromJson(
        status: data['status'],
        summary: data['summary'],
        effectiveTiming: data['effective_timing'] ?? data['effectiveTiming'],
        artifacts: data['artifacts'],
        overrides: data['overrides'],
        overridesPresent: data.containsKey('overrides'),
        updatedAt: data['updated_at'] ?? data['updatedAt'],
        overrideRevision: data['override_revision'] ?? data['overrideRevision'],
        overrideUpdatedAt:
            data['override_updated_at'] ?? data['overrideUpdatedAt'],
      );
    } on DioException catch (e) {
      throw _apiExceptionFrom(e, 'Failed to get track analysis');
    }
  }

  Future<TrackAnalysis> updateTrackAnalysisOverrides(
    int trackId,
    TrackAnalysisOverrides overrides, {
    int expectedRevision = 0,
  }) async {
    if (trackId <= 0) {
      throw ApiException('Track ID must be positive', 400);
    }

    try {
      final response = await _patch(
        '/tracks/$trackId/analysis/overrides',
        data: {
          'overrides': overrides.toJson(includeServerMetadata: false),
          'expected_revision': expectedRevision,
          if (overrides.timingMutation != AnalysisTimingMutation.preserve)
            'timing_mutation': overrides.timingMutation.wireValue,
        },
      );
      final data = _asMap(response.data);
      return TrackAnalysis.fromJson(
        status: data['status'],
        summary: data['summary'],
        effectiveTiming: data['effective_timing'] ?? data['effectiveTiming'],
        artifacts: data['artifacts'],
        overrides: data['overrides'],
        overridesPresent: data.containsKey('overrides'),
        updatedAt: data['updated_at'] ?? data['updatedAt'],
        overrideRevision: data['override_revision'] ?? data['overrideRevision'],
        overrideUpdatedAt:
            data['override_updated_at'] ?? data['overrideUpdatedAt'],
      );
    } on DioException catch (e) {
      // Carries the server's code through so an optimistic-concurrency
      // rejection (OVERRIDE_REVISION_CONFLICT) can be told apart from an
      // analyzer that is simply unavailable.
      throw _apiExceptionFrom(e, 'Failed to update track analysis overrides');
    }
  }

  Future<List<MixPlan>> listMixPlans({int limit = 50, int offset = 0}) async {
    try {
      final response = await get(
        '/mix-plans',
        queryParameters: {
          'limit': limit.toString(),
          'offset': offset.toString(),
        },
      );
      final data = _asMap(response.data);
      return (data['data'] as List? ?? const [])
          .map(
              (plan) => MixPlan.fromAuthoringJson(plan as Map<String, dynamic>))
          .toList();
    } on DioException catch (e) {
      throw ApiException('Failed to list mix plans', _statusCodeOf(e));
    }
  }

  Future<MixPlan> getMixPlan(String id) async {
    try {
      final response = await get<Map<String, dynamic>>(
        '/mix-plans/${Uri.encodeComponent(id)}',
      );
      return MixPlan.fromAuthoringJson(_asMap(response.data));
    } on DioException catch (e) {
      throw ApiException('Failed to get mix plan', _statusCodeOf(e));
    }
  }

  Future<MixPlan> createMixPlan({
    required String name,
    required List<MixPlanClip> clips,
  }) async {
    try {
      final response = await post(
        '/mix-plans',
        data: {
          'schemaVersion': 1,
          'name': name,
          'clips': clips.map((clip) => clip.toJson()).toList(),
        },
      );
      return MixPlan.fromAuthoringJson(_asMap(response.data));
    } on DioException catch (e) {
      throw ApiException('Failed to create mix plan', _statusCodeOf(e));
    }
  }

  Future<MixPlan> updateMixPlan({
    required String id,
    required int version,
    required String name,
    required List<MixPlanClip> clips,
  }) async {
    try {
      final response = await put(
        '/mix-plans/${Uri.encodeComponent(id)}',
        data: {
          'schemaVersion': 1,
          'name': name,
          'version': version,
          'clips': clips.map((clip) => clip.toJson()).toList(),
        },
      );
      return MixPlan.fromAuthoringJson(_asMap(response.data));
    } on DioException catch (e) {
      throw _apiExceptionFrom(e, 'Failed to update mix plan');
    }
  }

  /// Runs [request], converting a transport failure into an [ApiException]
  /// that carries the server's own error message when it sent one.
  ///
  /// The generic [get]/[post]/[put]/[delete] helpers throw the raw
  /// [DioException], which callers cannot render. Wrapping a request in this
  /// is how a deliberate, actionable server rejection ("mix plan is not
  /// linked to this playlist; reblend from the playlist first") reaches the
  /// user instead of a generic "try again".
  Future<T> withServerError<T>(
    String fallbackMessage,
    Future<T> Function() request,
  ) async {
    try {
      return await request();
    } on DioException catch (e) {
      throw _apiExceptionFrom(e, fallbackMessage);
    }
  }

  /// The [ApiException] for a failed request, preferring the server's own
  /// error body over [fallbackMessage].
  ///
  /// The API's error envelope is `{"code": ..., "message": ...}`, written
  /// either at the top level or nested under `error`; both spellings are
  /// read. A body that is missing, malformed, or carries a non-string message
  /// falls back so a transport failure never renders as a type error.
  ApiException _apiExceptionFrom(DioException error, String fallbackMessage) {
    final data = error.response?.data;
    final body = data is Map ? Map<String, dynamic>.from(data) : null;
    final nested = body?['error'];
    final errorMap = nested is Map
        ? Map<String, dynamic>.from(nested)
        : const <String, dynamic>{};
    final message = errorMap['message'] ?? body?['message'];
    final code = errorMap['code'] ?? body?['code'];
    return ApiException(
      message is String && message.isNotEmpty ? message : fallbackMessage,
      _statusCodeOf(error),
      errorCode: code is String ? code : null,
    );
  }

  /// GET /tracks/nearby — harmonically compatible tracks from the caller's own
  /// library. [tolerance] is absolute BPM (±), matching the server predicate.
  /// [orderByHistory] sends `order=history` (play-history affinity re-ranking);
  /// it is omitted otherwise so the server keeps its pure harmonic order.
  Future<NearbyTracksResult> getNearbyTracks({
    required double bpm,
    required String camelot,
    required double tolerance,
    bool orderByHistory = false,
  }) async {
    try {
      final response = await get(
        '/tracks/nearby',
        queryParameters: {
          'bpm': bpm.toString(),
          'camelot': camelot,
          'tolerance': tolerance.toString(),
          if (orderByHistory) 'order': 'history',
        },
      );
      return NearbyTracksResult.fromJson(_asMap(response.data));
    } on DioException catch (e) {
      throw ApiException('Failed to load nearby tracks', _statusCodeOf(e));
    }
  }

  int _statusCodeOf(DioException error) => error.response?.statusCode ?? 0;

  Map<String, dynamic> _asMap(dynamic data) {
    if (data is Map<String, dynamic>) return data;
    if (data is Map) return Map<String, dynamic>.from(data);
    throw ApiException('Unexpected response shape', 0);
  }
}

/// Last synchronous check at actual network dispatch (after async interceptors
/// and body transformation), including refresh and retries.
class _WireLifetime {
  Future<void>? settled;
  _StreamWindow? window;
}

// Dio's response stream can drain the adapter while a file write is pending.
// Admit one packet at the adapter and wait for the reader to ask for the next.
class _StreamWindow {
  _StreamWindow(this.cancel) {
    cancel.whenCancel.then((_) => _release());
  }
  final CancelToken cancel;
  Completer<void>? _ack;
  void _release() {
    _ack?.complete();
    _ack = null;
  }

  Stream<Uint8List> produce(Stream<Uint8List> source) async* {
    await for (final bytes in source) {
      if (cancel.isCancelled) return;
      if (bytes.isEmpty) continue;
      final ack = _ack = Completer<void>();
      yield bytes;
      await ack.future;
      if (cancel.isCancelled) return;
    }
  }

  Stream<Uint8List> consume(Stream<Uint8List> source) async* {
    await for (final bytes in source) {
      try {
        yield bytes;
      } finally {
        _release();
      }
    }
  }
}

class _SessionGuardAdapter implements HttpClientAdapter {
  _SessionGuardAdapter(this.inner, this.storage);
  final HttpClientAdapter inner;
  final SecureStorage storage;
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) {
    final anonymousLogin = options.uri.path.endsWith('/auth/login') ||
        options.uri.path.endsWith('/auth/register');
    final scope = anonymousLogin
        ? null
        : options.extra[ApiClient._scopeKey] as AuthSessionScope?;
    final intent =
        options.extra[ApiClient._logoutIntentKey] as AuthSessionScope?;
    final guard =
        options.extra[ApiClient._dispatchGuardKey] as bool Function()?;
    void verify() {
      if ((scope != null && !storage.accepts(scope)) ||
          (intent != null && !storage.ownsIntent(intent)) ||
          (guard != null && !guard())) {
        throw DioException(
            requestOptions: options,
            type: DioExceptionType.cancel,
            message: 'Authentication session changed before dispatch');
      }
    }

    verify();
    final pending = options.extra[ApiClient._catalogKey] == true
        ? fetchCatalog(inner, options, requestStream, cancelFuture, verify)
        : inner.fetch(options, requestStream, cancelFuture);
    final wire = options.extra[ApiClient._wireSettledKey];
    if (wire is _WireLifetime) {
      wire.settled =
          pending.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    }
    if (wire is _WireLifetime && wire.window != null) {
      return pending.then((body) {
        if (body.statusCode == 200) {
          body.stream = wire.window!.produce(body.stream);
        }
        return body;
      });
    }
    return pending;
  }

  @override
  void close({bool force = false}) => inner.close(force: force);
}

class DownloadJobResponse {
  final String jobId;
  final String status;

  const DownloadJobResponse({required this.jobId, required this.status});

  factory DownloadJobResponse.fromJson(Map<String, dynamic> json) {
    return DownloadJobResponse(
      jobId: json['job_id'] as String? ?? json['jobId'] as String? ?? '',
      status: json['status'] as String? ?? 'queued',
    );
  }
}

class ApiException implements Exception {
  final String message;
  final int statusCode;
  final String? errorCode;

  ApiException(this.message, this.statusCode, {this.errorCode});

  @override
  String toString() => '$message (status: $statusCode)';
}

/// Extracts the backend's actionable message from a failed API request.
///
/// The server returns `{"message": ...}` (or `{"error": ...}`) on failure; a
/// bare `DioException.toString()` buries that under transport boilerplate.
/// Shared so screens and modals cannot drift into different error text for the
/// same failure.
String apiErrorMessage(DioException error) {
  final data = error.response?.data;
  if (data is Map<String, dynamic>) {
    final message = data['message'] ?? data['error'];
    if (message is String && message.isNotEmpty) return message;
  }
  return error.message ?? 'server request failed';
}
