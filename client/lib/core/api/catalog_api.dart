import 'radio_recommendations.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../shared/models/playlist.dart';
import '../../shared/models/track.dart';
import '../services/library_service.dart';
import '../storage/secure_storage.dart';
import 'api_client.dart';
import 'catalog_fetch.dart'
    if (dart.library.js_interop) 'catalog_fetch_web.dart'
    show temporaryCatalogUrl;

part 'catalog_models.dart';
part 'discover_api.dart';
part 'catalog_audio.dart';
part 'podcast_api.dart';
part 'taste_api.dart';

/// A song's copy in the Library and, when it took the place of another one,
/// the track that is gone.
typedef SavedCopy = ({String mbid, int trackId, int? replaced});

/// One authenticated lifetime. Keep only the last disposition so already open
/// lists and the listening bar can update without re-running a search.
final class CatalogApi {
  // A cold stream or Keep may wait 45s for shared work, then verify and
  // transfer the selected copy. Keep ordinary metadata requests short.
  static const preparationBudget = Duration(seconds: 75);

  CatalogApi._(this.client, this.scope);
  static final _sessions = Expando<CatalogApi>();
  static CatalogApi? existing(ApiClient client) => _sessions[client];
  factory CatalogApi(ApiClient client) {
    final scope = client.captureRequestAuthSession();
    final prior = _sessions[client];
    if (prior != null &&
        prior.isCurrent &&
        client.acceptsAuthSession(scope) &&
        scope.epoch == prior.scope.epoch) {
      return prior;
    }
    final fresh = CatalogApi._(client, scope);
    if (fresh.isCurrent) _sessions[client] = fresh;
    return fresh;
  }
  final ApiClient client;
  final AuthSessionScope scope;
  bool get isCurrent => client.acceptsAuthSession(scope);
  bool _indexed = false;
  bool _recordings = false;
  bool get recordingsEnabled => isCurrent && !_indexed && _recordings;
  bool get indexed => _indexed;

  // A timeout or a gateway error must not forward local queries to providers.
  bool missingIndex(Object error) => !_indexed && unpublished(error);

  bool unpublished(Object error) =>
      isCurrent &&
      error is ApiException &&
      error.statusCode == 404 &&
      error.errorCode == 'CATALOG_NOT_PUBLISHED';

  final changes = ValueNotifier<CatalogChange?>(null);

  /// The copy a song added from Discover was last saved as.
  final savedCopies = ValueNotifier<SavedCopy?>(null);
  ({Object owner, Future<PersonalPicks> result})? _picksRead;
  ({String revision, Future<void> settled})? _artistMatch;
  final _musicRoute = ValueNotifier<bool?>(null);

  /// Whether this server has the music routes, as far as its own answers have
  /// said. A proxy's 404 or an outage says nothing either way.
  ValueListenable<bool?> get musicRoute => _musicRoute;
  final _podcastsConfigured = ValueNotifier(false);
  ValueListenable<bool> get podcastsConfigured => _podcastsConfigured;
  final _writing = <String>{};
  bool writing(String mbid) => _writing.contains(mbid);
  // A new decision retires outstanding reads and buffers of that copy even
  // when Reject and Undo both finish before the next audio callback.
  final _choices = <(String, String), ({bool hidden, Object revision})>{};
  Object? _revision(CatalogEntry song) =>
      _choices[(song.mbid, song.sourceId)]?.revision;
  bool allows(CatalogEntry song) =>
      isCurrent &&
      identical(song.catalog, this) &&
      song.kind == CatalogKind.song &&
      _choices[(song.mbid, song.sourceId)]?.hidden != true;

  void _check([bool valid = true]) {
    if (!isCurrent || !valid) throw StateError('Catalog request retired');
  }

