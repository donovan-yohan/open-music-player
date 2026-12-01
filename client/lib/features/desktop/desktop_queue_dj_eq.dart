import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/engine/macos_signed_queue_transport.dart';
import 'desktop_queue_dj_dial.dart';
import 'desktop_queue_dj_visit.dart';

class DesktopQueueDjEq extends StatelessWidget {
  const DesktopQueueDjEq({super.key, required this.visit});

  final DesktopQueueDjVisit visit;

  @override
  Widget build(BuildContext context) {
    return Row(children: [
      for (final slot in DesktopDjSlot.values) ...[
        if (slot == DesktopDjSlot.b) const SizedBox(width: 12),
        Expanded(
          child: Row(children: [
            for (final (band, title) in const [
              (SignedQueueEqBand.eqHigh, 'High'),
              (SignedQueueEqBand.eqMid, 'Mid'),
              (SignedQueueEqBand.eqLow, 'Low'),
            ])
              Expanded(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(title, style: Theme.of(context).textTheme.labelSmall),
                  _EqDial(visit: visit, slot: slot, band: band, title: title),
                ]),
              ),
          ]),
        ),
      ],
    ]);
  }
}

/// Like the existing crossfader, a pointer contact is preview-only until up.
/// The visit owns command admission and all acknowledged values.
class _EqDial extends StatefulWidget {
  const _EqDial(
      {required this.visit,
      required this.slot,
      required this.band,
      required this.title});

  final DesktopQueueDjVisit visit;
  final DesktopDjSlot slot;
  final SignedQueueEqBand band;
  final String title;

  @override
  State<_EqDial> createState() => _EqDialState();
}

class _EqDialState extends State<_EqDial> {
  int? _pointer, _epoch;
  double? _draft;
  void Function(double)? _contact;
  bool _focused = false;

  void _cancel() => setState(() {
        _pointer = _epoch = null;
        _draft = null;
        _contact = null;
      });

  static double _at(PointerEvent event, double width) {
    // Land the end stops just inside the painted face, independent of
    // subpixel rounding at its left and right edges.
    const travel = 13.5;
    final offset = event.localPosition.dx - width / 2;
    return offset.abs() <= 1 ? 0 : (6 * offset / travel).clamp(-6.0, 6.0);
  }

  static String _db(double? value) => value == null
      ? 'Unavailable'
      : value == 0
          ? '0 dB'
          : '${value > 0 ? '+' : ''}${value.toStringAsFixed(1)} dB';

  @override
  Widget build(BuildContext context) {
    final visit = widget.visit, slot = widget.slot, band = widget.band;
    final epoch = visit.inputEpoch;
    final side = slot.name.toUpperCase();
    final applied = visit.appliedEq(slot, band);
    final offer = visit.captureEq(slot, band);
    final enabled = offer != null;
    final draft = enabled && _epoch == epoch ? _draft : null;
    final shown = draft ?? applied;
    final label = 'Deck $side ${widget.title} EQ';
    final colors = Theme.of(context).colorScheme;
    double step(double change) => ((applied ?? 0) + change).clamp(-6.0, 6.0);

    return Semantics(
      key: ValueKey('queue_dj_eq_${side}_${widget.title}'),
      container: true,
      label: label,
      value: _db(applied),
      slider: true,
      enabled: enabled,
      onTapHint: enabled ? 'Reset to 0 dB' : null,
      onTap: offer == null ? null : () => offer(0),
      onIncrease: offer == null ? null : () => offer(step(1)),
      onDecrease: offer == null ? null : () => offer(step(-1)),
      increasedValue: enabled ? _db(step(1)) : null,
      decreasedValue: enabled ? _db(step(-1)) : null,
      child: Tooltip(
        excludeFromSemantics: true,
        message: '$label • ${_db(applied)}',
        child: Focus(
          canRequestFocus: applied != null,
          onFocusChange: (value) => setState(() => _focused = value),
          onKeyEvent: (_, event) {
            if (event is! KeyDownEvent) return KeyEventResult.ignored;
            if (event.logicalKey == LogicalKeyboardKey.escape &&
                _pointer != null) {
              _cancel();
              return KeyEventResult.handled;
            }
            if (offer == null) return KeyEventResult.ignored;
            final db = switch (event.logicalKey) {
              LogicalKeyboardKey.arrowUp ||
              LogicalKeyboardKey.arrowRight =>
                step(1),
              LogicalKeyboardKey.arrowDown ||
              LogicalKeyboardKey.arrowLeft =>
                step(-1),
              LogicalKeyboardKey.home => -6.0,
              LogicalKeyboardKey.end => 6.0,
              LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter => 0.0,
              _ => null,
            };
            if (db == null) return KeyEventResult.ignored;
            _cancel();
            offer(db);
            return KeyEventResult.handled;
          },
          child: Builder(
              builder: (context) => LayoutBuilder(builder: (context, bounds) {
                    return MouseRegion(
                      cursor: enabled
                          ? SystemMouseCursors.click
                          : MouseCursor.defer,
                      child: Listener(
                        behavior: HitTestBehavior.opaque,
                        onPointerDown: (event) {
                          if (_pointer != null) {
                            _cancel();
                            return;
                          }
                          if (!enabled ||
                              visit.inputEpoch != epoch ||
                              event.buttons != kPrimaryButton) {
                            return;
                          }
                          Focus.of(context).requestFocus();
                          setState(() {
                            _pointer = event.pointer;
                            _epoch = epoch;
                            _contact = offer;
                            _draft = _at(event, bounds.maxWidth);
                          });
                        },
                        onPointerMove: (event) {
                          if (event.pointer == _pointer &&
                              _epoch == visit.inputEpoch) {
                            setState(
                                () => _draft = _at(event, bounds.maxWidth));
                          }
                        },
                        onPointerCancel: (event) {
                          if (event.pointer == _pointer) _cancel();
                        },
                        onPointerUp: (event) {
                          if (event.pointer != _pointer) return;
                          final contact = _contact;
                          _cancel();
                          contact?.call(_at(event, bounds.maxWidth));
                        },
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            border: _focused && applied != null
                                ? Border.all(color: colors.primary)
                                : null,
                          ),
                          child: SizedBox(
                            height: 32,
                            child: Center(
                                child: DesktopQueueDjDial(
                              diameter: 28,
                              position: shown == null ? null : (shown + 6) / 12,
                              enabled: enabled,
                              neutralTick: true,
                              preview: draft != null,
                            )),
                          ),
                        ),
                      ),
                    );
                  })),
        ),
      ),
    );
  }
}
