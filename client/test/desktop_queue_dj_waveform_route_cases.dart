part of 'signed_queue_core_test.dart';

void _waveformRouteCases(TestWidgetsFlutterBinding binding) {
  testWidgets('desktop /queue uses only accepted source waveform cursors',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 740);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final fixture = (await tester.runAsync(
        () => _PairFixture.create(binding, 'rate', activate: false)))!;
    final state = fixture.f.state;
    Object? token;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
        (call) async {
      if (call.method == 'park' || call.method == 'close') {
        expect(call.arguments, {'token': token});
        return {'token': token, if (call.method == 'close') 'drained': true};
      }
      final result = await fixture.wire.handle(call);
      if (call.method == 'prepare') token = (result as Map)['token'];
      return result;
    });
    final router = await _mountQueue(tester, state);
    final a = _rk('queue_dj_source_cursor_A');
    final b = _rk('queue_dj_source_cursor_B');
    try {
      await _routeFrames(tester);
      expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
      if (!_enabled) {
        expect(_rk('queue_dj_view_switch'), findsNothing);
        expect(a, findsNothing);
        expect(b, findsNothing);
        expect(fixture.wire.calls, isEmpty);
        return;
      }
      await tester.tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      expect(a, findsNothing);
      expect(b, findsNothing);
      expect(find.text('No track loaded'), findsNWidgets(2));
      await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
      await _routeUntil(
          tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
      expect(a, findsOneWidget);
      expect(b, findsNothing);
      expect(find.text('Waveform unavailable'), findsOneWidget);
      expect(find.text('No track loaded'), findsOneWidget);
      await _routeCapture(tester, 'waveform-route-vacant-1280');

      final target = state.snapshot.cues[1];
      final sibling = state.snapshot.cues[2];
      final load = _rk('queue_dj_load_B_${target.queueItemId}');
      final loading = fixture.wire.hold('deckBObserve', status: 'cursor');
      await _tapUntil(tester, load, loading);
      expect(a, findsOneWidget);
      expect(b, findsNothing);
      loading.release.complete();
      final accepted = _rk('queue_dj_assignment_B_${target.queueItemId}');
      await _routeUntil(tester, () => accepted.evaluate().isNotEmpty);
      expect(_rk('queue_dj_assignment_B_${sibling.queueItemId}'), findsNothing);
      expect(b, findsOneWidget);
      expect(find.text('Waveform unavailable'), findsNWidgets(2));
      expect(_rk('queue_dj_source_peaks_A'), findsNothing);
      expect(_rk('queue_dj_source_peaks_B'), findsNothing);
      await _routeCapture(tester, 'waveform-route-ready-1280');

      final play = _rk('queue_dj_play_B');
      final playing = fixture.wire.hold('deckBObserve', status: 'cursor');
      await _tapUntil(tester, play, playing);
      expect(a, findsOneWidget);
      expect(b, findsNothing);
      playing.release.complete();
      await _routeUntil(
          tester, () => tester.widget<IconButton>(play).onPressed != null);
      expect(a, findsOneWidget);
      expect(b, findsNothing);
      final observes = fixture.wire.count('deckBObserve');
      await _routeFrames(tester);
      expect(fixture.wire.count('deckBObserve'), observes);
    } finally {
      fixture.wire.releaseRouteHold();
      if (state.signedQueueTransportInUse) {
        await tester.runAsync(() => state
            .returnToLegacyQueueBackend()
            .timeout(const Duration(seconds: 5)));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
