part of 'signed_queue_core_test.dart';

void _flx4RouteCase(TestWidgetsFlutterBinding binding) {
  testWidgets(
      'desktop /queue FLX4 projection uses the exact deck and mixer receipts',
      (tester) async {
    _retirementContactViewport(tester);
    await loadFlightFonts(tester);
    const a = {'sourceId': 19, 'generation': 5};
    const b = {'sourceId': 27, 'generation': 6};
    final commands = <(String, String)>[];
    final authority = <bool>[];
    Map<String, Object>? pending;
    Completer<void>? holdPoll;
    var enteredPoll = Completer<void>();
    final visits = <int>[];
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'b', activate: false,
            wrap: (wire, call) async {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          if (call.method == 'flx4RouteAuthority') {
            authority.add(args['active'] as bool);
            return null;
          }
          if (call.method == 'flx4Input') {
            visits.add(args['visit'] as int);
            final next = pending;
            pending = null;
            if (next != null && holdPoll != null) {
              enteredPoll.complete();
              await holdPoll.future;
            }
            return {
              'token': args['token'],
              'status': next == null ? 'idle' : 'intent',
              ...?next,
            };
          }
          if (call.method == 'park' || call.method == 'close') {
            return {'token': args['token'], 'drained': call.method == 'close'};
          }
          if (args.remove('flx4Intent') case final String id) {
            commands.add((call.method, id));
          }
          final reply = await wire.handle(MethodCall(call.method, args));
          return call.method == 'activate'
              ? {...reply as Map, 'flx4BasicInput': true}
              : reply;
        })))!;
    final state = fixture.f.state;
    void offer(String id, String slot, {Map<String, int> peer = b}) {
      pending = {
        'intent': id,
        'slot': slot,
        'outputEpoch': 1,
        if (slot != 'B') 'slotA': a,
        if (slot != 'A') 'slotB': peer,
        if (slot == 'pair') 'value': 1.0,
      };
    }

    bool playing(String slot) =>
        tester.widget<IconButton>(_rk('queue_dj_play_$slot')).isSelected ==
        true;
    Future<void> press(
        String id, String slot, bool plays, String method) async {
      final before = commands.length;
      expect(playing(slot), !plays);
      offer(id, slot);
      await _routeUntil(tester, () => playing(slot) == plays);
      expect(commands.skip(before), [(method, id)]);
    }

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    try {
      await _mountQueue(tester, state);
      await _retirementContactOpenPair(tester, fixture);
      expect(authority, [true]);
      await press('b-on', 'B', true, 'deckBPlay');
      await press('a-off', 'A', false, 'primaryPause');
      await press('a-on', 'A', true, 'primaryPlay');
      await press('b-off', 'B', false, 'deckBPause');
      await press('b-on-again', 'B', true, 'deckBPlay');

      offer('foreign-b', 'pair', peer: {'sourceId': 27, 'generation': 7});
      await _routeUntil(tester, () => pending == null);
      await _routeFrames(tester);
      expect(fixture.wire.count('mixerSubmit'), 0);

      holdPoll = Completer<void>();
      offer('before-modal', 'pair');
      await _routeUntil(tester, () => enteredPoll.isCompleted);
      await tester.tap(_rk('queue_dj_return_list'));
      await _routeUntil(tester,
          () => find.text('Return to Queue paused?').evaluate().isNotEmpty);
      expect(authority, [true, false]);
      await tester.tap(find.text('Cancel'));
      await _routeUntil(tester, () => authority.length == 3);
      expect(authority, [true, false, true]);
      holdPoll.complete();
      await _routeFrames(tester);
      expect(fixture.wire.count('mixerSubmit'), 0);

      holdPoll = Completer<void>();
      enteredPoll = Completer<void>();
      offer('retired-view', 'pair');
      await _routeUntil(tester, () => enteredPoll.isCompleted);
      final retiredVisit = visits.last;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      expect(authority, [true, false, true, false]);
      holdPoll.complete();
      await _routeFrames(tester);
      expect(fixture.wire.count('mixerSubmit'), 0);
      holdPoll = null;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _routeUntil(tester, () => visits.last > retiredVisit);
      expect(authority, [true, false, true, false, true]);

      final ack = fixture.wire.hold('mixerObserve', status: 'applied');
      offer('fresh-pair', 'pair');
      await _routeUntil(tester, () => ack.entered.isCompleted);
      expect(commands.last, ('mixerSubmit', 'fresh-pair'));
      expect(fixture.wire.count('mixerSubmit'), 1);
      expect(_rk('queue_dj_mix_ack'), findsNothing);
      ack.release.complete();
      await _routeUntil(tester,
          () => find.text('Crossfader • 100% B applied').evaluate().isNotEmpty);
      expect(fixture.wire.count('mixerObserve'), 2);
      expect(tester.takeException(), isNull);
    } finally {
      if (holdPoll case final hold? when !hold.isCompleted) hold.complete();
      fixture.wire.releaseRouteHold();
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
