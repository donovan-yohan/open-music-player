part of 'catalog_api.dart';

enum CatalogKind { song, artist, album }

enum CatalogMatch { owned, authorized, linked, candidate }

enum CatalogProvider { library, catalog, youtube, soundcloud }

Never _invalid() => throw const FormatException('Invalid catalog response');
String _text(Object? input) => input is String &&
        input.trim().isNotEmpty &&
        !RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(input)
    ? input
    : _invalid();
int _id(Object? input) =>
    input is int && input > 0 && input <= 9007199254740991 ? input : _invalid();
final _uuid =
    RegExp(r'^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$');
String _uuidOf(Object? value) => value is String &&
        _uuid.hasMatch(value) &&
        value != '00000000-0000-0000-0000-000000000000'
    ? value
    : _invalid();

/// Metadata never grants audio access. Only a server-selected local copy or
/// an exact Library identity can supply a listening action.
final class CatalogEntry {
  CatalogEntry._(
      this.catalog,
      this.kind,
      this.mbid,
      this.title,
      this.artist,
      this.artistMbids,
      this.album,
      this.albumMbid,
      this.version,
      this.durationMs,
      this.releaseDate,
      this.reason,
      this.trackId,
      this.sourceId,
      this.canSave,
      this.indexRef);

  final CatalogApi catalog;
  final CatalogKind kind;
  final String mbid, title;
  final String? artist, album, albumMbid, version, releaseDate, reason;
  final List<String> artistMbids;
  final int? durationMs, trackId;
  final String? sourceId, indexRef;
  final bool canSave;
  (CatalogKind, String) get identity => (kind, mbid);
  String get displayTitle => version == null ? title : '$title · $version';
  bool get playable => trackId != null || sourceId != null;
  String get mediaId => trackId?.toString() ?? 'catalog:$mbid';

  factory CatalogEntry._parse(CatalogApi catalog, Map<String, dynamic> json,
      {bool snapshot = false}) {
    final kind = CatalogKind.values.byName(_text(json['kind']));
    String? optional(String key) =>
        json.containsKey(key) ? _text(json[key]) : null;
    final track = json.containsKey('trackId') ? _id(json['trackId']) : null;
    final source =
        json.containsKey('sourceId') ? _uuidOf(json['sourceId']) : null;
    final canSave = json['canSave'] as bool;
    final ref = optional('indexRef');
    if (snapshot != (ref != null) ||
        (ref != null &&
            (!RegExp(r'^[0-9a-f]{64}\.[0-9a-f]{16}$').hasMatch(ref) ||
                source != null ||
                canSave ||
                kind == CatalogKind.artist))) {
      _invalid();
    }
    final duration = json['durationMs'] as int?;
    if ((kind != CatalogKind.song && (track != null || source != null)) ||
        (canSave && source == null) ||
        (duration != null && (duration < 0 || duration > 2147483647))) {
      _invalid();
    }
    return CatalogEntry._(
        catalog,
        kind,
        _uuidOf(json['mbid']),
        _text(json['title']),
        optional('artist'),
        List.unmodifiable(
            (json['artistMbids'] as List? ?? const []).map(_uuidOf)),
        optional('album'),
        json.containsKey('albumMbid') ? _uuidOf(json['albumMbid']) : null,
        optional('version'),
        duration,
        optional('releaseDate'),
        optional('reason'),
        track,
        source,
        canSave,
        ref);
  }

  /// Apply personal disposition without replacing this tab's public metadata,
  /// release context or recommendation reason with another row's fields.
  CatalogEntry withDisposition(CatalogChange change) {
    final next = change.entry;
    if (indexRef != null ||
        next.indexRef != null ||
        !identical(catalog, next.catalog) ||
        next.identity != identity) {
      return this;
    }
    return _withCopy(
        trackId: next.trackId, sourceId: next.sourceId, canSave: next.canSave);
  }

  CatalogEntry _withCopy(
          {int? trackId, String? sourceId, bool canSave = false}) =>
      CatalogEntry._(
          catalog,
          kind,
          mbid,
          title,
          artist,
          artistMbids,
          album,
          albumMbid,
          version,
          durationMs,
          releaseDate,
          reason,
          trackId,
          sourceId,
          canSave,
          indexRef);
}

final class CatalogPage {
  CatalogPage._(
      this.sequence, this.asOf, this.results, this.hasMore, this.offersEnabled);
  final int sequence;
  final DateTime asOf;
  final List<CatalogEntry> results;
  final bool hasMore, offersEnabled;
}

final class CatalogSource {
  static final _videoPage = RegExp(
      r'^https://(?:www|music)\.youtube\.com/watch\?v=[A-Za-z0-9_-]{11}$');
  static final _cloudPage = RegExp(
      r'^https://soundcloud\.com/([A-Za-z0-9_-]{3,25})/([A-Za-z0-9_-]+)$');
  static const _cloudOwners = {
    'pages',
    'settings',
    'discover',
    'stream',
    'you',
    'search',
    'upload',
    'people',
    'groups',
    'tags',
    'popular',
    'charts',
    'terms-of-use',
    'privacy'
  };
  static const _cloudSections = {
    'sets',
    'likes',
    'tracks',
    'albums',
    'playlists',
    'reposts',
    'followers',
    'following',
    'popular-tracks'
  };

  CatalogSource._(
      this.recording,
      this.id,
      this.provider,
      this.match,
      this.url,
      this.selection,
      this.uploadTitle,
      this.uploader,
      this.durationMs,
      this.audio);
  final CopyAudio? audio;
  final String? uploadTitle, uploader;
  final int? durationMs;
  final CatalogEntry recording;
  final String id;
  final CatalogProvider provider;
  final CatalogMatch match;
  final Uri? url;
  final CatalogEntry? selection;

