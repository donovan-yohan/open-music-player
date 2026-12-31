part of 'signed_queue_core_test.dart';

// Transport JSON is private process plumbing; do not export media, tokens or wire.
void _qualifiedReturnCases(TestWidgetsFlutterBinding binding) {
  final env = Platform.environment, probe = env['SOUNDQ_STEM_PROBE'];
  if (!_enabled || probe == null) return;
  // Optional, separately sealed real-worker publications and their freshly
  // decoded PCM oracle. Never promote the historical injected pair in place.
  final learned = env['SOUNDQ_LEARNED_STEM_PAIR'];
  if (learned != null && learned.isNotEmpty) {
    _mountedReturnCase(
        binding,
        probe,
        {
          ...env,
          'SOUNDQ_STEM_PAIR': learned,
          'SOUNDQ_STEM_OUTPUT': '$learned/oracle',
        },
        'learned master');
  }
  for (final mode in [
    'normal',
    'master',
    'playlist journey',
    'vacant Continue',
    'paired Continue',
    'vacant Continue token clear',
    'vacant Continue exit',
    'cold MP3',
    'mixed',
    'cancel',
    'swapped',
    'reassigned',
    'refused',
    'unavailable',
    'unsupported',
    'unpinned',
    'sealed-version',
    'missing-version',
    'wrong-version',
    'account'
  ]) {
    _mountedReturnCase(binding, probe, env, mode);
  }
}

