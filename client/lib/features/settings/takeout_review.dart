import 'package:flutter/material.dart';

import '../../core/api/catalog_api.dart';
import '../../core/discovery/takeout.dart';

class TakeoutReview extends StatefulWidget {
  const TakeoutReview(
      {super.key,
      required this.draft,
      required this.profile,
      required this.onSave,
      required this.onCancel});

  final TakeoutDraft draft;
  final TasteProfile profile;
  final ValueChanged<List<TasteSong>> onSave;
  final VoidCallback onCancel;

  @override
  State<TakeoutReview> createState() => _TakeoutReviewState();
}

class _TakeoutReviewState extends State<TakeoutReview> {
  final _excluded = <TasteSong>{};
  final _scroll = ScrollController(keepScrollOffset: false);
  String _filter = '';

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final draft = widget.draft;
    final source = draft.source;
    final filtered = _filter.isNotEmpty;
    final visible = filtered
        ? draft.songs
            .where((song) =>
                song.artist.toLowerCase().contains(_filter) ||
                song.title.toLowerCase().contains(_filter))
            .toList()
        : draft.songs;
    final count = draft.songs.length - _excluded.length;
    final all = visible.every((s) => !_excluded.contains(s));
    final label = count == 1 ? '1 song' : '$count songs';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Expanded(
          child: CustomScrollView(controller: _scroll, slivers: [
        SliverToBoxAdapter(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Review ${source.label} songs',
              style: theme.textTheme.headlineSmall),
          const SizedBox(height: 8),
          Text(
              '${draft.songs.length} for review · ${draft.skipped} records skipped'
              '${draft.omitted == 0 ? '' : ' · ${draft.omitted} lower-ranked songs omitted'}'),
          const SizedBox(height: 8),
          const Text(
              'Uncheck any songs you want to leave out. Only the selected titles, artists and preference scores go to your SoundQ server.'),
          if (widget.profile.selection(source).songCount > 0)
            Text(
                'Saving replaces your ${source.label} import across your account.'),
          if (widget.profile.selection(source.other).songCount > 0)
            Text(
                'Your ${source.other.label} import will stay. Shared songs count once.'),
          if (widget.profile.onlineArtistCount > 0)
            const Text('Changing your imports turns off artist matching.'),
          const SizedBox(height: 8),
        ])),
        PinnedHeaderSliver(
            child: Material(
                color: theme.scaffoldBackgroundColor,
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 8),
                      TextField(
                        autofocus: true,
                        decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.search, size: 20),
                            labelText: 'Filter by title or artist'),
                        enableSuggestions: false,
                        autocorrect: false,
                        onChanged: (value) {
                          _scroll.jumpTo(0);
                          setState(() => _filter = value.trim().toLowerCase());
                        },
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                          spacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (filtered)
                              Text(visible.isEmpty
                                  ? 'No matches'
                                  : '${visible.length} shown'),
                            TextButton(
                                onPressed: all
                                    ? null
                                    : () => setState(
                                        () => _excluded.removeAll(visible)),
                                child: Text(filtered
                                    ? 'Select matches'
                                    : 'Select all')),
                            TextButton(
                                onPressed: visible.every(_excluded.contains)
                                    ? null
                                    : () => setState(
                                        () => _excluded.addAll(visible)),
                                child: Text(filtered
                                    ? 'Deselect matches'
                                    : 'Deselect all')),
                          ]),
                      const SizedBox(height: 8),
                      const Divider(height: 1),
                    ]))),
        SliverList.builder(
            itemCount: visible.length,
            itemBuilder: (context, index) {
              final song = visible[index];
              return CheckboxListTile(
                key: ObjectKey(song),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                title: Text(song.title),
                subtitle: Text(song.artist),
                value: !_excluded.contains(song),
                onChanged: (value) => setState(() {
                  if (value == true) {
                    _excluded.remove(song);
                  } else {
                    _excluded.add(song);
                  }
                }),
              );
            }),
      ])),
      const Divider(height: 1),
      Padding(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: 16,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton(
                  onPressed: widget.onCancel, child: const Text('Cancel')),
              FilledButton(
                  key: ValueKey(count),
                  onPressed: count == 0
                      ? null
                      : () => widget.onSave([
                            for (final s in draft.songs)
                              if (!_excluded.contains(s)) s
                          ]),
                  child: Text('Save preferences for $label')),
            ],
          )),
    ]);
  }
}
