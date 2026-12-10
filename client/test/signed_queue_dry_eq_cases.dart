part of 'signed_queue_core_test.dart';

void _dryEqCases(TestWidgetsFlutterBinding binding) {
  const compact = Size(1280, 740), wide = Size(1440, 900);
  for (final (size, mode) in [
    (compact, 'v1'),
    (wide, 'v1'),
    (compact, 'legacy'),
    (compact, 'future activation version'),
    (compact, 'no discovery version'),
    (compact, 'stale discovery epoch'),
    (compact, 'wrong discovery generation'),
    (compact, 'old ACK'),
    (compact, 'A only'),
    (compact, 'coalesced rotary ACK'),
    (compact, 'retired before submit'),
  ]) {
    testWidgets('desktop /queue dry EQ ${size.width.toInt()} $mode',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      var occupied = false;
      var mixerSequence = 30;
      var discoveryCount = 0;
      var observations = 0;
      var closes = 0;
      final writes = <Map<String, dynamic>>[];
      final held = _Hold('mixerObserve', 'applied');
      final nextReceipt = _Hold('mixerObserve', 'applied');
      final preSubmit = _Hold('mixerState', 'ready');
      var holdState = false;
      final coalesced = mode == 'coalesced rotary ACK';
      final retiring = mode == 'retired before submit';
      Completer<void>? accessibleReset;
      _ConsoleWork? work;
      final p = (await tester.runAsync(() => _PairFixture.create(binding, 'b',
              activate: false, wrap: (wire, call) async {
            final args = Map<String, dynamic>.from(call.arguments as Map);
            final recordedState = wire.rows['23']['reply'] as Map;
            final epoch = recordedState['outputEpoch'] as int;
            final token = recordedState['token'] as String;
            final aKey = recordedState['slotA'] as Map;
            if (call.method == 'activate') {
              final reply = await wire.handle(call) as Map;
              return {
                ...reply,
                if (mode != 'legacy')
                  'mixerEqVersion': mode == 'future activation version' ? 2 : 1,
              };
            }
            switch (call.method) {
              case 'mixerState':
                expectSync(args, {'token': token});
                discoveryCount++;
                if (holdState && !preSubmit.entered.isCompleted) {
                  preSubmit.entered.complete();
                  await preSubmit.release.future;
                }
                return {
                  ...recordedState,
                  'outputEpoch':
                      mode == 'stale discovery epoch' ? epoch + 1 : epoch,
                  if (!occupied) 'slotB': {'sourceId': 0, 'generation': 0},
                  if (mode == 'wrong discovery generation')
                    'slotA': {
                      ...aKey,
                      'generation': (aKey['generation'] as int) + 1
                    },
                  if (mode != 'legacy' && mode != 'no discovery version')
                    'mixerEqVersion': 1,
                };
              case 'mixerSubmit':
                writes.add(args);
                final side = args['slot'];
                expectSync(args, {
                  'token': token,
                  'outputEpoch': epoch,
                  'slot': side,
                  'slot$side': recordedState['slot$side'],
                  'operation': args['operation'],
                  'value': args['value'],
                });
                return {
                  'token': token,
                  'status': 'submitted',
                  'outputEpoch': epoch,
                  'sequence': ++mixerSequence
                };
              case 'mixerObserve':
                expectSync(args, {
                  'token': token,
                  'outputEpoch': epoch,
                  'sequence': mixerSequence
                });
                if (++observations == 1) {
                  held.entered.complete();
                  await held.release.future;
                } else if (observations == 2 && coalesced) {
                  nextReceipt.entered.complete();
                  await nextReceipt.release.future;
                }
                accessibleReset?.complete();
                return {
                  'token': token,
                  'status': 'applied',
                  'outputEpoch': epoch,
                  'sequence':
                      mode == 'old ACK' ? mixerSequence - 1 : mixerSequence,
                  'structuralSequence': mixerSequence
                };
              case 'close':
                closes++;
                return {'token': token, 'drained': true};
              case 'park':
                return {'token': token};
              default:
                return wire.handle(call);
            }
          })))!;
      final router = await _mountQueue(tester, p.f.state);
      final semantics = tester.ensureSemantics();
      Finder dial(String side, String band) => _rk('queue_dj_eq_${side}_$band');
      String value(String side, String band) =>
          tester.getSemantics(dial(side, band)).value;
      final all = [
        for (final side in ['A', 'B'])
          for (final band in ['High', 'Mid', 'Low']) dial(side, band)
      ];
      List<Rect> geometry() => [
            ...all.map(tester.getRect),
            tester.getRect(_rk('queue_dj_mixer')),
            tester.getRect(_rk('queue_dj_mix_track')),
          ];
      Future<void> mouse(String side, String band, [double dx = 0]) async {
        await tester.runAsync(() => tester.tapAt(
            tester.getCenter(dial(side, band)) + Offset(dx, 0),
            kind: ui.PointerDeviceKind.mouse));
      }

      try {
        if (retiring) {
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        }
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        for (final side in ['A', 'B']) {
          for (final band in ['High', 'Mid', 'Low']) {
            expect(dial(side, band), findsOneWidget);
            expect(value(side, band), 'Unavailable');
          }
        }
        final dx = geometry();
        for (var i = 0; i < all.length; i++) {
          expect(dx[i].width, greaterThanOrEqualTo(36));
          expect(dx[i].height, 32);
          expect(dx.last.overlaps(dx[i]), isFalse);
          for (var j = 0; j < i; j++) {
            expect(dx[i].overlaps(dx[j]), isFalse);
          }
        }
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(
            tester,
            () =>
                _rk('queue_dj_continue').evaluate().isNotEmpty &&
                tester
                        .widget<FilledButton>(_rk('queue_dj_continue'))
                        .onPressed !=
                    null);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        expect(geometry(), dx);
        await mouse('B', 'Low', -14);
        expect(writes, isEmpty);
        expect(value('B', 'Low'), 'Unavailable');
        if (mode != 'v1' &&
            mode != 'old ACK' &&
            mode != 'A only' &&
            !coalesced &&
            !retiring) {
          // Legacy still discovers the separate v1 Filter; that read cannot
          // enable EQ without both parts of the version handshake.
          expect(discoveryCount, 1);
          expect(value('A', 'High'), 'Unavailable');
          await mouse('A', 'High', 14);
          expect(writes, isEmpty);
          expect(p.f.state.isPlaying, isTrue);
          return;
        }
        expect(value('A', 'High'), '0 dB');
        DesktopQueueDjDial face(Finder dial) => tester.widget(find.descendant(
            of: dial, matching: find.byType(DesktopQueueDjDial)));
        if (mode == 'v1') {
          await _routeCapture(tester, 'dry-eq-empty-${size.width.toInt()}');
          final target = p.f.state.snapshot.cues[1];
          final stale = await tester.startGesture(
              tester.getCenter(dial('A', 'Low')) + const Offset(14, 0),
              kind: ui.PointerDeviceKind.mouse);
          final low = dial('A', 'Low');
          final original = tester.element(low);
          await tester.pump();
          expect(face(low).preview, isTrue);
          occupied = true;
          final load = _rk('queue_dj_load_B_${target.queueItemId}');
          final holdingLoad = p.wire.hold('deckBObserve', status: 'cursor');
          await _tapUntil(tester, load, holdingLoad);
          expect(value('B', 'Mid'), 'Unavailable');
          holdingLoad.release.complete();
          await _routeUntil(tester, () => value('B', 'Mid') == '0 dB');
          expect(geometry(), dx);
          expect(tester.element(low), same(original));
          expect(face(low).preview, isFalse);
          expect(face(low).position, .5);
          await stale.moveBy(const Offset(-28, 0));
          await tester.pump();
          expect(face(low).preview, isFalse);
          await stale.up();
          await _routeFrames(tester);
          expect(writes, isEmpty,
              reason: 'the load retired the captured contact');
        }
        work = mode == 'v1' ? _ConsoleWork(tester) : null;
        final high = dial('A', 'High');
        if (retiring) {
          final continueButton = _rk('queue_dj_continue');
          holdState = true;
          await mouse('A', 'High', 14);
          await _routeUntil(tester, () => preSubmit.entered.isCompleted);
          expect(face(high).position, 1);
          expect(writes, isEmpty);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          preSubmit.release.complete();
          await _routeUntil(
              tester,
              () =>
                  tester.widget<FilledButton>(continueButton).onPressed !=
                  null);
          expect(writes, isEmpty,
              reason: 'an entered state read grants no stale write');
          expect(face(high).position, .5);
          expect(observations, 0);
          await mouse('A', 'High', -14);
          await _routeUntil(tester, () => held.entered.isCompleted);
          held.release.complete();
          await _routeUntil(tester, () => value('A', 'High') == '-6.0 dB');
          expect(writes.map((w) => (w['slot'], w['operation'], w['value'])),
              [('A', 'eqHigh', -6.0)]);
          return;
        }
        final at = tester.getCenter(high);
        final contact =
            await tester.startGesture(at, kind: ui.PointerDeviceKind.mouse);
        await tester.pump();
        work?.reset(); // Focus is a separate input and can repaint its old owner.
        await contact.moveTo(at + const Offset(14, 0));
        await tester.pump();
        expect(face(high).position, 1);
        expect(face(high).preview, isTrue);
        work?.expectOnly('A high drag', 'queue_dj_eq_A_High');
        await tester.runAsync(contact.up);
        await _routeUntil(tester, () => held.entered.isCompleted);
        expect(value('A', 'High'), '0 dB');
        expect(tester.widget<FilledButton>(_rk('queue_dj_continue')).onPressed,
            isNull);
        expect(writes.map((w) => (w['slot'], w['operation'], w['value'])),
            [('A', 'eqHigh', 6.0)]);
        if (work != null) {
          work.expectOnly('A high released, ACK held', 'queue_dj_eq_A_High');
          expect(face(high).position, 1,
              reason: 'no thumb snap-back before ACK');
          expect(face(high).preview, isTrue);
        }
        if (coalesced) {
          // A newer release replaces only the unadmitted value for this dial.
          // A different dial on the same strip retains its own pending edit.
          await mouse('A', 'High', -14);
          await mouse('A', 'Mid', -14);
          // An overwrite keeps High's first waiting position ahead of Mid.
          await mouse('A', 'High');
          await _routeFrames(tester);
          expect(writes, hasLength(1));
          expect(face(high).position, .5);
          expect(face(high).preview, isTrue);
          held.release.complete();
          await _routeUntil(tester, () => nextReceipt.entered.isCompleted);
          expect(writes.map((w) => (w['slot'], w['operation'], w['value'])), [
            ('A', 'eqHigh', 6.0),
            ('A', 'eqHigh', 0.0),
          ]);
          expect(value('A', 'High'), '+6.0 dB');
          expect(face(high).position, .5,
              reason: 'older ACK must not erase the newer preview');
          expect(face(high).preview, isTrue);
          expect(value('A', 'Mid'), '0 dB');
          nextReceipt.release.complete();
          await _routeUntil(
              tester,
              () =>
                  value('A', 'High') == '0 dB' &&
                  value('A', 'Mid') == '-6.0 dB');
          expect(writes.map((w) => (w['slot'], w['operation'], w['value'])), [
            ('A', 'eqHigh', 6.0),
            ('A', 'eqHigh', 0.0),
            ('A', 'eqMid', -6.0),
          ]);
          expect(observations, 3);
          return;
        }
        held.release.complete();
        if (mode == 'old ACK') {
          await _routeUntil(tester, () => value('A', 'High') == 'Unavailable');
          expect(
              tester.widget<FilledButton>(_rk('queue_dj_continue')).onPressed,
              isNull);
          expect(closes, 0);
          return;
        }
        await _routeUntil(tester, () => value('A', 'High') == '+6.0 dB');
        work?.expectOnly('A high exact ACK', 'queue_dj_eq_A_High');
        expect(face(high).position, 1);
        expect(face(high).preview, isFalse);
        if (mode == 'A only') {
          expect(p.wire.count('deckBStage'), 0);
          return;
        }
        final bMid = tester.getCenter(dial('B', 'Mid'));
        final canceled =
            await tester.startGesture(bMid, kind: ui.PointerDeviceKind.mouse);
        await canceled.moveBy(const Offset(-16, 0));
        await canceled.cancel();
        await _routeFrames(tester);
        expect(writes, hasLength(1));
        await mouse('B', 'Mid', -14);
        await _routeUntil(tester, () => value('B', 'Mid') == '-6.0 dB');
        await tester
            .runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.arrowRight));
        await _routeUntil(tester, () => value('B', 'Mid') == '-5.0 dB');
        await _routeCapture(tester, 'dry-eq-both-${size.width.toInt()}');
        await tester
            .runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.enter));
        await _routeUntil(tester, () => value('B', 'Mid') == '0 dB');
        await mouse('B', 'Low', -14);
        await _routeUntil(tester, () => value('B', 'Low') == '-6.0 dB');
        await mouse('B', 'Low');
        await _routeUntil(tester, () => value('B', 'Low') == '0 dB');
        await mouse('A', 'Mid', -14);
        await _routeUntil(tester, () => value('A', 'Mid') == '-6.0 dB');
        await mouse('A', 'Low', 14);
        await _routeUntil(tester, () => value('A', 'Low') == '+6.0 dB');
        await mouse('B', 'High', 14);
        await _routeUntil(tester, () => value('B', 'High') == '+6.0 dB');
        final node = tester.getSemantics(dial('A', 'High'));
        expect(
            node.getSemanticsData().hasAction(ui.SemanticsAction.tap), isTrue);
        await tester.runAsync(() async {
          final observed = accessibleReset = Completer<void>.sync();
          node.owner!.performAction(node.id, ui.SemanticsAction.tap);
          await observed.future.timeout(const Duration(seconds: 4));
        });
        accessibleReset = null;
        await _routeUntil(tester, () => value('A', 'High') == '0 dB');
        expect(writes.map((w) => (w['slot'], w['operation'], w['value'])), [
          ('A', 'eqHigh', 6.0),
          ('B', 'eqMid', -6.0),
          ('B', 'eqMid', -5.0),
          ('B', 'eqMid', 0.0),
          ('B', 'eqLow', -6.0),
          ('B', 'eqLow', 0.0),
          ('A', 'eqMid', -6.0),
          ('A', 'eqLow', 6.0),
          ('B', 'eqHigh', 6.0),
          ('A', 'eqHigh', 0.0),
        ]);
        expect(observations, writes.length);
        expect(closes, 0);
      } finally {
        work?.close();
        for (final gate in [held, nextReceipt, preSubmit]) {
          if (!gate.release.isCompleted) gate.release.complete();
        }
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
