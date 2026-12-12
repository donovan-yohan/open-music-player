import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ViewFocusEvent, ViewFocusState;

import 'package:flutter/gestures.dart';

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

/// Motion feedback always comes from signed callback samples.
class DesktopDjJogMonitor extends StatelessWidget {
  const DesktopDjJogMonitor({
    super.key,
    required this.side,
    required this.cursor,
    required this.jog,
    required this.input,
    required this.inputCurrent,
  });

  final String side;
  final MacosSignedQueueHotCues? input;
  final bool Function() inputCurrent;
  final DesktopDjSourceCursor? cursor;
  final ValueListenable<DesktopDjRead<DesktopDjJogMotion?>?> jog;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final enabled = cursor != null && input?.supportsJog == true;
    return Semantics(
      label: enabled
          ? 'Deck $side. Drag the face to scratch or the rim to bend or navigate.'
          : 'Deck $side jog monitor.',
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: 1,
                child: _JogSurface(
                    input: enabled ? input : null,
                    inputCurrent: inputCurrent,
                    cursor: cursor,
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
                    )),
              ),
            ),
          ),
          Text(enabled ? 'JOG' : 'JOG MONITOR',
              style: theme.textTheme.labelSmall),
        ],
      ),
    );
  }
}

class _JogSurface extends StatefulWidget {
  const _JogSurface(
      {required this.input,
      required this.inputCurrent,
      required this.cursor,
      required this.child});
  final MacosSignedQueueHotCues? input;
  final bool Function() inputCurrent;
  final DesktopDjSourceCursor? cursor;
  final Widget child;

  @override
  State<_JogSurface> createState() => _JogSurfaceState();
}

class _JogSurfaceState extends State<_JogSurface> with WidgetsBindingObserver {
  DesktopDjJogContact? _contact;
  Timer? _idle;
  int? _pointer;
  late Offset _center;
  late double _angle;
  late Duration _last;
  double _fraction = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(_JogSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.cursor?.key != oldWidget.cursor?.key ||
        widget.input != oldWidget.input ||
        !widget.inputCurrent()) {
      _finish();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _finish();
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    if (event.state == ViewFocusState.unfocused) _finish();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _finish();
    super.dispose();
  }

  void _watch() {
    _idle?.cancel();
    _idle = Timer(const Duration(milliseconds: 700), _finish);
  }

  void _finish({bool cancel = true}) {
    _pointer = null;
    _contact?.finish(cancel: cancel);
    // Keep focus loss, teardown and the existing watchdog able to cancel
    // a paused turn that was still queued when the pointer went up.
    if (_contact?.draining == true) return;
    _idle?.cancel();
    _contact = null;
  }

  void _down(PointerDownEvent event) {
    if (_pointer != null ||
        _contact?.draining == true ||
        event.buttons != kPrimaryButton) {
      return;
    }
    final cursor = widget.cursor;
    if (cursor == null || cursor.frame == null) return;
    final box = context.findRenderObject()! as RenderBox;
    _center = box.size.center(Offset.zero);
    final radial = event.localPosition - _center;
    final radius = radial.distance / _center.dx;
    if (!radius.isFinite || radius < .15 || radius > 1) return;
    _contact = widget.input?.grabJog(cursor.source.key,
        top: radius < .76, inputCurrent: widget.inputCurrent);
    if (_contact == null) return;
    _pointer = event.pointer;
    _angle = radial.direction;
    _fraction = 0;
    _last = event.timeStamp;
    _watch();
  }

  void _move(PointerMoveEvent event) {
    final contact = _contact;
    if (contact == null || event.pointer != _pointer) return;
    final radial = event.localPosition - _center;
    if (!contact.active ||
        event.buttons != kPrimaryButton ||
        widget.cursor?.frame == null ||
        !radial.distance.isFinite ||
        radial.distance < _center.dx * .15) {
      return _finish();
    }
    final angle = radial.direction;
    // Use the shortest signed arc, including at the -pi/+pi seam.
    final delta = angle - _angle;
    final turns = math.atan2(math.sin(delta), math.cos(delta)) / (2 * math.pi);
    final micros = (event.timeStamp - _last).inMicroseconds.clamp(4000, 80000);
    _angle = angle;
    _last = event.timeStamp;
    if (turns == 0) return;
    _watch();
    final speed = turns * 1800000 / micros; // Same 33⅓ rpm as the needle.
    if (contact.top) {
      contact.turn(speed.clamp(-8.0, 8.0));
    } else if (contact.playing) {
      contact.turn((speed * .05).clamp(-.20, .20));
    } else {
      _fraction += turns * 90; // 1.8 s per revolution, 20 ms per paused step.
      final steps = _fraction.truncate();
      _fraction -= steps;
      if (steps == 0) {
        contact.continuePausedRim();
      } else {
        contact.turn(steps.toDouble());
      }
    }
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor:
            widget.input == null ? MouseCursor.defer : SystemMouseCursors.grab,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _down,
          onPointerMove: _move,
          onPointerUp: (event) {
            if (event.pointer == _pointer) _finish(cancel: false);
          },
          onPointerCancel: (event) {
            if (event.pointer == _pointer) _finish();
          },
          child: widget.child,
        ),
      );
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
