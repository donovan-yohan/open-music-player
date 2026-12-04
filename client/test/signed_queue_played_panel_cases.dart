part of 'signed_queue_core_test.dart';

void _playedPanelCases(TestWidgetsFlutterBinding binding) {
  for (final mode in [
    'queue replacement',
    'malformed refresh',
    'conflicting refresh',
    'same-intent commit',
    'route retirement',
    'tab survives console resize'
  ]) {
    testWidgets('desktop /queue Played: $mode', (tester) async {
      final compact = mode == 'conflicting refresh';
      final width = compact ? 1280 : 1440;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width.toDouble(), compact ? 740 : 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);

      final storage = SecureStorage(tokenStorage: MemoryTokens());
      await storage.saveTokens(
          accessToken: _panelToken('owner'), refreshToken: 'initial');
      final scope = storage.captureSession();
      var access = _panelToken('owner');
      final api = ApiClient(
          storage: storage,
          dio: mockQueueDio((request) async {
            if (request.url.path.endsWith('/auth/refresh')) {
              expect(request.method, 'POST');
              return http.Response(
                  jsonEncode(
                      {'accessToken': access, 'refreshToken': 'rotated'}),
                  200);
            }
            expect(request.url.path, endsWith('/played-panel-ordinary-probe'));
            expect(request.headers['authorization'], 'Bearer $access');
            return http.Response('{"accepted":true}', 200);
          }));
      final fixture = (await tester.runAsync(() => _PairFixture.create(
          binding, 'b',
          activate: false, playedAuth: storage)))!;
      final state = fixture.f.state;
      final wire = _PanelWire(fixture.wire);
      var activeWire = wire;
      binding.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, wire.handle);
      final router = await _mountQueue(tester, state, api: api);
      final panel = _rk('queue_dj_panel');
      Finder inside(String title) =>
          find.descendant(of: panel, matching: find.text(title));
      Finder tab(String title) => find.widgetWithText(TextButton, title);
      Future<void> select(String title) async {
        await tester.tap(tab(title));
        await _routeFrames(tester);
        expect(tester.getRect(panel).contains(tester.getCenter(tab(title))),
            isTrue);
      }

      try {
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        expect(router.routerDelegate.currentConfiguration.uri.path, '/queue');
        expect(_rk('soundq_desktop_transport'), findsOneWidget);
        expect(tester.getTopLeft(inside('Clicked')).dy,
            lessThan(tester.getTopLeft(inside('Sibling')).dy));
        await tester.enterText(_rk('queue_dj_search'), 'only in browser');
        await _routeFrames(tester);
        expect(find.text('No matching Queue tracks'), findsOneWidget);
        expect(inside('Clicked'), findsOneWidget);
        await tester.enterText(_rk('queue_dj_search'), '');
        FocusManager.instance.primaryFocus?.unfocus();
        await select('Played');
        expect(inside('No played tracks'), findsOneWidget);
        expect(fixture.wire.count('activate'), 0);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        if (compact) {
          await select('Upcoming');
          expect(find.text('Empty deck'), findsOneWidget);
          await _routeCapture(tester, 'upcoming-$width');
          await select('Played');
        }
        final a = state.snapshot.cues.first;
        final b = state.snapshot.cues[1];
        final sibling = state.snapshot.cues[2];
        expect(b.trackId, sibling.trackId);
        expect(b.queueItemId, isNot(sibling.queueItemId));
        await tester.runAsync(
            () => tester.tap(_rk('queue_dj_load_B_${b.queueItemId}')));
        await _routeUntil(
            tester,
            () => _rk('queue_dj_assignment_B_${b.queueItemId}')
                .evaluate()
                .isNotEmpty);
        final emptyRead = await wire.take(tester, 'playedRead');
        wire.page(emptyRead);
        expect(inside('No played tracks'), findsOneWidget);
        // This routed slice has no headphone/PFL ingress. Exercise the area
        // as unavailable; no command, even after an exact Deck B load.
        expect(_rk('queue_dj_headphone_B_unavailable'), findsOneWidget);
        final beforeHeadphones =
            fixture.wire.calls.where((m) => m != 'snapshot').toList();
        await tester.tap(find.text('Headphones'), warnIfMissed: false);
        await _routeFrames(tester);
        expect(
            fixture.wire.calls.where((m) => m != 'snapshot'), beforeHeadphones);
        expect(inside('No played tracks'), findsOneWidget);
        expect(wire.acks, 0);

        await tester.runAsync(() => tester.tap(_rk('queue_dj_play_B')));
        await _routeUntil(
            tester,
            () =>
                fixture.wire.count('deckBPlay') == 1 &&
                tester.widget<IconButton>(_rk('queue_dj_play_B')).onPressed !=
                    null);
        expect(inside('No played tracks'), findsOneWidget);
        final wrong = await wire.take(tester, 'playedRead');
        wire.page(wrong, receipt: {...wire.receipt('B', 1), 'generation': 7});
        final exact = await wire.take(tester, 'playedRead');
        expect(wire.acks, 0);
        expect(inside('No played tracks'), findsOneWidget);
        wire.page(exact, receipt: wire.receipt('B', 1));
        final bAck = await wire.take(tester, 'playedAck');
        wire.ack(bAck, through: 1);
        await _routeUntil(
            tester, () => inside('Clicked').evaluate().isNotEmpty);
        expect(inside('Mira Vale'), findsOneWidget);
        expect(inside('Sibling'), findsNothing);
        expect(inside('Old'), findsNothing);
        final credit = state.signedQueuePlayedOccurrences.single;
        expect(credit.queueItemId, b.queueItemId);
        final painted = find.byKey(
            ValueKey(('played', credit.queueIncarnation, b.queueItemId)));
        expect(painted, findsOneWidget);
        expect(
            tester.getRect(panel).contains(tester.getCenter(painted)), isTrue);
        expect(find.textContaining('On air'), findsNothing);
        final oldRead = await wire.take(tester, 'playedRead');
        if (compact) await _routeCapture(tester, 'played-$width');

        if (mode == 'tab survives console resize') {
          final visit = tester
              .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
              .visit;
          final inputEpoch = visit.inputEpoch;
          int scrollWrappers() => find
              .ancestor(of: panel, matching: find.byType(SingleChildScrollView))
              .evaluate()
              .length;
          expect(scrollWrappers(), 0);
          tester.view.physicalSize = const Size(1440, 620);
          await tester.pump();
          expect(scrollWrappers(), 2,
              reason: 'short viewport inserts the console scroll wrappers');
          final narrowStillPlayed = painted.evaluate().isNotEmpty;
          // Isolate the reverse-direction check even if the forward direction
          // fails on the predecessor.
          if (!narrowStillPlayed) await select('Played');
          tester.view.physicalSize = const Size(1440, 900);
          await tester.pump();
          expect(scrollWrappers(), 0);
          expect(
              tester
                  .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
                  .visit,
              same(visit));
          expect(visit.inputEpoch, inputEpoch);
          expect(
              [narrowStillPlayed, painted.evaluate().isNotEmpty], [true, true],
              reason:
                  'the same visit retains Played across both console remounts');
        } else if (mode == 'route retirement') {
          // Deliver a second exact credit later, in the reverse of physical
          // Queue order. Played never advertises receipt arrival chronology.
          wire.page(oldRead, receipt: wire.receipt('A', 2));
          wire.ack(await wire.take(tester, 'playedAck'), through: 2);
          await _routeUntil(tester, () => inside('Old').evaluate().isNotEmpty);
          expect(inside('Nacre'), findsOneWidget);
          expect(
              state.signedQueuePlayedOccurrences
                  .map((entry) => entry.queueItemId),
              unorderedEquals([a.queueItemId, b.queueItemId]));
          expect(inside('Sibling'), findsNothing);
          expect(tester.getTopLeft(inside('Old')).dy,
              lessThan(tester.getTopLeft(inside('Clicked')).dy));
          final awaitingClose = await wire.take(tester, 'playedRead');
          await _routeCapture(tester, 'played-$width');
          final closing = wire.closeHold = _Hold('close', null);
          final visit = tester
              .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
              .visit;
          final inputEpoch = visit.inputEpoch;
          var paintedFrames = 0;
          tester.binding.addPostFrameCallback((_) => paintedFrames++);
          await tester
              .runAsync(() async => router.go('/queue?visit=successor'));
          for (var attempt = 0;
              attempt < 20 && !closing.entered.isCompleted;
              attempt++) {
            await tester.idle();
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 5)));
          }
          expect(visit.inputEpoch, greaterThan(inputEpoch),
              reason: 'the actual visit retired before any paint');
          expect(visit.playedRows, isNull);
          expect(closing.entered.isCompleted, isTrue);
          expect(closing.release.isCompleted, isFalse);
          expect(paintedFrames, 0);
          expect(painted, findsOneWidget,
              reason: 'the old paint is still mounted');
          expect(
              router.routerDelegate.currentConfiguration.uri
                  .queryParameters['visit'],
              'successor');
          expect(state.signedQueueTransportInUse, isTrue);
          await tester.pump();
          expect(paintedFrames, 1);
          expect(closing.release.isCompleted, isFalse);
          expect(panel, findsOneWidget,
              reason: 'the held Close keeps the panel mounted');
          expect(painted, findsNothing,
              reason:
                  'the first retirement frame cannot paint credit while Close is held');
          expect(
              find.byKey(
                  ValueKey(('played', credit.queueIncarnation, a.queueItemId))),
              findsNothing);
          closing.release.complete();
          await _routeUntil(
              tester,
              () =>
                  wire.closed && !_rk('queue_dj_panel').evaluate().isNotEmpty);
          wire.page(awaitingClose, finished: true);
          wire.ack(await wire.take(tester, 'playedAck'),
              through: 2, finalAck: true);
          expect(painted, findsNothing);
          expect(_rk('soundq_desktop_transport'), findsOneWidget);
          await tester.tap(_rk('queue_dj_view_switch'));
          await _routeFrames(tester);
          expect(inside('Old'), findsNothing,
              reason: 'new visit starts in Upcoming');
          // Force a nonphysical shuffle order without relying on the RNG: an
          // already nonzero current index plus two unplayed occurrences puts
          // the current occurrence at the front of the shuffled play order.
          await tester.runAsync(() async {
            await state.playQueueItemByQueueItemId(b.queueItemId);
            await state.setShuffleEnabled(true);
          });
          await _routeFrames(tester);
          expect(state.snapshot.cues.first.queueItemId, b.queueItemId);
          final canonical = state.snapshot.cues
              .skip(1)
              .map((cue) => cue.mediaItem.title)
              .toList();
          expect(canonical, unorderedEquals(['Old', 'Sibling']));
          expect(tester.getTopLeft(inside(canonical[0])).dy,
              lessThan(tester.getTopLeft(inside(canonical[1])).dy));
          await select('Played');
          expect(inside('Old'), findsOneWidget);
          expect(inside('Clicked'), findsOneWidget);
          expect(inside('Sibling'), findsNothing);
          expect(tester.getTopLeft(inside('Old')).dy,
              lessThan(tester.getTopLeft(inside('Clicked')).dy));
        } else {
          // Freeze all signed output/clock observations without unmounting the
          // selected Played body. The next read was already entered above.
          await tester.runAsync(state.returnToLegacyQueueBackend);
          if (mode == 'queue replacement') {
            // Reopen the legacy pool, then keep the real clock paused so no
            // in-flight transport tick pre-dirties an ancestor of Played.
            await tester.runAsync(() async {
              await state.play();
              await state.pause();
            });
          }
          await _routeFrames(tester);
          expect(wire.closed, isTrue);
          expect(painted, findsOneWidget);
          final immutableBefore = state.signedQueuePlayedOccurrences;
          if (mode == 'queue replacement') {
            final priorSessionId = state.snapshot.sessionId;
            final metadataGeneration = state.sessionGeneration;
            var playedNotifications = 0;
            void countPlayedChange() => playedNotifications++;
            state.signedQueuePlayedChanges.addListener(countPlayedChange);
            try {
              await tester.runAsync(() => state.refreshTrackAnalysis(b.trackId,
                  const TrackAnalysis(status: TrackAnalysisStatus.analyzed)));
              await _routeFrames(tester);
              expect(state.sessionGeneration, greaterThan(metadataGeneration));
              expect(state.signedQueuePlayedRows?.incarnation,
                  credit.queueIncarnation);
              expect(state.signedQueuePlayedOccurrences, immutableBefore);
              expect(painted, findsOneWidget);
              expect(playedNotifications, 0,
                  reason:
                      'same-incarnation metadata refresh keeps valid credit');
            } finally {
              state.signedQueuePlayedChanges.removeListener(countPlayedChange);
            }
            await tester.pumpAndSettle();
            expect(tester.binding.hasScheduledFrame, isFalse);
            var retirementPaints = 0;
            tester.binding.addPostFrameCallback((_) => retirementPaints++);
            final hold =
                fixture.f.pool.loadAck = _Hold('legacy load ACK', null);
            final priorGeneration = state.sessionGeneration;
            final successorItems = [
              (a.queueItemId, 'New A'),
              (b.queueItemId, 'New B')
            ];
            List<(String, String)> items() => state.snapshot.cues
                .map((cue) => (cue.queueItemId, cue.mediaItem.title))
                .toList();
            var seenStatus = false;
            final incumbentTitle = state.currentItem!.title;
            final ordinaryTitles = <String?>[];
            StreamSubscription<Object?>? status, ordinary;
            Future<bool>? replacing;
            bool? replacementResult;
            var replacementFinished = false;
            try {
              await tester.runAsync(() async {
                status = state.snapshotStream.listen((snapshot) {
                  final first = snapshot.cues.firstOrNull;
                  if (!seenStatus &&
                      first != null &&
                      (first.queueItemId, first.mediaItem.title) ==
                          successorItems.first) {
                    seenStatus = true;
                  }
                });
                ordinary = state.currentMediaItemStream
                    .listen((item) => ordinaryTitles.add(item?.title));
                // Enter the real setQueue install with resolved local sources,
                // without clearing the incumbent or invoking startup restore.
                final successorFile = await fixture.f.old
                    .copy('${fixture.f.old.parent.path}/successor.wav');
                await fixture.f.store
                    .upsertEntry(fixture.f.entry(successorFile));
                final items = [
                  a.mediaItem.copyWith(title: 'New A', extras: {
                    ...?a.mediaItem.extras,
                    'localPath': successorFile.path,
                  }),
                  b.mediaItem.copyWith(title: 'New B'),
                ];
                replacing = state
                    .installResolvedQueueForTesting(
                        items,
                        MixSession.fromQueue(
                            sessionId: priorSessionId, queue: items))
                    .whenComplete(() => replacementFinished = true);
              });
              for (var attempt = 0;
                  attempt < 40 && (!hold.entered.isCompleted || !seenStatus);
                  attempt++) {
                await tester.idle();
                await tester.runAsync(() =>
                    Future<void>.delayed(const Duration(milliseconds: 5)));
              }
              expect(hold.entered.isCompleted, isTrue);
              expect(seenStatus, isTrue,
                  reason:
                      'expected $successorItems on the held renderer status edge; saw ${items()}');
              expect(state.sessionGeneration, greaterThan(priorGeneration));
              expect(state.snapshot.sessionId, priorSessionId);
              expect(items(), successorItems,
                  reason:
                      'published renderer snapshot reuses both exact occurrence IDs');
              expect(ordinaryTitles, contains(incumbentTitle));
              expect(ordinaryTitles, isNot(contains(null)),
                  reason: 'replacement must not publish an empty Queue first');
              expect(ordinaryTitles, isNot(contains('New A')),
                  reason:
                      'ordinary current-item publication follows queueStream in the same call');
              expect(replacementFinished, isFalse);
              expect(state.signedQueuePlayedOccurrences, immutableBefore);
              final installed = state.signedQueuePlayedRows!;
              expect(
                  installed.incarnation, greaterThan(credit.queueIncarnation));
              expect(installed.cues, isEmpty);
              expect(painted, findsOneWidget,
                  reason: 'the old paint is still mounted');
              expect(retirementPaints, 0);
              tester.binding.scheduleFrame();
              await tester.pump();
              expect(retirementPaints, 1);
              expect(hold.release.isCompleted, isFalse);
              expect(replacementFinished, isFalse);
              expect(ordinaryTitles, isNot(contains('New A')));
              expect(painted, findsNothing,
                  reason:
                      'the first successor frame cannot paint old credit before Queue publication');
              expect(inside('No played tracks'), findsOneWidget);
              await _routeCapture(
                  tester, 'played-first-successor-frame-$width');
            } finally {
              fixture.f.pool.loadAck = null;
              hold.release.complete();
              // Re-awaiting the real-zone Future outside runAsync can strand
              // the next guarded widget pump after the bridge has closed.
              replacementResult = await tester.runAsync<bool?>(
                  () async => replacing?.timeout(const Duration(seconds: 4)));
              unawaited(status?.cancel());
              unawaited(ordinary?.cancel());
            }
            expect(replacementResult, isTrue);
            expect(ordinaryTitles, contains('New A'));
          } else {
            var ordinarySessionNotifications = 0;
            var playbackNotifications = 0;
            void sessionChanged() => ordinarySessionNotifications++;
            void playbackChanged() => playbackNotifications++;
            storage.sessionChanges.addListener(sessionChanged);
            state.addListener(playbackChanged);
            try {
              // First, agreeing rotation preserves the exact mounted credit.
              expect(
                  await tester.runAsync(() =>
                      api.refreshSession().timeout(const Duration(seconds: 4))),
                  isTrue);
              await tester.pump();
              expect(painted, findsOneWidget);
              access = mode == 'malformed refresh'
                  ? 'not-a-jwt'
                  : _panelToken('foreign');
              final opensSession = mode == 'same-intent commit';
              expect(
                  await tester.runAsync(() => (opensSession
                          ? storage.saveTokensForIntent(scope,
                              accessToken: access, refreshToken: 'recommitted')
                          : api.refreshSession())
                      .timeout(const Duration(seconds: 4))),
                  isTrue);
              expect(scope.isCurrent, isTrue);
              expect(storage.acceptedPlayedAccountIdFor(scope), isNull);
              expect(state.signedQueuePlayedOccurrences, isEmpty);
              expect(immutableBefore, contains(credit),
                  reason: 'old immutable snapshots are not revocable');
              await tester
                  .pump(); // First frame, without receipt, route or ordinary playback events.
              expect(ordinarySessionNotifications, opensSession ? 1 : 0);
              expect(playbackNotifications, 0);
              expect(painted, findsNothing);
              expect(inside('No played tracks'), findsOneWidget);
              final result = await tester.runAsync(() => api
                  .get<Map<String, dynamic>>('/played-panel-ordinary-probe')
                  .timeout(const Duration(seconds: 4)));
              expect(result?.data, {'accepted': true});
            } finally {
              state.removeListener(playbackChanged);
              storage.sessionChanges.removeListener(sessionChanged);
            }
            await tester.runAsync(() async {
              final retiring = state.retireAccount();
              access = _panelToken('successor');
              await storage.saveTokens(
                  accessToken: access, refreshToken: 'replacement');
              await retiring;
            });
            await _routeFrames(tester);
            expect(scope.isCurrent, isFalse);
            expect(inside('No played tracks'), findsOneWidget);
            await select('Upcoming');
            expect(inside('Upcoming unavailable'), findsOneWidget);
            await tester.runAsync(() => state.playQueue([_Fixture.oldTrack]));
            await _routeFrames(tester);
            expect(inside('No upcoming tracks'), findsOneWidget);
            await select('Played');
            expect(inside('No played tracks'), findsOneWidget);
          }
          // Old exact receipt is still owed after a verified drain. It must be
          // ACKed with no returned-master rows in the replacement presentation.
          wire.page(oldRead, receipt: wire.receipt('A', 2), finished: true);
          wire.ack(await wire.take(tester, 'playedAck'),
              through: 2, finalAck: true);
          await _routeFrames(tester);
          expect(inside('No played tracks'), findsOneWidget);
          expect(inside('Old'), findsNothing);
          expect(painted, findsNothing);
          if (mode == 'queue replacement') {
            // A new signed lease must mint an exact new ticket. No telemetry,
            // held predecessor receipt, or mere activation may credit it.
            final nextWire =
                activeWire = _PanelWire(fixture.wire, successor: true);
            binding.defaultBinaryMessenger
                .setMockMethodCallHandler(_channel, nextWire.handle);
            await tester.runAsync(state.play);
            await _routeUntil(
                tester, () => _rk('queue_dj_activate').evaluate().isNotEmpty);
            await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
            await _routeUntil(
                tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
            expect(nextWire.token, isNot(wire.token));
            expect(nextWire.tickets['A'], isNot(wire.tickets['A']));
            expect(inside('No played tracks'), findsOneWidget);
            final nextRead = await nextWire.take(tester, 'playedRead');
            nextWire.page(nextRead, receipt: nextWire.receipt('A', 1));
            nextWire.ack(await nextWire.take(tester, 'playedAck'), through: 1);
            await _routeUntil(
                tester, () => inside('New A').evaluate().isNotEmpty);
            final fresh = state.signedQueuePlayedRows!;
            expect(fresh.incarnation, greaterThan(credit.queueIncarnation));
            expect(fresh.cues.single.queueItemId, a.queueItemId);
            expect(
                find.byKey(
                    ValueKey(('played', fresh.incarnation, a.queueItemId))),
                findsOneWidget);
            expect(inside('New B'), findsNothing);
            expect(painted, findsNothing);
          }
          if (mode == 'malformed refresh') {
            await _routeCapture(tester, 'played-empty-$width');
          }
        }
        expect(tester.takeException(), isNull);
      } finally {
        activeWire.automaticFinish = true;
        await tester.runAsync(() async {
          activeWire.releaseHeld();
          await state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 4));
        });
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
      expect(panel, findsNothing);
    });
  }
}

