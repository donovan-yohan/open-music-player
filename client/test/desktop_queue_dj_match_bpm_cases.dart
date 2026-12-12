part of 'signed_queue_core_test.dart';

final class _MatchPlaylist extends _ColdMp3PlaylistHttp {
  _MatchPlaylist(super.aMs, this.mode);
  final _Mp3Case mode;

  @override
  Map<String, Object> track(int id) => {
        ...super.track(id),
        'analysis_status': 'complete',
        'analysis_summary': {
          'bpm': {
            'value': id == 19 ? 120.0 : 111.11,
            'confidence': id == 19 && mode == _Mp3Case.timingMatchLow ? .2 : .92
          }
        },
      };
}

final class _MatchReplay {
  final rates = {'A': 1.0, 'B': 1.0};
  final bases = {'A': 1.0, 'B': 1.0};
  final frames = {'A': 18000.0, 'B': 18000.0};
  final writes = <(String, double)>[];
  Completer<void>? hold;
  String status = 'submitted';
  String? deny;

  void release() {
    hold?.complete();
    hold = null;
  }

  Future<Map> handle(String method, Map<String, dynamic> args) async {
    final side = args['slot'] as String;
    if (method == 'djDeckTempo') {
      writes.add((side, args.remove('speed') as double));
      final result = status;
      await hold?.future;
      return {
        ...args,
        if (result == 'stale') 'generation': -1,
        'status': result == 'stale' ? 'pending' : result
      };
    }
    return {
      ...args,
      'status': 'sample',
      'sourceRateHz': 48000,
      'sourceFrames': side == deny ? 95999 : 96000,
      'sourceFrame': frames[side],
      'baseRate': bases[side],
      'rate': rates[side],
      'minSpeed': .84,
      'maxSpeed': 1.16,
    };
  }

