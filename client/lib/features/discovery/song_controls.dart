import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsBinding;
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../core/api/catalog_api.dart';
import '../../core/audio/playback_state.dart';
import '../../core/services/playlist_service.dart';
import '../../shared/widgets/playback_resume_feedback.dart';
import '../playlists/add_to_playlist.dart';
import 'catalog_rows.dart' show CatalogSaveButton, catalogFeedback;
import 'choose_source.dart';
import 'discover_adds.dart';
import 'discover_copy.dart';
import 'discover_navigation.dart';
import 'discover_song.dart';
import 'discover_widgets.dart';

typedef SongMenuItem = ({IconData icon, String label, VoidCallback onTap});

/// What a song row needs to draw and do, the same on every page.
class SongControl {
  const SongControl(
      {required this.actions,
      required this.onTap,
      required this.focusNode,
      this.trackId,
      this.durationMs,
      this.status,
      String? spokenStatus})
      : spokenStatus = spokenStatus ?? status;
  final List<Widget> actions;
  final VoidCallback onTap;
  final FocusNode focusNode;
  final int? trackId;

  /// The saved copy's own length, or else the catalog's.
  final int? durationMs;
  final String? status, spokenStatus;
}

/// Owns a song's two controls. Tapping a saved song plays it. Tapping any
/// other opens its menu, which plays, saves and looks up nothing by itself.
class SongControls extends StatefulWidget {
  const SongControls(
      {super.key,
      required this.song,
      required this.builder,
      this.onAlbumPage = false});
  final DiscoverSong song;
  final bool onAlbumPage;
  final Widget Function(BuildContext context, SongControl control) builder;
  @override
  State<SongControls> createState() => _SongControlsState();
}

class _SongControlsState extends State<SongControls> {
  final _menu = MenuController();
  final _row = FocusNode(debugLabel: 'Discover song');
  final _more = FocusNode(debugLabel: 'Discover song, more');
  final _firstItem = FocusNode(debugLabel: 'Discover song, first action');
  bool _playing = false;
  DiscoverSong get _song => widget.song;
  DiscoverAdds get _adds => DiscoverAdds.of(_song.api);

  @override
  void dispose() {
    _row.dispose();
    _more.dispose();
    _firstItem.dispose();
    super.dispose();
  }

  /// Adds the server's match. Without one the listener chooses, for this same
  /// song and only if this is still what they are looking at.
  Future<void> _add() async {
    final adds = _adds..attend();
    if (!_song.api.isCurrent) return;
    if (adds[_song.mbid]?.phase == AddPhase.needsSource) return _choose();
    final attention = adds.attention;
    final place =
        GoRouter.maybeOf(context)?.routerDelegate.currentConfiguration;
    final answer = await adds.add(_song);
    if (const {DiscoverProblem.noSource, DiscoverProblem.sourcesDown}
            .contains(answer.refusal?.problem) &&
        mounted &&
        adds.attention == attention &&
        _inView(place)) {
      await _choose();
    }
  }

  bool _inView(Object? place) {
    if (ModalRoute.of(context)?.isCurrent == false ||
        GoRouter.maybeOf(context)?.routerDelegate.currentConfiguration !=
            place) {
      return false;
    }
    final root = Navigator.of(context, rootNavigator: true);
    if (root != Navigator.of(context) && root.canPop()) return false;
    // Someone typing would lose their keyboard to the sheet.
    if (MediaQuery.viewInsetsOf(context).bottom > 0 ||
        FocusManager.instance.primaryFocus?.context?.widget is EditableText) {
      return false;
    }
    Rect? rect(BuildContext? of) {
      final box = of?.findRenderObject();
      return box is RenderBox && box.hasSize && box.attached
          ? box.localToGlobal(Offset.zero) & box.size
          : null;
    }

    final row = rect(context);
    final list = rect(Scrollable.maybeOf(context)?.context);
    return row != null && (list == null || list.overlaps(row));
  }

  Future<void> _choose() async {
    _adds.attend();
    if (!_song.api.isCurrent) return;
    await showChooseSource(context, _song);
    if (mounted &&
        (DiscoverInput.keys || SemanticsBinding.instance.semanticsEnabled)) {
      _row.requestFocus();
    }
  }