String _panelToken(String account) =>
    'fixture.${base64Url.encode(utf8.encode(jsonEncode({
          'user_id': account
        })))}.fixture';

// The existing captured native transport replies stay strict. Overlay only
// fixture-generated mailbox pages, using the real minted tickets and native
// lease/assignment keys. Real Dart Read validation and ACKs are not mocked.
class _PanelWire {
  _PanelWire(this.transport, {this.successor = false});
  final _PairWire transport;
  final bool successor;
  static const _successorToken = '63A34C2C-8648-44FF-8F80-160076612B8C';
  static const _successorGeneration = 7;
  int _successorState = 1;
  final tickets = <String, String>{};
  final requests = <_PanelRequest>[];
  final _pending = <_PanelRequest>{};
  late final String token;
  bool closed = false, automaticFinish = false;
  _Hold? closeHold;
  int through = 0, acks = 0;

  Future<Object?> handle(MethodCall call) async {
    final args = Map<String, Object?>.from(call.arguments as Map);
    if (call.method.startsWith('played')) {
      final request = _PanelRequest(call.method, args);
      if (call.method == 'playedAck') acks++;
      if (automaticFinish) return _finish(request);
      requests.add(request);
      _pending.add(request);
      try {
        return await request.reply.future;
      } finally {
        _pending.remove(request);
      }
    }
    if (call.method == 'park' || call.method == 'close') {
      expectSync(args, {'token': token});
      if (call.method == 'close') {
        final hold = closeHold;
        hold?.entered.complete();
        await hold?.release.future;
        closed = true;
      }
      return {'token': token, if (closed) 'drained': true};
    }
    final ticket = args.remove('playedTicket');
    if (call.method == 'prepare' || call.method == 'deckBStage') {
      expectSync(ticket, isA<String>());
      tickets[call.method == 'prepare' ? 'A' : 'B'] = ticket as String;
    } else {
      expectSync(ticket, isNull);
    }
    final result = successor
        ? _successorTransport(call.method, args)
        : await transport.handle(MethodCall(call.method, args));
    if (call.method == 'prepare') token = (result as Map)['token'] as String;
    return result;
  }

