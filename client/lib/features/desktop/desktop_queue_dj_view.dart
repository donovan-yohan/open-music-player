import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../core/audio/playback_queue_projection.dart';
import '../../core/audio/playback_session.dart';
import '../../core/engine/macos_signed_queue_transport.dart';
import '../../shared/models/track.dart'
    show TrackArtworkKind, trackArtworkKindFromPayload;
import '../../shared/widgets/song_list_item.dart';
import '../../shared/widgets/track_artwork.dart';
import 'desktop_queue_dj_library.dart';
import 'desktop_queue_dj_tone.dart';
import 'desktop_queue_dj_visit.dart';
import 'desktop_queue_dj_waveform.dart';

/// The existing Queue route's DJ presentation. It borrows physical input only
/// from the already active signed output; mounting creates no MIDI port.
class DesktopQueueDjView extends StatefulWidget {
  const DesktopQueueDjView(
      {super.key,
      required this.visit,
      required this.onRail,
      required this.onList});
  final DesktopQueueDjVisit visit;
  final VoidCallback? onRail;
  final VoidCallback onList;

  @override
  State<DesktopQueueDjView> createState() => _DesktopQueueDjViewState();
}

class _DesktopQueueDjViewState extends State<DesktopQueueDjView>
    with WidgetsBindingObserver {
  static int _nextFLX4Visit = 0;
  int _flx4Visit = ++_nextFLX4Visit;
  Timer? _flx4Timer;
  bool _flx4Reading = false;
  bool _routeCurrent = true;
  ModalRoute<dynamic>? _route;

  bool get _ownsFLX4Route =>
      _route?.isCurrent == true &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  void _publishFLX4Route() =>
      widget.visit.updateFLX4View(this, current: _ownsFLX4Route);

  @override
  void initState() {
    super.initState();
    widget.visit.attachFLX4View(this);
    WidgetsBinding.instance.addObserver(this);
    _flx4Timer = Timer.periodic(const Duration(milliseconds: 32), (_) async {
      if (_flx4Reading || !widget.visit.playback.supportsSignedQueueFLX4) {
        return;
      }
      final inputVisit = _flx4Visit;
      final owner = widget.visit;
      bool active() =>
          mounted &&
          identical(owner, widget.visit) &&
          inputVisit == _flx4Visit &&
          _ownsFLX4Route;
      if (!active()) return;
      _flx4Reading = true;
      try {
        await owner.pollFLX4(inputVisit, active);
      } finally {
        _flx4Reading = false;
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    final current = ModalRoute.isCurrentOf(context) != false;
    if (_routeCurrent != current) {
      _routeCurrent = current;
      _flx4Visit = ++_nextFLX4Visit;
    }
    _publishFLX4Route();
  }

  @override
  void didUpdateWidget(covariant DesktopQueueDjView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.visit, oldWidget.visit)) {
      _flx4Visit = ++_nextFLX4Visit;
      oldWidget.visit.detachFLX4View(this);
      widget.visit.attachFLX4View(this);
      _publishFLX4Route();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _flx4Visit = ++_nextFLX4Visit;
    _publishFLX4Route();
  }

  final _queueSearch = TextEditingController();
  String _query = '';
  bool _library = false;
  int _browserRevision = 0;

  void _selectLibrary(bool value) {
    if (_library == value) return;
    setState(() {
      _library = value;
      ++_browserRevision;
    });
  }

  void _searchQueue(String text) {
    final query = text.toLowerCase().trim();
    if (_query == query) return;
    setState(() {
      _query = query;
      ++_browserRevision;
    });
  }

  @override
  void dispose() {
    widget.visit.detachFLX4View(this);
    WidgetsBinding.instance.removeObserver(this);
    _flx4Timer?.cancel();
    _queueSearch.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visit = widget.visit;
    final theme = Theme.of(context);
    final snapshot = visit.playback.snapshot;
    final a = visit.a, b = visit.b;
    final libraryA = visit.libraryA, libraryB = visit.libraryB;
    final browserRevision = _browserRevision;
    bool queueBrowserCurrent() =>
        mounted &&
        !_library &&
        browserRevision == _browserRevision &&
        identical(widget.visit, visit);
    final libraryBrowser = _library
        ? DesktopQueueDjLibrary(
            active: () =>
                mounted &&
                _library &&
                browserRevision == _browserRevision &&
                identical(widget.visit, visit) &&
                visit.libraryBrowserActive,
            loadA: visit.libraryLoadAction(primary: true),
            loadB: visit.libraryLoadAction(primary: false),
            replaceA: visit.hasDeckA,
            replaceB: visit.hasDeckB)
        : null;
    final current = currentCueFor(snapshot);
    final tracks = snapshot.cues
        .where((cue) =>
            _query.isEmpty ||
            '${cue.mediaItem.title} ${cue.mediaItem.artist ?? ''}'
                .toLowerCase()
                .contains(_query))
        .toList()
      ..sort((a, b) => a.queueIndex.compareTo(b.queueIndex));
    // The canonical snapshot's cues are in play order, including shuffle.
    // Keep that order for Upcoming, separately from physical Queue rows.
    final currentInPlayOrder =
        snapshot.cues.indexWhere((cue) => cue.cueId == current?.cueId);
    final upcoming = currentInPlayOrder < 0
        ? null
        : snapshot.cues.skip(currentInPlayOrder + 1).toList();
    return LayoutBuilder(builder: (context, constraints) {
      final short = MediaQuery.sizeOf(context).height < 800;
      final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
      final consoleWidth = math.max(900.0, constraints.maxWidth);
      final consoleHeight = math.max(575.0, constraints.maxHeight) +
          math.max(0.0, (scale - 1) * 244);
      final deckHeight =
          (short ? 291.0 : 310.0) + math.max(0.0, (scale - 1) * 180);
      final console = SizedBox(
        width: consoleWidth,
        height: consoleHeight,
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _Rule(
              bottom: true,
              child: Row(children: [
                Expanded(
                    child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: _label(
                            'Playback Queue',
                            theme.textTheme.titleLarge
                                ?.copyWith(fontWeight: FontWeight.w700)))),
                if (widget.onRail != null)
                  IconButton(
                      tooltip: 'Toggle DJ sidebar',
                      onPressed: widget.onRail,
                      style: IconButton.styleFrom(
                          minimumSize: const Size(40, 40),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                      icon: const Icon(Icons.view_sidebar_outlined, size: 18)),
                TextButton(
                    key: const ValueKey('queue_dj_return_list'),
                    style: TextButton.styleFrom(
                        minimumSize: const Size(94, 40),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    onPressed: visit.busy ? null : widget.onList,
                    child: const Text('List')),
                const _SelectedCell('DJ', icon: Icons.tune),
              ])),
          _SourceLane(
              slot: DesktopDjSlot.a,
              height: short ? 46 : 57,
              loaded: a != null || libraryA != null,
              uncertain: visit.aUncertain,
              source: visit.waveformSource(DesktopDjSlot.a)),
          _SourceLane(
              slot: DesktopDjSlot.b,
              height: short ? 46 : 57,
              loaded: b != null || libraryB != null,
              uncertain: visit.bUncertain,
              source: visit.waveformSource(DesktopDjSlot.b)),
          _Rule(
              bottom: true,
              child: SizedBox(
                height: deckHeight,
                child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                          child: _DeckPanel(
                              side: 'A',
                              cue: a,
                              library: libraryA,
                              uncertain: visit.aUncertain,
                              playing: visit.aPlaying,
                              toggle: visit.toggleAction(primary: true))),
                      SizedBox(
                          key: const ValueKey('queue_dj_mixer'),
                          width: 264,
                          child: _Mixer(visit: visit)),
                      Expanded(
                          child: _DeckPanel(
                              side: 'B',
                              cue: b,
                              library: libraryB,
                              uncertain: visit.bUncertain,
                              playing: visit.bPlaying,
                              toggle: visit.toggleAction(primary: false))),
                    ]),
              )),
          Expanded(
              child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                      _Rule(
                          bottom: true,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 4),
                            child: Row(children: [
                              Text('Tracks', style: theme.textTheme.titleSmall),
                              const SizedBox(width: 10),
                              _QueuePanelTab('Queue',
                                  selected: !_library,
                                  onPressed: () => _selectLibrary(false)),
                              _QueuePanelTab('Library',
                                  selected: _library,
                                  onPressed: () => _selectLibrary(true)),
                              const Spacer(),
                              if (!_library)
                                SizedBox(
                                    width: 275,
                                    child: TextField(
                                      key: const ValueKey('queue_dj_search'),
                                      controller: _queueSearch,
                                      decoration: const InputDecoration(
                                          isDense: true,
                                          contentPadding:
                                              EdgeInsets.symmetric(vertical: 9),
                                          prefixIcon:
                                              Icon(Icons.search, size: 17),
                                          hintText: 'Search Queue tracks'),
                                      onChanged: _searchQueue,
                                    )),
                            ]),
                          )),
                      if (!_library)
                        _Rule(
                            bottom: true,
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                              child: Row(children: [
                                Expanded(
                                    child: Text('Track',
                                        style: theme.textTheme.labelSmall)),
                                const SizedBox(
                                    width: 48,
                                    child: Center(child: Text('BPM'))),
                                const SizedBox(
                                    width: 57,
                                    child: Center(child: Text('Time'))),
                                const SizedBox(
                                    width: 86,
                                    child: Center(child: Text('Load deck'))),
                              ]),
                            )),
                      if (!visit.ownsDock)
                        _Rule(
                            bottom: true,
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 12),
                              child: Row(children: [
                                Expanded(
                                    child: Text(
                                        visit.notice ??
                                            'Queue playback stays active while you browse.',
                                        style: theme.textTheme.bodySmall)),
                                if (visit.needsLeave)
                                  OutlinedButton(
                                      onPressed: visit.busy
                                          ? null
                                          : () => visit.requestLeave(context),
                                      child: const Text('Release DJ output'))
                                else
                                  FilledButton(
                                      key: const ValueKey('queue_dj_activate'),
                                      onPressed: visit.canActivate
                                          ? visit.activate
                                          : null,
                                      child: Text(visit.busy
                                          ? 'Starting DJ…'
                                          : 'Start DJ')),
                              ]),
                            )),
                      Expanded(
                          child: libraryBrowser ??
                              (tracks.isEmpty
                                  ? const Center(
                                      child: Text('No matching Queue tracks'))
                                  : ListView.builder(
                                      key: const PageStorageKey(
                                          'queue_dj_tracks'),
                                      primary: false,
                                      itemCount: tracks.length,
                                      itemBuilder: (context, index) {
                                        final cue = tracks[index];
                                        return SongListItem(
                                          key: ValueKey(cue.queueItemId),
                                          fullRowArtwork: true,
                                          leading: TrackArtwork(
                                              url: cue.mediaItem.artUri
                                                  ?.toString(),
                                              kind: trackArtworkKindFromPayload(
                                                      cue.mediaItem.extras) ??
                                                  TrackArtworkKind.none,
                                              width: null,
                                              height: null,
                                              borderRadius: BorderRadius.zero),
                                          title: _label(cue.mediaItem.title),
                                          subtitle: _artist(cue),
                                          trailing: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                SizedBox(
                                                    width: 48,
                                                    child: Center(
                                                        child: _bpm(
                                                            context, cue))),
                                                SizedBox(
                                                    width: 57,
                                                    child: Center(
                                                        child: _time(
                                                            context, cue))),
                                                _LoadCell(
                                                    side: 'A',
                                                    replacing: visit.hasDeckA,
                                                    cue: cue,
                                                    assigned: a?.queueItemId ==
                                                        cue.queueItemId,
                                                    load: visit.queueLoadAction(
                                                        cue,
                                                        primary: true,
                                                        browserCurrent:
                                                            queueBrowserCurrent)),
                                                const SizedBox(width: 6),
                                                _LoadCell(
                                                    side: 'B',
                                                    cue: cue,
                                                    replacing: visit.hasDeckB,
                                                    assigned: b?.queueItemId ==
                                                        cue.queueItemId,
                                                    load: visit.queueLoadAction(
                                                        cue,
                                                        primary: false,
                                                        browserCurrent:
                                                            queueBrowserCurrent)),
                                              ]),
                                        );
                                      },
                                    ))),
                    ])),
                SizedBox(
                  width: short ? 274 : 315,
                  child: _QueuePanel(visit: visit, upcoming: upcoming),
                ),
              ])),
        ]),
      );
      return Material(
          color: theme.scaffoldBackgroundColor,
          child: consoleWidth > constraints.maxWidth ||
                  consoleHeight > constraints.maxHeight
              ? SingleChildScrollView(
                  primary: false,
                  child: SingleChildScrollView(
                      primary: false,
                      scrollDirection: Axis.horizontal,
                      child: console))
              : console);
    });
  }
}