  Future<void> _play(int trackId) async {
    final adds = _adds..attend();
    final song = _song;
    final playback = context.read<PlaybackState?>();
    if (playback == null || _playing || !song.api.isCurrent) return;
    _playing = true;
    try {
      await adds.measure([trackId]);
      if (!mounted || !song.api.isCurrent) return;
      await withPlaybackResumeFeedback(
          context,
          playback,
          () => playback.playTrack(song.payload(trackId,
              lengthMs: adds.lengthOf(trackId, song.durationMs))));
    } finally {
      _playing = false;
    }
  }

  Future<void> _playNext(int trackId) async {
    final adds = _adds;
    final song = _song;
    final playback = context.read<PlaybackState>();
    await adds.measure([trackId]);
    if (!song.api.isCurrent) return;
    await playback.playNext(song.payload(trackId,
        lengthMs: adds.lengthOf(trackId, song.durationMs)));
  }

  /// A published catalog's own copy, as it has always played.
  Future<void> _playCatalog({bool radio = false}) async {
    final playback = context.read<PlaybackState?>();
    final song = _song;
    if (playback == null || _playing) return;
    setState(() => _playing = true);
    try {
      bool current() =>
          mounted &&
          identical(song.entry, widget.song.entry) &&
          song.api.isCurrent;
      final accepted = await (radio
          ? playback.startDiscoveryRadio(song.entry!, current: current)
          : playback.playCatalogSong(song.entry!, current: current));
      if (!accepted && mounted && current()) {
        catalogFeedback(
            context,
            radio
                ? DiscoverCopy.noRadio
                : DiscoverCopy.couldNotPlaySong(song.title));
      }
    } finally {
      if (mounted) setState(() => _playing = false);
    }
  }

  /// A published catalog's Keep saves its own copy, so Add would be a second
  /// way to do the same.
  bool get _keeps => _song.entry?.canSave == true;

  List<SongMenuItem> _items(int? trackId, AddPhase? phase) => [
        if (trackId != null && phase == AddPhase.failed)
          (
            icon: Icons.refresh,
            label: DiscoverCopy.retry,
            onTap: () =>
                unawaited(_adds.add(_song, url: _adds[_song.mbid]?.url))
          ),
        if (trackId == null && !_keeps) ...[
          if (phase != AddPhase.adding)
            (
              icon: Icons.add,
              label: DiscoverCopy.addToLibrary,
              onTap: () => unawaited(_add())
            ),
          // Until the song is added, another upload can still take its place.
          (
            icon: Icons.library_music_outlined,
            label: DiscoverCopy.chooseSource,
            onTap: () => unawaited(_choose())
          ),
        ],
        if (_song.catalogCopy)
          (
            icon: Icons.sensors,
            label: DiscoverCopy.radio,
            onTap: () => unawaited(_playCatalog(radio: true))
          ),
        if (trackId != null) ...[
          (
            icon: Icons.playlist_play,
            label: DiscoverCopy.playNext,
            onTap: () => unawaited(_playNext(trackId))
          ),
          (
            icon: Icons.playlist_add,
            label: DiscoverCopy.addToPlaylist,
            onTap: () => unawaited(showAddToPlaylistSheet(context,
                playlistService: PlaylistService(api: _song.api.client),
                trackIds: [trackId]))
          ),
          // The way to mend a bad recording.
          (
            icon: Icons.library_music_outlined,
            label: DiscoverCopy.chooseSource,
            onTap: () => unawaited(_choose())
          ),
        ],
        if (!widget.onAlbumPage && _song.release != null)
          (
            icon: Icons.album_outlined,
            label: DiscoverCopy.openAlbum,
            onTap: () => unawaited(openRelease(
                context, _song.api.client, ReleaseByGroup(_song.release!),
                header:
                    ReleaseHeader(title: _song.album, artist: _song.artist)))
          ),
        if (_song.artistMbid != null)
          (
            icon: Icons.person_outline,
            label: DiscoverCopy.openArtist,
            onTap: () => unawaited(openArtist(
                context, _song.api.client, _song.artistMbid!,
                header: ArtistHeader(name: _song.artist)))
          ),
      ];

