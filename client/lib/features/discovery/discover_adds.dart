import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/api/catalog_api.dart';
import 'discover_song.dart';

enum AddPhase { adding, needsSource, failed, added }

/// One song on its way into the Library. It keeps the song's own facts, so a
/// download that fails later is still that song.
class SongAdd {
  SongAdd._(this.song, this.phase, {this.url});
  final DiscoverSong song;
  AddPhase phase;

  /// The upload the listener chose, if they chose one.
  final String? url;
  int? trackId;
  String? _job;
  bool _imported = false;

  /// A download was accepted, so this belongs in Imports until it finishes,
  /// also while it is tried again.
  bool get inImports => (_imported || _job != null) && phase != AddPhase.added;
}

/// What this account is adding, shared by every page that shows the song. The
/// account's own copies come from the server; a song is only ever called added
/// once there is a track to play.
class DiscoverAdds extends ChangeNotifier {
  DiscoverAdds._(this.api) {
    api.scope.changes.addListener(_account);
  }
  static final _all = Expando<DiscoverAdds>();
  factory DiscoverAdds.of(CatalogApi api) => _all[api] ??= DiscoverAdds._(api);

  final CatalogApi api;
  final _adds = <String, SongAdd>{};
  final _removed = <int>{};
  Timer? _poll;
  int _quiet = 0;
  int _listeners = 0;

  /// Moves on with every song the listener touches and every search. A late
  /// answer compares it before it opens anything.
  int get attention => _attention;
  int _attention = 0;
  void attend() => _attention++;

  SongAdd? operator [](String mbid) => _adds[mbid];

  /// The copy this account plays, from the page's own answer or from an Add
  /// that finished since.
  int? trackOf(DiscoverSong song) {
    final known = song.trackId;
    if (known != null && !_removed.contains(known)) return known;
    return _adds[song.mbid]?.trackId;
  }

  /// Songs whose download was accepted and is not done, newest first.
  List<SongAdd> get imports =>
      _adds.values.where((add) => add.inImports).toList().reversed.toList();
  Iterable<SongAdd> get adding =>
      _adds.values.where((add) => add.phase == AddPhase.adding);

  /// What the strip says last, until it leaves.
  SongAdd? get news => _news;
  SongAdd? _news;
  Timer? _newsEnds;

  void _tell(SongAdd add) {
    _news = add;
    _newsEnds?.cancel();
    _newsEnds = Timer(const Duration(seconds: 4), () {
      _news = null;
      notifyListeners();
    });
  }

  /// The listener took a track out of the Library.
  void removed(int trackId) {
    _removed.add(trackId);
    _adds.removeWhere((_, add) => add.trackId == trackId);
    notifyListeners();
  }

  /// Adds [song] from [url], or from whatever the server matches. Null means
  /// it was accepted. Nothing here repeats the request by itself.
  ///
  /// Another upload may be picked while one is still downloading. The server
  /// then ends the older download and calls it failed, so only the newest pick
  /// is ever followed.
  Future<DiscoverException?> add(DiscoverSong song, {String? url}) async {
    final before = _adds[song.mbid];
    final older = before?.phase == AddPhase.adding ? before : null;
    if (!api.isCurrent || older != null && (url == null || url == older.url)) {
      return null;
    }
    final add = SongAdd._(song, AddPhase.adding, url: url)
      .._imported = before?.inImports ?? false;
    _follow(add);
    bool newest() => identical(_adds[song.mbid], add);
    try {
      final receipt = await api.addRecording(song.mbid,
          url: url,
          edition: song.edition,
          indexRef: song.indexRef,
          current: () => api.isCurrent);
      // Kept even when a newer pick is out: a refused one brings this back.
      add._job = receipt.jobId;
      if (receipt.trackId case final track?) {
        add
          ..trackId = track
          ..phase = AddPhase.added;
        if (newest()) _finish(add, track);
      }
      if (!newest()) return null;
      _quiet = 0;
      _schedule();
      notifyListeners();
      return null;
    } catch (error) {
      if (!api.isCurrent) return null;
      final refusal = error is DiscoverException
          ? error
          : DiscoverException(DiscoverProblem.unavailable, 0);
      // A chosen upload that would not add leaves the song still in need of
      // one. The sheet says which upload it was.
      add.phase = url != null && before?.phase == AddPhase.needsSource ||
              const {DiscoverProblem.noSource, DiscoverProblem.sourcesDown}
                  .contains(refusal.problem)
          ? AddPhase.needsSource
          : AddPhase.failed;
      if (!newest()) return null;
      // Refused, so the earlier download goes on. A reply that never came may
      // have been a yes, and then the earlier one is over.
      if (older != null && refusal.errorCode != null) {
        _quiet = 0;
        _follow(older);
        _schedule();
      } else {
        notifyListeners();
      }
      return refusal;
    }
  }

  void _follow(SongAdd add) {
    if (_news?.song.mbid == add.song.mbid) _news = null;
    _adds
      ..remove(add.song.mbid)
      ..[add.song.mbid] = add;
    notifyListeners();
  }

  void _finish(SongAdd add, int track) {
    add
      ..trackId = track
      ..phase = AddPhase.added;
    _removed.remove(track);
    _tell(add);
  }

  void _schedule() {
    _poll?.cancel();
    if (_listeners == 0 ||
        !api.isCurrent ||
        !adding.any((add) => add._job != null)) {
      return;
    }
    _poll = Timer(
        Duration(milliseconds: _quiet < 10 ? 1500 : 5000), () => _check());
  }

  Future<void> _check() async {
    _quiet++;
    var changed = false;
    for (final add in adding.where((add) => add._job != null).toList()) {
      bool current() =>
          api.isCurrent &&
          identical(_adds[add.song.mbid], add) &&
          add.phase == AddPhase.adding;
      try {
        final job = await api.addJob(add._job!, current: current);
        if (!current()) continue;
        if (job.status == 'complete' && job.trackId != null) {
          _finish(add, job.trackId!);
          changed = true;
        } else if (job.status == 'failed') {
          add.phase = AddPhase.failed;
          _tell(add);
          changed = true;
        }
      } catch (error) {
        // Not hearing about a download is not a failed download. Only a job
        // the server no longer knows is.
        if (current() &&
            DiscoverException.of(error) == DiscoverProblem.notFound) {
          add.phase = AddPhase.failed;
          _tell(add);
          changed = true;
        }
      }
    }
    if (!api.isCurrent) return;
    if (changed) notifyListeners();
    _schedule();
  }

  void _account() {
    if (api.isCurrent) return;
    api.scope.changes.removeListener(_account);
    _poll?.cancel();
    _newsEnds?.cancel();
    _news = null;
    _adds.clear();
    notifyListeners();
  }

  // Downloads are followed only while a page is showing them.
  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    if (++_listeners == 1) {
      _quiet = 0;
      _schedule();
    }
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (--_listeners > 0) return;
    _listeners = 0;
    _poll?.cancel();
    _newsEnds?.cancel();
    _news = null;
  }
}
