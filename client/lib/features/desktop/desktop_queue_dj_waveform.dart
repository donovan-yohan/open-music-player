import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import '../../core/engine/macos_signed_queue_transport.dart';
import '../../core/engine/signed_queue_source_extent.dart';
import '../../models/waveform.dart';
import '../../widgets/timeline_waveform_painter.dart';
import 'desktop_queue_dj_beats.dart';
import 'desktop_queue_dj_motion.dart';

/// An already available canonical measurement. Capture the assignment before
/// any async delivery; the measurement producer must independently prove the
/// pinned rendition and full decoded extent. Never copy provenance from the
/// current deck onto a track-keyed analysis response. Nothing on the signed
/// Queue waveform-analysis wire currently supplies that proof.
final class DesktopDjMeasuredWaveform {
  const DesktopDjMeasuredWaveform({
    required this.captured,
    required this.measuredRendition,
    required this.measuredExtent,
    required this.data,
  });

  final DesktopDjSourceKey captured;
  final Object measuredRendition;
  final SignedQueueExtent measuredExtent;
  final TimelineWaveformData data;
}

/// The signed Queue currently qualifies only the full decoded source. Never
/// stretch an unmatched measurement to fit, or put its playhead on a peer's
/// time axis. Cursor admission is independent of whether peaks are available.
({
  TimelineWaveformData? waveform,
  double? cursorSeconds,
  double? cursorFraction
}) projectDesktopDjWaveform(
  DesktopDjSlot slot,
  DesktopDjSourceSnapshot? source,
  DesktopDjMeasuredWaveform? measurement,
) {
  if (source == null || source.key.slot != slot) {
    return (waveform: null, cursorSeconds: null, cursorFraction: null);
  }
  final (rateHz: rateHz, frames: frames) = source.extent;
  if (rateHz <= 0 || frames <= 0) {
    return (waveform: null, cursorSeconds: null, cursorFraction: null);
  }
  final data = measurement?.data;
  final waveform = measurement != null &&
          measurement.captured == source.key &&
          measurement.measuredRendition == source.key.rendition &&
          measurement.measuredExtent == source.extent &&
          data != null &&
          data.analyzed &&
          data.frames.isNotEmpty &&
          data.sourceStartMs == 0 &&
          data.durationMs == frames * 1000 ~/ rateHz
      ? data
      : null;
  final frame = source.sourceFrame;
  final hasCursor =
      frame != null && frame.isFinite && frame >= 0 && frame <= frames;
  return (
    waveform: waveform,
    cursorSeconds: hasCursor ? frame / rateHz : null,
    cursorFraction: hasCursor ? frame / frames : null,
  );
}

/// Resolve the ordinary waveform palette once when a qualified measurement
/// arrives, rather than allocating channel maps on source cursor updates.
final class DesktopDjPeakInk {
  DesktopDjPeakInk(this.peaks)
      : _colors = peaks.hasSpectrum
            ? List<Color?>.generate(peaks.count, (bin) {
                final bands = peaks.spectrumAt(bin)!;
                return seratoWaveformColorForChannels({
                  'low': bands.low,
                  'mid': bands.mid,
                  'high': bands.high,
                });
              }, growable: false)
            : null;

  final DesktopDjPcmPeaks peaks;
  final List<Color?>? _colors;
  Color? at(int bin) => _colors?[bin];
}

/// Read-only plot. No acquisition, controller, edit handles, or UI clock.
class DesktopDjSourcePlot extends StatelessWidget {
  const DesktopDjSourcePlot({
    super.key,
    required this.slot,
    required this.source,
    required this.placeholder,
    this.measurement,
    this.pcmPeaks,
    this.hotCues,
    this.beatGrid,
    this.detailSeconds,
    this.liveCursor,
  });

  final DesktopDjSlot slot;
  final DesktopDjSourceSnapshot? source;
  final Widget placeholder;
  final DesktopDjMeasuredWaveform? measurement;
  final DesktopDjPeakInk? pcmPeaks;
  final MacosSignedQueueHotCues? hotCues;
  final DesktopDjBeatGrid? beatGrid;
  final double? detailSeconds;
  final DesktopDjSourceCursor? liveCursor;

