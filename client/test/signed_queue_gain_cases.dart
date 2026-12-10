part of 'signed_queue_core_test.dart';

enum _GainMode {
  wide,
  compact,
  physical,
  relativeSteps,
  preGain,
  nonIntegerActivate,
  wrongDiscoveryVersion,
  wrongDiscoveryKey,
  continueEndpoints,
  faderEndpoints,
  versionLostOnWrite,
  oldAck,
}

const _acceptedTrimA = '10000000-0000-4000-8000-000000000001';
const _acceptedTrimB = '10000000-0000-4000-8000-000000000002';

Finder _gainDial(String side) => _rk('queue_dj_strip_${side}_gain');

Finder _channelFader(String side) => _rk('queue_dj_strip_${side}_fader');
Offset _faderStop(WidgetTester tester, Finder fader, {required bool muted}) {
  final rect = tester.getRect(fader);
  return muted
      ? rect.bottomCenter - const Offset(0, 1)
      : rect.topCenter + const Offset(0, 1);
}

void _stripReplacementCase(TestWidgetsFlutterBinding binding,
    {bool fader = false}) {
  testWidgets(
      fader
          ? 'desktop /queue DJ vacant Continue rejects muted channel fader until assignment retirement'
          : 'desktop /queue DJ Gain retires held same-source A contact',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 740);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final mixer = _GainDispatch(_GainMode.compact)..sequence = 3;
    final f = (await tester.runAsync(() async {
      final f = await _Fixture.create(binding);
      await f.appendDuplicates();
      await f.seedRecordedGeneration();
      // Play of the original A is sequence 3. Insert its mute at 4 before
      // replaying replacement; preserve every recorded cursor and source key.
      void insertMute(Map row) {
        for (final key in row.keys) {
          final value = row[key];
          if (value is Map) {
            insertMute(value);
          } else if (value is int &&
              value >= 4 &&
              const {
                'sequence',
                'structuralSequence',
                'assignmentSequence',
                'traversalRevision',
                'primaryTraversal'
              }.contains(key)) {
            row[key] = value + 1;
          }
        }
      }

      insertMute(f.wire.data);
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (call) {
        return mixer.handle(call, () => f.wire.handle(call), discovery: () {
          final row = f.wire.observe >= 3 ? 'stereo:13' : 'stereo:1';
          return _stripDiscovery(f.wire.data[row]['reply'] as Map, const {});
        });
      });
      return f;
    }))!;
    final state = f.state;
    final ready = f.wire.routeLoadAReady = _Hold('primaryObserve', 'ready');
    final semantics = tester.ensureSemantics();
    final dial = fader ? _channelFader : _gainDial;
    final a = dial('A'), b = dial('B');
    String value(Finder dial) => tester.getSemantics(dial).value;
    final unity = fader ? '100%' : 'Unity (1.00×)';
    final mute = fader ? '0%' : '0.00×';
    final op = fader ? 'fader' : 'gain';
    Offset at([double offset = 0]) => tester.getCenter(a) + Offset(offset, 0);
    try {
      await _mountQueue(tester, state);
      await _routeFrames(tester);
      await tester.tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
      await _routeUntil(tester, () => value(a) == unity);
      expect(value(b), 'Unavailable');
      await tester.runAsync(f.appendDuplicatesBeforeAdoptionCheck);
      final old = state.snapshot.cues[0], target = state.snapshot.cues[1];
      expect(old.trackId, target.trackId);
      final load = _rk('queue_dj_load_A_${target.queueItemId}');
      final dialOwner = tester.element(a);
      final cont = _rk('queue_dj_continue');
      final previousContinue = tester.widget<FilledButton>(cont).onPressed!;
      final plays = [...f.plays];
      await tester.runAsync(() =>
          tester.tapAt(fader ? _faderStop(tester, a, muted: true) : at(-14)));
      await _routeUntil(tester, () => mixer.held.entered.isCompleted);
      expect(value(a), unity);
      expect(mixer.edits, [('A', op, 0.0)]);
      // Even a retained callback from before the pending mute cannot drain.
      await tester.runAsync(() async => previousContinue());
      expect(tester.widget<FilledButton>(cont).onPressed, isNull);
      await tester.tap(load);
      expect(f.wire.calls, isNot(contains('primaryStage')));
      mixer.release();
      await _routeUntil(tester, () => value(a) == mute);

      expect(tester.widget<FilledButton>(cont).onPressed, isNull,
          reason: 'A is muted and B is vacant');
      await tester.tap(cont);
      await _routeFrames(tester);
      expect(
          f.wire.calls.where((m) => m.startsWith('primaryContinue')), isEmpty);
      expect(mixer.cleanupCalls, isEmpty);
      expect(f.plays, plays);
      expect(state.signedQueueTransportInUse, true);

      final contact = fader
          ? null
          : await tester.startGesture(at(14), kind: ui.PointerDeviceKind.mouse);
      await _tapUntil(tester, load, ready);
      expect(_rk('queue_dj_assignment_A_${old.queueItemId}'), findsOneWidget);
      expect(_rk('queue_dj_assignment_A_${target.queueItemId}'), findsNothing);
      ready.release.complete();
      await _routeUntil(tester, () => value(a) == unity);
      expect(
          _rk('queue_dj_assignment_A_${target.queueItemId}'), findsOneWidget);
      expect(tester.element(a), same(dialOwner));
      expect(value(b), 'Unavailable');
      // READY for the replacement (5) retired only the old strip's mute.
      mixer.sequence = 5;
      if (fader) {
        expect(tester.widget<FilledButton>(cont).onPressed, isNull);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_play_A')));
        await _routeUntil(
            tester, () => tester.widget<FilledButton>(cont).onPressed != null);
        await tester.runAsync(() async => previousContinue());
        expect(f.wire.calls.where((m) => m.startsWith('primaryContinue')),
            isEmpty);
        expect(f.plays, plays);
        expect(value(_gainDial('A')), 'Unity (1.00×)');
        // Finish the captured Pause/Play traversal, then supply the tape's
        // final half-volume master block on the replacement, not its sibling.
        for (final action in ['Play', 'Pause']) {
          await tester.runAsync(() => tester.tap(_rk('queue_dj_play_A')));
          await _routeUntil(
              tester,
              () =>
                  find.byTooltip('$action Deck A').evaluate().isNotEmpty &&
                  tester.widget<IconButton>(_rk('queue_dj_play_A')).onPressed !=
                      null);
        }
        mixer.sequence = 8;
        await tester.runAsync(() => tester.tapAt(tester.getCenter(a)));
        await _routeUntil(tester, () => value(a) == '50%');
        expect(mixer.edits, [('A', op, 0.0), ('A', op, .5)]);
        final oldKey = mixer.writes.first['slotA'] as Map;
        final newKey = mixer.writes.last['slotA'] as Map;
        expect(newKey['sourceId'], oldKey['sourceId']);
        expect(newKey['generation'], isNot(oldKey['generation']));
        await tester.runAsync(() => tester.tap(cont));
        await _routeUntil(tester,
            () => _rk('soundq_desktop_transport').evaluate().isNotEmpty);
        expect(f.wire.calls.where((m) => m.startsWith('primaryContinue')),
            ['primaryContinueVacant']);
        expect(mixer.cleanupCalls, isEmpty);
        expect(state.snapshot.currentCueId, target.cueId);
        expect(state.position.inMilliseconds, 43);
        expect(f.plays, [...plays, (source: f.replacement.uri, at: 43)]);
        expect(tester.takeException(), isNull);
        return;
      }
      await tester.runAsync(contact!.up);
      await _routeFrames(tester);
      expect(mixer.edits, [('A', 'gain', 0.0)]);

      await tester.runAsync(() => tester.tapAt(at(14)));
      await _routeUntil(tester, () => value(a) == '2.00×');
      await tester.runAsync(() => tester.tapAt(at(.5)));
      await _routeUntil(tester, () => value(a) == unity);
      expect(mixer.edits,
          [('A', 'gain', 0.0), ('A', 'gain', 2.0), ('A', 'gain', 1.0)]);
      final oldKey = mixer.writes[0]['slotA'] as Map;
      final newKey = mixer.writes[1]['slotA'] as Map;
      expect(newKey['sourceId'], oldKey['sourceId']);
      expect(newKey['generation'], isNot(oldKey['generation']));
      expect(mixer.writes[2]['slotA'], newKey);
      expect(tester.takeException(), isNull);
    } finally {
      mixer.release();
      if (!ready.release.isCompleted) ready.release.complete();
      if (state.signedQueueTransportInUse) {
        await tester.runAsync(() => state
            .returnToLegacyQueueBackend()
            .timeout(const Duration(seconds: 4)));
      }
      semantics.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

// Only the mixer portion is projected here. The ordinary playlist, activation,
// transport and Load requests still run through the recorded Runner fixture.
// Match the shipping Gain dispatcher's full maps, not a UI-only test callback.
final class _GainDispatch {
  _GainDispatch(this.mode)
      : sequence = (mode == _GainMode.continueEndpoints ||
                mode == _GainMode.faderEndpoints)
            ? 5
            : 40;

  final _GainMode mode;
  final writes = <Map<String, dynamic>>[];
  final observations = <Map<String, dynamic>>[];
  final held = _Hold('mixerObserve', 'applied');
  _Hold? rotaryAck;
  String? acceptedRotaryIntent;
  int sequence;
  final cleanupCalls = <String>[];
  bool loseVersion = false;
  Map<String, Object?>? offer;
  _Hold? nextAck;
  bool pendingFirst = true;
  int pendingCount = 0;
  String? token;
  int? epoch;
  Map? a, b;

  Future<Object?> handle(MethodCall call, Future<Object?> Function() forward,
      {required Map Function() discovery}) async {
    final args = Map<String, dynamic>.from(call.arguments as Map);
    switch (call.method) {
      case 'activate':
        final reply = await forward() as Map;
        token = reply['token'] as String;
        epoch = reply['outputEpoch'] as int;
        return {
          ...reply,
          if (mode == _GainMode.physical) 'flx4BasicInput': true,
          'mixerEqVersion': 1,
          if (mode == _GainMode.nonIntegerActivate)
            'mixerGainVersion': 1.0
          else if (mode != _GainMode.preGain)
            'mixerGainVersion': 1,
        };
      case 'flx4Input' when mode == _GainMode.physical:
        final input = offer;
        offer = null;
        return {
          'token': token,
          'status': input == null ? 'idle' : 'intent',
          ...?input
        };
      case 'mixerState':
        expectSync(args, {'token': token});
        final exact = discovery();
        a = exact['slotA'] as Map;
        b = exact['slotB'] as Map;
        final bKey = b!;
        return {
          ...exact,
          'mixerEqVersion': 1,
          if (mode != _GainMode.preGain)
            'mixerGainVersion':
                mode == _GainMode.wrongDiscoveryVersion || loseVersion ? 2 : 1,
          if (mode == _GainMode.wrongDiscoveryKey && bKey['sourceId'] != 0)
            'slotB': {...bKey, 'generation': (bKey['generation'] as int) + 1},
        };
      case 'mixerSubmit':
        final side = args['slot'];
        if ((mode == _GainMode.continueEndpoints ||
                mode == _GainMode.faderEndpoints) &&
            args['operation'] == 'crossfader') {
          expectSync(args, {
            'token': token,
            'outputEpoch': epoch,
            'operation': 'crossfader',
            'slotA': a,
            'slotB': b,
            'value': args['value']
          });
        } else {
          expectSync(side == 'A' || side == 'B', true);
          final key = (side == 'A' ? a : b)!;
          expectSync((key['sourceId'] as int) > 0, true);
          expectSync((key['generation'] as int) > 0, true);
          final op = args['operation'];
          expectSync(
              ['gain', 'eqHigh', 'eqMid', 'eqLow', 'filter', 'fader']
                  .contains(op),
              true);
          expectSync(args, {
            'token': token,
            'outputEpoch': epoch,
            'operation': op,
            'slot': side,
            'slot$side': key,
            if (mode == _GainMode.physical)
              'flx4Intent': op == 'gain'
                  ? (side == 'A' ? _acceptedTrimA : _acceptedTrimB)
                  : acceptedRotaryIntent!,
            'value': args['value'],
          });
        }
        writes.add(args);
        return {
          'token': token,
          'status': 'submitted',
          'outputEpoch': epoch,
          'sequence': ++sequence
        };
      case 'mixerObserve':
        expectSync(
            args, {'token': token, 'outputEpoch': epoch, 'sequence': sequence});
        observations.add(args);
        if (nextAck case final hold?) {
          nextAck = null;
          hold.entered.complete();
          await hold.release.future;
        }
        if (writes.length == 1 &&
            ['gain', 'fader'].contains(writes.first['operation'])) {
          if (pendingFirst) {
            pendingFirst = false;
            pendingCount++;
            return {'token': token, 'status': 'pending'};
          }
          held.entered.complete();
          await held.release.future;
        }
        if (rotaryAck case final hold?) {
          hold.entered.complete();
          await hold.release.future;
        }
        return {
          'token': token,
          'status': 'applied',
          'outputEpoch': epoch,
          'sequence': mode == _GainMode.oldAck ? sequence - 1 : sequence,
          'structuralSequence': sequence,
        };
      case 'park':
        cleanupCalls.add(call.method);
        return {'token': token};
      case 'close':
        cleanupCalls.add(call.method);
        return {'token': token, 'drained': true};
      default:
        return forward();
    }
  }

  List<(Object?, Object?, Object?)> get edits =>
      writes.map((w) => (w['slot'], w['operation'], w['value'])).toList();

  void release() {
    if (!held.release.isCompleted) held.release.complete();
  }
}

Future<void> _exercisePlaylistGain(
    WidgetTester tester, _GainDispatch mixer, String replacementTarget) async {
  final semantics = tester.ensureSemantics();
  final mode = mixer.mode;
  final a = _gainDial('A'), b = _gainDial('B');
  String value(Finder f) => tester.getSemantics(f).value;
  Offset point(Finder f, double dx) => tester.getCenter(f) + Offset(dx, 0);
  Future<void> click(Finder f, [double dx = 0]) => tester.runAsync(
      () => tester.tapAt(point(f, dx), kind: ui.PointerDeviceKind.mouse));
  final eqA = _rk('queue_dj_eq_A_High');
  final filterB = _rk('queue_dj_strip_B_filter');
  try {
    expect(tester.getSemantics(a).label, 'Deck A Gain');
    expect(tester.getSemantics(b).label, 'Deck B Gain');
    expect(tester.getRect(a).overlaps(tester.getRect(b)), false);
    expect(tester.getSize(a), tester.getSize(b));
    expect(tester.getSize(a).height, 32);
    for (final lane in [a, b]) {
      for (final other in [eqA, filterB, _rk('queue_dj_mix_track')]) {
        expect(tester.getRect(lane).overlaps(tester.getRect(other)), false);
      }
    }
    if (mode == _GainMode.physical) {
      TestWidgetsFlutterBinding.ensureInitialized()
          .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      for (final (side, key, knob, target, accepted, rejected) in [
        (
          'A',
          mixer.a!,
          a,
          2.0,
          _acceptedTrimA,
          '10000000-0000-4000-8000-000000000003'
        ),
        (
          'B',
          mixer.b!,
          b,
          0.5,
          _acceptedTrimB,
          '10000000-0000-4000-8000-000000000004'
        )
      ]) {
        final next = {
          'outputEpoch': mixer.epoch,
          'slot': side,
          'slot$side': key,
          'operation': 'gain',
          'value': target
        };
        mixer.offer = {...next, 'intent': rejected, 'value': 2.1};
        await _routeUntil(tester, () => mixer.offer == null);
        expect(mixer.writes.length, side == 'A' ? 0 : 1);
        mixer.offer = {...next, 'intent': accepted};
        if (side == 'A') {
          await _routeUntil(tester, () => mixer.held.entered.isCompleted);
          expect(value(knob), 'Unity (1.00×)');
          mixer.release();
        }
        await _routeUntil(
            tester, () => value(knob) == '${target.toStringAsFixed(2)}×');
      }
      expect(mixer.edits, [('A', 'gain', 2.0), ('B', 'gain', 0.5)]);
      expect(value(a), '2.00×');
      for (final side in ['A', 'B']) {
        for (final (op, label) in [
          ('filter', 'Filter'),
          ('eqHigh', 'High'),
          ('eqMid', 'Mid'),
          ('eqLow', 'Low')
        ]) {
          final sweep = op == 'filter';
          final knob = sweep
              ? _rk('queue_dj_strip_${side}_filter')
              : _rk('queue_dj_eq_${side}_$label');
          final target = (side == 'A' ? -1.0 : 1.0) * (sweep ? 1 : 6);
          final before = mixer.writes.length;
          final suffix = before.toString().padLeft(12, '0');
          final accepted = '20000000-0000-4000-8000-$suffix';
          final rejected = '30000000-0000-4000-8000-$suffix';
          final next = {
            'outputEpoch': mixer.epoch,
            'slot': side,
            'slot$side': side == 'A' ? mixer.a : mixer.b,
            'operation': op,
            'value': target
          };
          mixer.offer = {
            ...next,
            'intent': rejected,
            'value': sweep ? -1.01 : -6.01
          };
          await _routeUntil(tester, () => mixer.offer == null);
          expect(mixer.writes.length, before);
          final hold = _Hold('mixerObserve', 'applied');
          mixer.rotaryAck = hold;
          mixer.acceptedRotaryIntent = accepted;
          mixer.offer = {...next, 'intent': accepted};
          try {
            await _routeUntil(tester, () => hold.entered.isCompleted);
            expect(value(knob), sweep ? 'Dry' : '0 dB');
          } finally {
            mixer.rotaryAck = null;
            mixer.acceptedRotaryIntent = null;
            hold.release.complete();
          }
          final expected = sweep
              ? (side == 'A' ? 'Low-pass 100%' : 'High-pass 100%')
              : (side == 'A' ? '-6.0 dB' : '+6.0 dB');
          await _routeUntil(tester, () => value(knob) == expected);
          expect(mixer.edits.skip(before), [(side, op, target)]);
        }
      }
      return;
    }
    if (mode == _GainMode.relativeSteps) {
      for (final (
            dial,
            side,
            op,
            firstValue,
            target,
            initial,
            firstAck,
            lastAck
          ) in [
        (a, 'A', 'gain', 1.05, 1.10, 'Unity (1.00×)', '1.05×', '1.10×'),
        (
          filterB,
          'B',
          'filter',
          -.05,
          -.05 * 3,
          'Dry',
          'Low-pass 5%',
          'Low-pass 15%'
        ),
        (eqA, 'A', 'eqHigh', 1.0, 3.0, '0 dB', '+1.0 dB', '+3.0 dB'),
      ]) {
        Focus.of(
                tester.element(find
                    .descendant(of: dial, matching: find.byType(Listener))
                    .last),
                createDependency: false)
            .requestFocus();
        await _routeFrames(tester);
        final start = mixer.edits.length;
        final first = op == 'gain'
            ? mixer.held
            : (mixer.nextAck = _Hold('mixerObserve', 'applied'));
        final trailing = _Hold('mixerObserve', 'applied');
        final key = firstValue < 0
            ? LogicalKeyboardKey.arrowDown
            : LogicalKeyboardKey.arrowUp;
        final action = firstValue < 0
            ? ui.SemanticsAction.decrease
            : ui.SemanticsAction.increase;
        try {
          await tester.runAsync(() => tester.sendKeyEvent(key));
          await _routeUntil(tester, () => first.entered.isCompleted);
          expect(mixer.edits.skip(start), [(side, op, firstValue)]);
          mixer.nextAck = trailing;
          final node = tester.getSemantics(dial);
          await tester.runAsync(() async {
            // The sibling dials receive both actions without another frame.
            if (op != 'gain') await tester.sendKeyEvent(key);
            node.owner!.performAction(node.id, action);
          });
          await _routeFrames(tester);
          expect(mixer.edits.skip(start), [(side, op, firstValue)]);
          expect(value(dial), initial);
          first.release.complete();
          await _routeUntil(tester, () => trailing.entered.isCompleted);
          expect(mixer.edits.skip(start),
              [(side, op, firstValue), (side, op, target)]);
          expect(value(dial), firstAck);
          trailing.release.complete();
          await _routeUntil(tester, () => value(dial) == lastAck);
        } finally {
          if (!first.release.isCompleted) first.release.complete();
          if (!trailing.release.isCompleted) trailing.release.complete();
        }
      }
      return;
    }
    final unsupported = {
      _GainMode.preGain,
      _GainMode.nonIntegerActivate,
      _GainMode.wrongDiscoveryVersion,
    }.contains(mode);
    expect(value(a), unsupported ? 'Unavailable' : 'Unity (1.00×)');
    expect(
        value(b),
        unsupported || mode == _GainMode.wrongDiscoveryKey
            ? 'Unavailable'
            : 'Unity (1.00×)');
    if (unsupported || mode == _GainMode.wrongDiscoveryKey) {
      if (unsupported) await click(a, 14);
      await click(b, 14);
      expect(
          tester
              .getSemantics(b)
              .getSemanticsData()
              .hasAction(ui.SemanticsAction.tap),
          false);
      expect(mixer.writes, isEmpty);
      expect(value(eqA), '0 dB');
      await click(eqA, 14);
      await _routeUntil(tester, () => value(eqA) == '+6.0 dB');
      expect(mixer.edits, [('A', 'eqHigh', 6.0)]);
      return;
    }
    if (mode == _GainMode.versionLostOnWrite) {
      mixer.loseVersion = true;
      await click(a, 14);
      await _routeUntil(tester,
          () => find.text('Gain change not applied').evaluate().isNotEmpty);
      expect(value(a), 'Unity (1.00×)');
      expect(mixer.writes, isEmpty);
      return;
    }

    final first = await tester.startGesture(point(a, 14));
    final second = await tester.startGesture(point(a, 0));
    try {
      final third = await tester.startGesture(point(a, 5));
      await third.moveTo(point(a, -14));
      await tester.runAsync(third.up);
      expect(mixer.writes, isEmpty);
    } finally {
      await first.cancel();
      await second.up();
    }
    await _routeFrames(tester);
    expect(mixer.writes, isEmpty);
    final intent = await tester.startGesture(point(a, 0),
        kind: ui.PointerDeviceKind.mouse);
    await intent.moveTo(point(a, 14));
    await _routeFrames(tester);
    expect(value(a), 'Unity (1.00×)');
    expect(mixer.writes, isEmpty);
    await tester.runAsync(intent.up);
    await _routeUntil(tester, () => mixer.held.entered.isCompleted);
    expect(mixer.pendingCount, 1);
    expect(mixer.observations, hasLength(2));
    expect(mixer.observations.first, mixer.observations.last);
    expect(mixer.edits, [('A', 'gain', 2.0)]);
    expect(value(a), 'Unity (1.00×)');
    await click(b, -14);
    await click(eqA, 14);
    await click(filterB, 14);
    await tester.runAsync(() => tester.tap(_rk(replacementTarget)));
    await _routeFrames(tester);
    expect(mixer.edits, [('A', 'gain', 2.0)]);
    mixer.release();
    if (mode == _GainMode.oldAck) {
      await _routeUntil(tester, () => value(a) == 'Unavailable');
      expect(value(b), 'Unavailable');
      expect(mixer.edits, [('A', 'gain', 2.0)]);
      return;
    }
    await _routeUntil(tester, () => value(a) == '2.00×');
    await _routeUntil(tester, () => value(filterB) == 'High-pass 100%');
    expect(value(b), '0.00×');
    await click(b, -14);
    await _routeFrames(tester);
    expect(value(a), '2.00×');
    await tester.runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.enter));
    await _routeUntil(tester, () => value(b) == 'Unity (1.00×)');
    expect(value(a), '2.00×');
    if (mode == _GainMode.wide) {
      FocusManager.instance.primaryFocus?.unfocus();
      await _routeFrames(tester);
      await _routeCapture(tester, 'gain-acknowledged-both-1440');
    }
    final readsBeforeReset = mixer.observations.length;
    await tester.runAsync(() async {
      final node = tester.getSemantics(a);
      expect(node.getSemanticsData().hasAction(ui.SemanticsAction.tap), true);
      node.owner!.performAction(node.id, ui.SemanticsAction.tap);
      // The real async mock observation must run before leaving this zone.
      for (var i = 0;
          i < 80 && mixer.observations.length == readsBeforeReset;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(mixer.observations, hasLength(readsBeforeReset + 1));
    });
    await _routeUntil(tester, () => value(a) == 'Unity (1.00×)');
    expect(mixer.edits, [
      ('A', 'gain', 2.0),
      ('B', 'gain', 0.0),
      ('A', 'eqHigh', 6.0),
      ('B', 'filter', 1.0),
      ('B', 'gain', 0.0),
      ('B', 'gain', 1.0),
      ('A', 'gain', 1.0)
    ]);
    expect(value(eqA), '+6.0 dB');
    expect(value(filterB), 'High-pass 100%');
  } finally {
    mixer.release();
    semantics.dispose();
  }
}
