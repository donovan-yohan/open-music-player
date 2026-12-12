import 'package:flutter/material.dart';

import '../../core/engine/macos_signed_queue_transport.dart';
import '../../core/engine/signed_queue_source_extent.dart';
import 'desktop_queue_dj_motion.dart';

/// An optional route-scoped publication. Missing data never triggers a read.
final class DesktopDjBeatGrids {
  const DesktopDjBeatGrids({this.a, this.b, this.commandForSlot});

  // Raster fixtures have no command grant. Only the authenticated timing read
  // can supply a live capture for its exact source and account.
  final SignedQueueLoopGrid? Function(DesktopDjSlot)? commandForSlot;

  final DesktopDjBeatGrid? a, b;

  DesktopDjBeatGrid? forSlot(DesktopDjSlot slot) =>
      slot == DesktopDjSlot.a ? a : b;
}

typedef DesktopDjBeatPhase = ({int barBeat, int? cycleBeat});

/// Immutable beat presentation input. The caller must already have proven
/// rendition, assignment and exact decoded extent. This validates array shape
/// and exact anchors once; it cannot qualify analysis or mint authority.
final class DesktopDjBeatGrid {
  DesktopDjBeatGrid._(this.key, this.extent, this._frames, this._bar,
      this._cycle, this._observedEnd);

  static DesktopDjBeatGrid? fromQualifiedSource({
    required DesktopDjSourceKey key,
    required SignedQueueExtent extent,
    required Iterable<int> beatFrames,
    ({int beatsPerBar, int beatUnit})? meter,
    int? barAnchorFrame,
    int? cycleOriginFrame,
    // Unknown global meter can still support a counted four-beat run between
    // exact observed downbeats. Its heavier marks never leave that run.
    int? observedEndFrame,
  }) {
    if (extent.rateHz <= 0 || extent.frames <= 0) return null;
    final frames = List<int>.unmodifiable(beatFrames);
    if (frames.isEmpty || frames.last >= extent.frames) return null;
    var previous = -1;
    int? bar, cycle, observedEnd;
    for (var i = 0; i < frames.length; i++) {
      final frame = frames[i];
      if (frame <= previous) return null;
      previous = frame;
      if (frame == barAnchorFrame) bar = i;
      if (frame == cycleOriginFrame) cycle = i;
      if (frame == observedEndFrame) observedEnd = i;
    }
    if (observedEndFrame != null) {
      if (meter != null ||
          bar == null ||
          observedEnd == null ||
          observedEnd <= bar ||
          (observedEnd - bar) % 4 != 0) {
        bar = null;
        observedEnd = null;
      }
    } else if (meter != (beatsPerBar: 4, beatUnit: 4)) {
      bar = null;
    }
    if (bar == null ||
        cycle == null ||
        (cycle - bar) % 4 != 0 ||
        (observedEnd != null && (cycle != bar || observedEnd - bar < 16))) {
      cycle = null;
    }
    return DesktopDjBeatGrid._(key, extent, frames, bar, cycle, observedEnd);
  }

  final DesktopDjSourceKey key;
  final SignedQueueExtent extent;
  final List<int> _frames;
  final int? _bar, _cycle, _observedEnd;

  bool matches(DesktopDjSourceKey? key, SignedQueueExtent? extent) =>
      this.key == key && this.extent == extent;

