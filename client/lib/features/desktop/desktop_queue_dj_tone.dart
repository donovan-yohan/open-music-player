import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/engine/macos_signed_queue_transport.dart';
import 'desktop_queue_dj_control_region.dart';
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
            for (final (control, title) in const [
              (SignedQueueToneControl.eqHigh, 'High'),
              (SignedQueueToneControl.eqMid, 'Mid'),
              (SignedQueueToneControl.eqLow, 'Low'),
            ])
              Expanded(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(title, style: Theme.of(context).textTheme.labelSmall),
                  _toneDial(visit, slot, control, title),
                ]),
              ),
          ]),
        ),
      ],
    ]);
  }
}

class DesktopQueueDjStripToneRow extends StatelessWidget {
  const DesktopQueueDjStripToneRow.filter({super.key, required this.visit})
      : control = SignedQueueToneControl.filter,
        title = 'Filter';

  const DesktopQueueDjStripToneRow.gain({super.key, required this.visit})
      : control = SignedQueueToneControl.gain,
        title = 'Gain';

  final DesktopQueueDjVisit visit;
  final SignedQueueToneControl control;
  final String title;

  @override
  Widget build(BuildContext context) => Row(children: [
        Expanded(child: _dial(DesktopDjSlot.a)),
        Text(title, style: Theme.of(context).textTheme.bodySmall),
        Expanded(child: _dial(DesktopDjSlot.b)),
      ]);

  Widget _dial(DesktopDjSlot slot) => _toneDial(visit, slot, control, title);
}

Widget _toneDial(DesktopQueueDjVisit visit, DesktopDjSlot slot,
        SignedQueueToneControl control, String title) =>
    SizedBox(
      width: double.infinity,
      height: 32,
      child: DesktopQueueDjControlRegion(
        child: ListenableBuilder(
          listenable: visit.stripChanges(slot, control),
          builder: (context, _) => _ToneDial(
              visit: visit, slot: slot, control: control, title: title),
        ),
      ),
    );

/// Like the existing crossfader, a pointer contact is preview-only until up.
/// The visit owns command admission and all acknowledged values.
class _ToneDial extends StatefulWidget {
  const _ToneDial(
      {required this.visit,
      required this.slot,
      required this.control,
      required this.title});

  final DesktopQueueDjVisit visit;
  final DesktopDjSlot slot;
  final SignedQueueToneControl control;
  final String title;

  @override
  State<_ToneDial> createState() => _ToneDialState();
}

class _ToneDialState extends State<_ToneDial> {
  final _downPointers = <int>{};
  int? _pointer;
  double? _draft;
  DesktopQueueDjMixInput? _contact;
  bool _focused = false;

  void _cancel() => setState(() {
        _pointer = null;
        _draft = null;
        _contact = null;
      });

  double _at(PointerEvent event, double width) {
    // Land the end stops just inside the painted face, independent of
    // subpixel rounding at its left and right edges.
    const travel = 13.5;
    final offset = event.localPosition.dx - width / 2;
    final control = widget.control;
    return offset.abs() <= 1
        ? control.neutral
        : (control.neutral +
                (control.maximum - control.minimum) / 2 * offset / travel)
            .clamp(control.minimum, control.maximum);
  }

  String _readback(double? value) {
    if (value == null) return 'Unavailable';
    if (widget.control == SignedQueueToneControl.gain) {
      final multiplier = '${value.toStringAsFixed(2)}×';
      return value == 1 ? 'Unity ($multiplier)' : multiplier;
    }
    if (widget.control == SignedQueueToneControl.filter) {
      if (value == 0) return 'Dry';
      return '${value < 0 ? 'Low-pass' : 'High-pass'} ${(value.abs() * 100).round()}%';
    }
    return value == 0
        ? '0 dB'
        : '${value > 0 ? '+' : ''}${value.toStringAsFixed(1)} dB';
  }

