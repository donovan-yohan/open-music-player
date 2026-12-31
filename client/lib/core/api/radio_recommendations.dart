import 'dart:convert';
import 'package:dio/dio.dart' show CancelToken;
import 'catalog_api.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import 'api_client.dart';

enum SongRadioMode { playlist, mix }

enum RadioReason {
  sameArtist,
  harmonicTempo,
  similarVibe,
  closeTempo,
  yourTaste,
  newRelease,
  relatedSong
}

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

enum RadioSources { all, library, catalog }

enum RadioContext { playlist, library, song }

sealed class RadioPick {
  const RadioPick();
}

final class OwnedPick extends RadioPick {
  const OwnedPick(this.track);
  final RadioSuggestion track;
}

final class StreamPick extends RadioPick {
  const StreamPick(this.recording, this.bpm, this.reason);
  final CatalogEntry recording;
  final double? bpm;
  final RadioReason reason;
}

/// Advance a long station through a stable exclusion window. These are rank
/// positions, not audio grants. The caller still screens the full local queue.
final class RadioWindow {
  static const maxOffset = 512;
  static const memoryLimit = maxOffset + RadioRecommendations._maxExclusions;
  List<int>? _tracks;
  List<String>? _recordings;
  int _offset = 0;
  bool _filtered = false;
  bool get locallyFiltered => _filtered;
}

