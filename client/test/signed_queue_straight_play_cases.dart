part of 'signed_queue_core_test.dart';

// These playlist rows resolve as downloads. Their catalog timing must match
// _Fixture.create's whole-second WAVs and the adapted Runner replies.
const _straightHarborWavMs = 2000;
const _straightEchoWavMs = 6000;

void _straightPlayCases(TestWidgetsFlutterBinding binding) {
  test(
      'straight play preloads the exact duplicate in B and starts it on tagged A EOF',
      () async {
    final ready = Completer<void>(), playingRead = Completer<void>();
    var emitEnd = false;
    int? playSequence;
    final calls = <String>[];
    final p =
        await _PairFixture.create(binding, 'rate', wrap: (wire, call) async {
      calls.add(call.method);
      if (call.method == 'close') {
        return {'token': (call.arguments as Map)['token'], 'drained': true};
      }
      final value = await _fromRecording(wire, call);
      if (call.method == 'deckBPlay') {
        playSequence = (value as Map)['sequence'] as int;
      }
      if (call.method == 'deckBObserve' &&
          playSequence != null &&
          value is Map &&
          value['playing'] == true) {
        return {...value, 'appliedPlaySequence': playSequence};
      }
      if (call.method == 'activate') {
        return <Object?, Object?>{
          ...(value as Map),
          'straightPlayWithReceipt': true
        };
      }
      if (call.method == 'deckBObserve' &&
          value is Map &&
          value['status'] == 'cursor' &&
          value['sourceFrame'] == 0.0 &&
          value['playing'] == false &&
          !ready.isCompleted) {
        ready.complete();
      }
      if (call.method != 'snapshot' || !ready.isCompleted) return value;
      final sample = Map<Object?, Object?>.of(value as Map);
      final aSequence = sample['structuralSequence'] as int;
      final peerSequence = wire._peerCursor!['structuralSequence'] as int;
      if (!emitEnd) {
        if (!playingRead.isCompleted) playingRead.complete();
        return {
          ...sample,
          'structuralSequence':
              peerSequence > aSequence ? peerSequence : aSequence
        };
      }
      return {
        ...sample,
        'sourceFrame': (sample['sourceFrames'] as int).toDouble(),
        'structuralSequence':
            peerSequence > aSequence ? peerSequence : aSequence,
        'renderedFrames':
            (sample['renderedFrames'] as int) + (sample['sourceFrames'] as int),
        'playing': false,
        'rendererPlaying': false,
        'eof': true,
        'naturalEndCount': 1,
      };
    });
    final state = p.f.state;
    final cues = state.snapshot.cues;
    expect(cues[1].trackId, cues[2].trackId);
    expect(cues[1].queueItemId, isNot(cues[2].queueItemId));
    await ready.future.timeout(const Duration(seconds: 2),
        onTimeout: () =>
            fail('No paused B preload was observed; calls=$calls'));
    await playingRead.future.timeout(const Duration(seconds: 2));
    expect(state.snapshot.currentCueId, cues[0].cueId);
    expect(calls.where((m) => m == 'deckBPlay'), isEmpty);
    emitEnd = true;
    final deadline = Stopwatch()..start();
    while (state.snapshot.currentCueId != cues[1].cueId) {
      if (deadline.elapsed > const Duration(seconds: 2)) {
        fail(
            'Tagged A EOF did not promote the exact preloaded row; calls=$calls');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(calls.where((m) => m == 'deckBPlay'), hasLength(1));
    expect(calls.where((m) => ['park', 'close', 'mixerSubmit'].contains(m)),
        isEmpty);
    expect(p.f.plays, hasLength(1));
    expect(state.isPlaying, true);
  }, skip: !_enabled);

  test('straight B publishes only snapshots with the new clock and occurrence',
      () async {
    final sim = _StraightWire();
    final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
    final state = p.f.state;
    final [first, next, _] = state.snapshot.cues;
    final seen = <PlaybackSnapshot>[];
    final sub = state.snapshotStream
        .where((snapshot) => snapshot.currentCueId == next.cueId)
        .listen(seen.add);
    try {
      await _waitStraight(() => sim.initialArmRead, sim.calls);
      await state.settleSignedStraightPlay();
      expect(state.snapshot.currentCueId, first.cueId);
      sim.endA = true;
      await _waitStraight(() => seen.isNotEmpty, sim.calls);
      for (final snapshot in seen) {
        expect(snapshot.playing, true);
        expect(snapshot.globalPosition, next.timelineStart);
        expect(snapshot.localPosition, Duration.zero);
        expect(snapshot.clipTempoStates.keys, [next.cueId]);
      }
    } finally {
      await sub.cancel();
      await state.returnToLegacyQueueBackend();
    }
  }, skip: !_enabled);

  test('straight Play settles across a queued ordinary Play on the old cue',
      () async {
    final sim = _StraightWire()
      ..raceSlot = 'B'
      ..race = 'manual after admission';
    final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
    final state = p.f.state;
    final [first, next, _] = state.snapshot.cues;
    try {
      await _waitStraight(() => sim.initialArmRead, sim.calls);
      await state.settleSignedStraightPlay();
      sim.endA = true;
      await sim.raceEntered.future.timeout(const Duration(seconds: 2));
      final turn = state.settleSignedStraightPlay();
      final generation = state.transportCommandGeneration;
      final play = state.play();
      expect(state.transportCommandGeneration, greaterThan(generation));
      expect(state.snapshot.currentCueId, first.cueId);
      expect(sim.calls.where((m) => m == 'deckBPlay'), hasLength(1));
      expect(sim.calls.where((m) => m == 'park' || m == 'close'), isEmpty);
      sim.raceRelease.complete();
      final receipt = await turn;
      await play;
      expect(receipt?.satisfiesPlayFor(state.signedStraightPeer), true);
      expect(state.snapshot.currentCueId, next.cueId);
      expect(state.isPlaying, true);
      expect(p.f.plays, hasLength(1));
      expect(sim.calls.where((m) => m == 'deckBPlay'), hasLength(1));
      expect(sim.calls.where((m) => m == 'park' || m == 'close'), isEmpty);
    } finally {
      if (!sim.raceRelease.isCompleted) sim.raceRelease.complete();
      await state.returnToLegacyQueueBackend();
    }
  }, skip: !_enabled);

  test(
      'ordinary Pause still retires the lease during an admitted straight Play',
      () async {
    final sim = _StraightWire()
      ..raceSlot = 'B'
      ..race = 'manual after admission';
    final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
    final state = p.f.state;
    final first = state.snapshot.cues.first;
    try {
      await _waitStraight(() => sim.initialArmRead, sim.calls);
      await state.settleSignedStraightPlay();
      sim.endA = true;
      await sim.raceEntered.future.timeout(const Duration(seconds: 2));
      final turn = state.settleSignedStraightPlay();
      final pause = state.pause();
      await _waitStraight(() => sim.calls.contains('park'), sim.calls);
      sim.raceRelease.complete();
      expect(await turn, isNull);
      await pause;
      expect(state.snapshot.currentCueId, first.cueId);
      expect(state.isPlaying, false);
      expect(sim.calls.where((m) => m == 'deckBPlay'), hasLength(1));
      expect(sim.calls.where((m) => m == 'close'), hasLength(1));
      expect(p.f.plays, hasLength(1));
    } finally {
      if (!sim.raceRelease.isCompleted) sim.raceRelease.complete();
      await state.returnToLegacyQueueBackend();
    }
  }, skip: !_enabled);

  for (final slot in ['A', 'B']) {
    for (final exit in ['ready', 'terminal', 'foreign receipt']) {
      test('straight $slot holds an exact unready Play receipt until $exit',
          () async {
        final sim = _StraightWire();
        final p = await _PairFixture.create(binding, 'rate',
            activate: false, wrap: sim.handle);
        final state = p.f.state;
        final isA = slot == 'A';
        if (isA) {
          await state.enqueue({'id': 27, 'title': 'Fourth', 'duration': 6});
        }
        final [first, second, third] = state.snapshot.cues.take(3).toList();
        final method = isA ? 'primaryAutoPlay' : 'deckBPlay';
        try {
          expect(await state.activateSignedQueueTransport(() => true), true);
          await _waitStraight(() => sim.initialArmRead, sim.calls);
          await state.settleSignedStraightPlay();
          if (isA) {
            sim.endA = true;
            await _waitStraight(
                () =>
                    sim.occupiedArmRead &&
                    state.signedStraightPrimary?.pausedAtStart == true,
                sim.calls);
            await state.settleSignedStraightPlay();
          }
          sim.raceSlot = slot;
          sim.race = 'unready receipt';
          sim.exitUnready = exit;
          if (isA) {
            sim.endB = true;
          } else {
            sim.endA = true;
          }
          await sim.raceEntered.future.timeout(const Duration(seconds: 2));
          var settled = false;
          final turn = state.settleSignedStraightPlay().then((value) {
            settled = true;
            return value;
          });
          await _waitStraight(
              () => sim.unreadyReads >= 2 || settled, sim.calls);
          expect(settled, false,
              reason: 'The exact callback receipt is not yet a ready cursor');
          expect(state.snapshot.currentCueId, (isA ? second : first).cueId);
          expect(sim.calls.where((m) => m == method), hasLength(1));
          sim.raceRelease.complete();
          final result = await turn;
          final deck =
              isA ? state.signedStraightPrimary : state.signedStraightPeer;
          if (exit == 'foreign receipt') {
            expect(result, isNull);
            expect(state.snapshot.currentCueId, (isA ? second : first).cueId);
            final retry = isA
                ? state.setSignedQueuePrimaryPlaying(
                    state.signedStraightPrimary, true,
                    routeCurrent: _PairFixture.route)
                : state.signedStraightPeer!.setPlaying(true);
            expect(await retry, false);
            expect(sim.calls.where((m) => m == 'primaryPlay'), isEmpty);
          } else {
            expect(result?.satisfiesPlayFor(deck), true);
            expect(state.snapshot.currentCueId, (isA ? third : second).cueId);
          }
          expect(state.isPlaying, exit == 'ready');
          expect(sim.calls.where((m) => m == method), hasLength(1));
          expect(sim.calls.where((m) => m == 'park' || m == 'close'), isEmpty);
        } finally {
          if (!sim.raceRelease.isCompleted) sim.raceRelease.complete();
          await state.returnToLegacyQueueBackend();
        }
      }, skip: !_enabled);
    }
  }

  test('a settled native B jog can rekey the promoted clock and Continue',
      () async {
    final sim = _StraightWire()..blockA = true;
    final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
    final state = p.f.state;
    final next = state.snapshot.cues[1];
    try {
      await _waitStraight(() => sim.initialArmRead, sim.calls);
      await state.settleSignedStraightPlay();
      sim.endA = true;
      await _waitStraight(
          () => state.snapshot.currentCueId == next.cueId, sim.calls);
      final peer = state.signedStraightPeer!;
      // First drive a settled live point, then move backwards on a new native
      // traversal. The active gesture itself is not a settled cursor.
      sim.jogFrame = 2400;
      await _waitStraight(() => peer.positionMs == 100, sim.calls);
      sim.jogTraversal = ++sim.frontier;
      sim.jogActive = true;
      sim.jogFrame = 1200;
      await _waitStraight(() => sim.jogReads != 0, sim.calls);
      await state.settleSignedStraightPlay();
      expect(peer.positionMs, 100);
      sim.jogActive = false;
      final beforeRelease = sim.jogReads;
      await _waitStraight(() => sim.jogReads > beforeRelease, sim.calls);
      await state.settleSignedStraightPlay();
      expect(peer.positionMs, 50);
      expect(state.timelinePositionMs, next.timelineStart.inMilliseconds + 50);
      expect(state.signedStraightPeer, same(peer));
      expect(sim.calls.where((m) => m == 'deckBPlay'), hasLength(1));
      final handedBack = p.continueWith(peer);
      await _waitStraight(() => sim.continueEntered.isCompleted, sim.calls);
      sim.continueRelease.complete();
      expect(await handedBack, false,
          reason: 'An exact drain without an on-air certificate is not Play');
      expect(state.snapshot.currentCueId, next.cueId);
      expect(p.f.plays, hasLength(1));
    } finally {
      if (!sim.continueRelease.isCompleted) sim.continueRelease.complete();
      await state.returnToLegacyQueueBackend();
    }
  }, skip: !_enabled);

  for (final schedule in ['live', 'ended', 'uncertain', 'contradictory']) {
    test(
        'straight B Stage retry requires proven non-admission and live A: $schedule',
        () async {
      final sim = _StraightWire()
        ..blockA = true
        ..firstBStage = schedule;
      final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
      final state = p.f.state;
      final [first, next, _] = state.snapshot.cues;
      try {
        await sim.firstStageEntered.future.timeout(const Duration(seconds: 2));
        if (schedule == 'ended') sim.endA = true;
        sim.firstStageRelease.complete();
        if (schedule == 'live') {
          await _waitStraight(
              () =>
                  sim.stageGenerations.length == 2 ||
                  sim.afterStageLiveReads >= 2,
              sim.calls);
          expect(sim.stageGenerations, [6, 7]);
          await _waitStraight(
              () =>
                  sim.initialArmRead &&
                  state.signedStraightPeer?.pausedAtStart == true,
              sim.calls);
          await state.settleSignedStraightPlay();
          expect(state.signedStraightPeer?.queueItemId, next.queueItemId);
          sim.endA = true;
          await _waitStraight(
              () => state.snapshot.currentCueId == next.cueId, sim.calls);
          expect(sim.calls.where((m) => m == 'deckBPlay'), hasLength(1));
        } else {
          if (schedule != 'ended') {
            await _waitStraight(() => sim.afterStageLiveReads >= 2, sim.calls);
            sim.endA = true;
          }
          await _waitStraight(() => sim.endedAReads >= 2, sim.calls);
          expect(sim.stageGenerations, [6]);
          if (schedule == 'ended') {
            expect(state.signedStraightPeer, isNull);
          } else {
            expect(state.signedStraightPeer?.isCurrent, false,
                reason: 'Uncertain Stage retains the possibly adopted handle');
          }
          expect(state.snapshot.currentCueId, first.cueId);
          expect(sim.calls.where((m) => m == 'deckBPlay' || m == 'deckBDetach'),
              isEmpty);
        }
        expect(sim.calls.where((m) => m == 'park' || m == 'close'), isEmpty);
        expect(p.f.plays, hasLength(1));
      } finally {
        if (!sim.firstStageRelease.isCompleted) {
          sim.firstStageRelease.complete();
        }
        await state.returnToLegacyQueueBackend();
      }
    }, skip: !_enabled);
  }

  Future<void> crossDiscovery({required bool freshRead}) async {
    final sim = _StraightWire();
    final entered = Completer<void>(), release = Completer<void>();
    final p =
        await _PairFixture.create(binding, 'rate', wrap: (wire, call) async {
      final reply = await sim.handle(wire, call);
      if (call.method == 'snapshot' &&
          sim.initialArmRead &&
          !entered.isCompleted) {
        entered.complete();
        await release.future;
      }
      return reply;
    });
    final state = p.f.state;
    final [first, next, _] = state.snapshot.cues;
    try {
      await _waitStraight(() => entered.isCompleted, sim.calls);
      final turn = state.settleSignedStraightPlay();
      final peer = state.signedStraightPeer!;
      expect(peer.pausedAtStart, true);
      await state.discoverSignedQueueTone(DesktopDjSlot.b, null, peer,
          routeCurrent: _PairFixture.route);
      expect(
          state.signedQueueHasTone(
              DesktopDjSlot.b, SignedQueueToneControl.filter),
          true);
      expect(sim.initialArmRead, false);
      if (!freshRead) sim.endA = true;
      release.complete();
      await turn;
      if (freshRead) {
        await _waitStraight(() => sim.initialArmRead, sim.calls);
        await state.settleSignedStraightPlay();
        expect(state.snapshot.currentCueId, first.cueId);
        sim.endA = true;
      }
      await _waitStraight(() => sim.endedAReads > 0, sim.calls);
      await state.settleSignedStraightPlay();
      expect(state.snapshot.currentCueId, (freshRead ? next : first).cueId);
      expect(sim.calls.where((m) => m == 'deckBPlay'),
          hasLength(freshRead ? 1 : 0));
    } finally {
      if (!release.isCompleted) release.complete();
      await state.returnToLegacyQueueBackend();
    }
  }

  test('strip discovery invalidates an entered straight arm read',
      () => crossDiscovery(freshRead: true),
      skip: !_enabled);
  test('strip discovery followed by immediate EOF cannot arm from a stale read',
      () => crossDiscovery(freshRead: false),
      skip: !_enabled);

  for (final liveAAtPreloadFrontier in [false, true]) {
    test(
        'straight arming uses the raw live A frontier: $liveAAtPreloadFrontier',
        () async {
      final sim = _StraightWire()
        ..liveAAtPreloadFrontier = liveAAtPreloadFrontier;
      final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
      final state = p.f.state;
      final [first, next, _] = state.snapshot.cues;
      try {
        await _waitStraight(() => sim.initialArmRead, sim.calls);
        await state.settleSignedStraightPlay();
        expect(state.signedStraightPeer?.pausedAtStart, true);
        expect(sim.calls.where((m) => m == 'deckBPlay'), isEmpty);
        sim.endA = true;
        await _waitStraight(() => sim.endedAReads >= 1, sim.calls);
        await state.settleSignedStraightPlay();
        expect(sim.calls.where((m) => m == 'deckBPlay'),
            hasLength(liveAAtPreloadFrontier ? 1 : 0));
        expect(state.snapshot.currentCueId,
            (liveAAtPreloadFrontier ? next : first).cueId);
      } finally {
        await state.returnToLegacyQueueBackend();
      }
    }, skip: !_enabled);
  }

  test('tagged EOF on first signed poll cannot auto-start an unarmed successor',
      () async {
    final sim = _StraightWire()..endA = true;
    final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
    final state = p.f.state;
    final first = state.snapshot.cues.first;
    try {
      await _waitStraight(() => sim.endedAReads >= 2, sim.calls);
      expect(state.snapshot.currentCueId, first.cueId);
      expect(state.timelinePositionMs, first.timelineEnd.inMilliseconds);
      expect(state.isPlaying, false);
      expect(
          sim.calls.where((m) =>
              m == 'deckBStage' ||
              m == 'deckBPlay' ||
              m == 'park' ||
              m == 'close'),
          isEmpty);
      expect(p.f.plays, hasLength(1));
    } finally {
      await state.returnToLegacyQueueBackend();
    }
  }, skip: !_enabled);

  test('old straight Play capability cannot arm without the receipt capability',
      () async {
    final sim = _StraightWire()..legacyCapability = true;
    final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
    try {
      await _waitStraight(() => sim.calls.contains('snapshot'), sim.calls);
      expect(sim.calls, isNot(contains('deckBStage')));
      final peer = await p.load();
      expect(await peer.setPlaying(true), true);
      expect(sim.manualBPlays, 1);
    } finally {
      await p.f.state.returnToLegacyQueueBackend();
    }
  }, skip: !_enabled);

  test('straight play holds the first row after a determinate preload refusal',
      () async {
    final sim = _StraightWire()..refuseB = true;
    final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
    final state = p.f.state;
    final cues = state.snapshot.cues;
    await _waitStraight(
        () => sim.calls.contains('deckBAvailability'), sim.calls);
    sim.endA = true;
    await _waitStraight(
        () => state.timelinePositionMs == cues[0].timelineEnd.inMilliseconds,
        sim.calls);
    expect(state.snapshot.currentCueId, cues[0].cueId);
    expect(state.snapshot.cues[1].queueItemId, cues[1].queueItemId);
    expect(state.signedQueueTransportInUse, true);
    expect(
        sim.calls
            .where((m) => ['deckBStage', 'deckBPlay', 'close'].contains(m)),
        isEmpty);
    expect(p.f.plays, hasLength(1));
  }, skip: !_enabled);

  test(
      'straight play does not auto-start a paused duplicate after a manual veto',
      () async {
    final sim = _StraightWire();
    final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
    final state = p.f.state;
    final cues = state.snapshot.cues;
    await _waitStraight(
        () =>
            state.signedStraightPeer?.pausedAtStart == true &&
            sim.initialArmRead,
        sim.calls);
    // This request is refused on the ordinary vacant-A path, but its manual
    // intent already vetoed the automatic B target before checking vacancy.
    expect(
        await state.loadSignedQueuePrimary(cues[2].queueItemId,
            routeCurrent: _PairFixture.route,
            selectionCurrent: _PairFixture.route),
        isNull);
    sim.endA = true;
    await _waitStraight(
        () => state.timelinePositionMs == cues[0].timelineEnd.inMilliseconds,
        sim.calls);
    expect(state.snapshot.currentCueId, cues[0].cueId);
    expect(state.signedStraightPeer?.pausedAtStart, true);
    expect(sim.calls.where((m) => m == 'deckBPlay' || m == 'close'), isEmpty);
  }, skip: !_enabled);

  test('straight play refuses an endpoint without a natural tag', () async {
    final sim = _StraightWire();
    final p = await _PairFixture.create(binding, 'rate', wrap: sim.handle);
    final state = p.f.state;
    final first = state.snapshot.currentCueId;
    await _waitStraight(
        () =>
            state.signedStraightPeer?.pausedAtStart == true &&
            sim.initialArmRead,
        sim.calls);
    sim.untaggedA = true;
    await _waitStraight(
        () => !state.isPlaying && sim.untaggedReads >= 2, sim.calls);
    expect(state.snapshot.currentCueId, first);
    expect(state.signedStraightPeer?.pausedAtStart, true);
    expect(sim.calls.where((m) => m == 'deckBPlay' || m == 'close'), isEmpty);
  }, skip: !_enabled);

  testWidgets('mounted B READY arriving after A EOF cannot arm straight Play',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final sim = _StraightWire()..holdBReady = true;
    final p = (await tester.runAsync(() => _PairFixture.create(binding, 'rate',
        activate: false, wrap: sim.handle)))!;
    final state = p.f.state;
    await _mountQueue(tester, state);
    final [first, next, _] = state.snapshot.cues;
    try {
      await _routeFrames(tester);
      await tester.tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
      await _routeUntil(tester, () => sim.bReadyEntered.isCompleted);
      expect(state.signedStraightPeer?.isCurrent, isNot(true));
      expect(_rk('queue_dj_assignment_B_${next.queueItemId}'), findsNothing);
      sim.endA = true;
      sim.bReadyRelease.complete();
      await _routeUntil(
          tester,
          () =>
              sim.endedAReads >= 2 &&
              state.signedStraightPeer?.isCurrent == true);
      expect(_rk('queue_dj_assignment_B_${next.queueItemId}'), findsOneWidget);
      expect(state.signedStraightPeer?.pausedAtStart, true);
      expect(state.snapshot.currentCueId, first.cueId);
      expect(sim.initialArmRead, false);
      expect(sim.calls.where((m) => m == 'deckBPlay'), isEmpty);
    } finally {
      if (!sim.bReadyRelease.isCompleted) sim.bReadyRelease.complete();
      await tester.runAsync(state.returnToLegacyQueueBackend);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  }, skip: !_enabled);

  testWidgets('mounted held EOF is vetoed by explicit B Play', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final sim = _StraightWire();
    final p = (await tester.runAsync(() => _PairFixture.create(binding, 'rate',
        activate: false, wrap: sim.handle)))!;
    final state = p.f.state;
    await _mountQueue(tester, state);
    final [first, next, _] = state.snapshot.cues;
    final b = _rk('queue_dj_assignment_B_${next.queueItemId}');
    try {
      await _routeFrames(tester);
      await tester.tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
      await _routeUntil(
          tester, () => b.evaluate().isNotEmpty && sim.initialArmRead);
      sim.holdEnd = true;
      sim.endA = true;
      await _routeUntil(tester, () => sim.endEntered.isCompleted);
      final action = _rk('queue_dj_play_B');
      expect(action.hitTestable(), findsOneWidget);
      await tester.runAsync(() => tester.tap(action));
      expect(sim.calls.where((m) => m == 'deckBPlay'), isEmpty);
      sim.endRelease.complete();
      await _routeUntil(
          tester, () => find.byTooltip('Pause Deck B').evaluate().isNotEmpty);
      expect(sim.manualBPlays, 1);
      expect(sim.calls.where((m) => m == 'deckBPlay'), hasLength(1));
      expect(state.snapshot.currentCueId, first.cueId);
      expect(
          sim.calls.where((m) => m == 'primaryStage' || m == 'close'), isEmpty);
      expect(p.f.plays, hasLength(1));
      expect(tester.takeException(), isNull);
    } finally {
      if (!sim.endRelease.isCompleted) sim.endRelease.complete();
      await tester.runAsync(state.returnToLegacyQueueBackend);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  }, skip: !_enabled);

  for (final slot in ['A', 'B']) {
    for (final race in [
      'manual after admission',
      'manual after non-admission',
      'natural EOF',
      if (slot == 'A') 'stale tagged end count',
      if (slot == 'B') 'untagged endpoint carrying an end count',
      'positioned endpoint',
      'foreign traversal',
      'later frontier without Play receipt',
      'later frontier with foreign Play receipt',
      'Runner refill',
      'Runner refill to EOF',
    ]) {
      testWidgets('mounted auto Play $slot: $race', (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1440, 900);
        addTearDown(tester.view.reset);
        await loadFlightFonts(tester);
        final nativeWire = race.startsWith('Runner refill') ||
                race.startsWith('later frontier')
            ? _RecordedPlayRefill.load(slot, eof: race != 'Runner refill')
            : null;
        final sim = _StraightWire(nativeWire: nativeWire);
        final p = (await tester.runAsync(() => _PairFixture.create(
            binding, 'rate',
            activate: false, wrap: sim.handle)))!;
        final state = p.f.state;
        final isA = slot == 'A';
        if (isA) {
          // Keep A3 between occurrences so its EOF is visible on the signed
          // route, not immediately retired by ordinary tail handling.
          await tester.runAsync(() => state.enqueue({
                'id': 27,
                'title': 'Fourth',
                'duration': 6,
                'duration_ms': 6092
              }));
        }
        final [first, second, third] = state.snapshot.cues.take(3).toList();
        final incumbent = isA ? second : first;
        final successor = isA ? third : second;
        final playMethod = isA ? 'primaryAutoPlay' : 'deckBPlay';
        final pauseMethod = isA ? 'primaryPause' : 'deckBPause';
        Future<void> until(bool Function() done) =>
            tester.runAsync(() => _waitStraight(done, sim.calls));
        int playCount() => sim.calls.where((m) => m == playMethod).length;
        await _mountQueue(tester, state);
        try {
          await _routeFrames(tester);
          await tester.tap(_rk('queue_dj_view_switch'));
          await _routeFrames(tester);
          await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
          await until(() =>
              state.signedStraightPeer?.pausedAtStart == true &&
              sim.initialArmRead);
          if (isA) {
            sim.endA = true;
            await until(() =>
                state.signedStraightPrimary?.pausedAtStart == true &&
                sim.occupiedArmRead);
          }
          if (race == 'stale tagged end count') {
            // A fresh native standby starts with count zero. Seed a
            // parser-valid retained count to exercise the Play freshness
            // guard itself rather than failing untagged endpoint parsing.
            sim.primaryBaselineEndCount = 1;
            expect(await tester.runAsync(state.signedStraightPrimary!.refresh),
                true);
          }
          sim.raceSlot = slot;
          sim.race = race;
          if (isA) {
            sim.endB = true;
          } else {
            sim.endA = true;
          }
          await until(() => sim.raceEntered.isCompleted);
          expect(state.snapshot.currentCueId, incumbent.cueId);
          expect(playCount(), 1);
          final action = _rk('queue_dj_play_$slot');
          bool enabled() =>
              tester.widgetList<IconButton>(action).singleOrNull?.onPressed !=
              null;
          if (race.startsWith('manual')) {
            // Capture Play at the mounted control, before the held reply.
            await _routeUntil(tester,
                () => find.byTooltip('Play Deck $slot').evaluate().isNotEmpty);
            expect(action.hitTestable(), findsOneWidget);
            expect(enabled(), true);
            await tester.runAsync(() => tester.tap(action));
            await _routeUntil(tester, () => !enabled());
            expect(playCount(), 1);
            expect(sim.calls, isNot(contains(pauseMethod)));
            sim.raceRelease.complete();
            await _routeUntil(
                tester,
                () =>
                    enabled() &&
                    find.byTooltip('Pause Deck $slot').evaluate().isNotEmpty);
            final admitted = race == 'manual after admission';
            expect(state.snapshot.currentCueId,
                admitted ? successor.cueId : incumbent.cueId);
            expect(playCount(), admitted || isA ? 1 : 2);
            expect(sim.calls.where((m) => m == 'primaryPlay'),
                isA && !admitted ? hasLength(1) : isEmpty);
            expect(sim.manualBPlays, !isA && !admitted ? 1 : 0);
            expect(sim.calls, isNot(contains(pauseMethod)));
            await tester.runAsync(() => tester.tap(action));
            await _routeUntil(
                tester,
                () =>
                    enabled() &&
                    find.byTooltip('Play Deck $slot').evaluate().isNotEmpty);
            expect(sim.calls.where((m) => m == pauseMethod), hasLength(1));
          } else {
            sim.raceRelease.complete();
            if (race == 'Runner refill') {
              await until(() =>
                  state.snapshot.currentCueId == successor.cueId &&
                  state.isPlaying);
              expect(
                isA
                    ? state.signedStraightPrimary?.positionMs
                    : state.signedStraightPeer?.positionMs,
                nativeWire!.positionMs,
              );
            } else if (race == 'natural EOF' ||
                race == 'Runner refill to EOF') {
              await until(() =>
                  state.snapshot.currentCueId == successor.cueId &&
                  !state.isPlaying);
              expect(
                  isA
                      ? state.signedStraightPrimary?.positionMs
                      : state.signedStraightPeer?.positionMs,
                  6000);
            } else {
              await until(() => isA
                  ? state.signedStraightPrimary?.pausedAtStart == false
                  : state.signedStraightPeer?.isCurrent == false);
              expect(state.snapshot.currentCueId, incumbent.cueId);
            }
            expect(playCount(), 1);
            expect(sim.calls, isNot(contains(pauseMethod)));
          }
          expect(sim.calls.where((m) => m == 'deckBDetach' || m == 'close'),
              isEmpty);
          expect(p.f.plays, hasLength(1));
          expect(tester.takeException(), isNull);
        } finally {
          if (!sim.raceRelease.isCompleted) sim.raceRelease.complete();
          await tester.runAsync(state.returnToLegacyQueueBackend);
          await tester.pumpWidget(const SizedBox.shrink());
          debugDefaultTargetPlatformOverride = null;
        }
      }, skip: !_enabled);
    }
  }

  for (final handback in [false, true]) {
    testWidgets(
        handback
            ? 'saved playlist /queue: A1 B2 A3 B4, exact Continue and ordinary Next'
            : 'routed straight play alternates four exact rows and drains once',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final sim = _StraightWire();
      final playlist = PlaylistFixtureHttp(
          empty: false,
          name: 'Straight ferry',
          tracks: const {
            19: (title: 'Harbor', durationMs: _straightHarborWavMs),
            27: (title: 'Echo', durationMs: _straightEchoWavMs),
            32: (title: 'After B4', durationMs: _straightEchoWavMs),
          });
      playlist.ids.insertAll(2, [27, 27]);
      if (handback) {
        final previous = HttpOverrides.current;
        HttpOverrides.global = playlist;
        addTearDown(() => HttpOverrides.global = previous);
        FlutterSecureStorage.setMockInitialValues({});
      }
      final f = (await tester.runAsync(() async {
        if (!handback) {
          final p = await _PairFixture.create(binding, 'rate',
              activate: false, wrap: sim.handle);
          await p.f.state.enqueue({
            'id': 27,
            'title': 'Fourth',
            'duration': 6,
            'duration_ms': 6092
          });
          return p.f;
        }
        final f = await _Fixture.create(binding, startPlaying: false);
        f.paths.overrides
            .addAll({27: f.replacement.path, 32: f.replacement.path});
        await f.store.upsertEntry(f.entry(f.replacement, trackId: 27));
        await f.store.upsertEntry(f.entry(f.replacement, trackId: 32));
        final wire = _PairWire('rate', f.wire);
        binding.defaultBinaryMessenger.setMockMethodCallHandler(
            _channel, (call) => sim.handle(wire, call));
        return f;
      }))!;
      final state = f.state;
      final biometrics = _RouteBiometrics();
      final auth = AuthState(authService: biometrics);
      await auth.checkAuthStatus();
      expect(await auth.unlockWithBiometrics(), true);
      final router = await _mountQueue(tester, state,
          auth: auth, location: handback ? '/playlists/7' : '/queue');
      if (handback) {
        await _routeUntil(
            tester, () => find.text('Straight ferry').evaluate().isNotEmpty);
        await tester.runAsync(
            () => tester.tap(find.widgetWithText(FilledButton, 'Play')));
        await _routeUntil(
            tester, () => state.isPlaying && state.snapshot.cues.length == 5);
        expect(state.playbackContext?.id, '7');
        expect(state.playbackContext?.kind, PlaybackContextKind.playlist);
        expect(
          state.snapshot.cues.map((cue) => cue.sourceDuration.inMilliseconds),
          [_straightHarborWavMs, ...List.filled(4, _straightEchoWavMs)],
        );
        await tester.runAsync(f.seedRecordedGeneration);
        await tester.runAsync(() => tester.tap(find.byTooltip('Open queue')));
        await _routeUntil(
            tester,
            () =>
                router.routerDelegate.currentConfiguration.uri.path ==
                '/queue');
      }
      final cues = state.snapshot.cues;
      expect(cues.skip(1).take(3).map((cue) => cue.trackId).toSet(), {'27'});
      expect(cues.skip(1).take(3).map((cue) => cue.queueItemId).toSet(),
          hasLength(3));
      await _routeFrames(tester);
      await tester.tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
      Future<void> until(bool Function() done) => tester.runAsync(() async {
            final limit = Stopwatch()..start();
            while (!done()) {
              if (limit.elapsed > const Duration(seconds: 4)) {
                fail('straight route stalled: ${sim.calls}');
              }
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
          });
      try {
        await until(() =>
            state.signedStraightPeer?.pausedAtStart == true &&
            sim.initialArmRead);
        expect(state.signedStraightPeer?.queueItemId, cues[1].queueItemId);
        expect(state.snapshot.currentCueId, cues[0].cueId);
        sim.allowAJoin = false;
        sim.endA = true;
        await until(() => sim.heldAJoin);
        expect(state.snapshot.currentCueId, cues[1].cueId);
        expect(state.signedStraightPrimary, isNull);
        expect(sim.calls.where((m) => m == 'primaryAutoPlay'), isEmpty);
        sim.allowAJoin = true;
        await until(() =>
            state.signedStraightPrimary?.isCurrent == true &&
            sim.occupiedArmRead);
        expect(state.snapshot.currentCueId, cues[1].cueId);
        expect(state.signedStraightPrimary?.queueItemId, cues[2].queueItemId);
        expect(state.signedStraightPrimary?.playing, false);
        expect(state.isPlaying, true);
        TestGesture? staleFader;
        if (handback) {
          await _routeUntil(
              tester,
              () => _rk('queue_dj_assignment_A_${cues[2].queueItemId}')
                  .evaluate()
                  .isNotEmpty);
          final fader = tester.getRect(_rk('queue_dj_mix_track'));
          staleFader =
              await tester.startGesture(fader.centerRight - const Offset(1, 0));
        }
        sim.allowAPlayAck = false;
        sim.endB = true;
        await until(() => sim.heldAPlayAck);
        expect(state.snapshot.currentCueId, cues[1].cueId);
        expect(sim.calls.where((m) => m == 'deckBDetach'), isEmpty);
        sim.allowAPlayAck = true;
        await until(() => sim.calls.contains('deckBDetach'));
        expect(state.snapshot.currentCueId, cues[2].cueId);
        await _routeFrames(tester);
        expect(sim.calls.where((m) => m == 'deckBStage'), hasLength(1));
        expect(sim.calls.where((m) => m == 'deckBPlay'), hasLength(1));
        sim.allowBJoin = true;
        await until(() =>
            state.signedStraightPeer?.queueItemId == cues[3].queueItemId &&
            sim.reuseArmRead);
        expect(state.signedStraightPeer?.pausedAtStart, true);
        sim.endReplacement = true;
        await until(() => state.snapshot.currentCueId == cues[3].cueId);
        expect(state.isPlaying, true);
        expect(sim.calls.where((m) => m == 'deckBPlay'), hasLength(2));
        expect(sim.calls.where((m) => m == 'primaryAutoPlay'), hasLength(1));
        expect(sim.calls.where((m) => m == 'mixerSubmit' || m == 'close'),
            isEmpty);
        expect(f.plays, hasLength(1));
        if (handback) {
          await _routeUntil(
              tester,
              () =>
                  _rk('queue_dj_assignment_A_${cues[2].queueItemId}').evaluate().isNotEmpty &&
                  _rk('queue_dj_assignment_B_${cues[3].queueItemId}')
                      .evaluate()
                      .isNotEmpty &&
                  find.byTooltip('Pause Deck B').evaluate().isNotEmpty &&
                  state.signedQueueHasTone(
                      DesktopDjSlot.a, SignedQueueToneControl.filter) &&
                  state.signedQueueHasTone(
                      DesktopDjSlot.b, SignedQueueToneControl.filter));
          await tester.runAsync(staleFader!.up);
          await _routeFrames(tester);
          expect(sim.calls.where((m) => m == 'mixerSubmit'), isEmpty,
              reason: 'A contact captured with B2 must not rebind to B4');
          await _routeCapture(tester, 'straight-play-A3-B4');
          final next = cues[4];
          // The existing typed selector requires settled B-only master gain.
          // Straight play never changes that mix; this is a deliberate control.
          final fader = tester.getRect(_rk('queue_dj_mix_track'));
          await tester.runAsync(
              () => tester.tapAt(fader.centerRight - const Offset(1, 0)));
          await _routeUntil(
              tester,
              () => find
                  .text('Crossfader • 100% B applied')
                  .evaluate()
                  .isNotEmpty);
          expect(sim.calls.where((m) => m == 'mixerSubmit'), hasLength(1));
          final button = _rk('queue_dj_continue');
          await _routeUntil(
              tester,
              () =>
                  button.evaluate().isNotEmpty &&
                  tester.widget<FilledButton>(button).onPressed != null);
          await tester.runAsync(() => tester.tap(button));
          await _routeUntil(tester, () => sim.continueEntered.isCompleted);
          expect(state.snapshot.currentCueId, cues[3].cueId);
          expect(f.plays, hasLength(1));
          expect(sim.calls.where((m) => m == 'deckBDetach'), hasLength(1));
          sim.continueRelease.complete();
          await _routeUntil(tester,
              () => _rk('soundq_desktop_transport').evaluate().isNotEmpty);
          expect(sim.calls.where((m) => m == 'primaryContinue'), hasLength(1));
          expect(sim.calls.where((m) => m == 'close' || m == 'park'), isEmpty);
          expect(state.snapshot.currentCueId, cues[3].cueId);
          expect(state.position.inMilliseconds, 12);
          expect(f.plays, [
            (source: f.old.uri, at: 0),
            (source: f.replacement.uri, at: 12)
          ]);
          final wireBeforeNext = List.of(sim.calls);
          await tester.runAsync(() => tester.tap(find.byTooltip('Next')));
          await _routeUntil(
              tester,
              () =>
                  state.snapshot.currentCueId == next.cueId &&
                  f.plays.length == 3);
          expect(f.plays.last, (source: f.replacement.uri, at: 0));
          expect(sim.calls, wireBeforeNext);
          expect(playlist.ids, [19, 27, 27, 27, 32]);
        } else {
          sim.endLast = true;
          await until(() =>
              state.snapshot.continuationDisposition ==
              ContinuationDisposition.completed);
          expect(sim.calls.where((m) => m == 'close'), hasLength(1));
        }
        expect(state.signedQueueTransportInUse, false);
        expect(state.snapshot.cues.map((cue) => cue.queueItemId),
            cues.map((cue) => cue.queueItemId));
      } finally {
        sim.allowAJoin = sim.allowAPlayAck = true;
        if (!sim.continueRelease.isCompleted) sim.continueRelease.complete();
        await tester.runAsync(state.returnToLegacyQueueBackend);
        await tester.pumpWidget(const SizedBox.shrink());
        await _routeFrames(tester);
        debugDefaultTargetPlatformOverride = null;
      }
    }, skip: !_enabled);
  }
}

Future<void> _waitStraight(bool Function() done, List<String> calls) async {
  final limit = Stopwatch()..start();
  while (!done()) {
    if (limit.elapsed > const Duration(seconds: 4)) {
      fail('straight route stalled: $calls');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<Object?> _fromRecording(_PairWire wire, MethodCall call) {
  final args = Map<Object?, Object?>.of(call.arguments as Map);
  if (call.method == 'deckBPlay') expect(args.remove('straightPlay'), true);
  return wire.handle(MethodCall(call.method, args));
}

// Continue the established mounted fixture with Runner's unchanged admission
// and first cursor. Only the earlier tape is adapted to the test lease token.
final class _RecordedPlayRefill {
  _RecordedPlayRefill(this.request, this.admission, this.cursor);
  final Map<String, dynamic> request, admission, cursor;
  String get token => request['token'] as String;
  int get positionMs =>
      ((cursor['sourceFrame'] as num) * 1000 / (cursor['sourceRateHz'] as int))
          .floor();

  static _RecordedPlayRefill load(String slot, {required bool eof}) {
    final suffix = eof ? '-eof' : '';
    final file = File(
        'test/fixtures/signed_queue_play_refill/${slot.toLowerCase()}$suffix.json');
    final wire = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    final cursor = wire['cursor'] as Map<String, dynamic>;
    // JSON omits the type marker for exact Double frames; the channel keeps it.
    cursor['sourceFrame'] = (cursor['sourceFrame'] as num).toDouble();
    final admission = wire['admitted'] as Map<String, dynamic>;
    expectSync(
        wire['activation'], containsPair('straightPlayWithReceipt', true));
    expectSync(cursor['appliedPlaySequence'], admission['sequence']);
    expectSync(
        cursor['structuralSequence'], greaterThan(admission['sequence']));
    expectSync(cursor['eof'], eof);
    return _RecordedPlayRefill(
        wire['request'] as Map<String, dynamic>, admission, cursor);
  }
}

// Keep the released Runner recording for activation and the first B assignment.
// Supply only the new cursor/receipt schedule at the mocked channel boundary.
final class _StraightWire {
  _StraightWire({this.nativeWire});
  final _RecordedPlayRefill? nativeWire;
  final calls = <String>[];
  bool holdEnd = false, holdBReady = false, legacyCapability = false;
  bool allowAJoin = true, allowAPlayAck = true;
  bool heldAJoin = false, heldAPlayAck = false;
  int endedAReads = 0;
  final bReadyEntered = Completer<void>(), bReadyRelease = Completer<void>();
  int manualBPlays = 0, firstBPlays = 0;
  final endEntered = Completer<void>(), endRelease = Completer<void>();
  bool endA = false, endB = false, endReplacement = false, endLast = false;
  bool initialArmRead = false, occupiedArmRead = false, reuseArmRead = false;
  bool refuseB = false, untaggedA = false, blockA = false;
  bool? liveAAtPreloadFrontier;
  String? firstBStage;
  final stageGenerations = <int>[];
  final firstStageEntered = Completer<void>(),
      firstStageRelease = Completer<void>();
  int afterStageLiveReads = 0, unreadyReads = 0, primaryBaselineEndCount = 0;
  int? jogTraversal;
  double? jogFrame;
  bool jogActive = false;
  int jogReads = 0;
  int untaggedReads = 0;
  bool allowBJoin = false, _replaced = false, _committedA = false;
  bool _detach = false, _joined = false, _stagedNewB = false;
  bool _committedNewB = false, _newBPlaying = false;
  int frontier = 0, _assignmentA = 0, _assignmentB = 0;
  int _playA = 0, _playB = 0, _playNewB = 0, mixSequence = 0;
  bool bOnly = false;
  String? raceSlot, race, exitUnready;
  final raceEntered = Completer<void>(), raceRelease = Completer<void>();
  bool _autoAdmitted = false, _paused = false;

  Future<Object?> _raceSubmit(Map<Object?, Object?> reply) async {
    _autoAdmitted = true;
    if (race!.startsWith('manual')) {
      raceEntered.complete();
      await raceRelease.future;
      ++frontier; // A file window settled while the admitted reply was held.
    }
    return nativeWire?.admission ?? reply;
  }

  Future<Map<Object?, Object?>> _raceRead(Map<Object?, Object?> cursor) async {
    if (race!.startsWith('manual')) {
      return _paused
          ? {...cursor, 'playing': false, 'rendererPlaying': false}
          : cursor;
    }
    if (!raceEntered.isCompleted) raceEntered.complete();
    if (race == 'unready receipt') {
      if (!raceRelease.isCompleted) {
        unreadyReads++;
        return {...cursor, 'ready': false};
      }
      return switch (exitUnready) {
        'terminal' => {..._end(cursor), 'ready': false},
        'foreign receipt' => {
            ...cursor,
            'structuralSequence': frontier + 1,
            'appliedPlaySequence': frontier + 1,
          },
        _ => cursor,
      };
    }
    await raceRelease.future;
    if (nativeWire case final wire?) {
      return switch (race) {
        'later frontier without Play receipt' => {...wire.cursor}
          ..remove('appliedPlaySequence'),
        'later frontier with foreign Play receipt' => {
            ...wire.cursor,
            'appliedPlaySequence': wire.cursor['structuralSequence'],
          },
        _ => wire.cursor,
      };
    }
    final end = _end(cursor);
    return switch (race) {
      'untagged endpoint carrying an end count' => {...end, 'eof': false},
      'positioned endpoint' => {...end, 'eof': false, 'naturalEndCount': 0},
      'foreign traversal' => {...end, 'traversalRevision': frontier},
      _ => end,
    };
  }

  final continueEntered = Completer<void>(),
      continueRelease = Completer<void>();

  Future<Object?> handle(_PairWire wire, MethodCall call) async {
    final captured = nativeWire;
    if (captured == null) {
      final args = Map<Object?, Object?>.of(call.arguments as Map);
      if (firstBStage != null && call.method.startsWith('deckB')) {
        final generation = args['generation'];
        if (call.method == 'deckBStage') {
          stageGenerations.add(generation as int);
          if (stageGenerations.length == 1) {
            calls.add(call.method);
            firstStageEntered.complete();
            await firstStageRelease.future;
            if (firstBStage == 'uncertain') {
              throw PlatformException(code: 'unknown_stage_reply');
            }
            return {
              ...args,
              'status': 'pending',
              if (firstBStage == 'contradictory') 'sequence': 4,
            };
          }
        }
        if (generation == 7) {
          if (call.method == 'deckBAvailability') {
            calls.add(call.method);
            return {...args, 'status': 'available'};
          }
          // The retired unadmitted ticket is not the recorded assignment.
          // Adapt only its successor generation at this channel boundary.
          args['generation'] = 6;
          final reply = await _handle(wire, MethodCall(call.method, args));
          if (reply is Map && reply['generation'] == 6) {
            return {...reply, 'generation': generation};
          }
          return reply;
        }
      }
      return _handle(wire, call);
    }
    final tapeToken = wire.rows['1']['reply']['token'];
    final args = Map<Object?, Object?>.of(call.arguments as Map);
    if ((raceSlot == 'A' && call.method == 'primaryAutoPlay') ||
        (raceSlot == 'B' && call.method == 'deckBPlay')) {
      expectSync(args, captured.request);
    }
    if (args['token'] == captured.token) args['token'] = tapeToken;
    final value = await _handle(wire, MethodCall(call.method, args));
    if (value is Map && value['token'] == tapeToken) {
      return {...value, 'token': captured.token};
    }
    return value;
  }

  Future<Object?> _handle(_PairWire wire, MethodCall call) async {
    final m = call.method;
    final args = Map<Object?, Object?>.of(call.arguments as Map);
    calls.add(m);
    switch (m) {
      case 'park':
        return {};
      case 'close':
        return {'token': args['token'], 'drained': true};
      case 'activate':
        final reply = Map<String, dynamic>.from(await wire.handle(call) as Map);
        return {
          ...reply,
          if (legacyCapability)
            'straightPlay': true
          else
            'straightPlayWithReceipt': true,
        };
      case 'snapshot':
        final ended = endA;
        final b = wire._peerCursor;
        if (b != null && b['status'] == 'cursor') {
          frontier = max(frontier, b['structuralSequence'] as int);
          if (!ended) initialArmRead = true;
        }
        final value = Map<Object?, Object?>.of(await wire.handle(call) as Map);
        if (untaggedA) {
          untaggedReads++;
          return {..._end(value), 'eof': false, 'naturalEndCount': 0};
        }
        if (!ended) {
          if (firstStageRelease.isCompleted) afterStageLiveReads++;
          return {
            ...value,
            'structuralSequence': liveAAtPreloadFrontier == false
                ? value['structuralSequence']
                : max(frontier, value['structuralSequence'] as int)
          };
        }
        if (holdEnd && !endEntered.isCompleted) {
          endEntered.complete();
          await endRelease.future;
        }
        endedAReads++;
        return _end(value);
      case 'mixerState':
        // Mounted strip discovery advances the pair revision. An in-flight
        // live read from before discovery cannot arm the next crossing.
        if (!endA) initialArmRead = false;
        if (!endB) occupiedArmRead = false;
        if (!endReplacement) reuseArmRead = false;
        return {
          'token': args['token'],
          'status': 'ready',
          'outputEpoch': 1,
          'slotA': _replaced
              ? {'sourceId': 27, 'generation': 7}
              : {'sourceId': 19, 'generation': 5},
          'slotB': _committedNewB
              ? {'sourceId': 27, 'generation': 8}
              : _detach
                  ? {'sourceId': 0, 'generation': 0}
                  : {'sourceId': 27, 'generation': 6},
        };
      case 'mixerSubmit':
        expectSync(args, containsPair('operation', 'crossfader'));
        expectSync(args, containsPair('value', 1.0));
        expectSync(args['slotA'], {'sourceId': 27, 'generation': 7});
        expectSync(args['slotB'], {'sourceId': 27, 'generation': 8});
        mixSequence = ++frontier;
        return {
          'token': args['token'],
          'status': 'submitted',
          'outputEpoch': 1,
          'sequence': mixSequence
        };
      case 'mixerObserve':
        expectSync(args, containsPair('sequence', mixSequence));
        bOnly = true;
        return {
          ...args,
          'status': 'applied',
          'structuralSequence': mixSequence
        };
      case 'primaryContinue' when jogTraversal != null:
        expectSync(args, containsPair('peerGeneration', 6));
        expectSync(args, containsPair('peerTraversal', jogTraversal));
        continueEntered.complete();
        await continueRelease.future;
        return {'token': args['token'], 'drained': true};
      case 'primaryContinue':
        expectSync(bOnly, true,
            reason: 'Only the existing settled master selector may choose B');
        expectSync(args, containsPair('generation', 7));
        expectSync(args, containsPair('peerGeneration', 8));
        expectSync(args, containsPair('primaryTraversal', _assignmentA));
        expectSync(args, containsPair('peerTraversal', _assignmentB));
        continueEntered.complete();
        await continueRelease.future;
        return {
          'token': args['token'],
          'drained': true,
          'terminal': {
            'schema': 1,
            'outputEpoch': 1,
            'structuralSequence': frontier,
            'renderedFrames': 900000,
            'onAir': 'B',
            'slotA': {
              'sourceId': 27,
              'generation': 7,
              'sourceRateHz': 24000,
              'traversalRevision': _assignmentA,
              'sourceFrame': 144000.0,
              'playing': false
            },
            'slotB': {
              'sourceId': 27,
              'generation': 8,
              'sourceRateHz': 24000,
              'traversalRevision': _assignmentB,
              'sourceFrame': 288.0,
              'playing': true
            },
          }
        };
      case 'primaryAvailability':
        return {
          'token': args['token'],
          'status': blockA || _newBPlaying ? 'unavailable' : 'available'
        };
      case 'primaryStage':
        expect(args['peerSourceId'], 27);
        expect(args['peerGeneration'], 6);
        expect(args['peerPlaying'], true);
        expect(args['sourceId'], 27);
        expect(args['generation'], 7);
        expect(args['peerRevision'], 5);
        return {...args, 'status': 'staged'};
      case 'primaryCommit':
        _committedA = true;
        _assignmentA = ++frontier;
        return {...args, 'status': 'submitted', 'sequence': _assignmentA};
      case 'primaryObserve':
        if (!_committedA) {
          return {
            ...args,
            'status': 'primed',
            'sourceRateHz': 24000,
            'sourceFrames': 144000
          };
        }
        _replaced = true;
        if (!allowAJoin) heldAJoin = true;
        return {
          ...args,
          ..._cursor(_assignmentA, 0, false),
          'status': 'ready',
          'sequence': _assignmentA,
          'outgoingDrained': allowAJoin,
          // Keep the synthetic READY prelude earlier than the captured A cursor.
          if (nativeWire != null) 'renderedFrames': 10000,
        };
      case 'primaryAutoPlay':
        expect(endB, true);
        expect(args['traversalRevision'], _assignmentA);
        if (raceSlot == 'A' && race == 'manual after non-admission') {
          raceEntered.complete();
          await raceRelease.future;
          return {...args, 'status': 'pending'};
        }
        _playA = ++frontier;
        final submitted = {...args, 'status': 'submitted', 'sequence': _playA};
        return raceSlot == 'A' ? _raceSubmit(submitted) : submitted;
      case 'primaryPlay' when raceSlot == 'A':
        expect(race, 'manual after non-admission');
        _playA = ++frontier;
        return {...args, ..._cursor(_assignmentA, 5, true)};
      case 'primaryPause' when raceSlot == 'A':
        _paused = true;
        ++frontier;
        return {...args, ..._cursor(_assignmentA, 5, false)};
      case 'primarySnapshot' when jogTraversal != null:
        return _end(Map<Object?, Object?>.of(await wire
            .handle(MethodCall('snapshot', {'token': args['token']})) as Map));
      case 'primarySnapshot':
        final playing = _playA != 0 && allowAPlayAck;
        if (_playA != 0 && !allowAPlayAck) heldAPlayAck = true;
        final cursor = <Object?, Object?>{
          ...args,
          ..._cursor(_assignmentA, playing ? 5 : 0, playing),
          if (!allowAPlayAck) 'structuralSequence': _assignmentA,
          if (playing) 'appliedPlaySequence': _playA,
          'naturalEndCount': primaryBaselineEndCount,
        };
        if (_committedNewB && !endReplacement) reuseArmRead = true;
        if (raceSlot == 'A' && _autoAdmitted) return _raceRead(cursor);
        return endReplacement ? _end(cursor) : cursor;
      case 'deckBDetach':
        expect(_playA, greaterThan(0));
        expect(args['generation'], 6);
        _detach = true;
        return {...args, 'status': 'submitted', 'sequence': ++frontier};
      case 'deckBAvailability':
        if (refuseB) return {...args, 'status': 'unavailable'};
        if (args['generation'] == 8) return {...args, 'status': 'available'};
      case 'deckBStage':
        if (args['generation'] == 8) {
          expect(_joined, true);
          _stagedNewB = true;
          return {...args, 'status': 'staged'};
        }
      case 'deckBCommit':
        if (_stagedNewB) {
          _committedNewB = true;
          _assignmentB = ++frontier;
          return {...args, 'status': 'submitted', 'sequence': _assignmentB};
        }
      case 'deckBPause' when raceSlot == 'B':
        _paused = true;
        return {...args, 'status': 'submitted', 'sequence': ++frontier};
      case 'deckBPlay':
        if (raceSlot == 'B' &&
            args['straightPlay'] == true &&
            race == 'manual after non-admission') {
          raceEntered.complete();
          await raceRelease.future;
          return {...args, 'status': 'pending'};
        }
        if (_stagedNewB) {
          expectSync(args, containsPair('generation', 8));
          expectSync(args, containsPair('traversalRevision', _assignmentB));
          expectSync(args, containsPair('straightPlay', true));
          _newBPlaying = true;
          _playNewB = ++frontier;
          return {...args, 'status': 'submitted', 'sequence': _playNewB};
        }
        if (!args.containsKey('straightPlay')) {
          manualBPlays++;
          firstBPlays++;
          final value = await wire.handle(call);
          frontier = (value as Map)['sequence'] as int;
          return value;
        }
      case 'deckBObserve':
        if (_detach && args['generation'] == 6) {
          if (!allowBJoin) {
            return {...args, 'status': 'draining', 'sequence': frontier};
          }
          _joined = true;
          return {...args, 'status': 'drained'};
        }
        if (_stagedNewB) {
          if (!_committedNewB) {
            return {
              ...args,
              'status': 'primed',
              'sourceRateHz': 24000,
              'sourceFrames': 144000
            };
          }
          final cursor = <Object?, Object?>{
            ...args,
            ..._cursor(_assignmentB, _newBPlaying ? 7 : 0, _newBPlaying),
            if (_newBPlaying) 'appliedPlaySequence': _playNewB,
          };
          return endLast ? _end(cursor) : cursor;
        }
        final cached = wire._peerCursor;
        if (cached != null && firstBPlays == 0) {
          if (holdBReady &&
              cached['status'] == 'cursor' &&
              !bReadyEntered.isCompleted) {
            bReadyEntered.complete();
            await bReadyRelease.future;
          }
          return cached;
        }
        if (cached != null && cached['playing'] == true) {
          if (_replaced && !endB) occupiedArmRead = true;
          final cursor = <Object?, Object?>{
            ...cached,
            'primaryPeerRevision': 5,
            'structuralSequence': frontier,
            if (_playB != 0) 'appliedPlaySequence': _playB,
          };
          if (jogFrame != null) {
            if (jogTraversal != null) jogReads++;
            return {
              ...cursor,
              'sourceFrame': jogFrame,
              'renderedFrames': 200000 + frontier + jogReads,
              if (jogTraversal != null) ...{
                'straightPlayVetoed': true,
                'traversalRevision': jogTraversal,
                'inGesture': jogActive,
              }
            };
          }
          if (raceSlot == 'B' && _autoAdmitted) return _raceRead(cursor);
          if (raceSlot == 'B' && _paused) return {...cursor, 'playing': false};
          return endB ? _end(cursor) : cursor;
        }
    }
    final value = await _fromRecording(wire, call);
    if (m == 'deckBPlay') {
      final reply = Map<Object?, Object?>.of(value as Map);
      _playB = frontier = reply['sequence'] as int;
      firstBPlays++;
      if (raceSlot == 'B') return _raceSubmit(reply);
    }
    if (m == 'deckBObserve' &&
        _playB != 0 &&
        value is Map &&
        value['status'] == 'cursor') {
      final cursor = {...value, 'appliedPlaySequence': _playB};
      return raceSlot == 'B' && _autoAdmitted ? _raceRead(cursor) : cursor;
    }
    if (m == 'deckBObserve' &&
        holdBReady &&
        value is Map &&
        value['status'] == 'cursor' &&
        !bReadyEntered.isCompleted) {
      bReadyEntered.complete();
      await bReadyRelease.future;
    }
    return value;
  }

  Map<String, Object> _cursor(int assignment, double frame, bool playing) => {
        'status': 'cursor',
        'sourceRateHz': 24000,
        'sourceFrames': 144000,
        'sourceFrame': frame,
        'assignmentSequence': assignment,
        'traversalRevision': assignment,
        'structuralSequence': frontier,
        'renderedFrames': 200000 + frontier,
        'outputEpoch': 1,
        'ready': true,
        'playing': playing,
        'rendererPlaying': playing,
        'missingPcm': false,
        'inGesture': false,
        'eof': false,
        'naturalEndCount': 0,
      };

  Map<Object?, Object?> _end(Map<Object?, Object?> sample) => {
        ...sample,
        'sourceFrame': (sample['sourceFrames'] as int).toDouble(),
        'structuralSequence':
            max(frontier, sample['structuralSequence'] as int),
        'renderedFrames': (sample['renderedFrames'] as int) + 200000,
        'playing': false,
        'rendererPlaying': false,
        'eof': true,
        'naturalEndCount': 1,
      };
}
