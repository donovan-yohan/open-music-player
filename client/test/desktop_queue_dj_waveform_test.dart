import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/app/desktop_theme.dart';
import 'package:open_music_player/app/theme.dart';
import 'package:open_music_player/core/analysis/waveform_peak_cache.dart';
import 'package:open_music_player/core/engine/macos_signed_queue_transport.dart';
import 'package:open_music_player/core/engine/signed_queue_source_extent.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_waveform.dart';
import 'package:open_music_player/models/track.dart';
import 'package:open_music_player/models/track_analysis.dart';
import 'package:open_music_player/models/waveform.dart';
import 'package:open_music_player/widgets/timeline_waveform_painter.dart';

import 'flight_theme_typography_test.dart' show loadFlightFonts;

final _output = Object();
const _surface = ValueKey('measured_lanes_raster');
Finder _cursor(String slot) =>
    find.byKey(ValueKey('queue_dj_source_cursor_$slot'));
Finder _peaks(String slot) =>
    find.byKey(ValueKey('queue_dj_source_peaks_$slot'));

void main() {
  test('source and clock are independently projected at the actual rates', () {
    final (a, peaksA) = _measured(DesktopDjSlot.a);
    final (b, peaksB) = _measured(DesktopDjSlot.b);
    final pa = projectDesktopDjWaveform(DesktopDjSlot.a, a, peaksA);
    final pb = projectDesktopDjWaveform(DesktopDjSlot.b, b, peaksB);
    expect(pa.waveform, same(peaksA.data));
    expect(pb.waveform, same(peaksB.data));
    expect(pa.waveform!.frames.first.peak,
        greaterThan(pb.waveform!.frames.first.peak));
    expect(pa.cursorSeconds, closeTo(33600.25 / 48000, 1e-12));
    expect(pb.cursorSeconds, closeTo(49600.5 / 32000, 1e-12));
    expect(pa.cursorFraction, closeTo(33600.25 / 144013, 1e-12));
    expect(pb.cursorFraction, closeTo(49600.5 / 64007, 1e-12));
    final bAdvanced = (key: b.key, extent: b.extent, sourceFrame: 64007.0);
    expect(
        projectDesktopDjWaveform(DesktopDjSlot.b, bAdvanced, peaksB)
            .cursorFraction,
        1);
    expect(projectDesktopDjWaveform(DesktopDjSlot.a, a, peaksA), pa);
    expect(projectDesktopDjWaveform(DesktopDjSlot.b, a, peaksA).cursorFraction,
        isNull);
    expect(
        projectDesktopDjWaveform(DesktopDjSlot.b, b, peaksA).waveform, isNull);
  });

  test('same-track generation and same-track occurrence reject held results',
      () async {
    final (a, analysis) = _measured(DesktopDjSlot.a);
    final (b, unaffected) = _measured(DesktopDjSlot.b);
    for (final (generation, occurrence, output, epoch) in [
      (2, 'cue-a', _output, 1),
      (1, 'same-recording-successor', _output, 1),
      (1, 'cue-a', Object(), 1),
      (1, 'cue-a', _output, 2),
    ]) {
      var current = a;
      final waiting = Completer<void>();
      final release = Completer<DesktopDjMeasuredWaveform>();
      final delivered = () async {
        waiting.complete();
        final result = await release.future;
        return projectDesktopDjWaveform(DesktopDjSlot.a, current, result);
      }();
      await waiting.future;
      final successorKey = _key(DesktopDjSlot.a, a.key.rendition,
          generation: generation,
          occurrence: occurrence,
          output: output,
          epoch: epoch);
      current = (key: successorKey, extent: a.extent, sourceFrame: 100.0);
      release.complete(analysis);
      final projected = await delivered;
      expect(projected.waveform, isNull);
      expect(projected.cursorFraction, 100 / a.extent.frames);
      expect(projectDesktopDjWaveform(DesktopDjSlot.b, b, unaffected).waveform,
          same(unaffected.data));
      final fresh = DesktopDjMeasuredWaveform(
          captured: current.key,
          measuredRendition: analysis.measuredRendition,
          measuredExtent: analysis.measuredExtent,
          data: analysis.data);
      expect(projectDesktopDjWaveform(DesktopDjSlot.a, current, fresh).waveform,
          same(analysis.data));
    }
  });

  test('vacancy, mismatched rendition/extent, and missing position stay honest',
      () {
    final (b, measured) = _measured(DesktopDjSlot.b);
    expect(projectDesktopDjWaveform(DesktopDjSlot.b, null, measured),
        (waveform: null, cursorSeconds: null, cursorFraction: null));
    final independentlyUnqualified = [
      (Object(), measured.measuredExtent, measured.data),
      // An extra decoded frame has the same floored metadata duration.
      (b.key.rendition, (rateHz: 32000, frames: 64008), measured.data),
      (b.key.rendition, (rateHz: 48000, frames: 64007), measured.data),
      (
        b.key.rendition,
        b.extent,
        measured.data.sliced(
            sourceStartMs: 250, sourceEndMs: 1000, targetSampleCount: 256)
      ),
      (
        b.key.rendition,
        b.extent,
        const TimelineWaveformData(frames: [], durationMs: 2000, analyzed: true)
      ),
    ];
    for (final (rendition, extent, waveform) in independentlyUnqualified) {
      final bad = DesktopDjMeasuredWaveform(
          captured: b.key,
          measuredRendition: rendition,
          measuredExtent: extent,
          data: waveform);
      final result = projectDesktopDjWaveform(DesktopDjSlot.b, b, bad);
      expect(result.waveform, isNull);
      expect(result.cursorSeconds, 49600.5 / 32000);
    }
    for (final frame in [null, -1.0, double.nan, double.infinity, 64007.1]) {
      final sample = (key: b.key, extent: b.extent, sourceFrame: frame);
      final result =
          projectDesktopDjWaveform(DesktopDjSlot.b, sample, measured);
      expect(result.waveform, same(measured.data));
      expect(result.cursorFraction, isNull);
    }
  });

  testWidgets(
      'measured A/B paint on separate axes; empty B has no ink or cursor',
      (tester) async {
    final (a, peaksA) = _measured(DesktopDjSlot.a);
    final (b, peaksB) = _measured(DesktopDjSlot.b);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 114);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    Widget lane(DesktopDjSlot slot, DesktopDjSourceSnapshot? source,
            DesktopDjMeasuredWaveform measurement) =>
        Row(children: [
          SizedBox(
              width: 40, child: Center(child: Text(slot.name.toUpperCase()))),
          Expanded(
              child: DesktopDjSourcePlot(
                  slot: slot,
                  source: source,
                  measurement: measurement,
                  placeholder:
                      Stack(alignment: Alignment.centerLeft, children: [
                    const Divider(height: 1),
                    ColoredBox(
                        color: AppTheme.background,
                        child: Text(source == null
                            ? 'No track loaded'
                            : 'Waveform unavailable')),
                  ]))),
        ]);
    Future<void> pump(DesktopDjSourceSnapshot? peer) => tester.pumpWidget(
          MaterialApp(
              theme: AppTheme.darkTheme,
              home: SoundQDesktopTheme(
                child: RepaintBoundary(
                  key: _surface,
                  child: Scaffold(
                    body: Column(children: [
                      Expanded(child: lane(DesktopDjSlot.a, a, peaksA)),
                      Expanded(child: lane(DesktopDjSlot.b, peer, peaksB)),
                    ]),
                  ),
                ),
              )),
        );
    await pump(b);
    final painterA = tester.widget<CustomPaint>(_peaks('A')).painter!
        as TimelineWaveformPainter;
    final painterB = tester.widget<CustomPaint>(_peaks('B')).painter!
        as TimelineWaveformPainter;
    expect(painterA.waveform, same(peaksA.data));
    expect(painterB.waveform, same(peaksB.data));
    expect(tester.getRect(_peaks('A')).bottom, tester.getRect(_peaks('B')).top);
    expect(_cursor('A'), findsOneWidget);
    expect(_cursor('B'), findsOneWidget);
    await _raster(tester, 'measured-overlap-lanes-1440', [366, 1124]);

    tester.view.physicalSize = const Size(1280, 92);
    await pump(null); // Hold the old B result while removing the actual slot.
    expect(_peaks('B'), findsNothing);
    expect(_cursor('B'), findsNothing);
    expect(find.text('No track loaded'), findsOneWidget);
    expect(_peaks('A'), findsOneWidget);
    expect(_cursor('A'), findsOneWidget);
    await _raster(tester, 'measured-empty-b-lanes-1280', [329]);
  });
}

