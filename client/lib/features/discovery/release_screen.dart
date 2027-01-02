import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import '../../core/audio/playback_context.dart';
import '../../core/audio/playback_state.dart';
import '../../shared/widgets/now_playing_row.dart';
import '../../shared/widgets/playback_resume_feedback.dart';
import 'discover_adds.dart';
import 'discover_copy.dart';
import 'discover_navigation.dart';
import 'discover_page.dart';
import 'discover_rows.dart';
import 'discover_song.dart';
import 'discover_widgets.dart';
import 'screens/album_detail_screen.dart';
import 'song_controls.dart';

/// One edition of a release in its printed order. Without a complete tracklist
/// the page keeps its cover and names and says so.
class ReleaseScreen extends StatefulWidget {
  const ReleaseScreen(
      {super.key,
      required this.client,
      required this.release,
      this.header = const ReleaseHeader()});
  final ApiClient client;
  final ReleaseRef release;
  final ReleaseHeader header;
  @override
  State<ReleaseScreen> createState() => _ReleaseScreenState();
}

class _Superseded implements Exception {
  const _Superseded();
}

class _ReleaseScreenState extends State<ReleaseScreen> {
  late final CatalogApi _api = CatalogApi(widget.client);
  ReleaseGroupId? _group;
  EditionId? _wanted, _older;
  ReleasePage? _page;
  DiscoverProblem? _problem;
  CancelToken? _request;
  final _editions = MenuController();

  @override
  void initState() {
    super.initState();
    _adds.addListener(_measure);
    _enter();
  }

  void _enter() {
    _group = _wanted = _older = _page = null;
    switch (widget.release) {
      case ReleaseByGroup(:final id):
        _group = id;
      case ReleaseByEdition(:final id):
        _wanted = id;
    }
    unawaited(_load());
  }

  /// The router keeps one page for whichever release its address names.
  @override
  void didUpdateWidget(ReleaseScreen old) {
    super.didUpdateWidget(old);
    final same = switch ((old.release, widget.release)) {
      (ReleaseByGroup(id: final was), ReleaseByGroup(:final id)) =>
        id == was || id == _group,
      (ReleaseByEdition(id: final was), ReleaseByEdition(:final id)) =>
        id == was,
      _ => false,
    };
    if (!same) _enter();
  }

  GoRouter? _router;

  /// A merged release is the one it became, in its address too. That waits
  /// for as long as another page is on top.
  void _rename() {
    _router?.routerDelegate.removeListener(_renameSoon);
    _router = null;
    final group = _page?.group;
    if (!mounted || group == null) return;
    if (widget.release case ReleaseByGroup(:final id) when id != group) {
      if (renameRelease(context, id, group, widget.header)) return;
      _router = GoRouter.of(context)..routerDelegate.addListener(_renameSoon);
    }
  }

  void _renameSoon() =>
      WidgetsBinding.instance.addPostFrameCallback((_) => _rename());

  DiscoverAdds get _adds => DiscoverAdds.of(_api);

  /// Saved songs are as long as their own files.
  void _measure({bool again = false}) {
    final page = _page;
    if (page == null) return;
    unawaited(_adds.measure(
        page.tracks
            .map((track) => _song(page, track))
            .nonNulls
            .map(_adds.trackOf)
            .nonNulls,
        album: page.title,
        again: again));
  }

  int? _lengthOf(ReleasePage page, ReleaseTrack track) {
    final song = _song(page, track);
    return song == null
        ? track.durationMs
        : _adds.lengthOf(_adds.trackOf(song), track.durationMs);
  }

