part of 'catalog_api.dart';

/// Why a Discover request gave no answer. Only [routeMissing] may send a
/// caller to an older server's path. Everything else is an outage.
enum DiscoverProblem {
  routeMissing,
  unreachable,
  notFound,
  noSource,
  sourcesDown,
  uploadUsed,
  unsupportedLink,
  protectedLink,
  unavailable
}

final class DiscoverException extends ApiException {
  DiscoverException(this.problem, int status, {String? code, this.usedBy})
      : super('Discover request failed', status, errorCode: code);
  final DiscoverProblem problem;

  /// The song this account already saved the upload as.
  final String? usedBy;

  static DiscoverProblem of(Object error) =>
      error is DiscoverException ? error.problem : DiscoverProblem.unavailable;
}

/// MusicBrainz has one ID for a release and one for each edition of it. The
/// two look alike and no route accepts both, so they are never plain strings.
final class ReleaseGroupId {
  ReleaseGroupId(String value) : value = _uuidOf(value);
  final String value;
  static ReleaseGroupId? tryParse(String? value) =>
      value != null && CatalogApi.validRecordingId(value)
          ? ReleaseGroupId(value)
          : null;
  @override
  bool operator ==(Object other) =>
      other is ReleaseGroupId && other.value == value;
  @override
  int get hashCode => value.hashCode;
}

final class EditionId {
  EditionId(String value) : value = _uuidOf(value);
  final String value;
  static EditionId? tryParse(String? value) =>
      value != null && CatalogApi.validRecordingId(value)
          ? EditionId(value)
          : null;
  @override
  bool operator ==(Object other) => other is EditionId && other.value == value;
  @override
  int get hashCode => value.hashCode;
}

enum MusicSource { catalog, localIndex, musicbrainz }

enum MusicMatch { strong, weak, none }

enum UploadProvider { youtube, soundcloud }

/// One song, release or artist. [entry] carries the identity and, on a server
/// with a published catalog, the copy that already plays or can be kept.
final class MusicEntry {
  MusicEntry._(this.entry, this.coverGroup, this.releaseType);
  final CatalogEntry entry;
  final ReleaseGroupId? coverGroup;
  final String? releaseType;

  CatalogKind get kind => entry.kind;
  (CatalogKind, String) get identity => entry.identity;

  /// A later answer can know a release's type or cover. It never renames or
  /// replaces the row.
  MusicEntry withFactsOf(MusicEntry other) => MusicEntry._(
      entry, coverGroup ?? other.coverGroup, releaseType ?? other.releaseType);

  factory MusicEntry._parse(CatalogApi api, Map<String, dynamic> json) {
    final kind = CatalogKind.values.byName(_text(json['kind']));
    final duration = _length(json['durationMs']);
    final source =
        json.containsKey('sourceId') ? _uuidOf(json['sourceId']) : null;
    final song = kind == CatalogKind.song;
    final entry = CatalogEntry._(
        api,
        kind,
        _uuidOf(json['mbid']),
        _text(json['title']),
        _some(json['artist']),
        List.unmodifiable(
            (json['artistMbids'] as List? ?? const []).map(_uuidOf)),
        _some(json['album']),
        _some(json['albumMbid']) == null ? null : _uuidOf(json['albumMbid']),
        _some(json['version']),
        duration,
        _some(json['releaseDate']),
        null,
        song && json.containsKey('trackId') ? _id(json['trackId']) : null,
        song ? source : null,
        song && source != null && json['canSave'] == true,
        _some(json['indexRef']));
    return MusicEntry._(
        entry,
        _some(json['coverGroupMbid']) == null
            ? null
            : ReleaseGroupId(json['coverGroupMbid'] as String),
        _releaseType(json['releaseType']));
  }
}

// Unknown facts arrive missing, empty or zero. All three mean the same.
String? _some(Object? value) =>
    value == null || value == '' ? null : _text(value);
int? _length(Object? value) => switch (value) {
      null => null,
      final int ms when ms > 0 && ms <= 2147483647 => ms,
      0 => null,
      _ => _invalid(),
    };
String? _releaseType(Object? value) => const {
      'Album',
      'EP',
      'Single',
      'Broadcast',
      'Other'
    }.lookup(value as String?);

final class MusicPage {
  MusicPage._(this.source, this.asOf, this.match, this.liveAvailable,
      this.partial, this.hasMore, this.received, this.results);
  final MusicSource source;
  final DateTime? asOf;
  final MusicMatch match;
  final bool liveAvailable, partial, hasMore;

