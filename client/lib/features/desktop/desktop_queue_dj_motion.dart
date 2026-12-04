import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/engine/macos_signed_queue_transport.dart';

/// A sample is bound to both the signed source assignment and the mounted
/// route incarnation which requested it. Equal audio samples are not events.
typedef DesktopDjReadKey = (DesktopDjSourceKey, int);
typedef DesktopDjRead<T> = (DesktopDjReadKey, T);

final class DesktopDjSourceCursor {
  const DesktopDjSourceCursor(this.source, this.visit, this.samples);

  final DesktopDjSourceSnapshot source;
  final int visit;
  final ValueListenable<DesktopDjRead<double?>?> samples;
  DesktopDjReadKey get key => (source.key, visit);

  double? get frame {
    final sample = samples.value;
    // Positions expire with the mounted visit. A settled denial suppresses
    // the paused ACK for this exact assignment until a fresh read replaces it.
    if (sample != null &&
        sample.$1.$1 == source.key &&
        (sample.$1.$2 == visit || sample.$2 == null)) {
      return sample.$2;
    }
    return source.sourceFrame;
  }

  @override
  bool operator ==(Object other) =>
      other is DesktopDjSourceCursor &&
      other.source == source &&
      other.visit == visit &&
      identical(other.samples, samples);

  @override
  int get hashCode => Object.hash(source, visit, samples);
}

/// Feedback only: CoreMIDI and the signed renderer still own any wheel input.
class DesktopDjJogMonitor extends StatelessWidget {
  const DesktopDjJogMonitor({
    super.key,
    required this.side,
    required this.cursor,
    required this.jog,
  });

  final String side;
  final DesktopDjSourceCursor? cursor;
  final ValueListenable<DesktopDjRead<DesktopDjJogMotion?>?> jog;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      label: 'Deck $side jog monitor. Mouse jog is not supported.',
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: 1,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: colors.surface,
                    border: Border.all(color: colors.outlineVariant),
                  ),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (cursor case final captured?)
                        RepaintBoundary(
                          child: CustomPaint(
                            key: ValueKey('queue_dj_jog_ink_$side'),
                            painter: DesktopDjJogPainter(
                              captured,
                              jog,
                              colors.onSurfaceVariant,
                              colors.primary,
                              colors.secondary,
                            ),
                          ),
                        ),
                      Center(
                        child: Text(
                          side,
                          style: theme.textTheme.headlineSmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Text('JOG MONITOR', style: theme.textTheme.labelSmall),
        ],
      ),
    );
  }
}

class DesktopDjJogPainter extends CustomPainter {
  DesktopDjJogPainter(this.cursor, this.jog, this.idle, this.scratch, this.rim)
      : super(repaint: Listenable.merge([cursor.samples, jog]));

  final DesktopDjSourceCursor cursor;
  final ValueListenable<DesktopDjRead<DesktopDjJogMotion?>?> jog;
  final Color idle, scratch, rim;

  DesktopDjJogMotion? get motion {
    final sample = jog.value;
    return sample?.$1 == cursor.key ? sample!.$2 : null;
  }

  /// One reference revolution per 1.8 source seconds (33⅓ rpm at unity).
  /// This is a position mapping, not a timer or a predictor.
  double? get phase {
    final frame = cursor.frame;
    if (frame == null) return null;
    final period = cursor.source.extent.rateHz * 1.8;
    return 2 * math.pi * ((frame % period) / period) - math.pi / 2;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final angle = phase;
    if (angle == null || size.isEmpty) return;
    final radius = size.shortestSide * 0.41;
    final center = size.center(Offset.zero);
    final offset = Offset(math.cos(angle), math.sin(angle));
    final paint = Paint()
      ..color = switch (motion) {
        DesktopDjJogMotion.scratch => scratch,
        DesktopDjJogMotion.rimBend => rim,
        null => idle,
      }
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
        center + offset * (radius - 5), center + offset * radius, paint);
  }

  @override
  bool shouldRepaint(covariant DesktopDjJogPainter oldDelegate) =>
      oldDelegate.cursor != cursor ||
      oldDelegate.jog != jog ||
      oldDelegate.idle != idle ||
      oldDelegate.scratch != scratch ||
      oldDelegate.rim != rim;
}
