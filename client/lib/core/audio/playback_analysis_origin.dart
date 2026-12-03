import 'package:audio_service/audio_service.dart';

import '../../models/track_analysis.dart';

/// Local custody for a timing handoff, not analyzer rendition provenance.
/// An empty origin is different from ordinary data with no request origin.
class PlaybackAnalysisOrigin {
  PlaybackAnalysisOrigin(Iterable<String> queueItemIds, this.allows)
      : queueItemIds = List.unmodifiable(queueItemIds);

  static final none = PlaybackAnalysisOrigin(const [], (_, __) => false);

  final List<String> queueItemIds;
  final bool Function(String queueItemId, MediaItem item) allows;

  /// A cache merge cannot give either input new playback recipients.
  PlaybackAnalysisOrigin intersect(PlaybackAnalysisOrigin other) {
    if (identical(this, other)) return this;
    final ids = queueItemIds.toSet().intersection(other.queueItemIds.toSet());
    return ids.isEmpty
        ? none
        : PlaybackAnalysisOrigin(
            ids,
            (id, item) => allows(id, item) && other.allows(id, item),
          );
  }
}

typedef PlaybackAnalysisUpdate = ({
  String trackId,
  TrackAnalysis analysis,
  PlaybackAnalysisOrigin origin,
});

// Both cache values and the installed MediaItems are immutable. Keep custody
// through their in-process copies without serializing it with timing metadata.
final _origins = Expando<PlaybackAnalysisOrigin>();
final _playbackEchoes = Expando<bool>();

PlaybackAnalysisOrigin? playbackAnalysisOriginOf(Object value) =>
    _origins[value];

void setPlaybackAnalysisOrigin(Object value, PlaybackAnalysisOrigin? origin) {
  _origins[value] = origin;
}

void copyPlaybackAnalysisOrigin(Object from, Object to) {
  _origins[to] = _origins[from];
}

/// A projection of timing already installed by a request handoff is a local
/// echo, not another analysis observation. Untagged ordinary MediaItems still
/// supply their own compact metadata.
void markPlaybackAnalysisProjection(MediaItem item, TrackAnalysis analysis) {
  final origin = _origins[item];
  if (origin == null) return;
  _origins[analysis] = origin;
  _playbackEchoes[analysis] = true;
}

bool isPlaybackAnalysisEcho(TrackAnalysis analysis) =>
    _playbackEchoes[analysis] == true;
