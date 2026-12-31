part of 'signed_queue_core_test.dart';

void _playlistJourneyCase(TestWidgetsFlutterBinding binding) {
  for (final mode in _PlaylistAfterDj.values) {
    _playlistAfterDjJourney(binding, mode);
    if (mode == _PlaylistAfterDj.ranked) {
      _playlistAfterDjJourney(binding, mode, hardware: true);
    }
  }
  for (final gain in _GainMode.values) {
    _playlistAfterDjJourney(binding, _PlaylistAfterDj.positionedEnd,
        gain: gain);
  }
}

enum _PlaylistAfterDj { positionedEnd, ranked, manual }

void _playlistAfterDjJourney(
    TestWidgetsFlutterBinding binding, _PlaylistAfterDj mode,
    {_GainMode? gain, bool hardware = false}) {
  final positionedEnd = mode == _PlaylistAfterDj.positionedEnd;
  final manualWins = mode == _PlaylistAfterDj.manual;
  final name = switch (mode) {
    _PlaylistAfterDj.positionedEnd =>
      'ordinary Next and endpoint Seek do not start Radio',
    _PlaylistAfterDj.ranked => 'natural EOF plays exact Radio rank',
    _PlaylistAfterDj.manual => 'manual wins while signing Radio',
  };
  testWidgets(
      gain == null
          ? 'saved playlist continues from the lower Echo after DJ drain: ${hardware ? 'FLX4 ' : ''}$name'
          : gain == _GainMode.faderEndpoints
              ? 'saved playlist /queue DJ Continue rejects muted channel fader at both endpoints'
              : 'saved playlist /queue DJ deck Gain ${gain.name}',
      (tester) async {
    const playlistRoute = '/playlists/7';
    const playlistName = 'Night ferry';
    const saved = {
      19: (title: 'Harbor', durationMs: 2000),
      27: (title: 'Echo', durationMs: 2000),
      32: (title: 'Close', durationMs: 6000),
    };
    final playlist =
        PlaylistFixtureHttp(empty: false, name: playlistName, tracks: saved);
    final previousHttp = HttpOverrides.current;
    HttpOverrides.global = playlist;
    addTearDown(() => HttpOverrides.global = previousHttp);
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = gain != null && gain != _GainMode.wide
        ? const Size(1280, 740)
        : const Size(1440, 900);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);

    final physical = hardware ? _BrowseWire(generation: 1) : null;
    if (hardware) {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    final signing = Completer<void>();
    final mixer = gain == null ? null : _GainDispatch(gain);
    final radio = RadioRequestFixture(signingGate: signing);
    Object? wireFailure;
    var now = DateTime.utc(2026);
    final (f, echo, wire) = (await tester.runAsync(() async {
      final f = await _Fixture.create(binding,
          startPlaying: false, radio: radio, now: () => now);
      f.state.setEndOfQueueMode(EndOfQueueMode.similarRadio);
      final echo = File('${f.old.parent.path}/b.wav');
      await echo.writeAsBytes(_wave(96000, 48000, -7100, 7000, 101, 83,
          '42220ae3ad6a7f94358f3a27bd1ae4d9a0bed24d6ae37f14228b30f8e745a97f'));
      f.paths.overrides.addAll({27: echo.path, 32: f.replacement.path});
      f.paths.overrides.addAll({90: null, 91: null});
      await f.store.upsertEntry(f.entry(echo, trackId: 27));
      await f.store.upsertEntry(f.entry(f.replacement, trackId: 32));
      final wire = _PairWire('b', f.wire, discoverStrips: true);
      // This journey does not pause/restart either deck after B's first Play.
      // Skip the two B cursor reads specific to those recorded controls, but
      // keep the recorded mixer and exact drain replies unmodified.
      wire.indices['deckBObserve']!
          .removeWhere((row) => row == 20 || row == 22);
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
          (call) async {
        // Only rebase the opaque generations (recorded A=5/B=6, fresh A=1/B=2).
        // No warm-up Prepare, fabricated selector or Dart return authority.
        try {
          // Route authority is a separate Runner acknowledgement, not a row
          // in the recorded playback/mixer transcript or a generation field.
          if (call.method == 'flx4RouteAuthority') {
            expectSync(call.arguments, {'active': isA<bool>()});
            return null;
          }
          if (call.method == 'flx4Input' && physical != null) {
            return physical
                .poll(Map<String, dynamic>.from(call.arguments as Map));
          }
          Future<Object?> forward() async => _playlistWireGenerations(
              await wire.handle(MethodCall(
                  call.method, _playlistWireGenerations(call.arguments, 4))),
              -4);
          if (mixer == null) {
            final result = await forward();
            if (call.method == 'activate' && physical != null) {
              return {...result as Map, ...physical.caps};
            }
            return result;
          }
          return await mixer.handle(call, forward, discovery: () {
            final recordedA = wire.rows['1']['reply'] as Map;
            final liveA = _playlistWireGenerations(recordedA, -4) as Map;
            final liveB =
                _playlistWireGenerations(wire._peerCursor, -4) as Map?;
            return _stripDiscovery(liveA, liveB ?? const {});
          });
        } catch (error) {
          wireFailure ??= error;
          rethrow;
        }
      });
      return (f, echo, wire);
    }))!;
    final state = f.state;
    final router = await _mountQueue(tester, state, location: playlistRoute);
    Finder savedRow(int id, int index) =>
        find.byKey(Key('playlist_queue_7_${id}_$index'));
    List<String> cueOrder() =>
        state.snapshot.cues.map((cue) => cue.queueItemId).toList();
    Future<void> tap(Finder target) =>
        tester.runAsync(() => tester.tap(target));
    Future<void> advance(Duration duration) => tester.runAsync(() async {
          now = now.add(duration);
          f.clock.tickForTest();
        });
    Future<void> until(bool Function() done, String phase) async {
      try {
        await _routeUntil(tester, done);
      } on TestFailure catch (failure) {
        fail('$phase: $failure. Wire: ${wire.calls}; error: $wireFailure');
      }
    }

    void expectSavedRows() {
      expect(
          router.routerDelegate.currentConfiguration.uri.path, playlistRoute);
      expect(find.text(playlistName), findsOneWidget);
      double previousY = -1;
      for (final (index, id) in saved.keys.indexed) {
        final row = savedRow(id, index);
        expect(find.descendant(of: row, matching: find.text(saved[id]!.title)),
            findsOneWidget);
        final y = tester.getTopLeft(row).dy;
        expect(y, greaterThan(previousY));
        previousY = y;
      }
    }

    try {
      await until(
          () => savedRow(32, 2).evaluate().isNotEmpty, 'Open saved playlist');
      expectSavedRows();
      expect(state.snapshot.cues, isEmpty);
      expect(f.plays, isEmpty);
      await tap(find.widgetWithText(FilledButton, 'Play'));
      await until(() => state.isPlaying, 'Playlist header Play');
      expect(state.playbackContext?.kind, PlaybackContextKind.playlist);
      expect(state.playbackContext?.id, '7');
      expect(state.playbackContext?.label, playlistName);
      final [harbor, savedEcho, close] = state.snapshot.cues;
      expect(state.snapshot.cues.map((cue) => cue.mediaItem.title),
          ['Harbor', 'Echo', 'Close']);
      expect(
          state.snapshot.cues.map((cue) => cue.sourceDuration.inMilliseconds),
          [2000, 2000, 6000],
          reason: 'Ordinary playlist geometry matches the exact fixture WAVs');
      expect(state.snapshot.currentCueId, harbor.cueId);
      final harborPlay = (source: f.old.uri, at: 0);
      expect(f.plays, [harborPlay]);

      // The saved row's normal swipe appends a manual item ahead of the
      // context tail. Move just that occurrence below the original Echo.
      await tester
          .runAsync(() => tester.drag(savedRow(27, 1), const Offset(240, 0)));
      await until(() => state.snapshot.cues.length == 4, 'Swipe Echo to queue');
      final manualEcho = state.snapshot.cues[1];
      expect(manualEcho.trackId, savedEcho.trackId);
      expect(manualEcho.sourceDuration, savedEcho.sourceDuration);
      expect(manualEcho.queueItemId, isNot(savedEcho.queueItemId));
      expect(manualEcho.cueId, isNot(savedEcho.cueId));
      expect(cueOrder(), [
        harbor.queueItemId,
        manualEcho.queueItemId,
        savedEcho.queueItemId,
        close.queueItemId
      ]);
      await tap(find.byTooltip('Open queue'));
      final handle = _rk('reorder_handle_${manualEcho.queueItemId}');
      final closeHandle = _rk('reorder_handle_${close.queueItemId}');
      await until(() => handle.evaluate().isNotEmpty, 'Open ordinary Queue');
      expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
      expect(_rk('soundq_desktop_transport'), findsOneWidget);
      expect(_rk('queue_dj_dock'), findsNothing);
      expect(wire.calls, isEmpty,
          reason: 'Saved playlist Play and opening Queue are ordinary');
      expect(_rk('queue_dj_view_switch'), findsOneWidget,
          reason: 'Supported macOS builds expose DJ on the ordinary Queue');
      final positioned = Completer<({int at, Future<void> settled})>();
      f.pool.observePositioning = (at, settled) {
        f.pool.observePositioning = null;
        positioned.complete((at: at, settled: settled));
      };
      final start = tester.getCenter(handle);
      final finish = tester.getCenter(closeHandle);
      final drag = await tester.startGesture(start);
      await tester.pump(const Duration(milliseconds: 100));
      await drag.moveBy(const Offset(0, 10));
      await tester.pump();
      await drag.moveTo(finish);
      await tester.pump();
      await drag.up();
      final order = [
        harbor.queueItemId,
        savedEcho.queueItemId,
        manualEcho.queueItemId,
        close.queueItemId
      ];
      await until(
          () => listEquals(cueOrder(), order), 'Reorder duplicate in Queue');

      await tap(_rk('queue_dj_view_switch'));
      await until(
          () => _rk('queue_dj_activate').evaluate().isNotEmpty, 'Open DJ');
      expect(_rk('soundq_desktop_transport'), findsOneWidget);
      expect(wire.calls, isEmpty, reason: 'Browsing DJ does not start output');
      // Cue order can publish before the drag's forced positioning sync has
      // restored the ordinary Voice. Capture only after that exact pool sync
      // settles, not after the visible rows or a fixed event drain alone.
      await until(
          () => positioned.isCompleted, 'Reorder positioning submitted');
      final positioning = await positioned.future;
      expect(positioning.at, 0);
      var settled = false;
      (Object, StackTrace)? settlementError;
      unawaited(positioning.settled.then<void>((_) {
        settled = true;
      }, onError: (Object error, StackTrace stack) {
        settlementError = (error, stack);
        settled = true;
      }));
      await until(() => settled, 'Reorder positioning acknowledged');
      if (settlementError case (final error, final stack)) {
        Error.throwWithStackTrace(error, stack);
      }
      expect(f.pool.activeVoices[harbor.cueId]?.isPlaying, isTrue);
      final started = List<_Played>.of(f.plays);
      expect(started, everyElement(harborPlay));
      await tap(_rk('queue_dj_activate'));
      await until(() => _rk('queue_dj_dock').evaluate().isNotEmpty, 'Start DJ');
      expect(
          _rk('queue_dj_assignment_A_${harbor.queueItemId}'), findsOneWidget);
      expect(find.byTooltip('Pause Deck A'), findsOneWidget);
      expect(find.byTooltip('Play Deck B'), findsOneWidget);
      if (mixer != null) {
        expect(_gainDial('A'), findsOneWidget);
        expect(_gainDial('B'), findsOneWidget);
      }
      final gainBoxes = mixer == null
          ? null
          : ['A', 'B'].map((side) => tester.getRect(_gainDial(side))).toList();
      if (mixer != null) {
        await tester.pump(const Duration(seconds: 5)); // Queue-add toast.
        await _routeFrames(tester);
        if (gain == _GainMode.compact) {
          await _routeCapture(tester, 'gain-vacant-b-1280');
        }
      }
      double previousY = -1;
      // At 740 px the final row is below the viewport; the loaded Echo is
      // still reachable in the ordinary, scrollable Tracks list.
      for (final id
          in gain != null && gain != _GainMode.wide ? order.take(3) : order) {
        final y = tester.getCenter(_rk('queue_dj_load_B_$id')).dy;
        expect(y, greaterThan(previousY));
        previousY = y;
      }

      final load = _rk('queue_dj_load_B_${manualEcho.queueItemId}');
      if (physical == null) {
        await tap(load);
      } else {
        await physical.send(tester, 'turn', steps: 3);
        expect(wire.count('deckBStage'), 0);
        await physical.send(tester, 'loadB');
      }
      final assigned = _rk('queue_dj_assignment_B_${manualEcho.queueItemId}');
      await until(
          () => assigned.evaluate().isNotEmpty, 'Load lower Echo into B');
      expect(
          _rk('queue_dj_assignment_B_${savedEcho.queueItemId}'), findsNothing);
      expect(find.byTooltip('Pause Deck A'), findsOneWidget);
      expect(find.byTooltip('Play Deck B'), findsOneWidget);
      expect(wire.count('deckBPlay'), 0);
      expect(wire.count('mixerSubmit'), 0);
      expect(state.snapshot.currentCueId, harbor.cueId);
      expect(f.plays, started);

      await tap(_rk('queue_dj_play_B'));
      await until(() => find.byTooltip('Pause Deck B').evaluate().isNotEmpty,
          'Explicitly play B');
      expect(wire.count('deckBPlay'), 1);
      expect(wire.playbackRequests['deckBPlay']!.single,
          containsPair('outputEpoch', 1));
      if (gain == _GainMode.continueEndpoints ||
          gain == _GainMode.faderEndpoints) {
        final fader = gain == _GainMode.faderEndpoints;
        final control = fader ? _channelFader : _gainDial;
        final op = fader ? 'fader' : 'gain';
        // Five post-Play edits fill sequences 6..10, ending at the recorded
        // returned block's frontier. Do not manufacture a terminal selector.
        final cont = _rk('queue_dj_continue');
        final semantics = tester.ensureSemantics();
        try {
          for (final side in ['A', 'B']) {
            await tap(_rk('queue_dj_mix_$side'));
            await until(
                () => tester.widget<FilledButton>(cont).onPressed != null,
                'Playing $side endpoint eligible with positive $op');
            final knob = control(side);
            final previousContinue =
                tester.widget<FilledButton>(cont).onPressed!;
            final hold = mixer!.nextAck = _Hold('mixerObserve', 'applied');
            try {
              await tester.runAsync(() => tester.tapAt(fader
                  ? _faderStop(tester, knob, muted: true)
                  : tester.getCenter(knob) - const Offset(14, 0)));
              await until(
                  () => hold.entered.isCompleted, 'Pending $op $side mute');
              expect(tester.getSemantics(knob).value,
                  fader ? '100%' : 'Unity (1.00×)');
              await tester.runAsync(() async => previousContinue());
              expect(tester.widget<FilledButton>(cont).onPressed, isNull);
              expect(wire.calls.where((m) => m.startsWith('primaryContinue')),
                  isEmpty);
            } finally {
              hold.release.complete();
            }
            await until(
                () =>
                    tester.getSemantics(knob).value == (fader ? '0%' : '0.00×'),
                'Mute $side ACK');
            expect(tester.widget<FilledButton>(cont).onPressed, isNull,
                reason: 'Selected $side is muted');
            await tap(cont);
            await _routeFrames(tester);
            expect(wire.calls.where((m) => m.startsWith('primaryContinue')),
                isEmpty);
            expect(mixer.cleanupCalls, isEmpty);
            expect(state.signedQueueTransportInUse, true);
            expect(f.plays, started);
          }
          // Leave A muted; only the selected B contributes to master.
          final knob = control('B');
          await tester.runAsync(() => tester.tapAt(fader
              ? _faderStop(tester, knob, muted: false)
              : tester.getCenter(knob) + const Offset(14, 0)));
          await until(
              () =>
                  tester.getSemantics(knob).value == (fader ? '100%' : '2.00×'),
              'Refill B ACK');
          expect(
              tester.getSemantics(control('A')).value, fader ? '0%' : '0.00×');
          expect(mixer!.edits, [
            (null, 'crossfader', 0.0),
            ('A', op, 0.0),
            (null, 'crossfader', 1.0),
            ('B', op, 0.0),
            ('B', op, fader ? 1.0 : 2.0),
          ]);
          expect(mixer.sequence, 10);
        } finally {
          semantics.dispose();
        }
      } else if (mixer != null) {
        expect(['A', 'B'].map((side) => tester.getRect(_gainDial(side))),
            gainBoxes,
            reason: 'admission does not reflow the Gain row');
        await _exercisePlaylistGain(
            tester, mixer, 'queue_dj_load_B_${savedEcho.queueItemId}');
        expect(wire.count('deckBCommit'), 1);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        expect(state.snapshot.currentCueId, harbor.cueId);
        expect(find.byTooltip('Pause Deck A'), findsOneWidget);
        expect(find.byTooltip('Pause Deck B'), findsOneWidget);
        expect(f.plays, started);
        expect(radio.radioRequests, isEmpty);
        expect(wireFailure, isNull);
        expect(tester.takeException(), isNull);
        return;
      } else {
        final crossfader = tester.getRect(_rk('queue_dj_mix_track'));
        await tester.runAsync(
            () => tester.tapAt(crossfader.centerRight - const Offset(1, 0)));
        await until(
            () =>
                find.text('Crossfader • 100% B applied').evaluate().isNotEmpty,
            'Apply B-only crossfader');
        expect(wire.count('mixerSubmit'), 1);
      }

      final returning = wire.hold('primaryContinue');
      final continueButton = _rk('queue_dj_continue');
      expect(tester.widget<FilledButton>(continueButton).onPressed, isNotNull);
      await tap(continueButton);
      await until(() => returning.entered.isCompleted, 'Exact paired drain');
      expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);
      expect(_rk('soundq_desktop_transport'), findsNothing);
      expect(state.snapshot.currentCueId, harbor.cueId);
      expect(f.plays, started);
      expect(f.voices.where((voice) => voice.isPlaying), isEmpty);
      expect(radio.radioRequests, isEmpty);
      expect(radio.signingRequests, isEmpty);
      returning.release.complete();
      await until(() => _rk('soundq_desktop_transport').evaluate().isNotEmpty,
          'Continue Queue after drain');
      expect(wire.count('primaryContinue'), 1);
      expect(
          wire.count('primaryContinueVacant') +
              wire.count('park') +
              wire.count('close'),
          0);
      if (mixer != null) expect(mixer.cleanupCalls, isEmpty);
      expect(state.signedQueueTransportInUse, isFalse);
      expect(state.currentIndex, 2);
      expect(state.snapshot.currentCueId, manualEcho.cueId);
      expect(cueOrder(), order);
      const bCursorMs = 12; // Terminal B: frame 616 at 48 kHz.
      expect(state.position.inMilliseconds, bCursorMs);
      expect(state.timelinePositionMs,
          saved[19]!.durationMs + saved[27]!.durationMs + bCursorMs);
      final resumed = [...started, (source: echo.uri, at: bCursorMs)];
      expect(f.plays, resumed);
      {
        // Earn this lower duplicate as an ordinary seed, not from DJ movement
        // or from merely appearing earlier in the saved playlist.
        await advance(const Duration(milliseconds: 30));
        await until(() => state.position.inMilliseconds == bCursorMs + 30,
            'Ordinary Echo traversal after exact Continue');
        expect(state.snapshot.currentCueId, manualEcho.cueId);
        expect(radio.radioRequests, isEmpty);
      }

      await tap(find.byTooltip('Next'));
      await until(
          () =>
              state.snapshot.currentCueId == close.cueId &&
              f.plays.length == resumed.length + 1,
          'Ordinary Next reaches Close');
      var nextTrackId = '32';
      {
        final beforeRadio = [...resumed, (source: f.replacement.uri, at: 0)];
        expect(f.plays, beforeRadio);
        final nativeCalls = List<String>.of(wire.calls);
        await tester.runAsync(state.skipToNext);
        expect(state.snapshot.currentCueId, close.cueId);
        expect(state.isPlaying, isTrue);
        expect(cueOrder(), order);
        expect(radio.radioRequests, isEmpty,
            reason: 'Deliberate ordinary Next at the tail is not EOF');

        if (positionedEnd) {
          await advance(const Duration(milliseconds: 30));
          await until(() => state.position.inMilliseconds == 30,
              'Ordinary Close traversal before endpoint Seek');
          await tester.runAsync(() => state.seek(close.sourceDuration));
          expect(state.isPlaying, isTrue);
          await tester.runAsync(pumpEventQueue);
          await until(() => !f.clock.isBufferingHeld, 'Endpoint Seek settled');
          await advance(Duration.zero);
          await until(() => !state.isPlaying, 'Positioned ordinary endpoint');
          expect(state.snapshot.currentCueId, close.cueId);
          expect(f.clock.positionMs, f.clock.durationMs);
          expect(cueOrder(), order);
          expect(radio.radioRequests, isEmpty);
          expect(radio.signingRequests, isEmpty);
          expect(f.plays, beforeRadio);
          expect(wire.calls, nativeCalls);
        } else {
          const lastMillisecond = Duration(milliseconds: 1);
          final preEof = close.sourceDuration - lastMillisecond;
          await advance(preEof);
          await until(
              () => state.position == preEof, 'Close one ms before EOF');
          expect(state.snapshot.currentCueId, close.cueId);
          expect(state.isPlaying, isTrue);
          expect(radio.radioRequests, isEmpty);
          expect(radio.signingRequests, isEmpty);
          await advance(lastMillisecond);
          await until(() => radio.signingRequests.isNotEmpty,
              'Close natural EOF reaches signed Radio preparation');
          expect(state.snapshot.continuationDisposition,
              ContinuationDisposition.waiting);
          expect(f.clock.positionMs, f.clock.durationMs);
          expect(state.snapshot.currentCueId, close.cueId);
          expect(cueOrder(), order);
          expect(f.plays, beforeRadio);
          final request = radio.radioRequests.single;
          expect(request.method, 'POST');
          expect(request.url.path, '/api/v1/radio/recommendations');
          expect(request.headers['authorization'], 'Bearer fixture-A');
          expect(jsonDecode(request.body), {
            'context': 'song',
            'sources': 'library',
            'mode': 'playlist',
            'seedTrackIds': [19],
            'excludeTrackIds': [32, 27, 19],
            'limit': 5,
          });
          expect(radio.signingBatches, [
            [91]
          ]);
          expect(radio.signingRequests.single.headers['authorization'],
              'Bearer fixture-A');

          if (manualWins) {
            await tester.runAsync(() =>
                state.enqueue({'id': 90, 'title': 'Manual 90', 'duration': 5}));
            expect(radio.signingBatches, [
              [91],
              [90]
            ]);
            expect(cueOrder().take(4), order);
            expect(state.snapshot.cues.last.mediaItem.title, 'Manual 90');
            expect(state.snapshot.currentCueId, close.cueId);
            expect(f.plays, beforeRadio);
          }
          final manualCue = manualWins ? state.snapshot.cues.last : null;
          signing.complete();
          nextTrackId = manualWins ? '90' : '91';
          final expectedSource =
              Uri.parse('https://example.com/$nextTrackId.mp3');
          await until(
              () => f.plays.any((play) => play.source == expectedSource),
              'Ordinary Voice plays the authenticated signed Radio successor');
          expect(state.signedQueueTransportInUse, isFalse);
          expect(state.isPlaying, isTrue);
          expect(f.plays, [...beforeRadio, (source: expectedSource, at: 0)]);
          expect(state.currentItem?.id, nextTrackId);
          expect(
              state.currentItem?.title, manualWins ? 'Manual 90' : 'Ranked 91');
          expect(cueOrder().take(4), order);
          expect(state.snapshot.cues.take(4).map((cue) => cue.cueId),
              [harbor.cueId, savedEcho.cueId, manualEcho.cueId, close.cueId]);
          expect(state.queue.map((item) => item.id),
              ['19', '27', '27', '32', nextTrackId]);
          expect(state.queue.skip(4).map(itemOrigin), [
            manualWins ? queueOriginManual : queueOriginContinuation,
          ]);
          expect(
              state.recommendations!.rows!
                  .cast<OwnedPick>()
                  .map((p) => p.track.id),
              [if (manualWins) 91, 90]);
          if (manualCue != null) {
            expect(state.snapshot.currentCueId, manualCue.cueId);
            expect(cueOrder()[4], manualCue.queueItemId);
          }
          expect(radio.radioRequests, hasLength(1));
          expect(radio.signingBatches, [
            [91],
            if (manualWins) [90],
          ]);
          expect(wire.calls, nativeCalls,
              reason: 'Radio stays in ordinary Queue');
        }
      }
      router.go(playlistRoute);
      await until(() => savedRow(32, 2).evaluate().isNotEmpty,
          'Reopen source playlist');
      expectSavedRows();
      expect(playlist.requests.map((call) => '${call.method} ${call.uri.path}'),
          ['GET /api/v1/playlists/7', 'GET /api/v1/playlists/7']);
      expect(playlist.ids, saved.keys.toList());
      expect(state.currentItem?.id, nextTrackId);
      expect(wireFailure, isNull);
      expect(tester.takeException(), isNull);
    } finally {
      if (!signing.isCompleted) signing.complete();
      wire.releaseRouteHold();
      if (mixer != null) {
        mixer.release();
        if (state.signedQueueTransportInUse) {
          await tester.runAsync(() => state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 4)));
        }
      }
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

Object? _playlistWireGenerations(Object? value, int offset) {
  if (value is! Map) return value;
  return {
    for (final entry in value.entries)
      entry.key: switch (entry.key) {
        'generation' || 'peerGeneration' => (entry.value as int) + offset,
        _ => _playlistWireGenerations(entry.value, offset),
      },
  };
}
