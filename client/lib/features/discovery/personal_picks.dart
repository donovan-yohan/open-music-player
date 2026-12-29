import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import '../settings/youtube_music_screen.dart';
import 'catalog_rows.dart';

/// A blank Discover visit owns both shelves, even when an absent catalog
/// moves the visit into the standalone search layout.
class PersonalPicksSection extends StatefulWidget {
  const PersonalPicksSection(
      {super.key,
      required this.api,
      required this.current,
      required this.findSources,
      this.openOriginal});
  final CatalogApi api;
  final bool Function() current;
  final ValueChanged<CatalogEntry> findSources;
  final OpenOriginal? openOriginal;

  @override
  State<PersonalPicksSection> createState() => _PersonalPicksSectionState();
}

class _PersonalPicksSectionState extends State<PersonalPicksSection>
    with AutomaticKeepAliveClientMixin {
  CancelToken? _request;
  PersonalPicks? _picks;
  bool _unsupported = false;
  final _expanded = <String>{};
  final _edits = <String, CatalogChange>{};
  bool get _active => mounted && widget.current() && widget.api.isCurrent;
  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    widget.api.changes.addListener(_applyChange);
    _load();
  }

  @override
  void dispose() {
    widget.api.changes.removeListener(_applyChange);
    _request?.cancel();
    super.dispose();
  }

  void _applyChange() {
    final change = widget.api.changes.value;
    if (!_active || change == null) return;
    if (_request != null) _edits[change.entry.mbid] = change;
    if (_picks case final picks?) {
      for (final rows in [picks.songs, picks.releases]) {
        final i =
            rows.indexWhere((item) => item.identity == change.entry.identity);
        if (i >= 0) setState(() => rows[i] = rows[i].withDisposition(change));
      }
    }
  }

  Future<void> _load() async {
    if (!_active || _request != null) return;
    final request = CancelToken();
    setState(() {
      _request = request;
      _picks = null;
      _expanded.clear();
    });
    try {
      final picks = await widget.api.personalPicks(cancel: request);
      if (!_active) return;
      for (final rows in [picks.songs, picks.releases]) {
        for (var i = 0; i < rows.length; i++) {
          if (_edits[rows[i].mbid] case final change?) {
            rows[i] = rows[i].withDisposition(change);
          }
        }
      }
      setState(() => _picks = picks);
    } catch (error) {
      if (_active && error is ApiException && error.statusCode == 404) {
        _unsupported = true;
      }
    } finally {
      _edits.clear();
      if (mounted) setState(() => _request = null);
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
    if (_request != null) {
      return const CatalogNotice('Checking recommendations…');
    }
    final picks = _picks;
    if (picks == null) {
      return CatalogNotice('Could not load recommendations', retry: _load);
    }
    final setup = picks.status == PickStatus.noProfile;
    final message = switch (picks.status) {
      PickStatus.noProfile =>
        'Tune recommendations with your Google Takeout export.',
      PickStatus.noCatalog =>
        'Your import tunes Song radio. Check artist matching to find releases.',
      PickStatus.empty => 'No new recommendations right now.',
      PickStatus.pending =>
        'SoundQ is preparing your recommendations. Check again shortly.',
      PickStatus.cooldown =>
        'No results from the last daily check. Try again tomorrow.',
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
                TextButton(
                    onPressed: _manage,
                    child: Text(
                        setup ? 'Import YouTube Music' : 'Manage preferences')),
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
    for (final entry in rows.take(expanded ? rows.length : 3)) {
      bool current() =>
          _active && identical(_picks, picks) && entries.contains(entry);
      if (picks.online) {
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
