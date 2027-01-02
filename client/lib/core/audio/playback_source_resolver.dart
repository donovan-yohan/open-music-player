import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;

import '../../models/playback_payload.dart' show playlistQueueDurationHint;
import '../cache/playback_cache_manager.dart';
import '../../shared/models/track.dart'
    show resolveTrackArtworkDescriptor, trackArtworkKindFromPayload;
import 'audio_file_extension.dart';
import 'audio_source_resolution_policy.dart';
import 'local_audio_artifact_resolver.dart';
import 'playback_media_item_source.dart';
import 'queue_persistence.dart';
import 'signed_audio_url_service.dart';

/// The copy of a song that the Library keeps where it kept another one.
typedef NewCopy = ({int trackId, int? durationMs});

/// Builds the [MediaItem] queue for playback, preferring validated local
/// offline artifacts over signed remote URLs.
///
/// Pulled out of [PlaybackState] (which owns the real audio player) so the
/// resolution decision is testable without platform audio: a track with a
/// valid local artifact produces a local-backed item and is excluded from the
/// signed-URL request, which means a fully-downloaded queue plays with no
/// network at all (offline / after restart).
///
/// Resolution order per track:
///   1. valid explicit offline download (durable, user-owned, offline-capable);
///   2. valid playback-cache artifact whose descriptor metadata still matches
///      (bandwidth-saving, evictable);
///   3. a freshly signed remote URL.
/// A remote miss schedules a bounded background cache warm so the next play of
/// the same track can hit the cache. The cache is optional: with no cache
/// manager, behavior is identical to the download-or-signed-URL path.
class PlaybackSourceResolver {
  final SignedAudioUrlService _signedAudioUrlService;
  final LocalAudioArtifactResolver? _localResolver;
  final PlaybackCacheManager? _cacheManager;
  final Future<String?> Function()? _accountIdProvider;

  /// Finds the copies that took the place of tracks the Library no longer has.
  final Future<Map<int, NewCopy>> Function(Set<int> gone)? _replacedCopies;

  /// Upper bound on how many remote misses a single resolve speculatively warms
  /// into the cache, so a large queue does not trigger a download per track.
  /// Selected and upcoming tracks take priority over the playlist prefix.
  final int cachePrefetchLimit;

  PlaybackSourceResolver({
    required SignedAudioUrlService signedAudioUrlService,
    LocalAudioArtifactResolver? localResolver,
    PlaybackCacheManager? cacheManager,
    Future<String?> Function()? accountIdProvider,
    Future<Map<int, NewCopy>> Function(Set<int> gone)? replacedCopies,
    this.cachePrefetchLimit = 3,
  })  : _signedAudioUrlService = signedAudioUrlService,
        _localResolver = localResolver,
        _cacheManager = cacheManager,
        _accountIdProvider = accountIdProvider,
        _replacedCopies = replacedCopies;

  final _replaced = <int, Map<String, dynamic>>{};

  /// The Library keeps [copy] where it kept track [from]. Lists read before
  /// that still name the old one, whose audio is no longer theirs to play.
  void replaceTrack(int from, Map<String, dynamic> copy) {
    _replaced
      ..remove(readTrackId(copy))
      ..[from] = copy;
  }

  void forgetReplacedTracks() => _replaced.clear();
  bool isReplaced(String id) => _replaced.containsKey(int.tryParse(id));

  Map<String, dynamic> _current(Map<String, dynamic> track) {
    final next = _replaced[readTrackId(track)];
    return next == null ? track : _current(next);
  }