  int _bound(double frame, int lo, int hi, {bool after = false}) {
    while (lo < hi) {
      final mid = lo + (hi - lo) ~/ 2;
      final beat = _frames[mid];
      if (beat < frame || (after && beat == frame)) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  int _beatAt(double frame) =>
      frame.isFinite ? _bound(frame, 0, _frames.length, after: true) - 1 : -1;

  /// A marker maps to a marker, even at the last measured beat. Between
  /// markers both intervals must be known, and their lengths can differ.
  double? jumpAt(double frame, {required bool forward}) {
    final from = _beatAt(frame);
    final to = from + (forward ? 4 : -4);
    if (from < 0 || to < 0 || to >= _frames.length) return null;
    final offset = frame - _frames[from];
    if (offset == 0) return _frames[to].toDouble();
    if (from + 1 >= _frames.length || to + 1 >= _frames.length) return null;
    final fraction = offset / (_frames[from + 1] - _frames[from]);
    return _frames[to] + fraction * (_frames[to + 1] - _frames[to]);
  }

  /// Repaint the chooser only when the set of complete sizes changes.
  SignedQueueLoopSize? largestLoopAt(double? frame) {
    if (frame == null) return null;
    final first = _beatAt(frame);
    if (first < 0) return null;
    for (final size in SignedQueueLoopSize.values.reversed) {
      if (first + size.beats < _frames.length) return size;
    }
    return null;
  }

  /// Complete observed intervals only. Neither bar phase nor BPM is used.
  SignedQueueLoopRange? loopAt(double frame, SignedQueueLoopSize size) {
    final first = _beatAt(frame);
    if (first < 0 || first + size.beats >= _frames.length) return null;
    return (
      start: _frames[first].toDouble(),
      end: _frames[first + size.beats].toDouble()
    );
  }

  /// Zero-based counted phase. Do not extrapolate time beyond the first or
  /// last measured beat. A known bar does not imply a known cycle origin.
  DesktopDjBeatPhase? phaseAt(double? frame) {
    final bar = _bar;
    final observedEnd = _observedEnd;
    if (bar == null ||
        frame == null ||
        !frame.isFinite ||
        frame < _frames.first ||
        frame > _frames.last ||
        (observedEnd != null &&
            (frame < _frames[bar] || frame > _frames[observedEnd]))) {
      return null;
    }
    final beat = _bound(frame, 0, _frames.length, after: true) - 1;
    final cycle = _cycle;
    return (
      barBeat: (beat - bar) % 4,
      cycleBeat: cycle == null ? null : (beat - cycle) % 16
    );
  }

  int _nextPhaseMark(int? origin, int stride, int first, int limit) {
    if (origin == null) return limit;
    final observedEnd = _observedEnd;
    final bar = _bar;
    final start =
        observedEnd != null && bar != null && first < bar ? bar : first;
    final mark = start + (origin - start) % stride;
    return observedEnd != null && mark > observedEnd ? limit : mark;
  }
}

final class DesktopDjBeatNotches extends CustomPainter {
  DesktopDjBeatNotches(this.grid, this.centerFrame, this.seconds, this.ink,
      {this.liveCursor})
      : super(repaint: liveCursor?.samples);

  final DesktopDjBeatGrid grid;
  final double centerFrame, seconds;
  final Color ink;
  final DesktopDjSourceCursor? liveCursor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || !seconds.isFinite || seconds <= 0) return;
    final cursor = liveCursor;
    final center = cursor == null ? centerFrame : cursor.frame;
    if (center == null || !center.isFinite) return;
    final frames = grid._frames;
    final span = seconds * grid.extent.rateHz;
    final bucket = 4 * span / size.width;
    int bucketAt(double frame) => (frame / bucket).floor();
    // Include partial buckets at the edges. The viewport clips the ink, but
    // a cursor move cannot flip the selected ordinal in an interior bucket.
    final firstFrame = bucketAt(center - span / 2) * bucket;
    final lastFrame = (bucketAt(center + span / 2) + 1) * bucket;
    final limit = grid._bound(lastFrame, 0, frames.length);
    final paint = Paint()..isAntiAlias = false;
    final thinInk = ink.withValues(alpha: .60);
    final barInk = ink.withValues(alpha: .83);
    for (var i = grid._bound(firstFrame, 0, limit); i < limit;) {
      // Distant beats keep one notch each. In a crowding interval, find
      // the heaviest real ordinal directly, without walking hidden beats
      // or building a per-frame list. Never invent an intermediate mark.
      final cutoff = (bucketAt(frames[i].toDouble()) + 1) * bucket;
      final end = i + 1 < limit && frames[i + 1] < cutoff
          ? grid._bound(cutoff, i + 2, limit)
          : i + 1;
      final nextCycle = grid._nextPhaseMark(grid._cycle, 16, i, limit);
      final nextBar = grid._nextPhaseMark(grid._bar, 4, i, limit);
      final (index, width, height, color) = nextCycle < end
          ? (nextCycle, 4.0, 10.0, ink)
          : nextBar < end
              ? (nextBar, 2.0, 7.0, barInk)
              : (i, 1.0, 4.0, thinInk);
      final x = size.width * (0.5 + (frames[index] - center) / span);
      paint.color = color;
      canvas.drawRect(Rect.fromLTWH(x - width / 2, 0, width, height), paint);
      i = end;
    }
  }

