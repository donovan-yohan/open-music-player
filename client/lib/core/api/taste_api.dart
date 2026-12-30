part of 'catalog_api.dart';

const _tastePath = '/me/discovery/taste/imports';
const _matchPath = '$_tastePath/match';
const _picksPath = '/me/discovery/picks';

enum TasteSource {
  youtube('YouTube Music'),
  spotify('Spotify');

  const TasteSource(this.label);
  final String label;
  TasteSource get other => this == youtube ? spotify : youtube;
}

/// This is the entire projection allowed to leave the Mac after review.
final class TasteSong {
  const TasteSong._(this.artist, this.title, this.weight);
  final String artist, title;
  final int weight;

  factory TasteSong.parse(Object? data) {
    if (data is! Map || data.length != 3) _invalid();
    String field(String name, int maxBytes) {
      final s = _text(data[name]);
      if (s != s.trim() ||
          s.contains('://') ||
          s.contains('\uFFFD') ||
          utf8.encode(s).length > maxBytes) {
        _invalid();
      }
      return s;
    }

    final weight = _id(data['weight']);
    if (weight > 100) _invalid();
    return TasteSong._(field('artist', 160), field('title', 240), weight);
  }

  Map<String, Object> _payload() =>
      {'artist': artist, 'title': title, 'weight': weight};

  (String, String, int) get _identity => (artist, title, weight);
}

final class TasteSelection {
  TasteSelection._(this.songCount, this.artistCount, this.samples);

  factory TasteSelection._parse(Object? data, {int limit = 2048}) {
    if (data
        case {
          'songCount': final int songs,
          'artistCount': final int artists,
          'samples': final List rows,
        }
        when songs >= 0 &&
            songs <= limit &&
            artists >= 0 &&
            artists <= songs &&
            (songs == 0) == (artists == 0) &&
            rows.length == artists.clamp(0, 3)) {
      final samples = List<TasteSong>.unmodifiable(rows.map(TasteSong.parse));
      if (samples.map((s) => s.artist).toSet().length != rows.length) {
        _invalid();
      }
      return TasteSelection._(songs, artists, samples);
    }
    _invalid();
  }

  final int songCount, artistCount;
  final List<TasteSong> samples;

  bool _same(TasteSelection other) =>
      songCount == other.songCount &&
      artistCount == other.artistCount &&
      listEquals([for (final s in samples) s._identity],
          [for (final s in other.samples) s._identity]);
}

/// Both imports share one account revision. Matching is reviewed against the
/// combined samples, but a replacement must acknowledge its own selection.
final class TasteProfile {
  TasteProfile._(this._api, Map<String, dynamic> data)
      : revision = _tasteRevision(data),
        _combined = TasteSelection._parse(data, limit: 4096),
        onlineArtistCount = data['onlineArtistCount'] as int,
        canMatch = data['canMatch'] as bool {
    final imports = data['imports'];
    if (imports is! Map || imports.length != TasteSource.values.length) {
      _invalid();
    }
    _imports = {
      for (final source in TasteSource.values)
        source: TasteSelection._parse(imports[source.name]),
    };
    final youtube = selection(TasteSource.youtube);
    final spotify = selection(TasteSource.spotify);
    if ((revision == 'none' && songCount != 0) ||
        onlineArtistCount < 0 ||
        onlineArtistCount > samples.length ||
        (canMatch && (onlineArtistCount != 0 || samples.isEmpty)) ||
        songCount > youtube.songCount + spotify.songCount ||
        artistCount > youtube.artistCount + spotify.artistCount ||
        _imports.values.any(
            (s) => s.songCount > songCount || s.artistCount > artistCount) ||
        (youtube.songCount == 0 && !spotify._same(_combined)) ||
        (spotify.songCount == 0 && !youtube._same(_combined))) {
      _invalid();
    }
  }

  final CatalogApi _api;
  final String revision;
  final int onlineArtistCount;
  final bool canMatch;
  final TasteSelection _combined;
  late final Map<TasteSource, TasteSelection> _imports;
  int get songCount => _combined.songCount;
  int get artistCount => _combined.artistCount;
  List<TasteSong> get samples => _combined.samples;
  TasteSelection selection(TasteSource source) => _imports[source]!;