class _QueuePanel extends StatelessWidget {
  const _QueuePanel({required this.visit, required this.upcoming});
  final DesktopQueueDjVisit visit;
  final List<PlaybackCue>? upcoming;

  @override
  Widget build(BuildContext context) => macosSignedQueuePlayedEnabled
      ? ValueListenableBuilder<bool>(
          valueListenable: visit.queuePanelShowsPlayed,
          builder: (context, showPlayed, _) => _buildPanel(context, showPlayed),
        )
      : _buildPanel(context, false);

  Widget _buildPanel(BuildContext context, bool showPlayed) {
    final theme = Theme.of(context);
    final upcoming = this.upcoming;
    return _Rule(
      key: const ValueKey('queue_dj_panel'),
      left: true,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _Rule(
          bottom: true,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(children: [
              Expanded(child: _label('Queue', theme.textTheme.titleSmall)),
              if (macosSignedQueuePlayedEnabled) ...[
                _QueuePanelTab('Upcoming',
                    selected: !showPlayed,
                    onPressed: () => visit.selectQueuePanel(played: false)),
                _QueuePanelTab('Played',
                    selected: showPlayed,
                    onPressed: () => visit.selectQueuePanel(played: true)),
              ] else ...[
                const _SelectedCell('Upcoming'),
                const TextButton(onPressed: null, child: Text('Played')),
              ],
            ]),
          ),
        ),
        Expanded(
          child: showPlayed
              ? ListenableBuilder(
                  listenable: visit.playedChanges,
                  builder: (context, _) {
                    final current = visit.playedRows;
                    if (current == null || current.cues.isEmpty) {
                      return const Center(child: Text('No played tracks'));
                    }
                    return ListView.builder(
                      key: ValueKey(('played', current.incarnation)),
                      primary: false,
                      itemCount: current.cues.length,
                      itemBuilder: (context, index) {
                        final cue = current.cues[index];
                        return _QueuePanelRow(
                          key: ValueKey(
                              ('played', current.incarnation, cue.queueItemId)),
                          cue: cue,
                        );
                      },
                    );
                  },
                )
              : upcoming == null || upcoming.isEmpty
                  ? Center(
                      child: Text(upcoming == null
                          ? 'Upcoming unavailable'
                          : 'No upcoming tracks'))
                  : ListView.builder(
                      key: const PageStorageKey('queue_dj_upcoming'),
                      primary: false,
                      itemCount: upcoming.length,
                      itemBuilder: (context, index) => _QueuePanelRow(
                        cue: upcoming[index],
                        upcomingNumber: index + 1,
                      ),
                    ),
        ),
      ]),
    );
  }
}

