part of 'signed_queue_core_test.dart';

void _pairCases(TestWidgetsFlutterBinding binding) {
  test('retired mixer caller keeps the exact pair ACK for a fresh Continue',
      () async {
    int? acknowledged, cutoff;
    final p = await _PairFixture.create(binding, 'b', wrap: (wire, call) async {
      if (call.method == 'primaryContinue') {
        final args = Map<String, Object?>.from(call.arguments as Map);
        cutoff = args.remove('crossfaderSequence') as int?;
        // The older, exact Runner tape predates this optional receipt fence.
        return wire.handle(MethodCall(call.method, args));
      }
      final reply = await wire.handle(call);
      if (call.method == 'activate') {
        return {...(reply as Map), 'flx4NativeCrossfaderVersion': 1};
      }
      if (call.method == 'mixerObserve' &&
          (reply as Map)['status'] == 'applied') {
        acknowledged = reply['sequence'] as int;
      }
      return reply;
    });
    final peer = await p.load();
    await p.duplex(peer);
    final held = p.wire.hold('mixerObserve', status: 'applied');
    var oldCaller = true;
    final oldWrite = p.f.state
        .setSignedQueueCrossfader(null, peer, 1, routeCurrent: () => oldCaller);
    try {
      await held.waitUntilEntered();
      oldCaller = false; // Retire just the issuing view, not the native pair.
    } finally {
      held.release.complete();
    }
    expect(await oldWrite, false, reason: 'the old caller cannot publish');
    expect(acknowledged, isPositive);
    expect(await p.continueWith(peer), true);
    expect(cutoff, acknowledged,
        reason: 'the still-current native pair owns the consumed ACK');
    expect(p.wire.count('mixerSubmit'), 1);
    expect(p.wire.count('primaryContinue'), 1);
  });

  test('Deck B Play and Pause retry pending with the original wire key',
      () async {
    final p = await _PairFixture.create(binding, 'rate');
    final peer = await p.load();
    p.wire.pendingPlayback.addAll(['deckBPlay', 'deckBPause']);
    await p.duplex(peer, resumePeer: false);
    for (final method in ['deckBPlay', 'deckBPause']) {
      final requests = p.wire.playbackRequests[method]!;
      expect(requests, hasLength(2));
      expect(requests.last, requests.first);
    }
    expect(peer.playing, false);
    expect(p.f.state.isPlaying, true);
    expect(await peer.setPlaying(true), true);
    expect(await p.mix(peer, 1), true);
    expect(await p.continueWith(peer), true);
  });

  test('real occupied B cutoff uses B decoded 24 kHz, not A 48 kHz', () async {
    final p = await _PairFixture.create(binding, 'rate');
    final peer = await p.load();
    await p.duplex(peer);
    expect(await p.mix(peer, 1), true);
    expect(await p.continueWith(peer), true);
    expect(p.f.state.currentIndex, 1);
    expect(p.f.state.position.inMilliseconds, 12);
    expect(p.f.plays.last, (source: p.peerFile.uri, at: 12));
  });

  test(
      'held B READY after route retirement cannot publish or release pins early',
      () async {
    final p = await _PairFixture.create(binding, 'stale');
    final ready = p.wire.hold('deckBObserve', status: 'cursor');
    final loading = p.f.state.loadSignedQueuePeer(
        p.f.state.snapshot.cues[1].queueItemId,
        routeCurrent: _PairFixture.route,
        selectionCurrent: _PairFixture.route);
    late Future<void> leaving;
    try {
      await ready.waitUntilEntered();
      expect(p.f.state.signedQueueDeckHostReady, true);
      expect(p.f.state.currentIndex, 0);
      expect(p.wire.count('deckBPlay') + p.wire.count('close'), 0);
      expect((await p.f.cache.clear()).deferredFiles, 2);
      expect(p.f.old.existsSync() && p.peerFile.existsSync(), true);
      leaving = p.f.state.returnToLegacyQueueBackend();
    } finally {
      ready.release.complete();
    }
    expect(await loading, isNull);
    await leaving;
    expect(p.wire.count('close'), 1);
    expect(p.f.old.existsSync() || p.peerFile.existsSync(), false);
    expect(p.f.plays, hasLength(1));
  });

  test(
      'receiving negative: newer frontier cannot make an older mixer ACK current',
      () async {
    final p = await _PairFixture.create(binding, 'stale');
    final peer = await p.load();
    await p.duplex(peer);
    p.wire.mutateMixer = true;
    expect(await p.mix(peer, 1), false);
    expect(await p.continueWith(peer), false);
    expect(await p.mix(peer, 0), false);
    expect(p.wire.count('mixerSubmit'), 1);
    expect(p.wire.count('primaryContinue') + p.wire.count('close'), 0);
    await p.f.state.returnToLegacyQueueBackend();
    expect(p.wire.count('close'), 1);
  });
  for (final direction in ['a', 'b']) {
    test('real occupied Continue selects $direction after one held drain',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final persistence = QueuePersistenceStore(prefs: Future.value(prefs));
      final p = await _PairFixture.create(binding, direction,
          persistence: persistence);
      final peer = await p.load();
      expect(
          await p.f.state
              .continueQueueFromDj(null, routeCurrent: _PairFixture.route),
          false);
      expect(p.wire.count('primaryVacancy'), 0);
      await p.duplex(peer);
      final mix = p.wire.hold('mixerObserve', status: 'applied');
      final mixing = p.mix(peer, direction == 'a' ? 0 : 1);
      try {
        await mix.waitUntilEntered();
        expect(await p.continueWith(peer), false);
        expect(p.wire.count('primaryContinue'), 0);
      } finally {
        mix.release.complete();
      }
      expect(await mixing, true);
      expect(p.wire.count('mixerSubmit'), 1);
      expect(p.wire.count('mixerObserve'), 2); // pending then exact APPLIED
      final close = p.wire.hold('primaryContinue');
      final returning = p.continueWith(peer);
      try {
        await close.waitUntilEntered();
        expect(p.f.state.currentIndex, 0);
        expect(p.f.plays, [(source: p.f.old.uri, at: 0)]);
        expect(await peer.setPlaying(false), false);
        expect(await p.continueWith(peer), false);
        expect(p.wire.count('park') + p.wire.count('close'), 0);
      } finally {
        close.release.complete();
      }
      expect(await returning, true);
      final index = direction == 'a' ? 0 : 1;
      final cursor = direction == 'a' ? 13 : 12;
      final source = direction == 'a' ? p.f.old.uri : p.peerFile.uri;
      expect(p.f.state.currentIndex, index);
      expect(p.f.state.snapshot.currentCueId,
          p.f.state.snapshot.cues[index].cueId);
      expect(p.f.state.position.inMilliseconds, cursor);
      expect(p.f.state.timelinePositionMs, index == 0 ? cursor : 2000 + cursor);
      expect(p.f.plays,
          [(source: p.f.old.uri, at: 0), (source: source, at: cursor)]);
      expect(p.wire.count('primaryContinue'), 1);
      expect(p.wire.count('primaryContinueVacant'), 0);
      expect(p.f.state.signedQueueTransportInUse, false);

      if (direction == 'b') {
        await p.f.state.pause();
        // Read back the existing ordinary checkpoint, then exercise a fresh
        // playback owner through restore; no DJ reopen or auto-play is legal.
        QueueSnapshot saved = await persistence.load();
        for (var attempts = 0;
            saved.positionMs != cursor && attempts < 30;
            attempts++) {
          await Future<void>.delayed(const Duration(milliseconds: 75));
          saved = await persistence.load();
        }
        expect(saved.currentIndex, index);
        expect(saved.positionMs, cursor);
        final reopenedPlays = <_Played>[];
        final reopenedClock =
            DefaultTimelineClock(now: () => DateTime.utc(2026));
        final reopenedEngine = PlaybackEngine.withClock(
            clock: reopenedClock, voiceFactory: () => _Voice(reopenedPlays));
        final reopened = PlaybackState(reopenedEngine,
            cacheManager: p.f.cache,
            persistence: QueuePersistenceStore(prefs: Future.value(prefs)),
            localResolver: p.f.paths,
            signedAudioUrlService: SignedAudioUrlService.withRequester(
                (_) async => throw StateError('No remote')));
        addTearDown(() async {
          reopened.dispose();
          await reopenedEngine.dispose();
          await reopenedClock.dispose();
        });
        final calls = p.wire.calls.length;
        await reopened.restore();
        expect(reopened.currentIndex, index);
        expect(reopened.snapshot.currentCueId, p.f.state.snapshot.currentCueId);
        expect(reopened.position.inMilliseconds, cursor);
        expect(reopened.isPlaying, false);
        expect(reopenedPlays, isEmpty);
        expect(p.wire.calls, hasLength(calls));
      }
    });
  }

  test(
      'real mixed paired drain cannot choose either track; both pins survive held close',
      () async {
    final p = await _PairFixture.create(binding, 'mixed');
    final peer = await p.load();
    await p.duplex(peer);
    expect(await p.mix(peer, 0.5), true);
    final close = p.wire.hold('primaryContinue');
    final returning = p.continueWith(peer);
    try {
      await close.waitUntilEntered();
      expect((await p.f.cache.clear()).deferredFiles, 2);
      expect(p.f.old.existsSync() && p.peerFile.existsSync(), true);
      expect(p.f.plays, hasLength(1));
    } finally {
      close.release.complete();
    }
    expect(await returning, false);
    expect(p.f.state.signedQueueTransportInUse, false);
    expect(p.f.old.existsSync() || p.peerFile.existsSync(), false);
    expect(p.f.state.currentIndex, 0);
    expect(p.f.plays, hasLength(1));
    expect(p.wire.count('primaryContinue'), 1);
    expect(p.wire.count('close') + p.wire.count('park'), 0);
  });

  test(
      'real stale pair refusal does not retry or unpin before explicit cleanup',
      () async {
    final p = await _PairFixture.create(binding, 'stale');
    final peer = await p.load();
    await p.duplex(peer);
    expect(await p.mix(peer, 1), true);
    expect(await p.continueWith(peer), false);
    expect(p.f.state.signedQueueTransportInUse, true);
    expect(p.wire.count('primaryContinue'), 1);
    expect(p.wire.count('close') + p.wire.count('park'), 0);
    expect((await p.f.cache.clear()).deferredFiles, 2);
    expect(p.f.old.existsSync() && p.peerFile.existsSync(), true);
    await p.f.state.returnToLegacyQueueBackend();
    expect(p.wire.count('close'), 1);
    expect(p.f.old.existsSync() || p.peerFile.existsSync(), false);
    expect(p.f.plays, hasLength(1));
  });

  test(
      'same-source B ABA drains the old assignment before READY and refuses its old ticket',
      () async {
    final p = await _PairFixture.create(binding, 'replace');
    final first = await p.load();
    await p.duplex(first, resumePeer: false);
    final detach = p.wire.hold('deckBObserve', status: 'drained');
    final replacing = p.load(index: 2);
    try {
      await detach.waitUntilEntered();
      expect(p.wire.count('deckBStage'), 1);
      expect(first.isCurrent, false);
      expect(await p.continueWith(first), false);
      expect(p.wire.count('primaryContinue'), 0);
      expect(p.f.old.existsSync() && p.peerFile.existsSync(), true);
    } finally {
      detach.release.complete();
    }
    final second = await replacing;
    expect(first.occurrenceId, isNot(second.occurrenceId));
    expect(await first.setPlaying(true), false);
    expect(await p.mix(first, 1), false);
    expect(await p.continueWith(first), false);
    expect(p.wire.count('deckBPlay'), 1);
    expect(await second.setPlaying(true), true);
    expect(await p.mix(second, 1), true);
    expect(await p.continueWith(second), true);
    expect(p.f.state.currentIndex, 2);
    expect(p.f.state.position.inMilliseconds, 12);
    expect(p.wire.count('deckBDetach'), 1);
    expect(p.wire.count('primaryContinue'), 1);
    expect(p.wire.count('close') + p.wire.count('park'), 0);
  });

  for (final edge in ['account', 'Queue', 'route']) {
    test('held pair response cannot resume across $edge retirement', () async {
      final p = await _PairFixture.create(binding, 'b');
      final peer = await p.load();
      await p.duplex(peer);
      expect(await p.mix(peer, 1), true);
      final close = p.wire.hold('primaryContinue');
      final returning = p.continueWith(peer);
      Future<void>? next;
      try {
        await close.waitUntilEntered();
        switch (edge) {
          case 'account':
            next = p.f.state.retireAccount();
          case 'Queue':
            next = p.f.state.playQueue([_Fixture.oldTrack]);
          case 'route':
            next = p.f.state.returnToLegacyQueueBackend();
          // The original callback still says true: actual route retirement
          // must invalidate it at admission, not at the next frame.
        }
      } finally {
        close.release.complete();
      }
      expect(await returning, false);
      await next;
      expect(p.f.plays.where((play) => play.source == p.peerFile.uri), isEmpty);
      expect(p.f.plays, hasLength(edge == 'Queue' ? 2 : 1));
      expect(p.wire.count('primaryContinue'), 1);
      expect(p.wire.count('close') + p.wire.count('park'), 0);
    });
  }

  test('held pair read cannot enter close after route retirement', () async {
    final p = await _PairFixture.create(binding, 'stale');
    final peer = await p.load();
    await p.duplex(peer);
    expect(await p.mix(peer, 1), true);
    final read = p.wire.hold('primarySnapshot');
    final returning = p.continueWith(peer);
    late Future<void> leaving;
    try {
      await read.waitUntilEntered();
      leaving = p.f.state.returnToLegacyQueueBackend();
    } finally {
      read.release.complete();
    }
    expect(await returning, false);
    await leaving;
    expect(p.wire.count('primaryContinue'), 0);
    expect(p.wire.count('close'), 1);
    expect(p.f.plays, hasLength(1));
  });

  for (final field in [
    'generation',
    'sourceRateHz',
    'traversalRevision',
    'outputEpoch',
    'structuralSequence'
  ]) {
    test('receiving negative: terminal $field must bind to the original pair',
        () async {
      final p = await _PairFixture.create(binding, 'b');
      final peer = await p.load();
      await p.duplex(peer);
      expect(await p.mix(peer, 1), true);
      p.wire.mutateTerminal = field;
      expect(await p.continueWith(peer), false);
      expect(p.wire.count('primaryContinue'), 1);
      expect(p.wire.count('close'), 0);
      expect(p.f.state.signedQueueTransportInUse, false);
      expect(p.f.plays, hasLength(1));
    });
  }
}

