import '../../models/playback_payload.dart';
import '../api/api_client.dart';
import '../api/radio_recommendations.dart';

/// Ranked, metadata-only continuation from the caller's owned Library.
/// Recommendations never grant a playable source.
final class SimilarTrackRadioContinuationSource {
  const SimilarTrackRadioContinuationSource(this._api);

  final ApiClient _api;
  static const maxSeedTrackIds = RadioRecommendations.maxSeedTrackIds;
  static const _maxLimit = 10;

  /// Capture before account or queue preparation awaits. Ordinary playback
  /// signing inherits the same request scope, including on authentication retry.
  Future<T> inRequestAuthSession<T>(
      Future<T> Function(bool Function() authCurrent) action) {
    final scope = _api.captureRequestAuthSession();
    return _api.inAuthSession(
        scope, () => action(() => _api.acceptsAuthSession(scope)));
  }

  Future<List<Map<String, dynamic>>> fetch({
    required String finalTrackId,
    required Iterable<String> earlierTrackIdsNewestFirst,
    required Iterable<String> queueTrackIds,
    required Iterable<String> recentTrackIdsNewestFirst,
    required int limit,
    required bool Function() stillCurrent,
  }) async {
    final seed = _trackId(finalTrackId);
    if (seed == null || limit <= 0 || !stillCurrent()) return const [];
    final seeds = <int>{seed, ..._numericIds(earlierTrackIdsNewestFirst)}
        .take(maxSeedTrackIds)
        .toList();
    // Prioritize recent listening history, then the queue from the tail. Keep
    // the complete exclusions locally even when the request's cap is reached.
    final excluded = <int>{
      ...seeds,
      ..._numericIds(recentTrackIdsNewestFirst),
      ..._numericIds(queueTrackIds),
    };
    final requestLimit = limit.clamp(1, _maxLimit);
    final rows = await RadioRecommendations(_api).continuation(
      seeds: seeds,
      excluded: excluded,
      limit: requestLimit,
      stillCurrent: stillCurrent,
    );
    if (!stillCurrent()) return const [];
    // A sub-second item collapses to zero in ordinary playback geometry.
    return [
      for (final row in rows)
        if (row.durationMs >= 1000)
          buildPlaybackPayload(
            id: row.id,
            title: row.title,
            artist: row.artist,
            album: row.album,
            duration: Duration(milliseconds: row.durationMs),
          )
    ];
  }

  static int? _trackId(String text) {
    final id = int.tryParse(text, radix: 10);
    return id != null &&
            RadioRecommendations.validTrackId(id) &&
            id.toString() == text
        ? id
        : null;
  }

  static Iterable<int> _numericIds(Iterable<String> ids) sync* {
    for (final text in ids) {
      final id = _trackId(text);
      if (id != null) yield id;
    }
  }
}
