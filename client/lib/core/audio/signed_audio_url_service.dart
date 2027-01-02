import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../api/api_client.dart';
import '../storage/secure_storage.dart';
import 'audio_file_extension.dart';

const int defaultSignedAudioTtlSeconds = 5 * 60;
// Mirrors the /playback/urls endpoint's maxPlaybackURLBatch.
const int _maxPlaybackUrlBatch = 50;

typedef PlaybackUrlRequester = Future<Map<String, dynamic>> Function(
    Map<String, dynamic> body);

final _revisionPattern = RegExp(r'^[0-9a-f]{64}$');

/// No normalization: this opaque token is shared verbatim with the Go producer.
String? parsePlaybackRevision(Object? value) =>
    value is String && value.length == 64 && _revisionPattern.hasMatch(value)
        ? value
        : null;

/// A private-to-this-process remote source receipt. A descriptor parsed from
/// JSON alone, fixture requester or library metadata does not mint authority.
final class SignedAudioSourceBinding {
  const SignedAudioSourceBinding._(
      this.trackId, this.uri, this.sourceRevision, this.authScope);

  final int trackId;
  final Uri uri;
  final String sourceRevision;
  final AuthSessionScope authScope;
}

/// The exact remote URL issued for a requested track. This grants no byte,
/// cache, rendition, or native-route authority.
final class SignedAudioUrlIssuer {
  SignedAudioUrlIssuer._(this.trackId, this.url, this._scope, this._grantNow);
  final DateTime Function() _grantNow;

  final int trackId;
  final String url;
  final AuthSessionScope _scope;
  // Carry a stable callback identity across projections of this exact issue.
  late final bool Function() isCurrent = _isCurrent;
  bool _isCurrent() => _scope.isCurrent;
}

final _urlIssuers = Expando<SignedAudioUrlIssuer>();
final _sourceBindings = Expando<SignedAudioSourceBinding>();
final _cachedMp3Issuers = Expando<AuthSessionScope>();
final _singlePartETag = RegExp(r'^[0-9a-f]{32}$');
const _cachedQueueMp3MaxBytes = 32 * 1024 * 1024;

/// Checks the issuer of an existing local lease without renewing its URL.
bool isCachedMp3IssuingSessionCurrent(SignedAudioDescriptor descriptor) =>
    _cachedMp3Issuers[descriptor]?.isCurrent == true;

/// Only the authenticated signer can qualify cached MP3 bytes. An ETag is a
/// checksum candidate, not account or source authority.
bool hasIssuedCachedMp3Grant(SignedAudioDescriptor descriptor) =>
    isCachedMp3IssuingSessionCurrent(descriptor) && !descriptor.isExpired();

/// Cold DJ acquisition is narrower than an already-local cache read. Only
/// reuse an authenticated MP3 grant over HTTPS or local loopback storage.
bool hasIssuedColdQueueMp3Grant(SignedAudioDescriptor descriptor) {
  if (!hasIssuedCachedMp3Grant(descriptor)) return false;
  final uri = Uri.parse(descriptor.url); // Validated by the issuer below.
  return uri.isScheme('https') ||
      uri.isScheme('http') &&
          const {'127.0.0.1', 'localhost', '::1'}.contains(uri.host);
}

class SignedAudioDescriptor {
  final int trackId;
  final String url;
  final DateTime expiresAt;
  final String? contentType;
  final int? sizeBytes;
  final String? codec;
  final int? bitrateKbps;
  final int? sampleRateHz;
  final int? channels;
  final String? etag;
  final String? storageKeyVersion;
  final String? sourceRevision, librarySourceRevision, sourceSha256;
  final int? sourceDurationMs;
  SignedAudioSourceBinding? get sourceBinding => _sourceBindings[this];
  SignedAudioUrlIssuer? get issuer => _urlIssuers[this];

  const SignedAudioDescriptor({
    required this.trackId,
    required this.url,
    required this.expiresAt,
    this.contentType,
    this.sizeBytes,
    this.codec,
    this.bitrateKbps,
    this.sampleRateHz,
    this.channels,
    this.etag,
    this.storageKeyVersion,
    this.sourceRevision,
    this.librarySourceRevision,
    this.sourceSha256,
    this.sourceDurationMs,
  });

