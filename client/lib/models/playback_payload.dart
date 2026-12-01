import 'track_analysis.dart';

final _playlistQueuePayloads = Expando<bool>();

/// Retains a catalog duration on a plain playlist Queue dispatch. The opt-in
/// belongs to this map, not to arbitrary JSON that happens to have the key.
Map<String, dynamic> withPlaylistQueueDurationHint(
  Map<String, dynamic> track,
  int? durationMs,
) {
  if (durationMs == null || durationMs <= 0) return track;
  final payload = Map<String, dynamic>.unmodifiable({
    ...track,
    'duration_ms': durationMs,
  });
  _playlistQueuePayloads[payload] = true;
  return payload;
}

Duration? playlistQueueDurationHint(Map<String, dynamic> payload) =>
    _playlistQueuePayloads[payload] == true
        ? Duration(milliseconds: payload['duration_ms'] as int)
        : null;

/// Builds the canonical map consumed by playback queue/source resolution.
///
/// [id] deliberately preserves the source contract: library/search/album
/// callers provide an `int`, while queue API models provide their textual
/// playback track id. Callers convert their source duration to [Duration], so
/// millisecond and whole-second contracts cannot be confused inside the map.
Map<String, dynamic> buildPlaybackPayload({
  required Object id,
  required String title,
  String? artist,
  String? album,
  required Duration duration,
  String? artworkUrl,
  String? artworkKind,
  TrackAnalysis? analysis,
  bool? isLiked,
  String? sourceUrl,
  String? codec,
  int? bitrateKbps,
  int? sampleRateHz,
  int? channels,
  String? contentType,
  int? sizeBytes,
}) {
  final trimmedSourceUrl = _nonEmptyTrimmed(sourceUrl);
  return {
    'id': id,
    'title': title,
    'artist': artist,
    'album': album,
    'duration': duration.inSeconds,
    'artwork_url': artworkUrl,
    if (artworkKind != null) 'artwork_kind': artworkKind,
    if (isLiked != null) 'isLiked': isLiked,
    if (trimmedSourceUrl != null) 'sourceUrl': trimmedSourceUrl,
    if (codec != null) 'codec': codec,
    if (bitrateKbps != null) 'bitrateKbps': bitrateKbps,
    if (sampleRateHz != null) 'sampleRateHz': sampleRateHz,
    if (channels != null) 'channels': channels,
    if (contentType != null) 'contentType': contentType,
    if (sizeBytes != null) 'sizeBytes': sizeBytes,
    ...analysisPlaybackFields(analysis),
  };
}

String? _nonEmptyTrimmed(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}