  /// Resolves [tracks] (in order) into playable media items. Signed descriptors
  /// are requested only for tracks lacking a valid local artifact.
  /// Only startup restore supplies [savedPlaylistDownloadDurations]. Raw
  /// playback payloads cannot opt in with a serialized checkpoint key.
  Future<List<MediaItem>> resolveQueue(
    List<Map<String, dynamic>> tracks, {
    int startIndex = 0,
    bool Function()? stillCurrent,
    bool keepUnavailableClips = false,
    Map<int, Duration> savedPlaylistDownloadDurations = const {},
  }) async =>
      (await _resolveQueue(tracks,
              startIndex: startIndex,
              stillCurrent: stillCurrent,
              keepUnavailableClips: keepUnavailableClips,
              savedPlaylistDownloadDurations: savedPlaylistDownloadDurations))
          .items;

  /// The listening queue as it was saved. While every row plays this asks for
  /// nothing else. A track the account no longer has may have given way to
  /// another copy when nobody was looking, and then that one takes its rows. A
  /// row that still cannot play is left out: item i is row `rows[i]`.
  ///
  /// Any other failure is not about a row, and may be over at the next start.
  Future<({List<MediaItem> items, List<int> rows})> resolveSavedQueue(
    List<Map<String, dynamic>> tracks, {
    required int startIndex,
    required bool Function() stillCurrent,
    Map<int, Duration> savedPlaylistDownloadDurations = const {},
  }) async {
    try {
      final items = await resolveQueue(tracks,
          startIndex: startIndex,
          stillCurrent: stillCurrent,
          savedPlaylistDownloadDurations: savedPlaylistDownloadDurations);
      return (items: items, rows: [for (var i = 0; i < items.length; i++) i]);
    } on SignedAudioUrlException catch (error) {
      if (!error.isTrackRefusal && !error.isMissingAudio || !stillCurrent()) {
        rethrow;
      }
      final resolved = await _resolveQueue(tracks,
          startIndex: startIndex,
          stillCurrent: stillCurrent,
          savedQueue: true,
          savedPlaylistDownloadDurations: savedPlaylistDownloadDurations);
      return (items: resolved.items, rows: resolved.rows);
    }
  }

  /// Ordinary playlist Play may omit unavailable occurrences. Return the
  /// remapped start together with the queue so the caller cannot use a stale
  /// index or select the first copy of a repeated track by ID.
  Future<({List<MediaItem> items, int startIndex})> resolveOrdinaryPlaylist(
    List<Map<String, dynamic>> tracks, {
    required int startIndex,
    required bool Function() stillCurrent,
    required void Function() onSplitEntered,
  }) async {
    final resolved = await _resolveQueue(tracks,
        startIndex: startIndex,
        stillCurrent: stillCurrent,
        onSplitEntered: onSplitEntered);
    return (items: resolved.items, startIndex: resolved.startIndex);
  }

  /// Gives each of these [tracks] that the account no longer has the copy that
  /// took its place. Says whether there was any.
  Future<bool> _followReplaced(List<Map<String, dynamic>> tracks, Set<int> gone,
      {required bool Function() stillCurrent}) async {
    final find = _replacedCopies;
    if (find == null || gone.isEmpty) return false;
    final Map<int, NewCopy> copies;
    try {
      copies = await find(gone).timeout(const Duration(seconds: 10));
    } catch (_) {
      return false; // Not knowing is not a replacement.
    }
    // It is true of the account that was asked about.
    if (!stillCurrent()) return false;
    var found = false;
    for (final track in tracks) {
      final id = readTrackId(track);
      final copy = copies[id];
      if (copy == null || copy.trackId == id || !gone.contains(id)) continue;
      replaceTrack(id, _fromCopy(track, copy));
      found = true;
    }
    return found;
  }

  /// The same song from another file. Its words, cover and heart stay. What was
  /// known of the old file is not true of this one.
  static Map<String, dynamic> _fromCopy(
          Map<String, dynamic> track, NewCopy copy) =>
      {
        for (final key in const [
          'title',
          'artist',
          'album',
          'artwork_url',
          'artwork_kind',
          'isLiked'
        ])
          if (track[key] != null) key: track[key],
        'id': copy.trackId,
        'duration': (copy.durationMs ?? 0) ~/ 1000,
      };