  factory SignedAudioDescriptor.fromJson(Map<String, dynamic> json) {
    final trackId = json['trackId'];
    final url = json['url'];
    final expiresAt = json['expiresAt'];

    if (trackId is! int ||
        url is! String ||
        url.isEmpty ||
        expiresAt is! String) {
      throw const SignedAudioUrlException(
        code: 'INVALID_DESCRIPTOR',
        message: 'Playback URL response was missing a usable signed URL.',
      );
    }

    return SignedAudioDescriptor(
      trackId: trackId,
      url: url,
      expiresAt: DateTime.parse(expiresAt).toUtc(),
      contentType: json['contentType'] as String?,
      sizeBytes: json['sizeBytes'] as int?,
      codec: json['codec'] as String?,
      bitrateKbps: json['bitrateKbps'] as int?,
      sampleRateHz: json['sampleRateHz'] as int?,
      channels: json['channels'] as int?,
      etag: json['etag'] as String?,
      storageKeyVersion: json['storageKeyVersion'] as String?,
      sourceRevision: parsePlaybackRevision(json['sourceRevision']),
      librarySourceRevision:
          parsePlaybackRevision(json['librarySourceRevision']),
      sourceSha256: json['sourceSha256'] as String?,
      sourceDurationMs: json['sourceDurationMs'] as int?,
    );
  }

  bool isExpired({DateTime? now}) {
    return !(now ?? issuer?._grantNow() ?? DateTime.now()).isBefore(expiresAt);
  }

  bool shouldRefreshSoon({
    DateTime? now,
    Duration threshold = const Duration(seconds: 60),
  }) {
    final current = now ?? issuer?._grantNow() ?? DateTime.now();
    return !current.add(threshold).isBefore(expiresAt);
  }
}

class SignedAudioUnavailable {
  final int trackId;
  final String code;
  final String message;

  const SignedAudioUnavailable({
    required this.trackId,
    required this.code,
    required this.message,
  });

  factory SignedAudioUnavailable.fromJson(Map<String, dynamic> json,
      {bool requireExplicitCode = false}) {
    if (requireExplicitCode &&
        (json['code'] is! String || (json['code'] as String).isEmpty)) {
      throw const SignedAudioUrlException(
        code: 'INVALID_UNAVAILABLE_ROW',
        message: 'Missing playback availability code.',
      );
    }
    return SignedAudioUnavailable(
      trackId: json['trackId'] as int,
      code: json['code'] as String? ?? 'AUDIO_UNAVAILABLE',
      message: json['message'] as String? ?? 'Audio is unavailable.',
    );
  }
}

class SignedAudioUrlResponse {
  final List<SignedAudioDescriptor> urls;
  final List<SignedAudioUnavailable> unavailable;

  const SignedAudioUrlResponse({required this.urls, required this.unavailable});

  factory SignedAudioUrlResponse.fromJson(Map<String, dynamic> json,
      {bool requireExplicitUnavailableCode = false}) {
    final urlsJson = json['urls'] as List<dynamic>? ?? const [];
    final unavailableJson = json['unavailable'] as List<dynamic>? ?? const [];

    return SignedAudioUrlResponse(
      urls: urlsJson
          .map(
            (item) =>
                SignedAudioDescriptor.fromJson(item as Map<String, dynamic>),
          )
          .toList(),
      unavailable: unavailableJson
          .map(
            (item) => SignedAudioUnavailable.fromJson(
                item as Map<String, dynamic>,
                requireExplicitCode: requireExplicitUnavailableCode),
          )
          .toList(),
    );
  }

  Map<int, SignedAudioDescriptor> get byTrackId => {
        for (final descriptor in urls) descriptor.trackId: descriptor,
      };
}

class SignedAudioUrlException implements Exception {
  final String code;
  final String message;
  final int? statusCode;
  final int? trackId;
  final AuthSessionScope? _failedRefreshScope;

  const SignedAudioUrlException({
    required this.code,
    required this.message,
    this.statusCode,
    this.trackId,
  }) : _failedRefreshScope = null;

  SignedAudioUrlException._fromDio(DioException error,
      {required this.code, required this.message})
      : statusCode = error.response?.statusCode,
        trackId = null,
        _failedRefreshScope = ApiClient.failedRefreshRetirementFor(error);

