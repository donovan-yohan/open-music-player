part of 'signed_queue_core_test.dart';

Finder _loopPlot(String side, {bool overview = false}) =>
    _rk('queue_dj_loop_${overview ? 'overview' : 'detail'}_$side');

void _expectLoopPlots(String side, bool present) {
  for (final overview in [false, true]) {
    expect(_loopPlot(side, overview: overview),
        present ? findsOneWidget : findsNothing);
  }
}

// Read the retained overlay independently of the opaque PCM and needle.
// Check every column through the verticals and fill, not just widget presence.
Future<void> _checkLoopInk(WidgetTester tester, String side, double start,
    double? end, double center, double seconds) async {
  for (final overview in [false, true]) {
    final target = _loopPlot(side, overview: overview);
    final boundary = tester.renderObject<RenderRepaintBoundary>(find
        .ancestor(of: target, matching: find.byType(RepaintBoundary))
        .first);
    final width = tester.getSize(target).width;
    double x(double frame) =>
        width *
        (overview ? frame / 96000 : .5 + (frame - center) / (48000 * seconds));
    final left = x(start), right = end == null ? null : x(end);
    final pixels = (await tester.runAsync(() async {
      final image = await boundary.toImage();
      try {
        final data =
            (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        return List.generate(
            image.width,
            (i) =>
                data.getUint8(4 * ((image.height ~/ 2) * image.width + i) + 3));
      } finally {
        image.dispose();
      }
    }))!;
    final edges = [left, if (right != null) right];
    for (var i = 0; i < pixels.length; i++) {
      final sample = i + .5;
      if (edges.any((e) => e >= 0 && e <= width && (e - sample).abs() < 1)) {
        if (pixels[i] != 255) fail('$side missing loop boundary at $i');
      } else if (edges.every((e) => (e - sample).abs() > 3)) {
        final inside = right != null && sample > left && sample < right;
        if (inside ? pixels[i] == 0 || pixels[i] == 255 : pixels[i] != 0) {
          fail('$side loop fill at $i (overview: $overview)');
        }
      }
    }
  }
}

// The production desktop shell fixes its own dark theme. Mount the same two
// read-only plots under the light theme separately, without changing the route.
Future<void> _lightLoopPlots(WidgetTester tester, String name) async {
  final plots = tester
      .widgetList<DesktopDjSourcePlot>(find.byType(DesktopDjSourcePlot))
      .where((plot) => plot.slot == DesktopDjSlot.a)
      .toList();
  expect(plots, hasLength(2));
  const key = ValueKey('light_loop_plots');
  final entry = OverlayEntry(
      builder: (_) => Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: Theme(
              data: SoundQDesktopTheme.apply(AppTheme.lightTheme),
              child: RepaintBoundary(
                  key: key,
                  child: ColoredBox(
                      color: Colors.white,
                      child: Column(children: [
                        for (final plot in plots)
                          SizedBox(
                              width: double.infinity,
                              height: plot.detailSeconds == null ? 25 : 46,
                              child: plot),
                      ]))))));
  Overlay.of(tester.element(_loopPlot('A')), rootOverlay: true).insert(entry);
  try {
    await tester.pump();
    final panel = find.byKey(key);
    final light = find.descendant(of: panel, matching: _loopPlot('A'));
    expect(Theme.of(tester.element(light)).brightness, Brightness.light);
    final boundary = tester.renderObject<RenderRepaintBoundary>(panel);
    expect(boundary.size.width, 1280);
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      try {
        final data =
            (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        final color = AppTheme.lightTheme.colorScheme.secondary.toARGB32();
        final rgba = (color << 8 & 0xffffffff) | 255;
        for (final y in [21, 59]) {
          expect(
              List.generate(image.width,
                  (x) => data.getUint32((y * image.width + x) * 4)),
              contains(rgba));
        }
        const dir = String.fromEnvironment('SOUNDQ_QUEUE_DJ_RASTERS');
        if (dir.isEmpty) return;
        final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
        await File('$dir/$name.png').writeAsBytes(png.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  } finally {
    entry.remove();
    entry.dispose();
    await tester.pump();
  }
}

void _manualLoopRouteCase(TestWidgetsFlutterBinding binding) {
  _loopRoute(binding,
      'mounted Queue DJ manual loops both decks: pointer, FLX4 and exact ACK');
  for (final first in ['cursor', 'waveform', 'outstanding waveform']) {
    _loopRoute(
        binding, 'mounted Queue DJ scratch retires B loop marks ($first first)',
        scratchFirst: first);
  }
}

void _loopRoute(TestWidgetsFlutterBinding binding, String name,
    {String? scratchFirst}) {
  testWidgets(name, (tester) async {
    _retirementContactViewport(tester);
    await loadFlightFonts(tester);
    const ids = {
      'A': {'sourceId': 19, 'generation': 5},
      'B': {'sourceId': 27, 'generation': 6}
    };
    final rev = {'A': 2, 'B': 4};
    final submitted = <Map<String, dynamic>>[];
    final seq = <String, int>{};
    final reads = <String, int>{};
    final peaks = <String, List<double>>{};
    final frames = {'A': 24000.5, 'B': 48000.0};
    var denyA = false;
    var jogB = 'idle', inGesture = false, gestureReads = 0;
    Completer<void>? beforeSample;
    var sampling = false;
    var frontier = 1000;
    var markIn = 24000.5;
    var serial = 41;
    var bReady = false, exact = true, lose = false;
    var resolvingReads = 0, allowResolve = false, dropBeforeAdmission = false;
    final absent = Completer<void>();
    var exactAbsenceEntered = false;
    Map<String, Object>? offer;
    Map<String, dynamic>? bCursor;
    Completer<void>? peerPoll;
    var stalledReads = 0, discoveredB = -1;
    final fixture = (await tester.runAsync(() =>
        _PairFixture.create(binding, 'b', activate: false,
            wrap: (wire, call) async {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final slot = args['slot'];
          final envelope = {'slot': slot, 'token': args['token']};
          if (args.containsKey('flx4Intent') && call.method != 'loopSubmit') {
            fail('Loop contact escaped to ${call.method}');
          }
          switch (call.method) {
            case 'djDeckFrame':
            case 'djDeckPeaks':
              expectSync(
                  args, containsPair('generation', ids[slot]!['generation']));
              if (call.method == 'djDeckFrame' && denyA && slot == 'A') {
                return {...args, 'status': 'unavailable'};
              }
              if (call.method == 'djDeckFrame' &&
                  slot == 'B' &&
                  beforeSample != null) {
                if (sampling) return {...args, 'status': 'pending'};
                sampling = true;
                await beforeSample.future;
              }
              if (call.method == 'djDeckFrame' &&
                  slot == 'B' &&
                  inGesture &&
                  jogB == 'idle') {
                return {...args, 'status': 'pending'};
              }
              return {
                ...args,
                'sourceRateHz': 48000,
                'sourceFrames': 96000,
                if (call.method == 'djDeckPeaks') ...{
                  'status': 'measured',
                  'minMax': peaks[slot],
                } else ...{
                  'status': 'sample',
                  'sourceFrame': frames[slot],
                  'rate': slot == 'B' && jogB == 'rimBend' ? 1.02 : 1.0,
                  if (slot == 'B' && scratchFirst != null) 'jogMotion': jogB,
                  if (slot == 'B' && jogB == 'scratch')
                    'scratchTraversal': rev['B'],
                  'baseRate': 1.0,
                  'minSpeed': .84,
                  'maxSpeed': 1.16,
                }
              };
            case 'flx4RouteAuthority':
              return null;
            case 'flx4Input':
              final e = offer;
              offer = null;
              return {
                'token': args['token'],
                'status': e == null ? 'idle' : 'intent',
                ...?e
              };
            case 'close':
            case 'park':
              return {
                'token': args['token'],
                'drained': call.method == 'close'
              };
            case 'loopState':
              if (slot == 'B' && bReady) discoveredB = rev['B']!;
              return slot == 'B' && !bReady
                  ? {...envelope, 'status': 'pending'}
                  : {
                      ...envelope,
                      'status': 'ready',
                      if (scratchFirst != null) 'beatLoop': true,
                      'outputEpoch': 1,
                      ...ids[slot]!,
                      'traversalRevision': rev[slot]
                    };
            case 'loopSubmit':
              submitted.add(args);
              if (dropBeforeAdmission) {
                throw PlatformException(code: 'lost_before_admission');
              }
              seq[slot as String] = ++serial;
              if (lose) {
                rev[slot] = serial;
                throw PlatformException(code: 'lost_submit_reply');
              }
              return {
                ...envelope,
                ...ids[slot]!,
                'status': 'submitted',
                'outputEpoch': 1,
                'commandTraversalRevision': args['traversalRevision'],
                'sequence': serial,
                'operation': args['operation']
              };
            case 'loopObserve':
              final op = args['operation'], s = seq[slot]!;
              final original =
                  Map.of(submitted.lastWhere((v) => v['slot'] == slot))
                    ..remove('flx4Intent');
              if ((lose || dropBeforeAdmission) &&
                  !args.containsKey('sequence')) {
                expectSync(args, original);
                expectSync(args['loopRequest'], isA<int>());
                resolvingReads++;
                if (!allowResolve && resolvingReads.isOdd) {
                  return {...envelope, 'status': 'pending'};
                }
                if (dropBeforeAdmission && allowResolve) {
                  exactAbsenceEntered = true;
                  await absent.future;
                }
                return {
                  ...envelope,
                  ...ids[slot]!,
                  'status': dropBeforeAdmission || !allowResolve
                      ? 'not_submitted'
                      : 'submitted',
                  'loopRequest': args['loopRequest'] + (allowResolve ? 0 : 1),
                  'outputEpoch': 1,
                  'commandTraversalRevision': args['traversalRevision'],
                  if (allowResolve && !dropBeforeAdmission) 'sequence': s,
                  'operation': op,
                };
              }
              expectSync(args, {...original, 'sequence': s});
              reads[slot as String] = s;
              if (scratchFirst != null) frontier = s;
              return {
                ...envelope,
                ...ids[slot]!,
                'status': 'applied',
                'outputEpoch': 1,
                'commandTraversalRevision': args['traversalRevision'],
                'traversalRevision':
                    op == 'out' ? s : args['traversalRevision'],
                'operation': op,
                'sequence': exact ? s : s - 1,
                'structuralSequence': scratchFirst == null ? s + 1 : s,
                'loopInFrame': op == 'exit' ? -1.0 : markIn,
                'loopOutFrame': op == 'out' ? 84000.0 : -1.0
              };
          }
          Map<String, dynamic> cursor(Map<String, dynamic> old, String side) =>
              {
                ...old,
                'traversalRevision': rev[side],
                'structuralSequence': frontier,
                'renderedFrames': 2000,
                if (side == 'B' && scratchFirst != null) ...{
                  'sourceFrame': frames['B'],
                  'playing': true,
                  'inGesture': inGesture,
                  if (inGesture) 'primaryPeerRevision': 0,
                }
              };
          if (call.method == 'deckBObserve' && bCursor != null) {
            final barrier = peerPoll;
            if (barrier != null) {
              stalledReads++;
              await barrier.future;
            }
            if (inGesture) gestureReads++;
            return cursor(bCursor!, 'B');
          }
          final reply = await wire.handle(call);
          if (call.method == 'activate') {
            return {
              ...reply as Map,
              'manualLoopVersion': 1,
              'djDeckFrameVersion': 1,
              'djDeckPeaksVersion': 1,
              'flx4BasicInput': true
            };
          }
          if (call.method == 'snapshot') {
            return cursor(Map<String, dynamic>.from(reply as Map), 'A');
          }
          if (call.method == 'deckBObserve' &&
              reply is Map<String, dynamic> &&
              reply['status'] == 'cursor') {
            bCursor = reply;
          }
          return reply;
        })))!;
    final state = fixture.f.state;
    await tester.runAsync(() async {
      for (final (side, file) in [
        ('A', fixture.f.old),
        ('B', fixture.peerFile)
      ]) {
        peaks[side] =
            _queueWaveBins(ByteData.sublistView(await file.readAsBytes()));
      }
    });
    Finder button(String side, String op) => _rk('queue_dj_loop_${side}_$op');
    bool enabled(String side, String op) =>
        button(side, op).evaluate().isNotEmpty &&
        tester.widget<OutlinedButton>(button(side, op)).onPressed != null;
    Future<void> press(String side, String op, bool physical,
        {int? traversal, int? markSequence}) async {
      if (!physical) {
        await tester.tap(button(side, op));
        return;
      }
      offer = {
        'slot': side,
        'slot$side': ids[side]!,
        'outputEpoch': 1,
        'intent': '$side-$op',
        'operation': op,
        'loopMarkSequence': markSequence ?? seq[side] ?? 0,
        'traversalRevision': traversal ?? rev[side]!
      };
      await _routeUntil(tester, () => offer == null);
    }

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    try {
      await _mountQueue(tester, state);
      await _retirementContactOpenPair(tester, fixture);
      final visit = tester
          .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
          .visit;
      await _routeUntil(tester, () => enabled('A', 'in'));
      expect(enabled('B', 'in'), false);
      bReady = true;
      await _routeUntil(tester, () => enabled('B', 'in'));
      _expectLoopPlots('A', false);
      _expectLoopPlots('B', false);
      if (scratchFirst != null) {
        final bank = visit.hotCuesFor(DesktopDjSlot.b)!;
        DesktopDjJogPainter jog() =>
            tester.widget<CustomPaint>(_rk('queue_dj_jog_ink_B')).painter!
                as DesktopDjJogPainter;
        serial = frontier;
        frames['B'] = markIn;
        for (final side in ['A', 'B']) {
          await press(side, 'in', false);
          await _routeUntil(tester, () => enabled(side, 'out'));
        }
        frames['B'] = 84000;
        await press('B', 'out', false);
        await _routeUntil(tester, () => reads['B'] == seq['B']);
        if (scratchFirst == 'outstanding waveform') {
          // OUT is acknowledged but the passive cursor still precedes it.
          beforeSample = Completer<void>();
          await _routeUntil(tester, () => sampling);
          expect(rev['B'], lessThan(seq['B']!));
        }
        frames['B'] = 48000;
        rev['B'] = seq['B']!;
        await _routeUntil(tester, () => enabled('B', 'exit'));
        if (beforeSample != null) {
          _expectLoopPlots('B', true);
          final held = peerPoll = Completer<void>();
          try {
            await _routeUntil(tester, () => stalledReads > 0);
            inGesture = true;
            jogB = 'scratch';
            frames['B'] = 36000;
            rev['B'] = frontier = ++serial;
            beforeSample.complete();
            await _routeUntil(
                tester, () => jog().motion == DesktopDjJogMotion.scratch);
            expect(gestureReads, 0);
            _expectLoopPlots('B', false);
            _expectLoopPlots('A', true);
            expect(enabled('B', 'exit'), false);
          } finally {
            peerPoll = null;
            held.complete();
          }
          return;
        }
        final exit =
            tester.widget<OutlinedButton>(button('B', 'exit')).onPressed!;
        // The rim also sets inGesture, but leaves the traversal intact.
        jogB = 'rimBend';
        inGesture = true;
        frames['B'] = 60000;
        await _routeUntil(
            tester,
            () =>
                gestureReads > 0 &&
                jog().motion == DesktopDjJogMotion.rimBend &&
                !enabled('B', 'exit'));
        await _checkLoopInk(tester, 'B', 24000.5, 84000, 60000, 8);
        jogB = 'idle';
        inGesture = false;
        await _routeUntil(tester, () => enabled('B', 'exit'));
        expect(bank.loopCursor.value, 60000);
        // A published traversal ahead of its structural ACK is insufficient.
        inGesture = true;
        gestureReads = 0;
        rev['B'] = ++serial;
        await _routeUntil(
            tester, () => gestureReads > 0 && !enabled('B', 'exit'));
        _expectLoopPlots('B', true);
        final held =
            scratchFirst == 'waveform' ? peerPoll = Completer<void>() : null;
        try {
          if (held != null) await _routeUntil(tester, () => stalledReads > 0);
          gestureReads = 0;
          frontier = serial;
          frames['B'] = 36000;
          if (held != null) {
            jogB = 'scratch';
            await _routeUntil(
                tester,
                () =>
                    jog().motion == DesktopDjJogMotion.scratch &&
                    jog().cursor.frame == 36000);
            expect(gestureReads, 0);
          } else {
            await _routeUntil(tester, () => gestureReads >= 2);
          }
          final plots = [
            for (final overview in [false, true])
              _loopPlot('B', overview: overview).evaluate().length
          ];
          expect(plots, [0, 0],
              reason: 'detail and overview must retire before release');
        } finally {
          peerPoll = null;
          held?.complete();
        }
        jogB = 'scratch';
        frames['B'] = 12000;
        await _routeUntil(
            tester,
            () =>
                gestureReads >= 2 &&
                jog().motion == DesktopDjJogMotion.scratch &&
                jog().cursor.frame == 12000);
        _expectLoopPlots('B', false);
        _expectLoopPlots('A', true);
        expect(
            bank.loopMarksFor(visit.waveformSource(DesktopDjSlot.b)!), isNull);
        expect(enabled('B', 'in'), false);
        expect(enabled('B', 'exit'), false);
        expect(discoveredB, seq['B']);
        expect(bank.loopCursor.value, 60000,
            reason: 'scratch motion is not an ordinary B cursor');
        exit();
        await _routeFrames(tester);
        expect(submitted, hasLength(3));
        // Release must not restore the old marks. Only fresh IN can publish.
        jogB = 'idle';
        inGesture = false;
        frontier = ++serial;
        await _routeUntil(
            tester, () => discoveredB == rev['B'] && enabled('B', 'in'));
        expect(bank.loopCursor.value, 12000);
        _expectLoopPlots('B', false);
        exit();
        markIn = frames['B']!;
        await press('B', 'in', false);
        await _routeUntil(tester, () => enabled('B', 'out'));
        expect(submitted, hasLength(4));
        expect(submitted.last['traversalRevision'], rev['B']);
        await _checkLoopInk(tester, 'B', 12000, null, 12000, 8);
        // A delayed Top frame from the same traversal must not erase the
        // fresh IN that followed its release.
        jogB = 'scratch';
        await _routeUntil(
            tester, () => jog().motion == DesktopDjJogMotion.scratch);
        _expectLoopPlots('B', true);
        return;
      }
      // A changed traversal in that held read cannot borrow this down edge.
      final refused = peerPoll = Completer<void>();
      try {
        await _routeUntil(tester, () => stalledReads > 0);
        await _routeFrames(tester);
        await press('B', 'in', false);
        expect(submitted, isEmpty);
        rev['B'] = 5;
      } finally {
        peerPoll = null;
        refused.complete();
      }
      await _routeUntil(tester, () => discoveredB == 5 && enabled('B', 'in'));
      expect(submitted, isEmpty);
      for (final physical in [false, true]) {
        for (final side in ['A', 'B']) {
          final base = submitted.length, prior = rev[side];
          expect(enabled(side, 'four'), false);
          await press(side, 'exit',
              true); // unshifted 4 BEAT/EXIT cannot start an idle loop
          await press(side, 'in', true, traversal: 999);
          expect(submitted, hasLength(base));
          final stale =
              tester.widget<OutlinedButton>(button(side, 'in')).onPressed!;
          if (side == 'B' && !physical) {
            // Hold its ordinary passive cursor refresh while the current IN
            // control is pressed. Capture the existing key, never a new one.
            stalledReads = 0;
            final barrier = peerPoll = Completer<void>();
            try {
              await _routeUntil(tester, () => stalledReads > 0);
              await _routeFrames(tester);
              await press(side, 'in', false);
              expect(submitted, hasLength(base));
            } finally {
              peerPoll = null;
              barrier.complete();
            }
          } else {
            await press(side, 'in', physical);
          }
          await _routeUntil(tester, () => enabled(side, 'out'));
          _expectLoopPlots(side, true);
          _expectLoopPlots(side == 'A' ? 'B' : 'A', false);
          if (!physical) {
            await _checkLoopInk(tester, side, 24000.5, null, frames[side]!, 8);
            if (side == 'A') {
              await _routeCapture(tester, 'loop-in-dark-1280');
              await _lightLoopPlots(tester, 'loop-in-light-1280');
            }
          }
          // Delayed down from before IN: same traversal, different marks.
          // Both OUT and re-mark IN would be actionable against the new state.
          for (final op in ['out', 'in']) {
            await press(side, op, true, markSequence: 0);
            await _routeFrames(tester);
            expect(submitted, hasLength(base + 1));
          }
          exact = false;
          await press(side, 'out', physical);
          await _routeUntil(tester,
              () => submitted.length == base + 2 && reads[side] == seq[side]);
          // Neither an old receipt behind a higher frontier nor cursor alone is an ACK.
          if (physical) rev[side] = seq[side]!;
          await _routeFrames(tester);
          expect(enabled(side, 'exit'), false);
          if (!physical) {
            await _checkLoopInk(tester, side, 24000.5, null, frames[side]!, 8);
          } else {
            final slot = side == 'A' ? DesktopDjSlot.a : DesktopDjSlot.b;
            await _routeUntil(tester, () => !visit.hotCuesFor(slot)!.hasLoopIn);
            _expectLoopPlots(side, false);
          }
          exact = true;
          await _routeFrames(tester);
          if (!physical) {
            expect(enabled(side, 'exit'), false);
            await _checkLoopInk(tester, side, 24000.5, null, frames[side]!, 8);
            rev[side] = seq[side]!;
          }
          await _routeUntil(tester, () => enabled(side, 'exit'));
          await _checkLoopInk(tester, side, 24000.5, 84000, frames[side]!, 8);
          if (side == 'A' && !physical) {
            final detail = _loopPlot('A'),
                strip = _loopPlot('A', overview: true);
            final marks = tester.widget(detail),
                mixer = tester.widget(_rk('queue_dj_mixer'));
            ui.Picture picture() {
              final boundary = tester.renderObject<RenderRepaintBoundary>(find
                  .ancestor(of: strip, matching: find.byType(RepaintBoundary))
                  .first);
              return ((boundary.debugLayer! as OffsetLayer).firstChild!
                      as PictureLayer)
                  .picture!;
            }

            final held = picture();
            frames['A'] = 76000;
            await _routeFrames(tester);
            expect(tester.widget(detail), same(marks));
            expect(tester.widget(_rk('queue_dj_mixer')), same(mixer));
            expect(picture(), same(held));
            await _checkLoopInk(tester, side, 24000.5, 84000, 76000, 8);
            await _routeCapture(tester, 'loop-active-dark-1280');
            await _lightLoopPlots(tester, 'loop-active-light-1280');
            for (final zoom in [4.0, 2.0]) {
              await tester.tap(_rk('queue_dj_wave_zoom_in'));
              await _routeFrames(tester);
              await _checkLoopInk(tester, side, 24000.5, 84000, 76000, zoom);
            }
            frames['A'] = 24000.5;
            await _routeFrames(tester);
            await _checkLoopInk(tester, side, 24000.5, 84000, 24000.5, 2);
            denyA = true;
            await _routeFrames(tester);
            _expectLoopPlots('A', false);
            denyA = false;
            for (var i = 0; i < 2; i++) {
              await tester.tap(_rk('queue_dj_wave_zoom_out'));
              await _routeFrames(tester);
            }
            await _checkLoopInk(tester, side, 24000.5, 84000, 24000.5, 8);
          }
          stale();
          await press(side, 'exit', physical);
          await _routeUntil(tester, () => enabled(side, 'in'));
          _expectLoopPlots(side, false);
          expect(
              submitted.skip(base).map((e) => (
                    e['operation'],
                    e['slot'],
                    e['sourceId'],
                    e['generation'],
                    e['traversalRevision'],
                    e['flx4Intent']
                  )),
              [
                for (final op in ['in', 'out', 'exit'])
                  (
                    op,
                    side,
                    ids[side]!['sourceId'],
                    ids[side]!['generation'],
                    op == 'exit' ? rev[side] : prior,
                    physical ? '$side-$op' : null
                  )
              ]);
        }
      }
      await press('A', 'in', false);
      await _routeUntil(tester, () => enabled('A', 'out'));
      lose = true;
      await press('A', 'out', false);
      await _routeUntil(tester, () => submitted.length == 14);
      await _routeFrames(tester);
      await press('A', 'in', true);
      expect(enabled('A', 'in'), false,
          reason: 'unknown ticket cannot be rearmed by newer traversal');
      expect(enabled('B', 'in'), true);
      await _routeUntil(tester, () => resolvingReads >= 2);
      expect(enabled('A', 'exit'), false);
      expect(submitted, hasLength(14));
      await _routeUntil(
          tester, () => !visit.hotCuesFor(DesktopDjSlot.a)!.hasLoopIn);
      _expectLoopPlots('A', false);
      allowResolve = true;
      await _routeUntil(tester, () => enabled('A', 'exit'));
      lose = false;
      await press('A', 'exit', false);
      await _routeUntil(tester, () => enabled('A', 'in'));
      expect(submitted, hasLength(15));
      expect(submitted.last['operation'], 'exit');
      dropBeforeAdmission = true;
      allowResolve = false;
      resolvingReads = 0;
      await press('A', 'in', false);
      try {
        // A pending observation and a foreign request's absence do not rearm IN.
        await _routeUntil(tester, () => resolvingReads >= 2);
        expect(enabled('A', 'in'), false);
        allowResolve = true;
        await _routeUntil(tester, () => exactAbsenceEntered);
        expect(enabled('A', 'in'), false);
        expect(submitted, hasLength(16));
        _expectLoopPlots('A', false);
      } finally {
        absent.complete();
      }
      await _routeUntil(tester, () => enabled('A', 'in'));
      expect(enabled('A', 'out'), false,
          reason: 'confirmed nonadmission did not create a mark');
      dropBeforeAdmission = false;
      final missed = submitted.last['loopRequest'];
      await press('A', 'in', false);
      await _routeUntil(tester, () => enabled('A', 'out'));
      expect(submitted.last['loopRequest'], greaterThan(missed as int));
      // An acknowledged mark outside the decoded extent is not drawable.
      markIn = 96000;
      await press('A', 'in', false);
      await _routeUntil(
          tester, () => submitted.length == 18 && enabled('A', 'out'));
      _expectLoopPlots('A', false);
      expect(fixture.wire.count('seek'), 0);
      expect(tester.takeException(), isNull);
    } finally {
      if (beforeSample?.isCompleted == false) beforeSample!.complete();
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