final class _PairFixture {
  _PairFixture(this.f, this.peerFile, this.wire);

  final _Fixture f;
  final File peerFile;
  final _PairWire wire;
  static bool route() => true;

  static Future<_PairFixture> create(
      TestWidgetsFlutterBinding binding, String mode,
      {QueuePersistenceStore? persistence,
      bool activate = true,
      RadioRequestFixture? radio,
      bool withDjBpm = false,
      LocalAudioArtifactResolver? explicitDownloads,
      SecureStorage? playedAuth,
      AudioArtifactDownloader? downloader,
      Future<Object?> Function(_PairWire wire, MethodCall call)? wrap}) async {
    final f = await _Fixture.create(binding,
        persistence: persistence,
        radio: radio,
        playedAuth: playedAuth,
        djSourceBpm: withDjBpm ? 120 : null,
        explicitDownloads: explicitDownloads,
        downloader: downloader);
    final peer =
        mode == 'rate' ? f.replacement : File('${f.old.parent.path}/b.wav');
    if (mode != 'rate') {
      await peer.writeAsBytes(_wave(96000, 48000, -7100, 7000, 101, 83,
          '42220ae3ad6a7f94358f3a27bd1ae4d9a0bed24d6ae37f14228b30f8e745a97f'));
    }
    f.paths.fallback = peer.path;
    final clicked = {
      'id': 27,
      'title': 'Clicked',
      if (playedAuth != null) 'artist': 'Mira Vale',
      'duration': mode == 'rate' ? 6 : 2,
      if (withDjBpm) ...{
        'analysis_status': 'complete',
        'analysis_summary': {
          'bpm': {'value': 100.0}
        },
      },
    };
    await f.state.enqueue(clicked);
    await f.state.enqueue({...clicked, 'title': 'Sibling'});
    final cues = f.state.snapshot.cues;
    expect(cues[1].trackId, cues[2].trackId);
    expect(cues[1].queueItemId, isNot(cues[2].queueItemId));
    await f.store.upsertEntry(f.entry(peer, trackId: 27));
    final wire = _PairWire(mode, f.wire, discoverStrips: !activate);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
        _channel, wrap == null ? wire.handle : (call) => wrap(wire, call));
    if (activate) {
      expect(await f.activate(), true);
    } else if (_enabled) {
      await f.seedRecordedGeneration();
    }
    return _PairFixture(f, peer, wire);
  }

  Future<MacosSignedQueueDeckB> load({int index = 1}) async {
    final target = f.state.snapshot.cues[index];
    final ticket = await f.state.loadSignedQueuePeer(target.queueItemId,
        routeCurrent: route, selectionCurrent: route);
    expect(ticket, isNotNull);
    expect(ticket!.queueItemId, target.queueItemId);
    expect(ticket.occurrenceId, target.cueId);
    expect(ticket.playing, false);
    expect(ticket.positionMs, 0);
    expect(f.state.currentIndex, 0);
    expect(wire.count('park') + wire.count('close'), 0);
    return ticket;
  }

  Future<void> duplex(MacosSignedQueueDeckB peer,
      {bool resumePeer = true}) async {
    expect(await peer.setPlaying(true), true);
    expect(
        await f.state
            .setSignedQueuePrimaryPlaying(null, false, routeCurrent: route),
        true);
    expect(peer.playing, true);
    expect(
        await f.state
            .setSignedQueuePrimaryPlaying(null, true, routeCurrent: route),
        true);
    expect(await peer.setPlaying(false), true);
    expect(f.state.isPlaying, true);
    if (resumePeer) expect(await peer.setPlaying(true), true);
    expect(wire.count('park') + wire.count('close'), 0);
  }

  Future<bool> mix(MacosSignedQueueDeckB peer, double value) =>
      f.state.setSignedQueueCrossfader(null, peer, value, routeCurrent: route);

  Future<bool> continueWith(MacosSignedQueueDeckB peer) =>
      f.state.continueQueueFromDj(null, peer: peer, routeCurrent: route);
}

