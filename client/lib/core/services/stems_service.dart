import 'dart:async';

import 'package:dio/dio.dart';

import '../api/api_client.dart';
import '../stems/prepared_stem_manifest.dart';
import '../stems/stem_channel_source.dart';
import '../storage/secure_storage.dart' show AuthSessionScope;

/// Additive typed resolution keeps existing UI service implementers compatible.
/// Member bytes travel through AudioArtifactDownloader, never this auth client.
extension PreparedStemManifestResolution on StemsService {
  Future<PreparedStemManifest> getPreparedManifest(
    int trackId, {
    required String expectedSourceFileHash,
    String channelSet = defaultStemChannelSet,
    int? expectedGeneration,
    DateTime? now,
    bool allowLoopbackHttp = false,
    AuthSessionScope? originatingSession,
    CancelToken? cancelToken,
  }) =>
      _getPreparedManifest(trackId,
          expectedSourceFileHash: expectedSourceFileHash,
          channelSet: channelSet,
          expectedGeneration: expectedGeneration,
          now: now,
          allowLoopbackHttp: allowLoopbackHttp,
          originatingSession: originatingSession,
          cancelToken: cancelToken);

  /// Read commit-time provenance for an exact stored playback rendition.
  /// The owner captures both lifetimes before resolving the source and retires
  /// [slotIntent] permanently on replacement, detach or output-epoch change.
  /// Success permits only verified member acquisition, not live mixing.
  Future<PreparedStemManifest> getPreparedManifestForPlayback(
    int trackId, {
    required String sourceRevision,
    required String expectedSourceFileHash,
    required int expectedGeneration,
    required AuthSessionScope originatingSession,
    required CancelToken slotIntent,
    String channelSet = defaultStemChannelSet,
    DateTime? now,
  }) =>
      _getPreparedManifest(trackId,
          sourceRevision: sourceRevision,
          expectedSourceFileHash: expectedSourceFileHash,
          channelSet: channelSet,
          expectedGeneration: expectedGeneration,
          originatingSession: originatingSession,
          cancelToken: slotIntent,
          now: now);

  /// Compare-and-sign only. Never retry against an older generic signer.
  Future<PreparedStemManifest> getObservedManifest(
    MeasuredStemPublication entry, {
    required AuthSessionScope originatingSession,
    required CancelToken slotIntent,
    DateTime? now,
  }) =>
      _getPreparedManifest(entry.trackId,
          channelSet: PreparedStemManifest.hybridChannelSet,
          sourceRevision: entry.revision,
          expectedSourceFileHash: entry.sourceHash,
          expectedGeneration: entry.generation,
          publicationMarker: entry.publicationMarker,
          originatingSession: originatingSession,
          cancelToken: slotIntent,
          now: now);

