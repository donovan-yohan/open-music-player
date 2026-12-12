part of 'signed_queue_core_test.dart';

void _beatRouteCases(TestWidgetsFlutterBinding binding) {
  _deniedCursorLifecycleCase(binding);
  for (final size in [const Size(1280, 740), const Size(1440, 900)]) {
    testWidgets('desktop signed beat display at ${size.width.toInt()}',
        (tester) async {
      _retirementContactViewport(tester);
      tester.view.physicalSize = size;
      await loadFlightFonts(tester);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final grids = ValueNotifier(const DesktopDjBeatGrids());
      addTearDown(grids.dispose);
      final anchors = <String, Map<String, dynamic>>{};
      final cursor = {'A': 32500.0, 'B': 31500.0};
      var rateA = 1.0;
      final reads = {'A': 0, 'B': 0};
      final fixture = (await tester.runAsync(() => _PairFixture.create(
            binding,
            'rate',
            activate: false,
            wrap: (wire, call) async {
              final fields = Map<String, dynamic>.from(call.arguments as Map);
              switch (call.method) {
                case 'flx4RouteAuthority':
                  return {};
                case 'park':
                case 'close':
                  return {
                    'token': fields['token'],
                    'drained': call.method == 'close'
                  };
                case 'djDeckPeaks':
                case 'djDeckFrame':
                  final side = fields['slot'] as String;
                  final anchor = anchors[side]!;
                  for (final field in [
                    'token',
                    'outputEpoch',
                    'sourceId',
                    'generation',
                    'assignmentSequence'
                  ]) {
                    expectSync(fields[field], anchor[field]);
                  }
                  final rate = side == 'A' ? rateA : 1.0;
                  final reply = {
                    ...fields,
                    'sourceRateHz': anchor['sourceRateHz'],
                    'sourceFrames': anchor['sourceFrames'],
                  };
                  if (call.method == 'djDeckPeaks') {
                    // Deliberately colored band ink, independent of beat data.
                    return {
                      ...reply,
                      'status': 'measured',
                      'minMax': List<double>.generate(
                          100, (i) => i.isEven ? -.25 : .40),
                      'lowMidHighF32V1': Float32List.fromList([
                        for (var i = 0; i < 50; i++) ...[
                          side == 'A' ? 1 : 0,
                          side == 'B' ? 1 : 0,
                          0
                        ],
                      ]),
                    };
                  }
                  reads[side] = reads[side]! + 1;
                  return {
                    ...reply,
                    'status': 'sample',
                    'sourceFrame': cursor[side],
                    'baseRate': rate,
                    'rate': rate,
                    'minSpeed': .84,
                    'maxSpeed': 1.16
                  };
                case 'activate':
                  final result =
                      Map<String, dynamic>.from(await wire.handle(call) as Map);
                  anchors['A'] = result;
                  return {
                    ...result,
                    'djDeckFrameVersion': 1,
                    'djDeckPeaksVersion': 1
                  };
                case 'deckBObserve':
                  final result =
                      Map<String, dynamic>.from(await wire.handle(call) as Map);
                  if (result['status'] == 'cursor') anchors['B'] = result;
                  return result;
                default:
                  return wire.handle(call);
              }
            },
          )))!;
      final state = fixture.f.state;
      final notchesA = _rk('queue_dj_beat_notches_A');
      final notchesB = _rk('queue_dj_beat_notches_B');
      final peakA = _rk('queue_dj_source_peaks_A');
      final peakB = _rk('queue_dj_source_peaks_B');
      final root = find.byKey(_routeRasterRoot);
      Finder count(String side) => _rk('queue_dj_beat_count_$side');
      Finder countPaint(String side) =>
          find.descendant(of: count(side), matching: find.byType(CustomPaint));
      CustomPainter countInk(String side) =>
          tester.widget<CustomPaint>(countPaint(side)).painter!;
      ui.Picture retainedPicture(Finder painter) {
        RenderObject? boundary = tester.renderObject(painter);
        while (boundary is! RenderRepaintBoundary) {
          boundary = boundary!.parent;
        }
        // The boundary metrics also count parent-only recomposition. The
        // retained picture is replaced only when the child actually paints.
        return ((boundary.debugLayer! as OffsetLayer).firstChild!
                as PictureLayer)
            .picture!;
      }

      ui.Picture counterPicture(String side) =>
          retainedPicture(countPaint(side));

      String? phase(String side) => tester
          .widget<Semantics>(find.descendant(
              of: count(side), matching: find.byType(Semantics)))
          .properties
          .value;
      Future<void> tick() async {
        await tester.pump(const Duration(milliseconds: 35));
        await tester.pump();
      }

      Future<({int width, ByteData data})> raster() async {
        final layer = tester.renderObject<RenderRepaintBoundary>(root);
        return (await tester.runAsync(() async {
          final image = await layer.toImage();
          try {
            expect((image.width, image.height),
                (size.width.toInt(), size.height.toInt()));
            return (width: image.width, data: (await image.toByteData())!);
          } finally {
            image.dispose();
          }
        }))!;
      }

      Rect inRoot(Finder f) =>
          tester.getRect(f).shift(-tester.getTopLeft(root));
      int pixel(({int width, ByteData data}) image, int x, int y) =>
          image.data.getUint32((y * image.width + x) * 4, Endian.big);
      int rgba(Color color) =>
          (color.toARGB32() << 8 & 0xffffffff) | (color.toARGB32() >> 24);

      try {
        await _mountQueue(tester, state,
            theme: AppTheme.darkTheme, beatGrids: grids);
        await _retirementContactOpenPair(tester, fixture);
        await _routeUntil(tester,
            () => peakA.evaluate().isNotEmpty && peakB.evaluate().isNotEmpty);
        expect(notchesA, findsNothing);
        expect(notchesB, findsNothing);
        expect((phase('A'), phase('B')), ('Unavailable', 'Unavailable'));
        final visit = tester
            .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
            .visit;
        final a = visit.waveformSource(DesktopDjSlot.a)!;
        final b = visit.waveformSource(DesktopDjSlot.b)!;
        final beatsA = List.generate(21, (i) => 6000 + 4100 * i + (i % 3) * 19);
        final beatsB = List.generate(20, (i) => 1250 + 6000 * i);
        DesktopDjBeatGrid grid(DesktopDjSourceSnapshot source, List<int> beats,
                {DesktopDjSourceKey? key,
                int? anchor,
                int? origin,
                int numerator = 4}) =>
            DesktopDjBeatGrid.fromQualifiedSource(
              key: key ?? source.key,
              extent: source.extent,
              beatFrames: beats,
              meter: (beatsPerBar: numerator, beatUnit: 4),
              barAnchorFrame: anchor,
              cycleOriginFrame: origin,
            )!;
        final gridA = grid(a, beatsA, anchor: beatsA[0], origin: beatsA[4]);
        final gridB = grid(b, beatsB, anchor: beatsB[1], origin: beatsB[1]);
        final baseline = await raster();
        grids.value = DesktopDjBeatGrids(a: gridA, b: gridB);
        // The route admits the fixture after its own scope checks.
        await tester.pump();
        await tester.pump();
        final aRect = inRoot(notchesA);
        final bRect = inRoot(notchesB);
        expect(aRect.center.dx, bRect.center.dx);
        for (final (side, rect) in [('A', aRect), ('B', bRect)]) {
          expect(inRoot(_rk('queue_dj_source_cursor_$side')).center.dx,
              rect.center.dx);
        }
        final active = await raster();
        final colors = Theme.of(tester.element(peakA)).colorScheme;
        final expectedBeatColumns = [
          for (final frame in beatsA)
            aRect.center.dx +
                (frame - cursor['A']!) * aRect.width / (8 * a.extent.rateHz),
        ];
        final seen = <int>{};
        final strip = aRect.top.round() + 2;
        for (var x = aRect.left.ceil(); x < aRect.right.floor(); x++) {
          if (pixel(active, x, strip) == pixel(baseline, x, strip)) continue;
          final index = expectedBeatColumns
              .indexWhere((beatX) => (beatX - (x + .5)).abs() <= 2.5);
          expect(index, isNonNegative,
              reason: 'ink must be on a measured beat');
          seen.add(index);
        }
        expect(seen, hasLength(beatsA.length));
        for (final (beat, width, height) in [
          (1, 1, 4),
          (8, 2, 7),
          (4, 4, 10)
        ]) {
          final x = (aRect.center.dx +
                  (beatsA[beat] - cursor['A']!) *
                      aRect.width /
                      (8 * a.extent.rateHz))
              .floor();
          final top = aRect.top.round();
          List<int> changedColumns(int y) => [
                for (var px = x - 4; px <= x + 4; px++)
                  if (pixel(active, px, y) != pixel(baseline, px, y)) px,
              ];
          expect(changedColumns(top + 2), hasLength(width),
              reason: 'notch $beat');
          expect(changedColumns(top + height - 1), isNotEmpty);
          expect(changedColumns(top + height), isEmpty);
        }
        for (final (finder, raw) in [
          (peakA, {'low': 1.0, 'mid': 0.0, 'high': 0.0}),
          (peakB, {'low': 0.0, 'mid': 1.0, 'high': 0.0})
        ]) {
          final rect = inRoot(finder);
          final plot = tester.widget<CustomPaint>(finder).painter!
              as DesktopDjDetailPainter;
          final total = plot.peaks.extent.frames, count = plot.peaks.count;
          final bin = (plot.centerFrame * count ~/ total) + 1;
          final start = bin * total ~/ count;
          final end = (bin + 1) * total ~/ count;
          final px = (rect.left + plot.xAtFrame((start + end) / 2, rect.width))
              .floor();
          final py = rect.center.dy.floor();
          expect(pixel(active, px, py),
              rgba(seratoWaveformColorForChannels(raw)!));
          expect(pixel(active, px, py), pixel(baseline, px, py));
        }
        expect(phase('A'), 'Beat 3 of 4, cycle 3 of 16');
        expect(phase('B'), 'Beat 1 of 4, cycle 5 of 16');
        final counter = inRoot(countPaint('A'));
        expect(counter.size, const Size(30, 10));
        for (var square = 0; square < 4; square++) {
          final x = (counter.left + 3 + 8 * square).floor();
          final y = (counter.top + 7).floor();
          expect(pixel(active, x, y) == rgba(colors.onSurface), square == 2);
          expect(pixel(active, x, y) != pixel(baseline, x, y), square == 2);
        }
        int progressPixels(({int width, ByteData data}) image) {
          final y = counter.top.floor();
          return [
            for (var x = counter.left.ceil(); x < counter.right.floor(); x++)
              if (pixel(image, x, y) != pixel(baseline, x, y)) x
          ].length;
        }

        expect(progressPixels(active), inInclusiveRange(5, 6));
        for (final f in [
          _rk('queue_dj_mixer'),
          _rk('queue_dj_search'),
          _rk('queue_dj_dock'),
          _rk('queue_dj_play_A'),
          _rk('queue_dj_play_B')
        ]) {
          expect(f.hitTestable(), findsOneWidget);
        }
        await _routeCapture(tester, 'beat-display-${size.width.toInt()}');

        final stillA = countInk('A'), stillB = countInk('B');
        final stillPictures = (counterPicture('A'), counterPicture('B'));
        final priorReads = reads['A']!;
        final notchInk = tester.widget<CustomPaint>(notchesA).painter;
        final notchPictures =
            (retainedPicture(notchesA), retainedPicture(notchesB));
        cursor['A'] = 33000; // Move within one beat; B stays parked.
        await tick();
        expect(reads['A'], greaterThan(priorReads));
        expect(tester.widget<CustomPaint>(notchesA).painter, same(notchInk));
        expect(retainedPicture(notchesA), isNot(same(notchPictures.$1)));
        expect(retainedPicture(notchesB), same(notchPictures.$2));
        expect(countInk('A'), same(stillA));
        expect(countInk('B'), same(stillB));
        expect((counterPicture('A'), counterPicture('B')), stillPictures);
        final aNotchesAfterMove = retainedPicture(notchesA);
        rateA = 1.16; // Accepted tempo changes alone cannot move the phase.
        await tick();
        expect(countInk('A'), same(stillA));
        expect(retainedPicture(notchesA), same(aNotchesAfterMove));
        expect(retainedPicture(notchesB), same(notchPictures.$2));
        final commands = fixture.wire.calls
            .where((m) => m.endsWith('Play') || m.endsWith('Pause'))
            .toList();
        await tester.tap(_rk('queue_dj_wave_zoom_in'));
        await tick();
        final zoomed = tester.widget<CustomPaint>(notchesA).painter!
            as DesktopDjBeatNotches;
        expect(zoomed.centerFrame, 33000);
        expect(zoomed.seconds, 4);
        expect(inRoot(notchesA).center.dx, aRect.center.dx);
        expect(
            fixture.wire.calls
                .where((m) => m.endsWith('Play') || m.endsWith('Pause')),
            commands);

        // Signed sample transitions: backward scratch, exact cue, forward
        // seek across a cycle, held pause sample, then both grid boundaries.
        for (final (sample, expected) in [
          (beatsA[4] - .25, 'Beat 4 of 4, cycle 16 of 16'),
          (beatsA[4].toDouble(), 'Beat 1 of 4, cycle 1 of 16'),
          (beatsA[20].toDouble(), 'Beat 1 of 4, cycle 1 of 16'),
          (beatsA.last + .25, 'Unavailable'),
          (beatsA.first - .25, 'Unavailable'),
        ]) {
          cursor['A'] = sample;
          await tick();
          expect(phase('A'), expected);
          expect(phase('B'), 'Beat 1 of 4, cycle 5 of 16');
          final held = countInk('A');
          await tick();
          expect(countInk('A'), same(held));
          if (sample == beatsA[4]) {
            expect(counterPicture('A'), isNot(same(stillPictures.$1)));
            final reset = await raster();
            expect(progressPixels(reset), inInclusiveRange(1, 2));
            expect(
                pixel(reset, (counter.left + 3).floor(),
                    (counter.top + 7).floor()),
                rgba(colors.onSurface));
          }
        }
        grids.value = DesktopDjBeatGrids(
          a: grid(
            a,
            beatsA,
            anchor: beatsA[0],
            key: (
              slot: a.key.slot,
              output: a.key.output,
              outputEpoch: a.key.outputEpoch,
              sourceId: a.key.sourceId,
              generation: a.key.generation,
              assignmentSequence: a.key.assignmentSequence + 1,
              occurrenceId: a.key.occurrenceId,
              queueItemId: a.key.queueItemId,
              rendition: a.key.rendition
            ),
          ),
          b: grid(b, beatsB,
              anchor: beatsB[1], origin: beatsB[1], numerator: 3),
        );
        await tester.pump();
        await tester.pump();
        expect(notchesA, findsNothing);
        expect(notchesB, findsOneWidget);
        expect((phase('A'), phase('B')), ('Unavailable', 'Unavailable'));
        final inactive = countInk('B');
        final inactivePicture = counterPicture('B');
        cursor['B'] = 76500;
        await tick();
        expect(countInk('B'), same(inactive));
        expect(counterPicture('B'), same(inactivePicture));
        expect(peakA, findsOneWidget);
        expect(peakB, findsOneWidget);
        final unmetered = await raster();
        grids.value = const DesktopDjBeatGrids();
        await tester.pump();
        await tester.pump();
        final noGrid = await raster();
        final upperB = bRect.top.round();
        for (final beat in beatsB) {
          final delta = beat - cursor['B']!;
          if (delta.abs() >= 2 * b.extent.rateHz) continue;
          final x =
              (bRect.center.dx + delta * bRect.width / (4 * b.extent.rateHz))
                  .floor();
          expect(pixel(unmetered, x, upperB + 2),
              isNot(pixel(noGrid, x, upperB + 2)));
          expect(pixel(unmetered, x, upperB + 4), pixel(noGrid, x, upperB + 4));
        }

        // Compare the 32-second raster with an otherwise identical gridless
        // render. Dense thin beats yield, but every separated bar/cycle stays.
        cursor['A'] = 0;
        for (var i = 0; i < 3; i++) {
          await tester.tap(_rk('queue_dj_wave_zoom_out'));
          await tick();
        }
        final denseBackground = await raster();
        grids.value = DesktopDjBeatGrids(a: gridA);
        await tester.pump();
        await tester.pump();
        final dense = await raster();
        final rect = inRoot(notchesA);
        int changedNear(int index, int row, int radius) {
          final x = (rect.center.dx +
                  beatsA[index] * rect.width / (32 * a.extent.rateHz))
              .floor();
          final y = rect.top.round() + row;
          return [
            for (var px = x - radius; px <= x + radius; px++)
              if (pixel(dense, px, y) != pixel(denseBackground, px, y)) px
          ].length;
        }

        for (final bar in [0, 8, 12, 16]) {
          expect(changedNear(bar, 6, 2), 2);
        }
        for (final cycle in [4, 20]) {
          expect(changedNear(cycle, 9, 3), 4);
        }
        expect([
          for (var i = 1; i < 20; i++)
            if (i % 4 != 0) changedNear(i, 2, 0)
        ], contains(0));
        expect(phase('A'), 'Unavailable');
      } finally {
        if (state.signedQueueTransportInUse) {
          await tester.runAsync(() => state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 5)));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    }, skip: !_enabled);
  }
}

