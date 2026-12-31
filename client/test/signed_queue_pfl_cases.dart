part of 'signed_queue_core_test.dart';

void _pflCases(TestWidgetsFlutterBinding binding) {
  for (final choice in [
    'same split',
    'stereo',
    'retired',
    'activate refused'
  ]) {
    test('pending split prepare preserves newer choice: $choice', () async {
      final entered = Completer<void>(), release = Completer<void>();
      var inventories = 0, opens = 0;
      final p = await _PairFixture.create(binding, 'a', activate: false,
          wrap: (wire, call) async {
        final args = Map<String, Object?>.from(call.arguments as Map);
        if (call.method == 'pflOutputs') {
          if (++inventories == 2) {
            entered.complete();
            await release.future;
          }
          return {
            'status': 'ready',
            'outputs': [
              if (choice == 'same split' ||
                  choice == 'activate refused' ||
                  inventories == 1)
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
          opens++;
          return wire.handle(MethodCall('prepare', args));
        }
        if (call.method == 'activate' && choice == 'activate refused') {
          throw PlatformException(code: 'output_failed');
        }
        if (call.method == 'park') return {'parked': true};
        if (call.method == 'close') {
          return {'token': args['token'], 'drained': true};
        }
        return wire.handle(call);
      });
      final state = p.f.state,
          choices = (await p.f.state.headphoneChoices(() => true))!;
      final split = choices.outputs.single;
      choices.choose(split);
      final opening = state.activateSignedQueueTransport(() => true);
      Future<void>? retirement;
      try {
        await entered.future.timeout(const Duration(seconds: 2));
        if (choice == 'retired') {
          retirement = state.retireAccount();
          choices.choose(split);
        } else if (choice != 'activate refused') {
          choices.choose(choice == 'stereo' ? null : split);
        }
      } finally {
        release.complete();
      }
      if (choice == 'activate refused') {
        await expectLater(opening, throwsA(isA<PlatformException>()));
      } else {
        expect(await opening, choice == 'same split');
      }
      await retirement;
      final retained = choice == 'same split' || choice == 'activate refused';
      expect(opens, retained ? 1 : 0);
      expect(state.nextHeadphoneOutput, retained ? same(split) : isNull);
    });
  }
  test(
      'paired passive B endpoint is valid only for stopped held CUE or genuine EOF',
      () async {
    Map<String, dynamic>? cursor;
    final seen = <String>[];
    int reads = 0, reservations = 0;
    final p = await _PairFixture.create(binding, 'a', wrap: (wire, call) async {
      seen.add(call.method);
      final args = Map<String, dynamic>.from(call.arguments as Map);
      if (call.method == 'activate') {
        return {...await wire.handle(call) as Map, 'transportCueVersion': 1};
      }
      if (call.method == 'transportCueState') {
        return {...args, 'status': 'unavailable'};
      }
      if (call.method == 'deckBObserve' && cursor != null) {
        reads++;
        return cursor;
      }
      if (call.method == 'primarySnapshot') {
        return {
          ...wire._reply(wire.rows['2'] as Map),
          'structuralSequence': cursor!['structuralSequence']
        };
      }
      if (call.method == 'primaryContinue') {
        reservations++;
        return {'token': args['token'], 'drained': false, 'status': 'deferred'};
      }
      if (call.method == 'park') return {'parked': true};
      if (call.method == 'close') {
        return {'token': args['token'], 'drained': true};
      }
      return wire.handle(call);
    });
    final b = await p.load(), original = p.wire._peerCursor!;
    final end = (original['sourceFrames'] as int).toDouble();
    cursor = original;
    final bank = p.f.state.captureSignedQueueHotCues(
        DesktopDjSlot.b, null, b, () => true, () => true)!;
    try {
      for (final bad in [
        {'sourceFrame': end},
        {'sourceFrame': end, 'playing': true, 'cueAudition': true},
        {'sourceFrame': end + 1, 'cueAudition': true},
        {'sourceFrame': double.nan, 'cueAudition': true},
      ]) {
        cursor = {...original, ...bad};
        final before = reads;
        await _waitStraight(() => reads > before + 1, seen);
        expect(b.positionMs, 0);
        expect(bank.transportCueActive, false);
      }
      cursor = {...original, 'sourceFrame': end, 'cueAudition': true};
      final before = reads;
      await _waitStraight(() => reads > before + 1, seen);
      expect(b.positionMs, 2000);
      expect(bank.transportCueActive, true);
      expect(await p.continueWith(b), false);
      expect(reservations, 0);
      cursor = original;
      await _waitStraight(() => b.pausedAtStart, seen);
      expect(bank.transportCueActive, false);
      cursor = {
        ...original,
        'sourceFrame': end,
        'cueAudition': true,
        'eof': true,
        'naturalEndCount': 1
      };
      final malformed = reads;
      await _waitStraight(() => reads > malformed + 1, seen);
      expect(b.pausedAtStart, true);
      cursor = original;
      expect(await p.continueWith(b), false);
      expect(reservations, 1);
      cursor = {
        ...original,
        'sourceFrame': end,
        'eof': true,
        'naturalEndCount': 1
      };
      await _waitStraight(() => b.positionMs == 2000, seen);
      expect(bank.transportCueActive, false);
    } finally {
      bank.dispose();
    }
  });
  for (final mode in ['unadmitted', 'withdrawn', 'audition', 'new traversal']) {
    test('stereo EOF while A CUE is pending: $mode', () async {
      final seen = <String>[],
          entered = Completer<void>(),
          release = Completer<void>();
      int ends = 0, eofReads = 0;
      bool ended = false, moved = false;
      Map<Object?, Object?>? eofSnapshot;
      final p = await _PairFixture.create(binding, 'a', activate: false,
          wrap: (wire, call) async {
        final args = Map<String, Object?>.from(call.arguments as Map);
        seen.add(call.method);
        switch (call.method) {
          case 'activate':
            return {
              ...await wire.handle(call) as Map,
              'transportCueVersion': 1
            };
          case 'transportCueState':
            return {
              ...args,
              ...wire._reply(wire.rows['2'] as Map),
              'status': 'ready'
            };
          case 'transportCueSubmit':
            entered.complete();
            await release.future;
            return {
              'token': args['token'],
              'slot': args['slot'],
              'status': 'not_submitted'
            };
          case 'transportCueCancel':
            return {...args, 'status': 'cancelled'};
          case 'park':
            return {'parked': true};
          case 'close':
            return {
              'token': args['token'],
              'drained': true,
              'snapshot': eofSnapshot
            };
          case 'snapshot' when ended:
            eofReads++;
            final base = await wire.handle(call) as Map;
            return eofSnapshot = {
              ...base,
              'playing': false,
              'rendererPlaying': false,
              'eof': true,
              'cueAudition': mode == 'audition' && !release.isCompleted,
              'naturalEndCount': 1,
              if (moved) ...{
                'traversalRevision': 111,
                'structuralSequence': 111
              },
              'sourceFrame': (base['sourceFrames'] as int).toDouble()
            };
        }
        return wire.handle(call);
      });
      final state = p.f.state;
      final sub = p.f.engine.signedQueueEnds.listen((_) => ends++);
      addTearDown(sub.cancel);
      expect(
          await state.activateSignedQueueTransport(() => true,
              straightPlay: false),
          true);
      final bank = state.captureSignedQueueHotCues(
          DesktopDjSlot.a, null, null, () => true, () => true)!;
      try {
        await _waitStraight(() => bank.transportCue.ready, seen);
        final up = bank.transportCue.pressAction(() => true)!()!;
        await entered.future.timeout(const Duration(seconds: 2));
        ended = true;
        await _waitStraight(() => eofReads >= 3, seen);
        expect(ends, 0);
        if (mode == 'withdrawn') {
          state.setEndOfQueueMode(EndOfQueueMode.similarRadio);
        }
        moved = mode == 'new traversal';
        up();
        release.complete();
        if (mode == 'unadmitted') {
          await _waitStraight(() => p.f.plays.length == 2, seen);
          expect(ends, 1);
          expect(state.currentIndex, 1);
          expect(seen.where((m) => m == 'close'), hasLength(1));
        } else {
          final before = eofReads;
          await _waitStraight(() => eofReads > before + 3, seen);
          expect(ends, 0);
          expect(seen, isNot(contains('close')));
          expect(p.f.plays, hasLength(1));
        }
      } finally {
        if (!release.isCompleted) release.complete();
        bank.dispose();
      }
    });
  }
  for (final mode in [
    'returned A',
    'phones only',
    'wrong epoch',
    'paused peer',
    'lagging playing peer',
    'lagging changed peer',
    'lagging uncertified peer',
    'pending B CUE',
    'pending B CUE withdrawn',
    'deferred then up',
    'deferred withdrawn',
    'deferred frontier changed',
    'deferred EOF withdrawn',
    'deferred detached peer',
    'first frontier changed behind reservation',
    'budget expired',
    'route ABA after deferral',
    'uncertain close',
    'deferred account',
    'tail deferred Next',
    'tail deferred Radio',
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
      final heldRetry = Completer<void>(),
          releaseRetry = Completer<void>(),
          retryDelivered = Completer<void>();
      final routeAba = mode == 'route ABA after deferral';
      final firstChanged = mode == 'first frontier changed behind reservation';
      final expired = mode == 'budget expired';
      final deferred = mode.contains('deferred') || routeAba;
      int probeCalls = 0, nativeRoute = 1;
      int? refusedRoute;
      final pendingCue = mode.startsWith('pending B CUE');
      final radio =
          mode.startsWith('tail deferred') ? RadioRequestFixture() : null;
      bool ended = false, viewCurrent = true, clear = false, changed = false;
      int deferredReads = 0, terminalCalls = 0;
      int eofReads = 0;
      final lagging = mode.startsWith('lagging');
      bool deliverPeerEnd = false;
      int oldPeerReads = 0;
      var withdrawEof = false;
      MacosSignedQueueDeckB? peer;
      Map<Object?, Object?>? last;
      Map<String, dynamic>? peerCursor;
      final p = await _PairFixture.create(binding, 'a',
          activate: false, radio: radio, wrap: (wire, call) async {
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
        if (call.method == 'deckBDetach' && mode == 'deferred detached peer') {
          return {...args, 'status': 'drained'};
        }
        if (call.method == 'park') return {'parked': true};
        if (call.method == 'close' && args['terminalObservation'] != true) {
          return {
            'token': args['token'],
            'drained': true
          }; // deliberate retirement
        }
        if (ended &&
            call.method == 'deckBObserve' &&
            peerCursor != null &&
            last != null) {
          if (lagging && !deliverPeerEnd) {
            oldPeerReads++;
            return peerCursor;
          }
          return peerCursor = {
            ...peerCursor!,
            'renderedFrames': last!['renderedFrames'],
            if (lagging) ...{
              'sourceFrame': (peerCursor!['sourceFrames'] as int).toDouble(),
              'playing': false,
              'eof': true,
              'naturalEndCount': 1,
              if (mode == 'lagging changed peer') ...{
                'traversalRevision': (last!['structuralSequence'] as int) + 1,
                'structuralSequence': (last!['structuralSequence'] as int) + 1
              }
            },
          };
        }
        if (pendingCue) {
          switch (call.method) {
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
          if (args.containsKey('deferredCutoffSequence')) probeCalls++;
          final base = await wire.handle(call) as Map;
          if (terminalCalls > 0 && deferred) deferredReads++;
          if (mode == 'tail deferred Next' && deferredReads == 3) {
            heldRetry.complete();
            await releaseRetry.future;
            expectSync(clear && nativeRoute == refusedRoute, true);
            expectSync(
                args['deferredCutoffSequence'], last!['structuralSequence']);
            retryDelivered.complete();
          }
          return last = {
            ...base,
            if (deferred && args.containsKey('deferredCutoffSequence'))
              'deferredCutoffReady': clear && nativeRoute == refusedRoute,
            if (changed)
              'structuralSequence': (base['structuralSequence'] as int) + 1,
            'playing': false,
            'rendererPlaying': false,
            'eof': !withdrawEof,
            'naturalEndCount': 1,
            if (peerCursor != null)
              'structuralSequence': peerCursor!['structuralSequence'],
            'sourceFrame': (base['sourceFrames'] as int).toDouble(),
            'renderedFrames':
                (base['renderedFrames'] as int) + (base['sourceFrames'] as int)
          };
        }
        if (call.method == 'close') {
          terminalCalls++;
          if (firstChanged) {
            closing.complete();
            await release
                .future; // Native pair advanced; no Dart poll observed it.
            final protected =
                args['observedCutoffSequence'] == last!['structuralSequence'];
            return {
              'token': args['token'],
              'drained': !protected,
              if (protected) 'status': 'deferred'
            };
          }
          expectSync(args, {
            'token': last!['token'],
            'terminalObservation': true,
            if (terminalCalls == 1)
              'observedCutoffSequence': last!['structuralSequence'],
            if (deferred && terminalCalls > 1)
              'deferredCutoffSequence': last!['structuralSequence']
          });
          if (mode == 'uncertain close') {
            return {
              'token': args['token'],
              'drained': false,
              'status': 'deferred',
              'unexpected': true
            };
          }
          if ((deferred || expired) && terminalCalls == 1) {
            refusedRoute = nativeRoute;
            return {
              'token': args['token'],
              'drained': false,
              'status': 'deferred',
              if (deferred)
                'deferredCutoffSequence': last!['structuralSequence'],
            };
          }
          closing.complete();
          await release.future;
          return {
            'token': args['token'],
            'drained': true,
            if (!mode.endsWith('phones only') &&
                mode != 'lagging uncertified peer')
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
                      key: peerCursor![key],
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
        if (!releaseRetry.isCompleted) releaseRetry.complete();
      });
      final state = p.f.state;
      final crossings = <String?>[];
      final subscription = p.f.engine.signedQueueEnds
          .listen((clip) => crossings.add(clip.queueItemId));
      addTearDown(subscription.cancel);
      if (radio != null) {
        p.f.paths.overrides.addAll({90: null, 91: null});
        state.setEndOfQueueMode(EndOfQueueMode.similarRadio);
      }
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
      if (pendingCue) {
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
          if (mode == 'pending B CUE withdrawn') {
            final original = state.endOfQueueMode;
            state.setEndOfQueueMode(EndOfQueueMode.similarRadio);
            state.setEndOfQueueMode(original); // same value, new user intent
          }
          up();
          pressRelease.complete(); // no FIFO admission, no new EOF
          if (mode == 'pending B CUE withdrawn') {
            final before = eofReads;
            await _waitStraight(
                () => bank.transportCue.ready && eofReads > before + 2, seen);
            expect(terminalCalls, 0);
            expect(crossings, isEmpty);
            expect(p.f.plays, hasLength(1));
            return;
          }
          await closing.future.timeout(const Duration(seconds: 2));
        } finally {
          if (!pressRelease.isCompleted) pressRelease.complete();
          bank.dispose();
        }
      }
      if (mode.endsWith('peer')) {
        peer = await p.load();
        if (lagging) expect(await peer.setPlaying(true), true);
        peerCursor = p.wire._peerCursor!;
      }
      ended = true;
      if (lagging) {
        await _waitStraight(() => eofReads >= 3, seen);
        expect(terminalCalls, 0);
        expect(crossings, isEmpty);
        deliverPeerEnd = true;
        if (mode == 'lagging changed peer') {
          final before = eofReads;
          await _waitStraight(() => eofReads > before + 3, seen);
          expect(terminalCalls, 0);
          expect(crossings, isEmpty);
          expect(p.f.plays, hasLength(1));
          return;
        }
      }
      if (firstChanged || expired || routeAba) {
        if (firstChanged) {
          await closing.future.timeout(const Duration(seconds: 2));
          release.complete();
        }
        if (routeAba) {
          await _waitStraight(() => probeCalls > 0, seen);
          nativeRoute++; // Closed and reopened between samples. The view looks identical.
          clear = true;
        }
        final before = eofReads;
        await _waitStraight(
            () =>
                (terminalCalls > 0 && eofReads > before + 4) ||
                !state.signedQueueTransportInUse ||
                seen.contains('park'),
            seen);
        expect(state.signedQueueTransportInUse, true,
            reason: 'unseen pair frontier must not drain');
        expect(seen, isNot(contains('park')));
        expect(terminalCalls, 1);
        if (routeAba) {
          expect(probeCalls, greaterThan(0));
        } else {
          expect(probeCalls, 0);
        }
        expect(state.currentIndex, 0);
        expect(p.f.plays, hasLength(1));
        return;
      }
      if (mode == 'uncertain close') {
        await _waitStraight(() => seen.contains('park'), seen);
        expect(terminalCalls, 1);
        expect(crossings, [state.snapshot.cues.first.queueItemId]);
        expect(p.f.plays, hasLength(1));
        return;
      }
      if (deferred) {
        await _waitStraight(() => deferredReads >= 3, seen);
        expect(terminalCalls, 1,
            reason: 'unchanged blocker is not another Close');
        expect(p.f.plays, hasLength(1));
        expect(radio?.radioRequests ?? [], isEmpty);
        if (mode == 'deferred account' || mode == 'tail deferred Next') {
          if (mode == 'deferred account') {
            await state.retireAccount();
            expect(state.queue, isEmpty);
          } else {
            await heldRetry.future;
            await state
                .skipToNext(); // Drains the lease, so no new poll can start.
            final closes = seen.where((m) => m == 'close').length;
            expect(closes,
                2); // One deferred cutoff plus the deliberate retirement.
            clear =
                true; // Deliver the in-flight read after Next, at the original frontier.
            releaseRetry.complete();
            await retryDelivered.future;
            await Future<void>.delayed(Duration.zero);
            expect(seen.where((m) => m == 'close'), hasLength(closes));
            expect(state.currentIndex, 0);
            expect(radio!.radioRequests, isEmpty);
          }
          expect(terminalCalls, 1);
          expect(p.f.plays, hasLength(1));
          return;
        }
        if (mode == 'deferred detached peer') {
          expect(await peer!.detach(), true);
          expect(peer.isCurrent, false);
        }
        changed = mode == 'deferred frontier changed';
        withdrawEof = mode == 'deferred EOF withdrawn';
        if (mode == 'deferred withdrawn') viewCurrent = false;
        clear = true;
        if (changed || !viewCurrent || withdrawEof || peer != null) {
          final before = deferredReads;
          await _waitStraight(() => deferredReads > before + 2, seen);
          // Reopening the projection cannot re-adopt the old crossing.
          viewCurrent = true;
          withdrawEof = false; // same counter cannot recreate a withdrawn EOF
          await _waitStraight(() => deferredReads > before + 5, seen);
          expect(terminalCalls, 1);
          expect(p.f.plays, hasLength(1));
          return;
        }
      }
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
          mode == 'lagging playing peer' ||
          mode == 'successor selection' ||
          mode == 'pending B CUE' ||
          mode == 'deferred then up') {
        await _waitStraight(() => p.f.plays.length == 2, seen);
        expect(state.currentIndex, 1);
        expect(state.snapshot.currentCueId, state.snapshot.cues[1].cueId);
        expect(state.isPlaying, true);
        expect(p.f.plays.last.source, p.peerFile.uri);
      } else if (mode == 'tail deferred Radio') {
        await _waitStraight(() => p.f.plays.length == 2, seen);
        expect(radio!.radioRequests, hasLength(1));
        expect(radio.signingBatches, [
          [91]
        ]);
        expect((state.recommendations!.rows!.single as OwnedPick).track.id, 90);
        expect(state.queue.last.id, '91');
        expect(p.f.plays.last.source, Uri.parse('https://example.com/91.mp3'));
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
      if (lagging) expect(oldPeerReads, greaterThan(0));
      expect(seen.where((m) => m == 'close'), hasLength(deferred ? 2 : 1));
      expect(crossings, [state.snapshot.cues.first.queueItemId],
          reason: 'a retry is not a new EOF');
    });
  }
  for (final mode in [
    'split',
    'blend',
    'blend activation only',
    'blend discovery only',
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
      final blends = <double>[];
      var blendSequence = 0, masterShare = 0.0;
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
                    mode != 'stereo'
                        ? {'uid': 'fixture:flx4', 'nominalRateHz': 48000}
                        : null);
                return wire.handle(MethodCall('prepare', args));
              case 'activate':
                return {
                  ...await wire.handle(call) as Map,
                  'pflInputVersion': 1,
                  if (mode == 'blend' || mode == 'blend activation only')
                    'pflBlendVersion': 1,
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
                  if (side == 'A' &&
                      (mode == 'blend' || mode == 'blend discovery only')) ...{
                    'pflBlendVersion': 1,
                    'blendSequence': blendSequence,
                    'masterShare': masterShare,
                  },
                  'stateSequence': sequences[side]
                };
              case 'pflBlendSubmit':
                expectSync(mode, 'blend');
                expectSync(side, 'A');
                final value = args['masterShare'] as double;
                expectSync(args, {...key, 'masterShare': value});
                blends.add(value);
                return {
                  ...key,
                  'status': 'submitted',
                  'sequence': 30 + blends.length
                };
              case 'pflBlendObserve':
                final seq = 30 + blends.length;
                expectSync(args, {...key, 'sequence': seq});
                final ack = {
                  ...key,
                  'status': 'applied',
                  'sequence': seq,
                  'structuralSequence': seq,
                  'masterShare': blends.last
                };
                if (blends.length == 1) {
                  switch (++observes) {
                    case 1:
                      return {
                        ...ack,
                        'sequence': seq - 1,
                        'structuralSequence': seq + 1
                      };
                    case 2:
                      return {...ack, 'structuralSequence': seq - 1};
                    case 3:
                      return {...ack, 'generation': 59};
                    case 4:
                      return {...ack, 'outputEpoch': 2};
                    case 5:
                      return {...ack, 'masterShare': 1.0};
                  }
                  await exact.future;
                }
                blendSequence = seq;
                if (blends.last == .25) {
                  masterShare = 0;
                  states.updateAll((_, value) => false);
                  sequences.updateAll((_, value) => seq);
                  return {
                    ...key,
                    'status': 'refused',
                    'sequence': seq,
                    'structuralSequence': seq
                  };
                }
                masterShare = blends.last;
                return ack;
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
                  tester
                          .widget<FilledButton>(_rk('queue_dj_activate'))
                          .onPressed !=
                      null &&
                  find.text('Next open: Split').evaluate().isNotEmpty);
          expect(prepares, 0);
          expect(state.isPlaying, true);
          expect(closed, 0);
          expect(state.signedQueueTransportInUse, false);
          await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
          await _routeUntil(
              tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
          expect(prepares, 1);
          expect(state.nextHeadphoneOutput, isNull);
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
        final blend = _rk('queue_dj_headphone_blend');
        if (mode.startsWith('blend')) {
          await _routeUntil(tester, () => ready('A') && ready('B'));
          if (mode != 'blend') {
            expect(blend, findsNothing);
            expect(blends, isEmpty);
            return;
          }
          bool shows(String label) => find
              .descendant(of: blend, matching: find.text(label))
              .evaluate()
              .isNotEmpty;
          Future<void> chooseShare(double share) async {
            await tester.tap(blend);
            final item = _rk('queue_dj_blend_$share');
            await _routeUntil(
                tester, () => item.hitTestable().evaluate().isNotEmpty);
            if (share == .5) await _routeCapture(tester, 'blend-menu');
            await tester.runAsync(() => tester.tap(item));
          }

          expect(shows('Cue only'), isTrue);
          await tester.runAsync(() => tester.tap(_rk('queue_dj_headphone_B')));
          await _routeUntil(tester, () => button('B').isSelected == true);
          await chooseShare(.5);
          await _routeUntil(tester, () => observes == 6);
          expect(blends, [.5]);
          expect(shows('Cue only'), isTrue);
          expect(tester.widget<TextButton>(blend).onPressed, isNull);
          exact.complete();
          await _routeUntil(tester, () => shows('50% master'));
          await _routeCapture(tester, 'blend-ack');
          expect(button('B').isSelected, isTrue);
          await chooseShare(1);
          await _routeUntil(tester, () => shows('Master only'));
          await chooseShare(0);
          await _routeUntil(tester, () => shows('Cue only'));
          await chooseShare(.75);
          await _routeUntil(tester, () => shows('75% master'));
          await chooseShare(.25);
          await _routeUntil(
              tester,
              () =>
                  shows('Cue only') &&
                  ready('B') &&
                  button('B').isSelected == false);
          expect(blends, [.5, 1, 0, .75, .25]);
          expect(writes, [('B', true, null)]);
          expect(fixture.wire.count('deckBPlay'), 0);
        } else if (mode == 'split') {
          expect(blend, findsNothing);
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
          expect(blend, findsNothing);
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
