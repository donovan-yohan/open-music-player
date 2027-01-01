import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import '../../core/audio/playback_media_item_source.dart';
import '../../core/audio/playback_state.dart';
import 'catalog_rows.dart';

/// Explicitly seed unsaved listening from this Library occurrence. The
/// listener's end-of-queue preference belongs to the parked queue, not here.
class SavedSongDiscoveryRadio extends StatefulWidget {
  const SavedSongDiscoveryRadio({super.key, required this.item});
  final MediaItem item;
  @override
  State<SavedSongDiscoveryRadio> createState() =>
      _SavedSongDiscoveryRadioState();
}

class _SavedSongDiscoveryRadioState extends State<SavedSongDiscoveryRadio> {
  bool _starting = false;
  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final id = int.tryParse(item.id);
    final api = context.watch<ApiClient?>();
    if (api == null ||
        id == null ||
        id <= 0 ||
        catalogAudioForItem(item) != null) {
      return const SizedBox.shrink();
    }
    final catalog = CatalogApi(api);
    final playback = context.read<PlaybackState>();
    final cue = playback.snapshot.currentCueId;
    final owner = signedSourceBindingForItem(item)?.authScope ??
        authoredPlaybackScopeForItem(item);
    final route = ModalRoute.of(context);
    bool selected() =>
        mounted &&
        identical(widget.item, item) &&
        catalog.isCurrent &&
        (owner == null || api.acceptsAuthSession(owner)) &&
        playbackSourceAuthorityForItem(item)?.call() != false &&
        identical(playback.snapshot.currentMediaItem, item) &&
        playback.snapshot.currentCueId == cue &&
        (route?.isCurrent ?? true);
    return IconButton(
        tooltip: 'Start discovery radio',
        icon: _starting
            ? const SizedBox.square(
                dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.sensors),
        onPressed: _starting
            ? null
            : () async {
                if (!selected()) return;
                setState(() => _starting = true);
                try {
                  final accepted = await playback.startLibraryDiscoveryRadio(
                      catalog, [id],
                      current: selected);
                  if (context.mounted && !accepted && selected()) {
                    catalogFeedback(context, 'No radio songs available');
                  }
                } finally {
                  if (mounted) setState(() => _starting = false);
                }
              });
  }
}

/// The transport's accepted item, not the row under the pointer when the
/// request settles, owns Keep, Skip and Exit.
class CatalogTransportActions extends StatelessWidget {
  const CatalogTransportActions(
      {super.key,
      required this.item,
      this.showNext = false,
      this.showLike = false});
  final MediaItem item;
  final bool showNext;
  final bool showLike;
  @override
  Widget build(BuildContext context) {
    final audio = catalogAudioForItem(item)!;
    final playback = context.read<PlaybackState>();
    final radio = item.extras?['discoveryRadio'] == true;
    bool selected() => identical(playback.snapshot.currentMediaItem, item);
    bool canKeep() => selected() && audio.available && !audio.kept;
    return Row(
        key: ObjectKey(audio),
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showNext && radio)
            IconButton(
                tooltip: 'Next',
                onPressed: () {
                  if (selected()) playback.skipToNext();
                },
                icon: const Icon(Icons.skip_next)),
          if (audio.song.canSave)
            ListenableBuilder(
                listenable: audio.song.catalog.changes,
                builder: (_, __) => audio.kept
                    ? const IconButton(
                        tooltip: 'In Library',
                        onPressed: null,
                        icon: Icon(Icons.check))
                    : Row(mainAxisSize: MainAxisSize.min, children: [
                        CatalogSaveButton(entry: audio.song, current: canKeep),
                        if (showLike && radio && audio.song.trackId == null)
                          CatalogSaveButton(
                              entry: audio.song, like: true, current: canKeep),
                      ])),
          IconButton(
              tooltip: radio ? 'Leave radio' : 'End listening',
              icon: const Icon(Icons.close),
              onPressed: () async {
                if (!selected()) return;
                try {
                  await playback.leaveCatalog();
                } catch (_) {
                  if (context.mounted) {
                    catalogFeedback(context, 'Could not restore the queue');
                  }
                }
              }),
        ]);
  }
}