class _QueuePanelTab extends StatelessWidget {
  const _QueuePanelTab(this.label,
      {required this.selected, required this.onPressed});
  final String label;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return MergeSemantics(
      child: Semantics(
        selected: selected,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            border: selected
                ? Border(bottom: BorderSide(color: colors.primary, width: 2))
                : null,
          ),
          child: TextButton(
            onPressed: onPressed,
            style: ButtonStyle(
              foregroundColor: WidgetStatePropertyAll(colors.onSurface),
              backgroundColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.pressed) ||
                    states.contains(WidgetState.hovered)) {
                  return colors.surfaceContainerHighest;
                }
                return selected ? colors.surfaceContainerHigh : colors.surface;
              }),
              side: WidgetStateProperty.resolveWith((states) => BorderSide(
                    color: states.contains(WidgetState.focused)
                        ? colors.secondary
                        : colors.outlineVariant,
                  )),
              minimumSize: const WidgetStatePropertyAll(Size(0, 36)),
              padding: const WidgetStatePropertyAll(
                  EdgeInsets.symmetric(horizontal: 9, vertical: 6)),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: const WidgetStatePropertyAll(RoundedRectangleBorder()),
              textStyle: WidgetStatePropertyAll(theme.textTheme.labelMedium),
            ),
            child: Text(label),
          ),
        ),
      ),
    );
  }
}