  void _openMenu(List<SongMenuItem> items) {
    _adds.attend();
    if (!_song.api.isCurrent || items.isEmpty) return;
    if (!discoverWide(context)) {
      unawaited(showSongMenuSheet(context, _song, items));
      return;
    }
    final byKeyboard = _row.hasPrimaryFocus || _more.hasPrimaryFocus;
    _menu.open();
    if (byKeyboard) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _menu.isOpen) _firstItem.requestFocus();
      });
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: _adds, builder: (context, _) => _buildRow(context));

  Widget _buildRow(BuildContext context) {
    final trackId = _adds.trackOf(_song);
    final add = _adds[_song.mbid];
    // A saved song shows only what its listener chose for it since.
    final phase = trackId == null || add?.url != null ? add?.phase : null;
    final items = _items(trackId, phase);
    final title = _song.title;
    final more = DiscoverIconButton(
        icon: Icons.more_vert,
        tooltip: DiscoverCopy.more,
        label: DiscoverCopy.moreFor(title, _song.artist, _song.version),
        focusNode: _more,
        onPressed: items.isEmpty ? null : () => _openMenu(items));
    return widget.builder(
        context,
        SongControl(
            trackId: trackId,
            durationMs: _adds.lengthOf(trackId, _song.durationMs),
            focusNode: _row,
            status: switch (phase) {
              AddPhase.needsSource => DiscoverCopy.needsSource,
              AddPhase.failed when trackId != null =>
                DiscoverCopy.couldNotReplace,
              AddPhase.failed => DiscoverCopy.couldNotAdd,
              _ => null,
            },
            spokenStatus: phase == AddPhase.failed && trackId != null
                ? DiscoverCopy.couldNotReplaceSong(title)
                : null,
            onTap: () => trackId != null
                ? _play(trackId)
                : _song.catalogCopy
                    ? _playCatalog()
                    : _openMenu(items),
            actions: [
              if (phase == AddPhase.adding)
                DiscoverStatusCell.busy(DiscoverCopy.addingSpoken(title))
              else if (trackId != null)
                DiscoverStatusCell.saved(DiscoverCopy.addedSpoken(title))
              else if (_keeps)
                CatalogSaveButton(
                    key: ObjectKey(_song.entry), entry: _song.entry!)
              else
                DiscoverIconButton(
                    icon: Icons.add,
                    tooltip: DiscoverCopy.addToLibrary,
                    label: DiscoverCopy.addSpoken(
                        title, _song.artist, _song.version),
                    onPressed: () => unawaited(_add())),
              if (discoverWide(context))
                SongMenuAnchor(
                    controller: _menu,
                    items: items,
                    firstItem: _firstItem,
                    opener: _more,
                    child: more)
              else
                more,
            ]));
  }
}

/// Desktop: a menu anchored to More.
class SongMenuAnchor extends StatelessWidget {
  const SongMenuAnchor(
      {super.key,
      required this.controller,
      required this.items,
      required this.child,
      this.firstItem,
      this.opener});
  final MenuController controller;
  final List<SongMenuItem> items;
  final FocusNode? firstItem, opener;
  final Widget child;

  @override
  Widget build(BuildContext context) => MenuAnchor(
      controller: controller,
      childFocusNode: opener,
      alignmentOffset: const Offset(-312, 0),
      style: discoverMenuStyle(context),
      menuChildren: [
        for (final (i, item) in items.indexed)
          DiscoverMenuItem(
              focusNode: i == 0 ? firstItem : null,
              icon: item.icon,
              label: item.label,
              last: i == items.length - 1,
              onPressed: item.onTap)
      ],
      child: child);
}

MenuStyle discoverMenuStyle(BuildContext context) {
  final colors = DiscoverColors.of(context);
  return MenuStyle(
      backgroundColor: WidgetStatePropertyAll(colors.band),
      surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
      elevation: const WidgetStatePropertyAll(0),
      padding: const WidgetStatePropertyAll(EdgeInsets.zero),
      shape: const WidgetStatePropertyAll(RoundedRectangleBorder()),
      side: WidgetStatePropertyAll(BorderSide(color: colors.muted)));
}

