import 'dart:async';

import 'package:flutter/services.dart' show PlatformException;
import 'package:just_audio/just_audio.dart' show PlayerException;

import '../audio/local_audio_artifact_resolver.dart';
import '../audio/signed_audio_url_service.dart';
import '../cache/playback_cache_manager.dart';
import 'timeline_model.dart';

class ResolvedAudioSource {
  final Uri uri;
  final bool isLocal;
  final SignedAudioDescriptor? descriptor;
  final _LocalSourceLease? _lease;
  Future<void>? _released;

  ResolvedAudioSource.local(this.uri, {Future<void> Function()? onRelease})
      : isLocal = true,
        descriptor = null,
        _lease = onRelease == null ? null : _LocalSourceLease(onRelease);

  ResolvedAudioSource._borrowed(this.uri, this._lease)
      : isLocal = true,
        descriptor = null;

  ResolvedAudioSource.remote(this.uri, this.descriptor)
      : isLocal = false,
        _lease = null;

  /// Retain the already-held local lease, not a new cache lookup. Every
  /// consumer holds its own reference through its native unload.
  ResolvedAudioSource? retainLocalLease() {
    final lease = _lease;
    if (_released != null || lease == null) return null;
    lease.references++;
    return ResolvedAudioSource._borrowed(uri, lease);
  }

  /// Exactly one transport owner holds this source through native unload.
  Future<void> release() =>
      _released ??= _lease?.release() ?? Future<void>.value();
}

final class _LocalSourceLease {
  _LocalSourceLease(this._onRelease);
  final Future<void> Function() _onRelease;
  int references = 1;

  Future<void> release() async {
    if (--references == 0) await _onRelease();
  }
}

abstract class TrackAudioDescriptorProvider {
  Future<SignedAudioDescriptor> requireDescriptor(int trackId);
}

class SignedUrlTrackAudioDescriptorProvider
    implements TrackAudioDescriptorProvider {
  SignedUrlTrackAudioDescriptorProvider(this._service);

  final SignedAudioUrlService _service;

  @override
  Future<SignedAudioDescriptor> requireDescriptor(int trackId) {
    return _service.requireDescriptor(trackId);
  }
}

class SharedFetchGate<K, V> {
  final Map<K, Future<V>> _inFlight = {};

  Future<V> run(K key, Future<V> Function() fetch) {
    final existing = _inFlight[key];
    if (existing != null) return existing;
    final future = fetch();
    _inFlight[key] = future;
    return future.whenComplete(() => _inFlight.remove(key));
  }
}

abstract class EngineAudioSourceResolver {
  Future<ResolvedAudioSource> resolve(MixClip clip);

  Future<void> warm(String audioSourceRef, {required Set<String> protect});
}

// Only classify an error at an actual decoder Load/Seek boundary. A signer
// denial is not evidence that a previously issued object link was rejected.
bool isAuthoredObjectRejection(Object error) {
  if (error is SignedAudioUrlException) return false;
  // just_audio load converts native failures to PlayerException; seek can
  // surface a PlatformException directly. Their codes are platform decoder
  // codes, not HTTP status. When present, use explicit HTTP text instead.
  final message = switch (error) {
    PlayerException(:final message) => message,
    PlatformException(:final message) => message,
    StateError(:final message) => message,
    _ => error.toString(),
  };
  return message != null && _objectHttp403.hasMatch(message.trim());
}

// The vendored Dart HTTP reader emits 'HTTP Status Error: <status>'. Native
// backends may surface HTTP error text, but generic source errors aren't proof.
final _objectHttp403 = RegExp(
    r'^(?:Exception: )?(?:Object )?HTTP(?:/\d+(?:\.\d+)?| (?:Status(?: Error)?|Error|Response Code))?[: ]+403(?:[: ]+Forbidden)?$',
    caseSensitive: false);