final class _PairWire {
  _PairWire(this.mode, this.core, {this.discoverStrips = false})
      : rows = (jsonDecode(signedQueuePairRunnerReplies)
            as Map<String, dynamic>)[mode] {
    // Omit fixture-only reads (PCM anchors) but preserve every invoked Runner
    // reply. Tests compare the complete requests with the captured requests.
    for (final entry in rows.entries) {
      final method = entry.value['method'] as String;
      (indices[method] ??= []).add(int.parse(entry.key));
    }
  }
  final String mode;
  final _Wire core;
  final bool discoverStrips;
  final Map<String, dynamic> rows;
  final indices = <String, List<int>>{};
  final calls = <String>[];
  final pendingPlayback = <String>{};
  final playbackRequests = <String, List<Map<String, dynamic>>>{};
  Map<String, dynamic>? _peerCursor;
  Map<String, dynamic>? _stripRead;
  int count(String method) => calls.where((m) => m == method).length;
  int _aState = 2;
  _Hold? _hold;
  _Hold? _routeHold;

  void releaseRouteHold() {
    final hold = _routeHold;
    if (hold != null && !hold.release.isCompleted) hold.release.complete();
  }

  String? mutateTerminal;
  bool mutateMixer = false;

  _Hold hold(String method, {String? status}) =>
      _routeHold = _hold = _Hold(method, status);

