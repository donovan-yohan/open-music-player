part of 'signed_queue_core_test.dart';

// The packet-to-wire half uses real MIDIPacketList memory in flx4_midi_input.swift.
class _BrowseWire {
  _BrowseWire({this.generation = 5});
  final int generation;
  Map<String, Object>? pending;
  final caps = {'flx4BasicInput': true, 'flx4BrowseVersion': 1};
  Completer<bool>? gate;
  int? lastDeliveredRevision;
  Future<Object> poll(Map<String, dynamic> args) async {
    final next = pending;
    pending = null;
    if (next != null) lastDeliveredRevision = args['browserRevision'] as int?;
    final deliver = next != null && (gate == null || await gate!.future);
    return {
      'token': args['token'],
      'status': 'idle',
      if (deliver)
        'browse': {
          'visit': args['visit'],
          'revision': args['browserRevision'],
          'outputEpoch': 1,
          'slotA': {'sourceId': 19, 'generation': generation},
          ...next
        }
    };
  }

  Future<void> send(WidgetTester tester, String action,
      {int? steps, int? stale}) async {
    pending = {
      'action': action,
      if (steps != null) 'steps': steps,
      if (stale != null) 'revision': stale
    };
    await _routeUntil(tester, () => pending == null);
    await _routeFrames(tester);
  }
}

enum _LibraryFault { staleRevision, descriptorLength, objectHash, objectLength }