  Future<({List<MediaItem> items, int startIndex, List<int> rows})>
      _resolveQueue(
    List<Map<String, dynamic>> requested, {
    required int startIndex,
    required bool Function()? stillCurrent,
    void Function()? onSplitEntered,
    bool savedQueue = false,
    bool followReplaced = true,
    bool keepUnavailableClips = false,
    Map<int, Duration> savedPlaylistDownloadDurations = const {},
  }) async {
    final playlist = onSplitEntered != null || savedQueue;
    final authoredScope = keepUnavailableClips
        ? _signedAudioUrlService.captureRequestScope()
        : null;
    bool allowed() =>
        (stillCurrent?.call() ?? true) && (authoredScope?.isCurrent ?? true);
    const empty = (items: <MediaItem>[], startIndex: 0, rows: <int>[]);
    final likedAccountId = await _accountIdProvider?.call();
    if (!allowed() || requested.isEmpty) return empty;
    final tracks = _replaced.isEmpty
        ? requested
        : [for (final track in requested) _current(track)];
    final trackIds = tracks.map(readTrackId).toList();

    // Local-first: resolve on-device artifacts before any network call.
    final localPaths = <int, String>{};
    final resolver = _localResolver;
    if (resolver != null) {
      final resolved = await Future.wait(
        trackIds.map(
          (id) async => MapEntry(id, await resolver.localAudioPath(id)),
        ),
      );
      for (final entry in resolved) {
        final path = entry.value;
        if (path != null) {
          localPaths[entry.key] = path;
        }
      }
    }

    final remoteIds = [
      for (final id in trackIds)
        if (!localPaths.containsKey(id)) id,
    ];

    Map<int, SignedAudioDescriptor> descriptors = const {};
    final gone = <int>{};
    if (!allowed()) return empty;
    if (remoteIds.isNotEmpty) {
      descriptors = playlist
          ? await _signedAudioUrlService.resolvePlaylistDescriptors(remoteIds,
              stillCurrent: allowed,
              onSplitEntered: onSplitEntered,
              onRefused: gone.add)
          : keepUnavailableClips
              ? await _signedAudioUrlService.availableDescriptors(remoteIds,
                  stillCurrent: allowed, scope: authoredScope)
              : await _signedAudioUrlService.requireDescriptors(remoteIds,
                  stillCurrent: stillCurrent);
      if (keepUnavailableClips && descriptors.isEmpty && localPaths.isEmpty) {
        throw const SignedAudioUrlException(
            code: 'AUDIO_UNAVAILABLE',
            message: 'None of the arrangement clips have available audio.');
      }
    }
    if (savedQueue &&
        followReplaced &&
        allowed() &&
        await _followReplaced(tracks, gone, stillCurrent: allowed)) {
      return _resolveQueue(requested,
          startIndex: startIndex,
          stillCurrent: stillCurrent,
          savedQueue: true,
          followReplaced: false,
          savedPlaylistDownloadDurations: savedPlaylistDownloadDurations);
    }
    if (!allowed()) return empty;

    final requestedStart = startIndex.clamp(0, tracks.length - 1);
    final indices = [
      for (var i = 0; i < tracks.length; i++)
        if (!playlist ||
            localPaths.containsKey(trackIds[i]) ||
            descriptors.containsKey(trackIds[i]))
          i,
    ];
    if (indices.isEmpty) {
      throw const PlaylistPlaybackUnavailable.noPlayableTracks();
    }
    var startAt = indices.indexWhere((i) => i >= requestedStart);
    if (startAt < 0 && savedQueue) startAt = 0;
    if (startAt < 0) {
      throw const PlaylistPlaybackUnavailable
          .noPlayableTrackAtOrAfterSelection();
    }

    // Cache layer (only for tracks without an explicit download, which already
    // won above). A hit must still match the fresh descriptor metadata; a
    // mismatch is invalidated inside `get`, so we never serve stale bytes.
    // Lookups run concurrently (like the local-artifact pass above) so a long
    // queue does not serialize a store read + file stat per track.
    final cachePaths = <int, String>{};
    final cache = _cacheManager;
    final mp3Rows = <int, QueueMp3CacheRow>{};
    if (cache != null) {
      final resolved = await Future.wait(
        remoteIds.map((id) async {
          final descriptor = descriptors[id];
          if (descriptor == null) return MapEntry(id, null);
          if (hasIssuedCachedMp3Grant(descriptor)) {
            final row = await cache.lookupQueueMp3(id, descriptor);
            if (row != null) mp3Rows[id] = row;
            return MapEntry(id, row?.path);
          }
          return MapEntry(id, await cache.get(id, descriptor));
        }),
      );
      for (final entry in resolved) {
        final path = entry.value;
        if (path != null) cachePaths[entry.key] = path;
      }
    }

    final items = <MediaItem>[];
    for (final i in indices) {
      final track = tracks[i];
      final id = trackIds[i];
      if (keepUnavailableClips &&
          !localPaths.containsKey(id) &&
          !descriptors.containsKey(id)) {
        items.add(
            _mediaItem(track, id, {'audioUnavailable': true}, likedAccountId));
        continue;
      }
      final resolution =
          await resolveAudioSourceByPolicy<SignedAudioDescriptor>(
        downloadPath: () => localPaths[id],
        remoteSource: () {
          final descriptor = descriptors[id];
          if (descriptor != null) return descriptor;
          throw SignedAudioUrlException(
            code: 'AUDIO_UNAVAILABLE',
            message: 'No playback descriptor found for track $id.',
          );
        },
        cachePath: (_) => cachePaths[id],
      );
      if (resolution.isLocal) {
        final item = buildLocalMediaItem(
          track,
          id,
          resolution.localPath!,
          likedAccountId: likedAccountId,
          playlistMp3: resolution.tier == AudioSourceResolutionTier.cache &&
              audioFileExtension(resolution.remoteSource!) == 'mp3',
        );
        final row = mp3Rows[id];
        if (resolution.tier == AudioSourceResolutionTier.cache && row != null) {
          bindCachedQueueMp3(item, resolution.remoteSource!, row);
        }
        // Fresh dispatches opt in by map identity; restore uses the admitted
        // checkpoint marker. Neither survives a different source tier.
        final hint = resolution.tier == AudioSourceResolutionTier.download
            ? playlistQueueDurationHint(track) ??
                // Of the file that was saved, not of another copy.
                (identical(track, requested[i])
                    ? savedPlaylistDownloadDurations[i]
                    : null)
            : null;
        items.add(
            hint == null ? item : withPlaylistDownloadDuration(item, hint));
      } else {
        items.add(
          buildRemoteMediaItem(
            track,
            resolution.remoteSource!,
            likedAccountId: likedAccountId,
          ),
        );
      }
    }

    if (!allowed()) return empty;
    if (authoredScope != null) {
      for (final item in items) {
        bindAuthoredPlaybackScope(item, authoredScope);
      }
    }
    if (cache != null) {
      final originalStart = indices[startAt];
      final prioritizedIds = {
        ...trackIds.skip(originalStart),
        ...trackIds.take(originalStart),
      }.where(descriptors.containsKey).toList();
      _scheduleWarm(cache, prioritizedIds, cachePaths, descriptors);
    }

    return (items: items, startIndex: startAt, rows: indices);
  }