  @override
  void dispose() {
    _router?.routerDelegate.removeListener(_renameSoon);
    _adds.removeListener(_measure);
    _request?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _problem = null);
    try {
      final ReleaseGroupId group = _group ??
          await _ask<ReleaseGroupId>((request) => _api.releaseOf(_wanted!,
              current: request.current, cancel: request.cancel));
      _group = group;
      final page = await _ask((request) => _api.release(group,
          edition: _wanted, current: request.current, cancel: request.cancel));
      _group = page.group;
      setState(() => _page = page);
      _measure(again: true);
      _rename();
    } on _Superseded {
      return;
    } catch (error) {
      var problem = DiscoverException.of(error);
      if (problem == DiscoverProblem.routeMissing) {
        try {
          // Only a server without this page opens its older one, and that
          // needs an edition.
          final edition = _wanted ??
              await _ask((request) => _api.firstEdition(_group!,
                  current: request.current, cancel: request.cancel));
          setState(() => _older = edition);
          return;
        } on _Superseded {
          return;
        } catch (error) {
          problem = DiscoverException.of(error);
        }
      }
      setState(() => _problem = problem);
    }
  }

  /// Every question has its own token, because a refused one is spent. Only the
  /// newest may change the page.
  Future<T> _ask<T>(
      Future<T> Function(({bool Function() current, CancelToken cancel}))
          send) async {
    _request?.cancel();
    final cancel = _request = CancelToken();
    bool current() => mounted && _api.isCurrent && identical(cancel, _request);
    try {
      final answer = await send((current: current, cancel: cancel));
      if (!current()) throw const _Superseded();
      return answer;
    } catch (_) {
      if (!current()) throw const _Superseded();
      rethrow;
    }
  }

  void _chooseEdition(EditionId id) {
    if (id == (_wanted ?? _page?.edition.id)) return;
    _wanted = id;
    unawaited(_load());
  }

  /// The page on screen answers for the edition that is selected.
  bool get _shown =>
      _page != null && (_wanted == null || _page!.edition.id == _wanted);

  DiscoverSong? _song(ReleasePage page, ReleaseTrack track) {
    if (track.recordingMbid == null || !track.audio) return null;
    final artist = track.artist ?? page.artist;
    return DiscoverSong(
        api: _api,
        mbid: track.recordingMbid!,
        title: track.title,
        artist: artist,
        artistMbid: page.credits
            .where((credit) => credit.name == artist)
            .map((credit) => credit.mbid)
            .followedBy([
          if (artist == page.artist && page.credits.isNotEmpty)
            page.credits.first.mbid
        ]).firstOrNull,
        album: page.title,
        release: page.group,
        edition: page.edition.id,
        disc: track.disc,
        track: track.position,
        manyDiscs: page.edition.discCount > 1,
        durationMs: track.durationMs,
        covers: _covers(page, 250),
        trackId: track.trackId);
  }

  List<String> _covers(ReleasePage? page, int size) => DiscoverCover.forRelease(
      page?.group ?? _group,
      edition: page?.edition.coverUrl
              ?.replaceFirst(RegExp(r'/front-(250|500)$'), '/front-$size') ??
          (_wanted == null
              ? null
              : 'https://coverartarchive.org/release/${_wanted!.value}/front-$size'),
      size: size);

  Future<void> _play(ReleasePage page, List<DiscoverSong> saved) async {
    final playback = context.read<PlaybackState?>();
    if (playback == null || !_api.isCurrent) return;
    await withPlaybackResumeFeedback(
        context,
        playback,
        () => playback.playQueue([
              for (final song in saved)
                song.payload(_adds.trackOf(song)!,
                    lengthMs:
                        _adds.lengthOf(_adds.trackOf(song), song.durationMs))
            ],
                context: PlaybackContext(
                    kind: PlaybackContextKind.album,
                    label: page.title,
                    id: page.edition.id.value)));
  }

  @override
  Widget build(BuildContext context) {
    if (_older case final edition?) {
      return AlbumDetailScreen(edition: edition, apiClient: widget.client);
    }
    final adds = _adds;
    return ListenableBuilder(
        listenable: adds, builder: (context, _) => _content(context, adds));
  }

  Widget _content(BuildContext context, DiscoverAdds adds) {
    final page = _page;
    final songs = [
      if (_shown)
        for (final track in page!.tracks) _song(page, track)
    ].whereType<DiscoverSong>().toList();
    final saved = songs.where((song) => adds.trackOf(song) != null).toList();
    return DiscoverPage(
        api: _api,
        bar: discoverBar(context,
            onBack: () => leaveDiscoverPage(context),
            actions: [
              if (saved.isNotEmpty)
                _PlayButton(
                    album: page!.title,
                    count: saved.length == songs.length ? null : saved.length,
                    onPressed: () => unawaited(_play(page, saved)))
            ]),
        child: ListView(padding: const EdgeInsets.only(bottom: 56), children: [
          _intro(context, page),
          if (page != null && page.editions.length > 1)
            _editionRow(context, page),
          if (_problem != null)
            DiscoverFailureNotice(
                problem: _problem,
                message: DiscoverCopy.tracksFailed,
                retryLabel: DiscoverCopy.retryTracks,
                retry: _load)
          else if (!_shown)
            const DiscoverSkeleton(
                label: DiscoverCopy.loadingTracks, rows: 8, extent: 56)
          else if (page!.tracks.isEmpty)
            const DiscoverNotice(DiscoverCopy.noTracks)
          else
            ..._tracks(page),
        ]));
  }

  Iterable<Widget> _tracks(ReleasePage page) sync* {
    final discs = page.tracks.map((track) => track.disc).toSet().length > 1;
    int? disc;
    for (final (i, track) in page.tracks.indexed) {
      if (discs && track.disc != disc) {
        yield DiscoverHeading(DiscoverCopy.disc(track.disc));
      }
      disc = track.disc;
      yield _TrackRow(
          key: ValueKey((page.edition.id, i)),
          track: track,
          song: _song(page, track),
          artist: track.artist == page.artist ? null : track.artist);
    }
  }

  Widget _intro(BuildContext context, ReleasePage? page) {
    final colors = DiscoverColors.of(context);
    final text = DiscoverText.of(context);
    final wide = discoverWide(context);
    final extent = wide ? 224.0 : 144.0;
    final header = widget.header;
    final title = page?.title ?? header.title;
    final type = page?.type ?? header.type;
    final date = page?.date ?? header.date;
    final artists = page != null && page.credits.isNotEmpty
        ? page.credits.length == 1
            ? [(mbid: page.credits.first.mbid, name: page.artist)]
            : page.credits
        : [
            if (header.artist != null && header.artistMbid != null)
              (mbid: header.artistMbid!, name: header.artist!)
          ];
    final name = page?.artist ?? header.artist;
    String? count;
    if (_shown) {
      final lengths = page!.tracks
          .where((track) => track.counted)
          .map((track) => _lengthOf(page, track))
          .toList();
      // The server counts songs. Rows can also be data or hidden tracks.
      final songs = page.edition.trackCount ?? 0;
      count = songs == 0
          ? null
          : DiscoverCopy.dots([
              DiscoverCopy.songCount(songs),
              // A sum with a length missing would be wrong, not rough.
              if (lengths.isNotEmpty && !lengths.contains(null))
                DiscoverCopy.length(
                    lengths.fold(0, (total, length) => total + length!))
            ]);
    }
    return Container(
        constraints: BoxConstraints(minHeight: extent),
        decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.line))),
        child: Row(children: [
          SizedBox.square(
              dimension: extent, child: DiscoverCover(_covers(page, 500))),
          Expanded(
              child: Padding(
                  padding: EdgeInsets.symmetric(
                      horizontal: wide ? 24 : 12, vertical: 8),
                  child: title == null
                      ? const SizedBox.shrink()
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                              Semantics(
                                  header: true,
                                  child: Text(title,
                                      style: text.sheetTitle.copyWith(
                                          fontSize: wide ? 32 : 20,
                                          height: wide ? 1.12 : 1.25,
                                          letterSpacing: wide ? -1 : 0))),
                              if (artists.isNotEmpty)
                                Wrap(children: [
                                  for (final artist in artists)
                                    _ArtistLink(
                                        name: artist.name,
                                        onTap: () => unawaited(openArtist(
                                            context, widget.client, artist.mbid,
                                            header: ArtistHeader(
                                                name: artist.name))))
                                ])
                              else if (name != null && name.isNotEmpty)
                                Padding(
                                    padding:
                                        const EdgeInsets.symmetric(vertical: 8),
                                    child: Text(name, style: text.title)),
                              if (type != null || date != null)
                                Text(
                                    DiscoverCopy.dots([
                                      type == null
                                          ? null
                                          : DiscoverCopy.releaseKind(type),
                                      if (date != null) DiscoverCopy.date(date)
                                    ]),
                                    style: text.fact),
                              if (count != null) Text(count, style: text.fact),
                            ]))),
        ]));
  }

  Widget _editionRow(BuildContext context, ReleasePage page) {
    final selected = _wanted ?? page.edition.id;
    final shown = page.editions.where((e) => e.id == selected).firstOrNull ??
        page.edition;
    final facts = <String, int>{};
    for (final edition in page.editions) {
      facts.update(DiscoverCopy.editionSpoken(edition), (n) => n + 1,
          ifAbsent: () => 1);
    }
    ({String title, String detail}) words(ReleaseEdition edition) {
      final name = DiscoverCopy.editionName(edition);
      final code = DiscoverCopy.shortCode(edition.id);
      final detail = DiscoverCopy.dots([
        DiscoverCopy.editionFacts(edition),
        if (name.isNotEmpty && facts[DiscoverCopy.editionSpoken(edition)]! > 1)
          code
      ]);
      return (title: name.isEmpty ? code : name, detail: detail);
    }

    final accent = DiscoverColors.of(context).accent;
    final summary = DiscoverCopy.editionSummary(shown);
    final wide = discoverWide(context);
    final row = _EditionRow(
        summary: summary.isEmpty ? DiscoverCopy.shortCode(shown.id) : summary,
        onTap: () {
          if (wide) {
            _editions.isOpen ? _editions.close() : _editions.open();
            return;
          }
          unawaited(showDiscoverSheet<void>(
              context,
              (context) => Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        DiscoverSheetTitle(DiscoverCopy.edition,
                            onClose: () => Navigator.of(context).pop()),
                        for (final edition in page.editions)
                          DiscoverSheetRow(
                              icon: edition.id == selected ? Icons.check : null,
                              iconColor: accent,
                              selected: edition.id == selected,
                              label: words(edition).title,
                              detail: words(edition).detail,
                              spoken: DiscoverCopy.editionSpoken(edition),
                              onTap: () {
                                Navigator.of(context).pop();
                                _chooseEdition(edition.id);
                              }),
                        if (page.truncated)
                          const DiscoverNotice(DiscoverCopy.someEditions),
                      ])));
        });
    if (!wide) return row;
    return LayoutBuilder(
        builder: (context, size) => MenuAnchor(
            controller: _editions,
            alignmentOffset: Offset(size.maxWidth - 360, 0),
            style: discoverMenuStyle(context).copyWith(
                maximumSize: const WidgetStatePropertyAll(Size(360, 480))),
            menuChildren: [
              for (final (i, edition) in page.editions.indexed)
                DiscoverMenuItem(
                    icon: edition.id == selected ? Icons.check : null,
                    iconColor: accent,
                    selected: edition.id == selected,
                    label: words(edition).title,
                    detail: words(edition).detail,
                    spoken: DiscoverCopy.editionSpoken(edition),
                    last: i == page.editions.length - 1 && !page.truncated,
                    onPressed: () => _chooseEdition(edition.id)),
              if (page.truncated)
                const SizedBox(
                    width: 360,
                    child: DiscoverNotice(DiscoverCopy.someEditions)),
            ],
            child: row));
  }
}

