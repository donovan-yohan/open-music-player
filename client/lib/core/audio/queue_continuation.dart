/// End-of-queue continuation contract (#352).
///
/// When the listening queue plays past its last item with repeat off,
/// [PlaybackState] asks a [QueueContinuationSource] for more tracks and appends
/// them as an auto-continuation segment instead of going silent. Keeping the
/// shuffle source behind this interface keeps its Library scan out of the
/// playback core. Radio uses the same completion path but also needs the
/// final track, ordered seeds, and the original request's audio auth scope.
library;

/// How many tracks one continuation batch appends.
///
/// Bounds each fetch, not retained history. Long-soak queue pruning is separate.
const int defaultQueueContinuationBatchSize = 20;

/// Supplies playback-json track maps (the shape `PlaybackState.playQueue`
/// consumes) to continue playback past the end of the queue.
abstract class QueueContinuationSource {
  /// Returns at most [limit] tracks, skipping every track whose playback id is
  /// in [excludeTrackIds].
  ///
  /// Implementations MUST NOT swallow their own failures: an offline fetch has
  /// to throw so the caller can degrade to a silent stop rather than append a
  /// partial or stale batch. Returning an empty list means "nothing left to
  /// play", which is a successful answer, not an error.
  Future<List<Map<String, dynamic>>> fetch({
    required Set<String> excludeTrackIds,
    required int limit,
    List<String> recentTrackIds = const [],
  });
}
