import 'dart:async';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:just_audio/just_audio.dart' show LoopMode;
import 'package:provider/provider.dart';

import '../../core/audio/playback_session.dart';
import '../../core/audio/playback_media_item_source.dart';
import '../discovery/catalog_transport_actions.dart';
import '../../core/audio/playback_state.dart';
import '../../core/audio/player_presentation.dart';
import '../../core/commands/app_command.dart';
import '../../core/commands/command_registry.dart';
import '../../shared/widgets/playback_resume_feedback.dart';
import '../player/widgets/radio_waiting.dart';
import 'desktop_motion.dart';
import 'desktop_queue_dj_visit.dart';

/// A view of the canonical listening owner, not a second player/controller.
class DesktopTransport extends StatelessWidget {
  const DesktopTransport({
    super.key,
    this.playAlongToggle,
    this.scrub,
    this.captureScrubSource,
    this.seekFocus,
    this.primaryFocus,
    this.dj,
    this.blockOrdinaryInput = false,
  });

  final Widget? playAlongToggle;
  final DesktopTransportScrub? scrub;
  final ActivePlayAlongSource? Function()? captureScrubSource;
  final FocusNode? seekFocus;
  final FocusNode? primaryFocus;
  final DesktopQueueDjVisit? dj;
  final bool blockOrdinaryInput;

