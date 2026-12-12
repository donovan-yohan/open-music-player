part of 'signed_queue_core_test.dart';

void _liveWaveAndTempoRouteCase(TestWidgetsFlutterBinding binding) {
  _pointerJogRouteCase(binding);
  testWidgets(
      'desktop /queue follows both live sources with linked center zoom and accepted BPM',
      (tester) async {
    _retirementContactViewport(tester);
    if (const bool.fromEnvironment('SOUNDQ_QUEUE_DJ_SPECTRAL_WIDE')) {
      tester.view.physicalSize = const Size(1440, 900);
    }
    await loadFlightFonts(tester);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final anchors = <String, Map<String, dynamic>>{};
    final wave = <String, List<double>>{};
    final bands = <String, Float32List>{};
    const nativeWire = String.fromEnvironment('SOUNDQ_QUEUE_DJ_SPECTRAL_WIRE');
    final frame = <String, double>{'A': 0, 'B': 0};
    final speed = <String, double>{'A': 1, 'B': 1};
    final effective = <String, double>{};
    final jogMotion = <String, String>{};
    final status = <String, String>{};
    final frameReads = <String>[];
    Map<String, dynamic>? meters, nativeMeters;
    var explicitNull = false, staleA = false;
    Completer<void>? tempoAck;
    String Function(double)? tempoStatus;
    final writes = <(String, double)>[];
    final peaksRead = <String>[];
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'rate', activate: false, withDjBpm: true,
            wrap: (wire, call) async {
          final fields = Map<String, dynamic>.from(call.arguments as Map);
          if (call.method == 'flx4RouteAuthority') return {};
          if (call.method == 'park' || call.method == 'close') {
            return {
              'token': fields['token'],
              'drained': call.method == 'close'
            };
          }
          if (call.method.startsWith('djDeck')) {
            final side = fields['slot'] as String;
            final admitted = anchors[side]!;
            const ids = [
              'token',
              'outputEpoch',
              'sourceId',
              'generation',
              'assignmentSequence'
            ];
            expectSync({for (final id in ids) id: fields[id]},
                {for (final id in ids) id: admitted[id]});
            if (call.method == 'djDeckTempo') {
              final requested = fields.remove('speed') as double;
              writes.add((side, requested));
              await tempoAck?.future;
              return {
                ...fields,
                'status': tempoStatus?.call(requested) ?? 'submitted'
              };
            }
            if (call.method == 'djDeckPeaks') {
              peaksRead.add(side);
              return {
                ...fields,
                'status': 'measured',
                'sourceRateHz': admitted['sourceRateHz'],
                'sourceFrames': admitted['sourceFrames'],
                'minMax': wave[side],
                'lowMidHighF32V1': bands[side],
              };
            }
            expectSync(call.method, 'djDeckFrame');
            frameReads.add(side);
            return {
              ...fields,
              if (side == 'A' && staleA)
                'generation': (admitted['generation'] as int) + 1,
              'status': status[side] ?? 'sample',
              'sourceRateHz': admitted['sourceRateHz'],
              'sourceFrames': admitted['sourceFrames'],
              'sourceFrame': frame[side],
              'rate': effective[side] ?? speed[side],
              'baseRate': speed[side],
              'jogMotion': jogMotion[side],
              if (side == 'A' && (meters != null || explicitNull))
                'metersV1': meters,
              'minSpeed': 0.84,
              'maxSpeed': 1.16
            };
          }
          final result = await wire.handle(call);
          if (call.method == 'activate') {
            anchors['A'] = Map<String, dynamic>.from(result as Map);
            return {
              ...result,
              'djDeckFrameVersion': 1,
              'djDeckPeaksVersion': 1
            };
          }
          if (call.method == 'deckBObserve' &&
              (result as Map)['status'] == 'cursor') {
            anchors['B'] = Map<String, dynamic>.from(result);
          }
          return result;
        })))!;
    final state = fixture.f.state;
    await tester.runAsync(() async {
      final wire = nativeWire.isEmpty
          ? null
          : jsonDecode(
                  await File('$nativeWire/spectral-wire.json').readAsString())
              as Map<String, dynamic>;
      // Older spectral captures predate meters. Only omission uses the fixture.
      if (wire != null && wire.containsKey('meters')) {
        final recorded = wire['meters'] as Map<String, dynamic>;
        final b = wire['B'] as Map<String, dynamic>;
        final peer = [b['sourceId'], b['generation'], b['assignmentSequence']];
        // Numeric equality alone would let a double become a mounted int.
        final positiveIds = everyElement(allOf(isA<int>(), greaterThan(0)));
        expect(peer, positiveIds);
        expect(recorded['peer'], positiveIds);
        expect(recorded['peer'], peer);
        nativeMeters = recorded;
      }
      for (final (side, file) in [
        ('A', fixture.f.old),
        ('B', fixture.peerFile)
      ]) {
        final row = wire?[side] as Map<String, dynamic>?;
        if (row != null) {
          // Replay the exact fixture PCM admitted by Runner. This mounted
          // harness uses its own output ids and independently verifies them.
          await file.writeAsBytes(
              await File('$nativeWire/spectral-$side.wav').readAsBytes());
        }
        final bytes = ByteData.sublistView(await file.readAsBytes());
        final frames = (bytes.lengthInBytes - 44) ~/ 4;
        final bins = row == null ? 80 : (row['minMax'] as List).length ~/ 2;
        final peaks = <double>[];
        for (var bin = 0; bin < bins; bin++) {
          var lo = 1.0, hi = -1.0;
          for (var f = bin * frames ~/ bins;
              f < (bin + 1) * frames ~/ bins;
              f++) {
            for (final offset in [44 + f * 4, 46 + f * 4]) {
              final sample = bytes.getInt16(offset, Endian.little) / 32768;
              if (sample < lo) lo = sample;
              if (sample > hi) hi = sample;
            }
          }
          peaks.addAll([lo, hi]);
        }
        if (row == null) {
          wave[side] = peaks;
          // Protocol control: B's malformed band must not erase valid peaks.
          bands[side] = Float32List.fromList([
            for (var i = 0; i < bins; i++) ...[
              1,
              side == 'B' && i == bins - 1 ? double.nan : 0,
              0,
            ],
          ]);
        } else {
          expect(row['sourceFrames'], frames);
          expect(row['sourceRateHz'], bytes.getInt32(24, Endian.little));
          final wirePeaks = Float32List.fromList((row['minMax'] as List)
              .cast<num>()
              .map((v) => v.toDouble())
              .toList());
          expect(wirePeaks, peaks);
          // Extrema still use the legacy numeric-list field on the channel.
          wave[side] = wirePeaks.toList(growable: false);
          bands[side] = Float32List.fromList((row['lowMidHighF32V1'] as List)
              .cast<num>()
              .map((v) => v.toDouble())
              .toList());
        }
      }
    });
    final plotA = _rk('queue_dj_source_peaks_A'),
        plotB = _rk('queue_dj_source_peaks_B');
    DesktopDjDetailPainter painter(Finder plot) =>
        tester.widget<CustomPaint>(plot).painter! as DesktopDjDetailPainter;
    Finder jogInk(String side) => _rk('queue_dj_jog_ink_$side');
    DesktopDjJogPainter jog(String side) =>
        tester.widget<CustomPaint>(jogInk(side)).painter!
            as DesktopDjJogPainter;
    ui.Picture pictureOf(Finder painter) {
      RenderObject? box = tester.renderObject(painter);
      while (box is! RenderRepaintBoundary) {
        box = box!.parent;
      }
      // Flutter's boundary counters also count parent-only compositing.
      // Inspect the retained engine picture to detect actual re-recording.
      return ((box.debugLayer! as OffsetLayer).firstChild! as PictureLayer)
          .picture!;
    }

    String bpm(String side) =>
        tester.widget<Text>(_rk('queue_dj_live_bpm_$side')).data!;
    String clock(String side, String field) =>
        tester.widget<Text>(_rk('queue_dj_${field}_$side')).data!;
    Future<void> tick() async {
      await tester.pump(const Duration(milliseconds: 32));
      await tester.pump();
    }

    Future<void> verifyInk(List<(String, int)> samples) async {
      final root = find.byKey(_routeRasterRoot);
      final boundary = tester.renderObject<RenderRepaintBoundary>(root);
      final origin = tester.getTopLeft(root);
      final points = [
        for (final (side, target) in samples)
          (() {
            final plot = side == 'A' ? plotA : plotB;
            final p = painter(plot);
            final rect = tester.getRect(plot).shift(-origin);
            final total = p.peaks.extent.frames;
            double edge(int bin) =>
                rect.left +
                p.xAtFrame(
                    (bin * total ~/ p.peaks.count).toDouble(), rect.width);
            // At overview zoom some bars are under two pixels wide. An
            // antialiased edge can blend with the neighboring bar/background;
            // use the nearest wholly covered pixel in the same tone region.
            final bin = [
              target,
              for (var d = 1; d <= 4; d++) ...[target + d, target - d]
            ].firstWhere((i) =>
                i >= 0 &&
                i < p.peaks.count &&
                (edge(i) + 0.02).ceil() + 1 <= edge(i + 1) - 0.02);
            final x = (edge(bin) + 0.02).ceil();
            final y = (rect.center.dy -
                    (p.peaks.low(bin) + p.peaks.high(bin)) /
                        2 *
                        rect.height *
                        0.46)
                .floor();
            expect(rect.contains(Offset(x + 0.5, y + 0.5)), isTrue);
            final raw = bands[side]!;
            final color = nativeWire.isEmpty && side == 'B'
                ? Theme.of(tester.element(plot)).colorScheme.onSurfaceVariant
                : seratoWaveformColorForChannels({
                    'low': raw[3 * bin],
                    'mid': raw[3 * bin + 1],
                    'high': raw[3 * bin + 2],
                  })!;
            return (side, bin, x, y, color.toARGB32());
          })(),
      ];
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          final rgba = (await image.toByteData())!;
          for (final (side, bin, x, y, expected) in points) {
            final sample =
                rgba.getUint32((y * image.width + x) * 4, Endian.big);
            expect(((sample & 0xff) << 24) | (sample >> 8), expected,
                reason: 'deck $side bin $bin at $x,$y');
          }
        } finally {
          image.dispose();
        }
      });
    }

    try {
      await _mountQueue(tester, state);
      await _retirementContactOpenPair(tester, fixture);
      await _routeUntil(tester,
          () => plotA.evaluate().isNotEmpty && plotB.evaluate().isNotEmpty);
      expect(peaksRead, ['A', 'B']);
      await verifyInk([('A', 10), ('B', 15)]);
      await _routeCapture(tester, 'waveform-spectral-paused');
      await tester.runAsync(() => tester.tap(_rk('queue_dj_play_B')));
      await _routeUntil(tester, () => anchors['B']?['playing'] == true);
      expect(fixture.wire.count('deckBPlay'), 1);
      await tick();
      expect((bpm('A'), bpm('B')), ('120.0', '100.0'));
      final width = tester.getSize(plotA).width;
      expect(tester.getSize(plotB).width, width);
      final center = tester.getCenter(_rk('queue_dj_source_cursor_A')).dx;
      expect(tester.getCenter(_rk('queue_dj_source_cursor_B')).dx, center);
      expect(
          painter(plotA).xAtFrame(0, width), width / 2); // Left edge padding.
      expect(painter(plotB).xAtFrame(24000, width),
          painter(plotA).xAtFrame(48000, width));
      // The real routed fader must not rebuild for a source-cursor update.
      final sliderA = _rk('queue_dj_tempo_slider_A');
      final sliderB = _rk('queue_dj_tempo_slider_B');
      final idleSliders = (tester.widget(sliderA), tester.widget(sliderB));
      final overview = _rk('queue_dj_overview_A');
      final still = pictureOf(overview);
      final needle = _rk('queue_dj_overview_cursor_A');
      final start = pictureOf(needle);
      frame['A'] = 48000;
      frame['B'] = 24000;
      await tick();
      expect(pictureOf(overview), same(still));
      expect(pictureOf(needle), isNot(same(start)));
      if (nativeWire.isEmpty) {
        final size = tester.getSize(needle);
        expect(
            tester.renderObject<RenderBox>(needle),
            paints
              ..line(
                  p1: Offset(size.width / 2, 0),
                  p2: Offset(size.width / 2, size.height)));
      }
      expect(tester.widget(sliderA), same(idleSliders.$1),
          reason: 'Deck A cursor-only publication rebuilt its tempo control');
      expect(tester.widget(sliderB), same(idleSliders.$2),
          reason: 'Deck B cursor-only publication rebuilt its tempo control');
      final advanced = painter(plotA).xAtFrame(24000, width);
      expect(advanced, lessThan(width / 2));
      expect(painter(plotA).centerFrame, frame['A']);
      expect(painter(plotB).centerFrame, frame['B']);
      // Two different source rates, both exactly one second in.
      expect(clock('A', 'elapsed'), '0:01.0');
      expect(clock('B', 'elapsed'), '0:01.0');
      if (nativeWire.isEmpty) {
        expect(clock('A', 'remaining'), '-0:01');
        expect(clock('B', 'remaining'), '-0:05');
      }
      final scope = [plotA, plotB, jogInk('A'), jogInk('B')];
      List<ui.Picture> pictures() => scope.map(pictureOf).toList();
      final before = pictures();
      final reads = frameReads.length;
      await tick(); // Same numeric sample, independent decoded records.
      expect(frameReads.skip(reads), ['A', 'B']);
      expect(pictures(), before,
          reason: 'Equal sampled values must not repaint');

      final wavePainter = painter(plotA), jogPainter = jog('A');
      final fixedGuide = tester.widget(_rk('queue_dj_source_cursor_A'));
      final idlePhaseA = jog('A').phase, idlePhaseB = jog('B').phase;
      final controls = [
        sliderA,
        sliderB,
        _rk('queue_dj_live_bpm_A'),
        _rk('queue_dj_live_bpm_B'),
        _rk('queue_dj_mixer'),
        _rk('queue_dj_play_A'),
        _rk('queue_dj_play_B'),
        _rk('queue_dj_search'),
        _rk('queue_dj_dock'),
      ];
      final controlWidgets = controls.map(tester.widget).toList();
      // Replay Runner's returned-output measurement separately from source
      // extrema. Only this mock lease's B identity replaces the recorded key.
      final peer = anchors['B']!;
      final peerKey = [
        peer['sourceId'],
        peer['generation'],
        peer['assignmentSequence']
      ];
      Map<String, num> peak(double l, double r, [int clip = 0]) => {
            'left': l,
            'right': r,
            'displayLeft': l,
            'displayRight': r,
            'clip': clip,
          };
      String meter(String name) => tester
          .widget<Semantics>(_rk('queue_dj_meter_$name'))
          .properties
          .value!;
      expect(meter('Master'), 'Unavailable');
      if (const bool.fromEnvironment('SOUNDQ_QUEUE_DJ_REQUIRE_NATIVE_METERS')) {
        expect(nativeMeters, isNotNull,
            reason: 'Expected a meter-bearing SOUNDQ_QUEUE_DJ_SPECTRAL_WIRE');
      }
      final activeMeters = <String, dynamic>{
        ...nativeMeters ??
            {
              'end': 240,
              'a': peak(.25, .5),
              'b': peak(.125, .5),
              'master': peak(.375, 1, 2),
            },
        'peer': peerKey,
      };
      meters = activeMeters;
      await tick();
      expect(meter('A'), contains('dBFS'));
      expect(meter('B'), contains('dBFS'));
      expect(meter('Master'), endsWith('right 0.0 dBFS, clip'));
      final bars = _rk('queue_dj_meter_ink_Master');
      final size = tester.getSize(bars);
      final colors = Theme.of(tester.element(bars)).colorScheme;
      // Sample the retained meter layer, not a fresh paint of the delegate.
      Future<int> rightLamp() async {
        final bank = find
            .ancestor(of: bars, matching: find.byType(RepaintBoundary))
            .first;
        final boundary = tester.renderObject<RenderRepaintBoundary>(bank);
        final center = tester.getBottomRight(bars) -
            tester.getTopLeft(bank) -
            const Offset(2, 2);
        return (await tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            final rgba = (await image.toByteData())!.getUint32(
                4 * (center.dy.floor() * image.width + center.dx.floor()));
            return ((rgba & 0xff) << 24) | (rgba >> 8);
          } finally {
            image.dispose();
          }
        }))!;
      }

      expect(
          tester.renderObject<RenderBox>(bars),
          paints
            ..rect(color: colors.outlineVariant)
            ..rect()
            ..rect(color: colors.outlineVariant)
            ..rect(color: colors.outlineVariant)
            ..rect(color: colors.primary)
            ..rect(
                rect: Rect.fromLTWH(size.width - 4, 6, 4, 4),
                color: colors.error));
      expect(controls.map(tester.widget), controlWidgets);
      expect(pictures(), before);
      await _routeCapture(tester, 'meters-active');
      // Re-reading one native end frame must not sustain a stale peak.
      for (int i = 0; i < 5; i++) {
        await tick();
      }
      expect(meter('Master'), 'Unavailable');
      var end = activeMeters['end'] as int;
      Future<void> light() async {
        meters = {...activeMeters, 'end': ++end};
        await tick();
        expect(meter('Master'), endsWith('right 0.0 dBFS, clip'));
      }

      await light();
      meters = {
        ...activeMeters,
        'end': ++end,
        'peer': [peerKey.first, (peerKey[1] as int) + 1, peerKey.last]
      };
      await tick();
      expect(meter('B'), 'Unavailable');
      expect(meter('Master'), 'Unavailable');
      await light();
      meters = {...activeMeters, 'end': ++end, 'b': peak(double.nan, 0)};
      await tick();
      expect(meter('Master'), 'Unavailable');
      expect(painter(plotA).centerFrame, frame['A']);
      meters = {
        'end': ++end,
        'peer': peerKey,
        for (final bus in ['a', 'b', 'master']) bus: peak(0, 0)
      };
      await tick();
      for (final name in ['A', 'Master', 'B']) {
        expect(meter(name), 'Left silent, right silent');
      }
      await _routeCapture(tester, 'meters-silent');
      meters = null;
      jogMotion['A'] = 'scratch'; // Vinyl contact holds the cursor still.
      await tick();
      final held = pictures();
      expect(held, [before[0], before[1], isNot(same(before[2])), before[3]],
          reason: 'A motion-only sample must repaint only its platter');
      expect(jog('A').motion, DesktopDjJogMotion.scratch);
      expect(jog('A').phase, idlePhaseA);
      expect(controls.map(tester.widget), controlWidgets);

      frame['A'] = 12000;
      await tick();
      expect(pictures(),
          [isNot(same(held[0])), held[1], isNot(same(held[2])), held[3]],
          reason:
              'Reverse motion paints only the matching waveform and platter');
      expect(painter(plotA), same(wavePainter));
      expect(jog('A'), same(jogPainter));
      expect(tester.widget(_rk('queue_dj_source_cursor_A')), same(fixedGuide));
      expect(controls.map(tester.widget), controlWidgets);
      expect(jog('A').phase, lessThan(idlePhaseA!));
      expect(jog('B').phase, idlePhaseB);
      expect(clock('A', 'elapsed'), '0:00.2');
      expect(clock('B', 'elapsed'), '0:01.0');
      expect(painter(plotA).xAtFrame(24000, width), greaterThan(advanced));
      expect(painter(plotB).centerFrame, 24000);
      await verifyInk([('A', 10), ('B', 15)]);
      await _routeCapture(tester, 'waveform-jog-reverse');

      jogMotion.remove('A');
      await tick();
      expect(jog('A').motion, isNull);
      final released = pictures();
      effective['A'] = 1.05; // Actual rate changes; base/fader stays at unity.
      await tick();
      expect(bpm('A'), '126.0');
      expect(clock('A', 'elapsed'), '0:00.2');
      expect(bpm('B'), '100.0');
      expect(tester.widget(sliderA), same(idleSliders.$1));
      expect(pictures(), released);
      effective.remove('A');
      await tick();

      frame['B'] = 6000;
      await tick();
      expect(painter(plotB).xAtFrame(12000, width), greaterThan(width / 2));
      expect(painter(plotA).centerFrame, 12000);
      final commands = fixture.wire.calls
          .where((m) => m.endsWith('Play') || m.endsWith('Pause'))
          .toList();
      await tester.tap(_rk('queue_dj_wave_zoom_in'));
      await tick();
      for (final (side, finder) in [('A', plotA), ('B', plotB)]) {
        final p = painter(finder);
        expect(p.seconds, 4);
        expect(p.centerFrame, frame[side]);
        expect(p.xAtFrame(frame[side]!, width), width / 2);
        final line = _rk('queue_dj_source_cursor_$side');
        expect(tester.getCenter(line).dx, center);
        final size = tester.getSize(line);
        expect(
            tester.renderObject<RenderBox>(line),
            paints
              ..line(
                  p1: Offset(size.width / 2, 0),
                  p2: Offset(size.width / 2, size.height)));
      }
      frame['B'] = 144000;
      await tick();
      expect(painter(plotB).xAtFrame(144000, width), width / 2);
      if (nativeWire.isEmpty) {
        expect(clock('B', 'elapsed'), '0:06.0');
        expect(clock('B', 'remaining'), '-0:00');
      }
      expect(painter(plotB).xAtFrame(143999, width), lessThan(width / 2));
      if (nativeWire.isNotEmpty) {
        await verifyInk([('A', 10), ('A', 100), ('A', 195), ('B', 590)]);
        await _routeCapture(tester, 'waveform-spectral-tail');
        frame['B'] = 72000;
        await tick();
        await verifyInk([('B', 295)]);
        await _routeCapture(tester, 'waveform-spectral-reverse');
      }
      for (final (side, from, target, settled) in [
        ('A', '120.0', 1.16, '139.2'),
        ('B', '100.0', 0.84, '84.0')
      ]) {
        final fader = _rk('queue_dj_tempo_slider_$side');
        final rect = tester.getRect(fader);
        tempoAck = Completer<void>();
        final writeCount = writes.length;
        final gesture = await tester.startGesture(rect.center);
        await gesture.moveTo(Offset(
            rect.center.dx, side == 'A' ? rect.bottom + 2 : rect.top - 2));
        await tester.pump();
        expect(tester.widget<Slider>(fader).value, target);
        expect(writes.skip(writeCount), [(side, target)]);
        expect(bpm(side), from); // Pointer preview is not a native rate ACK.
        final heldFrame = painter(side == 'A' ? plotA : plotB).centerFrame;
        final heldPhase = jog(side).phase;
        final peer = side == 'A' ? 'B' : 'A';
        final peerPlot = peer == 'A' ? plotA : plotB;
        final peerPhase = jog(peer).phase;
        final peerFrame = frame[peer]!;
        status[side] = 'pending';
        frame[peer] = peerFrame + (peer == 'A' ? 1200 : -1200);
        await tick();
        expect(painter(side == 'A' ? plotA : plotB).centerFrame, heldFrame);
        expect(jog(side).phase, heldPhase);
        expect(painter(peerPlot).centerFrame, frame[peer]);
        expect(jog(peer).phase, isNot(peerPhase));
        expect(tester.widget<Slider>(fader).value, target);
        expect(bpm(side), from);
        await gesture.up();
        tempoAck.complete();
        tempoAck = null;
        status.remove(side);
        frame[peer] = peerFrame;
        speed[side] = target;
        await _routeUntil(tester, () => bpm(side) == settled);
        expect(writes.last, (side, target));
      }
      expect(
          fixture.wire.calls
              .where((m) => m.endsWith('Play') || m.endsWith('Pause')),
          commands);
      expect(peaksRead, ['A', 'B']);
      await _routeCapture(tester, 'waveform-fixed-center-tempo');

      Finder action(String side, String name) =>
          _rk('queue_dj_tempo_${name}_$side');
      String percent(String side) =>
          tester.widget<Text>(_rk('queue_dj_tempo_value_$side')).data!;
      Future<void> focusButton(Finder button) async {
        final icon = find.descendant(of: button, matching: find.byType(Icon));
        final focus = Focus.of(tester.element(icon), createDependency: false);
        focus.requestFocus();
        await tester.pump();
        expect(focus.hasPrimaryFocus, isTrue);
      }

      Future<void> press(Finder button) async {
        await focusButton(button);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
      }

      final moreA = action('A', 'increase'), lessA = action('A', 'decrease');
      final moreB = action('B', 'increase'), lessB = action('B', 'decrease');
      final resetA = action('A', 'reset'), resetB = action('B', 'reset');
      final atLimits = writes.length;
      for (final (slider, minus, reset, plus, limit) in [
        (sliderA, lessA, resetA, moreA, moreA),
        (sliderB, lessB, resetB, moreB, lessB),
      ]) {
        final rail = tester.getRect(slider);
        for (final button in [minus, reset, plus]) {
          final bounds = tester.getRect(button);
          expect(bounds.shortestSide, greaterThanOrEqualTo(24));
          expect(bounds.overlaps(rail), isFalse);
        }
        expect(tester.getBottomLeft(minus).dy,
            lessThanOrEqualTo(tester.getTopLeft(reset).dy));
        expect(tester.getBottomLeft(reset).dy,
            lessThanOrEqualTo(tester.getTopLeft(plus).dy));
        expect(tester.widget<IconButton>(limit).onPressed, isNull);
        await tester.tap(limit);
      }
      await tester.pump();
      expect(writes.length, atLimits);

      // Settle the previous drag and global keyboard highlight before measuring
      // the work caused by the actual mouse and keyboard tempo edits.
      await focusButton(lessA);
      await tester.sendKeyEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump(const Duration(seconds: 1));
      await tick();
      final peerSlider = tester.widget(sliderB);
      final work = _ConsoleWork(tester);
      try {
        // Key and pointer input share one in-flight target and one latest edit.
        // A submitted write isn't the rate sample that drives live BPM.
        tempoAck = Completer<void>();
        await tester.tap(lessA, kind: ui.PointerDeviceKind.mouse);
        await tester.pump();
        expect(percent('A'), '+15.9%');
        await press(lessA);
        expect(percent('A'), '+15.8%');
        await tester.tap(resetA, kind: ui.PointerDeviceKind.mouse);
        await tester.pump();
        expect(writes.skip(atLimits), [('A', 1.159)]);
        expect(percent('A'), '+0.0%');
        expect(bpm('A'), '139.2');
        tempoAck.complete();
        tempoAck = null;
        await tick();
        expect(writes.skip(atLimits), [('A', 1.159), ('A', 1.0)]);
        expect(bpm('A'), '139.2');
        speed['A'] = 1;
        await tick();
        expect(bpm('A'), '120.0');
        expect(tester.widget(sliderB), same(peerSlider));
        expect((percent('B'), bpm('B')), ('-16.0%', '84.0'));
        work.expectRegions('fine tempo and reset', [], ['deck_1']);
      } finally {
        work.close();
      }

      final beforeFine = writes.length;
      var attempts = 0;
      tempoStatus = (_) => ++attempts == 1 ? 'pending' : 'submitted';
      await press(moreA);
      expect(writes.skip(beforeFine), [('A', 1.001)]);
      expect((percent('A'), bpm('A')), ('+0.1%', '120.0'));
      await tester.pump(const Duration(milliseconds: 16));
      expect(writes.skip(beforeFine), List.filled(2, ('A', 1.001)));
      speed['A'] = 1.001;
      await tick();
      expect(bpm('A'), '120.1');
      tempoStatus = (_) => 'unavailable';
      await press(resetA);
      expect(writes.last, ('A', 1.0));
      expect((percent('A'), bpm('A')), ('+0.1%', '120.1'));

      tempoStatus = null;
      await tester.tap(lessA);
      await tester.pump();
      expect(writes.last, ('A', 1.0));
      expect(tester.widget<IconButton>(resetA).onPressed, isNull);
      await tester.tap(moreA);
      await tester.pump();
      expect(writes.last, ('A', 1.001));
      await press(resetB);
      expect(writes.last, ('B', 1.0));
      speed['B'] = 1;
      await tick();
      await tester.tap(lessB);
      await tester.pump();
      expect(writes.last, ('B', .999));
      speed['B'] = .999;
      await tick();
      expect((percent('B'), bpm('B')), ('-0.1%', '99.9'));
      expect((percent('A'), bpm('A')), ('+0.1%', '120.1'));
      await _routeCapture(tester, 'fine-tempo');
      expect(
          fixture.wire.calls
              .where((m) => m.endsWith('Play') || m.endsWith('Pause')),
          commands);

      // A fine edit must preserve a sub-step fader offset, even near the rail.
      speed['B'] = 0.8404;
      await tick();
      await tester.tap(moreB);
      await tester.pump();
      expect(writes.last.$2, closeTo(.8414, 1e-12));
      speed['B'] = writes.last.$2;
      await tick();
      await tester.tap(lessB);
      await tester.tap(lessB);
      await tester.pump();
      expect(writes.last, ('B', .84));
      speed['B'] = .84;
      speed['A'] = 1.16;
      await tick();

      // Replace the old target during its last 16 ms backoff, not while its
      // reply is in flight. The first pending reply for the new value must
      // still leave it a retry and must not erase its preview.
      final beforeRetry = writes.length;
      final tempoRect = tester.getRect(sliderA);
      var newerAttempts = 0;
      tempoStatus = (value) =>
          value == .84 || ++newerAttempts == 1 ? 'pending' : 'submitted';
      final change = await tester.startGesture(tempoRect.center);
      await change.moveTo(tempoRect.topCenter - const Offset(0, 2));
      await tester.pump();
      for (var i = 1; i < 32; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(writes.skip(beforeRetry), List.filled(32, ('A', .84)));
      await change.moveTo(tempoRect.center);
      await change.up();
      await tester.pump(const Duration(milliseconds: 16));
      expect(newerAttempts, 1);
      final newer = writes.last;
      expect(newer.$1, 'A');
      expect(newer.$2, closeTo(1, .01));
      expect(tester.widget<Slider>(sliderA).value, newer.$2);
      expect(bpm('A'), '139.2');
      await tester.pump(const Duration(milliseconds: 16));
      expect(writes.skip(beforeRetry + 32), [newer, newer]);
      speed['A'] = newer.$2;
      await tick();
      expect(bpm('A'), (120 * newer.$2).toStringAsFixed(1));

      // Without replacement, the same pending target still exhausts the
      // original budget and drops its preview without changing accepted BPM.
      final beforeExhaustion = writes.length;
      tempoStatus = (_) => 'pending';
      final unchanged = await tester.startGesture(tempoRect.center);
      await unchanged.moveTo(tempoRect.topCenter - const Offset(0, 2));
      await unchanged.up();
      await tester.pump();
      for (var i = 0; i < 34; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(writes.skip(beforeExhaustion), List.filled(33, ('A', .84)));
      expect(tester.widget<Slider>(sliderA).value, newer.$2);
      expect(bpm('A'), (120 * newer.$2).toStringAsFixed(1));
      tempoStatus = null;

      final beforePointer =
          (fixture.wire.calls.length, writes.length, jog('A').phase);
      await tester.dragFrom(tester.getCenter(jogInk('A')), const Offset(25, 0));
      await tester.pump();
      expect((fixture.wire.calls.length, writes.length, jog('A').phase),
          beforePointer,
          reason: 'Feedback-only platter does not issue mouse jog commands');

      // At callback barrier 3 Runner returns an advanced, valid A frame
      // without metersV1. This is neither a new measurement nor a denial.
      await light();
      const buses = ['A', 'Master', 'B'];
      final levels = buses.map(meter).toList();
      final lit = tester.widget<CustomPaint>(bars);
      expect(await rightLamp(), colors.error.toARGB32());
      await _routeCapture(tester, 'meters-before-overlap');
      meters = null;
      for (var i = 1; i <= 4; i++) {
        final count = frameReads.length;
        frame['A'] = frame['A']! + 32;
        await tick();
        expect(frameReads.skip(count), ['A', 'B']);
        expect(painter(plotA).centerFrame, frame['A']);
        if (i < 4) {
          expect(buses.map(meter), levels, reason: 'miss at tick $i');
          expect(tester.widget<CustomPaint>(bars), same(lit));
          expect(await rightLamp(), colors.error.toARGB32());
          if (i == 1) await _routeCapture(tester, 'meters-overlap');
        }
      }
      expect(buses.map(meter), everyElement('Unavailable'));
      expect(await rightLamp(), Colors.transparent.toARGB32());
      await _routeCapture(tester, 'meters-expired');
      meters = {...activeMeters, 'end': end};
      await tick();
      expect(meter('Master'), 'Unavailable'); // No stale relight.
      await light();
      meters = null;
      explicitNull = true;
      await tick();
      explicitNull = false;
      expect(buses.map(meter), everyElement('Unavailable'));
      expect(painter(plotA).centerFrame, frame['A']);

      final cursor = frame['A']!;
      for (final wrongKey in [false, true]) {
        await light();
        meters = null;
        staleA = wrongKey;
        if (!wrongKey) frame['A'] = -1;
        await tick();
        expect(plotA, findsNothing);
        expect(buses.map(meter), everyElement('Unavailable'));
        frame['A'] = cursor;
        staleA = false;
      }
      final atRestB = jog('B').phase;
      await light();
      meters = null;
      status['A'] = 'unavailable';
      await tick();
      expect(buses.map(meter), everyElement('Unavailable'));
      expect(jog('A').phase, isNull);
      expect(plotA, findsNothing);
      expect(sliderA, findsNothing);
      final denied = writes.length;
      for (final button in [moreA, lessA, resetA]) {
        expect(tester.widget<IconButton>(button).onPressed, isNull);
        await tester.tap(button);
      }
      await tester.pump();
      expect(writes.length, denied);
      expect(bpm('A'), '—');
      expect(_rk('queue_dj_elapsed_A'), findsNothing);
      expect(_rk('queue_dj_remaining_A'), findsNothing);
      expect(_rk('queue_dj_elapsed_B'), findsOneWidget);
      expect(jog('B').phase, atRestB);
      status['A'] = 'pending';
      await tick();
      expect(jog('A').phase, isNull,
          reason: 'Pending does not resurrect a denied cursor');
      expect(_rk('queue_dj_elapsed_A'), findsNothing);
      status.remove('A');
      await tick();
      expect(painter(plotA).centerFrame, frame['A']);
      expect(jog('A').phase, isNotNull);
      expect(_rk('queue_dj_elapsed_A'), findsOneWidget);
      expect(sliderA, findsOneWidget);

      await light();
      meters = null;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tick();
      expect(buses.map(meter), everyElement('Unavailable'));
    } finally {
      tempoAck?.complete();
      try {
        if (state.signedQueueTransportInUse) {
          await tester.runAsync(() => state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 5)));
        }
      } finally {
        try {
          await tester.pumpWidget(const SizedBox.shrink());
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      }
    }
  }, skip: !_enabled);
}

