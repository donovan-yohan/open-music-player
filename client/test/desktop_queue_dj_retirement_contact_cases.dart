part of 'signed_queue_core_test.dart';

void _retirementContactCases(TestWidgetsFlutterBinding binding) {
  _straightRetirementAndContactCases(binding);
  for (final outcome in [
    'renewed custody',
    'current typed Close refusal',
    'pending Continue deferral'
  ]) {
    final drained = outcome == 'renewed custody';
    final deferred = outcome == 'pending Continue deferral';
    testWidgets('desktop /queue DJ retirement after $outcome', (tester) async {
      _retirementContactViewport(tester);
      await loadFlightFonts(tester);
      final typedClose = _Hold('primaryContinue', null);
      final renewedPark = _Hold('park', null);
      final plainClose = _CloseHold();
      final cleanup = <List<Object>>[];
      const renewedToken = 'BCCE033E-1893-4D87-A75A-80F93C1393A1';
      const renewedGeneration = 7, renewedEpoch = 2;
      late double restartFrame, polledFrame;
      String? originalToken;
      var renew = false, holdPlainClose = true;
      var typedRequests = 0, renewedPrepares = 0, renewedActivates = 0;
      Map<Object?, Object?>? drainedReply;
      final fixture = (await tester.runAsync(() =>
          _PairFixture.create(binding, 'b', activate: false,
              wrap: (wire, call) async {
            final args = Map<String, dynamic>.from(call.arguments as Map);
            if (call.method == 'primaryContinue') {
              typedRequests++;
              final exact = await wire.handle(call) as Map;
              originalToken = args['token'] as String;
              typedClose.entered.complete();
              await typedClose.release.future;
              if (deferred) {
                return {
                  'token': args['token'],
                  'drained': false,
                  'status': 'deferred'
                };
              }
              if (!drained) throw PlatformException(code: 'close_failed');
              drainedReply = exact;
              return exact; // Keep the certified B selector and drain unmodified.
            }
            if (call.method == 'park' || call.method == 'close') {
              cleanup.add([call.method, args]);
              if (call.method == 'park') {
                if (renew && !renewedPark.entered.isCompleted) {
                  renewedPark.entered.complete();
                  await renewedPark.release.future;
                }
                return {'token': args['token']};
              }
              if (holdPlainClose && !plainClose.entered.isCompleted) {
                plainClose.entered.complete();
                await plainClose.release.future;
              }
              return {'token': args['token'], 'drained': true};
            }
            if (renew) {
              // Repeat the paused A protocol on a new token/generation/epoch.
              Map<String, dynamic> paused(double frame) => {
                    ...wire._reply(wire.rows['1'] as Map),
                    'token': renewedToken,
                    'generation': renewedGeneration,
                    'outputEpoch': renewedEpoch,
                    'sourceFrame': frame,
                  };
              switch (call.method) {
                case 'prepare':
                  renewedPrepares++;
                  final path = (args['path'] as String).split('/').last;
                  expectCapturedPrepareKey(call.method, args);
                  expectSync({
                    ...args,
                    'path': path
                  }, {
                    ...wire.rows['0']['request'],
                    'generation': renewedGeneration,
                  });
                  return {
                    ...wire._reply(wire.rows['0'] as Map),
                    'token': renewedToken,
                    'generation': renewedGeneration,
                  };
                case 'activate':
                  renewedActivates++;
                  expectSync(args, {
                    'sourceFrame': restartFrame,
                    'token': renewedToken,
                  });
                  return {
                    ...paused(restartFrame),
                    'acceptedSourceFrame': restartFrame,
                  };
                case 'snapshot':
                  expectSync(args, {'token': renewedToken});
                  return paused(polledFrame)..remove('acceptedSourceFrame');
              }
            }
            return wire.handle(call);
          })))!;
      final f = fixture.f;
      final state = f.state;
      final primary = state.snapshot.cues.first;
      final target = state.snapshot.cues[1];
      final loadRefusals = <String>[];
      final statuses = f.pool.voiceStatusStream.listen((status) {
        if (status[target.cueId]?.name == 'error') {
          loadRefusals.add(target.cueId);
        }
      });
      final biometrics = _RouteBiometrics();
      final auth = AuthState(authService: biometrics);
      await auth.checkAuthStatus();
      expect(await auth.unlockWithBiometrics(), isTrue);
      biometrics.hold = true;
      final router = await _mountQueue(tester, state, auth: auth);
      try {
        await _retirementContactOpenPair(tester, fixture);
        // Follow the real paired recording through its exact terminal pair.
        for (final (slot, next) in [
          ('B', 'Pause'),
          ('A', 'Play'),
          ('A', 'Pause'),
          ('B', 'Play'),
          ('B', 'Pause'),
        ]) {
          await tester.runAsync(() => tester.tap(_rk('queue_dj_play_$slot')));
          await _routeUntil(tester,
              () => find.byTooltip('$next Deck $slot').evaluate().isNotEmpty);
        }
        final endpoint = fixture.wire.hold('mixerObserve', status: 'applied');
        await _tapUntil(tester, _rk('queue_dj_mix_B'), endpoint);
        endpoint.release.complete();
        final continueButton = _rk('queue_dj_continue');
        await _routeUntil(
            tester,
            () =>
                tester.widget<FilledButton>(continueButton).onPressed != null);
        final visit = tester
            .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
            .visit;
        await _tapUntil(tester, continueButton, typedClose);
        expect(cleanup, isEmpty);
        expect(state.signedQueueTransportInUse, isTrue);
        expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);
        if (deferred) {
          await tester.runAsync(() async => auth.lockIfBiometricRequired());
          await _routeUntil(
              tester,
              () =>
                  biometrics.unlockEntered.isCompleted &&
                  find
                      .byType(DesktopQueueDjView, skipOffstage: false)
                      .evaluate()
                      .isEmpty);
          expect(cleanup, isEmpty,
              reason: 'the typed reservation still owns settlement');
          typedClose.release.complete();
          await _routeUntil(tester, () => plainClose.entered.isCompleted);
          expect(cleanup, [
            for (final method in ['park', 'close'])
              [
                method,
                {'token': originalToken}
              ]
          ]);
          plainClose.release.complete();
          await _routeUntil(tester, () => !state.signedQueueTransportInUse);
          expect(typedRequests, 1);
          expect(f.plays, [(source: f.old.uri, at: 0)]);
          return;
        }
        final parkedFile = File('${fixture.peerFile.path}.held');
        if (drained) {
          // Only the ordinary B voice's Load will now refuse. A remains
          // readable for a fresh signed Prepare in this same mounted visit.
          await tester.runAsync(() => fixture.peerFile.rename(parkedFile.path));
        }
        typedClose.release.complete();
        await _routeUntil(tester,
            () => find.text('Queue did not resume').evaluate().isNotEmpty);
        expect(typedRequests, 1);
        expect(originalToken, fixture.wire.rows['32']['request']['token']);
        expect(cleanup, isEmpty);
        expect(state.signedQueueTransportInUse, !drained);
        expect(state.currentIndex, 0);
        expect(f.plays, [(source: f.old.uri, at: 0)]);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');

        if (drained) {
          expect(drainedReply?['drained'], isTrue);
          expect((drainedReply?['terminal'] as Map)['onAir'], 'B');
          expect(loadRefusals, isNotEmpty);
          await tester.runAsync(() => parkedFile.rename(fixture.peerFile.path));
          restartFrame = state.position.inMilliseconds * 48.0;
          // Distinguish passive readback from Activate without moving the
          // paused Queue position to a different millisecond.
          polledFrame = restartFrame + 0.5;
          renew = true;
          final start = _rk('queue_dj_activate');
          expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
          await tester.runAsync(() => tester.tap(start));
          await _routeUntil(
              tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
          await _routeUntil(
              tester,
              () =>
                  visit.waveformSource(DesktopDjSlot.a)?.sourceFrame ==
                      polledFrame ||
                  cleanup.isNotEmpty);
          expect(cleanup, isEmpty,
              reason: 'Passive polling must not park the renewed lease');
          expect(state.signedQueueTransportInUse, isTrue);
          expect(state.signedQueueDeckHostReady, isTrue);
          expect(state.isPlaying, isFalse);
          expect(state.position.inMilliseconds * 48.0, restartFrame);
          final source = visit.waveformSource(DesktopDjSlot.a)!;
          expect(source.sourceFrame, polledFrame);
          expect((
            source.key.sourceId,
            source.key.generation,
            source.key.outputEpoch,
            source.key.occurrenceId,
            source.key.queueItemId
          ), (
            19,
            renewedGeneration,
            renewedEpoch,
            primary.cueId,
            primary.queueItemId
          ));
          expect(
              tester
                  .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
                  .visit,
              same(visit));
          expect(renewedPrepares, 1);
          expect(renewedActivates, 1);
        } else {
          expect(loadRefusals, isEmpty);
          expect(state.signedQueueDeckHostReady, isFalse);
        }

        // A local lock removes the real shell and retires without a List dialog.
        await tester.runAsync(() async => auth.lockIfBiometricRequired());
        await _routeUntil(
            tester,
            () =>
                biometrics.unlockEntered.isCompleted &&
                find
                    .byType(DesktopQueueDjView, skipOffstage: false)
                    .evaluate()
                    .isEmpty);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/unlock');
        expect(state.signedQueueTransportInUse, isTrue);
        if (drained) {
          await _routeUntil(tester, () => renewedPark.entered.isCompleted);
          final renewedParkRequest = [
            'park',
            {'token': renewedToken}
          ];
          expect(cleanup, [renewedParkRequest]);
          expect(plainClose.entered.isCompleted, isFalse,
              reason: 'Close must wait for the held Park reply');
          renewedPark.release.complete();
          await _routeUntil(tester, () => plainClose.entered.isCompleted);
          final renewedCleanup = [
            renewedParkRequest,
            [
              'close',
              {'token': renewedToken}
            ]
          ];
          expect(cleanup, renewedCleanup);
          plainClose.release.complete();
          await _routeUntil(tester, () => !state.signedQueueTransportInUse);
          expect(cleanup, renewedCleanup);
        } else {
          await _routeFrames(tester);
          expect(cleanup, isEmpty,
              reason:
                  'Retiring the same refused lease must not retry its entered Close');
          expect(state.signedQueueTransportInUse, isTrue);
        }
        expect(typedRequests, 1);
        expect(f.plays, [(source: f.old.uri, at: 0)]);
        expect(state.isPlaying, isFalse);
        expect(tester.takeException(), isNull);
      } finally {
        holdPlainClose = false;
        unawaited(statuses.cancel());
        fixture.wire.releaseRouteHold();
        await _settleOwnershipRoute(
            tester, f, biometrics, [typedClose, renewedPark, plainClose]);
      }
    });
  }

  testWidgets('desktop /queue DJ crossfader cancels the whole contact group',
      (tester) async {
    _retirementContactViewport(tester);
    await loadFlightFonts(tester);
    final requests = <(String, Map<String, dynamic>)>[];
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'b', activate: false,
            wrap: (wire, call) async {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          if (call.method == 'park' || call.method == 'close') {
            return {'token': args['token'], 'drained': call.method == 'close'};
          }
          if (call.method.startsWith('mixer')) {
            requests.add((call.method, args));
          }
          final submissions =
              requests.where((row) => row.$1 == 'mixerSubmit').length;
          if (submissions > 0 && call.method == 'mixerState') {
            return wire._reply(wire.rows['23'] as Map);
          }
          if (submissions > 1 && call.method.startsWith('mixer')) {
            final sequence = 9 + submissions;
            return switch (call.method) {
              'mixerSubmit' => {
                  ...wire._reply(wire.rows['24'] as Map),
                  'sequence': sequence
                },
              'mixerObserve' => {
                  ...wire._reply(wire.rows['26'] as Map),
                  'sequence': sequence,
                  'structuralSequence': sequence
                },
              _ => throw StateError('Unexpected mixer method ${call.method}'),
            };
          }
          return wire.handle(call);
        })))!;
    final state = fixture.f.state;
    final semantics = tester.ensureSemantics();
    await _mountQueue(tester, state);
    try {
      await _retirementContactOpenPair(tester, fixture, checkDisabled: true);
      final discover = fixture.wire.rows['23']['request'] as Map;
      expect(requests.map((row) => [row.$1, row.$2]), [
        ['mixerState', discover], // Accepted A on activation.
        ['mixerState', discover], // Accepted B on its own READY.
      ]);
      requests.clear();
      final track = _rk('queue_dj_mix_track');
      final rect = tester.getRect(track);
      final right = rect.centerRight - const Offset(1, 0);
      final left = rect.centerLeft + const Offset(1, 0);
      final thumb =
          find.descendant(of: track, matching: find.byType(Positioned));
      final first = await tester.startGesture(left, pointer: 41);
      await tester.pump();
      expect(thumb, findsOneWidget, reason: 'One held contact previews');
      expect(requests, isEmpty);
      final second = await tester.startGesture(rect.center, pointer: 42);
      await tester.pump();
      expect(thumb, findsNothing);
      final third = await tester.startGesture(right, pointer: 43);
      await third.moveTo(rect.center);
      await third.moveTo(right);
      await tester.runAsync(third.up);
      await _routeFrames(tester);
      expect(requests.where((row) => row.$1 == 'mixerSubmit'), isEmpty,
          reason:
              'No third-contact submission while both canceling contacts are held');
      expect(thumb, findsNothing);

      await second.cancel();
      final fourth = await tester.startGesture(right, pointer: 44);
      await first.up();
      await fourth.moveTo(rect.center);
      await fourth.moveTo(right);
      await tester.runAsync(fourth.up);
      await _routeFrames(tester);
      expect(requests, isEmpty);
      expect(thumb, findsNothing);
      expect(tester.getRect(track), rect);

      final ack = fixture.wire.hold('mixerObserve', status: 'applied');
      final fresh = await tester.startGesture(left, pointer: 45);
      await fresh.moveTo(right);
      expect(requests, isEmpty);
      await tester.runAsync(fresh.up);
      await _routeUntil(tester, () => ack.entered.isCompleted);
      expect(_rk('queue_dj_mix_ack'), findsNothing);
      expect(thumb, findsOneWidget,
          reason: 'Released target stays a preview until the exact ACK');
      expect(tester.widget<IconButton>(_rk('queue_dj_mix_A')).onPressed,
          isNotNull);
      ack.release.complete();
      await _routeUntil(tester,
          () => find.text('Crossfader • 100% B applied').evaluate().isNotEmpty);
      expect(tester.getRect(track), rect);

      final a = _rk('queue_dj_mix_A'), b = _rk('queue_dj_mix_B');
      Focus.of(tester.element(find.descendant(of: a, matching: find.text('A'))))
          .requestFocus();
      await tester.pump();
      await tester
          .runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.enter));
      await _routeUntil(tester,
          () => find.text('Crossfader • 0% B applied').evaluate().isNotEmpty);
      final node = tester.getSemantics(b);
      expect(node.getSemanticsData().hasAction(ui.SemanticsAction.tap), isTrue);
      await tester.runAsync(() async {
        binding.performSemanticsAction(ui.SemanticsActionEvent(
            type: ui.SemanticsAction.tap,
            viewId: tester.view.viewId,
            nodeId: node.id));
      });
      await _routeUntil(tester,
          () => find.text('Crossfader • 100% B applied').evaluate().isNotEmpty);
      expect(tester.getRect(track), rect);
      final submit = fixture.wire.rows['24']['request'] as Map;
      final observe = fixture.wire.rows['26']['request'] as Map;
      expect(requests.map((row) => [row.$1, row.$2]), [
        ['mixerState', discover],
        [
          'mixerSubmit',
          {...submit, 'value': 1.0}
        ],
        ['mixerObserve', observe],
        ['mixerObserve', observe],
        ['mixerState', discover],
        [
          'mixerSubmit',
          {...submit, 'value': 0.0}
        ],
        [
          'mixerObserve',
          {...observe, 'sequence': 11}
        ],
        ['mixerState', discover],
        [
          'mixerSubmit',
          {...submit, 'value': 1.0}
        ],
        [
          'mixerObserve',
          {...observe, 'sequence': 12}
        ],
      ]);
      expect(tester.takeException(), isNull);
    } finally {
      fixture.wire.releaseRouteHold();
      semantics.dispose();
      if (state.signedQueueTransportInUse) {
        await tester.runAsync(() => state
            .returnToLegacyQueueBackend()
            .timeout(const Duration(seconds: 4)));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

void _straightRetirementAndContactCases(TestWidgetsFlutterBinding binding) {
  for (final action in ['Return paused', 'Return refusal', 'Play Deck B']) {
    testWidgets('desktop /queue straight poll failure: $action',
        (tester) async {
      _retirementContactViewport(tester);
      await loadFlightFonts(tester);
      final sim = _StraightWire();
      final poll = _Hold('snapshot', null);
      final park = _Hold('park', null);
      final close = _Hold('close', null);
      final cleanup = <(String, Object?)>[];
      final returnMethods = {
        'park',
        'close',
        'primaryContinue',
        'primaryContinueVacant'
      };
      var failNextPoll = false;
      var refuseClose = action == 'Return refusal';
      final fixture = (await tester.runAsync(() =>
          _PairFixture.create(binding, 'rate', activate: false,
              wrap: (wire, call) async {
            if (call.method == 'snapshot' && failNextPoll) {
              failNextPoll = false;
              poll.entered.complete();
              await poll.release.future;
              throw PlatformException(code: 'poll_failed');
            }
            if (returnMethods.contains(call.method)) {
              cleanup.add((call.method, (call.arguments as Map)['token']));
            }
            if (call.method == 'park' && !park.entered.isCompleted) {
              park.entered.complete();
              await park.release.future;
            }
            if (call.method == 'close' && !close.entered.isCompleted) {
              close.entered.complete();
              await close.release.future;
              if (refuseClose) throw PlatformException(code: 'close_refused');
            }
            return sim.handle(wire, call);
          })))!;
      final f = fixture.f, state = fixture.f.state;
      final original = state.snapshot.currentCueId;
      final token = fixture.wire.rows['1']['reply']['token'];
      final leave = find.widgetWithText(OutlinedButton, 'Leave DJ');
      final confirm = find.widgetWithText(FilledButton, 'Return paused');
      Future<void> tap(Finder target) =>
          tester.runAsync(() => tester.tap(target));
      Future<void> openReturn() async {
        await tap(leave);
        await _routeUntil(tester, () => confirm.evaluate().isNotEmpty);
      }

      try {
        await _mountQueue(tester, state);
        await _openStraightContactRoute(
            tester,
            () =>
                sim.initialArmRead &&
                state.signedStraightPeer?.pausedAtStart == true);
        final playB = action == 'Play Deck B';
        if (!playB) await openReturn();
        failNextPoll = true;
        await _routeUntil(tester, () => poll.entered.isCompleted);
        final click = playB ? _rk('queue_dj_play_B') : confirm;
        expect(click.hitTestable(), findsOneWidget);
        await tap(click);
        await _routeFrames(tester);
        expect(tester.widget<OutlinedButton>(leave).onPressed, isNull,
            reason:
                'The actual input has entered and is joining the held poll');
        expect(cleanup, isEmpty);
        expect(sim.calls.where((m) => m == 'deckBPlay'), isEmpty);

        poll.release.complete();
        await _routeUntil(tester, () => park.entered.isCompleted);
        expect(cleanup, [('park', token)]);
        expect(state.signedQueueTransportInUse, true);
        if (playB) {
          await _routeUntil(tester,
              () => tester.widget<OutlinedButton>(leave).onPressed != null);
          expect(find.text('DJ transport not confirmed'), findsOneWidget);
          expect(cleanup, [('park', token)],
              reason: 'Play cannot initiate a return');
          expect(sim.calls.where((m) => m == 'deckBPlay' || m == 'primaryPlay'),
              isEmpty);
          await openReturn();
          await tap(confirm);
        }
        park.release.complete();
        await _routeUntil(tester, () => close.entered.isCompleted);
        expect(cleanup, [('park', token), ('close', token)]);
        expect(state.signedQueueTransportInUse, true,
            reason: 'Entering Close does not release output');
        expect(_rk('queue_dj_dock'), findsOneWidget);
        close.release.complete();
        if (refuseClose) {
          await _routeUntil(tester,
              () => find.text('DJ output is still held').evaluate().isNotEmpty);
          expect(state.signedQueueTransportInUse, true);
          expect(cleanup, [('park', token), ('close', token)]);
          await _routeCapture(tester, 'straight-return-refused');
          refuseClose = false;
          await openReturn();
          await tap(confirm);
        }
        await _routeUntil(tester,
            () => _rk('soundq_desktop_transport').evaluate().isNotEmpty);
        expect(state.signedQueueTransportInUse, false);
        expect(state.isPlaying, false);
        expect(state.snapshot.currentCueId, original);
        expect(f.plays, [(source: f.old.uri, at: 0)]);
        expect(
            sim.calls.where((m) =>
                m == 'deckBPlay' || m == 'primaryPlay' || m == 'mixerSubmit'),
            isEmpty);
        expect(cleanup, [
          ('park', token),
          ('close', token),
          if (action == 'Return refusal') ('close', token),
        ]);
        expect(tester.takeException(), isNull);
      } finally {
        for (final hold in [poll, park, close]) {
          if (!hold.release.isCompleted) hold.release.complete();
        }
        if (state.signedQueueTransportInUse) {
          await tester.runAsync(() => state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 4)));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets(
      'desktop /queue straight replacement hides the held crossfader draft',
      (tester) async {
    _retirementContactViewport(tester);
    await loadFlightFonts(tester);
    final sim = _StraightWire();
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'rate', activate: false,
            wrap: (wire, call) async {
          if (call.method != 'mixerSubmit') return sim.handle(wire, call);
          // This positive control deliberately mixes A3 + its still-live B2,
          // rather than rotating to B4 as the longer straight fixture does.
          final args = Map<Object?, Object?>.of(call.arguments as Map);
          expectSync(args, containsPair('operation', 'crossfader'));
          expectSync(args, containsPair('value', 1.0));
          expectSync(args['slotA'], {'sourceId': 27, 'generation': 7});
          expectSync(args['slotB'], {'sourceId': 27, 'generation': 6});
          sim.calls.add(call.method);
          sim.mixSequence = ++sim.frontier;
          return {
            'token': args['token'],
            'status': 'submitted',
            'outputEpoch': 1,
            'sequence': sim.mixSequence,
          };
        })))!;
    final state = fixture.f.state;
    final [_, second, third] = state.snapshot.cues;
    final track = _rk('queue_dj_mix_track');
    final thumb = find.descendant(of: track, matching: find.byType(Positioned));
    bool getMixEnabled() =>
        tester.widget<IconButton>(_rk('queue_dj_mix_B')).onPressed != null;
    TestGesture? held;
    try {
      await _mountQueue(tester, state);
      await _openStraightContactRoute(
          tester,
          () =>
              sim.initialArmRead &&
              _rk('queue_dj_assignment_B_${second.queueItemId}')
                  .evaluate()
                  .isNotEmpty &&
              getMixEnabled());
      final oldB = state.signedStraightPeer;
      final trackElement = tester.element(track);
      final rect = tester.getRect(track);
      held = await tester.startGesture(rect.centerLeft + const Offset(1, 0));
      await tester.pump();
      expect(thumb, findsOneWidget);
      final firstX = tester.getTopLeft(thumb).dx;
      await held.moveTo(rect.center);
      await _routeFrames(tester);
      expect(tester.getTopLeft(thumb).dx, greaterThan(firstX),
          reason: 'The same live pair keeps the preview responsive');
      expect(sim.calls.where((m) => m == 'mixerSubmit'), isEmpty);
      await _routeCapture(tester, 'straight-crossfader-held-preview');

      sim.endA = true;
      await _routeUntil(
          tester,
          () =>
              sim.occupiedArmRead &&
              _rk('queue_dj_assignment_A_${third.queueItemId}')
                  .evaluate()
                  .isNotEmpty &&
              getMixEnabled());
      expect(state.signedStraightPeer, same(oldB));
      expect(tester.element(track), same(trackElement));
      await _routeCapture(tester, 'straight-crossfader-A3-held-contact');
      expect(thumb, findsNothing,
          reason:
              'A3+B2 is live, but the still-down pointer owns original A+B2');
      await held.moveTo(tester.getRect(track).centerRight - const Offset(1, 0));
      await tester.pump();
      expect(thumb, findsNothing,
          reason: 'Old movement cannot revive the draft');

      await tester.runAsync(held.up);
      held = null;
      await _routeFrames(tester);
      expect(sim.calls.where((m) => m == 'mixerSubmit'), isEmpty);
      expect(_rk('queue_dj_mix_ack'), findsNothing);

      final right = tester.getRect(track).centerRight - const Offset(1, 0);
      held = await tester.startGesture(right);
      await tester.pump();
      expect(thumb, findsOneWidget);
      expect(sim.calls.where((m) => m == 'mixerSubmit'), isEmpty);
      await tester.runAsync(held.up);
      held = null;
      await _routeUntil(tester,
          () => find.text('Crossfader • 100% B applied').evaluate().isNotEmpty);
      expect(sim.calls.where((m) => m == 'mixerSubmit'), hasLength(1));
      expect(tester.takeException(), isNull);
    } finally {
      await held?.cancel();
      await tester.runAsync(state.returnToLegacyQueueBackend);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

Future<void> _openStraightContactRoute(
    WidgetTester tester, bool Function() ready) async {
  await _routeFrames(tester);
  await tester.tap(_rk('queue_dj_view_switch'));
  await _routeFrames(tester);
  await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
  await _routeUntil(
      tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty && ready());
}

void _retirementContactViewport(WidgetTester tester) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 740);
  addTearDown(tester.view.reset);
}

Future<void> _retirementContactOpenPair(
    WidgetTester tester, _PairFixture fixture,
    {bool checkDisabled = false}) async {
  await _routeFrames(tester);
  await tester.tap(_rk('queue_dj_view_switch'));
  await _routeFrames(tester);
  await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
  await _routeUntil(tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
  if (checkDisabled) {
    expect(tester.widget<IconButton>(_rk('queue_dj_mix_A')).onPressed, isNull);
    await tester.tap(_rk('queue_dj_mix_track'));
    expect(fixture.wire.count('mixerSubmit'), 0);
  }
  final target = fixture.f.state.snapshot.cues[1];
  await tester
      .runAsync(() => tester.tap(_rk('queue_dj_load_B_${target.queueItemId}')));
  await _routeUntil(
      tester,
      () => _rk('queue_dj_assignment_B_${target.queueItemId}')
          .evaluate()
          .isNotEmpty);
}