class DiscoverSheetTitle extends StatelessWidget {
  const DiscoverSheetTitle(this.title, {super.key, required this.onClose});
  final String title;
  final VoidCallback onClose;
  @override
  Widget build(BuildContext context) => DecoratedBox(
      decoration: BoxDecoration(
          border: Border(
              bottom: BorderSide(color: DiscoverColors.of(context).line))),
      child: Row(children: [
        Expanded(
            child: Semantics(
                header: true,
                child: Padding(
                    padding: EdgeInsets.symmetric(
                        horizontal: discoverWide(context) ? 8 : 20,
                        vertical: 8),
                    child: Text(title,
                        style: DiscoverText.of(context).sheetTitle)))),
        SizedBox(
            height: 56,
            child: Center(
                child: DiscoverIconButton(
                    icon: Icons.close,
                    tooltip: DiscoverCopy.close,
                    onPressed: onClose))),
      ]));
}

class _ArtistLink extends StatelessWidget {
  const _ArtistLink({required this.name, required this.onTap});
  final String name;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final accent = DiscoverColors.of(context).accent;
    return Semantics(
        link: true,
        label: DiscoverCopy.openArtistSpoken(name),
        excludeSemantics: true,
        onTap: onTap,
        child: DiscoverTap(
            onTap: onTap,
            child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Flexible(
                      child: Text(name,
                          style: DiscoverText.of(context)
                              .title
                              .copyWith(color: accent))),
                  Icon(Icons.chevron_right, size: 20, color: accent),
                ]))));
  }
}

