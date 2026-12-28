import 'package:audio_service/audio_service.dart';

import '../api/catalog_api.dart';
import '../cache/playback_cache_manager.dart';
import '../storage/secure_storage.dart';
import 'playback_analysis_origin.dart';
import 'signed_audio_url_service.dart';

// Never put authority in serializable/public extras or restore it from storage.
final _catalogAudio = Expando<CatalogAudio>();
int _catalogSerial = 0;

CatalogAudio? catalogAudioForItem(MediaItem? item) =>
    item == null ? null : _catalogAudio[item];

MediaItem catalogMediaItem(CatalogAudio audio, {required bool radio}) {
  final song = audio.song;
  final item = MediaItem(
      id: song.mediaId,
      title: song.displayTitle,
      artist: song.artist,
      album: song.album,
      duration: audio.duration,
      extras: {
        'url': 'soundq-catalog:${++_catalogSerial}',
        'discoveryRadio': radio,
      });
  _catalogAudio[item] = audio;
  _borrowedSourceAuthorities[item] = () => audio.available;
  return item;
}

final _remoteBindings = Expando<SignedAudioSourceBinding>();
final _remoteUrlIssuers = Expando<SignedAudioUrlIssuer>();
final _borrowedSourceAuthorities = Expando<bool Function()>();

bool _matchesRemoteUrlIssuer(MediaItem item, SignedAudioUrlIssuer issuer) =>
    item.id == issuer.trackId.toString() &&
    item.extras?['url'] == issuer.url &&
    localArtifactPath(item) == null &&
    item.extras?['preparedAudio'] != true &&
    item.extras?['audioUnavailable'] != true;

/// Issuance provenance is retained even after its permission is revoked.
SignedAudioUrlIssuer? issuedRemoteUrlForItem(MediaItem item) {
  final issuer = _remoteUrlIssuers[item];
  return issuer != null && _matchesRemoteUrlIssuer(item, issuer)
      ? issuer
      : null;
}

/// Legacy direct playback has no rendition receipt to fence the issued URL.
/// Keep the existing stronger rendition admission and borrowed-source guards.
bool Function()? playbackSourceAuthorityForItem(MediaItem item) =>
    borrowedSourceAuthorityForItem(item) ??
    (signedSourceBindingForItem(item) == null
        ? issuedRemoteUrlForItem(item)?.isCurrent
        : null);

bool Function()? borrowedSourceAuthorityForItem(MediaItem item) =>
    _borrowedSourceAuthorities[item];

/// Bind the preview loan to its returned row without changing the incumbent.
MediaItem copyWithBorrowedSourceAuthority(
    MediaItem item, bool Function() authority) {
  final borrowed = copyPlaybackSourceBinding(item, item.copyWith());
  _borrowedSourceAuthorities[borrowed] = authority;
  return borrowed;
}

final _authoredScopes = Expando<AuthSessionScope>();

AuthSessionScope? authoredPlaybackScopeForItem(MediaItem item) =>
    _authoredScopes[item];

void bindAuthoredPlaybackScope(MediaItem item, AuthSessionScope? scope) {
  _authoredScopes[item] = scope;
}

final _cachedMp3Grants = Expando<CachedQueueMp3Grant>();
final _coldMp3Grants = Expando<SignedAudioDescriptor>();

// Evidence custody only; this never issues a URL or cache read grant.
typedef MeasuredQueueRendition = ({
  SignedAudioDescriptor source,
  Duration catalogDuration
});
final _measuredQueueRenditions = Expando<MeasuredQueueRendition>();
MeasuredQueueRendition? measuredQueueRendition(MediaItem item) =>
    _measuredQueueRenditions[item];
void bindMeasuredQueueRendition(
    MediaItem item, MeasuredQueueRendition measured) {
  _measuredQueueRenditions[item] = measured;
}

// Catalog timing admitted on the explicit-download tier, not a source grant
// or decoder measurement. Keep it separate from signed/cache MP3 timing.
final _playlistDownloadDurations = Expando<Duration>();

MediaItem withPlaylistDownloadDuration(MediaItem item, Duration duration) {
  final timed = item.copyWith(duration: duration);
  _playlistDownloadDurations[timed] = duration;
  return timed;
}

Duration? playlistDownloadDurationForItem(MediaItem item) =>
    _playlistDownloadDurations[item];

bool _matchesColdQueueMp3(MediaItem item, SignedAudioDescriptor descriptor) =>
    item.id == descriptor.trackId.toString() &&
    localArtifactPath(item) == null &&
    item.extras?['preparedAudio'] != true &&
    item.extras?['url'] == descriptor.url;

