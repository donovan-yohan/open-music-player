part of 'desktop_queue_dj_view.dart';

typedef _MeterKey = (DesktopDjReadKey, DesktopDjSourceKey?);
typedef _MeterInk = (DesktopDjPeak, DesktopDjPeak, DesktopDjPeak?);

// Do not re-light the last callback on a stalled/held poll. The timer only
// expires stale data; it never generates motion or integrates audio levels.
class _MeterReadback extends ValueNotifier<(_MeterKey, _MeterInk)?> {
  _MeterReadback() : super(null);

  Object? _output;
  int _end = 0, _expires = 0;

  void expire(int tick) {
    if (tick >= _expires) value = null;
  }

  void receive(_MeterKey key, DesktopDjDeckFrame? frame, int sent, int now) {
    // A cursor can lead the completed callback. Only an omitted field on
    // that same pair may coast to the original expiry, never explicit null.
    if (frame?.metersOmitted == true && value?.$1 == key) return;
    final sample = frame?.meters;
    final ((a, _), b) = key;
    final peer =
        b == null ? null : (b.sourceId, b.generation, b.assignmentSequence);
    if (sample == null ||
        sample.peer != peer ||
        (b != null &&
            (a.output != b.output || a.outputEpoch != b.outputEpoch))) {
      value = null;
      return;
    }
    if (now - sent >= 4 || (_output == a.output && sample.end <= _end)) return;
    _output = a.output;
    _end = sample.end;
    _expires = sent + 4;
    value = (key, (sample.a, sample.master, sample.b));
  }
}

class _MeterBank extends StatelessWidget {
  const _MeterBank(this.readback, this.visit, this.route);
  final _MeterReadback readback;
  final DesktopQueueDjVisit visit;
  final int route;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
        child: ValueListenableBuilder(
          valueListenable: readback,
          builder: (context, read, _) {
            final a = visit.waveformSource(DesktopDjSlot.a)?.key;
            final b = visit.waveformSource(DesktopDjSlot.b)?.key;
            final ink = read?.$1 == ((a, route), b) ? read?.$2 : null;
            return Row(children: [
              _meter(context, 'A', ink?.$1),
              const SizedBox(width: 8),
              _meter(context, 'Master', ink?.$2),
              const SizedBox(width: 8),
              _meter(context, 'B', ink?.$3),
            ]);
          },
        ),
      );

  Widget _meter(BuildContext context, String name, DesktopDjPeak? peak) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    String level(double v) => v == 0
        ? 'silent'
        : '${(20 * math.log(v) / math.ln10).toStringAsFixed(1)} dBFS';
    final label = name == 'Master' ? name : 'Deck $name';
    return Expanded(
      flex: name == 'Master' ? 3 : 2,
      child: Semantics(
        key: ValueKey('queue_dj_meter_$name'),
        container: true,
        excludeSemantics: true,
        label: '$label output peak',
        value: peak == null
            ? 'Unavailable'
            : 'Left ${level(peak.left)}, right ${level(peak.right)}'
                '${peak.clip != 0 ? ', clip' : ''}',
        child: Row(children: [
          Text(name, style: theme.textTheme.labelSmall?.copyWith(height: 1)),
          const SizedBox(width: 4),
          Expanded(
            child: CustomPaint(
              key: ValueKey('queue_dj_meter_ink_$name'),
              size: const Size.fromHeight(10),
              painter: _PeakPainter(peak, colors),
            ),
          ),
        ]),
      ),
    );
  }
}

class _PeakPainter extends CustomPainter {
  const _PeakPainter(this.peak, this.colors);
  final DesktopDjPeak? peak;
  final ColorScheme colors;

  @override
  void paint(Canvas canvas, Size size) {
    final p = peak;
    if (size.width < 7) return;
    final paint = Paint();
    void lane(double y, double level, int bit) {
      final length = size.width - 6;
      final rail = Rect.fromLTWH(0, y, length, 4);
      canvas.drawRect(rail, paint..color = colors.outlineVariant);
      if (p == null) return;
      if (level > 0) {
        // -48 dBFS to full scale. The red end lamp is independent of decay.
        final db = 20 * math.log(level) / math.ln10;
        final fill = length * (1 + db / 48).clamp(0.0, 1.0);
        canvas.drawRect(Rect.fromLTWH(0, y, fill, 4),
            paint..color = db >= -3 ? colors.primary : colors.secondary);
      }
      canvas.drawRect(
          Rect.fromLTWH(length + 2, y, 4, 4),
          paint
            ..color = p.clip & bit == 0 ? colors.outlineVariant : colors.error);
    }

    lane(0, p?.displayLeft ?? 0, 1);
    lane(6, p?.displayRight ?? 0, 2);
  }

  @override
  bool shouldRepaint(_PeakPainter oldDelegate) =>
      peak != oldDelegate.peak || colors != oldDelegate.colors;
}
