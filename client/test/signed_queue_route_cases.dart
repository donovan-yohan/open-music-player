part of 'signed_queue_core_test.dart';

const _routeRasterRoot = ValueKey('signed_queue_route_raster');
Finder _rk(String name) => find.byKey(ValueKey(name));

// Observe the same withdrawal entry point used by the shell and by structural
// actions. The ordinary mounted test needs no decoder, backend or media pack.
class _WithdrawalSpy extends DesktopQueueDjVisit {
  _WithdrawalSpy(PlaybackState playback, AuthState auth)
      : super(playback, () => true, auth, () => () => true);

  int withdrawals = 0;
  @override
  void withdrawStems() {
    withdrawals++;
    super.withdrawStems();
  }
}

void _routeCases(TestWidgetsFlutterBinding binding) {
  if (_enabled && signedQueuePlayedInBuild) {
    _playedPanelCases(binding);
  }
  if (_enabled) {
    testWidgets('mounted Continue reserves before asking to withdraw stems',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final f = (await tester.runAsync(() async {
        final f = await _Fixture.create(binding);
        await f.appendDuplicates();
        await f.seedRecordedGeneration();
        return f;
      }))!;
      final auth = _RouteAuth(), visit = _WithdrawalSpy(f.state, auth)..show();
      final target = f.state.snapshot.cues[1];
      Future<void> tap(String key) async {
        await tester.runAsync(() => tester.tap(_rk(key)));
      }

      try {
        await tester.pumpWidget(ChangeNotifierProvider<PlaybackState>.value(
            value: f.state,
            child: MaterialApp(
                theme: SoundQDesktopTheme.apply(AppTheme.darkTheme),
                home: Scaffold(
                    body: ListenableBuilder(
                        listenable: visit,
                        builder: (_, __) => Column(children: [
                              Expanded(
                                  child: DesktopQueueDjView(
                                      visit: visit,
                                      onRail: null,
                                      onList: () {})),
                              if (visit.ownsDock) DesktopTransport(dj: visit),
                            ]))))));
        await tap('queue_dj_activate');
        await _routeUntil(tester, () => visit.hasDeckA && !visit.busy);
        await _routeFrames(tester);
        await tester.runAsync(f.appendDuplicatesBeforeAdoptionCheck);
        await tap('queue_dj_load_A_${target.queueItemId}');
        await _routeUntil(tester,
            () => visit.a?.queueItemId == target.queueItemId && !visit.busy);
        bool canTapA() =>
            tester.widget<IconButton>(_rk('queue_dj_play_A')).onPressed != null;
        await _routeUntil(tester, canTapA);
        for (final action in ['Pause', 'Play', 'Pause']) {
          await tap('queue_dj_play_A');
          await _routeUntil(
              tester,
              () =>
                  find.byTooltip('$action Deck A').evaluate().isNotEmpty &&
                  canTapA());
        }
        expect(visit.hasDeckB, isFalse);
        final before = visit.withdrawals;
        expect(before, greaterThan(0),
            reason: 'ordinary structural actions withdraw');
        f.wire.terminalMode = 'deferred';
        await tap('queue_dj_continue');
        await _routeUntil(tester,
            () => find.text('Queue did not resume').evaluate().isNotEmpty);
        expect(visit.withdrawals, before);
        expect(f.wire.calls.where((m) => m == 'primaryContinueVacant'),
            hasLength(1));
        expect(f.wire.calls.where((m) => m == 'park' || m == 'close'), isEmpty);
        expect(f.plays, [(source: f.old.uri, at: 0)]);
        f.wire.terminalMode = '';
        await tap('queue_dj_continue');
        await _routeUntil(tester, () => f.plays.length == 2 && !visit.busy);
        expect(f.plays.last, (source: f.replacement.uri, at: 43));
        expect(visit.hasDeckA, isFalse,
            reason: 'completed return clears the visit');
      } finally {
        if (f.state.signedQueueTransportInUse) {
          await tester.runAsync(f.state.returnToLegacyQueueBackend);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        visit.dispose();
        auth.dispose();
        debugDefaultTargetPlatformOverride = null;
      }
    });
    _dryEqCases(binding);
    _filterCases(binding);
    _channelFaderCases(binding);
    testWidgets('desktop /queue Played is switchable when Played is enabled',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 740);
      addTearDown(tester.view.reset);
      final fixture = (await tester
          .runAsync(() => _PairFixture.create(binding, 'b', activate: false)))!;
      await _mountQueue(tester, fixture.f.state);
      final semantics = tester.ensureSemantics();
      try {
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        final tab = find.widgetWithText(TextButton, 'Played');
        expect(macosSignedQueuePlayedEnabled, signedQueuePlayedInBuild);
        if (!signedQueuePlayedInBuild) {
          expect(tester.widget<TextButton>(tab).onPressed, isNull);
          return;
        }
        expect(tester.widget<TextButton>(tab).onPressed, isNotNull);
        final labels = find.text('Played');
        final rect = tester.getRect(tab);
        Focus.of(tester.element(labels)).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await _routeFrames(tester);
        expect(find.text('No played tracks'), findsOneWidget);
        expect(tester.getSemantics(tab).flagsCollection.isSelected,
            ui.Tristate.isTrue);
        expect(tester.getRect(tab), rect);
        expect(fixture.wire.count('activate'), 0);
      } finally {
        semantics.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
    testWidgets(
        'desktop /queue unsupported native Prepare keeps ordinary playback',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final f = (await tester.runAsync(() async {
        final f = await _Fixture.create(binding);
        await f.appendDuplicates();
        return f;
      }))!;
      final calls = <String>[];
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
          (call) async {
        calls.add(call.method);
        throw PlatformException(code: 'unavailable', details: {});
      });
      await _mountQueue(tester, f.state);
      try {
        await _routeFrames(tester);
        final incumbent = f.state.snapshot.currentCueId;
        final successor = f.state.snapshot.cues[1].cueId;
        final played = List<_Played>.of(f.plays);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        expect(calls, isEmpty);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(
            tester,
            () => find
                .text('DJ unavailable for this track')
                .evaluate()
                .isNotEmpty);
        expect(calls, ['prepare']);
        expect(f.state.signedQueueTransportInUse, isFalse);
        expect(f.state.signedQueueDeckHostReady, isFalse);
        expect(f.state.snapshot.currentCueId, incumbent);
        expect(f.state.isPlaying, isTrue);
        expect(f.plays, played);
        expect(_rk('soundq_desktop_transport'), findsOneWidget);
        expect(_rk('queue_dj_dock'), findsNothing);
        await tester.runAsync(() => tester.tap(find.byTooltip('Next')));
        await _routeUntil(
            tester,
            () =>
                f.state.snapshot.currentCueId == successor &&
                f.state.isPlaying &&
                f.plays.length == played.length + 1);
        expect(f.plays, [...played, (source: f.replacement.uri, at: 0)]);
        expect(calls, ['prepare']);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
    testWidgets(
        'desktop /queue missing native Prepare leaves no custody and allows Next and Settings',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final f = (await tester.runAsync(() async {
        final f = await _Fixture.create(binding);
        await f.appendDuplicates();
        return f;
      }))!;
      final calls = <MethodCall>[];
      final messenger = binding.defaultBinaryMessenger;
      messenger.setMockMessageHandler(_channel.name, (message) async {
        calls.add(_channel.codec.decodeMethodCall(message!));
        return null; // Empty binary reply: Flutter decodes this as unimplemented.
      });
      final auth = AuthState(authService: _RouteBiometrics());
      await auth.checkAuthStatus();
      expect(await auth.unlockWithBiometrics(), isTrue);
      final router = await _mountQueue(tester, f.state, auth: auth);
      try {
        await _routeFrames(tester);
        final incumbent = f.state.snapshot.currentCueId;
        final successor = f.state.snapshot.cues[1].cueId;
        final played = List<_Played>.of(f.plays);
        expect(f.state.signedQueueTransportInUse, isFalse);
        expect(f.old.existsSync(), isTrue);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        expect(calls, isEmpty);
        final start = _rk('queue_dj_activate');
        expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
        await tester.runAsync(() => tester.tap(start));
        final unavailable = find.text('DJ unavailable for this track');
        final uncertain = find.text('DJ output could not be confirmed');
        await _routeUntil(
            tester,
            () =>
                unavailable.evaluate().isNotEmpty ||
                uncertain.evaluate().isNotEmpty);
        expect(calls.map((call) => call.method), ['prepare']);
        expect((calls.single.arguments as Map)['path'], f.old.path);
        // Invalidate the old cache row without sweeping the ordinary Next WAV.
        final retainedBytes = await tester.runAsync(() async {
          expect(
              await f.cache.get(
                  19,
                  SignedAudioDescriptor(
                      trackId: 19,
                      url: f.replacement.uri.toString(),
                      expiresAt: DateTime.utc(2026),
                      sizeBytes: f.replacement.lengthSync())),
              isNull);
          return f.cache.currentSizeBytes();
        });
        expect((
          custody: f.state.signedQueueTransportInUse,
          retainedBytes: retainedBytes,
          wavExists: f.old.existsSync(),
        ), (
          custody: false,
          retainedBytes: 0,
          wavExists: false
        ),
            reason:
                'an unimplemented Prepare must release custody and the exact WAV pin');
        expect(unavailable, findsOneWidget);
        expect(f.replacement.existsSync(), isTrue);
        expect(f.state.signedQueueDeckHostReady, isFalse);
        expect(f.state.snapshot.currentCueId, incumbent);
        expect(f.state.isPlaying, isTrue);
        expect(f.plays, played);
        expect(_rk('soundq_desktop_transport'), findsOneWidget);
        expect(_rk('queue_dj_dock'), findsNothing);
        await tester.runAsync(() => tester.tap(find.byTooltip('Next')));
        await _routeUntil(
            tester,
            () =>
                f.state.snapshot.currentCueId == successor &&
                f.state.isPlaying &&
                f.plays.length == played.length + 1);
        expect(f.plays, [...played, (source: f.replacement.uri, at: 0)]);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        await tester.runAsync(() => _routeShortcut(
            tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit8));
        await _routeUntil(
            tester, () => find.byType(SettingsScreen).evaluate().isNotEmpty);
        expect(
            router.routerDelegate.currentConfiguration.uri.path, '/settings');
        expect(f.state.snapshot.currentCueId, successor);
        expect(f.state.isPlaying, isTrue);
        expect(f.state.signedQueueTransportInUse, isFalse);
        expect(calls.map((call) => call.method), ['prepare']);
        expect(tester.takeException(), isNull);
      } finally {
        if (f.state.signedQueueTransportInUse) {
          // Teardown only: retire the predecessor's held pin after RED.
          messenger.setMockMethodCallHandler(_channel, (call) async {
            expect(call.method, 'recoverPrepare');
            return {...(call.arguments as Map), 'status': 'not_admitted'};
          });
          await tester.runAsync(() => f.state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 4)));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
  for (final size in [const Size(1280, 740), const Size(1440, 900)]) {
    testWidgets(
        'desktop /queue pointer ownership at ${size.width.toInt()}x${size.height.toInt()}',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final p = await tester
          .runAsync(() => _PairFixture.create(binding, 'b', activate: false));
      final fixture = p!;
      final state = fixture.f.state;
      final router = await _mountQueue(tester, state);
      try {
        await _routeFrames(tester);
        expect(_rk('soundq_desktop_transport'), findsOneWidget);
        expect(find.byTooltip('Timeline view'), findsOneWidget);
        if (!_enabled) {
          expect(_rk('queue_dj_view_switch'), findsNothing);
          expect(fixture.wire.count('activate'), 0);
          return;
        }
        expect(_rk('queue_dj_view_switch'), findsOneWidget);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        expect(_rk('soundq_desktop_transport'), findsOneWidget);
        final registry = tester
            .element(_rk('soundq_desktop_transport'))
            .read<CommandRegistry>();
        bool ordinaryPlayAllowed() => registry[CommandId.playPauseToggle]
            .availabilityFor(CommandContext(playbackState: state))
            .enabled;
        expect(ordinaryPlayAllowed(), true);
        expect(find.text('No track loaded'), findsNWidgets(2));
        expect(fixture.wire.count('activate'), 0);
        await _routeCapture(tester, 'browse-${size.width.toInt()}');

        final activating = fixture.wire.hold('activate');
        await _tapUntil(tester, _rk('queue_dj_activate'), activating);
        expect(_rk('soundq_desktop_transport'), findsOneWidget);
        expect(_rk('queue_dj_dock'), findsNothing);
        expect(ordinaryPlayAllowed(), true);
        expect(state.signedQueueDeckHostReady, false);
        activating.release.complete();
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        expect(_rk('soundq_desktop_transport'), findsNothing);
        expect(_rk('queue_dj_dock'), findsOneWidget);
        expect(ordinaryPlayAllowed(), false);
        expect(state.signedQueueDeckHostReady, true);
        expect(fixture.f.plays, [(source: fixture.f.old.uri, at: 0)]);
        final target = state.snapshot.cues[1];
        final sibling = state.snapshot.cues[2];
        expect(sibling.trackId, target.trackId);
        final load = _rk('queue_dj_load_B_${target.queueItemId}');
        expect(tester.widget<OutlinedButton>(load).onPressed, isNotNull);
        expect(tester.widget<IconButton>(_rk('queue_dj_play_B')).onPressed,
            isNull);
        expect(tester.getSize(_rk('queue_dj_mixer')).width, 264);
        expect(tester.getSize(_rk('queue_dj_dock')).width, size.width);
        expect(tester.getRect(_rk('queue_dj_lane_A')).bottom,
            tester.getRect(_rk('queue_dj_lane_B')).top);
        await _routeCapture(tester, 'empty-b-${size.width.toInt()}');

        final loading = fixture.wire.hold('deckBObserve', status: 'cursor');
        await _tapUntil(tester, load, loading);
        expect(
            _rk('queue_dj_assignment_B_${target.queueItemId}'), findsNothing);
        expect(tester.widget<IconButton>(_rk('queue_dj_play_B')).onPressed,
            isNull);
        loading.release.complete();
        await _routeUntil(
            tester,
            () => _rk('queue_dj_assignment_B_${target.queueItemId}')
                .evaluate()
                .isNotEmpty);
        expect(
            _rk('queue_dj_assignment_B_${sibling.queueItemId}'), findsNothing);
        expect(tester.widget<IconButton>(_rk('queue_dj_play_B')).onPressed,
            isNotNull);
        expect(state.currentIndex, 0);
        expect(fixture.wire.count('park') + fixture.wire.count('close'), 0);

        Future<void> press(String key, String receipt, int count) async {
          await tester.runAsync(() => tester.tap(_rk(key)));
          await _routeUntil(
              tester,
              () =>
                  fixture.wire.count(receipt) == count &&
                  tester.widget<IconButton>(_rk(key)).onPressed != null);
        }

        await press('queue_dj_play_B', 'deckBPlay', 1);
        await press('queue_dj_play_A', 'primaryPause', 1);
        await press('queue_dj_play_A', 'primaryPlay', 1);
        await press('queue_dj_play_B', 'deckBPause', 1);
        await press('queue_dj_play_B', 'deckBPlay', 2);
        await _routeCapture(tester, 'both-playing-${size.width.toInt()}');

        final track = tester.getRect(_rk('queue_dj_mix_track'));
        final cancelled = await tester.startGesture(track.center);
        await cancelled.moveTo(track.centerRight - const Offset(1, 0));
        await cancelled.cancel();
        await _routeFrames(tester);
        expect(fixture.wire.count('mixerSubmit'), 0);
        final mixing = fixture.wire.hold('mixerObserve', status: 'applied');
        await tester.runAsync(
            () => tester.tapAt(track.centerRight - const Offset(1, 0)));
        await _routeUntil(tester, () => mixing.entered.isCompleted);
        expect(tester.widget<FilledButton>(_rk('queue_dj_continue')).onPressed,
            isNull);
        expect(_rk('queue_dj_mix_ack'), findsNothing);
        mixing.release.complete();
        await _routeUntil(
            tester, () => _rk('queue_dj_mix_ack').evaluate().isNotEmpty);
        expect(tester.widget<FilledButton>(_rk('queue_dj_continue')).onPressed,
            isNotNull);

        await tester.tap(find.byTooltip('Toggle DJ sidebar'));
        await _routeFrames(tester);
        expect(tester.getSize(_rk('soundq_desktop_rail_container')).width, 80);
        await _routeCapture(tester, 'compact-rail-${size.width.toInt()}');
        await tester.tap(_rk('queue_dj_return_list'));
        await _routeFrames(tester);
        expect(find.text('Return to Queue paused?'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await _routeFrames(tester);
        expect(
            fixture.wire.count('close') + fixture.wire.count('primaryContinue'),
            0);
        expect(_rk('queue_dj_dock'), findsOneWidget);

        final returning = fixture.wire.hold('primaryContinue');
        await _tapUntil(tester, _rk('queue_dj_continue'), returning);
        expect(_rk('queue_dj_dock'), findsOneWidget);
        expect(tester.widget<FilledButton>(_rk('queue_dj_continue')).onPressed,
            isNull);
        expect(fixture.f.plays, hasLength(1));
        expect(state.currentIndex, 0);
        expect(ordinaryPlayAllowed(), false);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await _routeFrames(tester);
        expect(fixture.wire.count('primaryContinue'), 1);
        expect(fixture.wire.count('park') + fixture.wire.count('close'), 0);
        returning.release.complete();
        await _routeUntil(tester,
            () => _rk('soundq_desktop_transport').evaluate().isNotEmpty);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        expect(ordinaryPlayAllowed(), true);
        expect(tester.getSize(_rk('soundq_desktop_rail_container')).width, 224);
        expect(state.snapshot.currentCueId, target.cueId);
        expect(state.position.inMilliseconds, 12);
        expect(fixture.f.plays, [
          (source: fixture.f.old.uri, at: 0),
          (source: fixture.peerFile.uri, at: 12)
        ]);
        expect(fixture.wire.count('primaryContinue'), 1);
        expect(fixture.wire.count('primaryContinueVacant'), 0);
        expect(fixture.wire.count('park') + fixture.wire.count('close'), 0);
        expect(find.byTooltip('Timeline view'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _routeCapture(tester, 'continued-${size.width.toInt()}');
      } finally {
        fixture.wire.releaseRouteHold();
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  if (!_enabled) return;
  for (final (scenario, mode) in [
    ('no mixer ACK', 'b'),
    ('mixed mixer ACK', 'mixed'),
    ('newer mix still pending', 'b'),
    ('endpoint ACK with no terminal selector', 'b'),
    ('A endpoint and exact terminal selector', 'a'),
  ]) {
    testWidgets('desktop /queue Continue admission: $scenario', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 740);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final newerMix = scenario == 'newer mix still pending';
      final noSelector = scenario == 'endpoint ACK with no terminal selector';
      final newerAck = _Hold('mixerObserve', 'applied');
      var successorMixer = false;
      final successorCalls = <(String, Map<String, dynamic>)>[];
      var cleanupCalls = 0;
      final p = (await tester.runAsync(() => _PairFixture.create(binding, mode,
              activate: false, wrap: (wire, call) async {
            final args = Map<String, dynamic>.from(call.arguments as Map);
            if (call.method == 'park' || call.method == 'close') {
              // Explicit fixture cleanup for cases that correctly stay in DJ.
              cleanupCalls++;
              return {
                'token': args['token'],
                'drained': call.method == 'close'
              };
            }
            if (newerMix &&
                call.method == 'mixerState' &&
                wire.count('mixerSubmit') == 1) {
              successorMixer = true;
            }
            if (successorMixer && call.method.startsWith('mixer')) {
              successorCalls.add((call.method, args));
              // One synthetic successor command after the recorded endpoint
              // ACK. Hold only its exact post-admission observation.
              final state = wire.rows['23']['reply'] as Map<String, dynamic>;
              final admission =
                  wire.rows['24']['reply'] as Map<String, dynamic>;
              switch (call.method) {
                case 'mixerState':
                  return state;
                case 'mixerSubmit':
                  expectSync(
                      args, {...wire.rows['24']['request'], 'value': 0.5});
                  return {...admission, 'sequence': 11};
                case 'mixerObserve':
                  expectSync(
                      args, {...wire.rows['26']['request'], 'sequence': 11});
                  newerAck.entered.complete();
                  await newerAck.release.future;
                  return {
                    ...wire.rows['26']['reply'],
                    'sequence': 11,
                    'structuralSequence': 11
                  };
              }
            }
            final reply = await wire.handle(call);
            if (noSelector && call.method == 'primaryContinue') {
              // A valid drain ACK without a certified master selection (e.g.
              // if the returned block did not settle). Do not let UI select B.
              return (reply as Map)..remove('terminal');
            }
            return reply;
          })))!;
      final state = p.f.state;
      final continueButton = _rk('queue_dj_continue');
      VoidCallback? continueAction() =>
          tester.widget<FilledButton>(continueButton).onPressed;
      Future<void> expectBlocked() async {
        expect(continueAction(), isNull, reason: scenario);
        await tester.tap(continueButton);
        await _routeFrames(tester);
        expect(p.wire.count('primaryContinue'), 0);
        expect(p.wire.count('primaryContinueVacant'), 0);
        expect(cleanupCalls, 0);
        expect(state.signedQueueTransportInUse, isTrue);
        expect(p.f.plays, [(source: p.f.old.uri, at: 0)]);
      }

      try {
        await _mountQueue(tester, state);
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(
            tester,
            () =>
                continueButton.evaluate().isNotEmpty &&
                continueAction() != null);
        final target = state.snapshot.cues[1];
        await tester.runAsync(
            () => tester.tap(_rk('queue_dj_load_B_${target.queueItemId}')));
        await _routeUntil(
            tester,
            () => _rk('queue_dj_assignment_B_${target.queueItemId}')
                .evaluate()
                .isNotEmpty);
        await expectBlocked(); // Occupied paused B still needs an exact pair mix.
        expect(find.byTooltip('Play Deck B'), findsOneWidget);
        final playB = p.wire.hold('deckBObserve', status: 'cursor');
        await _tapUntil(tester, _rk('queue_dj_play_B'), playB);
        await expectBlocked();
        playB.release.complete();
        await _routeUntil(
            tester, () => find.byTooltip('Pause Deck B').evaluate().isNotEmpty);
        expect(find.byTooltip('Pause Deck A'), findsOneWidget);
        if (scenario == 'no mixer ACK') {
          expect(p.wire.count('mixerSubmit'), 0);
          await expectBlocked();
          return;
        }

        // Preserve the exact recorded A/B transport sequence for cutoff.
        for (final (slot, action) in [
          ('A', 'Play'),
          ('A', 'Pause'),
          ('B', 'Play'),
          ('B', 'Pause')
        ]) {
          await tester.runAsync(() => tester.tap(_rk('queue_dj_play_$slot')));
          await _routeUntil(tester,
              () => find.byTooltip('$action Deck $slot').evaluate().isNotEmpty);
          if (action == 'Play') await expectBlocked();
        }

        final mix = mode == 'mixed'
            ? _rk('queue_dj_mix_track')
            : _rk('queue_dj_mix_${mode.toUpperCase()}');
        final ack = p.wire.hold('mixerObserve', status: 'applied');
        await _tapUntil(tester, mix, ack);
        await expectBlocked();
        ack.release.complete();
        await _routeUntil(
            tester, () => _rk('queue_dj_mix_ack').evaluate().isNotEmpty);
        if (mode == 'mixed') {
          expect(find.text('Crossfader • Center applied'), findsOneWidget);
          await expectBlocked();
          return;
        }
        final settledAction = continueAction();
        expect(settledAction, isNotNull);
        if (newerMix) {
          await tester.runAsync(() async {
            await tester.tap(_rk('queue_dj_mix_track'));
            // An old enabled frame cannot invoke Continue after newer input.
            settledAction!();
          });
          await _routeUntil(
              tester,
              () =>
                  newerAck.entered.isCompleted ||
                  find
                      .text('Crossfader change not confirmed')
                      .evaluate()
                      .isNotEmpty);
          expect(newerAck.entered.isCompleted, true, reason: '$successorCalls');
          expect(find.text('Crossfader • 100% B applied'), findsOneWidget);
          await expectBlocked();
          newerAck.release.complete();
          await _routeUntil(
              tester,
              () => find
                  .text('Crossfader • Center applied')
                  .evaluate()
                  .isNotEmpty);
          await expectBlocked();
          return;
        }

        final returning = p.wire.hold('primaryContinue');
        await _tapUntil(tester, continueButton, returning);
        expect(p.f.plays, [(source: p.f.old.uri, at: 0)]);
        expect(state.currentIndex, 0);
        returning.release.complete();
        await _routeUntil(tester, () => !state.signedQueueTransportInUse);
        if (noSelector) {
          await _routeUntil(tester,
              () => find.text('Queue did not resume').evaluate().isNotEmpty);
          expect(state.currentIndex, 0);
          expect(state.isPlaying, false);
          expect(p.f.plays, [(source: p.f.old.uri, at: 0)]);
        } else {
          await _routeUntil(tester, () => p.f.plays.length == 2);
          expect(state.snapshot.currentCueId, state.snapshot.cues[0].cueId);
          expect(state.position.inMilliseconds, 13);
          expect(p.f.plays,
              [(source: p.f.old.uri, at: 0), (source: p.f.old.uri, at: 13)]);
        }
        expect(p.wire.count('primaryContinue'), 1);
        expect(cleanupCalls, 0);
        expect(tester.takeException(), isNull);
      } finally {
        p.wire.releaseRouteHold();
        if (!newerAck.release.isCompleted) newerAck.release.complete();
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

  testWidgets('desktop /queue FLX4 authority follows mounted confirmation',
      (tester) async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final edges = <bool>[];
    final cutoffAck = Completer<void>();
    final (f, router, auth, biometrics) = await _openOwnershipRoute(
        tester, binding, flx4Authority: (active) async {
      edges.add(active);
      if (!active) await cutoffAck.future;
    });
    try {
      final beforeModal = List<bool>.of(edges);
      await tester.tap(_rk('queue_dj_return_list'));
      await _routeFrames(tester);
      expect(find.text('Return to Queue paused?'), findsNothing,
          reason: 'the modal must wait for the producer cutoff');
      expect(edges.skip(beforeModal.length), [false]);
      expect(beforeModal, [true]);
      cutoffAck.complete();
      await _routeUntil(tester,
          () => find.text('Return to Queue paused?').evaluate().isNotEmpty);
      expect(edges, [true, false]);
      expect(f.wire.calls.where((method) => method == 'close'), isEmpty);
      expect(f.state.signedQueueTransportInUse, isTrue);

      await tester.tap(find.text('Cancel'));
      await tester.idle();
      expect(edges, [true, false, true]);
      expect(f.wire.calls.where((method) => method == 'close'), isEmpty);
      expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');

      await tester.runAsync(() async => auth.lockIfBiometricRequired());
      await tester.idle();
      expect(edges, [true, false, true, false]);
      await _routeUntil(
          tester,
          () =>
              router.routerDelegate.currentConfiguration.uri.path == '/unlock');
      expect(edges, [true, false, true, false]);
      await _routeUntil(tester, () => !f.state.signedQueueTransportInUse);
    } finally {
      if (!cutoffAck.isCompleted) cutoffAck.complete();
      await _settleOwnershipRoute(tester, f, biometrics, []);
    }
  });

  testWidgets('desktop /queue FLX4 authority retires on host disposal',
      (tester) async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final edges = <bool>[];
    final (f, _, _, biometrics) =
        await _openOwnershipRoute(tester, binding, flx4Authority: edges.add);
    try {
      expect(edges, [true]);
      final close = f.wire.routeClose = _CloseHold();
      await tester.runAsync(() => tester.pumpWidget(const SizedBox.shrink()));
      await _routeUntil(tester, () => close.entered.isCompleted);
      expect(edges, [true, false]);
      expect(f.state.signedQueueTransportInUse, isTrue);
      close.release.complete();
      await _routeUntil(tester, () => !f.state.signedQueueTransportInUse);
      expect(edges, [true, false]);
    } finally {
      await _settleOwnershipRoute(tester, f, biometrics,
          [if (f.wire.routeClose case final close?) close]);
    }
  });

  for (final (name, freshLockedRequest, newerRejected) in [
    ('settled Cancel cannot become the Unlock return target', false, false),
    ('fresh same-URI request while locked can return to Settings', true, false),
    ('late Cancel cannot overwrite a newer rejected request', false, true),
  ]) {
    testWidgets('desktop /queue ownership: $name', (tester) async {
      final (f, router, auth, biometrics) =
          await _openOwnershipRoute(tester, binding);
      final provider = router.routeInformationProvider;
      final exit = tester
          .widget<DesktopPlayAlongHost>(find.byType(DesktopPlayAlongHost))
          .queueDjExit!;
      final confirm = exit.confirm!;
      final decisions = <(RouteInformation, bool)>[];
      Future<bool> observeDecision() {
        final request = provider.value;
        final decision = confirm() as Future<bool>;
        // Observe the real host Future; return that very Future to the router.
        unawaited(decision.then<void>((allowed) {
          decisions.add((request, allowed));
        }));
        return decision;
      }

      exit.confirm = observeDecision;
      try {
        expect(
            await _routeShortcut(
                tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit8),
            isTrue);
        await _routeUntil(
            tester, () => find.text('Return paused').evaluate().isNotEmpty);
        final original = provider.value;
        expect(original.uri.toString(), '/settings');
        expect(decisions, isEmpty);

        var frameRan = false;
        binding.addPostFrameCallback((_) => frameRan = true);
        var rejected = original;
        if (newerRejected) {
          // A distinct request is refused by the real host while the old
          // dialog still owns its exit decision.
          router.go('/settings');
          rejected = provider.value;
          expect(rejected, isNot(same(original)));
          await tester.idle();
          expect(decisions, [(rejected, false)]);
        }

        await tester.tap(find.text('Cancel'));
        // Drain the exit result and GoRouter continuation, not a Flutter
        // frame: Router reports the committed Queue only after the frame.
        await tester.idle();
        expect(decisions, [
          if (newerRejected) (rejected, false),
          (original, false),
        ]);
        expect(frameRan, isFalse);
        expect(provider.value, same(rejected));
        expect(router.routerDelegate.currentConfiguration.uri.toString(),
            '/queue');
        final closes = f.wire.calls.where((method) => method == 'close').length;
        expect(closes, 0);
        expect(f.state.signedQueueTransportInUse, isTrue);
        debugPrint('Before lock: decision=false, frameRan=$frameRan, '
            'provider=${provider.value.uri}, '
            'delegate=${router.routerDelegate.currentConfiguration.uri}, '
            'close=$closes');

        exit.confirm = confirm;
        await tester.runAsync(() async {
          auth.lockIfBiometricRequired();
          expect(auth.isBiometricLocked, isTrue);
          if (freshLockedRequest) {
            router.go('/settings');
            expect(provider.value.uri, rejected.uri);
            expect(provider.value, isNot(same(rejected)));
          }
        });
        expect(frameRan, isFalse);
        await _routeUntil(tester, () => biometrics.unlockEntered.isCompleted);
        final locked = router.routerDelegate.currentConfiguration.uri;
        expect(locked.path, '/unlock');
        expect(find.text('Unlock Sound Q'), findsOneWidget);
        await _routeUntil(
            tester,
            () => find
                .byType(DesktopPlayAlongHost, skipOffstage: false)
                .evaluate()
                .isEmpty);
        biometrics.unlock.complete(true);
        await _routeUntil(
            tester,
            () =>
                auth.isAuthenticated &&
                router.routerDelegate.currentConfiguration.uri.path !=
                    '/unlock');
        final returned = router.routerDelegate.currentConfiguration.uri.path;
        debugPrint('After lock: unlock=$locked, returned=$returned');
        final expectedNext = freshLockedRequest ? '/settings' : '/queue';
        expect(locked.queryParameters['next'], expectedNext);
        expect(returned, expectedNext);
        expect(tester.takeException(), isNull);
      } finally {
        if (identical(exit.confirm, observeDecision)) exit.confirm = confirm;
        await _settleOwnershipRoute(tester, f, biometrics, []);
      }
    });
  }

  for (final unlockBeforeReply in [false, true]) {
    testWidgets(
        'desktop /queue ownership: retired Settings Close cannot replace '
        '${unlockBeforeReply ? "the unlocked successor Queue" : "committed Unlock"}',
        (tester) async {
      final visit = await _openOwnershipRoute(tester, binding);
      final (f, router, auth, biometrics) = visit;
      final state = f.state;
      final close = f.wire.routeClose = _CloseHold();
      final acceptedPaths = <String>[];
      router.routerDelegate.addListener(() {
        acceptedPaths.add(router.routerDelegate.currentConfiguration.uri.path);
      });
      try {
        await tester.runAsync(() => _routeShortcut(
            tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit8));
        await _routeUntil(
            tester, () => find.text('Return paused').evaluate().isNotEmpty);
        await _tapUntil(tester, find.text('Return paused'), close);
        expect(f.wire.calls.where((m) => m == 'close'), hasLength(1));
        expect(state.signedQueueTransportInUse, isTrue);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');

        auth.lockIfBiometricRequired();
        if (unlockBeforeReply) router.go('/queue?arrival=unlocked');
        await _routeUntil(
            tester, () => find.text('Unlock Sound Q').evaluate().isNotEmpty);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/unlock');
        expect(find.text('Return paused'), findsNothing);
        await _routeUntil(tester, () => biometrics.unlockEntered.isCompleted);
        if (unlockBeforeReply) {
          // Choose Queue explicitly after the lock rather than accepting the
          // pinned router's attempted destination as an unlock return target.
          expect(
              router.routerDelegate.currentConfiguration.uri
                  .queryParameters['next'],
              '/queue?arrival=unlocked');
          biometrics.unlock.complete(true);
          await _routeUntil(
              tester,
              () =>
                  router.routerDelegate.currentConfiguration.uri.path ==
                  '/queue');
          expect(_rk('soundq_desktop_rail_container'), findsOneWidget);
          expect(auth.isAuthenticated, isTrue);
        }

        close.release.complete();
        await _routeUntil(
            tester, () => !state.signedQueueTransportInUse && !state.isPlaying);
        await _routeFrames(tester);
        expect(f.wire.calls.where((m) => m == 'close'), hasLength(1));
        expect(state.isPlaying, isFalse);
        expect(f.plays, [(source: f.old.uri, at: 0)]);
        expect(acceptedPaths, isNot(contains('/settings')),
            reason:
                'A retired Close cannot approve an already-parsed Settings destination');
        expect(router.routerDelegate.currentConfiguration.uri.path,
            unlockBeforeReply ? '/queue' : '/unlock');
        expect(tester.takeException(), isNull);
      } finally {
        await _settleOwnershipRoute(tester, f, biometrics, [close]);
      }
    });
  }
  testWidgets(
      'desktop /queue ownership: auth refresh cannot make unapproved Settings the unlock return target',
      (tester) async {
    final (f, router, auth, biometrics) =
        await _openOwnershipRoute(tester, binding);
    final close = f.wire.routeClose = _CloseHold();
    try {
      await tester.runAsync(() => _routeShortcut(
          tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit8));
      await _routeUntil(
          tester, () => find.text('Return paused').evaluate().isNotEmpty);
      await _tapUntil(tester, find.text('Return paused'), close);
      // No explicit replacement navigation: exercise the real auth refresh
      // and the Unlock screen's own return request.
      await tester.runAsync(() async => auth.lockIfBiometricRequired());
      await _routeUntil(
          tester, () => find.text('Unlock Sound Q').evaluate().isNotEmpty);
      final locked = router.routerDelegate.currentConfiguration.uri;
      expect(locked.path, '/unlock');
      expect(locked.queryParameters['next'], '/queue',
          reason: 'Unlock must not reissue the unapproved Settings request');
      expect(f.state.signedQueueTransportInUse, isTrue);
      await _routeUntil(
          tester,
          () => find
              .byType(DesktopPlayAlongHost, skipOffstage: false)
              .evaluate()
              .isEmpty);
      final registry =
          tester.element(find.text('Unlock Sound Q')).read<CommandRegistry>();
      await tester.runAsync(() => _routeShortcut(
          tester, LogicalKeyboardKey.altLeft, LogicalKeyboardKey.arrowRight));
      expect(
          registry[CommandId.next]
              .availabilityFor(CommandContext(playbackState: f.state))
              .enabled,
          isFalse);
      biometrics.unlock.complete(true);
      await _routeUntil(
          tester,
          () =>
              router.routerDelegate.currentConfiguration.uri.path == '/queue');
      close.release.complete();
      await _routeUntil(tester,
          () => !f.state.signedQueueTransportInUse && !f.state.isPlaying);
      await _routeFrames(tester);
      expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
      expect(f.wire.calls.where((m) => m == 'close'), hasLength(1));
      expect(f.plays, [(source: f.old.uri, at: 0)]);
      expect(tester.takeException(), isNull);
    } finally {
      await _settleOwnershipRoute(tester, f, biometrics, [close]);
    }
  });

  testWidgets(
      'desktop /queue ownership: replaced API scope cannot approve same-visit Settings',
      (tester) async {
    final storage = SecureStorage(tokenStorage: MemoryTokens());
    Future<void> admitFixture() => storage.saveTokens(
        accessToken: 'fixture-same-access',
        refreshToken: 'fixture-same-refresh');
    await admitFixture();
    final api = ApiClient(
        storage: storage,
        dio: mockQueueDio((request) async {
          fail('Unexpected HTTP request: ${request.url.path}');
        }));
    final (f, router, auth, biometrics) =
        await _openOwnershipRoute(tester, binding, api: api);
    final route = router.routerDelegate.currentConfiguration;
    final revision = auth.sessionRevision;
    final originalScope = api.captureAuthSession();
    final close = f.wire.routeClose = _CloseHold();
    final arrivals = <String>[];
    router.routerDelegate.addListener(() {
      arrivals.add(router.routerDelegate.currentConfiguration.uri.path);
    });
    try {
      await tester.runAsync(() => _routeShortcut(
          tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit8));
      await _routeUntil(
          tester, () => find.text('Return paused').evaluate().isNotEmpty);
      await _tapUntil(tester, find.text('Return paused'), close);
      await admitFixture(); // Same credential bytes, different authoritative scope.
      expect(api.acceptsAuthSession(originalScope), isFalse);
      expect(api.acceptsAuthSession(api.captureAuthSession()), isTrue);
      expect(auth.isAuthenticated, isTrue);
      expect(auth.sessionRevision, revision);
      expect(router.routerDelegate.currentConfiguration, same(route));
      close.release.complete();
      await _routeUntil(tester,
          () => !f.state.signedQueueTransportInUse && !f.state.isPlaying);
      await _routeFrames(tester);
      expect(arrivals, isNot(contains('/settings')),
          reason:
              'Reusing the same credential bytes cannot renew an old exit request');
      expect(router.routerDelegate.currentConfiguration, same(route));
      expect(f.wire.calls.where((m) => m == 'close'), hasLength(1));
      expect(f.plays, [(source: f.old.uri, at: 0)]);
      expect(tester.takeException(), isNull);
    } finally {
      await _settleOwnershipRoute(tester, f, biometrics, [close]);
    }
  });

  testWidgets(
      'desktop /queue ownership: remount fences Alt+Right while retirement Close is held',
      (tester) async {
    final (f, router, auth, biometrics) =
        await _openOwnershipRoute(tester, binding);
    final state = f.state;
    final close = f.wire.routeClose = _CloseHold();
    try {
      await _lockAndRemount(tester, router, auth, biometrics, close);
      final registry = tester
          .element(_rk('soundq_desktop_rail_container'))
          .read<CommandRegistry>();
      await tester.runAsync(() => _routeShortcut(
          tester, LogicalKeyboardKey.altLeft, LogicalKeyboardKey.arrowRight));
      final allowed = registry[CommandId.next]
          .availabilityFor(CommandContext(playbackState: state))
          .enabled;
      expect(allowed, isFalse,
          reason:
              'A new shell must gate the real Queue shortcut while old native custody is held');
      expect(f.wire.calls.where((m) => m == 'close'), hasLength(1));
      expect(_releaseButton(tester)?.onPressed, isNull);
      expect(find.text('Release DJ output'), findsOneWidget);
      close.release.complete();
      await _routeUntil(
          tester, () => !state.signedQueueTransportInUse && !state.isPlaying);
      await _routeUntil(
          tester, () => find.text('Release DJ output').evaluate().isEmpty);
      // Run an idempotent command behind any Skip the held key could have
      // entered. The pre-release index alone cannot prove non-admission.
      await tester.runAsync(() => state.setLoopMode(state.loopMode));
      expect(state.currentIndex, 0);
      expect(f.plays, [(source: f.old.uri, at: 0)]);
      expect(_rk('soundq_desktop_transport'), findsOneWidget);
      expect(
          registry[CommandId.next]
              .availabilityFor(CommandContext(playbackState: state))
              .enabled,
          isTrue);
      expect(
          await tester.runAsync(() => _routeShortcut(tester,
              LogicalKeyboardKey.altLeft, LogicalKeyboardKey.arrowRight)),
          isTrue);
      await _routeUntil(tester, () => state.currentIndex == 1);
      expect(state.isPlaying, isFalse);
      expect(f.plays, [(source: f.old.uri, at: 0)]);
      expect(f.wire.calls.where((m) => m == 'close'), hasLength(1));
      expect(tester.takeException(), isNull);
    } finally {
      await _settleOwnershipRoute(tester, f, biometrics, [close]);
    }
  });

  for (final interactive in [false, true]) {
    testWidgets(
        'desktop /queue ownership: failed '
        '${interactive ? "interactive" : "retirement"} Close needs one explicit paused release',
        (tester) async {
      final (f, router, auth, biometrics) =
          await _openOwnershipRoute(tester, binding);
      final state = f.state;
      final close = f.wire.routeClose = _CloseHold();
      final retry = _CloseHold();
      try {
        if (interactive) {
          await tester.runAsync(() => _routeShortcut(
              tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit8));
          await _routeUntil(
              tester, () => find.text('Return paused').evaluate().isNotEmpty);
          await _tapUntil(tester, find.text('Return paused'), close);
        }
        await _lockAndRemount(tester, router, auth, biometrics, close,
            replacePendingDestination: interactive);
        f.wire.terminalMode = 'failed close';
        f.wire.routeClose = retry;
        close.release.complete();
        await _routeUntil(tester, () => close.replied.isCompleted);
        final registry = tester
            .element(_rk('soundq_desktop_rail_container'))
            .read<CommandRegistry>();
        await _routeUntil(
            tester,
            () =>
                retry.entered.isCompleted ||
                _releaseButton(tester)?.onPressed != null ||
                (!interactive &&
                    registry[CommandId.next]
                        .availabilityFor(CommandContext(playbackState: state))
                        .enabled));
        expect(retry.entered.isCompleted, isFalse,
            reason:
                'Retirement must not repeat an already-entered failed Close');
        expect(f.wire.calls.where((m) => m == 'close'), hasLength(1));
        expect(state.signedQueueTransportInUse, isTrue);
        expect(state.signedQueueDeckHostReady, isFalse);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        expect(_releaseButton(tester)?.onPressed, isNotNull,
            reason:
                'Retained output must offer an explicit paused release in the remounted Queue');
        expect(_rk('queue_dj_continue'), findsNothing);
        await tester.runAsync(() => _routeShortcut(
            tester, LogicalKeyboardKey.altLeft, LogicalKeyboardKey.arrowRight));
        await _routeFrames(tester);
        expect(retry.entered.isCompleted, isFalse);
        expect(state.currentIndex, 0);
        expect(f.plays, [(source: f.old.uri, at: 0)]);

        f.wire.terminalMode = '';
        await tester.runAsync(() => tester.tap(find.text('Release DJ output')));
        await _routeUntil(
            tester, () => find.text('Return paused').evaluate().isNotEmpty);
        await _tapUntil(tester, find.text('Return paused'), retry);
        await _routeFrames(tester);
        expect(_releaseButton(tester)?.onPressed, isNull);
        expect(state.signedQueueTransportInUse, isTrue);
        retry.release.complete();
        await _routeUntil(
            tester, () => !state.signedQueueTransportInUse && !state.isPlaying);
        await _routeUntil(
            tester, () => find.text('Release DJ output').evaluate().isEmpty);
        expect(state.currentIndex, 0);
        expect(f.plays, [(source: f.old.uri, at: 0)]);
        expect(f.wire.calls.where((m) => m == 'close'), hasLength(2));
        expect(f.wire.calls.where((m) => m.startsWith('primaryContinue')),
            isEmpty);
        expect(_rk('soundq_desktop_transport'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _settleOwnershipRoute(tester, f, biometrics, [close, retry]);
      }
    });
  }

  testWidgets(
      'desktop /queue ownership: current Settings cancels or commits after one paused Close',
      (tester) async {
    final (f, router, _, biometrics) =
        await _openOwnershipRoute(tester, binding);
    final close = f.wire.routeClose = _CloseHold();
    try {
      Future<void> settings() async {
        await tester.runAsync(() => _routeShortcut(
            tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit8));
        await _routeUntil(
            tester, () => find.text('Return paused').evaluate().isNotEmpty);
      }

      await settings();
      await tester.tap(find.text('Cancel'));
      await _routeUntil(tester,
          () => router.routeInformationProvider.value.uri.path == '/queue');
      expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
      expect(close.entered.isCompleted, isFalse);
      expect(_rk('queue_dj_dock'), findsOneWidget);
      await settings();
      await _tapUntil(tester, find.text('Return paused'), close);
      expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
      close.release.complete();
      await _routeUntil(
          tester, () => find.byType(SettingsScreen).evaluate().isNotEmpty);
      expect(router.routerDelegate.currentConfiguration.uri.path, '/settings');
      expect(f.wire.calls.where((m) => m == 'close'), hasLength(1));
      expect(f.state.signedQueueTransportInUse, isFalse);
      expect(f.state.isPlaying, isFalse);
      expect(f.plays, [(source: f.old.uri, at: 0)]);
      expect(tester.takeException(), isNull);
    } finally {
      await _settleOwnershipRoute(tester, f, biometrics, [close]);
    }
  });

  testWidgets(
      'desktop /queue Load A publishes only the clicked occurrence after READY',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 740);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final f = (await tester.runAsync(() async {
      final f = await _Fixture.create(binding);
      await f.appendDuplicates();
      await f.seedRecordedGeneration();
      return f;
    }))!;
    final state = f.state;
    final ready = f.wire.routeLoadAReady = _Hold('primaryObserve', 'ready');
    final semantics = tester.ensureSemantics();
    final filterA = _rk('queue_dj_strip_A_filter');
    try {
      final router = await _mountQueue(tester, state);
      await _routeFrames(tester);
      await tester.tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
      await _routeUntil(
          tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
      await tester.runAsync(f.appendDuplicatesBeforeAdoptionCheck);
      final old = state.snapshot.cues[0];
      final target = state.snapshot.cues[1];
      final sibling = state.snapshot.cues[2];
      expect(old.trackId, target.trackId);
      expect(target.trackId, sibling.trackId);
      await _routeUntil(
          tester, () => tester.getSemantics(filterA).value == 'Dry');
      final dialOwner = tester.element(filterA);
      final contact = await tester.startGesture(
          tester.getCenter(filterA) + const Offset(14, 0),
          kind: ui.PointerDeviceKind.mouse);
      await _tapUntil(
          tester, _rk('queue_dj_load_A_${target.queueItemId}'), ready);
      expect(_rk('queue_dj_assignment_A_${target.queueItemId}'), findsNothing);
      expect(_rk('queue_dj_assignment_A_${old.queueItemId}'), findsOneWidget);
      ready.release.complete();
      await _routeUntil(
          tester,
          () => _rk('queue_dj_assignment_A_${target.queueItemId}')
              .evaluate()
              .isNotEmpty);
      await _routeUntil(
          tester, () => tester.getSemantics(filterA).value == 'Dry');
      expect(tester.element(filterA), same(dialOwner));
      await contact.up();
      await _routeFrames(tester);
      expect(f.wire.calls.where((m) => m == 'mixerSubmit'), isEmpty);
      expect(_rk('queue_dj_assignment_A_${sibling.queueItemId}'), findsNothing);
      expect(_rk('queue_dj_assignment_A_${old.queueItemId}'), findsNothing);
      expect(state.snapshot.currentCueId, old.cueId);
      expect(
          tester.widget<IconButton>(_rk('queue_dj_play_B')).onPressed, isNull);
      expect(
          tester
              .widget<OutlinedButton>(
                  _rk('queue_dj_load_B_${sibling.queueItemId}'))
              .onPressed,
          isNull);
      for (final action in ['Pause', 'Play', 'Pause']) {
        await tester.runAsync(() => tester.tap(_rk('queue_dj_play_A')));
        await _routeUntil(
            tester,
            () =>
                find.byTooltip('$action Deck A').evaluate().isNotEmpty &&
                tester.widget<IconButton>(_rk('queue_dj_play_A')).onPressed !=
                    null);
      }
      // A physical CUE down can reach Runner after Dart captured its endpoint.
      // It is a reservation veto, not permission for Dart to drain this visit.
      f.wire.terminalMode = 'deferred';
      await tester.runAsync(() => tester.tap(_rk('queue_dj_continue')));
      await _routeUntil(tester,
          () => find.text('Queue did not resume').evaluate().isNotEmpty);
      expect(f.wire.calls.where((m) => m == 'primaryContinueVacant'),
          hasLength(1));
      expect(f.wire.calls.where((m) => m == 'park' || m == 'close'), isEmpty);
      expect(state.signedQueueDeckHostReady, isTrue);
      expect(state.snapshot.currentCueId, old.cueId);
      expect(f.plays, [(source: f.old.uri, at: 0)]);
      // Up clears the native veto; only a fresh click may take the A cursor.
      f.wire.terminalMode = '';
      await tester.runAsync(() => tester.tap(_rk('queue_dj_continue')));
      await _routeUntil(
          tester, () => _rk('soundq_desktop_transport').evaluate().isNotEmpty);
      expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
      expect(state.snapshot.currentCueId, target.cueId);
      expect(state.position.inMilliseconds, 43);
      expect(f.plays,
          [(source: f.old.uri, at: 0), (source: f.replacement.uri, at: 43)]);
      expect(f.wire.calls.where((method) => method == 'primaryContinueVacant'),
          hasLength(2));
      expect(
          f.wire.calls.where((method) => method == 'park' || method == 'close'),
          isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      if (!ready.release.isCompleted) ready.release.complete();
      semantics.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
      'desktop /queue route exit can cancel or drain once and return paused',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final f = (await tester.runAsync(() async {
      final f = await _Fixture.create(binding);
      await f.seedRecordedGeneration();
      return f;
    }))!;
    final state = f.state;
    try {
      final router = await _mountQueue(tester, state);
      await _routeFrames(tester);
      await tester.tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
      await _routeUntil(
          tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
      await tester
          .runAsync(() async => router.go('/queue/imports?attempt=cancel'));
      await _routeUntil(tester,
          () => find.text('Return to Queue paused?').evaluate().isNotEmpty);
      await tester.tap(find.text('Cancel'));
      await _routeFrames(tester);
      expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
      expect(
          f.wire.calls.where((method) => method == 'park' || method == 'close'),
          isEmpty);
      expect(_rk('queue_dj_dock'), findsOneWidget);
      await tester.runAsync(() => tester.tap(find.text('Imports')));
      await _routeUntil(
          tester, () => find.text('Return paused').evaluate().isNotEmpty);
      await tester.runAsync(() => tester.tap(find.text('Return paused')));
      await _routeUntil(
          tester,
          () =>
              router.routerDelegate.currentConfiguration.uri.path ==
              '/queue/imports');
      expect(_rk('soundq_desktop_transport'), findsOneWidget);
      expect(state.signedQueueTransportInUse, false);
      expect(state.isPlaying, false);
      expect(f.plays, [(source: f.old.uri, at: 0)]);
      expect(f.wire.calls.where((method) => method == 'close'), hasLength(1));
      expect(
          f.wire.calls.where((method) => method.startsWith('primaryContinue')),
          isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      if (state.signedQueueTransportInUse) {
        await tester.runAsync(() async {
          try {
            await state
                .returnToLegacyQueueBackend()
                .timeout(const Duration(seconds: 4));
          } catch (_) {/* Preserve the original mounted failure. */}
        });
      }
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

Future<(_Fixture, GoRouter, AuthState, _RouteBiometrics)> _openOwnershipRoute(
    WidgetTester tester, TestWidgetsFlutterBinding binding,
    {ApiClient? api, FutureOr<void> Function(bool)? flx4Authority}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1440, 900);
  addTearDown(tester.view.reset);
  await loadFlightFonts(tester);
  final f = (await tester.runAsync(() async {
    final f = await _Fixture.create(binding);
    await f.appendDuplicates();
    await f.seedRecordedGeneration();
    return f;
  }))!;
  if (flx4Authority != null) {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
        (call) async {
      if (call.method != 'flx4RouteAuthority') return f.wire.handle(call);
      final fields = call.arguments as Map;
      expectSync(fields.keys, ['active']);
      await flx4Authority(fields['active'] as bool);
      return null;
    });
  }
  final biometrics = _RouteBiometrics();
  final auth = AuthState(authService: biometrics);
  await auth.checkAuthStatus();
  expect(auth.isBiometricLocked, isTrue);
  expect(await auth.unlockWithBiometrics(), isTrue); // Local fixture startup.
  biometrics.hold = true;
  final router = await _mountQueue(tester, f.state, auth: auth, api: api);
  await _routeFrames(tester);
  await tester.tap(_rk('queue_dj_view_switch'));
  await _routeFrames(tester);
  await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
  await _routeUntil(tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
  return (f, router, auth, biometrics);
}

OutlinedButton? _releaseButton(WidgetTester tester) {
  final button = find.widgetWithText(OutlinedButton, 'Release DJ output');
  return button.evaluate().isEmpty
      ? null
      : tester.widget<OutlinedButton>(button);
}

Future<void> _lockAndRemount(WidgetTester tester, GoRouter router,
    AuthState auth, _RouteBiometrics biometrics, _Hold close,
    {bool replacePendingDestination = false}) async {
  await tester.runAsync(() async {
    auth.lockIfBiometricRequired();
    if (replacePendingDestination) router.go('/queue?arrival=unlocked');
  });
  await _routeUntil(
      tester, () => find.text('Unlock Sound Q').evaluate().isNotEmpty);
  expect(router.routerDelegate.currentConfiguration.uri.path, '/unlock');
  await _routeUntil(
      tester,
      () =>
          find
              .byType(DesktopPlayAlongHost, skipOffstage: false)
              .evaluate()
              .isEmpty &&
          close.entered.isCompleted &&
          biometrics.unlockEntered.isCompleted);
  biometrics.unlock.complete(true);
  await _routeUntil(tester,
      () => router.routerDelegate.currentConfiguration.uri.path == '/queue');
  expect(_rk('soundq_desktop_rail_container'), findsOneWidget);
}

Future<void> _settleOwnershipRoute(WidgetTester tester, _Fixture f,
    _RouteBiometrics biometrics, List<_Hold> holds) async {
  if (!biometrics.unlock.isCompleted) biometrics.unlock.complete(false);
  f.wire.terminalMode = '';
  f.wire.routeClose = null;
  await tester.runAsync(() async {
    for (final hold in holds) {
      if (!hold.release.isCompleted) hold.release.complete();
    }
  });
  await _routeFrames(tester);
  if (f.state.signedQueueTransportInUse) {
    await tester.runAsync(() => f.state
        .returnToLegacyQueueBackend()
        .timeout(const Duration(seconds: 4)));
  }
  await tester.pumpWidget(const SizedBox.shrink());
  debugDefaultTargetPlatformOverride = null;
}

Future<bool> _routeShortcut(WidgetTester tester, LogicalKeyboardKey modifier,
    LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(modifier);
  try {
    return await tester.sendKeyEvent(key);
  } finally {
    await tester.sendKeyUpEvent(modifier);
  }
}

Future<GoRouter> _mountQueue(WidgetTester tester, PlaybackState state,
    {AuthState? auth,
    ApiClient? api,
    ApiClient? queueApi,
    ConnectivityService? connectivity,
    DownloadState? deviceDownloads,
    ThemeData? theme,
    ValueListenable<DesktopDjBeatGrids>? beatGrids,
    String location = '/queue'}) async {
  final session = auth ?? _RouteAuth();
  final router = createRouter(session)..go(location);
  final commands = CommandRegistry(playbackState: state);
  final queue = QueueProvider(queueApi ?? _RouteQueueApi());
  final downloads = deviceDownloads ?? _RouteDownloads();
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  addTearDown(() {
    router.dispose();
    session.dispose();
    downloads.dispose();
    commands.dispose();
    queue.dispose();
  });
  await tester.pumpWidget(riverpod.ProviderScope(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      child: MultiProvider(
        providers: [
          if (api != null) Provider<ApiClient>.value(value: api),
          if (connectivity != null)
            ChangeNotifierProvider<ConnectivityService>.value(
                value: connectivity),
          if (beatGrids != null)
            ValueListenableProvider<DesktopDjBeatGrids>.value(value: beatGrids),
          ChangeNotifierProvider<AuthState>.value(value: session),
          ChangeNotifierProvider<DownloadState>.value(value: downloads),
          ChangeNotifierProvider<PlaybackState>.value(value: state),
          ChangeNotifierProvider<QueueProvider>.value(value: queue),
          Provider<CommandRegistry>.value(value: commands),
        ],
        child: RepaintBoundary(
            key: _routeRasterRoot,
            child: MaterialApp.router(
              routerConfig: router,
              theme: theme,
              debugShowCheckedModeBanner: false,
              builder: (context, child) => CommandHost(
                  registry: commands,
                  contextFor: (_) => CommandContext(
                      playbackState: state,
                      navigation: _RouteNavigation(router),
                      observeOrdinaryPlay: (action) =>
                          withPlaybackResumeFeedback(
                              FocusManager.instance.primaryFocus?.context ??
                                  context,
                              state,
                              action,
                              router: router)),
                  child: child!),
            )),
      )));
  return router;
}

class _RouteQueueApi extends Fake implements ApiClient {
  @override
  Future<QueueState> getQueue() async => QueueState.empty();
}

class _RouteNavigation extends Fake implements CommandNavigation {
  _RouteNavigation(this.router);
  final GoRouter router;
  @override
  void go(String location) => router.go(location);
  @override
  bool get canBack => router.canPop();
}

class _RouteDownloads extends ChangeNotifier implements DownloadState {
  @override
  int get downloadCount => 0;
  @override
  String get formattedTotalSize => '0 B';
  @override
  Set<int> get downloadedTrackIds => {};
  @override
  bool isDownloading(int id) => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _CloseHold extends _Hold {
  _CloseHold() : super('close', null);
  final replied = Completer<void>();
}

class _RouteBiometrics extends Fake implements AuthService {
  bool hold = false;
  final unlockEntered = Completer<void>();
  final unlock = Completer<bool>();
  @override
  Future<bool> isAuthenticated() async => true;
  @override
  Future<bool> isBiometricUnlockEnabled() async => true;
  @override
  Future<bool> isBiometricUnlockAvailable() async => true;
  @override
  Future<bool> unlockWithBiometrics() async {
    if (!hold) return true;
    if (!unlockEntered.isCompleted) unlockEntered.complete();
    return unlock.future;
  }
}

class _RouteAuth extends ChangeNotifier implements AuthState {
  @override
  int get sessionRevision => 0;
  @override
  bool get hasLocalSession => true;
  @override
  bool get isAuthenticated => true;
  @override
  bool get isBiometricLocked => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _routeFrames(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 24));
  await tester.pump(const Duration(milliseconds: 240));
}

Future<void> _routeUntil(WidgetTester tester, bool Function() done) async {
  for (var attempt = 0; attempt < 80; attempt++) {
    await _routeFrames(tester);
    if (done()) return;
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
  }
  fail('Timed out waiting for mounted signed Queue transition');
}

Future<void> _tapUntil(WidgetTester tester, Finder target, _Hold hold) async {
  await tester.runAsync(() => tester.tap(target));
  await _routeUntil(tester, () => hold.entered.isCompleted);
}

Future<void> _routeCapture(WidgetTester tester, String name) async {
  const directory = String.fromEnvironment('SOUNDQ_QUEUE_DJ_RASTERS');
  if (directory.isEmpty) return;
  final boundary =
      tester.renderObject<RenderRepaintBoundary>(find.byKey(_routeRasterRoot));
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await File('$directory/$name.png')
          .writeAsBytes(data.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}
