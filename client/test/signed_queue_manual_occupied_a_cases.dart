part of 'signed_queue_core_test.dart';

void _manualOccupiedACases(TestWidgetsFlutterBinding binding) {
  for (final mode in [
    'Queue',
    'Library',
    'Queue with Library B',
    'wrong B traversal',
    'changed B revision'
  ]) {
    final fromLibrary = mode == 'Library';
    final libraryB = mode == 'Queue with Library B';
    testWidgets('desktop /queue manual occupied A: $mode', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final sim = _ManualOccupiedAWire(mode);
      final (f, library) = (await tester.runAsync(() async {
        final library = fromLibrary || libraryB
            ? _ExactLibraryRoute(
                hold: false,
                fault: null,
                audioBytes: _wave(144000, 24000, 1900, -2100, 19, 43,
                    '9940079e95381dde88dac70f4259279d698103f028bb9cbdf4d7ab9c49853b28')
                  ..[44] ^= 1,
              )
            : null;
        await library?.open();
        final pair = await _PairFixture.create(binding, 'rate',
            activate: false, wrap: sim.handle, downloader: library?.download);
        return (pair, library);
      }))!;
      final state = f.f.state;
      if (libraryB) sim.queuePeerPath = f.peerFile.path;
      final [first, peer, next] = state.snapshot.cues;
      await _mountQueue(tester, state,
          api: library?.api, auth: _ReplaceRouteAuth());
      final before = state.snapshot;
      final aLoad = _rk('queue_dj_load_A_${next.queueItemId}');
      final oldB = libraryB
          ? find.text('Exact Library rendition')
          : _rk('queue_dj_assignment_B_${peer.queueItemId}');
      final semantics = libraryB ? tester.ensureSemantics() : null;
      final filterA = _rk('queue_dj_strip_A_filter');
      final filterB = _rk('queue_dj_strip_B_filter');
      final eqA = _rk('queue_dj_eq_A_High');
      String tone(Finder dial) => tester.getSemantics(dial).value;
      Offset edge(Finder dial, double dx) =>
          tester.getCenter(dial) + Offset(dx, 0);
      const mouse = ui.PointerDeviceKind.mouse;
      Future<void> setTone(Finder dial, double dx, String settled) async {
        expect(dial.hitTestable(), findsOneWidget);
        await tester.runAsync(() => tester.tapAt(edge(dial, dx), kind: mouse));
        await _routeUntil(tester, () => tone(dial) == settled);
      }

      TestGesture? oldFilter;
      Future<void> tap(Finder finder) async {
        expect(finder.hitTestable(), findsOneWidget);
        await tester.runAsync(() => tester.tap(finder));
      }

      Future<void> chooseLibrary(String side) async {
        await tap(find.widgetWithText(TextButton, 'Library').hitTestable());
        await _routeUntil(
            tester,
            () => find
                .text('Recent Library track')
                .hitTestable()
                .evaluate()
                .isNotEmpty);
        await tester.enterText(_rk('queue_dj_library_search'), 'rendition');
        final row = find.text('Exact Library rendition').hitTestable();
        await _routeUntil(tester, () => row.evaluate().isNotEmpty);
        await tap(row);
        await tester.pump();
        await tap(_rk('queue_dj_library_load_$side').hitTestable());
      }

      try {
        await _routeFrames(tester);
        await tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        await tap(_rk('queue_dj_activate'));
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        if (libraryB) {
          await chooseLibrary('b');
          await _routeUntil(tester,
              () => _rk('queue_dj_library_b_zero').evaluate().isNotEmpty);
          await tap(find.widgetWithText(TextButton, 'Queue').hitTestable());
        } else {
          await tap(_rk('queue_dj_load_B_${peer.queueItemId}'));
        }
        await _routeUntil(tester, () => oldB.evaluate().isNotEmpty);
        expect(tester.widget<OutlinedButton>(aLoad).onPressed, isNull);
        await tap(_rk('queue_dj_play_B'));
        await _routeUntil(
            tester, () => find.byTooltip('Pause Deck B').evaluate().isNotEmpty);
        final currentB = f.wire._peerCursor!;
        expect(currentB['generation'], 6);
        expect(sim.manualBPlays, 1);
        if (libraryB) {
          await setTone(filterA, -14, 'Low-pass 100%');
          await setTone(eqA, 14, '+6.0 dB');
          await setTone(filterB, 14, 'High-pass 100%');
          oldFilter = await tester.startGesture(edge(filterA, 14), kind: mouse);
        }
        if (!fromLibrary) {
          expect(tester.widget<OutlinedButton>(aLoad).onPressed, isNotNull,
              reason: 'a still-playing exact B must admit a manual A pick');
          await tap(aLoad);
        } else {
          await chooseLibrary('a');
        }
        if (mode == 'wrong B traversal' || mode == 'changed B revision') {
          await _routeUntil(
              tester,
              () =>
                  find.text('Deck A load not confirmed').evaluate().isNotEmpty);
          expect(sim.occupiedReads, mode == 'wrong B traversal' ? 1 : 2);
          expect(sim.calls, isNot(contains('primaryStage')));
          expect(sim.calls, isNot(contains('primaryCommit')));
          expect(oldB, findsOneWidget);
          expect(find.byTooltip('Pause Deck B'), findsOneWidget);
          return;
        }
        final adopted = !fromLibrary
            ? _rk('queue_dj_assignment_A_${next.queueItemId}')
            : _rk('queue_dj_library_a_zero');
        await _routeUntil(tester, () => sim.sawAJoinPending);
        expect(adopted, findsNothing);
        expect(sim.occupiedReads, 2);
        expect(tester.widget<FilledButton>(_rk('queue_dj_continue')).onPressed,
            isNull);
        expect(File(sim.aPath!).existsSync(), isTrue);
        final cacheBeforeJoin = (await tester.runAsync(f.f.cache.clear))!;
        expect(cacheBeforeJoin.deferredFiles, library == null ? 2 : 3);
        expect(f.f.old.existsSync(), isTrue);
        if (!fromLibrary) expect(oldB, findsOneWidget);
        expect(find.byTooltip('Pause Deck B'), findsOneWidget);
        expect(
            sim.calls
                .where((m) => m == 'primaryPlay' || m == 'primaryAutoPlay'),
            isEmpty);
        expect(sim.calls.where((m) => m == 'deckBDetach' || m == 'close'),
            isEmpty);
        expect(sim.calls.where((m) => m == 'mixerSubmit'),
            hasLength(libraryB ? 3 : 0));
        expect(sim.toneWrites, hasLength(libraryB ? 3 : 0));
        if (fromLibrary) {
          expect(library, isNotNull);
          final exact = library!;
          expect(exact.exactRequests, 1);
          expect(exact.objectReads, 1);
          expect(await tester.runAsync(() => File(sim.aPath!).readAsBytes()),
              exact.bytes);
          await tester.runAsync(() => _captureManualPickBridge(
              'a', f.f.old, sim.stage!,
              peer: f.peerFile));
        }
        sim.holdAJoin = false;
        await _routeUntil(tester, () => adopted.evaluate().isNotEmpty);
        expect(find.byTooltip('Play Deck A'), findsOneWidget);
        expect(f.f.old.existsSync(), isFalse);
        expect(find.byTooltip('Pause Deck B'), findsOneWidget);
        if (libraryB) {
          await _routeUntil(tester, () => tone(filterA) == 'Dry');
          expect(tone(eqA), '0 dB');
          expect(tone(filterB), 'High-pass 100%');
          await tester.runAsync(oldFilter!.up);
          oldFilter = null;
          await _routeFrames(tester);
          expect(sim.toneWrites, hasLength(3),
              reason: 'old A contact must not target replacement A or live B');
          expect(tone(filterA), 'Dry');
          expect(tone(filterB), 'High-pass 100%');
          await setTone(filterB, -14, 'Low-pass 100%');
          await setTone(filterA, 14, 'High-pass 100%');
          expect(sim.toneWrites, [
            ('A', 19, 5, 'filter', -1.0),
            ('A', 19, 5, 'eqHigh', 6.0),
            ('B', 27, 6, 'filter', 1.0),
            ('B', 27, 6, 'filter', -1.0),
            ('A', 27, 7, 'filter', 1.0),
          ]);
          expect(f.wire._peerCursor, same(currentB));
          expect(find.byTooltip('Play Deck A'), findsOneWidget);
          expect(find.byTooltip('Pause Deck B'), findsOneWidget);
        }
        await tap(_rk('queue_dj_play_A'));
        await _routeUntil(
            tester, () => find.byTooltip('Pause Deck A').evaluate().isNotEmpty);
        expect(sim.manualAPlays, 1);
        if (fromLibrary) {
          await tap(find.widgetWithText(TextButton, 'Queue').hitTestable());
          await _routeUntil(tester, () => oldB.evaluate().isNotEmpty);
        }
        expect(oldB, findsOneWidget);
        expect(state.snapshot.currentCueId, first.cueId);
        expect(state.snapshot.cues.map((cue) => cue.queueItemId),
            before.cues.map((cue) => cue.queueItemId));
        expect(f.f.plays, hasLength(1));
        expect(
            sim.calls.where((m) =>
                m == 'deckBPause' ||
                m == 'deckBDetach' ||
                m == 'close' ||
                m == 'park'),
            isEmpty);
        expect(tester.takeException(), isNull);
      } finally {
        await oldFilter?.cancel();
        sim.holdAJoin = false;
        await tester.runAsync(state.returnToLegacyQueueBackend);
        semantics?.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    }, skip: !_enabled);
  }
}

