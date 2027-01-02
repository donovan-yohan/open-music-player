import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import 'catalog_browser.dart' show CatalogBrowser;
import 'discover_adds.dart';
import 'discover_copy.dart';
import 'discover_navigation.dart';
import 'discover_page.dart';
import 'discover_rows.dart';
import 'discover_widgets.dart';
import 'music_list.dart';
import 'screens/artist_detail_screen.dart';

/// An artist's releases, then songs. Their own search replaces both while it
/// has words in it.
class ArtistScreen extends StatefulWidget {
  const ArtistScreen(
      {super.key,
      required this.client,
      required this.mbid,
      this.header = const ArtistHeader()});
  final ApiClient client;
  final String mbid;
  final ArtistHeader header;
  @override
  State<ArtistScreen> createState() => _ArtistScreenState();
}

class _ArtistScreenState extends State<ArtistScreen> {
  late final CatalogApi _api = CatalogApi(widget.client);
  late final _releases = _list(CatalogKind.album);
  late final _songs = _list(CatalogKind.song);
  MusicList? _foundSongs, _foundReleases;
  final _field = TextEditingController();
  final _scroll = ScrollController();
  Timer? _typing;
  bool _older = false;

  MusicList _list(CatalogKind kind, {String query = ''}) =>
      MusicList(_api, kind: kind, artistMbid: widget.mbid, query: query,
          onRouteMissing: () {
        if (mounted) setState(() => _older = true);
      });

  @override
  void initState() {
    super.initState();
    // Release types are only known to MusicBrainz. They fill in where the
    // rows already are.
    unawaited(_releases.load().then((_) {
      if (mounted && _releases.canLookForNewer && !_releases.failed) {
        unawaited(_releases.lookForNewer(asked: false, limit: 50));
      }
    }));
    unawaited(_songs.load());
  }