  Future<PreparedStemManifest> _getPreparedManifest(
    int trackId, {
    required String expectedSourceFileHash,
    required String channelSet,
    int? expectedGeneration,
    String? sourceRevision,
    String? publicationMarker,
    DateTime? now,
    bool allowLoopbackHttp = false,
    AuthSessionScope? originatingSession,
    CancelToken? cancelToken,
  }) async {
    PreparedStemManifest.validateRequest(
        trackId, channelSet, expectedSourceFileHash, expectedGeneration,
        sourceRevision: sourceRevision);
    final scope = originatingSession ?? _apiClient.captureRequestAuthSession();
    void requireCurrent() {
      if (!_apiClient.acceptsAuthSession(scope)) {
        throw StateError('Prepared stem read session retired');
      }
      if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    }

    requireCurrent();
    final wire = CancelToken();
    void authChanged() {
      if (!scope.isCurrent && !wire.isCancelled) {
        wire.cancel('Prepared stem read session retired');
      }
    }

    final cancellation = cancelToken == null
        ? null
        : Stream.fromFuture(cancelToken.whenCancel).listen((error) {
            if (!wire.isCancelled) wire.cancel(error);
          });
    scope.changes.addListener(authChanged);
    try {
      return await _apiClient.withServerError('Failed to load prepared stems',
          () async {
        final Response<Map<String, dynamic>> response;
        try {
          response = await _apiClient.sessionRequest<Map<String, dynamic>>(
            scope,
            publicationMarker == null
                ? '/tracks/$trackId/stems'
                : '/tracks/$trackId/stems/observed-members',
            method: 'GET',
            followRedirects: publicationMarker == null ? null : false,
            queryParameters: {
              'channelSet': channelSet,
              if (publicationMarker == null)
                'includeUrls': '1'
              else ...{
                'expectedGeneration': expectedGeneration!.toString(),
                'publicationMarker': publicationMarker,
              },
              if (sourceRevision != null) 'sourceRevision': sourceRevision,
            },
            cancelToken: wire,
            stillCurrent: () =>
                scope.isCurrent && cancelToken?.isCancelled != true,
            guardAuthRefresh: true,
          );
        } catch (_) {
          requireCurrent();
          rethrow;
        }
        // Dispatch authorization does not authorize late publication. The
        // session request has also drained its adapter before returning here.
        requireCurrent();
        if (publicationMarker != null &&
            (response.statusCode != 200 ||
                response.data?['publicationMarker'] != publicationMarker)) {
          throw const FormatException('Observed stem publication changed');
        }
        return PreparedStemManifest.fromStatusJson(response.data!,
            expectedTrackId: trackId,
            channelSet: channelSet,
            expectedSourceFileHash: expectedSourceFileHash,
            expectedGeneration: expectedGeneration,
            now: now,
            allowLoopbackHttp: allowLoopbackHttp,
            readSession: scope,
            expectedSourceRevision: sourceRevision,
            slotIntent: sourceRevision == null ? null : cancelToken);
      });
    } finally {
      scope.changes.removeListener(authChanged);
      unawaited(cancellation?.cancel());
    }
  }
}

/// Default channel set requested by this client. Matches
/// `stems.DefaultChannelSet` in the backend.
const String defaultStemChannelSet = 'stems5-hybrid-v1';

/// Durable separation state for one `(track, channelSet)` identity.
///
/// This is the client projection of the backend's `StemsStatusResponse`. The
/// [channels] list is read out of `artifacts.objects[].channel` — the worker's
/// manifest is the only authority on which stems actually exist on disk, so a
/// `ready` row with no objects is reported as having no channels rather than
/// being assumed to hold the full registry set.
class TrackStems {
  const TrackStems({
    required this.trackId,
    required this.channelSet,
    required this.status,
    this.stemModelVersion = '',
    this.sourceFileHash,
    this.generation,
    this.channels = const <String>[],
    this.error = '',
    this.queuePosition = -1,
  });

  /// The state of a track the backend has never been asked about (404
  /// `STEMS_NOT_FOUND`), which is the normal starting point for every track.
  factory TrackStems.unavailable(
    int trackId, {
    String channelSet = defaultStemChannelSet,
  }) =>
      TrackStems(
        trackId: trackId,
        channelSet: channelSet,
        status: StemsStatus.unavailable,
      );

  factory TrackStems.fromJson(Map<String, dynamic> json) {
    final artifacts = json['artifacts'];
    final hash = json['sourceFileHash'];
    final generation = json['generation'];
    if ((json.containsKey('sourceFileHash') &&
            (hash is! String ||
                !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(hash))) ||
        (json.containsKey('generation') &&
            (generation is! int ||
                generation < 1 ||
                generation > 9007199254740991))) {
      throw const FormatException(
          'Invalid stem source identity or generation.');
    }
    return TrackStems(
      trackId: (json['trackId'] as num?)?.toInt() ?? 0,
      channelSet: json['channelSet'] as String? ?? defaultStemChannelSet,
      stemModelVersion: json['stemModelVersion'] as String? ?? '',
      sourceFileHash: json['sourceFileHash'] as String?,
      generation: json['generation'] as int?,
      status: stemsStatusFromWire(json['status'] as String?),
      channels: _channelsFromArtifacts(artifacts),
      error: json['error'] as String? ?? '',
      queuePosition: (json['queuePosition'] as num?)?.toInt() ?? -1,
    );
  }