class _PlayButton extends StatelessWidget {
  const _PlayButton(
      {required this.album, required this.count, required this.onPressed});
  final String album;

  /// Null when the whole album is saved.
  final int? count;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final n = count;
    return FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.only(left: 12, right: 18),
            backgroundColor: colors.accent,
            foregroundColor: colors.onAccent,
            shape: const RoundedRectangleBorder()),
        child: Semantics(
            label: n == null
                ? DiscoverCopy.playSpoken(album)
                : DiscoverCopy.playSongsSpoken(n, album),
            excludeSemantics: true,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.play_arrow, size: 24),
              const SizedBox(width: 6),
              Text(n == null ? DiscoverCopy.play : DiscoverCopy.playSongs(n),
                  style: DiscoverText.of(context)
                      .title
                      .copyWith(color: colors.onAccent)),
            ])));
  }
}

class _EditionRow extends StatelessWidget {
  const _EditionRow({required this.summary, required this.onTap});
  final String summary;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final text = DiscoverText.of(context);
    return Semantics(
        button: true,
        label: '${DiscoverCopy.edition}: $summary',
        excludeSemantics: true,
        onTap: onTap,
        child: DiscoverTap(
            onTap: onTap,
            child: Container(
                constraints: const BoxConstraints(minHeight: 56),
                decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: colors.line))),
                child: Row(children: [
                  ConstrainedBox(
                      constraints: BoxConstraints(
                          minWidth: discoverWide(context) ? 56 : 72),
                      child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Text(DiscoverCopy.edition,
                              textAlign: TextAlign.center, style: text.fact))),
                  const SizedBox(width: 8),
                  Expanded(
                      child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Text(summary,
                              style: text.title
                                  .copyWith(fontWeight: FontWeight.w400)))),
                  const SizedBox(
                      width: 48, child: Icon(Icons.keyboard_arrow_down)),
                ]))));
  }
}

