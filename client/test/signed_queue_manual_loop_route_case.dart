part of 'signed_queue_core_test.dart';

void _manualLoopRouteCase(TestWidgetsFlutterBinding binding) {
  testWidgets(
      'mounted Queue DJ manual loops both decks: pointer, FLX4 and exact ACK',
      (tester) async {
    _retirementContactViewport(tester);
    await loadFlightFonts(tester);
    const ids = {
      'A': {'sourceId': 19, 'generation': 5},
      'B': {'sourceId': 27, 'generation': 6}
    };
    final rev = {'A': 2, 'B': 4};
    final submitted = <Map<String, dynamic>>[];
    final seq = <String, int>{};
    final reads = <String, int>{};
    var serial = 41;
    var bReady = false, exact = true, lose = false;
    var resolvingReads = 0, allowResolve = false, dropBeforeAdmission = false;
    final absent = Completer<void>();
    var exactAbsenceEntered = false;
    Map<String, Object>? offer;
    Map<String, dynamic>? bCursor;
    Completer<void>? peerPoll;
    var stalledReads = 0, discoveredB = -1;
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'b', activate: false,
            wrap: (wire, call) async {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final slot = args['slot'];
          final envelope = {'slot': slot, 'token': args['token']};
          if (args.containsKey('flx4Intent') && call.method != 'loopSubmit') {
            fail('Loop contact escaped to ${call.method}');
          }
          switch (call.method) {
            case 'flx4RouteAuthority':
              return null;
            case 'flx4Input':
              final e = offer;
              offer = null;
              return {
                'token': args['token'],
                'status': e == null ? 'idle' : 'intent',
                ...?e
              };
            case 'close':
            case 'park':
              return {
                'token': args['token'],
                'drained': call.method == 'close'
              };
            case 'loopState':
              if (slot == 'B' && bReady) discoveredB = rev['B']!;
              return slot == 'B' && !bReady
                  ? {...envelope, 'status': 'pending'}
                  : {
                      ...envelope,
                      'status': 'ready',
                      'outputEpoch': 1,
                      ...ids[slot]!,
                      'traversalRevision': rev[slot]
                    };
            case 'loopSubmit':
              submitted.add(args);
              if (dropBeforeAdmission) {
                throw PlatformException(code: 'lost_before_admission');
              }
              seq[slot as String] = ++serial;
              if (lose) {
                rev[slot] = serial;
                throw PlatformException(code: 'lost_submit_reply');
              }
              return {
                ...envelope,
                ...ids[slot]!,
                'status': 'submitted',
                'outputEpoch': 1,
                'commandTraversalRevision': args['traversalRevision'],
                'sequence': serial,
                'operation': args['operation']
              };
            case 'loopObserve':
              final op = args['operation'], s = seq[slot]!;
              final original =
                  Map.of(submitted.lastWhere((v) => v['slot'] == slot))
                    ..remove('flx4Intent');
              if ((lose || dropBeforeAdmission) &&
                  !args.containsKey('sequence')) {
                expectSync(args, original);
                expectSync(args['loopRequest'], isA<int>());
                resolvingReads++;
                if (!allowResolve && resolvingReads.isOdd) {
                  return {...envelope, 'status': 'pending'};
                }
                if (dropBeforeAdmission && allowResolve) {
                  exactAbsenceEntered = true;
                  await absent.future;
                }
                return {
                  ...envelope,
                  ...ids[slot]!,
                  'status': dropBeforeAdmission || !allowResolve
                      ? 'not_submitted'
                      : 'submitted',
                  'loopRequest': args['loopRequest'] + (allowResolve ? 0 : 1),
                  'outputEpoch': 1,
                  'commandTraversalRevision': args['traversalRevision'],
                  if (allowResolve && !dropBeforeAdmission) 'sequence': s,
                  'operation': op,
                };
              }
              expectSync(args, {...original, 'sequence': s});
              reads[slot as String] = s;
              return {
                ...envelope,
                ...ids[slot]!,
                'status': 'applied',
                'outputEpoch': 1,
                'commandTraversalRevision': args['traversalRevision'],
                'traversalRevision':
                    op == 'out' ? s : args['traversalRevision'],
                'operation': op,
                'sequence': exact ? s : s - 1,
                'structuralSequence': s + 1,
                'loopInFrame': op == 'exit' ? -1.0 : 42.5,
                'loopOutFrame': op == 'out' ? 121.0 : -1.0
              };
          }
          Map<String, dynamic> cursor(Map<String, dynamic> old, String side) =>
              {
                ...old,
                'traversalRevision': rev[side],
                'structuralSequence': 1000,
                'renderedFrames': 2000
              };
          if (call.method == 'deckBObserve' && bCursor != null) {
            final barrier = peerPoll;
            if (barrier != null) {
              stalledReads++;
              await barrier.future;
            }
            return cursor(bCursor!, 'B');
          }
          final reply = await wire.handle(call);
          if (call.method == 'activate') {
            return {
              ...reply as Map,
              'manualLoopVersion': 1,
              'flx4BasicInput': true
            };
          }
          if (call.method == 'snapshot') {
            return cursor(Map<String, dynamic>.from(reply as Map), 'A');
          }
          if (call.method == 'deckBObserve' &&
              reply is Map<String, dynamic> &&
              reply['status'] == 'cursor') {
            bCursor = reply;
          }
          return reply;
        })))!;
    final state = fixture.f.state;
    Finder button(String side, String op) => _rk('queue_dj_loop_${side}_$op');
    bool enabled(String side, String op) =>
        button(side, op).evaluate().isNotEmpty &&
        tester.widget<OutlinedButton>(button(side, op)).onPressed != null;
    Future<void> press(String side, String op, bool physical,
        {int? traversal, int? markSequence}) async {
      if (!physical) {
        await tester.tap(button(side, op));
        return;
      }
      offer = {
        'slot': side,
        'slot$side': ids[side]!,
        'outputEpoch': 1,
        'intent': '$side-$op',
        'operation': op,
        'loopMarkSequence': markSequence ?? seq[side] ?? 0,
        'traversalRevision': traversal ?? rev[side]!
      };
      await _routeUntil(tester, () => offer == null);
    }

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    try {
      await _mountQueue(tester, state);
      await _retirementContactOpenPair(tester, fixture);
      await _routeUntil(tester, () => enabled('A', 'in'));
      expect(enabled('B', 'in'), false);
      bReady = true;
      await _routeUntil(tester, () => enabled('B', 'in'));
      // A changed traversal in that held read cannot borrow this down edge.
      final refused = peerPoll = Completer<void>();
      try {
        await _routeUntil(tester, () => stalledReads > 0);
        await _routeFrames(tester);
        await press('B', 'in', false);
        expect(submitted, isEmpty);
        rev['B'] = 5;
      } finally {
        peerPoll = null;
        refused.complete();
      }
      await _routeUntil(tester, () => discoveredB == 5 && enabled('B', 'in'));
      expect(submitted, isEmpty);
      for (final physical in [false, true]) {
        for (final side in ['A', 'B']) {
          final base = submitted.length, prior = rev[side];
          expect(enabled(side, 'four'), false);
          await press(side, 'exit',
              true); // unshifted 4 BEAT/EXIT cannot start an idle loop
          await press(side, 'in', true, traversal: 999);
          expect(submitted, hasLength(base));
          final stale =
              tester.widget<OutlinedButton>(button(side, 'in')).onPressed!;
          if (side == 'B' && !physical) {
            // Hold its ordinary passive cursor refresh while the current IN
            // control is pressed. Capture the existing key, never a new one.
            stalledReads = 0;
            final barrier = peerPoll = Completer<void>();
            try {
              await _routeUntil(tester, () => stalledReads > 0);
              await _routeFrames(tester);
              await press(side, 'in', false);
              expect(submitted, hasLength(base));
            } finally {
              peerPoll = null;
              barrier.complete();
            }
          } else {
            await press(side, 'in', physical);
          }
          await _routeUntil(tester, () => enabled(side, 'out'));
          // Delayed down from before IN: same traversal, different marks.
          // Both OUT and re-mark IN would be actionable against the new state.
          for (final op in ['out', 'in']) {
            await press(side, op, true, markSequence: 0);
            await _routeFrames(tester);
            expect(submitted, hasLength(base + 1));
          }
          exact = false;
          await press(side, 'out', physical);
          await _routeUntil(tester,
              () => submitted.length == base + 2 && reads[side] == seq[side]);
          // Neither an old receipt behind a higher frontier nor cursor alone is an ACK.
          if (physical) rev[side] = seq[side]!;
          await _routeFrames(tester);
          expect(enabled(side, 'exit'), false);
          exact = true;
          await _routeFrames(tester);
          if (!physical) {
            expect(enabled(side, 'exit'), false);
            rev[side] = seq[side]!;
          }
          await _routeUntil(tester, () => enabled(side, 'exit'));
          stale();
          await press(side, 'exit', physical);
          await _routeUntil(tester, () => enabled(side, 'in'));
          expect(
              submitted.skip(base).map((e) => (
                    e['operation'],
                    e['slot'],
                    e['sourceId'],
                    e['generation'],
                    e['traversalRevision'],
                    e['flx4Intent']
                  )),
              [
                for (final op in ['in', 'out', 'exit'])
                  (
                    op,
                    side,
                    ids[side]!['sourceId'],
                    ids[side]!['generation'],
                    op == 'exit' ? rev[side] : prior,
                    physical ? '$side-$op' : null
                  )
              ]);
        }
      }
      await press('A', 'in', false);
      await _routeUntil(tester, () => enabled('A', 'out'));
      lose = true;
      await press('A', 'out', false);
      await _routeUntil(tester, () => submitted.length == 14);
      await _routeFrames(tester);
      await press('A', 'in', true);
      expect(enabled('A', 'in'), false,
          reason: 'unknown ticket cannot be rearmed by newer traversal');
      expect(enabled('B', 'in'), true);
      await _routeUntil(tester, () => resolvingReads >= 2);
      expect(enabled('A', 'exit'), false);
      expect(submitted, hasLength(14));
      allowResolve = true;
      await _routeUntil(tester, () => enabled('A', 'exit'));
      lose = false;
      await press('A', 'exit', false);
      await _routeUntil(tester, () => enabled('A', 'in'));
      expect(submitted, hasLength(15));
      expect(submitted.last['operation'], 'exit');
      dropBeforeAdmission = true;
      allowResolve = false;
      resolvingReads = 0;
      await press('A', 'in', false);
      try {
        // A pending observation and a foreign request's absence do not rearm IN.
        await _routeUntil(tester, () => resolvingReads >= 2);
        expect(enabled('A', 'in'), false);
        allowResolve = true;
        await _routeUntil(tester, () => exactAbsenceEntered);
        expect(enabled('A', 'in'), false);
        expect(submitted, hasLength(16));
      } finally {
        absent.complete();
      }
      await _routeUntil(tester, () => enabled('A', 'in'));
      expect(enabled('A', 'out'), false,
          reason: 'confirmed nonadmission did not create a mark');
      dropBeforeAdmission = false;
      final missed = submitted.last['loopRequest'];
      await press('A', 'in', false);
      await _routeUntil(tester, () => enabled('A', 'out'));
      expect(submitted.last['loopRequest'], greaterThan(missed as int));
      expect(fixture.wire.count('seek'), 0);
      expect(tester.takeException(), isNull);
    } finally {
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
