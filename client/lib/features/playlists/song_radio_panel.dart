import 'package:flutter/material.dart';

import '../../core/api/radio_recommendations.dart';
import '../../core/api/recommendation_page.dart';
import '../../core/api/catalog_api.dart';
import '../discovery/catalog_rows.dart';
import '../../shared/widgets/song_list_item.dart';
import '../../shared/widgets/song_metadata_chips.dart';

class SongRadioPanel extends StatefulWidget {
  const SongRadioPanel(
      {super.key,
      required this.page,
      this.excludedIds = const {},
      this.target,
      this.adding,
      this.onAdd,
      this.onSaved});
  final RecommendationPage page;
  final Set<int> excludedIds;
  final CatalogPlaylist? target;
  final int? adding;
  final ValueChanged<int>? onAdd;
  final ValueChanged<CatalogSave>? onSaved;
  @override
  State<SongRadioPanel> createState() => _SongRadioPanelState();
}

class _SongRadioPanelState extends State<SongRadioPanel> {
  final _changes = <String, CatalogChange>{};
  void _observe() {
    final change = widget.page.api.changes.value;
    if (change != null && change.playlistId != widget.target?.playlist.id) {
      _changes[change.entry.mbid] = change;
    }
  }

  CatalogEntry _display(CatalogEntry entry) {
    final change = _changes[entry.mbid];
    return change == null ? entry : entry.withDisposition(change);
  }

  @override
  void dispose() {
    widget.page.api.changes.removeListener(_observe);
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    widget.page.api.changes.addListener(_observe);
    widget.page.read();
  }

  bool _current(Object revision) =>
      mounted &&
      widget.page.current &&
      widget.page.revision == revision &&
      (widget.target?.isCurrent ?? true);
  @override
  Widget build(BuildContext context) {
    final page = widget.page;
    return ListenableBuilder(
        listenable:
            Listenable.merge([page, page.api.changes, page.api.scope.changes]),
        builder: (_, __) {
          final request = page.revision;
          if (!_current(request)) return const SizedBox.shrink();
          final rows = page.rows
              ?.where((pick) =>
                  pick is! OwnedPick ||
                  !widget.excludedIds.contains(pick.track.id))
              .toList();
          final target = widget.target;
          final empty = target != null && target.playlist.tracks!.isEmpty;
          final busy = widget.adding != null ||
              rows
                      ?.whereType<StreamPick>()
                      .any((p) => page.api.writing(p.recording.mbid)) ==
                  true;
          void refresh([SongRadioMode? mode]) {
            if (_current(request) && !busy) {
              page.refresh(mode: mode);
            }
          }

          return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          for (final mode in SongRadioMode.values)
                            ChoiceChip(
                                label: Text(mode == SongRadioMode.playlist
                                    ? 'Song similarity'
                                    : 'Mix compatibility'),
                                selected: page.mode == mode,
                                showCheckmark: false,
                                onSelected: busy
                                    ? null
                                    : (selected) {
                                        if (selected) refresh(mode);
                                      }),
                          TextButton.icon(
                              onPressed: busy ? null : refresh,
                              icon: const Icon(Icons.refresh),
                              label: const Text('Refresh suggestions')),
                          if (page.hasDismissals)
                            TextButton(
                                onPressed: busy
                                    ? null
                                    : () => page.refresh(reset: true),
                                child: const Text('Reset')),
                          if (page.hiddenCount > 0)
                            TextButton(
                                onPressed: busy ? null : page.restoreHidden,
                                child:
                                    Text('Show hidden (${page.hiddenCount})')),
                        ])),
                if (page.unpublished)
                  const CatalogNotice(
                      'Radio beyond your Library isn’t available.')
                else if (page.failed)
                  CatalogNotice('Could not load suggestions.', retry: refresh)
                else if (rows == null)
                  const LinearProgressIndicator(semanticsLabel: 'Finding songs')
                else if (rows.isEmpty && empty && page.hasDismissals)
                  const CatalogNotice('No more suggestions')
                else if (rows.isEmpty)
                  const CatalogNotice('No new matches found.')
                else
                  for (final (index, pick) in rows.indexed)
                    switch (pick) {
                      OwnedPick(:final track) when !page.hidden(track.id) =>
                        _suggestion(request, index + 1, track),
                      StreamPick(:final recording)
                          when !page.dismissed(recording.mbid) &&
                              page.api.allows(recording) =>
                        CatalogSongRow(
                            key: ObjectKey(recording),
                            entry: _display(recording),
                            target: widget.target,
                            current: () =>
                                _current(request) &&
                                widget.adding == null &&
                                page.rows!.contains(pick) &&
                                !page.dismissed(recording.mbid) &&
                                !rows.whereType<StreamPick>().any((p) =>
                                    p != pick &&
                                    page.api.writing(p.recording.mbid)),
                            onSaved: widget.onSaved,
                            onDismiss: () {
                              if (_current(request) &&
                                  !page.api.writing(recording.mbid)) {
                                page.dismissStream(recording.mbid);
                              }
                            }),
                      _ => const SizedBox.shrink(),
                    },
              ]);
        });
  }

  Widget _suggestion(Object request, int rank, RadioSuggestion row) {
    final reason = switch (row.reason) {
      RadioReason.sameArtist => 'Same artist',
      RadioReason.harmonicTempo => 'Compatible key and tempo',
      RadioReason.similarVibe => 'Similar vibe',
      RadioReason.yourTaste => 'For you',
      RadioReason.newRelease => 'New release',
      RadioReason.relatedSong => 'Related song',
      RadioReason.closeTempo => 'Close tempo',
    };
    final details = [
      SongMetadataFormatter.formatBpm(row.bpm),
      reason,
      row.artist,
      row.album
    ].whereType<String>().where((s) => s.isNotEmpty).join(' • ');
    final adding = widget.adding == row.id;
    final VoidCallback? add = widget.adding == null && widget.onAdd != null
        ? () {
            if (_current(request) &&
                widget.page.rows!
                    .whereType<OwnedPick>()
                    .any((p) => p.track == row) &&
                !widget.page.hidden(row.id)) {
              widget.onAdd!(row.id);
            }
          }
        : null;
    return LayoutBuilder(builder: (context, constraints) {
      final compact =
          constraints.maxWidth < MediaQuery.textScalerOf(context).scale(560);
      return SongListItem(
        key: ValueKey(row.id),
        fullRowArtwork: true,
        leading: Center(
            child:
                Text('$rank', style: Theme.of(context).textTheme.titleMedium)),
        title: Tooltip(
            message: row.title,
            child:
                Text(row.title, maxLines: 1, overflow: TextOverflow.ellipsis)),
        subtitle: Tooltip(
            message: details,
            child: Text(details, maxLines: 1, overflow: TextOverflow.ellipsis)),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          IconButton(
              tooltip: 'Hide ${row.title}',
              onPressed: widget.adding != null
                  ? null
                  : () {
                      if (_current(request) && widget.adding == null) {
                        widget.page.hide(row.id);
                      }
                    },
              icon: const Icon(Icons.close)),
          if (widget.onAdd != null)
            if (compact)
              IconButton(
                  tooltip: 'Add ${row.title} to playlist',
                  onPressed: add,
                  icon: Icon(adding ? Icons.hourglass_top : Icons.add))
            else
              TextButton.icon(
                  onPressed: add,
                  icon: const Icon(Icons.add),
                  label: Text(adding ? 'Adding…' : 'Add to playlist')),
        ]),
      );
    });
  }
}
