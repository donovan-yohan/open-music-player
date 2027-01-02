import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart';

import '../../core/api/catalog_api.dart';

/// Where the one extra look for newer music stands.
enum NewerMusic { idle, looking, nothing, failed, done }

/// One question and its growing answer. Rows are only ever appended: a later
/// page or a late live answer may add a fact to a row, never move it.
class MusicList extends ChangeNotifier {
  MusicList(this.api,
      {this.query = '',
      this.kind,
      this.artistMbid,
      this.pageSize = 20,
      this.onRouteMissing});
  final CatalogApi api;
  final String query;
  final CatalogKind? kind;
  final String? artistMbid;
  final int pageSize;
  final VoidCallback? onRouteMissing;

  final _rows = <(CatalogKind, String), MusicEntry>{};
  List<MusicEntry> get rows => List.unmodifiable(_rows.values);
  MusicPage? _first;
  MusicPage? get first => _first;
  bool _loading = false, _more = false, _asked = false, _disposed = false;
  bool get loading => _loading;
  bool get hasMore => _more;
  DiscoverProblem? failure, moreFailure;
  NewerMusic newer = NewerMusic.idle;
  CancelToken? _page, _live;
  Timer? _idle;
  bool _settled = false;
  int _offset = 0;

  /// The reader's place, kept while another tab or page is open.
  double scroll = 0;

  /// Said once to a screen reader when rows arrive below.
  final arrivals = ValueNotifier<int>(0);

  bool get _usable => !_disposed && api.isCurrent;

  /// "No matches" is only true when everything that was asked did answer.
  bool get empty => _first != null && _rows.isEmpty && !_first!.partial;
  bool get failed =>
      failure != null || (_first != null && _rows.isEmpty && _first!.partial);
  bool get weak => _rows.isNotEmpty && _first!.match != MusicMatch.strong;
  bool get canLookForNewer =>
      _first?.liveAvailable == true &&
      _first!.source != MusicSource.musicbrainz;

  Future<void> load() => _read(0);

  Future<void> loadMore() async {
    if (_more && !_loading && moreFailure == null) await _read(_offset);
  }

  Future<void> retry() {
    if (moreFailure == null) {
      _first = null;
      _rows.clear();
      failure = null;
      return _read(0);
    }
    moreFailure = null;
    return _read(_offset);
  }

  Future<void> _read(int offset) async {
    if (!_usable || _loading) return;
    final cancel = _page = CancelToken();
    bool current() => _usable && identical(cancel, _page);
    _loading = true;
    _notify();
    try {
      final page = await api.music(
          query: query,
          kind: kind,
          artistMbid: artistMbid,
          limit: pageSize,
          offset: offset,
          current: current,
          cancel: cancel);
      if (!current()) return;
      _first ??= page;
      _offset = offset + page.received;
      _more = page.hasMore && _offset <= 200;
      for (final row in page.results) {
        _rows.putIfAbsent(row.identity, () => row);
      }
    } catch (error) {
      if (!current()) return;
      final problem = DiscoverException.of(error);
      if (offset > 0) {
        moreFailure = problem;
      } else if (problem == DiscoverProblem.routeMissing &&
          onRouteMissing != null) {
        scheduleMicrotask(onRouteMissing!);
        return;
      } else {
        failure = problem;
      }
    } finally {
      if (current()) {
        _loading = false;
        _notify();
        _lookIfWeak();
      }
    }
  }

  /// A loose match is worth one look at MusicBrainz without being asked, once
  /// the words have settled.
  void settle(Duration after) {
    _idle?.cancel();
    if (_asked || !_usable) return;
    _settled = false;
    _idle = Timer(after, () {
      _settled = true;
      _lookIfWeak();
    });
  }

  void rest() {
    _idle?.cancel();
    _settled = false;
  }

  void _lookIfWeak() {
    // While still searching, the answer itself asks again.
    if (_settled && weak && canLookForNewer && !_asked) {
      unawaited(lookForNewer(asked: false));
    }
  }

  Future<void> lookForNewer({bool asked = true, int? limit}) async {
    if (!_usable || newer == NewerMusic.looking) return;
    final cancel = _live = CancelToken();
    bool current() => _usable && identical(cancel, _live);
    _asked = true;
    newer = NewerMusic.looking;
    _notify();
    try {
      final page = await api.music(
          query: query,
          kind: kind,
          artistMbid: artistMbid,
          limit: limit ?? pageSize,
          live: true,
          current: current,
          cancel: cancel);
      if (!current()) return;
      var added = 0;
      for (final row in page.results) {
        final known = _rows[row.identity];
        if (known == null) {
          _rows[row.identity] = row;
          added++;
        } else {
          _rows[row.identity] = known.withFactsOf(row);
        }
      }
      // The server answers from its own copy when MusicBrainz does not.
      final answered = page.source == MusicSource.musicbrainz && !page.partial;
      newer = added > 0
          ? NewerMusic.done
          : !answered
              ? NewerMusic.failed
              : asked
                  ? NewerMusic.nothing
                  : NewerMusic.done;
      if (added > 0) arrivals.value = added;
    } catch (_) {
      if (current()) newer = NewerMusic.failed;
    } finally {
      if (current()) {
        _live = null;
        _notify();
      }
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _idle?.cancel();
    _page?.cancel();
    _live?.cancel();
    arrivals.dispose();
    super.dispose();
  }
}