  bool _sameSelection(TasteProfile other) =>
      _combined._same(other._combined) &&
      TasteSource.values.every((s) => selection(s)._same(other.selection(s)));

  Future<TasteProfile> replace(TasteSource source, List<TasteSong> songs,
      {required bool Function() current}) async {
    _api._check(songs.isNotEmpty && songs.length <= 2048);
    final updated = await _write(
        _tastePath,
        {
          'source': source.name,
          'songs': [for (final song in songs) song._payload()]
        },
        current);
    final unchanged = updated.revision == revision;
    final saved = updated.selection(source);
    if (!selection(source.other)._same(updated.selection(source.other)) ||
        saved.songCount != songs.length ||
        saved.samples
            .any((s) => !songs.any((v) => v._identity == s._identity)) ||
        (unchanged && !_sameSelection(updated)) ||
        updated.onlineArtistCount != (unchanged ? onlineArtistCount : 0)) {
      _invalid();
    }
    return updated;
  }

  Future<TasteProfile> remove(TasteSource source,
      {required bool Function() current}) async {
    _api._check(selection(source).songCount > 0);
    final updated = await _write(
        _tastePath, {'source': source.name, 'remove': true}, current);
    if (updated.selection(source).songCount != 0 ||
        !selection(source.other)._same(updated.selection(source.other)) ||
        updated.onlineArtistCount != 0 ||
        updated.revision == revision ||
        updated.revision == 'none') {
      _invalid();
    }
    return updated;
  }

  Future<TasteProfile> match(bool enabled,
      {required bool Function() current}) async {
    _api._check(enabled
        ? canMatch && _api._artistMatch?.revision != revision
        : songCount > 0);
    final lookup = enabled ? Completer<void>() : null;
    if (lookup != null) {
      _api._artistMatch = (revision: revision, settled: lookup.future);
    }
    try {
      final updated = await _write(_matchPath, {'enabled': enabled}, current);
      if (!_sameSelection(updated) ||
          updated.revision == revision ||
          (!enabled && updated.onlineArtistCount != 0)) {
        _invalid();
      }
      return updated;
    } finally {
      if (lookup != null) {
        if (identical(_api._artistMatch?.settled, lookup.future)) {
          _api._artistMatch = null;
        }
        lookup.complete();
      }
    }
  }

  Future<TasteProfile> _write(
      String path, Map<String, Object> fields, bool Function() current) async {
    final data = await _api._json(path,
        current: current, write: true, body: {'revision': revision, ...fields});
    final updated = TasteProfile._(_api, data);
    if (updated.revision != revision) _api._picksRead = null;
    return updated;
  }
}

String _tasteRevision(Map<String, dynamic> data) =>
    data['revision'] == 'none' ? 'none' : _uuidOf(data['revision']);

enum PickStatus { noProfile, noCatalog, ready, empty, pending, cooldown }

typedef PersonalPicks = ({
  PickStatus status,
  bool online,
  DateTime? indexAsOf,
  List<CatalogEntry> songs,
  List<CatalogEntry> releases
});
typedef LibraryStarter = ({int id, String title, String artist});

DateTime _indexTimestamp(Object? value) {
  final stamp = _text(value);
  if (!RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z$').hasMatch(stamp)) {
    _invalid();
  }
  // DateTime.parse normalizes impossible dates and overflowing clock fields.
  final date = DateTime.parse(stamp);
  if (!date.toIso8601String().startsWith(stamp.substring(0, 19))) _invalid();
  return date;
}

extension PersonalDiscovery on CatalogApi {
  ({String revision, Future<void> settled})? get pendingArtistMatch =>
      isCurrent ? _artistMatch : null;

  Future<TasteProfile> taste({CancelToken? cancel}) async =>
      TasteProfile._(this, await _json(_tastePath, cancel: cancel));

