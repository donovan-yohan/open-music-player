import 'dart:math' as math;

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
    this.beatGrid,
    this.detailSeconds,
    this.liveCursor,
  });

  final DesktopDjSlot slot;
  final DesktopDjSourceSnapshot? source;
  final Widget placeholder;
  final DesktopDjMeasuredWaveform? measurement;
  final DesktopDjPeakInk? pcmPeaks;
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
    final beats = beatGrid;
    final colors = Theme.of(context).colorScheme;
    final side = slot.name.toUpperCase();
    return IgnorePointer(
      child: ClipRect(
          child: Stack(fit: StackFit.expand, children: [
        if (ink == null ||
            ink.peaks.key != captured.key ||
            ink.peaks.extent != captured.extent)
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
        CustomPaint(
          key: ValueKey('queue_dj_source_cursor_$side'),
          painter: _DesktopDjCursor(0.5, colors.onSurface),
        ),
      ])),
    );
  }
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

class _DesktopDjCursor extends CustomPainter {
  const _DesktopDjCursor(this.fraction, this.color);

  final double fraction;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final x = fraction * size.width;
    canvas.drawLine(
        Offset(x, 0),
        Offset(x, size.height),
        Paint()
          ..color = color
          ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(covariant _DesktopDjCursor oldDelegate) =>
      oldDelegate.fraction != fraction || oldDelegate.color != color;
}
