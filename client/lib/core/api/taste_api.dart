part of 'catalog_api.dart';

const _tastePath = '/me/discovery/taste';
const _matchPath = '$_tastePath/match';
const _picksPath = '/me/discovery/picks';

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

/// A write belongs to the account and revision whose summary was reviewed,
/// even if another device changes its import while the file panel is open.
final class TasteProfile {
  TasteProfile._(this._api, Map<String, dynamic> data)
      : revision = _tasteRevision(data),
        songCount = data['songCount'] as int,
        artistCount = data['artistCount'] as int,
        onlineArtistCount = data['onlineArtistCount'] as int,
        canMatch = data['canMatch'] as bool,
        samples =
            List.unmodifiable((data['samples'] as List).map(TasteSong.parse)) {
    if (songCount < 0 ||
        songCount > 2048 ||
        artistCount < 0 ||
        artistCount > songCount ||
        (songCount == 0) != (artistCount == 0) ||
        (revision == 'none' && songCount != 0) ||
        samples.length != artistCount.clamp(0, 3) ||
        onlineArtistCount < 0 ||
        onlineArtistCount > samples.length ||
        (canMatch && (onlineArtistCount != 0 || samples.isEmpty))) {
      _invalid();
    }
  }

  final CatalogApi _api;
  final String revision;
  final int songCount, artistCount, onlineArtistCount;
  final bool canMatch;
  final List<TasteSong> samples;

  bool _sameSelection(TasteProfile other) =>
      songCount == other.songCount &&
      artistCount == other.artistCount &&
      listEquals([for (final s in samples) s._identity],
          [for (final s in other.samples) s._identity]);

  Future<TasteProfile> replace(List<TasteSong> songs,
      {required bool Function() current}) async {
    _api._check(songs.isNotEmpty && songs.length <= 2048);
    final updated = await _write(
        _tastePath,
        {
          'songs': [for (final song in songs) song._payload()]
        },
        current);
    final unchanged = updated.revision == revision;
    if (updated.songCount != songs.length ||
        updated.samples
            .any((s) => !songs.any((v) => v._identity == s._identity)) ||
        (unchanged && !_sameSelection(updated)) ||
        updated.onlineArtistCount != (unchanged ? onlineArtistCount : 0)) {
      _invalid();
    }
    return updated;
  }

  Future<TasteProfile> remove({required bool Function() current}) async {
    _api._check(songCount > 0);
    final updated = await _write(_tastePath, {'remove': true}, current);
    if (updated.songCount != 0 ||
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