  /// Rows the server sent, which is how far the next page starts.
  final int received;
  final List<MusicEntry> results;
}

final class ReleaseEdition {
  ReleaseEdition._(this.id, this.date, this.country, this.formats, this.note,
      this.discCount, this.trackCount, this.coverUrl);
  factory ReleaseEdition._parse(Map<String, dynamic> json) => ReleaseEdition._(
      EditionId(json['releaseMbid'] as String),
      _some(json['date']),
      _some(json['country']),
      List.unmodifiable((json['formats'] as List? ?? const [])
          .map(_some)
          .whereType<String>()),
      _some(json['disambiguation']),
      json['discCount'] as int? ?? 0,
      json['trackCount'] as int?,
      _some(json['coverArtUrl']));
  final EditionId id;
  final String? date, country, note, coverUrl;
  final List<String> formats;
  final int discCount;
  final int? trackCount;
}

final class ReleaseTrack {
  ReleaseTrack._(this.disc, this.position, this.number, this.kind, this.title,
      this.artist, this.recordingMbid, this.durationMs, this.trackId);
  factory ReleaseTrack._parse(Map<String, dynamic> json) => ReleaseTrack._(
      json['disc'] as int,
      json['position'] as int,
      _some(json['number']),
      json['kind'] as String,
      _text(json['title']),
      _some(json['artist']),
      _some(json['recordingMbid']) == null
          ? null
          : _uuidOf(json['recordingMbid']),
      _length(json['durationMs']),
      json.containsKey('trackId') ? _id(json['trackId']) : null);
  final int disc, position;
  final String? number, artist, recordingMbid;
  final String kind, title;
  bool get audio => kind != 'data';

  /// Hidden audio before a first track is not one of the release's songs.
  bool get counted => kind == 'track';
  final int? durationMs, trackId;
}

final class ReleasePage {
  ReleasePage._(this.group, this.title, this.artist, this.credits, this.type,
      this.date, this.edition, this.editions, this.truncated, this.tracks);
  final ReleaseGroupId group;
  final String title, artist;
  final List<({String mbid, String name})> credits;
  final String? type, date;
  final ReleaseEdition edition;
  final List<ReleaseEdition> editions;
  final bool truncated;
  final List<ReleaseTrack> tracks;
}

/// Someone's upload, compared with one song by the server. Every judgement here
/// is the server's: [differs] is never worked out again.
final class SongUpload {
  SongUpload._(
      this.url,
      this.provider,
      this.title,
      this.uploader,
      this.durationMs,
      this.thumbnailUrl,
      this.deltaMs,
      this.versionWord,
      this.differs);
  factory SongUpload._parse(Map<String, dynamic> json) {
    final url = _text(json['url']);
    final link = Uri.tryParse(url);
    if (link == null || !const {'http', 'https'}.contains(link.scheme)) {
      _invalid();
    }
    return SongUpload._(
        url,
        UploadProvider.values.byName(_text(json['provider'])),
        _text(json['title']),
        _some(json['uploader']),
        _length(json['durationMs']),
        _some(json['thumbnailUrl']),
        json['lengthDeltaMs'] as int?,
        _some(json['versionWord']),
        json['differs'] == true);
  }
  final String url, title;
  final UploadProvider provider;
  final String? uploader, thumbnailUrl, versionWord;
  final int? durationMs, deltaMs;
  final bool differs;
}

final class SongUploads {
  SongUploads._(this.query, this.uploads, this.failed);
  final String query;
  final List<SongUpload> uploads;
  final Set<UploadProvider> failed;
}

/// The server's answer to an Add: a download under way, or the copy this
/// account already had.
final class AddReceipt {
  AddReceipt._(this.jobId, this.trackId);
  final String? jobId;
  final int? trackId;
}

/// A download of a catalog song, which the server goes on with when the page
/// that asked for it is gone.
final class RecordingDownload {
  RecordingDownload._(
      this.jobId,
      this.status,
      this.trackId,
      this.url,
      this.at,
      this.completedAt,
      this.mbid,
      this.title,
      this.artist,
      this.album,
      this.edition,
      this.coverUrl,
      this.durationMs);

