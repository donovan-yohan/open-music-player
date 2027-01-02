import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import '../settings/listening_imports_screen.dart';
import '../../core/discovery/takeout.dart';
import 'catalog_rows.dart';
import 'discover_adds.dart';
import 'discover_copy.dart';
import 'discover_rows.dart';
import 'discover_song.dart';
import 'discover_widgets.dart';

/// A blank Discover visit owns both shelves, even when an absent catalog
/// moves the visit into the standalone search layout.
class PersonalPicksSection extends StatefulWidget {
  const PersonalPicksSection(
      {super.key,
      required this.api,
      required this.current,
      required this.findSources,
      this.openOriginal,
      this.alone = false});
  final CatalogApi api;
  final bool Function() current;
  final ValueChanged<CatalogEntry> findSources;
  final OpenOriginal? openOriginal;

  /// Nothing else is on the page, so an account without picks is told how they
  /// come about.
  final bool alone;

  @override
  State<PersonalPicksSection> createState() => _PersonalPicksSectionState();
}

class _PersonalPicksSectionState extends State<PersonalPicksSection>
    with AutomaticKeepAliveClientMixin {
  bool _loading = false;
  PersonalPicks? _picks;

  /// The last answer with songs, for what a refresh must not take away.
  PersonalPicks? _shown;
  bool _unsupported = false;
  final _expanded = <String>{};
  bool get _active => mounted && widget.current() && widget.api.isCurrent;
  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    widget.api.changes.addListener(_applyChange);
    widget.api.musicRoute.addListener(_learned);
    widget.api.savedCopies.addListener(_firstSong);
    _load();
  }

  @override
  void dispose() {
    widget.api.changes.removeListener(_applyChange);
    widget.api.musicRoute.removeListener(_learned);
    widget.api.savedCopies.removeListener(_firstSong);
    super.dispose();
  }

  /// Picks need a song to go by. What stands there stays until they arrive.
  void _firstSong() {
    if (_picks?.status == PickStatus.noProfile) _load(quietly: true);
  }

  void _learned() {
    if (_active) setState(() {});
  }

  /// Songs known by their metadata alone, as opposed to a published catalog's
  /// own copies.
  static bool _metadata(PersonalPicks picks) =>
      picks.online || picks.indexAsOf != null;

  /// On a server without the music routes there is nothing to add with, so
  /// these songs can only be looked up by their words.
  bool get _older => widget.api.musicRoute.value == false;

  /// A song that is still being added, or still needs an upload, stays where it
  /// was when a refresh leaves it out. Nothing else on this page would say so,
  /// and the songs below it would move up under the pointer.
  PersonalPicks _keepUnfinished(PersonalPicks next) {
    final last = _shown;
    if (last == null || (next.status == PickStatus.ready && !_metadata(next))) {
      return next;
    }
    final adds = DiscoverAdds.of(widget.api);
    final listed = {
      for (final song in next.songs.followedBy(next.releases)) song.mbid
    };
    List<CatalogEntry> keep(List<CatalogEntry> was, List<CatalogEntry> now) {
      final rows = [...now];
      for (final (i, song) in was.indexed) {
        final phase = adds[song.mbid]?.phase;
        if (phase == null ||
            phase == AddPhase.added ||
            listed.contains(song.mbid)) {
          continue;
        }
        rows.insert(i < rows.length ? i : rows.length, song);
      }
      return rows;
    }

    return (
      status: next.status,
      online: next.online,
      indexAsOf: next.indexAsOf,
      songs: keep(last.songs, next.songs),
      releases: keep(last.releases, next.releases)
    );
  }

  void _applyChange() {
    final change = widget.api.changes.value;
    if (!_active || change == null) return;
    if (_picks case final picks? when picks.indexAsOf == null) {
      for (final rows in [picks.songs, picks.releases]) {
        final i =
            rows.indexWhere((item) => item.identity == change.entry.identity);
        if (i >= 0) setState(() => rows[i] = rows[i].withDisposition(change));
      }
    }
  }

  Future<void> _load({bool quietly = false}) async {
    if (!_active || _loading) return;
    // Whoever asks for another list is done with this one, so a late answer
    // about one of its songs waits on the row.
    DiscoverAdds.of(widget.api).attend();
    setState(() {
      _loading = true;
      if (!quietly) _picks = null;
      _expanded.clear();
    });
    try {
      final picks = await widget.api.personalPicks();
      if (!_active) return;
      // Settled before the rows are drawn, so they never change their kind.
      if (_metadata(picks) && picks.status == PickStatus.ready) {
        await widget.api.hasMusicRoute();
      }
      if (!_active) return;
      setState(() => _picks = _keepUnfinished(picks));
      if (_metadata(picks)) _shown = _picks;
    } catch (error) {
      if (_active && error is ApiException && error.statusCode == 404) {
        _unsupported = true;
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _manage() async {
    if (!_active) return;
    await openMusicPreferences(context, widget.api);
    if (_active) await _load();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (!_active || _unsupported) return const SizedBox.shrink();
    final picks = _picks;
    if (_loading && picks == null) {
      return const CatalogNotice('Checking recommendations…');
    }
    if (picks == null) {
      return CatalogNotice('Could not load recommendations', retry: _load);
    }
    final setup = picks.status == PickStatus.noProfile;
    if (!supportsTakeout && setup) {
      return widget.alone
          ? Padding(
              padding: const EdgeInsets.all(16),
              child: Text(DiscoverCopy.noPicksYet,
                  style: DiscoverText.of(context)
                      .body
                      .copyWith(color: DiscoverColors.of(context).muted)))
          : const SizedBox.shrink();
    }
    final message = switch (picks.status) {
      PickStatus.noProfile =>
        'Tune recommendations with YouTube Music or Spotify.',
      PickStatus.noCatalog =>
        'Your import tunes Song radio. Check artist matching to find releases.',
      PickStatus.empty => 'No new recommendations right now.',
      PickStatus.pending =>
        'SoundQ is preparing your recommendations. Check again shortly.',
      PickStatus.cooldown =>
        'No results from the last daily check. Try again tomorrow.',
      PickStatus.ready when _metadata(picks) && !_older => null,
      PickStatus.ready when picks.indexAsOf != null =>
        'Local index · ${MaterialLocalizations.of(context).formatShortDate(picks.indexAsOf!)}',
      PickStatus.ready when picks.online =>
        'MusicBrainz results · Find sources to search for a copy.',
      PickStatus.ready => null,
    };
    bool saving() => picks.songs
        .followedBy(picks.releases)
        .any((e) => widget.api.writing(e.mbid));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 16,
            runSpacing: 8,
            children: [
              if (message != null)
                Text(message)
              else
                _heading(picks.songs.isEmpty ? 'Release radar' : 'For you'),
              Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
                if (supportsTakeout)
                  TextButton(
                      onPressed: _manage,
                      child: Text(
                          setup ? 'Import preferences' : 'Manage preferences')),
                IconButton(
                    tooltip: 'Refresh recommendations',
                    onPressed: () {
                      if (!saving()) _load();
                    },
                    icon: const Icon(Icons.refresh, size: 20)),
              ]),
            ],
          )),
      if (picks.songs.isNotEmpty) ..._shelf(picks, heading: message != null),
      if (picks.releases.isNotEmpty)
        ..._shelf(picks,
            heading: message != null || picks.songs.isNotEmpty, releases: true),
      const Divider(height: 1),
    ]);
  }

  Widget _heading(String name) => Semantics(
      header: true,
      child: Text(name, style: Theme.of(context).textTheme.titleLarge));

  Iterable<Widget> _shelf(PersonalPicks picks,
      {required bool heading, bool releases = false}) sync* {
    final name = releases ? 'Release radar' : 'For you';
    final entries = releases ? picks.releases : picks.songs;
    final expanded = _expanded.contains(name);
    final rows = entries.where(widget.api.allows).toList();
    if (heading) {
      yield Padding(padding: const EdgeInsets.all(16), child: _heading(name));
    }
    yield const Divider(height: 1);
    // Only a shelf of metadata can still hold an unfinished song once the
    // answer itself has none.
    final metadata = picks.status != PickStatus.ready || _metadata(picks);
    for (final entry in rows.take(expanded ? rows.length : 3)) {
      if (metadata && !_older) {
        yield SongRow(DiscoverSong.pick(entry),
            key: ValueKey(('pick', entry.mbid)));
        continue;
      }
      bool current() =>
          _active && identical(_picks, picks) && entries.contains(entry);
      if (picks.online || (picks.indexAsOf != null && entry.indexRef == null)) {
        yield CatalogRow(
            key: ObjectKey(entry),
            title: entry.displayTitle,
            subtitle: [entry.artist, entry.releaseDate]
                .whereType<String>()
                .join(' · '),
            icon: Icons.music_note,
            actions: [
              TextButton(
                  onPressed: () {
                    if (current()) widget.findSources(entry);
                  },
                  child: const Text('Find sources'))
            ]);
      } else {
        yield CatalogSongRow(
            key: ObjectKey(entry),
            entry: entry,
            showReleaseDate: releases,
            openOriginal: widget.openOriginal,
            current: current);
      }
    }
    if (rows.length > 3) {
      yield Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
              onPressed: () {
                if (rows.any((e) => widget.api.writing(e.mbid))) return;
                setState(() {
                  if (expanded) {
                    _expanded.remove(name);
                  } else {
                    _expanded.add(name);
                  }
                });
              },
              child:
                  Text(expanded ? 'Show fewer' : 'Show all ${rows.length}')));
    }
  }
}
