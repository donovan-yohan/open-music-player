part of 'signed_queue_core_test.dart';

void _retirementContactCases(TestWidgetsFlutterBinding binding) {
  for (final drained in [true, false]) {
    testWidgets(
        'desktop /queue DJ retirement after ${drained ? 'renewed custody' : 'current typed Close refusal'}',
        (tester) async {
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
      expect(
          tester.widget<IconButton>(_rk('queue_dj_mix_A')).onPressed, isNull);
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