  /// The account has no such track. Of several that were asked for it does not
  /// say which. A proxy's own 404 is not this answer.
  bool get isTrackRefusal =>
      statusCode == 404 && code == 'TRACK_NOT_FOUND' && trackId == null;

  /// The account has [trackId], but the server has no audio for it.
  bool get isMissingAudio => _missingAudio.contains(code.toLowerCase());
  static const _missingAudio = {'audio_unavailable', 'artifact_missing'};

  /// Live feedback receipt: a newer auth intent can still invalidate it.
  bool get isFailedRefreshRetirement =>
      _failedRefreshScope?.wasRetiredByFailedRefresh ?? false;

  factory SignedAudioUrlException.fromDio(DioException error) {
    final data = error.response?.data;
    if (data is Map<String, dynamic>) {
      return SignedAudioUrlException._fromDio(
        error,
        code: data['code'] as String? ?? 'PLAYBACK_URL_REQUEST_FAILED',
        message:
            data['message'] as String? ?? 'Failed to request playback URL.',
      );
    }

    return SignedAudioUrlException._fromDio(
      error,
      code: 'PLAYBACK_URL_REQUEST_FAILED',
      message: error.message ?? 'Failed to request playback URL.',
    );
  }

  @override
  String toString() => 'SignedAudioUrlException($code): $message';
}

/// Locally classified ordinary-playlist failures, safe to show at the action.
final class PlaylistPlaybackUnavailable extends SignedAudioUrlException {
  const PlaylistPlaybackUnavailable.noPlayableTracks()
      : super(
          code: 'PLAYLIST_NO_PLAYABLE_TRACKS',
          message: 'No tracks in this playlist can play. Check your Library.',
        );

  const PlaylistPlaybackUnavailable.noPlayableTrackAtOrAfterSelection()
      : super(
          code: 'PLAYLIST_NO_PLAYABLE_SUCCESSOR',
          message: 'No tracks can play from here. Choose an earlier track.',
        );

  const PlaylistPlaybackUnavailable._checkLimit()
      : super(
          code: 'PLAYLIST_AVAILABILITY_CHECK_LIMIT',
          message: 'Could not check every track. Try Play again.',
        );
}

class SignedAudioUrlService {
  final ApiClient? _api;
  final PlaybackUrlRequester? _requester;
  final DateTime Function()? _batchNow;
  final DateTime Function() grantNow;
  final int defaultTtlSeconds;

  const SignedAudioUrlService(
    ApiClient api, {
    this.grantNow = DateTime.now,
    this.defaultTtlSeconds = defaultSignedAudioTtlSeconds,
  })  : _api = api,
        _requester = null,
        _batchNow = null;

  /// [batchNow] controls only the expiry checks in the batch collector.
  const SignedAudioUrlService.withRequester(
    PlaybackUrlRequester requester, {
    this.defaultTtlSeconds = defaultSignedAudioTtlSeconds,
    DateTime Function()? batchNow,
  })  : _api = null,
        grantNow = DateTime.now,
        _requester = requester,
        _batchNow = batchNow;

  /// Captures the auth owner across both attempts of an ordinary startup.
  AuthSessionScope? captureRequestScope() => _api?.captureRequestAuthSession();

  Future<SignedAudioUrlResponse> requestDescriptors(
    Iterable<int> trackIds, {
    int? ttlSeconds,
    bool Function()? stillCurrent,
    bool authored = false,
  }) =>
      _requestDescriptors(trackIds,
          ttlSeconds: ttlSeconds,
          stillCurrent: stillCurrent,
          authored: authored);

  /// A background metadata read must neither refresh credentials nor follow a
  /// redirect. It returns a revision receipt, not authorization to fetch audio.
  Future<SignedAudioSourceBinding?> discoverBinding(
      int trackId,
      AuthSessionScope scope,
      CancelToken cancel,
      bool Function() current) async {
    final issued = await _requestDescriptors([trackId],
        requestScope: scope,
        cancelToken: cancel,
        stillCurrent: current,
        passive: true);
    final descriptor = issued.urls.singleOrNull;
    if (!current() ||
        issued.unavailable.isNotEmpty ||
        descriptor == null ||
        descriptor.trackId != trackId ||
        descriptor.isExpired()) {
      return null;
    }
    return descriptor.sourceBinding;
  }