  /// Null for an ordinary link, which names no song, and for anything unread.
  static RecordingDownload? _parse(Object? json) {
    try {
      final job = json as Map<String, dynamic>;
      final song = job['recording'] as Map<String, dynamic>?;
      if (song == null) return null;
      return RecordingDownload._(
          _text(job['job_id']),
          _text(job['status']),
          job['track_id'] == null ? null : _id(job['track_id']),
          song['chosen'] == 'listener' ? _some(job['url']) : null,
          DateTime.parse(_text(job['created_at'])),
          DateTime.tryParse(_some(job['completed_at']) ?? ''),
          _uuidOf(song['mbid']),
          _text(song['title']),
          _some(song['artist']),
          _some(song['album']),
          EditionId.tryParse(_some(song['editionMbid'])),
          _some(song['coverArtUrl']),
          _length(song['durationMs']));
    } catch (_) {
      return null;
    }
  }

  final String jobId, status, mbid, title;
  final int? trackId, durationMs;
  final DateTime at;
  final DateTime? completedAt;
  final String? artist, album, coverUrl;
  final EditionId? edition;

  /// The upload the listener chose. Null when the server matched one.
  final String? url;
  bool get failed => status == 'failed';
  bool get complete => status == 'complete';

  /// The server lists jobs in no order, and times have whole seconds.
  bool replaces(RecordingDownload other) =>
      at.isAfter(other.at) || at == other.at && other.failed && !failed;
}

/// What the account's downloads say about its catalog songs.
final class RecordingDownloads {
  RecordingDownloads._(List<RecordingDownload> jobs) {
    final finished = <String, List<RecordingDownload>>{};
    final songs = <int, Set<String>>{};
    for (final job in jobs) {
      final other = newest[job.mbid];
      if (other == null || job.replaces(other)) newest[job.mbid] = job;
      if (job.trackId case final track? when job.complete) {
        finished.putIfAbsent(job.mbid, () => []).add(job);
        songs.putIfAbsent(track, () => {}).add(job.mbid);
      }
    }
    for (final copies in finished.values) {
      final last = copies.reduce((a, b) => _finishedLater(a, b) ? a : b);
      for (final copy in copies) {
        // An upload that was saved as two songs does not say which one is meant.
        if (copy.trackId != last.trackId && songs[copy.trackId]!.length == 1) {
          replaced[copy.trackId!] = last;
        }
      }
    }
  }

  /// The newest download of each song.
  final newest = <String, RecordingDownload>{};

  /// For a track that another copy of its song was downloaded after, that copy.
  /// Only a track the Library no longer has was really replaced.
  final replaced = <int, RecordingDownload>{};

  static bool _finishedLater(RecordingDownload a, RecordingDownload b) {
    final never = DateTime.utc(0);
    final order = (a.completedAt ?? never).compareTo(b.completedAt ?? never);
    return order == 0 ? a.at.isAfter(b.at) : order > 0;
  }
}

/// The music questions of Discover. The server owns the lookup order and every
/// music fact, so nothing here names a catalog, an index or MusicBrainz.
extension DiscoverMusicApi on CatalogApi {
  Future<T> _discover<T>(Future<T> Function() send) async {
    try {
      return await send();
    } on DiscoverException {
      rethrow;
    } on ApiException catch (error) {
      throw DiscoverException(DiscoverProblem.unavailable, error.statusCode);
    }
  }

  /// Whether to offer what only the music routes can do. Any earlier answer
  /// settles it. Otherwise the route is asked with no words, which a server
  /// that has it refuses before looking anything up. No answer is an outage,
  /// and an outage never opens the older path.
  Future<bool> hasMusicRoute() async {
    if (_musicRoute.value == null) {
      try {
        await _json('/discover/music',
            accepts: const {200}, budget: const Duration(seconds: 5));
      } catch (_) {
        // The answer, if there was one, is in [musicRoute].
      }
    }
    return _musicRoute.value != false;
  }

  Future<MusicPage> music(
      {String query = '',
      CatalogKind? kind,
      String? artistMbid,
      int limit = 20,
      int offset = 0,
      bool live = false,
      required bool Function() current,
      required CancelToken cancel}) {
    _check(query.isNotEmpty || artistMbid != null);
    return _discover(() async {
      final json = await _json('/discover/music',
          query: {
            if (query.isNotEmpty) 'q': query,
            'kind': kind?.name ?? 'all',
            if (artistMbid != null) 'artistMbid': artistMbid,
            'limit': limit,
            if (live) 'live': 1 else 'offset': offset,
          },
          accepts: const {200},
          budget: const Duration(seconds: 15),
          current: current,
          cancel: cancel);
      final rows = json['results'] as List;
      return MusicPage._(
          switch (json['source']) {
            'catalog' => MusicSource.catalog,
            'index' => MusicSource.localIndex,
            'musicbrainz' => MusicSource.musicbrainz,
            _ => _invalid(),
          },
          json['asOf'] == null ? null : DateTime.parse(_text(json['asOf'])),
          MusicMatch.values.byName(_text(json['match'])),
          json['liveAvailable'] == true,
          json['partial'] == true,
          json['hasMore'] == true && rows.isNotEmpty,
          rows.length,
          List.unmodifiable(rows
              .map((row) => MusicEntry._parse(this, row))
              .where((row) => kind == null || row.kind == kind)));
    });
  }