class _QueuePanelRow extends StatelessWidget {
  const _QueuePanelRow({super.key, required this.cue, this.upcomingNumber});
  final PlaybackCue cue;
  final int? upcomingNumber;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return _Rule(
      bottom: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(children: [
          if (upcomingNumber case final number?)
            SizedBox(
                width: 30,
                child: Text('$number'.padLeft(2, '0'),
                    style: theme.textTheme.labelSmall)),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(
                  cue.mediaItem.title,
                  upcomingNumber == null
                      ? theme.textTheme.titleSmall
                          ?.copyWith(color: theme.colorScheme.onSurface)
                      : theme.textTheme.titleSmall),
              if (_artist(cue) case final artist?) artist,
            ]),
          ),
          _time(context, cue),
        ]),
      ),
    );
  }
}

class _SourceLane extends StatelessWidget {
  const _SourceLane(
      {required this.slot,
      required this.height,
      required this.loaded,
      required this.uncertain,
      required this.source});
  final DesktopDjSlot slot;
  final double height;
  final bool loaded, uncertain;
  final DesktopDjSourceSnapshot? source;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final side = slot.name.toUpperCase();
    return _Rule(
      key: ValueKey('queue_dj_lane_$side'),
      bottom: true,
      child: SizedBox(
          height: height,
          child: Row(children: [
            SizedBox(
                width: 40,
                child: _Rule(
                    right: true,
                    child: ColoredBox(
                        color: theme.colorScheme.surfaceContainerLow,
                        child: Center(
                            child: Text(side,
                                style: theme.textTheme.labelLarge))))),
            Expanded(
                child: DesktopDjSourcePlot(
              slot: slot,
              source: source,
              placeholder: Stack(alignment: Alignment.centerLeft, children: [
                Divider(height: 1, color: theme.colorScheme.outlineVariant),
                Padding(
                    padding: const EdgeInsets.only(left: 12),
                    child: ColoredBox(
                        color: theme.scaffoldBackgroundColor,
                        child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Text(
                                uncertain
                                    ? 'Assignment unavailable'
                                    : loaded
                                        ? 'Waveform unavailable'
                                        : 'No track loaded',
                                style: theme.textTheme.bodySmall?.copyWith(
                                    color:
                                        theme.colorScheme.onSurfaceVariant))))),
              ]),
            )),
          ])),
    );
  }
}