  @override
  void dispose() {
    _typing?.cancel();
    _releases.dispose();
    _songs.dispose();
    _foundSongs?.dispose();
    _foundReleases?.dispose();
    _field.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String get _words => _field.text.trim();

  void _search(String value) {
    _typing?.cancel();
    DiscoverAdds.of(_api).attend();
    void drop() {
      _foundSongs?.dispose();
      _foundReleases?.dispose();
      _foundSongs = _foundReleases = null;
    }

    final words = value.trim();
    if (words == _foundSongs?.query) return;
    setState(drop);
    if (words.isEmpty || words.runes.length > 160) return;
    _typing = Timer(CatalogBrowser.typingPause(words), () {
      if (!mounted || words != _words) return;
      setState(() {
        drop();
        _foundSongs = _list(CatalogKind.song, query: words)..load();
        _foundReleases = _list(CatalogKind.album, query: words)..load();
      });
    });
  }

  void _clear() {
    _field.clear();
    _search('');
  }

  @override
  Widget build(BuildContext context) {
    if (_older) {
      return ArtistDetailScreen(
          artistMbid: widget.mbid, apiClient: widget.client);
    }
    return ListenableBuilder(
        listenable: Listenable.merge([_field, _releases, _songs]),
        builder: (context, _) {
          final name = widget.header.name ?? _nameFromRows();
          final searching = _words.isNotEmpty;
          return DiscoverPage(
              api: _api,
              bar: discoverBar(context,
                  title: name ?? DiscoverCopy.artist,
                  detail: widget.header.about,
                  onBack: () => leaveDiscoverPage(context)),
              // Back leaves the artist's search before it leaves the artist.
              onBack: searching ? _clear : null,
              child: Column(children: [
                DiscoverField(
                    fieldKey: const ValueKey('artist_search'),
                    controller: _field,
                    hint: DiscoverCopy.searchArtist,
                    label: name == null
                        ? DiscoverCopy.searchArtist
                        : DiscoverCopy.searchArtistSpoken(name),
                    onChanged: _search,
                    onClear: _clear),
                Expanded(
                    child: IndexedStack(
                        index: searching ? 1 : 0,
                        sizing: StackFit.expand,
                        children: [
                      _overview(context),
                      searching ? _found(context) : const SizedBox.shrink()
                    ])),
              ]));
        });
  }

  String? _nameFromRows() {
    for (final row in [..._songs.rows, ..._releases.rows]) {
      if (row.entry.artistMbids.length == 1) return row.entry.artist;
    }
    return null;
  }

  Widget _overview(BuildContext context) {
    final wide = discoverWide(context);
    final releases = _section(_releases, DiscoverCopy.releases,
        all: DiscoverCopy.allReleases,
        failed: DiscoverCopy.releasesFailed,
        retry: DiscoverCopy.retryReleases);
    final songs = _section(_songs, DiscoverCopy.songs,
        all: DiscoverCopy.allSongs,
        failed: DiscoverCopy.songsFailed,
        retry: DiscoverCopy.retrySongs);
    final line = DiscoverColors.of(context).line;
    return SingleChildScrollView(
        controller: _scroll,
        padding: const EdgeInsets.only(bottom: 56),
        child: wide
            ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(child: releases),
                Expanded(
                    child: DecoratedBox(
                        position: DecorationPosition.foreground,
                        decoration: BoxDecoration(
                            border: Border(left: BorderSide(color: line))),
                        child: songs)),
              ])
            : Column(children: [releases, songs]));
  }

  Widget _section(MusicList list, String heading,
      {required String all, required String failed, required String retry}) {
    final shown = discoverWide(context) ? 10 : 5;
    final rows = list.rows;
    // Nothing to show is not worth a heading.
    if (list.empty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      DiscoverHeading(heading),
      if (list.failed)
        DiscoverFailureNotice(
            problem: list.failure,
            message: failed,
            retryLabel: retry,
            retry: list.retry)
      else if (list.first == null)
        DiscoverSkeleton(label: DiscoverCopy.searchingMusic, rows: shown)
      else ...[
        for (final row in rows.take(shown))
          MusicRow(row, key: ValueKey(row.identity), ofArtist: true),
        if (rows.length > shown || list.hasMore) _viewAll(list, all),
      ]
    ]);
  }

  Widget _viewAll(MusicList list, String title) => DiscoverActionRow(
      icon: Icons.format_list_bulleted,
      title: title,
      onTap: () => unawaited(openArtistList(
          context, widget.client, widget.mbid, list.kind!,
          query: list.query,
          header: ArtistHeader(
              name: widget.header.name ?? _nameFromRows(),
              about: widget.header.about))));

  Widget _found(BuildContext context) {
    final songs = _foundSongs, releases = _foundReleases;
    if (songs == null || releases == null) {
      return const SingleChildScrollView(
          child:
              DiscoverSkeleton(label: DiscoverCopy.searchingMusic, rows: 10));
    }
    return ListenableBuilder(
        listenable: Listenable.merge([songs, releases]),
        builder: (context, _) {
          if (songs.first == null && songs.failure == null) {
            return const SingleChildScrollView(
                child: DiscoverSkeleton(
                    label: DiscoverCopy.searchingMusic, rows: 10));
          }
          if (songs.empty && releases.empty) {
            return const Align(
                alignment: Alignment.topCenter,
                child: DiscoverNotice(DiscoverCopy.noMatches));
          }
          Widget group(MusicList list, String heading, String failed,
                  String retry) =>
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (!list.empty) DiscoverHeading(heading),
                if (list.failed)
                  DiscoverFailureNotice(
                      problem: list.failure,
                      message: failed,
                      retryLabel: retry,
                      retry: list.retry),
                for (final row in list.rows)
                  MusicRow(row, key: ValueKey(row.identity), ofArtist: true),
                if (list.hasMore)
                  _viewAll(
                      list,
                      list.kind == CatalogKind.song
                          ? DiscoverCopy.allSongs
                          : DiscoverCopy.allReleases),
              ]);
          return SingleChildScrollView(
              padding: const EdgeInsets.only(bottom: 56),
              child: Column(children: [
                group(songs, DiscoverCopy.songs, DiscoverCopy.songsFailed,
                    DiscoverCopy.retrySongs),
                group(releases, DiscoverCopy.releases,
                    DiscoverCopy.releasesFailed, DiscoverCopy.retryReleases),
              ]));
        });
  }
}

