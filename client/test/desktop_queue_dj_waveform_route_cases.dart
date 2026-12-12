part of 'signed_queue_core_test.dart';

// Measure both channels of the prepared 96k-frame fixture, 100 frames per bin.
List<double> _queueWaveBins(ByteData data) {
  expectSync(data.lengthInBytes, 44 + 96000 * 4);
  final bins = <double>[];
  for (var offset = 44; offset < data.lengthInBytes; offset += 400) {
    var lo = 1.0, hi = -1.0;
    for (var i = offset; i < offset + 400; i += 2) {
      final value = data.getInt16(i, Endian.little) / 32768;
      if (value < lo) lo = value;
      if (value > hi) hi = value;
    }
    bins.addAll([lo, hi]);
  }
  return bins;
}

void _waveformRouteCases(TestWidgetsFlutterBinding binding) {
  if (_enabled) _waveformHotCueCase(binding);
  testWidgets('desktop /queue uses only accepted source waveform cursors',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 740);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final fixture = (await tester.runAsync(
        () => _PairFixture.create(binding, 'rate', activate: false)))!;
    final state = fixture.f.state;
    Object? token;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
        (call) async {
      if (call.method == 'park' || call.method == 'close') {
        expect(call.arguments, {'token': token});
        return {'token': token, if (call.method == 'close') 'drained': true};
      }
      final result = await fixture.wire.handle(call);
      if (call.method == 'prepare') token = (result as Map)['token'];
      return result;
    });
    final router = await _mountQueue(tester, state);
    final a = _rk('queue_dj_source_cursor_A');
    final b = _rk('queue_dj_source_cursor_B');
    try {
      await _routeFrames(tester);
      expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
      if (!_enabled) {
        expect(_rk('queue_dj_view_switch'), findsNothing);
        expect(a, findsNothing);
        expect(b, findsNothing);
        expect(fixture.wire.calls, isEmpty);
        return;
      }
      await tester.tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      expect(a, findsNothing);
      expect(b, findsNothing);
      expect(find.text('No track loaded'), findsNWidgets(2));
      await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
      await _routeUntil(
          tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
      expect(a, findsOneWidget);
      expect(b, findsNothing);
      expect(find.text('Waveform unavailable'), findsOneWidget);
      expect(find.text('No track loaded'), findsOneWidget);
      await _routeCapture(tester, 'waveform-route-vacant-1280');

      final target = state.snapshot.cues[1];
      final sibling = state.snapshot.cues[2];
      final load = _rk('queue_dj_load_B_${target.queueItemId}');
      final loading = fixture.wire.hold('deckBObserve', status: 'cursor');
      await _tapUntil(tester, load, loading);
      expect(a, findsOneWidget);
      expect(b, findsNothing);
      loading.release.complete();
      final accepted = _rk('queue_dj_assignment_B_${target.queueItemId}');
      await _routeUntil(tester, () => accepted.evaluate().isNotEmpty);
      expect(_rk('queue_dj_assignment_B_${sibling.queueItemId}'), findsNothing);
      expect(b, findsOneWidget);
      expect(find.text('Waveform unavailable'), findsNWidgets(2));
      expect(_rk('queue_dj_source_peaks_A'), findsNothing);
      expect(_rk('queue_dj_source_peaks_B'), findsNothing);
      await _routeCapture(tester, 'waveform-route-ready-1280');

      final play = _rk('queue_dj_play_B');
      final playing = fixture.wire.hold('deckBObserve', status: 'cursor');
      await _tapUntil(tester, play, playing);
      expect(a, findsOneWidget);
      expect(b, findsNothing);
      playing.release.complete();
      await _routeUntil(
          tester, () => tester.widget<IconButton>(play).onPressed != null);
      expect(a, findsOneWidget);
      expect(b, findsNothing);
      final observes = fixture.wire.count('deckBObserve');
      await _routeFrames(tester);
      expect(fixture.wire.count('deckBObserve'), observes);
    } finally {
      fixture.wire.releaseRouteHold();
      if (state.signedQueueTransportInUse) {
        await tester.runAsync(() => state
            .returnToLegacyQueueBackend()
            .timeout(const Duration(seconds: 5)));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

void _waveformHotCueCase(TestWidgetsFlutterBinding binding) {
  testWidgets('desktop /queue Hot Cue markers follow only their assignment',
      (tester) async {
    _retirementContactViewport(tester);
    await loadFlightFonts(tester);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final grids = ValueNotifier(const DesktopDjBeatGrids());
    addTearDown(grids.dispose);
    final peaks = <String, List<double>>{};
    final cursor = {'A': 24000.25, 'B': 0.0};
    final armed = <String>{};
    var denyA = false, passiveB = false;
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'replace', activate: false,
            wrap: (wire, call) async {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          if (call.method == 'flx4RouteAuthority') return {};
          if (call.method == 'park' || call.method == 'close') {
            return {'token': args['token'], 'drained': call.method == 'close'};
          }
          if (call.method.startsWith('loop') ||
              call.method == 'hotCueState' ||
              call.method.startsWith('djDeck')) {
            final side = args['slot'] as String;
            final anchor =
                side == 'A' ? wire.rows['1']['reply'] : wire._peerCursor!;
            if (call.method == 'hotCueState' || call.method == 'loopState') {
              return {
                ...args,
                'status': 'ready',
                for (final key in [
                  'outputEpoch',
                  'generation',
                  'sourceId',
                  'traversalRevision'
                ])
                  key: anchor[key],
              };
            }
            if (call.method == 'loopSubmit' || call.method == 'loopObserve') {
              final observe = call.method == 'loopObserve';
              final sequence = side == 'A' ? 9 : 10;
              expectSync(args['operation'], 'in');
              expectSync(
                  args['traversalRevision'], anchor['traversalRevision']);
              if (observe) {
                expectSync(args['sequence'], sequence);
                armed.add(side);
              }
              return {
                ...args,
                'status': observe ? 'applied' : 'submitted',
                'commandTraversalRevision': args['traversalRevision'],
                'sequence': sequence,
                if (observe) ...{
                  'structuralSequence': sequence,
                  'loopInFrame': side == 'A' ? 24000.25 : 34.0,
                  'loopOutFrame': -1.0,
                },
              };
            }
            for (final key in [
              'token',
              'outputEpoch',
              'generation',
              'sourceId',
              'assignmentSequence'
            ]) {
              expectSync(args[key], anchor[key]);
            }
            final wave = call.method == 'djDeckPeaks';
            if (!wave) expectSync(call.method, 'djDeckFrame');
            if (!wave && side == 'A' && denyA) {
              return {...args, 'status': 'unavailable'};
            }
            return {
              ...args,
              'sourceFrames': 96000,
              'sourceRateHz': 48000,
              if (wave) ...{
                'status': 'measured',
                'minMax': peaks[side]
              } else ...{
                'status': 'sample',
                'sourceFrame': cursor[side],
                'rate': 1.0,
                'baseRate': 1.0,
                'minSpeed': .84,
                'maxSpeed': 1.16,
              },
            };
          }
          // Keep passive pad reads separate from the recorded Load/Play/Pause/Detach ACKs.
          if (const {'deckBPlay', 'deckBPause', 'deckBDetach'}
              .contains(call.method)) {
            passiveB = false;
          }
          if (call.method == 'deckBObserve' && passiveB) {
            return {
              ...wire._peerCursor!,
              if (armed.isNotEmpty && wire._peerCursor!['generation'] == 6)
                'structuralSequence': 8 + armed.length,
            };
          }
          final reply = await wire.handle(call);
          if (call.method == 'deckBObserve' &&
              (reply as Map)['status'] == 'cursor') {
            passiveB = true;
          }
          if (call.method == 'snapshot') {
            return {
              ...reply as Map,
              'sourceFrame': 24000.25,
              if (armed.isNotEmpty) 'structuralSequence': 8 + armed.length,
            };
          }
          if (call.method == 'activate') {
            return {
              ...reply as Map,
              'hotCueVersion': 1,
              'manualLoopVersion': 1,
              'djDeckFrameVersion': 1,
              'djDeckPeaksVersion': 1
            };
          }
          return reply;
        })))!;
    final state = fixture.f.state;
    await tester.runAsync(() async {
      for (final (side, file) in [
        ('A', fixture.f.old),
        ('B', fixture.peerFile)
      ]) {
        final data = ByteData.sublistView(await file.readAsBytes());
        peaks[side] = _queueWaveBins(data);
      }
    });
    Finder pad(String side, int n) => _rk('queue_dj_hot_cue_${side}_$n');
    Finder stem(String side, int n) => _rk('queue_dj_hot_cue_tick_${side}_$n');
    Finder flag(String side, int n) => _rk('queue_dj_hot_cue_flag_${side}_$n');
    Finder plot(String side) => _rk('queue_dj_source_peaks_$side');
    Future<void> tap(Finder target) async {
      expect(target.hitTestable(), findsOneWidget);
      await tester.runAsync(() => tester.tap(target));
      await _routeFrames(tester);
    }

    Future<void> ready(String side, int n) => _routeUntil(
        tester,
        () =>
            plot(side).evaluate().isNotEmpty &&
            tester.widget<OutlinedButton>(pad(side, n)).onPressed != null);
    void check(String side, int n, double fraction) {
      expect(find.descendant(of: flag(side, n), matching: find.text('$n')),
          findsOneWidget);
      final rect = tester.getRect(plot(side));
      expect(tester.getCenter(stem(side, n)).dx,
          closeTo(rect.left + rect.width * fraction, .01));
      expect(tester.getCenter(_rk('queue_dj_source_cursor_$side')).dx,
          rect.center.dx);
      expect(tester.getRect(flag(side, n)).top, greaterThan(rect.top + 10));
    }

    try {
      await _mountQueue(tester, state,
          theme: SoundQDesktopTheme.apply(AppTheme.darkTheme),
          beatGrids: grids);
      await _routeFrames(tester);
      await tap(_rk('queue_dj_view_switch'));
      await tap(_rk('queue_dj_activate'));
      await ready('A', 3);
      final visit = tester
          .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
          .visit;
      await _routeUntil(tester,
          () => visit.waveformSource(DesktopDjSlot.a)?.sourceFrame == 24000.25);
      final a = visit.waveformSource(DesktopDjSlot.a)!;
      grids.value = DesktopDjBeatGrids(
          a: DesktopDjBeatGrid.fromQualifiedSource(
              key: a.key,
              extent: a.extent,
              beatFrames: List.generate(16, (i) => i * 6000),
              meter: (beatsPerBar: 4, beatUnit: 4),
              barAnchorFrame: 0));
      await _routeFrames(tester);
      expect(_rk('queue_dj_beat_notches_A'), findsOneWidget);
      expect(flag('A', 3), findsNothing);
      await tap(pad('A', 3));
      expect(find.byTooltip('Recall Hot Cue 3 for Deck A'), findsOneWidget);
      await _routeCapture(tester, 'markers-vacant-1280');
      check('A', 3, .5);
      expect(stem('B', 3), findsNothing);
      final bank = visit.hotCuesFor(DesktopDjSlot.a)!;
      expect(bank.markersFor(a), [(pad: 3, frame: 24000.25)]);
      final overview = _rk('queue_dj_overview_A');
      final tick = _rk('queue_dj_overview_tick_A_3');
      expect(overview, findsOneWidget);
      expect(_rk('queue_dj_overview_B'), findsNothing);
      void checkOverview() {
        final rect = tester.getRect(overview);
        expect(tester.getCenter(tick).dx,
            closeTo(rect.left + rect.width * .25, .01));
        expect(tester.getSize(tick).width, greaterThan(2));
      }

      checkOverview();
      tester.view.physicalSize = const Size(1440, 900);
      await _routeFrames(tester);
      final first = state.snapshot.cues[1], next = state.snapshot.cues[2];
      await tap(_rk('queue_dj_load_B_${first.queueItemId}'));
      await ready('B', 8);
      await tap(pad('B', 8));
      check('B', 8, .5);
      final marker = tester.widget(flag('A', 3));
      final peer = tester.widget(flag('B', 8));
      final mixer = tester.widget(_rk('queue_dj_mixer'));
      var padNotifications = 0;
      void notified() => padNotifications++;
      bank.addListener(notified);
      cursor['A'] = 72000.25;
      await _routeFrames(tester);
      bank.removeListener(notified);
      expect(padNotifications, 0);
      check('A', 3, .375);
      check('B', 8, .5);
      expect(tester.widget(flag('A', 3)), same(marker));
      expect(tester.widget(flag('B', 8)), same(peer));
      expect(tester.widget(_rk('queue_dj_mixer')), same(mixer));
      await _routeCapture(tester, 'markers-forward-1440');
      cursor['A'] = .25;
      cursor['B'] = 24000.0;
      await _routeFrames(tester);
      check('A', 3, .5625);
      check('B', 8, .4375);
      await tap(_rk('queue_dj_wave_zoom_in'));
      check('A', 3, .625);
      check('B', 8, .375);
      checkOverview();
      await _routeCapture(tester, 'markers-reverse-zoom-1440');
      denyA = true;
      await _routeFrames(tester);
      expect(overview, findsNothing);
      expect(tick, findsNothing);
      expect(stem('A', 3), findsNothing);
      check('B', 8, .375);
      denyA = false;
      await _routeFrames(tester);
      check('A', 3, .625);
      await tap(_rk('queue_dj_hot_cue_clear_A'));
      await tap(pad('A', 3));
      expect(tick, findsNothing);
      expect(overview, findsOneWidget);
      expect(flag('A', 3), findsNothing);
      expect(stem('A', 3), findsNothing);
      check('B', 8, .375);
      await _routeCapture(tester, 'markers-cleared-1440');
      for (var n = 1; n <= 8; n++) {
        await tap(pad('A', n));
      }
      for (var n = 1; n <= 8; n++) {
        check('A', n, .625);
        if (n > 1) {
          expect(tester.getRect(flag('A', n)).left,
              greaterThan(tester.getRect(flag('A', n - 1)).right));
        }
      }
      await _routeCapture(tester, 'markers-coincident-1440');
      expect(fixture.wire.count('seek'), 0);
      expect(fixture.wire.count('deckBPlay'), 0);
      // Follow the recorded transport turns up to same-ID replacement.
      for (final (side, verb) in [
        ('B', 'Play'),
        ('A', 'Pause'),
        ('A', 'Play'),
        ('B', 'Pause')
      ]) {
        await tap(find.byTooltip('$verb Deck $side'));
        final settled = verb == 'Play' ? 'Pause' : 'Play';
        await _routeUntil(tester,
            () => find.byTooltip('$settled Deck $side').evaluate().isNotEmpty);
      }
      final previous = visit.waveformSource(DesktopDjSlot.b)!;
      final oldBank = visit.hotCuesFor(DesktopDjSlot.b)!;
      expect(oldBank.markersFor(previous), [(pad: 8, frame: 0.0)]);
      expect(bank.markersFor(previous), isEmpty);
      check('B', 8, .375);
      // Insert two IN receipts after the recorded Pause (8), then move
      // Detach and the following assignment forward by those two commands.
      for (final index in ['21', '26', '27', '28']) {
        final reply = fixture.wire.rows[index]['reply'] as Map;
        for (final key in [
          'sequence',
          'assignmentSequence',
          'structuralSequence',
          'traversalRevision'
        ]) {
          if (reply.containsKey(key)) reply[key] += 2;
        }
      }
      cursor['A'] = 24000.25;
      cursor['B'] = 34;
      for (final side in ['A', 'B']) {
        await tap(_rk('queue_dj_loop_${side}_in'));
        await _routeUntil(tester, () => _loopPlot(side).evaluate().isNotEmpty);
        _expectLoopPlots(side, true);
      }
      expect(oldBank.loopMarksFor(previous), (start: 34.0, end: null));
      expect(bank.loopMarksFor(previous), isNull);
      for (var n = 1; n <= 8; n++) {
        check('A', n, .5);
        expect(tester.getRect(flag('A', n)).left,
            greaterThan(tester.getCenter(plot('A')).dx));
      }
      await _routeCapture(tester, 'loop-cue-overlap-1440');
      cursor['A'] = .25;
      cursor['B'] = 24000;
      await _routeFrames(tester);
      await tap(_rk('queue_dj_load_B_${next.queueItemId}'));
      await _routeUntil(
          tester,
          () => _rk('queue_dj_assignment_B_${next.queueItemId}')
              .evaluate()
              .isNotEmpty);
      await ready('B', 8);
      final successor = visit.waveformSource(DesktopDjSlot.b)!;
      expect(successor.key.sourceId, previous.key.sourceId);
      expect(successor.key.generation, isNot(previous.key.generation));
      expect(oldBank.markersFor(previous), isEmpty);
      expect(oldBank.markersFor(successor), isEmpty);
      expect(oldBank.loopMarksFor(previous), isNull);
      expect(oldBank.loopMarksFor(successor), isNull);
      _expectLoopPlots('B', false);
      _expectLoopPlots('A', true);
      expect(_rk('queue_dj_overview_tick_B_8'), findsNothing);
      expect(stem('B', 8), findsNothing);
      expect(flag('B', 8), findsNothing);
      check('A', 3, .625);
      await _routeCapture(tester, 'markers-replaced-1440');
      await tap(pad('B', 2));
      check('B', 2, .375);
      final freshBank = visit.hotCuesFor(DesktopDjSlot.b)!;
      expect(freshBank.markersFor(previous), isEmpty);
      expect(freshBank.markersFor(successor), [(pad: 2, frame: 0.0)]);
    } finally {
      if (state.signedQueueTransportInUse) {
        await tester.runAsync(() => state
            .returnToLegacyQueueBackend()
            .timeout(const Duration(seconds: 5)));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