  Map<String, dynamic> _reply(Map record) {
    final reply =
        jsonDecode(jsonEncode(record['reply'])) as Map<String, dynamic>;
    for (final keys in (record['replyDoubles'] as List).cast<List>()) {
      var container = reply;
      for (final key in keys.take(keys.length - 1)) {
        container = container[key] as Map<String, dynamic>;
      }
      container[keys.last] = (container[keys.last] as num).toDouble();
    }
    _wholeQueueFixtureExtents(reply);
    return reply;
  }

  Future<Object?> handle(MethodCall call) async {
    final args = Map<String, dynamic>.from(call.arguments as Map);
    if (call.method == 'prepare' && (args['generation'] as int) < 5) {
      return core
          .handle(call); // The vacant fixture's unadmitted generation setup.
    }
    calls.add(call.method);
    if (call.method == 'mixerState' && _stripRead != null) {
      final a = (rows['1']['reply'] as Map).cast<String, dynamic>();
      final b = _stripRead!;
      _stripRead = null;
      expectSync(args, {'token': a['token']});
      // These new read-only calls were not in the historical crossfader tape.
      // Project only its admitted assignments; never consume a recorded mix.
      return _stripDiscovery(a, b);
    }
    if (call.method == 'snapshot') {
      // Both Runner endpoints project the same lease.lastSnapshot. Anchor its
      // passive cadence to the last actual A observation in the replay.
      return _reply(rows['$_aState'] as Map);
    }
    final list = indices[call.method];
    if (list == null || list.isEmpty) {
      fail('Unrecorded signed call: ${call.method} ($mode)');
    }
    final index = list.first;
    final row = rows['$index'] as Map;
    final request = Map<String, dynamic>.from(row['request'] as Map);
    final playback = call.method == 'deckBPlay' || call.method == 'deckBPause';
    if (playback) {
      // The historical recording was unkeyed. Use its last accepted cursor
      // to assert the two new request fields without rewriting the recording.
      final captured = _peerCursor!;
      request['outputEpoch'] = captured['outputEpoch'];
      request['traversalRevision'] = captured['traversalRevision'];
    }
    if (args['path'] case final String path) {
      args['path'] = path.split('/').last;
    }
    if (call.method == 'primaryContinue' && mode == 'stale') {
      // Deliberate stale-key delivery at the producer boundary. The actual
      // Runner refusal is replayed; the consumer must not reissue the command.
      expectSync(args['peerGeneration'], 6);
      args['peerGeneration'] = 7;
    }
    expectCapturedPrepareKey(call.method, args);
    expectSync(args, request, reason: '$mode:$index ${call.method}');
    if (playback) {
      (playbackRequests[call.method] ??= []).add(args);
      if (pendingPlayback.remove(call.method)) {
        return {...(row['reply'] as Map)}
          ..remove('sequence')
          ..['status'] = 'pending';
      }
    }
    list.removeAt(0);
    final hold = _hold;
    if (hold != null &&
        hold.method == call.method &&
        (hold.status == null ||
            (row['reply'] as Map)['status'] == hold.status)) {
      _hold = null;
      hold.entered.complete();
      await hold.release.future;
    }
    if (row['errorCode'] case final String error) {
      throw PlatformException(code: error, details: row['errorDetails']);
    }
    if (call.method == 'primaryPause' || call.method == 'primaryPlay') {
      _aState = index;
    }
    final reply = _reply(row);
    if (discoverStrips && call.method == 'activate') _stripRead = {};
    if (call.method == 'deckBObserve' && reply['status'] == 'cursor') {
      if (discoverStrips &&
          reply['ready'] == true &&
          _peerCursor?['generation'] != reply['generation']) {
        _stripRead = reply;
      }
      _peerCursor = reply;
    }
    if (mutateMixer &&
        call.method == 'mixerObserve' &&
        reply['status'] == 'applied') {
      reply['structuralSequence'] = (reply['structuralSequence'] as int) + 1;
      reply['sequence'] = (reply['sequence'] as int) - 1;
    }
    if (call.method == 'primaryContinue' && mutateTerminal != null) {
      final terminal = reply['terminal'] as Map;
      final field = mutateTerminal!;
      final scope =
          terminal.containsKey(field) ? terminal : terminal['slotB'] as Map;
      scope[field] = (scope[field] as int) + 1;
    }
    return reply;
  }
}

final class _Hold {
  _Hold(this.method, this.status);
  final String method;
  final String? status;
  final entered = Completer<void>(), release = Completer<void>();
  Future<void> waitUntilEntered() =>
      entered.future.timeout(const Duration(seconds: 4));
}