  /// Fire-and-forget cache warming for remote misses, bounded by
  /// [cachePrefetchLimit]. Each warm is best-effort inside the manager, so a
  /// failure never surfaces to playback.
  void _scheduleWarm(
    PlaybackCacheManager cache,
    List<int> remoteIds,
    Map<int, String> cachePaths,
    Map<int, SignedAudioDescriptor> descriptors,
  ) {
    // Tracks served from cache this resolve are in use right now; protect them
    // so a speculative warm below can never evict the artifact a track is
    // currently playing (a cache-backed item has no signed-URL fallback).
    final protect = cachePaths.keys.toSet();
    var warmed = 0;
    for (final id in remoteIds) {
      if (warmed >= cachePrefetchLimit) break;
      if (cachePaths.containsKey(id)) continue; // already cached
      final descriptor = descriptors[id];
      if (descriptor == null) continue;
      warmed++;
      unawaited(cache.warm(id, descriptor, protect: protect));
    }
  }

  /// Resolves a single track, reusing the same local-first logic.
  Future<MediaItem> resolveTrack(Map<String, dynamic> track) async {
    final items = await resolveQueue([track]);
    return items.single;
  }

  static int readTrackId(Map<String, dynamic> track) {
    final id = track['id'];
    if (id is int && id > 0) return id;
    if (id is String) {
      final parsed = int.tryParse(id);
      if (parsed != null && parsed > 0) return parsed;
    }
    throw const SignedAudioUrlException(
      code: 'INVALID_TRACK_ID',
      message: 'Track is missing a numeric ID for playback URL issuance.',
    );
  }

