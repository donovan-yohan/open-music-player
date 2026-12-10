part of 'signed_queue_core_test.dart';

void _transportCueRouteCase(TestWidgetsFlutterBinding binding) {
  _mountedTransportCue(binding);
  _mountedTransportCue(binding, rolling: true);
  _mountedTransportCue(binding, rawEof: true);
  _mountedTransportCue(binding, stereoEof: true);
  for (final side in ['A', 'B']) {
    _mountedTransportCue(binding, audition: side);
  }
}

void _mountedTransportCue(TestWidgetsFlutterBinding binding,
    {String? audition,
    bool rolling = false,
    bool rawEof = false,
    bool stereoEof = false}) {
  testWidgets(
      stereoEof
          ? 'mounted stereo EOF reserves before parking and resumes the same crossing after Up'
          : rawEof
              ? 'mounted split EOF refusal preserves physical B input and later EOF'
              : rolling
                  ? 'mounted rolling A transport CUE needs no Release'
                  : audition == null
                      ? 'mounted Queue transport CUE: linked pointer and FLX4 release on both decks'
                      : 'mounted Queue transport CUE $audition fences Continue and Mix in',
      (tester) async {
    _retirementContactViewport(tester);
    await loadFlightFonts(tester);
    const ids = {
      'A': {'sourceId': 19, 'generation': 5},
      'B': {'sourceId': 27, 'generation': 6}
    };
    final rev = {'A': 2, 'B': 4},
        seq = <String, int>{},
        reads = <String, int>{};
    final contacts = <String, String>{};
    final ordinaryPlaying = <String, bool>{};
    final auditions = <String, bool>{};
    var passiveAReads = 0, endCount = 0, parks = 0, rawPolls = 0;
    bool atEnd = false, released = false;
    int retryPolls = 0;
    final reservations = <Map<String, dynamic>>[];
    bool loseRelease = false, releaseNotSubmitted = false;
    bool loseAdmittedRelease = false, observeUnknownRelease = false;
    Map<String, dynamic>? unsubmittedRelease;
    final submissions = <Map<String, dynamic>>[];
    var serial = 1000,
        closes = 0,
        starts = 0,
        moves = 0,
        rawAudition = false,
        freshRead = false,
        injectFresh = false,
        preflight = false,
        bPlays = false,
        wrongRelease = false,
        staleReleaseReads = 0,
        bReady = false,
        exact = true,
        staging = false,
        cancelled = 0;
    _Hold? outgoingPress;
    Map<String, Object>? offer;
    Map<String, dynamic>? bCursor, eofCursor;
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'b', activate: false,
            wrap: (wire, call) async {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final slot = args['slot'];
          final envelope = {'token': args['token'], 'slot': slot};
          final command = {
            ...envelope,
            'outputEpoch': 1,
            ...?ids[slot],
            'commandTraversalRevision': args['traversalRevision'],
            'targetFrame': args['targetFrame'],
            'operation': args['operation']
          };
          Map<String, dynamic> cursor(Map reply, String side) {
            ordinaryPlaying[side] = side == 'B' && audition != null
                ? bPlays
                : reply['playing'] == true;
            return {
              ...Map<String, dynamic>.from(reply),
              'traversalRevision': rev[side],
              'structuralSequence': serial,
              'renderedFrames':
                  (rawEof || stereoEof) ? 2000 + endCount * 480000 : 2000,
              if ((rawEof || stereoEof) && side == 'A') ...{
                'naturalEndCount': endCount,
                if (atEnd) ...{
                  'eof': true,
                  'playing': false,
                  'rendererPlaying': false,
                  'sourceFrame': (reply['sourceFrames'] as int).toDouble()
                },
              },
              if (audition != null && side == 'B') 'playing': bPlays,
              if (audition == side &&
                  (rawAudition || (preflight && injectFresh))) ...{
                'cueAudition': true,
                'playing': false,
                if (side == 'A') 'rendererPlaying': true,
              },
            };
          }

          if (rawEof && call.method == 'pflOutputs') {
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
          if (rawEof && call.method == 'prepare' && args['generation'] == 5) {
            expectSync(args.remove('headphoneOutput'),
                {'uid': 'fixture:flx4', 'nominalRateHz': 48000});
            return wire.handle(MethodCall('prepare', args));
          }
          if (call.method == 'primarySnapshot') {
            preflight = injectFresh;
            final base = await wire.handle(
                MethodCall('snapshot', {'token': args['token']})) as Map;
            if (preflight && audition == 'A') freshRead = true;
            return cursor(base, 'A');
          }
          if (call.method == 'primaryPause') {
            final reply = await wire.handle(call) as Map;
            ++serial;
            return cursor(reply, 'A');
          }
          if (audition != null) {
            switch (call.method) {
              case 'deckBObserve' when bCursor != null:
                if (preflight && audition == 'B') freshRead = true;
                return cursor(bCursor!, 'B');
              case 'deckBPlay':
                expectSync(args['traversalRevision'], rev['B']);
                bPlays = true;
                return {...args, 'status': 'submitted', 'sequence': ++serial};
              case 'primaryContinue':
                closes++;
                expectSync(args['peerTraversal'], rev['B']);
                expectSync(args['primaryTraversal'], rev['A']);
                if (audition == 'B' && closes == 1) {
                  return {
                    'token': args['token'],
                    'drained': false,
                    'status': 'deferred'
                  };
                }
                return {'token': args['token'], 'drained': true}; // no selector
              case 'mixerState' when bReady:
                return {
                  'token': args['token'],
                  'status': 'ready',
                  'outputEpoch': 1,
                  'slotA': ids['A'],
                  'slotB': ids['B'],
                  'mixInVersion': 1
                };
              case 'mixerSubmit':
                expectSync(args['operation'], 'crossfader');
                moves++;
                return {
                  'token': args['token'],
                  'status': 'submitted',
                  'outputEpoch': 1,
                  'sequence': ++serial
                };
              case 'mixerObserve':
                return {
                  ...args,
                  'status': 'applied',
                  'structuralSequence': args['sequence']
                };
              case 'mixerStartIncoming':
                starts++;
                return {'token': args['token'], 'status': 'unavailable'};
            }
          }
          switch (call.method) {
            case 'flx4RouteAuthority':
              return null;
            case 'flx4Input':
              rawPolls++;
              final e = offer;
              offer = null;
              return {
                'token': args['token'],
                'status': e == null ? 'idle' : 'intent',
                'cueContacts': Map.of(contacts),
                ...?e
              };
            case 'close' when stereoEof:
              reservations.add(args);
              return {
                'token': args['token'],
                'drained': released || args['terminalObservation'] != true,
                if (released) 'snapshot': eofCursor,
                if (!released && args['terminalObservation'] == true) ...{
                  'status': 'deferred',
                  'deferredCutoffSequence': serial,
                },
              }; // Stereo does not need a split master certificate.
            case 'snapshot'
                when stereoEof && args.containsKey('deferredCutoffSequence'):
              expectSync(args['deferredCutoffSequence'], serial);
              retryPolls++;
              final base = await wire.handle(
                  MethodCall('snapshot', {'token': args['token']})) as Map;
              return {...cursor(base, 'A'), 'deferredCutoffReady': released};
            case 'close' when rawEof && args['terminalObservation'] == true:
              closes++;
              if (closes == 1) {
                return {
                  'token': args['token'],
                  'status': 'deferred',
                  'drained': false,
                  'deferredCutoffSequence': args['observedCutoffSequence'],
                };
              }
              expectSync(endCount, 2,
                  reason: 'a deferred crossing is not a new natural end');
              return {
                'token': args['token'],
                'drained': true,
                'terminal': {
                  'schema': 1,
                  'onAir': 'AEnded',
                  'outputEpoch': 1,
                  'renderedFrames': eofCursor!['renderedFrames'],
                  'structuralSequence': serial,
                  'slotA': eofCursor,
                  'slotB': cursor(bCursor!, 'B'),
                },
              };
            case 'close':
            case 'park':
              if (call.method == 'park') parks++;
              return {
                'token': args['token'],
                'drained': call.method == 'close'
              };
            case 'transportCueState':
              return slot == 'B' && !bReady
                  ? {...envelope, 'status': 'pending'}
                  : {
                      ...envelope,
                      'status': staging ? 'stageable' : 'ready',
                      'outputEpoch': 1,
                      ...ids[slot]!,
                      'traversalRevision': rev[slot]
                    };
            case 'transportCueSubmit':
              if (args['operation'] == 'release' && loseRelease) {
                loseRelease = false;
                releaseNotSubmitted = true;
                unsubmittedRelease = Map.of(args);
                throw PlatformException(code: 'reply_lost');
              }
              if (outgoingPress case final hold?) {
                expectSync(slot, audition == 'A' ? 'B' : 'A');
                expectSync(args['operation'], 'press');
                hold.entered.complete();
                await hold.release.future;
                return {...envelope, 'status': 'not_submitted'};
              }
              if (staging) {
                reads[slot as String] = -1;
                return {...command, 'status': 'staging'};
              }
              expectSync(args['outputEpoch'], 1);
              expectSync(args['sourceId'], ids[slot]!['sourceId']);
              expectSync(args['generation'], ids[slot]!['generation']);
              expectSync(args['targetFrame'], 0.0);
              expectSync(args['traversalRevision'], rev[slot]);
              auditions[slot as String] =
                  args['operation'] == 'press' && ordinaryPlaying[slot] != true;
              if (args['operation'] == 'release' &&
                  unsubmittedRelease != null) {
                expectSync(args, unsubmittedRelease);
                unsubmittedRelease = null;
              }
              submissions.add(args);
              seq[slot] = ++serial;
              if (args['operation'] == 'release' && loseAdmittedRelease) {
                loseAdmittedRelease = false;
                observeUnknownRelease = true;
                throw PlatformException(code: 'admitted_reply_lost');
              }
              return {...command, 'status': 'submitted', 'sequence': serial};
            case 'transportCueCancel':
              cancelled++;
              return {...envelope, 'status': 'cancelled'};
            case 'transportCueCommit':
              fail('released staging must never commit');
            case 'transportCueObserve':
              if (args['operation'] == 'release' && releaseNotSubmitted) {
                releaseNotSubmitted = false;
                return {...envelope, 'status': 'not_submitted'};
              }
              final op = args['operation'], n = seq[slot]!;
              final last =
                  Map.of(submissions.lastWhere((v) => v['slot'] == slot))
                    ..remove('flx4Intent');
              if (op == 'release' && observeUnknownRelease) {
                expectSync(args, last); // historical admission, no resubmit
                observeUnknownRelease = false;
              } else {
                expectSync(args, {...last, 'sequence': n});
              }
              reads[slot as String] = n;
              if (exact) {
                rev[slot] = n;
                if (slot == audition) rawAudition = op == 'press';
              }
              if (wrongRelease && op == 'release') staleReleaseReads++;

              return {
                ...command,
                'status': 'applied',
                if (wrongRelease && op == 'release')
                  'generation': ids[slot]!['generation']! - 1,
                'sequence': exact ? n : n - 1,
                'structuralSequence': n + 1,
                'traversalRevision': n,
                'audition': auditions[slot]
              };
          }
          if (call.method == 'deckBObserve' && bCursor != null) {
            return cursor(bCursor!, 'B');
          }
          final reply = await wire.handle(call);
          if (call.method == 'play' || call.method == 'activate') {
            ordinaryPlaying['A'] = (reply as Map)['playing'] == true;
          }
          if (call.method == 'activate') {
            return {
              ...reply as Map,
              'transportCueVersion': 1,
              if (audition != null) 'mixInVersion': 1,
              'flx4BasicInput': true
            };
          }
          if (call.method == 'snapshot') {
            passiveAReads++;
            final value = cursor(reply as Map, 'A');
            if ((rawEof || stereoEof) && atEnd) eofCursor = value;
            return value;
          }
          if (call.method == 'deckBObserve' &&
              reply is Map<String, dynamic> &&
              reply['status'] == 'cursor') {
            bCursor = reply;
          }
          return reply;
        })))!;
    final state = fixture.f.state;
    Finder cell(String side) => _rk('queue_dj_cue_$side');
    Semantics semantics(String side) => tester.widget<Semantics>(
        find.ancestor(of: cell(side), matching: find.byType(Semantics)).first);
    bool can(String side) =>
        cell(side).evaluate().isNotEmpty &&
        semantics(side).properties.enabled == true &&
        semantics(side).properties.selected != true;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    try {
      await _mountQueue(tester, state);
      if (rawEof) {
        final choices =
            (await tester.runAsync(() => state.headphoneChoices(() => true)))!;
        choices.choose(choices.outputs.single);
      }
      if (stereoEof) {
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(tester, () => can('A') && rawPolls > 0);
        final ordinary = fixture.f.plays.length;
        // Native has the physical Down at the crossing; no Flutter contact yet.
        atEnd = true;
        endCount = 1;
        await _routeUntil(tester, () => reservations.isNotEmpty);
        final token = reservations.first['token'];
        expect(reservations, [
          {
            'token': token,
            'terminalObservation': true,
            'observedCutoffSequence': serial
          }
        ]);
        final before = rawPolls;
        await _routeUntil(tester, () => rawPolls > before && retryPolls >= 2);
        expect((
          parks,
          reservations.length,
          state.currentIndex,
          fixture.f.plays.length
        ), (
          0,
          1,
          0,
          ordinary
        ));
        expect(state.signedQueueTransportInUse, true);
        released = true;
        await _routeUntil(tester, () => fixture.f.plays.length > ordinary);
        expect(reservations.skip(1), [
          {
            'token': token,
            'terminalObservation': true,
            'deferredCutoffSequence': serial
          }
        ]);
        expect((parks, state.currentIndex, fixture.f.plays.length),
            (0, 1, ordinary + 1));
        expect(fixture.f.plays.last.source, fixture.peerFile.uri);
        return;
      }
      await _retirementContactOpenPair(tester, fixture);
      await _routeUntil(tester, () => can('A'));
      expect(can('B'), false);
      bReady = true;
      await _routeUntil(tester, () => can('B'));
      if (rawEof) {
        final ordinary = fixture.f.plays.length;
        atEnd = true;
        endCount = 1;
        await _routeUntil(tester, () => closes == 1);
        final before = rawPolls, snapshots = passiveAReads;
        await _routeUntil(
            tester, () => rawPolls > before && passiveAReads > snapshots);
        expect((parks, state.signedQueueTransportInUse), (0, true));
        contacts['B'] = 'held-b';
        offer = {
          'outputEpoch': 1,
          'slot': 'B',
          'slotB': ids['B']!,
          'intent': 'held-b',
          'operation': 'cuePress',
          'traversalRevision': rev['B']!
        };
        await _routeUntil(
            tester, () => semantics('B').properties.selected == true);
        final pressSeq = reads['B'];
        contacts.clear();
        await _routeUntil(
            tester,
            () =>
                submissions.length == 2 && reads['B'] == seq['B'] && can('B'));
        expect(submissions.map((s) => s['operation']), ['press', 'release']);
        expect(submissions.last['traversalRevision'], pressSeq);
        expect((parks, closes, fixture.f.plays.length), (0, 1, ordinary));
        // A fresh ordinary traversal rolls before its own distinct native EOF.
        atEnd = false;
        rev['A'] = ++serial;
        await _routeUntil(tester, () => state.isPlaying);
        atEnd = true;
        endCount++;
        await _routeUntil(tester, () => !state.signedQueueTransportInUse);
        await _routeUntil(tester, () => fixture.f.plays.length > ordinary);
        await _routeFrames(tester);
        expect((parks, closes, fixture.f.plays.length), (0, 2, ordinary + 1));
        expect(state.currentIndex, 1);
        expect(fixture.f.plays.last.source, fixture.peerFile.uri);
        return;
      }
      if (audition != null) {
        final other = audition == 'A' ? 'B' : 'A';
        Future<void> tap(String key) async =>
            tester.runAsync(() => tester.tap(_rk(key)));
        if (audition == 'A') {
          await tap('queue_dj_play_B');
          await _routeUntil(tester, () => bPlays && can('B'));
          await tap('queue_dj_play_A');
          await _routeUntil(tester, () => !state.isPlaying && can('A'));
        }
        await tap('queue_dj_mix_$other');
        final cont = _rk('queue_dj_continue'),
            mix = _rk('queue_dj_mix_in_$audition');
        VoidCallback? continuation() =>
            tester.widget<FilledButton>(cont).onPressed;
        VoidCallback? entrance() =>
            tester.widget<OutlinedButton>(mix).onPressed;
        await _routeUntil(
            tester, () => continuation() != null && entrance() != null);
        final retainedContinue = continuation()!, retainedMix = entrance()!;
        final ordinaryPlays = fixture.f.plays.length;
        // Pending CUE on the ordinary outgoing deck: a retained incoming button
        // cannot start its peer while the native Press reply is still outstanding.
        final hold = outgoingPress = _Hold('transportCueSubmit', null);
        final outgoing =
            await tester.startGesture(tester.getCenter(cell(other)));
        await _routeUntil(tester, () => hold.entered.isCompleted);
        try {
          expect(entrance(), isNull);
          expect(continuation(), isNull);
          retainedContinue();
          retainedMix();
          await _routeFrames(tester);
          expect((closes, starts), (0, 0));
        } finally {
          outgoingPress = null;
          hold.release.complete();
          await outgoing.up();
        }
        await _routeUntil(
            tester, () => continuation() != null && entrance() != null);
        exact = false;
        final down =
            await tester.startGesture(tester.getCenter(cell(audition)));
        await _routeUntil(tester, () => reads[audition] != null);
        expect(continuation(), isNull,
            reason: 'pending CUE cannot drain the output');
        expect(entrance(), isNull);
        retainedContinue();
        retainedMix();
        await tester.tap(cont);
        await _routeFrames(tester);
        expect((closes, starts), (0, 0));
        exact = true;
        await _routeUntil(
            tester, () => semantics(audition).properties.selected == true);
        expect(continuation(), isNull);
        retainedContinue();
        retainedMix();
        await tap('queue_dj_mix_$other'); // Manual fader remains independent.
        await _routeUntil(tester, () => moves == 2);
        wrongRelease = true;
        await down.up();
        await _routeUntil(tester, () => staleReleaseReads > 0);
        expect(continuation(), isNull,
            reason: 'foreign release cannot lift this assignment’s hold');
        expect((closes, starts), (0, 0));
        expect(fixture.f.plays.length, ordinaryPlays);
        wrongRelease = false;
        await _routeUntil(
            tester,
            () =>
                can(audition) && continuation() != null && entrance() != null);
        // A CUE visible only in the fresh native pair read also vetoes Close.
        injectFresh = true;
        await tester.runAsync(() => tester.tap(cont));
        await _routeUntil(tester, () => freshRead);
        await _routeFrames(tester);
        expect(closes, 0);
        expect(state.signedQueueTransportInUse, true);
        injectFresh = preflight = false;
        await _routeUntil(tester, () => continuation() != null);
        await tester.runAsync(() => tester.tap(cont));
        if (audition == 'B') {
          await _routeUntil(
              tester,
              () =>
                  find.text('Queue did not resume').evaluate().isNotEmpty &&
                  closes == 1);
          expect(state.signedQueueDeckHostReady, true,
              reason: 'exact native nonadmission keeps signed inputs');
          final before = passiveAReads,
              inputs = rawPolls,
              n = submissions.length;
          await _routeUntil(tester,
              () => passiveAReads > before && rawPolls > inputs && can('B'));
          final gesture =
              await tester.startGesture(tester.getCenter(cell('B')));
          await _routeUntil(
              tester, () => semantics('B').properties.selected == true);
          await gesture.up();
          await _routeUntil(tester, () => can('B') && continuation() != null);
          expect(submissions.skip(n).map((s) => s['operation']),
              ['press', 'release']);
          expect(
              (parks, closes, fixture.f.plays.length), (0, 1, ordinaryPlays));
          await tester.runAsync(() => tester.tap(cont));
        }
        await _routeUntil(tester, () => !state.signedQueueTransportInUse);
        expect(closes, audition == 'B' ? 2 : 1);
        expect(fixture.f.plays.length, ordinaryPlays,
            reason: 'drain without selector cannot resume');
        return;
      }
      // A enters the visit rolling. Its cue jump is not a momentary audition.
      if (rolling) {
        expect(state.isPlaying, true);
        exact = false;
        final gesture = await tester.startGesture(tester.getCenter(cell('A')));
        await _routeUntil(tester, () => reads['A'] != null);
        await gesture.up();
        await _routeFrames(tester);
        await tester.tap(cell('A'));
        await _routeFrames(tester);
        expect(submissions, hasLength(1), reason: 'stale receipt cannot rearm');
        exact = true;
        await _routeUntil(tester, () => rev['A'] == seq['A'] && can('A'));
        await _routeFrames(tester);
        final next = await tester.startGesture(tester.getCenter(cell('A')));
        await _routeUntil(tester, () => submissions.length == 2);
        await next.up();
        await _routeUntil(tester, () => can('A'));
        expect(submissions.map((v) => v['operation']), ['press', 'press'],
            reason: 'rolling A: $ordinaryPlaying / $auditions');
        expect(state.isPlaying, true);
        return;
      }
      // Pause must advance even after the ordinary poll observed this frontier.
      final beforePause = passiveAReads;
      await _routeUntil(tester, () => passiveAReads > beforePause);
      // CUE discovery can precede readiness of ordinary A transport after B opens.
      // Wait for the actual Pause control; a disabled tap sends no command.
      await _routeUntil(
          tester,
          () =>
              can('A') &&
              tester.widget<IconButton>(_rk('queue_dj_play_A')).onPressed !=
                  null);
      await tester.runAsync(() => tester.tap(_rk('queue_dj_play_A')));
      await _routeUntil(tester, () => !state.isPlaying && can('A'));
      loseRelease = true;
      for (final physical in [false, true]) {
        for (final side in ['A', 'B']) {
          final before = submissions.length, prior = rev[side]!;
          loseAdmittedRelease = physical && side == 'B';
          TestGesture? gesture;
          exact = false;
          if (physical) {
            contacts[side] = 'edge-$side';
            offer = {
              'outputEpoch': 1,
              'slot': side,
              'slot$side': ids[side]!,
              'intent': contacts[side]!,
              'operation': 'cuePress',
              'traversalRevision': prior - 1
            };
            await _routeUntil(tester, () => offer == null);
            expect(submissions.length, before);
            offer = {
              'outputEpoch': 1,
              'slot': side,
              'slot$side': ids[side]!,
              'intent': contacts[side]!,
              'operation': 'cuePress',
              'traversalRevision': prior
            };
          } else {
            gesture = await tester.startGesture(tester.getCenter(cell(side)));
          }
          await _routeUntil(
              tester,
              () =>
                  submissions.length == before + 1 && reads[side] == seq[side]);
          final appliedPress = seq[side];
          expect(
              submissions.last['flx4Intent'], physical ? 'edge-$side' : null);
          expect(semantics(side).properties.selected, false);
          if (physical) {
            contacts.remove(side);
          } else {
            await gesture!.up();
          }
          await _routeFrames(tester);
          expect(submissions.length, before + 1);
          exact = true;
          await _routeUntil(
              tester,
              () =>
                  submissions.length == before + 2 &&
                  reads[side] == seq[side] &&
                  can(side));
          expect(submissions.last['operation'], 'release');
          expect(submissions.last.containsKey('flx4Intent'), false);
          expect(submissions.last['traversalRevision'], appliedPress);
          final pressId = submissions[before]['contactId'];
          expect(
              pressId,
              isA<String>().having(
                  (id) => id,
                  'UUID v4',
                  matches(
                      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
          expect(submissions.last['contactId'], pressId);
          expect(unsubmittedRelease, isNull);
          expect(observeUnknownRelease, false);
        }
      }
      expect(submissions.length, 8);
      // Physical key edges, not repeated activations: release owns the press
      // it captured even if the key leaves focus before its up.
      final cueFocus = Focus.of(tester.element(cell('B')));
      cueFocus.requestFocus();
      await tester.pump();
      for (final blur in [false, true]) {
        final count = submissions.length;
        await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
        await _routeUntil(
            tester, () => semantics('B').properties.selected == true);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
        expect(submissions.length, count + 1);
        if (blur) {
          cueFocus.unfocus();
          await _routeUntil(tester, () => can('B'));
        }
        await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
        await _routeUntil(tester, () => can('B'));
        expect(
            submissions.skip(count).map((c) => [c['slot'], c['operation']]), [
          ['B', 'press'],
          ['B', 'release']
        ]);
      }
      final beforeSemantics = submissions.length;
      final semanticsHandle = tester.ensureSemantics();
      try {
        void activateCue() {
          final node = tester.getSemantics(cell('B'));
          expect(node.getSemanticsData().hasAction(ui.SemanticsAction.tap),
              isTrue);
          binding.performSemanticsAction(ui.SemanticsActionEvent(
              type: ui.SemanticsAction.tap,
              viewId: tester.view.viewId,
              nodeId: node.id));
        }

        activateCue();
        await _routeUntil(
            tester, () => semantics('B').properties.selected == true);
        activateCue();
        await _routeUntil(tester, () => can('B'));
        expect(
            submissions
                .skip(beforeSemantics)
                .map((c) => [c['slot'], c['operation']]),
            [
              ['B', 'press'],
              ['B', 'release']
            ]);
      } finally {
        semanticsHandle.dispose();
      }
      staging = true;
      final beforeStaging = submissions.length;
      final gesture = await tester.startGesture(tester.getCenter(cell('B')));
      await _routeUntil(tester, () => reads['B'] == -1);
      await gesture.cancel();
      await _routeUntil(tester, () => cancelled > 0 && can('B'));
      expect(submissions.length, beforeStaging);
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