  // Replay the captured primary-only handshake with the successor lease's
  // distinct token/generation and the byte-identical new local file. Do not
  // relax the predecessor transport fixture or reuse its mailbox/ticket.
  Object? _successorTransport(String method, Map<String, Object?> args) {
    final index = switch (method) {
      'prepare' => 0,
      'activate' => 1,
      'play' => 2,
      'snapshot' => _successorState,
      _ => throw StateError('Unexpected successor method: $method'),
    };
    final row = transport.rows['$index'] as Map;
    final request = Map<String, Object?>.from(row['request'] as Map);
    if (method == 'prepare') {
      request['generation'] = _successorGeneration;
      request['path'] = 'successor.wav';
      args['path'] = (args['path'] as String).split('/').last;
    } else {
      request['token'] = _successorToken;
      if (method == 'snapshot') request.remove('sourceFrame');
    }
    expectCapturedPrepareKey(method, args);
    expectSync(args, request, reason: 'successor $method');
    if (method == 'play') _successorState = 2;
    return transport._reply(row)
      ..['token'] = _successorToken
      ..['generation'] = _successorGeneration;
  }

  Future<_PanelRequest> take(WidgetTester tester, String method) async {
    await _routeUntil(tester, () => requests.isNotEmpty);
    final request = requests.removeAt(0);
    expect(request.method, method);
    expect(request.args['token'], token);
    return request;
  }

