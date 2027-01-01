import 'dart:async';
import 'dart:math';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart';
import '../../shared/models/playlist.dart';
import '../models/settings_model.dart';
import 'catalog_api.dart';
import 'radio_recommendations.dart';

extension RadioPreference on EndOfQueueMode {
  RadioSources? get radioSources => switch (this) {
        EndOfQueueMode.similarRadio => RadioSources.library,
        EndOfQueueMode.discoveryRadio => RadioSources.catalog,
        EndOfQueueMode.contextRadio => RadioSources.all,
        _ => null,
      };
}

final class _RankingRead {
  final call = CancelToken();
  final settled = Completer<void>();
}

/// One metadata page per listening origin. No URLs, queue items or player clock.
class RecommendationPage extends ChangeNotifier {
  RecommendationPage.song(this.api, int id, {bool library = false})
      : playlistId = null,
        seeds = [id],
        context = library ? RadioContext.library : RadioContext.song,
        _members = const [],
        _recordings = const {} {
    if (library) _variation = _random.nextInt(0x80000000);
  }
  RecommendationPage._(
      this.api, this.playlistId, this._members, this._recordings)
      : context = RadioContext.playlist,
        seeds = const [];
  static final _random = Random();
  static final _pages = Expando<Map<int, WeakReference<RecommendationPage>>>();
  // Keep recent visits warm. A playing origin or mounted panel remains reachable
  // independently of the navigation cache.
  static final _recent = Expando<List<RecommendationPage>>();
  static final _sources = Expando<RadioSources>();
  static void configure(CatalogApi api, EndOfQueueMode mode) {
    final sources = mode.radioSources ?? RadioSources.all;
    if (_sources[api] == sources) return;
    _sources[api] = sources;
    for (final ref
        in _pages[api]?.values ?? const <WeakReference<RecommendationPage>>[]) {
      ref.target?.restrict(sources);
    }
  }

  // An Add from another surface can succeed after its route disappears. Only
  // change an existing origin, and only for the account that sent the write.
  static RecommendationPage? existing(CatalogApi? api, int id) =>
      api == null ? null : _pages[api]?[id]?.target;

  void retirePlaylist() {
    final id = playlistId;
    if (!current || id == null || !identical(existing(api, id), this)) return;
    _pages[api]?.remove(id);
    _recent[api]?.remove(this);
    _retire();
  }

  // Reject the old ranks as soon as a playlist edit succeeds. A mounted detail screen
  // will read back the whole playlist (including concurrent changes) before
  // we ask for a new preview. Explicit playback reads do not wait on the UI.
  int _readbacks = 0;
  Future<void> withPlaylistReadback(Future<void> Function() update) async {
    _readbacks++;
    try {
      await update();
    } finally {
      _readbacks--;
      if (_readbacks == 0 && current && hasListeners && _rows == null) read();
    }
  }

  // Ranking changes do not supersede a pending playlist snapshot.
  Object _membershipRevision = Object();
  Object get membershipRevision => _membershipRevision;

  void added(Iterable<int> ids) {
    if (!current || playlistId == null) return;
    // A re-add can supersede a pending removal even if the ID is still here.
    _membershipRevision = Object();
    final updates = ids.toSet().difference(_members.toSet());
    if (updates.isEmpty) return;
    _members = [..._members, ...updates];
    _invalidate();
  }

  static RecommendationPage? playlist(CatalogApi api, Playlist playlist) {
    if (!api.isCurrent) return null;
    final pages = _pages[api] ??= {};
    pages.removeWhere((_, ref) => ref.target == null);
    final old = pages[playlist.id]?.target;
    final recent = _recent[api] ??= [];
    recent.remove(old);
    final members = playlist.tracks;
    if (!playlist.canManage ||
        playlist.isPublic ||
        playlist.id <= 0 ||
        members == null) {
      pages.remove(playlist.id)?.target?._retire();
      return null;
    }
    final ids = members.map((t) => t.id).toList();
    final recordings =
        members.map((t) => t.mbRecordingId).whereType<String>().toSet();
    final page = old ?? RecommendationPage._(api, playlist.id, ids, recordings);
    if (old == null) {
      pages[playlist.id] = WeakReference(page);
      page._sourcesFilter = _sources[api] ?? RadioSources.all;
    } else if (!listEquals(ids, old._members) ||
        !setEquals(recordings, old._recordings)) {
      // Change the epoch, not the handle retained by ordinary playback.
      old._members = ids;
      old._recordings = recordings;
      old.playlistChanged();
    }
    recent.add(page);
    if (recent.length > 12) recent.removeAt(0);
    return page;
  }

  RadioSources _sourcesFilter = RadioSources.all;
  RadioSources get sources => _sourcesFilter;
  void restrict(RadioSources value) {
    if (_sourcesFilter == value) return;
    _sourcesFilter = value;
    _invalidate();
  }

  void playlistChanged() {
    if (!current || playlistId == null) return;
    _membershipRevision = Object();
    _invalidate();
  }

  void _invalidate() {
    _resetRanking();
    final revision = _revision;
    Future.microtask(() {
      if (!current || revision != _revision) return;
      if (_readbacks == 0 && hasListeners) read();
      notifyListeners();
    });
  }

  final CatalogApi api;
  final RadioContext context;
  final int? playlistId;
  final List<int> seeds;
  List<int> _members;
  Set<String> _recordings;
  RadioWindow _window = RadioWindow();
  final _played = <int>{};
  final _streamed = <String>{};
  SongRadioMode _mode = SongRadioMode.playlist;
  SongRadioMode get mode => _mode;
  int? _variation;
  int? _claimedVariation;
  // The first Play adopts the visible preview. Navigation, rebuilding and
  // resuming do not count as fresh starts, nor does a manual queue insertion.
  void beginPlaylistPlayback() {
    if (!current || playlistId == null || sources != RadioSources.all) return;
    if (_claimedVariation != null && _claimedVariation == _variation) {
      _variation = _random.nextInt(0x80000000);
      _played.clear();
      _streamed.clear();
      _invalidate();
    }
    _claimedVariation = _variation ??= _random.nextInt(0x80000000);
  }

