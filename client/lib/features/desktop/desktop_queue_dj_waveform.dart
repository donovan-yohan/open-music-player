import 'package:flutter/material.dart';

import '../../core/engine/macos_signed_queue_transport.dart';
import '../../core/engine/signed_queue_source_extent.dart';
import '../../models/waveform.dart';
import '../../widgets/timeline_waveform_painter.dart';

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

/// Read-only plot. No acquisition, controller, edit handles, or UI clock.
class DesktopDjSourcePlot extends StatelessWidget {
  const DesktopDjSourcePlot({
    super.key,
    required this.slot,
    required this.source,
    required this.placeholder,
    this.measurement,
  });

  final DesktopDjSlot slot;
  final DesktopDjSourceSnapshot? source;
  final Widget placeholder;
  final DesktopDjMeasuredWaveform? measurement;

  @override
  Widget build(BuildContext context) {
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
