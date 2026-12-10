part of 'desktop_queue_dj_view.dart';

class _StemControls extends StatelessWidget {
  const _StemControls(this.visit);
  final DesktopQueueDjVisit visit;

  @override
  Widget build(BuildContext context) {
    final label = Theme.of(context).textTheme.labelSmall;
    Widget knob(DesktopDjSlot slot, int role, String name) => Expanded(
          child: !visit.hasStemSlot(slot)
              ? const SizedBox.shrink()
              : Center(
                  child: _StemKnob(
                  key: ValueKey(
                      'queue_dj_stem_${slot.name}_${signedQueueStemRoles[role]}'),
                  label: 'Deck ${slot.name.toUpperCase()} estimated $name',
                  applied: visit.stemGain(slot, role),
                  target: visit.stemGainTarget(slot, role),
                )),
        );
    const names = ['Vocals', 'Melody', 'Bass', 'Kick', 'Percussion'];
    return Column(children: [
      Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
        Text('A', style: label),
        Text('Estimated stems', style: label),
        Text('B', style: label),
      ]),
      for (var role = 0; role < names.length; role++)
        Expanded(
            child: Row(children: [
          knob(DesktopDjSlot.a, role, names[role]),
          SizedBox(
              width: 70,
              child:
                  Text(names[role], style: label, textAlign: TextAlign.center)),
          knob(DesktopDjSlot.b, role, names[role]),
        ])),
    ]);
  }
}

class _StemKnob extends StatefulWidget {
  const _StemKnob(
      {super.key,
      required this.label,
      required this.applied,
      required this.target});
  final String label;
  final double applied;
  final ({Object generation, ValueChanged<double>? commit})? target;

  @override
  State<_StemKnob> createState() => _StemKnobState();
}

class _StemKnobState extends State<_StemKnob> {
  final _down = <int>{};
  int? _pointer;
  ({Object generation, ValueChanged<double>? commit})? _target;
  double? _draft;
  double _start = 0;

  void _clear() {
    _pointer = null;
    _target = null;
    _draft = null;
  }

  @override
  void didUpdateWidget(covariant _StemKnob oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_target?.generation != widget.target?.generation) _clear();
  }

  @override
  Widget build(BuildContext context) {
    final commit = widget.target?.commit;
    String percent(double gain) => '${(gain * 100).round()}%';
    return Semantics(
      label: widget.label,
      slider: true,
      value: percent(widget.applied),
      enabled: commit != null,
      increasedValue:
          commit == null ? null : percent((widget.applied + .1).clamp(0, 1)),
      decreasedValue:
          commit == null ? null : percent((widget.applied - .1).clamp(0, 1)),
      onIncrease: commit == null
          ? null
          : () => commit((widget.applied + .1).clamp(0, 1)),
      onDecrease: commit == null
          ? null
          : () => commit((widget.applied - .1).clamp(0, 1)),
      onTap: commit == null ? null : () => commit(widget.applied == 0 ? 1 : 0),
      child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) {
            if (!_down.add(e.pointer)) return;
            if (_down.length != 1) {
              setState(_clear);
              return;
            }
            if (commit == null || e.buttons != kPrimaryButton) return;
            _pointer = e.pointer;
            _target = widget.target;
            _start = e.position.dx;
          },
          onPointerMove: (e) {
            if (e.pointer != _pointer) return;
            if ((_start - e.position.dx).abs() > 3 || _draft != null) {
              setState(() => _draft =
                  (widget.applied + (e.position.dx - _start) / 80).clamp(0, 1));
            }
          },
          onPointerCancel: (e) {
            _down.remove(e.pointer);
            if (_pointer == e.pointer) setState(_clear);
          },
          onPointerUp: (e) {
            _down.remove(e.pointer);
            if (_pointer != e.pointer) return;
            final captured = _target,
                value = _draft ?? (widget.applied == 0 ? 1.0 : 0.0);
            setState(_clear);
            if (captured?.generation == widget.target?.generation) {
              captured?.commit?.call(value);
            }
          },
          child: SizedBox.square(
              dimension: 32,
              child: Center(
                  child: DesktopQueueDjDial(
                      diameter: 24,
                      position: _draft ?? widget.applied,
                      enabled: widget.target != null,
                      preview: _draft != null)))),
    );
  }
}