class DiscoverMenuItem extends StatelessWidget {
  const DiscoverMenuItem(
      {super.key,
      this.icon,
      this.iconColor,
      required this.label,
      this.detail,
      this.spoken,
      this.selected,
      this.focusNode,
      this.last = false,
      required this.onPressed});
  final IconData? icon;
  final Color? iconColor;
  final String label;
  final String? detail, spoken;
  final bool? selected;
  final bool last;
  final FocusNode? focusNode;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => MenuItemButton(
      focusNode: focusNode,
      onPressed: onPressed,
      style: discoverCellStyle(context).copyWith(
          fixedSize: const WidgetStatePropertyAll(null),
          minimumSize: const WidgetStatePropertyAll(Size(360, 56)),
          maximumSize:
              const WidgetStatePropertyAll(Size(360, double.infinity))),
      child: SizedBox(
          width: 360,
          child: DiscoverMenuRow(
              icon: icon,
              iconColor: iconColor,
              label: label,
              detail: detail,
              spoken: spoken,
              selected: selected,
              rule: !last)));
}

/// The content of a menu row, shared by the desktop menu and the phone sheet.
class DiscoverMenuRow extends StatelessWidget {
  const DiscoverMenuRow(
      {super.key,
      this.icon,
      this.iconColor,
      required this.label,
      this.detail,
      this.spoken,
      this.selected,
      this.iconWidth = 56,
      this.rule = true});
  final IconData? icon;
  final Color? iconColor;
  final String label;
  final String? detail, spoken;
  final bool? selected;
  final double iconWidth;
  final bool rule;

  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final text = DiscoverText.of(context);
    return Semantics(
        label: spoken ?? label,
        selected: selected,
        excludeSemantics: true,
        child: Container(
            constraints: const BoxConstraints(minHeight: 56),
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(
                border: rule
                    ? Border(bottom: BorderSide(color: colors.line))
                    : null),
            child: Row(children: [
              SizedBox(
                  width: iconWidth,
                  child: icon == null
                      ? null
                      : Icon(icon, color: iconColor ?? colors.ink)),
              const SizedBox(width: 8),
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                    Text(label,
                        style: text.body.copyWith(
                            fontSize: 15,
                            fontWeight:
                                selected == true ? FontWeight.w600 : null)),
                    if (detail != null && detail!.isNotEmpty)
                      Text(detail!, style: text.fact),
                  ])),
              const SizedBox(width: 12),
            ])));
  }
}

/// Phone: the same actions from the bottom, under the song they act on.
Future<void> showSongMenuSheet(
        BuildContext context, DiscoverSong song, List<SongMenuItem> items) =>
    showDiscoverSheet<void>(
        context,
        (context) => Column(mainAxisSize: MainAxisSize.min, children: [
              DiscoverSongHeader(
                  song: song,
                  trailing: DiscoverIconButton(
                      icon: Icons.close,
                      tooltip: DiscoverCopy.close,
                      onPressed: () => Navigator.of(context).pop())),
              for (final item in items)
                DiscoverSheetRow(
                    icon: item.icon,
                    label: item.label,
                    onTap: () {
                      Navigator.of(context).pop();
                      item.onTap();
                    }),
            ]));

class DiscoverSheetRow extends StatelessWidget {
  const DiscoverSheetRow(
      {super.key,
      this.icon,
      this.iconColor,
      required this.label,
      this.detail,
      this.spoken,
      this.selected,
      required this.onTap});
  final IconData? icon;
  final Color? iconColor;
  final String label;
  final String? detail, spoken;
  final bool? selected;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => DiscoverTap(
      onTap: onTap,
      child: DiscoverMenuRow(
          icon: icon,
          iconColor: iconColor,
          iconWidth: 72,
          label: label,
          detail: detail,
          spoken: spoken,
          selected: selected));
}