class _DeckPanel extends StatelessWidget {
  const _DeckPanel(
      {required this.side,
      required this.cue,
      this.library,
      required this.uncertain,
      required this.playing,
      required this.toggle});
  final String side;
  final PlaybackCue? cue;
  final ({String title, String? artist, bool pausedAtStart})? library;
  final bool uncertain, playing;
  final VoidCallback? toggle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final left = side == 'A';
    final tempo =
        Column(mainAxisAlignment: MainAxisAlignment.center, children: [
      Text('TEMPO', style: theme.textTheme.labelSmall),
      SizedBox(
          height: 103, child: VerticalDivider(color: colors.outlineVariant)),
      const Text('—'),
    ]);
    final jog = Column(mainAxisAlignment: MainAxisAlignment.center, children: [
      Expanded(
          child: Center(
              child: AspectRatio(
                  aspectRatio: 1,
                  child: DecoratedBox(
                      decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: colors.surface,
                          border: Border.all(color: colors.outlineVariant)),
                      child: Center(
                          child: Text(side,
                              style: theme.textTheme.headlineSmall?.copyWith(
                                  color: colors.onSurfaceVariant))))))),
      Text('JOG UNAVAILABLE',
          style: theme.textTheme.labelSmall, textAlign: TextAlign.center),
    ]);
    final controls = Column(
        mainAxisAlignment: MainAxisAlignment.end,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Loop', style: theme.textTheme.labelSmall),
          const _DisabledCells(['IN', 'OUT', '4 BEAT', 'EXIT']),
          Text('Hot cue', style: theme.textTheme.labelSmall),
          const _DisabledCells(['1', '2', '3', '4']),
          const _DisabledCells(['5', '6', '7', '8']),
          Row(children: [
            IconButton.filled(
                key: ValueKey('queue_dj_play_$side'),
                tooltip: '${playing ? 'Pause' : 'Play'} Deck $side',
                onPressed: toggle,
                isSelected: playing,
                icon: Icon(playing ? Icons.pause : Icons.play_arrow)),
            const SizedBox(width: 4),
            const Expanded(child: _DisabledCells(['CUE', 'Mix in'])),
          ]),
        ]);
    return ColoredBox(
        color: colors.surfaceContainerLow,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              SizedBox.square(
                  dimension: 34,
                  child: DecoratedBox(
                      decoration: BoxDecoration(
                          border: Border.all(color: colors.outline)),
                      child: Center(child: Text(side)))),
              const SizedBox(width: 8),
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    _label(
                        cue?.mediaItem.title ??
                            library?.title ??
                            (uncertain ? 'Deck unavailable' : 'Empty deck'),
                        theme.textTheme.titleMedium),
                    if (library
                        case (
                          title: _,
                          artist: final String artist,
                          pausedAtStart: _
                        ))
                      _label(artist, theme.textTheme.bodySmall)
                    else if (cue == null && library == null)
                      _label(
                          uncertain ? 'Load not confirmed' : 'Load from Tracks',
                          theme.textTheme.bodySmall)
                    else if ((cue == null ? null : _artist(cue!))
                        case final artist?)
                      artist,
                  ])),
              if (library?.pausedAtStart == true)
                Text('0:00.0',
                    key:
                        ValueKey('queue_dj_library_${side.toLowerCase()}_zero'),
                    style: theme.textTheme.titleMedium
                        ?.copyWith(fontFamily: 'IBM Plex Mono'))
              else
                Tooltip(
                    message: 'Live source clock unavailable',
                    child: Text('—:—',
                        style: theme.textTheme.titleMedium
                            ?.copyWith(fontFamily: 'IBM Plex Mono'))),
            ]),
            const SizedBox(height: 6),
            SizedBox(
                height: 25,
                child: DecoratedBox(
                    decoration: BoxDecoration(
                        color: colors.surface,
                        border: Border.all(color: colors.outlineVariant)),
                    child: Center(
                        child:
                            Divider(height: 1, color: colors.outlineVariant)))),
            Expanded(
                child: Row(children: [
              if (left) SizedBox(width: 50, child: tempo),
              if (!left) SizedBox(width: 176, child: controls),
              Expanded(
                  child: Padding(
                      padding: const EdgeInsets.fromLTRB(8, 12, 8, 8),
                      child: jog)),
              if (left) SizedBox(width: 176, child: controls),
              if (!left) SizedBox(width: 50, child: tempo),
            ])),
          ]),
        ));
  }
}