  Map<String, Object?> receipt(String slot, int id) => {
        'receiptId': id,
        'slot': slot,
        'outputEpoch': 1,
        'sourceId': slot == 'A' ? 19 : 27,
        'generation': successor ? _successorGeneration : (slot == 'A' ? 5 : 6),
        'assignmentSequence': slot == 'A' ? 1 : 4,
        'traversalRevision': slot == 'A' ? 2 : 4,
        'structuralSequence': successor ? 3 : 5,
        'outputFrame': id * 384,
        'binding': 'bound',
        'playedTicket': tickets[slot]!,
      };

  Map<String, Object?> _page(
          {Map<String, Object?>? receipt, required bool finished}) =>
      {
        'schema': 1,
        'token': token,
        'outputEpoch': 1,
        'status': 'available',
        'finished': finished,
        'hasMore': false,
        'acknowledgedThrough': through,
        'deliveredThrough': receipt?['receiptId'] ?? through,
        'receipts': [if (receipt != null) receipt],
      };

  void page(_PanelRequest request,
      {Map<String, Object?>? receipt, bool finished = false}) {
    expect(request.args, {
      'token': token,
      if (request.args.containsKey('outputEpoch')) 'outputEpoch': 1
    });
    request.reply.complete(_page(receipt: receipt, finished: finished));
  }

  Map<String, Object?> _ack(_PanelRequest request) => {
        'schema': 1,
        'token': token,
        'outputEpoch': 1,
        'acknowledgedThrough': through = request.args['through'] as int,
        'finalAcknowledged': request.args['final'],
      };

  void ack(_PanelRequest request,
      {required int through, bool finalAck = false}) {
    expect(request.args, {
      'token': token,
      'outputEpoch': 1,
      'through': through,
      'final': finalAck
    });
    request.reply.complete(_ack(request));
  }

  Map<String, Object?> _finish(_PanelRequest request) =>
      request.method == 'playedAck' ? _ack(request) : _page(finished: closed);

  void releaseHeld() {
    final hold = closeHold;
    if (hold != null && !hold.release.isCompleted) hold.release.complete();
    for (final request in _pending) {
      if (!request.reply.isCompleted) request.reply.complete(_finish(request));
    }
  }
}

class _PanelRequest {
  _PanelRequest(this.method, this.args);
  final String method;
  final Map<String, Object?> args;
  final reply = Completer<Map<String, Object?>>();
}