  Future<SignedAudioUrlResponse> _requestDescriptors(
    Iterable<int> trackIds, {
    int? ttlSeconds,
    bool Function()? stillCurrent,
    CancelToken? cancelToken,
    AuthSessionScope? requestScope,
    bool passive = false,
    bool guardAuthRefresh = false,
    bool authored = false,
  }) async {
    final normalizedIds = _normalizeTrackIds(trackIds);
    if (normalizedIds.isEmpty) {
      throw const SignedAudioUrlException(
        code: 'INVALID_TRACK_IDS',
        message: 'At least one track ID is required for playback URL issuance.',
      );
    }

    final body = <String, dynamic>{
      'trackIds': normalizedIds,
      'ttlSeconds': ttlSeconds ?? defaultTtlSeconds,
    };

    try {
      final api = _api;
      final scope = requestScope ?? api?.captureRequestAuthSession();
      final data = await _request(body, scope, stillCurrent, cancelToken,
          passive: passive, guardAuthRefresh: guardAuthRefresh);
      if (scope != null && !api!.acceptsAuthSession(scope)) {
        throw const SignedAudioUrlException(
          code: 'PLAYBACK_URL_REQUEST_RETIRED',
          message: 'Playback URL request is no longer current.',
        );
      }
      final response = SignedAudioUrlResponse.fromJson(data,
          requireExplicitUnavailableCode: authored);
      if (scope != null &&
          (requestScope == null || stillCurrent?.call() != false)) {
        for (final descriptor in response.urls) {
          final revision = descriptor.sourceRevision;
          final uri = Uri.tryParse(descriptor.url);
          final tag = descriptor.etag;
          final size = descriptor.sizeBytes;
          if (normalizedIds.contains(descriptor.trackId) &&
              uri != null &&
              (uri.scheme == 'https' || uri.scheme == 'http') &&
              uri.host.isNotEmpty &&
              uri.userInfo.isEmpty &&
              !uri.hasFragment) {
            _urlIssuers[descriptor] = SignedAudioUrlIssuer._(
                descriptor.trackId, descriptor.url, scope, grantNow);
          }
          if (descriptor.issuer != null &&
              tag != null &&
              tag.length == 32 &&
              _singlePartETag.hasMatch(tag) &&
              size != null &&
              size > 0 &&
              size <= _cachedQueueMp3MaxBytes &&
              audioFileExtension(descriptor) == 'mp3') {
            // The cached path still requires the exact pinned row and digest.
            // The separate cold check also constrains the transport URL.
            _cachedMp3Issuers[descriptor] = scope;
          }
          if (revision != null &&
              uri != null &&
              uri.scheme == 'https' &&
              uri.host.isNotEmpty &&
              uri.userInfo.isEmpty &&
              !uri.hasFragment) {
            _sourceBindings[descriptor] = SignedAudioSourceBinding._(
                descriptor.trackId, uri, revision, scope);
          }
        }
      }
      return response;
    } on DioException catch (error) {
      final mapped = SignedAudioUrlException.fromDio(error);
      _debugPlaybackUrlFailure(mapped);
      throw mapped;
    } on SignedAudioUrlException catch (error) {
      _debugPlaybackUrlFailure(error);
      rethrow;
    } catch (error) {
      final mapped = SignedAudioUrlException(
        code: 'PLAYBACK_URL_PARSE_FAILED',
        message: 'Failed to parse playback URL response: $error',
      );
      _debugPlaybackUrlFailure(mapped);
      throw mapped;
    }
  }

  Future<SignedAudioDescriptor> requireDescriptor(
    int trackId, {
    int? ttlSeconds,
  }) async {
    final response = await requestDescriptors([
      trackId,
    ], ttlSeconds: ttlSeconds);
    final descriptor = response.byTrackId[trackId];
    if (descriptor != null) {
      if (descriptor.isExpired()) {
        throw SignedAudioUrlException(
          code: 'PLAYBACK_URL_EXPIRED',
          message: 'Received an expired playback URL. Try again to refresh it.',
          trackId: trackId,
        );
      }
      return descriptor;
    }

    for (final unavailable in response.unavailable) {
      if (unavailable.trackId == trackId) {
        throw SignedAudioUrlException(
          code: unavailable.code,
          message: unavailable.message,
          trackId: trackId,
        );
      }
    }

    throw SignedAudioUrlException(
      code: 'PLAYBACK_URL_MISSING',
      message: 'Backend did not return a playback URL for track $trackId.',
      trackId: trackId,
    );
  }