/// Use the same admitted object identity for passive and explicit renewal.
Uri requireMatchingAuthoredRendition(
    MixClip clip, SignedAudioDescriptor renewed) {
  final original = Uri.parse(clip.audioSourceRef);
  final uri = Uri.parse(renewed.url);
  final revision = clip.signedSource?.sourceRevision;
  final object = clip.authoredObjectIdentity;
  if (original.origin != uri.origin ||
      original.path != uri.path ||
      original.queryParameters['versionId'] !=
          uri.queryParameters['versionId'] ||
      (revision != null && revision != renewed.sourceRevision) ||
      (object?.etag != null && object?.etag != renewed.etag) ||
      (object?.size != null && object?.size != renewed.sizeBytes) ||
      (object?.version != null &&
          object?.version != renewed.storageKeyVersion)) {
    throw StateError(
        'Authored source no longer matches the admitted rendition.');
  }
  return uri;
}

class DirectEngineAudioSourceResolver implements EngineAudioSourceResolver {
  const DirectEngineAudioSourceResolver({
    this.acquireLocal,
    this.signedAudioUrlService,
    this.now = DateTime.now,
  });

  final Future<PlaybackCacheLease?> Function(String path)? acquireLocal;
  final SignedAudioUrlService? signedAudioUrlService;
  final DateTime Function() now;

  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) =>
      resolveForDemand(clip, stillCurrent: () => true);

  Future<ResolvedAudioSource> resolveForDemand(MixClip clip,
      {required bool Function() stillCurrent}) async {
    final uri = Uri.tryParse(clip.audioSourceRef);
    if (uri == null || (!uri.hasScheme && uri.path.isEmpty)) {
      throw ArgumentError(
          'Invalid audio source for ${clip.id}: ${clip.audioSourceRef}');
    }
    if (!uri.hasScheme || uri.scheme == 'file') {
      final localUri = uri.hasScheme ? uri : Uri.file(uri.path);
      final cached = clip.cachedQueueMp3Source;
      if (cached != null) {
        final lease = localUri.toFilePath() == cached.path
            ? await cached.acquireLocal()
            : null;
        if (lease == null) {
          throw StateError(
              'The selected Queue cache row is no longer available');
        }
        return ResolvedAudioSource.local(localUri, onRelease: lease.release);
      }
      final lease = await acquireLocal?.call(localUri.toFilePath());
      return ResolvedAudioSource.local(localUri, onRelease: lease?.release);
    }
    if (clip.authoredArrangement) {
      final expiry = clip.audioSourceExpiresAt;
      final admitted = clip.authoredAuthScope ?? clip.signedSource?.authScope;
      final scope = signedAudioUrlService?.captureRequestScope();
      bool current() =>
          (admitted?.isCurrent ?? (scope == null)) &&
          (scope?.isCurrent ?? true) &&
          stillCurrent();
      if (!current()) {
        throw StateError(
            'Authored clip source authority is no longer current.');
      }
      if (expiry != null && !now().isBefore(expiry)) {
        final renewed =
            await refreshAuthoredSource(clip, stillCurrent: current);
        if (!current()) {
          throw StateError('Authored source renewal is no longer current.');
        }
        if (renewed != null) return renewed;
      }
    }
    return ResolvedAudioSource.remote(uri, null);
  }

  /// Re-sign just this authored object, without publishing a new Queue row or
  /// going through the ordinary/Library grant path. The same helper serves
  /// known expiry and actual object rejection (the two clocks can disagree).
  Future<ResolvedAudioSource?> refreshAuthoredSource(MixClip clip,
      {required bool Function() stillCurrent}) async {
    final signer = signedAudioUrlService;
    final original = Uri.tryParse(clip.audioSourceRef);
    final trackId = int.tryParse(clip.trackId);
    if (!clip.authoredArrangement ||
        clip.audioSourceExpiresAt == null ||
        signer == null ||
        original == null ||
        !(original.isScheme('http') || original.isScheme('https')) ||
        original.host.isEmpty ||
        original.userInfo.isNotEmpty ||
        trackId == null ||
        trackId <= 0) {
      return null;
    }
    final scope = signer.captureRequestScope();
    final admitted = clip.authoredAuthScope ?? clip.signedSource?.authScope;
    bool current() =>
        stillCurrent() &&
        (admitted?.isCurrent ?? (scope == null)) &&
        (scope?.isCurrent ?? true);
    if (!current()) return null;
    final descriptors = await signer.requireAuthoredDescriptors([trackId],
        stillCurrent: current, scope: admitted ?? scope);
    if (!current()) return null;
    final renewed = descriptors[trackId]!;
    return ResolvedAudioSource.remote(
        requireMatchingAuthoredRendition(clip, renewed), renewed);
  }

  @override
  Future<void> warm(String audioSourceRef,
      {required Set<String> protect}) async {}
}

