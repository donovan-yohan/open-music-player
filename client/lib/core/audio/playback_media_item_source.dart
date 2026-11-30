import 'package:audio_service/audio_service.dart';

import 'playback_analysis_origin.dart';
import 'signed_audio_url_service.dart';

// Never put authority in serializable/public extras or restore it from storage.
final _remoteBindings = Expando<SignedAudioSourceBinding>();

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
  return item;
}

/// Carry process-only provenance across known metadata-only copies, not over
/// a URL refresh. The receiver still checks the exact admitted URI and owner.
MediaItem copyPlaybackSourceBinding(MediaItem from, MediaItem to) {
  _remoteBindings[to] = signedSourceBindingForItem(from);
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
Uri audioSourceUriForItem(MediaItem item) {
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
  if (url is! String || url.trim().isEmpty) {
    throw StateError(
      'Missing audio source for media item ${item.id}; '
      'no local artifact and no signed URL, and the backend stream proxy '
      'fallback is disabled.',
    );
  }
  return Uri.parse(url);
}