  Future<Map<int, SignedAudioDescriptor>> requireDescriptors(
    Iterable<int> trackIds, {
    int? ttlSeconds,
    bool Function()? stillCurrent,
  }) =>
      _collectDescriptors(trackIds,
          ttlSeconds: ttlSeconds, stillCurrent: stillCurrent);

  /// Only explicit producer rows can become silent authored slots.
  Future<Map<int, SignedAudioDescriptor>> availableDescriptors(
    Iterable<int> trackIds, {
    bool Function()? stillCurrent,
    AuthSessionScope? scope,
  }) =>
      _collectDescriptors(trackIds,
          authored: true,
          allowMissingAudio: true,
          stillCurrent: stillCurrent,
          requestScope: scope);

  Future<Map<int, SignedAudioDescriptor>> requireAuthoredDescriptors(
    Iterable<int> trackIds, {
    required bool Function() stillCurrent,
    AuthSessionScope? scope,
  }) =>
      _collectDescriptors(trackIds,
          authored: true, stillCurrent: stillCurrent, requestScope: scope);

  Future<Map<int, SignedAudioDescriptor>> _collectDescriptors(
    Iterable<int> trackIds, {
    int? ttlSeconds,
    bool authored = false,
    bool allowMissingAudio = false,
    bool Function()? stillCurrent,
    AuthSessionScope? requestScope,
  }) async {
    final ids = _normalizeTrackIds(trackIds);
    if (ids.isEmpty) {
      throw const SignedAudioUrlException(
        code: 'INVALID_TRACK_IDS',
        message: 'At least one track ID is required for playback URL issuance.',
      );
    }
    final api = _api;
    final scope = requestScope ?? captureRequestScope();
    bool current() =>
        (stillCurrent?.call() ?? true) &&
        (scope == null || api?.acceptsAuthSession(scope) == true);
    void requireCurrent() {
      if (!current()) {
        throw const SignedAudioUrlException(
          code: 'PLAYBACK_URL_REQUEST_RETIRED',
          message: 'Playback URL request is no longer current.',
        );
      }
    }

    Future<Map<int, SignedAudioDescriptor>> collect() async {
      final descriptors = <int, SignedAudioDescriptor>{};
      for (var offset = 0;
          offset < ids.length;
          offset += _maxPlaybackUrlBatch) {
        requireCurrent();
        final batch = ids.skip(offset).take(_maxPlaybackUrlBatch);
        final response = await _requestDescriptors(batch,
            ttlSeconds: ttlSeconds,
            stillCurrent: current,
            authored: authored,
            requestScope: scope);
        requireCurrent();
        if (authored) _validateAuthoredRows(batch, response);
        final available = response.byTrackId;
        final missing = <int>{};
        for (final row in response.unavailable) {
          final code = row.code.toLowerCase();
          if (allowMissingAudio &&
              (code == 'audio_unavailable' || code == 'artifact_missing')) {
            missing.add(row.trackId);
            continue;
          }
          throw SignedAudioUrlException(
              code: row.code, message: row.message, trackId: row.trackId);
        }
        // A response row cannot replace a grant accepted for another batch.
        for (final id in batch) {
          final descriptor = available[id];
          if (descriptor == null && missing.contains(id)) continue;
          if (descriptor == null ||
              descriptor.isExpired(now: _batchNow?.call())) {
            throw SignedAudioUrlException(
              code: descriptor == null
                  ? 'PLAYBACK_URL_MISSING'
                  : 'PLAYBACK_URL_EXPIRED',
              message: descriptor == null
                  ? 'Backend did not return a playback URL for track $id.'
                  : 'Received an expired playback URL for track $id. Try again to refresh it.',
              trackId: id,
            );
          }
          descriptors[id] = descriptor;
        }
      }
      // An earlier batch may expire while a later request is on the wire.
      // Sample once for the complete requested set; partial rows have no URL.
      final now = (_batchNow?.call() ?? grantNow()).toUtc();
      for (final id in ids) {
        if (descriptors[id]?.isExpired(now: now) == true) {
          throw SignedAudioUrlException(
            code: 'PLAYBACK_URL_EXPIRED',
            message:
                'Received an expired playback URL for track $id. Try again to refresh it.',
            trackId: id,
          );
        }
      }
      return descriptors;
    }

    return scope == null ? collect() : api!.inAuthSession(scope, collect);
  }