void _deniedCursorLifecycleCase(TestWidgetsFlutterBinding binding) {
  testWidgets(
      'desktop /queue keeps an exact cursor denial across lifecycle ABA',
      (tester) async {
    _retirementContactViewport(tester);
    await loadFlightFonts(tester);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final grids = ValueNotifier(const DesktopDjBeatGrids());
    addTearDown(grids.dispose);
    final oldFrame = _Hold('djDeckFrame', 'sample');
    final reads = <String>[];
    var status = 'sample', nextPending = false, holdOld = false;
    var oldDelivered = false;
    var frame = 24000.0;
    final fixture = (await tester.runAsync(() => _PairFixture.create(
          binding,
          'replace',
          activate: false,
          wrap: (wire, call) async {
            final args = Map<String, dynamic>.from(call.arguments as Map);
            switch (call.method) {
              case 'flx4RouteAuthority':
                return {};
              case 'park':
              case 'close':
                return {
                  'token': args['token'],
                  'drained': call.method == 'close'
                };
              case 'activate':
                return {
                  ...await wire.handle(call) as Map,
                  'djDeckFrameVersion': 1,
                  'djDeckPeaksVersion': 1,
                };
              case 'djDeckPeaks':
              case 'djDeckFrame':
                if (args['slot'] == 'A') {
                  return {...args, 'status': 'unavailable'};
                }
                final anchor = wire._peerCursor!;
                for (final field in [
                  'token',
                  'outputEpoch',
                  'sourceId',
                  'generation',
                  'assignmentSequence',
                ]) {
                  expectSync(args[field], anchor[field]);
                }
                final extent = {
                  'sourceRateHz': anchor['sourceRateHz'],
                  'sourceFrames': anchor['sourceFrames'],
                };
                if (call.method == 'djDeckPeaks') {
                  return {
                    ...args,
                    ...extent,
                    'status': 'measured',
                    'minMax': [-.25, .4],
                  };
                }
                final replyStatus = nextPending ? 'pending' : status;
                nextPending = false;
                reads.add(replyStatus);
                if (replyStatus != 'sample') {
                  return {...args, 'status': replyStatus};
                }
                final reply = {
                  ...args,
                  ...extent,
                  'status': 'sample',
                  'sourceFrame': frame,
                  'baseRate': 1.0,
                  'rate': 1.0,
                  'minSpeed': .84,
                  'maxSpeed': 1.16,
                };
                if (holdOld) {
                  holdOld = false;
                  oldFrame.entered.complete();
                  await oldFrame.release.future;
                  oldDelivered = true;
                }
                return reply;
              default:
                return wire.handle(call);
            }
          },
        )))!;
    final state = fixture.f.state;
    final view = find.byType(DesktopQueueDjView);
    final guide = _rk('queue_dj_source_cursor_B');
    final notches = _rk('queue_dj_beat_notches_B');
    final peaks = _rk('queue_dj_source_peaks_B');
    String? phase() => tester
        .widget<Semantics>(find.descendant(
            of: _rk('queue_dj_beat_count_B'), matching: find.byType(Semantics)))
        .properties
        .value;
    double? jogPhase() =>
        (tester.widget<CustomPaint>(_rk('queue_dj_jog_ink_B')).painter!
                as DesktopDjJogPainter)
            .phase;
    void showsFrame(double expected, String beat) {
      expect(guide, findsOneWidget);
      expect(
          (tester.widget<CustomPaint>(peaks).painter! as DesktopDjDetailPainter)
              .centerFrame,
          expected);
      expect(
          (tester.widget<CustomPaint>(notches).painter! as DesktopDjBeatNotches)
              .liveCursor!
              .frame,
          expected);
      expect(phase(), beat);
      expect(jogPhase(), isNotNull);
    }

    void showsNoFrame() {
      expect(_rk('queue_dj_elapsed_B'), findsNothing);
      expect(_rk('queue_dj_remaining_B'), findsNothing);
      expect(guide, findsNothing);
      expect(peaks, findsNothing);
      expect(notches, findsNothing);
      expect(phase(), 'Unavailable');
      expect(jogPhase(), isNull);
    }

    Future<void> tick() async {
      await tester.pump(const Duration(milliseconds: 32));
      await tester.pump();
    }

    try {
      await _mountQueue(tester, state, beatGrids: grids);
      await _retirementContactOpenPair(tester, fixture);
      for (final (from, to) in [('Play', 'Pause'), ('Pause', 'Play')]) {
        await tester.runAsync(() => tester.tap(find.byTooltip('$from Deck B')));
        await _routeUntil(
            tester, () => find.byTooltip('$to Deck B').evaluate().isNotEmpty);
      }
      final mountedView = tester.state(view);
      final visit = tester.widget<DesktopQueueDjView>(view).visit;
      DesktopDjSourceSnapshot source() =>
          visit.waveformSource(DesktopDjSlot.b)!;
      final incumbent = source();
      expect(visit.bPlaying, isFalse);
      expect(incumbent.sourceFrame, 34);
      void qualify(DesktopDjSourceSnapshot snapshot) {
        grids.value = DesktopDjBeatGrids(
            b: DesktopDjBeatGrid.fromQualifiedSource(
          key: snapshot.key,
          extent: snapshot.extent,
          beatFrames: [0, 12000, 24000, 36000, 48000],
          meter: (beatsPerBar: 4, beatUnit: 4),
          barAnchorFrame: 0,
          cycleOriginFrame: 0,
        )!);
      }

      qualify(incumbent);
      await _routeUntil(tester, () => peaks.evaluate().isNotEmpty);
      await tick();
      showsFrame(24000, 'Beat 3 of 4, cycle 3 of 16');

      Future<void> suspendResume() async {
        final before = reads.length;
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await tick();
        expect(reads, hasLength(before));
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        expect(tester.state(view), same(mountedView));
        expect(tester.widget<DesktopQueueDjView>(view).visit, same(visit));
        expect(source(), incumbent);
        expect(reads, hasLength(before));
      }

      // A positive receipt is still visit-local; pending can only show the
      // ordinary paused ACK in the absence of a denial.
      await suspendResume();
      nextPending = true;
      await tick();
      expect(reads.last, 'pending');
      showsFrame(34, 'Beat 1 of 4, cycle 1 of 16');

      status = 'unavailable';
      await tick();
      expect(reads.last, 'unavailable');
      showsNoFrame();
      status = 'sample';
      holdOld = true;
      frame = 12000;
      await tick();
      expect(oldFrame.entered.isCompleted, isTrue);
      showsNoFrame();

      await suspendResume();
      final resumed = reads.length;
      nextPending = true;
      await tick();
      expect(reads.skip(resumed), ['pending']);
      showsNoFrame();
      frame = 36000;
      await tick();
      expect(reads.skip(resumed), ['pending', 'sample']);
      showsFrame(36000, 'Beat 4 of 4, cycle 4 of 16');
      final freshJog = jogPhase();
      oldFrame.release.complete();
      await tester.pump();
      await tester.pump();
      expect(oldDelivered, isTrue);
      expect(reads.skip(resumed), ['pending', 'sample']);
      showsFrame(36000, 'Beat 4 of 4, cycle 4 of 16');
      expect(jogPhase(), freshJog);

      status = 'unavailable';
      await tick();
      showsNoFrame();
      status = 'pending';
      final sibling = state.snapshot.cues[2];
      await tester.runAsync(
          () => tester.tap(_rk('queue_dj_load_B_${sibling.queueItemId}')));
      final replacement = _rk('queue_dj_assignment_B_${sibling.queueItemId}');
      await _routeUntil(tester, () => replacement.evaluate().isNotEmpty);
      final successor = source();
      expect(successor.key, isNot(incumbent.key));
      expect(successor.key.queueItemId, sibling.queueItemId);
      expect(visit.bPlaying, isFalse);
      expect(successor.sourceFrame, 0);
      qualify(successor);
      await _routeUntil(tester, () => peaks.evaluate().isNotEmpty);
      showsFrame(0, 'Beat 1 of 4, cycle 1 of 16');
      expect(tester.widget<Text>(_rk('queue_dj_elapsed_B')).data, '0:00.0');
      status = 'sample';
      final beforeReplacementSample = reads.length;
      await tick();
      expect(reads.skip(beforeReplacementSample), ['sample']);
      showsFrame(36000, 'Beat 4 of 4, cycle 4 of 16');
    } finally {
      if (!oldFrame.release.isCompleted) oldFrame.release.complete();
      if (state.signedQueueTransportInUse) {
        await tester.runAsync(() => state
            .returnToLegacyQueueBackend()
            .timeout(const Duration(seconds: 5)));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  }, skip: !_enabled);
}
