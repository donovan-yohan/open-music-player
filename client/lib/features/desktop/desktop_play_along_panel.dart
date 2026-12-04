import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderAbstractViewport, ScrollDirection;
import 'package:flutter/services.dart';

import '../../core/audio/playback_state.dart';
import '../../core/play_along/play_along_client.dart';
import 'desktop_play_along_visit.dart';
import 'desktop_transport.dart';

typedef _CueProjection = ({
  int line,
  int anchor,
  int word,
  int now,
  int next,
  bool preview
});
const _empty =
    (line: -1, anchor: -1, word: -1, now: -1, next: -1, preview: false);

class DesktopPlayAlongPanel extends StatefulWidget {
  const DesktopPlayAlongPanel({
    super.key,
    required this.compact,
    required this.closeFocus,
    required this.onClose,
    required this.waiting,
    required this.title,
    required this.artist,
    required this.artwork,
    required this.visit,
    required this.playback,
    required this.scrub,
  });

  final bool compact;
  final FocusNode closeFocus;
  final VoidCallback onClose;
  final bool waiting;
  final String? title;
  final String? artist;
  final Uri? artwork;
  final DesktopPlayAlongVisit? visit;
  final PlaybackState playback;
  final DesktopTransportScrub scrub;

  @override
  State<DesktopPlayAlongPanel> createState() => _DesktopPlayAlongPanelState();
}

class _DesktopPlayAlongPanelState extends State<DesktopPlayAlongPanel> {
  final _scroll = ScrollController();
  final _lyricRegion = FocusNode(debugLabel: 'Play Along lyrics');
  // Cue rows can lose action authority during a transport readiness dip.
  // Keep the keyboard's non-action fallback mounted while they are absent.
  final _lyricScope = FocusScopeNode(
    debugLabel: 'Play Along lyrics keyboard scope',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
    directionalTraversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _lineKeys = <int, GlobalKey>{};
  final _lineNodes = <int, FocusNode>{};
  _CueProjection _projection = _empty;
  PlayAlongLyrics? _lyrics;
  bool _following = true;
  bool _anchorQueued = false;
  bool _focusAnchor = false;

  @override
  void initState() {
    super.initState();
    widget.visit?.addListener(_readChanged);
    widget.playback.addListener(_clockChanged);
    widget.scrub.addListener(_clockChanged);
    _readChanged();
  }

  @override
  void didUpdateWidget(covariant DesktopPlayAlongPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visit != widget.visit) {
      oldWidget.visit?.removeListener(_readChanged);
      widget.visit?.addListener(_readChanged);
      _following = true;
      _focusAnchor = false;
      if (_scroll.hasClients) _queueAnchor();
    }
    if (oldWidget.playback != widget.playback) {
      oldWidget.playback.removeListener(_clockChanged);
      widget.playback.addListener(_clockChanged);
    }
    if (oldWidget.scrub != widget.scrub) {
      oldWidget.scrub.removeListener(_clockChanged);
      widget.scrub.addListener(_clockChanged);
    }
    _readChanged();
    if (oldWidget.compact != widget.compact && _following) _queueAnchor();
  }

