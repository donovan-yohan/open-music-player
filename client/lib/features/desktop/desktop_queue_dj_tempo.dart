import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/engine/macos_signed_queue_transport.dart';

typedef DesktopDjTempoControl = ({
  int? tempoSequence,
  double baseRate,
  double minSpeed,
  double maxSpeed
});

/// Fader and fine edits preview the same target, independently of live BPM.
class DesktopDjTempo extends StatefulWidget {
  const DesktopDjTempo(
      {super.key,
      required this.side,
      required this.frame,
      required this.matchStarted,
      required this.beginEdit,
      required this.submit});

  final String side;
  final DesktopDjTempoControl? frame;
  final Listenable matchStarted;
  final VoidCallback Function() beginEdit;
  final Future<DesktopDjTempoResult> Function(double) submit;

  @override
  State<DesktopDjTempo> createState() => _DesktopDjTempoState();
}

class _DesktopDjTempoState extends State<DesktopDjTempo> {
  double? _requested, _unsent;
  bool _sending = false;
  Timer? _expiry;

  @override
  void initState() {
    super.initState();
    widget.matchStarted.addListener(_discardPreview);
  }

  // Match can replace a submitted target between two renderer samples.
  void _discardPreview() {
    if (_requested == null) return;
    _expiry?.cancel();
    setState(() => _requested = null);
  }

  @override
  void didUpdateWidget(covariant DesktopDjTempo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.matchStarted != widget.matchStarted) {
      oldWidget.matchStarted.removeListener(_discardPreview);
      widget.matchStarted.addListener(_discardPreview);
    }
    if (_requested == widget.frame?.baseRate && _unsent == null) {
      _expiry?.cancel();
      _requested = null;
    }
  }

  void _step(double delta) {
    final frame = widget.frame;
    if (!mounted || frame == null) return;
    // Read at activation, not build: successive presses can precede a frame.
    final current = _requested ?? frame.baseRate;
    // Remove floating-point drift at unity without snapping a continuous
    // fader or controller value to the displayed tenth of a percent.
    final next = ((current + delta) * 1e12).round() / 1e12;
    final speed = next.clamp(frame.minSpeed, frame.maxSpeed);
    if (speed != current) _change(speed);
  }

  void _change(double speed) {
    if (!mounted) return;
    setState(() {
      _requested = _unsent = speed;
      _expiry?.cancel();
    });
    if (!_sending) unawaited(_send(widget.submit));
  }

  Future<void> _send(
      Future<DesktopDjTempoResult> Function(double) submit) async {
    _sending = true;
    final finish = widget.beginEdit();
    try {
      while (mounted && _unsent != null) {
        final speed = _unsent!;
        _unsent = null;
        var result = await submit(speed);
        // Only the current target spends this retry budget. A new edit
        // can replace it while either the reply or the backoff is pending.
        for (var retries = 0;
            mounted &&
                _unsent == null &&
                result == DesktopDjTempoResult.pending &&
                retries < 32;
            retries++) {
          await Future<void>.delayed(const Duration(milliseconds: 16));
          if (!mounted || _unsent != null) break;
          result = await submit(speed);
        }
        if (!mounted) return;
        if (_unsent != null) continue;
        if (result == DesktopDjTempoResult.submitted &&
            widget.frame?.baseRate != speed) {
          _expiry = Timer(const Duration(milliseconds: 600), () {
            if (mounted) setState(() => _requested = null);
          });
        } else {
          setState(() => _requested = null);
        }
      }
    } finally {
      _sending = false;
      finish();
    }
  }

  @override
  void dispose() {
    widget.matchStarted.removeListener(_discardPreview);
    _expiry?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final side = widget.side;
    final frame = widget.frame;
    final speed = _requested ?? frame?.baseRate;
    final percent = speed == null ? null : (speed - 1) * 100;
    final tempo = percent == null
        ? '—'
        : '${percent >= 0 ? '+' : ''}${percent.toStringAsFixed(1)}%';
    final colors = theme.colorScheme;
    final style = IconButton.styleFrom(
      minimumSize: Size.zero,
      fixedSize: const Size(24, 30),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      iconSize: 16,
    ).copyWith(
      side: WidgetStateProperty.resolveWith((states) =>
          states.contains(WidgetState.focused)
              ? BorderSide(color: colors.secondary, width: 2)
              : BorderSide(color: colors.outlineVariant)),
      foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.isEmpty ? colors.onSurface : null),
    );
    Widget action(
            String name, IconData icon, String label, VoidCallback? tap) =>
        IconButton(
          key: ValueKey('queue_dj_tempo_${name}_$side'),
          tooltip: 'Deck $side · $label',
          style: style,
          onPressed: tap,
          icon: Icon(icon),
        );
    final rail = frame == null
        ? VerticalDivider(color: colors.outlineVariant)
        : Tooltip(
            message:
                'Deck $side tempo · ±${((frame.maxSpeed - 1) * 100).round()}%',
            child: RotatedBox(
                quarterTurns: 1,
                child: Slider(
                  key: ValueKey('queue_dj_tempo_slider_$side'),
                  min: frame.minSpeed,
                  max: frame.maxSpeed,
                  value: speed!.clamp(frame.minSpeed, frame.maxSpeed),
                  onChanged: _change,
                  semanticFormatterCallback: (value) =>
                      'Deck $side tempo ${((value - 1) * 100).toStringAsFixed(1)} percent',
                )));
    return Column(mainAxisAlignment: MainAxisAlignment.center, children: [
      Text('TEMPO', style: theme.textTheme.labelSmall),
      SizedBox(
        height: 98,
        child: Row(
          textDirection: side == 'A' ? TextDirection.ltr : TextDirection.rtl,
          children: [
            Expanded(child: rail),
            Column(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
              action(
                  'decrease',
                  Icons.remove,
                  'Decrease tempo by 0.1%',
                  frame != null && speed! > frame.minSpeed
                      ? () => _step(-.001)
                      : null),
              action('reset', Icons.restart_alt, 'Reset tempo to 0%',
                  frame != null && speed != 1 ? () => _change(1) : null),
              action(
                  'increase',
                  Icons.add,
                  'Increase tempo by 0.1%',
                  frame != null && speed! < frame.maxSpeed
                      ? () => _step(.001)
                      : null),
            ]),
          ],
        ),
      ),
      Text(tempo,
          key: ValueKey('queue_dj_tempo_value_$side'),
          style: theme.textTheme.labelSmall),
    ]);
  }
}

/// This readout uses only the native callback rate, never the pointer preview.
class DesktopDjLiveBpm extends StatelessWidget {
  const DesktopDjLiveBpm(
      {super.key,
      required this.side,
      required this.nativeBpm,
      required this.rate});

  final String side;
  final double? nativeBpm, rate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final analyzed = nativeBpm;
    final effective = rate;
    final bpm = effective != null &&
            analyzed != null &&
            analyzed.isFinite &&
            analyzed > 0
        ? analyzed * effective
        : null;
    return Column(children: [
      Tooltip(
          message: analyzed == null
              ? 'Source BPM unavailable'
              : 'Live BPM · Deck $side',
          child: Semantics(
              label: 'Deck $side BPM',
              child: Text(
                bpm?.toStringAsFixed(1) ?? '—',
                key: ValueKey('queue_dj_live_bpm_$side'),
                style: theme.textTheme.titleSmall
                    ?.copyWith(fontFamily: 'IBM Plex Mono'),
              ))),
      Text('BPM', style: theme.textTheme.labelSmall),
    ]);
  }
}