  @override
  Widget build(BuildContext context) {
    final signed = dj;
    if (signed != null) return _djChrome(context, signed);
    final ordinary = Selector<PlaybackState, _TransportChrome>(
      selector: (_, playback) =>
          _TransportChrome(playback.snapshot, playback.isResolvingSignedUrl),
      builder: (context, data, _) {
        final presentation = data.presentation;
        final pending = data.pending;
        final item = pending ? null : data.item;
        final temporary = catalogAudioForItem(item) != null;
        final colors = Theme.of(context).colorScheme;
        return Material(
          key: const ValueKey('soundq_desktop_transport'),
          color: colors.surfaceContainerLow,
          child: SafeArea(
            top: false,
            child: LayoutBuilder(
              builder: (context, constraints) {
                // Equal structural rails keep playback on the physical window
                // midpoint regardless of metadata or numeric readout lengths.
                final centerWidth =
                    (constraints.maxWidth * .5).clamp(480.0, 560.0);
                return CustomPaint(
                  key: const ValueKey('soundq_desktop_transport_grid'),
                  foregroundPainter: _TransportGrid(
                    railWidth: (constraints.maxWidth - centerWidth) / 2,
                    color: colors.outlineVariant,
                  ),
                  child: IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: Align(
                            key: const ValueKey('soundq_desktop_identity_cell'),
                            alignment: Alignment.centerLeft,
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 16),
                              child: ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxWidth: 280),
                                child: AnimatedSwitcher(
                                  key: const ValueKey(
                                      'soundq_desktop_track_switch'),
                                  duration: desktopMotionDuration(context, 180),
                                  switchInCurve: Curves.easeOutCubic,
                                  switchOutCurve: Curves.easeInCubic,
                                  transitionBuilder: desktopTrackTransition,
                                  child: _TrackIdentity(
                                    key: ValueKey(
                                        (data.occurrence, item?.id, pending)),
                                    item: item,
                                    label: pending
                                        ? (data.resolving
                                            ? 'Starting playback…'
                                            : presentation.label)
                                        : temporary &&
                                                item?.extras?[
                                                        'discoveryRadio'] ==
                                                    true
                                            ? 'Discovery radio'
                                            : presentation.label,
                                    pending: pending,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        SizedBox(
                          width: centerWidth,
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                key: const ValueKey(
                                    'soundq_desktop_command_row'),
                                height: 48,
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    if (!temporary)
                                      const _TransportCommand(
                                          id: CommandId.toggleShuffle,
                                          tooltip: 'Toggle shuffle'),
                                    const _TransportCommand(
                                        id: CommandId.previous,
                                        tooltip: 'Previous'),
                                    if (pending)
                                      IconButton(
                                        tooltip: 'Cancel playback',
                                        focusNode: primaryFocus,
                                        style: _transportCellStyle(context),
                                        iconSize: 24,
                                        onPressed: () => cancelRadio(context,
                                            context.read<PlaybackState>()),
                                        icon: const Icon(Icons.close),
                                      )
                                    else
                                      _TransportCommand(
                                        id: presentation ==
                                                PlayerPresentation.ended
                                            ? CommandId.play
                                            : CommandId.playPauseToggle,
                                        tooltip: presentation.actionLabel,
                                        icon: data.playing
                                            ? Icons.pause
                                            : Icons.play_arrow,
                                        primary: true,
                                        focusNode: primaryFocus,
                                      ),
                                    const _TransportCommand(
                                        id: CommandId.next, tooltip: 'Next'),
                                    if (!temporary)
                                      const _TransportCommand(
                                          id: CommandId.cycleRepeat,
                                          tooltip: 'Cycle repeat mode'),
                                  ],
                                ),
                              ),
                              ConstrainedBox(
                                key: const ValueKey('soundq_desktop_seek_cell'),
                                constraints:
                                    const BoxConstraints(minHeight: 52),
                                child: _DesktopSeekBar(
                                  sharedScrub: scrub,
                                  captureSource: captureScrubSource,
                                  focusNode: seekFocus,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Expanded(
                          child: Align(
                            key: const ValueKey('soundq_desktop_queue_cell'),
                            alignment: Alignment.centerRight,
                            child:
                                Row(mainAxisSize: MainAxisSize.min, children: [
                              if (temporary)
                                CatalogTransportActions(
                                    item: item!,
                                    showLike: constraints.maxWidth >= 960)
                              else ...[
                                if (item != null)
                                  SavedSongDiscoveryRadio(
                                      key: ObjectKey(item), item: item),
                                if (playAlongToggle != null) playAlongToggle!,
                              ],
                              IconButton(
                                tooltip: 'Open queue',
                                style: _transportCellStyle(context,
                                    leading: playAlongToggle == null),
                                iconSize: 24,
                                onPressed: () => context.go('/queue'),
                                icon: const Icon(Icons.queue_music),
                              ),
                            ]),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
    if (!blockOrdinaryInput) return ordinary;
    return ExcludeFocus(child: IgnorePointer(child: ordinary));
  }

  Widget _djChrome(BuildContext context, DesktopQueueDjVisit visit) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      key: const ValueKey('queue_dj_dock'),
      color: colors.surfaceContainerLow,
      child: SafeArea(
          top: false,
          child: LayoutBuilder(builder: (context, constraints) {
            final width = constraints.maxWidth;
            final centerWidth = width >= 1100 ? 560.0 : width * .32;
            final height =
                MediaQuery.sizeOf(context).height < 800 ? 76.0 : 100.0;
            final item = visit.parked?.mediaItem;
            final commands = Wrap(
                spacing: 8,
                runSpacing: 4,
                alignment: WrapAlignment.end,
                children: [
                  OutlinedButton.icon(
                      onPressed: visit.structureBusy
                          ? null
                          : () => visit.requestLeave(context),
                      icon: const Icon(Icons.logout, size: 16),
                      label: const Text('Leave DJ')),
                  RepaintBoundary(
                    child: ListenableBuilder(
                      listenable: visit.continueChanges,
                      builder: (context, _) => FilledButton.icon(
                        key: const ValueKey('queue_dj_continue'),
                        onPressed: visit.continueAction,
                        icon: const Icon(Icons.play_arrow_outlined, size: 16),
                        label: const Text('Continue Queue'),
                      ),
                    ),
                  ),
                ]);
            final status = Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    const Icon(Icons.lock_outline, size: 16),
                    const SizedBox(width: 6),
                    Flexible(
                        child: Text('Queue paused in DJ',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.labelLarge
                                ?.copyWith(color: colors.onSurface))),
                  ]),
                  const SizedBox(height: 5),
                  RepaintBoundary(
                    child: ListenableBuilder(
                      listenable: visit.mixerNoticeChanges,
                      builder: (context, _) => Text(
                          visit.notice ?? 'Parked position unavailable',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: colors.onSurfaceVariant)),
                    ),
                  ),
                ]);
            if (width < 870) {
              return Padding(
                  padding: const EdgeInsets.all(8),
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [status, commands]));
            }
            return CustomPaint(
              foregroundPainter: _TransportGrid(
                  railWidth: (width - centerWidth) / 2,
                  color: colors.outlineVariant),
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: height),
                child: Row(children: [
                  Expanded(
                      child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: _TrackIdentity(
                              item: item, label: 'Queue', pending: false))),
                  SizedBox(width: centerWidth, child: status),
                  Expanded(
                      child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: commands)),
                ]),
              ),
            );
          })),
    );
  }
}