  @override
  Widget build(BuildContext context) {
    final visit = widget.visit, slot = widget.slot, control = widget.control;
    final side = slot.name.toUpperCase();
    final applied = visit.appliedTone(slot, control);
    final offer = visit.captureTone(slot, control);
    final enabled = offer != null;
    final draft = _contact?.isCurrent() == true ? _draft : null;
    final preview = draft ?? visit.submittedStripPreview(slot, control);
    final shown = preview ?? applied;
    final isEq = control.requiresEq;
    final neutralLabel = switch (control) {
      SignedQueueToneControl.gain => 'Unity',
      SignedQueueToneControl.filter => 'Dry',
      _ => '0 dB',
    };
    final label = 'Deck $side ${widget.title}${isEq ? ' EQ' : ''}';
    final colors = Theme.of(context).colorScheme;
    double step(int direction, double? base) =>
        ((base ?? control.neutral) + direction * control.step)
            .clamp(control.minimum, control.maximum);

    double stepFromIntent(int direction) => step(
        direction,
        visit.submittedStripPreview(slot, control) ??
            visit.appliedTone(slot, control));

    return Semantics(
      key: ValueKey(isEq
          ? 'queue_dj_eq_${side}_${widget.title}'
          : 'queue_dj_strip_${side}_${control.name}'),
      container: true,
      label: label,
      value: _readback(applied),
      slider: true,
      enabled: enabled,
      onTapHint: enabled ? 'Reset to $neutralLabel' : null,
      onTap: offer == null ? null : () => offer.commit(control.neutral),
      onIncrease: offer == null ? null : () => offer.commit(stepFromIntent(1)),
      onDecrease: offer == null ? null : () => offer.commit(stepFromIntent(-1)),
      increasedValue: enabled ? _readback(step(1, applied)) : null,
      decreasedValue: enabled ? _readback(step(-1, applied)) : null,
      child: Tooltip(
        excludeFromSemantics: true,
        message: '$label • ${_readback(applied)}',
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
            final value = switch (event.logicalKey) {
              LogicalKeyboardKey.arrowUp ||
              LogicalKeyboardKey.arrowRight =>
                stepFromIntent(1),
              LogicalKeyboardKey.arrowDown ||
              LogicalKeyboardKey.arrowLeft =>
                stepFromIntent(-1),
              LogicalKeyboardKey.home => control.minimum,
              LogicalKeyboardKey.end => control.maximum,
              LogicalKeyboardKey.enter ||
              LogicalKeyboardKey.numpadEnter =>
                control.neutral,
              _ => null,
            };
            if (value == null) return KeyEventResult.ignored;
            _cancel();
            offer.commit(value);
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
                          if (!mounted || !_downPointers.add(event.pointer)) {
                            return;
                          }
                          if (_downPointers.length > 1) {
                            // Cancel only the draft; the entire contact group
                            // must lift before this dial can claim again.
                            if (_pointer != null) _cancel();
                            return;
                          }
                          if (offer?.isCurrent() != true ||
                              event.buttons != kPrimaryButton) {
                            return;
                          }
                          Focus.of(context, createDependency: false)
                              .requestFocus();
                          setState(() {
                            _pointer = event.pointer;
                            _contact = offer;
                            _draft = _at(event, bounds.maxWidth);
                          });
                        },
                        onPointerMove: (event) {
                          if (mounted &&
                              event.pointer == _pointer &&
                              _contact?.isCurrent() == true) {
                            final next = _at(event, bounds.maxWidth);
                            if (next != _draft) setState(() => _draft = next);
                          }
                        },
                        onPointerCancel: (event) {
                          if (!mounted) return;
                          _downPointers.remove(event.pointer);
                          if (event.pointer == _pointer) _cancel();
                        },
                        onPointerUp: (event) {
                          if (!mounted) return;
                          _downPointers.remove(event.pointer);
                          if (event.pointer != _pointer) return;
                          final contact = _contact;
                          _cancel();
                          contact?.commit(_at(event, bounds.maxWidth));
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
                              position: shown == null
                                  ? null
                                  : (shown - control.minimum) /
                                      (control.maximum - control.minimum),
                              enabled: enabled,
                              neutralTick: true,
                              preview: preview != null,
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
