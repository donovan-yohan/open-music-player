part of 'signed_queue_core_test.dart';

void _filterCases(TestWidgetsFlutterBinding binding) {
  for (final (mode, size) in [
    ('EQ image', const Size(1280, 740)),
    ('legacy image', const Size(1440, 900)),
    ('wrong discovery generation', const Size(1280, 740)),
    ('older exact receipt', const Size(1280, 740)),
    ('overlapping contacts', const Size(1280, 740)),
  ]) {
    testWidgets('desktop /queue sweep Filter $mode', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      var occupied = false, sequence = 30, reads = 0, closes = 0;
      final supportsEq = mode != 'legacy image';
      final writes = <(Object?, Object?, Object?)>[];
      final held = _Hold('mixerObserve', 'applied');
      _ConsoleWork? work;
      final p = (await tester.runAsync(() => _PairFixture.create(binding, 'b',
              activate: false, wrap: (wire, call) async {
            final state = wire.rows['23']['reply'] as Map;
            final token = state['token'];
            final epoch = state['outputEpoch'];
            final args = Map<String, dynamic>.from(call.arguments as Map);
            if (call.method == 'activate') {
              final reply = await wire.handle(call) as Map;
              return {...reply, if (supportsEq) 'mixerEqVersion': 1};
            }
            switch (call.method) {
              case 'mixerState':
                expectSync(args, {'token': token});
                final b = state['slotB'] as Map;
                return {
                  ...state,
                  if (!occupied)
                    'slotB': {'sourceId': 0, 'generation': 0}
                  else if (mode == 'wrong discovery generation')
                    'slotB': {...b, 'generation': (b['generation'] as int) + 1},
                  if (supportsEq) 'mixerEqVersion': 1,
                };
              case 'mixerSubmit':
                final side = args['slot'];
                final op = args['operation'];
                final value = args['value'];
                expectSync(args, {
                  'token': token,
                  'outputEpoch': epoch,
                  'slot': side,
                  'slot$side': state['slot$side'],
                  'operation': op,
                  'value': value,
                });
                writes.add((side, op, value));
                return {
                  'token': token,
                  'status': 'submitted',
                  'outputEpoch': epoch,
                  'sequence': ++sequence,
                };
              case 'mixerObserve':
                expectSync(args, {
                  'token': token,
                  'outputEpoch': epoch,
                  'sequence': sequence,
                });
                if (++reads == 1) {
                  held.entered.complete();
                  await held.release.future;
                }
                return {
                  'token': token,
                  'status': 'applied',
                  'outputEpoch': epoch,
                  'sequence':
                      mode == 'older exact receipt' ? sequence - 1 : sequence,
                  'structuralSequence': sequence,
                };
              case 'park':
                return {'token': token};
              case 'close':
                closes++;
                return {'token': token, 'drained': true};
              default:
                return wire.handle(call);
            }
          })))!;
      final router = await _mountQueue(tester, p.f.state);
      final semantics = tester.ensureSemantics();
      Finder dial(String side) => _rk('queue_dj_strip_${side}_filter');
      String readback(String side) => tester.getSemantics(dial(side)).value;
      const mouse = ui.PointerDeviceKind.mouse;
      Offset at(String side, [double x = 0]) =>
          tester.getCenter(dial(side)) + Offset(x, 0);
      Future<void> click(String side, [double x = 0]) async {
        await tester.runAsync(() => tester.tapAt(at(side, x), kind: mouse));
      }

      List<Rect> geometry() =>
          ['A', 'B'].map((side) => tester.getRect(dial(side))).toList();
      try {
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        expect(dial('A'), findsOneWidget);
        expect(dial('B'), findsOneWidget);
        expect(readback('A'), 'Unavailable');
        expect(readback('B'), 'Unavailable');
        final boxes = geometry();
        expect(boxes.first.overlaps(boxes.last), isFalse);
        for (final box in boxes) {
          expect(box.height, 32);
          expect(box.width, greaterThanOrEqualTo(32));
          expect(
              box.overlaps(tester.getRect(_rk('queue_dj_mix_track'))), isFalse);
        }
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(tester, () => readback('A') == 'Dry');
        expect(readback('B'), 'Unavailable');
        await click('B', -14);
        expect(writes, isEmpty);
        expect(tester.getSemantics(_rk('queue_dj_eq_A_High')).value,
            supportsEq ? '0 dB' : 'Unavailable');

        if (mode == 'overlapping contacts') {
          final first = await tester.startGesture(at('A', -14));
          final second = await tester.startGesture(at('A'));
          try {
            final third = await tester.startGesture(at('A', 5));
            await third.moveTo(at('A', 14));
            await tester.runAsync(third.up);
            await _routeFrames(tester);
            expect(writes, isEmpty,
                reason: 'Third contact released while first and second held');
          } finally {
            await first.cancel();
            await second.up();
          }
          await _routeFrames(tester);
          expect(writes, isEmpty, reason: 'Draining the group must not submit');

          final fresh = await tester.startGesture(at('A'));
          await fresh.moveTo(at('A', -14));
          expect(writes, isEmpty, reason: 'Fresh contact previews before up');
          await tester.runAsync(fresh.up);
          await _routeUntil(tester, () => held.entered.isCompleted);
          expect(writes, [('A', 'filter', -1.0)]);
          expect(readback('A'), 'Dry');
          held.release.complete();
          await _routeUntil(tester, () => readback('A') == 'Low-pass 100%');
          expect(writes, [('A', 'filter', -1.0)]);
          expect(reads, 1);
          return;
        }

        // Keep the original mounted contact across B's distinct duplicate
        // occurrence admission, including readiness withheld at the channel.
        final stale = await tester.startGesture(at('A', 14), kind: mouse);
        occupied = true;
        final target = p.f.state.snapshot.cues[1];
        final load = p.wire.hold('deckBObserve', status: 'cursor');
        await _tapUntil(
            tester, _rk('queue_dj_load_B_${target.queueItemId}'), load);
        expect(readback('B'), 'Unavailable');
        load.release.complete();
        final playB = _rk('queue_dj_play_B');
        await _routeUntil(
            tester,
            () =>
                playB.hitTestable().evaluate().isNotEmpty &&
                tester.widget<IconButton>(playB).onPressed != null);
        await stale.up();
        await _routeFrames(tester);
        expect(writes, isEmpty);
        expect(geometry(), boxes);
        if (mode == 'wrong discovery generation') {
          expect(readback('B'), 'Unavailable');
          await click('B', 14);
          expect(writes, isEmpty);
        } else {
          expect(readback('B'), 'Dry');
        }

        final drag = await tester.startGesture(at('A'), kind: mouse);
        await drag.moveTo(at('A', -14));
        await _routeFrames(tester);
        expect(readback('A'), 'Dry');
        expect(writes, isEmpty, reason: 'drag preview has not released');
        await drag.cancel();
        await _routeFrames(tester);
        expect(writes, isEmpty);
        if (mode == 'EQ image') work = _ConsoleWork(tester);
        await click('A', -14);
        await _routeUntil(tester, () => held.entered.isCompleted);
        expect(readback('A'), 'Dry');
        expect(writes, [('A', 'filter', -1.0)]);
        final face = find.descendant(
            of: dial('A'), matching: find.byType(DesktopQueueDjDial));
        work?.expectOnly(
            'A filter released, ACK held', 'queue_dj_strip_A_filter');
        expect(tester.widget<DesktopQueueDjDial>(face).position, 0);
        expect(tester.widget<DesktopQueueDjDial>(face).preview, isTrue);
        held.release.complete();
        if (mode == 'older exact receipt') {
          await _routeUntil(tester, () => readback('A') == 'Unavailable');
          expect(readback('B'), 'Unavailable');
          await click('B', 14);
          expect(writes, hasLength(1));
          return;
        }
        await _routeUntil(tester, () => readback('A') == 'Low-pass 100%');
        work?.expectOnly('A filter exact ACK', 'queue_dj_strip_A_filter');
        expect(tester.widget<DesktopQueueDjDial>(face).position, 0);
        expect(tester.widget<DesktopQueueDjDial>(face).preview, isFalse);
        if (mode == 'wrong discovery generation') return;
        final eqA = _rk('queue_dj_eq_A_High');
        await tester.runAsync(() => tester
            .tapAt(tester.getCenter(eqA) + const Offset(14, 0), kind: mouse));
        if (supportsEq) {
          await _routeUntil(
              tester, () => tester.getSemantics(eqA).value == '+6.0 dB');
        } else {
          await _routeFrames(tester);
          expect(tester.getSemantics(eqA).value, 'Unavailable');
        }
        expect(readback('A'), 'Low-pass 100%');
        expect(readback('B'), 'Dry');
        await click('B', 14);
        await _routeUntil(tester, () => readback('B') == 'High-pass 100%');
        expect(readback('A'), 'Low-pass 100%');
        await tester
            .runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft));
        await _routeUntil(tester, () => readback('B') == 'High-pass 95%');
        await tester
            .runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.enter));
        await _routeUntil(tester, () => readback('B') == 'Dry');
        await click('A');
        await _routeUntil(tester, () => readback('A') == 'Dry');
        expect(writes, [
          ('A', 'filter', -1.0),
          if (supportsEq) ('A', 'eqHigh', 6.0),
          ('B', 'filter', 1.0),
          ('B', 'filter', .95),
          ('B', 'filter', 0.0),
          ('A', 'filter', 0.0),
        ]);
        expect(reads, writes.length);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        expect(find.byTooltip('Pause Deck A'), findsOneWidget);
        expect(find.byTooltip('Play Deck B'), findsOneWidget);
        expect(closes, 0);
        expect(tester.getSemantics(eqA).value,
            supportsEq ? '+6.0 dB' : 'Unavailable');
        await _routeCapture(tester, 'filter-both-${size.width.toInt()}');
        final completed = writes.length;
        final retiring = await tester.startGesture(at('B', 14), kind: mouse);
        await tester.tap(_rk('queue_dj_return_list'));
        await _routeFrames(tester);
        expect(find.text('Return paused'), findsOneWidget);
        await retiring.up();
        expect(writes, hasLength(completed));
        await tester.tap(find.text('Cancel'));
        await _routeFrames(tester);
        expect(closes, 0);
        expect(readback('B'), 'Dry');
      } finally {
        work?.close();
        if (!held.release.isCompleted) held.release.complete();
        p.wire.releaseRouteHold();
        if (p.f.state.signedQueueTransportInUse) {
          await tester.runAsync(() => p.f.state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 4)));
        }
        semantics.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}
