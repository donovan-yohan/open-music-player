import 'package:flutter/material.dart';

import '../../core/api/catalog_api.dart';
import '../../shared/models/track.dart' show TrackArtworkKind;
import '../../shared/widgets/song_list_item.dart';
import '../../shared/widgets/track_artwork.dart';
import 'discover_copy.dart';
import 'discover_widgets.dart';

/// Someone's upload, in its own words. The thumbnail belongs to the upload and
/// is never shown as a song's cover.
class UploadRow extends StatelessWidget {
  const UploadRow(
      {super.key,
      required this.provider,
      required this.title,
      this.uploader,
      this.durationMs,
      this.thumbnailUrl,
      this.difference,
      this.differs = false,
      this.note,
      this.noteIsError = false,
      this.selected = false,
      this.extent,
      this.focusNode,
      this.onTap,
      this.actions = const []});
  final UploadProvider provider;
  final String title;
  final String? uploader, thumbnailUrl, difference, note;
  final int? durationMs;

  /// A large difference stands out before anything is selected.
  final bool differs, noteIsError, selected;
  final double? extent;
  final FocusNode? focusNode;
  final VoidCallback? onTap;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final text = DiscoverText.of(context);
    final large = discoverLargeText(context);
    final size = extent ?? SongListItem.fullArtworkExtent(context);
    final length = durationMs == null
        ? Text(DiscoverCopy.lengthUnknown,
            textAlign: large ? null : TextAlign.right, style: text.fact)
        : Text(DiscoverCopy.length(durationMs!),
            textAlign: large ? null : TextAlign.right,
            style: text.length.copyWith(color: colors.ink));
    final facts = [
      length,
      if (difference != null)
        Text(difference!,
            textAlign: large ? null : TextAlign.right,
            style: differs ? text.status : text.fact),
    ];
    return ColoredBox(
        color: selected ? colors.raised : Colors.transparent,
        child: DiscoverTap(
            focusNode: focusNode,
            onTap: onTap,
            child: Container(
                constraints: BoxConstraints(minHeight: size),
                // Drawn over the row, so the thumbnail is as high as the row.
                foregroundDecoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: colors.line))),
                child: Row(children: [
                  _thumbnail(context, size),
                  const SizedBox(width: 8),
                  Expanded(
                      child: ExcludeSemantics(
                          child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    // The length stands beside the title, so
                                    // the note below can use the whole width.
                                    Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Expanded(
                                              child: Text(title,
                                                  maxLines: 2,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: text.title.copyWith(
                                                      fontSize: 14.5,
                                                      height: 1.35))),
                                          if (!large)
                                            ConstrainedBox(
                                                constraints:
                                                    const BoxConstraints(
                                                        minWidth: 52,
                                                        maxWidth: 92),
                                                child: Padding(
                                                    padding:
                                                        const EdgeInsets.only(
                                                            left: 8, right: 4),
                                                    child: Column(
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment
                                                                .end,
                                                        children: facts))),
                                        ]),
                                    if (large)
                                      Wrap(spacing: 12, children: facts),
                                    if (note != null)
                                      Text(note!,
                                          // Only another song's long title
                                          // is ever cut.
                                          maxLines: 3,
                                          overflow: TextOverflow.ellipsis,
                                          style: noteIsError
                                              ? text.status.copyWith(
                                                  color: Theme.of(context)
                                                      .colorScheme
                                                      .error)
                                              : text.status)
                                    else if (uploader != null)
                                      Text(uploader!,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: text.fact),
                                  ])))),
                  ...actions,
                ]))));
  }

  Widget _thumbnail(BuildContext context, double size) => ExcludeSemantics(
      child: SizedBox.square(
          dimension: size,
          child: Stack(fit: StackFit.expand, children: [
            ColoredBox(
                color: DiscoverColors.of(context).raised,
                child: thumbnailUrl == null
                    ? null
                    : TrackArtwork(
                        url: thumbnailUrl,
                        kind: TrackArtworkKind.providerThumbnail,
                        width: null,
                        height: null,
                        borderRadius: BorderRadius.zero)),
            if (selected)
              ColoredBox(
                  color: Colors.black.withValues(alpha: .55),
                  child:
                      const Icon(Icons.check, color: Colors.white, size: 30)),
            Positioned(right: 4, bottom: 4, child: ProviderMark(provider)),
          ])));
}

/// A plain glyph for each provider, not its logo. Its name is always spoken
/// with the row.
class ProviderMark extends StatelessWidget {
  const ProviderMark(this.provider, {super.key});
  final UploadProvider provider;
  @override
  Widget build(BuildContext context) {
    final (icon, color) = switch (provider) {
      UploadProvider.youtube => (Icons.smart_display, const Color(0xFFE00000)),
      UploadProvider.soundcloud => (Icons.cloud, const Color(0xFFFF5500)),
    };
    const edge = [
      Shadow(color: Colors.white, blurRadius: 1),
      Shadow(color: Colors.white, blurRadius: 1),
      Shadow(color: Colors.white, blurRadius: 2),
    ];
    return Icon(icon, size: 18, color: color, shadows: edge);
  }
}