void _libraryMatchBpmCases(TestWidgetsFlutterBinding binding) {
  for (final (name, confidenceA, confidenceB, enabled) in [
    ('low Library B', .92, .2, false),
    ('low playlist A', .2, .92, false),
    ('out-of-range playlist A', 1.1, .92, false),
    ('trusted pair', .92, .92, true),
  ]) {
    testWidgets('desktop /queue Library Match BPM $name', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final sim = _ManualOccupiedAWire('Library')..holdAJoin = false;
      final match = _MatchReplay();
      match.frames['A'] = 0;
      match.rates['B'] = 1.05;
      final library = _ExactLibraryRoute(
          hold: false,
          fault: null,
          audioBytes: _wave(144000, 24000, 1900, -2100, 19, 43,
              '9940079e95381dde88dac70f4259279d698103f028bb9cbdf4d7ab9c49853b28')
            ..[44] ^= 1);
      // Refresh the same track through the playlist's exact membership read.
      // Each deck must keep the confidence of its own admitted selection.
      library.mayRefuseIncumbent = true;
      library.editResponse = (url, data) {
        if (!url.path.endsWith('/library')) return;
        final row = (data['tracks'] as List).single as Map;
        if (row['id'] != 27) return;
        expectSync(url.queryParameters['fields']!.split(','),
            contains('analysis_summary'));
        row['analysis_status'] = 'analyzed';
        row['analysis_summary'] = {
          'bpm': {
            'value': 120.0,
            'confidence': url.queryParameters.containsKey('track_id')
                ? confidenceA
                : confidenceB,
          }
        };
      };
      const stamp =
          'beat-this-final0-v1.1.0-audio2frames-postprocessor-dynamic-meter-posterior-v3';
      final releaseA = Completer<void>();
      var grids = 0;
      library.analysis = () async {
        if (++grids == 2) await releaseA.future;
        return {
          'track_id': 27,
          'schema_version': 1,
          'status': 'analyzed',
          'summary': {
            'beat_grid': {
              'provenance': stamp,
              'confidence': .91,
              'beats_ms': [0, 500, 1000, 1500, 2000, 2500],
            },
          },
          'provenance': {
            'analyzer': 'omp-mir-analyzer',
            'model_versions': {'tempo': stamp},
            'source_timing_receipt': {
              'version': 1,
              'source_sha256': 'sha256:${sha256.convert(library.bytes)}',
              'encoded_bytes': library.bytes.length,
              'source_rate_hz': 24000,
              'source_frames': 144000,
              'source_time_origin_frame': 0,
            },
          },
        };
      };
      final pair = (await tester.runAsync(() async {
        await library.open();
        return _PairFixture.create(binding, 'rate',
            activate: false,
            downloader: library.download, wrap: (wire, call) async {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          switch (call.method) {
            case 'activate':
              return {
                ...await wire.handle(call) as Map,
                'djDeckFrameVersion': 1
              };
            case 'flx4RouteAuthority':
              return null;
            case 'djDeckFrame':
              return {
                ...await match.handle(call.method, args),
                if (args['sourceId'] == 27) ...{
                  'sourceRateHz': 24000,
                  'sourceFrames': 144000,
                },
              };
            case 'djDeckTempo':
              return match.handle(call.method, args);
          }
          return sim.handle(wire, call);
        });
      }))!;
      sim.queuePeerPath = pair.peerFile.path;
      final state = pair.f.state;
      Future<void> tap(Finder target) async {
        await _routeUntil(
            tester, () => target.hitTestable().evaluate().isNotEmpty);
        await tester.runAsync(() => tester.tap(target.hitTestable().last));
      }

      Finder button(String side) => _rk('queue_dj_match_bpm_$side');
      bool available(String side) =>
          tester.widget<OutlinedButton>(button(side)).enabled;
      try {
        await _mountQueue(tester, state,
            api: library.api, auth: _LibraryRouteAuth());
        await tap(_rk('queue_dj_view_switch'));
        await tap(_rk('queue_dj_activate'));
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        await tap(find.widgetWithText(TextButton, 'Library'));
        await _routeUntil(tester,
            () => find.text('Recent Library track').evaluate().isNotEmpty);
        await tester.enterText(_rk('queue_dj_library_search'), 'rendition');
        final row = find.descendant(
            of: find.byType(DesktopQueueDjLibrary),
            matching: find.text('Exact Library rendition'));
        await tap(row);
        await tap(_rk('queue_dj_library_load_b'));
        await _routeUntil(
            tester, () => _rk('queue_dj_beat_notches_B').evaluate().isNotEmpty);
        await tap(_rk('queue_dj_play_B'));
        await _routeUntil(
            tester, () => find.byTooltip('Pause Deck B').evaluate().isNotEmpty);
        await tap(find.widgetWithText(TextButton, 'Playlists'));
        await tap(find.text('Weekend'));
        await tap(row);
        await tap(_rk('queue_dj_library_load_a'));
        await _routeUntil(tester, () => grids == 2);
        await _routeFrames(tester);
        expect(library.memberReads, [27]);
        expect(library.exactRequests, 2);
        final visit = tester
            .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
            .visit;
        expect((visit.a, visit.b), (null, null));
        expect(visit.libraryA!.location?.playlistId, 9);
        expect(visit.libraryB!.location, isNull);
        expect(tester.widget<Text>(_rk('queue_dj_live_bpm_A')).data, '120.0');
        expect(tester.widget<Text>(_rk('queue_dj_live_bpm_B')).data, '126.0');
        expect((available('A'), available('B')), (false, false));
        releaseA.complete();
        await _routeUntil(
            tester, () => _rk('queue_dj_beat_notches_A').evaluate().isNotEmpty);
        await _routeFrames(tester);
        expect(_rk('queue_dj_beat_notches_B'), findsOneWidget);
        final offered = (available('A'), available('B'));
        for (final side in ['A', 'B']) {
          await tester.tap(button(side));
          await _routeFrames(tester);
        }
        expect(match.writes, enabled ? [('A', 1.05), ('B', 1.0)] : isEmpty);
        expect(offered, (enabled, enabled));
      } finally {
        if (!releaseA.isCompleted) releaseA.complete();
        await tester.runAsync(state.returnToLegacyQueueBackend);
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}

void _libraryRouteCases(TestWidgetsFlutterBinding binding) {
  if (!_enabled) return;
  _libraryMatchBpmCases(binding);
  _firstLibraryBRetirementCases(binding);
  _malformedPickCases(binding);
  _libraryPagingCases();
  test('incumbent signer refusal cannot hide an unauthorized Library pick',
      () async {
    final ordinary = {
      'trackIds': [19],
      'ttlSeconds': defaultSignedAudioTtlSeconds,
    };
    for (final kind in [
      'repeat',
      'after membership',
      'extra field',
      'invalid JSON'
    ]) {
      final fixture = _ExactLibraryRoute(hold: false, fault: null, trackId: 19)
        ..mayRefuseIncumbent = true;
      await fixture.open();
      Future<void> refused(Object body) => expectLater(
          fixture.api.post<Object?>('/playback/urls', data: body),
          throwsException);
      if (kind == 'repeat') {
        await refused(ordinary);
        expect(fixture.exactRequests, 0);
      } else if (kind == 'after membership') {
        await fixture.api.get<Object?>('/library', queryParameters: {
          'track_id': '19',
        });
        expect(fixture.memberReads, [19]);
      }
      await refused(kind == 'invalid JSON'
          ? '{'
          : {
              ...ordinary,
              if (kind == 'extra field')
                'librarySourceRevision': 'not-authorized',
            });
      expect(fixture.exactRequests, 1, reason: kind);
      expect(fixture.exactSettled, 0);
      expect(fixture.objectReads, 0);
    }
  });
  for (final (expires, fault, name) in [
    (
      false,
      null,
      'search plays B only after exact paused-zero ACK without wire duration',
    ),
    (true, null, 'Load B expires across tab handback'),
    (false, null, 'paged search FLX4 loads B'),
    (false, null, 'saved playlist duplicate loads B'),
    (true, null, 'saved playlist duplicate expires before bytes'),
    (false, null, 'saved playlist FLX4 browse and load B'),
    (false, null, 'saved playlist FLX4 ignored filter singleton wrong ID'),
    (false, null, 'saved playlist FLX4 ignored filter first page'),
    for (final fault in _LibraryFault.values)
      (false, fault, 'Load B refuses ${fault.name}'),
  ]) {
    testWidgets('desktop /queue Library $name', (tester) async {
      final paging = name.startsWith('paged search');
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize =
          paging ? const Size(1280, 740) : const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final p = (await tester.runAsync(() async {
        final fixture = _ExactLibraryRoute(hold: expires, fault: fault);
        await fixture.open();
        return (
          fixture,
          await _PairFixture.create(binding, 'stale',
              activate: false, downloader: fixture.download)
        );
      }))!;
      final physical = name.contains('FLX4') ? _BrowseWire() : null;
      if (physical != null) {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      final (fixture, pair) = p;
      if (paging) {
        await _primeDjArtwork();
        fixture.libraryPage = fixture.searchPage;
      }
      fixture.mayRefuseIncumbent = physical != null;
      if (physical != null) addTearDown(() => expect(fixture.exactRequests, 1));
      fixture.paged = physical != null;
      fixture.membershipUnavailable = physical != null;
      fixture.legacyPage = name.contains('ignored filter') ? name : null;
      final f = pair.f, wire = pair.wire;
      final stage = <String, dynamic>{},
          play = <String, dynamic>{},
          activation = <String, dynamic>{};
      String? exactPath;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
          (call) async {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        if (physical != null && call.method == 'flx4Input') {
          return physical.poll(args);
        }
        if (physical != null && call.method == 'flx4RouteAuthority') {
          return null;
        }
        switch (call.method) {
          case 'activate':
            activation.addAll(args);
            if (physical != null) {
              return {...await wire.handle(call) as Map, ...physical.caps};
            }
          case 'deckBStage':
            stage.addAll(args);
            exactPath = args['path'] as String;
            expectSync(exactPath, isNot(pair.peerFile.path));
            // The retained real Runner capture names its own b.wav. Change
            // only the fixture path, preserving every actual assignment key.
            args['path'] = pair.peerFile.path;
            return wire.handle(MethodCall(call.method, args));
          case 'deckBPlay':
            play.addAll(args);
        }
        return wire.handle(call);
      });
      try {
        final router = await _mountQueue(tester, f.state,
            api: fixture.api,
            auth: _LibraryRouteAuth(),
            theme:
                paging ? SoundQDesktopTheme.apply(AppTheme.darkTheme) : null);
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        expect(find.byTooltip('Pause Deck A'), findsOneWidget);
        final before = f.state.snapshot;
        final queueTab = find.widgetWithText(TextButton, 'Queue').hitTestable();
        final libraryTab =
            find.widgetWithText(TextButton, 'Library').hitTestable();
        final cont = _rk('queue_dj_continue');
        VoidCallback? continueAction() =>
            tester.widget<FilledButton>(cont).onPressed;
        expect(continueAction(), isNotNull);
        expect(libraryTab, findsOneWidget);
        expect(tester.widget<TextButton>(libraryTab).onPressed, isNotNull,
            reason:
                'Library browse is actionable on the mounted signed A host');
        if (expires) {
          final queueSearch = _rk('queue_dj_search');
          await tester.enterText(queueSearch, 'Sibling');
          await tester.pump();
          await tester.tap(libraryTab);
          await _routeFrames(tester);
          await tester.tap(queueTab);
          await _routeFrames(tester);
          expect(tester.widget<TextField>(queueSearch).controller!.text,
              'Sibling');
          expect(continueAction(), isNotNull,
              reason: 'a tab-only round trip does not fence vacant Continue');
        }
        final oldContinue = continueAction()!;
        final saved = name.startsWith('saved playlist');
        if (saved) {
          if (physical != null) {
            await physical.send(tester, 'nextTab');
            await _routeUntil(tester,
                () => find.text('Recent Library track').evaluate().isNotEmpty);
            await physical.send(tester, 'nextTab');
          } else {
            await tester.tap(find.widgetWithText(TextButton, 'Playlists'));
          }
          final crate = find.text('Weekend');
          if (physical != null) {
            Future<void> page(int steps, String first) async {
              await _routeUntil(
                  tester, () => find.text(first).evaluate().isNotEmpty);
              await physical.send(tester, 'turn', steps: steps);
              await physical.send(tester, 'open');
            }

            await _routeUntil(
                tester, () => find.text('Crate 0').evaluate().isNotEmpty);
            final previousTab = physical.lastDeliveredRevision!;
            await physical.send(tester, 'turn', steps: 1, stale: previousTab);
            expect(
                tester
                    .widget<ListTile>(find.widgetWithText(ListTile, 'Crate 0'))
                    .selected,
                false);
            await physical.send(tester, 'turn', steps: 19);
            final tallTile = find.widgetWithText(
                ListTile, 'Crate 18\nExtended\nprogramme\nnotes');
            Rect viewportOf(Finder tile) => tester.getRect(find
                .ancestor(of: tile, matching: find.byType(Scrollable))
                .first);
            expect(tester.getRect(tallTile).bottom,
                lessThanOrEqualTo(viewportOf(tallTile).bottom + .01));
            final beforeHighlight = physical.lastDeliveredRevision!;
            await physical.send(tester, 'turn',
                steps: 1, stale: beforeHighlight);
            final selectedTile = find.widgetWithText(ListTile, 'Crate 19');
            expect(tester.widget<ListTile>(selectedTile).selected, isTrue);
            final viewport = tester.getRect(find
                .ancestor(of: selectedTile, matching: find.byType(Scrollable))
                .first);
            expect(tester.getRect(selectedTile).bottom,
                lessThanOrEqualTo(viewport.bottom + .01));
            await physical.send(tester, 'turn', steps: 1);
            final loading = fixture.secondPage = Completer<void>();
            try {
              await physical.send(tester, 'open');
              await _routeUntil(tester, () => fixture.offsets.length == 2);
              // A new offer can arrive while only the loading indicator exists.
              await physical.send(tester, 'turn', steps: 1);
              await physical.send(tester, 'open');
              expect(tester.takeException(), isNull);
              expect(fixture.offsets, [0, 20]);
            } finally {
              loading.complete();
            }
            await page(1, 'Previous playlists');
            await page(21, 'Crate 0');
            expect(fixture.offsets, [0, 20, 0, 20]);
          }
          await _routeUntil(
              tester, () => crate.hitTestable().evaluate().isNotEmpty);
          if (physical != null) {
            await physical.send(tester, 'turn', steps: 2);
            await physical.send(tester, 'loadB');
            expect(fixture.memberReads, isEmpty);
            await physical.send(tester, 'open');
          } else {
            await tester.tap(crate);
          }
          final rows = find.text('Exact Library rendition');
          await _routeUntil(
              tester, () => rows.hitTestable().evaluate().length == 2);
          expect(find.widgetWithText(TextButton, 'Renamed weekend'),
              findsOneWidget);
          if (physical != null) {
            await physical.send(tester, 'turn', steps: 1);
            await _routeUntil(
                tester,
                () =>
                    find.text('Unavailable in Library').evaluate().isNotEmpty);
            await physical.send(tester, 'loadA');
            await physical.send(tester, 'loadB');
            expect(wire.count('primaryStage'), 0);
            expect(
                fixture.exactRequests +
                    fixture.objectReads +
                    wire.count('deckBStage'),
                0);
            fixture.membershipUnavailable = false;
            // A turn clamped at the first row retries only its failed exact read.
            await physical.send(tester, 'turn', steps: -1);
            await _routeUntil(tester,
                () => _rk('queue_dj_library_load_b').evaluate().isNotEmpty);
            await physical.send(tester, 'turn', steps: -1);
            expect(fixture.memberReads, [27, 27]);
            await physical.send(tester, 'turn', steps: 1);
          } else {
            await tester.tap(rows.last);
          }
          await _routeUntil(
              tester,
              () => _rk('queue_dj_library_load_b')
                  .hitTestable()
                  .evaluate()
                  .isNotEmpty);
          expect(fixture.memberReads, [
            if (physical != null) ...[27, 27],
            27
          ]);
          expect(fixture.exactRequests + fixture.objectReads, 0);
        } else {
          await tester.tap(libraryTab);
          final first = find.text('Recent Library track');
          await _routeUntil(
              tester, () => first.hitTestable().evaluate().isNotEmpty);
          await tester.enterText(_rk('queue_dj_library_search'), 'rendition');
          final row = find.text('Exact Library rendition');
          if (paging) {
            await _routeUntil(
                tester,
                () => find
                    .text('Rendition 1')
                    .hitTestable()
                    .evaluate()
                    .isNotEmpty);
            expect(find.text('1–20 of 22'), findsOneWidget);
            await physical!.send(tester, 'turn', steps: 20);
            expect(find.text('Rendition 20').hitTestable(), findsOneWidget);
            final stale = tester
                .widget<TextButton>(_rk('queue_dj_library_load_b'))
                .onPressed!;
            await physical.send(tester, 'turn', steps: 1);
            expect(_rk('queue_dj_library_load_b'), findsNothing);
            expect(
                tester
                    .widget<IconButton>(_rk('queue_dj_library_next'))
                    .isSelected,
                isTrue);
            await _routeCapture(tester, 'library-page-next-1280');
            await physical.send(tester, 'loadB');
            await physical.send(tester, 'open');
            final priorPage = physical.lastDeliveredRevision!;
            await _routeUntil(
                tester, () => row.hitTestable().evaluate().isNotEmpty);
            expect(find.text('21–22 of 22'), findsOneWidget);
            expect(find.text('Rendition 20'), findsNothing);
            await physical.send(tester, 'turn', steps: 1, stale: priorPage);
            expect(_rk('queue_dj_library_load_a'), findsNothing);
            await physical.send(tester, 'turn', steps: 2);
            stale();
            await _routeFrames(tester);
            expect(fixture.libraryOffsets, [0, 0, 20]);
            expect(
                _rk('queue_dj_library_load_a').hitTestable(), findsOneWidget);
            await _routeCapture(tester, 'library-page-2-1280');
          } else {
            await _routeUntil(
                tester, () => row.hitTestable().evaluate().isNotEmpty);
            await tester.tap(row);
            await tester.pump();
          }
          expect(fixture.queries,
              ['', if (expires) '', 'rendition', if (paging) 'rendition']);
          expect(first, findsNothing);
          expect(fixture.exactRequests + fixture.objectReads, 0);
          expect(wire.count('deckBStage') + wire.count('deckBPlay'), 0);
        }
        final load = _rk('queue_dj_library_load_b').hitTestable();
        expect(load, findsOneWidget);

        final held = expires
            ? fixture.resolution
            : wire.hold('deckBObserve', status: 'cursor');
        final refused = find.text('Deck B load not confirmed');
        if (physical != null) {
          await physical.send(tester, 'loadB', stale: -1);
          expect(fixture.exactRequests, 0);
          await physical.send(tester, 'loadB');
        } else {
          await tester.runAsync(() => tester.tap(load));
        }
        await _routeUntil(tester,
            () => held.entered.isCompleted || refused.evaluate().isNotEmpty);
        expect(fixture.exactRequests, 1);
        expect(_rk('queue_dj_library_b_zero'), findsNothing);
        final playB = _rk('queue_dj_play_B');
        expect(tester.widget<IconButton>(playB).onPressed, isNull);
        if (fault == null) {
          expect(held.entered.isCompleted, isTrue,
              reason: 'exact Library Load B must reach the held boundary '
                  '(resolution=${fixture.exactSettled}, '
                  'object reads=${fixture.objectReads}, '
                  'Stage=${wire.count('deckBStage')})');
          expect(continueAction(), isNull);
        }

        if (expires) {
          expect(fixture.objectReads + wire.count('deckBStage'), 0);
          await tester.tap(queueTab);
          oldContinue(); // Held resolution entered; no new frame for this click.
          await _routeFrames(tester);
          expect(fixture.exactSettled, 0);
          expect(
              wire.count('primaryVacancy') +
                  wire.count('primaryContinueVacant') +
                  wire.count('primaryContinue') +
                  wire.count('park') +
                  wire.count('close'),
              0);
          held.release.complete();
          await _routeUntil(tester,
              () => fixture.exactSettled == 1 && continueAction() != null);
          oldContinue(); // Fresh Continue is enabled; old intent is not.
          await _routeFrames(tester);
          expect(
              fixture.objectReads +
                  wire.count('deckBStage') +
                  wire.count('deckBPlay'),
              0);
          expect(
              wire.count('primaryContinueVacant') +
                  wire.count('primaryContinue'),
              0);
        } else if (fault != null) {
          expect(refused, findsOneWidget);
          expect(fixture.exactSettled, 1);
          expect(
              fixture.objectReads,
              fault == _LibraryFault.objectHash ||
                      fault == _LibraryFault.objectLength
                  ? 1
                  : 0);
          expect(wire.count('deckBStage'), 0);
          expect(wire.count('deckBCommit'), 0);
          expect(wire.count('deckBPlay'), 0);
          expect((await tester.runAsync(() => f.store.getEntry(27)))!.localPath,
              pair.peerFile.path);
          await tester.tap(queueTab);
          await _routeFrames(tester);
          expect(continueAction(), isNotNull,
              reason: 'refused Library bytes leave vacant Queue Continue');
        } else {
          expect(fixture.exactSettled, 1);
          expect(fixture.objectReads, 1);
          expect(wire.count('deckBStage'), 1);
          expect(wire.count('deckBCommit'), 1);
          expect(wire.count('deckBPlay'), 0);
          expect(stage['token'], activation['token']);
          expect(stage['sourceId'], 27);
          expect(stage, isNot(contains('playedTicket')));
          expect(await tester.runAsync(() => File(exactPath!).readAsBytes()),
              fixture.bytes);
          expect((await tester.runAsync(() => f.store.getEntry(27)))!.localPath,
              pair.peerFile.path);
          expect(await tester.runAsync(pair.peerFile.readAsBytes),
              isNot(fixture.bytes));
          held.release.complete();
          await _routeUntil(tester,
              () => _rk('queue_dj_library_b_zero').evaluate().isNotEmpty);
          expect(find.byTooltip('Play Deck B'), findsOneWidget);
          expect(wire.count('deckBPlay'), 0);
          await _routeCapture(tester, 'library-b-paused');
          await tester.tap(queueTab);
          await _routeFrames(tester);
          expect(find.text('Exact Library rendition'), findsOneWidget);
          if (saved) {
            expect(find.text('Renamed weekend · Track 2'), findsOneWidget);
          }
          expect(_rk('queue_dj_library_b_zero'), findsOneWidget);
          expect(_unavailableLibraryWaveform(DesktopDjSlot.b), findsOneWidget);
          final readyCursor = wire._peerCursor!;
          final playing = wire.hold('deckBObserve', status: 'cursor');
          await _tapUntil(tester, playB, playing);
          expect(find.byTooltip('Play Deck B'), findsOneWidget);
          expect(play, {
            for (final key in ['sourceId', 'generation', 'token'])
              key: stage[key],
            'outputEpoch': readyCursor['outputEpoch'],
            'traversalRevision': readyCursor['traversalRevision'],
          });
          playing.release.complete();
          await _routeUntil(tester,
              () => find.byTooltip('Pause Deck B').evaluate().isNotEmpty);
          expect(find.byTooltip('Pause Deck A'), findsOneWidget);
          expect(_rk('queue_dj_library_b_zero'), findsNothing);
          expect(continueAction(), isNull,
              reason: 'Library has no canonical Queue handback target');
          oldContinue();
          await _routeFrames(tester);
          expect(
              wire.count('primaryContinueVacant') +
                  wire.count('primaryContinue'),
              0);
          expect(wire.count('activate'), 1);
          expect(
              wire.count('primaryPause') +
                  wire.count('primaryPlay') +
                  wire.count('close'),
              0);
          expect(wire.count('deckBPlay'), 1);
          await tester.runAsync(
              () => _captureManualPickBridge('b', f.old, stage, play: play));
          await _routeCapture(tester, 'library-b-playing');
        }
        expect(f.state.snapshot.currentCueId, before.currentCueId);
        expect(f.state.snapshot.cues.map((cue) => cue.queueItemId),
            before.cues.map((cue) => cue.queueItemId));
        expect(f.plays, [(source: f.old.uri, at: 0)]);

        await tester.runAsync(() => tester.tap(find.text('Leave DJ')));
        await _routeUntil(
            tester, () => find.text('Return paused').evaluate().isNotEmpty);
        final close = wire.hold('close');
        await _tapUntil(tester, find.text('Return paused'), close);
        if (exactPath != null) expect(File(exactPath!).existsSync(), isTrue);
        expect(f.plays, hasLength(1));
        close.release.complete();
        await _routeUntil(
            tester,
            () =>
                !f.state.signedQueueTransportInUse &&
                !f.state.isPlaying &&
                _rk('soundq_desktop_transport').evaluate().isNotEmpty);
        expect(f.state.isPlaying, false);
        expect(f.state.snapshot.currentCueId, before.currentCueId);
        expect(f.plays, hasLength(1));
        expect(wire.count('close'), 1);
        if (exactPath != null) expect(File(exactPath!).existsSync(), isFalse);
        expect(tester.takeException(), isNull);
      } finally {
        if (!fixture.resolution.release.isCompleted) {
          fixture.resolution.release.complete();
        }
        wire.releaseRouteHold();
        await _routeFrames(tester);
        if (f.state.signedQueueTransportInUse) {
          await tester.runAsync(() => f.state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 4)));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  for (final (retire, saved, hardware, paging) in [
    (false, false, false, false),
    (true, false, false, false),
    (false, true, false, false),
    (false, true, true, false),
    (false, false, false, true),
  ]) {
    testWidgets(
        'desktop /queue Library ${paging ? 'paged search ' : ''}${saved ? 'saved playlist duplicate ' : ''}${hardware ? 'FLX4 ' : ''}Load A ${retire ? 'retires held READY across tab ABA' : 'uses captured search rendition and keyed Play'}',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final (f, library) = (await tester.runAsync(() async {
        final bytes = _wave(144000, 24000, 1900, -2100, 19, 43,
            '9940079e95381dde88dac70f4259279d698103f028bb9cbdf4d7ab9c49853b28');
        bytes[44] ^= 1;
        final library = _ExactLibraryRoute(
            hold: false, fault: null, trackId: 19, audioBytes: bytes);
        await library.open();
        final f = await _Fixture.create(binding, downloader: library.download);
        await f.seedRecordedGeneration();
        return (f, library);
      }))!;
      library.mayRefuseIncumbent = hardware;
      if (paging) {
        await _primeDjArtwork();
        library.libraryPage = library.searchPage;
      }
      if (hardware) addTearDown(() => expect(library.exactRequests, 1));
      final physical = hardware ? _BrowseWire() : null;
      if (hardware) {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      final ready = f.wire.routeLoadAReady = _Hold('primaryObserve', 'ready');
      Map<String, dynamic>? stage, play;
      String? path;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
          (call) async {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        if (physical != null) {
          if (call.method == 'flx4Input') return physical.poll(args);
          if (call.method == 'flx4RouteAuthority') return null;
          if (call.method == 'activate') {
            return {...await f.wire.handle(call) as Map, ...physical.caps};
          }
        }
        if (call.method == 'primaryStage') {
          stage = Map.of(args);
          path = args['path'] as String;
          // Replay the real A replacement wire, rebasing only the file path.
          args['path'] = f.replacement.path;
          return f.wire.handle(MethodCall(call.method, args));
        }
        if (call.method == 'primaryPlay') play = args;
        return f.wire.handle(call);
      });
      final zero = _rk('queue_dj_library_a_zero');
      final load = _rk('queue_dj_library_load_a').hitTestable();
      final playA = _rk('queue_dj_play_A');
      final cont = _rk('queue_dj_continue');
      final row = find.text('Exact Library rendition').hitTestable();
      final queueTab = find.widgetWithText(TextButton, 'Queue').hitTestable();
      final libraryTab =
          find.widgetWithText(TextButton, 'Library').hitTestable();
      try {
        final router = await _mountQueue(tester, f.state,
            api: library.api,
            auth: _LibraryRouteAuth(),
            theme:
                paging ? SoundQDesktopTheme.apply(AppTheme.darkTheme) : null);
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        final before = f.state.snapshot;
        final oldPlay = tester.widget<IconButton>(playA).onPressed!;
        final oldContinue = tester.widget<FilledButton>(cont).onPressed!;
        final query = _rk('queue_dj_library_search');
        Future<void> selectRendition() async {
          await tester.enterText(query, 'rendition');
          if (paging) {
            await _routeUntil(
                tester, () => find.text('1–20 of 22').evaluate().isNotEmpty);
            await tester.tap(find.byTooltip('Next Library page'));
          }
          await _routeUntil(tester, () => row.evaluate().isNotEmpty);
          await tester.tap(row);
          await tester.pump();
        }

        final VoidCallback oldLoad;
        if (saved) {
          await tester.tap(find.widgetWithText(TextButton, 'Playlists'));
          await _routeUntil(tester,
              () => find.text('Weekend').hitTestable().evaluate().isNotEmpty);
          await tester.tap(find.text('Weekend'));
          await _routeUntil(tester, () => row.evaluate().length == 2);
          await tester.tap(row.first);
          await _routeUntil(tester, () => load.evaluate().isNotEmpty);
          oldLoad = tester.widget<TextButton>(load).onPressed!;
          if (physical != null) {
            physical.gate = Completer<bool>();
            physical.pending = {'action': 'loadA'};
            await _routeUntil(tester, () => physical.pending == null);
          }
          await tester.tap(row.last);
          await _routeUntil(
              tester,
              () =>
                  library.memberReads.length == 2 &&
                  load.evaluate().isNotEmpty);
          if (physical != null) {
            physical.gate!.complete(true);
            physical.gate = null;
            await _routeFrames(tester);
            expect(library.exactRequests, 0,
                reason:
                    'held physical press on the first duplicate cannot load the second');
          }
        } else {
          await tester.tap(libraryTab);
          await _routeUntil(tester, () => query.evaluate().isNotEmpty);
          if (paging) {
            await _routeUntil(tester,
                () => find.text('Recent Library track').evaluate().isNotEmpty);
            final held = Completer<Map<String, Object>>();
            library.libraryPage = (_, __) => held.future;
            await tester.tap(find.byTooltip('Next Library page'));
            await _routeUntil(tester, () => library.libraryOffsets.length == 2);
            library.libraryPage = library.searchPage;
            await tester.tap(queueTab);
            await tester.tap(libraryTab);
            await _routeUntil(tester, () => library.libraryOffsets.length == 3);
            held.complete(await library.searchPage('', 20));
            await _routeFrames(tester);
            expect(library.libraryOffsets, [0, 20, 0]);
            expect(find.text('Recent Library track'), findsOneWidget);
            expect(row, findsNothing);
          }
          await selectRendition();
          expect(load, findsOneWidget);
          oldLoad = tester.widget<TextButton>(load).onPressed!;
          await tester.enterText(query, 'different');
          await selectRendition();
          if (paging) {
            expect(library.libraryOffsets.skip(3), [0, 20, 0, 20]);
            await _routeFrames(tester);
            await _routeCapture(tester, 'library-page-2-1440');
          }
        }
        oldLoad();
        await _routeFrames(tester);
        expect(library.exactRequests, 0,
            reason: 'same query text and track ID do not revive an old pick');

        if (physical != null) {
          await physical.send(tester, 'loadA');
        } else {
          await tester.runAsync(() => tester.tap(load));
        }
        await _routeUntil(tester, () => ready.entered.isCompleted);
        expect(library.exactRequests, 1);
        expect(library.objectReads, 1);
        expect(stage!['sourceId'], 19);
        expect(stage!['generation'], isNot(stage!['incumbentGeneration']));
        expect(path, isNot(f.old.path));
        expect(await tester.runAsync(() => File(path!).readAsBytes()),
            library.bytes);
        expect((await tester.runAsync(() => f.store.getEntry(19)))!.localPath,
            f.old.path);
        expect(zero, findsNothing);
        expect(tester.widget<IconButton>(playA).onPressed, isNull);
        expect(tester.widget<FilledButton>(cont).onPressed, isNull);
        if (retire) {
          await tester.tap(queueTab);
          await tester.pump();
          await tester.tap(libraryTab);
          await _routeUntil(tester, () => query.evaluate().isNotEmpty);
          await selectRendition();
        }
        ready.release.complete();
        if (retire) {
          await _routeUntil(
              tester,
              () =>
                  find.text('Deck A load not confirmed').evaluate().isNotEmpty);
          expect(zero, findsNothing);
          expect(tester.widget<IconButton>(playA).onPressed, isNull);
        } else {
          await _routeUntil(tester, () => zero.evaluate().isNotEmpty);
          await tester.tap(queueTab);
          await _routeFrames(tester);
          expect(find.text('Exact Library rendition'), findsOneWidget);
          if (saved) {
            expect(find.text('Renamed weekend · Track 2'), findsOneWidget);
          }
          expect(zero, findsOneWidget);
          expect(_unavailableLibraryWaveform(DesktopDjSlot.a), findsOneWidget);
          expect(stage, isNot(contains('playedTicket')));
        }
        oldLoad();
        oldPlay();
        oldContinue();
        await _routeFrames(tester);
        expect(library.exactRequests, 1);
        expect(play, isNull);
        expect(tester.widget<FilledButton>(cont).onPressed, isNull);
        if (!retire) {
          await tester.runAsync(() => tester.tap(playA));
          await _routeUntil(tester,
              () => find.byTooltip('Pause Deck A').evaluate().isNotEmpty);
          expect(play, {
            for (final key in [
              'token',
              'outputEpoch',
              'generation',
              'sourceId'
            ])
              key: stage![key],
          });
          expect(zero, findsNothing);
        }
        expect(f.state.snapshot.currentCueId, before.currentCueId);
        expect(f.state.snapshot.cues.map((cue) => cue.queueItemId),
            before.cues.map((cue) => cue.queueItemId));
        expect(f.wire.calls.where((m) => m.startsWith('primaryContinue')),
            isEmpty);
        await tester.runAsync(() => tester.tap(find.text('Leave DJ')));
        await _routeUntil(
            tester, () => find.text('Return paused').evaluate().isNotEmpty);
        final close = f.wire.routeClose = _CloseHold();
        await tester.runAsync(() => tester.tap(find.text('Return paused')));
        await _routeUntil(tester, () => close.entered.isCompleted);
        try {
          expect(File(path!).existsSync(), isTrue);
        } finally {
          close.release.complete();
        }
        await _routeUntil(tester,
            () => _rk('soundq_desktop_transport').evaluate().isNotEmpty);
        expect(File(path!).existsSync(), isFalse);
        expect(f.state.isPlaying, isFalse);
        expect(f.state.snapshot.currentCueId, before.currentCueId);
        expect(f.plays, [(source: f.old.uri, at: 0)]);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        expect(tester.takeException(), isNull);
      } finally {
        final gate = physical?.gate;
        // Never dispatch the held Load during exceptional teardown.
        if (gate != null && !gate.isCompleted) gate.complete(false);
        if (!ready.release.isCompleted) ready.release.complete();
        await _routeFrames(tester);
        if (f.state.signedQueueTransportInUse) {
          await tester.runAsync(() => f.state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 4)));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}

// Walk the actual picker until it either refuses or exposes a Load. If it
// exposes one, press it: counters distinguish a bad grant from a UI-only bug.
void _malformedPickCases(TestWidgetsFlutterBinding binding) {
  for (final (name, endpoint, collection, field, value) in [
    ('playlist list ID', '/playlists', 'data', 'id', 9.75),
    ('playlist detail ID', '/playlists/9', null, 'id', 9.75),
    ('playlist member ID', '/playlists/9', 'tracks', 'id', 27.75),
    ('string member ID', '/playlists/9', 'tracks', 'id', '27'),
    ('Library row ID', '/library', 'tracks', 'id', 27.75),
    ('Library duration', '/library', 'tracks', 'duration_ms', 3000.75),
    ('Library byte count', '/library', 'tracks', 'file_size_bytes', .75),
    ('direct Library byte count', '/library', 'tracks', 'file_size_bytes', .75),
    ('absent total', '/library', null, 'total', null),
    ('fractional total', '/library', null, 'total', 1.75),
    ('double total', '/library', null, 'total', 1.0),
    ('string total', '/library', null, 'total', '1'),
  ]) {
    testWidgets('desktop /queue refuses malformed pick: $name', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final library = _ExactLibraryRoute(hold: false, fault: null);
      final direct = name == 'direct Library byte count';
      var changed = 0;
      library.editResponse = (uri, data) {
        if (!uri.path.endsWith(endpoint)) return;
        if (direct && uri.queryParameters['q'] != 'rendition') return;
        final row =
            collection == null ? data : (data[collection] as List).last as Map;
        if (value == null) {
          row.remove(field);
        } else {
          row[field] = field == 'file_size_bytes'
              ? library.librarySize + (value as double)
              : value;
        }
        changed++;
      };
      final pair = (await tester.runAsync(() async {
        await library.open();
        return _PairFixture.create(binding, 'stale',
            activate: false, downloader: library.download);
      }))!;
      final wire = pair.wire, state = pair.f.state;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (call) {
        if (call.method == 'deckBStage') {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          call = MethodCall(call.method, {...args, 'path': pair.peerFile.path});
        }
        return wire.handle(call);
      });
      final retry = find.text('Could not load Library · Retry');
      final unavailable = find.text('Unavailable in Library');
      final crate = find.text('Weekend').hitTestable();
      final rows = find.text('Exact Library rendition').hitTestable();
      final load = _rk('queue_dj_library_load_b').hitTestable();
      bool shown(Finder f) => f.evaluate().isNotEmpty;
      try {
        await _mountQueue(tester, state,
            api: library.api, auth: _LibraryRouteAuth());
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(tester, () => shown(_rk('queue_dj_dock')));
        if (direct) {
          await tester.tap(find.widgetWithText(TextButton, 'Library'));
          await _routeUntil(
              tester, () => shown(find.text('Recent Library track')));
          await tester.enterText(_rk('queue_dj_library_search'), 'rendition');
          await _routeUntil(tester, () => shown(rows));
          await tester.tap(rows);
          await tester.pump();
        } else {
          await tester.tap(find.widgetWithText(TextButton, 'Playlists'));
          await _routeUntil(tester, () => shown(crate) || shown(retry));
        }
        if (!direct && !shown(retry)) {
          await tester.tap(crate);
          await _routeUntil(tester, () => shown(rows) || shown(retry));
          if (!shown(retry)) {
            await tester.tap(rows.last);
            await _routeUntil(tester, () => shown(load) || shown(unavailable));
          }
        }
        expect(changed, 1);
        if (shown(load)) {
          await tester.runAsync(() => tester.tap(load));
          await _routeUntil(
              tester,
              () =>
                  shown(_rk('queue_dj_library_b_zero')) ||
                  shown(find.text('Deck B load not confirmed')));
        }
        expect([
          library.exactRequests,
          library.objectReads,
          wire.count('deckBStage'),
          wire.count('primaryStage')
        ], [
          0,
          0,
          0,
          0
        ]);
        if (!direct) {
          expect(endpoint == '/library' ? unavailable : retry, findsOneWidget);
        }
        expect(_rk('queue_dj_library_load_a'), findsNothing);
        expect(load, findsNothing);
      } finally {
        if (state.signedQueueTransportInUse) {
          await tester.runAsync(() => state.returnToLegacyQueueBackend());
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}

enum _FirstBDrain {
  joined,
  joinedContinue,
  bare,
  unexpectedAssignment,
  mismatchedSequence,
  lost,
  assignedJoined,
  assignedZero,
}

void _firstLibraryBRetirementCases(TestWidgetsFlutterBinding binding) {
  for (final result in _FirstBDrain.values) {
    testWidgets('desktop /queue Library first B retirement ${result.name}',
        (tester) async {
      final assigned = result == _FirstBDrain.assignedJoined ||
          result == _FirstBDrain.assignedZero;
      final handback = result == _FirstBDrain.joinedContinue;
      final joined = result == _FirstBDrain.joined ||
          result == _FirstBDrain.assignedJoined ||
          handback;
      final observes = joined ||
          result == _FirstBDrain.mismatchedSequence ||
          result == _FirstBDrain.lost;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final admission = _Hold(assigned ? 'deckBCommit' : 'deckBStage', null);
      final join = _Hold('deckBObserve', 'drained');
      final fixture = _ExactLibraryRoute(hold: false, fault: null);
      final stages = <Map<String, dynamic>>[], retirement = <String>[];
      final continueCalls = <String>[];
      Map<String, dynamic>? firstKey;
      var closing = false;
      final pair = (await tester.runAsync(() async {
        await fixture.open();
        return _PairFixture.create(binding, 'replace',
            activate: false,
            downloader: fixture.download, wrap: (wire, call) async {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          if (call.method == 'primaryVacancy' ||
              call.method == 'primaryContinueVacant') {
            continueCalls.add(call.method);
            expectSync(handback && join.release.isCompleted, isTrue);
            final a = (wire.rows['2']['reply'] as Map);
            final key = {
              for (final k in [
                'token',
                'sourceId',
                'generation',
                'outputEpoch'
              ])
                k: a[k]
            };
            // Unassigned Stage advances only the producer tombstone.
            const vacancy = {
              'vacancyAcceptedGeneration': 6,
              'vacancyCallbackGeneration': 0
            };
            if (call.method == 'primaryVacancy') {
              expectSync(args, key);
              return {
                ...key,
                ...vacancy,
                'status': 'vacant',
                'vacantContinue': true
              };
            }
            final traversal = a['traversalRevision'],
                frontier = a['structuralSequence'];
            expectSync(args, {
              ...key,
              ...vacancy,
              'primaryTraversal': traversal,
              'structuralSequence': frontier
            });
            return {
              'token': key['token'],
              'drained': true,
              'vacantTerminal': {
                ...vacancy,
                'schema': 1,
                'outputEpoch': key['outputEpoch'],
                'structuralSequence': frontier,
                'renderedFrames': 2500,
                'masterBlockFirstFrame': 2436,
                'masterBlockFrames': 64,
                'masterGain': 1.0,
                'slotA': {
                  'sourceId': key['sourceId'],
                  'generation': key['generation'],
                  'traversalRevision': traversal,
                  'sourceRateHz': a['sourceRateHz'],
                  'playing': true,
                  'sourceFrame': 2400.0,
                },
              },
            };
          }
          if (call.method == 'park' || call.method == 'close') {
            expectSync(closing, isTrue);
            final token = (wire.rows['1']['reply'] as Map)['token'];
            expectSync(args, {'token': token});
            return call.method == 'park'
                ? {'parked': true}
                : {'token': token, 'drained': true};
          }
          if (call.method == 'deckBDetach') {
            expectSync(args, firstKey);
            retirement.add('detach');
            if (result == _FirstBDrain.bare) {
              return {...args, 'status': 'drained'};
            }
            if (result == _FirstBDrain.assignedJoined) return wire.handle(call);
            return {
              ...args,
              'status': 'submitted',
              'sequence': result == _FirstBDrain.unexpectedAssignment ? 9 : 0,
            };
          }
          if (call.method == 'deckBObserve' &&
              args['generation'] == 6 &&
              retirement.isNotEmpty) {
            expectSync(args, firstKey);
            final unassign =
                assigned || result == _FirstBDrain.unexpectedAssignment ? 9 : 0;
            if (retirement.length == 1) {
              retirement.add('draining');
              return {...args, 'status': 'draining', 'sequence': unassign};
            }
            retirement.add('join');
            if (result == _FirstBDrain.unexpectedAssignment) {
              // Even a matching worker-joined reply cannot redeem the wrong
              // type of unassign for this never-committed candidate.
              return {...args, 'status': 'drained'};
            }
            join.entered.complete();
            await join.release.future;
            if (result == _FirstBDrain.lost) {
              throw PlatformException(code: 'lost_drain_reply');
            }
            return {
              ...args,
              'status': 'drained',
              if (result == _FirstBDrain.mismatchedSequence)
                'sequence': unassign + 1,
            };
          }
          if (call.method == 'deckBStage') {
            stages.add(args);
            firstKey ??= {
              for (final key in ['token', 'sourceId', 'generation'])
                key: args[key],
            };
            // The Runner recording uses the ordinary fixture filename.
            call = MethodCall(call.method, {...args, 'path': 'b.wav'});
          }
          final reply = await wire.handle(call);
          if (call.method == admission.method && args['generation'] == 6) {
            expectSync(
                (reply as Map)['status'], assigned ? 'submitted' : 'staged');
            admission.entered.complete();
            await admission.release.future;
          }
          return reply;
        });
      }))!;
      final f = pair.f, wire = pair.wire;
      final queueTab = find.widgetWithText(TextButton, 'Queue').hitTestable();
      final libraryTab =
          find.widgetWithText(TextButton, 'Library').hitTestable();
      final load = _rk('queue_dj_library_load_b').hitTestable();
      final cont = _rk('queue_dj_continue');
      final zero = _rk('queue_dj_library_b_zero');
      final refused = find.text('Deck B load not confirmed');
      VoidCallback? continueAction() =>
          tester.widget<FilledButton>(cont).onPressed;
      Future<void> pickLibraryRow() async {
        await tester.tap(libraryTab);
        final search = _rk('queue_dj_library_search').hitTestable();
        await _routeUntil(tester, () => search.evaluate().isNotEmpty);
        await tester.enterText(search, 'rendition');
        final row = find.text('Exact Library rendition').hitTestable();
        await _routeUntil(tester, () => row.evaluate().isNotEmpty);
        await tester.tap(row);
        await tester.pump();
      }

      try {
        await _mountQueue(tester, f.state,
            api: fixture.api, auth: _LibraryRouteAuth());
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        final oldContinue = continueAction()!;
        await pickLibraryRow();
        await _tapUntil(tester, load, admission);
        expect(stages, hasLength(1));
        expect(firstKey, containsPair('generation', 6));
        final staleFile = File(stages.single['path'] as String);
        expect(staleFile.path, isNot(pair.peerFile.path));
        expect(await tester.runAsync(staleFile.readAsBytes), fixture.bytes);

        await tester.tap(queueTab);
        await _routeFrames(tester);
        expect(_rk('queue_dj_search').hitTestable(), findsOneWidget);
        expect(load, findsNothing);
        expect(continueAction(), isNull);
        expect(retirement, isEmpty);
        admission.release.complete();
        bool settled() =>
            refused.evaluate().isNotEmpty || continueAction() != null;
        await _routeUntil(tester, () => join.entered.isCompleted || settled());
        expect(retirement, isNotEmpty,
            reason: 'a stale first B must detach its exact captured Stage');
        expect(join.entered.isCompleted, observes);
        if (observes) {
          expect(retirement, ['detach', 'draining', 'join']);
          expect(staleFile.existsSync(), isTrue);
          expect(continueAction(), isNull);
          expect(zero, findsNothing);
          join.release.complete();
          await _routeUntil(tester, settled);
        } else {
          expect(staleFile.existsSync(), isTrue,
              reason: 'an unproved retirement must not release the candidate');
          expect(retirement, ['detach']);
        }

        expect(staleFile.existsSync(), !joined);
        expect(zero, findsNothing);
        expect(wire.count('deckBCommit'), assigned ? 1 : 0);
        expect(wire.count('deckBPlay'), 0);
        expect(stages, hasLength(1));
        expect(find.byTooltip('Pause Deck A'), findsOneWidget);
        expect(fixture.objectReads, 1);
        if (joined) {
          expect(continueAction(), isNotNull,
              reason: 'only a proved join restores fresh vacant Continue');
          oldContinue();
          await _routeFrames(tester);
          expect(
              wire.count('primaryVacancy') +
                  wire.count('primaryContinueVacant'),
              0);
        } else {
          expect(refused, findsOneWidget);
          expect(continueAction(), isNull);
        }
        oldContinue();
        await _routeFrames(tester);
        expect(continueCalls, isEmpty);
        expect(f.plays, [(source: f.old.uri, at: 0)]);
        if (handback) {
          await tester.runAsync(() => tester.tap(cont));
          await _routeUntil(tester,
              () => !f.state.signedQueueTransportInUse && f.plays.length == 2);
          expect(continueCalls, ['primaryVacancy', 'primaryContinueVacant']);
          expect(f.plays.last, (source: f.old.uri, at: 50));
          expect(stages, hasLength(1));
          expect(tester.takeException(), isNull);
          return;
        }

        await pickLibraryRow();
        if (joined) {
          // The retired generation did not consume all its replay rows.
          for (final method in ['deckBObserve', 'deckBCommit']) {
            wire.indices[method]!.removeWhere((i) => i < 23);
          }
          await tester.runAsync(() => tester.tap(load));
          await _routeUntil(tester, () => zero.evaluate().isNotEmpty);
          expect(stages.map((stage) => stage['generation']), [6, 7]);
          expect(stages.last['path'], isNot(staleFile.path));
          expect(wire.count('deckBCommit'), assigned ? 2 : 1);
          expect(wire.count('deckBPlay'), 0);
          expect(fixture.objectReads, 2);
        } else {
          expect(_rk('queue_dj_library_load_b'), findsNothing);
          expect(fixture.exactRequests, 1);
          expect(staleFile.existsSync(), isTrue);
        }
        expect(f.plays, [(source: f.old.uri, at: 0)]);
        closing = true;
        await tester.runAsync(() => f.state.returnToLegacyQueueBackend());
        expect(f.state.signedQueueTransportInUse, isFalse);
        for (final stage in stages) {
          expect(File(stage['path'] as String).existsSync(), isFalse);
        }
        expect(tester.takeException(), isNull);
      } finally {
        if (!admission.release.isCompleted) admission.release.complete();
        if (!join.release.isCompleted) join.release.complete();
        await _routeFrames(tester);
        closing = true;
        if (f.state.signedQueueTransportInUse) {
          await tester.runAsync(() => f.state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 4)));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}

Finder _unavailableLibraryWaveform(DesktopDjSlot slot) =>
    find.byWidgetPredicate((widget) =>
        widget is DesktopDjSourcePlot &&
        widget.slot == slot &&
        widget.source == null);

// Optional handoff to the no-HAL dispatcher, before the source lease drains.
Future<void> _captureManualPickBridge(
    String slot, File incumbent, Map<String, dynamic> stage,
    {Map<String, dynamic>? play, File? peer}) async {
  const output = String.fromEnvironment('SOUNDQ_MANUAL_PICK_BRIDGE');
  if (output.isEmpty) return;
  final root = Directory(output);
  await incumbent.copy('${root.path}/$slot-incumbent.wav');
  await File(stage['path'] as String).copy('${root.path}/$slot-picked.wav');
  if (peer != null) await peer.copy('${root.path}/$slot-peer.wav');
  await File('${root.path}/$slot-wire.json').writeAsString(jsonEncode({
    'stage': stage,
    if (play != null) 'play': play,
  }));
}

void _libraryPagingCases() {
  testWidgets('desktop /queue Library pages reject stale searches and owners',
      (tester) async {
    final auth = _PagingAuth();
    addTearDown(auth.dispose);
    final fixture = _ExactLibraryRoute(hold: false, fault: null);
    await tester.runAsync(fixture.open);
    await _primeDjArtwork();
    final pending = <Completer<Map<String, Object>>>[];
    fixture.libraryPage = (_, __) {
      final next = Completer<Map<String, Object>>();
      pending.add(next);
      return next.future;
    };
    final picks = <(String, int)>[];
    final query = _rk('queue_dj_library_search');
    final next = find.byTooltip('Next Library page');
    final back = find.byTooltip('Previous Library page');
    final retry = find.text('Could not load Library · Retry');
    final load = _rk('queue_dj_library_load_a');
    Future<void> received(int count) =>
        _routeUntil(tester, () => pending.length == count);
    Future<void> show(int request, Map<String, Object> page) async {
      pending[request].complete(page);
      await _routeFrames(tester);
    }

    try {
      await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<ApiClient>.value(value: fixture.api),
          ChangeNotifierProvider<AuthState>.value(value: auth),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: DesktopQueueDjLibrary(
              active: () => true,
              loadA: (s) => picks.add(('a', s.trackId)),
              loadB: (s) => picks.add(('b', s.trackId)),
              replaceA: true,
              replaceB: false,
            ),
          ),
        ),
      ));
      await received(1);
      await show(0, await fixture.searchPage('', 0));
      await tester.tap(find.text('Recent Library track'));
      await tester.pump();
      final stale = tester.widget<TextButton>(load).onPressed!;
      expect(next.hitTestable(), findsOneWidget);
      await tester.tap(next);
      await received(2);
      expect(load, findsNothing);
      await tester.enterText(query, 're');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.enterText(query, 'rendition');
      await received(3);
      await tester.enterText(query, 'other');
      await tester.enterText(query, 'rendition');
      await received(4);
      await show(3, await fixture.searchPage('rendition', 0));
      await show(1, await fixture.searchPage('', 20));
      await show(2, {'offset': 0, 'total': 0, 'tracks': []});
      expect(find.text('1–20 of 22'), findsOneWidget);
      expect(fixture.queries, ['', '', 'rendition', 'rendition']);
      expect(fixture.libraryOffsets, [0, 20, 0, 0]);
      await tester.tap(next);
      await received(5);
      await show(4, await fixture.searchPage('rendition', 0));
      expect(retry, findsOneWidget);
      expect(load, findsNothing);
      await tester.tap(retry);
      await received(6);
      await show(5, await fixture.searchPage('rendition', 20));
      expect(find.text('21–22 of 22'), findsOneWidget);
      expect(tester.widget<IconButton>(_rk('queue_dj_library_next')).onPressed,
          isNull);
      await tester.tap(find.text('Exact Library rendition'));
      await tester.pump();
      stale();
      await tester.tap(load);
      expect(picks, [('a', 27)]);
      final oldPick = tester.widget<TextButton>(load).onPressed!;
      await tester.tap(back);
      await received(7);
      await show(6, await fixture.searchPage('rendition', 0));
      expect(find.text('Rendition 1').hitTestable(), findsOneWidget);
      expect(load, findsNothing);
      await tester.tap(next);
      await received(8);
      auth.replace();
      await received(9);
      await show(8, await fixture.searchPage('', 0));
      await show(7, await fixture.searchPage('rendition', 20));
      expect(find.text('Recent Library track'), findsOneWidget);
      expect(tester.widget<TextField>(query).controller!.text, isEmpty);
      oldPick();
      expect(load, findsNothing);
      expect(picks, [('a', 27)]);
      expect(fixture.queries.skip(4),
          ['rendition', 'rendition', 'rendition', 'rendition', '']);
      expect(fixture.libraryOffsets.skip(4), [20, 20, 0, 20, 0]);
      // Membership shrank after page one. The empty page must still offer Back.
      await tester.tap(next);
      await received(10);
      await show(9, {'offset': 20, 'total': 0, 'tracks': []});
      expect(find.text('No tracks on this page'), findsOneWidget);
      await tester.tap(back);
      await received(11);
      await show(10, await fixture.searchPage('', 0));
      expect(find.text('Recent Library track').hitTestable(), findsOneWidget);
      expect(fixture.libraryOffsets.skip(9), [20, 0]);

      // A truncated middle page must not shift the next offset or expose picks.
      await tester.tap(next);
      await received(12);
      await show(11, {
        'offset': 20,
        'limit': 20,
        'total': 60,
        'tracks': [
          {'id': 51, 'title': 'Truncated row'}
        ],
      });
      expect(retry, findsOneWidget);
      expect(find.text('Truncated row'), findsNothing);
      expect(load, findsNothing);
      await tester.tap(retry);
      await received(13);
      await show(12, await fixture.searchPage('', 20));
      expect(find.text('21–22 of 22'), findsOneWidget);
      await tester.tap(back);
      await received(14);
      await show(13, await fixture.searchPage('', 0));
      expect(fixture.libraryOffsets.skip(11), [20, 20, 0]);
      expect(find.text('1–20 of 22'), findsOneWidget);
    } finally {
      for (final request in pending) {
        if (!request.isCompleted) request.complete({});
      }
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

class _PagingAuth extends _LibraryRouteAuth {
  @override
  int sessionRevision = 0;
  void replace() {
    sessionRevision++;
    notifyListeners();
  }
}

class _LibraryRouteAuth extends _RouteAuth {
  @override
  bool get isLoading => false;
}

final class _ExactLibraryRoute {
  _ExactLibraryRoute(
      {required this.hold,
      required this.fault,
      this.trackId = 27,
      this.audioBytes});
  final bool hold;
  final _LibraryFault? fault;
  final int trackId;
  final List<int>? audioBytes;
  static const revision =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  late final bytes = audioBytes ??
      (_wave(96000, 48000, -7100, 7000, 101, 83,
          '42220ae3ad6a7f94358f3a27bd1ae4d9a0bed24d6ae37f14228b30f8e745a97f')
        ..[44] ^= 1);
  // For the object-length control, the authenticated digest still matches
  // the served, decodable WAV; only its advertised exact length is wrong.
  int get librarySize =>
      bytes.length + (fault == _LibraryFault.objectLength ? 1 : 0);

  bool mayRefuseIncumbent = false;
  bool paged = false, membershipUnavailable = false;
  String? legacyPage;
  Future<Map<String, Object>> Function()? analysis;
  void Function(Uri, Map<String, Object>)? editResponse;
  Completer<void>? secondPage;
  final offsets = <int>[];
  final libraryOffsets = <int>[];
  Future<Map<String, Object>> Function(String, int)? libraryPage;

  Future<Map<String, Object>> searchPage(String query, int offset) async => {
        'offset': offset,
        'limit': 20,
        'total': 22,
        'tracks': [
          for (var i = offset; i < offset + 20 && i < 22; i++)
            {
              'id': i == 21 ? trackId : 100 + i,
              'title': i == 21
                  ? 'Exact Library rendition'
                  : query.isEmpty && i == 0
                      ? 'Recent Library track'
                      : 'Rendition ${i + 1}',
              'artist': 'Fixture Artist',
              'duration_ms': 3000,
              'file_size_bytes': librarySize,
              'source_revision': revision,
              'artwork_kind': 'cover_art',
              'artwork_url': _artworkUrl(_artworkRows[i % 2].slug),
            }
        ]
      };
  final memberReads = <int>[];
  final queries = <String>[];
  int exactRequests = 0, exactSettled = 0, objectReads = 0;
  final resolution = _Hold('exact Library resolution', null);
  late ApiClient api;

  // Substitute only the object transfer. Keep the mounted route, authenticated
  // API parser, cache transaction, file decoding and digest checks real.
  final _objectOrigin = Uri.parse('https://audio.invalid');
  Future<void> download(String url, String path,
      {CancelToken? cancelToken, void Function(int, int)? onProgress}) async {
    ++objectReads;
    expectSync(
        Uri.parse(url), _objectOrigin.resolve('/exact-library-$trackId.wav'));
    final body =
        fault == _LibraryFault.objectHash ? (bytes.toList()..[44] ^= 1) : bytes;
    await File(path).writeAsBytes(body);
    onProgress?.call(body.length, body.length);
  }

  Future<void> open() async {
    final storage = SecureStorage(tokenStorage: MemoryTokens());
    await storage.saveTokens(
        accessToken: 'fixture-a', refreshToken: 'fixture-refresh');
    api = ApiClient(
        storage: storage,
        dio: mockQueueDio((request) async {
          expectSync(request.headers['authorization'], 'Bearer fixture-a');
          Map<String, Object> data;
          if (analysis != null &&
              request.url.path == '/api/v1/tracks/$trackId/analysis') {
            expectSync(request.method, 'GET');
            data = await analysis!();
          } else if (request.url.path.endsWith('/playlists')) {
            final offset =
                int.parse(request.url.queryParameters['offset'] ?? '0');
            offsets.add(offset);
            if (offset == 20) await secondPage?.future;
            data = {
              'total': paged ? 21 : 1,
              'offset': offset,
              'limit': 20,
              'data': [
                if (paged && offset == 0)
                  for (var i = 0; i < 20; i++)
                    {
                      'id': 100 + i,
                      'name': i == 18
                          ? 'Crate 18\nExtended\nprogramme\nnotes'
                          : 'Crate $i'
                    }
                else
                  {'id': 9, 'name': 'Weekend'}
              ]
            };
          } else if (request.url.path.endsWith('/playlists/9')) {
            data = {
              'id': 9,
              'name': 'Renamed weekend',
              'tracks': [
                for (var i = 0; i < 2; i++)
                  {'id': trackId, 'title': 'Exact Library rendition'}
              ]
            };
          } else if (request.url.path.endsWith('/library') &&
              request.url.queryParameters.containsKey('track_id')) {
            memberReads
                .add(int.parse(request.url.queryParameters['track_id']!));
            data = {
              // An older GET ignores track_id and pages ordinary membership.
              // Neither a singleton wrong ID nor a broad matching first row is
              // proof of a filtered result. A fresh exact read must recover.
              'total': membershipUnavailable
                  ? (legacyPage == null
                      ? 0
                      : legacyPage!.endsWith('first page')
                          ? 9
                          : 1)
                  : 1,
              'tracks': [
                if (!membershipUnavailable || legacyPage != null)
                  {
                    'id': membershipUnavailable &&
                            legacyPage!.endsWith('wrong ID')
                        ? trackId + 1
                        : trackId,
                    'title': 'Exact Library rendition',
                    'duration_ms': 3000,
                    'file_size_bytes': librarySize,
                    'source_revision': revision
                  }
              ]
            };
          } else if (request.url.path.endsWith('/library')) {
            expectSync(request.method, 'GET');
            final params = request.url.queryParameters;
            if (libraryPage == null) expectSync(params['offset'], '0');
            expectSync(params['limit'], '20');
            expectSync(
                params['fields']!.split(','), contains('source_revision'));
            final query = params['q'] ?? '';
            queries.add(query);
            final offset = int.parse(params['offset']!);
            libraryOffsets.add(offset);
            if (libraryPage != null) {
              return http.Response(
                  jsonEncode(await libraryPage!(query, offset)), 200);
            }
            data = {
              'total': 1,
              'tracks': [
                if (query == 'rendition')
                  {
                    'id': trackId,
                    'title': 'Exact Library rendition',
                    'artist': 'Fixture Artist',
                    // Catalog value bound by the Library revision, not the
                    // decoded extent of either slot's test WAV.
                    'duration_ms': 3000,
                    'file_size_bytes': librarySize,
                    'source_revision': revision,
                  }
                else
                  {
                    'id': 43,
                    'title': 'Recent Library track',
                    'duration_ms': 2000
                  },
              ]
            };
          } else {
            // A resumed Queue can discover its existing A before a picker read.
            // Only that one ordinary wire gets a no-URL reply. Count every
            // other attempt before parsing: even a malformed pick must show up.
            if (mayRefuseIncumbent &&
                memberReads.isEmpty &&
                exactRequests == 0 &&
                request.method == 'POST' &&
                request.url.path == '/api/v1/playback/urls' &&
                !request.url.hasQuery &&
                request.body ==
                    jsonEncode({
                      'trackIds': [19],
                      'ttlSeconds': defaultSignedAudioTtlSeconds,
                    })) {
              mayRefuseIncumbent = false;
              return http.Response('{}', 404);
            }
            ++exactRequests;
            expectSync(request.url.path, endsWith('/playback/urls'));
            expectSync(request.url.hasQuery, isFalse);
            expectSync(request.method, 'POST');
            expectSync(jsonDecode(request.body), {
              'trackIds': [trackId],
              'librarySourceRevision': revision,
            });
            if (hold) {
              resolution.entered.complete();
              await resolution.release.future;
            }
            ++exactSettled;
            data = {
              'urls': [
                {
                  'trackId': trackId,
                  'url': _objectOrigin
                      .resolve('/exact-library-$trackId.wav')
                      .toString(),
                  'expiresAt': DateTime.now()
                      .toUtc()
                      .add(const Duration(minutes: 3))
                      .toIso8601String(),
                  'contentType': 'audio/wav',
                  'sizeBytes': librarySize +
                      (fault == _LibraryFault.descriptorLength ? 1 : 0),
                  'sourceRevision':
                      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
                  'librarySourceRevision': fault == _LibraryFault.staleRevision
                      ? 'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc'
                      : revision,
                  // #610 omits sourceDurationMs without an explicit opt-in.
                  'sourceSha256': 'sha256:${sha256.convert(bytes)}',
                }
              ]
            };
          }
          editResponse?.call(request.url, data);
          return http.Response(jsonEncode(data), 200);
        }));
  }
}