  void _validateAuthoredRows(
      Iterable<int> ids, SignedAudioUrlResponse response) {
    final expected = ids.toSet();
    bool validUri(String url) {
      final uri = Uri.tryParse(url);
      return uri != null &&
          (uri.isScheme('https') || uri.isScheme('http')) &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty &&
          !uri.hasFragment;
    }

    if (response.urls.any(
            (row) => !expected.remove(row.trackId) || !validUri(row.url)) ||
        response.unavailable.any((row) => !expected.remove(row.trackId)) ||
        expected.isNotEmpty) {
      throw const SignedAudioUrlException(
        code: 'INVALID_PLAYBACK_URL_ROWS',
        message: 'Playback URL response did not match the requested tracks.',
      );
    }
  }

  /// Resolves only known, non-local rows of an ordinary playlist. The signer
  /// gives the same opaque 404 for missing and out-of-library tracks; only that
  /// request-level refusal permits subdivision. No URL is inferred or reused
  /// from a failed request, and no partial result escapes a different failure.
  /// [onRefused] hears of each track that was refused by itself.
  Future<Map<int, SignedAudioDescriptor>> resolvePlaylistDescriptors(
    Iterable<int> trackIds, {
    required bool Function() stillCurrent,
    void Function()? onSplitEntered,
    void Function(int trackId)? onRefused,
  }) async {
    final ids = _normalizeTrackIds(trackIds);
    final scope = captureRequestScope();
    bool current() => stillCurrent() && (scope?.isCurrent ?? true);
    final admitted = <int, SignedAudioDescriptor>{};
    CancelToken? cancel;
    Stopwatch? splitClock;
    const splitDeadline = Duration(seconds: 10);
    bool requestCurrent() =>
        current() &&
        cancel?.isCancelled != true &&
        (splitClock?.elapsed ?? Duration.zero) < splitDeadline;

    Future<SignedAudioUrlResponse?> requestBatch(List<int> batch) async {
      try {
        return await _requestDescriptors(batch,
            stillCurrent: requestCurrent,
            cancelToken: cancel,
            requestScope: scope,
            guardAuthRefresh: true);
      } on SignedAudioUrlException catch (error) {
        if ((!current() && error.code == 'PLAYBACK_URL_REQUEST_RETIRED') ||
            error.isTrackRefusal) {
          return null;
        }
        rethrow;
      }
    }

    var offset = 0;
    Future<List<int>?> collect(
        {Future<void> Function(List<int>)? split}) async {
      while (requestCurrent() && offset < ids.length) {
        final batch = ids.skip(offset).take(_maxPlaybackUrlBatch).toList();
        offset += batch.length;
        final response = await requestBatch(batch);
        if (!requestCurrent()) break;
        if (response != null) {
          admitted.addAll(_admittedPlaylistBatch(batch, response));
        } else if (batch.length > 1) {
          if (split == null) return batch;
          await split(batch);
        } else {
          onRefused?.call(batch.single);
        }
      }
      return null;
    }

    final refused = await collect();
    if (refused != null && current()) {
      onSplitEntered?.call();
      // Cap logical subdivisions at one full 50-ID tree's worth of children
      // across the Play. Initial batches and ApiClient's 401 resends are separate.
      // Start the deadline here and keep it running through the later batches.
      var remainingSubdivisions = 2 * (_maxPlaybackUrlBatch - 1);
      final token = cancel = CancelToken();
      splitClock = Stopwatch()..start();

      Future<void> split(List<int> batch) async {
        final mid = batch.length ~/ 2;
        for (final child in [batch.sublist(0, mid), batch.sublist(mid)]) {
          if (!current()) return;
          if (!requestCurrent() || remainingSubdivisions == 0) {
            throw const PlaylistPlaybackUnavailable._checkLimit();
          }
          remainingSubdivisions--;
          final reply = await requestBatch(child);
          if (!requestCurrent()) return;
          if (reply != null) {
            admitted.addAll(_admittedPlaylistBatch(child, reply));
          } else if (child.length > 1) {
            await split(child);
          } else {
            onRefused?.call(child.single);
          }
        }
      }

      Future<void> recover() async {
        await split(refused);
        await collect(split: split);
        if (current() && !requestCurrent()) {
          throw const PlaylistPlaybackUnavailable._checkLimit();
        }
      }

      await recover().timeout(splitDeadline, onTimeout: () {
        token.cancel();
        throw const PlaylistPlaybackUnavailable._checkLimit();
      });
    }
    if (!current()) return const {};
    // The first accepted batch can expire while a later request is in flight.
    final now = (_batchNow?.call() ?? grantNow()).toUtc();
    for (final descriptor in admitted.values) {
      if (descriptor.isExpired(now: now)) {
        throw _expiredPlaylistDescriptor(descriptor.trackId);
      }
    }
    return admitted;
  }