class DesktopPlayAlongToggle extends StatelessWidget {
  const DesktopPlayAlongToggle({
    super.key,
    required this.focusNode,
    required this.selected,
    required this.onPressed,
  });

  final FocusNode focusNode;
  final bool selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: 'Play Along',
        focusNode: focusNode,
        style: _transportCellStyle(context, leading: true),
        iconSize: 24,
        isSelected: selected,
        onPressed: onPressed,
        icon: const Icon(Icons.lyrics_outlined),
      );
}

/// Paint-only one-pixel junctions do not steal layout pixels from native targets.
class _TransportGrid extends CustomPainter {
  const _TransportGrid({required this.railWidth, required this.color});
  final double railWidth;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    canvas.drawLine(const Offset(0, .5), Offset(size.width, .5), paint);
    for (final x in [railWidth, size.width - railWidth]) {
      canvas.drawLine(Offset(x + .5, 0), Offset(x + .5, size.height), paint);
    }
    final rowTop = (size.height - 100) / 2;
    canvas.drawLine(Offset(railWidth, rowTop + 48.5),
        Offset(size.width - railWidth, rowTop + 48.5), paint);
  }

  @override
  bool shouldRepaint(_TransportGrid oldDelegate) =>
      oldDelegate.railWidth != railWidth || oldDelegate.color != color;
}

/// Only semantic chrome changes participate in equality. Never retain an
/// entire position-bearing snapshot in a Selector's comparison key.
class _TransportChrome {
  _TransportChrome(PlaybackSnapshot snapshot, this.resolving)
      : item = snapshot.currentMediaItem,
        occurrence = snapshot.currentCueId,
        presentation = PlayerPresentation.fromSnapshot(snapshot),
        playing = snapshot.playing;

  final MediaItem? item;
  final String? occurrence;
  final PlayerPresentation presentation;
  final bool playing;
  final bool resolving;
  bool get pending => resolving || presentation == PlayerPresentation.waiting;

  @override
  bool operator ==(Object other) =>
      other is _TransportChrome &&
      other.occurrence == occurrence &&
      other.presentation == presentation &&
      other.playing == playing &&
      other.resolving == resolving &&
      identical(catalogAudioForItem(other.item), catalogAudioForItem(item)) &&
      other.item?.id == item?.id &&
      other.item?.title == item?.title &&
      other.item?.artist == item?.artist &&
      other.item?.artUri == item?.artUri;
  @override
  int get hashCode => Object.hash(
        occurrence,
        presentation,
        playing,
        resolving,
        item?.id,
        item?.title,
        item?.artist,
        item?.artUri,
      );
}

class _TrackIdentity extends StatefulWidget {
  const _TrackIdentity({
    super.key,
    required this.item,
    required this.label,
    required this.pending,
  });
  final MediaItem? item;
  final String label;
  final bool pending;

  @override
  State<_TrackIdentity> createState() => _TrackIdentityState();
}

class _TrackIdentityState extends State<_TrackIdentity> {
  final _titleTooltip = GlobalKey<TooltipState>();
  bool _focused = false;

