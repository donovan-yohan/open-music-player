import 'package:flutter/foundation.dart' show kIsWeb;

import 'api_client.dart';

enum SongRadioMode { playlist, mix }

enum RadioReason { sameArtist, harmonicTempo, similarVibe, closeTempo }

/// Metadata only. A suggestion is neither a source nor playback authority.
typedef RadioSuggestion = ({
  int id,
  String title,
  String? artist,
  String? album,
  int durationMs,
  double? bpm,
  RadioReason reason,
});

final class RadioRecommendations {
  const RadioRecommendations(this._api);
  final ApiClient _api;
  static const maxSeedTrackIds = 8;
  static const _maxExclusions = 128;
  static const _maxExactWebInteger = 9007199254740991;
  static bool validMixBpm(num bpm) => bpm.isFinite && bpm >= 30 && bpm <= 300;
  static bool validTrackId(int id) =>
      id > 0 && (!kIsWeb || id <= _maxExactWebInteger);

  Future<List<RadioSuggestion>> forPlaylist({
    required SongRadioMode mode,
    required Iterable<int> trackIdsNewestFirst,
    double? mixBpm,
    required bool Function() stillCurrent,
  }) async {
    final members = trackIdsNewestFirst.toSet();
    if (members.isEmpty || !members.every(validTrackId)) return const [];
    return _fetch(
        mode: mode,
        mixBpm: mixBpm,
        seeds: members.take(maxSeedTrackIds).toList(),
        excluded: members,
        limit: 5,
        stillCurrent: stillCurrent);
  }

  Future<List<RadioSuggestion>> continuation({
    required List<int> seeds,
    required Set<int> excluded,
    required int limit,
    required bool Function() stillCurrent,
  }) =>
      _fetch(
          mode: null,
          seeds: seeds,
          excluded: excluded,
          limit: limit,
          stillCurrent: stillCurrent);

  Future<List<RadioSuggestion>> _fetch({
    required SongRadioMode? mode,
    double? mixBpm,
    required List<int> seeds,
    required Set<int> excluded,
    required int limit,
    required bool Function() stillCurrent,
  }) async {
    final scope = _api.captureRequestAuthSession();
    bool current() => stillCurrent() && _api.acceptsAuthSession(scope);
    if (!current()) return const [];
    final response = await _api.sessionRequest<Map<String, dynamic>>(
      scope,
      '/radio/recommendations',
      method: 'POST',
      data: {
        if (mode != null) 'mode': mode.name,
        if (mode == SongRadioMode.mix && mixBpm != null && validMixBpm(mixBpm))
          'mixBpm': mixBpm,
        'seedTrackIds': seeds,
        'excludeTrackIds': excluded.take(_maxExclusions).toList(),
        'limit': limit,
      },
      followRedirects: false,
      stillCurrent: current,
      guardAuthRefresh: mode != null,
    );
    if (!current()) return const [];
    final body = response.data;
    final rows = body?['recommendations'];
    final version =
        mode == null ? 'owned-radio-v1' : 'owned-radio-${mode.name}-v2';
    if (body?['algorithmVersion'] != version ||
        rows is! List ||
        rows.length > limit) {
      throw const FormatException('Invalid radio response');
    }

    final tracks = <RadioSuggestion>[];
    final seen = <int>{};
    for (final row in rows) {
      final track = row is Map ? row['track'] : null;
      final reason = switch (row is Map ? row['reason'] : null) {
        'same_artist' when mode != SongRadioMode.mix => RadioReason.sameArtist,
        'harmonic_tempo' => RadioReason.harmonicTempo,
        'similar_vibe' when mode != null => RadioReason.similarVibe,
        'close_tempo' when mode != null => RadioReason.closeTempo,
        _ => null,
      };
      if (track is! Map || reason == null) {
        throw const FormatException('Invalid radio recommendation');
      }
      final id = track['id'];
      final bpm = mode == SongRadioMode.mix ? row['bpm'] : null;
      if (mode == SongRadioMode.mix && (bpm is! num || !validMixBpm(bpm))) {
        throw const FormatException('Invalid mix tempo');
      }
      final title = track['title'];
      final duration = track['durationMs'];
      final artist = track['artist'];
      final album = track['album'];
      if (id is! int ||
          !validTrackId(id) ||
          !seen.add(id) ||
          title is! String ||
          (mode != null && title.trim().isEmpty) ||
          duration is! int ||
          duration <= 0 ||
          duration > _maxExactWebInteger ||
          (artist != null && artist is! String) ||
          (album != null && album is! String)) {
        throw const FormatException('Invalid radio track');
      }
      // The wire limit applies only to the request, not to local membership.
      if (excluded.contains(id)) continue;
      tracks.add((
        id: id,
        title: title,
        artist: artist as String?,
        album: album as String?,
        durationMs: duration,
        bpm: (bpm as num?)?.toDouble(),
        reason: reason
      ));
    }
    return tracks;
  }
}