class _TrackRow extends StatelessWidget {
  const _TrackRow(
      {super.key, required this.track, required this.song, this.artist});
  final ReleaseTrack track;
  final DiscoverSong? song;

  /// Only when it is not the release's own artist.
  final String? artist;

  @override
  Widget build(BuildContext context) => song == null
      ? _row(context, null)
      : SongControls(
          song: song!,
          onAlbumPage: true,
          builder: (context, control) => _row(context, control));

  Widget _row(BuildContext context, SongControl? control) {
    final colors = DiscoverColors.of(context);
    final text = DiscoverText.of(context);
    final wide = discoverWide(context);
    final large = discoverLargeText(context);
    final number = track.number ?? '${track.position}';
    final ms = control == null ? track.durationMs : control.durationMs;
    final length = ms == null ? null : DiscoverCopy.length(ms);
    final cannot = song == null;
    final status = cannot ? DiscoverCopy.cannotAdd : control?.status;
    final row = DiscoverTap(
        focusNode: control?.focusNode,
        onTap: control?.onTap,
        child: Container(
            constraints: const BoxConstraints(minHeight: 56),
            decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.line))),
            child: Row(children: [
              ExcludeSemantics(
                  child: SizedBox(
                      width: wide ? 56 : 72,
                      child: Text(number,
                          textAlign: TextAlign.center, style: text.length))),
              const SizedBox(width: 8),
              Expanded(
                  child: Semantics(
                      label: cannot
                          ? DiscoverCopy.spoken([
                              DiscoverCopy.trackSpoken(number, track.title, ms),
                              DiscoverCopy.cannotAddSpoken(track.title)
                            ])
                          : DiscoverCopy.spoken([
                              DiscoverCopy.trackSpoken(number, track.title, ms),
                              artist,
                              control?.spokenStatus
                            ]),
                      excludeSemantics: true,
                      child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                SongRowTitle(track.title,
                                    style: text.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis),
                                if (artist != null)
                                  Text(artist!,
                                      style: text.fact,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis),
                                if (large && length != null)
                                  Text(length, style: text.length),
                                if (status != null)
                                  Text(status,
                                      style: cannot ? text.fact : text.status),
                              ])))),
              if (!large && length != null)
                ExcludeSemantics(
                    child: Padding(
                        padding: EdgeInsets.only(left: 8, right: wide ? 12 : 4),
                        child: Text(length, style: text.length))),
              if (control != null)
                ...control.actions
              else
                // Lengths stay in one column beside the other tracks.
                const SizedBox(width: 48),
            ])));
    return control?.trackId == null
        ? row
        : NowPlayingRow(trackId: '${control!.trackId}', child: row);
  }
}