  void _revealFocusedTitle() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _focused) {
        _titleTooltip.currentState?.ensureTooltipVisible();
      }
    });
  }

  void _onFocusChange(bool focused) {
    _focused = focused;
    Tooltip.dismissAllToolTips();
    if (focused) _revealFocusedTitle();
  }

  MediaItem? get item => widget.item;
  String get label => widget.label;
  bool get pending => widget.pending;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: 'Open now playing',
      child: InkWell(
        onTap: () => context.push('/player'),
        onFocusChange: _onFocusChange,
        onHover: (hovered) {
          if (!hovered && _focused) _revealFocusedTitle();
        },
        borderRadius: BorderRadius.zero,
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.zero,
                child: SizedBox(
                  width: 48,
                  height: 48,
                  child: item?.artUri != null
                      ? Image.network(
                          item!.artUri.toString(),
                          fit: BoxFit.cover,
                          cacheWidth: 96,
                          cacheHeight: 96,
                          errorBuilder: (_, __, ___) => _placeholder(colors),
                        )
                      : _placeholder(colors),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Tooltip(
                  key: _titleTooltip,
                  message: [
                    if (pending ||
                        item == null ||
                        label == 'Queue ended' ||
                        label == 'Discovery radio')
                      label,
                    if (item != null) ...[
                      item!.title,
                      item!.artist ?? 'Unknown Artist',
                    ],
                  ].join('\n'),
                  // Text already supplies the unabridged accessible metadata;
                  // the outer action tooltip supplies its navigation context.
                  excludeFromSemantics: true,
                  preferBelow: false,
                  verticalOffset: 96,
                  constraints: BoxConstraints(
                    maxWidth: (MediaQuery.sizeOf(context).width - 32)
                        .clamp(0.0, 480.0),
                  ),
                  child: MouseRegion(
                    onExit: (_) {
                      if (_focused) _revealFocusedTitle();
                    },
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (pending ||
                            item == null ||
                            label == 'Queue ended' ||
                            label == 'Discovery radio')
                          Semantics(
                            liveRegion: pending,
                            child: Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        if (item != null) ...[
                          Text(
                            item!.title,
                            key: const ValueKey('soundq_desktop_track_title'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            item!.artist ?? 'Unknown Artist',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style:
                                Theme.of(context).textTheme.bodySmall?.copyWith(
                                      color: colors.onSurfaceVariant,
                                    ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _placeholder(ColorScheme colors) => ColoredBox(
        color: colors.surfaceContainerHighest,
        child: Icon(
          pending ? Icons.hourglass_top : Icons.music_note,
          color: colors.onSurfaceVariant,
        ),
      );
}

class _TransportCellBorder extends OutlinedBorder {
  const _TransportCellBorder({super.side, required this.leading});
  final bool leading;

  @override
  _TransportCellBorder copyWith({BorderSide? side}) =>
      _TransportCellBorder(side: side ?? this.side, leading: leading);
  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.zero;
  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) =>
      Path()..addRect(rect);
  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) =>
      Path()..addRect(rect.deflate(side.width));
  @override
  ShapeBorder scale(double t) => copyWith(side: side.scale(t));
  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    if (side.style == BorderStyle.none || side.width == 0) return;
    final w = side.width;
    final path = Path()
      ..addRect(Rect.fromLTWH(rect.left, rect.top, rect.width, w))
      ..addRect(Rect.fromLTWH(rect.left, rect.bottom - w, rect.width, w))
      ..addRect(Rect.fromLTWH(rect.right - w, rect.top, w, rect.height));
    if (leading) {
      path.addRect(Rect.fromLTWH(rect.left, rect.top, w, rect.height));
    }
    canvas.drawPath(path, Paint()..color = side.color);
  }
}

// Geometry belongs to the operating console; interaction colors stay in the
// shared native button theme so hover/focus/press resolve as one family.
ButtonStyle _transportCellStyle(BuildContext context,
    {bool primary = false, bool leading = false}) {
  final theme = Theme.of(context);
  return ButtonStyle(
    shape: WidgetStatePropertyAll(_TransportCellBorder(leading: leading)),
    fixedSize: const WidgetStatePropertyAll(Size(48, 48)),
    minimumSize: const WidgetStatePropertyAll(Size(48, 48)),
    maximumSize: const WidgetStatePropertyAll(Size(48, 48)),
    padding: const WidgetStatePropertyAll(EdgeInsets.zero),
    visualDensity: VisualDensity.standard,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    backgroundColor: primary
        ? WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.disabled) ||
                    states.contains(WidgetState.hovered) ||
                    states.contains(WidgetState.focused) ||
                    states.contains(WidgetState.pressed)
                ? theme.iconButtonTheme.style?.backgroundColor?.resolve(states)
                : theme.colorScheme.primary)
        : null,
    foregroundColor: primary
        ? WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.disabled) ||
                    states.contains(WidgetState.hovered) ||
                    states.contains(WidgetState.focused) ||
                    states.contains(WidgetState.pressed)
                ? theme.iconButtonTheme.style?.foregroundColor?.resolve(states)
                : theme.colorScheme.onPrimary)
        : null,
  );
}

class _TransportCommand extends StatelessWidget {
  const _TransportCommand({
    required this.id,
    required this.tooltip,
    this.icon,
    this.primary = false,
    this.focusNode,
  });
  final CommandId id;
  final String tooltip;
  final IconData? icon;
  final bool primary;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final command = context.read<CommandRegistry>()[id];
    final playback = context.read<PlaybackState>();
    final commandContext = CommandContext(
      playbackState: playback,
      observeOrdinaryPlay: (action) =>
          withPlaybackResumeFeedback(context, playback, action),
    );
    final selected = context.select<PlaybackState, bool>(
      (playback) => switch (id) {
        CommandId.toggleShuffle => playback.shuffleEnabled,
        CommandId.cycleRepeat => playback.loopMode != LoopMode.off,
        _ => false,
      },
    );
    return ValueListenableBuilder<CommandAvailability>(
      valueListenable: command.availability,
      builder: (context, availability, _) => IconButton(
        tooltip: tooltip,
        focusNode: focusNode,
        iconSize: 24,
        style: _transportCellStyle(context,
            primary: primary, leading: id == CommandId.toggleShuffle),
        // Selection must reach the native style resolver: a static color also
        // synthesizes foreground/icon/ink overrides above the stateful theme.
        isSelected: id == CommandId.toggleShuffle || id == CommandId.cycleRepeat
            ? selected
            : null,
        onPressed: availability.enabled
            ? () => unawaited(command.execute(commandContext))
            : null,
        icon: primary
            ? AnimatedSwitcher(
                key: const ValueKey('soundq_desktop_play_switch'),
                duration: desktopMotionDuration(context, 140),
                switchInCurve: Curves.easeOutCubic,
                child: Icon(
                  icon ?? command.icon,
                  key: ValueKey(icon ?? command.icon),
                ),
              )
            : Icon(icon ?? command.icon),
      ),
    );
  }
}

