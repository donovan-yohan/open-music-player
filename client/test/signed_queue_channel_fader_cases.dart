part of 'signed_queue_core_test.dart';

// Measure mounted component builds and their actual non-boundary render
// leaves. Counting a repaint boundary from paintChild can count retained
// layer composition as a paint, or miss a standalone repaint of that layer.
class _ConsoleWork {
  _ConsoleWork(WidgetTester tester) {
    const probes = {
      'route': 'DesktopQueueDjView',
      'browser': '_QueuePanel',
      'tracks': 'ListView',
      'deck': '_DeckPanel',
      'wave': '_SourceLane',
      'mixer': '_Mixer',
      'pair': '_CrossfaderTrack',
      'bank': '_HotCueBank',
      'dial': '_ToneDial',
      'fader': '_ChannelFader',
    };
    for (final MapEntry(key: name, value: type) in probes.entries) {
      final finder = name == 'tracks'
          ? find.byKey(const PageStorageKey('queue_dj_tracks'))
          : find.byWidgetPredicate(
              (widget) => widget.runtimeType.toString() == type);
      final matches = finder.evaluate().toList();
      expect(
          matches,
          hasLength(const {
                'deck': 2,
                'wave': 2,
                'bank': 2,
                'dial': 10, // six EQ, two Gain, two Filter
                'fader': 2,
              }[name] ??
              1),
          reason: name);
      for (final (i, element) in matches.indexed) {
        final root = find.byElementPredicate((e) => identical(e, element));
        // Inserting a new strip row must not silently change the control
        // whose paint/build identity a regression is measuring.
        final id = name == 'dial'
            ? (tester
                    .widget<Semantics>(find.descendant(
                        of: root,
                        matching: find.byWidgetPredicate((w) =>
                            w is Semantics && w.key is ValueKey<String>)))
                    .key as ValueKey<String>)
                .value
            : '${name}_${i + 1}';
        final paint = switch (name) {
          'tracks' => find
              .descendant(of: root, matching: find.byType(SongListItem))
              .first,
          'dial' => find
              .descendant(
                  of: root,
                  matching: find.byWidgetPredicate(
                      (w) => w is CustomPaint && w.painter != null))
              .first,
          'fader' => find
              .descendant(
                  of: root,
                  matching: find
                      .byWidgetPredicate((w) => w is SizedBox && w.width == 4))
              .first,
          _ => root,
        };
        elements[element] = id;
        final render = tester.renderObject(paint);
        expect(render.isRepaintBoundary, false, reason: id);
        renders[render] = id;
        builds[id] = paints[id] = 0;
      }
    }
    debugOnRebuildDirtyWidget = (element, _) {
      if (elements[element] case final id?) builds[id] = builds[id]! + 1;
    };
    debugOnProfilePaint = (render) {
      if (renders[render] case final id?) paints[id] = paints[id]! + 1;
    };
  }

  void close() {
    debugOnRebuildDirtyWidget = _previousBuild;
    debugOnProfilePaint = _previousPaint;
  }

  final elements = <Element, String>{};
  final renders = <RenderObject, String>{};
  final _previousBuild = debugOnRebuildDirtyWidget;
  final _previousPaint = debugOnProfilePaint;
  final builds = <String, int>{};
  final paints = <String, int>{};

  void reset() {
    builds.updateAll((_, count) => 0);
    paints.updateAll((_, count) => 0);
  }

  void expectOnly(String phase, String changed, {String? layoutOwner}) =>
      expectRegions(
          phase, [changed], [changed, if (layoutOwner != null) layoutOwner]);