  // Change only when a rank is actually spent or the page is replaced.
  Object _warmToken = Object();
  Object get warmToken => _warmToken;
  // A mode change can replace a pending ranking, never a prepared song.
  Object _playbackOrigin = Object();
  Object get playbackOrigin => _playbackOrigin;
  Object _revision = Object();
  Object get revision => _revision;
  _RankingRead? _pending;

  void _resetRanking({bool changingMode = false}) {
    if (!changingMode) _playbackOrigin = Object();
    _revision = Object();
    _warmToken = Object();
    _window = RadioWindow();
    _rows = null;
    _depleted = false;
    failed = false;
    unpublished = false;
    // The old transport may not acknowledge cancellation until its response
    // arrives. Wake the queue now so it can join the replacement read.
    final old = _pending;
    _pending = null;
    old?.call.cancel();
    old?.settled.complete();
  }

  bool _retired = false;
  bool get current => !_retired && api.isCurrent;
  void _retire() {
    _retired = true;
    _resetRanking();
    Future.microtask(notifyListeners);
  }

  List<RadioPick>? _rows;
  List<RadioPick>? get rows => current ? _rows : null;
  bool failed = false;
  bool unpublished = false;
  bool _depleted = false;
  bool get depleted => current && !failed && _depleted;
  final _hidden = <int>{};
  int get hiddenCount => _hidden.length;
  bool hidden(int id) => _hidden.contains(id);
  void hide(int id) {
    if (!_hidden.add(id)) return;
    if (_hidden.length > 128) _hidden.remove(_hidden.first);
    notifyListeners();
  }

  void restoreHidden() {
    final onPage = _rows?.whereType<OwnedPick>().map((p) => p.track.id).toSet();
    final refreshNeeded = onPage == null || !onPage.containsAll(_hidden);
    _hidden.clear();
    if (refreshNeeded) {
      refresh();
    } else {
      notifyListeners();
    }
  }

  Set<String> _excluded = {};
  bool get hasDismissals => _excluded.isNotEmpty;
  void dismissStream(String mbid) {
    _excluded = {mbid, ..._excluded.take(99)};
    notifyListeners();
  }

  bool dismissed(String mbid) => _excluded.contains(mbid);
  void refresh({SongRadioMode? mode, bool reset = false}) {
    if (!current) return;
    _resetRanking(changingMode: !reset && mode != null && mode != _mode);
    _mode = mode ?? _mode;
    if (reset) {
      _excluded = {};
      _hidden.clear();
    }
    _variation = _random.nextInt(0x80000000);
    read();
    notifyListeners();
  }

  Future<void> read({bool next = false, Iterable<int> queue = const []}) {
    if (!current ||
        (!next && failed) ||
        (_rows != null && (!next || !_depleted))) {
      return Future.value();
    }
    final pending = _pending;
    if (pending != null) return pending.settled.future;
    if (sources == RadioSources.all) _variation ??= _random.nextInt(0x80000000);
    final request = _pending = _RankingRead();
    unawaited(_read(request, queue));
    return request.settled.future;
  }

  Future<void> _read(_RankingRead request, Iterable<int> queue) async {
    bool valid() => current && identical(_pending, request);
    failed = false;
    unpublished = false;
    try {
      final picks = await RadioRecommendations(api.client).page(
          context: context,
          playlistId: playlistId,
          seeds: seeds,
          mode: mode,
          sources: sources,
          variation: _variation,
          window: _window,
          cancel: request.call,
          excluded: sources == RadioSources.catalog
              ? const {}
              : {..._hidden, ..._played.toList().reversed, ...queue},
          excludeMbids: {..._excluded, ..._streamed},
          stillCurrent: valid);
      if (!valid()) return;
      for (final pick in picks.whereType<OwnedPick>()) {
        if (pick.track.durationMs < 1000) _rememberTrack(pick.track.id);
      }
      _rows = List.unmodifiable(picks.where((pick) => switch (pick) {
            OwnedPick(:final track) => track.durationMs >= 1000 &&
                !_members.contains(track.id) &&
                !seeds.contains(track.id),
            StreamPick(:final recording) =>
              !_recordings.contains(recording.mbid),
          }));
      _depleted =
          _window.locallyFiltered || (picks.isNotEmpty && _rows!.isEmpty);
    } catch (error) {
      if (!valid()) return;
      unpublished = sources == RadioSources.catalog && api.unpublished(error);
      if (unpublished) {
        _depleted = false;
        _rows = const [];
      } else {
        failed = true;
      }
    } finally {
      if (identical(_pending, request)) {
        _pending = null;
        request.settled.complete();
        if (current) notifyListeners();
      }
    }
  }

  void _rememberTrack(int id) {
    _played.add(id);
    if (_played.length > RadioWindow.memoryLimit) _played.remove(_played.first);
  }

  void consume(RadioPick pick) {
    if (!current || _rows?.contains(pick) != true) return;
    switch (pick) {
      case OwnedPick(:final track):
        _rememberTrack(track.id);
      case StreamPick(:final recording):
        _streamed.add(recording.mbid);
        if (_streamed.length > RadioWindow.memoryLimit) {
          _streamed.remove(_streamed.first);
        }
    }
    _rows = List.unmodifiable(_rows!.where((p) => !identical(pick, p)));
    _depleted = _rows!.isEmpty;
    _warmToken = Object();
    notifyListeners();
  }
}
