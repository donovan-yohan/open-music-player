import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Paint only: the strip and stem controls retain their own input and readback.
class DesktopQueueDjDial extends StatelessWidget {
  const DesktopQueueDjDial({
    super.key,
    required this.diameter,
    required this.position,
    required this.enabled,
    this.neutralTick = false,
    this.preview = false,
  });

  final double diameter;
  final double? position;
  final bool enabled;
  final bool neutralTick;
  final bool preview;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final accent = preview ? colors.secondary : colors.primary;
    final pointer = !enabled
        ? colors.onSurfaceVariant.withValues(alpha: 0.58)
        : neutralTick && position == 0.5 && !preview
            ? colors.onSurface
            : accent;
    return CustomPaint(
      size: Size.square(diameter),
      painter: _DialPainter(
        position: position,
        neutralTick: neutralTick,
        face: enabled ? colors.surfaceContainerHighest : colors.surface,
        rim: enabled
            ? colors.outline
            : colors.onSurfaceVariant.withValues(alpha: 0.35),
        ticks: enabled ? colors.onSurfaceVariant : colors.outline,
        pointer: pointer,
      ),
    );
  }
}

class _DialPainter extends CustomPainter {
  const _DialPainter({
    required this.position,
    required this.neutralTick,
    required this.face,
    required this.rim,
    required this.ticks,
    required this.pointer,
  });

  final double? position;
  final bool neutralTick;
  final Color face, rim, ticks, pointer;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2;
    final faceRadius = radius - 3.5;
    const sweep = 1.5 * math.pi;
    const start = -1.25 * math.pi;
    final paint = Paint();
    final scale = Rect.fromCircle(center: center, radius: radius - 1);
    canvas.drawArc(
        scale,
        start,
        sweep,
        false,
        paint
          ..color = rim
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);

    Offset point(double angle, double r) =>
        center + Offset(math.cos(angle), math.sin(angle)) * r;
    for (final tick in [0.0, if (neutralTick) 0.5, 1.0]) {
      final angle = start + tick * sweep;
      canvas.drawLine(
          point(angle, faceRadius + 1),
          point(angle, radius),
          paint
            ..color = ticks
            ..strokeWidth = tick == 0.5 ? 1.5 : 1);
    }
    canvas.drawCircle(
        center,
        faceRadius,
        paint
          ..color = face
          ..style = PaintingStyle.fill);
    canvas.drawCircle(
        center,
        faceRadius,
        paint
          ..color = rim
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);
    if (position case final value?) {
      final angle = start + value * sweep;
      canvas.drawLine(
          point(angle, faceRadius * 0.33),
          point(angle, faceRadius - 1.5),
          paint
            ..color = pointer
            ..strokeWidth = 2
            ..strokeCap = StrokeCap.round);
    }
  }

  @override
  bool shouldRepaint(covariant _DialPainter old) =>
      position != old.position ||
      neutralTick != old.neutralTick ||
      face != old.face ||
      rim != old.rim ||
      ticks != old.ticks ||
      pointer != old.pointer;
}