  @override
  Widget build(BuildContext context) {
    if (detailSeconds case final seconds?) {
      final cursor = liveCursor;
      return cursor == null
          ? _detail(context, seconds)
          : _DesktopDjCursorPresence(
              cursor: cursor,
              builder: (context) => _detail(context, seconds),
            );
    }
    final live = liveCursor;
    if (live != null) {
      return _DesktopDjCursorPresence(
        cursor: live,
        builder: (context) => _overview(context, live),
      );
    }
    final projection = projectDesktopDjWaveform(slot, source, measurement);
    final waveform = projection.waveform;
    final cursor = projection.cursorFraction;
    if (waveform == null && cursor == null) return placeholder;
    final colors = Theme.of(context).colorScheme;
    final side = slot.name.toUpperCase();
    return IgnorePointer(
      child: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (waveform == null)
              placeholder
            else
              Semantics(
                label: 'Deck $side waveform',
                child: CustomPaint(
                  key: ValueKey('queue_dj_source_peaks_$side'),
                  painter: TimelineWaveformPainter(
                    peaks: const [], // The rich measured frames own the ink.
                    waveform: waveform,
                    viewportPixelsPerMs: 0,
                    viewportOriginMs: 0,
                    color: slot == DesktopDjSlot.a
                        ? colors.primary
                        : colors.onSurfaceVariant,
                    dimColor: colors.onSurfaceVariant,
                    handleColor: colors.onSurface,
                    musicalMarkers: false,
                  ),
                ),
              ),
            if (waveform != null && hotCues != null)
              _markers(hotCues!, source!),
            if (cursor != null)
              CustomPaint(
                key: ValueKey('queue_dj_source_cursor_$side'),
                painter: _DesktopDjCursor(cursor, colors.onSurface),
              ),
          ],
        ),
      ),
    );
  }

  Widget _overview(BuildContext context, DesktopDjSourceCursor live) {
    final ink = pcmPeaks;
    final captured = live.source;
    if (live.frame == null ||
        captured.key.slot != slot ||
        ink == null ||
        ink.peaks.key != captured.key ||
        ink.peaks.extent != captured.extent) {
      return placeholder;
    }
    final side = slot.name.toUpperCase();
    final colors = Theme.of(context).colorScheme;
    return IgnorePointer(
      child: ClipRect(
        child: Stack(fit: StackFit.expand, children: [
          RepaintBoundary(
            child: CustomPaint(
              key: ValueKey('queue_dj_overview_$side'),
              painter: _OverviewPeaks(ink, colors.onSurfaceVariant),
            ),
          ),
          if (hotCues != null) _markers(hotCues!, captured),
          RepaintBoundary(
            child: CustomPaint(
              key: ValueKey('queue_dj_overview_cursor_$side'),
              painter: _DesktopDjCursor.live(live, colors.onSurface),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _markers(
      MacosSignedQueueHotCues bank, DesktopDjSourceSnapshot captured) {
    final side = slot.name.toUpperCase();
    return RepaintBoundary(
      child: ListenableBuilder(
        listenable: bank,
        builder: (context, _) {
          final marks = bank.markersFor(captured).toList()
            ..sort((a, b) => a.frame == b.frame
                ? a.pad.compareTo(b.pad)
                : a.frame.compareTo(b.frame));
          final loop = bank.loopMarksFor(captured);
          if (marks.isEmpty && loop == null) return const SizedBox.expand();
          final theme = Theme.of(context);
          final colors = theme.colorScheme;
          final detail = detailSeconds != null;
          Widget cues() => ExcludeSemantics(
                child: Flow(
                  delegate: _HotCueFlow([for (final mark in marks) mark.frame],
                      captured, detailSeconds, detail ? liveCursor : null),
                  children: [
                    for (final mark in marks)
                      SizedBox(
                        key: ValueKey(detail
                            ? 'queue_dj_hot_cue_tick_${side}_${mark.pad}'
                            : 'queue_dj_overview_tick_${side}_${mark.pad}'),
                        width: detail ? 2 : 4,
                        height: double.infinity,
                        child: Padding(
                          padding: EdgeInsets.only(top: detail ? 11 : 0),
                          child: ColoredBox(color: colors.primary),
                        ),
                      ),
                    if (detail)
                      for (final mark in marks)
                        Container(
                          key: ValueKey(
                              'queue_dj_hot_cue_flag_${side}_${mark.pad}'),
                          width: _HotCueFlow.flagSize,
                          height: _HotCueFlow.flagSize,
                          color: colors.primary,
                          alignment: Alignment.center,
                          child: Text('${mark.pad}',
                              style: theme.textTheme.labelSmall?.copyWith(
                                  height: 1,
                                  fontWeight: FontWeight.bold,
                                  color: colors.onPrimary)),
                        ),
                  ],
                ),
              );
          if (loop == null) return cues();
          return CustomPaint(
            key: ValueKey(
                'queue_dj_loop_${detail ? 'detail' : 'overview'}_$side'),
            painter: _LoopOverlay(loop, captured, detailSeconds,
                detail ? liveCursor : null, colors.secondary),
            child: marks.isEmpty ? null : cues(),
          );
        },
      ),
    );
  }

  Widget _detail(BuildContext context, double seconds) {
    final cursor = liveCursor;
    final captured = cursor?.source ?? source;
    final frame = cursor == null ? captured?.sourceFrame : cursor.frame;
    if (captured == null ||
        captured.key.slot != slot ||
        frame == null ||
        !frame.isFinite ||
        frame < 0 ||
        frame > captured.extent.frames) {
      return placeholder;
    }
    final ink = pcmPeaks;
    final measured = ink != null &&
        ink.peaks.key == captured.key &&
        ink.peaks.extent == captured.extent;
    final beats = beatGrid;
    final colors = Theme.of(context).colorScheme;
    final side = slot.name.toUpperCase();
    return IgnorePointer(
      child: ClipRect(
          child: Stack(fit: StackFit.expand, children: [
        if (!measured)
          placeholder
        else
          Semantics(
              label: 'Deck $side waveform',
              child: RepaintBoundary(
                child: CustomPaint(
                  key: ValueKey('queue_dj_source_peaks_$side'),
                  painter: DesktopDjDetailPainter(
                    ink,
                    frame,
                    seconds,
                    colors.onSurfaceVariant,
                    liveCursor: cursor,
                  ),
                ),
              )),
        if (beats != null && beats.matches(captured.key, captured.extent))
          RepaintBoundary(
            child: CustomPaint(
              key: ValueKey('queue_dj_beat_notches_$side'),
              painter: DesktopDjBeatNotches(
                beats,
                frame,
                seconds,
                colors.onSurface,
                liveCursor: cursor,
              ),
            ),
          ),
        if (measured && hotCues != null) _markers(hotCues!, captured),
        CustomPaint(
          key: ValueKey('queue_dj_source_cursor_$side'),
          painter: _DesktopDjCursor(0.5, colors.onSurface),
        ),
      ])),
    );
  }
}

// Sample once per paint. Both overlays share the same unclamped time axis.
double Function(double)? _markerAxis(DesktopDjSourceSnapshot source,
    DesktopDjSourceCursor? cursor, double? seconds, double width) {
  if (seconds == null) return (frame) => width * frame / source.extent.frames;
  final center = cursor == null ? source.sourceFrame : cursor.frame;
  if (center == null || !seconds.isFinite || seconds <= 0) return null;
  final window = seconds * source.extent.rateHz;
  return (frame) => DesktopDjDetailPainter._x(frame, center, width, window);
}

/// Paint under the cue flags and needle. The overview has no cursor listener:
/// only the detail translates these source coordinates as the deck moves.
class _LoopOverlay extends CustomPainter {
  _LoopOverlay(this.marks, this.source, this.seconds, this.cursor, this.color)
      : super(repaint: cursor?.samples);

  final SignedQueueLoopMarks marks;
  final DesktopDjSourceSnapshot source;
  final double? seconds;
  final DesktopDjSourceCursor? cursor;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final xAt = _markerAxis(source, cursor, seconds, size.width);
    if (xAt == null) return;
    final left = xAt(marks.start);
    final right = marks.end == null ? null : xAt(marks.end!);
    if (left > size.width || (right ?? left) < 0) return;

    // Leave the beat notches clear. The inward tabs remain visible when
    // a cue or the guide shares a boundary, even on the short overview.
    final top = seconds == null ? 0.0 : 11.0;
    final paint = Paint()..color = color;
    void boundary(double x, double direction) {
      if (x < 0 || x > size.width) return;
      canvas.drawRect(Rect.fromLTRB(x - 2, top, x + 2, size.height), paint);
      canvas.drawPath(
          Path()
            ..moveTo(x, top)
            ..relativeLineTo(10 * direction, 0)
            ..relativeLineTo(-10 * direction, 9)
            ..close(),
          paint);
    }

    canvas.save();
    canvas.clipRect(Offset.zero & size);
    if (right != null) {
      canvas.drawRect(Rect.fromLTRB(left, top, right, size.height),
          Paint()..color = color.withValues(alpha: .22));
      canvas.drawRect(Rect.fromLTRB(left, top, right, top + 2), paint);
      boundary(right, -1);
    }
    boundary(left, 1);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_LoopOverlay old) =>
      old.marks != marks ||
      old.source.extent != source.extent ||
      (seconds != null && old.source.sourceFrame != source.sourceFrame) ||
      old.seconds != seconds ||
      old.cursor != cursor ||
      old.color != color;
}

/// Move retained ticks and numbers in paint with the same source sample and
/// time scale as the peaks. No text layout or pad-bank reads on cursor ticks.
class _HotCueFlow extends FlowDelegate {
  _HotCueFlow(this.frames, this.source, this.seconds, this.cursor)
      : super(repaint: cursor?.samples);

  final List<double> frames;
  final DesktopDjSourceSnapshot source;
  final double? seconds;
  final DesktopDjSourceCursor? cursor;
  static const flagSize = 15.0;

  @override
  BoxConstraints getConstraintsForChild(int i, BoxConstraints constraints) =>
      constraints.loosen();

  @override
  void paintChildren(FlowPaintingContext context) {
    final size = context.size;
    if (size.isEmpty) return;
    final xAt = _markerAxis(source, cursor, seconds, size.width);
    if (xAt == null) return;
    // Paint all stems first so a neighboring tick cannot cut through a digit.
    var first = 0, end = frames.length;
    for (var i = 0; i < frames.length; i++) {
      final x = xAt(frames[i]);
      if (x < 0) {
        first = i + 1;
        continue;
      }
      if (x > size.width) {
        end = i;
        break;
      }
      final half = context.getChildSize(i)!.width / 2;
      context.paintChild(i,
          transform: Matrix4.translationValues(x - half, 0, 0));
    }
    if (seconds == null || size.height < flagSize + 10) return;
    final guide = size.width / 2;
    var left = 0.0;
    for (var i = first; i < end; i++) {
      // Ticks never move off their source frame. Pack only the flags, in
      // source order, reserving space for coincident pads at the right edge.
      final last = size.width - (end - i) * (flagSize + 1);
      var start = math.max(left, math.min(xAt(frames[i]) + 1, last));
      if (start < guide + 2 && start + flagSize > guide - 2) start = guide + 2;
      if (start + flagSize > size.width) continue;
      context.paintChild(frames.length + i,
          transform:
              Matrix4.translationValues(start, size.height - flagSize, 0));
      left = start + flagSize + 1;
    }
  }

  @override
  bool shouldRepaint(_HotCueFlow old) =>
      !listEquals(old.frames, frames) ||
      old.source != source ||
      old.seconds != seconds ||
      old.cursor != cursor;
}

/// Only cursor availability changes mounted structure. Admitted position
/// changes travel directly to paint, without rebuilding the fixed guide.
class _DesktopDjCursorPresence extends StatefulWidget {
  const _DesktopDjCursorPresence({required this.cursor, required this.builder});

  final DesktopDjSourceCursor cursor;
  final WidgetBuilder builder;

  @override
  State<_DesktopDjCursorPresence> createState() =>
      _DesktopDjCursorPresenceState();
}

class _DesktopDjCursorPresenceState extends State<_DesktopDjCursorPresence> {
  late bool _hasFrame;

  void _changed() {
    final hasFrame = widget.cursor.frame != null;
    if (hasFrame != _hasFrame) setState(() => _hasFrame = hasFrame);
  }

  @override
  void initState() {
    super.initState();
    _hasFrame = widget.cursor.frame != null;
    widget.cursor.samples.addListener(_changed);
  }

  @override
  void didUpdateWidget(covariant _DesktopDjCursorPresence oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cursor.samples != widget.cursor.samples) {
      oldWidget.cursor.samples.removeListener(_changed);
      widget.cursor.samples.addListener(_changed);
    }
    _hasFrame = widget.cursor.frame != null;
  }

  @override
  void dispose() {
    widget.cursor.samples.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

/// The alignment line never moves. The rays at x=0 and x=width represent
/// source time ±half the shared window from the last acknowledged source frame.
/// No clamping at track edges: time before/after the source is empty.
class DesktopDjDetailPainter extends CustomPainter {
  DesktopDjDetailPainter(
      this.ink, this._snapshotFrame, this.seconds, this.color,
      {this.liveCursor})
      : super(repaint: liveCursor?.samples);

  final DesktopDjPeakInk ink;
  DesktopDjPcmPeaks get peaks => ink.peaks;
  final double _snapshotFrame, seconds;
  final DesktopDjSourceCursor? liveCursor;
  final Color color;

  double? get _currentFrame =>
      liveCursor == null ? _snapshotFrame : liveCursor!.frame;
  double get centerFrame => _currentFrame!;

  double xAtFrame(double sourceFrame, double width) =>
      _x(sourceFrame, centerFrame, width, seconds * peaks.extent.rateHz);

  static double _x(double source, double center, double width, double window) =>
      width * (0.5 + (source - center) / window);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final center = _currentFrame;
    if (center == null) return;
    final bins = peaks.count;
    if (bins == 0) return;
    final total = peaks.extent.frames;
    final window = seconds * peaks.extent.rateHz;
    final half = window * 0.5;
    final first = math.max(0, ((center - half) * bins / total).floor() - 1);
    final end = math.min(bins, ((center + half) * bins / total).ceil() + 1);
    final y = size.height * 0.5;
    final scale = size.height * 0.46;
    final paint = Paint();
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (var i = first; i < end; i++) {
      final start =
          _x((i * total ~/ bins).toDouble(), center, size.width, window);
      final stop =
          _x(((i + 1) * total ~/ bins).toDouble(), center, size.width, window);
      final hi = y - peaks.high(i) * scale;
      final lo = y - peaks.low(i) * scale;
      paint.color = ink.at(i) ?? color;
      canvas.drawRect(Rect.fromLTRB(start, hi - 0.5, stop, lo + 0.5), paint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant DesktopDjDetailPainter oldDelegate) =>
      oldDelegate.ink != ink ||
      (liveCursor == null && oldDelegate._snapshotFrame != _snapshotFrame) ||
      oldDelegate.liveCursor != liveCursor ||
      oldDelegate.seconds != seconds ||
      oldDelegate.color != color;
}

/// Reduce the measured bins once per layout, not on every cursor movement.
class _OverviewPeaks extends CustomPainter {
  const _OverviewPeaks(this.ink, this.color);
  final DesktopDjPeakInk ink;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final peaks = ink.peaks;
    final columns = math.min(size.width.ceil(), peaks.count);
    final y = size.height / 2;
    final paint = Paint()..isAntiAlias = false;
    for (var x = 0; x < columns; x++) {
      final first = x * peaks.count ~/ columns;
      final end = (x + 1) * peaks.count ~/ columns;
      var lo = peaks.low(first), hi = peaks.high(first), loudest = first;
      for (var i = first + 1; i < end; i++) {
        final low = peaks.low(i), high = peaks.high(i);
        if (math.max(-low, high) > math.max(-lo, hi)) loudest = i;
        lo = math.min(lo, low);
        hi = math.max(hi, high);
      }
      paint.color = ink.at(loudest) ?? color;
      canvas.drawRect(
          Rect.fromLTRB(x * size.width / columns, y - hi * y - .5,
              (x + 1) * size.width / columns, y - lo * y + .5),
          paint);
    }
  }

  @override
  bool shouldRepaint(_OverviewPeaks old) =>
      old.ink != ink || old.color != color;
}

class _DesktopDjCursor extends CustomPainter {
  const _DesktopDjCursor(this.fraction, this.color) : live = null;
  _DesktopDjCursor.live(DesktopDjSourceCursor cursor, this.color)
      : live = cursor,
        fraction = 0,
        super(repaint: cursor.samples);

  final DesktopDjSourceCursor? live;
  final double fraction;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final cursor = live;
    final frame = cursor?.frame;
    if (cursor != null && frame == null) return;
    final x =
        (cursor == null ? fraction : frame! / cursor.source.extent.frames) *
            size.width;
    canvas.drawLine(
        Offset(x, 0),
        Offset(x, size.height),
        Paint()
          ..color = color
          ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(covariant _DesktopDjCursor oldDelegate) =>
      oldDelegate.fraction != fraction ||
      oldDelegate.live != live ||
      oldDelegate.color != color;
}