  factory CatalogSource._parse(
      CatalogEntry recording, Map<String, dynamic> item) {
    final id = _uuidOf(item['sourceId']);
    final provider = CatalogProvider.values.byName(_text(item['provider']));
    final match = CatalogMatch.values.byName(_text(item['match']));
    final canSave = item['canSave'] as bool;
    final track = item.containsKey('trackId') ? _id(item['trackId']) : null;
    Uri? url;
    CatalogEntry? selection;
    switch (provider) {
      case CatalogProvider.library:
        if (match != CatalogMatch.owned ||
            track == null ||
            canSave ||
            item.containsKey('url')) {
          _invalid();
        }
        selection = recording._withCopy(trackId: track);
      case CatalogProvider.catalog:
        if (recording.indexRef != null ||
            match != CatalogMatch.authorized ||
            track != null ||
            item.containsKey('url')) {
          _invalid();
        }
        selection = recording._withCopy(sourceId: id, canSave: canSave);
      case CatalogProvider.youtube:
      case CatalogProvider.soundcloud:
        if ((match != CatalogMatch.linked && match != CatalogMatch.candidate) ||
            track != null ||
            canSave) {
          _invalid();
        }
        final raw = _text(item['url']);
        // Match the canonical link itself, before Uri normalizes its authority,
        // dot segments or escapes. A provider page is never an audio source.
        if (raw.length > 2048) _invalid();
        if (provider == CatalogProvider.youtube) {
          if (!_videoPage.hasMatch(raw)) _invalid();
        } else {
          final path = _cloudPage.firstMatch(raw);
          if (path == null ||
              _cloudOwners.contains(path[1]!.toLowerCase()) ||
              _cloudSections.contains(path[2]!.toLowerCase())) {
            _invalid();
          }
        }
        url = Uri.parse(raw);
    }
    String? label(String field) {
      if (!item.containsKey(field)) return null;
      final value = _text(item[field]);
      if (url == null || value.runes.length > 256) _invalid();
      return value;
    }

    final duration =
        item.containsKey('durationMs') ? _id(item['durationMs']) : null;
    if (duration != null && (url == null || duration > 2147483647)) _invalid();
    return CatalogSource._(
        recording,
        id,
        provider,
        match,
        url,
        selection,
        label('uploadTitle'),
        label('uploader'),
        duration,
        selection == null ? null : _audio(item['audio']));
  }
}

// A personal rejection identifies one decision. It is never a playable copy.
final class HiddenCatalogSource {
  HiddenCatalogSource._(this.recording, this.id, this.rejectionId, this.label);
  final CatalogEntry recording;
  final String id, rejectionId, label;
}

final class CatalogSources {
  CatalogSources._(
      {required this.recording,
      required this.sources,
      required this.hidden,
      required this.partial,
      required this.soulseekSearchId});
  final CatalogEntry recording;
  final List<CatalogSource> sources;
  final List<HiddenCatalogSource>? hidden;
  final bool partial;
  final String? soulseekSearchId;
}

typedef CopyAudio = ({
  String? format,
  String? origin,
  int? sizeBytes,
  int? durationMs,
  int? bitrateKbps,
  int? sampleRateHz
});
CopyAudio? _audio(Object? data) {
  if (data is! Map) return null;
  const formats = {
    'mp3',
    'flac',
    'opus',
    'vorbis',
    'aac',
    'alac',
    'wav',
    'aiff'
  };
  const origins = {'youtube', 'soundcloud', 'catalog'};
  int? positive(Object? n) =>
      n is int && n > 0 && n <= 9007199254740991 ? n : null;
  return (
    format: formats.lookup(data['format']),
    origin: origins.lookup(data['origin']),
    sizeBytes: positive(data['sizeBytes']),
    durationMs: positive(data['durationMs']),
    bitrateKbps: positive(data['bitrateKbps']),
    sampleRateHz: positive(data['sampleRateHz'])
  );
}

typedef PeerListing = ({
  String format,
  int sizeBytes,
  int? durationMs,
  int? bitrateKbps,
  int? sampleRateHz,
  int? bitDepth
});
typedef PeerResults = ({bool partial, List<PeerListing> listings});

PeerListing _listing(Map<String, dynamic> data) {
  const formats = {
    'flac',
    'mp3',
    'opus',
    'ogg',
    'wav',
    'm4a',
    'aac',
    'alac',
    'aiff'
  };
  int? number(String key, int max) {
    if (!data.containsKey(key)) return null;
    final value = _id(data[key]);
    return value <= max ? value : _invalid();
  }

  return (
    format: formats.lookup(data['format']) ?? _invalid(),
    sizeBytes: number('sizeBytes', 1099511627776) ?? _invalid(),
    durationMs: number('durationMs', 86400000),
    bitrateKbps: number('bitrateKbps', 20000),
    sampleRateHz: number('sampleRateHz', 768000),
    bitDepth: number('bitDepth', 64)
  );
}

typedef CatalogOffer = ({String title, String indexer, int sizeBytes});
typedef CatalogOffers = ({List<CatalogOffer> offers, bool partial});
typedef CatalogSave = ({
  int trackId,
  bool saved,
  bool added,
  Playlist? playlist
});
typedef CatalogChange = ({
  CatalogEntry entry,
  String? changedSource,
  int? playlistId,
});

/// Only a private detail accepted by its original account can open suggestions.
final class CatalogPlaylist {
  CatalogPlaylist._(this._catalog, this.playlist, this._current);
  final CatalogApi _catalog;
  final Playlist playlist;
  final bool Function() _current;
  bool get isCurrent => _catalog.isCurrent && _current();
}
