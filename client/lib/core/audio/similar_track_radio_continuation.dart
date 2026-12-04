import 'package:flutter/foundation.dart' show kIsWeb;

import '../../models/playback_payload.dart';
import '../api/api_client.dart';

/// Ranked, metadata-only continuation from the caller's owned Library.
/// Recommendations never grant a playable source.
final class SimilarTrackRadioContinuationSource {
  const SimilarTrackRadioContinuationSource(this._api);

  final ApiClient _api;
  static const maxSeedTrackIds = 8;
  static const _maxExclusions = 128;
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
    final response = await _api.sessionRequest<Map<String, dynamic>>(
      _api.captureRequestAuthSession(),
      '/radio/recommendations',
      method: 'POST',
      data: {
        'seedTrackIds': seeds,
        'excludeTrackIds': excluded.take(_maxExclusions).toList(),
        'limit': requestLimit,
      },
      followRedirects: false,
      stillCurrent: stillCurrent,
    );
    if (!stillCurrent()) return const [];
    final body = response.data;
    final rows = body?['recommendations'];
    if (body?['algorithmVersion'] != 'owned-radio-v1' ||
        rows is! List ||
        rows.length > requestLimit) {
      throw const FormatException('Invalid radio response');
    }

    final tracks = <Map<String, dynamic>>[];
    final seen = <int>{};
    for (final row in rows) {
      final track = row is Map ? row['track'] : null;
      final reason = row is Map ? row['reason'] : null;
      if (track is! Map ||
          (reason != 'harmonic_tempo' && reason != 'same_artist')) {
        throw const FormatException('Invalid radio recommendation');
      }
      final id = track['id'];
      final title = track['title'];
      final duration = track['durationMs'];
      final artist = track['artist'];
      final album = track['album'];
      if (id is! int ||
          !_validTrackId(id) ||
          !seen.add(id) ||
          title is! String ||
          duration is! int ||
          duration <= 0 ||
          duration > _maxExactWebInteger ||
          (artist != null && artist is! String) ||
          (album != null && album is! String)) {
        throw const FormatException('Invalid radio track');
      }
      // Existing ordinary playback geometry uses whole seconds. Do not queue
      // an item whose duration would collapse to zero at that precision.
      if (excluded.contains(id) || duration < 1000) continue;
      tracks.add(buildPlaybackPayload(
        id: id,
        title: title,
        artist: artist as String?,
        album: album as String?,
        duration: Duration(milliseconds: duration),
      ));
    }
    return tracks;
  }

  static const _maxExactWebInteger = 9007199254740991;
  static bool _validTrackId(int id) =>
      id > 0 && (!kIsWeb || id <= _maxExactWebInteger);

  static int? _trackId(String text) {
    final id = int.tryParse(text, radix: 10);
    return id != null && _validTrackId(id) && id.toString() == text ? id : null;
  }

  static Iterable<int> _numericIds(Iterable<String> ids) sync* {
    for (final text in ids) {
      final id = _trackId(text);
      if (id != null) yield id;
    }
  }
}
