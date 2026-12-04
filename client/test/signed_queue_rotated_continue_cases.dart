part of 'signed_queue_core_test.dart';

void _rotatedContinueCases(TestWidgetsFlutterBinding binding) {
  testWidgets('rotated Queue Continue needs the current playing endpoint',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final sim = _StraightWire()..allowBJoin = true;
    final playlist = PlaylistFixtureHttp(
        empty: false,
        name: 'Straight ferry',
        tracks: const {
          19: (title: 'Harbor', durationMs: _straightHarborWavMs),
          27: (title: 'Echo', durationMs: _straightEchoWavMs),
        });
    playlist.ids
      ..clear()
      ..addAll([19, 27, 27, 27]);
    final previous = HttpOverrides.current;
    HttpOverrides.global = playlist;
    addTearDown(() => HttpOverrides.global = previous);
    FlutterSecureStorage.setMockInitialValues({});
    final endpointAck = _Hold('mixerObserve', 'applied');
    final mixValues = <double>[];
    final f = (await tester.runAsync(() async {
      final f = await _Fixture.create(binding, startPlaying: false);
      f.paths.overrides[27] = f.replacement.path;
      await f.store.upsertEntry(f.entry(f.replacement, trackId: 27));
      final wire = _PairWire('rate', f.wire);
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
          (call) async {
        final args = Map<Object?, Object?>.of(call.arguments as Map);
        if (call.method == 'primaryContinue' && !sim.bOnly) {
          // An invalid click would still drain: record it without inventing a
          // terminal selector for an unset (or wrong) endpoint.
          sim.calls.add(call.method);
          return {'token': args['token'], 'drained': true};
        }
        if (call.method == 'mixerSubmit') {
          final value = args['value'] as double;
          mixValues.add(value);
          if (value == 0) {
            sim.calls.add(call.method);
            expectSync(args, containsPair('operation', 'crossfader'));
            expectSync(args['slotA'], {'sourceId': 27, 'generation': 7});
            expectSync(args['slotB'], {'sourceId': 27, 'generation': 8});
            return {
              'token': args['token'],
              'status': 'submitted',
              'outputEpoch': 1,
              'sequence': ++sim.frontier,
            };
          }
        }
        if (call.method == 'mixerObserve') {
          if (mixValues.last == 0) {
            sim.calls.add(call.method);
            expectSync(args, containsPair('sequence', sim.frontier));
            return {
              ...args,
              'status': 'applied',
              'structuralSequence': sim.frontier
            };
          }
          endpointAck.entered.complete();
          await endpointAck.release.future;
        }
        return sim.handle(wire, call);
      });
      return f;
    }))!;
    final state = f.state;
    final auth = AuthState(authService: _RouteBiometrics());
    await auth.checkAuthStatus();
    expect(await auth.unlockWithBiometrics(), true);
    final button = _rk('queue_dj_continue');
    VoidCallback? continueAction() =>
        tester.widget<FilledButton>(button).onPressed;
    const returnMethods = {
      'primaryContinue',
      'primaryContinueVacant',
      'close',
      'park'
    };
    bool canLeave() =>
        tester
            .widget<OutlinedButton>(
                find.widgetWithText(OutlinedButton, 'Leave DJ'))
            .onPressed !=
        null;
    Future<void> expectBlocked(String reason) async {
      await tester.runAsync(() => tester.tap(button));
      await _routeFrames(tester);
      if (!endpointAck.entered.isCompleted) {
        await _routeUntil(
            tester, () => sim.calls.any(returnMethods.contains) || canLeave());
      }
      expect(sim.calls.where(returnMethods.contains), isEmpty, reason: reason);
      expect(state.signedQueueTransportInUse, true, reason: reason);
      expect(f.plays, [(source: f.old.uri, at: 0)], reason: reason);
      expect(continueAction(), isNull, reason: reason);
    }

    try {
      final router = await _mountQueue(tester, state,
          auth: auth, location: '/playlists/7');
      await _routeUntil(
          tester, () => find.text('Straight ferry').evaluate().isNotEmpty);
      await tester.runAsync(
          () => tester.tap(find.widgetWithText(FilledButton, 'Play')));
      await _routeUntil(
          tester, () => state.isPlaying && state.snapshot.cues.length == 4);
      expect(state.playbackContext?.kind, PlaybackContextKind.playlist);
      expect(
        state.snapshot.cues.map((cue) => cue.sourceDuration.inMilliseconds),
        [_straightHarborWavMs, ...List.filled(3, _straightEchoWavMs)],
      );
      await tester.runAsync(f.seedRecordedGeneration);
      await tester.runAsync(() => tester.tap(find.byTooltip('Open queue')));
      await _routeUntil(
          tester,
          () =>
              router.routerDelegate.currentConfiguration.uri.path == '/queue');
      final cues = state.snapshot.cues;
      expect(cues.skip(1).map((cue) => cue.trackId).toSet(), {'27'});
      expect(cues.skip(1).map((cue) => cue.queueItemId).toSet(), hasLength(3));
      await _routeFrames(tester);
      await tester.tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
      await _routeUntil(tester, () => sim.initialArmRead);
      sim.endA = true;
      await _routeUntil(tester, () => sim.occupiedArmRead);
      sim.endB = true;
      await _routeUntil(tester, () => sim.reuseArmRead);
      sim.endReplacement = true;
      await _routeUntil(
          tester,
          () =>
              state.snapshot.currentCueId == cues[3].cueId &&
              _rk('queue_dj_assignment_A_${cues[2].queueItemId}')
                  .evaluate()
                  .isNotEmpty &&
              _rk('queue_dj_assignment_B_${cues[3].queueItemId}')
                  .evaluate()
                  .isNotEmpty &&
              find.byTooltip('Pause Deck B').evaluate().isNotEmpty);
      expect(state.signedStraightPrimary?.playing, false);
      expect(state.signedStraightPeer?.playing, true);
      expect(sim.calls.where((m) => m == 'deckBPlay'), hasLength(2));
      expect(sim.calls.where((m) => m == 'mixerSubmit'), isEmpty);
      await expectBlocked('A3 ended; B4 plays without an exclusive pair mix');
      expect(canLeave(), true);

      await tester.runAsync(() => tester.tap(_rk('queue_dj_mix_A')));
      await _routeUntil(tester,
          () => find.text('Crossfader • 0% B applied').evaluate().isNotEmpty);
      await expectBlocked(
          'The exact A endpoint cannot return the sole playing B');

      await tester.runAsync(() => tester.tap(_rk('queue_dj_mix_B')));
      await _routeUntil(tester, () => endpointAck.entered.isCompleted);
      await expectBlocked('An admitted B endpoint is not an acknowledged one');
      endpointAck.release.complete();
      await _routeUntil(tester, () => continueAction() != null);
      expect(mixValues, [0.0, 1.0]);
      await tester.runAsync(() => tester.tap(button));
      await _routeUntil(tester, () => sim.continueEntered.isCompleted);
      expect(f.plays, [(source: f.old.uri, at: 0)]);
      sim.continueRelease.complete();
      await _routeUntil(tester,
          () => !state.signedQueueTransportInUse && f.plays.length == 2);
      expect(sim.calls.where(returnMethods.contains), ['primaryContinue']);
      expect(state.snapshot.currentCueId, cues[3].cueId);
      expect(f.plays.last, (source: f.replacement.uri, at: 12));
    } finally {
      if (!endpointAck.release.isCompleted) endpointAck.release.complete();
      if (!sim.continueRelease.isCompleted) sim.continueRelease.complete();
      await tester.runAsync(state.returnToLegacyQueueBackend);
      await tester.pumpWidget(const SizedBox.shrink());
      await _routeFrames(tester);
      debugDefaultTargetPlatformOverride = null;
    }
  }, skip: !_enabled);
}
