part of 'signed_queue_core_test.dart';

void _pflCases(TestWidgetsFlutterBinding binding) {
  for (final mode in [
    'returned A',
    'phones only',
    'wrong epoch',
    'paused peer',
    'pending B CUE',
    'retired peer',
    'view retired',
    'pause during close',
    'successor selection',
    'tail returned A',
    'tail phones only'
  ]) {
    test('split natural Queue continuation: $mode', () async {
      final seen = <String>[],
          closing = Completer<void>(),
          release = Completer<void>();
      final pressEntered = Completer<void>(), pressRelease = Completer<void>();
      bool ended = false, viewCurrent = true;
      int eofReads = 0;
      Map<Object?, Object?>? last;
      Map<String, dynamic>? peerCursor;
      final p = await _PairFixture.create(binding, 'a', activate: false,
          wrap: (wire, call) async {
        final args = Map<String, Object?>.from(call.arguments as Map);
        seen.add(call.method);
        if (call.method == 'pflOutputs') {
          return {
            'status': 'ready',
            'outputs': [
              {
                'uid': 'fixture:flx4',
                'name': 'DDJ-FLX4',
                'nominalRateHz': 48000
              }
            ]
          };
        }
        if (call.method == 'prepare' && args['generation'] == 5) {
          expectSync(args.remove('headphoneOutput'),
              {'uid': 'fixture:flx4', 'nominalRateHz': 48000});
          return wire.handle(MethodCall('prepare', args));
        }
        if (mode == 'pending B CUE') {
          switch (call.method) {
            case 'close' when release.isCompleted:
              return {
                'token': args['token'],
                'drained': true
              }; // explicit teardown
            case 'activate':
              return {
                ...await wire.handle(call) as Map,
                'transportCueVersion': 1
              };
            case 'deckBObserve' when peerCursor != null:
              return peerCursor;
            case 'transportCueState':
              return {...args, ...peerCursor!, 'status': 'ready'};
            case 'transportCueSubmit':
              pressEntered.complete();
              await pressRelease.future;
              return {
                'token': args['token'],
                'slot': 'B',
                'status': 'not_submitted'
              };
            case 'transportCueCancel':
              return {
                'token': args['token'],
                'slot': 'B',
                'status': 'cancelled'
              };
          }
        }
        if (call.method == 'snapshot' && ended) {
          eofReads++;
          final base = await wire.handle(call) as Map;
          return last = {
            ...base,
            'playing': false,
            'rendererPlaying': false,
            'eof': true,
            'naturalEndCount': 1,
            if (peerCursor != null)
              'structuralSequence': peerCursor['structuralSequence'],
            'sourceFrame': (base['sourceFrames'] as int).toDouble(),
            'renderedFrames':
                (base['renderedFrames'] as int) + (base['sourceFrames'] as int)
          };
        }
        if (call.method == 'close') {
          expectSync(
              args, {'token': last!['token'], 'terminalObservation': true});
          closing.complete();
          await release.future;
          return {
            'token': args['token'],
            'drained': true,
            if (!mode.endsWith('phones only'))
              'terminal': {
                'schema': 1,
                'onAir': 'AEnded',
                'outputEpoch':
                    mode == 'wrong epoch' ? 99 : last!['outputEpoch'],
                'renderedFrames': last!['renderedFrames'],
                'structuralSequence': last!['structuralSequence'],
                if (peerCursor != null)
                  'slotB': {
                    for (final key in [
                      'sourceId',
                      'generation',
                      'sourceRateHz',
                      'traversalRevision',
                      'sourceFrame',
                      'playing'
                    ])
                      key: peerCursor[key],
                    if (mode == 'retired peer') 'generation': 88
                  },
                'slotA': {
                  for (final key in [
                    'sourceId',
                    'generation',
                    'sourceRateHz',
                    'traversalRevision',
                    'sourceFrame',
                    'playing'
                  ])
                    key: last![key]
                }
              }
          };
        }
        return wire.handle(call);
      });
      // Registered after fixture teardown so a failed pre-drain assertion
      // cannot leave retireAccount waiting on our close handler.
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final state = p.f.state;
      if (mode.startsWith('tail')) {
        await state.removeFromQueue(2);
        await state.removeFromQueue(1);
        expect(state.snapshot.cues, hasLength(1));
      }
      final choices = (await state.headphoneChoices(() => viewCurrent))!;
      choices.choose(choices.outputs.single);
      // A presentation may clear its initial-cue projection after drain.
      // Do not recheck that cue after the deliberate successor selection.
      expect(
          await state.activateSignedQueueTransport(
              () =>
                  viewCurrent &&
                  (mode != 'successor selection' || state.currentIndex == 0),
              naturalReturnViewCurrent: () => viewCurrent),
          true);
      if (mode == 'pending B CUE') {
        final b = await p.load();
        peerCursor = p.wire._peerCursor!;
        final bank = state.captureSignedQueueHotCues(
            DesktopDjSlot.b, null, b, () => true, () => true)!;
        try {
          await _waitStraight(() => bank.transportCue.ready, seen);
          final up = bank.transportCue.pressAction(() => true)!()!;
          await pressEntered.future.timeout(const Duration(seconds: 2));
          ended = true;
          await _waitStraight(
              () =>
                  eofReads >= 2 || closing.isCompleted || seen.contains('park'),
              seen);
          expect(seen, isNot(contains('close')));
          expect(seen, isNot(contains('park')));
          expect(state.signedQueueTransportInUse, true);
          expect(p.f.plays, hasLength(1));
          up();
        } finally {
          pressRelease.complete();
          release.complete();
          bank.dispose();
        }
        return;
      }
      if (mode.endsWith('peer')) {
        await p.load();
        peerCursor = p.wire._peerCursor!;
      }
      ended = true;
      await closing.future.timeout(const Duration(seconds: 3));
      expect(seen, isNot(contains('park')));
      expect(p.f.plays, hasLength(1));
      if (mode == 'view retired') viewCurrent = false;
      final pause = mode == 'pause during close' ? state.pause() : null;
      release.complete();
      await pause;
      await _waitStraight(() => !state.signedQueueTransportInUse, seen);
      if (mode == 'returned A' ||
          mode == 'paused peer' ||
          mode == 'successor selection') {
        await _waitStraight(() => p.f.plays.length == 2, seen);
        expect(state.currentIndex, 1);
        expect(state.isPlaying, true);
        expect(p.f.plays.last.source, p.peerFile.uri);
      } else if (mode == 'tail returned A') {
        await _waitStraight(
            () =>
                state.snapshot.continuationDisposition ==
                ContinuationDisposition.completed,
            seen);
        expect(p.f.plays, hasLength(1));
        expect(state.isPlaying, false);
      } else {
        expect(state.snapshot.continuationDisposition,
            isNot(ContinuationDisposition.completed));
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(p.f.plays, hasLength(1));
        expect(state.isPlaying, false);
      }
      if (mode == 'tail phones only') {
        await state.play();
        await _waitStraight(() => p.f.plays.length == 2, seen);
        expect(state.currentIndex, 0);
        expect(p.f.plays.last.source, p.f.plays.first.source);
        expect(p.f.plays.last.at, 0);
      }
      expect(seen.where((m) => m == 'close'), hasLength(1));
    });
  }
  for (final mode in [
    'split',
    'initial read recovery',
    'stereo',
    'changed rate',
    'unavailable'
  ]) {
    testWidgets('desktop /queue next-open headphone choice: $mode',
        (tester) async {
      _retirementContactViewport(tester);
      await loadFlightFonts(tester);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      const endpoint = {
        'uid': 'fixture:flx4',
        'name': 'Fixture DDJ-FLX4',
        'nominalRateHz': 48000
      };
      var inventories = 0, prepares = 0, closed = 0, observes = 0;
      final reads = <String>[], writes = <(String, bool, Object?)>[];
      final states = {'A': false, 'B': false};
      final sequences = {'A': 0, 'B': 0};
      final exact = Completer<void>(), lateA = Completer<void>();
      final recovered = Completer<void>(), cleared = Completer<void>();
      final discoverB = Completer<void>();
      var heldA = false, heldPeerRead = false, stalePeerRead = false;
      Map<String, Object>? physical;
      final fixture = (await tester.runAsync(() =>
          _PairFixture.create(binding, 'a', activate: false,
              wrap: (wire, call) async {
            final args = Map<String, Object?>.from(call.arguments as Map);
            final side = args['slot'];
            final envelope = {'token': args['token'], 'slot': side};
            final key = {
              ...envelope,
              'sourceId': side == 'B' ? 27 : 19,
              'generation': side == 'B' ? 6 : 5,
              'outputEpoch': 1
            };
            switch (call.method) {
              case 'pflOutputs':
                expectSync(args, isEmpty);
                inventories++;
                return {
                  'status': 'ready',
                  'outputs': [
                    {
                      ...endpoint,
                      if (mode == 'changed rate' && inventories == 2)
                        'nominalRateHz': 44100
                    }
                  ]
                };
              case 'prepare':
                if ((args['generation'] as int) < 5) return wire.handle(call);
                prepares++;
                expectSync(
                    args.remove('headphoneOutput'),
                    mode != 'stereo' && mode != 'changed rate'
                        ? {'uid': 'fixture:flx4', 'nominalRateHz': 48000}
                        : null);
                return wire.handle(MethodCall('prepare', args));
              case 'activate':
                return {
                  ...await wire.handle(call) as Map,
                  'pflInputVersion': 1,
                  'flx4BasicInput': true
                };
              case 'flx4Input':
                final next = physical;
                physical = null;
                if (next != null) expectSync(args['pflInput'], true);
                return {
                  'token': args['token'],
                  'status': next == null ? 'idle' : 'intent',
                  ...?next
                };
              case 'flx4RouteAuthority':
                return null;
              case 'park':
                return {'token': args['token'], 'parked': true};
              case 'close':
                closed++;
                return {'token': args['token'], 'drained': true};
              case 'pflState':
                expectSync(args, envelope);
                reads.add(side as String);
                if (mode == 'split' && side == 'B') await discoverB.future;
                if (mode == 'initial read recovery' && side == 'A') {
                  if (reads.length == 1) {
                    throw PlatformException(code: 'interrupted');
                  }
                  if (reads.length == 2) {
                    return {
                      ...key,
                      'outputEpoch': 2,
                      'status': 'ready',
                      'enabled': true,
                      'stateSequence': 9
                    };
                  }
                  await recovered.future;
                }
                if (side == 'A' && sequences[side] == 28) {
                  if (!stalePeerRead) {
                    stalePeerRead = true;
                    return {
                      ...key,
                      'status': 'ready',
                      'enabled': true,
                      'stateSequence': 27
                    };
                  }
                  heldPeerRead = true;
                  await cleared.future;
                }
                if (mode == 'unavailable') {
                  return {...envelope, 'status': 'unavailable'};
                }
                return {
                  ...key,
                  'status': 'ready',
                  'enabled': states[side],
                  'stateSequence': sequences[side]
                };
              case 'pflSubmit':
                final enabled = args['enabled'] as bool,
                    id = args['flx4Intent'];
                expectSync(args, {
                  ...key,
                  'enabled': enabled,
                  if (id != null) 'flx4Intent': id
                });
                writes.add((side as String, enabled, id));
                if (mode == 'initial read recovery') {
                  states[side] = enabled;
                  sequences[side] = 21;
                  throw PlatformException(code: 'lost_submit_reply');
                }
                return {
                  ...key,
                  'status': 'submitted',
                  'sequence': 20 + writes.length
                };
              case 'pflObserve':
                final seq = args['sequence'] as int;
                final (deck, desired, _) = writes[seq - 21];
                expectSync(deck, side);
                expectSync(args, {...key, 'sequence': seq});
                // A has a legitimate old receipt already in flight when B's
                // callback refusal clears both channels. Release it last.
                if (seq == 25) {
                  heldA = true;
                  await lateA.future;
                  return {
                    ...key,
                    'status': 'applied',
                    'sequence': seq,
                    'structuralSequence': seq,
                    'enabled': desired
                  };
                }
                if (seq == 26 || seq == 28) {
                  states.updateAll((_, value) => false);
                  sequences.updateAll((_, value) => seq);
                  return {
                    ...key,
                    'status': 'refused',
                    'sequence': seq,
                    'structuralSequence': seq
                  };
                }
                if (mode == 'split' && writes.length == 1) {
                  observes++;
                  if (observes <= 3) {
                    return {
                      ...key,
                      'status': 'applied',
                      'sequence': observes == 1 ? seq - 1 : seq,
                      'structuralSequence': observes == 2 ? seq - 1 : seq + 1,
                      if (observes == 3) 'generation': 59,
                      'enabled': desired
                    };
                  }
                  await exact.future;
                }
                states[side as String] = desired;
                sequences[side] = seq;
                return {
                  ...key,
                  'status': 'applied',
                  'sequence': seq,
                  'structuralSequence': seq,
                  'enabled': desired
                };
              default:
                return wire.handle(call);
            }
          })))!;
      final state = fixture.f.state;
      try {
        await _mountQueue(tester, state);
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        expect(inventories, 0);
        Future<void> choose(String label) async {
          await tester
              .runAsync(() => tester.tap(_rk('queue_dj_headphone_output')));
          await _routeUntil(
              tester, () => find.text(label).evaluate().isNotEmpty);
          await tester.tap(find.text(label));
          await _routeFrames(tester);
        }

        await choose('Fixture DDJ-FLX4 · 48000 Hz');
        expect(state.nextHeadphoneOutput?.uid, 'fixture:flx4');
        expect(find.text('Next open: Split'), findsOneWidget);
        if (mode == 'stereo') await choose('Stereo on next open');
        expect(prepares, 0);
        expect(state.isPlaying, true);
        expect(closed, 0);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        if (mode == 'changed rate') {
          await _routeUntil(
              tester,
              () =>
                  inventories == 2 &&
                  find.text('Next open: Stereo').evaluate().isNotEmpty);
          expect(prepares, 0);
          expect(state.isPlaying, true);
          expect(closed, 0);
          expect(state.signedQueueTransportInUse, false);
          return;
        }
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        expect(prepares, 1);
        expect(find.text('Next open: Stereo'), findsOneWidget);
        expect(inventories, 2);
        IconButton button(String side) =>
            tester.widget<IconButton>(_rk('queue_dj_headphone_$side'));
        bool ready(String side) =>
            _rk('queue_dj_headphone_$side').evaluate().isNotEmpty &&
            button(side).onPressed != null;
        if (mode == 'initial read recovery') {
          await _routeUntil(tester, () => reads.length >= 3);
          expect(reads, ['A', 'A', 'A']);
          expect(_rk('queue_dj_headphone_A_unavailable'), findsOneWidget);
          expect(writes, isEmpty);
          recovered.complete();
          await _routeUntil(tester, () => ready('A'));
          await tester.runAsync(() => tester.tap(_rk('queue_dj_headphone_A')));
          await _routeUntil(
              tester, () => ready('A') && button('A').isSelected == true);
          expect(
              reads, ['A', 'A', 'A', 'A']); // Lost submit: read, never replay.
          expect(writes, [('A', true, null)]);
          expect(closed, 0);
          return;
        }
        final b = state.snapshot.cues[1];
        await tester.runAsync(
            () => tester.tap(_rk('queue_dj_load_B_${b.queueItemId}')));
        await _routeUntil(
            tester,
            () => _rk('queue_dj_assignment_B_${b.queueItemId}')
                .evaluate()
                .isNotEmpty);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_mix_A')));
        await _routeUntil(tester,
            () => find.text('Crossfader • 0% B applied').evaluate().isNotEmpty);
        if (mode == 'split') {
          await _routeUntil(tester, () => reads.contains('B'));
          expect(ready('B'), false); // The keyed button does not exist yet.
          discoverB.complete();
          await _routeUntil(tester, () => ready('B'));
          final captured = button('B').onPressed!;
          await tester.runAsync(() => tester.tap(_rk('queue_dj_headphone_B')));
          await _routeUntil(tester, () => observes == 4);
          expect(button('B').isSelected, false);
          expect(button('B').onPressed, isNull);
          expect(writes, [('B', true, null)]);
          exact.complete();
          await _routeUntil(tester, () => button('B').isSelected == true);
          captured();
          await _routeFrames(tester);
          expect(writes, hasLength(1));
          physical = {
            'intent': 'captured-A',
            'slot': 'A',
            'slotA': {'sourceId': 19, 'generation': 5},
            'operation': 'pfl',
            'outputEpoch': 1
          };
          await _routeUntil(tester, () => button('A').isSelected == true);
          expect(writes.last, ('A', true, 'captured-A'));
          expect(button('B').isSelected, true);
          await tester.runAsync(() => tester.tap(_rk('queue_dj_headphone_B')));
          await _routeUntil(tester, () => button('B').isSelected == false);
          expect(button('A').isSelected, true);
          expect(writes.last, ('B', false, null));
          await tester.runAsync(() => tester.tap(_rk('queue_dj_headphone_A')));
          await _routeUntil(tester, () => button('A').isSelected == false);
          await tester.runAsync(() => tester.tap(_rk('queue_dj_headphone_A')));
          await _routeUntil(tester, () => heldA);
          await tester.runAsync(() => tester.tap(_rk('queue_dj_headphone_B')));
          await _routeUntil(
              tester,
              () =>
                  writes.length == 6 &&
                  _rk('queue_dj_headphone_B').evaluate().isNotEmpty &&
                  button('B').onPressed != null);
          lateA.complete();
          await _routeUntil(
              tester,
              () =>
                  _rk('queue_dj_headphone_A').evaluate().isNotEmpty &&
                  button('A').onPressed != null &&
                  button('A').isSelected == false);
          await tester.runAsync(() => tester.tap(_rk('queue_dj_headphone_A')));
          await _routeUntil(tester, () => button('A').isSelected == true);
          expect(writes.last, ('A', true, null));
          expect(writes, hasLength(7));
          final staleToggle = button('A').onPressed!;
          await tester.runAsync(() => tester.tap(_rk('queue_dj_headphone_B')));
          await _routeUntil(tester, () => stalePeerRead);
          // A paired refusal revoked A even though its captured button and an
          // earlier keyed ready reply both still said on.
          staleToggle();
          await _routeFrames(tester);
          expect(writes, hasLength(8));
          await _routeUntil(tester, () => heldPeerRead);
          final unavailable = _rk('queue_dj_headphone_A_unavailable');
          expect(unavailable, findsOneWidget);
          await tester.runAsync(() => tester.tap(unavailable));
          expect(writes, hasLength(8));
          cleared.complete();
          await _routeUntil(tester, () => ready('A'));
          expect(button('A').isSelected, false);
          staleToggle();
          await tester.runAsync(() => tester.tap(_rk('queue_dj_headphone_A')));
          await _routeUntil(tester, () => button('A').isSelected == true);
          expect(writes.skip(7), [('B', true, null), ('A', true, null)]);
          expect(fixture.wire.count('deckBPlay'), 0);
          expect(fixture.wire.count('primaryPause'), 0);
        } else {
          expect(_rk('queue_dj_headphone_B_unavailable'), findsOneWidget);
          expect(writes, isEmpty);
          if (mode == 'stereo') {
            expect(reads, isEmpty);
          } else {
            expect(reads, containsAll(['A', 'B']));
          }
        }
        // Choose a different output for a future open while this one plays.
        await choose('Fixture DDJ-FLX4 · 48000 Hz');
        expect(inventories, 3);
        expect(closed, 0);
        expect(prepares, 1);
        expect(fixture.wire.count('mixerSubmit'), 1);
        expect(fixture.wire.count('activate'), 1);
        expect(state.isPlaying, true);
        expect(tester.takeException(), isNull);
      } finally {
        if (!discoverB.isCompleted) discoverB.complete();
        if (!recovered.isCompleted) recovered.complete();
        if (!cleared.isCompleted) cleared.complete();
        if (!lateA.isCompleted) lateA.complete();
        if (!exact.isCompleted) exact.complete();
        if (state.signedQueueTransportInUse) {
          await tester.runAsync(() => state.returnToLegacyQueueBackend());
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}