typedef _LocalSeekIdentity = (String, String?);
typedef _DesktopScrubGesture = ({
  PlaybackState playback,
  PlaybackSnapshot selected,
  int transport,
  ActivePlayAlongSource? source,
  int? readiness,
  DesktopTransportScrub scrub,
  int epoch
});

bool _ownsScrubSelection(_DesktopScrubGesture gesture) {
  final playback = gesture.playback;
  final live = playback.snapshot;
  return playback.transportCommandGeneration == gesture.transport &&
      live.sessionId == gesture.selected.sessionId &&
      live.currentCueId == gesture.selected.currentCueId &&
      live.currentMediaItem != null &&
      identical(gesture.selected.currentMediaItem, live.currentMediaItem) &&
      !playback.isResolvingSignedUrl &&
      live.localDuration > Duration.zero &&
      gesture.source?.isCurrent != false &&
      gesture.source?.readinessEpoch == gesture.readiness;
}

// In a qualified source, cue admission is a contiguous half-open interval.
// Use the canonical predicate for the advertised millisecond range as well as
// dispatch, without exposing decoder internals to the presentation layer.
int? _sliderMaximum(ActivePlayAlongSource? source, int duration) {
  if (source == null) return duration;
  bool admits(int ms) => source.containsCuePosition(Duration(milliseconds: ms));
  if (duration <= 0 || !admits(0)) return null;
  var low = 0;
  var high = duration - 1;
  if (admits(high)) return high;
  while (low < high) {
    final mid = low + (high - low + 1) ~/ 2;
    if (admits(mid)) {
      low = mid;
    } else {
      high = mid - 1;
    }
  }
  return low;
}

/// The existing slider is the sole writer. The dock can observe this pointer
/// preview for its exact captured source, but can neither update nor commit it.
class DesktopTransportScrub extends ChangeNotifier {
  int _epoch = 0;
  // A completed or canceled gesture still supersedes older cue intents.
  int get inputEpoch => _epoch;
  _DesktopScrubSample? _sample;
  _DesktopScrubSample? get _currentSample {
    final sample = _sample;
    return sample != null &&
            sample.gesture.epoch == _epoch &&
            _ownsScrubSelection(sample.gesture) &&
            sample.gesture.source?.containsCuePosition(sample.position) != false
        ? sample
        : null;
  }

  bool get isPreviewing => _currentSample != null;

  void _publish(_DesktopScrubSample? sample) {
    if (_sample == sample) return;
    _sample = sample;
    notifyListeners();
  }

  void cancel() {
    _epoch++;
    _publish(null);
  }

  Duration? positionFor(ActivePlayAlongSource source) {
    final sample = _currentSample;
    final captured = sample?.gesture.source;
    return captured != null && source.sameLifetime(captured)
        ? sample!.position
        : null;
  }
}

