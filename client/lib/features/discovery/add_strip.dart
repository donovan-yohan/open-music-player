import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/catalog_api.dart';
import 'choose_source.dart';
import 'discover_adds.dart';
import 'discover_copy.dart';
import 'discover_widgets.dart';

/// Says what is being added, above the player. It covers the space lists leave
/// at their end, never a row that cannot be scrolled clear of it.
class AddStripHost extends StatefulWidget {
  const AddStripHost({super.key, required this.api, required this.child});
  final CatalogApi api;
  final Widget child;
  @override
  State<AddStripHost> createState() => _AddStripHostState();
}

class _AddStripHostState extends State<AddStripHost> {
  CatalogApi get api => widget.api;

  @override
  void initState() {
    super.initState();
    DiscoverInput.listen();
  }

  @override
  Widget build(BuildContext context) => Column(children: [
        Expanded(
            child: Stack(children: [
          Positioned.fill(child: widget.child),
          Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: ListenableBuilder(
                  listenable: DiscoverAdds.of(api),
                  builder: (context, _) => _strip(context))),
        ])),
        // This one stays, so it takes its own room instead of covering rows.
        ListenableBuilder(
            listenable: DiscoverAdds.of(api),
            builder: (context, _) => _unreplaced(context)),
      ]);

  Widget _unreplaced(BuildContext context) {
    final adds = DiscoverAdds.of(api);
    final add = adds.unreplaced;
    if (add == null) return const SizedBox.shrink();
    final colors = DiscoverColors.of(context);
    final song = add.song;
    return Container(
        decoration: BoxDecoration(
            color: colors.band,
            border: Border(top: BorderSide(color: colors.line))),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Semantics(
                    liveRegion: true,
                    child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 12, 8, 0),
                        child: Text(
                            DiscoverCopy.couldNotReplaceSong(song.title),
                            style: DiscoverText.of(context)
                                .body
                                .copyWith(fontSize: 15)))),
                Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Wrap(children: [
                      DiscoverTextButton(DiscoverCopy.retry,
                          label: DiscoverCopy.retrySong(song.title),
                          onPressed: () =>
                              unawaited(adds.add(song, url: add.url))),
                      DiscoverTextButton(DiscoverCopy.chooseSource,
                          label: DiscoverCopy.chooseSourceFor(song.title),
                          onPressed: () =>
                              unawaited(showChooseSource(context, song))),
                    ])),
              ])),
          DiscoverIconButton(
              icon: Icons.close,
              tooltip: DiscoverCopy.close,
              onPressed: adds.dismiss),
        ]));
  }

  Widget _strip(BuildContext context) {
    final adds = DiscoverAdds.of(api);
    final adding = adds.adding.toList();
    final news = adding.isEmpty ? adds.news : null;
    if (adding.isEmpty && news == null) return const SizedBox.shrink();
    final colors = DiscoverColors.of(context);
    final failed = news?.phase == AddPhase.failed;
    final (words, spoken) = adding.length > 1
        ? (DiscoverCopy.addingMany(adding.length), null)
        : adding.length == 1
            ? (DiscoverCopy.adding(adding.single.song.title), null)
            : failed
                ? (DiscoverCopy.couldNotAddSong(news!.song.title), null)
                : news!.replaces != null
                    ? (DiscoverCopy.replaced(news.song.title), null)
                    : (
                        DiscoverCopy.added(news.song.title),
                        DiscoverCopy.addedToLibrary(news.song.title)
                      );
    return Semantics(
        liveRegion: true,
        label: spoken ?? words,
        excludeSemantics: true,
        child: Container(
            constraints: const BoxConstraints(minHeight: 48),
            decoration: BoxDecoration(
                color: colors.band,
                border: Border(top: BorderSide(color: colors.line))),
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
            child: Row(children: [
              if (adding.isNotEmpty)
                const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
              else
                Icon(failed ? Icons.error_outline : Icons.check,
                    size: 22,
                    color: failed
                        ? Theme.of(context).colorScheme.error
                        : colors.accent),
              const SizedBox(width: 12),
              Expanded(
                  child: Text(words,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: DiscoverText.of(context)
                          .body
                          .copyWith(fontSize: 15))),
            ])));
  }
}
