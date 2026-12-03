import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../api/api_client.dart';
import '../storage/secure_storage.dart';
import 'audio_file_extension.dart';

const int defaultSignedAudioTtlSeconds = 5 * 60;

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
    return !(now ?? DateTime.now().toUtc()).isBefore(expiresAt);
  }

  bool shouldRefreshSoon({
    DateTime? now,
    Duration threshold = const Duration(seconds: 60),
  }) {
    final current = now ?? DateTime.now().toUtc();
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

  factory SignedAudioUnavailable.fromJson(Map<String, dynamic> json) {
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

  factory SignedAudioUrlResponse.fromJson(Map<String, dynamic> json) {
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
            (item) =>
                SignedAudioUnavailable.fromJson(item as Map<String, dynamic>),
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
  final int defaultTtlSeconds;

  const SignedAudioUrlService(
    ApiClient api, {
    this.defaultTtlSeconds = defaultSignedAudioTtlSeconds,
  })  : _api = api,
        _requester = null;

  const SignedAudioUrlService.withRequester(
    PlaybackUrlRequester requester, {
    this.defaultTtlSeconds = defaultSignedAudioTtlSeconds,
  })  : _api = null,
        _requester = requester;

  /// Captures the auth owner across both attempts of an ordinary startup.
  AuthSessionScope? captureRequestScope() => _api?.captureRequestAuthSession();

  Future<SignedAudioUrlResponse> requestDescriptors(
    Iterable<int> trackIds, {
    int? ttlSeconds,
    bool Function()? stillCurrent,
  }) =>
      _requestDescriptors(trackIds,
          ttlSeconds: ttlSeconds, stillCurrent: stillCurrent);

  Future<SignedAudioUrlResponse> _requestDescriptors(
    Iterable<int> trackIds, {
    int? ttlSeconds,
    bool Function()? stillCurrent,
    CancelToken? cancelToken,
    AuthSessionScope? requestScope,
    bool guardAuthRefresh = false,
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
          guardAuthRefresh: guardAuthRefresh);
      final response = SignedAudioUrlResponse.fromJson(data);
      if (scope != null &&
          api!.acceptsAuthSession(scope) &&
          (requestScope == null || stillCurrent!())) {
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
              !uri.hasFragment &&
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
  }) async {
    final normalizedIds = _normalizeTrackIds(trackIds);
    final response = await requestDescriptors(
      normalizedIds,
      ttlSeconds: ttlSeconds,
      stillCurrent: stillCurrent,
    );
    final descriptors = response.byTrackId;

    for (final unavailable in response.unavailable) {
      throw SignedAudioUrlException(
        code: unavailable.code,
        message: unavailable.message,
        trackId: unavailable.trackId,
      );
    }

    for (final trackId in normalizedIds) {
      final descriptor = descriptors[trackId];
      if (descriptor == null) {
        throw SignedAudioUrlException(
          code: 'PLAYBACK_URL_MISSING',
          message: 'Backend did not return a playback URL for track $trackId.',
          trackId: trackId,
        );
      }
      if (descriptor.isExpired()) {
        throw SignedAudioUrlException(
          code: 'PLAYBACK_URL_EXPIRED',
          message:
              'Received an expired playback URL for track $trackId. Try again to refresh it.',
          trackId: trackId,
        );
      }
    }

    return descriptors;
  }

  /// Resolves only known, non-local rows of an ordinary playlist. The signer
  /// gives the same opaque 404 for missing and out-of-library tracks; only that
  /// request-level refusal permits subdivision. No URL is inferred or reused
  /// from a failed request, and no partial result escapes a different failure.
  Future<Map<int, SignedAudioDescriptor>> resolvePlaylistDescriptors(
    Iterable<int> trackIds, {
    required bool Function() stillCurrent,
    void Function()? onSplitEntered,
  }) async {
    final ids = _normalizeTrackIds(trackIds);
    final scope = captureRequestScope();
    bool current() => stillCurrent() && (scope?.isCurrent ?? true);
    bool isOpaqueRefusal(SignedAudioUrlException error) =>
        error.statusCode == 404 &&
        error.code == 'TRACK_NOT_FOUND' &&
        error.trackId == null;

    if (!current() || ids.isEmpty) return const {};
    SignedAudioUrlResponse response;
    try {
      response = await _requestDescriptors(ids,
          stillCurrent: current, requestScope: scope);
    } on SignedAudioUrlException catch (error) {
      if (!isOpaqueRefusal(error)) rethrow;
      if (ids.length == 1 || !current()) return const {};
      onSplitEntered?.call();

      // A full binary split of the signer's maximum 50 unique IDs can
      // require 99 requests (including the initial batch). Do not fan out:
      // only one split request is in flight at a time. This deadline starts
      // on fallback so ordinary requests and their auth retry are unchanged.
      const splitDeadline = Duration(seconds: 10);
      var remainingRequests = 98;
      final cancel = CancelToken();
      final clock = Stopwatch()..start();
      final admitted = <int, SignedAudioDescriptor>{};
      bool splitCurrent() =>
          current() && !cancel.isCancelled && clock.elapsed < splitDeadline;

      Future<void> check(List<int> batch) async {
        if (!current()) return;
        if (!splitCurrent() || remainingRequests == 0) {
          throw const PlaylistPlaybackUnavailable._checkLimit();
        }
        remainingRequests--;
        SignedAudioUrlResponse reply;
        try {
          reply = await _requestDescriptors(batch,
              stillCurrent: splitCurrent,
              cancelToken: cancel,
              requestScope: scope,
              guardAuthRefresh: true);
        } on SignedAudioUrlException catch (error) {
          if (!isOpaqueRefusal(error)) rethrow;
          if (batch.length > 1) {
            final mid = batch.length ~/ 2;
            await check(batch.sublist(0, mid));
            await check(batch.sublist(mid));
          }
          return;
        }
        if (splitCurrent()) {
          admitted.addAll(_admittedPlaylistBatch(batch, reply));
        }
      }

      Future<Map<int, SignedAudioDescriptor>> split() async {
        final mid = ids.length ~/ 2;
        await check(ids.sublist(0, mid));
        await check(ids.sublist(mid));
        if (!current()) return const {};
        if (!splitCurrent()) {
          throw const PlaylistPlaybackUnavailable._checkLimit();
        }
        return admitted;
      }

      return split().timeout(splitDeadline, onTimeout: () {
        cancel.cancel();
        throw const PlaylistPlaybackUnavailable._checkLimit();
      });
    }
    return current() ? _admittedPlaylistBatch(ids, response) : const {};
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
      if (descriptor.isExpired()) {
        throw SignedAudioUrlException(
          code: 'PLAYBACK_URL_EXPIRED',
          message:
              'Received an expired playback URL for track $id. Try again to refresh it.',
          trackId: id,
        );
      }
      admitted[id] = descriptor;
    }
    return admitted;
  }

  Future<Map<String, dynamic>> _request(
    Map<String, dynamic> body,
    AuthSessionScope? scope,
    bool Function()? stillCurrent,
    CancelToken? cancelToken, {
    required bool guardAuthRefresh,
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