  @override
  bool shouldRepaint(covariant DesktopDjBeatNotches old) =>
      old.grid != grid ||
      old.liveCursor != liveCursor ||
      old.centerFrame != centerFrame ||
      old.seconds != seconds ||
      old.ink != ink;
}

/// A sibling of the moving plot, not in its frame builder. Only the discrete
/// phase invalidates this widget; a grid without a bar needs no frame listener.
class DesktopDjBeatCounter extends StatefulWidget {
  const DesktopDjBeatCounter({
    super.key,
    required this.slot,
    required this.cursor,
    required this.grid,
  });

  final DesktopDjSlot slot;
  final DesktopDjSourceCursor? cursor;
  final DesktopDjBeatGrid? grid;

  @override
  State<DesktopDjBeatCounter> createState() => _DesktopDjBeatCounterState();
}

class _DesktopDjBeatCounterState extends State<DesktopDjBeatCounter> {
  DesktopDjBeatPhase? _phase;
  DesktopDjBeatGrid? _observed;

  DesktopDjBeatPhase? _read() => _observed?.phaseAt(widget.cursor?.frame);

  void _onFrame() {
    final phase = _read();
    if (_phase != phase) setState(() => _phase = phase);
  }

  void _bind() {
    final grid = widget.grid;
    final cursor = widget.cursor;
    _observed = grid != null &&
            cursor != null &&
            grid._bar != null &&
            grid.matches(cursor.source.key, cursor.source.extent)
        ? grid
        : null;
    if (_observed != null) cursor!.samples.addListener(_onFrame);
    _phase = _read();
  }

  @override
  void initState() {
    super.initState();
    _bind();
  }

  @override
  void didUpdateWidget(covariant DesktopDjBeatCounter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_observed != null) oldWidget.cursor?.samples.removeListener(_onFrame);
    _bind();
  }

  @override
  void dispose() {
    if (_observed != null) widget.cursor?.samples.removeListener(_onFrame);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final phase = _phase;
    final cycle = phase?.cycleBeat;
    return Semantics(
      label: 'Deck ${widget.slot.name.toUpperCase()} beat count',
      value: phase == null
          ? 'Unavailable'
          : 'Beat ${phase.barBeat + 1} of 4${cycle == null ? '' : ', cycle ${cycle + 1} of 16'}',
      child: RepaintBoundary(
        child: CustomPaint(
          size: const Size(30, 10),
          painter: _CounterInk(phase, Theme.of(context).colorScheme.onSurface),
        ),
      ),
    );
  }
}

final class _CounterInk extends CustomPainter {
  const _CounterInk(this.phase, this.ink);

  final DesktopDjBeatPhase? phase;
  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = ink.withValues(alpha: .36);
    canvas.drawRect(const Rect.fromLTWH(0, 0, 30, 1), paint);
    for (var i = 0; i < 4; i++) {
      canvas.drawRect(Rect.fromLTWH(i * 8.0, 4, 6, 6), paint);
    }
    final bar = phase?.barBeat;
    if (bar == null) return;
    paint.color = ink;
    canvas.drawRect(Rect.fromLTWH(bar * 8.0, 4, 6, 6), paint);
    final cycle = phase?.cycleBeat;
    if (cycle != null) {
      canvas.drawRect(Rect.fromLTWH(0, 0, 30 * (cycle + 1) / 16, 1), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _CounterInk old) =>
      old.phase != phase || old.ink != ink;
}