  // The server claims a daily attempt before fetching. A search hides the
  // shelf, not the account's request. Only share the unfinished read.
  Future<PersonalPicks> personalPicks() {
    _check();
    if (_picksRead case final pending?) return pending.result;
    final owner = Object();
    final result = _readPicks(owner).whenComplete(() {
      if (identical(_picksRead?.owner, owner)) _picksRead = null;
    });
    _picksRead = (owner: owner, result: result);
    return result;
  }

  Future<PersonalPicks> _readPicks(Object owner) async {
    final edits = <String, CatalogChange>{};
    void observe() {
      final change = changes.value;
      if (change != null) edits[change.entry.mbid] = change;
    }

    changes.addListener(observe);
    final Map<String, dynamic> data;
    try {
      data = await _json(_picksPath);
    } finally {
      changes.removeListener(observe);
    }
    _check(identical(_picksRead?.owner, owner));
    final revision = _tasteRevision(data);
    final source = data['source'];
    final status = switch ((source, data['status'])) {
      ('none', 'no_profile') => PickStatus.noProfile,
      ('none', 'no_catalog') => PickStatus.noCatalog,
      ('catalog' || 'musicbrainz' || 'index', 'ready') => PickStatus.ready,
      ('catalog' || 'musicbrainz', 'empty') => PickStatus.empty,
      ('musicbrainz', 'pending') => PickStatus.pending,
      ('musicbrainz', 'cooldown') => PickStatus.cooldown,
      _ => _invalid(),
    };
    if ((source == 'index') != data.containsKey('indexAsOf')) _invalid();
    final indexAsOf =
        source == 'index' ? _indexTimestamp(data['indexAsOf']) : null;
    final refs = data['indexRefs'];
    if (data.containsKey('indexRefs') &&
        (indexAsOf == null || refs is! Map<String, dynamic>)) {
      _invalid();
    }
    final seen = <String>{};
    List<CatalogEntry> shelf(String field) {
      final rows = data[field] as List;
      if (rows.length > 20) _invalid();
      return rows.map((item) {
        if (item is! Map<String, dynamic> || item.containsKey('indexRef')) {
          _invalid();
        }
        final entry = refs == null
            ? CatalogEntry._parse(this, item)
            : CatalogEntry._parse(
                this, {...item, 'indexRef': refs[item['mbid']]},
                snapshot: true);
        if (entry.kind != CatalogKind.song ||
            entry.trackId != null ||
            !seen.add(entry.mbid) ||
            (source != 'catalog' && entry.playable)) {
          _invalid();
        }
        if (field == 'releases') {
          final day = entry.releaseDate ?? '';
          if (day.length != 10 ||
              DateTime.tryParse('${day}T00:00:00Z')
                      ?.toIso8601String()
                      .split('T')
                      .first !=
                  day) {
            _invalid();
          }
        }
        if (indexAsOf != null) return entry;
        final edit = edits[entry.mbid];
        return edit == null ? entry : entry.withDisposition(edit);
      }).toList(growable: false);
    }

    final songs = shelf('songs'), releases = shelf('releases');
    if (refs != null && refs.length != seen.length) _invalid();
    if ((status == PickStatus.ready) != seen.isNotEmpty ||
        (revision == 'none' && status != PickStatus.noProfile)) {
      _invalid();
    }
    return (
      status: status,
      online: source == 'musicbrainz',
      indexAsOf: indexAsOf,
      songs: songs,
      releases: releases
    );
  }

  Future<List<LibraryStarter>> tasteStarters(CatalogPlaylist target,
      {CancelToken? cancel}) async {
    bool current() =>
        identical(target._catalog, this) &&
        target.isCurrent &&
        target.playlist.tracks!.isEmpty;
    final data =
        await _json('/me/discovery/starters', current: current, cancel: cancel);
    final rows = data['tracks'] as List;
    if (rows.length > 10) _invalid();
    final seen = <int>{};
    return rows.map((item) {
      final id = _id(item['id']);
      if (!seen.add(id)) _invalid();
      return (
        id: id,
        title: _text(item['title']),
        artist: _text(item['artist'])
      );
    }).toList(growable: false);
  }
}
