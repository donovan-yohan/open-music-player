import 'dart:async';

import 'package:dio/dio.dart' show CancelToken, DioException, DioExceptionType;
import 'package:flutter/foundation.dart';

import '../../core/api/catalog_api.dart';
import '../../core/discovery/discovery_models.dart';
import '../../core/discovery/discovery_service.dart';
import 'discover_adds.dart';
import 'music_list.dart';

enum DiscoverSection { all, songs, artists, albums, uploads, podcasts }

/// One account's search. It outlives the page so that coming back, by any
/// route, shows the same words, tab, rows and place.
class DiscoverVisit extends ChangeNotifier {
  DiscoverVisit._(this.api) {
    api.scope.changes.addListener(_account);
  }
  static final _visits = Expando<DiscoverVisit>();
  factory DiscoverVisit.of(CatalogApi api) =>
      _visits[api] ??= DiscoverVisit._(api);

  /// How long words must rest before anything outside SoundQ is asked.
  static const pause = Duration(seconds: 1);

  final CatalogApi api;
  String words = '';
  DiscoverSection section = DiscoverSection.all;
  final _lists = <DiscoverSection, MusicList>{};
  UploadSearch? _uploads;
  Timer? _uploadPause;
  DiscoverSection? _beforeLink;

  /// The server has no music route, so the older page takes over.
  bool older = false;

  static final _bare = RegExp(
      r'^((www|m|music)\.)?(youtube\.com|youtu\.be|soundcloud\.com)/\S+$|^on\.soundcloud\.com/\S+$',
      caseSensitive: false);

  /// Words and a link are told apart as the server does it.
  static bool isLink(String words) {
    if (_bare.hasMatch(words)) return true;
    final link = RegExp(r'\s').hasMatch(words) ? null : Uri.tryParse(words);
    return link != null &&
        const {'http', 'https'}.contains(link.scheme) &&
        link.host.isNotEmpty;
  }

  MusicList? get list => _lists[section];
  UploadSearch? get uploads => _uploads;

  /// A local answer is quick enough to follow typing. Each answer says where
  /// it came from.
  bool get answersLocally => _local;
  bool _local = true;

  void search(String value, {bool submitted = false}) {
    final next = value.trim();
    if (next != words) {
      DiscoverAdds.of(api).attend();
      _drop();
      words = next;
      // Only an upload can answer a link. Plain words go back to where the
      // reader was.
      if (isLink(next)) {
        _beforeLink ??= section;
        section = DiscoverSection.uploads;
      } else if (_beforeLink case final before?) {
        section = before;
        _beforeLink = null;
      }
    }
    _ask(submitted ? Duration.zero : pause);
    notifyListeners();
  }

  void open(DiscoverSection next) {
    DiscoverAdds.of(api).attend();
    _beforeLink = null;
    section = next;
    _ask(Duration.zero);
    notifyListeners();
  }

  void _ask(Duration settle) {
    if (words.isEmpty || older || !api.isCurrent) return;
    if (section == DiscoverSection.podcasts) return;
    if (section == DiscoverSection.uploads) {
      _uploadPause?.cancel();
      if (_uploads != null) return;
      void start() {
        _uploads = UploadSearch(api, words)..load();
        notifyListeners();
      }

      settle == Duration.zero ? start() : _uploadPause = Timer(settle, start);
      return;
    }
    if (words.runes.length > 160) return;
    _lists.putIfAbsent(section, () {
      final list = MusicList(api,
          query: words,
          kind: switch (section) {
            DiscoverSection.songs => CatalogKind.song,
            DiscoverSection.artists => CatalogKind.artist,
            DiscoverSection.albums => CatalogKind.album,
            _ => null,
          }, onRouteMissing: () {
        if (older) return;
        older = true;
        _drop();
        notifyListeners();
      });
      list.addListener(() {
        if (list.first case final page?) {
          _local = page.source != MusicSource.musicbrainz;
        }
      });
      unawaited(list.load());
      return list;
    }).settle(settle);
  }

  /// Nothing new leaves for other services while nobody is looking. Coming
  /// back takes it up again.
  void rest() {
    _uploadPause?.cancel();
    for (final list in _lists.values) {
      list.rest();
    }
  }

  void resume() => _ask(pause);

  void _drop() {
    _uploadPause?.cancel();
    for (final list in _lists.values) {
      list.dispose();
    }
    _lists.clear();
    _uploads?.dispose();
    _uploads = null;
  }

  void _account() {
    if (api.isCurrent) return;
    api.scope.changes.removeListener(_account);
    _drop();
    words = '';
  }
}

typedef FoundUpload = ({
  DiscoveryCandidate candidate,
  DiscoverySelectionSession? selection
});

UploadProvider? uploadProviderOf(String name) => name.contains('soundcloud')
    ? UploadProvider.soundcloud
    : name.contains('youtube')
        ? UploadProvider.youtube
        : null;