  static MediaItem _mediaItem(
    Map<String, dynamic> track,
    int trackId,
    Map<String, dynamic> extras,
    String? likedAccountId, {
    bool playlistMp3 = false,
  }) {
    final bitrateKbps = track['bitrateKbps'] ?? track['bitrate_kbps'];
    final sampleRateHz = track['sampleRateHz'] ?? track['sample_rate_hz'];
    final contentType = track['contentType'] ?? track['content_type'];
    final sizeBytes = track['sizeBytes'] ?? track['file_size_bytes'];
    final artworkKind = trackArtworkKindFromPayload(track);
    final artwork = resolveTrackArtworkDescriptor(
      artworkUrl: track['artworkUrl'] ?? track['artwork_url'],
      artworkKind: artworkKind,
      metadata: null,
      mbReleaseId: null,
    );
    final artworkUri = artwork.url == null ? null : Uri.parse(artwork.url!);
    final analysisSummary = compactAnalysisSummary(
      track['analysisSummary'] ?? track['analysis_summary'],
    );
    final analysisOverrides = compactAnalysisOverrides(
      track['analysisOverrides'] ?? track['analysis_overrides'],
    );
    final seconds = track['duration'] as int? ?? 0;
    final milliseconds = track['playlistDurationMs'];
    // Queue DJ's catalog geometry is not an extent proof. Keep the existing
    // seconds geometry for unrelated sources and clients.
    final playlistDuration = playlistMp3 &&
            !kIsWeb &&
            defaultTargetPlatform == TargetPlatform.macOS &&
            milliseconds is int &&
            milliseconds > 0 &&
            milliseconds ~/ 1000 == seconds
        ? milliseconds
        : null;
    final playbackExtras = {
      ...extras,
      if (playlistDuration != null) 'playlistDurationMs': playlistDuration,
      if (track['analysisStatus'] != null)
        'analysisStatus': track['analysisStatus'],
      if (track['analysis_status'] != null)
        'analysisStatus': track['analysis_status'],
      if (analysisSummary != null) 'analysisSummary': analysisSummary,
      if (analysisOverrides != null) 'analysisOverrides': analysisOverrides,
      if (track['analysisUpdatedAt'] != null)
        'analysisUpdatedAt': track['analysisUpdatedAt'],
      if (track['analysis_updated_at'] != null)
        'analysisUpdatedAt': track['analysis_updated_at'],
      if (track['analysisOverrideRevision'] != null)
        'analysisOverrideRevision': track['analysisOverrideRevision'],
      if (track['analysis_override_revision'] != null)
        'analysisOverrideRevision': track['analysis_override_revision'],
      if (track['analysisOverrideUpdatedAt'] != null)
        'analysisOverrideUpdatedAt': track['analysisOverrideUpdatedAt'],
      if (track['analysis_override_updated_at'] != null)
        'analysisOverrideUpdatedAt': track['analysis_override_updated_at'],
      if (track['isLiked'] is bool) 'isLiked': track['isLiked'],
      if (track['is_liked'] is bool) 'isLiked': track['is_liked'],
      if (likedAccountId != null) 'likedAccountId': likedAccountId,
      if (track['sourceUrl'] is String) 'sourceUrl': track['sourceUrl'],
      if (track['source_url'] is String) 'sourceUrl': track['source_url'],
      if (track['codec'] is String) 'codec': track['codec'],
      if (bitrateKbps != null) 'bitrateKbps': bitrateKbps,
      if (sampleRateHz != null) 'sampleRateHz': sampleRateHz,
      if (track['channels'] != null) 'channels': track['channels'],
      if (contentType is String) 'contentType': contentType,
      if (sizeBytes != null) 'sizeBytes': sizeBytes,
      'artworkKind': artwork.kind.wireValue,
      'analysisRef': trackId.toString(),
    };
    return MediaItem(
      id: trackId.toString(),
      title: track['title'] as String? ?? 'Unknown',
      artist: track['artist'] as String? ?? 'Unknown Artist',
      album: track['album'] as String? ?? 'Unknown Album',
      duration: playlistDuration == null
          ? Duration(seconds: seconds)
          : Duration(milliseconds: playlistDuration),
      artUri: artworkUri,
      extras: playbackExtras,
    );
  }

