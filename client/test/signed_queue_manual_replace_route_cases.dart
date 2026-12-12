part of 'signed_queue_core_test.dart';

void _manualReplaceRouteCases(TestWidgetsFlutterBinding binding) {
  if (!_enabled) return;
  for (final mode in [
    'Queue',
    'late waveform and cursor',
    'held fine tempo',
    'Queue with held Gain',
    'Library',
    'availability refusal',
    'unproven unassign',
    'uncertain drain',
    'wrong drain sequence',
    'held Stage retires',
    'tab ABA',
    'stale account'
  ]) {
    testWidgets('desktop /queue manual Replace B: $mode', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 740);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final lateWave = mode == 'late waveform and cursor';
      final lateTempo = mode == 'held fine tempo';
      if (lateWave || lateTempo) {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      var refuse = false, refused = 0, cleaningUp = false;
      final gain = mode == 'Queue with held Gain'
          ? _GainDispatch(_GainMode.compact)
          : null;
      final library = mode == 'Library'
          ? _ExactLibraryRoute(hold: false, fault: null)
          : null;
      if (library != null) await tester.runAsync(library.open);
      String? libraryPath;
      File? queuePath;
      final detach = _Hold('deckBObserve', 'drained');
      final ready = _Hold('deckBObserve', 'cursor');
      final stage = _Hold('deckBStage', 'staged');
      final oldWave = _Hold('djDeckPeaks', 'measured');
      final oldFrame = _Hold('djDeckFrame', 'sample');
      final oldTempo = _Hold('djDeckTempo', 'pending');
      final tempoWrites = <(int, double)>[];
      final publishedWaves = <int>[];
      var cancelledCandidate = 0, joinedCandidate = 0;
      final eqWrites = <Map<String, dynamic>>[];
      final f = (await tester.runAsync(() => _PairFixture.create(
              binding, 'replace',
              activate: false,
              downloader: library?.download, wrap: (wire, call) async {
            final args = Map<String, dynamic>.from(call.arguments as Map);
            if (lateWave || lateTempo) {
              if (call.method == 'flx4RouteAuthority') return {};
              if (call.method == 'activate') {
                return {
                  ...await wire.handle(call) as Map,
                  'djDeckFrameVersion': 1,
                  'djDeckPeaksVersion': 1
                };
              }
              if (call.method.startsWith('djDeck')) {
                if (args['slot'] == 'A') {
                  return {...args, 'status': 'unavailable'};
                }
                final captured = wire._peerCursor!;
                for (final key in [
                  'token',
                  'outputEpoch',
                  'sourceId',
                  'generation',
                  'assignmentSequence'
                ]) {
                  expectSync(args[key], captured[key]);
                }
                final generation = args['generation'] as int;
                if (call.method == 'djDeckTempo') {
                  tempoWrites.add((generation, args.remove('speed') as double));
                  if (generation == 6) {
                    oldTempo.entered.complete();
                    await oldTempo.release.future;
                    return {...args, 'status': 'pending'};
                  }
                  return {...args, 'status': 'submitted'};
                }
                final frameRead = call.method == 'djDeckFrame';
                final held = frameRead ? oldFrame : oldWave;
                if (lateWave && generation == 6 && !held.entered.isCompleted) {
                  held.entered.complete();
                  await held.release.future;
                }
                if (!frameRead) publishedWaves.add(generation);
                return {
                  ...args,
                  'status': frameRead ? 'sample' : 'measured',
                  'sourceRateHz': captured['sourceRateHz'],
                  'sourceFrames': captured['sourceFrames'],
                  if (frameRead) ...{
                    'sourceFrame': generation == 6 ? 24000.0 : 0.0,
                    'baseRate': generation == 6 ? 1.16 : 1.0,
                    'rate': generation == 6 ? 1.16 : 1.0,
                    'minSpeed': 0.84,
                    'maxSpeed': 1.16,
                  } else ...{
                    'minMax': generation == 6 ? [-1.0, 1.0] : [-0.25, 0.25],
                    'lowMidHighF32V1': Float32List.fromList(
                        generation == 6 ? [1, 0, 0] : [0, 0, 1]),
                  },
                };
              }
            }
            if (cleaningUp && call.method == 'park') return {'parked': true};
            if (cleaningUp && call.method == 'close') {
              return {'token': args['token'], 'drained': true};
            }
            if (gain != null &&
                (call.method == 'activate' ||
                    call.method.startsWith('mixer'))) {
              return gain.handle(call, () => wire.handle(call),
                  discovery: () => _stripDiscovery(
                      wire.rows['1']['reply'] as Map,
                      wire._peerCursor ?? const {}));
            }
            if (library != null) {
              if (call.method == 'activate') {
                return {...await wire.handle(call) as Map, 'mixerEqVersion': 1};
              }
              if (call.method == 'mixerState') {
                return {
                  ...args,
                  'status': 'ready',
                  'outputEpoch': 1,
                  'mixerEqVersion': 1,
                  'slotA': {'sourceId': 19, 'generation': 5},
                  'slotB': {
                    'sourceId': wire._peerCursor?['sourceId'] ?? 0,
                    'generation': wire._peerCursor?['generation'] ?? 0,
                  },
                };
              }
              if (call.method == 'mixerSubmit') {
                eqWrites.add(args);
                expectSync(
                    args,
                    containsPair('slotB', {
                      'sourceId': 27,
                      'generation': 7,
                    }));
                return {
                  'token': args['token'],
                  'outputEpoch': 1,
                  'status': 'submitted',
                  'sequence': 24
                };
              }
              if (call.method == 'mixerObserve') {
                expectSync(args, containsPair('sequence', 24));
                return {...args, 'status': 'applied', 'structuralSequence': 24};
              }
            }
            if (refuse && call.method == 'deckBAvailability') {
              refused++;
              return {...args, 'status': 'unavailable'};
            }
            if (mode == 'held Stage retires' && args['generation'] == 7) {
              if (call.method == 'deckBDetach') {
                ++cancelledCandidate;
                return {...args, 'status': 'submitted', 'sequence': 0};
              }
              if (call.method == 'deckBObserve' && cancelledCandidate == 1) {
                ++joinedCandidate;
                return {...args, 'status': 'drained'};
              }
            }
            if (library != null &&
                call.method == 'deckBStage' &&
                args['generation'] == 7) {
              libraryPath = args['path'] as String;
              expectSync(libraryPath, isNot(queuePath!.path));
              // Adapt only the captured path. The rendition has the same extent,
              // not the same bytes; all source/assignment keys remain exact.
              call = MethodCall(call.method, {...args, 'path': queuePath.path});
            }
            final reply = await wire.handle(call);
            if (mode == 'held Stage retires' &&
                call.method == 'deckBStage' &&
                args['generation'] == 7) {
              expectSync((reply as Map)['status'], 'staged');
              stage.entered.complete();
              await stage.release.future;
            }
            if (mode == 'unproven unassign' && call.method == 'deckBDetach') {
              // Exact identity alone cannot stand in for the missing admission seq.
              return {...args, 'status': 'drained'};
            }
            if (call.method == 'deckBObserve' && reply is Map) {
              if (mode == 'wrong drain sequence' &&
                  args['generation'] == 6 &&
                  reply['status'] == 'drained') {
                return {...reply, 'status': 'draining', 'sequence': 10};
              }
              final hold = switch ((args['generation'], reply['status'])) {
                (6, 'drained') => detach,
                (7, 'cursor') when !ready.entered.isCompleted => ready,
                _ => null,
              };
              if (hold != null) {
                hold.entered.complete();
                await hold.release.future;
                if (mode == 'uncertain drain' && identical(hold, detach)) {
                  return {...reply, 'generation': 5};
                }
              }
            }
            return reply;
          })))!;
      final state = f.f.state, wire = f.wire;
      queuePath = f.peerFile;
      final auth = _ReplaceRouteAuth();
      final router =
          await _mountQueue(tester, state, api: library?.api, auth: auth);
      final first = state.snapshot.cues[1], next = state.snapshot.cues[2];
      final load = _rk('queue_dj_load_B_${next.queueItemId}');
      final firstAssignment = _rk('queue_dj_assignment_B_${first.queueItemId}');
      final nextAssignment = _rk('queue_dj_assignment_B_${next.queueItemId}');
      final playB = _rk('queue_dj_play_B');
      final cont = _rk('queue_dj_continue');
      final semantics = tester.ensureSemantics();
      final lowA = _rk('queue_dj_eq_A_Low'), lowB = _rk('queue_dj_eq_B_Low');
      final gainA = _gainDial('A'), gainB = _gainDial('B');
      String value(Finder dial) => tester.getSemantics(dial).value;
      Offset gainPoint(Finder dial, double dx) =>
          tester.getCenter(dial) + Offset(dx, 0);
      TestGesture? staleEq, staleGain, staleTempo;
      final lessB = _rk('queue_dj_tempo_decrease_B');
      final tempoB = _rk('queue_dj_tempo_slider_B');
      IconButton icon(Finder finder) => tester.widget<IconButton>(finder);
      Future<void> click(Finder target) async {
        expect(target.hitTestable(), findsOneWidget);
        await tester.runAsync(() => tester.tap(target));
      }

      Future<void> toggle(String side, String verb, String settles) async {
        await click(find.byTooltip('$verb Deck $side'));
        await _routeUntil(tester,
            () => find.byTooltip('$settles Deck $side').evaluate().isNotEmpty);
      }

      try {
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        await click(_rk('queue_dj_activate'));
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        final before = state.snapshot;
        final oldContinue = tester.widget<FilledButton>(cont).onPressed!;
        final oldLoad = tester.widget<OutlinedButton>(load).onPressed!;
        await click(_rk('queue_dj_load_B_${first.queueItemId}'));
        await _routeUntil(tester, () => firstAssignment.evaluate().isNotEmpty);
        if (lateWave) {
          await _routeUntil(
              tester,
              () =>
                  oldWave.entered.isCompleted && oldFrame.entered.isCompleted);
        }
        oldLoad();
        await _routeFrames(tester);
        expect(wire.count('deckBAvailability'), 1);
        expect(tester.widget<OutlinedButton>(load).onPressed, isNotNull,
            reason:
                'another exact Queue occurrence must be replaceable on occupied B');
        final search = _rk('queue_dj_search');
        final retiredSearchPick =
            tester.widget<OutlinedButton>(load).onPressed!;
        await tester.enterText(search, 'no-such-track');
        await tester.pump();
        expect(load, findsNothing);
        await tester.enterText(search, '');
        await tester.pump();
        await tester.runAsync(() async => retiredSearchPick());
        await _routeFrames(tester);
        expect(wire.count('deckBAvailability'), 1);
        expect(find.byTooltip('Replace Deck B: Sibling'), findsOneWidget);
        expect(
            tester
                .widget<OutlinedButton>(
                    _rk('queue_dj_load_A_${next.queueItemId}'))
                .onPressed,
            isNull);
        await toggle('B', 'Play', 'Pause');
        await toggle('A', 'Pause', 'Play');
        await toggle('A', 'Play', 'Pause');
        await toggle('B', 'Pause', 'Play');
        await _routeFrames(tester);
        if (mode == 'stale account') {
          final expired = tester.widget<OutlinedButton>(load).onPressed!;
          // Account intent changes before the next render or async auth work.
          ++auth.revision;
          expired();
          await _routeFrames(tester);
          expect(wire.count('deckBAvailability'), 1);
          expect(wire.count('deckBDetach'), 0);
          expect(wire.count('deckBStage'), 1);
          expect(wire.count('park') + wire.count('close'), 0);
          expect(state.isPlaying, true);
          return;
        }

        // A refused attempt consumes a Dart generation. Keep it separate from
        // the positive case so that the captured Runner keys remain immutable.
        if (mode == 'availability refusal') {
          refuse = true;
          final refusedAction = tester.widget<OutlinedButton>(load).onPressed!;
          await click(load);
          await _routeUntil(
              tester,
              () =>
                  refused == 1 &&
                  tester.widget<OutlinedButton>(load).onPressed != null);
          expect(firstAssignment, findsOneWidget);
          expect(wire.count('deckBDetach'), 0);
          expect(icon(playB).onPressed, isNotNull);
          refuse = false;
          refusedAction();
          await _routeFrames(tester);
          expect(wire.count('deckBAvailability'), 1,
              reason: 'a failed attempt may not revive its rendered intent');
          expect(state.isPlaying, true);
          expect(wire.count('park') + wire.count('close'), 0);
          return;
        }

        final oldPlay = icon(playB).onPressed!;
        expect(tester.widget<FilledButton>(cont).onPressed, isNull,
            reason: 'Occupied B without a pair endpoint cannot Continue');
        final libraryTab =
            find.widgetWithText(TextButton, 'Library').hitTestable();
        final queueTab = find.widgetWithText(TextButton, 'Queue').hitTestable();
        const unity = 'Unity (1.00×)';
        if (lateTempo) {
          expect(first.trackId, next.trackId);
          expect(first.queueItemId, isNot(next.queueItemId));
          expect(tester.widget<Slider>(tempoB).value, 1.16);
          await tester.tap(_rk('queue_dj_tempo_reset_B'));
          await _routeUntil(tester, () => oldTempo.entered.isCompleted);
          await tester.tap(lessB);
          await tester.pump();
          expect(tester.widget<Slider>(tempoB).value, .999);
          expect(tempoWrites, [(6, 1.0)]);
          staleTempo = await tester.startGesture(tester.getCenter(lessB),
              kind: ui.PointerDeviceKind.mouse);
        }
        if (gain != null) {
          expect(first.trackId, next.trackId);
          expect(first.queueItemId, isNot(next.queueItemId));
          expect(value(gainA), unity);
          expect(value(gainB), unity);
          // Insert two mixer commands after the recorded B Pause. Rebase the
          // later structural receipts, not the recorded source keys or frames.
          final frontier = wire._peerCursor!['structuralSequence'] as int;
          gain.sequence = frontier;
          for (final row in wire.rows.values) {
            final reply = row['reply'] as Map;
            for (final field in [
              'sequence',
              'structuralSequence',
              'assignmentSequence',
              'traversalRevision',
            ]) {
              if (reply[field] case final int sequence
                  when sequence > frontier) {
                reply[field] = sequence + 2;
              }
            }
          }
          await tester.runAsync(() => tester.tapAt(gainPoint(gainA, 14)));
          await _routeUntil(tester, () => gain.held.entered.isCompleted);
          expect(value(gainA), unity, reason: 'trim waits for the exact ACK');
          await tester.tap(load);
          await _routeFrames(tester);
          expect(detach.entered.isCompleted, false);
          gain.release();
          await _routeUntil(tester, () => value(gainA) == '2.00×');
          await tester.runAsync(() => tester.tapAt(gainPoint(gainB, -14)));
          await _routeUntil(tester, () => value(gainB) == '0.00×');
          expect(tester.widget<OutlinedButton>(load).onPressed, isNotNull);
          staleGain = await tester.startGesture(gainPoint(gainB, 14),
              kind: ui.PointerDeviceKind.mouse);
        }
        if (library == null) {
          await click(load);
        } else {
          expect(value(lowA), '0 dB');
          expect(value(lowB), '0 dB');
          staleEq = await tester.startGesture(
              tester.getCenter(lowB) + const Offset(14, 0),
              kind: ui.PointerDeviceKind.mouse);
          await tester.tap(libraryTab);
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
          await tester.tap(row);
          await tester.pump();
          final replace = _rk('queue_dj_library_load_b').hitTestable();
          expect(find.descendant(of: replace, matching: find.text('Replace B')),
              findsOneWidget);
          await click(replace);
        }
        if (mode == 'unproven unassign' || mode == 'wrong drain sequence') {
          final notice = find.text('Deck B load not confirmed');
          await _routeUntil(tester, () => notice.evaluate().isNotEmpty);
          expect(wire.count('deckBDetach'), 1);
          expect(wire.count('deckBStage'), 1);
          expect(icon(playB).onPressed, isNull);
          expect(tester.widget<FilledButton>(cont).onPressed, isNull);
          expect((await tester.runAsync(f.f.cache.clear))!.deferredFiles, 2);
          expect(state.isPlaying, true);
          return;
        }
        await _routeUntil(tester, () {
          if (gain != null) {
            expect(find.text('Deck B load not confirmed'), findsNothing,
                reason: wire.calls.join(', '));
          }
          return detach.entered.isCompleted;
        });
        await _routeFrames(tester);
        if (library != null) {
          expect(value(lowA), '0 dB');
          expect(
              tester
                  .getSemantics(lowB)
                  .getSemanticsData()
                  .hasAction(ui.SemanticsAction.tap),
              isFalse);
        }
        oldPlay();
        oldContinue();
        await _routeFrames(tester);
        expect(wire.count('deckBStage'), 1,
            reason: 'no staging before old drain');
        expect(wire.count('deckBPlay'), 1);
        expect(
            wire.count('primaryContinue') + wire.count('primaryContinueVacant'),
            0);
        expect(icon(playB).onPressed, isNull);
        expect(state.isPlaying, true);
        expect(state.currentIndex, 0);
        if (mode == 'tab ABA') {
          await tester.tap(libraryTab);
          await _routeFrames(tester);
          await tester.tap(queueTab);
          await _routeFrames(tester);
        }
        if (mode == 'uncertain drain') {
          expect((await tester.runAsync(f.f.cache.clear))!.deferredFiles, 2);
        }
        detach.release.complete();
        if (mode == 'held Stage retires') {
          await _routeUntil(tester, () => stage.entered.isCompleted);
          expect(wire.count('deckBStage'), 2);
          expect(wire.count('deckBCommit'), 1);
          expect(nextAssignment, findsNothing);
          await tester.tap(libraryTab);
          await _routeFrames(tester);
          await tester.tap(queueTab);
          await _routeFrames(tester);
          stage.release.complete();
          await _routeUntil(
              tester,
              () =>
                  joinedCandidate == 1 &&
                  tester.widget<FilledButton>(cont).onPressed != null);
          expect(cancelledCandidate, 1);
          expect(wire.count('deckBCommit'), 1);
          expect(wire.count('deckBPlay'), 1);
          expect(nextAssignment, findsNothing);
          expect(icon(playB).onPressed, isNull);
          expect(state.snapshot.currentCueId, before.currentCueId);
          return;
        }
        if (mode == 'tab ABA' || mode == 'uncertain drain') {
          final uncertain = mode == 'uncertain drain';
          final after =
              uncertain ? find.text('Deck B load not confirmed') : load;
          await _routeUntil(
              tester,
              () =>
                  after.evaluate().isNotEmpty &&
                  (uncertain ||
                      tester.widget<OutlinedButton>(load).onPressed != null));
          expect(wire.count('deckBDetach'), 1);
          expect(wire.count('deckBStage'), 1);
          expect(wire.count('deckBPlay'), 1);
          expect(
              wire.count('primaryContinue') +
                  wire.count('park') +
                  wire.count('close'),
              0);
          expect(nextAssignment, findsNothing);
          expect(icon(playB).onPressed, isNull);
          expect(state.isPlaying, true);
          expect(
              tester.widget<FilledButton>(cont).onPressed != null, !uncertain);
          if (uncertain) expect(f.peerFile.existsSync(), true);
          oldContinue();
          await _routeFrames(tester);
          expect(
              wire.count('primaryContinue') +
                  wire.count('primaryContinueVacant'),
              0);
          return;
        }
        await _routeUntil(tester, () => ready.entered.isCompleted);
        expect(wire.count('deckBDetach'), 1);
        expect(wire.count('deckBStage'), 2);
        expect(nextAssignment, findsNothing);
        expect(icon(playB).onPressed, isNull);
        expect(wire.count('deckBPlay'), 1);
        if (library != null) {
          expect(library.exactRequests, 1);
          expect(library.objectReads, 1);
          expect(await tester.runAsync(() => File(libraryPath!).readAsBytes()),
              library.bytes);
        }
        ready.release.complete();
        final adopted =
            library == null ? nextAssignment : _rk('queue_dj_library_b_zero');
        await _routeUntil(tester, () => adopted.evaluate().isNotEmpty);
        if (lateTempo) {
          await _routeUntil(tester, () => tempoB.evaluate().isNotEmpty);
          expect(wire._peerCursor!['generation'], 7);
          expect(tester.widget<Slider>(tempoB).value, 1);
          await staleTempo!.up();
          staleTempo = null;
          oldTempo.release.complete();
          await _routeFrames(tester);
          expect(tempoWrites, [(6, 1.0)],
              reason: 'No reset retry, queued fine edit or old click on new B');
          expect(tester.widget<Slider>(tempoB).value, 1);
          await tester.tap(lessB);
          await tester.pump();
          expect(tempoWrites, [(6, 1.0), (7, .999)]);
        }
        if (lateWave) {
          // Generation changes but the logical track, cache rendition and
          // measured extent are identical. Only the new assignment may paint.
          final plot = _rk('queue_dj_source_peaks_B');
          await _routeUntil(
              tester,
              () =>
                  plot.evaluate().isNotEmpty &&
                  _rk('queue_dj_tempo_slider_B').evaluate().isNotEmpty);
          DesktopDjDetailPainter paint() =>
              tester.widget<CustomPaint>(plot).painter!
                  as DesktopDjDetailPainter;
          expect(paint().peaks.key.generation, 7);
          expect(paint().peaks.low(0), -0.25);
          final acceptedInk = paint().ink;
          expect(
              acceptedInk.at(0), seratoWaveformColorForChannels({'high': 1}));
          expect(paint().centerFrame, 0);
          oldFrame.release.complete();
          oldWave.release.complete();
          await _routeUntil(tester, () => publishedWaves.length == 2);
          await _routeFrames(tester);
          expect(publishedWaves, [7, 6]);
          expect(paint().ink, same(acceptedInk));
          expect(paint().peaks.key.generation, 7);
          expect(paint().peaks.low(0), -0.25);
          expect(paint().centerFrame, 0);
          expect(tester.widget<Text>(_rk('queue_dj_live_bpm_B')).data, '—');
          expect(
              tester.widget<Slider>(_rk('queue_dj_tempo_slider_B')).value, 1);
        }
        if (library != null) await tester.tap(queueTab);
        await _routeFrames(tester);
        expect(firstAssignment, findsNothing);
        if (gain != null) {
          expect(value(gainA), '2.00×');
          expect(value(gainB), unity);
          await tester.runAsync(staleGain!.up);
          staleGain = null;
          await _routeFrames(tester);
          expect(gain.edits, [('A', 'gain', 2.0), ('B', 'gain', 0.0)],
              reason: 'held B contact cannot retarget the duplicate');
          expect(value(lowB), '0 dB');
          expect(value(_rk('queue_dj_strip_B_filter')), 'Dry');
        }
        if (library != null) {
          expect(nextAssignment, findsNothing);
          expect(tester.widget<FilledButton>(cont).onPressed, isNull,
              reason:
                  'Library cannot become the canonical Queue Continue target');
          expect(value(lowA), '0 dB');
          expect(value(lowB), '0 dB');
          await staleEq!.up();
          staleEq = null;
          await _routeFrames(tester);
          expect(eqWrites, isEmpty, reason: 'held B contact cannot rebase');
        }
        oldPlay();
        oldContinue();
        await _routeFrames(tester);
        expect(wire.count('deckBPlay'), 1);
        expect(
            wire.count('primaryContinue') + wire.count('primaryContinueVacant'),
            0);
        expect(wire._peerCursor!['sourceFrame'], 0.0);
        expect(wire._peerCursor!['generation'], 7);
        expect(state.isPlaying, true);
        if (gain == null) {
          await _routeCapture(tester, 'manual-replace-b-$mode-ready-1280');
        }
        await toggle('B', 'Play', 'Pause');
        if (gain != null) {
          gain.sequence = wire._peerCursor!['structuralSequence'] as int;
          await tester.runAsync(() => tester.tapAt(gainPoint(gainB, 14)));
          await _routeUntil(tester, () => value(gainB) == '2.00×');
          expect(gain.edits,
              [('A', 'gain', 2.0), ('B', 'gain', 0.0), ('B', 'gain', 2.0)]);
          expect(gain.writes[1]['slotB'], {'sourceId': 27, 'generation': 6});
          expect(gain.writes[2]['slotB'], {'sourceId': 27, 'generation': 7});
          expect(value(gainA), '2.00×');
          FocusManager.instance.primaryFocus?.unfocus();
          await _routeFrames(tester);
          await _routeCapture(tester, 'manual-gain-both-loaded-1280');
        }

        if (library != null) {
          await tester.runAsync(() => tester.tapAt(
              tester.getCenter(lowB) + const Offset(14, 0),
              kind: ui.PointerDeviceKind.mouse));
          await _routeUntil(tester, () => value(lowB) == '+6.0 dB');
          expect(eqWrites, hasLength(1));
          expect(eqWrites.single['operation'], 'eqLow');
          expect(value(lowA), '0 dB');
        }
        expect(
            wire.playbackRequests['deckBPlay']!
                .map((v) => (v['sourceId'], v['generation'])),
            [(27, 6), (27, 7)]);
        expect(wire.count('park') + wire.count('close'), 0);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        expect(state.currentIndex, 0);
        expect(state.snapshot.currentCueId, before.currentCueId);
        expect(state.snapshot.cues.map((cue) => cue.queueItemId),
            before.cues.map((cue) => cue.queueItemId));
        expect(tester.takeException(), isNull);
      } finally {
        cleaningUp = true;
        gain?.release();
        await staleGain?.cancel();
        await staleTempo?.cancel();
        await staleEq?.cancel();
        semantics.dispose();
        final holds = [detach, ready, stage, oldWave, oldFrame, oldTempo];
        for (final hold in holds) {
          if (!hold.release.isCompleted) hold.release.complete();
        }
        await _routeFrames(tester);
        await tester.runAsync(state.returnToLegacyQueueBackend);
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}

class _ReplaceRouteAuth extends _LibraryRouteAuth {
  int revision = 0;
  @override
  int get sessionRevision => revision;
}
