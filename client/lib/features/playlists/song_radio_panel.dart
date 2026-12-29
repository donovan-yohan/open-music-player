import 'package:flutter/material.dart';

import '../../core/api/radio_recommendations.dart';
import '../../shared/models/track.dart';
import '../../shared/widgets/song_list_item.dart';
import '../../shared/widgets/song_metadata_chips.dart';

/// Mounted for one accepted playlist snapshot. No playback or write on browse.
class SongRadioPanel extends StatefulWidget {
  const SongRadioPanel(
      {super.key,
      required this.tracks,
      required this.radio,
      required this.initialMode,
      required this.stillCurrent,
      required this.adding,
      required this.onAdd});

  final List<Track> tracks;
  final RadioRecommendations radio;
  final bool Function() stillCurrent;
  final int? adding;
  final SongRadioMode initialMode;
  final void Function(int id, SongRadioMode mode) onAdd;

  @override
  State<SongRadioPanel> createState() => _SongRadioPanelState();
}

class _SongRadioPanelState extends State<SongRadioPanel> {
  late SongRadioMode _mode;
  int _request = 0;
  final _hidden = <int>{};
  late Future<List<RadioSuggestion>> _results;

  @override
  void initState() {
    super.initState();
    _load(widget.initialMode);
  }

  bool _current(int request) =>
      mounted && request == _request && widget.stillCurrent();

  void _load(SongRadioMode mode) {
    _hidden.clear();
    final request = ++_request;
    _mode = mode;
    _results = widget.radio.forPlaylist(
        mode: mode,
        trackIdsNewestFirst: widget.tracks.reversed.map((track) => track.id),
        stillCurrent: () => _current(request));
  }

  @override
  Widget build(BuildContext context) {
    final seed = widget.tracks.last;
    final count = widget.tracks.reversed
        .map((track) => track.id)
        .toSet()
        .take(RadioRecommendations.maxSeedTrackIds)
        .length;
    final group = _mode == SongRadioMode.playlist && count > 1
        ? ' and ${count - 1} earlier ${count == 2 ? 'song' : 'songs'}'
        : '';
    final request = _request;
    final theme = Theme.of(context);
    return ColoredBox(
        color: theme.colorScheme.surface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
                padding: const EdgeInsets.all(16),
                child: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 16,
                  runSpacing: 8,
                  children: [
                    SegmentedButton<SongRadioMode>(
                      showSelectedIcon: false,
                      segments: const [
                        ButtonSegment(
                            value: SongRadioMode.playlist,
                            label: Text('Playlist')),
                        ButtonSegment(
                            value: SongRadioMode.mix, label: Text('Mix')),
                      ],
                      selected: {_mode},
                      onSelectionChanged: widget.adding != null
                          ? null
                          : (modes) {
                              if (_current(request) &&
                                  widget.adding == null &&
                                  modes.single != _mode) {
                                setState(() => _load(modes.single));
                              }
                            },
                    ),
                    Text(
                        'Based on ${seed.title}${seed.artist == null ? '' : ' • ${seed.artist}'}$group',
                        style: theme.textTheme.titleMedium),
                    if (_hidden.isNotEmpty)
                      TextButton(
                        onPressed: widget.adding == null
                            ? () {
                                if (_current(request)) setState(_hidden.clear);
                              }
                            : null,
                        child: Text('Show hidden (${_hidden.length})'),
                      ),
                  ],
                )),
            FutureBuilder<List<RadioSuggestion>>(
              key: ValueKey(request),
              future: _results,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const LinearProgressIndicator(
                      semanticsLabel: 'Finding songs');
                }
                if (snapshot.hasError) {
                  return Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 8),
                      child: Wrap(
                        spacing: 12,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          const Text('Could not load suggestions.'),
                          TextButton(
                              onPressed: () {
                                if (_current(request)) {
                                  setState(() => _load(_mode));
                                }
                              },
                              child: const Text('Retry')),
                        ],
                      ));
                }
                final rows = snapshot.requireData;
                if (rows.isEmpty) {
                  return Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(_mode == SongRadioMode.mix
                          ? 'No tempo matches found for this track.'
                          : 'No new matches found.'));
                }
                return Column(children: [
                  for (final (index, row)
                      in rows.where((row) => !_hidden.contains(row.id)).indexed)
                    _suggestion(request, index + 1, row),
                ]);
              },
            ),
          ],
        ));
  }

  Widget _suggestion(int request, int rank, RadioSuggestion row) {
    final reason = switch (row.reason) {
      RadioReason.sameArtist => 'Same artist',
      RadioReason.harmonicTempo => 'Compatible key and tempo',
      RadioReason.similarVibe => 'Similar vibe',
      RadioReason.closeTempo => 'Close tempo',
    };
    final details = [
      SongMetadataFormatter.formatBpm(row.bpm),
      reason,
      row.artist,
      row.album
    ].whereType<String>().where((s) => s.isNotEmpty).join(' • ');
    final adding = widget.adding == row.id;
    final VoidCallback? add = widget.adding == null
        ? () {
            if (_current(request) && !_hidden.contains(row.id)) {
              widget.onAdd(row.id, _mode);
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
                        setState(() => _hidden.add(row.id));
                      }
                    },
              icon: const Icon(Icons.close)),
          if (compact)
            IconButton(
                tooltip: 'Add ${row.title} to playlist',
                onPressed: add,
                icon: Icon(adding ? Icons.hourglass_top : Icons.playlist_add))
          else
            TextButton.icon(
                onPressed: add,
                icon: const Icon(Icons.playlist_add),
                label: Text(adding ? 'Adding…' : 'Add to playlist')),
        ]),
      );
    });
  }
}