class _Mixer extends StatelessWidget {
  const _Mixer({required this.visit});
  final DesktopQueueDjVisit visit;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final ack = visit.appliedMix;
    return _Rule(
        left: true,
        right: true,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(children: [
            Row(children: [
              Expanded(
                  child: Text('Mixer',
                      style: Theme.of(context).textTheme.titleSmall)),
              const OutlinedButton(onPressed: null, child: Text('Smart Stems')),
            ]),
            Expanded(
                child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                  const Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [Text('A'), Text('Channel'), Text('B')]),
                  const SizedBox(height: 4),
                  DesktopQueueDjEq(visit: visit),
                  for (final control in [
                    'Gain',
                    'Filter',
                    'Headphones',
                    'Level'
                  ])
                    if (control == 'Filter')
                      DesktopQueueDjFilterRow(visit: visit)
                    else
                      Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Row(children: [
                            Expanded(
                                child: Icon(Icons.horizontal_rule,
                                    size: 16, color: colors.outlineVariant)),
                            Text(control,
                                style: Theme.of(context).textTheme.bodySmall),
                            Expanded(
                              child: Icon(Icons.horizontal_rule,
                                  key: control == 'Headphones'
                                      ? const ValueKey(
                                          'queue_dj_headphone_B_unavailable')
                                      : null,
                                  size: 16,
                                  color: colors.outlineVariant),
                            ),
                          ])),
                ])),
            if (ack != null)
              Text('Crossfader • ${(ack * 100).round()}% B applied',
                  key: const ValueKey('queue_dj_mix_ack'),
                  style: Theme.of(context).textTheme.labelSmall)
            else
              Text('Crossfader', style: Theme.of(context).textTheme.labelSmall),
            Row(children: [
              IconButton(
                  key: const ValueKey('queue_dj_mix_A'),
                  tooltip: 'Set crossfader to A',
                  onPressed: switch (visit.captureMix()) {
                    final mix? => () => mix.commit(0),
                    null => null,
                  },
                  icon: const Text('A')),
              Expanded(child: _CrossfaderTrack(visit: visit)),
              IconButton(
                  key: const ValueKey('queue_dj_mix_B'),
                  tooltip: 'Set crossfader to B',
                  onPressed: switch (visit.captureMix()) {
                    final mix? => () => mix.commit(1),
                    null => null,
                  },
                  icon: const Text('B')),
            ]),
          ]),
        ));
  }
}