DesktopDjSourceKey _key(DesktopDjSlot slot, Object rendition,
        {int generation = 1,
        String? occurrence,
        Object? output,
        int epoch = 1}) =>
    (
      slot: slot,
      rendition: rendition,
      output: output ?? _output,
      outputEpoch: epoch,
      sourceId: slot == DesktopDjSlot.a ? 19 : 27,
      generation: generation,
      assignmentSequence: slot == DesktopDjSlot.a ? 1 : 4,
      occurrenceId: occurrence ?? 'cue-${slot.name}',
      queueItemId: 'queue-${slot.name}',
    );

// Generate two test PCM signals, then measure actual extrema per bin. No
// envelope is authored as a list of bars. Cache use here represents existing
// canonical measured data; it confers no rendition admission by itself.
(DesktopDjSourceSnapshot, DesktopDjMeasuredWaveform) _measured(
    DesktopDjSlot slot) {
  final isA = slot == DesktopDjSlot.a;
  final SignedQueueExtent extent =
      isA ? (rateHz: 48000, frames: 144013) : (rateHz: 32000, frames: 64007);
  final pcm = List<double>.generate(extent.frames, (i) {
    final t = i / extent.rateHz;
    final phase = (t * (isA ? 6.0 : 4.25)) % 1;
    final pulse = math.exp(-phase * (isA ? 5 : 9));
    final tone = math.sin(t * 2 * math.pi * (isA ? 660 : 381));
    return (tone * 0.85 + (isA ? 0.1 : -0.055)) * pulse * (isA ? 1 : 0.69);
  });
  final key = _key(slot, pcm);
  const bins = 1024;
  final minima = <double>[], maxima = <double>[], peaks = <double>[];
  for (var bin = 0; bin < bins; bin++) {
    final start = bin * pcm.length ~/ bins;
    final end = (bin + 1) * pcm.length ~/ bins;
    var lo = pcm[start], hi = pcm[start];
    for (var i = start + 1; i < end; i++) {
      lo = math.min(lo, pcm[i]);
      hi = math.max(hi, pcm[i]);
    }
    minima.add(lo);
    maxima.add(hi);
    peaks.add(math.max(lo.abs(), hi.abs()));
  }
  final track = QueueTrack(
      id: '${key.sourceId}',
      queueItemId: key.queueItemId,
      title: 'Measured ${slot.name}',
      duration: pcm.length ~/ extent.rateHz,
      addedAt: DateTime.utc(2026),
      analysis: TrackAnalysis(
        status: TrackAnalysisStatus.analyzed,
        summary: TrackAnalysisSummary(
            waveform: WaveformSummary(
                peaks: peaks,
                minPeaks: minima,
                maxPeaks: maxima,
                sampleCount: bins)),
      ));
  final measured = WaveformPeakCache().waveformFor(track, bins);
  return (
    (key: key, extent: extent, sourceFrame: isA ? 33600.25 : 49600.5),
    DesktopDjMeasuredWaveform(
        captured: key,
        measuredRendition: pcm,
        measuredExtent: (rateHz: extent.rateHz, frames: pcm.length),
        data: measured)
  );
}

Future<void> _raster(
    WidgetTester tester, String name, List<int> cursorXs) async {
  final boundary =
      tester.renderObject<RenderRepaintBoundary>(find.byKey(_surface));
  final ink = AppTheme.darkTheme.colorScheme.onSurface.toARGB32();
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final raw = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      final laneHeight = image.height ~/ 2;
      for (var slot = 0; slot < cursorXs.length; slot++) {
        final x = cursorXs[slot];
        final y = slot * laneHeight + 2;
        expect(raw.getUint32((y * image.width + x) * 4),
            (ink << 8 & 0xffffffff) | (ink >>> 24),
            reason: 'slot $slot cursor pixel');
      }
      const output = String.fromEnvironment('SOUNDQ_DJ_WAVEFORM_RASTERS');
      if (output.isEmpty) return;
      final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await File('$output/$name.png').writeAsBytes(data.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
  expect(tester.takeException(), isNull);
}