final class RadioRecommendations {
  const RadioRecommendations(this._api);
  final ApiClient _api;
  static const pageSize = 5;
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
    return (await page(
            context: RadioContext.song,
            sources: RadioSources.library,
            mode: mode,
            mixBpm: mixBpm,
            seeds: members.take(maxSeedTrackIds).toList(),
            excluded: members,
            stillCurrent: stillCurrent))
        .whereType<OwnedPick>()
        .map((p) => p.track)
        .toList();
  }

  Future<List<RadioPick>> page({
    required RadioContext context,
    required RadioSources sources,
    required SongRadioMode mode,
    int? playlistId,
    String? seedMbid,
    double? mixBpm,
    List<int> seeds = const [],
    Set<int> excluded = const {},
    Set<String> excludeMbids = const {},
    int? variation,
    RadioWindow? window,
    int limit = pageSize,
    CancelToken? cancel,
    required bool Function() stillCurrent,
  }) async {
    final api = CatalogApi(_api);
    bool current() => stillCurrent() && api.isCurrent;
    if (!current()) return const [];
    if ((context == RadioContext.playlist) != (playlistId != null) ||
        (playlistId != null &&
            (!validTrackId(playlistId) || seeds.isNotEmpty)) ||
        (seedMbid != null &&
            (context != RadioContext.song ||
                seeds.isNotEmpty ||
                !CatalogApi.validRecordingId(seedMbid))) ||
        (context == RadioContext.song && seedMbid == null && seeds.isEmpty) ||
        seeds.length > 8 ||
        !seeds.every(validTrackId) ||
        !excluded.every(validTrackId) ||
        !excludeMbids.every(CatalogApi.validRecordingId) ||
        limit < 1 ||
        limit > 10 ||
        (variation != null && (variation < 0 || variation > 0x7fffffff))) {
      throw ArgumentError('Invalid radio context');
    }
    final ids = window?._tracks ?? excluded.take(_maxExclusions).toList();
    final mbids = window?._recordings ?? excludeMbids.take(32).toList();
    final data = <String, dynamic>{
      'context': context.name,
      'sources': sources.name,
      'mode': mode.name,
      if (playlistId != null) 'playlistId': playlistId,
      if (seedMbid != null) 'seedMbid': seedMbid,
      if (seeds.isNotEmpty) 'seedTrackIds': seeds,
      if (ids.isNotEmpty) 'excludeTrackIds': ids,
      if (mbids.isNotEmpty) 'excludeMbids': mbids,
      if (variation != null) 'variation': variation,
      if (mode == SongRadioMode.mix && mixBpm != null && validMixBpm(mixBpm))
        'mixBpm': mixBpm,
      'limit': limit,
    };
    // Reserve room for the largest offset before freezing the wire exclusions.
    final maxBody = {
      ...data,
      if (window != null) 'offset': RadioWindow.maxOffset
    };
    while (jsonEncode(maxBody).length > 4096) {
      ids.removeLast();
    }
    for (var attempt = 0; attempt < 3; attempt++) {
      if (window != null && window._offset != 0) {
        data['offset'] = window._offset;
      }
      late final Map<String, dynamic> body;
      try {
        body = await api
            .readRadioPage({...data}, current: current, cancel: cancel);
      } catch (_) {
        if (!current()) return const [];
        rethrow;
      }
      if (!current()) return const [];
      final rows = body['recommendations'];
      if (body['algorithmVersion'] != 'context-radio-v3' ||
          rows is! List ||
          rows.length > limit) {
        throw const FormatException('Invalid radio response');
      }
      final picks =
          _decode(rows, api, mode, sources, excluded, excludeMbids, seedMbid);
      if (window == null) return picks;
      final scanning = window._offset > 0 ||
          ids.length < excluded.length ||
          mbids.length < excludeMbids.length;
      window._filtered = scanning && rows.isNotEmpty && picks.isEmpty;
      if (scanning) {
        window._tracks = ids;
        window._recordings = mbids;
        window._offset =
            (window._offset + rows.length).clamp(0, RadioWindow.maxOffset);
      }
      if (!window._filtered) return picks;
    }
    return const [];
  }

  List<RadioPick> _decode(
      List<dynamic> rows,
      CatalogApi api,
      SongRadioMode mode,
      RadioSources sources,
      Set<int> excluded,
      Set<String> excludeMbids,
      String? seedMbid) {
    final tracks = <RadioPick>[];
    final seen = <int>{};
    final recordings = <String>{};
    for (final row in rows) {
      if (row is! Map ||
          row.containsKey('track') == row.containsKey('recording')) {
        throw const FormatException('Invalid radio source');
      }
      final reason = switch (row['reason']) {
        'same_artist' => RadioReason.sameArtist,
        'harmonic_tempo' => RadioReason.harmonicTempo,
        'similar_vibe' => RadioReason.similarVibe,
        'close_tempo' => RadioReason.closeTempo,
        'your_taste' => RadioReason.yourTaste,
        'new_release' => RadioReason.newRelease,
        'related_song' => RadioReason.relatedSong,
        _ => throw const FormatException('Invalid radio reason')
      };
      final bpm = row['bpm'];
      if (mode == SongRadioMode.mix
          ? bpm is! num || !validMixBpm(bpm)
          : row.containsKey('bpm')) {
        throw const FormatException('Invalid mix tempo');
      }
      if (row.containsKey('recording')) {
        if (sources == RadioSources.library) {
          throw const FormatException('Unexpected recording');
        }
        final entry = api.radioRecording(row['recording']);
        if (!recordings.add(entry.mbid)) {
          throw const FormatException('Duplicate recording');
        }
        if (api.allows(entry) &&
            !excludeMbids.contains(entry.mbid) &&
            seedMbid != entry.mbid) {
          tracks.add(StreamPick(entry, (bpm as num?)?.toDouble(), reason));
        }
        continue;
      }
      final track = row['track'];
      if (sources == RadioSources.catalog || track is! Map) {
        throw const FormatException('Unexpected Library track');
      }
      final id = track['id'];
      final title = track['title'];
      final duration = track['durationMs'];
      final artist = track['artist'];
      final album = track['album'];
      if (id is! int ||
          !validTrackId(id) ||
          !seen.add(id) ||
          title is! String ||
          title.trim().isEmpty ||
          duration is! int ||
          duration <= 0 ||
          duration > _maxExactWebInteger ||
          (artist != null && artist is! String) ||
          (album != null && album is! String)) {
        throw const FormatException('Invalid radio track');
      }
      // The wire limit applies only to the request, not to local membership.
      if (excluded.contains(id)) continue;
      tracks.add(OwnedPick((
        id: id,
        title: title,
        artist: artist as String?,
        album: album as String?,
        durationMs: duration,
        bpm: (bpm as num?)?.toDouble(),
        reason: reason
      )));
    }
    return tracks;
  }
}