/// A completed contact submits one value. Cancellation, a second contact, or
/// a command/leave boundary retires the draft without sending a mixer request.
class _CrossfaderTrack extends StatefulWidget {
  const _CrossfaderTrack({required this.visit});
  final DesktopQueueDjVisit visit;
  @override
  State<_CrossfaderTrack> createState() => _CrossfaderTrackState();
}

class _CrossfaderTrackState extends State<_CrossfaderTrack> {
  final _downPointers = <int>{};
  int? _pointer;
  double? _draft;
  DesktopQueueDjMixInput? _mix;
  void _clearDraft() => setState(() {
        _pointer = null;
        _draft = null;
        _mix = null;
      });

  @override
  Widget build(BuildContext context) {
    final visit = widget.visit;
    final colors = Theme.of(context).colorScheme;
    final ack = visit.appliedMix;
    final draft = _mix?.isCurrent() == true ? _draft : null;
    final value = draft ?? ack;
    return Semantics(
      label: 'Crossfader',
      value: ack == null
          ? 'Position unavailable'
          : '${(ack * 100).round()}% B applied',
      child: LayoutBuilder(builder: (context, constraints) {
        const thumbWidth = 10.0;
        final range = constraints.maxWidth - thumbWidth;
        double at(PointerEvent event) =>
            ((event.localPosition.dx - thumbWidth / 2) / range).clamp(0.0, 1.0);
        return MouseRegion(
          cursor: visit.canMix ? SystemMouseCursors.click : MouseCursor.defer,
          child: Listener(
            key: const ValueKey('queue_dj_mix_track'),
            behavior: HitTestBehavior.opaque,
            onPointerDown: (event) {
              if (!_downPointers.add(event.pointer)) return;
              if (_downPointers.length > 1) {
                // Retire the draft but retain every down contact. Only a
                // press after the whole overlapping group ends can start one.
                if (_pointer != null) _clearDraft();
                return;
              }
              final mix = visit.captureMix();
              if (mix == null ||
                  event.buttons != kPrimaryButton ||
                  range <= 0) {
                return;
              }
              setState(() {
                _pointer = event.pointer;
                _draft = at(event);
                _mix = mix;
              });
            },
            onPointerMove: (event) {
              if (event.pointer == _pointer && _mix?.isCurrent() == true) {
                setState(() => _draft = at(event));
              }
            },
            onPointerCancel: (event) {
              _downPointers.remove(event.pointer);
              if (event.pointer == _pointer) _clearDraft();
            },
            onPointerUp: (event) {
              _downPointers.remove(event.pointer);
              if (event.pointer != _pointer) return;
              final mix = _mix;
              _clearDraft();
              mix?.commit(at(event));
            },
            child: SizedBox(
                height: 40,
                child: Stack(alignment: Alignment.center, children: [
                  SizedBox(
                      width: range,
                      height: 4,
                      child: ColoredBox(color: colors.outlineVariant)),
                  if (value != null)
                    Positioned(
                        left: value * range,
                        child: SizedBox(
                            width: thumbWidth,
                            height: 16,
                            child: ColoredBox(
                                color: draft == null
                                    ? colors.onSurface
                                    : colors.secondary))),
                ])),
          ),
        );
      }),
    );
  }
}