/// A sheet over the whole phone. Leaving the page under it, by any route,
/// closes it too. A [full] sheet lays itself out; others scroll as one.
Future<T?> showDiscoverSheet<T>(BuildContext context, WidgetBuilder builder,
    {bool full = false, String? label}) {
  final colors = DiscoverColors.of(context);
  final router = GoRouter.maybeOf(context);
  final height = MediaQuery.sizeOf(context).height;
  final top = MediaQuery.viewPaddingOf(context).top;
  return showModalBottomSheet<T>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      backgroundColor: colors.page,
      barrierColor: Colors.black.withValues(alpha: .64),
      shape: Border(top: BorderSide(color: colors.line)),
      sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      constraints: BoxConstraints(
          maxWidth: double.infinity,
          maxHeight: full ? height - top - 8 : height * .88),
      builder: (context) => ClosesWithPage(
          router: router,
          child: Semantics(
              label: label,
              explicitChildNodes: true,
              child: SafeArea(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                ExcludeSemantics(
                    child: SizedBox(
                        height: full ? 24 : 32,
                        child: Center(
                            child: ColoredBox(
                                color: colors.muted,
                                child: const SizedBox(width: 40, height: 4))))),
                if (full)
                  Expanded(child: builder(context))
                else
                  Flexible(
                      child: SingleChildScrollView(child: builder(context))),
              ])))));
}

/// Closes the sheet or panel around [child] as soon as the page under it is
/// left, also when the browser's Back does it.
class ClosesWithPage extends StatefulWidget {
  const ClosesWithPage({super.key, required this.router, required this.child});
  final GoRouter? router;
  final Widget child;
  @override
  State<ClosesWithPage> createState() => _ClosesWithPageState();
}

/// Takes the sheet or panel [context] is in off the screen, and nothing else if
/// it is gone already.
void closeSheet(BuildContext context) {
  final route = ModalRoute.of(context);
  if (route?.isActive == true) Navigator.of(context).removeRoute(route!);
}

class _ClosesWithPageState extends State<ClosesWithPage> {
  Object? _opened;
  @override
  void initState() {
    super.initState();
    _opened = _page;
    widget.router?.routerDelegate.addListener(_moved);
  }

  /// A search keeps its words in the address, so the address can change while
  /// the page stays.
  Object? get _page {
    final top = widget.router?.routerDelegate.currentConfiguration.lastOrNull;
    return (top?.pageKey, top?.matchedLocation);
  }

  void _moved() {
    if (mounted && _page != _opened) closeSheet(context);
  }

  @override
  void dispose() {
    widget.router?.routerDelegate.removeListener(_moved);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The song an open menu or sheet is about.
class DiscoverSongHeader extends StatelessWidget {
  const DiscoverSongHeader(
      {super.key, required this.song, this.trailing, this.extent = 72});
  final DiscoverSong song;
  final Widget? trailing;
  final double extent;

  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final text = DiscoverText.of(context);
    final place = song.track == null
        ? null
        : song.manyDiscs && song.disc != null
            ? DiscoverCopy.discTrack(song.disc!, song.track!)
            : DiscoverCopy.track(song.track!);
    return Container(
        decoration: BoxDecoration(
            color: colors.band,
            border:
                Border.symmetric(horizontal: BorderSide(color: colors.line))),
        constraints: BoxConstraints(minHeight: extent),
        child: Row(children: [
          SizedBox.square(dimension: extent, child: DiscoverCover(song.covers)),
          const SizedBox(width: 8),
          Expanded(
              child: Semantics(
                  label: DiscoverCopy.spoken([
                    song.title,
                    song.artist,
                    song.album,
                    place?.toLowerCase(),
                    DiscoverCopy.spokenLength(song.durationMs)
                  ]),
                  excludeSemantics: true,
                  child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(song.title,
                                style: text.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis),
                            if (song.artist != null)
                              Text(song.artist!,
                                  style: text.fact,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis),
                            if (song.album != null || place != null)
                              // The place on the album is never cut. Its
                              // title gives way first.
                              Row(children: [
                                if (song.album != null)
                                  Flexible(
                                      child: Text(song.album!,
                                          style: text.fact,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis)),
                                if (place != null)
                                  Text(song.album == null ? place : ' · $place',
                                      style: text.fact),
                              ]),
                          ])))),
          if (trailing != null) trailing!,
        ]));
  }
}