enum _Types { all, albums, singles, other }

/// Every release or song, in the order the artist page began.
class ArtistListScreen extends StatefulWidget {
  const ArtistListScreen(
      {super.key,
      required this.client,
      required this.mbid,
      required this.kind,
      this.query = '',
      this.header = const ArtistHeader()});
  final ApiClient client;
  final String mbid;
  final CatalogKind kind;
  final String query;
  final ArtistHeader header;
  @override
  State<ArtistListScreen> createState() => _ArtistListScreenState();
}

class _ArtistListScreenState extends State<ArtistListScreen> {
  late final CatalogApi _api = CatalogApi(widget.client);
  late final _list = MusicList(_api,
      kind: widget.kind,
      artistMbid: widget.mbid,
      query: widget.query,
      pageSize: 50);
  _Types _types = _Types.all;
  bool get _releases => widget.kind == CatalogKind.album;

  @override
  void initState() {
    super.initState();
    unawaited(_list.load().then((_) {
      if (mounted && _releases && _list.canLookForNewer && !_list.failed) {
        unawaited(_list.lookForNewer(asked: false, limit: 50));
      }
    }));
  }

  @override
  void dispose() {
    _list.dispose();
    super.dispose();
  }

  static _Types? _of(MusicEntry row) => switch (row.releaseType) {
        null => null,
        'Album' => _Types.albums,
        'Single' || 'EP' => _Types.singles,
        _ => _Types.other,
      };

  @override
  Widget build(BuildContext context) {
    final name = widget.header.name;
    final title = _releases ? DiscoverCopy.releases : DiscoverCopy.songs;
    return DiscoverPage(
        api: _api,
        bar: discoverBar(context,
            title: title,
            detail: name,
            spoken: name == null
                ? title
                : _releases
                    ? DiscoverCopy.releasesBy(name)
                    : DiscoverCopy.songsBy(name),
            onBack: () => leaveDiscoverPage(context)),
        child: ListenableBuilder(
            listenable: _list,
            builder: (context, _) {
              final known = _list.rows.map(_of).whereType<_Types>().toSet();
              return Column(children: [
                if (_releases && known.isNotEmpty)
                  DiscoverTabs<_Types>(
                      selected: _types,
                      onSelected: (types) => setState(() => _types = types),
                      tabs: [
                        const DiscoverTab(_Types.all, DiscoverCopy.all),
                        if (known.contains(_Types.albums))
                          const DiscoverTab(_Types.albums, DiscoverCopy.albums),
                        if (known.contains(_Types.singles))
                          const DiscoverTab(
                              _Types.singles, DiscoverCopy.singlesAndEps),
                        if (known.contains(_Types.other))
                          const DiscoverTab(_Types.other, DiscoverCopy.other),
                      ]),
                Expanded(
                    child: MusicResults(
                        key: ValueKey(_types),
                        list: _list,
                        ofArtist: true,
                        emptyText: _releases
                            ? DiscoverCopy.noAlbums
                            : DiscoverCopy.noSongs,
                        failedText: _releases
                            ? DiscoverCopy.releasesFailed
                            : DiscoverCopy.songsFailed,
                        failedRetry: _releases
                            ? DiscoverCopy.retryReleases
                            : DiscoverCopy.retrySongs,
                        where: _types == _Types.all
                            ? null
                            : (row) => _of(row) == _types)),
              ]);
            }));
  }
}