  // A proxy, a missing song and an uninitialized catalog can all be 404s.
  // Only a positive collection response can opt the caller into provider search.
  Future<bool> _indexAbsent(Response<ResponseBody> response) async {
    final type = response.headers
        .value('content-type')
        ?.split(';')
        .first
        .trim()
        .toLowerCase();
    if (type != 'application/json' && type != 'text/plain') return false;
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.data!.stream) {
      if (bytes.length + chunk.length > 512) {
        // Abort the transport, not just this subscription. Dio can otherwise
        // leave its reader paused while awaiting an early loop exit.
        response.requestOptions.cancelToken!.cancel();
        continue;
      }
      bytes.add(chunk);
    }
    final text = utf8.decode(bytes.takeBytes());
    if (type == 'text/plain') {
      if (response.requestOptions.path == '/radio/recommendations') {
        return false;
      }
      final id = response.headers.value('x-request-id')?.trim();
      return id != null && id.isNotEmpty && text == '404 page not found\n';
    }
    final data = jsonDecode(text);
    return data is Map && data['code'] == 'CATALOG_NOT_PUBLISHED';
  }

  Future<T> _request<T>(
    String path, {
    Map<String, dynamic>? query,
    Map<String, dynamic>? body,
    bool Function()? current,
    CancelToken? cancel,
    bool write = false,
    bool download = false,
    Duration? budget,
    Set<int>? accepts,
    required Future<T> Function(Response<ResponseBody> response) read,
  }) async {
    final token = cancel ?? CancelToken();
    bool active() =>
        isCurrent && !token.isCancelled && (current?.call() ?? true);
    void retire() {
      if (!isCurrent) token.cancel();
    }

    void sources(Headers headers, int status) {
      if (path != '/catalog/releases' && path != '/catalog/search') return;
      if (status == 401 || status == 403) return;
      final types = headers['x-soundq-sources'];
      if (types != null || status == 200 || status == 404) {
        _podcastsConfigured.value =
            types?.expand((s) => s.split(',')).any((s) => s.trim() == 'rss') ??
                false;
      }
    }

    _check(active());
    var consumed = false;
    scope.changes.addListener(retire);
    // Chunked episodes are spooled on the server before it can send Content-Length.
    const transferBudget = Duration(minutes: 30);
    final prepares = path.startsWith('/catalog/recordings/') &&
        (path.endsWith('/stream') ||
            (path.endsWith('/save') && body?['sourceId'] != null));
    final limit =
        budget ?? (prepares ? preparationBudget : const Duration(seconds: 30));
    final deadline =
        Timer(download ? transferBudget : limit, () => token.cancel());
    try {
      final response = await client.sessionRequest<ResponseBody>(scope, path,
          method: body == null ? 'GET' : 'POST',
          queryParameters: query,
          data: body,
          cancelToken: token,
          responseType: ResponseType.stream,
          catalogRequest: true,
          boundedStream: download,
          readRefusals: accepts != null,
          receiveTimeout: switch (path) {
            _ when budget != null => budget,
            // The server can spend 15 seconds on paced MusicBrainz requests.
            _picksPath || _matchPath => const Duration(seconds: 20),
            _ when prepares => const Duration(seconds: 70),
            _ => download ? transferBudget : null,
          },
          stillCurrent: active,
          guardAuthRefresh: true,
          retryAuthentication: !write);
      _check(active());
      if (response.isRedirect ||
          response.redirects.isNotEmpty ||
          response.data == null) {
        _invalid();
      }
      sources(response.headers, response.statusCode ?? 0);
      // An authenticated request can still lose its query or song owner while
      // the body streams. Refuse the next chunk rather than buffer to EOF.
      response.data!.stream = response.data!.stream.map((chunk) {
        _check(active());
        return chunk;
      });
      if (accepts != null && !accepts.contains(response.statusCode)) {
        final refusal = await _refusal(response);
        if (refusal.problem == DiscoverProblem.routeMissing) {
          _musicRoute.value = false;
        } else if (path.startsWith('/discover/') && refusal.errorCode != null) {
          _musicRoute.value = true;
        }
        throw refusal;
      }
      if (path.startsWith('/discover/')) _musicRoute.value = true;
      if (response.statusCode == 404) {
        final absent = await _indexAbsent(response);
        _check(active());
        if (path == '/catalog/releases' || path == '/catalog/search') {
          _recordings = absent &&
              response.headers
                  .value('content-type')!
                  .toLowerCase()
                  .startsWith('application/json') &&
              (response.headers['x-soundq-sources']
                      ?.expand((s) => s.split(','))
                      .any((s) => s.trim() == 'recordings') ??
                  false);
        }
        throw ApiException('Catalog request failed', 404,
            errorCode: absent ? 'CATALOG_NOT_PUBLISHED' : null);
      }
      if (!(accepts ?? const {200}).contains(response.statusCode)) _invalid();
      final result = await read(response);
      _check(active());
      consumed = true;
      return result;
    } on DioException catch (error) {
      _check(active());
      final status = error.response?.statusCode ?? 0;
      if (error.response?.isRedirect == true ||
          error.response?.redirects.isNotEmpty == true) {
        _invalid();
      }
      if (error.response case final response?) {
        sources(response.headers, status);
      }
      if (accepts != null &&
          status == 0 &&
          const {
            DioExceptionType.connectionError,
            DioExceptionType.connectionTimeout,
            DioExceptionType.unknown
          }.contains(error.type)) {
        throw DiscoverException(DiscoverProblem.unreachable, 0);
      }
      throw ApiException('Catalog request failed', status);
    } finally {
      deadline.cancel();
      scope.changes.removeListener(retire);
      // Also drain responses refused on headers, before their first body read.
      if (!consumed && !token.isCancelled) token.cancel();
    }
  }

  Future<Map<String, dynamic>> _json(
    String path, {
    Map<String, dynamic>? query,
    Map<String, dynamic>? body,
    bool Function()? current,
    CancelToken? cancel,
    bool write = false,
    Duration? budget,
    Set<int>? accepts,
  }) =>
      _request(path,
          query: query,
          body: body,
          current: current,
          cancel: cancel,
          budget: budget,
          accepts: accepts,
          write: write, read: (response) async {
        if (response.headers
                .value('content-type')
                ?.split(';')
                .first
                .trim()
                .toLowerCase() !=
            'application/json') {
          _invalid();
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response.data!.stream) {
          if (bytes.length + chunk.length > 4 * 1024 * 1024) _invalid();
          bytes.add(chunk);
        }
        return jsonDecode(utf8.decode(bytes.takeBytes()))
            as Map<String, dynamic>;
      });

  // Only decisions that raced this read can override it. A new request must
  // still be able to report removals and edits made on another device.
  Future<CatalogPage> _page(
      Future<Map<String, dynamic>> request, int limit, CatalogKind? kind,
      {int? playlistId, bool snapshot = false}) async {
    final edits = <(CatalogKind, String), CatalogChange>{};
    final added = <String>{};
    void observe() {
      final change = changes.value;
      if (change == null) return;
      edits[change.entry.identity] = change;
      if (playlistId != null && change.playlistId == playlistId) {
        added.add(change.entry.mbid);
      }
    }

    changes.addListener(observe);
    final Map<String, dynamic> data;
    try {
      data = await request;
    } finally {
      changes.removeListener(observe);
    }
    _check();
    final entries = data['results'] as List;
    final sequence = data['sequence'] as int;
    final stamp = _text(data['asOf']);
    final date = DateTime.parse(stamp);
    if (entries.length > limit ||
        sequence < 0 ||
        !date.isUtc ||
        !stamp.endsWith('Z') ||
        (entries.isEmpty && data['hasMore'] == true)) {
      _invalid();
    }
    final results = <CatalogEntry>[];
    for (final row in entries) {
      final entry = CatalogEntry._parse(this, row, snapshot: snapshot);
      if (snapshot && entry.playable) _invalid();
      if (kind != null && entry.kind != kind) _invalid();
      if (added.contains(entry.mbid)) continue;
      final edit = edits[entry.identity];
      results.add(edit == null ? entry : entry.withDisposition(edit));
    }
    return CatalogPage._(sequence, date, List.unmodifiable(results),
        data['hasMore'] as bool, data['offersEnabled'] == true);
  }

  Future<CatalogPage> browse(
      {String query = '',
      CatalogKind? kind,
      CatalogEntry? within,
      int offset = 0,
      bool releases = false,
      bool Function()? current,
      CancelToken? cancel}) async {
    if (offset < 0 ||
        offset > 200 ||
        query.runes.length > 160 ||
        (releases
            ? (within != null || query.isNotEmpty || kind != null)
            : (query.isEmpty && within == null)) ||
        (within != null &&
            (within.indexRef != null ||
                !identical(within.catalog, this) ||
                within.kind == CatalogKind.song))) {
      _invalid();
    }
    final response = _json(releases ? '/catalog/releases' : '/catalog/search',
        query: {
          if (query.isNotEmpty) 'q': query,
          if (!releases) 'kind': kind?.name ?? 'all',
          if (within != null) '${within.kind.name}Mbid': within.mbid,
          'limit': 20,
          'offset': offset,
        },
        current: current,
        cancel: cancel);
    final result =
        await _page(response, 20, releases ? CatalogKind.album : kind);
    _check(current?.call() ?? true);
    if (within?.kind == CatalogKind.artist &&
        result.results.any((e) =>
            e.artistMbids.isNotEmpty &&
            !e.artistMbids.contains(within!.mbid))) {
      _invalid();
    }
    _indexed = true;
    return result;
  }

  Future<CatalogPage> sourceSearch(String query,
      {required CatalogKind kind,
      required int offset,
      required bool Function() current,
      required CancelToken cancel}) {
    _check(recordingsEnabled &&
        kind != CatalogKind.artist &&
        query.trim().isNotEmpty &&
        query.runes.length <= 160 &&
        offset >= 0 &&
        offset <= 200);
    return _page(
        _json('/catalog/source-search',
            query: {
              'kind': kind.name,
              'q': query,
              'limit': 20,
              'offset': offset
            },
            current: current,
            cancel: cancel),
        20,
        kind,
        snapshot: true);
  }

  Future<PeerResults> searchSoulseek(CatalogSources from,
      {required bool Function() current, required CancelToken cancel}) async {
    final song = from.recording;
    final searchId = from.soulseekSearchId;
    _check(identical(song.catalog, this) && searchId != null && current());
    final data = await _json('/catalog/recordings/${song.mbid}/soulseek',
        body: {
          'searchId': searchId,
          if (song.indexRef != null) 'indexRef': song.indexRef
        },
        write: true,
        current: current,
        cancel: cancel);
    final rows = data['listings'] as List;
    if (data['recordingMbid'] != song.mbid ||
        data['searchId'] != searchId ||
        rows.length > 24) {
      _invalid();
    }
    final listings = rows.map((row) => _listing(row)).toSet();
    if (listings.length != rows.length) _invalid();
    return (
      partial: data['partial'] as bool,
      listings: List<PeerListing>.unmodifiable(listings)
    );
  }

  Future<CatalogSources> sources(CatalogEntry song,
          {bool providers = false,
          bool Function()? current,
          CancelToken? cancel}) =>
      _sources(song, providers: providers, current: current, cancel: cancel);

  Future<CatalogSources> _sources(CatalogEntry song,
      {bool providers = false,
      bool Function()? current,
      CancelToken? cancel,
      HiddenCatalogSource? restoring}) async {
    _check(identical(song.catalog, this) && song.kind == CatalogKind.song);
    final data = await _json('/catalog/recordings/${song.mbid}/sources',
        query: {
          if (providers) 'lookup': 'providers',
          if (song.indexRef != null) 'indexRef': song.indexRef
        },
        current: current,
        cancel: cancel);
    final entry = CatalogEntry._parse(this, data['recording'],
        snapshot: song.indexRef != null);
    if (entry.identity != song.identity || song.indexRef != entry.indexRef) {
      _invalid();
    }
    final ids = <String>{};
    final rows = <CatalogSource>[];
    final sources = data['sources'] as List;
    if (sources.length > 200) _invalid();
    for (final item in sources) {
      final row = CatalogSource._parse(entry, item);
      if (!ids.add(row.id)) _invalid();
      if (_choices[(song.mbid, row.id)]?.hidden != true ||
          restoring?.id == row.id) {
        rows.add(row);
      }
    }
    List<HiddenCatalogSource>? hidden;
    if (song.indexRef == null && data.containsKey('hiddenSources')) {
      final items = data['hiddenSources'];
      if (items is! List || items.length > 128) _invalid();
      hidden = List.unmodifiable(items.map((item) {
        if (item is! Map<String, dynamic>) _invalid();
        final id = _uuidOf(item['sourceId']);
        final label = _text(item['label']);
        if (id == entry.sourceId ||
            !ids.add(id) ||
            utf8.encode(label).length > 192) {
          _invalid();
        }
        return HiddenCatalogSource._(
            entry, id, _uuidOf(item['rejectionId']), label);
      }));
    }
    return CatalogSources._(
        soulseekSearchId: data.containsKey('soulseekSearchId')
            ? _uuidOf(data['soulseekSearchId'])
            : null,
        recording: entry,
        hidden: hidden,
        sources: List<CatalogSource>.unmodifiable(rows),
        partial: data['partial'] as bool);
  }

  Future<CatalogOffers> offers(CatalogEntry album,
      {required CatalogPage from,
      bool Function()? current,
      CancelToken? cancel}) async {
    _check(identical(album.catalog, this) &&
        album.kind == CatalogKind.album &&
        from.offersEnabled &&
        from.results.contains(album));
    final data = await _json('/catalog/release-groups/${album.mbid}/offers',
        query: {if (album.indexRef != null) 'indexRef': album.indexRef},
        current: current,
        cancel: cancel);
    return (
      partial: data['partial'] as bool,
      offers: [
        for (final o in data['offers'] as List)
          (
            title: _text(o['title']),
            indexer: _text(o['indexer']),
            sizeBytes: o['sizeBytes'] == 0 ? 0 : _id(o['sizeBytes'])
          )
      ]
    );
  }

  CatalogPlaylist? privatePlaylist(Playlist playlist,
      AuthSessionScope detailScope, bool Function() current) {
    if (!playlist.canManage ||
        playlist.isPublic ||
        playlist.id <= 0 ||
        playlist.tracks == null ||
        !client.acceptsAuthSession(detailScope) ||
        detailScope.epoch != scope.epoch ||
        !isCurrent ||
        !current()) {
      return null;
    }
    return CatalogPlaylist._(
        this, playlist, () => detailScope.isCurrent && current());
  }

  Future<Map<String, dynamic>> readRadioPage(Map<String, dynamic> body,
          {required bool Function() current, CancelToken? cancel}) =>
      _json('/radio/recommendations',
          body: body, current: current, cancel: cancel);

  Future<List<CatalogEntry>> radio(
      {CatalogEntry? seed,
      List<int>? tracks,
      Iterable<String> exclude = const [],
      RadioWindow? window,
      required bool Function() current,
      CancelToken? cancel}) async {
    if ((seed == null) == (tracks == null) ||
        (seed != null && (seed.indexRef != null || !allows(seed))) ||
        (tracks != null && (tracks.isEmpty || tracks.length > 8))) {
      _invalid();
    }
    final saved = <String>{};
    void observe() {
      final change = changes.value;
      if (change?.entry.trackId != null) saved.add(change!.entry.mbid);
    }

    changes.addListener(observe);
    try {
      final picks = await RadioRecommendations(client).page(
          context: RadioContext.song,
          sources: RadioSources.catalog,
          mode: SongRadioMode.playlist,
          seedMbid: seed?.mbid,
          seeds: tracks ?? const [],
          excludeMbids: exclude.toSet(),
          window: window,
          limit: 8,
          stillCurrent: () => current() && isCurrent,
          cancel: cancel);
      return [
        for (final pick in picks.whereType<StreamPick>())
          if (!saved.contains(pick.recording.mbid) &&
              !exclude.contains(pick.recording.mbid))
            pick.recording
      ];
    } finally {
      changes.removeListener(observe);
    }
  }

  static bool validRecordingId(String value) =>
      _uuid.hasMatch(value) && value != '00000000-0000-0000-0000-000000000000';
  CatalogEntry radioRecording(Object? raw) {
    if (raw is! Map<String, dynamic> ||
        raw.containsKey('url') ||
        raw.containsKey('streamUrl')) {
      _invalid();
    }
    try {
      final entry = CatalogEntry._parse(this, raw);
      if (entry.kind != CatalogKind.song ||
          entry.trackId != null ||
          entry.sourceId == null) {
        _invalid();
      }
      return entry;
    } catch (_) {
      _invalid();
    }
  }

  Future<Track> ownedTrack(CatalogEntry song,
      {required bool Function() current}) async {
    _check(allows(song) && song.trackId != null && current());
    final track = LibraryService.exactLibraryTrack(
        await _json('/library',
            query: {
              'track_id': song.trackId.toString(),
              'limit': '1',
              'offset': '0',
              'fields': LibraryService.libraryListFields.join(','),
            },
            current: current),
        song.trackId!);
    _check(current());
    if (track == null ||
        !track.mbVerified ||
        track.mbRecordingId != song.mbid) {
      _invalid();
    }
    return track;
  }

  /// The view and playlist visit admit the tap. Dispatch and readback belong
  /// to this account, the selected copy and the original playlist ID.
  Future<CatalogSave> save(CatalogEntry song,
      {CatalogPlaylist? target,
      bool like = false,
      required bool Function() current}) async {
    bool active() => allows(song);
    final playlistId = target?.playlist.id;
    _check(song.indexRef == null);
    final owned = song.trackId;
    _check(current() &&
        (!like || (owned == null && target == null)) &&
        (target == null ||
            (identical(target._catalog, this) && target.isCurrent)) &&
        active() &&
        (owned != null
            ? playlistId != null
            : song.canSave && song.sourceId != null) &&
        _writing.add(song.mbid));
    try {
      Map<String, dynamic>? receipt;
      int? id;
      try {
        receipt = await _json('/catalog/recordings/${song.mbid}/save',
            write: true,
            body: {
              if (owned != null)
                'trackId': owned
              else
                'sourceId': song.sourceId,
              if (like) 'like': true,
              if (playlistId != null) 'playlistId': playlistId,
            },
            current: active);
      } catch (error) {
        if (error is ApiException &&
            [400, 401, 403, 404, 409].contains(error.statusCode)) {
          rethrow;
        }
        // Losing the response is not a refusal. Reconcile with reads, never
        // replay the mutation or claim a new row from an ambiguous receipt.
        _check(active());
        id = (await sources(song, current: active)).recording.trackId;
        if (id == null || (owned != null && id != owned)) rethrow;
      }
      // A well-formed response naming a different recording or playlist is
      // not a lost response. Never bless it via a pre-existing membership.
      if (receipt case final data?) {
        final actual = _id(data['trackId']);
        if (data['mbid'] != song.mbid ||
            (like && data['liked'] != true) ||
            data['playlistId'] != playlistId ||
            (playlistId != null && data['playlistId'] is! int) ||
            (owned != null && (actual != owned || data['saved'] != false)) ||
            (playlistId == null && data['added'] != false) ||
            data['saved'] is! bool ||
            data['added'] is! bool) {
          _invalid();
        }
        id = actual;
      }
      if (id == null) _invalid();
      final saved = song._withCopy(trackId: id);
      final track = await ownedTrack(saved, current: active);
      // Membership alone cannot reconcile a lost Like response.
      if (like && track.isLiked != true) _invalid();
      Playlist? playlist;
      if (playlistId != null) {
        final detail = await _json('/playlists/$playlistId', current: active);
        if (detail['id'] is! int ||
            detail['id'] != playlistId ||
            detail['isPublic'] != false ||
            detail['canManage'] != true ||
            !(detail['tracks'] as List)
                .any((t) => t['id'] is int && t['id'] == id)) {
          _invalid();
        }
        playlist = Playlist.fromJson(detail);
      }
      _check(active());
      changes.value =
          (entry: saved, changedSource: null, playlistId: playlistId);
      return (
        trackId: id,
        saved: receipt?['saved'] == true,
        added: receipt?['added'] == true,
        playlist: playlist
      );
    } finally {
      _writing.remove(song.mbid);
    }
  }

  /// Admission belongs to the view; confirming a tap belongs to the account.
  /// Undo clears one rejection, never a newer decision or a missing grant.
  Future<CatalogSources> restore(HiddenCatalogSource hidden,
      {required bool Function() current}) async {
    final song = hidden.recording;
    _check(
        current() && identical(song.catalog, this) && _writing.add(song.mbid));
    try {
      try {
        final reply = await _json('/catalog/recordings/${song.mbid}/restore',
            write: true,
            body: {'sourceId': hidden.id, 'rejectionId': hidden.rejectionId});
        if (reply['mbid'] != song.mbid ||
            reply['sourceId'] != hidden.id ||
            reply['rejectionId'] != hidden.rejectionId ||
            reply['rejected'] != false) {
          _invalid();
        }
      } on ApiException catch (error) {
        if ([400, 401, 403, 404, 409].contains(error.statusCode)) rethrow;
        // A lost receipt is settled by a complete local read, not a replay.
      }
      final fresh = await _sources(song, restoring: hidden);
      _check();
      if (fresh.partial ||
          fresh.hidden == null ||
          fresh.hidden!.any((h) => h.id == hidden.id)) {
        _invalid();
      }
      _choices[(song.mbid, hidden.id)] = (hidden: false, revision: Object());
      changes.value =
          (entry: fresh.recording, changedSource: hidden.id, playlistId: null);
      return fresh;
    } finally {
      _writing.remove(song.mbid);
    }
  }

  Future<CatalogSources> reject(CatalogSource source,
      {required bool Function() current}) async {
    final song = source.recording;
    final key = (song.mbid, source.id);
    _check(current() &&
        identical(song.catalog, this) &&
        song.indexRef == null &&
        source.match != CatalogMatch.owned &&
        _choices[key]?.hidden != true &&
        _writing.add(song.mbid));
    try {
      var acknowledged = false;
      try {
        final reply = await _json('/catalog/recordings/${song.mbid}/reject',
            write: true, body: {'sourceId': source.id});
        if (reply['mbid'] != song.mbid ||
            reply['sourceId'] != source.id ||
            reply['rejected'] != true) {
          _invalid();
        }
        acknowledged = true;
      } on ApiException catch (error) {
        if ([400, 401, 403, 404, 409].contains(error.statusCode)) rethrow;
      }
      _check();
      if (acknowledged) {
        // Stop the playing copy now, even if the sheet was closed or the
        // following source refresh fails.
        _choices[key] = (hidden: true, revision: Object());
        changes.value = (
          entry: song.sourceId == source.id
              ? song._withCopy(trackId: song.trackId)
              : song,
          changedSource: source.id,
          playlistId: null,
        );
      }
      final fresh = await sources(song);
      _check();
      // A lookup-only upload may be absent even if it was not rejected.
      // Require the explicit hidden row when the server supports it.
      final hidden = fresh.hidden?.any((h) => h.id == source.id) ??
          (acknowledged || source.match == CatalogMatch.authorized);
      if (!hidden ||
          fresh.partial ||
          fresh.recording.sourceId == source.id ||
          fresh.sources.any((s) => s.id == source.id)) {
        _invalid();
      }
      if (!acknowledged) _choices[key] = (hidden: true, revision: Object());
      changes.value =
          (entry: fresh.recording, changedSource: source.id, playlistId: null);
      return fresh;
    } finally {
      _writing.remove(song.mbid);
    }
  }

  Future<CatalogAudio> stream(CatalogEntry song,
      {required bool Function() current, CancelToken? cancel}) async {
    _check(allows(song) && song.trackId == null && song.sourceId != null);
    final revision = _revision(song);
    return _request('/catalog/recordings/${song.mbid}/stream',
        query: {'sourceId': song.sourceId},
        current: () =>
            allows(song) && identical(revision, _revision(song)) && current(),
        cancel: cancel,
        read: (response) => CatalogAudio._read(song, response));
  }
}