void _pointerJogRouteCase(TestWidgetsFlutterBinding binding) {
  testWidgets('desktop /queue drags signed jog across seam and fences release',
      (tester) async {
    _retirementContactViewport(tester);
    await loadFlightFonts(tester);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final commands = <Map<String, dynamic>>[];
    final anchors = <String, Map<String, dynamic>>{};
    var release = Completer<void>();
    Completer<void>? beginReply, turnReply;
    var holdB = false;
    var readsHeld = 0;
    final releaseOldA = Completer<void>();
    var holdA = false, oldEntered = false, loseEnd = false;
    var readsA = 0;
    int? settledA;
    var quietA = true;
    final playRequests = <Map<String, dynamic>>[];
    int? pauseTraversal;
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'rate', activate: false,
            wrap: (wire, call) async {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          if (call.method == 'flx4RouteAuthority') return {};
          if (call.method == 'park' || call.method == 'close') {
            return {'token': args['token'], 'drained': call.method == 'close'};
          }
          if (call.method == 'deckBObserve' && anchors.containsKey('B')) {
            if (holdB) {
              readsHeld++;
              await release.future;
            }
            return {...anchors['B']!};
          }
          if (call.method == 'deckBPlay' || call.method == 'deckBPause') {
            final playing = call.method == 'deckBPlay';
            if (playing) {
              playRequests.add(args);
            } else {
              pauseTraversal = args['traversalRevision'] as int;
            }
            final peer = anchors['B']!;
            peer['playing'] = playing;
            peer['structuralSequence'] =
                (peer['structuralSequence'] as int) + 1;
            return {
              ...args,
              'status': 'submitted',
              'sequence': peer['structuralSequence']
            };
          }
          if (call.method.startsWith('djDeck')) {
            final slot = args['slot'] as String;
            final anchor = anchors[slot]!;
            for (final field in [
              'token',
              'outputEpoch',
              'sourceId',
              'generation',
              'assignmentSequence'
            ]) {
              expectSync(args[field], anchor[field]);
            }
            if (call.method == 'djDeckFrame') {
              return {
                ...args,
                'status': 'sample',
                'sourceFrames': anchor['sourceFrames'],
                'sourceRateHz': anchor['sourceRateHz'],
                'sourceFrame': anchor['sourceFrame'],
                'baseRate': 1.0,
                'rate': 1.0,
                'minSpeed': .84,
                'maxSpeed': 1.16
              };
            }
            expectSync(call.method, 'djDeckJog');
            commands.add(args);
            if (args['action'] == 'begin' && beginReply != null) {
              await beginReply.future;
            }
            if (args['action'] == 'turn' && turnReply != null) {
              await turnReply.future;
            }
            if (args['action'] == 'end' || args['action'] == 'cancel') {
              if (slot == 'A' && loseEnd) throw PlatformException(code: 'lost');
              return {...args, 'status': 'released'};
            }
            if ((args['top'] == true && args['action'] == 'begin') ||
                (args['action'] == 'turn' &&
                    args['top'] == false &&
                    args['playing'] == false)) {
              final next = (anchor['structuralSequence'] as int) + 1;
              anchor['traversalRevision'] = anchor['structuralSequence'] = next;
            }
            return {
              ...args,
              'status': 'accepted',
              'acceptedTraversal': anchor['traversalRevision']
            };
          }
          final result = await wire.handle(call);
          if (call.method == 'snapshot') {
            final sample = result as Map;
            final a = anchors['A']!;
            final settled = settledA;
            if (holdA && !oldEntered) {
              oldEntered = true;
              await releaseOldA.future;
            }
            readsA++;
            return {
              ...sample,
              'jogSettled': quietA,
              if (settled != null) 'settledJogContact': settled,
              'traversalRevision': a['traversalRevision'],
              'structuralSequence': max(sample['structuralSequence'] as int,
                  a['structuralSequence'] as int)
            };
          }
          if (call.method == 'activate') {
            anchors['A'] = Map<String, dynamic>.from(result as Map);
            return {...result, 'djDeckFrameVersion': 1, 'djDeckJogVersion': 1};
          }
          if (call.method == 'deckBObserve' &&
              (result as Map)['status'] == 'cursor') {
            anchors['B'] = Map<String, dynamic>.from(result);
          }
          return result;
        })))!;
    final state = fixture.f.state;
    bool enabled(String side) =>
        tester.widget<IconButton>(_rk('queue_dj_play_$side')).onPressed != null;
    Rect face(String side) => tester.getRect(_rk('queue_dj_jog_ink_$side'));
    Future<TestGesture> down(Rect rect, double radius) async {
      final pointer = await tester.startGesture(
          rect.center + Offset(-rect.width * radius, 2),
          kind: ui.PointerDeviceKind.mouse);
      await tester.pump();
      return pointer;
    }

    try {
      await _mountQueue(tester, state);
      await _retirementContactOpenPair(tester, fixture);
      await _routeFrames(tester);
      final a = face('A'), b = face('B');
      holdA = true;
      await _routeUntil(tester, () => oldEntered);
      final rim = await down(a, .44);
      await rim.moveBy(const Offset(0, -4),
          timeStamp: const Duration(milliseconds: 40));
      await tester.pump();
      await rim.moveBy(const Offset(0, 4),
          timeStamp: const Duration(milliseconds: 80));
      await rim.up();
      await tester.pump();
      expect(
          commands.map((c) => c['action']), ['begin', 'turn', 'turn', 'end']);
      expect(
          commands.every((c) =>
              c['slot'] == 'A' && c['top'] == false && c['playing'] == true),
          isTrue);
      expect(commands[1]['value'], inExclusiveRange(0, .2));
      expect(commands[2]['value'], inExclusiveRange(-.2, 0));
      Future<void> stillBlocked(String why) async {
        final before = readsA;
        await _routeUntil(tester, () => readsA >= before + 2);
        expect(enabled('A'), isFalse, reason: why);
        expect(enabled('B'), isTrue);
      }

      releaseOldA.complete();
      await stillBlocked('A late or cached quiet cursor predates this rim');
      final first = commands.last['contact'] as int;
      settledA = first + 1;
      await stillBlocked('A foreign contact is not this Return');
      settledA = first;
      quietA = false;
      await stillBlocked('The callback has not yet acknowledged Return');
      quietA = true;
      await _routeUntil(tester, () => enabled('A'));

      loseEnd = true;
      beginReply = Completer<void>();
      final liveStart = commands.length;
      final again = await down(a, .44);
      await again.moveBy(const Offset(0, -5));
      await again.moveBy(const Offset(0, 5));
      beginReply.complete();
      await tester.pump();
      beginReply = null;
      expect(
          commands.skip(liveStart).map((c) => c['action']), ['begin', 'turn']);
      expect(commands.last['value'], lessThan(0));
      await again.up();
      await tester.pump();
      expect(commands.last['action'], 'end');
      expect(commands.last['contact'], greaterThan(first));
      await stillBlocked('Lost End cannot spend the prior same-traversal ACK');
      settledA = commands.last['contact'] as int;
      await _routeUntil(tester, () => enabled('A'));
      loseEnd = false;
      final scratch = await down(a, .28);
      await scratch.moveBy(const Offset(0, 8));
      await tester.pump();
      expect(commands.last['top'], true);
      expect(commands.last['value'], lessThan(0));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(commands.last['action'], 'cancel');
      settledA = commands.last['contact'] as int;
      final count = commands.length;
      await scratch.up();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _routeFrames(tester);
      expect(commands.length, count);

      Future<TestGesture> startRim() async {
        await _routeUntil(tester, () => enabled('B'));
        final pointer = await tester.startGesture(
            b.center + Offset(b.width * .44, 0),
            kind: ui.PointerDeviceKind.mouse);
        await tester.pump();
        return pointer;
      }

      Future<void> rotate(TestGesture pointer, int degrees) => pointer.moveTo(
          b.center + Offset.fromDirection(degrees * pi / 180, b.width * .44));

      // At frame zero a negative detent clamps before a positive one moves.
      expect(anchors['B']!['sourceFrame'], 0);
      for (final (angles, runs) in [
        ([-5, 0], [-1, 1]),
        ([5, 10, 5, 0], [2, -2]),
        ([121, 0, 121], [30, -15]),
      ]) {
        final start = commands.length;
        beginReply = Completer<void>();
        final pointer = await startRim();
        for (final angle in angles) {
          await rotate(pointer, angle);
        }
        await pointer.up();
        await tester.pump();
        final sent = commands.skip(start);
        expect(sent.map((c) => c['action']), ['begin']);
        beginReply.complete();
        await tester.pump();
        expect(sent.map((c) => c['action']), ['begin', 'turn', 'turn', 'end']);
        expect(sent.map((c) => c['value']), [0, ...runs, 0]);
        expect(sent.map((c) => c['contact']).toSet(), hasLength(1));
        beginReply = null;
      }

      // Fractional motion waiting behind Begin collapses to one renewal.
      // Once Up arrives it must not keep a retired contact alive.
      for (final upFirst in [false, true]) {
        final start = commands.length;
        beginReply = Completer<void>();
        final pointer = await startRim();
        for (final angle in [1, 2, 3]) {
          await rotate(pointer, angle);
        }
        if (upFirst) await pointer.up();
        beginReply.complete();
        await tester.pump();
        beginReply = null;
        if (!upFirst) await pointer.up();
        await tester.pump();
        expect(commands.skip(start).map((c) => c['action']),
            ['begin', if (!upFirst) 'contact', 'end']);
      }

      final slowStart = commands.length;
      final slow = await startRim();
      final slowCalls = commands.skip(slowStart);
      for (var degree = 1; degree <= 5; degree++) {
        await tester.pump(const Duration(milliseconds: 250));
        await rotate(slow, degree);
        await tester.pump();
        if (degree < 4) {
          expect(slowCalls, hasLength(degree + 1));
          expect(slowCalls.last['action'], 'contact');
          expect(slowCalls.last['value'], 0);
          expect(slowCalls.any((c) => c['action'] == 'turn'), false);
        }
      }
      await slow.up();
      await tester.pump();
      expect(slowCalls.where((c) => c['action'] == 'turn').single['value'], 1);
      expect(slowCalls.last['action'], 'end');
      expect(slowCalls.map((c) => c['contact']).toSet(), hasLength(1));

      // A short paused drag can finish before Begin returns. Keep the
      // captured detents, but never apply them after the view loses input.
      for (final exit in ['up', 'inactive', 'watchdog']) {
        final loseInput = exit != 'up';
        await _routeUntil(tester, () => enabled('B'));
        final start = commands.length;
        beginReply = Completer<void>();
        turnReply = Completer<void>();
        final quick = await down(b, .44);
        await quick.moveBy(const Offset(0, -12));
        await quick.up();
        await tester.pump();
        final sent = commands.skip(start).map((c) => c['action']);
        expect(sent, ['begin']);
        expect(enabled('B'), false);
        if (exit == 'watchdog') {
          await tester.pump(const Duration(milliseconds: 701));
        } else if (exit == 'inactive') {
          binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          await tester.pump();
        }
        beginReply.complete();
        await tester.pump();
        expect(sent, ['begin', loseInput ? 'cancel' : 'turn']);
        if (!loseInput) {
          expect(commands.last['value'], greaterThanOrEqualTo(1));
          expect(enabled('B'), false);
        }
        turnReply.complete();
        await tester.pump();
        expect(
            sent, loseInput ? ['begin', 'cancel'] : ['begin', 'turn', 'end']);
        expect(commands.skip(start).map((c) => c['contact']).toSet(),
            hasLength(1));
        beginReply = turnReply = null;
        if (exit == 'inactive') {
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          await _routeFrames(tester);
        }
      }
      // Begin has already settled. Up must keep the watchdog armed for Turn.
      final heldStart = commands.length;
      turnReply = Completer<void>();
      final held = await startRim();
      await rotate(held, 5);
      await tester.pump();
      final heldCalls = commands.skip(heldStart).map((c) => c['action']);
      expect(heldCalls, ['begin', 'turn']);
      await rotate(held, 0);
      await held.up();
      await tester.pump();
      expect(heldCalls, ['begin', 'turn']);
      await tester.pump(const Duration(milliseconds: 701));
      expect(heldCalls, ['begin', 'turn', 'cancel']);
      turnReply.complete();
      await tester.pump();
      turnReply = null;
      expect(heldCalls, ['begin', 'turn', 'cancel']);
      expect(commands.skip(heldStart).map((c) => c['contact']).toSet(),
          hasLength(1));

      await _routeUntil(tester, () => enabled('B'));
      holdB = true;
      final preTurn = {...anchors['B']!};
      final nav = await down(b, .44);
      await nav.moveBy(const Offset(0, -12));
      await tester.pump();
      expect(commands.last['playing'], false);
      expect(commands.last['value'], greaterThanOrEqualTo(1));
      await nav.up();
      await _routeUntil(tester, () => readsHeld > 0);
      expect(commands.last['action'], 'end');
      expect(enabled('B'), false);
      await tester.tap(_rk('queue_dj_play_B'));
      expect(playRequests, isEmpty);
      final current = anchors['B']!;
      expect(preTurn['traversalRevision'], commands.last['traversalRevision']);
      expect(preTurn['ready'], true);
      expect(preTurn['inGesture'], false);
      anchors['B'] = preTurn;
      final beforeQuiet = readsHeld;
      release.complete();
      await _routeUntil(tester, () => readsHeld >= beforeQuiet + 2);
      expect(enabled('B'), false, reason: 'Quiet cursor predates Turn');
      await tester.tap(_rk('queue_dj_play_B'));
      expect(playRequests, isEmpty);
      anchors['B'] = current;
      await _routeUntil(tester, () => enabled('B'));
      await tester.tap(_rk('queue_dj_play_B'));
      await _routeUntil(tester, () => playRequests.isNotEmpty);
      final playTraversal = playRequests.single['traversalRevision'] as int;
      expect(playRequests.single, {
        for (final key in [
          'token',
          'sourceId',
          'generation',
          'outputEpoch',
          'traversalRevision'
        ])
          key: current[key],
      });
      expect(playTraversal,
          greaterThan(commands.last['traversalRevision'] as int));
      await _routeUntil(tester, () => enabled('B') && enabled('A'));
      release = Completer<void>();
      readsHeld = 0;
      final top = await down(b, .3);
      await top.moveBy(const Offset(0, -6));
      await tester.pump();
      expect(commands.last['playing'], true);
      expect(commands.last['top'], true);
      expect(commands.last['value'], greaterThan(0));
      await top.up();
      await _routeUntil(tester, () => readsHeld > 0);
      expect(commands.last['action'], 'end');
      expect(enabled('B'), false);
      await tester.tap(_rk('queue_dj_play_B'));
      expect(pauseTraversal, isNull);
      // The refill has completed. Runner keeps inGesture true even when
      // the callback has cleared its top but has not yet acknowledged End.
      final peer = anchors['B']!;
      peer['inGesture'] = true;
      final refill = (peer['structuralSequence'] as int) + 1;
      peer['structuralSequence'] = refill;
      final before = readsHeld;
      release.complete();
      await _routeUntil(tester, () => readsHeld >= before + 2);
      expect(enabled('B'), false);
      await tester.tap(_rk('queue_dj_play_B'));
      expect(pauseTraversal, isNull);
      peer['inGesture'] = false;
      peer['structuralSequence'] = refill + 1;
      await _routeUntil(tester, () => enabled('B'));
      await tester.tap(_rk('queue_dj_play_B'));
      await _routeUntil(tester, () => pauseTraversal != null);
      expect(pauseTraversal, anchors['B']!['traversalRevision']);
      expect(pauseTraversal, greaterThan(playTraversal));
    } finally {
      if (beginReply?.isCompleted == false) beginReply!.complete();
      if (turnReply?.isCompleted == false) turnReply!.complete();
      if (!releaseOldA.isCompleted) releaseOldA.complete();
      if (!release.isCompleted) release.complete();
      try {
        if (state.signedQueueTransportInUse) {
          await tester.runAsync(() => state.returnToLegacyQueueBackend());
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    }
  }, skip: !_enabled);
}