  void expectRegions(String phase, List<String> built, List<String> painted) {
    // Avoid mistaking a remounted/replaced probe for zero work.
    for (final MapEntry(key: element, value: id) in elements.entries) {
      expect(element.mounted, true, reason: '$phase replaced $id element');
    }
    for (final MapEntry(key: render, value: id) in renders.entries) {
      expect(render.attached, true, reason: '$phase replaced $id render node');
    }
    final nonzeroBuilds = Map.of(builds)..removeWhere((_, count) => count == 0);
    final nonzeroPaints = Map.of(paints)..removeWhere((_, count) => count == 0);
    print('$phase: builds=$nonzeroBuilds paints=$nonzeroPaints');
    expect(nonzeroBuilds.keys, unorderedEquals(built), reason: '$phase builds');
    expect(nonzeroPaints.keys, unorderedEquals(painted),
        reason: '$phase paints');
    reset();
  }
}

void _channelFaderCases(TestWidgetsFlutterBinding binding) {
  _crossfaderIsolationCase(binding);
  _crossfaderIsolationCase(binding, nativeWire: true);
  for (final size in const [Size(1280, 740), Size(1440, 900)]) {
    testWidgets('desktop /queue live channel volume at ${size.width.toInt()}',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      var occupied = false, sequence = 30, observed = 0;
      final withFLX4 = size.width == 1280;
      Map<String, Object>? physicalOffer;
      final writes = <(String, double)>[];
      final physicalWrites = <String>[];
      final first = _Hold('mixerObserve', 'applied');
      final confirmed = _Hold('mixerObserve', 'applied');
      final laterAcks = <_Hold>[];
      _Hold holdNextAck() {
        final hold = _Hold('mixerObserve', 'applied');
        laterAcks.add(hold);
        return hold;
      }

      final fixture = (await tester.runAsync(() =>
          _PairFixture.create(binding, 'b', activate: false,
              wrap: (wire, call) async {
            final state = wire.rows['23']['reply'] as Map;
            final token = state['token'];
            final epoch = state['outputEpoch'];
            final args = Map<String, Object?>.from(call.arguments as Map);
            switch (call.method) {
              case 'activate' when withFLX4:
                return {
                  ...(await wire.handle(call) as Map),
                  'flx4BasicInput': true
                };
              case 'flx4RouteAuthority' when withFLX4:
                return null;
              case 'flx4Input' when withFLX4:
                final offer = physicalOffer;
                physicalOffer = null;
                return {
                  'token': token,
                  'status': offer == null ? 'idle' : 'intent',
                  ...?offer
                };
              case 'mixerState':
                return {
                  ...state,
                  if (!occupied) 'slotB': {'sourceId': 0, 'generation': 0},
                };
              case 'mixerSubmit':
                final slot = args['slot'] as String?;
                final value = args['value'] as double;
                expectSync(args, {
                  'token': token,
                  'outputEpoch': epoch,
                  if (slot != null) ...{
                    'slot': slot,
                    'slot$slot': state['slot$slot'],
                    'operation': 'fader',
                  } else ...{
                    'slotA': state['slotA'],
                    'slotB': state['slotB'],
                    'operation': 'crossfader',
                  },
                  if (args.containsKey('flx4Intent')) 'flx4Intent': 'live-B',
                  'value': value,
                });
                if (args['flx4Intent'] case final String id) {
                  physicalWrites.add(id);
                }
                writes.add((slot ?? 'pair', value));
                return {
                  'token': token,
                  'status': 'submitted',
                  'outputEpoch': epoch,
                  'sequence': ++sequence
                };
              case 'mixerObserve':
                expectSync(args, {
                  'token': token,
                  'outputEpoch': epoch,
                  'sequence': sequence
                });
                final hold = switch (++observed) {
                  1 => first,
                  2 => confirmed,
                  _ => laterAcks
                      .where((hold) => !hold.entered.isCompleted)
                      .firstOrNull,
                };
                if (hold != null) {
                  hold.entered.complete();
                  await hold.release.future;
                }
                return {
                  'token': token,
                  'status': 'applied',
                  'outputEpoch': epoch,
                  'sequence': sequence,
                  'structuralSequence': sequence
                };
              case 'park':
                return {'token': token};
              case 'close':
                return {'token': token, 'drained': true};
              default:
                return wire.handle(call);
            }
          })))!;
      final semantics = tester.ensureSemantics();
      Finder fader(String slot) => _rk('queue_dj_strip_${slot}_fader');
      String value(String slot) => tester.getSemantics(fader(slot)).value;
      Offset at(String slot, double fraction) {
        final bounds = tester.getRect(fader(slot));
        if (fraction == 0) return bounds.bottomCenter - const Offset(0, 1);
        if (fraction == 1) return bounds.topCenter + const Offset(0, 1);
        return bounds.topCenter + Offset(0, bounds.height * (1 - fraction));
      }

      double thumbY(String slot) => tester
          .getCenter(find.descendant(
              of: fader(slot),
              matching: find.byWidgetPredicate(
                  (w) => w is SizedBox && w.width == 20 && w.height == 10)))
          .dy;
      List<Rect> geometry() =>
          ['A', 'B'].map((s) => tester.getRect(fader(s))).toList();
      if (withFLX4) {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      _ConsoleWork? work;
      try {
        await _mountQueue(tester, fixture.f.state);
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        expect(fader('A'), findsOneWidget);
        expect(fader('B'), findsOneWidget);
        expect(value('A'), 'Unavailable');
        expect(value('B'), 'Unavailable');
        final boxes = geometry();
        final cross = tester.getRect(_rk('queue_dj_mix_track'));
        expect(boxes.first.right, lessThan(boxes.last.left));
        for (final box in boxes) {
          expect(box.height, greaterThanOrEqualTo(48));
          expect(box.bottom, lessThan(cross.top));
        }
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(tester, () => value('A') == '100%');
        expect(value('B'), 'Unavailable');
        await tester.tapAt(at('B', 0));
        expect(writes, isEmpty);
        // Own the real B assignment before introducing synthetic mixer sequences.
        occupied = true;
        final target = fixture.f.state.snapshot.cues[1];
        final load = fixture.wire.hold('deckBObserve', status: 'cursor');
        await _tapUntil(
            tester, _rk('queue_dj_load_B_${target.queueItemId}'), load);
        load.release.complete();
        await _routeUntil(tester, () => value('B') == '100%');
        expect(geometry(), boxes);

        const mouse = ui.PointerDeviceKind.mouse;
        final inputA = find
            .descendant(of: fader('A'), matching: find.byType(Listener))
            .last;
        Focus.of(tester.element(inputA), createDependency: false)
            .requestFocus();
        await _routeFrames(tester);
        work = _ConsoleWork(tester);
        final drag = (await tester
            .runAsync(() => tester.startGesture(at('A', .5), kind: mouse)))!;
        await _routeUntil(tester, () => first.entered.isCompleted);
        expect(writes, [('A', .5)],
            reason: 'movement admitted before pointer up');
        expect(value('A'), '100%', reason: 'submission is not acknowledgement');
        expect(thumbY('A'), closeTo(at('A', .5).dy, .01));
        work.expectOnly('held A channel admission', 'fader_1');
        await tester.runAsync(() async {
          await drag.moveTo(at('A', 0));
          await drag.cancel();
        });
        first.release.complete();
        await _routeUntil(tester, () => value('A') == '50%');
        expect(value('B'), '100%');
        expect(writes, [('A', .5)],
            reason: 'cancel drops trailing movement, not its admitted ACK');
        work.expectOnly('A channel cancel and exact ACK', 'fader_1');

        final dragB = (await tester
            .runAsync(() => tester.startGesture(at('B', 0), kind: mouse)))!;
        await _routeUntil(tester, () => confirmed.entered.isCompleted);
        expect(writes.last, ('B', 0.0));
        await tester.runAsync(() async {
          await dragB.moveTo(at('B', 1));
          await dragB.moveTo(at('B', .5));
          await dragB.up();
        });
        expect(writes, [('A', .5), ('B', 0.0)]);
        await _routeFrames(tester);
        expect(thumbY('B'), closeTo(at('B', .5).dy, .01),
            reason:
                'released newer target stays visible through the older ACK');
        expect(value('B'), '100%');
        confirmed.release.complete();
        await _routeUntil(tester, () => observed == 3);
        await _routeUntil(tester, () => value('B') == '50%');
        expect(writes, [('A', .5), ('B', 0.0), ('B', .5)]);
        await tester
            .runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.end));
        await _routeUntil(tester, () => value('B') == '100%');
        expect(writes.last, ('B', 1.0));
        await tester
            .runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.arrowDown));
        await _routeUntil(tester, () => value('B') == '95%');
        expect(writes.last, ('B', .95));
        expect(value('A'), '50%');

        // Mounted crossfader uses the horizontal axis and exact software center.
        for (final (x, position, caption) in [
          (cross.left + 1, 0.0, '0% B applied'),
          (cross.center.dx, .5, 'Center applied'),
          (cross.right - 1, 1.0, '100% B applied'),
        ]) {
          await tester.runAsync(
              () => tester.tapAt(Offset(x, cross.center.dy), kind: mouse));
          await _routeUntil(tester,
              () => find.text('Crossfader • $caption').evaluate().isNotEmpty);
          expect(writes.last, ('pair', position));
          expect(value('A'), '50%');
          expect(value('B'), '95%');
          if (position == .5) {
            await _routeCapture(tester, 'channel-faders-${size.width.toInt()}');
          }
        }
        if (withFLX4) {
          final before = writes.length;
          Map<String, Object> offer(String id, int generation) => {
                'intent': id,
                'slot': 'B',
                'outputEpoch': 1,
                'operation': 'fader',
                'slotB': {'sourceId': 27, 'generation': generation},
                'value': .25,
              };
          physicalOffer = offer('wrong-B', 7);
          await _routeUntil(tester, () => physicalOffer == null);
          await _routeFrames(tester);
          expect(writes, hasLength(before));
          physicalOffer = offer('live-B', 6);
          await _routeUntil(tester, () => value('B') == '25%');
          expect(writes.skip(before), [('B', .25)]);
          expect(physicalWrites, ['live-B']);
          expect(value('A'), '50%');
        }

        final beforeTrailing = writes.length;
        if (withFLX4) {
          // Three independent relative events without a rebuild between the
          // last two must step from the newest live intent, not the last ACK.
          Focus.of(
                  tester.element(find
                      .descendant(
                          of: fader('B'), matching: find.byType(Listener))
                      .last),
                  createDependency: false)
              .requestFocus();
          await _routeFrames(tester);
          await tester
              .runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.end));
          await _routeUntil(tester, () => value('B') == '100%');
          final start = writes.length;
          final firstStep = holdNextAck(), trailingStep = holdNextAck();
          await tester.runAsync(
              () => tester.sendKeyEvent(LogicalKeyboardKey.arrowDown));
          await _routeUntil(tester, () => firstStep.entered.isCompleted);
          expect(writes.skip(start), [('B', .95)]);
          final node = tester.getSemantics(fader('B'));
          await tester.runAsync(() async {
            await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
            node.owner!.performAction(node.id, ui.SemanticsAction.decrease);
          });
          expect(writes.skip(start), [('B', .95)]);
          expect(value('B'), '100%');
          firstStep.release.complete();
          await _routeUntil(tester, () => trailingStep.entered.isCompleted);
          expect(writes.skip(start).map((write) => write.$1), ['B', 'B']);
          expect(writes.last.$2, closeTo(.85, 1e-9));
          expect(value('B'), '95%');
          trailingStep.release.complete();
          await _routeUntil(tester, () => value('B') == '85%');
          expect(value('A'), '50%');
        } else {
          // Keep both pointer contacts alive while A owes an ACK. B is
          // waiting first; a new sample from each control must not move B
          // behind A. Hold B's ACK as A continues to change.
          final aAck = holdNextAck(), bAck = holdNextAck();
          final a =
              (await tester.runAsync(() => tester.startGesture(at('A', 1))))!;
          await _routeUntil(tester, () => aAck.entered.isCompleted);
          final b =
              (await tester.runAsync(() => tester.startGesture(at('B', 0))))!;
          await tester.runAsync(() async {
            await a.moveTo(at('A', 0));
            await b.moveTo(at('B', .5));
          });
          expect(writes.skip(beforeTrailing), [('A', 1.0)]);
          expect(value('A'), '50%');
          expect(value('B'), '95%');
          aAck.release.complete();
          await _routeUntil(tester, () => bAck.entered.isCompleted);
          expect(writes.skip(beforeTrailing), [('A', 1.0), ('B', .5)]);
          expect(value('A'), '100%');
          expect(value('B'), '95%');
          await tester.runAsync(() async {
            await a.moveTo(at('A', .5));
            await a.up();
            await b.up();
          });
          bAck.release.complete();
          await _routeUntil(
              tester, () => value('A') == '50%' && value('B') == '50%');
          expect(
              writes.skip(beforeTrailing), [('A', 1.0), ('B', .5), ('A', .5)]);
        }
        expect(tester.takeException(), isNull);
      } finally {
        work?.close();
        for (final hold in [first, confirmed, ...laterAcks]) {
          if (!hold.release.isCompleted) hold.release.complete();
        }
        fixture.wire.releaseRouteHold();
        if (fixture.f.state.signedQueueTransportInUse) {
          await tester.runAsync(() => fixture.f.state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 4)));
        }
        semantics.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}