class _DesktopScrubSample {
  const _DesktopScrubSample(this.position, this.gesture);
  final Duration position;
  final _DesktopScrubGesture gesture;
}

class _DesktopSeekBar extends StatefulWidget {
  const _DesktopSeekBar({this.sharedScrub, this.captureSource, this.focusNode});

  final DesktopTransportScrub? sharedScrub;
  final ActivePlayAlongSource? Function()? captureSource;
  final FocusNode? focusNode;

  @override
  State<_DesktopSeekBar> createState() => _DesktopSeekBarState();
}

class _DesktopSeekBarState extends State<_DesktopSeekBar> {
  final _localScrub = DesktopTransportScrub();
  DesktopTransportScrub get _scrub => widget.sharedScrub ?? _localScrub;
  final _pointers = <int>{};
  bool _multiplePointers = false;
  _DesktopScrubGesture? _gesture;
  double? _releasedValue;

  @override
  void dispose() {
    _detachGesture();
    _localScrub.dispose();
    super.dispose();
  }

  void _start(_LocalSeekIdentity identity, double value,
      ActivePlayAlongSource? shownSource, int? shownReadiness) {
    if (_multiplePointers) return;
    final playback = context.read<PlaybackState>();
    final snapshot = playback.snapshot;
    if (identity != (snapshot.sessionId, snapshot.currentCueId)) return;
    final source = widget.captureSource?.call();
    // Do not map a contact using a range painted for a retired capture.
    if (shownSource == null
        ? source != null
        : source == null ||
            !shownSource.sameLifetime(source) ||
            source.readinessEpoch != shownReadiness) {
      return;
    }
    _detachGesture();
    final scrub = _scrub;
    _gesture = (
      playback: playback,
      selected: snapshot,
      transport: playback.transportCommandGeneration,
      source: source,
      readiness: source?.readinessEpoch,
      scrub: scrub,
      epoch: ++scrub._epoch
    );
    playback.addListener(_retireStaleGesture);
    _update(value);
  }

  _DesktopScrubGesture? _detachGesture() {
    final gesture = _gesture;
    _gesture = null;
    _releasedValue = null;
    gesture?.playback.removeListener(_retireStaleGesture);
    return gesture;
  }

  void _retireStaleGesture() {
    final gesture = _gesture;
    // A same-cue command or MediaItem replacement can overtake this drag.
    // Retire the capture on publication, before another move or release.
    if (gesture != null &&
        (gesture.epoch != gesture.scrub._epoch ||
            !_ownsScrubSelection(gesture))) {
      _finish(null);
    }
  }

  void _update(double value) {
    final gesture = _gesture;
    if (gesture == null ||
        !identical(_scrub, gesture.scrub) ||
        gesture.epoch != gesture.scrub._epoch) {
      return;
    }
    if (!_ownsScrubSelection(gesture)) {
      _finish(null);
      return;
    }
    final target = Duration(milliseconds: value.round());
    if (gesture.source?.containsCuePosition(target) == false) {
      _finish(null);
      return;
    }
    gesture.scrub._publish(_DesktopScrubSample(target, gesture));
  }

  void _finish(double? value) {
    final gesture = _detachGesture();
    if (gesture == null || gesture.epoch != gesture.scrub._epoch) return;
    final scrub = gesture.scrub;
    scrub._publish(null);
    if (value == null || _multiplePointers) return;
    final playback = gesture.playback;
    if (!identical(_scrub, scrub) ||
        !identical(context.read<PlaybackState>(), playback) ||
        !_ownsScrubSelection(gesture)) {
      return;
    }
    final duration = playback.snapshot.localDuration.inMilliseconds;
    bool stillCurrent() =>
        mounted &&
        identical(_scrub, scrub) &&
        gesture.epoch == scrub.inputEpoch &&
        identical(context.read<PlaybackState>(), playback);
    final source = gesture.source;
    if (source != null) {
      // Qualified source time is half-open. The source guard runs again when
      // this seek actually reaches the canonical transport queue.
      final target = Duration(milliseconds: value.round());
      unawaited(source.seek(target,
          stillCurrent: () =>
              stillCurrent() &&
              playback.transportCommandGeneration == gesture.transport &&
              source.readinessEpoch == gesture.readiness));
    } else {
      final target = Duration(milliseconds: value.round().clamp(0, duration));
      unawaited(playback.seekDesktopSlider(target, gesture.selected,
          transportGeneration: gesture.transport, stillCurrent: stillCurrent));
    }
  }