  Future<void> exercise(
      WidgetTester tester,
      _Mp3Case mode,
      Completer<void> firstB,
      Completer<void> returned,
      DesktopQueueDjVisit visit,
      String? replacement) async {
    Finder button(String side) => _rk('queue_dj_match_bpm_$side');
    VoidCallback? action(String side) =>
        tester.widget<OutlinedButton>(button(side)).onPressed;
    String bpm(String side) =>
        tester.widget<Text>(_rk('queue_dj_live_bpm_$side')).data!;
    bool ready() => action('A') != null && action('B') != null;
    void disabled() {
      expect(action('A'), isNull);
      expect(action('B'), isNull);
    }

    Future<void> tick() async {
      await tester.pump(const Duration(milliseconds: 35));
      await tester.pump();
    }

    await tick();
    expect((bpm('A'), bpm('B')), ('120.0', '111.1'));
    disabled(); // Display metadata alone is not timing authority.
    firstB.complete();
    await _routeUntil(tester, () => returned.isCompleted);
    await _routeFrames(tester);
    if (mode != _Mp3Case.timingMatchBpm) {
      expect(
          _rk('queue_dj_beat_notches_B'),
          mode == _Mp3Case.timingMatchWrongBytes
              ? findsNothing
              : findsOneWidget);
      disabled();
      await tester.tap(button('B'));
      expect(writes, isEmpty);
      return;
    }
    await _routeUntil(tester, ready);
    final buttonA = tester.widget(button('A'));
    frames['A'] = 18240;
    await tick();
    expect(tester.widget(button('A')), same(buttonA));
    frames['A'] = 80000;
    await tick();
    disabled();
    frames['A'] = 18000;
    await tick();
    for (final size in [const Size(1280, 740), const Size(1440, 900)]) {
      tester.view.physicalSize = size;
      await _routeFrames(tester);
      expect(find.text('Match BPM').hitTestable(), findsNWidgets(2));
      await _routeCapture(tester, 'match-bpm-${size.width.toInt()}');
    }
    for (final side in ['A', 'B']) {
      final oldA = action('A')!, oldB = action('B')!;
      deny = side;
      await tick();
      disabled();
      oldA();
      oldB();
      expect(writes, isEmpty);
      deny = null;
      await tick();
      expect(ready(), true);
    }
    // Neither half-time substitution nor clamping can answer this request.
    rates['A'] = 1.16;
    rates['B'] = .84;
    await tick();
    disabled();
    expect(writes, isEmpty);
    rates['A'] = .97;
    rates['B'] = 1.04;
    await tick();
    for (final side in ['A', 'B']) {
      final staleA = action('A')!, staleB = action('B')!;
      rates[side] = rates[side]! + .01;
      await tick();
      staleA();
      staleB();
      expect(writes, isEmpty);
    }
    for (final (target, peer, targetBpm, peerBpm) in [
      ('A', 'B', 120.0, 111.11),
      ('B', 'A', 111.11, 120.0),
    ]) {
      final prior = bpm(target), reference = bpm(peer);
      final expected = peerBpm * rates[peer]! / targetBpm;
      final count = writes.length;
      final before = visit
          .waveformSource(peer == 'B' ? DesktopDjSlot.b : DesktopDjSlot.a)!;
      hold = Completer<void>();
      await tester.tap(button(target));
      await tick();
      expect(writes.skip(count), [(target, expected)]);
      expect(bpm(target), prior);
      frames[peer] = 21000;
      await tick();
      expect(tester.widget<Text>(_rk('queue_dj_elapsed_$peer')).data, '0:00.4');
      expect(bpm(peer), reference);
      release();
      await tick();
      expect(bpm(target), prior, reason: 'submission is not a rate ACK');
      bases[target] = expected;
      await tick();
      expect(bpm(target), prior, reason: 'the renderer can still be ramping');
      rates[target] = expected;
      await tick();
      expect(bpm(target), reference);
      expect(visit.waveformSource(before.key.slot)?.key, before.key);
      expect(visit.aPlaying && visit.bPlaying, true);
      rates[target] = bases[target] = 1.0;
      await tick();
      expect(writes.length, count + 1, reason: 'no follow after a rate change');
    }
    // A held manual fader is pointer intent, not the reference rate.
    final slider = _rk('queue_dj_tempo_slider_B');
    final rect = tester.getRect(slider);
    status = 'refused';
    hold = Completer<void>();
    final gesture = await tester.startGesture(rect.center);
    await gesture.moveTo(Offset(rect.center.dx, rect.bottom + 2));
    await gesture.up();
    await tick();
    expect(tester.widget<Slider>(slider).value, 1.16);
    expect(bpm('B'), '111.1');
    await tester.tap(button('A'));
    await tick();
    expect(writes.skip(2), [('B', 1.16), ('A', 111.11 / 120)]);
    disabled();
    release();
    await tick();
    expect(tester.widget<Slider>(slider).value, 1.0);
    status = 'stale';
    await tester.tap(button('B'));
    await tick();
    await tick();
    expect(writes.length, 5, reason: 'wrong-generation pending cannot retry');
    status = 'pending';
    await tester.tap(button('A'));
    await tester.pump();
    status = 'submitted';
    await tick();
    await tick();
    expect(writes.skip(5), [('A', 111.11 / 120), ('A', 111.11 / 120)]);
    expect(bpm('A'), '120.0');
    // A fresh accepted rate on either deck retires a pending retry.
    for (final side in ['A', 'B']) {
      hold = Completer<void>();
      status = 'pending';
      final count = writes.length;
      await tester.tap(button('B'));
      await tick();
      rates[side] = 1.01;
      await tick();
      release();
      await tick();
      await tick();
      expect(writes.length, count + 1);
      rates[side] = 1;
      await tick();
    }
    // Do not race a manual tempo retry with a Match on the same deck.
    final beforeFine = writes.length;
    final priorMatch = action('A')!;
    hold = Completer<void>();
    status = 'pending';
    await tester.tap(_rk('queue_dj_tempo_increase_A'));
    await tick();
    expect(action('A'), isNull);
    expect(action('B'), isNotNull);
    priorMatch();
    expect(writes.skip(beforeFine), [('A', 1.001)]);
    status = 'refused';
    release();
    await tick();
    await tick();
    expect(writes.skip(beforeFine), [('A', 1.001), ('A', 1.001)]);
    expect(ready(), true);

    // A manual step also retires a held Match before it can retry.
    hold = Completer<void>();
    status = 'pending';
    await tester.tap(button('A'));
    await tick();
    status = 'refused';
    await tester.tap(_rk('queue_dj_tempo_decrease_A'));
    await tick();
    release();
    await tick();
    await tick();
    expect(writes.skip(beforeFine + 2), [('A', 111.11 / 120), ('A', .999)]);
    final oldA = action('A')!, oldB = action('B')!;
    final beforeReplacement = writes.length;
    final key = visit.waveformSource(DesktopDjSlot.b)!.key;
    hold = Completer<void>();
    status = 'pending';
    await tester.tap(button('A'));
    await tick();
    expect(writes.length, beforeReplacement + 1);
    for (final (side, verb, settles) in [
      ('A', 'Pause', 'Play'),
      ('A', 'Play', 'Pause'),
      ('B', 'Pause', 'Play'),
    ]) {
      await tester
          .runAsync(() => tester.tap(find.byTooltip('$verb Deck $side')));
      await _routeUntil(tester,
          () => find.byTooltip('$settles Deck $side').evaluate().isNotEmpty);
    }
    await tester
        .runAsync(() => tester.tap(_rk('queue_dj_load_B_$replacement')));
    await _routeUntil(
        tester,
        () =>
            _rk('queue_dj_assignment_B_$replacement').evaluate().isNotEmpty &&
            ready());
    expect(visit.waveformSource(DesktopDjSlot.b)?.key, isNot(key));
    oldA();
    oldB();
    release();
    await tick();
    await tick();
    expect(writes.length, beforeReplacement + 1);
    status = 'refused';
    await tester.tap(button('B'));
    await tick();
    expect(writes.last, ('B', 120 / 111.11));
    expect(writes.length, beforeReplacement + 2);
    expect((bpm('A'), bpm('B')), ('120.0', '111.1'));
  }
}