  final int trackId;
  final String channelSet;
  final String stemModelVersion;
  final String? sourceFileHash;
  final int? generation;
  final StemsStatus status;

  /// Canonical channel names present in the manifest, in manifest order.
  final List<String> channels;

  /// Backend failure text, empty unless [status] is [StemsStatus.failed].
  final String error;

  /// Live queue position, or `-1` when the job is not waiting.
  final int queuePosition;

  /// True only when the row says ready *and* the manifest actually lists
  /// objects. A ready row with an empty manifest is a backend bug, and a mixer
  /// with no channels is worse than an honest "not separated" state.
  bool get isReady => status == StemsStatus.ready && channels.isNotEmpty;

  bool get isPending => status == StemsStatus.pending;

  static List<String> _channelsFromArtifacts(Object? artifacts) {
    if (artifacts is! Map) return const <String>[];
    final objects = artifacts['objects'];
    if (objects is! List) return const <String>[];
    final channels = <String>[];
    for (final object in objects) {
      if (object is! Map) continue;
      final channel = (object['channel'] as String?)?.trim();
      if (channel == null || channel.isEmpty) continue;
      if (channels.contains(channel)) continue;
      channels.add(channel);
    }
    return List<String>.unmodifiable(channels);
  }
}

/// Result of the idempotent separation trigger.
class StemsRequestResult {
  const StemsRequestResult({
    required this.trackId,
    required this.channelSet,
    required this.status,
    required this.queued,
    this.queuePosition = -1,
    this.reason = '',
  });

  factory StemsRequestResult.fromJson(Map<String, dynamic> json) =>
      StemsRequestResult(
        trackId: (json['trackId'] as num?)?.toInt() ?? 0,
        channelSet: json['channelSet'] as String? ?? defaultStemChannelSet,
        status: stemsStatusFromWire(json['status'] as String?),
        queued: json['queued'] as bool? ?? false,
        queuePosition: (json['queuePosition'] as num?)?.toInt() ?? -1,
        reason: json['reason'] as String? ?? '',
      );

  final int trackId;
  final String channelSet;
  final StemsStatus status;

  /// False when the call was an idempotent no-op (already ready, already in
  /// flight). The durable row is authoritative either way.
  final bool queued;
  final int queuePosition;
  final String reason;
}

/// Client for the opt-in stem separation endpoints.
///
/// `GET /tracks/{id}/stems` legitimately 404s for every track nobody has asked
/// about yet, so that case is translated into [TrackStems.unavailable] instead
/// of an exception — "no stems" is a state, not an error. Every other failure
/// (401, 422 unknown channel set, 503 separation disabled) still surfaces as an
/// [ApiException] so a deck can say why the mixer is missing.
class StemsService {
  StemsService(this._apiClient);

  final ApiClient _apiClient;

  Future<TrackStems> getTrackStems(
    int trackId, {
    String channelSet = defaultStemChannelSet,
  }) async {
    try {
      return await _apiClient.withServerError('Failed to load stems', () async {
        final response = await _apiClient.get<Map<String, dynamic>>(
          '/tracks/$trackId/stems',
          queryParameters: {'channelSet': channelSet},
        );
        return TrackStems.fromJson(response.data!);
      });
    } on ApiException catch (e) {
      if (e.statusCode == 404) {
        return TrackStems.unavailable(trackId, channelSet: channelSet);
      }
      rethrow;
    }
  }

  /// Triggers separation. Idempotent: repeated calls converge on the single
  /// durable row and the single deterministic queue job, so a double tap on
  /// "Separate stems" cannot enqueue twice.
  Future<StemsRequestResult> requestSeparation(
    int trackId, {
    String channelSet = defaultStemChannelSet,
  }) {
    return _apiClient.withServerError('Failed to request stems', () async {
      final response = await _apiClient.post<Map<String, dynamic>>(
        '/tracks/$trackId/stems',
        data: {'channelSet': channelSet},
      );
      return StemsRequestResult.fromJson(response.data!);
    });
  }
}
