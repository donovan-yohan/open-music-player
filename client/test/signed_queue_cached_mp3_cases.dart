part of 'signed_queue_core_test.dart';

const _mp3Channel = MethodChannel('soundq/queue_mp3_preparation');

enum _Mp3Case {
  good,
  opaqueTag,
  multipartTag,
  equalSizeCorruption,
  fractionalExtent,
  explicitDownload,
  missingRow,
  primeCacheClear,
  primeAuthRetired,
  primeUncertainClose,
  stageOccurrenceRetired,
  stageCacheClear,
  readyAuthRetired,
  activateCacheClear,
  activateExpired,
  activatePaused,
  activateAccountRetired,
  activateAuthRetired,
  activateUncertainClose,
  rollbackLoadPaused,
}

void _cachedMp3Cases(TestWidgetsFlutterBinding binding) {
  group('cached Queue DJ', () {
    Directory? root;
    String? probe;
    setUpAll(() async {
      const source = 'macos/Runner/QueueMP3Preparation.swift';
      // A predecessor has no worker but must still reach mounted Start.
      if (!Platform.isMacOS || !File(source).existsSync()) return;
      root = await Directory.systemTemp.createTemp('queue-mp3-probe-');
      probe = '${root!.path}/decode';
      final build = await Process.run('xcrun', [
        'swiftc',
        '-swift-version',
        '5',
        '-module-cache-path',
        '${root!.path}/swift-cache',
        source,
        'macos/tests/queue_mp3_prepare_probe.swift',
        '-o',
        probe!,
      ]);
      expect(build.exitCode, 0, reason: '${build.stderr}');
    });
    tearDownAll(() async => root?.delete(recursive: true));
    for (final mode in _Mp3Case.values) {
      _cachedMp3Case(binding, mode, () => probe!);
    }
  });
}

