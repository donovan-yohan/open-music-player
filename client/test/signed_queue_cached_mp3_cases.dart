part of 'signed_queue_core_test.dart';

const _mp3Channel = MethodChannel('soundq/queue_mp3_preparation');

enum _Mp3Case {
  good,
  pairedPinTraversal,
  ordinaryRecencyFailure,
  ordinaryRecencyAuthRetired,
  ordinaryRecencyCorruptRetry,
  timingReceipt,
  timingMatchBpm,
  timingMatchConflict,
  timingMatchLow,
  timingMatchWrongBytes,
  timingFourBeat,
  timingBeatJump,
  timingLoopSizes,
  timingLoopReplacement,
  timingFourBeatPhones,
  timingIrregularDownbeats,
  timingExplicitNonFour,
  timingReplacement,
  timingAccountRetired,
  timingRouteRetired,
  timingLeaveCancel,
  timingLeaveCancelAcrossPrompt,
  timingWrongRendition,
  timingMissingReceipt,
  timingWrongOrigin,
  timingUnknownProducer,
  timingHttpRefusal,
  opaqueTag,
  multipartTag,
  equalSizeCorruption,
  fractionalExtent,
  measuredExtent,
  measuredContinue,
  measuredContinueCacheCleared,
  measuredContinueEviction,
  measuredContinueReplacement,
  measuredContinueExpiredUrl,
  measuredContinueAuthRetired,
  measuredCheckpointIndependent,
  measuredCheckpointDependentMove,
  measuredCheckpointDependentInsertion,
  measuredWrongFrames,
  fractionalWrongPrepare,
  durationTooShort,
  durationTooLong,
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

final class _BridgePinStore extends FakePlaybackCacheStore {
  final hold = _Hold('bridge pin', null);
  bool armed = false;

  @override
  Future<void> touchEntry(int trackId, DateTime accessedAt) async {
    if (armed && trackId == 19) {
      armed = false;
      hold.entered.complete();
      await hold.release.future;
    }
    await super.touchEntry(trackId, accessedAt);
  }
}

final class _Mp3RecencyFaultStore extends FakePlaybackCacheStore {
  final failedTouchEntered = Completer<void>();
  final releaseFailedTouch = Completer<void>();
  bool armed = false;
  int selectedTouches = 0;
  bool rejectDelete = false;
  int rejectedDeletes = 0;

  @override
  Future<void> deleteEntry(int trackId) async {
    if (rejectDelete && trackId == 19) {
      rejectedDeletes++;
      throw StateError('fixture: cache row deletion failed');
    }
    await super.deleteEntry(trackId);
  }

  @override
  Future<void> touchEntry(int trackId, DateTime accessedAt) async {
    // First touch is descriptor-linked lookup. The selected Voice then asks
    // for its own pin on the already observed row, without a second signer.
    if (armed && trackId == 19 && ++selectedTouches == 2) {
      failedTouchEntered.complete();
      await releaseFailedTouch.future;
      throw StateError('fixture: cache recency update failed');
    }
    await super.touchEntry(trackId, accessedAt);
  }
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
    if (Platform.isMacOS) {
      _recommendationDeckCase(binding, dragB: false, decoder: () => probe!);
      _recommendationDeckCase(binding,
          dragB: false, decoder: () => probe!, wrongReceipt: true);
    }
    for (final mode in _Mp3Case.values) {
      _cachedMp3Case(binding, mode, () => probe!);
    }
  });
}