void _mountedReturnCase(TestWidgetsFlutterBinding binding, String probe,
    Map<String, String> env, String mode) {
  final journey = mode == 'playlist journey';
  final mp3 = mode == 'cold MP3';
  final continueTest = mode.contains('Continue');
  final pairedContinue = mode == 'paired Continue';
  final playlist = journey || mp3;
  final masterOnly = mode == 'master' ||
      mode == 'learned master' ||
      journey ||
      mp3 ||
      continueTest;
  final discoveryOnly = mode == 'reassigned';
  final dryOnly = [
    'refused',
    'unavailable',
    'unsupported',
    'unpinned',
    'sealed-version',
    'missing-version',
    'wrong-version'
  ].contains(mode);
  testWidgets('mounted dual-deck estimated stem callback: $mode',
      (tester) async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final root = env['SOUNDQ_STEM_PAIR']!, lib = env['SOUNDQ_STEM_LIBRARY']!;
    final rows =
        jsonDecode(File('$root/route-bindings.json').readAsStringSync());
    final sides = {'A', 'B'};
    int id(String s) => rows[s]['track_id'] as int;
    final encoded =
        mp3 ? File('test/fixtures/queue-cache-a.mp3').readAsBytesSync() : null;
    final url = Uri.parse('https://objects.invalid/private.mp3');
    final radio = journey ? RadioRequestFixture() : null;
    var now = DateTime.utc(2026);
    if (playlist) {
      final previous = HttpOverrides.current;
      HttpOverrides.global =
          PlaylistFixtureHttp(empty: false, name: 'Sealed pair', tracks: {
        for (final s in mp3 ? {'A'} : sides)
          id(s): (title: 'private $s', durationMs: mp3 ? 2000 : 3000),
      });
      addTearDown(() => HttpOverrides.global = previous);
      FlutterSecureStorage.setMockInitialValues({});
    }
    final secure = SecureStorage(tokenStorage: MemoryTokens());
    final peer =
        (await tester.runAsync(() => _stemPeer(secure, mode, pair: root)))!;
    final api = peer.api;
    final f = (await tester.runAsync(() async {
      final f = await _Fixture.create(binding,
          startPlaying: false,
          radio: radio,
          now: () => now,
          signedUrls: encoded == null
              ? null
              : SignedAudioUrlService(ApiClient(
                  storage: secure,
                  dio: mockQueueDio((request) async {
                    expectSync(request.url.path, '/api/v1/playback/urls');
                    expectSync(jsonDecode(request.body)['trackIds'], [id('A')]);
                    return http.Response(
                        jsonEncode({
                          'urls': [
                            {
                              'trackId': id('A'),
                              'url': url.toString(),
                              'expiresAt': DateTime.now()
                                  .toUtc()
                                  .add(const Duration(minutes: 5))
                                  .toIso8601String(),
                              'etag': md5.convert(encoded).toString(),
                              'sizeBytes': encoded.length,
                              'contentType': 'audio/mpeg'
                            }
                          ]
                        }),
                        200);
                  }))),
          downloader: encoded == null
              ? null
              : (requested, path, {cancelToken, onProgress}) async {
                  expectSync(requested.toString(), url.toString());
                  await File(path).writeAsBytes(encoded);
                });
      if (journey) {
        f.paths.overrides.addAll({90: null, 91: null});
        f.state.setEndOfQueueMode(EndOfQueueMode.similarRadio);
      }
      if (mp3) {
        f.paths.overrides[id('A')] = null;
        return f;
      }
      for (final s in sides) {
        final file = s == 'A' ? f.old : f.replacement;
        await File('$root/$s/source.wav').copy(file.path);
        if (mode == 'unsupported') {
          // Same samples, a legitimate ancillary RIFF chunk: not the
          // canonical measured 44-byte original format.
          final data = await file.readAsBytes();
          final out = Uint8List(data.length + 8)
            ..setRange(0, 36, data)
            ..setRange(36, 40, ascii.encode('JUNK'))
            ..setRange(44, data.length + 8, data, 36);
          ByteData.sublistView(out).setUint32(4, out.length - 8, Endian.little);
          await file.writeAsBytes(out);
        }
        f.paths.overrides[id(s)] = file.path;
        await f.store.upsertEntry(f.entry(file, trackId: id(s)));
      }
      if (!journey) {
        await f.state.playQueue([
          for (final s in continueTest && !pairedContinue ? {'A'} : sides)
            {
              'id': id(s),
              'title': 'private $s',
              'duration': 3,
              'duration_ms': 3000
            },
          if (discoveryOnly)
            {
              'id': id('A'),
              'title': 'another occurrence',
              'duration': 3,
              'duration_ms': 3000
            },
        ]);
      }
      return f;
    }))!;
    late Process child;
    final pending = <Completer<dynamic>>[];
    final events = <String>[];
    final errors = StringBuffer();
    await tester.runAsync(() async {
      child = await Process.start('/usr/bin/sandbox-exec', [
        '-p',
        '(version 1)(allow default)(deny network*)',
        probe,
        lib,
        root,
        env['SOUNDQ_STEM_OUTPUT']!,
        mp3
            ? '--mp3'
            : dryOnly || discoveryOnly
                ? '--discover'
                : masterOnly
                    ? '--master'
                    : '--bridge'
      ]);
      child.stderr.transform(utf8.decoder).listen(errors.write);
      child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        final data = jsonDecode(line), r = data['reply'];
        if (r['lowMidHighF32V1'] case final String encoded) {
          r['lowMidHighF32V1'] = Float32List.sublistView(base64Decode(encoded));
        }
        for (final path in data['doubles']) {
          dynamic node = r;
          for (final k in path.take(path.length - 1)) {
            node = node is List ? node[int.parse(k)] : node[k];
          }
          final k = node is List ? int.parse(path.last) : path.last;
          node[k] = (node[k] as num).toDouble();
        }
        pending.removeAt(0).complete(r);
      }, onDone: () {
        for (final c in pending) {
          c.completeError(StateError('Runner closed: $errors'));
        }
        pending.clear();
      });
    });
    Future<dynamic> send(String method, [Map args = const {}]) async {
      final c = Completer<dynamic>();
      pending.add(c);
      child.stdin.writeln(jsonEncode({'method': method, 'args': args}));
      final result = await c.future.timeout(const Duration(seconds: 8));
      if (result['fixtureError'] case final String e) {
        if (e.startsWith('missing:')) throw MissingPluginException(method);
        throw PlatformException(code: e.split(':').last);
      }
      return result;
    }

    if (mp3) {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_mp3Channel,
          (call) async {
        expectSync(call.method, 'prepare');
        final result = await send('fixturePrepareMP3', call.arguments as Map);
        return result['bytes'];
      });
      addTearDown(() => binding.defaultBinaryMessenger
          .setMockMethodCallHandler(_mp3Channel, null));
    }
    Map? returned;
    Object? activeToken;
    int? mixerPeer;
    final commands = <String>[];
    var deferNextContinue = false;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
        (call) async {
      dynamic result;
      if (continueTest) commands.add(call.method);
      if (continueTest && call.method.startsWith('primaryContinue')) {
        expectSync((call.arguments as Map)['token'], activeToken);
      }
      try {
        if (deferNextContinue && call.method.startsWith('primaryContinue')) {
          // Controlled Runner reservation reply. No park occurred; the live
          // no-HAL output still renders the next independently checked block.
          deferNextContinue = false;
          result = {
            'token': activeToken,
            'drained': false,
            'status': 'deferred'
          };
        } else {
          result = await send(call.method, (call.arguments as Map?) ?? {});
        }
      } catch (e) {
        events.add('${call.method}:$e');
        rethrow;
      }
      if (call.method == 'activate') activeToken = result['token'];
      if (pairedContinue &&
          call.method == 'mixerState' &&
          result['status'] == 'ready') {
        mixerPeer = result['slotB']?['sourceId'] as int?;
      }
      if (call.method == 'primaryContinue' ||
          call.method == 'primaryContinueVacant') {
        returned = result as Map;
      }
      events.add('${call.method}:${result['status']}');
      return result;
    });
    await _mountQueue(tester, f.state,
        api: api, location: playlist ? '/playlists/7' : '/queue');
    final toggle = _rk('queue_dj_stem_toggle');
    Future<void> tap(Finder target) async {
      await tester.runAsync(() => tester.tap(target));
    }

    Future<void> settle(bool Function() condition) async {
      try {
        await _routeUntil(tester, condition);
      } catch (_) {
        fail('Route did not settle: ${events.toSet()} ${peer.gets} $errors');
      }
    }

    try {
      if (playlist) {
        await settle(() => find
            .byKey(Key('playlist_queue_7_${id('A')}_0'))
            .evaluate()
            .isNotEmpty);
        await tap(find.widgetWithText(FilledButton, 'Play'));
        await settle(() => f.state.isPlaying);
        expect(f.state.playbackContext?.kind, PlaybackContextKind.playlist);
        expect(f.state.playbackContext?.id, '7');
        await tap(find.byTooltip('Open queue'));
        await settle(() => _rk('queue_dj_view_switch').evaluate().isNotEmpty);
      }
      await _routeFrames(tester);
      await tap(_rk('queue_dj_view_switch'));
      await _routeFrames(tester);
      await tap(_rk('queue_dj_activate'));
      await settle(() => _rk('queue_dj_dock').evaluate().isNotEmpty);
      DeckStemObservation? retainedA, previousB;
      DeckStemObservations observed() =>
          tester.element(toggle).read<DeckStemObservations>();
      if (mp3) {
        expect(tester.widget<OutlinedButton>(toggle).onPressed, isNull);
        expect(
            (await tester
                .runAsync(() => send('fixtureDiscoveryDry')))['frames'],
            97);
        expect(events.where((e) => e.startsWith('stem')), isEmpty);
        expect(peer.gets.where((e) => e.contains('/stems:')), isEmpty);
        final cont = _rk('queue_dj_continue');
        await settle(() => tester.widget<FilledButton>(cont).onPressed != null);
        final before = f.plays.length;
        await tap(cont);
        await settle(() =>
            !f.state.signedQueueTransportInUse && f.plays.length == before + 1);
        final slot = returned!['vacantTerminal']['slotA'];
        expect(slot['sourceId'], id('A'));
        expect(f.plays.last, (
          source: url,
          at: (slot['sourceFrame'] * 1000 / slot['sourceRateHz']).floor()
        ));
        debugPrint(
            'PASS cold MP3 original: 97 exact stereo frames, no stem request, '
            'vacant Continue at ${slot['sourceFrame']}/${slot['sourceRateHz']}');
        await tester.runAsync(() => send('fixtureExit'));
        return;
      }
      if (continueTest) {
        if (pairedContinue) {
          await settle(() =>
              observed().a?.call() != null && observed().b?.call() != null);
          final cue = f.state.snapshot.cues[1];
          await tap(_rk('queue_dj_load_B_${cue.queueItemId}'));
          await settle(() => _rk('queue_dj_assignment_B_${cue.queueItemId}')
              .evaluate()
              .isNotEmpty);
          await settle(() =>
              tester.widget<IconButton>(_rk('queue_dj_play_B')).onPressed !=
              null);
          await settle(() => mixerPeer == id('B'));
          final mixA = _rk('queue_dj_mix_A');
          await settle(() => tester.widget<IconButton>(mixA).onPressed != null);
          await tap(mixA);
          await settle(() =>
              find.text('Crossfader • 0% B applied').evaluate().isNotEmpty);
        }
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(() => send('fixtureStep', {'frames': 1000}));
        }
        await settle(
            () => tester.widget<OutlinedButton>(toggle).onPressed != null);
        await tester.runAsync(() => peer.withIO(() => tester.tap(toggle)));
        final bass = _rk('queue_dj_stem_a_bass');
        await settle(() =>
            events.contains('stemArm:admitted') &&
            bass.evaluate().isNotEmpty &&
            tester
                .getSemantics(bass)
                .getSemanticsData()
                .hasAction(ui.SemanticsAction.increase));
        await tap(bass);
        await settle(() => tester.getSemantics(bass).value == '0%');
        await tester.runAsync(() => send('fixtureStep', {'frames': 480}));
        Future<void> checkCut() async {
          expect(
              (await tester.runAsync(() => send(
                  'fixtureBassCut', {'paired': pairedContinue})))['frames'],
              97);
        }

        await checkCut();
        final cont = _rk('queue_dj_continue');
        final verb =
            pairedContinue ? 'primaryContinue' : 'primaryContinueVacant';
        final before = f.plays.length, start = commands.length;
        final a = f.state.snapshot.cues.first;
        deferNextContinue = true;
        await settle(() => tester.widget<FilledButton>(cont).onPressed != null);
        await tap(cont);
        await settle(() =>
            returned != null &&
            find.text('Queue did not resume').evaluate().isNotEmpty);
        expect(returned,
            {'token': activeToken, 'drained': false, 'status': 'deferred'});
        final custody = commands.skip(start).where((m) =>
            m.startsWith('primaryContinue') ||
            m == 'stemDisable' ||
            m == 'park' ||
            m == 'close');
        expect(custody, [verb]);
        expect(f.state.signedQueueDeckHostReady, isTrue);
        expect(f.plays, hasLength(before));
        expect(find.text('Original Mix'), findsOneWidget);
        expect(tester.getSemantics(bass).value, '0%');
        await checkCut();
        if (mode.endsWith('token clear') || mode.endsWith('exit')) {
          if (mode.endsWith('token clear')) {
            await tester.runAsync(() => secure.clearTokens());
            await settle(() =>
                events.contains('stemDisable:disabled') &&
                bass.evaluate().isEmpty);
            await tester.runAsync(() => f.state.returnToLegacyQueueBackend());
          } else {
            await tap(_rk('queue_dj_return_list'));
            await settle(() =>
                find.text('Return paused').evaluate().isNotEmpty &&
                events.contains('stemDisable:disabled'));
            expect(custody, [verb, 'stemDisable']);
            await tap(find.text('Return paused'));
          }
          await settle(() => !f.state.signedQueueTransportInUse);
          expect(custody, [verb, 'stemDisable', 'park', 'close']);
          expect(f.plays, hasLength(before));
        } else {
          await tap(cont);
          await settle(() =>
              !f.state.signedQueueTransportInUse &&
              f.plays.length == before + 1);
          expect(custody.take(2), [verb, verb]);
          expect(custody.where((m) => m != 'stemDisable'), [verb, verb]);
          expect(returned!['drained'], isTrue);
          final terminal =
              returned![pairedContinue ? 'terminal' : 'vacantTerminal'];
          if (pairedContinue) expect(terminal['onAir'], 'A');
          final slot = terminal['slotA'];
          expect(slot['sourceId'], id('A'));
          expect(slot['sourceFrame'], greaterThan(0));
          expect(f.state.snapshot.currentCueId, a.cueId);
          expect(f.plays.last, (
            source: f.old.uri,
            at: (slot['sourceFrame'] * 1000 / slot['sourceRateHz']).floor()
          ));
        }
        await tester.runAsync(() => send('fixtureExit'));
        return;
      }
      if (dryOnly) {
        if (mode != 'unsupported') {
          await settle(() =>
              peer.gets.where((r) => r.contains('/stems:0:')).length >= 2);
          final code = {'unavailable': 409, 'refused': 404}[mode] ?? 200;
          for (final side in sides) {
            expect(peer.gets,
                contains('/api/v1/tracks/${id(side)}/stems:0:$code'));
          }
          if (code == 200) {
            await settle(() =>
                observed().a?.call() != null && observed().b?.call() != null);
            expect(observed().a!()!.pinnedProducer, isFalse);
          }
        } else {
          await settle(() =>
              f.state.signedQueueDeckHostReady &&
              _rk('queue_dj_play_B').evaluate().isNotEmpty);
          expect(peer.gets.where((r) => r.contains('/stems:')), isEmpty);
        }
        expect(tester.widget<OutlinedButton>(toggle).onPressed, isNull);
        expect(events.where((s) => s.startsWith('stem')), isEmpty);
        expect(
            peer.gets.where((r) =>
                r.contains('/observed-members:') || r.contains('/stems:1:')),
            isEmpty);
        expect(
            (await tester
                .runAsync(() => send('fixtureDiscoveryDry')))['frames'],
            97);
        await tester.runAsync(() => f.state.returnToLegacyQueueBackend());
        await tester.runAsync(() => send('fixtureExit'));
        return;
      }
      await settle(() =>
          observed().a?.call() != null &&
          (mode == 'mixed'
              ? peer.gets.contains('/api/v1/tracks/${id("B")}/stems:0:409')
              : observed().b?.call() != null));
      final oldEnable = tester.widget<OutlinedButton>(toggle).onPressed;
      if (discoveryOnly) {
        retainedA = observed().a!;
        previousB = observed().b!;
        expect(oldEnable, isNotNull);
      }
      final cue = f.state.snapshot.cues[discoveryOnly ? 2 : 1],
          load = _rk('queue_dj_load_B_${cue.queueItemId}');
      await tap(load);
      await settle(() => _rk('queue_dj_assignment_B_${cue.queueItemId}')
          .evaluate()
          .isNotEmpty);
      if (discoveryOnly) {
        await settle(() =>
            observed().b?.call() != null &&
            !identical(previousB, observed().b));
        expect(previousB!(), isNull);
        oldEnable!();
        await _routeFrames(tester);
        final b = observed().b!;
        expect(b()!.revision, rows['A']['publication_source_revision']);
        expect(
            retainedA!()!.revision, rows['A']['publication_source_revision']);
        expect(identical(observed().a, retainedA), isTrue);
        expect(peer.gets.where((t) => t.endsWith('/${id('A')}/stems:0:200')),
            hasLength(2));
        expect(peer.gets.where((t) => t.endsWith('/${id('B')}/stems:0:200')),
            hasLength(1));
        expect(events.where((s) => s.startsWith('stem')), isEmpty);
        expect(tester.widget<OutlinedButton>(toggle).onPressed, isNotNull);
        final dry = await tester.runAsync(() => send('fixtureDiscoveryDry'));
        expect(dry['frames'], 97);
        await tester.runAsync(() => f.state.returnToLegacyQueueBackend());
        expect(retainedA(), isNull);
        expect(b(), isNull);
        await tester.runAsync(() => send('fixtureExit'));
        return;
      }
      await settle(() =>
          tester.widget<IconButton>(_rk('queue_dj_play_B')).onPressed != null);
      // The new strip's mixer discovery shares B's command lane. Let the
      // real process reply drain without advancing the fake UI polling clock.
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 12)));
        await tester.pump();
      }
      if (journey) {
        await tap(_rk('queue_dj_mix_A'));
        await settle(
            () => find.text('Crossfader • 0% B applied').evaluate().isNotEmpty);
        final incoming = _rk('queue_dj_mix_in_B');
        await settle(
            () => tester.widget<OutlinedButton>(incoming).onPressed != null);
        await tap(incoming);
        await settle(() =>
            find.text('Crossfader • Center applied').evaluate().isNotEmpty);
        expect(events, contains('mixerStartIncoming:submitted'));
        expect(events, contains('mixerEntrance:submitted'));
      } else {
        await tap(_rk('queue_dj_play_B'));
        await settle(() =>
            events.any((s) => s.startsWith('deckBPlay:')) &&
            tester.widget<IconButton>(_rk('queue_dj_play_B')).onPressed !=
                null);
      }
      await tester.runAsync(() async {
        for (var i = 0; i < 12; i++) {
          await send('fixtureStep', {'frames': 1000});
        }
      });
      await settle(() =>
          (mode == 'mixed' || observed().b?.call()?.trackId == id('B')) &&
          tester.widget<OutlinedButton>(toggle).onPressed != null);
      expect(find.text('Estimated stems'), findsOneWidget);
      final entered = Completer<void>(), release = Completer<void>();
      if (mode == 'cancel') {
        peer.dio.interceptors
            .add(InterceptorsWrapper(onResponse: (res, handler) async {
          if (res.requestOptions.uri.path.endsWith('/observed-members')) {
            if (!entered.isCompleted) entered.complete();
            await release.future;
          }
          handler.next(res);
        }));
      }
      await tester.runAsync(() => peer.withIO(() => tester.tap(toggle)));
      if (mode == 'cancel') {
        try {
          await settle(() => entered.isCompleted);
          expect(find.text('Original Mix'), findsOneWidget);
          await tap(toggle);
          await settle(() => events.contains('stemDisable:disabled'));
        } finally {
          release.complete();
        }
        await settle(
            () => tester.widget<OutlinedButton>(toggle).onPressed != null);
        expect(
            events.where(
                (e) => e.startsWith('stemBind') || e.startsWith('stemArm')),
            isEmpty);
        await tester.runAsync(() => f.state.returnToLegacyQueueBackend());
        await tester.runAsync(() => send('fixtureExit'));
        return;
      }
      await settle(() =>
          events.contains('stemArm:admitted') &&
          _rk('queue_dj_stem_a_vocals').evaluate().isNotEmpty &&
          tester
              .getSemantics(_rk('queue_dj_stem_a_vocals'))
              .getSemanticsData()
              .hasAction(ui.SemanticsAction.increase));
      expect(find.text('Original Mix'), findsOneWidget);
      final eligible = mode == 'mixed' ? {'A'} : sides;
      if (mode == 'mixed') {
        expect(_rk('queue_dj_stem_b_bass'), findsNothing);
        expect(
            peer.gets.where(
                (e) => e.contains('/${id('B')}/stems/observed-members:null:')),
            isEmpty);
      }
      for (final side in eligible) {
        expect(
            peer.gets.where((t) =>
                t.endsWith('/${id(side)}/stems/observed-members:null:200')),
            hasLength(1));
      }
      for (final s in eligible) {
        final slot = s == 'A' ? 0 : 1;
        if (!masterOnly) {
          await tester.runAsync(
              () => send('fixturePfl', {'slot': slot, 'enabled': true}));
        }
        for (var r = 0; r < 5; r++) {
          final knob = _rk(
              'queue_dj_stem_${s.toLowerCase()}_${signedQueueStemRoles[r]}');
          for (final muted in [true, false]) {
            await tap(knob);
            await settle(() =>
                tester.getSemantics(knob).value == (muted ? '0%' : '100%') &&
                tester.widget<OutlinedButton>(toggle).onPressed != null);
            await tester.runAsync(() async {
              await send('fixtureStep', {'frames': 480});
              expect(
                  (await send('fixtureSamples', {
                    'slot': slot,
                    'mute': muted
                        ? (mode == 'swapped' && slot == 0 && r < 2 ? 1 - r : r)
                        : -1
                  }))['frames'],
                  97);
            });
          }
        }
        if (!masterOnly) {
          await tester.runAsync(
              () => send('fixturePfl', {'slot': slot, 'enabled': false}));
        }
      }
      expect(events.where((s) => s == 'stemGain:submitted'),
          hasLength(eligible.length * 10));
      if (mode == 'mixed') {
        await tester.runAsync(() async {
          for (var i = 0; i < 4; i++) {
            await send('fixtureStep', {'frames': 1000});
          }
        });
        await settle(() => events.contains('stemRefill:submitted'));
      }
      expect(events.where((s) => s == 'stemRefill:submitted'), isNotEmpty);
      // Leave an audible cut active before withdrawal; unity is not a fallback proof.
      final last = mode == 'mixed' ? 0 : 1;
      final bass = _rk('queue_dj_stem_${last == 0 ? 'a' : 'b'}_bass');
      await tap(bass);
      await settle(() => tester.getSemantics(bass).value == '0%');
      await tester.runAsync(() async {
        if (!masterOnly) {
          await send('fixturePfl', {'slot': last, 'enabled': true});
        }
        await send('fixtureStep', {'frames': 480});
        await send('fixtureSamples', {'slot': last, 'mute': 2});
      });
      final stale = tester
          .widget<Semantics>(
              find.descendant(of: bass, matching: find.byType(Semantics)).first)
          .properties
          .onTap!;
      if (mode == 'account') {
        await tester.runAsync(() => secure.clearTokens());
      } else {
        await tap(toggle);
      }
      await settle(() =>
          events.contains('stemDisable:disabled') && bass.evaluate().isEmpty);
      final submitted = events.where((s) => s == 'stemGain:submitted').length;
      stale();
      await _routeFrames(tester);
      expect(
          events.where((s) => s == 'stemGain:submitted'), hasLength(submitted));
      await tester.runAsync(() async {
        await send('fixtureAfterDisable', {'slot': last});
      });
      if (journey) {
        // Return A, then take the real ordinary Next to the saved B and its EOF.
        final state = f.state;
        final [a, b] = state.snapshot.cues;
        await tap(_rk('queue_dj_mix_A'));
        await settle(
            () => find.text('Crossfader • 0% B applied').evaluate().isNotEmpty);
        await tester.runAsync(() => send('fixtureStep', {'frames': 480}));
        final cont = _rk('queue_dj_continue');
        await settle(() => tester.widget<FilledButton>(cont).onPressed != null);
        final before = f.plays.length;
        await tap(cont);
        await settle(() =>
            !state.signedQueueTransportInUse && f.plays.length == before + 1);
        expect(events.where((e) => e.startsWith('primaryContinue:')),
            hasLength(1));
        expect(state.snapshot.currentCueId, a.cueId);
        expect(f.plays.last.source, f.old.uri);
        expect(returned!['terminal']['onAir'], 'A');
        final slot = returned!['terminal']['slotA'];
        expect(slot['sourceId'], id('A'));
        expect(f.plays.last.at,
            (slot['sourceFrame'] * 1000 / slot['sourceRateHz']).floor());
        expect(f.plays.last.at, greaterThan(0));
        await tap(find.byTooltip('Next'));
        await settle(() =>
            state.snapshot.currentCueId == b.cueId &&
            f.plays.length == before + 2);
        expect(f.plays.last, (source: f.replacement.uri, at: 0));
        await tester.runAsync(() async {
          now = now.add(b.sourceDuration);
          f.clock.tickForTest();
        });
        await settle(() => f.plays.length == before + 3);
        expect(f.plays.last,
            (source: Uri.parse('https://example.com/91.mp3'), at: 0));
        expect(radio!.radioRequests, hasLength(1));
        expect(radio.signingBatches, [
          [91]
        ]);
        expect((state.recommendations!.rows!.single as OwnedPick).track.id, 90);
        expect(state.queue.last.id, '91');
        debugPrint(
            'PASS saved playlist → Mix in B → Center, 10 role cuts/restores on stereo master, '
            'Original Mix → Continue A at ${slot['sourceFrame']}/${slot['sourceRateHz']} → ordinary Next B → Radio 91');
      } else {
        await tester.runAsync(() => f.state.returnToLegacyQueueBackend());
      }
      await tester.runAsync(() => send('fixtureExit'));
    } finally {
      if (f.state.signedQueueTransportInUse) {
        await tester.runAsync(() => f.state
            .returnToLegacyQueueBackend()
            .timeout(const Duration(seconds: 4)));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
      child.kill();
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