void _cachedMp3Case(TestWidgetsFlutterBinding binding, _Mp3Case mode,
    String Function() pathToDecoder) {
  final refusesBeforePrime = switch (mode) {
    _Mp3Case.opaqueTag ||
    _Mp3Case.multipartTag ||
    _Mp3Case.equalSizeCorruption ||
    _Mp3Case.fractionalExtent ||
    _Mp3Case.explicitDownload ||
    _Mp3Case.missingRow =>
      true,
    _ => false,
  };
  final primaryClear =
      mode == _Mp3Case.primeCacheClear || mode == _Mp3Case.primeUncertainClose;
  final heldPrimary = primaryClear || mode == _Mp3Case.primeAuthRetired;
  final occurrenceRemoved = mode == _Mp3Case.stageOccurrenceRetired;
  final expiresDuringActivate = mode == _Mp3Case.activateExpired;
  final heldActivate = switch (mode) {
    _Mp3Case.activateCacheClear ||
    _Mp3Case.activateExpired ||
    _Mp3Case.activatePaused ||
    _Mp3Case.activateAccountRetired ||
    _Mp3Case.activateAuthRetired ||
    _Mp3Case.activateUncertainClose ||
    _Mp3Case.rollbackLoadPaused =>
      true,
    _ => false,
  };
  final heldPeer = switch (mode) {
    _Mp3Case.stageOccurrenceRetired ||
    _Mp3Case.stageCacheClear ||
    _Mp3Case.readyAuthRetired =>
      true,
    _ => false,
  };
  testWidgets(
      mode == _Mp3Case.good
          ? 'prewarmed imported MP3 playlist enters DJ at its cursor and plays B'
          : 'prewarmed imported MP3 playlist refuses ${mode.name}',
      (tester) async {
    final previousHttp = HttpOverrides.current;
    HttpOverrides.global = PlaylistFixtureHttp(
      empty: false,
      name: 'Imported pair',
      tracks: const {
        19: (title: 'Harbor', durationMs: 2000),
        27: (title: 'Echo', durationMs: 2000),
      },
    );
    addTearDown(() => HttpOverrides.global = previousHttp);
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final bytes = {
      19: File(
              'test/fixtures/queue-cache-${mode == _Mp3Case.fractionalExtent ? 'fractional' : 'a'}.mp3')
          .readAsBytesSync(),
      27: File('test/fixtures/queue-cache-b.mp3').readAsBytesSync(),
    };
    final reads = <int>[], signed = <List<int>>[];
    final loadEntered = Completer<void>(), releaseLoad = Completer<void>();
    final ordinaryOpens = <({Uri uri, int at, bool readable})>[];
    DateTime? selectedExpiry;
    var now = DateTime.utc(2026);
    final storage = SecureStorage(tokenStorage: MemoryTokens());
    final f = (await tester.runAsync(() async {
      await storage.saveTokens(
          accessToken: 'fixture-a', refreshToken: 'fixture-r');
      final service = SignedAudioUrlService(ApiClient(
        storage: storage,
        dio: mockQueueDio((request) async {
          expectSync(request.url.path, '/api/v1/playback/urls');
          expectSync(request.headers['authorization'], 'Bearer fixture-a');
          final ids =
              (jsonDecode(request.body)['trackIds'] as List).cast<int>();
          signed.add(ids);
          final expiry = DateTime.now().toUtc().add(expiresDuringActivate
              ? const Duration(seconds: 12)
              : const Duration(minutes: 5));
          if (ids.contains(19)) selectedExpiry = expiry;
          return http.Response(
              jsonEncode({
                'urls': [
                  for (final id in ids)
                    {
                      'trackId': id,
                      'url': 'https://objects.invalid/$id.mp3?sig=fixture',
                      'expiresAt': expiry.toIso8601String(),
                      'contentType': 'audio/mpeg',
                      'etag': switch (mode) {
                        _Mp3Case.opaqueTag when id == 19 => 'opaque-version',
                        _Mp3Case.multipartTag when id == 19 =>
                          '${md5.convert(bytes[id]!)}-2',
                        _ => md5.convert(bytes[id]!).toString(),
                      },
                      'sizeBytes': bytes[id]!.length,
                    }
                ],
              }),
              200);
        }),
      ));
      final f = await _Fixture.create(binding,
          startPlaying: false,
          pinOrdinaryCache: true,
          signedUrls: service,
          now: () => now,
          beforeLoad: !heldActivate
              ? null
              : (uri, at) async {
                  if (ordinaryOpens.isNotEmpty && !loadEntered.isCompleted) {
                    loadEntered.complete();
                    await releaseLoad.future;
                  }
                  final file = File.fromUri(uri);
                  final readable = file.existsSync() &&
                      listEquals(file.readAsBytesSync(), bytes[19]);
                  ordinaryOpens.add((uri: uri, at: at, readable: readable));
                },
          downloader: (url, path, {cancelToken, onProgress}) async {
            final id =
                int.parse(Uri.parse(url).pathSegments.single.split('.').first);
            reads.add(id);
            await File(path).writeAsBytes(bytes[id]!);
          });
      f.paths.overrides.addAll({19: null, 27: null});
      await f.store.deleteEntry(19);
      final descriptors = await service.requireDescriptors([19, 27]);
      for (final id in descriptors.keys) {
        await f.cache.warm(id, descriptors[id]!);
      }
      if (mode == _Mp3Case.explicitDownload) {
        // Deliberately alias the matching cache path. A path or a pin cannot
        // promote a resolved explicit-download item into a signed grant.
        f.paths.overrides[19] = f.store.entries[19]!.localPath;
      }
      return f;
    }))!;
    final state = f.state;
    final originals = {
      for (final id in bytes.keys) id: File(f.store.entries[id]!.localPath),
    };
    final derived = <int, File>{};
    final decodeStatuses = <int>[];
    final messenger = binding.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(_mp3Channel, null));

    messenger.setMockMethodCallHandler(_mp3Channel, (call) async {
      expectSync(call.method, 'prepare');
      final args = Map<String, Object?>.from(call.arguments as Map);
      final id = originals.entries
          .singleWhere((e) => e.value.path == args['input'])
          .key;
      expectSync(args['durationMs'], 2000);
      expectSync(args['encodedBytes'], bytes[id]!.length);
      expectSync(args['etag'], md5.convert(bytes[id]!).toString());

      if (mode == _Mp3Case.equalSizeCorruption && id == 19) {
        final changed = Uint8List.fromList(bytes[id]!);
        changed[15] ^= 1;
        originals[id]!.writeAsBytesSync(changed);
      }

      final worker = await Process.start(pathToDecoder(), []);
      worker.stdin.write(jsonEncode(args));
      await worker.stdin.close();
      final [result, error, status] = await Future.wait<Object>([
        utf8.decoder.bind(worker.stdout).join(),
        utf8.decoder.bind(worker.stderr).join(),
        worker.exitCode,
      ]);
      decodeStatuses.add(status as int);
      if (mode == _Mp3Case.equalSizeCorruption ||
          mode == _Mp3Case.fractionalExtent) {
        expectSync(status, 2, reason: '$error');
        expectSync(File(args['output'] as String).existsSync(), false);
        return null;
      }
      expectSync(status, 0, reason: '$error');
      derived[id] = File(args['output'] as String);
      return int.parse((result as String).trim());
    });
    final wire = _PairWire('b', f.wire, discoverStrips: true);
    const cursorMs = 375, cursorFrame = 18000.0;
    final activation = wire.rows['1'] as Map;
    activation['request']['sourceFrame'] = cursorFrame;
    activation['reply']['acceptedSourceFrame'] = cursorFrame;
    activation['reply']['sourceFrame'] = cursorFrame;
    wire.rows['2']['reply']['sourceFrame'] = cursorFrame + 2;
    Map? activateRequest;
    final calls = <String>[];
    final attempted = <String>[];
    final entered = Completer<void>(),
        release = Completer<void>(),
        drainEntered = Completer<void>(),
        releaseDrain = Completer<void>();
    Object? wireError;
    var cleanup = false, detached = false, refusedClose = false;
    Future<void>? removal;
    Future<void>? supersession;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      final args = Map<String, dynamic>.from(call.arguments as Map);
      calls.add(call.method);
      if (call.method == 'park') return <String, Object?>{};
      if (call.method == 'close') {
        expectSync(args, {'token': activation['reply']['token']});
        if ((heldPrimary || heldActivate || occurrenceRemoved) &&
            !cleanup &&
            !drainEntered.isCompleted) {
          drainEntered.complete();
          await releaseDrain.future;
        }
        if ((mode == _Mp3Case.primeUncertainClose ||
                mode == _Mp3Case.activateUncertainClose) &&
            !refusedClose) {
          refusedClose = true;
          return {'token': args['token'], 'drained': false};
        }
        return {'token': args['token'], 'drained': true};
      }
      if (call.method == 'recoverPrepare') {
        return {...args, 'status': 'not_admitted'};
      }
      if (cleanup) throw PlatformException(code: 'unavailable', details: {});
      try {
        if (heldPeer && call.method == 'deckBDetach') {
          expectSync(args['token'], activation['reply']['token']);
          expectSync(args['sourceId'], 27);
          expectSync(args['generation'], 2);
          detached = true;
          return {
            ...args,
            'status': 'submitted',
            'sequence': mode == _Mp3Case.readyAuthRetired ? 30 : 0
          };
        }
        if (heldPeer && detached && call.method == 'deckBObserve') {
          drainEntered.complete();
          await releaseDrain.future;
          return {...args, 'status': 'drained'};
        }
        if (call.method == 'prepare' || call.method == 'deckBStage') {
          final id = call.method == 'prepare' ? 19 : 27;
          final path = args['path'];
          if (path != derived[id]?.path) {
            attempted.add(call.method);
            throw PlatformException(code: 'unavailable', details: {});
          }
          expectSync(path, isNot(originals[id]!.path));
          expectSync(originals[id]!.readAsBytesSync(), bytes[id]);
          final wave = ByteData.sublistView(derived[id]!.readAsBytesSync());
          expectSync(wave.lengthInBytes, 44 + 96000 * 4);
          expectSync(wave.getUint32(24, Endian.little), 48000);
          expectSync(wave.getUint32(40, Endian.little), 96000 * 4);
          int energy(int ch) => List.generate(
              480,
              (i) => wave
                  .getInt16(44 + 4 * (18000 + i) + 2 * ch, Endian.little)
                  .abs()).reduce((a, b) => a + b);
          final active = id == 19 ? 0 : 1;
          expectSync(energy(active), greaterThan(4 * energy(1 - active)));
          args['path'] = id == 19 ? 'old.wav' : 'b.wav';
        }
        if (call.method == 'activate') activateRequest = args;
        final reply = await wire
            .handle(MethodCall(call.method, _playlistWireGenerations(args, 4)));
        if (heldPrimary && call.method == 'prepare' ||
            heldActivate && call.method == 'activate' ||
            heldPeer &&
                mode != _Mp3Case.readyAuthRetired &&
                call.method == 'deckBStage' ||
            mode == _Mp3Case.readyAuthRetired &&
                call.method == 'deckBObserve' &&
                (reply as Map)['status'] == 'cursor' &&
                reply['ready'] == true) {
          entered.complete();
          await release.future;
        }
        return _playlistWireGenerations(reply, -4);
      } catch (error) {
        wireError = error;
        rethrow;
      }
    });
    await _mountQueue(tester, state, location: '/playlists/7');
    Future<void> tap(Finder target) =>
        tester.runAsync(() => tester.tap(target));
    Future<void> until(bool Function() done, String phase) async {
      try {
        await _routeUntil(tester, done);
      } on TestFailure catch (error) {
        fail('$phase: $error; signed calls=$calls; wire error=$wireError');
      }
    }

    try {
      final play = find.widgetWithText(FilledButton, 'Play');
      await until(() => play.evaluate().isNotEmpty, 'Mount saved playlist');
      await tap(play);
      await until(() => state.isPlaying, 'Play prewarmed A');
      final [a, b] = state.snapshot.cues;
      expect(f.plays, [(source: originals[19]!.uri, at: 0)]);
      expect(a.queueItemId, isNot(b.queueItemId));
      expect([a.sourceDuration.inMilliseconds, b.sourceDuration.inMilliseconds],
          [2000, 2000]);
      await tap(find.byTooltip('Open queue'));
      await until(() => _rk('queue_dj_view_switch').evaluate().isNotEmpty,
          'Open Queue');
      await tap(_rk('queue_dj_view_switch'));
      final start = _rk('queue_dj_activate');
      await until(() => start.evaluate().isNotEmpty, 'Open DJ');
      expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
      expect(calls, isEmpty);
      await tester.runAsync(() async {
        now = now.add(const Duration(milliseconds: cursorMs));
        f.voices.singleWhere((voice) => voice.isPlaying).localPositionMs =
            cursorMs;
        f.clock.tickForTest();
      });
      expect(f.clock.positionMs, cursorMs);
      if (mode == _Mp3Case.missingRow) {
        await tester.runAsync(() => f.store.deleteEntry(19));
        expect(originals[19]!.existsSync(), isTrue);
      }
      if (expiresDuringActivate) {
        // Wait before sending Activate so neither its native reply budget nor
        // the later Close budget elapses during this expiry-only control.
        final untilStart = selectedExpiry!.difference(DateTime.now().toUtc()) -
            const Duration(seconds: 2);
        if (untilStart > Duration.zero) {
          await tester.runAsync(() => Future<void>.delayed(untilStart));
        }
      }
      await tap(start);
      final unavailable = find.text('DJ unavailable for this track');
      final deckA = _rk('queue_dj_assignment_A_${a.queueItemId}');
      if (heldActivate) {
        await until(() => entered.isCompleted,
            'Hold native Activate after ordinary unload');
        final original = originals[19]!;
        final wave = derived[19]!;
        final started = (source: original.uri, at: 0);
        expect(f.voices.expand((voice) => voice.unloaded), [original.uri]);
        expect(f.voices.any((voice) => voice.isLoaded), isFalse);
        expect(activateRequest!['sourceFrame'], cursorFrame);
        expect(calls, ['prepare', 'activate']);
        expect(ordinaryOpens, [(uri: original.uri, at: 0, readable: true)]);
        if (expiresDuringActivate) {
          final remaining = selectedExpiry!.difference(DateTime.now().toUtc());
          expect(remaining, greaterThan(Duration.zero));
          await tester.runAsync(() => Future<void>.delayed(
              remaining + const Duration(milliseconds: 20)));
          expect(DateTime.now().toUtc().isBefore(selectedExpiry!), isFalse);
        } else {
          final clear = (await tester.runAsync(f.cache.clear))!;
          expect(clear.deferredFiles, 2);
          expect(f.store.entries, isEmpty);
          expect(originals[27]!.existsSync(), isFalse);
        }
        final shouldResume =
            mode == _Mp3Case.activateCacheClear || expiresDuringActivate;
        final cancelDuringLoad = mode == _Mp3Case.rollbackLoadPaused;
        if (mode == _Mp3Case.activatePaused ||
            mode == _Mp3Case.activateAccountRetired) {
          await tester.runAsync(() async {
            supersession = mode == _Mp3Case.activatePaused
                ? state.pause()
                : state.retireAccount();
          });
        } else if (mode == _Mp3Case.activateAuthRetired) {
          await tester.runAsync(() => storage.saveTokens(
              accessToken: 'fixture-a', refreshToken: 'fixture-r'));
        }
        release.complete();
        await until(
            () => drainEntered.isCompleted, 'Hold Close of revoked Activate');
        expect(calls, ['prepare', 'activate', 'park', 'close']);
        expect(f.plays, [started]);
        expect(loadEntered.isCompleted, isFalse);
        expect(original.existsSync(), isTrue);
        expect(wave.existsSync(), isTrue);
        releaseDrain.complete();
        if (mode == _Mp3Case.activateUncertainClose) {
          final uncertain = find.text('DJ output could not be confirmed');
          await until(() => uncertain.evaluate().isNotEmpty,
              'Refused Close retains native custody');
          expect(original.existsSync(), isTrue);
          expect(wave.existsSync(), isTrue);
          expect(state.signedQueueTransportInUse, isTrue);
          expect(loadEntered.isCompleted, isFalse);
          await tester.runAsync(() => state.returnToLegacyQueueBackend());
          expect(calls, ['prepare', 'activate', 'park', 'close', 'close']);
        } else if (shouldResume || cancelDuringLoad) {
          await until(() => loadEntered.isCompleted,
              'Enter ordinary rollback Load after Close');
          expect(wave.existsSync(), isFalse);
          expect(f.plays, [started]);
          if (!expiresDuringActivate) expect(f.store.entries, isEmpty);
          if (cancelDuringLoad) {
            await tester.runAsync(() async {
              supersession = state.pause();
            });
          }
          releaseLoad.complete();
          await until(() => unavailable.evaluate().isNotEmpty,
              'Settle revoked Activate and ordinary rollback');
          expect(ordinaryOpens, [
            (uri: original.uri, at: 0, readable: true),
            (uri: original.uri, at: cursorMs, readable: true),
          ]);
        } else {
          if (supersession != null) {
            await tester.runAsync(() => supersession!);
          } else {
            await until(() => unavailable.evaluate().isNotEmpty,
                'Retired credential must not grant ordinary rollback');
          }
          expect(ordinaryOpens, [(uri: original.uri, at: 0, readable: true)]);
        }
        if (supersession != null) await tester.runAsync(() => supersession!);
        expect(calls.where((call) => call == 'play'), isEmpty);
        expect(deckA, findsNothing);
        expect(state.signedQueueTransportInUse, isFalse);
        expect(wave.existsSync(), isFalse);
        if (!expiresDuringActivate) expect(f.store.entries, isEmpty);
        expect(state.isPlaying, shouldResume);
        expect(f.voices.any((voice) => voice.isPlaying), shouldResume);
        expect(signed, [
          [19, 27],
          [19, 27]
        ]);
        expect(reads, [19, 27]);
        if (mode == _Mp3Case.activateAccountRetired) {
          expect(state.snapshot.cues, isEmpty);
        } else {
          expect(state.snapshot.currentCueId, a.cueId);
          expect(state.position.inMilliseconds, cursorMs);
        }
        expect(
            f.plays,
            shouldResume
                ? [started, (source: original.uri, at: cursorMs)]
                : [started]);
        if (shouldResume) {
          expect(
              f.voices
                  .singleWhere((voice) => voice.isPlaying)
                  .currentLocalPositionMs,
              cursorMs);
          expect(original.existsSync(), isTrue,
              reason: 'ordinary voice now owns the retired bytes');
          if (expiresDuringActivate) {
            expect(f.store.entries[19]!.localPath, original.path);
            await tester.runAsync(f.cache.clear);
          } else {
            final hit = await tester.runAsync(
                () => f.cache.acquirePath(original.path, trackId: 19));
            expect(hit, isNull,
                reason: 'rollback must not recreate a retired row');
          }
          await tester.runAsync(state.retireAccount);
        }
        expect(original.existsSync(), isFalse);
        return;
      }
      if (heldPrimary) {
        await until(() => entered.isCompleted, 'Hold exact Prepare reply');
        expect(derived[19]!.existsSync(), isTrue);
        expect(
            f.voices
                .singleWhere((voice) => voice.isPlaying)
                .currentLocalPositionMs,
            cursorMs);
        if (primaryClear) {
          final result = (await tester.runAsync(f.cache.clear))!;
          expect(result.deferredFiles, 2, reason: 'original A and staged WAV');
        } else {
          await tester.runAsync(() => storage.saveTokens(
              accessToken: 'fixture-a', refreshToken: 'fixture-r'));
        }
        release.complete();
        await until(
            () => drainEntered.isCompleted, 'Hold Close of rejected Prepare');
        expect(calls, ['prepare', 'park', 'close']);
        expect(originals[19]!.existsSync(), isTrue);
        expect(derived[19]!.existsSync(), isTrue);
        releaseDrain.complete();
      }
      if (mode == _Mp3Case.primeUncertainClose) {
        final uncertain = find.text('DJ output could not be confirmed');
        await until(() => uncertain.evaluate().isNotEmpty,
            'Close failed without drain');
        expect(calls, ['prepare', 'park', 'close']);
        expect(state.signedQueueTransportInUse, isTrue);
        expect(derived[19]!.existsSync(), isTrue);
        expect(originals[19]!.existsSync(), isTrue);
        await tester.runAsync(() => state.returnToLegacyQueueBackend());
        expect(calls, ['prepare', 'park', 'close', 'close']);
        expect(derived[19]!.existsSync(), isFalse);
        expect(state.signedQueueTransportInUse, isFalse);
        expect(f.plays, [(source: originals[19]!.uri, at: 0)]);
        expect(originals[19]!.existsSync(), isTrue,
            reason: 'Prepare never unloaded the incumbent ordinary voice');
        await tester.runAsync(state.retireAccount);
        expect(originals[19]!.existsSync(), isFalse);
        return;
      }
      await until(
          () =>
              deckA.evaluate().isNotEmpty || unavailable.evaluate().isNotEmpty,
          'Start DJ for the exact cached A');
      if (refusesBeforePrime || heldPrimary) {
        expect(unavailable, findsOneWidget);
        expect(deckA, findsNothing);
        expect(calls, heldPrimary ? ['prepare', 'park', 'close'] : isEmpty);
        expect(
            decodeStatuses,
            switch (mode) {
              _Mp3Case.equalSizeCorruption || _Mp3Case.fractionalExtent => [2],
              _ when heldPrimary => [0],
              _ => isEmpty,
            });
        expect(state.signedQueueTransportInUse, isFalse);
        expect(
            f.voices
                .singleWhere((voice) => voice.isPlaying)
                .currentLocalPositionMs,
            cursorMs);
        expect(f.plays, [(source: originals[19]!.uri, at: 0)]);
        expect(derived.values.any((file) => file.existsSync()), isFalse);
        expect(originals[19]!.existsSync(), isTrue);
        if (primaryClear) {
          expect(f.store.entries, isEmpty);
          await tester.runAsync(state.retireAccount);
          expect(originals[19]!.existsSync(), isFalse);
        }
        expect(reads, [19, 27]);
        return;
      }
      expect({
        'mountedA': deckA.evaluate().isNotEmpty,
        'calls': calls.take(3).toList(),
        'ordinaryPlaying': f.voices.any((voice) => voice.isPlaying),
      }, {
        'mountedA': true,
        'calls': ['prepare', 'activate', 'play'],
        'ordinaryPlaying': false,
      },
          reason:
              'Enabled Start must transfer the prewarmed MP3; refused native submits=$attempted; wire error=$wireError');
      expect(activateRequest!['sourceFrame'], cursorFrame);
      expect(wire.count('deckBStage'), 0);
      final deckB = _rk('queue_dj_assignment_B_${b.queueItemId}');
      await tap(_rk('queue_dj_load_B_${b.queueItemId}'));
      if (heldPeer) {
        await until(
            () => entered.isCompleted, 'Hold actual B Stage or READY reply');
        expect(deckB, findsNothing);
        expect(derived[27]!.existsSync(), isTrue);
        if (occurrenceRemoved) {
          await tester.runAsync(() async {
            removal = state.removeFromQueueByQueueItemId(b.queueItemId);
          });
          await until(() => drainEntered.isCompleted,
              'Hold existing Queue-edit host Close');
        } else if (mode == _Mp3Case.stageCacheClear) {
          final result = (await tester.runAsync(f.cache.clear))!;
          expect(result.deferredFiles, 4,
              reason: 'Both original/derived leases survive clear');
        } else {
          await tester.runAsync(() => storage.saveTokens(
              accessToken: 'fixture-a', refreshToken: 'fixture-r'));
        }
        release.complete();
        await until(() => drainEntered.isCompleted, 'Hold exact B worker join');
        expect(wire.count('deckBCommit'),
            mode == _Mp3Case.readyAuthRetired ? 1 : 0);
        expect(wire.count('deckBPlay'), 0);
        expect(deckB, findsNothing);
        expect(originals[27]!.existsSync(), isTrue);
        expect(derived[27]!.existsSync(), isTrue);
        releaseDrain.complete();
        if (occurrenceRemoved) {
          await tester.runAsync(() => removal!);
          expect(state.snapshot.cues.map((cue) => cue.queueItemId),
              [a.queueItemId]);
          expect(calls.where((call) => call == 'close'), hasLength(1));
          expect(calls, isNot(contains('deckBDetach')));
          expect(derived.values.any((file) => file.existsSync()), isFalse);
          expect(originals.values.every((file) => file.existsSync()), isTrue);
          expect(reads, [19, 27]);
          return;
        }
        await until(() => !derived[27]!.existsSync(), 'Release only retired B');
        expect(deckA, findsOneWidget);
        expect(deckB, findsNothing);
        expect(derived[19]!.existsSync(), isTrue);
        await tester.runAsync(() => state.returnToLegacyQueueBackend());
        expect(derived[19]!.existsSync(), isFalse);
        expect(originals[27]!.existsSync(), mode != _Mp3Case.stageCacheClear);
        expect(reads, [19, 27]);
        return;
      }
      await until(
          () => deckB.evaluate().isNotEmpty, 'Stage and commit paused B');
      expect(wire.count('deckBStage'), 1);
      expect(wire.count('deckBPlay'), 0);
      await tap(_rk('queue_dj_play_B'));
      await until(() => find.byTooltip('Pause Deck B').evaluate().isNotEmpty,
          'Explicit B Play');
      expect(wire.playbackRequests['deckBPlay']!.single,
          containsPair('outputEpoch', 1));
      expect(state.snapshot.currentCueId, a.cueId);
      expect(signed, [
        [19, 27],
        [19, 27]
      ]);
      expect(reads, [19, 27]);
      expect(derived.values.every((file) => file.existsSync()), isTrue);
      await tester.runAsync(() => state.returnToLegacyQueueBackend());
      expect(calls.where((call) => call == 'close'), hasLength(1));
      expect(derived.values.any((file) => file.existsSync()), isFalse);
      expect(originals.values.every((file) => file.existsSync()), isTrue);
    } finally {
      cleanup = true;
      if (!release.isCompleted) release.complete();
      if (!releaseDrain.isCompleted) releaseDrain.complete();
      if (!releaseLoad.isCompleted) releaseLoad.complete();
      if (supersession != null) await tester.runAsync(() => supersession!);
      if (removal != null) await tester.runAsync(() => removal!);
      if (state.signedQueueTransportInUse) {
        await tester.runAsync(() => state.returnToLegacyQueueBackend());
      }
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  }, skip: !Platform.isMacOS);
}