void _cachedMp3Case(TestWidgetsFlutterBinding binding, _Mp3Case mode,
    String Function() pathToDecoder) {
  final recencyAuthRetired = mode == _Mp3Case.ordinaryRecencyAuthRetired;
  final corruptRetry = mode == _Mp3Case.ordinaryRecencyCorruptRetry;
  final recencyFault = recencyAuthRetired ||
          corruptRetry ||
          mode == _Mp3Case.ordinaryRecencyFailure
      ? _Mp3RecencyFaultStore()
      : null;
  final matchBpm = mode == _Mp3Case.timingMatchBpm ||
      mode == _Mp3Case.timingMatchLow ||
      mode == _Mp3Case.timingMatchConflict ||
      mode == _Mp3Case.timingMatchWrongBytes;
  final wrongRendition = mode == _Mp3Case.timingWrongRendition ||
      mode == _Mp3Case.timingMatchWrongBytes;
  final timingRoute = switch (mode) {
    _Mp3Case.timingFourBeat ||
    _Mp3Case.timingBeatJump ||
    _Mp3Case.timingLoopSizes ||
    _Mp3Case.timingLoopReplacement ||
    _Mp3Case.timingFourBeatPhones ||
    _Mp3Case.timingReceipt ||
    _Mp3Case.timingIrregularDownbeats ||
    _Mp3Case.timingExplicitNonFour ||
    _Mp3Case.timingReplacement ||
    _Mp3Case.timingAccountRetired ||
    _Mp3Case.timingRouteRetired ||
    _Mp3Case.timingLeaveCancel ||
    _Mp3Case.timingLeaveCancelAcrossPrompt ||
    _Mp3Case.timingWrongRendition ||
    _Mp3Case.timingMissingReceipt ||
    _Mp3Case.timingWrongOrigin ||
    _Mp3Case.timingUnknownProducer ||
    _Mp3Case.timingHttpRefusal =>
      true,
    _ => matchBpm,
  };
  final replaceLoop = mode == _Mp3Case.timingLoopReplacement;
  final replaceTiming = mode == _Mp3Case.timingReplacement ||
      replaceLoop ||
      mode == _Mp3Case.timingMatchBpm;
  final acrossPrompt = mode == _Mp3Case.timingLeaveCancelAcrossPrompt;
  final leaveTiming = mode == _Mp3Case.timingLeaveCancel || acrossPrompt;
  final split = mode == _Mp3Case.timingFourBeatPhones;
  final sizes = mode == _Mp3Case.timingLoopSizes;
  final jump = mode == _Mp3Case.timingBeatJump;
  final beatLoop = jump || split || sizes || mode == _Mp3Case.timingFourBeat;
  final loops = beatLoop ||
          replaceLoop ||
          mode == _Mp3Case.timingWrongRendition ||
          mode == _Mp3Case.timingAccountRetired
      ? _FourBeatReplay()
      : null;
  final jumps = jump ||
          replaceLoop ||
          mode == _Mp3Case.timingAccountRetired ||
          mode == _Mp3Case.timingWrongRendition
      ? _BeatJumpReplay(loops!)
      : null;
  final observedTiming = beatLoop ||
      mode == _Mp3Case.timingReceipt ||
      mode == _Mp3Case.timingIrregularDownbeats ||
      mode == _Mp3Case.timingExplicitNonFour;
  final observeTimingRoute = timingRoute || mode == _Mp3Case.good;
  final refusesBeforePrime = switch (mode) {
    _Mp3Case.opaqueTag ||
    _Mp3Case.multipartTag ||
    _Mp3Case.equalSizeCorruption ||
    _Mp3Case.explicitDownload ||
    _Mp3Case.missingRow =>
      true,
    _ => false,
  };
  final primaryClear =
      mode == _Mp3Case.primeCacheClear || mode == _Mp3Case.primeUncertainClose;
  final evictBeforeLoad = mode == _Mp3Case.measuredContinueEviction;
  final replaceBeforeLoad = mode == _Mp3Case.measuredContinueReplacement;
  final expireUrlBeforeClose = mode == _Mp3Case.measuredContinueExpiredUrl;
  final retireAuthDuringClose = mode == _Mp3Case.measuredContinueAuthRetired;
  final independentCheckpoint = mode == _Mp3Case.measuredCheckpointIndependent;
  final independentMove = mode == _Mp3Case.measuredCheckpointDependentMove;
  final dependentCheckpoint =
      independentMove || mode == _Mp3Case.measuredCheckpointDependentInsertion;
  final checkpointEdits = independentCheckpoint || dependentCheckpoint;
  final bridgeStore =
      mode == _Mp3Case.measuredContinue || mode == _Mp3Case.pairedPinTraversal
          ? _BridgePinStore()
          : null;
  final measuredHandback = mode == _Mp3Case.measuredContinue ||
      mode == _Mp3Case.measuredContinueCacheCleared ||
      evictBeforeLoad ||
      replaceBeforeLoad ||
      expireUrlBeforeClose ||
      retireAuthDuringClose ||
      checkpointEdits;
  final measured = mode == _Mp3Case.measuredExtent ||
      mode == _Mp3Case.measuredWrongFrames ||
      measuredHandback;
  final wrongPrepare = mode == _Mp3Case.fractionalWrongPrepare ||
      mode == _Mp3Case.measuredWrongFrames;
  final fractional = mode == _Mp3Case.fractionalExtent ||
      wrongPrepare ||
      measured ||
      mode == _Mp3Case.durationTooShort ||
      mode == _Mp3Case.durationTooLong;
  final decodedFrames = measured ? 168001 : 96001;
  final aDuration = switch (mode) {
    _Mp3Case.durationTooShort => 1999,
    _Mp3Case.durationTooLong => 2001,
    _ => 2000,
  };
  final refusesAtDecoder = mode == _Mp3Case.equalSizeCorruption;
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
      timingRoute
          ? 'decoded Queue DJ analysis ${mode.name}'
          : recencyFault != null
              ? 'prewarmed MP3 playlist ${mode.name}'
              : independentMove
                  ? 'cached Queue checkpoint saves an independent snap-off move'
                  : mode == _Mp3Case.good
                      ? 'prewarmed imported MP3 playlist enters DJ at its cursor and plays B'
                      : mode == _Mp3Case.measuredExtent
                          ? 'prewarmed MP3 with a catalog mismatch enters DJ at its advancing cursor and plays B'
                          : mode == _Mp3Case.fractionalExtent
                              ? 'prewarmed fractional MP3 enters DJ at its advancing cursor and plays B'
                              : mode == _Mp3Case.durationTooShort ||
                                      mode == _Mp3Case.durationTooLong
                                  ? 'prewarmed imported MP3 playlist admits ${mode.name}'
                                  : 'prewarmed imported MP3 playlist refuses ${mode.name}',
      (tester) async {
    final previousHttp = HttpOverrides.current;
    final match = matchBpm ? _MatchReplay() : null;
    final playlist = matchBpm
        ? _MatchPlaylist(aDuration, mode)
        : _ColdMp3PlaylistHttp(aDuration);
    if (replaceTiming || split) playlist.ids.add(27);
    HttpOverrides.global = playlist;
    addTearDown(() => HttpOverrides.global = previousHttp);
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final bytes = {
      19: File(
              'test/fixtures/queue-cache-${measured ? '3500' : fractional ? 'fractional' : 'a'}.mp3')
          .readAsBytesSync(),
      27: File('test/fixtures/queue-cache-b.mp3').readAsBytesSync(),
    };
    final reads = <int>[], signed = <List<int>>[];
    final loadEntered = Completer<void>(), releaseLoad = Completer<void>();
    final ordinaryOpens = <({Uri uri, int at, bool readable})>[];
    final setupEntered = Completer<void>(), releaseSetup = Completer<void>();
    var holdSetup = false;
    const cap = 800000;
    SharedPreferences? prefs;
    QueuePersistenceStore? checkpoints;
    String? safeCheckpoint;
    DateTime? selectedExpiry;
    var now = DateTime.utc(2026);
    final storage = SecureStorage(tokenStorage: MemoryTokens());
    final analysisRequests = <int>[];
    final cancelled = <int>[];
    final firstB = Completer<void>(), secondB = Completer<void>();
    final firstBReturned = Completer<void>();
    CancelToken? firstBCancel;
    final dio = mockQueueDio((request) async {
      if (request.url.path == '/api/v1/playlists/7') {
        expectSync(request.method, 'GET');
        expectSync(request.headers['authorization'], 'Bearer fixture-a');
        return http.Response(jsonEncode(playlist.playlist), 200);
      }
      final id = int.parse(request.url.pathSegments[3]);
      expectSync(request.url.path, '/api/v1/tracks/$id/analysis');
      expectSync(request.method, 'GET');
      expectSync(request.url.hasQuery, false);
      expectSync(request.headers['authorization'], 'Bearer fixture-a');
      analysisRequests.add(id);
      final bNumber =
          id == 27 ? analysisRequests.where((id) => id == 27).length : 0;
      final oldB = bNumber == 1;
      if (oldB) await firstB.future;
      if ((mode == _Mp3Case.timingRouteRetired || leaveTiming) &&
          bNumber == 2) {
        await secondB.future;
      }
      const stamp =
          'beat-this-final0-v1.1.0-audio2frames-postprocessor-dynamic-meter-posterior-v3';
      final explicitBar = (replaceTiming || leaveTiming) && id == 27;
      final observedBar = observedTiming && id == 27;
      final explicitNonFour =
          mode == _Mp3Case.timingExplicitNonFour && id == 27;
      final interval = id == 19
          ? 500
          : mode == _Mp3Case.timingMatchConflict
              ? 400
              : 540;
      final markers = sizes
          ? List.generate(19, (i) => (id == 19 ? 0 : 101) + i * 103 + i % 4 * 4)
          : List.generate(
              observedBar ? 19 : 18,
              (i) =>
                  (id == 19 || (explicitBar && !oldB) ? 0 : 101) +
                  (jump ? i * 100 + (i == 7 ? 10 : 0) : i * 105));
      // 375 ms is the fourth measured beat of the successor, the third of
      // retired read, even with the same key. Current MIR uses null meter/phase
      // (the other wire controls).
      final middle = mode == _Mp3Case.timingIrregularDownbeats ? 10 : 9;
      final bars = observedBar ? [1, 5, middle, 13, 17] : [0, 4, 8, 12, 16];
      final downbeats = [for (final i in bars) markers[i]];
      if (oldB) firstBReturned.complete();
      if (id == 27 && mode == _Mp3Case.timingHttpRefusal) {
        return http.Response('{}', 503);
      }
      return http.Response(
          jsonEncode({
            'track_id': id,
            'schema_version': 1,
            'status': 'analyzed',
            'summary': {
              'beat_grid': {
                'provenance': mode == _Mp3Case.timingUnknownProducer && id == 27
                    ? 'unrecognized-producer'
                    : stamp,
                'confidence': .91,
                'beats_ms':
                    matchBpm ? List.generate(4, (i) => i * interval) : markers,
              },
              'meter': {
                'provenance': stamp,
                'beats_per_bar': explicitBar ? 4 : (explicitNonFour ? 3 : null),
                if (explicitBar || explicitNonFour) 'beat_unit': 4,
                'confidence': explicitBar || explicitNonFour ? .91 : null,
              },
              'downbeat_phase': {
                'provenance': stamp,
                'index': explicitBar ? 0 : null,
                'confidence': explicitBar ? .91 : null,
              },
              'downbeats': {
                'provenance': stamp,
                'positions_ms': matchBpm ? <int>[] : downbeats,
                'confidence': .91,
              },
            },
            'effective_timing': {
              'beat_grid': {
                'provenance': 'manual_override',
                'beats_ms': [0, 90, 180, 270],
              },
            },
            'provenance': {
              'analyzer': 'omp-mir-analyzer',
              'model_versions': {
                'tempo': stamp,
                if (!beatLoop) 'downbeat': stamp
              },
              if (mode != _Mp3Case.timingMissingReceipt || id == 19)
                'source_timing_receipt': {
                  'version': 1,
                  'source_sha256':
                      'sha256:${sha256.convert(bytes[wrongRendition && id == 27 ? 19 : id]!)}',
                  'encoded_bytes': bytes[id]!.length,
                  'source_rate_hz': 48000,
                  'source_frames': 96000,
                  'source_time_origin_frame':
                      mode == _Mp3Case.timingWrongOrigin && id == 27 ? 1 : 0,
                },
            },
          }),
          200);
    });
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
      if (options.uri.path == '/api/v1/playlists/7') {
        return handler.next(options);
      }
      final id = int.parse(options.uri.pathSegments[3]);
      if (id == 27) firstBCancel ??= options.cancelToken!;
      unawaited(options.cancelToken!.whenCancel.then((_) => cancelled.add(id)));
      handler.next(options);
    }));
    final api = ApiClient(storage: storage, dio: dio);
    final f = (await tester.runAsync(() async {
      if (checkpointEdits) {
        SharedPreferences.setMockInitialValues({});
        prefs = await SharedPreferences.getInstance();
        checkpoints = QueuePersistenceStore(prefs: Future.value(prefs!));
      }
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
          final retry = corruptRetry && signed.length == 3;
          final expiry = DateTime.now().toUtc().add(expiresDuringActivate
              ? const Duration(seconds: 12)
              : expireUrlBeforeClose
                  ? const Duration(seconds: 5)
                  : const Duration(minutes: 5));
          if (ids.contains(19)) selectedExpiry = expiry;
          return http.Response(
              jsonEncode({
                'urls': [
                  for (final id in ids)
                    {
                      'trackId': id,
                      'url':
                          'https://objects.invalid/$id.mp3?sig=${retry && id == 19 ? 'retry' : 'fixture'}',
                      'expiresAt': expiry.toIso8601String(),
                      'contentType': 'audio/mpeg',
                      'etag': switch (mode) {
                        _Mp3Case.ordinaryRecencyCorruptRetry
                            when retry && id == 19 =>
                          'fresh-remote-version',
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
          cacheStore: recencyFault ?? bridgeStore,
          pinOrdinaryCache: true,
          maxCacheBytes: evictBeforeLoad || replaceBeforeLoad
              ? cap
              : defaultPlaybackCacheMaxBytes,
          persistence: checkpoints,
          beforeVolume: () async {
            if (!holdSetup || setupEntered.isCompleted) return;
            setupEntered.complete();
            await releaseSetup.future;
          },
          signedUrls: service,
          now: () => now,
          beforeLoad: !heldActivate && !measuredHandback && recencyFault == null
              ? null
              : (uri, at) async {
                  if (heldActivate &&
                      ordinaryOpens.isNotEmpty &&
                      !loadEntered.isCompleted) {
                    loadEntered.complete();
                    await releaseLoad.future;
                  }
                  final file = uri.isScheme('file') ? File.fromUri(uri) : null;
                  final readable = file != null &&
                      file.existsSync() &&
                      listEquals(file.readAsBytesSync(), bytes[19]);
                  ordinaryOpens.add((uri: uri, at: at, readable: readable));
                },
          downloader: (url, path, {cancelToken, onProgress}) async {
            final id =
                int.parse(Uri.parse(url).pathSegments.single.split('.').first);
            reads.add(id);
            final payload = Uri.parse(url).queryParameters['sig'] == 'new'
                ? List<int>.filled(id == 99 ? cap - bytes[27]!.length : 128, 3)
                : bytes[id]!;
            await File(path).writeAsBytes(payload);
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
      expectSync(args['durationMs'], id == 19 ? aDuration : 2000);
      expectSync(args['encodedBytes'], bytes[id]!.length);
      expectSync(args['etag'], md5.convert(bytes[id]!).toString());

      if (mode == _Mp3Case.equalSizeCorruption && id == 19) {
        final changed = Uint8List.fromList(bytes[id]!);
        changed[15] ^= 1;
        originals[id]!.writeAsBytesSync(changed);
      }

      final timing = timingRoute || mode == _Mp3Case.fractionalExtent;
      if (timing) expectSync(args['timingSourceV1'], true);
      final worker =
          await Process.start(pathToDecoder(), [if (timing) '--timing-source']);
      worker.stdin.write(jsonEncode(args));
      await worker.stdin.close();
      final [result, error, status] = await Future.wait<Object>([
        utf8.decoder.bind(worker.stdout).join(),
        utf8.decoder.bind(worker.stderr).join(),
        worker.exitCode,
      ]);
      decodeStatuses.add(status as int);
      if (refusesAtDecoder) {
        expectSync(status, 2, reason: '$error');
        expectSync(File(args['output'] as String).existsSync(), false);
        return null;
      }
      expectSync(status, 0, reason: '$error');
      derived[id] = File(args['output'] as String);
      if (timing) return jsonDecode(result as String);
      return int.parse((result as String).trim());
    });
    final wire = _PairWire(replaceTiming ? 'replace' : 'b', f.wire,
        discoverStrips: true);
    const cursorMs = 375, cursorFrame = 18000.0;
    var bTimingFrame = cursorFrame;
    final activation = wire.rows['1'] as Map;
    activation['request']['sourceFrame'] = cursorFrame;
    activation['reply']['acceptedSourceFrame'] = cursorFrame;
    activation['reply']['sourceFrame'] = cursorFrame;
    wire.rows['2']['reply']['sourceFrame'] = cursorFrame + 2;
    if (replaceLoop) {
      // Keep the recorded Pause past the passive sample used for the loop.
      wire.rows['20']['reply']['sourceFrame'] = cursorFrame + 34;
    }
    Map? activateRequest;
    final calls = <String>[];
    final attempted = <String>[];
    final entered = Completer<void>(),
        preparing = Completer<void>(),
        releasePrepare = Completer<void>(),
        release = Completer<void>(),
        drainEntered = Completer<void>(),
        releaseDrain = Completer<void>();
    Object? wireError;
    // Model only the Runner boundary here; the no-HAL Continue-settled case
    // drives the real raw down, native Press/Release ACKs and reservation.
    var capturePair = false;
    int? hiddenTraversal;
    final pairRequests = <int>[];
    final pairReads = <String>[];
    var generationOffset = 4;
    final cue = _RangePhonesReplay();
    var cleanup = false, detached = false, refusedClose = false;
    Future<void>? removal;
    Future<void>? supersession;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      final args = Map<String, dynamic>.from(call.arguments as Map);
      if (observeTimingRoute && call.method == 'flx4RouteAuthority') return {};
      if (split) {
        if (call.method == 'prepare') {
          expectSync(args.remove('headphoneOutput'), _RangePhonesReplay.route);
        }
        if (call.method.startsWith('pfl') ||
            call.method == 'mixerSubmit' ||
            call.method == 'mixerObserve') {
          return cue.handle(call.method, args);
        }
      }
      if (loops != null) {
        if (jumps != null &&
            (call.method.startsWith('hotCue') ||
                call.method.startsWith('transportCue'))) {
          return jumps.handle(call.method, args);
        }
        final answer = loops.handle(call.method, args);
        if (answer != null) return answer;
        if (call.method == 'deckBObserve' &&
            wire._peerCursor != null &&
            (wire.count('deckBPlay') == 0 ||
                wire._peerCursor!['playing'] == true &&
                    wire.count('deckBPause') == 0 ||
                wire._peerCursor!['playing'] == false &&
                    wire.count('deckBPause') == 1 &&
                    (wire.count('deckBDetach') == 0 || loops.replaced))) {
          return _playlistWireGenerations(
              loops.cursor(wire._peerCursor!, 'B'), -generationOffset);
        }
      }
      if (timingRoute &&
          (call.method == 'djDeckFrame' ||
              sizes && call.method == 'djDeckPeaks' ||
              match != null && call.method == 'djDeckTempo')) {
        final accepted = args['slot'] == 'A'
            ? activation['reply'] as Map
            : wire._peerCursor!;
        for (final key in [
          'token',
          'outputEpoch',
          'sourceId',
          'generation',
          'assignmentSequence',
        ]) {
          expectSync(
              args[key],
              key == 'generation'
                  ? accepted[key] - generationOffset
                  : accepted[key]);
        }
        if (call.method == 'djDeckPeaks') {
          final file = derived[args['slot'] == 'A' ? 19 : 27]!;
          return {
            ...args,
            'status': 'measured',
            'sourceRateHz': 48000,
            'sourceFrames': 96000,
            'minMax':
                _queueWaveBins(ByteData.sublistView(file.readAsBytesSync())),
          };
        }
        if (match != null) return match.handle(call.method, args);
        return {
          ...args,
          'status': 'sample',
          'sourceRateHz': 48000,
          'sourceFrames': 96000,
          'sourceFrame': jump
              ? loops!.frames[args['slot']]
              : args['slot'] == 'B'
                  ? bTimingFrame
                  : cursorFrame,
          'baseRate': 1.0,
          'rate': 1.0,
          'minSpeed': .84,
          'maxSpeed': 1.16,
        };
      }
      calls.add(call.method);
      if (capturePair) {
        final cursor = wire._peerCursor!;
        if (call.method == 'primarySnapshot' || call.method == 'deckBObserve') {
          pairReads.add(call.method);
          final sample = call.method == 'deckBObserve'
              ? {
                  ...cursor,
                  if (hiddenTraversal != null)
                    'traversalRevision': hiddenTraversal
                }
              : wire._reply(wire.rows['2'] as Map);
          return _playlistWireGenerations({
            ...sample,
            'structuralSequence':
                hiddenTraversal ?? cursor['structuralSequence']
          }, -generationOffset);
        }
        if (call.method == 'primaryContinue') {
          pairRequests.add(args['peerTraversal'] as int);
          expectSync(args['peerTraversal'], cursor['traversalRevision']);
          expectSync(hiddenTraversal, isNot(args['peerTraversal']));
          return {
            'token': args['token'],
            'drained': false,
            'status': 'deferred'
          };
        }
      }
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
        return {...args, 'status': wrongPrepare ? 'drained' : 'not_admitted'};
      }
      if (cleanup) throw PlatformException(code: 'unavailable', details: {});
      try {
        if (measuredHandback && call.method == 'primaryVacancy') {
          return {
            ...args,
            'status': 'vacant',
            'vacancyCallbackGeneration': 0,
            'vacancyAcceptedGeneration': 0,
            'vacantContinue': true
          };
        }
        if (measuredHandback && call.method == 'primaryContinueVacant') {
          drainEntered.complete();
          await releaseDrain.future;
          return {
            'token': args['token'],
            'drained': true,
            'vacantTerminal': {
              'schema': 1,
              'outputEpoch': args['outputEpoch'],
              'structuralSequence': args['structuralSequence'],
              'vacancyCallbackGeneration': 0,
              'vacancyAcceptedGeneration': 0,
              'masterBlockFirstFrame': 4000,
              'masterBlockFrames': 64,
              'renderedFrames': 4064,
              'masterGain': 1.0,
              'slotA': {
                'sourceId': 19,
                'generation': args['generation'],
                'sourceRateHz': 48000,
                'sourceFrame': 145200.0,
                'playing': true,
                'traversalRevision': args['primaryTraversal'],
              },
            },
          };
        }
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
          final frames = fractional && id == 19 ? decodedFrames : 96000;
          expectSync(wave.lengthInBytes, 44 + frames * 4);
          expectSync(wave.getUint32(24, Endian.little), 48000);
          expectSync(wave.getUint32(40, Endian.little), frames * 4);
          int energy(int ch) => List.generate(
              480,
              (i) => wave
                  .getInt16(44 + 4 * (18000 + i) + 2 * ch, Endian.little)
                  .abs()).reduce((a, b) => a + b);
          final active = id == 19 ? 0 : 1;
          expectSync(energy(active), greaterThan(4 * energy(1 - active)));
          args['path'] = id == 19 ? 'old.wav' : 'b.wav';
          if (replaceTiming && id == 19) {
            generationOffset = 5 - (args['generation'] as int);
          }
        }
        if (call.method == 'activate') activateRequest = args;
        final reply = await wire.handle(MethodCall(
            call.method, _playlistWireGenerations(args, generationOffset)));
        if (replaceLoop &&
            call.method == 'deckBObserve' &&
            (reply as Map)['status'] == 'cursor' &&
            wire.count('deckBCommit') == 2) {
          loops!.replaced = true;
          loops.rev['B'] = reply['traversalRevision'] as int;
        }
        if (timingRoute && call.method == 'activate') {
          (reply as Map)['djDeckFrameVersion'] = 1;
          if (sizes) reply['djDeckPeaksVersion'] = 1;
          if (loops != null) {
            reply.addAll(<String, dynamic>{
              if (split) ...{'pflInputVersion': 1, 'flx4BrowseVersion': 1},
              if (jumps != null) 'hotCueVersion': 1,
              if (jump) 'transportCueVersion': 1,
              'manualLoopVersion': 1,
              'flx4BasicInput': true
            });
          }
        }
        if (fractional &&
            reply is Map &&
            reply['sourceId'] == 19 &&
            reply['sourceFrames'] == 96000) {
          reply['sourceFrames'] = wrongPrepare && call.method == 'prepare'
              ? decodedFrames - 1 // Same millisecond, wrong actual frames.
              : decodedFrames;
        }
        if (fractional && call.method == 'prepare') {
          preparing.complete();
          await releasePrepare.future;
        }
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
        if (loops != null && call.method == 'snapshot') {
          return _playlistWireGenerations(
              loops.cursor(reply as Map, 'A'), -generationOffset);
        }
        return _playlistWireGenerations(reply, -generationOffset);
      } catch (error) {
        wireError = error;
        rethrow;
      }
    });
    if (observeTimingRoute) {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    final timelineApi = independentMove
        ? ApiClient(
            storage: storage,
            dio: mockQueueDio((request) async {
              expectSync(request.method, 'GET');
              expectSync(request.headers['authorization'], 'Bearer fixture-a');
              if (request.url.path == '/api/v1/queue') {
                return http.Response('{"items":[]}', 200);
              }
              expectSync(request.url.path,
                  matches(r'^/api/v1/tracks/(19|27|33)/analysis$'));
              return http.Response('{"status":"pending"}', 200);
            }),
          )
        : null;
    if (timelineApi != null) {
      expect(timelineApi.captureRequestAuthSession().isCurrent, isTrue);
    }
    await _mountQueue(tester, state,
        theme: sizes || jump || matchBpm ? AppTheme.darkTheme : null,
        api: observeTimingRoute ? api : null,
        queueApi: timelineApi,
        location: '/playlists/7');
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
      await until(() => play.hitTestable().evaluate().isNotEmpty,
          'Mount saved playlist');
      if (recencyFault != null) recencyFault.armed = true;
      final firstPlay =
          corruptRetry ? await _submitMountedPlaylistPlay(tester) : null;
      if (firstPlay == null) await tap(play);
      if (recencyFault != null) {
        await until(() => recencyFault.failedTouchEntered.isCompleted,
            'Fail recency only after the issued cached MP3 row was selected');
        final row = f.store.entries[19]!;
        expect(row.localPath, originals[19]!.path);
        final selected = state.queue.singleWhere((item) => item.id == '19');
        final grant = issuedCachedQueueMp3Source(selected)!;
        expect(grant.path, row.localPath);
        expect(grant.isCurrent, isTrue);
        expect(ordinaryOpens, isEmpty);
        expect(state.isResolvingSignedUrl, isTrue);
        final corrupt = [...bytes[19]!]..[0] ^= 0xff;
        if (recencyAuthRetired || corruptRetry) {
          await tester.runAsync(() => originals[19]!.writeAsBytes(corrupt));
        }
        if (recencyAuthRetired) {
          await tester.runAsync(() => storage.saveTokens(
              accessToken: 'fixture-a', refreshToken: 'fixture-r'));
          expect(grant.authorizationCurrent, isFalse);
        }
        if (corruptRetry) recencyFault.rejectDelete = true;
        recencyFault.releaseFailedTouch.complete();
        await until(firstPlay?.completed ?? () => !state.isResolvingSignedUrl,
            'Settle playlist Play');
        expect(state.isResolvingSignedUrl, isFalse);
        expect(recencyFault.selectedTouches, 2);
        expect(f.store.entries[19], same(row),
            reason: 'the backing row survives the injected store failure');
        expect(signed, [
          [19, 27], // Fixture prewarm.
          [19, 27], // Mounted playlist Play; no refresh or rendition switch.
        ]);
        expect(reads, [19, 27], reason: 'no replacement transfer');
        final uri = originals[19]!.uri;
        if (corruptRetry) {
          expect(
              firstPlay!.outcome(),
              isA<StateError>().having((e) => e.message, 'message',
                  'The selected Queue cache row is no longer available'));
          expect(recencyFault.rejectedDeletes, 1);
          expect(ordinaryOpens, isEmpty,
              reason: 'the first Play refused the bad bytes');
          expect(f.plays, isEmpty);
          expect(state.isPlaying, isFalse);
          expect(originals[19]!.readAsBytesSync(), corrupt);
          // The second deliberate Play gets fresh descriptors and healthy
          // touches, but the failed delete has left those same bad bytes.
          recencyFault.armed = false;
          await until(() => play.hitTestable().evaluate().isNotEmpty,
              'Remount Ordinary Play after refusal');
          expect(await _runMountedPlaylistPlay(tester), isNull);
          expect(signed.length, 3);
          expect(state.isResolvingSignedUrl, isFalse);
          final remote = Uri.parse('https://objects.invalid/19.mp3?sig=retry');
          expect(ordinaryOpens, [(uri: remote, at: 0, readable: false)],
              reason: 'the same bad local pathname must not reach Voice.load');
          expect(f.plays, [(source: remote, at: 0)]);
          expect(signed.last, [19, 27]);
          expect(reads, [19, 27]);
          expect(recencyFault.rejectedDeletes, 1);
          expect(f.store.entries[19], same(row));
          expect(originals[19]!.readAsBytesSync(), corrupt);
          expect(grant.localReadCurrent, isFalse);
        } else if (recencyAuthRetired) {
          expect(originals[19]!.readAsBytesSync(), corrupt,
              reason: 'retired issuer cannot invalidate the cache row');
          expect(ordinaryOpens, isEmpty);
          expect(f.plays, isEmpty);
          expect(state.isPlaying, isFalse);
        } else {
          expect(ordinaryOpens, [(uri: uri, at: 0, readable: true)]);
          expect(f.plays, [(source: uri, at: 0)]);
          expect(state.isPlaying, isTrue);
        }
        return;
      }
      await until(() => state.isPlaying, 'Play prewarmed A');
      final queueIds = state.snapshot.cues.map((c) => c.queueItemId).toList();
      final [a, upperB, ...siblings] = state.snapshot.cues;
      final b = split ? siblings.single : upperB;
      expect(siblings, hasLength(replaceTiming || split ? 1 : 0));
      if (split) {
        expect(upperB.trackId, b.trackId);
        expect(upperB.queueItemId, isNot(b.queueItemId));
      }
      if (replaceTiming) {
        final sibling = siblings.single;
        expect(sibling.trackId, b.trackId);
        expect(sibling.queueItemId, isNot(b.queueItemId));
      }
      expect(f.plays, [(source: originals[19]!.uri, at: 0)]);
      expect(a.queueItemId, isNot(b.queueItemId));
      expect([a.sourceDuration.inMilliseconds, b.sourceDuration.inMilliseconds],
          [aDuration, 2000]);
      if (checkpointEdits) {
        await until(() => prefs!.containsKey(QueuePersistenceStore.storageKey),
            'Commit the safe original Queue');
        safeCheckpoint = prefs!.getString(QueuePersistenceStore.storageKey);
      }
      await tap(find.byTooltip('Open queue'));
      await until(() => _rk('queue_dj_view_switch').evaluate().isNotEmpty,
          'Open Queue');
      await tap(_rk('queue_dj_view_switch'));
      final start = _rk('queue_dj_activate');
      await until(() => start.evaluate().isNotEmpty, 'Open DJ');
      expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
      expect(calls, isEmpty);
      Future<void> advance(int ms) => tester.runAsync(() async {
            now = now.add(Duration(milliseconds: ms - f.clock.positionMs));
            f.voices.singleWhere((voice) => voice.isPlaying).localPositionMs =
                ms;
            f.clock.tickForTest();
          });
      await advance(fractional ? 200 : cursorMs);
      expect(f.clock.positionMs, fractional ? 200 : cursorMs);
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
      if (split) {
        await tap(_rk('queue_dj_headphone_output'));
        final output = find.text('Fixture FLX4 · 48000 Hz');
        await until(
            () => output.evaluate().isNotEmpty, 'select discrete output');
        await tap(output);
        await _routeFrames(tester);
        await until(
            () =>
                state.nextHeadphoneOutput?.uid == 'fixture:flx4' &&
                start.hitTestable().evaluate().isNotEmpty,
            'split choice before Start');
      }
      await tap(start);
      final unavailable = find.text('DJ unavailable for this track');
      final deckA = _rk('queue_dj_assignment_A_${a.queueItemId}');
      if (fractional) {
        await until(
            () => preparing.isCompleted || unavailable.evaluate().isNotEmpty,
            'Reach real decoder success and hold native Prepare');
        expect(decodeStatuses, [0],
            reason: 'checksum-verified fractional MP3 must decode');
        expect(calls, ['prepare']);
        expect(f.plays, [(source: originals[19]!.uri, at: 0)]);
        await advance(cursorMs);
        expect(f.clock.positionMs, cursorMs);
        releasePrepare.complete();
        if (wrongPrepare) {
          await until(
              () => find
                  .text('DJ output could not be confirmed')
                  .evaluate()
                  .isNotEmpty,
              'Reject the same-bin wrong native Prepare frame count');
          expect(calls, ['prepare']);
          expect(deckA, findsNothing);
          expect(
              f.voices
                  .singleWhere((voice) => voice.isPlaying)
                  .currentLocalPositionMs,
              cursorMs);
          expect(derived[19]!.existsSync(), isTrue);
          await tester.runAsync(state.returnToLegacyQueueBackend);
          expect(calls, ['prepare', 'recoverPrepare']);
          expect(derived[19]!.existsSync(), isFalse);
          return;
        }
      }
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
              _ when refusesAtDecoder => [2],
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
      final source = state.signedQueueWaveformSource(
        DesktopDjSlot.a,
        state.snapshot.cues.singleWhere((cue) => cue.cueId == a.cueId),
        primary: null,
        peer: null,
      );
      expect(source, isNotNull);
      final proof = source!.timingSource;
      if (timingRoute || mode == _Mp3Case.fractionalExtent) {
        expect(source.extent,
            (rateHz: 48000, frames: timingRoute ? 96000 : decodedFrames));
        expect(proof?.trackId, 19);
        expect(proof?.sha256, 'sha256:${sha256.convert(bytes[19]!)}');
        expect(proof?.encodedBytes, bytes[19]!.length);
      } else {
        expect(proof, isNull,
            reason: 'integer-only Runner has no source proof');
      }
      if (measuredHandback) {
        if (expireUrlBeforeClose) {
          final remaining = selectedExpiry!.difference(DateTime.now().toUtc());
          expect(remaining, greaterThan(Duration.zero));
          await tester.runAsync(() => Future<void>.delayed(
              remaining + const Duration(milliseconds: 20)));
          expect(DateTime.now().toUtc().isBefore(selectedExpiry!), isFalse);
        }
        final continueButton = _rk('queue_dj_continue');
        expect(
            tester.widget<FilledButton>(continueButton).onPressed, isNotNull);
        final signedBeforeContinue = List<List<int>>.of(signed);
        if (bridgeStore != null) {
          var current = true;
          bridgeStore.armed = true;
          final before = calls.length;
          await tester.runAsync(() async {
            final attempt =
                state.continueQueueFromDj(null, routeCurrent: () => current);
            try {
              await bridgeStore.hold.waitUntilEntered();
              current = false;
            } finally {
              bridgeStore.hold.release.complete();
            }
            // Do not wait on the held Close in a broken implementation.
            await Future.any([attempt, drainEntered.future]);
            expect(
                calls.skip(before).where((m) =>
                    m.startsWith('primaryContinue') ||
                    m == 'park' ||
                    m == 'close'),
                isEmpty,
                reason: 'superseded during bridge acquisition');
            expect(await attempt, false);
            expect(state.signedQueueDeckHostReady, true);
          });
        }
        await tap(continueButton);
        await until(
            () => drainEntered.isCompleted, 'Hold cached terminal Close');
        final clear = mode == _Mp3Case.measuredContinueCacheCleared;
        if (clear) await tester.runAsync(f.cache.clear);
        if (retireAuthDuringClose) {
          await tester.runAsync(() => storage.saveTokens(
              accessToken: 'fixture-a', refreshToken: 'fixture-r'));
        }
        expect(derived[19]!.existsSync(), isTrue);
        expect(originals[19]!.existsSync(), isTrue);
        expect(state.snapshot.cues[1].timelineStart.inMilliseconds, 2000);
        holdSetup = evictBeforeLoad || replaceBeforeLoad;
        releaseDrain.complete();
        if (holdSetup) {
          await until(() => setupEntered.isCompleted,
              'Hold ordinary voice before source resolution');
          expect(derived[19]!.existsSync(), isFalse);
          expect(ordinaryOpens, hasLength(1));
          final id = evictBeforeLoad ? 99 : 19;
          final descriptor = SignedAudioDescriptor(
              trackId: id,
              url: 'https://objects.invalid/$id.mp3?sig=new',
              etag: 'replacement',
              sizeBytes: evictBeforeLoad ? cap - bytes[27]!.length : 128,
              expiresAt: DateTime.utc(2030),
              contentType: 'audio/mpeg');
          await tester
              .runAsync(() => f.cache.warm(id, descriptor, protect: {27}));
          if (evictBeforeLoad) {
            expect(f.store.entries[19]?.localPath, originals[19]!.path,
                reason: 'the drained native pin must bridge the ordinary gap');
            expect(f.store.entries, isNot(contains(99)));
          } else {
            expect(f.store.entries[19]!.etag, 'replacement');
          }
          releaseSetup.complete();
        }
        final refuse = clear || replaceBeforeLoad || retireAuthDuringClose;
        await until(
            () =>
                !state.signedQueueTransportInUse &&
                (find.text('Queue did not resume').evaluate().isNotEmpty ||
                    f.plays.length == 2 && state.isPlaying),
            'Finish cached handback');
        expect(state.snapshot.currentCueId, a.cueId);
        expect(derived[19]!.existsSync(), isFalse);
        final original = (source: originals[19]!.uri, at: 0);
        if (refuse) {
          expect(ordinaryOpens, [(uri: original.source, at: 0, readable: true)],
              reason: 'a retired cache pathname must never reach Voice.load');
          expect(state.isPlaying, isFalse);
          expect(f.plays, [original]);
          expect(state.snapshot.cues[1].timelineStart.inMilliseconds, 2000);
          if (clear || replaceBeforeLoad) {
            expect(originals[19]!.existsSync(), isFalse,
                reason: 'the refused handback must release its exact bridge');
          }
        } else {
          expect(f.plays, [original, (source: original.source, at: 3025)]);
          expect(ordinaryOpens, [
            (uri: original.source, at: 0, readable: true),
            (uri: original.source, at: 3025, readable: true),
          ]);
          expect(state.position.inMilliseconds, 3025);
          expect(state.snapshot.cues[1].timelineStart.inMilliseconds, 3500);
          expect(signed, signedBeforeContinue,
              reason: 'cached Play consumes no remote URL');
          if (evictBeforeLoad) {
            final result = (await tester.runAsync(f.cache.clear))!;
            expect(result.deferredFiles, 1);
            expect(originals[19]!.existsSync(), isTrue);
            await tester.runAsync(state.retireAccount);
            expect(originals[19]!.existsSync(), isFalse);
          }
        }
        Future<void> checkRetainedCheckpoint() async {
          // The fixture's debounce lives in the real zone with the commands.
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 550)));
          await tester.runAsync(prefs!.reload);
          expect(prefs!.getString(QueuePersistenceStore.storageKey),
              safeCheckpoint);
        }

        if (independentCheckpoint) {
          await checkRetainedCheckpoint();
          await tester.runAsync(() async {
            await state.pause();
            await state.enqueue(
                {'id': 19, 'title': 'Same track sibling', 'duration': 2});
            final sibling = state.snapshot.cues.singleWhere((cue) =>
                cue.trackId == a.trackId && cue.queueItemId != a.queueItemId);
            await state.removeFromQueueByQueueItemId(sibling.queueItemId);
          });
          await checkRetainedCheckpoint();
          expect(state.snapshot.cues.first.queueItemId, a.queueItemId);
          expect(state.snapshot.cues.first.sourceEnd.inMilliseconds, 3500);
          await tester.runAsync(() async {
            await state.reorderPlaybackQueue(0, 1);
            await state.skipToIndex(0);
            await state.setShuffleEnabled(true);
          });
          expect(state.snapshot.cues.first.queueItemId, b.queueItemId);
          expect(state.snapshot.cues.first.timelineStart, Duration.zero);
          final loadAck = f.pool.loadAck = _Hold('loadMix', null);
          final seekAck = _Hold('seek', null);
          late Future<void> removing;
          await tester.runAsync(() async {
            removing = state.removeFromQueueByQueueItemId(a.queueItemId);
          });
          try {
            await until(() => loadAck.entered.isCompleted,
                'Hold independent model ACK');
            await checkRetainedCheckpoint();
            f.clock.seekAck = seekAck;
            loadAck.release.complete();
            await until(
                () => seekAck.entered.isCompleted, 'Hold independent seek ACK');
            await checkRetainedCheckpoint();
          } finally {
            if (!loadAck.release.isCompleted) loadAck.release.complete();
            seekAck.release.complete();
            await tester.runAsync(() => removing);
          }
          await until(
              () =>
                  prefs!.getString(QueuePersistenceStore.storageKey) !=
                  safeCheckpoint,
              'Commit independent survivor with Shuffle still on');
          final survivor = (await tester.runAsync(checkpoints!.load))!;
          expect(survivor.shuffleEnabled, isTrue);
          expect(survivor.session!.clips.single.queueItemId, b.queueItemId);
          expect(survivor.session!.clips.single.timelineStartMs, 0);
          await tester.runAsync(() => state.setQueueTrimEndMs(0, 1800));
          await until(
              () => prefs!
                  .getString(QueuePersistenceStore.storageKey)!
                  .contains('1800'),
              'Commit authored survivor edit');
          final fresh = (await tester.runAsync(() async {
            await prefs!.reload();
            final raw = prefs!.getString(QueuePersistenceStore.storageKey)!;
            SharedPreferences.setMockInitialValues(
                {QueuePersistenceStore.storageKey: raw});
            return _Fixture.create(binding,
                startPlaying: false,
                persistence: QueuePersistenceStore(
                    prefs: SharedPreferences.getInstance()));
          }))!;
          final restored = fresh.state.snapshot.cues.single;
          expect(restored.queueItemId, b.queueItemId);
          expect(restored.cueId, b.cueId);
          expect(restored.timelineStart, Duration.zero);
          expect(restored.sourceEnd.inMilliseconds, 1800);
          expect(fresh.state.shuffleEnabled, isTrue);
          expect(fresh.plays, isEmpty);
        }
        if (dependentCheckpoint) {
          Map<String, Object> track(int id) =>
              {'id': id, 'title': 'Ordinary $id', 'duration': 2};
          int start(String id) => state.snapshot.cues
              .singleWhere((cue) => cue.queueItemId == id)
              .timelineStart
              .inMilliseconds;
          late String independent;
          await tester.runAsync(() async {
            await state.pause();
            await state.enqueue(track(33)); // A, independent candidate, B
            independent = state.snapshot.cues
                .singleWhere((c) => c.trackId == '33')
                .queueItemId;
            await state.reorderPlaybackQueue(1, 0);
            await state.reorderPlaybackQueue(1, 2); // physical: 33, B, A
            await state.skipToIndex(0);
            await state.setShuffleEnabled(true); // traversal: 33, A, B
          });
          expect(start(independent), 0);
          expect(start(a.queueItemId), 2000);
          expect(start(b.queueItemId), 5500);
          await tester.runAsync(
              () => state.removeFromQueueByQueueItemId(a.queueItemId));
          expect(start(b.queueItemId), 5500);
          await checkRetainedCheckpoint();
          if (independentMove) {
            await tester.runAsync(() =>
                state.setQueueTrimEndMsByQueueItemId(b.queueItemId, 1800));
            expect(state.snapshot.cues.last.sourceEnd.inMilliseconds, 1800);
            await checkRetainedCheckpoint();
            // Vacant Continue has already returned the mounted Queue to List.
            final timelineView = find.byTooltip('Timeline view').hitTestable();
            await until(() => timelineView.evaluate().length == 1,
                'Mount Queue List view controls after vacant Continue');
            expect(_rk('queue_dj_return_list'), findsNothing);
            await tap(timelineView);
            final editor = find.byType(StackedWaveformTimeline);
            final options = _rk('timeline_options_fab').hitTestable();
            await until(
                () =>
                    editor.evaluate().length == 1 &&
                    options.evaluate().length == 1,
                'Mount Queue Timeline options');
            await tap(options);
            final free = _rk('timeline_snap_free');
            final hitFree = free.hitTestable();
            await until(
                () => hitFree.evaluate().length == 1, 'Mount Free snap option');
            await tap(hitFree);
            await until(
                () =>
                    tester.widget<ChoiceChip>(free).selected &&
                    tester
                            .widget<StackedWaveformTimeline>(editor)
                            .transitionSnapMode
                            .name ==
                        'free',
                'Publish Free in both the mounted control and Queue session');
            Navigator.of(tester.element(free)).pop();
            await until(
                () => free.evaluate().isEmpty, 'Dismiss Timeline options');
            // Short clips share native handles and the default zoom cannot
            // express an exact 900ms drag reliably. Submit the exact editor
            // event through the real mounted QueueScreen callback.
            Future<void> editStart(int ms) {
              final timeline = tester.widget<StackedWaveformTimeline>(editor);
              final track = [
                timeline.previousTrack,
                timeline.currentTrack,
                ...timeline.upcomingTracks
              ]
                  .whereType<QueueTrack>()
                  .singleWhere((track) => track.queueItemId == b.queueItemId);
              final action = timeline.onTimelineStartChanged!;
              return Future<void>.sync(() => action(track, ms));
            }

            await tester.runAsync(() => editStart(5500));
            expect(start(b.queueItemId), 5500);
            await checkRetainedCheckpoint();

            final loadAck = f.pool.loadAck = _Hold('loadMix', null);
            final seekAck = _Hold('seek', null);
            late Future<void> moving;
            await tester.runAsync(() async {
              moving = editStart(4600);
            });
            try {
              await until(() => loadAck.entered.isCompleted,
                  'Hold independent placement model ACK');
              await checkRetainedCheckpoint();
              f.clock.seekAck = seekAck;
              loadAck.release.complete();
              await until(() => seekAck.entered.isCompleted,
                  'Hold independent placement seek ACK');
              await checkRetainedCheckpoint();
            } finally {
              if (!loadAck.release.isCompleted) loadAck.release.complete();
              seekAck.release.complete();
              await tester.runAsync(() => moving);
            }

            expect(start(b.queueItemId), 4600);
            await until(
                () =>
                    prefs!.getString(QueuePersistenceStore.storageKey) !=
                    safeCheckpoint,
                'Save the acknowledged independent placement');
            final fresh = (await tester.runAsync(() async {
              await prefs!.reload();
              final raw = prefs!.getString(QueuePersistenceStore.storageKey)!;
              expect(raw, isNot(safeCheckpoint));
              final saved = QueueSnapshot.decode(raw);
              expect((await checkpoints!.load()).toJson(), saved.toJson());
              expect(saved.shuffleEnabled, isTrue);
              expect(saved.session!.transitionSnapMode.name, 'free');
              expect(saved.toJson()['shuffleTraversal'],
                  [independent, b.queueItemId]);
              expect((saved.currentIndex, saved.positionMs), (0, 0));
              expect(saved.session!.toJson()['explicitPlacementClipIds'],
                  contains(b.cueId));
              expect(
                  saved.session!.clips.map(
                      (c) => (c.queueItemId, c.timelineStartMs, c.sourceEndMs)),
                  [(independent, 0, 2000), (b.queueItemId, 4600, 1800)]);
              SharedPreferences.setMockInitialValues(
                  {QueuePersistenceStore.storageKey: raw});
              return _Fixture.create(binding,
                  startPlaying: false,
                  persistence: QueuePersistenceStore(
                      prefs: SharedPreferences.getInstance()));
            }))!;
            expect(fresh.state.snapshot.cues.map((c) => c.queueItemId),
                [independent, b.queueItemId]);
            final restored = fresh.state.snapshot.cues.last;
            expect(restored.cueId, b.cueId);
            expect(restored.timelineStart.inMilliseconds, 4600);
            expect(restored.sourceEnd.inMilliseconds, 1800);
            expect(fresh.state.shuffleEnabled, isTrue);
            expect(fresh.state.transitionSnapMode.name, 'free');
            expect(
                fresh.state.snapshot.currentCueId,
                state.snapshot.cues
                    .singleWhere((c) => c.queueItemId == independent)
                    .cueId);
            expect(
                state.snapshot.currentCueId, fresh.state.snapshot.currentCueId);
            expect(state.position, Duration.zero);
            expect(fresh.state.position, Duration.zero);
            expect(fresh.state.nextQueueIndexInPlayOrder(0), 1);
            expect(fresh.state.isPlaying, isFalse);
            expect(fresh.plays, isEmpty);
            return;
          }
          await tester.runAsync(() async {
            await state.skipToIndex(1);
            await state
                .enqueue(track(34)); // insertion retains the dependent prefix
          });
          final after = state.snapshot.cues
              .singleWhere((c) => c.trackId == '34')
              .queueItemId;
          expect(start(after), 7500);
          await checkRetainedCheckpoint();
          await tester.runAsync(() async {
            await state.skipToIndex(0);
            await state.playNext(track(35)); // reflow from independent row 33
          });
          final inserted = state.snapshot.cues
              .singleWhere((c) => c.trackId == '35')
              .queueItemId;
          expect([
            for (final id in [independent, inserted, b.queueItemId, after])
              start(id)
          ], [
            0,
            2000,
            4000,
            6000
          ]);
          await until(
              () =>
                  prefs!.getString(QueuePersistenceStore.storageKey) !=
                  safeCheckpoint,
              'Commit the independently reflowed insertion before any edit');
          final settled = (await tester.runAsync(checkpoints!.load))!;
          expect(settled.shuffleEnabled, isTrue);
          expect(
              settled.session!.clips
                  .map((c) => (c.queueItemId, c.timelineStartMs)),
              [
                (independent, 0),
                (inserted, 2000),
                (b.queueItemId, 4000),
                (after, 6000)
              ]);
        }
        return;
      }
      if (mode == _Mp3Case.pairedPinTraversal) {
        await tester.runAsync(() async {
          final peer = await state.loadSignedQueuePeer(b.queueItemId,
              routeCurrent: () => true, selectionCurrent: () => true);
          expect(peer, isNotNull);
          capturePair = true;
          final pin = bridgeStore!;
          pin.armed = true;
          final before = f.plays.length;
          final attempt = state.continueQueueFromDj(null,
              peer: peer, routeCurrent: () => true);
          try {
            await pin.hold.waitUntilEntered();
            expect(pairRequests, isEmpty);
            expect(pairReads, ['primarySnapshot', 'deckBObserve']);
            hiddenTraversal =
                (wire._peerCursor!['structuralSequence'] as int) + 2;
          } finally {
            pin.hold.release.complete();
          }
          expect(await attempt, false);
          expect(pairReads, ['primarySnapshot', 'deckBObserve']);
          expect(pairRequests, [wire._peerCursor!['traversalRevision']]);
          expect(calls.where((m) => m == 'close' || m == 'park'), isEmpty);
          expect(state.signedQueueDeckHostReady, true);
          expect(f.plays, hasLength(before));
        });
        return;
      }
      final deckB = _rk('queue_dj_assignment_B_${b.queueItemId}');
      if (sizes) {
        tester.view.physicalSize = const Size(1280, 740);
        await until(
            () => loops!.enabled(tester, 'A', 'four'), 'A before loading B');
        expect(loops!.enabled(tester, 'B', 'four'), false);
        await _routeCapture(tester, 'loop-empty-1280');
        tester.view.physicalSize = const Size(1440, 900);
        await _routeFrames(tester);
      }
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
      if (timingRoute) {
        await until(() => analysisRequests.contains(27),
            'Request authenticated details for both acknowledged assignments');
        final a = _rk('queue_dj_beat_notches_A');
        final b = _rk('queue_dj_beat_notches_B');
        await until(() => a.evaluate().isNotEmpty, 'Paint A while B GET holds');
        expect(b, findsNothing);
        if (loops != null) {
          await until(
              () => loops.enabled(tester, 'A', 'four'), 'A qualified command');
          expect(loops.enabled(tester, 'B', 'four'), false);
          expect(loops.choices(tester, 'B'), isEmpty);
          if (jumps != null) {
            await until(() => jumps.enabled(tester, 'A'), 'Jump A ready');
            expect(jumps.enabled(tester, 'B'), false);
          }
          loops.send('B', 'range');
          await until(() => loops.offer == null, 'drop unqualified physical B');
          expect(loops.submits, isEmpty);
        }
      }
      await tap(_rk('queue_dj_play_B'));
      await until(() => find.byTooltip('Pause Deck B').evaluate().isNotEmpty,
          'Explicit B Play');
      if (timingRoute) {
        final a = _rk('queue_dj_beat_notches_A');
        final b = _rk('queue_dj_beat_notches_B');
        final bCount = _rk('queue_dj_beat_count_B');
        final visit = tester
            .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
            .visit;
        final bSource = visit.waveformSource(DesktopDjSlot.b)!;
        expect(bSource.extent, source.extent);
        expect(bSource.timingSource?.trackId, 27);
        expect(bSource.timingSource?.sha256,
            'sha256:${sha256.convert(bytes[27]!)}');
        expect(bSource.timingSource?.sha256, isNot(proof?.sha256));
        expect(bSource.timingSource?.encodedBytes, proof?.encodedBytes);
        DesktopDjBeatNotches paint(Finder finder) =>
            tester.widget<CustomPaint>(finder).painter! as DesktopDjBeatNotches;
        String? phaseB() => tester
            .widget<Semantics>(
                find.descendant(of: bCount, matching: find.byType(Semantics)))
            .properties
            .value;
        final painterA = paint(a);
        if (match != null) {
          await match.exercise(tester, mode, firstB, firstBReturned, visit,
              siblings.singleOrNull?.queueItemId);
        } else if (replaceTiming) {
          VoidCallback? retiredPress, retiredChoice, retiredJump;
          if (replaceLoop) {
            firstB.complete();
            await until(
                () => loops!.enabled(tester, 'B', 'four'), 'Original B loop');
            await tap(loops!.button('B', 'size_8'));
            await _routeFrames(tester);
            retiredPress = tester
                .widget<OutlinedButton>(loops.button('B', 'eight'))
                .onPressed!;
            retiredChoice = tester
                .widget<TextButton>(loops.button('B', 'size_2'))
                .onPressed!;
            retiredJump =
                tester.widget<OutlinedButton>(jumps!.button('B')).onPressed!;
          }
          // Follow the captured native play/pause/replace ordering. The first
          // timing read either holds or already granted a loop for these bytes.
          for (final (side, verb, settles) in [
            ('A', 'Pause', 'Play'),
            ('A', 'Play', 'Pause'),
            ('B', 'Pause', 'Play'),
          ]) {
            await tap(find.byTooltip('$verb Deck $side'));
            await until(
                () =>
                    find.byTooltip('$settles Deck $side').evaluate().isNotEmpty,
                'Settle deliberate $verb $side independently of HTTP');
          }
          expect(analysisRequests, [19, 27]);
          final replacement = siblings.single;
          final load = _rk('queue_dj_load_B_${replacement.queueItemId}');
          expect(tester.widget<OutlinedButton>(load).enabled, true);
          await tap(load);
          await until(
              () => _rk('queue_dj_assignment_B_${replacement.queueItemId}')
                  .evaluate()
                  .isNotEmpty,
              'Acknowledge same-byte B replacement');
          await until(() => b.evaluate().isNotEmpty,
              'Paint fresh B before releasing old data');
          final successor = visit.waveformSource(DesktopDjSlot.b)!;
          expect(successor.key, isNot(bSource.key));
          expect(successor.timingSource?.sha256, bSource.timingSource?.sha256);
          expect(successor.extent, bSource.extent);
          expect(paint(b).grid.key, successor.key);
          expect(phaseB(), 'Beat 4 of 4, cycle 4 of 16');
          expect(firstBReturned.isCompleted, replaceLoop);
          expect(cancelled, [27]);
          final fresh = paint(b).grid;
          // Deliberate A pause/play may legitimately move its center. Capture
          // the settled painter immediately before delivering stale B data.
          final beforeLateA = paint(a);
          if (replaceLoop) {
            await until(
                () => loops!.enabled(tester, 'B', 'four'), 'Fresh B loop');
            retiredChoice!();
            retiredPress!();
            retiredJump!();
            await _routeFrames(tester);
            expect(jumps!.submits, isEmpty);
            expect(jumps.enabled(tester, 'B'), true);
            expect(loops!.enabled(tester, 'B', 'four'), true);
            expect(loops.submits, isEmpty);
          } else {
            firstB.complete();
          }
          await until(
              () => firstBReturned.isCompleted, 'Return old B response');
          await _routeFrames(tester);
          expect(paint(b).grid, same(fresh));
          expect(paint(a).shouldRepaint(beforeLateA), isFalse);
          expect(phaseB(), 'Beat 4 of 4, cycle 4 of 16');
          expect(wire.count('deckBDetach'), 1);
          expect(wire.count('deckBCommit'), 2);
          expect(analysisRequests, [19, 27, 27]);
        } else if (leaveTiming) {
          final list = _rk('queue_dj_return_list');
          final title = find.text('Return to Queue paused?');
          // A paused output-owner snapshot is a read, not a transport action.
          List<String> actions() =>
              calls.where((call) => call != 'snapshot').toList();
          final beforePrompt = actions();
          final view = find.byType(DesktopQueueDjView);
          final queueRoute = ModalRoute.of(tester.element(view));
          expect(firstBCancel?.isCancelled, isFalse);
          await tap(list);
          final cutBeforeFrame = firstBCancel!.isCancelled;
          await until(
              () => title.evaluate().isNotEmpty, 'Open real List prompt');
          final prompt = ModalRoute.of(tester.element(title))!;
          expect(prompt.navigator,
              Navigator.of(tester.element(view), rootNavigator: true));
          expect(prompt.navigator, isNot(queueRoute!.navigator));
          expect(queueRoute.isCurrent, isTrue);
          expect(visit.waveformSource(DesktopDjSlot.b), isNull);
          if (!acrossPrompt) {
            firstB.complete();
            await until(
                () => firstBReturned.isCompleted, 'Settle old B under prompt');
          }
          await _routeFrames(tester);
          expect(analysisRequests, [19, 27]);
          expect(a, findsNothing);
          expect(b, findsNothing);
          expect(actions(), beforePrompt);
          await tap(find.widgetWithText(TextButton, 'Cancel'));
          await until(
              () => title.evaluate().isEmpty, 'Dismiss actual List prompt');
          expect(visit.waveformSource(DesktopDjSlot.b)?.key, bSource.key);
          await until(
              () => analysisRequests.where((id) => id == 27).length == 2,
              'Cancel must dispatch a fresh B detail read for the same assignment');
          expect(cutBeforeFrame, isTrue,
              reason:
                  'List intent retires B without waiting for a route frame');
          expect(firstBReturned.isCompleted, !acrossPrompt);
          if (acrossPrompt) {
            firstB.complete();
            await until(() => firstBReturned.isCompleted,
                'Settle pre-prompt B after Cancel');
          }
          await _routeFrames(tester);
          expect(cancelled.where((id) => id == 27), [27]);
          expect(b, findsNothing);
          expect(phaseB(), 'Unavailable');
          secondB.complete();
          await until(
              () => b.evaluate().isNotEmpty, 'Paint fresh post-Cancel B');
          expect(paint(b).grid.key, bSource.key);
          expect(paint(b).grid.phaseAt(0), (barBeat: 0, cycleBeat: 0));
          expect(phaseB(), 'Beat 4 of 4, cycle 4 of 16');
          await _routeFrames(tester);
          expect(analysisRequests, [19, 27, 19, 27]);
          expect(actions(), beforePrompt);
          expect(find.byTooltip('Pause Deck B'), findsOneWidget);
        } else if (mode == _Mp3Case.timingRouteRetired) {
          Future<void> cover(int retired) async {
            final routeContext =
                tester.element(find.byType(DesktopQueueDjView));
            unawaited(showDialog<void>(
              context: routeContext,
              useRootNavigator: false,
              builder: (context) => AlertDialog(
                content: const Text('Route retirement control'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Dismiss timing control'))
                ],
              ),
            ));
            await until(
                () => cancelled.where((id) => id == 27).length == retired,
                'Cancel on covered route');
            expect(a, findsNothing);
            expect(b, findsNothing);
            await tap(find.text('Dismiss timing control'));
          }

          await cover(1);
          await until(() => analysisRequests.length == 4,
              'Dispatch second B while first adapter still holds');
          await cover(2);
          await until(() => a.evaluate().isNotEmpty,
              'Independent A admitted after another route retirement');
          for (var i = 0; i < 4; i++) {
            await _routeFrames(tester);
          }
          expect(b, findsNothing);
          expect(analysisRequests, [19, 27, 19, 27, 19]);
          firstB.complete();
          await until(() => b.evaluate().isNotEmpty,
              'Coalesced current B reads only after old wire settlement');
          final renewed = paint(b).grid;
          expect(renewed.key, bSource.key);
          expect(firstBReturned.isCompleted, isTrue);
          secondB.complete();
          await _routeFrames(tester);
          expect(paint(b).grid, same(renewed));
          expect(analysisRequests, [19, 27, 19, 27, 19, 27]);
        } else if (mode == _Mp3Case.timingAccountRetired) {
          final lateJump =
              tester.widget<OutlinedButton>(jumps!.button('A')).onPressed!;
          final latePress = tester
              .widget<OutlinedButton>(loops!.button('A', 'four'))
              .onPressed!;
          await tester.runAsync(() => storage.saveTokens(
              accessToken: 'fixture-new', refreshToken: 'fixture-new-refresh'));
          latePress();
          lateJump();
          await until(() => cancelled.contains(27), 'Cancel on account intent');
          expect(jumps.submits, isEmpty);
          expect(loops.submits, isEmpty,
              reason: 'captured command may not borrow renewed credentials');
          firstB.complete();
          await until(() => firstBReturned.isCompleted, 'Return old account B');
          await _routeFrames(tester);
          expect(a, findsNothing);
          expect(b, findsNothing);
          expect(analysisRequests, [19, 27]);
        } else if (observedTiming) {
          firstB.complete();
          await until(() => b.evaluate().isNotEmpty, 'Paint only proved B');
          expect(paint(b).grid.key, bSource.key);
          if (loops != null) {
            expect(phaseB(), 'Unavailable',
                reason: '4 beats require no inferred meter or downbeat');
            final held = tester
                .widget<OutlinedButton>(loops.button('B', 'four'))
                .onPressed!;
            loops.frames['B'] = 90000.0;
            await until(() => !loops.enabled(tester, 'B', 'four'),
                'missing fourth successor marker');
            if (sizes) {
              expect(loops.choices(tester, 'B'), [1]);
              await tap(loops.button('B', 'size_2'));
              await tap(loops.button('B', 'four'));
              expect(loops.button('B', 'four'), findsOneWidget);
            }
            held();
            loops.send('B', 'range');
            await until(() => loops.offer == null, 'past-grid contact');
            expect(loops.submits, isEmpty);
            loops.frames['B'] = 18000.0;
            if (jump) {
              await jumps!.exercise(tester, until, tap, visit,
                  activation['reply']['token'] as String);
            } else if (sizes) {
              await loops.exerciseSizes(tester, until, tap);
            } else if (split) {
              await cue.exercise(tester, loops, until, tap, queueIds.first);
              expect(wire.count('deckBStage'), 1);
              expect(deckB, findsOneWidget);
              expect(state.snapshot.cues.map((c) => c.queueItemId), queueIds);
            } else {
              loops.refuseRange = true;
              await tap(loops.button('A', 'four'));
              await until(() => find.text('4 won’t fit').evaluate().isNotEmpty,
                  'specific range refusal visible');
              expect(find.byTooltip('4 beats won’t fit in the deck buffer.'),
                  findsOneWidget);
              expect(loops.submits, isEmpty);
              loops.refuseRange = false;
              for (final physical in [false, true]) {
                for (final side in ['A', 'B']) {
                  await loops.exercise(tester, side, physical, until, tap);
                  expect(find.text('4 won’t fit'), findsNothing);
                }
              }
            }
            // Optional private replay for the no-HAL dispatch probe. Only the
            // existing two non-rhythmic Queue-cache fixture renditions qualify.
            final bridge = jump
                ? const String.fromEnvironment('SOUNDQ_BEAT_JUMP_BRIDGE')
                : const String.fromEnvironment('SOUNDQ_FOUR_BEAT_BRIDGE');
            if (!split && !sizes && bridge.isNotEmpty) {
              final dir = Directory(bridge);
              expect(dir.listSync(), isEmpty);
              for (final (side, id) in [('A', 19), ('B', 27)]) {
                derived[id]!.copySync('$bridge/$side.wav');
              }
              File('$bridge/requests.json').writeAsStringSync(
                  jsonEncode(jumps?.submits ?? loops.submits));
            }
          } else if (mode == _Mp3Case.timingReceipt) {
            expect(phaseB(), 'Beat 2 of 4, cycle 2 of 16',
                reason: 'five observed downbeats bracket the counted cycle');
            for (final (ms, phase) in [
              (205, 'Unavailable'),
              (206, 'Beat 1 of 4, cycle 1 of 16'),
              (1885, 'Beat 4 of 4, cycle 16 of 16'),
              (1886, 'Beat 1 of 4, cycle 1 of 16'),
              (1900, 'Unavailable'),
            ]) {
              bTimingFrame = ms * 48.0;
              await until(() => phaseB() == phase, 'Count B at source ms $ms');
              expect(b, findsOneWidget, reason: 'ordinary beats stay visible');
            }
          } else {
            expect(phaseB(), 'Unavailable',
                reason:
                    'irregular or non-four meter cannot start a 4/16 count');
          }
        } else {
          firstB.complete();
          await until(() => firstBReturned.isCompleted, 'Return refused data');
          for (var i = 0; i < 6; i++) {
            await _routeFrames(tester);
          }
          expect(visit.waveformSource(DesktopDjSlot.b)?.key, bSource.key);
          expect(b, findsNothing);
          expect(phaseB(), 'Unavailable');
          if (loops != null) {
            expect(loops.enabled(tester, 'A', 'four'), true);
            expect(loops.enabled(tester, 'B', 'four'), false,
                reason: 'same-size other signed bytes');
            expect(jumps!.enabled(tester, 'B'), false);
            expect(loops.choices(tester, 'B'), isEmpty);
            loops.send('B', 'range');
            await until(
                () => loops.offer == null, 'reject wrong-rendition offer');
            expect(loops.submits, isEmpty);
          }
        }
        if (!leaveTiming &&
            !{_Mp3Case.timingRouteRetired, _Mp3Case.timingAccountRetired}
                .contains(mode)) {
          expect(paint(a).grid, same(painterA.grid));
          if (!replaceTiming && loops == null) {
            expect(paint(a).shouldRepaint(painterA), isFalse);
          }
          expect(analysisRequests, replaceTiming ? [19, 27, 27] : [19, 27]);
        }
      } else {
        expect(analysisRequests, isEmpty);
      }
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
      match?.release();
      if (!cue.release.isCompleted) cue.release.complete();
      if (!cue.filterAck.release.isCompleted) cue.filterAck.release.complete();
      if (recencyFault != null &&
          !recencyFault.releaseFailedTouch.isCompleted) {
        recencyFault.releaseFailedTouch.complete();
      }
      if (!firstB.isCompleted) firstB.complete();
      if (!secondB.isCompleted) secondB.complete();
      if (!releasePrepare.isCompleted) releasePrepare.complete();
      if (!release.isCompleted) release.complete();
      if (!releaseDrain.isCompleted) releaseDrain.complete();
      if (!releaseLoad.isCompleted) releaseLoad.complete();
      if (!releaseSetup.isCompleted) releaseSetup.complete();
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

// The real cached-MP3 route drives the signed channel. Advance its ordinary
// cursors and the per-command post-block receipt independently.
final class _BeatJumpReplay {
  _BeatJumpReplay(this.loops);
  final _FourBeatReplay loops;
  final submits = <Map<String, dynamic>>[];
  int reads = 0, presses = 0;
  bool exact = false, refuse = false;
  int get sequence => 1000 + submits.length;

  Map handle(String method, Map<String, dynamic> args) {
    final slot = args['slot'] as String;
    final envelope = {'token': args['token'], 'slot': slot};
    final identity = {...envelope, ...loops.ids(slot), 'outputEpoch': 1};
    if (method == 'hotCueState' || method == 'transportCueState') {
      return {
        ...identity,
        'status': 'ready',
        'traversalRevision': loops.rev[slot]
      };
    }
    if (method == 'transportCueSubmit') {
      expectSync(args['operation'], 'press');
      presses++;
      return {...envelope, 'status': 'pending'};
    }
    final command = {
      ...identity,
      'commandTraversalRevision': args['traversalRevision'],
      'targetFrame': args['targetFrame']
    };
    if (method == 'hotCueSubmit') {
      submits.add(args);
      return {...command, 'status': 'submitted', 'sequence': sequence};
    }
    expectSync(method, 'hotCueObserve');
    expectSync(args, {...submits.last, 'sequence': sequence});
    reads++;
    return {
      ...command,
      'status': refuse ? 'refused' : 'applied',
      'traversalRevision': refuse ? args['traversalRevision'] : sequence,
      'sequence': exact ? sequence : sequence - 1,
      'structuralSequence': sequence,
    };
  }

  Finder button(String side, [String dir = 'forward']) =>
      _rk('queue_dj_jump_${side}_$dir');
  bool enabled(WidgetTester tester, String side, [String dir = 'forward']) =>
      tester.widget<OutlinedButton>(button(side, dir)).enabled;

  Future<void> exercise(
      WidgetTester tester,
      Future<void> Function(bool Function(), String) until,
      Future<void> Function(Finder) tap,
      DesktopQueueDjVisit visit,
      String token) async {
    final a = visit.hotCuesFor(DesktopDjSlot.a)!;
    final b = visit.hotCuesFor(DesktopDjSlot.b)!;
    VoidCallback retained(String side) =>
        tester.widget<OutlinedButton>(button(side)).onPressed!;
    await until(
        () => enabled(tester, 'B') && a.transportCue.ready, 'both banks armed');
    final prior = retained('A');
    final hold =
        await tester.startGesture(tester.getCenter(_rk('queue_dj_cue_A')));
    await until(() => presses > 0, 'CUE held before admission');
    prior();
    expect(enabled(tester, 'A'), false);
    expect(enabled(tester, 'B'), true);
    await hold.up();
    await until(() => enabled(tester, 'A'), 'CUE released');

    loops.wrongEnd = false;
    await tap(loops.button('A', 'four'));
    await until(() => loops.observed != 0, 'loop applied');
    loops.rev['A'] = loops.observed;
    await until(() => a.looping, 'loop traversal caught up');
    prior();
    await tap(button('A'));
    expect(enabled(tester, 'A'), false);
    expect(enabled(tester, 'B'), true);
    await tap(loops.button('A', 'exit'));
    await until(() => enabled(tester, 'A'), 'loop exited');
    expect(submits, isEmpty);

    loops.frames.addAll({'A': 18002.5, 'B': 18000.5});
    await until(
        () => a.loopCursor.value == 18002.5 && b.loopCursor.value == 18000.5,
        'distinct fractional samples');
    for (final side in ['A', 'B']) {
      await tap(_rk('queue_dj_hot_cue_${side}_8'));
      expect(enabled(tester, side, 'back'), false);
    }
    await _routeFrames(tester);
    expect(submits, isEmpty);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    for (final (size, scale) in [
      (const Size(1440, 900), 1.0),
      (const Size(1280, 740), 1.25),
      (const Size(1280, 740), 1.0),
    ]) {
      tester.view.physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await _routeFrames(tester);
      for (final side in ['A', 'B']) {
        expect(button(side).hitTestable(), findsOneWidget);
        expect(button(side, 'back').hitTestable(), findsOneWidget);
        expect(_rk('queue_dj_hot_cue_${side}_8').hitTestable(), findsOneWidget);
      }
      await _routeCapture(tester,
          'beat-jump-${size.width.toInt()}${scale > 1 ? '-large' : ''}');
    }

    // Marker index 7 is 10 ms late. The two jumps stretch and compress
    // phase in opposite directions, even though the source clocks are close.
    for (final (side, bank, start, target, peer) in [
      ('A', a, 18002.5, 37322.25, 'B'),
      ('B', b, 18000.5, 37555.75, 'A'),
    ]) {
      final source = visit
          .waveformSource(side == 'A' ? DesktopDjSlot.a : DesktopDjSlot.b)!;
      final stale = retained(side);
      final peerFrame = loops.frames[peer];
      for (final (dir, frame) in [('forward', target), ('back', start)]) {
        final before = submits.length, revision = loops.rev[side];
        reads = 0;
        exact = false;
        if (side == 'B' && dir == 'forward') loops.frames[side] = 21000.0;
        await tap(button(side, dir));
        await until(() => reads > 0, 'observe $side $dir');
        expect(submits.last, {
          'slot': side,
          'token': token,
          ...loops.ids(side),
          'outputEpoch': 1,
          'traversalRevision': revision,
          'targetFrame': frame,
        });
        loops.jumpFrontier = sequence;
        if (dir == 'forward') {
          loops.rev[side] = sequence;
          loops.frames[side] = frame;
          await until(() => bank.loopCursor.value == frame && reads > 1,
              'cursor before receipt');
        } else {
          exact = true;
          await until(() => reads > 1, 'receipt before cursor');
        }
        await _routeFrames(tester);
        stale();
        expect(enabled(tester, side), false);
        expect(enabled(tester, side, 'back'), false);
        expect(enabled(tester, peer), true);
        expect(loops.frames[peer], peerFrame);
        expect(submits.length, before + 1);
        exact = true;
        loops.rev[side] = sequence;
        loops.frames[side] = frame;
        await until(
            () => enabled(tester, side) && bank.loopCursor.value == frame,
            'exact ACK and matching traversal');
        stale();
        expect(bank.markersFor(source), [(pad: 8, frame: start)]);
        expect(submits.length, before + 1);
      }
    }

    refuse = true;
    reads = 0;
    await tap(button('B'));
    await until(() => reads > 0 && enabled(tester, 'B'), 'exact refusal');
    expect(b.loopCursor.value, 18000.5);
    final expired = retained('B');
    // Press from the old sample. The preflight sees EOF on the same traversal.
    loops.frames['B'] = 96000.0;
    expired();
    expect(b.blocksTransport, true);
    await until(() => b.loopCursor.value == null, 'B at decoded EOF');
    expect(b.blocksTransport, false);
    expired();
    await _routeFrames(tester);
    expect(enabled(tester, 'B', 'back'), false);
    expect(submits, hasLength(5));
  }
}

// Split output on the same mounted duplicate Queue assignment as a beat loop.
final class _RangePhonesReplay {
  static const route = {'uid': 'fixture:flx4', 'nominalRateHz': 48000};
  final release = Completer<void>();
  final writes = <String>[];
  final filterAck = _Hold('mixerObserve', 'applied');
  bool observingA = false;
  final enabled = {'A': false, 'B': false};
  final latest = {'A': 0, 'B': 0};
  Future<Map> handle(String method, Map<String, dynamic> args) async {
    if (method == 'mixerSubmit') {
      expectSync(args, {
        'token': isA<String>(),
        'outputEpoch': 1,
        'slot': 'A',
        'slotA': {'sourceId': 19, 'generation': 1},
        'operation': 'filter',
        'value': -1.0,
        'flx4Intent': 'a-filter'
      });
      return {
        'token': args['token'],
        'outputEpoch': 1,
        'status': 'submitted',
        'sequence': 102
      };
    }
    if (method == 'mixerObserve') {
      expectSync(
          args, {'token': isA<String>(), 'outputEpoch': 1, 'sequence': 102});
      filterAck.entered.complete();
      await filterAck.release.future;
      return {...args, 'status': 'applied', 'structuralSequence': 102};
    }
    if (method == 'pflOutputs') {
      return {
        'status': 'ready',
        'outputs': [
          {...route, 'name': 'Fixture FLX4'}
        ]
      };
    }
    final side = args['slot'] as String;
    final base = {'slot': side, 'token': args['token']};
    final key = {
      ...base,
      'sourceId': side == 'A' ? 19 : 27,
      'generation': side == 'A' ? 1 : 2,
      'outputEpoch': 1
    };
    if (method == 'pflState') {
      expectSync(args, base);
      return {
        ...key,
        'status': 'ready',
        'enabled': enabled[side],
        'stateSequence': latest[side]
      };
    }
    final seq = side == 'A' ? 80 : 110;
    if (method == 'pflSubmit') {
      expectSync(args, {...key, 'enabled': true, 'flx4Intent': '$side-phones'});
      writes.add(side);
      return {...key, 'status': 'submitted', 'sequence': seq};
    }
    expectSync(method, 'pflObserve');
    expectSync(args, {...key, 'sequence': seq});
    if (side == 'A') {
      observingA = true;
      await release.future;
      enabled['A'] = true;
      latest['A'] = seq;
    } else {
      enabled.updateAll((_, __) => false);
      latest.updateAll((_, __) => seq);
    }
    return {
      ...key,
      'sequence': seq,
      'structuralSequence': seq,
      'status': side == 'A' ? 'applied' : 'refused',
      if (side == 'A') 'enabled': true
    };
  }

  Future<void> exercise(
      WidgetTester tester,
      _FourBeatReplay loops,
      Future<void> Function(bool Function(), String) until,
      Future<void> Function(Finder) tap,
      String firstId) async {
    IconButton phones(String side) =>
        tester.widget<IconButton>(_rk('queue_dj_headphone_$side'));
    void edge(String side) => loops.offer = {
          'operation': 'pfl',
          'intent': '$side-phones',
          'slot': side,
          'slot$side': loops.ids(side),
          'outputEpoch': 1
        };
    await until(
        () =>
            phones('A').onPressed != null && loops.enabled(tester, 'B', 'four'),
        'both armed');
    edge('A');
    await until(() => observingA, 'A phones ACK held');
    loops.wrongEnd = false;
    loops.send('B', 'range');
    await until(() => loops.observed != 0, 'B range receipt');
    expect(loops.submits.single, containsPair('loopInFrame', 14928.0));
    expect(loops.submits.single, containsPair('loopOutFrame', 35088.0));
    expect(loops.enabled(tester, 'B', 'exit'), false);
    // Another performance offer, then an idle browse turn on the same visit.
    // Neither the highlight nor the range ACK can settle the filter dial.
    loops.offer = {
      'operation': 'filter',
      'intent': 'a-filter',
      'slot': 'A',
      'slotA': loops.ids('A'),
      'outputEpoch': 1,
      'value': -1.0
    };
    await until(() => filterAck.entered.isCompleted, 'exact filter Observe');
    final knob = _rk('queue_dj_strip_A_filter');
    String filterValue() => tester.getSemantics(knob).value;
    expect(filterValue(), 'Dry');
    final row = find.byKey(ValueKey(firstId));
    bool highlighted() =>
        tester
            .element(row)
            .findAncestorWidgetOfExactType<ColoredBox>()!
            .color !=
        Colors.transparent;
    expect(highlighted(), false);
    loops.turn = true;
    // A held mixer command owns the pair. The next browse poll must wait;
    // never wait for a poll before releasing the receipt that enables it.
    await tester.pump(const Duration(milliseconds: 16));
    expect(loops.turn, true);
    expect(highlighted(), false);
    expect(filterValue(), 'Dry');
    filterAck.release.complete();
    await until(
        () => filterValue() == 'Low-pass 100%', 'independent filter ACK');
    await until(() => !loops.turn && highlighted(),
        'eligible idle turn only highlights the row');
    expect(loops.enabled(tester, 'B', 'exit'), false);
    release.complete();
    await until(() => phones('A').isSelected == true, 'independent A phones');
    expect(loops.enabled(tester, 'B', 'exit'), false);
    loops.rev['B'] = loops.seq['B']!;
    await until(
        () => loops.enabled(tester, 'B', 'exit'), 'matched B traversal');
    edge('B');
    await until(() => writes.length == 2 && phones('A').isSelected == false,
        'paired cue refusal');
    expect(writes, ['A', 'B']);
    expect(loops.enabled(tester, 'B', 'exit'), true);
    expect(loops.enabled(tester, 'B', 'four'), false);
    expect(loops.submits, hasLength(1));
    await tap(loops.button('B', 'exit'));
    await until(() => loops.enabled(tester, 'B', 'four'), 'explicit exit');
  }
}

// Exact typed platform boundary of the existing authenticated MP3 fixture.
final class _FourBeatReplay {
  int? jumpFrontier;
  final rev = {'A': 2, 'B': 4};
  final frames = {'A': 18000.0, 'B': 18000.0};
  final submits = <Map<String, dynamic>>[];
  final seq = <String, int>{};
  final markReceipts =
      <String, (int, int)>{}; // (traversal, post-block mark sequence)
  int observed = 0;
  bool wrongEnd = true, turn = false, refuseRange = false;
  bool replaced = false;
  Map<String, Object>? offer;
  Map<String, int> ids(String side) => {
        'sourceId': side == 'A' ? 19 : 27,
        'generation': side == 'A'
            ? 1
            : replaced
                ? 3
                : 2
      };
  void send(String side, String op) => offer = {
        'slot': side,
        'slot$side': ids(side),
        'outputEpoch': 1,
        'intent': '$side-$op',
        'operation': op,
        'loopMarkSequence':
            markReceipts[side]?.$1 == rev[side] ? markReceipts[side]!.$2 : 0,
        'traversalRevision': rev[side]!
      };
  Map<String, dynamic> cursor(Map old, String side) => {
        ...Map<String, dynamic>.from(old),
        if (side == 'A' || old['playing'] == true) 'sourceFrame': frames[side],
        'traversalRevision': rev[side],
        if (frames[side] == 96000.0) ...{
          'playing': false,
          'eof': true,
          'naturalEndCount': 1,
        },
        if (submits.isNotEmpty || jumpFrontier != null) ...{
          'structuralSequence': jumpFrontier ?? 1000,
          'renderedFrames': 2000
        }
      };
  Map? handle(String method, Map<String, dynamic> args) {
    if (method == 'flx4Input') {
      if (turn) {
        expectSync(args['browserRevision'], isA<int>());
        turn = false;
        return {
          'token': args['token'],
          'status': 'idle',
          'browse': {
            'visit': args['visit'],
            'revision': args['browserRevision'],
            'action': 'turn',
            'steps': -3,
            'slotA': ids('A'),
            'slotB': ids('B'),
            'outputEpoch': 1
          }
        };
      }
      final packet = offer;
      offer = null;
      return {
        'token': args['token'],
        'status': packet == null ? 'idle' : 'intent',
        ...?packet
      };
    }
    if (!method.startsWith('loop')) return null;
    final side = args['slot'] as String, op = args['operation'];
    final envelope = {
      'token': args['token'],
      'slot': side,
      'outputEpoch': 1,
      ...ids(side)
    };
    if (method == 'loopState') {
      return {
        ...envelope,
        'beatLoop': true,
        'status': 'ready',
        'traversalRevision': rev[side]
      };
    }
    final base = {
      ...envelope,
      'operation': op,
      'commandTraversalRevision': args['traversalRevision']
    };
    if (method == 'loopSubmit') {
      if (refuseRange && op == 'range') {
        throw PlatformException(
            code: 'loop_range_unavailable',
            details: {'token': args['token'], 'drained': false});
      }
      submits.add(args);
      return {
        ...base,
        'sequence': seq[side] = 100 + submits.length,
        'status': 'submitted'
      };
    }
    final s = seq[side]!;
    final sent = Map.of(submits.last)..remove('flx4Intent');
    expectSync(args, {...sent, 'sequence': s});
    observed = s;
    markReceipts[side] =
        (op == 'range' ? s : args['traversalRevision'] as int, s);
    return {
      ...base,
      'sequence': s,
      'structuralSequence': s + 1,
      'status': 'applied',
      'traversalRevision': op == 'range' ? s : args['traversalRevision'],
      'loopInFrame': args['loopInFrame'] ?? -1.0,
      'loopOutFrame':
          op == 'range' ? args['loopOutFrame'] + (wrongEnd ? 1.0 : 0.0) : -1.0
    };
  }

  Finder button(String side, String name) => _rk('queue_dj_loop_${side}_$name');
  bool enabled(WidgetTester tester, String side, String name) =>
      button(side, name).evaluate().isNotEmpty &&
      tester.widget<OutlinedButton>(button(side, name)).onPressed != null;

  List<int> choices(WidgetTester tester, String side) => [
        for (final size in [1, 2, 4, 8, 16])
          if (tester.widget<TextButton>(button(side, 'size_$size')).enabled)
            size,
      ];

  Future<void> exerciseSizes(
      WidgetTester tester,
      Future<void> Function(bool Function(), String) until,
      Future<void> Function(Finder) tap) async {
    final visit = tester
        .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
        .visit;
    final cursor = visit.hotCuesFor(DesktopDjSlot.a)!.loopCursor;
    frames['A'] = 12000.0;
    await until(() => cursor.value == 12000 && enabled(tester, 'B', 'four'),
        'Both decks within 16 complete intervals');
    for (final side in ['A', 'B']) {
      expect(choices(tester, side), [1, 2, 4, 8, 16]);
    }
    final old = tester.widget<OutlinedButton>(button('A', 'four'));
    frames['A'] = 12001.0;
    await until(() => cursor.value == 12001, 'Accepted cursor moved');
    expect(tester.widget(button('A', 'four')), same(old),
        reason: 'ordinary cursor samples must not rebuild the trigger');
    await tap(button('A', 'size_8'));
    await _routeFrames(tester);
    expect(enabled(tester, 'A', 'eight'), true);
    expect(enabled(tester, 'B', 'four'), true);
    old.onPressed!();
    await tap(button('B', 'size_16'));
    await _routeFrames(tester);
    expect(submits, isEmpty);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    for (final (size, scale) in [
      (const Size(1440, 900), 1.0),
      (const Size(1280, 740), 1.0),
      (const Size(1280, 740), 1.25)
    ]) {
      tester.view.physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await _routeFrames(tester);
      for (final (side, trigger) in [('A', 'eight'), ('B', 'sixteen')]) {
        for (final name in [
          'size_1',
          'size_2',
          'size_4',
          'size_8',
          'size_16',
          'in',
          trigger
        ]) {
          expect(button(side, name).hitTestable(), findsOneWidget);
        }
        expect(enabled(tester, side, trigger), true);
        final text = tester.renderObject<RenderParagraph>(find.descendant(
            of: button(side, trigger), matching: find.byType(RichText)));
        expect(text.getMaxIntrinsicHeight(text.size.width),
            lessThanOrEqualTo(text.size.height + .01));
      }
      expect(tester.takeException(), isNull);
      await _routeCapture(tester,
          'loop-sizes-${size.width.toInt()}${scale > 1 ? '-large' : ''}');
    }
    tester.platformDispatcher.clearTextScaleFactorTestValue();
    await _routeFrames(tester);

    refuseRange = true;
    await tap(button('B', 'sixteen'));
    await until(() => find.text('16 won’t fit').evaluate().isNotEmpty,
        'B reports the refused size');
    expect(find.byTooltip('16 beats won’t fit in the deck buffer.'),
        findsOneWidget);
    _expectLoopPlots('B', false);
    expect(submits, isEmpty);
    refuseRange = false;

    // Both cursors are between markers 2 and 3 of distinct irregular grids.
    for (final (side, name, start, end, four) in [
      ('A', 'eight', 10272.0, 49824.0, 30048.0),
      ('B', 'sixteen', 15120.0, 94224.0, 34896.0),
    ]) {
      await exercise(tester, side, false, until, tap,
          trigger: name, bounds: (start, end), moveOnRefresh: side == 'B');
      await exercise(tester, side, true, until, tap,
          trigger: name, bounds: (start, four));
    }
    await tap(button('A', 'size_1'));
    await tap(button('B', 'size_2'));
    await exercise(tester, 'A', false, until, tap,
        trigger: 'one', bounds: (10272.0, 15408.0));
    await exercise(tester, 'B', false, until, tap,
        trigger: 'two', bounds: (15120.0, 24624.0));
    frames['B'] = 90000.0;
    await until(
        () => !enabled(tester, 'B', 'two'), 'Only the last beat remains');
    await tap(button('B', 'size_1'));
    await exercise(tester, 'B', false, until, tap,
        trigger: 'one', bounds: (89088.0, 94224.0));
    frames['B'] = 94224.0;
    await until(() => !enabled(tester, 'B', 'one'), 'At last measured marker');
    expect(choices(tester, 'B'), isEmpty);
    expect(enabled(tester, 'B', 'in'), true);
  }

  Future<void> exercise(
      WidgetTester tester,
      String side,
      bool physical,
      Future<void> Function(bool Function(), String) until,
      Future<void> Function(Finder) tap,
      {String trigger = 'four',
      (double, double)? bounds,
      bool moveOnRefresh = false}) async {
    for (final op in ['range', 'exit']) {
      final control = op == 'range' ? trigger : op;
      await until(() => enabled(tester, side, control), '$side $op ready');
      if (op == 'exit') {
        if (bounds != null) {
          await _checkLoopInk(tester, side, bounds.$1, bounds.$2, 18000, 8);
          if (!physical && trigger == 'sixteen') {
            tester.view.physicalSize = const Size(1440, 900);
            await _routeFrames(tester);
            await _checkLoopInk(tester, side, bounds.$1, bounds.$2, 18000, 8);
            await _routeCapture(tester, 'loop-16-beats-1440');
          }
        }
        expect(choices(tester, side), isEmpty);
        expect(enabled(tester, side, trigger), false);
        await tap(button(side, 'size_4'));
        await tap(button(side, trigger));
        await _routeFrames(tester);
        expect(enabled(tester, side, 'exit'), true);
      }
      final count = submits.length, old = rev[side];
      wrongEnd = true;
      if (physical) {
        send(side, op);
      } else {
        // The submit preflight sees the following beat. It must not re-snap.
        if (moveOnRefresh && op == 'range') frames[side] = 21000.0;
        await tap(button(side, control));
      }
      await until(() => submits.length == count + 1 && observed == seq[side],
          '$side $op observed');
      final request = submits.last;
      expect(request, {
        'slot': side,
        'token': isA<String>(),
        ...ids(side),
        'outputEpoch': 1,
        'traversalRevision': old,
        'loopRequest': isA<int>(),
        'operation': op,
        if (physical) 'flx4Intent': '$side-$op',
        if (op == 'range') ...{
          'loopInFrame': bounds?.$1 ?? (side == 'A' ? 15120.0 : 14928.0),
          'loopOutFrame': bounds?.$2 ?? (side == 'A' ? 35280.0 : 35088.0)
        }
      });
      if (op == 'range') {
        if (moveOnRefresh) {
          final visit = tester
              .widget<DesktopQueueDjView>(find.byType(DesktopQueueDjView))
              .visit;
          expect(visit.hotCuesFor(DesktopDjSlot.b)!.loopCursor.value, 21000.0);
          frames[side] = 18000.0;
        }
        rev[side] = seq[side]!;
        await _routeFrames(tester);
        expect(enabled(tester, side, 'exit'), false,
            reason: 'advanced cursor + wrong end is not the receipt');
        if (bounds != null) _expectLoopPlots(side, false);
        wrongEnd = false;
      }
    }
    await until(() => enabled(tester, side, trigger), 'exact no-jump Exit');
    if (bounds != null) _expectLoopPlots(side, false);
  }
}
