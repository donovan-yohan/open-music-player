import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/engine/macos_signed_queue_transport.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_beats.dart';

void main() {
  final output = Object(), rendition = Object();
  DesktopDjSourceKey key({int assignment = 4, Object? file}) => (
        slot: DesktopDjSlot.a,
        output: output,
        outputEpoch: 1,
        sourceId: 3,
        generation: 5,
        assignmentSequence: assignment,
        occurrenceId: 'same-occurrence',
        queueItemId: 'same-item',
        rendition: file ?? rendition,
      );
  const extent = (rateHz: 48000, frames: 900000);
  final beats = List.generate(24, (i) => 1317 + (i * 21831) + (i % 3) * 41);

  test('four-beat jumps preserve measured phase without extrapolation', () {
    final grid = DesktopDjBeatGrid.fromQualifiedSource(
        key: key(),
        extent: extent,
        beatFrames: [30, 110, 270, 310, 450, 570, 650])!;
    // 20.5 / 80 of a beat maps into a 120-frame interval.
    expect(grid.jumpAt(50.5, forward: true), 480.75);
    expect(grid.jumpAt(480.75, forward: false), 50.5);
    expect(grid.jumpAt(270, forward: true), 650);
    expect(grid.jumpAt(650, forward: false), 270);
    expect(grid.jumpAt(270.01, forward: true), isNull);
    expect(grid.jumpAt(449.99, forward: false), isNull);
    for (final frame in [
      29.99,
      650.01,
      900000.0,
      double.nan,
      double.infinity
    ]) {
      expect(grid.jumpAt(frame, forward: true), isNull);
      expect(grid.jumpAt(frame, forward: false), isNull);
    }
  });

  test('loops use complete measured intervals including the last one', () {
    final grid = DesktopDjBeatGrid.fromQualifiedSource(
        key: key(), extent: extent, beatFrames: beats)!;
    expect(
        SignedQueueLoopSize.values.map((size) => size.beats), [1, 2, 4, 8, 16]);
    for (final size in SignedQueueLoopSize.values) {
      final last = beats.length - 1 - size.beats;
      for (final cursor in [beats[last].toDouble(), beats[last + 1] - .01]) {
        expect(grid.loopAt(cursor, size),
            (start: beats[last].toDouble(), end: beats.last.toDouble()));
        expect(grid.largestLoopAt(cursor), size);
      }
      for (final invalid in [
        beats.first - .01,
        beats[last + 1].toDouble(),
        beats.last.toDouble(),
        extent.frames - .01,
        double.nan,
        double.infinity
      ]) {
        expect(grid.loopAt(invalid, size), isNull);
      }
    }
    expect(grid.largestLoopAt(beats.last.toDouble()), isNull);
    expect(grid.largestLoopAt(null), isNull);
  });

  test('qualified phase uses measured ordinals, independent explicit origins',
      () {
    final grid = DesktopDjBeatGrid.fromQualifiedSource(
      key: key(),
      extent: extent,
      beatFrames: beats,
      meter: (beatsPerBar: 4, beatUnit: 4),
      barAnchorFrame: beats[2],
      cycleOriginFrame: beats[6],
    )!;
    expect(grid.phaseAt(beats[0].toDouble()), (barBeat: 2, cycleBeat: 10));
    expect(grid.phaseAt(beats[2].toDouble()), (barBeat: 0, cycleBeat: 12));
    expect(grid.phaseAt(beats[6] - .01), (barBeat: 3, cycleBeat: 15));
    expect(grid.phaseAt(beats[6].toDouble()), (barBeat: 0, cycleBeat: 0));
    expect(grid.phaseAt(beats[22].toDouble()), (barBeat: 0, cycleBeat: 0));
    expect(grid.phaseAt(beats.last.toDouble()), (barBeat: 1, cycleBeat: 1));
    for (final outside in [
      beats.first - .01,
      beats.last + .01,
      double.nan,
      null
    ]) {
      expect(grid.phaseAt(outside), isNull);
    }
    expect(grid.matches(key(), extent), isTrue);
    for (final replacement in [key(assignment: 6), key(file: Object())]) {
      expect(grid.matches(replacement, extent), isFalse);
    }
    expect(grid.matches(key(), (rateHz: 44100, frames: 900000)), isFalse);
    beats[6] += 17;
    expect(grid.phaseAt((beats[6] - 1).toDouble()), (barBeat: 0, cycleBeat: 0));
    beats[6] -= 17;
  });

  test('reject bad beat positions and withhold only unqualified phase', () {
    DesktopDjBeatGrid? grid(List<int> frames,
            {int? anchor, int? group, int unit = 4}) =>
        DesktopDjBeatGrid.fromQualifiedSource(
          key: key(),
          extent: extent,
          beatFrames: frames,
          meter: (beatsPerBar: 4, beatUnit: unit),
          barAnchorFrame: anchor,
          cycleOriginFrame: group,
        );
    for (final invalid in [
      <int>[],
      [-1, 10],
      [1, 9, 2],
      [1, 1],
      [1, extent.frames]
    ]) {
      expect(grid(invalid), isNull);
    }
    expect(grid(beats, group: beats[4])!.phaseAt(beats[5].toDouble()), isNull);
    expect(grid(beats, anchor: beats.first + 1)!.phaseAt(beats[5].toDouble()),
        isNull);
    expect(
        grid(beats, anchor: beats.first, group: beats[4], unit: 8)!
            .phaseAt(beats[5].toDouble()),
        isNull);
    for (final group in [null, beats[4] + 1, beats[5]]) {
      expect(
          grid(beats, anchor: beats.first, group: group)!
              .phaseAt(beats[5].toDouble()),
          (barBeat: 1, cycleBeat: null));
    }
  });

  testWidgets('observed phase weights stop at both verified downbeats',
      (tester) async {
    final frames = List.generate(26, (i) => 1000 * (i + 1));
    final grid = DesktopDjBeatGrid.fromQualifiedSource(
      key: key(),
      extent: (rateHz: 48000, frames: 32000),
      beatFrames: frames,
      barAnchorFrame: frames[5],
      cycleOriginFrame: frames[5],
      observedEndFrame: frames[21],
    )!;
    expect(grid.phaseAt(frames[5] - .25), isNull);
    expect(grid.phaseAt(frames[21] + .25), isNull);
    expect(grid.phaseAt(frames[20].toDouble()), (barBeat: 3, cycleBeat: 15));
    await tester.runAsync(() async {
      const size = ui.Size(300, 12);
      final recorder = ui.PictureRecorder();
      DesktopDjBeatNotches(grid, 15000, .625, const ui.Color(0xffffffff))
          .paint(ui.Canvas(recorder), size);
      final picture = recorder.endRecording();
      final image =
          await picture.toImage(size.width.toInt(), size.height.toInt());
      try {
        final pixels = (await image.toByteData())!;
        int widthAt(int beat, int y) {
          final x = frames[beat] ~/ 100;
          return [
            for (var px = x - 4; px <= x + 4; px++)
              if (pixels.getUint8((y * image.width + px) * 4 + 3) > 0) px,
          ].length;
        }

        // Beats one bar before and after the observed run are still drawn,
        // but neither is allowed to become a projected downbeat.
        expect([widthAt(1, 2), widthAt(25, 2)], [1, 1]);
        expect([widthAt(1, 5), widthAt(25, 5)], [0, 0]);
        expect([widthAt(5, 8), widthAt(21, 8)], [4, 4]);
        expect(widthAt(9, 5), 2);
      } finally {
        image.dispose();
        picture.dispose();
      }
    });
  });
}
