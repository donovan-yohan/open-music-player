part of 'signed_queue_core_test.dart';

void _libraryContactCases(TestWidgetsFlutterBinding binding) {
  if (!_enabled) return;
  for (final activation in ['pointer', 'keyboard', 'semantics']) {
    testWidgets('desktop /queue Library Replace B contact: $activation',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 740);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final library = await tester.runAsync(_LibraryContactFixture.open);
      final fixture = library!;
      final mutations = <(String, Object?, Object?)>[];
      String? queuePath;
      var cleaningUp = false;
      final pair = (await tester.runAsync(() => _PairFixture.create(
            binding,
            'replace',
            activate: false,
            downloader: fixture.audio.download,
            wrap: (wire, call) async {
              final args = Map<String, dynamic>.from(call.arguments as Map);
              if (cleaningUp && call.method == 'park') return {'parked': true};
              if (cleaningUp && call.method == 'close') {
                return {'token': args['token'], 'drained': true};
              }
              if (call.method == 'deckBStage' || call.method == 'deckBDetach') {
                mutations
                    .add((call.method, args['sourceId'], args['generation']));
              }
              if (call.method == 'deckBStage' && args['generation'] == 7) {
                expectSync(args['path'], isNot(queuePath));
                // Only rebase the fixture path; keep exact Runner keys.
                call = MethodCall(call.method, {...args, 'path': queuePath});
              }
              return wire.handle(call);
            },
          )))!;
      queuePath = pair.peerFile.path;
      final state = pair.f.state;
      final semantics = tester.ensureSemantics();
      final x = find.text('Library X').hitTestable();
      final y = find.text('Library Y').hitTestable();
      final replace = _rk('queue_dj_library_load_b').hitTestable();
      final ink = find.descendant(of: replace, matching: find.byType(InkWell));
      final adopted = _rk('queue_dj_library_b_zero');
      final refused = find.text('Deck B load not confirmed');
      TestGesture? held;

      Future<void> tap(Finder finder) async {
        expect(finder.hitTestable(), findsOneWidget);
        await tester.runAsync(() => tester.tap(finder));
      }

      void expectNoPick() {
        expect(fixture.resolves, isEmpty);
        expect(mutations, [('deckBStage', 27, 6)]);
        expect(fixture.audio.objectReads, 0);
        expect(adopted, findsNothing);
      }

      try {
        await _mountQueue(tester, state,
            api: fixture.api, auth: _LibraryRouteAuth());
        await _routeFrames(tester);
        await tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        await tap(_rk('queue_dj_activate'));
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        final incumbent = state.snapshot.cues[1];
        await tap(_rk('queue_dj_load_B_${incumbent.queueItemId}'));
        await _routeUntil(
            tester,
            () => _rk('queue_dj_assignment_B_${incumbent.queueItemId}')
                .evaluate()
                .isNotEmpty);
        expect(mutations, [('deckBStage', 27, 6)]);
        await tap(_rk('queue_dj_play_B'));
        await _routeUntil(
            tester, () => find.byTooltip('Pause Deck B').evaluate().isNotEmpty);
        await tap(_rk('queue_dj_play_B'));
        await _routeUntil(
            tester, () => find.byTooltip('Play Deck B').evaluate().isNotEmpty);
        if (activation == 'pointer') {
          // A compact viewport gives the desktop console a competing scroll
          // recognizer, so Material tap-down isn't accepted immediately.
          tester.view.physicalSize = const Size(960, 740);
          await tester.pump();
        }
        await tap(find.widgetWithText(TextButton, 'Library').hitTestable());
        final yLabel = find.text('Library Y');
        await _routeUntil(tester, () => yLabel.evaluate().isNotEmpty);
        expect(y, findsOneWidget);
        await tap(x);
        await tester.pump();
        expect(find.descendant(of: replace, matching: find.text('Replace B')),
            findsOneWidget);
        final originalButton = tester.element(replace);
        final originalAction = tester.widget<TextButton>(replace).onPressed;
        expect(originalAction, isNotNull);

        if (activation == 'pointer') {
          final beforeDown = tester.binding.clock.now();
          held = await tester.startGesture(tester.getCenter(replace));
          // A second contact selects Y and rebuilds the still-enabled button
          // before the first contact is released, with no elapsed press timeout.
          await tester.tap(y);
          await tester.pump();
          expect(tester.binding.clock.now(), beforeDown);
          expect(tester.element(replace), same(originalButton));
          final reboundAction = tester.widget<TextButton>(replace).onPressed;
          expect(reboundAction, isNotNull);
          expect(reboundAction, isNot(same(originalAction)));
          final row = find.ancestor(
              of: y,
              matching: find.byWidgetPredicate((widget) =>
                  widget is Semantics && widget.properties.selected != null));
          expect(tester.widget<Semantics>(row).properties.selected, isTrue);
          final inkStates = tester.widget<InkWell>(ink).statesController!;
          expect(inkStates.value, isNot(contains(WidgetState.pressed)),
              reason: 'Y rebuilt before native tap-down recognition');
          await tester.pump(const Duration(milliseconds: 120));
          expect(inkStates.value, contains(WidgetState.pressed));
          expectNoPick();
          await tester.runAsync(held.up);
          held = null;
          await _routeFrames(tester);
          if (replace.evaluate().isEmpty || fixture.resolves.isNotEmpty) {
            // Admission hides the button while busy, before any I/O. If
            // admitted, wait for the terminal UI to report the full effects.
            await _routeUntil(
                tester,
                () =>
                    adopted.evaluate().isNotEmpty ||
                    refused.evaluate().isNotEmpty);
          }
          expect(fixture.resolves, isEmpty,
              reason:
                  'held X release may not resolve Y; Runner mutations: $mutations');
          expectNoPick();

          held = await tester.startGesture(tester.getCenter(replace));
          await tester.pump(const Duration(milliseconds: 120));
          await held.cancel();
          held = null;
          await _routeFrames(tester);
          expectNoPick();

          held = await tester.startGesture(tester.getCenter(replace),
              kind: ui.PointerDeviceKind.mouse);
          // A fresh down on Y stays valid even after reselecting the same Y.
          await tester.tap(y);
          await tester.pump(const Duration(milliseconds: 120));
          expectNoPick();
          await tester.runAsync(held.up);
          held = null;
        } else {
          // A held X contact must not steal an independent activation on Y.
          held = await tester.startGesture(tester.getCenter(replace));
          await tap(y);
          await tester.pump();
          expectNoPick();
          if (activation == 'keyboard') {
            final label =
                find.descendant(of: ink, matching: find.text('Replace B'));
            final focus = Focus.of(tester.element(label));
            focus.requestFocus();
            await tester.pump();
            expect(focus.hasPrimaryFocus, isTrue);
            await tester
                .runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.enter));
          } else {
            final node = tester.getSemantics(replace);
            expect(node.getSemanticsData().hasAction(ui.SemanticsAction.tap),
                isTrue);
            await tester.runAsync(() async {
              node.owner!.performAction(node.id, ui.SemanticsAction.tap);
            });
          }
        }
        await _routeUntil(
            tester,
            () =>
                adopted.evaluate().isNotEmpty || refused.evaluate().isNotEmpty);
        if (held != null) {
          await held.up();
          held = null;
          await _routeFrames(tester);
        }
        expect(adopted, findsOneWidget);
        expect(fixture.resolves, [
          {
            'trackIds': [27],
            'librarySourceRevision': _ExactLibraryRoute.revision
          }
        ]);
        expect(fixture.audio.objectReads, 1);
        expect(mutations, [
          ('deckBStage', 27, 6),
          ('deckBDetach', 27, 6),
          ('deckBStage', 27, 7)
        ]);
        expect(pair.wire.count('deckBPlay'), 1,
            reason: 'no replacement autoplay');
        expect(tester.takeException(), isNull);
      } finally {
        cleaningUp = true;
        await held?.cancel();
        semantics.dispose();
        await _routeFrames(tester);
        if (state.signedQueueTransportInUse) {
          await tester.runAsync(state.returnToLegacyQueueBackend);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets('desktop /queue Library Replace A contact: exact rendered offer',
      (tester) async {
    final fixture = (await tester.runAsync(_LibraryContactFixture.open))!;
    final auth = _LibraryRouteAuth();
    addTearDown(auth.dispose);
    final picks = <(String, int)>[];
    var offer = 'first';
    late StateSetter updateOffer;
    final load = _rk('queue_dj_library_load_a').hitTestable();
    final row = find.text('Library Y').hitTestable();
    TestGesture? held;

    try {
      await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<ApiClient>.value(value: fixture.api),
          ChangeNotifierProvider<AuthState>.value(value: auth),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                height: 800,
                child: StatefulBuilder(builder: (context, setState) {
                  updateOffer = setState;
                  final renderedOffer = offer;
                  return DesktopQueueDjLibrary(
                    active: () => true,
                    loadA: (source) =>
                        picks.add((renderedOffer, source.trackId)),
                    loadB: null,
                    replaceA: true,
                    replaceB: false,
                  );
                }),
              ),
            ),
          ),
        ),
      ));
      await _routeUntil(tester, () => row.evaluate().isNotEmpty);
      await tester.tap(row);
      await tester.pump();
      final element = tester.element(load);
      held = await tester.startGesture(tester.getCenter(load));
      updateOffer(() => offer = 'second');
      await tester.pump();
      expect(tester.element(load), same(element));
      final ink = find.descendant(of: load, matching: find.byType(InkWell));
      final states = tester.widget<InkWell>(ink).statesController!;
      expect(states.value, isNot(contains(WidgetState.pressed)));
      await tester.pump(const Duration(milliseconds: 120));
      expect(states.value, contains(WidgetState.pressed));
      expect(picks, isEmpty);
      await held.up();
      held = null;
      expect(picks, [('first', 27)]);
      await tester.tap(load);
      expect(picks, [('first', 27), ('second', 27)]);
    } finally {
      await held?.cancel();
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

final class _LibraryContactFixture {
  final audio = _ExactLibraryRoute(hold: false, fault: null);
  final resolves = <Object?>[];
  late final ApiClient api;

  static Future<_LibraryContactFixture> open() async {
    final result = _LibraryContactFixture();
    await result.audio.open();
    final storage = SecureStorage(tokenStorage: MemoryTokens());
    await storage.saveTokens(
        accessToken: 'fixture-a', refreshToken: 'fixture-refresh');
    result.api = ApiClient(
        storage: storage,
        dio: mockQueueDio((request) async {
          if (request.url.path.endsWith('/library')) {
            return http.Response(
                jsonEncode({
                  'total': 2,
                  'tracks': [
                    for (final (id, title, revision) in [
                      (43, 'Library X', List.filled(64, 'c').join()),
                      (27, 'Library Y', _ExactLibraryRoute.revision),
                    ])
                      {
                        'id': id,
                        'title': title,
                        'duration_ms': 3000,
                        'file_size_bytes': result.audio.librarySize,
                        'source_revision': revision,
                      }
                  ],
                }),
                200);
          }
          expectSync(request.url.path, endsWith('/playback/urls'));
          result.resolves.add(jsonDecode(request.body));
          final data = await result.audio.api.post<Map<String, dynamic>>(
              '/playback/urls',
              data: jsonDecode(request.body));
          return http.Response(jsonEncode(data.data), 200);
        }));
    return result;
  }
}