  @override
  Widget build(BuildContext context) {
    final progress = context.select<PlaybackState, (Duration, Duration, bool)>((
      playback,
    ) {
      final snapshot = playback.snapshot;
      return (
        snapshot.localPosition,
        snapshot.localDuration,
        !playback.isResolvingSignedUrl &&
            PlayerPresentation.fromSnapshot(snapshot) !=
                PlayerPresentation.waiting &&
            snapshot.currentMediaItem != null,
      );
    });
    final identity = context.select<PlaybackState, _LocalSeekIdentity>(
      (playback) =>
          (playback.snapshot.sessionId, playback.snapshot.currentCueId),
    );
    return ListenableBuilder(
      listenable: _scrub,
      builder: (context, _) => _buildSlider(context, progress, identity),
    );
  }

  Widget _buildSlider(BuildContext context, (Duration, Duration, bool) progress,
      _LocalSeekIdentity identity) {
    final duration = progress.$2.inMilliseconds;
    final source = progress.$3 ? widget.captureSource?.call() : null;
    final readiness = source?.readinessEpoch;
    final maximum = _sliderMaximum(source, duration);
    final displayedMax = maximum ?? duration;
    final sample = _scrub._currentSample;
    final shown = progress.$3 &&
            identical(sample?.gesture.playback, context.read<PlaybackState>())
        ? sample?.position
        : null;
    final elapsedMs = (shown ?? progress.$1).inMilliseconds.clamp(
          0,
          duration > 0 ? duration : 0,
        );
    final elapsed = _format(Duration(milliseconds: elapsedMs));
    final position = elapsedMs.clamp(0, displayedMax > 0 ? displayedMax : 0);
    final total = _format(progress.$2);
    final timeStyle = Theme.of(context).textTheme.labelSmall?.copyWith(
      fontFamily: 'IBM Plex Mono',
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    // Symmetric, naturally scaled timestamp gutters keep the actual slider
    // centered even when an hour-long duration has more digits than elapsed.
    var timeWidth = 0.0;
    for (final label in [elapsed, total]) {
      final painter = TextPainter(
        text: TextSpan(text: label, style: timeStyle),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      if (painter.width > timeWidth) timeWidth = painter.width;
      painter.dispose();
    }
    final enabled = maximum != null && maximum > 0 && progress.$3;
    return Row(
      children: [
        SizedBox(
          width: timeWidth,
          child: Text(elapsed, textAlign: TextAlign.end, style: timeStyle),
        ),
        Expanded(
          child: Listener(
            onPointerDown: (event) {
              _pointers.add(event.pointer);
              if (_pointers.length > 1) {
                _multiplePointers = true;
                _scrub.cancel();
              }
            },
            onPointerUp: (event) {
              // Gesture routing publishes the slider's value during this
              // event. Only a genuine pointer release may commit it.
              scheduleMicrotask(() {
                if (!mounted || !_pointers.remove(event.pointer)) return;
                if (_pointers.isEmpty) {
                  _finish(_releasedValue);
                  _multiplePointers = false;
                }
              });
            },
            onPointerCancel: (event) {
              _pointers.remove(event.pointer);
              _finish(null);
              if (_pointers.isEmpty) _multiplePointers = false;
            },
            child: Slider(
              key: const ValueKey('soundq_desktop_seek'),
              focusNode: widget.focusNode,
              value: position.toDouble(),
              max: displayedMax > 0 ? displayedMax.toDouble() : 1,
              semanticFormatterCallback: (value) =>
                  '${_format(Duration(milliseconds: value.round()))} of $total',
              onChangeStart: enabled
                  ? (value) => _start(identity, value, source, readiness)
                  : null,
              onChanged: enabled ? _update : null,
              onChangeEnd: enabled
                  ? (value) {
                      // Accessibility and keyboard actions have no pointer sequence.
                      if (_pointers.isEmpty) {
                        _finish(value);
                      } else {
                        _releasedValue = value;
                      }
                    }
                  : null,
            ),
          ),
        ),
        SizedBox(
          width: timeWidth,
          child: Text(total, style: timeStyle),
        ),
      ],
    );
  }

  String _format(Duration duration) =>
      '${duration.inMinutes}:${(duration.inSeconds % 60).toString().padLeft(2, '0')}';
}