  Future<ReleasePage> release(ReleaseGroupId group,
          {EditionId? edition,
          required bool Function() current,
          required CancelToken cancel}) =>
      _discover(() async {
        final json = await _json('/discover/releases/${group.value}',
            query: {if (edition != null) 'edition': edition.value},
            accepts: const {200},
            budget: const Duration(seconds: 20),
            current: current,
            cancel: cancel);
        final page = ReleasePage._(
            ReleaseGroupId(json['releaseGroupMbid'] as String),
            _text(json['title']),
            json['artist'] as String? ?? '',
            List.unmodifiable([
              for (final credit in json['artistCredits'] as List? ?? const [])
                if (_some(credit['mbid']) != null)
                  (mbid: _uuidOf(credit['mbid']), name: _text(credit['name']))
            ]),
            _releaseType(json['releaseType']),
            _some(json['releaseDate']),
            ReleaseEdition._parse(json['edition']),
            List.unmodifiable((json['editions'] as List? ?? const [])
                .map((e) => ReleaseEdition._parse(e))),
            json['editionsTruncated'] == true,
            List.unmodifiable((json['tracks'] as List)
                .map((track) => ReleaseTrack._parse(track))));
        // A release that was merged into another answers as that one. An edition
        // is never anything but itself.
        if (edition != null && page.edition.id != edition) _invalid();
        return page;
      });

  /// Library songs name the edition they came from, never its release.
  Future<ReleaseGroupId> releaseOf(EditionId edition,
          {required bool Function() current, required CancelToken cancel}) =>
      _discover(() async => ReleaseGroupId((await _json(
          '/albums/${edition.value}/tracklist',
          accepts: const {200},
          budget: const Duration(seconds: 20),
          current: current,
          cancel: cancel))['releaseGroupMbid'] as String));

  /// Older servers open an edition only. Theirs is the first one listed.
  Future<EditionId> firstEdition(ReleaseGroupId group,
          {required bool Function() current, required CancelToken cancel}) =>
      _discover(() async {
        final json = await _json('/release-groups/${group.value}/editions',
            accepts: const {200},
            budget: const Duration(seconds: 20),
            current: current,
            cancel: cancel);
        final rows = json['results'] as List;
        if (rows.isEmpty) {
          throw DiscoverException(DiscoverProblem.notFound, 404);
        }
        return EditionId(rows.first['releaseMbid'] as String);
      });

  /// Without [query] the server searches for the song itself.
  Future<SongUploads> uploadsFor(String recording,
          {String? query,
          UploadProvider? provider,
          EditionId? edition,
          String? indexRef,
          required bool Function() current,
          required CancelToken cancel}) =>
      _discover(() async {
        final json =
            await _json('/catalog/recordings/${_uuidOf(recording)}/uploads',
                query: {
                  if (query != null) 'q': query,
                  if (provider != null) 'provider': provider.name,
                  if (edition != null) 'editionMbid': edition.value,
                  if (indexRef != null) 'indexRef': indexRef,
                },
                accepts: const {200},
                budget: const Duration(seconds: 20),
                current: current,
                cancel: cancel);
        return SongUploads._(
            json['query'] as String? ?? '',
            List.unmodifiable((json['uploads'] as List? ?? const [])
                .map((upload) => SongUpload._parse(upload))),
            Set.unmodifiable([
              for (final provider in json['providers'] as List)
                if (provider['status'] != 'ok')
                  UploadProvider.values.byName(_text(provider['provider']))
            ]));
      });

