import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/catalog_api.dart';
import 'discover_copy.dart';
import 'discover_navigation.dart';
import 'discover_song.dart';
import 'discover_widgets.dart';
import 'music_list.dart';
import 'song_controls.dart';

/// A song, release or artist, told apart by its cover column, its words and
/// its right side.
class MusicRow extends StatelessWidget {
  const MusicRow(this.row, {super.key, this.ofArtist = false});
  final MusicEntry row;

  /// On an artist's own page the name on every row would say nothing.
  final bool ofArtist;

  @override
  Widget build(BuildContext context) => switch (row.kind) {
        CatalogKind.song => SongRow(DiscoverSong.row(row), ofArtist: ofArtist),
        CatalogKind.album => _release(context),
        CatalogKind.artist => _artist(context),
      };

  static const _opens = [
    SizedBox.square(
        dimension: 48,
        child: ExcludeSemantics(child: Icon(Icons.chevron_right)))
  ];

  Widget _release(BuildContext context) {
    final entry = row.entry;
    final year = DiscoverCopy.year(entry.releaseDate);
    final kind =
        ofArtist ? row.releaseType : DiscoverCopy.releaseKind(row.releaseType);
    final facts = DiscoverCopy.dots([kind, year]);
    return DiscoverRow(
        cover: DiscoverCover(DiscoverCover.forRelease(row.coverGroup)),
        title: entry.title,
        label: DiscoverCopy.spoken(
            [entry.title, if (!ofArtist) entry.artist, kind, year]),
        lines: [if (!ofArtist) entry.artist ?? '', facts],
        wideLines: [
          DiscoverCopy.dots([if (!ofArtist) entry.artist, facts])
        ],
        note: entry.version,
        actions: _opens,
        onTap: () => unawaited(openRelease(context, entry.catalog.client,
            ReleaseByGroup(ReleaseGroupId(entry.mbid)),
            header: ReleaseHeader(
                title: entry.title,
                artist: entry.artist,
                artistMbid: entry.artistMbids.firstOrNull,
                type: row.releaseType,
                date: entry.releaseDate))));
  }

  Widget _artist(BuildContext context) {
    final entry = row.entry;
    return DiscoverRow(
        cover: const DiscoverCover([], icon: Icons.person_outline),
        title: entry.title,
        label: DiscoverCopy.spoken(
            [entry.title, DiscoverCopy.artist, entry.version]),
        lines: [DiscoverCopy.artist, entry.version ?? ''],
        wideLines: [
          DiscoverCopy.dots([DiscoverCopy.artist, entry.version])
        ],
        actions: _opens,
        onTap: () => unawaited(openArtist(
            context, entry.catalog.client, entry.mbid,
            header: ArtistHeader(name: entry.title, about: entry.version))));
  }
}

/// One recording, wherever it is listed: its cover, its words, then Add and
/// More.
class SongRow extends StatelessWidget {
  const SongRow(this.song, {super.key, this.ofArtist = false});
  final DiscoverSong song;
  final bool ofArtist;

  @override
  Widget build(BuildContext context) => SongControls(
      song: song,
      builder: (context, control) {
        final length = song.durationMs == null
            ? null
            : DiscoverCopy.length(song.durationMs!);
        return DiscoverRow(
            cover: DiscoverCover(song.covers),
            title: song.title,
            label: DiscoverCopy.spoken([
              song.title,
              song.artist,
              song.album,
              DiscoverCopy.spokenLength(song.durationMs),
              song.version,
              control.spokenStatus
            ]),
            lines: [
              DiscoverCopy.dots([if (!ofArtist) song.artist, song.album])
            ],
            wideLines: [(ofArtist ? song.album : song.artist) ?? ''],
            column: ofArtist ? null : song.album ?? '',
            length: length ?? (discoverWide(context) ? '' : null),
            note: song.version,
            status: control.status,
            trackId: control.trackId?.toString() ??
                (song.catalogCopy ? song.entry!.mediaId : null),
            focusNode: control.focusNode,
            actions: control.actions,
            onTap: control.onTap);
      });
}

/// The failure a reader can act on: their own connection, or the search.
class DiscoverFailureNotice extends StatelessWidget {
  const DiscoverFailureNotice(
      {super.key,
      required this.problem,
      required this.message,
      required this.retryLabel,
      required this.retry});
  final DiscoverProblem? problem;
  final String message, retryLabel;
  final VoidCallback retry;
  @override
  Widget build(BuildContext context) {
    final lost = problem == DiscoverProblem.unreachable;
    return DiscoverNotice(lost ? DiscoverCopy.unreachable : message,
        retry: retry,
        retryLabel: lost ? DiscoverCopy.retryConnection : retryLabel);
  }
}