class _LoadCell extends StatelessWidget {
  const _LoadCell(
      {required this.side,
      required this.cue,
      required this.assigned,
      this.replacing = false,
      required this.load});
  final String side;
  final PlaybackCue cue;
  final bool assigned, replacing;
  final VoidCallback? load;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: assigned
          ? 'Deck $side: ${cue.mediaItem.title}'
          : '${replacing ? 'Replace' : 'Load'} Deck $side: ${cue.mediaItem.title}',
      child: OutlinedButton(
        key: ValueKey('queue_dj_load_${side}_${cue.queueItemId}'),
        onPressed: load,
        style: OutlinedButton.styleFrom(
            fixedSize: const Size(40, 40),
            minimumSize: const Size(40, 40),
            padding: EdgeInsets.zero,
            side: assigned
                ? BorderSide(color: colors.primary)
                : BorderSide(color: colors.outlineVariant)),
        child: Text(side,
            key: assigned
                ? ValueKey('queue_dj_assignment_${side}_${cue.queueItemId}')
                : null,
            style: assigned ? TextStyle(color: colors.primary) : null),
      ),
    );
  }
}

class _DisabledCells extends StatelessWidget {
  const _DisabledCells(this.labels);
  final List<String> labels;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(children: [
      for (final label in labels)
        Expanded(
            child: Container(
          height: 34,
          margin: const EdgeInsets.fromLTRB(0, 1, 3, 1),
          decoration: BoxDecoration(
              border: Border.all(color: theme.colorScheme.outlineVariant)),
          child: Center(
              child: Text(label,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: theme.disabledColor))),
        )),
    ]);
  }
}

class _SelectedCell extends StatelessWidget {
  const _SelectedCell(this.label, {this.icon});
  final String label;
  final IconData? icon;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
        selected: true,
        child: ColoredBox(
          color: colors.primary,
          child: Padding(
            padding: EdgeInsets.symmetric(
                horizontal: icon == null ? 10 : 28, vertical: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (icon != null) ...[
                Icon(icon, size: 16, color: colors.onPrimary),
                const SizedBox(width: 8)
              ],
              Text(label,
                  style: theme.textTheme.labelMedium
                      ?.copyWith(color: colors.onPrimary)),
            ]),
          ),
        ));
  }
}

class _Rule extends StatelessWidget {
  const _Rule(
      {super.key,
      this.left = false,
      this.right = false,
      this.bottom = false,
      required this.child});
  final bool left, right, bottom;
  final Widget child;
  @override
  Widget build(BuildContext context) {
    final rule =
        BorderSide(color: Theme.of(context).colorScheme.outlineVariant);
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
          border: Border(
              left: left ? rule : BorderSide.none,
              right: right ? rule : BorderSide.none,
              bottom: bottom ? rule : BorderSide.none)),
      child: child,
    );
  }
}

Text _label(String text, [TextStyle? style]) =>
    Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
Text? _artist(PlaybackCue cue) => switch (cue.mediaItem.artist) {
      final artist? when artist.isNotEmpty => _label(artist),
      _ => null,
    };
Widget _time(BuildContext context, PlaybackCue cue) {
  final seconds = cue.sourceDuration.inSeconds;
  String pad(int value) => value.toString().padLeft(2, '0');
  final clock = seconds <= 0
      ? '—'
      : seconds < 3600
          ? '${seconds ~/ 60}:${pad(seconds % 60)}'
          : '${pad(seconds ~/ 3600)}:${pad(seconds ~/ 60 % 60)}:${pad(seconds % 60)}';
  return Text(clock,
      style: Theme.of(context)
          .textTheme
          .labelSmall
          ?.copyWith(fontFamily: 'IBM Plex Mono'));
}

Widget _bpm(BuildContext context, PlaybackCue cue) {
  final bpm = cue.tempo.nativeBpm;
  return Text(
      bpm != null && bpm.isFinite && bpm > 0 ? bpm.toStringAsFixed(1) : '—',
      style: Theme.of(context)
          .textTheme
          .labelSmall
          ?.copyWith(fontFamily: 'IBM Plex Mono'));
}
