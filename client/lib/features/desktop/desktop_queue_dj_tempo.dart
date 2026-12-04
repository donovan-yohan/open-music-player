import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/engine/macos_signed_queue_transport.dart';

typedef DesktopDjTempoControl = ({
  double baseRate,
  double minSpeed,
  double maxSpeed
});

/// The fader previews pointer intent immediately, independently of live BPM.
class DesktopDjTempo extends StatefulWidget {
  const DesktopDjTempo(
      {super.key,
      required this.side,
      required this.frame,
      required this.submit});

  final String side;
  final DesktopDjTempoControl? frame;
  final Future<DesktopDjTempoResult> Function(double) submit;

  @override
  State<DesktopDjTempo> createState() => _DesktopDjTempoState();
}

class _DesktopDjTempoState extends State<DesktopDjTempo> {
  double? _requested, _unsent;
  bool _sending = false;
  Timer? _expiry;

  @override
  void didUpdateWidget(covariant DesktopDjTempo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_requested == widget.frame?.baseRate && _unsent == null) {
      _expiry?.cancel();
      _requested = null;
    }
  }

  void _change(double speed) {
    setState(() {
      _requested = _unsent = speed;
      _expiry?.cancel();
    });
    if (!_sending) unawaited(_send(widget.submit));
  }

  Future<void> _send(
      Future<DesktopDjTempoResult> Function(double) submit) async {
    _sending = true;
    try {
      while (mounted && _unsent != null) {
        final speed = _unsent!;
        _unsent = null;
        var result = await submit(speed);
        // Only the current target spends this retry budget. A pointer edit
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
    }
  }

  @override
  void dispose() {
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
    return Column(mainAxisAlignment: MainAxisAlignment.center, children: [
      Text('TEMPO', style: theme.textTheme.labelSmall),
      SizedBox(
          height: 98,
          child: frame == null
              ? VerticalDivider(color: theme.colorScheme.outlineVariant)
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
                      )))),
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