/// A scrolling list of one [MusicList], with what belongs at either end.
class MusicResults extends StatefulWidget {
  const MusicResults(
      {super.key,
      required this.list,
      this.words,
      this.ofArtist = false,
      this.emptyText = DiscoverCopy.noMatches,
      this.failedText = DiscoverCopy.musicFailed,
      this.failedRetry = DiscoverCopy.retryMusic,
      this.where,
      this.onSearchUploads,
      this.onSearchPodcasts});
  final MusicList list;
  final String? words;
  final bool ofArtist;
  final String emptyText, failedText, failedRetry;
  final bool Function(MusicEntry row)? where;
  final VoidCallback? onSearchUploads, onSearchPodcasts;
  @override
  State<MusicResults> createState() => _MusicResultsState();
}

class _MusicResultsState extends State<MusicResults> {
  late final _scroll =
      ScrollController(initialScrollOffset: widget.list.scroll);
  MusicList get _list => widget.list;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_approach);
    _list.addListener(_changed);
    _fill();
  }

  void _changed() {
    if (!mounted) return;
    setState(() {});
    _fill();
  }

  // A short first page may not reach the bottom of the window.
  void _fill() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scroll.hasClients) _approach();
      });

  void _approach() {
    _list.scroll = _scroll.offset;
    if (_scroll.position.extentAfter < 800) unawaited(_list.loadMore());
  }

  @override
  void dispose() {
    _list.removeListener(_changed);
    _scroll.dispose();
    super.dispose();
  }

  Widget _uploads() => DiscoverActionRow(
      icon: Icons.search,
      title: DiscoverCopy.searchUploadsFor(widget.words!),
      label: DiscoverCopy.searchUploadsForSpoken(widget.words!),
      onTap: widget.onSearchUploads);

  List<Widget> _end() {
    final list = _list;
    final asOf =
        list.first?.source == MusicSource.localIndex ? list.first!.asOf : null;
    return [
      if (list.newer == NewerMusic.looking)
        const DiscoverSkeleton(
            key: ValueKey('discover_looking'),
            label: DiscoverCopy.lookingNewer,
            rows: 2)
      else if (list.loading)
        const DiscoverSkeleton(label: DiscoverCopy.searchingMusic, rows: 2)
      else if (list.moreFailure != null)
        DiscoverFailureNotice(
            problem: list.moreFailure,
            message: DiscoverCopy.moreFailed,
            retryLabel: DiscoverCopy.retryMore,
            retry: list.retry)
      else if (!list.hasMore && list.newer == NewerMusic.failed)
        DiscoverNotice(DiscoverCopy.newerFailed,
            retryLabel: DiscoverCopy.retryNewer, retry: list.lookForNewer)
      else if (!list.hasMore && list.newer == NewerMusic.nothing)
        const DiscoverNotice(DiscoverCopy.nothingNewer)
      else if (!list.hasMore &&
          list.newer == NewerMusic.idle &&
          list.canLookForNewer &&
          !list.weak)
        DiscoverActionRow(
            icon: Icons.refresh,
            title: DiscoverCopy.lookNewer,
            label: DiscoverCopy.lookNewerSpoken(asOf),
            detail: asOf == null ? null : DiscoverCopy.listFrom(asOf),
            onTap: list.lookForNewer),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final list = _list;
    final words = widget.words;
    if (list.first == null && list.failure == null) {
      return const SingleChildScrollView(
          physics: NeverScrollableScrollPhysics(),
          child:
              DiscoverSkeleton(label: DiscoverCopy.searchingMusic, rows: 12));
    }
    if (list.failed || list.empty) {
      return ListView(padding: EdgeInsets.zero, children: [
        if (list.failed)
          DiscoverFailureNotice(
              problem: list.failure,
              message: widget.failedText,
              retryLabel: widget.failedRetry,
              retry: list.retry)
        else
          DiscoverNotice(widget.emptyText),
        if (widget.onSearchUploads != null) _uploads(),
        if (!list.failed && widget.onSearchPodcasts != null)
          DiscoverActionRow(
              icon: Icons.podcasts,
              title: DiscoverCopy.searchPodcastsFor(words!),
              label: DiscoverCopy.searchPodcastsForSpoken(words),
              onTap: widget.onSearchPodcasts),
      ]);
    }
    final where = widget.where;
    final rows = where == null ? list.rows : list.rows.where(where).toList();
    final lead = list.weak && widget.onSearchUploads != null;
    return CustomScrollView(
        controller: _scroll,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          if (lead) SliverToBoxAdapter(child: _uploads()),
          SliverList.builder(
              itemCount: rows.length,
              itemBuilder: (_, i) => MusicRow(rows[i],
                  key: ValueKey(rows[i].identity), ofArtist: widget.ofArtist)),
          SliverToBoxAdapter(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: _end())),
          SliverToBoxAdapter(
              child: ValueListenableBuilder(
                  valueListenable: list.arrivals,
                  builder: (_, count, __) => Semantics(
                      liveRegion: true,
                      label: count == 0 ? '' : DiscoverCopy.moreResults(count),
                      // Room for the strip that reports an Add.
                      child: const SizedBox(height: 56)))),
        ]);
  }
}
