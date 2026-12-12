import 'package:flutter/material.dart';

import '../../core/engine/macos_signed_queue_transport.dart';
import 'desktop_queue_dj_visit.dart';

/// The menu never reopens the active device. Every new split open needs an
/// explicit choice; stereo remains the default even after a successful use.
class DesktopQueueDjOutputPicker extends StatefulWidget {
  const DesktopQueueDjOutputPicker({super.key, required this.visit});
  final DesktopQueueDjVisit visit;
  @override
  State<DesktopQueueDjOutputPicker> createState() => _OutputPickerState();
}

class _OutputPickerState extends State<DesktopQueueDjOutputPicker> {
  final _menu = MenuController();
  SignedQueueHeadphoneChoices? _choices;
  bool _reading = false;
  Future<void> _open() async {
    if (_menu.isOpen) {
      _menu.close();
      return;
    }
    if (_reading) return;
    final visit = widget.visit;
    setState(() => _reading = true);
    final choices = await visit.headphoneChoices();
    if (!mounted) return;
    setState(() {
      _reading = false;
      _choices = choices;
    });
    if (choices != null && identical(visit, widget.visit)) _menu.open();
  }

  void _choose(SignedQueueHeadphoneOutput? output) {
    _choices?.choose(output);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.visit.playback.nextHeadphoneOutput;
    return MenuAnchor(
        controller: _menu,
        menuChildren: [
          MenuItemButton(
              onPressed: () => _choose(null),
              child: const Text('Stereo on next open')),
          for (final output
              in _choices?.outputs ?? const <SignedQueueHeadphoneOutput>[])
            MenuItemButton(
                onPressed: () => _choose(output),
                child: Text('${output.name} · ${output.nominalRateHz} Hz')),
          if (_choices?.outputs.isEmpty == true)
            const MenuItemButton(
                child: Text('No split headphone output available')),
        ],
        builder: (context, controller, child) => TextButton.icon(
            key: const ValueKey('queue_dj_headphone_output'),
            onPressed: _reading || widget.visit.busy ? null : _open,
            icon: const Icon(Icons.headphones, size: 18),
            label: Tooltip(
                message: selected == null
                    ? 'Select output for next DJ open'
                    : '${selected.name} · ${selected.nominalRateHz} Hz',
                child: Text(selected == null
                    ? 'Next open: Stereo'
                    : 'Next open: Split'))));
  }
}

class DesktopQueueDjPhones extends StatelessWidget {
  const DesktopQueueDjPhones({super.key, required this.visit});
  final DesktopQueueDjVisit visit;
  Widget _side(BuildContext context, DesktopDjSlot slot) {
    final cue = visit.pflFor(slot), side = slot.name.toUpperCase();
    Widget build() {
      final selected = cue?.selected;
      if (cue == null || selected == null) {
        return Icon(Icons.horizontal_rule,
            key: ValueKey('queue_dj_headphone_${side}_unavailable'),
            size: 16,
            color: Theme.of(context).colorScheme.outlineVariant);
      }
      return IconButton(
          key: ValueKey('queue_dj_headphone_$side'),
          tooltip: 'Headphone cue · Deck $side',
          isSelected: selected,
          onPressed: visit.pflAction(cue),
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 40, minHeight: 20),
          style: IconButton.styleFrom(
              minimumSize: const Size(40, 20),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap),
          icon: const Icon(Icons.headphones_outlined, size: 16),
          selectedIcon: const Icon(Icons.headphones, size: 16));
    }

    return Expanded(
        child: cue == null
            ? build()
            : ListenableBuilder(listenable: cue, builder: (_, __) => build()));
  }

  Widget _blend(BuildContext context) {
    final cue = visit.pflFor(DesktopDjSlot.a);
    final style = Theme.of(context).textTheme.bodySmall;
    final title = Text('Headphones', style: style);
    if (cue == null) return title;
    return ListenableBuilder(
        listenable: cue,
        builder: (context, _) {
          final share = cue.masterShare;
          if (share == null) return title;
          String label(double value) => switch (value) {
                0 => 'Cue only',
                1 => 'Master only',
                _ => '${(value * 100).round()}% master',
              };
          final choices = {
            for (final value in [0.0, .25, .5, .75, 1.0])
              value: visit.pflAction(cue, blend: value)
          };
          final enabled = choices.values.any((action) => action != null);
          return MenuAnchor(
              key: ValueKey((cue, cue.revision, visit.inputEpoch, enabled)),
              menuChildren: [
                for (final entry in choices.entries)
                  MenuItemButton(
                      key: ValueKey('queue_dj_blend_${entry.key}'),
                      onPressed: entry.value,
                      child: Text(label(entry.key)))
              ],
              builder: (_, menu, __) => Tooltip(
                  message: 'Headphone mix · Cue to master',
                  child: TextButton(
                      key: const ValueKey('queue_dj_headphone_blend'),
                      onPressed: !enabled
                          ? null
                          : () => menu.isOpen ? menu.close() : menu.open(),
                      style: TextButton.styleFrom(
                          textStyle: style,
                          padding: EdgeInsets.zero,
                          minimumSize: const Size(104, 20),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Text(label(share)),
                        const Icon(Icons.arrow_drop_down, size: 16),
                      ]))));
        });
  }

  @override
  Widget build(BuildContext context) => SizedBox(
      height: 20,
      child: Row(children: [
        _side(context, DesktopDjSlot.a),
        _blend(context),
        _side(context, DesktopDjSlot.b)
      ]));
}