/// The uploads for some words, or the one upload at a link.
class UploadSearch extends ChangeNotifier {
  UploadSearch(this.api, this.words) : link = DiscoverVisit.isLink(words);
  final CatalogApi api;
  final String words;
  final bool link;
  final rows = <FoundUpload>[];
  final failed = <UploadProvider>{};
  bool loading = false, answered = false;
  DiscoverProblem? failure;
  double scroll = 0;
  CancelToken? _request;
  bool _disposed = false;

  Future<void> load() => _read(UploadProvider.values.toSet());

  /// Asks only who failed. What they find goes below what is already there.
  Future<void> retry() =>
      _read(failed.isEmpty ? UploadProvider.values.toSet() : {...failed});

  Future<void> _read(Set<UploadProvider> providers) async {
    if (loading || _disposed || !api.isCurrent) return;
    final cancel = _request = CancelToken();
    bool current() =>
        !_disposed && api.isCurrent && identical(cancel, _request);
    loading = true;
    failure = null;
    notifyListeners();
    try {
      if (link) {
        final found = await _resolve(current, cancel);
        if (!current()) return;
        rows.add(found);
      } else {
        final reply = await _search(words, providers, current, cancel);
        if (!current()) return;
        failed.removeAll(providers);
        for (final provider in reply.providers) {
          final name = uploadProviderOf(provider.provider);
          if (provider.status != 'ok' && providers.contains(name)) {
            failed.add(name!);
          }
        }
        final known = rows.map((row) => row.candidate.sourceUrl).toSet();
        rows.addAll(
            _uploads(reply).where((row) => known.add(row.candidate.sourceUrl)));
      }
      answered = true;
    } catch (error) {
      if (current()) failure = _problem(error);
    } finally {
      if (current()) {
        loading = false;
        notifyListeners();
      }
    }
  }

  Future<DiscoverySearchResponse> _search(
          String text,
          Set<UploadProvider> providers,
          bool Function() current,
          CancelToken cancel) =>
      api.client.inAuthSession(
          api.scope,
          () => DiscoveryService(api.client).search(text,
              providers: [for (final provider in providers) provider.name],
              current: current,
              cancel: cancel));

  static Iterable<FoundUpload> _uploads(DiscoverySearchResponse reply) => [
        ...reply.results,
        for (final section in reply.sections)
          for (final item in section.items)
            if (item.candidate != null) item.candidate!
      ]
          .where((candidate) =>
              candidate.downloadable &&
              uploadProviderOf(candidate.provider) != null)
          .map((candidate) =>
              (candidate: candidate, selection: reply.selection));

  Future<FoundUpload> _resolve(
      bool Function() current, CancelToken cancel) async {
    final response = await api.client.sessionRequest<Map<String, dynamic>>(
        api.scope, '/discovery/resolve-url',
        method: 'POST',
        data: {'url': words},
        stillCurrent: current,
        guardAuthRefresh: true,
        cancelToken: cancel);
    final data = response.data!;
    return (
      candidate: DiscoveryCandidate.fromJson(
          Map<String, dynamic>.from(data['candidate'] as Map)),
      selection: DiscoverySelectionSession.fromJson(data)
    );
  }

  /// The server accepts one choice for each search it answered. A second
  /// upload from the same list needs its own answer to choose from.
  Future<FoundUpload?> renew(FoundUpload row) async {
    final cancel = CancelToken();
    bool current() => !_disposed && api.isCurrent;
    if (link) return _resolve(current, cancel);
    final provider = uploadProviderOf(row.candidate.provider);
    if (provider == null) return null;
    final reply = await _search(words, {provider}, current, cancel);
    return _uploads(reply)
        .where((found) => found.candidate.sourceUrl == row.candidate.sourceUrl)
        .firstOrNull;
  }

  static DiscoverProblem _problem(Object error) {
    if (error is! DioException) return DiscoverProblem.unavailable;
    if (error.response == null) {
      return const {
        DioExceptionType.connectionError,
        DioExceptionType.connectionTimeout,
        DioExceptionType.unknown
      }.contains(error.type)
          ? DiscoverProblem.unreachable
          : DiscoverProblem.unavailable;
    }
    final data = error.response!.data;
    final body = data is Map ? data['error'] ?? data : null;
    final code = body is Map ? body['code'] : null;
    return switch (code) {
      'RESOLVE_UNSUPPORTED_URL' ||
      'RESOLVE_INVALID_URL' ||
      'UNSUPPORTED_LINK' =>
        DiscoverProblem.unsupportedLink,
      'PROTECTED_LINK' => DiscoverProblem.protectedLink,
      _ => DiscoverProblem.unavailable,
    };
  }

  @override
  void dispose() {
    _disposed = true;
    _request?.cancel();
    super.dispose();
  }
}
