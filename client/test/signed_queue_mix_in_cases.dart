part of 'signed_queue_core_test.dart';

void _mixInCases(TestWidgetsFlutterBinding binding) {
  for (final side in ['A', 'B']) {
    for (final mode in [
      'ramp',
      'pending start',
      'interrupt ramp',
      'retired preflight',
      'manual preflight',
      'manual blend',
      'consumed refusal',
      'held application',
      'lost Start reply',
      'foreign Play'
    ]) {
      testWidgets('Mix in $side: $mode', (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1440, 900);
        addTearDown(tester.view.reset);
        await loadFlightFonts(tester);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        final sim = _StraightWire(), left = side == 'A';
        final held = Completer<void>(), release = Completer<void>();
        final writes = <(String, double)>[];
        int starts = 0, play = 0, previous = 0;
        Map<Object?, Object?>? lostPlayKey;
        final elapsed = Stopwatch();
        final times = <int>[];
        final p = (await tester.runAsync(() =>
            _PairFixture.create(binding, 'rate', activate: false,
                wrap: (wire, call) async {
              final args = Map<Object?, Object?>.of(call.arguments as Map);
              final m = call.method;
              if (m == 'flx4RouteAuthority') return null;
              if (m == 'activate' || m == 'mixerState') {
                if ((mode == 'retired preflight' ||
                        mode == 'manual preflight') &&
                    m == 'mixerState' &&
                    starts == 1 &&
                    !held.isCompleted) {
                  held.complete();
                  await release.future;
                }
                return {
                  ...await sim.handle(wire, call) as Map,
                  'mixInVersion': 1
                };
              }
              if (m == 'mixerStartIncoming' ||
                  m == 'mixerEntrance' ||
                  m == 'mixerSubmit') {
                expectSync(args['slotA'],
                    {'sourceId': left ? 27 : 19, 'generation': left ? 7 : 5});
                expectSync(args['slotB'], {'sourceId': 27, 'generation': 6});
                expectSync(args['outputEpoch'], 1);
                if (m == 'mixerStartIncoming') {
                  expectSync(args['slot'], side);
                  expectSync(
                      args['traversalRevision'],
                      left
                          ? sim._assignmentA
                          : wire._peerCursor!['traversalRevision']);
                  starts++;
                  play = ++sim.frontier;
                  if (left && mode != 'consumed refusal') sim._playA = play;
                  if (mode == 'lost Start reply') {
                    lostPlayKey = {
                      'token': args['token'],
                      if (left) 'outputEpoch': args['outputEpoch'],
                      ...args['slot$side'] as Map,
                    };
                    throw PlatformException(code: 'reply_lost');
                  }
                  if (mode == 'pending start') {
                    held.complete();
                    await release.future;
                  }
                  elapsed.start();
                  return {
                    'token': args['token'],
                    'status': 'submitted',
                    'sequence': play,
                    'outputEpoch': 1
                  };
                }
                if (m == 'mixerEntrance') {
                  expectSync(args['previousCrossfader'], previous);
                  times.add(elapsed.elapsedMilliseconds);
                }
                writes.add((m, args['value'] as double));
                expectSync(args['operation'], 'crossfader');
                previous = ++sim.frontier;
                return {
                  'token': args['token'],
                  'status': 'submitted',
                  'sequence': previous,
                  'outputEpoch': 1
                };
              }
              if (m == 'mixerObserve') {
                expectSync(args['sequence'], previous);
                if (mode == 'interrupt ramp' &&
                    times.isNotEmpty &&
                    !held.isCompleted) {
                  held.complete();
                  await release.future;
                }
                return {
                  ...args,
                  'status': 'applied',
                  'structuralSequence': previous
                };
              }
              if (mode == 'held application' &&
                  play != 0 &&
                  m == (left ? 'primarySnapshot' : 'deckBObserve') &&
                  !release.isCompleted) {
                if (!held.isCompleted) held.complete();
                await release.future;
              }
              if (!left && play != 0 && m == 'deckBObserve') {
                return {
                  ...wire._peerCursor!,
                  'playing': mode != 'consumed refusal',
                  'structuralSequence': sim.frontier,
                  'renderedFrames': 200010 + sim.frontier,
                  'sourceFrame': mode == 'consumed refusal' ? 0.0 : 12.0,
                  if (mode != 'consumed refusal')
                    'appliedPlaySequence':
                        mode == 'foreign Play' ? play - 1 : play
                };
              }
              final value = await sim.handle(wire, call);
              if (left &&
                  play != 0 &&
                  mode == 'foreign Play' &&
                  m == 'primarySnapshot') {
                return {...value as Map, 'appliedPlaySequence': play - 1};
              }
              return value;
            })))!;
        final state = p.f.state;
        await _mountQueue(tester, state);
        Future<void> tap(String key) async {
          await tester.runAsync(() => tester.tap(_rk(key)));
        }

        try {
          await _routeFrames(tester);
          await tap('queue_dj_view_switch');
          await _routeFrames(tester);
          await tap('queue_dj_activate');
          await _routeUntil(
              tester,
              () =>
                  sim.initialArmRead &&
                  state.signedStraightPeer?.pausedAtStart == true);
          if (left) {
            sim.endA = true;
            await _routeUntil(
                tester,
                () =>
                    sim.occupiedArmRead &&
                    state.signedStraightPrimary?.pausedAtStart == true);
          }
          final cue = state.snapshot.currentCueId;
          final out = left ? 'B' : 'A';
          if (mode == 'manual blend') {
            await tap('queue_dj_mix_track');
          } else {
            await tap('queue_dj_mix_$out');
          }
          await _routeUntil(tester, () => writes.isNotEmpty);
          expect(
              writes.single.$2,
              mode == 'manual blend'
                  ? .5
                  : left
                      ? 1.0
                      : 0.0);
          final action = _rk('queue_dj_mix_in_$side');
          await _routeUntil(tester,
              () => tester.widget<OutlinedButton>(action).onPressed != null);
          final retained = tester.widget<OutlinedButton>(action).onPressed!;
          await tap('queue_dj_mix_in_$side');
          if (mode == 'held application') {
            await _routeUntil(tester, () => held.isCompleted);
            expect(writes, [('mixerSubmit', left ? 1.0 : 0.0)],
                reason: 'Neither fader verb may precede the Play receipt');
            expect(starts, 1);
            release.complete();
            await _routeUntil(tester, () => writes.last.$2 == .5);
            expect(times, isNotEmpty);
          } else if (mode == 'retired preflight') {
            await _routeUntil(tester, () => held.isCompleted);
            binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
            await tester.pump();
            binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
            await tester.pump();
            release.complete();
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 1000)));
            expect(times, isEmpty);
            expect(writes, hasLength(1));
          } else if (mode == 'pending start' ||
              mode == 'interrupt ramp' ||
              mode == 'manual preflight') {
            await _routeUntil(tester, () => held.isCompleted);
            await tap('queue_dj_mix_$side');
            release.complete();
            await _routeUntil(
                tester, () => writes.last == ('mixerSubmit', left ? 0.0 : 1.0));
            final count = writes.length;
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 1000)));
            expect(writes, hasLength(count));
            expect(times.length, mode == 'interrupt ramp' ? 1 : 0);
          } else if (mode == 'consumed refusal') {
            await _routeUntil(
                tester,
                () =>
                    find.text('Mix in not applied').evaluate().isNotEmpty ||
                    find
                        .text('Deck $side transport not confirmed')
                        .evaluate()
                        .isNotEmpty);
            expect(find.text('Mix in not applied'), findsOneWidget);
            expect(times, isEmpty);
            final manual = _rk('queue_dj_play_$side');
            expect(tester.widget<IconButton>(manual).onPressed, isNotNull);
            final verb = left ? 'primaryPlay' : 'deckBPlay';
            final count = sim.calls.where((m) => m == verb).length;
            await tap('queue_dj_play_$side');
            await _routeUntil(tester,
                () => sim.calls.where((m) => m == verb).length == count + 1);
          } else if (mode == 'ramp') {
            await _routeUntil(tester, () => writes.last.$2 == .5);
            expect(times.length, greaterThan(5));
            expect(times.last, greaterThanOrEqualTo(895));
            final ticks = writes.skip(1).toList();
            for (var i = 0; i < ticks.length; ++i) {
              expect(ticks[i].$1, 'mixerEntrance');
              final f = (times[i] / 900).clamp(0, 1);
              expect(ticks[i].$2, closeTo(left ? 1 - .5 * f : .5 * f, .06));
            }
          } else {
            await _routeUntil(
                tester,
                () =>
                    starts == 1 &&
                    tester.widget<OutlinedButton>(action).onPressed == null);
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 100)));
            if (mode == 'lost Start reply') {
              // A lost sequence leaves the console uncertain. Read the same
              // assignment independently; do not synthesize a Start ACK for it.
              final cursor = await tester.runAsync(() =>
                  _channel.invokeMapMethod(
                      left ? 'primarySnapshot' : 'deckBObserve', lostPlayKey!));
              expect(cursor?['playing'], true);
              expect(cursor?['appliedPlaySequence'], play);
              await tester.runAsync(() =>
                  Future<void>.delayed(const Duration(milliseconds: 1000)));
              expect(writes, [('mixerSubmit', left ? 1.0 : 0.0)]);
            }
            expect(times, isEmpty);
          }
          retained();
          await _routeFrames(tester);
          expect(starts, 1);
          expect(state.snapshot.currentCueId, cue);
          expect(
              sim.calls.where((m) =>
                  m == 'close' || m == 'primaryPause' || m == 'deckBPause'),
              isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          if (!release.isCompleted) release.complete();
          await tester.runAsync(state.returnToLegacyQueueBackend);
          await tester.pumpWidget(const SizedBox.shrink());
          debugDefaultTargetPlatformOverride = null;
        }
      }, skip: !_enabled);
    }
  }
}
