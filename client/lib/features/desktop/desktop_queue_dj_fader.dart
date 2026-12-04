import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/engine/macos_signed_queue_transport.dart';
import 'desktop_queue_dj_control_region.dart';
import 'desktop_queue_dj_visit.dart';

class DesktopQueueDjChannelFaders extends StatelessWidget {
  const DesktopQueueDjChannelFaders({super.key, required this.visit});

  final DesktopQueueDjVisit visit;

  @override
  Widget build(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: _fader(DesktopDjSlot.a)),
          Center(
              child:
                  Text('Volume', style: Theme.of(context).textTheme.bodySmall)),
          Expanded(child: _fader(DesktopDjSlot.b)),
        ],
      );

  Widget _fader(DesktopDjSlot slot) => DesktopQueueDjControlRegion(
        child: ListenableBuilder(
          listenable: visit.stripChanges(slot, SignedQueueToneControl.fader),
          builder: (context, _) => _ChannelFader(visit: visit, slot: slot),
        ),
      );
}

class _ChannelFader extends StatefulWidget {
  const _ChannelFader({required this.visit, required this.slot});

  final DesktopQueueDjVisit visit;
  final DesktopDjSlot slot;

  @override
  State<_ChannelFader> createState() => _ChannelFaderState();
}

class _ChannelFaderState extends State<_ChannelFader> {
  final _down = <int>{};
  int? _pointer;
  DesktopQueueDjFaderInput? _contact;
  double? _draft;
  bool _focused = false;

  void _finish({required bool cancel}) {
    if (cancel) _contact?.cancel();
    setState(() {
      _pointer = null;
      _contact = null;
      _draft = null;
    });
  }

  @override
  void dispose() {
    _contact?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visit = widget.visit, slot = widget.slot;
    final side = slot.name.toUpperCase();
    final applied = visit.appliedFader(slot);
    final offer = visit.captureFader(slot);
    final enabled = offer != null;
    final draft = _contact?.isCurrent() == true ? _draft : null;
    final preview = draft ??
        visit.submittedStripPreview(slot, SignedQueueToneControl.fader);
    final shown = preview ?? applied;
    final colors = Theme.of(context).colorScheme;
    final label = 'Deck $side channel volume';
    double step(int direction, double? base) =>
        ((base ?? 1) + direction * SignedQueueToneControl.fader.step)
            .clamp(0.0, 1.0);
    // Resolve each relative action when it runs, even if the previous action
    // has not rebuilt this control or received its exact mixer receipt.
    double stepFromIntent(int direction) => step(
        direction,
        visit.submittedStripPreview(slot, SignedQueueToneControl.fader) ??
            visit.appliedFader(slot));
    String readback(double? value) =>
        value == null ? 'Unavailable' : '${(100 * value).round()}%';
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 80, maxWidth: 48),
        child: Semantics(
          key: ValueKey('queue_dj_strip_${side}_fader'),
          container: true,
          label: label,
          slider: true,
          enabled: enabled,
          value: readback(applied),
          onIncrease: enabled ? () => offer.submit(stepFromIntent(1)) : null,
          onDecrease: enabled ? () => offer.submit(stepFromIntent(-1)) : null,
          increasedValue: enabled ? readback(step(1, applied)) : null,
          decreasedValue: enabled ? readback(step(-1, applied)) : null,
          child: Tooltip(
            excludeFromSemantics: true,
            message: '$label • ${readback(applied)}',
            child: Focus(
              canRequestFocus: applied != null,
              onFocusChange: (focused) => setState(() => _focused = focused),
              onKeyEvent: (_, event) {
                if (event is! KeyDownEvent) return KeyEventResult.ignored;
                if (event.logicalKey == LogicalKeyboardKey.escape &&
                    _pointer != null) {
                  _finish(cancel: true);
                  return KeyEventResult.handled;
                }
                if (offer == null) return KeyEventResult.ignored;
                final value = switch (event.logicalKey) {
                  LogicalKeyboardKey.arrowUp => stepFromIntent(1),
                  LogicalKeyboardKey.arrowDown => stepFromIntent(-1),
                  LogicalKeyboardKey.home => 0.0,
                  LogicalKeyboardKey.end => 1.0,
                  _ => null,
                };
                if (value == null) return KeyEventResult.ignored;
                _finish(cancel: true);
                offer.submit(value);
                return KeyEventResult.handled;
              },
              child: LayoutBuilder(builder: (context, bounds) {
                const thumbHeight = 10.0;
                final travel = (bounds.maxHeight - thumbHeight)
                    .clamp(0.0, double.infinity);
                void update(PointerEvent event) {
                  final contact = _contact;
                  if (contact?.isCurrent() != true || travel == 0) return;
                  // Use the current axis geometry, not the pointer-down hit transform.
                  final box = context.findRenderObject()! as RenderBox;
                  final y = box.globalToLocal(event.position).dy;
                  final value = (.5 + (bounds.maxHeight / 2 - y) / travel)
                      .clamp(0.0, 1.0);
                  if (value == _draft) return;
                  setState(() => _draft = value);
                  contact!.submit(value);
                }

                return MouseRegion(
                  cursor: enabled
                      ? SystemMouseCursors.resizeUpDown
                      : MouseCursor.defer,
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (event) {
                      if (!_down.add(event.pointer)) return;
                      if (_down.length > 1) {
                        if (_pointer != null) _finish(cancel: true);
                        return;
                      }
                      if (offer?.isCurrent() != true ||
                          event.buttons != kPrimaryButton) {
                        return;
                      }
                      Focus.of(context, createDependency: false).requestFocus();
                      _pointer = event.pointer;
                      _contact = offer;
                      update(event);
                    },
                    onPointerMove: (event) {
                      if (event.pointer == _pointer) update(event);
                    },
                    onPointerUp: (event) {
                      _down.remove(event.pointer);
                      if (event.pointer != _pointer) return;
                      update(event);
                      _finish(cancel: false);
                    },
                    onPointerCancel: (event) {
                      _down.remove(event.pointer);
                      if (event.pointer == _pointer) _finish(cancel: true);
                    },
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                          border: _focused
                              ? Border.all(color: colors.primary)
                              : null),
                      child: SizedBox.expand(
                        child: Stack(alignment: Alignment.center, children: [
                          SizedBox(
                              width: 4,
                              height: travel,
                              child: ColoredBox(color: colors.outlineVariant)),
                          if (shown != null)
                            Positioned(
                                top: (1 - shown) * travel,
                                child: SizedBox(
                                    width: 20,
                                    height: thumbHeight,
                                    child: ColoredBox(
                                        color: preview == null
                                            ? colors.onSurface
                                            : colors.secondary))),
                        ]),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
        ),
      ),
    );
  }
}
