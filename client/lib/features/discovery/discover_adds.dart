import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/api/catalog_api.dart';
import '../../core/audio/playback_source_resolver.dart' show NewCopy;
import 'discover_song.dart';

enum AddPhase { adding, needsSource, failed, added }

/// One song on its way into the Library. It keeps the song's own facts, so a
/// download that fails later is still that song.
class SongAdd {
  SongAdd._(this.song, this.phase, {this.url, this.replaces});
  final DiscoverSong song;
  AddPhase phase;

  /// The upload the listener chose, if they chose one.
  final String? url;

  /// The copy this one takes the place of. It stays until this one is saved.
  int? replaces;
  int? trackId;
  String? _job;
  bool _imported = false;

  /// A download was accepted, so this belongs in Imports until it finishes,
  /// also while it is tried again.
  bool get inImports => (_imported || _job != null) && phase != AddPhase.added;
}

/// The server's answer to an Add. [already] means the chosen upload is the one
/// the Library has. Neither means it was accepted.
typedef AddAnswer = ({DiscoverException? refusal, bool already});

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

  /// Each song's copy as last heard, and where the copies went that gave way
  /// to another. Pages read before that still name the old one.
  final _tracks = <String, int>{};
  final _replaced = <int, int>{};
  final _removed = <int>{};
  Timer? _poll, _askAgain;
  bool _restored = false, _restoring = false;
  int _restores = 0;
  Future<RecordingDownloads>? _firstRead;

  /// The newest download known for each song, to tell a new one from it.
  final _lastJob = <String, String>{};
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
  int? trackOf(DiscoverSong song) =>
      _live(song.trackId) ?? _live(_tracks[song.mbid]);

  int? _live(int? trackId) {
    var track = trackId;
    while (_replaced[track] != null) {
      track = _replaced[track];
    }
    return _removed.contains(track) ? null : track;
  }

  /// Each copy's own length. A file is often not as long as the catalog says.
  final _lengths = <int, int>{};
  final _measuring = <int>{};
  final _measured = <int>{};

  /// The length to show for a song of [catalogMs] that is saved as [track].
  /// Null while its own is on the way, because the catalog's may be wrong.
  int? lengthOf(int? track, int? catalogMs) => track == null
      ? catalogMs
      : _lengths[track] ?? (_measuring.contains(track) ? null : catalogMs);

  /// Asks for the lengths of [tracks] that are not known yet, an [album]'s at
  /// once as far as the Library files them under it. One that gave no answer is
  /// asked for [again] only when the listener does something new.
  Future<void> measure(Iterable<int> tracks,
      {String? album, bool again = true}) async {
    final unknown = tracks
        .where((track) =>
            !_lengths.containsKey(track) &&
            !_measuring.contains(track) &&
            (again || !_measured.contains(track)))
        .toSet();
    if (unknown.isEmpty || !api.isCurrent) return;
    _measuring.addAll(unknown);
    _measured.addAll(unknown);
    bool current() => api.isCurrent;
    try {
      if (album != null && album.isNotEmpty && unknown.length > 1) {
        _lengths.addAll(await api.savedLengths(album: album, current: current));
      }
      await Future.wait([
        for (final track in unknown)
          if (!_lengths.containsKey(track))
            api
                .savedLengths(trackId: track, current: current)
                .then(_lengths.addAll)
      ]);
    } catch (_) {
      // The catalog's length is the next best.
    } finally {
      _measuring.removeAll(unknown);
      if (api.isCurrent) notifyListeners();
    }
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

  /// A copy that could not be replaced. It is said until the listener has
  /// dealt with it, because the song itself looks as it did before.
  SongAdd? get unreplaced => _unreplaced;
  SongAdd? _unreplaced;
  void dismiss() {
    _unreplaced = null;
    notifyListeners();
  }

  /// The downloads as the app finds them at its start. One read serves all who
  /// ask, and only a failed one is made again.
  Future<RecordingDownloads> _atStart() {
    final read =
        _firstRead ??= api.recordingDownloads(current: () => api.isCurrent);
    unawaited(read.then<void>((_) {}, onError: (_) {
      if (identical(_firstRead, read)) _firstRead = null;
    }));
    return read;
  }

  /// The copies that took the place of [gone] tracks while the app was closed.
  /// The caller knows that the Library has none of those any more.
  Future<Map<int, NewCopy>> copiesFor(Set<int> gone) async {
    final replaced = (await _atStart()).replaced;
    final copies = {
      for (final track in gone)
        if (replaced[track] case final copy?) track: copy
    };
    await measure(copies.values.map((copy) => copy.trackId!));
    return {
      for (final MapEntry(key: track, value: copy) in copies.entries)
        track: (
          trackId: copy.trackId!,
          durationMs: lengthOf(copy.trackId, copy.durationMs)
        )
    };
  }

  /// Takes up what the server went on adding while the app was away. Ordinary
  /// links have no song and stay as they are.
  Future<void> _restore() async {
    if (_restored || _restoring || !api.isCurrent) return;
    _restoring = true;
    try {
      final jobs = (await _atStart()).newest;
      _restored = true;
      final found = <SongAdd>[];
      for (final job in jobs.values.toList()
        ..sort((a, b) => a.at.compareTo(b.at))) {
        _lastJob.putIfAbsent(job.mbid, () => job.jobId);
        if (job.complete ||
            _adds.containsKey(job.mbid) ||
            _tracks.containsKey(job.mbid)) {
          continue;
        }
        found.add(_adds[job.mbid] = SongAdd._(DiscoverSong.download(api, job),
            job.failed ? AddPhase.failed : AddPhase.adding,
            url: job.url)
          .._job = job.jobId
          .._imported = true);
      }
      if (found.isEmpty) return;
      notifyListeners();
      // Known before a download can finish, so the player can move on with it.
      await Future.wait(found.map(_findCopy));
      if (!api.isCurrent) return;
      notifyListeners();
      _quiet = 0;
      _schedule();
    } catch (_) {
      if (!_restored && _listeners > 0 && api.isCurrent && _restores < 4) {
        _askAgain = Timer(Duration(seconds: 3 << _restores++), _restore);
      }
    } finally {
      _restoring = false;
    }
  }

  Future<void> _findCopy(SongAdd add) async {
    final song = add.song;
    try {
      final track =
          await api.copyOf(song.mbid, song.title, current: () => api.isCurrent);
      if (track == null || !identical(_adds[song.mbid], add)) return;
      _tracks.putIfAbsent(song.mbid, () => track);
      if (add.url != null) {
        add.replaces = track;
      } else if (add.phase == AddPhase.failed) {
        // It got there some other way.
        _adds.remove(song.mbid);
      }
    } catch (_) {
      // A page that lists the song will name its copy.
    }
  }

  /// A reply that never came may still have been a yes. The server lists the
  /// download then.
  Future<bool> _wasAccepted(SongAdd add) async {
    try {
      final job = (await api.recordingDownloads(current: () => api.isCurrent))
          .newest[add.song.mbid];
      if (job == null ||
          job.jobId == _lastJob[add.song.mbid] ||
          job.failed ||
          job.complete && !_restored) {
        return false;
      }
      add._job = _lastJob[add.song.mbid] = job.jobId;
      return true;
    } catch (_) {
      return false;
    }
  }

  void _tell(SongAdd add) {
    if (add.phase == AddPhase.failed && add.replaces != null) {
      _unreplaced = add;
      return;
    }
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
    _tracks.removeWhere((_, track) => track == trackId);
    _adds.removeWhere((_, add) => add.trackId == trackId);
    for (final add in _adds.values) {
      if (add.replaces == trackId) add.replaces = null;
    }
    if (_unreplaced?.replaces == null) _unreplaced = null;
    notifyListeners();
  }

  /// Adds [song] from [url], or from whatever the server matches. Nothing here
  /// repeats the request by itself.
  ///
  /// A chosen upload is always sent: only the server knows whether it is the
  /// one already there. It may be chosen while another one is downloading. The
  /// server then ends the older download, so only the newest pick is followed.
  Future<AddAnswer> add(DiscoverSong song, {String? url}) async {
    const accepted = (refusal: null, already: false);
    final before = _adds[song.mbid];
    final older = before?.phase == AddPhase.adding ? before : null;
    if (!api.isCurrent || older != null && url == null) return accepted;
    final add = SongAdd._(song, AddPhase.adding,
        url: url, replaces: url == null ? null : trackOf(song))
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
      if (receipt.jobId case final job?) _lastJob[song.mbid] = job;
      if (receipt.trackId case final track?) {
        add
          ..trackId = track
          ..phase = AddPhase.added;
        if (newest()) {
          _keep(add, track);
          if (url == null) _tell(add);
          notifyListeners();
        }
        return (refusal: null, already: url != null);
      }
      _sent(add, older);
      return accepted;
    } catch (error) {
      if (!api.isCurrent) return accepted;
      final refusal = error is DiscoverException
          ? error
          : DiscoverException(DiscoverProblem.unavailable, 0);
      if (refusal.errorCode == null && await _wasAccepted(add)) {
        _sent(add, older);
        return accepted;
      }
      if (!api.isCurrent) return accepted;
      // A chosen upload that would not add leaves the song still in need of
      // one. The sheet says which upload it was.
      add.phase = url != null && before?.phase == AddPhase.needsSource ||
              const {DiscoverProblem.noSource, DiscoverProblem.sourcesDown}
                  .contains(refusal.problem)
          ? AddPhase.needsSource
          : AddPhase.failed;
      final answer = (refusal: refusal, already: false);
      if (!newest()) return answer;
      // Refused, so everything is as it was: an earlier download goes on, and
      // a saved copy is still the copy. A reply that never came may have been
      // a yes, and then the earlier one is over.
      if (refusal.errorCode != null &&
          (older != null || add.replaces != null)) {
        _quiet = 0;
        if (before == null) {
          _adds.remove(song.mbid);
        } else {
          _follow(before);
          if (before.phase == AddPhase.failed) _tell(before);
        }
        _schedule();
      } else if (add.replaces != null) {
        _tell(add);
      }
      notifyListeners();
      return answer;
    }
  }

  void _sent(SongAdd add, SongAdd? older) {
    if (!identical(_adds[add.song.mbid], add)) return;
    _quiet = 0;
    _schedule();
    notifyListeners();
    if (older?._job case final job?) unawaited(_lookBack(add, job));
  }

  /// The download [add] took over from may have finished just before that, and
  /// then there is a copy to play until [add] is there.
  Future<void> _lookBack(SongAdd add, String job) async {
    bool current() =>
        api.isCurrent &&
        identical(_adds[add.song.mbid], add) &&
        add.phase == AddPhase.adding;
    try {
      final found = await api.addJob(job, current: current);
      if (!current() || found.status != 'complete' || found.trackId == null) {
        return;
      }
      _save(add.song, found.trackId!, add.replaces);
      add.replaces = found.trackId;
      notifyListeners();
    } catch (_) {
      // Not knowing costs only the older copy's Play.
    }
  }

  void _follow(SongAdd add) {
    if (_news?.song.mbid == add.song.mbid) _news = null;
    if (_unreplaced?.song.mbid == add.song.mbid) _unreplaced = null;
    _adds
      ..remove(add.song.mbid)
      ..[add.song.mbid] = add;
    notifyListeners();
  }

  void _keep(SongAdd add, int track) {
    add
      ..trackId = track
      ..phase = AddPhase.added;
    _save(add.song, track, add.replaces);
  }

  /// From now on [track] is the song's copy wherever [old] was.
  void _save(DiscoverSong song, int track, int? old) {
    final was = old ?? trackOf(song);
    _removed.remove(track);
    // A shared upload chosen again can come back under its first ID.
    _replaced.remove(track);
    _tracks[song.mbid] = track;
    if (was == track) return;
    if (was != null) _replaced[was] = track;
    api.savedCopies.value = (mbid: song.mbid, trackId: track, replaced: was);
  }

  void _finish(SongAdd add, int track) {
    _keep(add, track);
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
    _askAgain?.cancel();
    _newsEnds?.cancel();
    _news = _unreplaced = null;
    _lastJob.clear();
    _adds.clear();
    _tracks.clear();
    _lengths.clear();
    notifyListeners();
  }

  // Downloads are followed only while a page is showing them.
  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    if (++_listeners == 1) {
      _quiet = 0;
      _schedule();
      unawaited(_restore());
    }
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (--_listeners > 0) return;
    _listeners = 0;
    _poll?.cancel();
    _askAgain?.cancel();
    _newsEnds?.cancel();
    _news = null;
  }
}