  /// Sends which song and, when the listener chose, which upload. Never a
  /// title, artist or cover. A lost reply is not sent again by itself.
  Future<AddReceipt> addRecording(String recording,
          {String? url,
          EditionId? edition,
          String? indexRef,
          required bool Function() current}) =>
      _discover(() async {
        final json =
            await _json('/catalog/recordings/${_uuidOf(recording)}/add',
                body: {
                  if (url != null) 'url': url,
                  if (edition != null) 'editionMbid': edition.value,
                  if (indexRef != null) 'indexRef': indexRef,
                },
                write: true,
                accepts: const {200, 201},
                budget: const Duration(seconds: 30),
                current: current);
        if (json['recordingMbid'] != recording) _invalid();
        final track = json.containsKey('trackId') ? _id(json['trackId']) : null;
        return AddReceipt._(track == null ? _text(json['jobId']) : null, track);
      });

  /// The downloads of catalog songs.
  Future<RecordingDownloads> recordingDownloads(
          {required bool Function() current}) =>
      _discover(() async {
        final json =
            await _json('/downloads', accepts: const {200}, current: current);
        return RecordingDownloads._((json['jobs'] as List? ?? const [])
            .map(RecordingDownload._parse)
            .nonNulls
            .toList());
      });

  /// The Library's own copy of a song that no page has named yet.
  Future<int?> copyOf(String recording, String title,
          {required bool Function() current}) =>
      _discover(() async {
        final json = await _json('/library',
            query: {
              'q': title,
              'limit': 50,
              'fields': 'id,recording_mbid,mb_recording_id'
            },
            accepts: const {200},
            current: current);
        for (final row in json['tracks'] as List? ?? const []) {
          if ((row['recording_mbid'] ?? row['mb_recording_id']) == recording) {
            return _id(row['id']);
          }
        }
        return null;
      });

  /// How long saved copies really are: one of them, or those of an album.
  Future<Map<int, int>> savedLengths(
          {int? trackId, String? album, required bool Function() current}) =>
      _discover(() async {
        final json = await _json('/library',
            query: {
              if (trackId != null) 'track_id': trackId,
              if (album != null) ...{'album': album, 'limit': 200},
              'fields': 'id,duration_ms'
            },
            accepts: const {200},
            // Play waits for this, and can do without it.
            budget: const Duration(seconds: 5),
            current: current);
        return {
          for (final row in json['tracks'] as List? ?? const [])
            if (_length(row['duration_ms']) case final ms?) _id(row['id']): ms
        };
      });

  Future<({String status, int? trackId})> addJob(String jobId,
          {required bool Function() current}) =>
      _discover(() async {
        final json = await _json('/downloads/${Uri.encodeComponent(jobId)}',
            accepts: const {200}, current: current);
        return (
          status: _text(json['status']),
          trackId: json['track_id'] == null ? null : _id(json['track_id'])
        );
      });
}

/// Reads a refusal. Go answers a route it does not have with one exact plain
/// body. Anything else, including a proxy's 404, comes from a working route.
Future<DiscoverException> _refusal(Response<ResponseBody> response) async {
  final status = response.statusCode ?? 0;
  String header(String name) => (response.headers.value(name) ?? '').trim();
  final type = header('content-type').split(';').first.toLowerCase();
  String text = '';
  if (type == 'application/json' || type == 'text/plain') {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.data!.stream) {
      if (bytes.length + chunk.length > 4096) {
        response.requestOptions.cancelToken!.cancel();
        continue;
      }
      bytes.add(chunk);
    }
    text = utf8.decode(bytes.takeBytes(), allowMalformed: true);
  }
  if (status == 404 && type == 'text/plain') {
    return DiscoverException(
        header('x-request-id').isNotEmpty && text == '404 page not found\n'
            ? DiscoverProblem.routeMissing
            : DiscoverProblem.unavailable,
        status);
  }
  String? code, usedBy;
  try {
    final data = jsonDecode(text);
    if (data is Map) {
      if (data['usedBy'] case {'title': final String title}) usedBy = title;
      final nested = data['error'];
      final value = nested is Map ? nested['code'] : data['code'];
      if (value is String) code = value;
    }
  } on FormatException {
    // An unreadable refusal is still a refusal.
  }
  return DiscoverException(
      switch (code) {
        'NO_SOURCE_FOUND' => DiscoverProblem.noSource,
        'SOURCES_UNAVAILABLE' => DiscoverProblem.sourcesDown,
        'UPLOAD_ALREADY_USED' => DiscoverProblem.uploadUsed,
        'UNSUPPORTED_LINK' => DiscoverProblem.unsupportedLink,
        'PROTECTED_LINK' => DiscoverProblem.protectedLink,
        _ when status == 404 && code != null => DiscoverProblem.notFound,
        _ => DiscoverProblem.unavailable,
      },
      status,
      code: code,
      usedBy: usedBy);
}