  /// Metadata-only queue item for a verified prepared-audio backend. No URL,
  /// local-file marker, cache warm or original-audio readiness is manufactured.
  /// Reuses the same track/artwork/analysis mapping as ordinary source resolution.
  static MediaItem buildPreparedMediaItem(Map<String, dynamic> track,
          {String? likedAccountId}) =>
      _mediaItem(
          track,
          readTrackId(track),
          {
            'preparedAudio': true,
            if (track['sourceFileHash'] case final String hash)
              'sourceFileHash': hash,
            if (track['source_file_hash'] case final String hash)
              'source_file_hash': hash,
          },
          likedAccountId);

  static MediaItem buildLocalMediaItem(
    Map<String, dynamic> track,
    int trackId,
    String localPath, {
    String? likedAccountId,
    bool playlistMp3 = false,
  }) {
    // No `url`/`expiresAt`: a local artifact never expires and must not be
    // refreshed against a signed URL. `localPath` is the local-source marker.
    return _mediaItem(track, trackId, {'localPath': localPath}, likedAccountId,
        playlistMp3: playlistMp3);
  }

  static MediaItem buildRemoteMediaItem(
    Map<String, dynamic> track,
    SignedAudioDescriptor descriptor, {
    String? likedAccountId,
  }) {
    return bindRemotePlaybackItem(
        _mediaItem(
            track,
            descriptor.trackId,
            {
              'url': descriptor.url,
              'expiresAt': descriptor.expiresAt.toIso8601String(),
              if (descriptor.contentType != null)
                'contentType': descriptor.contentType,
              if (descriptor.sizeBytes != null)
                'sizeBytes': descriptor.sizeBytes,
              if (descriptor.codec != null) 'codec': descriptor.codec,
              if (descriptor.bitrateKbps != null)
                'bitrateKbps': descriptor.bitrateKbps,
              if (descriptor.sampleRateHz != null)
                'sampleRateHz': descriptor.sampleRateHz,
              if (descriptor.channels != null) 'channels': descriptor.channels,
              if (descriptor.etag != null) 'etag': descriptor.etag,
              if (descriptor.storageKeyVersion != null)
                'storageKeyVersion': descriptor.storageKeyVersion,
            },
            likedAccountId,
            playlistMp3: audioFileExtension(descriptor) == 'mp3'),
        descriptor);
  }
}