void _crossfaderIsolationCase(TestWidgetsFlutterBinding binding,
    {bool nativeWire = false}) {
  testWidgets(
      nativeWire
          ? 'desktop /queue completed physical crossfader receipt stays local and never submits'
          : 'desktop /queue crossfader isolates held hardware ACK and drafts',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 740);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final held = _Hold('mixerObserve', 'applied');
    final burst = _Hold('mixerObserve', 'applied');
    final trailing = _Hold('mixerObserve', 'applied');
    final discovery = _Hold('mixerState', 'ready');
    var occupied = false, holdDiscovery = false, observed = 0, polls = 0;
    Map<String, Object>? offer;
    Map<String, Object>? nativeReceipt;
    final writes = <(double, String?)>[];
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'b', activate: false,
            wrap: (wire, call) async {
          final state = wire.rows['23']['reply'] as Map;
          final token = state['token'], epoch = state['outputEpoch'];
          switch (call.method) {
            case 'activate':
              return {
                ...(await wire.handle(call) as Map),
                'flx4BasicInput': true,
                if (nativeWire) 'flx4NativeCrossfaderVersion': 1,
              };
            case 'flx4RouteAuthority':
              return null;
            case 'flx4Input':
              polls++;
              final args = call.arguments as Map;
              expectSync(args.containsKey('nativeCrossfader'), nativeWire);
              if (nativeWire) expectSync(args['nativeCrossfader'], true);
              final receipt = nativeReceipt;
              nativeReceipt = null;
              final current = offer;
              offer = null;
              return {
                'token': token,
                'status': current == null ? 'idle' : 'intent',
                if (receipt != null)
                  'crossfader': {
                    'visit': args['visit'],
                    'outputEpoch': epoch,
                    'slotA': state['slotA'],
                    'slotB': state['slotB'],
                    ...receipt,
                  },
                ...?current
              };
            case 'mixerState':
              if (holdDiscovery) {
                holdDiscovery = false;
                discovery.entered.complete();
                await discovery.release.future;
              }
              return {
                ...state,
                if (!occupied) 'slotB': {'sourceId': 0, 'generation': 0}
              };
            case 'mixerSubmit':
              final args = call.arguments as Map;
              final value = args['value'] as double,
                  id = args['flx4Intent'] as String?;
              expectSync(args, {
                'token': token,
                'outputEpoch': epoch,
                'slotA': state['slotA'],
                'slotB': state['slotB'],
                'operation': 'crossfader',
                'value': value,
                if (id != null) 'flx4Intent': id
              });
              writes.add((value, id));
              return {
                'token': token,
                'outputEpoch': epoch,
                'status': 'submitted',
                'sequence': 30 + writes.length
              };
            case 'mixerObserve':
              final sequence = 30 + ++observed;
              expectSync(call.arguments,
                  {'token': token, 'outputEpoch': epoch, 'sequence': sequence});
              final gate = switch (observed) {
                2 => held,
                4 => burst,
                5 => trailing,
                _ => null,
              };
              if (gate != null) {
                gate.entered.complete();
                await gate.release.future;
              }
              return {
                'token': token,
                'outputEpoch': epoch,
                'status': 'applied',
                'sequence': sequence,
                'structuralSequence': sequence
              };
            case 'park':
              return {'token': token};
            case 'close':
              return {'token': token, 'drained': true};
            default:
              return wire.handle(call);
          }
        })))!;
    final track = _rk('queue_dj_mix_track');
    final ack = _rk('queue_dj_mix_ack');
    String? label() => tester.widgetList<Text>(ack).singleOrNull?.data;
    final semantics = tester.ensureSemantics();
    final previousBuild = debugOnRebuildDirtyWidget;
    final previousPaint = debugOnProfilePaint;
    try {
      await _mountQueue(tester, fixture.f.state);
      await _routeFrames(tester);
      await tester.tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
      await _routeUntil(
          tester,
          () =>
              tester.widget<Listener>(track).onPointerDown != null &&
              _rk('queue_dj_continue').evaluate().isNotEmpty);
      occupied = true;
      final target = fixture.f.state.snapshot.cues[1];
      final load = fixture.wire.hold('deckBObserve', status: 'cursor');
      await _tapUntil(
          tester, _rk('queue_dj_load_B_${target.queueItemId}'), load);
      load.release.complete();
      await _routeUntil(
          tester,
          () =>
              tester.widget<IconButton>(_rk('queue_dj_mix_B')).onPressed !=
              null);
      final box = tester.getRect(track);
      final left = box.centerLeft + const Offset(5, 0);
      final right = box.centerRight - const Offset(5, 0);
      final thumb =
          find.descendant(of: track, matching: find.byType(Positioned));
      const mouse = ui.PointerDeviceKind.mouse;
      await tester.runAsync(() => tester.tapAt(box.center, kind: mouse));
      await _routeUntil(tester, () => label() == 'Crossfader • Center applied');
      await _routeFrames(tester);
      final thumbElement = tester.element(thumb);

      final browser = tester.element(find.text('Tracks'));
      final deck = tester.element(find.byTooltip('Play Deck B'));
      final browserPaint = browser.findRenderObject();
      final deckPaint = deck.findRenderObject();
      final waveA = tester.element(_rk('queue_dj_lane_A'));
      final waveB = tester.element(_rk('queue_dj_lane_B'));
      final wavePaintA = waveA.findRenderObject(),
          wavePaintB = waveB.findRenderObject();
      final builds = [0, 0, 0, 0, 0];
      final paints = [0, 0, 0, 0];
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.widget is DesktopQueueDjView) builds[0]++;
        if (element == browser) builds[1]++;
        if (element == deck) builds[2]++;
        if (element == waveA) builds[3]++;
        if (element == waveB) builds[4]++;
      };
      debugOnProfilePaint = (render) {
        if (render == browserPaint) paints[0]++;
        if (render == deckPaint) paints[1]++;
        if (render == wavePaintA) paints[2]++;
        if (render == wavePaintB) paints[3]++;
      };
      Map<String, Object> physical(String id, double value) => {
            'intent': id,
            'slot': 'pair',
            'outputEpoch': 1,
            'value': value,
            'slotA': {'sourceId': 19, 'generation': 5},
            'slotB': {'sourceId': 27, 'generation': 6},
          };
      if (nativeWire) {
        Map<String, Object> receipt(int sequence, double value,
                {int? frontier}) =>
            {
              'sequence': sequence,
              'structuralSequence': frontier ?? sequence,
              'value': value,
            };
        Future<void> deliver(Map<String, Object> reply) async {
          nativeReceipt = reply;
          await _routeUntil(tester, () => nativeReceipt == null);
          await _routeFrames(tester);
        }

        await deliver({
          ...receipt(32, .1),
          'slotB': {'sourceId': 27, 'generation': 7}
        });
        await deliver(receipt(32, .1, frontier: 31));
        expect(label(), 'Crossfader • Center applied');
        expect(tester.getCenter(thumb), box.center);
        await deliver(receipt(32, .8, frontier: 33));
        expect(label(), 'Crossfader • 80% B applied');
        expect(tester.element(thumb), same(thumbElement));
        expect(tester.getCenter(thumb).dx, greaterThan(box.center.dx));
        expect(writes, [(.5, null)],
            reason:
                'Completed physical receipt is readback, never a mixerSubmit');
        print(
            'physical receipt: unrelated builds=$builds paints=$paints submits=${writes.length - 1}');
        expect(builds, [0, 0, 0, 0, 0]);
        expect(paints, [0, 0, 0, 0]);
        await deliver(receipt(32, .2, frontier: 34));
        expect(label(), 'Crossfader • 80% B applied',
            reason: 'A new frontier does not make the old sequence current');
        final continueButton = _rk('queue_dj_continue');
        expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);
        await deliver(receipt(33, 0));
        expect(label(), 'Crossfader • 0% B applied');
        expect(tester.widget<FilledButton>(continueButton).onPressed, isNotNull,
            reason: 'The exact A endpoint renews Continue locally');
        await deliver(receipt(34, .5));
        expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);
        expect(writes, [(.5, null)]);
        return;
      }
      offer = physical('held-pair', .8);
      await _routeUntil(tester, () => held.entered.isCompleted);
      final blockedAtHeld =
          tester.widget<IconButton>(_rk('queue_dj_mix_B')).onPressed == null;
      expect(tester.element(thumb), same(thumbElement));
      expect(tester.getCenter(thumb), box.center);
      final firstBuilds = List<int>.of(builds),
          firstPaints = List<int>.of(paints);
      print(
          'held pair ACK: builds(route/browser/deck/waveA/waveB)=$firstBuilds '
          'paints(browser/deck/waveA/waveB)=$firstPaints faderEndpointDisabled=$blockedAtHeld');
      expect(label(), 'Crossfader • Center applied');
      expect(writes, [(.5, null), (.8, 'held-pair')]);
      final canceled = (await tester
          .runAsync(() => tester.startGesture(left, kind: mouse)))!;
      await tester.runAsync(() => canceled.moveTo(right));
      await tester.pump();
      final thumbDuringDraft = tester.getCenter(thumb);
      expect(label(), 'Crossfader • Center applied',
          reason: 'local preview is not readback');
      await tester.runAsync(canceled.cancel);
      held.release.complete();
      await _routeUntil(tester, () => label() == 'Crossfader • 80% B applied');
      expect(writes, [(.5, null), (.8, 'held-pair')],
          reason: 'cancel sends no trailing write');
      await tester.runAsync(() => tester.tapAt(left, kind: mouse));
      await _routeUntil(tester, () => label() == 'Crossfader • 0% B applied');
      expect(writes, [(.5, null), (.8, 'held-pair'), (0.0, null)]);
      print('all crossfader phases: builds=$builds paints=$paints');
      expect([
        firstBuilds,
        firstPaints,
        builds,
        paints,
        blockedAtHeld
      ], [
        [0, 0, 0, 0, 0],
        [0, 0, 0, 0],
        [0, 0, 0, 0, 0],
        [0, 0, 0, 0],
        false
      ]);
      expect(thumbDuringDraft, right);

      offer = physical('burst-entered', .25);
      await _routeUntil(tester, () => burst.entered.isCompleted);
      // These are two complete release-only edits while the native reply is
      // held; only the latter may become a trailing admission.
      final releaseOnly = (await tester
          .runAsync(() => tester.startGesture(box.center, kind: mouse)))!;
      await tester.runAsync(() => releaseOnly.moveTo(left));
      await tester.pump();
      expect(writes, hasLength(4));
      await tester.runAsync(releaseOnly.up);
      await tester.runAsync(() => tester.tapAt(right, kind: mouse));
      await tester.pump();
      expect(writes, hasLength(4));
      expect(tester.element(thumb), same(thumbElement));
      expect(tester.getCenter(thumb), right, reason: 'No snapback on release');
      expect(label(), 'Crossfader • 0% B applied');
      // Model the Runner's one still-undelivered physical sample. Flutter
      // must not poll and spend it while the exact older receipt is owed.
      offer = physical('physical-replaced', .1);
      await _routeFrames(tester);
      expect(offer?['intent'], 'physical-replaced');
      offer = physical('physical-latest', .6);
      await _routeFrames(tester);
      expect(offer?['intent'], 'physical-latest');
      burst.release.complete();
      await _routeUntil(tester, () => trailing.entered.isCompleted);
      expect(writes.skip(3), [(.25, 'burst-entered'), (1.0, null)]);
      expect(label(), 'Crossfader • 25% B applied');
      expect(tester.getCenter(thumb), right,
          reason:
              'Older hardware ACK cannot replace the newer released target');
      trailing.release.complete();
      await _routeUntil(tester, () => label() == 'Crossfader • 60% B applied');
      expect(writes.skip(3),
          [(.25, 'burst-entered'), (1.0, null), (.6, 'physical-latest')]);
      expect(builds, [0, 0, 0, 0, 0]);
      expect(paints, [0, 0, 0, 0]);

      // Retire and renew the mounted input owner after preflight began but
      // before mixerSubmit. A released pointer intent may not rebind.
      holdDiscovery = true;
      await tester.runAsync(() => tester.tapAt(left, kind: mouse));
      await _routeUntil(tester, () => discovery.entered.isCompleted);
      expect(writes, hasLength(6));
      expect(tester.getCenter(thumb), left);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(label(), 'Crossfader • 60% B applied');
      expect(tester.getCenter(thumb).dx, greaterThan(box.center.dx));
      final before = polls;
      discovery.release.complete();
      await _routeUntil(tester, () => polls > before);
      expect(writes, hasLength(6),
          reason: 'Retired preflight sends no mixerSubmit');
      await tester.runAsync(() => tester.tapAt(left, kind: mouse));
      await _routeUntil(tester, () => label() == 'Crossfader • 0% B applied');
      expect(writes.skip(6), [(0.0, null)]);
      expect(tester.takeException(), isNull);
    } finally {
      debugOnRebuildDirtyWidget = previousBuild;
      debugOnProfilePaint = previousPaint;
      for (final gate in [held, burst, trailing, discovery]) {
        if (!gate.release.isCompleted) gate.release.complete();
      }
      fixture.wire.releaseRouteHold();
      if (fixture.f.state.signedQueueTransportInUse) {
        await tester.runAsync(() => fixture.f.state
            .returnToLegacyQueueBackend()
            .timeout(const Duration(seconds: 4)));
      }
      semantics.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