  @override
  void dispose() {
    widget.visit?.removeListener(_readChanged);
    widget.playback.removeListener(_clockChanged);
    widget.scrub.removeListener(_clockChanged);
    _scroll.dispose();
    _lyricRegion.dispose();
    _lyricScope.dispose();
    for (final node in _lineNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _readChanged() {
    final next = widget.visit?.lyricRead?.document.lyrics.cues;
    final changed = !identical(next, _lyrics);
    _lyrics = next;
    final projected = _project();
    final moved = projected.line != _projection.line ||
        projected.anchor != _projection.anchor;
    setState(() => _projection = projected);
    if (changed || moved) _queueAnchor();
  }

  void _clockChanged() {
    final projected = _project();
    if (projected == _projection) return;
    final moved = projected.line != _projection.line ||
        projected.anchor != _projection.anchor;
    setState(() => _projection = projected);
    if (moved) _queueAnchor();
  }

  _CueProjection _project() {
    final visit = widget.visit;
    if (visit == null || !visit.isCurrent) return _empty;
    final tentative = widget.scrub.positionFor(visit.source);
    final position = (tentative ?? visit.source.sourcePosition)?.inMilliseconds;
    if (position == null) return _empty;
    final lines = _lyrics?.lines ?? const <LyricLine>[];
    final upcomingLine = _firstAfter(lines, position, (item) => item.startMs);
    final line = _covering(lines, upcomingLine, position, (item) => item.endMs);
    // Gaps still have a scroll target, but never an active lyric or word.
    final anchor = line >= 0 || lines.isEmpty
        ? line
        : upcomingLine == 0
            ? 0
            : upcomingLine - 1;
    var word = -1;
    if (line >= 0) {
      final words = lines[line].words;
      final upcomingWord = _firstAfter(words, position, (item) => item.startMs);
      word = _covering(words, upcomingWord, position, (item) => item.endMs);
    }
    final chart = visit.chordRead?.document.chords.chart;
    var now = -1;
    var next = -1;
    if (chart != null) {
      final segments = chart.segments;
      final upcoming = _firstAfter(segments, position, (item) => item.startMs);
      if (upcoming > 0) {
        final candidate = segments[upcoming - 1];
        if (candidate.symbol != 'N' && position < candidate.endMs) {
          now = upcoming - 1;
        }
      }
      for (var i = upcoming; i < segments.length; i++) {
        if (segments[i].symbol != 'N') {
          next = i;
          break;
        }
      }
    }
    return (
      line: line,
      anchor: anchor,
      word: word,
      now: now,
      next: next,
      preview: widget.scrub.isPreviewing
    );
  }

  void _pauseFollow() {
    _focusAnchor = false;
    if (_following && _lyrics != null) setState(() => _following = false);
  }

  void _follow() {
    setState(() => _following = true);
    _focusAnchor = true;
    _queueAnchor();
  }

  void _queueAnchor() {
    if (!_following || _anchorQueued) return;
    _anchorQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _anchorQueued = false;
      // Explicit focus is for this frame only, even if the viewport vanished.
      final focus = _focusAnchor;
      _focusAnchor = false;
      if (!mounted || !_following || !_scroll.hasClients) return;
      final visit = widget.visit;
      if (visit == null || !visit.isCurrent || visit.unavailable) return;
      final index = _projection.anchor;
      double? rowOffset(int row) {
        final target = _lineKeys[row]?.currentContext?.findRenderObject();
        if (target == null) return null;
        return RenderAbstractViewport.maybeOf(target)
            ?.getOffsetToReveal(target, 0)
            .offset;
      }

      final top = rowOffset(index);
      if (top != null) {
        final position = _scroll.position;
        final desired = top - position.viewportDimension * .30;
        var anchor = top;
        // Keep the first programmatically anchored row intact. Manual scroll
        // still has full pixel precision; this only resolves the follow target.
        for (var row = index - 1; row >= 0; row--) {
          final neighbor = rowOffset(row);
          if (neighbor == null ||
              (neighbor - desired).abs() > (anchor - desired).abs()) {
            break;
          }
          anchor = neighbor;
        }
        final offset =
            anchor.clamp(position.minScrollExtent, position.maxScrollExtent);
        if ((position.pixels - offset).abs() > 1) _scroll.jumpTo(offset);
      }
      if (focus) {
        final line = _lineNodes[_projection.line];
        (line != null && line.canRequestFocus ? line : _lyricRegion)
            .requestFocus();
      }
    });
  }