class DefaultEngineAudioSourceResolver implements EngineAudioSourceResolver {
  DefaultEngineAudioSourceResolver({
    TrackAudioDescriptorProvider? descriptorProvider,
    SignedAudioUrlService? signedAudioUrlService,
    LocalAudioArtifactResolver? localResolver,
    PlaybackCacheManager? cacheManager,
    SharedFetchGate<int, SignedAudioDescriptor>? fetchGate,
  })  : _descriptorProvider = descriptorProvider ??
            (signedAudioUrlService == null
                ? null
                : SignedUrlTrackAudioDescriptorProvider(signedAudioUrlService)),
        _localResolver = localResolver,
        _cacheManager = cacheManager,
        _fetchGate = fetchGate ?? SharedFetchGate<int, SignedAudioDescriptor>();

  final TrackAudioDescriptorProvider? _descriptorProvider;
  final LocalAudioArtifactResolver? _localResolver;
  final PlaybackCacheManager? _cacheManager;
  final SharedFetchGate<int, SignedAudioDescriptor> _fetchGate;

  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) async {
    final uri = Uri.tryParse(clip.audioSourceRef);
    if (uri?.scheme == 'file' || clip.audioSourceRef.startsWith('/')) {
      return DirectEngineAudioSourceResolver(
              acquireLocal: _cacheManager?.acquirePath)
          .resolve(clip);
    }
    final trackId = _readTrackId(clip.audioSourceRef);
    final download = await _localResolver?.localAudioPath(trackId);
    if (download != null) {
      return ResolvedAudioSource.local(Uri.file(download));
    }
    final descriptor = await _descriptorFor(trackId);
    final lease = await _cacheManager?.acquire(trackId, descriptor);
    if (lease != null) {
      return ResolvedAudioSource.local(Uri.file(lease.localPath),
          onRelease: lease.release);
    }
    return ResolvedAudioSource.remote(Uri.parse(descriptor.url), descriptor);
  }

  @override
  Future<void> warm(String audioSourceRef,
      {required Set<String> protect}) async {
    final cache = _cacheManager;
    if (cache == null) return;
    try {
      final trackId = _readTrackId(audioSourceRef);
      final protectedIds = protect.map(_readTrackId).toSet();
      if (await _localResolver?.localAudioPath(trackId) != null) return;
      final descriptor = await _descriptorFor(trackId);
      unawaited(cache.warm(trackId, descriptor, protect: protectedIds));
    } catch (_) {
      // Speculative warming must never break playback.
    }
  }

  Future<SignedAudioDescriptor> _descriptorFor(int trackId) {
    final provider = _descriptorProvider;
    if (provider == null) {
      throw StateError(
          'No descriptor provider configured for engine source resolution.');
    }
    return _fetchGate.run(trackId, () => provider.requireDescriptor(trackId));
  }

  int _readTrackId(String audioSourceRef) {
    final parsed = int.tryParse(audioSourceRef);
    if (parsed != null && parsed > 0) return parsed;
    final uri = Uri.tryParse(audioSourceRef);
    if (uri != null) {
      final id =
          int.tryParse(uri.pathSegments.isEmpty ? '' : uri.pathSegments.last);
      if (id != null && id > 0) return id;
    }
    throw const SignedAudioUrlException(
      code: 'INVALID_TRACK_ID',
      message:
          'Mix clip audioSourceRef must be a numeric track id for resolver-backed playback.',
    );
  }
}