/// Identity of this item's issued source; not permission to read its URL.
SignedAudioDescriptor? issuedColdQueueMp3Source(MediaItem item) {
  final descriptor = _coldMp3Grants[item];
  return descriptor != null && _matchesColdQueueMp3(item, descriptor)
      ? descriptor
      : null;
}

SignedAudioDescriptor? coldQueueMp3GrantFor(MediaItem item) {
  final descriptor = issuedColdQueueMp3Source(item);
  return descriptor != null && hasIssuedColdQueueMp3Grant(descriptor)
      ? descriptor
      : null;
}

final class CachedQueueMp3Grant {
  const CachedQueueMp3Grant._(this._row, this.descriptor);

  final QueueMp3CacheRow _row;
  final SignedAudioDescriptor descriptor;
  String get path => _row.path;

  // Rollback uses the ordinary voice's retained local lease, not the URL.
  bool get authorizationCurrent => isCachedMp3IssuingSessionCurrent(descriptor);
  // An already admitted local file does not consume the remote URL grant.
  bool get localReadCurrent => authorizationCurrent && _row.isCurrent;
  bool get isCurrent => hasIssuedCachedMp3Grant(descriptor) && _row.isCurrent;

  Future<PlaybackCacheLease?> acquireLocal() async {
    if (!localReadCurrent) return null;
    final lease =
        await _row.acquire(stillAuthorized: () => authorizationCurrent);
    if (localReadCurrent) return lease;
    await lease?.release();
    return null;
  }

  bool _matches(MediaItem item) =>
      item.id == descriptor.trackId.toString() &&
      item.extras?['preparedAudio'] != true &&
      localArtifactPath(item) == path;
}

void bindCachedQueueMp3(
    MediaItem item, SignedAudioDescriptor descriptor, QueueMp3CacheRow row) {
  // Keep the cache identity even if it retired between lookup and projection:
  // a refused cache source must never become a generic local-file path.
  final grant = CachedQueueMp3Grant._(row, descriptor);
  if (grant._matches(item)) _cachedMp3Grants[item] = grant;
}

/// The issued cache identity is not a grant to open an evicted pathname.
CachedQueueMp3Grant? issuedCachedQueueMp3Source(MediaItem item) {
  final grant = _cachedMp3Grants[item];
  return grant != null && grant._matches(item) ? grant : null;
}

CachedQueueMp3Grant? cachedQueueMp3GrantFor(MediaItem item) {
  final grant = issuedCachedQueueMp3Source(item);
  return grant != null && grant.isCurrent ? grant : null;
}

/// Match two authenticated MP3 descriptors without treating URL renewal or a
/// catalog duration as a new byte identity.
bool sameQueueMp3Rendition(
    SignedAudioDescriptor prior, SignedAudioDescriptor fresh) {
  final revision = prior.sourceBinding?.sourceRevision;
  return fresh.trackId == prior.trackId &&
      fresh.sizeBytes == prior.sizeBytes &&
      fresh.etag == prior.etag &&
      fresh.storageKeyVersion == prior.storageKeyVersion &&
      (prior.sourceSha256 == null ||
          fresh.sourceSha256 == prior.sourceSha256) &&
      (revision == null || fresh.sourceBinding?.sourceRevision == revision) &&
      audioObjectIdentity(fresh.url) == audioObjectIdentity(prior.url);
}

/// An ordinary-only issue can keep a measurement when its authenticated
/// revision and object still identify the same bytes. Cold/cache acquisition
/// limits do not decide rendition identity, nor does this grant those reads.
bool matchesOrdinaryMeasuredQueueMp3Renewal(
    MediaItem item, SignedAudioDescriptor prior, SignedAudioDescriptor fresh) {
  final revision = prior.sourceBinding?.sourceRevision;
  final binding = signedSourceBindingForItem(item);
  final issuer = issuedRemoteUrlForItem(item);
  if (revision == null ||
      binding == null ||
      !identical(binding, fresh.sourceBinding) ||
      binding.sourceRevision != revision ||
      !binding.authScope.isCurrent ||
      issuer == null ||
      !identical(issuer, fresh.issuer) ||
      !issuer.isCurrent() ||
      fresh.isExpired()) {
    return false;
  }
  if (fresh.etag != null && fresh.sizeBytes != null) {
    return sameQueueMp3Rendition(prior, fresh);
  }
  return fresh.trackId == prior.trackId &&
      (fresh.etag == null || fresh.etag == prior.etag) &&
      (fresh.sizeBytes == null || fresh.sizeBytes == prior.sizeBytes) &&
      (fresh.storageKeyVersion == null ||
          fresh.storageKeyVersion == prior.storageKeyVersion) &&
      (fresh.sourceSha256 == null ||
          prior.sourceSha256 == null ||
          fresh.sourceSha256 == prior.sourceSha256) &&
      audioObjectIdentity(fresh.url) == audioObjectIdentity(prior.url);
}