  KeyEventResult _scrollKeys(FocusNode node, KeyEvent event) {
    if ((event is! KeyDownEvent && event is! KeyRepeatEvent) ||
        !_scroll.hasClients) {
      return KeyEventResult.ignored;
    }
    final position = _scroll.position;
    final target = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => position.pixels - 48,
      LogicalKeyboardKey.arrowDown => position.pixels + 48,
      LogicalKeyboardKey.pageUp =>
        position.pixels - position.viewportDimension * .9,
      LogicalKeyboardKey.pageDown =>
        position.pixels + position.viewportDimension * .9,
      LogicalKeyboardKey.home => position.minScrollExtent,
      LogicalKeyboardKey.end => position.maxScrollExtent,
      _ => null,
    };
    if (target == null) return KeyEventResult.ignored;
    _pauseFollow();
    _scroll.jumpTo(
        target.clamp(position.minScrollExtent, position.maxScrollExtent));
    return KeyEventResult.handled;
  }

  bool _canSeekCue(PlayAlongRead read, int startMs) =>
      !_projection.preview &&
      startMs < read.document.durationMs &&
      read.source.containsCuePosition(Duration(milliseconds: startMs));

  void _seek(PlayAlongRead read, int positionMs, {required bool lyrics}) {
    final visit = widget.visit;
    final scrub = widget.scrub;
    final input = scrub.inputEpoch;
    bool stillCurrent() =>
        mounted &&
        identical(widget.scrub, scrub) &&
        input == scrub.inputEpoch &&
        visit != null &&
        visit == widget.visit &&
        visit.isCurrent &&
        !scrub.isPreviewing &&
        identical(read, lyrics ? visit.lyricRead : visit.chordRead);
    if (!stillCurrent()) return;
    unawaited(read.seek(Duration(milliseconds: positionMs),
        stillCurrent: stillCurrent));
  }

  double get _gutter => widget.compact ? 16 : 24;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final visit = widget.visit;
    final hasSource = visit?.isCurrent ?? false;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Material(
        key: const ValueKey('soundq_desktop_play_along'),
        color: colors.surfaceContainerLow,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(_gutter, 8, _gutter, 12),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Expanded(
                          child: Semantics(
                              header: true,
                              child: Text('Play Along',
                                  style: theme.textTheme.titleMedium))),
                      IconButton(
                        focusNode: widget.closeFocus,
                        tooltip: 'Close Play Along',
                        icon: const Icon(Icons.close, size: 20),
                        style: IconButton.styleFrom(
                          fixedSize: const Size(40, 40),
                          minimumSize: const Size(40, 40),
                          maximumSize: const Size(40, 40),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: widget.onClose,
                      ),
                    ]),
                    if (hasSource && widget.title != null) _songIdentity(theme),
                  ]),
            ),
            Divider(height: 1, color: colors.outlineVariant),
            if (hasSource && visit != null && !visit.unavailable) ...[
              _chords(visit),
              Divider(height: 1, color: colors.outlineVariant),
              Padding(
                padding:
                    EdgeInsets.symmetric(horizontal: _gutter, vertical: 10),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 40),
                  child: Wrap(
                    runAlignment: WrapAlignment.center,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    children: [
                      Semantics(
                          header: true,
                          child: Text('Lyrics',
                              style: theme.textTheme.titleSmall?.copyWith(
                                  color: theme.colorScheme.onSurface))),
                      if (_lyrics != null && !_following)
                        TextButton(
                            onPressed: _follow,
                            child: const Text('Follow playback')),
                    ],
                  ),
                ),
              ),
              Divider(height: 1, color: colors.outlineVariant),
            ],
            Expanded(
              key: const ValueKey('play_along_lyrics_region'),
              child: FocusScope(
                node: _lyricScope,
                onKeyEvent: _scrollKeys,
                child: Focus(
                  focusNode: _lyricRegion,
                  child: !hasSource || visit == null || visit.unavailable
                      ? _status(widget.waiting
                          ? 'Waiting for the song'
                          : 'Play Along unavailable')
                      : _lyricBody(visit),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _songIdentity(ThemeData theme) {
    final artwork = widget.artwork;
    final fallback = ColoredBox(
      color: theme.colorScheme.surfaceContainerHighest,
      child: Icon(Icons.music_note,
          size: 16, color: theme.colorScheme.onSurfaceVariant),
    );
    return Row(children: [
      SizedBox.square(
          dimension: 32,
          child: artwork == null
              ? fallback
              : Image.network(
                  artwork.toString(),
                  fit: BoxFit.cover,
                  cacheWidth: 64,
                  cacheHeight: 64,
                  excludeFromSemantics: true,
                  errorBuilder: (_, __, ___) => fallback,
                )),
      const SizedBox(width: 8),
      Expanded(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(widget.title!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall
                ?.copyWith(color: theme.colorScheme.onSurface)),
        if (widget.artist != null)
          Text(widget.artist!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
      ])),
    ]);
  }

  Widget _chords(DesktopPlayAlongVisit visit) {
    final theme = Theme.of(context);
    final read = visit.chordRead;
    final chart = read?.document.chords.chart;
    final Widget content;
    if (visit.chordReadError ||
        visit.chordSubmitError ||
        visit.chords == PlayAlongChordStatus.invalid) {
      content = _laneStatus('Couldn’t load chords', 'Check chords',
          visit.checkChords, !visit.inFlight);
    } else if (visit.confirmingChordReceipt) {
      content = _laneStatus('Checking chords…');
    } else if (visit.chordBusy) {
      content = _laneStatus('Chord worker is busy', 'Retry chord analysis',
          visit.requestChords, false);
    } else if (visit.chordPending || visit.chordSubmitting) {
      content = _laneStatus('Preparing chords…');
    } else if (chart != null && read != null) {
      content = Row(children: [
        Expanded(child: _chordCell(read, chart, _projection.now, now: true)),
        const SizedBox(width: 8),
        Icon(Icons.arrow_forward,
            size: 14, color: theme.colorScheme.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(child: _chordCell(read, chart, _projection.next, now: false)),
      ]);
    } else {
      content = switch (visit.chords) {
        PlayAlongChordStatus.notRequested => _laneStatus(
            null, 'Generate chords', visit.requestChords, !visit.inFlight),
        PlayAlongChordStatus.failed => _laneStatus('Chord analysis failed',
            'Retry chord analysis', visit.requestChords, !visit.inFlight),
        PlayAlongChordStatus.unavailable => _laneStatus('Chords unavailable'),
        _ when visit.chordChecking => _laneStatus('Checking chords…'),
        _ =>
          _laneStatus(null, 'Check chords', visit.checkChords, !visit.inFlight),
      };
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(_gutter, 12, _gutter, 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Semantics(
                  header: true,
                  child: Text('Chords',
                      style: theme.textTheme.titleSmall
                          ?.copyWith(color: theme.colorScheme.onSurface))),
              if (chart != null)
                Text('Estimated',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
            ]),
        const SizedBox(height: 10),
        ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 64), child: content),
      ]),
    );
  }

  Widget _chordCell(PlayAlongRead read, PlayAlongChordChart chart, int index,
      {required bool now}) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final symbol = index < 0 ? null : chart.segments[index];
    final canSeek = symbol != null && _canSeekCue(read, symbol.startMs);
    final label = now ? 'Now' : 'Next';
    return Semantics(
      label: symbol == null
          ? (now ? 'No chord' : 'No next chord')
          : '$label: ${symbol.symbol}',
      button: canSeek,
      child: InkWell(
        onTap:
            canSeek ? () => _seek(read, symbol.startMs, lyrics: false) : null,
        child: Ink(
          decoration: BoxDecoration(
              color: colors.surfaceContainer,
              border: Border(
                top: BorderSide(
                    color: now && symbol != null
                        ? colors.primary
                        : colors.outlineVariant),
                bottom: BorderSide(color: colors.outlineVariant),
                left: BorderSide(color: colors.outlineVariant),
                right: BorderSide(color: colors.outlineVariant),
              )),
          child: ExcludeSemantics(
              child: Padding(
            padding: const EdgeInsets.all(10),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: colors.onSurfaceVariant)),
              Text(symbol?.symbol ?? '—',
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontFamily: 'IBM Plex Mono',
                    color: now && symbol != null
                        ? colors.primary
                        : colors.onSurface,
                  )),
            ]),
          )),
        ),
      ),
    );
  }

  Widget _lyricBody(DesktopPlayAlongVisit visit) {
    final read = visit.lyricRead;
    final lyrics = read?.document.lyrics.cues;
    if (read == null || lyrics == null) {
      final Widget status;
      if (visit.lyricLoading) {
        status = _laneStatus('Finding timed lyrics…');
      } else if (visit.lyricError ||
          visit.lyrics == PlayAlongLyricStatus.retryable ||
          visit.lyrics == PlayAlongLyricStatus.invalid) {
        status = _laneStatus('Couldn’t load timed lyrics', 'Retry lyrics',
            visit.resolveLyrics, !visit.inFlight);
      } else {
        status = switch (visit.lyrics) {
          PlayAlongLyricStatus.unavailable => _laneStatus('Lyrics unavailable'),
          PlayAlongLyricStatus.instrumental =>
            _laneStatus('Instrumental track'),
          PlayAlongLyricStatus.notFound =>
            _laneStatus('No matching timed lyrics'),
          _ => _laneStatus(
              null, 'Find timed lyrics', visit.resolveLyrics, !visit.inFlight),
        };
      }
      return _status(null, status);
    }
    final colors = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, bounds) => Listener(
        onPointerSignal: (event) {
          if (event is PointerScrollEvent && event.scrollDelta.dy != 0) {
            _pauseFollow();
          }
        },
        onPointerDown: (event) {
          // Thumb drags need not emit UserScrollNotification. The last pixels
          // are reserved for the scrollbar rather than for lyric cue taps.
          if (event.localPosition.dx >= bounds.maxWidth - 12 &&
              _scroll.hasClients &&
              _scroll.position.maxScrollExtent > 0) {
            _pauseFollow();
          }
        },
        child: NotificationListener<UserScrollNotification>(
          onNotification: (notification) {
            if (notification.direction != ScrollDirection.idle) {
              _pauseFollow();
            }
            return false;
          },
          child: ScrollConfiguration(
            behavior:
                ScrollConfiguration.of(context).copyWith(scrollbars: false),
            child: ScrollbarTheme(
              data: ScrollbarTheme.of(context).copyWith(
                thickness: const WidgetStatePropertyAll(5),
                thumbColor: WidgetStatePropertyAll(
                    colors.onSurfaceVariant.withValues(alpha: .68)),
              ),
              child: Scrollbar(
                controller: _scroll,
                thumbVisibility: true,
                interactive: true,
                child: SingleChildScrollView(
                  key: const ValueKey('play_along_lyrics_scroll'),
                  controller: _scroll,
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < lyrics.lines.length; i++)
                          _line(read, lyrics.lines[i], i),
                      ]),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _line(PlayAlongRead read, LyricLine line, int index) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final current = _projection.line == index;
    final word = _projection.word;
    final style = theme.textTheme.bodyLarge?.copyWith(
      fontSize: widget.compact ? 18 : 20,
      fontWeight: current ? FontWeight.w700 : FontWeight.w500,
      color: current ? colors.onSurface : colors.onSurfaceVariant,
    );
    final timestamp = _formatTime(line.startMs);
    final canSeek = _canSeekCue(read, line.startMs);
    return Semantics(
      key: _lineKeys.putIfAbsent(index, GlobalKey.new),
      container: true,
      label: '${line.text}, $timestamp',
      selected: current,
      button: canSeek,
      // Inks attach to the nearest Material, not necessarily a scroll
      // descendant. Keep row paint and focus ink inside the lyric viewport.
      child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            focusNode: _lineNodes.putIfAbsent(
                index, () => FocusNode(debugLabel: 'Lyric cue $index')),
            onTap:
                canSeek ? () => _seek(read, line.startMs, lyrics: true) : null,
            child: Ink(
              decoration: BoxDecoration(
                color: current ? colors.surfaceContainerHigh : null,
                border: Border(
                  left: BorderSide(
                      width: 4,
                      color: current ? colors.primary : Colors.transparent),
                  bottom: BorderSide(color: colors.outlineVariant),
                ),
              ),
              child: ExcludeSemantics(
                  child: Padding(
                padding: EdgeInsets.fromLTRB(_gutter - 4, 16, _gutter, 16),
                child: Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(timestamp,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontFamily: 'IBM Plex Mono',
                            color: current
                                ? colors.primary
                                : colors.onSurfaceVariant,
                          )),
                      const SizedBox(width: 12),
                      Expanded(
                          child: current && word >= 0
                              ? Text.rich(TextSpan(
                                  style: style,
                                  children: [
                                    for (var i = 0; i < line.words.length; i++)
                                      TextSpan(
                                          text: line.words[i].text,
                                          style: i == word
                                              ? TextStyle(
                                                  color: colors.primary,
                                                  decoration:
                                                      TextDecoration.underline,
                                                  decorationColor:
                                                      colors.primary,
                                                )
                                              : null),
                                  ],
                                ))
                              : Text(line.text, style: style)),
                    ]),
              )),
            ),
          )),
    );
  }

  Widget _status(String? text, [Widget? child]) => SingleChildScrollView(
        padding: EdgeInsets.symmetric(horizontal: _gutter, vertical: 12),
        child: child ?? _laneStatus(text),
      );

  Widget _laneStatus(String? text,
      [String? action,
      Future<void> Function()? callback,
      bool enabled = true]) {
    final theme = Theme.of(context);
    return Align(
      alignment: Alignment.centerLeft,
      child: Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (text != null)
              Semantics(
                  liveRegion: true,
                  child: Text(
                    text,
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  )),
            if (action != null)
              TextButton(
                  onPressed: enabled && callback != null
                      ? () => unawaited(callback())
                      : null,
                  child: Text(action)),
          ]),
    );
  }
}

int _firstAfter<T>(List<T> rows, int ms, int Function(T) start) {
  var left = 0;
  var right = rows.length;
  while (left < right) {
    final mid = (left + right) ~/ 2;
    if (start(rows[mid]) <= ms) {
      left = mid + 1;
    } else {
      right = mid;
    }
  }
  return left;
}

int _covering<T>(List<T> rows, int upcoming, int ms, int Function(T) end) {
  for (var i = upcoming - 1; i >= 0; i--) {
    if (ms < end(rows[i])) return i;
  }
  return -1;
}

String _formatTime(int ms) {
  final seconds = ms ~/ 1000;
  final minutes = (seconds ~/ 60) % 60;
  final secondsText = (seconds % 60).toString().padLeft(2, '0');
  if (seconds < 3600) return '$minutes:$secondsText';
  return '${(seconds ~/ 3600).toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:$secondsText';
}
