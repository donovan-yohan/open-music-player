part of 'signed_queue_core_test.dart';

void _hotCueRouteCase(TestWidgetsFlutterBinding binding) {
  _hotCueFaderRouteCase(binding);
  for (final scenario in [
    'ordinary controls',
    'after B jog',
    'after B EOF',
    'evicted recall',
    'retire held preparation',
    'supersede held preparation'
  ]) {
    testWidgets('mounted Queue DJ Hot Cue pads: $scenario', (tester) async {
      _retirementContactViewport(tester);
      await loadFlightFonts(tester);
      const identities = {
        'A': {'sourceId': 19, 'generation': 5},
        'B': {'sourceId': 27, 'generation': 6},
      };
      final traversals = {'A': 2, 'B': 4};
      final frames = {'A': 103.25, 'B': 203.5};
      final submissions = <Map<String, dynamic>>[];
      final prepares = <Map<String, dynamic>>[];
      final commits = <Map<String, dynamic>>[];
      final cancels = <Map<String, dynamic>>[];
      final privateReady = Completer<void>();
      final supersede = scenario == 'supersede held preparation';
      final evicted = supersede ||
          scenario == 'evicted recall' ||
          scenario == 'retire held preparation';
      var nextSequence = 40;
      final sequences = <String, int>{};
      final exactReceipts = <String>{};
      final observed = <String, int>{};
      var cursorReads = <String>{};
      Map<String, Object>? offer;
      Map<String, dynamic>? bCursor;
      bool bReady = false;
      bool loseNextSubmit = false;
      bool bGesture = false;
      int bEndCount = 0;
      final bReadyReads = <int>{};
      final fixture = (await tester.runAsync(() =>
          _PairFixture.create(binding, 'b', activate: false,
              wrap: (wire, call) async {
            final args = Map<String, dynamic>.from(call.arguments as Map);
            final slot = args['slot'];
            final envelope = {'token': args['token'], 'slot': slot};
            if (call.method == 'flx4RouteAuthority') return null;
            if (call.method == 'flx4Input') {
              final event = offer;
              offer = null;
              return {
                'token': args['token'],
                'status': event == null ? 'idle' : 'intent',
                ...?event
              };
            }
            if (call.method == 'close' || call.method == 'park') {
              return {
                'token': args['token'],
                'drained': call.method == 'close'
              };
            }
            if (call.method == 'hotCueState') {
              if (slot == 'B' && !bReady) {
                return {...envelope, 'status': 'pending'};
              }
              if (slot == 'B') bReadyReads.add(traversals['B']!);
              return {
                ...envelope,
                'status': 'ready',
                'outputEpoch': 1,
                ...identities[slot]!,
                'traversalRevision': traversals[slot]
              };
            }
            if (call.method == 'hotCueSubmit' && evicted) {
              submissions.add(args);
              throw PlatformException(
                  code: 'hotcue_target_unavailable',
                  details: {'token': args['token'], 'drained': false});
            }
            if (call.method == 'hotCuePrepare') {
              prepares.add(args);
              await privateReady.future;
              return {
                ...envelope,
                'status': 'prepared',
                'outputEpoch': 1,
                ...identities[slot]!,
                'commandTraversalRevision': args['traversalRevision'],
                'targetFrame': args['targetFrame'],
                'preparation': args['preparation'],
              };
            }
            if (call.method == 'hotCueCancel') {
              cancels.add(args);
              return {...envelope, 'status': 'cancelled'};
            }
            if (call.method == 'hotCueSubmit' ||
                call.method == 'hotCueCommit') {
              if (call.method == 'hotCueCommit') {
                commits.add(args);
              } else {
                submissions.add(args);
              }
              sequences[slot as String] = ++nextSequence;
              if (loseNextSubmit) {
                loseNextSubmit = false;
                // The command entered and applied; only its submit reply was lost.
                traversals[slot] = nextSequence;
                frames[slot] = args['targetFrame'] as double;
                throw PlatformException(code: 'lost_submit_reply');
              }
              return {
                ...envelope,
                'status': 'submitted',
                'outputEpoch': 1,
                ...identities[slot]!,
                'commandTraversalRevision': args['traversalRevision'],
                'targetFrame': args['targetFrame'],
                'sequence': nextSequence
              };
            }
            if (call.method == 'hotCueObserve') {
              final deck = slot as String;
              final seq = sequences[deck]!;
              final submitted = Map.of((evicted ? commits : submissions)
                  .lastWhere((r) => r['slot'] == slot))
                ..remove('flx4Intent')
                ..remove('preparation');
              expectSync(args, {...submitted, 'sequence': seq});
              observed[deck] = (observed[deck] ?? 0) + 1;
              return {
                ...envelope,
                'status': 'applied',
                'outputEpoch': 1,
                ...identities[slot]!,
                'commandTraversalRevision': args['traversalRevision'],
                'targetFrame':
                    exactReceipts.contains(deck) ? args['targetFrame'] : -0.5,
                'sequence': seq,
                'structuralSequence': seq + 1,
                'traversalRevision': seq
              };
            }
            Map<String, dynamic> read(Map<String, dynamic> old, String deck) {
              cursorReads.add(deck);
              return {
                ...old,
                'sourceFrame': frames[deck],
                'traversalRevision': traversals[deck],
                'structuralSequence': 100,
                'renderedFrames': 1000,
                if (deck == 'B') ...{
                  'inGesture': bGesture,
                  'naturalEndCount': bEndCount,
                },
              };
            }

            if (call.method == 'deckBObserve' && bCursor != null) {
              return read(bCursor!, 'B');
            }
            final reply = await wire.handle(call);
            if (call.method == 'deckBObserve' &&
                reply is Map<String, dynamic> &&
                reply['status'] == 'cursor') {
              bCursor = reply;
            }
            if (call.method == 'activate') {
              return {
                ...reply as Map,
                'hotCueVersion': 1,
                if (evicted) 'hotCueWindowVersion': 1,
                'flx4BasicInput': true
              };
            }
            if (call.method == 'snapshot') {
              return read(Map<String, dynamic>.from(reply as Map), 'A');
            }
            return reply;
          })))!;
      final state = fixture.f.state;
      Finder pad(String slot, [int index = 8]) =>
          _rk('queue_dj_hot_cue_${slot}_$index');
      bool enabled(String slot, [int index = 8]) {
        final control = pad(slot, index);
        return control.evaluate().isNotEmpty &&
            tester.widget<OutlinedButton>(control).onPressed != null;
      }

      bool marked(String slot) =>
          find.text('Recall Hot Cue 8 for Deck $slot').evaluate().isNotEmpty ||
          tester
              .widgetList<Tooltip>(find.byType(Tooltip))
              .any((t) => t.message == 'Recall Hot Cue 8 for Deck $slot');
      void press(String slot, bool clear) {
        offer = {
          'intent': '$slot${clear ? '-clear' : '-down'}',
          'slot': slot,
          'outputEpoch': 1,
          'slot$slot': identities[slot]!,
          'pad': 8,
          'clear': clear
        };
      }

      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      _ConsoleWork? work;
      try {
        await _mountQueue(tester, state);
        await _retirementContactOpenPair(tester, fixture);
        expect(pad('A'), findsOneWidget);
        expect(pad('B'), findsOneWidget);
        expect(enabled('B'), false);
        press('B', false);
        await _routeUntil(tester, () => offer == null);
        expect(marked('B'), false);
        bReady = true;
        await _routeUntil(tester,
            () => enabled('A') && enabled('B') && cursorReads.length == 2);
        await _routeFrames(tester);
        work = scenario == 'ordinary controls' ? _ConsoleWork(tester) : null;
        await tester.tap(pad('A'));
        await _routeUntil(tester, () => marked('A'));
        // The first mark also enables the bank's Clear affordance. Its owner
        // can lay out the bank; no peer, browser, waveform or mixer may paint.
        work?.expectOnly('A pad mark', 'bank_1', layoutOwner: 'deck_1');
        press('B', false);
        await _routeUntil(tester, () => marked('A') && marked('B'));
        expect(submissions, isEmpty);
        if (evicted) {
          if (supersede) {
            frames['B'] = 219.75;
            await _routeFrames(tester);
            await tester.tap(pad('B', 7));
            await tester.pump();
          }
          final stale = tester.widget<OutlinedButton>(pad('B')).onPressed!;
          press('B', false);
          await _routeUntil(tester, () => prepares.isNotEmpty);
          expect(submissions, hasLength(1));
          expect(prepares.single, {...submissions.single, 'preparation': 1});
          expect(prepares.single['targetFrame'], 203.5);
          expect(prepares.single['traversalRevision'], 4);
          stale();
          await _routeFrames(tester);
          expect(commits, isEmpty, reason: 'no commit on pending decoder');
          if (scenario == 'retire held preparation') {
            binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
            await _routeUntil(tester, () => cancels.isNotEmpty);
            expect(
                cancels.single, Map.of(prepares.single)..remove('flx4Intent'));
            privateReady.complete();
            binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
            await _routeFrames(tester);
            stale();
            await _routeFrames(tester);
            expect(commits, isEmpty,
                reason: 'late prepared reply cannot commit');
            expect(submissions, hasLength(1));
          } else {
            if (supersede) {
              await _routeUntil(tester, () => enabled('B', 7));
              await tester.tap(pad('B', 7));
              await _routeUntil(tester, () => cancels.isNotEmpty);
              expect(cancels.single,
                  Map.of(prepares.single)..remove('flx4Intent'));
              expect(commits, isEmpty);
            }
            privateReady.complete();
            await _routeUntil(tester, () => commits.isNotEmpty);
            expect(commits.single, prepares.last);
            expect(commits.single['targetFrame'], supersede ? 219.75 : 203.5);
            expect(commits.single['preparation'], supersede ? 2 : 1);
            exactReceipts.add('B');
            traversals['B'] = sequences['B']!;
            await _routeUntil(tester, () => enabled('B'));
            expect(observed['B'], greaterThan(0));
            expect(cancels, hasLength(supersede ? 1 : 0));
            expect(submissions, hasLength(supersede ? 2 : 1));
          }
          expect(fixture.wire.count('seek'), 0);
          expect(fixture.wire.count('deckBPlay'), 0);
          return;
        }
        if (scenario != 'ordinary controls') {
          final stale = tester.widget<OutlinedButton>(pad('B')).onPressed!;
          if (scenario == 'after B jog') {
            bGesture = true;
            traversals['B'] = 10;
            frames['B'] = 10.75;
            await _routeFrames(tester);
          } else {
            bEndCount =
                1; // Native counters are assignment-long, not traversal-long.
          }
          bGesture = false;
          frames['B'] = 12.25;
          traversals['B'] = scenario == 'after B jog' ? 10 : 11;
          await _routeFrames(tester);
          expect(bReadyReads, contains(traversals['B']),
              reason:
                  'passive cursor must first adopt the settled B traversal');
          await _routeUntil(tester, () => enabled('B'));
          stale();
          await _routeFrames(tester);
          expect(submissions, isEmpty, reason: 'old B callback cannot rebase');
          await tester.tap(pad('B', 7));
          await tester.pump();
          await tester.tap(pad('B', 7));
          await _routeUntil(tester, () => submissions.isNotEmpty);
          expect(submissions.single['targetFrame'], 12.25);
          expect(submissions.single['traversalRevision'], traversals['B']);
          exactReceipts.add('B');
          traversals['B'] = sequences['B']!;
          await _routeUntil(tester, () => enabled('B'));
          return;
        }
        cursorReads = {};
        frames['A'] = 399.25;
        frames['B'] = 719.75;
        await _routeUntil(tester, () => cursorReads.length == 2);
        final clearB = _rk('queue_dj_hot_cue_clear_B');
        String clearLabel() =>
            (tester.widget<TextButton>(clearB).child as Text).data!;
        expect(clearLabel(), 'Clear…');
        await tester.tap(clearB);
        await tester.pump();
        expect(clearLabel(), 'Cancel clear');
        await tester.tap(pad('A'));
        press('B', false);
        await _routeUntil(
            tester, () => (observed['A'] ?? 0) > 0 && (observed['B'] ?? 0) > 0);
        expect(
            submissions.map((r) => (
                  r['slot'],
                  r['sourceId'],
                  r['generation'],
                  r['targetFrame'],
                  r['traversalRevision'],
                  r['flx4Intent']
                )),
            unorderedEquals([
              ('A', 19, 5, 103.25, 2, null),
              ('B', 27, 6, 203.5, 4, 'B-down')
            ]));
        expect(enabled('B'), false);
        expect(clearLabel(), 'Cancel clear');
        expect(tester.widget<TextButton>(clearB).onPressed, isNotNull);
        await tester.tap(clearB);
        await tester.pump();
        expect(clearLabel(), 'Clear…');
        expect(enabled('B'), false, reason: 'cancel only changes the view');
        expect(submissions, hasLength(2));
        traversals['A'] = sequences['A']!;
        exactReceipts.add('B');
        await _routeFrames(tester);
        expect(enabled('A'), false,
            reason: 'ordinary cursor is not the receipt');
        expect(enabled('B'), false,
            reason: 'exact receipt does not replace ordinary catch-up');
        traversals['B'] = sequences['B']!;
        exactReceipts.add('A');
        await _routeUntil(tester, () => enabled('A') && enabled('B'));
        press('B', true);
        await _routeUntil(tester, () => !marked('B'));
        expect(marked('A'), true);
        await tester.tap(_rk('queue_dj_hot_cue_clear_A'));
        await tester.pump();
        await tester.tap(pad('A'));
        await _routeUntil(tester, () => !marked('A'));
        expect(submissions, hasLength(2));
        await tester.tap(pad('A'));
        await _routeUntil(tester, () => marked('A'));
        loseNextSubmit = true;
        final oldRecall = tester.widget<OutlinedButton>(pad('A')).onPressed!;
        await tester.tap(pad('A'));
        await _routeUntil(tester, () => submissions.length == 3);
        final observedBeforeLost = Map.of(observed);
        cursorReads = {};
        await _routeUntil(tester, () => cursorReads.contains('A'));
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await tester.pump();
        oldRecall();
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await _routeFrames(tester);
        press('A', false);
        await _routeUntil(tester, () => offer == null);
        await _routeFrames(tester);
        expect(submissions, hasLength(3));
        expect(observed, observedBeforeLost,
            reason: 'do not guess a lost submit sequence');
        expect(enabled('A'), false,
            reason: 'a newer READY traversal cannot rearm an uncertain recall');
        expect(enabled('B'), true);
        expect(fixture.wire.count('seek'), 0);
        expect(fixture.wire.count('deckBPlay'), 0);
        expect(tester.takeException(), isNull);
      } finally {
        work?.close();
        if (!privateReady.isCompleted) privateReady.complete();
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
}

void _hotCueFaderRouteCase(TestWidgetsFlutterBinding binding) {
  testWidgets('mounted Queue DJ Hot Cue pads set, recall and clear on A/B',
      (tester) async {
    _retirementContactViewport(tester);
    await loadFlightFonts(tester);
    const identities = {
      'A': {'sourceId': 19, 'generation': 5},
      'B': {'sourceId': 27, 'generation': 6},
    };
    final traversals = {'A': 2, 'B': 4};
    final frames = {'A': 103.25, 'B': 203.5};
    final submissions = <Map<String, dynamic>>[];
    final mixerWrites = <Map<String, dynamic>>[];
    const mixSequence = 101;
    final mixerAck = _Hold('mixerObserve', 'applied');
    _ConsoleWork? work;
    var nextSequence = mixSequence, frontier = mixSequence - 1;
    final sequences = <String, int>{};
    final exactReceipts = <String>{};
    final observed = <String, int>{};
    var cursorReads = <String>{};
    Map<String, Object?>? offer;
    Map<String, dynamic>? bCursor;
    bool bReady = false;
    bool loseNextSubmit = false;
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'b', activate: false,
            wrap: (wire, call) async {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final slot = args['slot'];
          final envelope = {'token': args['token'], 'slot': slot};
          if (call.method == 'flx4RouteAuthority') return null;
          if (call.method == 'flx4Input') {
            final event = offer;
            offer = null;
            return {
              'token': args['token'],
              'status': event == null ? 'idle' : 'intent',
              ...?event
            };
          }
          if (call.method == 'close' || call.method == 'park') {
            return {'token': args['token'], 'drained': call.method == 'close'};
          }
          if (call.method == 'mixerState') {
            return {
              'token': args['token'],
              'status': 'ready',
              'outputEpoch': 1,
              'slotA': identities['A'],
              'slotB':
                  bReady ? identities['B'] : {'sourceId': 0, 'generation': 0},
            };
          }
          if (call.method == 'mixerSubmit') {
            mixerWrites.add(args);
            expectSync(args, {
              'token': args['token'],
              'outputEpoch': 1,
              'slot': 'A',
              'slotA': identities['A'],
              'operation': 'fader',
              'value': .25,
              'flx4Intent': 'A-volume',
            });
            return {
              'token': args['token'],
              'status': 'submitted',
              'outputEpoch': 1,
              'sequence': mixSequence,
            };
          }
          if (call.method == 'mixerObserve') {
            expectSync(args, {
              'token': args['token'],
              'outputEpoch': 1,
              'sequence': mixSequence,
            });
            mixerAck.entered.complete();
            await mixerAck.release.future;
            frontier = mixSequence;
            return {
              ...args,
              'status': 'applied',
              'structuralSequence': mixSequence,
            };
          }
          if (call.method == 'hotCueState') {
            if (slot == 'B' && !bReady) {
              return {...envelope, 'status': 'pending'};
            }
            return {
              ...envelope,
              'status': 'ready',
              'outputEpoch': 1,
              ...identities[slot]!,
              'traversalRevision': traversals[slot]
            };
          }
          if (call.method == 'hotCueSubmit') {
            submissions.add(args);
            sequences[slot as String] = ++nextSequence;
            if (loseNextSubmit) {
              loseNextSubmit = false;
              // The command entered and applied; only its submit reply was lost.
              traversals[slot] = nextSequence;
              frames[slot] = args['targetFrame'] as double;
              frontier = max(frontier, nextSequence);
              throw PlatformException(code: 'lost_submit_reply');
            }
            return {
              ...envelope,
              'status': 'submitted',
              'outputEpoch': 1,
              ...identities[slot]!,
              'commandTraversalRevision': args['traversalRevision'],
              'targetFrame': args['targetFrame'],
              'sequence': nextSequence
            };
          }
          if (call.method == 'hotCueObserve') {
            final deck = slot as String;
            final seq = sequences[deck]!;
            final submitted =
                Map.of(submissions.lastWhere((r) => r['slot'] == slot))
                  ..remove('flx4Intent');
            expectSync(args, {...submitted, 'sequence': seq});
            observed[deck] = (observed[deck] ?? 0) + 1;
            frontier = max(frontier, seq + 1);
            return {
              ...envelope,
              'status': 'applied',
              'outputEpoch': 1,
              ...identities[slot]!,
              'commandTraversalRevision': args['traversalRevision'],
              'targetFrame':
                  exactReceipts.contains(deck) ? args['targetFrame'] : -0.5,
              'sequence': seq,
              'structuralSequence': seq + 1,
              'traversalRevision': seq
            };
          }
          Map<String, dynamic> read(Map<String, dynamic> old, String deck) {
            cursorReads.add(deck);
            return {
              ...old,
              'sourceFrame': frames[deck],
              'traversalRevision': traversals[deck],
              'structuralSequence': frontier,
              'renderedFrames': 1000
            };
          }

          if (call.method == 'deckBObserve' && bCursor != null) {
            return read(bCursor!, 'B');
          }
          final reply = await wire.handle(call);
          if (call.method == 'deckBObserve' &&
              reply is Map<String, dynamic> &&
              reply['status'] == 'cursor') {
            bCursor = reply;
          }
          if (call.method == 'activate') {
            return {
              ...reply as Map,
              'hotCueVersion': 1,
              'flx4BasicInput': true
            };
          }
          if (call.method == 'snapshot') {
            return read(Map<String, dynamic>.from(reply as Map), 'A');
          }
          return reply;
        })))!;
    final state = fixture.f.state;
    Finder pad(String slot, [int index = 8]) =>
        _rk('queue_dj_hot_cue_${slot}_$index');
    bool enabled(String slot, [int index = 8]) {
      final control = pad(slot, index);
      return control.evaluate().isNotEmpty &&
          tester.widget<OutlinedButton>(control).onPressed != null;
    }

    bool marked(String slot) =>
        find.text('Recall Hot Cue 8 for Deck $slot').evaluate().isNotEmpty ||
        tester
            .widgetList<Tooltip>(find.byType(Tooltip))
            .any((t) => t.message == 'Recall Hot Cue 8 for Deck $slot');
    void press(String slot, bool clear) {
      offer = {
        'intent': '$slot${clear ? '-clear' : '-down'}',
        'slot': slot,
        'outputEpoch': 1,
        'slot$slot': identities[slot]!,
        'pad': 8,
        'clear': clear
      };
    }

    final semantics = tester.ensureSemantics();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    try {
      await _mountQueue(tester, state);
      await _retirementContactOpenPair(tester, fixture);
      expect(pad('A'), findsOneWidget);
      expect(pad('B'), findsOneWidget);
      expect(enabled('B'), false);
      press('B', false);
      await _routeUntil(tester, () => offer == null);
      expect(marked('B'), false);
      bReady = true;
      await _routeUntil(tester,
          () => enabled('A') && enabled('B') && cursorReads.length == 2);
      String fader() =>
          tester.getSemantics(_rk('queue_dj_strip_A_fader')).value;
      await _routeUntil(tester, () => fader() == '100%');
      final aInput = {
        'intent': 'A-volume',
        'slot': 'A',
        'outputEpoch': 1,
        'slotA': identities['A']!,
      };
      for (final invalid in <Map<String, Object?>>[
        {'operation': 'fader', 'value': .25, 'pad': 8, 'clear': false},
        {'pad': 8, 'clear': false, 'value': null},
        {'pad': 8, 'clear': false, 'operation': null},
        {'pad': 8, 'clear': false, 'slotB': identities['B']!},
      ]) {
        offer = {...aInput, ...invalid};
        await _routeUntil(tester, () => offer == null);
        await _routeFrames(tester);
        expect(marked('A'), false);
        expect(mixerWrites, isEmpty);
        expect(submissions, isEmpty);
      }
      work = _ConsoleWork(tester);
      offer = {...aInput, 'operation': 'fader', 'value': .25};
      await _routeUntil(tester,
          () => mixerAck.entered.isCompleted && !enabled('A') && !enabled('B'));
      expect(mixerWrites, hasLength(1));
      expect(fader(), '100%');
      expect(submissions, isEmpty);
      work.expectRegions('held fader defers pads on both decks',
          ['bank_1', 'bank_2'], ['bank_1', 'bank_2', 'deck_1', 'deck_2']);
      mixerAck.release.complete();
      await _routeUntil(
          tester, () => fader() == '25%' && enabled('A') && enabled('B'));
      work.expectRegions(
          'fader ACK and pad eligibility recovery',
          ['fader_1', 'bank_1', 'bank_2'],
          ['fader_1', 'bank_1', 'bank_2', 'deck_1', 'deck_2']);
      work.close();
      work = null;
      expect(marked('A'), false, reason: 'fader writes do not consume pads');
      await tester.tap(pad('A'));
      press('B', false);
      await _routeUntil(tester, () => marked('A') && marked('B'));
      expect(submissions, isEmpty);
      expect(mixerWrites, hasLength(1), reason: 'pads do not write the mixer');
      cursorReads = {};
      frames['A'] = 399.25;
      frames['B'] = 719.75;
      await _routeUntil(tester, () => cursorReads.length == 2);
      await tester.tap(pad('A'));
      press('B', false);
      await _routeUntil(
          tester, () => (observed['A'] ?? 0) > 0 && (observed['B'] ?? 0) > 0);
      expect(
          submissions.map((r) => (
                r['slot'],
                r['sourceId'],
                r['generation'],
                r['targetFrame'],
                r['traversalRevision'],
                r['flx4Intent']
              )),
          unorderedEquals([
            ('A', 19, 5, 103.25, 2, null),
            ('B', 27, 6, 203.5, 4, 'B-down')
          ]));
      traversals['A'] = sequences['A']!;
      exactReceipts.add('B');
      await _routeFrames(tester);
      expect(enabled('A'), false, reason: 'ordinary cursor is not the receipt');
      expect(enabled('B'), false,
          reason: 'exact receipt does not replace ordinary catch-up');
      traversals['B'] = sequences['B']!;
      exactReceipts.add('A');
      await _routeUntil(tester, () => enabled('A') && enabled('B'));
      press('B', true);
      await _routeUntil(tester, () => !marked('B'));
      expect(marked('A'), true);
      await tester.tap(_rk('queue_dj_hot_cue_clear_A'));
      await tester.pump();
      await tester.tap(pad('A'));
      await _routeUntil(tester, () => !marked('A'));
      expect(submissions, hasLength(2));
      await tester.tap(pad('A'));
      await _routeUntil(tester, () => marked('A'));
      loseNextSubmit = true;
      final oldRecall = tester.widget<OutlinedButton>(pad('A')).onPressed!;
      await tester.tap(pad('A'));
      await _routeUntil(tester, () => submissions.length == 3);
      final observedBeforeLost = Map.of(observed);
      cursorReads = {};
      await _routeUntil(tester, () => cursorReads.contains('A'));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      oldRecall();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _routeFrames(tester);
      press('A', false);
      await _routeUntil(tester, () => offer == null);
      await _routeFrames(tester);
      expect(submissions, hasLength(3));
      expect(observed, observedBeforeLost,
          reason: 'do not guess a lost submit sequence');
      expect(enabled('A'), false,
          reason: 'a newer READY traversal cannot rearm an uncertain recall');
      expect(enabled('B'), true);
      expect(fixture.wire.count('seek'), 0);
      expect(fixture.wire.count('deckBPlay'), 0);
      expect(tester.takeException(), isNull);
    } finally {
      work?.close();
      if (!mixerAck.release.isCompleted) mixerAck.release.complete();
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