  Map<int, SignedAudioDescriptor> _admittedPlaylistBatch(
      List<int> ids, SignedAudioUrlResponse response) {
    final descriptors = response.byTrackId;
    final unavailable = {
      for (final row in response.unavailable) row.trackId: row
    };
    final admitted = <int, SignedAudioDescriptor>{};
    for (final id in ids) {
      final descriptor = descriptors[id];
      final refused = unavailable[id];
      if (descriptor == null && refused != null) {
        if (refused.code == 'audio_unavailable' ||
            refused.code == 'artifact_missing') {
          continue;
        }
        throw SignedAudioUrlException(
            code: refused.code, message: refused.message, trackId: id);
      }
      if (descriptor == null || refused != null) {
        throw SignedAudioUrlException(
          code: 'PLAYBACK_URL_MISSING',
          message:
              'Backend did not return an unambiguous playback URL for track $id.',
          trackId: id,
        );
      }
      if (descriptor.isExpired(now: _batchNow?.call())) {
        throw _expiredPlaylistDescriptor(id);
      }
      admitted[id] = descriptor;
    }
    return admitted;
  }

  SignedAudioUrlException _expiredPlaylistDescriptor(int id) =>
      SignedAudioUrlException(
        code: 'PLAYBACK_URL_EXPIRED',
        message:
            'Received an expired playback URL for track $id. Try again to refresh it.',
        trackId: id,
      );

  Future<Map<String, dynamic>> _request(
    Map<String, dynamic> body,
    AuthSessionScope? scope,
    bool Function()? stillCurrent,
    CancelToken? cancelToken, {
    required bool guardAuthRefresh,
    required bool passive,
  }) async {
    final requester = _requester;
    if (requester != null) {
      return requester(body);
    }

    final api = _api;
    if (api == null) {
      throw const SignedAudioUrlException(
        code: 'PLAYBACK_URL_CLIENT_MISSING',
        message: 'Playback URL client is not configured.',
      );
    }

    final response = stillCurrent == null
        ? await api.inAuthSession(scope!,
            () => api.post<Map<String, dynamic>>('/playback/urls', data: body))
        : await api.sessionRequest<Map<String, dynamic>>(
            scope!,
            '/playback/urls',
            method: 'POST',
            data: body,
            stillCurrent: stillCurrent,
            guardAuthRefresh: guardAuthRefresh,
            followRedirects: passive ? false : null,
            retryAuthentication: !passive,
            cancelToken: cancelToken,
          );
    final data = response.data;
    if (data == null) {
      throw const SignedAudioUrlException(
        code: 'PLAYBACK_URL_EMPTY_RESPONSE',
        message: 'Playback URL response was empty.',
      );
    }
    return data;
  }

  List<int> _normalizeTrackIds(Iterable<int> trackIds) {
    final seen = <int>{};
    final normalized = <int>[];
    for (final id in trackIds) {
      if (id <= 0 || seen.contains(id)) continue;
      seen.add(id);
      normalized.add(id);
    }
    return normalized;
  }

  void _debugPlaybackUrlFailure(SignedAudioUrlException error) {
    if (kDebugMode) {
      debugPrint(
        'Signed audio URL request failed '
        '(code=${error.code}, status=${error.statusCode}, trackId=${error.trackId}).',
      );
    }
  }
}
