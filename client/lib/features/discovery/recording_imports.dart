import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/catalog_api.dart';
import 'choose_source.dart';
import 'discover_adds.dart';
import 'discover_copy.dart';
import 'discover_widgets.dart';

/// Songs added from Discover whose download is not done. A failed one stays
/// under its own name, with the two ways forward.
class RecordingImports extends StatelessWidget {
  const RecordingImports(this.api, {super.key});
  final CatalogApi api;

  @override
  Widget build(BuildContext context) {
    final adds = DiscoverAdds.of(api);
    return ListenableBuilder(
        listenable: adds,
        builder: (context, _) =>
            Column(mainAxisSize: MainAxisSize.min, children: [
              for (final add in adds.imports) _row(context, adds, add),
            ]));
  }

  Widget _row(BuildContext context, DiscoverAdds adds, SongAdd add) {
    final song = add.song;
    final failed = add.phase == AddPhase.failed;
    final problem = add.replaces != null
        ? DiscoverCopy.couldNotReplaceSong(song.title)
        : DiscoverCopy.couldNotAddSong(song.title);
    return DiscoverRow(
        key: ValueKey(('recording_import', song.mbid)),
        cover: DiscoverCover(song.covers),
        title: song.title,
        label: DiscoverCopy.spoken([
          song.title,
          song.artist,
          song.album,
          DiscoverCopy.spokenLength(song.durationMs),
          if (failed) problem
        ]),
        lines: [
          DiscoverCopy.dots([song.artist, song.album])
        ],
        status: !failed
            ? null
            : add.replaces != null
                ? problem
                : DiscoverCopy.couldNotAdd,
        actions: failed
            ? [
                DiscoverIconButton(
                    icon: Icons.refresh,
                    tooltip: DiscoverCopy.retry,
                    label: DiscoverCopy.retrySong(song.title),
                    onPressed: () => unawaited(adds.add(song, url: add.url))),
                DiscoverIconButton(
                    icon: Icons.library_music_outlined,
                    tooltip: DiscoverCopy.chooseSource,
                    label: DiscoverCopy.chooseSourceFor(song.title),
                    onPressed: () =>
                        unawaited(showChooseSource(context, song))),
              ]
            : [DiscoverStatusCell.busy(DiscoverCopy.addingSpoken(song.title))]);
  }
}