final class _ManualOccupiedAWire {
  _ManualOccupiedAWire(this.mode, {this.incomingA = 27});
  final int incomingA;
  final String mode;
  final calls = <String>[];
  final toneWrites = <(String, int, int, Object?, Object?)>[];
  bool holdAJoin = true, sawAJoinPending = false;
  String? aPath;
  String? queuePeerPath;
  Map<String, dynamic>? stage;
  int manualAPlays = 0, manualBPlays = 0, occupiedReads = 0;
  int frontier = 0, assignmentA = 0;
  bool committed = false;

  Future<Object?> handle(_PairWire wire, MethodCall call) async {
    final m = call.method;
    final args = Map<Object?, Object?>.of(call.arguments as Map);
    calls.add(m);
    final withTone = mode == 'Queue with Library B';
    final slotA = assignmentA == 0
        ? {'sourceId': 19, 'generation': 5}
        : {'sourceId': incomingA, 'generation': 7};
    final b = wire._peerCursor;
    final slotB = {
      'sourceId': b?['sourceId'] ?? 0,
      'generation': b?['generation'] ?? 0,
    };
    switch (m) {
      case 'activate' when withTone:
        return {...await wire.handle(call) as Map, 'mixerEqVersion': 1};
      case 'park':
        return {'parked': true};
      case 'close':
        return {'token': args['token'], 'drained': true};
      case 'mixerState' when withTone:
        return {
          ...args,
          'status': 'ready',
          'outputEpoch': 1,
          'mixerEqVersion': 1,
          'slotA': slotA,
          'slotB': slotB,
        };
      case 'mixerState':
        return {'token': args['token'], 'status': 'unavailable'};
      case 'mixerSubmit' when withTone:
        final side = args['slot'] as String;
        final slot = side == 'A' ? slotA : slotB;
        expectSync(args, {
          'token': args['token'],
          'outputEpoch': 1,
          'slot': side,
          'slot$side': slot,
          'operation': args['operation'],
          'value': args['value'],
        });
        toneWrites.add((
          side,
          slot['sourceId'] as int,
          slot['generation'] as int,
          args['operation'],
          args['value']
        ));
        return {
          'token': args['token'],
          'outputEpoch': 1,
          'status': 'submitted',
          'sequence': ++frontier,
        };
      case 'mixerObserve' when withTone:
        expectSync(args, containsPair('sequence', frontier));
        return {...args, 'status': 'applied', 'structuralSequence': frontier};
      case 'primaryAvailability':
        return {'token': args['token'], 'status': 'available'};
      case 'deckBStage' when queuePeerPath != null:
        expectSync(args['path'], isNot(queuePeerPath));
        return wire.handle(MethodCall(m, {...args, 'path': queuePeerPath}));
      case 'deckBPlay':
        manualBPlays++;
        final receipt = await wire.handle(call) as Map;
        frontier = receipt['sequence'] as int;
        return receipt;
      case 'deckBObserve':
        final cached = wire._peerCursor;
        if (cached != null && cached['playing'] == true) {
          occupiedReads++;
          return {
            ...cached,
            'structuralSequence': frontier,
            'traversalRevision': (cached['traversalRevision'] as int) +
                (mode == 'wrong B traversal' ? 1 : 0),
            // Real Runner revision after the first explicit keyed B Play.
            'primaryPeerRevision':
                mode == 'changed B revision' && occupiedReads == 2 ? 3 : 2,
          };
        }
      case 'primaryStage':
        expectSync(
            args, containsPair('peerTraversal', b!['traversalRevision']));
        expectSync(args, containsPair('peerSourceId', 27));
        expectSync(args, containsPair('peerGeneration', 6));
        expectSync(args, containsPair('peerPlaying', true));
        expectSync(args, containsPair('peerRevision', 2));
        expectSync(args, containsPair('sourceId', incomingA));
        expectSync(args, containsPair('generation', 7));
        expectSync(args, isNot(contains('vacancyCallbackGeneration')));
        aPath = args['path'] as String;
        stage = Map<String, dynamic>.from(args);
        return {...args, 'status': 'staged'};
      case 'primaryCommit':
        committed = true;
        assignmentA = ++frontier;
        return {...args, 'status': 'submitted', 'sequence': assignmentA};
      case 'primaryObserve':
        if (!committed) {
          return {
            ...args,
            'status': 'primed',
            'sourceRateHz': 24000,
            'sourceFrames': 144000
          };
        }
        if (holdAJoin) sawAJoinPending = true;
        return {
          ...args,
          ...cursor(0, false),
          'status': 'ready',
          'sequence': assignmentA,
          'outgoingDrained': !holdAJoin
        };
      case 'primaryPlay':
        expectSync(args, containsPair('generation', 7));
        expectSync(args, isNot(contains('peerRevision')));
        expectSync(holdAJoin, false);
        manualAPlays++;
        ++frontier;
        return {...args, ...cursor(5, true)};
    }
    return wire.handle(call);
  }

  Map<String, Object> cursor(double frame, bool playing) => {
        'status': 'cursor',
        'sourceRateHz': 24000,
        'sourceFrames': 144000,
        'sourceFrame': frame,
        'assignmentSequence': assignmentA,
        'traversalRevision': assignmentA,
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
}
