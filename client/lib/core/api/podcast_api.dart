part of 'catalog_api.dart';

/// Episodes never become recordings, saved tracks or player sources.
final class PodcastEpisode {
  PodcastEpisode._(this._catalog, this.id, this.show, this.title, this.date,
      this.durationMs, this.sizeBytes, this.mediaType, this.summary, this.page);
  final CatalogApi _catalog;
  final String id, show, title, date, mediaType;
  final int? durationMs, sizeBytes;
  final String? summary;
  final Uri? page;
  bool get current => _catalog.isCurrent;

  static Uri? _publisher(Object? raw) {
    if (raw is! String ||
        raw.length > 4096 ||
        !RegExp(r'^https://[a-zA-Z0-9.-]+(:[0-9]+)?([/?#]|$)').hasMatch(raw) ||
        RegExp(r'[\s\\\x00-\x1f\x7f]|%(?![a-fA-F0-9]{2})').hasMatch(raw)) {
      return null;
    }
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.userInfo.isNotEmpty ||
        uri.port != 443 ||
        uri.hasQuery ||
        uri.hasFragment ||
        !RegExp(r'\.[a-z]{2,63}$').hasMatch(uri.host) ||
        const ['.local', '.internal', '.localhost'].any(uri.host.endsWith) ||
        uri.host
            .split('.')
            .any((s) => s.isEmpty || s.startsWith('-') || s.endsWith('-'))) {
      return null;
    }
    return uri;
  }

  factory PodcastEpisode._parse(CatalogApi catalog, Map<String, dynamic> item) {
    final id = _text(item['id']);
    final type = _text(item['mediaType']);
    final date = item['date'] as String;
    final published = item['publishedAt'] as String;
    final duration = item['durationMs'] as int?;
    final size = item['sizeBytes'];
    final summary = item['summary'] as String?;
    _text(item['showId']);
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id) ||
        !const {'audio/mpeg', 'audio/mp4', 'audio/ogg'}.contains(type) ||
        item['hasArtwork'] is! bool ||
        (duration != null && (duration < 0 || duration > 9007199254740)) ||
        (date.isNotEmpty &&
            (!RegExp(r'^\d{4}-\d\d-\d\d$').hasMatch(date) ||
                DateTime.tryParse('${date}T00:00:00Z')
                        ?.toIso8601String()
                        .split('T')
                        .first !=
                    date)) ||
        !RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)$')
            .hasMatch(published) ||
        DateTime.tryParse(published) == null) {
      _invalid();
    }
    return PodcastEpisode._(
        catalog,
        id,
        _text(item['show']),
        _text(item['title']),
        date,
        duration,
        size is int && size > 0 && size <= 9007199254740991 ? size : null,
        type,
        summary,
        _publisher(item['pageUrl']));
  }

  Future<void> writeAudio(
          CancelToken cancel, Future<void> Function(Uint8List) write) =>
      _catalog._request('/discovery/podcasts/$id/audio',
          cancel: cancel, download: true, read: (response) async {
        final header = response.headers.value;
        final raw = header('content-length') ?? '';
        if (!RegExp(r'^[1-9][0-9]{0,9}$').hasMatch(raw) ||
            int.parse(raw) > 2147483648 ||
            header('x-soundq-episode-id') != id ||
            header('content-type')?.split(';').first.trim().toLowerCase() !=
                mediaType ||
            header('content-range') != null ||
            header('transfer-encoding') != null ||
            (header('content-encoding') ?? 'identity') != 'identity') {
          _invalid();
        }
        var remaining = int.parse(raw);
        await for (final chunk in response.data!.stream) {
          remaining -= chunk.length;
          if (remaining < 0) _invalid();
          for (var start = 0; start < chunk.length; start += 65536) {
            if (!current || cancel.isCancelled) _invalid();
            await write(Uint8List.sublistView(
                chunk, start, (start + 65536).clamp(0, chunk.length)));
          }
        }
        if (remaining != 0) _invalid();
      });
}

final class PodcastPage {
  PodcastPage._(this.episodes, this.more, this.partial, this.period);
  final List<PodcastEpisode> episodes;
  final bool more, partial;
  final String? period;

  // A missing route or disabled instance stays quiet for this Discover visit.
  static Future<PodcastPage?> load(
      CatalogApi catalog, String query, int offset, CancelToken cancel) async {
    if (query.runes.length > 160 || offset < 0 || offset > 100000) _invalid();
    try {
      final data =
          await catalog._json('/discovery/podcasts', cancel: cancel, query: {
        if (query.isNotEmpty) 'q': query,
        'limit': 20,
        'offset': offset,
      });
      if (!(data['enabled'] as bool)) return null;
      final rows = data['results'] as List;
      final more = data['hasMore'] as bool;
      if (rows.length > 20 || (more && rows.isEmpty)) _invalid();
      return PodcastPage._(
          [for (final row in rows) PodcastEpisode._parse(catalog, row)],
          more,
          data['partial'] as bool,
          data['period'] as String?);
    } on ApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }
}