SignedAudioSourceBinding? signedSourceBindingForItem(MediaItem item) {
  final binding = _remoteBindings[item];
  final url = item.extras?['url'];
  if (binding == null ||
      item.id != binding.trackId.toString() ||
      localArtifactPath(item) != null ||
      item.extras?['preparedAudio'] == true ||
      url is! String ||
      Uri.tryParse(url) != binding.uri) {
    return null;
  }
  return binding;
}

MediaItem bindRemotePlaybackItem(
    MediaItem item, SignedAudioDescriptor descriptor) {
  _remoteBindings[item] = descriptor.sourceBinding;
  final issuer = descriptor.issuer;
  _remoteUrlIssuers[item] =
      issuer != null && _matchesRemoteUrlIssuer(item, issuer) ? issuer : null;
  _borrowedSourceAuthorities[item] = null;
  _coldMp3Grants[item] = _matchesColdQueueMp3(item, descriptor) &&
          hasIssuedColdQueueMp3Grant(descriptor)
      ? descriptor
      : null;
  return item;
}

/// Carry process-only provenance across known metadata-only copies, not over
/// a URL refresh. The receiver still checks the exact admitted URI and owner.
MediaItem copyPlaybackSourceBinding(MediaItem from, MediaItem to) {
  _remoteBindings[to] = signedSourceBindingForItem(from);
  final issuer = issuedRemoteUrlForItem(from);
  _remoteUrlIssuers[to] =
      issuer != null && _matchesRemoteUrlIssuer(to, issuer) ? issuer : null;
  _borrowedSourceAuthorities[to] = from.id == to.id &&
          from.extras?['url'] == to.extras?['url'] &&
          localArtifactPath(from) == localArtifactPath(to) &&
          from.extras?['preparedAudio'] == to.extras?['preparedAudio'] &&
          from.extras?['audioUnavailable'] == to.extras?['audioUnavailable']
      ? borrowedSourceAuthorityForItem(from)
      : null;
  if (from.id == to.id &&
      from.extras?['url'] == to.extras?['url'] &&
      localArtifactPath(from) == localArtifactPath(to)) {
    _authoredScopes[to] = _authoredScopes[from];
    if (_borrowedSourceAuthorities[to] != null) {
      _catalogAudio[to] = _catalogAudio[from];
    }
  }
  final cold = issuedColdQueueMp3Source(from);
  _coldMp3Grants[to] =
      cold != null && _matchesColdQueueMp3(to, cold) ? cold : null;
  final grant = issuedCachedQueueMp3Source(from);
  _cachedMp3Grants[to] = grant != null && grant._matches(to) ? grant : null;
  _measuredQueueRenditions[to] = _measuredQueueRenditions[from];
  final downloadDuration = playlistDownloadDurationForItem(from);
  if (downloadDuration != null &&
      to.duration == downloadDuration &&
      to.id == from.id &&
      localArtifactPath(to) == localArtifactPath(from) &&
      to.extras?['preparedAudio'] != true) {
    _playlistDownloadDurations[to] = downloadDuration;
  }
  copyPlaybackAnalysisOrigin(from, to);
  return to;
}

/// The on-device path of a queued item's local offline artifact, or null when
/// the item is not local. Single source of truth for "is this item local" —
/// both playback and refresh guards key off this.
String? localArtifactPath(MediaItem item) {
  final localPath = item.extras?['localPath'];
  if (localPath is String && localPath.trim().isNotEmpty) {
    return localPath;
  }
  return null;
}

/// Resolves the audio source URI for a queued [MediaItem], preferring a
/// validated local offline artifact over the signed remote URL so playback uses
/// on-device bytes whenever one is present (including offline). Falls back to
/// the signed `url` extra otherwise. Throws when neither is available rather
/// than silently producing an unplayable source.
Uri audioSourceUriForItem(MediaItem item, {bool authored = false}) {
  // Explicit native-only identity, not an original stream or local-file claim.
  // PlaybackEngine rejects this scheme on its legacy consumer.
  if (item.extras?['preparedAudio'] == true) {
    return Uri(scheme: 'soundq-prepared', path: item.id);
  }
  final localPath = localArtifactPath(item);
  if (localPath != null) {
    return Uri.file(localPath);
  }
  final url = item.extras?['url'];
  if (authored && item.extras?['audioUnavailable'] == true) {
    // Authored clip still occupies time, but the engine will not load a voice.
    return Uri(scheme: 'soundq-unavailable', path: item.id);
  }
  if (url is! String || url.trim().isEmpty) {
    throw StateError(
      'Missing audio source for media item ${item.id}; '
      'no local artifact and no signed URL, and the backend stream proxy '
      'fallback is disabled.',
    );
  }
  return Uri.parse(url);
}
