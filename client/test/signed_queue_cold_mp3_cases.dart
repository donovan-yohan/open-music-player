part of 'signed_queue_core_test.dart';

enum _ColdMp3 {
  sharedWarm,
  measuredBoth,
  measuredPeerWrongRate,
  measuredTail,
  measuredRenewSparse,
  measuredRenewComplete,
  measuredRenewOtherRendition,
  measuredRenewNoRevision,
  measuredEof,
  splitFinalReplay,
  splitCertifiedReplay,
  splitFinalReplaySeek,
  measuredShortContinue,
  measuredPastEof,
  authoredFullLooking,
  detachedFallback,
  detachedCanceled,
  corrupt,
  fractional,
  fractionalPeer,
  fractionalPeerWrongRate,
  fractionalContinue,
  fractionalContinueAtEof,
  fractionalEof,
  wrongDuration,
  catalogMilliseconds,
  catalogIndexed,
  restoreMp3,
  restoreDownload,
  restoreDuplicate,
  restoreWav,
  restoreTail,
  restoreAuthored,
  restoreAuthoredLost,
  unissued,
  clear,
  authRetired,
  pause,
  activateClear,
  activateAuthRetired,
  rollbackHeldFresh,
  rollbackHeldExpired,
  rollbackHeldRetired,
  admittedExpiry,
  admittedAuthRetired,
  peerClear,
  peerAvailabilityClear,
}

enum _ResumeWitness {
  mini,
  full,
  desktop,
  space,
  editor,
  navigation,
  account,
  queue,
  superseded,
  pauseAtRefusal,
  matching,
  matchingLargeIdentity,
  matchingComplexIdentity,
  completeMismatch,
  expiredReply,
  expiredBeforeInstall,
  expiredAfterInstall,
  joinedFresh,
  joinedExpiredBeforeInstall,
  joinedExpiredAfterInstall,
  joinedExpiredPause,
  joinedExpiredSelection,
  joinedExpiredAccount,
  retry,
  retryWithNewerError,
  unrelatedFailure,
}

const _resumeRefusalCopy = 'Could not resume this track.';
const _renditionRefusal =
    'Could not verify that the renewed link is for the same audio.';

final class _ColdMp3PlaylistHttp extends PlaylistFixtureHttp {
  _ColdMp3PlaylistHttp(int aMs)
      : super(empty: false, name: 'Imported pair', tracks: {
          19: (title: 'Harbor', durationMs: aMs),
          27: (title: 'Echo', durationMs: 2000),
        });

  @override
  Map<String, Object> track(int id) {
    final json = super.track(id);
    // Match GetPlaylist's TrackResponse instead of the legacy fixture key.
    json['durationMs'] = json.remove('duration_ms')!;
    return json;
  }
}

void _coldMp3Cases(TestWidgetsFlutterBinding binding) {
  group('cold imported MP3 playlist', () {
    late Directory root;
    late String decoder;
    setUpAll(() async {
      if (!Platform.isMacOS) return;
      root = await Directory.systemTemp.createTemp('cold-mp3-worker-');
      decoder = '${root.path}/decode';
      final build = await Process.run('xcrun', [
        'swiftc',
        '-swift-version',
        '5',
        '-module-cache-path',
        '${root.path}/swift-cache',
        'macos/Runner/QueueMP3Preparation.swift',
        'macos/tests/queue_mp3_prepare_probe.swift',
        '-o',
        decoder,
      ]);
      expect(build.exitCode, 0, reason: '${build.stderr}');
    });
    tearDownAll(() async {
      if (Platform.isMacOS) await root.delete(recursive: true);
    });
    for (final mode in _ColdMp3.values) {
      _coldMp3Case(binding, mode, () => decoder);
    }
    for (final witness in _ResumeWitness.values) {
      _coldMp3Case(
          binding,
          witness == _ResumeWitness.matching
              ? _ColdMp3.measuredRenewSparse
              : _ColdMp3.measuredRenewNoRevision,
          () => decoder,
          witness: witness);
    }
  });
}

void _coldMp3Case(
    TestWidgetsFlutterBinding binding, _ColdMp3 mode, String Function() decoder,
    {_ResumeWitness? witness}) {
  testWidgets(witness == null ? mode.name : 'mounted Resume ${witness.name}',
      (tester) async {
    final certified = mode == _ColdMp3.splitCertifiedReplay;
    final splitFinal = certified ||
        mode == _ColdMp3.splitFinalReplay ||
        mode == _ColdMp3.splitFinalReplaySeek;
    final measuredBoth =
        mode == _ColdMp3.measuredBoth || mode == _ColdMp3.measuredPeerWrongRate;
    final renewedMeasured = switch (mode) {
      _ColdMp3.measuredRenewSparse ||
      _ColdMp3.measuredRenewComplete ||
      _ColdMp3.measuredRenewOtherRendition ||
      _ColdMp3.measuredRenewNoRevision =>
        true,
      _ => false,
    };
    final measuredTail = mode == _ColdMp3.measuredTail || renewedMeasured;
    final measuredEof = mode == _ColdMp3.measuredEof;
    final measuredShort = mode == _ColdMp3.measuredShortContinue ||
        mode == _ColdMp3.measuredPastEof;
    final measuredHandback =
        measuredTail || mode == _ColdMp3.measuredShortContinue;
    final authoredFullLooking = mode == _ColdMp3.authoredFullLooking;
    final heldClose = Completer<void>(), releaseClose = Completer<void>();
    String? originalCheckpoint;
    final restores = {
      _ColdMp3.restoreMp3,
      _ColdMp3.restoreDownload,
      _ColdMp3.restoreDuplicate,
      _ColdMp3.restoreWav,
      _ColdMp3.restoreTail,
      _ColdMp3.restoreAuthored,
      _ColdMp3.restoreAuthoredLost,
    }.contains(mode);
    final catalogIndexed = mode == _ColdMp3.catalogIndexed ||
        restores && mode != _ColdMp3.restoreTail;
    final catalogMilliseconds =
        mode == _ColdMp3.catalogMilliseconds || catalogIndexed || restores;
    final fractionalPeer = mode == _ColdMp3.fractionalPeer ||
        mode == _ColdMp3.fractionalPeerWrongRate;
    final fractionalContinue = mode == _ColdMp3.fractionalContinue ||
        mode == _ColdMp3.fractionalContinueAtEof ||
        measuredHandback;
    final fractionalA = mode == _ColdMp3.fractional ||
        fractionalContinue ||
        mode == _ColdMp3.fractionalEof ||
        mode == _ColdMp3.wrongDuration ||
        measuredShort;
    final aDuration = measuredShort
        ? 3500
        : catalogMilliseconds
            ? 2250
            : mode == _ColdMp3.wrongDuration
                ? 2001
                : 2000;
    final framesByTrack = {
      19: measuredBoth || measuredTail || measuredEof || authoredFullLooking
          ? 168001
          : catalogMilliseconds
              ? 108000
              : fractionalA
                  ? 96001
                  : 96000,
      27: measuredBoth
          ? 24001
          : fractionalPeer
              ? 96001
              : 96000,
    };
    final refusesAtDecoder = mode == _ColdMp3.corrupt;
    final previousHttp = HttpOverrides.current;
    HttpOverrides.global = _ColdMp3PlaylistHttp(aDuration);
    addTearDown(() => HttpOverrides.global = previousHttp);
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final input =
        measuredBoth || measuredTail || measuredEof || authoredFullLooking
            ? '3500'
            : fractionalA || mode == _ColdMp3.wrongDuration
                ? 'fractional'
                : fractionalPeer
                    ? 'b'
                    : catalogMilliseconds
                        ? '2250'
                        : 'a';
    final bytes = {
      19: File('test/fixtures/queue-cache-$input.mp3').readAsBytesSync(),
      27: File(
              'test/fixtures/queue-cache-${measuredBoth ? '500' : fractionalPeer ? 'fractional' : 'b'}.mp3')
          .readAsBytesSync(),
    };
    Uri uri(int id, {bool renewed = false}) => Uri.parse(id == 19
        ? '${renewedMeasured ? 'https://objects.invalid' : 'http://127.0.0.1:17001'}/fixture/19.mp3?sig=${renewed ? 'fresh' : 'fixture'}'
        : 'https://objects.invalid/27.mp3?sig=fixture');
    final gates = {for (final id in bytes.keys) id: Completer<void>()};
    final signed = <List<int>>[], downloads = <int>[];
    final revision = sha256
        .convert(utf8.encode('fixture/19.mp3:${sha256.convert(bytes[19]!)}'))
        .toString();
    final renewalEntered = Completer<void>();
    final releaseRenewal = Completer<void>();
    var renewalRequestCount = 0;
    var renewMeasuredNow = false;
    var seedMeasurement = false;
    final largeIdentity = witness == _ResumeWitness.matchingLargeIdentity;
    final complexIdentity = witness == _ResumeWitness.matchingComplexIdentity;
    final nonColdIdentity = largeIdentity || complexIdentity;
    final joinsRenewal = const {
      _ResumeWitness.joinedFresh,
      _ResumeWitness.joinedExpiredBeforeInstall,
      _ResumeWitness.joinedExpiredAfterInstall,
      _ResumeWitness.joinedExpiredPause,
      _ResumeWitness.joinedExpiredSelection,
      _ResumeWitness.joinedExpiredAccount,
    }.contains(witness);
    final joinedExpiry = joinsRenewal && witness != _ResumeWitness.joinedFresh;
    final expiredBeforeInstall = witness == _ResumeWitness.expiredBeforeInstall;
    final renewalLoad =
        (entered: Completer<void>(), release: Completer<void>());
    final afterRenewalPublished = (
      entered: Completer<void>(),
      release: Completer<void>(),
    );
    final savesCheckpoint = catalogIndexed || restores || measuredHandback;
    if (savesCheckpoint) SharedPreferences.setMockInitialValues({});
    SharedPreferences? prefs;
    QueuePersistenceStore? checkpoint;
    final activated = Completer<void>(), releaseActivation = Completer<void>();
    final availability = Completer<void>(),
        releaseAvailability = Completer<void>();
    final detached = Completer<File>(), abortFixture = Completer<void>();
    final rollbackExpired = mode == _ColdMp3.rollbackHeldExpired;
    final holdRollback = rollbackExpired ||
        mode == _ColdMp3.rollbackHeldFresh ||
        mode == _ColdMp3.rollbackHeldRetired;
    final heldActivate = holdRollback ||
        mode == _ColdMp3.activateClear ||
        mode == _ColdMp3.activateAuthRetired;
    final admittedExpiry = mode == _ColdMp3.admittedExpiry;
    final admittedControl =
        admittedExpiry || mode == _ColdMp3.admittedAuthRetired;
    var eofSnapshot = false, tailSnapshot = false;
    Map? terminalA;
    DateTime? expiry;
    var splitGrantTime = DateTime.utc(2035);
    DateTime grantNow() => splitFinal ? splitGrantTime : DateTime.now().toUtc();
    Future<void> waitForExpiry() => tester.runAsync(() async {
          final remaining = expiry!.difference(DateTime.now());
          if (!remaining.isNegative) {
            await Future<void>.delayed(
                remaining + const Duration(milliseconds: 20));
          }
          expectSync(DateTime.now().isAfter(expiry!), isTrue);
        });
    final loads = <_Played>[];
    var rejectReplayLoad = false;
    final setup = Completer<void>(), releaseSetup = Completer<void>();
    var holdSetup = false;
    var now = DateTime.utc(2026);
    final storage = SecureStorage(tokenStorage: MemoryTokens());
    late final SignedAudioUrlService signer;
    Map<String, Object> response(Map<String, Object?> payload) {
      final ids = (payload['trackIds'] as List).cast<int>();
      signed.add(ids);
      final renewing = admittedExpiry && signed.length > 1 || renewMeasuredNow;
      final retrying = renewalRequestCount == 2 &&
          (witness == _ResumeWitness.retry ||
              witness == _ResumeWitness.retryWithNewerError);
      final expiryWitness = joinedExpiry ||
          expiredBeforeInstall ||
          witness == _ResumeWitness.expiredReply ||
          witness == _ResumeWitness.expiredAfterInstall;
      final sparse = renewMeasuredNow &&
          !nonColdIdentity &&
          mode != _ColdMp3.measuredRenewComplete &&
          witness != _ResumeWitness.completeMismatch &&
          !expiryWitness;
      final noRevision = renewMeasuredNow &&
          mode == _ColdMp3.measuredRenewNoRevision &&
          !retrying &&
          !joinsRenewal &&
          !nonColdIdentity &&
          witness != _ResumeWitness.completeMismatch &&
          !expiryWitness;
      final wrongBytes =
          renewMeasuredNow && witness == _ResumeWitness.completeMismatch;
      final useNonColdIdentity = seedMeasurement || renewMeasuredNow;
      if (rollbackExpired || (admittedExpiry || splitFinal) && !renewing) {
        expiry = grantNow().add(const Duration(seconds: 5));
      }
      final renewalExpiry = !renewMeasuredNow
          ? null
          : switch (witness) {
              _ResumeWitness.expiredReply =>
                DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
              _
                  when joinedExpiry ||
                      expiredBeforeInstall ||
                      witness == _ResumeWitness.expiredAfterInstall =>
                expiry = DateTime.now().toUtc().add(const Duration(seconds: 3)),
              _ => null,
            };
      return {
        'urls': [
          for (final id in ids)
            {
              'trackId': id,
              'url': uri(id, renewed: renewing).toString(),
              'expiresAt': (renewalExpiry ??
                      (!renewing && expiry != null
                          ? expiry!
                          : grantNow().add(renewedMeasured && !renewing
                              ? const Duration(seconds: 45)
                              : const Duration(minutes: 5))))
                  .toIso8601String(),
              'contentType': 'audio/mpeg',
              if (!sparse)
                'etag': wrongBytes
                    ? 'e' * 32
                    : '${md5.convert(bytes[id]!)}${useNonColdIdentity && complexIdentity ? '-2' : ''}',
              if (!noRevision)
                'sizeBytes': useNonColdIdentity && largeIdentity
                    ? 33 * 1024 * 1024
                    : bytes[id]!.length,
              if (renewedMeasured && id == 19 && !noRevision)
                'sourceRevision': renewMeasuredNow &&
                        mode == _ColdMp3.measuredRenewOtherRendition
                    ? 'e' * 64
                    : revision,
            }
        ]
      };
    }

    final f = (await tester.runAsync(() async {
      if (savesCheckpoint) {
        prefs = await SharedPreferences.getInstance();
        checkpoint = QueuePersistenceStore(prefs: Future.value(prefs!));
      }
      await storage.saveTokens(
          accessToken: 'fixture-a', refreshToken: 'fixture-r');
      signer = mode == _ColdMp3.unissued
          ? SignedAudioUrlService.withRequester(
              (payload) async => response(payload))
          : SignedAudioUrlService(
              ApiClient(
                storage: storage,
                dio: mockQueueDio((request) async {
                  expectSync(request.url.path, '/api/v1/playback/urls');
                  expectSync(request.method, 'POST');
                  expectSync(
                      request.headers['authorization'], 'Bearer fixture-a');
                  if (renewMeasuredNow) {
                    expectSync(jsonDecode(request.body), {
                      'trackIds': [19],
                      'ttlSeconds': 300,
                    });
                    renewalRequestCount++;
                    if (!renewalEntered.isCompleted) renewalEntered.complete();
                    await releaseRenewal.future;
                  }
                  final unrelatedFailure = renewMeasuredNow &&
                      witness == _ResumeWitness.unrelatedFailure;
                  final payload = response(
                      jsonDecode(request.body) as Map<String, Object?>);
                  final reply = http.Response(
                      jsonEncode(unrelatedFailure
                          ? {'error': 'unavailable'}
                          : payload),
                      unrelatedFailure ? 503 : 200);
                  return reply;
                }),
              ),
              grantNow: grantNow);
      final f = await _Fixture.create(binding,
          startPlaying: false,
          persistence: checkpoint,
          signedUrls: signer,
          now: () => now,
          beforeLoad: (source, at) async {
            loads.add((source: source, at: at));
            if (rejectReplayLoad && source == uri(19, renewed: true)) {
              throw StateError('Rejected replay Load');
            }
            if ((joinsRenewal || expiredBeforeInstall) &&
                source == uri(19, renewed: true) &&
                !renewalLoad.entered.isCompleted) {
              renewalLoad.entered.complete();
              await renewalLoad.release.future;
            }
          },
          beforeVolume: () async {
            if (!holdSetup || setup.isCompleted) return;
            setup.complete();
            await releaseSetup.future;
          },
          downloader: (url, path, {cancelToken, onProgress}) async {
            final id =
                bytes.keys.singleWhere((id) => uri(id).toString() == url);
            downloads.add(id);
            final first = downloads.where((n) => n == id).length == 1;
            await gates[id]!.future;
            if (id == 19 &&
                first &&
                (mode == _ColdMp3.detachedFallback ||
                    mode == _ColdMp3.detachedCanceled)) {
              throw StateError('speculative warm failed');
            }
            if (id == 19 && mode == _ColdMp3.detachedCanceled) {
              final part = File(path);
              await part.writeAsBytes(bytes[id]!.take(200).toList());
              detached.complete(part);
              await Future.any<void>([
                cancelToken!.whenCancel.then<void>((_) {}),
                abortFixture.future
              ]);
              throw StateError('detached fixture ended');
            }
            final body = Uint8List.fromList(bytes[id]!);
            if (id == 19 && mode == _ColdMp3.corrupt) body[15] ^= 1;
            await File(path).writeAsBytes(body);
          });
      await f.store.deleteEntry(19);
      f.paths.overrides.addAll({19: null, 27: null});
      return f;
    }))!;
    final state = f.state;
    final messenger = binding.defaultBinaryMessenger;
    final wire = _PairWire('b', f.wire, discoverStrips: true);
    final cursorMs = mode == _ColdMp3.measuredPastEof ? 2100 : 375;
    final cursorFrame = cursorMs * 48.0;
    final activation = wire.rows['1'] as Map;
    activation['request']['sourceFrame'] = cursorFrame;
    activation['reply']['acceptedSourceFrame'] = cursorFrame;
    activation['reply']['sourceFrame'] = cursorFrame;
    wire.rows['2']['reply']['sourceFrame'] = cursorFrame + 2;
    final calls = <String>[], statuses = <int>[];
    Map<String, Object?>? controlReceipt;
    final encoded = <int, File>{}, derived = <int, File>{};
    Object? wireError;
    addTearDown(() => messenger.setMockMethodCallHandler(_mp3Channel, null));
    messenger.setMockMethodCallHandler(_mp3Channel, (call) async {
      try {
        expectSync(call.method, 'prepare');
        final args = Map<String, Object?>.from(call.arguments as Map);
        final id = bytes.keys.singleWhere(
            (id) => md5.convert(bytes[id]!).toString() == args['etag']);
        expectSync(args['durationMs'], id == 19 ? aDuration : 2000);
        expectSync(args['encodedBytes'], bytes[id]!.length);
        final input = encoded[id] = File(args['input'] as String);
        if (mode == _ColdMp3.detachedFallback && id == 19) {
          expectSync(input.uri.pathSegments.last, startsWith('exact-'));
          expectSync(f.store.entries[id], isNull);
        } else {
          expectSync(input.path, f.store.entries[id]!.localPath);
        }
        final worker = await Process.start(decoder(), []);
        worker.stdin.write(jsonEncode(args));
        await worker.stdin.close();
        final [result, error, status] = await Future.wait<Object>([
          utf8.decoder.bind(worker.stdout).join(),
          utf8.decoder.bind(worker.stderr).join(),
          worker.exitCode,
        ]);
        statuses.add(status as int);
        if (refusesAtDecoder) {
          expectSync(status, 2, reason: '$error');
          expectSync(File(args['output'] as String).existsSync(), isFalse);
          return null;
        }
        expectSync(status, 0, reason: '$error');
        derived[id] = File(args['output'] as String);
        return int.parse((result as String).trim());
      } catch (error) {
        wireError = error;
        rethrow;
      }
    });
    messenger.setMockMethodCallHandler(_channel, (call) async {
      try {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        calls.add(call.method);
        if (splitFinal && call.method == 'pflOutputs') {
          return {
            'status': 'ready',
            'outputs': [
              {
                'uid': 'fixture:flx4',
                'name': 'DDJ-FLX4',
                'nominalRateHz': 48000
              }
            ]
          };
        }
        if (splitFinal && call.method == 'pflState') {
          return {
            'slot': args['slot'],
            'token': args['token'],
            'status': 'pending'
          };
        }
        if (splitFinal && call.method == 'prepare') {
          expectSync(args.remove('headphoneOutput'),
              {'uid': 'fixture:flx4', 'nominalRateHz': 48000});
        }
        if (call.method == 'park') return {};
        if (call.method == 'close') {
          if (splitFinal && eofSnapshot) {
            expectSync(args['terminalObservation'], true);
            if (certified) {
              final a = terminalA!;
              return {
                'token': args['token'],
                'drained': true,
                'terminal': {
                  'schema': 1,
                  'onAir': 'AEnded',
                  for (final k in [
                    'outputEpoch',
                    'structuralSequence',
                    'renderedFrames'
                  ])
                    k: a[k],
                  'slotA': {
                    for (final k in [
                      'sourceId',
                      'generation',
                      'traversalRevision',
                      'sourceRateHz',
                      'playing',
                      'sourceFrame'
                    ])
                      k: a[k]
                  },
                }
              };
            }
          }
          return {'token': args['token'], 'drained': true};
        }
        if (call.method == 'recoverPrepare') {
          return {...args, 'status': 'not_admitted'};
        }
        if (admittedControl &&
            call.method == 'snapshot' &&
            controlReceipt != null) {
          return controlReceipt;
        }
        if (admittedControl &&
            (call.method == 'primaryPause' || call.method == 'primaryPlay')) {
          final base = controlReceipt ??
              _playlistWireGenerations(wire._reply(wire.rows['2'] as Map), -4)
                  as Map;
          expectSync(args, {
            for (final field in [
              'token',
              'generation',
              'sourceId',
              'outputEpoch'
            ])
              field: base[field]
          });
          final playing = call.method == 'primaryPlay';
          return controlReceipt = {
            ...Map<String, Object?>.from(base),
            'structuralSequence': (base['structuralSequence'] as int) + 1,
            'playing': playing,
            'rendererPlaying': playing,
          };
        }
        if ((admittedControl || fractionalContinue) &&
            call.method == 'primaryVacancy') {
          return {
            ...args,
            'status': 'vacant',
            'vacancyCallbackGeneration': 0,
            'vacancyAcceptedGeneration': 0,
            'vacantContinue': true,
          };
        }
        if ((admittedControl || fractionalContinue) &&
            call.method == 'primaryContinueVacant') {
          if (measuredHandback) {
            heldClose.complete();
            await releaseClose.future;
          }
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
                'sourceFrame': switch (mode) {
                  _ColdMp3.fractionalContinue ||
                  _ColdMp3.measuredShortContinue =>
                    96000.5,
                  _ColdMp3.measuredTail ||
                  _ColdMp3.measuredRenewSparse ||
                  _ColdMp3.measuredRenewComplete ||
                  _ColdMp3.measuredRenewOtherRendition ||
                  _ColdMp3.measuredRenewNoRevision =>
                    145200.0,
                  _ColdMp3.fractionalContinueAtEof => 96001.0,
                  _ => 19200.0,
                },
                'playing': true,
                'traversalRevision': args['primaryTraversal'],
              },
            },
          };
        }
        if (call.method == 'prepare' || call.method == 'deckBStage') {
          final id = call.method == 'prepare' ? 19 : 27;
          if (derived[id]?.path != args['path']) {
            throw PlatformException(code: 'unavailable', details: {});
          }
          expectSync(args['path'], isNot(encoded[id]!.path));
          expectSync(encoded[id]!.readAsBytesSync(), bytes[id]);
          final wave = ByteData.sublistView(derived[id]!.readAsBytesSync());
          final frames = framesByTrack[id]!;
          expectSync(wave.lengthInBytes, 44 + frames * 4);
          expectSync(wave.getUint32(24, Endian.little), 48000);
          expectSync(wave.getUint32(40, Endian.little), frames * 4);
          int energy(int ch) => List.generate(
              480,
              (i) => wave
                  .getInt16(44 + 4 * (18000 + i) + 2 * ch, Endian.little)
                  .abs()).reduce((a, b) => a + b);
          final active = (id == 19) != fractionalPeer ? 0 : 1;
          expectSync(energy(active), greaterThan(4 * energy(1 - active)));
          if (renewedMeasured && id == 19) {
            expectSync(wave.getInt16(44 + 4 * 145200, Endian.little).abs(),
                greaterThan(0));
          }
          args['path'] = id == 19 ? 'old.wav' : 'b.wav';
        }
        final reply = await wire
            .handle(MethodCall(call.method, _playlistWireGenerations(args, 4)));
        if (reply is Map && reply['sourceFrames'] == 96000) {
          reply['sourceFrames'] = framesByTrack[reply['sourceId']]!;
          if ((mode == _ColdMp3.fractionalPeerWrongRate ||
                  mode == _ColdMp3.measuredPeerWrongRate) &&
              call.method == 'deckBObserve' &&
              reply['status'] == 'primed') {
            reply['sourceRateHz'] = 44100;
          }
        }
        if (tailSnapshot && call.method == 'snapshot' && reply is Map) {
          reply['sourceFrame'] = 145200.0;
        }
        if (eofSnapshot && call.method == 'snapshot' && reply is Map) {
          reply['sourceFrame'] = framesByTrack[19]!.toDouble();
          reply['playing'] = reply['rendererPlaying'] = false;
          reply['eof'] = true;
          reply['naturalEndCount'] = 1;
          if (splitFinal) {
            reply['renderedFrames'] =
                framesByTrack[19]! + (reply['renderedFrames'] as int);
          }
          reply['structuralSequence'] =
              (reply['structuralSequence'] as int) + 1;
        }
        if (heldActivate && call.method == 'activate') {
          activated.complete();
          await releaseActivation.future;
        }
        if (mode == _ColdMp3.peerAvailabilityClear &&
            call.method == 'deckBAvailability') {
          availability.complete();
          await releaseAvailability.future;
        }
        final projected = _playlistWireGenerations(reply, -4);
        if (certified && eofSnapshot && call.method == 'snapshot') {
          terminalA = projected as Map;
        }
        return projected;
      } catch (error) {
        wireError = error;
        rethrow;
      }
    });
    Future<void> tap(Finder target) =>
        tester.runAsync(() => tester.tap(target));
    Future<void> until(bool Function() done, String phase) async {
      try {
        await _routeUntil(tester, () => done() || wireError != null);
      } on TestFailure catch (error) {
        fail('$phase: $error; signed calls=$calls; decode statuses=$statuses');
      }
      expect(wireError, isNull, reason: phase);
    }

    try {
      await _mountQueue(tester, state, location: '/playlists/7');
      final play = catalogIndexed
          ? find.descendant(
              of: find.byKey(const Key('playlist_queue_7_27_1')),
              matching: find.text('Echo'),
            )
          : find.widgetWithText(FilledButton, 'Play');
      await until(() => play.evaluate().isNotEmpty, 'Mount saved playlist');
      expect(f.store.entries, isEmpty);
      expect(signed, isEmpty);
      expect(downloads, isEmpty);
      expect(f.plays, isEmpty);
      await tap(play);
      await until(() => state.isPlaying && downloads.length == 2,
          'Play cold A with both warms held');
      final [a, b] = state.snapshot.cues;
      final installed = [
        for (final cue in [a, b])
          (cue.queueItemId, cue.audioUri, cue.timelineStart, cue.sourceEnd)
      ];
      expect(a.audioUri, uri(19));
      expect(b.audioUri, uri(27));
      expect(a.sourceEnd.inMilliseconds, aDuration);
      expect(b.timelineStart.inMilliseconds, aDuration);
      if (splitFinal) {
        await tester.runAsync(() => state.removeFromQueue(1));
        expect(state.snapshot.cues.single.queueItemId, a.queueItemId);
        final choices =
            (await tester.runAsync(() => state.headphoneChoices(() => true)))!;
        choices.choose(choices.outputs.single);
      }
      if (authoredFullLooking) {
        await tester.runAsync(() => state.setQueueTrimEndMs(0, aDuration));
        expect(state.timelineClipForQueueIndex(0)!.sourceEndMs, aDuration);
        expect(state.timelineClipForQueueIndex(1)!.timelineStartMs, aDuration);
      }
      if (measuredHandback) {
        await until(() => prefs!.containsKey(QueuePersistenceStore.storageKey),
            'Commit original Queue checkpoint');
      }
      if (savesCheckpoint && !measuredHandback) {
        final tail = mode == _ColdMp3.restoreTail;
        final authored = mode == _ColdMp3.restoreAuthored ||
            mode == _ColdMp3.restoreAuthoredLost;
        final losesAuthored = mode == _ColdMp3.restoreAuthoredLost;
        expect(state.snapshot.currentCueId, tail ? a.cueId : b.cueId);
        expect(f.plays, [(source: uri(tail ? 19 : 27), at: 0)]);
        if (authored) {
          await tester.runAsync(() =>
              state.setQueueTimelineStartMs(1, 2550, snapToDownbeat: false));
          expect(state.snapshot.cues[1].timelineStart.inMilliseconds, 2550);
        }
        final duplicate = mode == _ColdMp3.restoreDuplicate;
        if (duplicate) {
          await tester.runAsync(() => state.enqueue({
                'id': 27,
                'title': 'Duplicate Echo',
                'duration': 2,
              }));
          expect(state.snapshot.cues, hasLength(3));
          expect(state.snapshot.cues.last.trackId, b.trackId);
          expect(state.snapshot.cues.last.queueItemId, isNot(b.queueItemId));
        }
        final occurrenceIds =
            state.snapshot.cues.map((cue) => cue.queueItemId).toList();
        final savedPosition = tail ? 2150 : 375;
        if (restores) {
          await tester.runAsync(
              () => state.seek(Duration(milliseconds: savedPosition)));
        }
        await tester.runAsync(state.pause);
        await until(() => prefs!.containsKey(QueuePersistenceStore.storageKey),
            'Checkpoint ordinary indexed Play');
        final saved = (await tester.runAsync(checkpoint!.load))!;
        expect(saved.currentIndex, tail ? 0 : 1);
        if (restores) expect(saved.positionMs, savedPosition);
        expect(saved.tracks.first['duration'], 2);
        expect(saved.tracks.first['playlistDurationMs'], 2250);
        expect(
            saved.tracks.every((track) => !track.containsKey('url')), isTrue);
        expect(calls, isEmpty);
        if (restores) {
          final fresh = (await tester.runAsync(() async {
            await prefs!.reload();
            final raw = prefs!.getString(QueuePersistenceStore.storageKey)!;
            SharedPreferences.setMockInitialValues(
                {QueuePersistenceStore.storageKey: raw});
            final reopened = await SharedPreferences.getInstance();
            expect(reopened, isNot(same(prefs)));
            final fixture = await _Fixture.create(
              binding,
              startPlaying: false,
              persistence: QueuePersistenceStore(prefs: Future.value(reopened)),
              restoreFromRemote: mode == _ColdMp3.restoreDownload ||
                      duplicate ||
                      tail ||
                      losesAuthored
                  ? {27}
                  : {19, 27},
              downloader: (_, __, {cancelToken, onProgress}) async {},
              signedUrls: SignedAudioUrlService.withRequester((_) async => {
                    'urls': [
                      for (final id in [19, 27])
                        {
                          'trackId': id,
                          'url': mode == _ColdMp3.restoreWav && id == 19
                              ? 'https://objects.invalid/19.wav'
                              : uri(id).toString(),
                          'contentType': mode == _ColdMp3.restoreWav && id == 19
                              ? 'audio/wav'
                              : 'audio/mpeg',
                          'expiresAt': DateTime.now()
                              .toUtc()
                              .add(const Duration(minutes: 5))
                              .toIso8601String(),
                        }
                    ],
                  }),
            );
            expect(reopened.getString(QueuePersistenceStore.storageKey), raw);
            return fixture;
          }))!;
          expect(fresh.plays, isEmpty);
          expect(fresh.state.isPlaying, isFalse);
          if (tail || losesAuthored) {
            expect(fresh.state.snapshot.cues, isEmpty);
          } else {
            final [newA, newB] = fresh.state.snapshot.cues.take(2).toList();
            final expected =
                mode == _ColdMp3.restoreMp3 || authored ? 2250 : 2000;
            final bStart = authored ? 2550 : expected;
            expect(newA.sourceEnd.inMilliseconds, expected);
            expect(newB.timelineStart.inMilliseconds, bStart);
            expect(fresh.state.snapshot.cues.map((cue) => cue.queueItemId),
                occurrenceIds);
            if (duplicate) {
              expect(fresh.state.snapshot.cues.last.trackId, newB.trackId);
              expect(
                  fresh.state.snapshot.cues.last.timelineStart.inMilliseconds,
                  4000);
            }
            expect(fresh.state.snapshot.currentCueId, b.cueId);
            expect(fresh.state.position.inMilliseconds, 375);
            expect(fresh.clock.positionMs, bStart + 375);
          }
        }
        return;
      }
      final initialPlay = (source: uri(19), at: 0);
      if (!authoredFullLooking) expect(f.plays, [initialPlay]);
      final playsBeforeStart = List.of(f.plays);
      expect(f.store.entries, isEmpty);
      final voice = f.voices.singleWhere((v) => v.isPlaying);
      await tap(find.byTooltip('Open queue'));
      await until(() => _rk('queue_dj_view_switch').evaluate().isNotEmpty,
          'Open Queue');
      await tap(_rk('queue_dj_view_switch'));
      final start = _rk('queue_dj_activate');
      await until(() => start.evaluate().isNotEmpty, 'Open DJ');
      final action = tester.widget<FilledButton>(start).onPressed;
      if (mode == _ColdMp3.unissued || authoredFullLooking) {
        if (action != null) {
          expect(authoredFullLooking, isTrue);
          await tap(start);
          await until(
              () => find
                  .text('DJ unavailable for this track')
                  .evaluate()
                  .isNotEmpty,
              'Refuse a numerically full-looking authored trim');
        }
        expect(
            await tester
                .runAsync(() => state.activateSignedQueueTransport(() => true)),
            isFalse);
        expect(calls, isEmpty);
        expect(f.plays, playsBeforeStart);
        expect(voice.isPlaying, isTrue);
        return;
      }
      expect(action, isNotNull,
          reason:
              'cold authenticated MP3 must not require another Play or a file URL');
      await tap(start);
      await until(() => state.signedQueueTransportInUse,
          'Enter DJ staging while A warm is held');
      expect(voice.isPlaying, isTrue);
      expect(f.plays, [initialPlay]);
      expect(calls.where((method) => !splitFinal || method != 'pflOutputs'),
          isEmpty);
      expect(encoded, isEmpty);
      await tester.runAsync(() async {
        now = now.add(Duration(milliseconds: cursorMs));
        voice.localPositionMs = cursorMs;
        f.clock.tickForTest();
      });
      expect(f.clock.positionMs, cursorMs);
      if (mode == _ColdMp3.clear) await tester.runAsync(f.cache.clear);
      if (mode == _ColdMp3.authRetired) storage.beginAuthIntent();
      if (mode == _ColdMp3.pause) await tester.runAsync(state.pause);
      final deckA = _rk('queue_dj_assignment_A_${a.queueItemId}');
      final unavailable = find.text('DJ unavailable for this track');
      if (mode == _ColdMp3.clear ||
          mode == _ColdMp3.authRetired ||
          mode == _ColdMp3.pause) {
        await until(() => unavailable.evaluate().isNotEmpty,
            'Cancel the DJ subscriber without waiting for the ordinary warm');
      }
      await tester.runAsync(() async {
        gates[19]!.complete();
        if (mode == _ColdMp3.clear ||
            mode == _ColdMp3.authRetired ||
            mode == _ColdMp3.pause) {
          await f.cache.waitForPendingWarm(19);
        }
      });
      if (mode == _ColdMp3.detachedCanceled) {
        await until(() => detached.isCompleted,
            'Hold detached transfer after speculative failure');
        expect(f.store.entries, isEmpty);
        expect(voice.isPlaying, isTrue);
        expect(f.plays, [initialPlay]);
        expect(calls, isEmpty);
        await tester.runAsync(state.pause);
      }
      if (heldActivate) {
        await until(
            () => activated.isCompleted, 'Hold Activate after ordinary unload');
        expect(f.voices.expand((voice) => voice.unloaded), [uri(19)]);
        expect(f.voices.any((voice) => voice.isLoaded), isFalse);
        final clear = (await tester.runAsync(f.cache.clear))!;
        expect(clear.deferredFiles, 2);
        if (mode == _ColdMp3.activateAuthRetired) storage.beginAuthIntent();
        holdSetup = holdRollback;
        releaseActivation.complete();
        if (holdRollback) {
          await until(() => setup.isCompleted,
              'Hold actual ordinary voice setup after verified Close');
          expect(calls, ['prepare', 'activate', 'park', 'close']);
          expect(loads, [initialPlay]);
          if (mode == _ColdMp3.rollbackHeldRetired) storage.beginAuthIntent();
          if (rollbackExpired) await waitForExpiry();
          releaseSetup.complete();
        }
      }
      await until(
          () =>
              deckA.evaluate().isNotEmpty || unavailable.evaluate().isNotEmpty,
          'Settle Start');
      switch (mode) {
        case _ColdMp3.measuredPastEof:
          expect(unavailable, findsOneWidget);
          expect(statuses, [0]);
          expect(calls, ['prepare', 'park', 'close']);
          expect(f.voices.expand((v) => v.unloaded), isEmpty);
          expect(f.plays.last, (source: uri(19), at: cursorMs));
          expect(state.snapshot.currentCueId, a.cueId);
          expect(state.position.inMilliseconds, cursorMs);
          break;
        case _ColdMp3.measuredTail ||
              _ColdMp3.measuredShortContinue ||
              _ColdMp3.measuredRenewSparse ||
              _ColdMp3.measuredRenewComplete ||
              _ColdMp3.measuredRenewOtherRendition ||
              _ColdMp3.measuredRenewNoRevision:
          expect(deckA, findsOneWidget);
          final button = _rk('queue_dj_continue');
          expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
          await tap(button);
          await until(() => heldClose.isCompleted, 'Hold exact terminal Close');
          expect(derived[19]!.existsSync(), isTrue);
          expect(f.plays, [initialPlay]);
          expect(
              state.snapshot.cues[1].timelineStart.inMilliseconds, aDuration);
          await tester.pump(const Duration(seconds: 1));
          await tester.runAsync(() => prefs!.reload());
          originalCheckpoint =
              prefs!.getString(QueuePersistenceStore.storageKey);
          expect(originalCheckpoint, isNotNull);
          releaseClose.complete();
          await until(() => f.plays.length == 2 && state.isPlaying,
              'Continue in measured occurrence');
          final resume = measuredTail ? 3025 : 1999;
          final endMs = measuredTail ? 3500 : 2000;
          expect(f.plays, [initialPlay, (source: uri(19), at: resume)]);
          expect(state.position.inMilliseconds, resume);
          expect(f.clock.positionMs, resume);
          expect(state.snapshot.currentCueId, a.cueId);
          expect(state.snapshot.cues.map((cue) => cue.queueItemId),
              [a.queueItemId, b.queueItemId]);
          expect(state.snapshot.cues[0].sourceEnd.inMilliseconds, endMs);
          final playAgain =
              mediaItemToPlaybackJson(state.snapshot.cues[0].mediaItem);
          expect(playAgain['duration'], aDuration ~/ 1000);
          expect(playAgain['playlistDurationMs'], aDuration);
          expect(state.snapshot.cues[1].timelineStart.inMilliseconds, endMs);
          expect(derived[19]!.existsSync(), isFalse);
          await tester.pump(const Duration(seconds: 1));
          await tester.runAsync(() => prefs!.reload());
          expect(prefs!.getString(QueuePersistenceStore.storageKey),
              originalCheckpoint);
          if (renewedMeasured) {
            final measuredItem = state.currentItem!;
            expect(measuredQueueRendition(measuredItem)?.source.sourceRevision,
                revision);
            expect(signedSourceBindingForItem(measuredItem)?.sourceRevision,
                revision);
            expect(localArtifactPath(measuredItem), isNull);
            if (nonColdIdentity) {
              // Production measurement currently requires a cold/cache-sized
              // grant. Seed only its evidence to exercise the ordinary Resume
              // boundary with an authenticated non-cold identity.
              seedMeasurement = true;
              final source =
                  (await tester.runAsync(() => signer.requireDescriptor(19)))!;
              seedMeasurement = false;
              expect(source.sourceBinding?.sourceRevision, revision);
              expect(hasIssuedColdQueueMp3Grant(source), isFalse);
              bindMeasuredQueueRendition(measuredItem, (
                source: source,
                catalogDuration:
                    measuredQueueRendition(measuredItem)!.catalogDuration,
              ));
            }
            final previousLoads = List.of(loads);
            final previousPlays = List.of(f.plays);
            final previousRequests = List.of(signed);
            await tester.runAsync(state.pause);
            expect(state.isPlaying, isFalse);
            if (witness != null) {
              final retry = witness == _ResumeWitness.retry ||
                  witness == _ResumeWitness.retryWithNewerError;
              final expiredAfterInstall =
                  witness == _ResumeWitness.expiredAfterInstall ||
                      witness == _ResumeWitness.joinedExpiredAfterInstall;
              final expired = expiredBeforeInstall ||
                  expiredAfterInstall ||
                  witness == _ResumeWitness.expiredReply;
              final mini = nonColdIdentity ||
                  retry ||
                  expired ||
                  joinsRenewal ||
                  const {
                    _ResumeWitness.mini,
                    _ResumeWitness.matching,
                    _ResumeWitness.completeMismatch,
                  }.contains(witness);
              final router =
                  GoRouter.of(tester.element(_rk('soundq_desktop_transport')));
              if (mini) {
                final theme = AppTheme.darkTheme;
                await tester.pumpWidget(RepaintBoundary(
                  key: _routeRasterRoot,
                  child: ChangeNotifierProvider<PlaybackState>.value(
                    value: state,
                    child: MaterialApp(
                        debugShowCheckedModeBanner: false,
                        theme: theme.copyWith(
                            textTheme: theme.textTheme
                                .apply(fontFamily: 'Space Grotesk')),
                        home:
                            const Scaffold(bottomNavigationBar: MiniPlayer())),
                  ),
                ));
              } else if (witness == _ResumeWitness.full) {
                unawaited(router.push('/player'));
              } else if (witness == _ResumeWitness.editor) {
                // Mount the same desktop editor and occurrence callback, without
                // opening the independent click-audition output route.
                unawaited(showAnalysisCorrectionEditor(
                  context: tester.element(_rk('soundq_desktop_transport')),
                  track: QueueTrack(
                      id: measuredItem.id,
                      queueItemId: a.queueItemId,
                      title: measuredItem.title,
                      duration: 3,
                      addedAt: DateTime.utc(2026)),
                  playbackListenable: state,
                  clickAudition: AnalysisClickAuditionConfiguration(
                      onPreviewChanged: (_) {}),
                  isPlaying: () => state.isPlaying,
                  onPlayPause: () async =>
                      state.playQueueItemByQueueItemId(a.queueItemId),
                ));
              }
              await _routeFrames(tester);
              final button = switch (witness) {
                _ResumeWitness.editor => _rk('analysis_workspace_play_pause'),
                _ResumeWitness.full => find.descendant(
                    of: find.byType(PlayerScreen),
                    matching: find.byTooltip('Resume'),
                  ),
                _ when mini => find.descendant(
                    of: find.byType(MiniPlayer),
                    matching: find.byTooltip('Resume'),
                  ),
                _ => find.descendant(
                    of: _rk('soundq_desktop_transport'),
                    matching: find.byTooltip('Resume'),
                  ),
              };
              expect(button, findsOneWidget);
              await tester.ensureVisible(button);
              await tester.pump();
              expect(button.hitTestable(), findsOneWidget);
              final notice = find.text(_resumeRefusalCopy);
              final escaped = <Object>[];
              Object? successorError;
              Future<void>? successor;
              final original = Completer<Object?>();
              state.settlePlay = original.complete;
              if (expiredAfterInstall) {
                f.pool.afterRenewalPublished = () async {
                  afterRenewalPublished.entered.complete();
                  await afterRenewalPublished.release.future;
                };
              }
              renewMeasuredNow = true;
              await tester.runAsync(() async {
                await runZonedGuarded(
                    () => witness == _ResumeWitness.space
                        ? tester.sendKeyEvent(LogicalKeyboardKey.space)
                        : tester.tap(button),
                    (error, stack) => escaped.add(error));
              });
              await until(() => renewalEntered.isCompleted,
                  'Mounted action enters signer');
              state.settlePlay = null;
              expect(original.isCompleted, isFalse);
              expect(notice, findsNothing);
              expect(state.currentItem, same(measuredItem));
              expect(loads, previousLoads);
              expect(f.plays, previousPlays);

              switch (witness) {
                case _ResumeWitness.navigation:
                  router.go('/playlists/7');
                  await tester.pumpAndSettle();
                  expect(router.routerDelegate.currentConfiguration.uri.path,
                      '/playlists/7');
                  router.go('/queue');
                  await tester.pumpAndSettle();
                  expect(router.routerDelegate.currentConfiguration.uri.path,
                      '/queue');
                  expect(button, findsOneWidget);
                case _ResumeWitness.account:
                  await tester.runAsync(state.retireAccount);
                  expect(state.queue, isEmpty);
                case _ResumeWitness.queue:
                  await tester.runAsync(
                      () => state.removeFromQueueByQueueItemId(a.queueItemId));
                  expect(state.currentItem!.id, '27');
                case _ResumeWitness.superseded:
                  await tester.runAsync(() async {
                    successor = state.play().then<void>((_) {},
                        onError: (Object error) {
                      successorError = error;
                    });
                  });
                  await until(() => renewalRequestCount == 2,
                      'Newer Play takes the held selection');
                default:
                  break;
              }
              final loadsAtRelease = List.of(loads);
              final playsAtRelease = List.of(f.plays);
              Future<void>? pauseAtRefusal;
              void pauseOnRefusal() {
                if (state.playbackError != null) {
                  state.removeListener(pauseOnRefusal);
                  pauseAtRefusal = state.pause();
                }
              }

              if (witness == _ResumeWitness.pauseAtRefusal) {
                state.addListener(pauseOnRefusal);
                addTearDown(() => state.removeListener(pauseOnRefusal));
              }
              releaseRenewal.complete();
              final fresh = (source: uri(19, renewed: true), at: resume);
              if (joinsRenewal) {
                await until(() => renewalLoad.entered.isCompleted,
                    'The signed replacement reached Load before publication');
                expect(state.currentItem, same(measuredItem));
                expect(loads, [...previousLoads, fresh]);
                expect(f.plays, previousPlays);
                expect(notice, findsNothing);
                expect(original.isCompleted, isFalse);

                final joined = Completer<Object?>();
                state.settlePlay = joined.complete;
                expect(button.hitTestable(), findsOneWidget);
                await tester.runAsync(() async {
                  await runZonedGuarded(() => tester.tap(button),
                      (error, stack) => escaped.add(error));
                });
                expect(joined.isCompleted, isFalse);
                expect(renewalRequestCount, 1);

                Future<void>? retire;
                await tester.runAsync(() async {
                  retire = switch (witness) {
                    _ResumeWitness.joinedExpiredPause => state.pause(),
                    _ResumeWitness.joinedExpiredSelection =>
                      state.skipToIndex(1),
                    _ResumeWitness.joinedExpiredAccount =>
                      state.retireAccount(),
                    _ => null,
                  };
                });
                if (joinedExpiry && !expiredAfterInstall) {
                  await waitForExpiry();
                  expect(state.currentItem, same(measuredItem));
                }
                renewalLoad.release.complete();
                if (expiredAfterInstall) {
                  await until(() => afterRenewalPublished.entered.isCompleted,
                      'The same renewal installed while both intents waited');
                  expect(state.currentItem!.extras!['url'],
                      fresh.source.toString());
                  expect(f.plays, previousPlays);
                  await waitForExpiry();
                  afterRenewalPublished.release.complete();
                }
                await until(() => original.isCompleted && joined.isCompleted,
                    'Both clicked Resume actions settle');
                final originalError =
                    await tester.runAsync(() => original.future);
                final joinedError = await tester.runAsync(() => joined.future);
                if (retire != null) {
                  final retired = Completer<void>();
                  await tester.runAsync(() async {
                    unawaited(retire!.then((_) => retired.complete()));
                  });
                  await until(
                      () => retired.isCompleted, 'Retiring command settles');
                }
                state.settlePlay = null;
                await tester.pump();
                await tester.pump(const Duration(milliseconds: 300));
                final shouldRefuse = joinedExpiry && retire == null;
                print(
                    'JOINED_RESUME ${witness.name} first=$originalError joined=$joinedError '
                    'visible=${notice.evaluate().isNotEmpty} requests=$renewalRequestCount '
                    'trialLoads=${loads.skip(previousLoads.length).where((load) => load == fresh).length} '
                    'plays=${f.plays.length - previousPlays.length}');
                expect(signed, [
                  ...previousRequests,
                  [19]
                ]);
                expect(
                    loads
                        .skip(previousLoads.length)
                        .where((load) => load == fresh),
                    [fresh]);
                expect(f.plays, [...previousPlays, if (!joinedExpiry) fresh]);
                expect(f.engine.isPlaying, !joinedExpiry);
                expect(originalError, isNull);
                expect(escaped, isEmpty);
                if (witness == _ResumeWitness.joinedExpiredAccount) {
                  expect(state.queue, isEmpty);
                } else if (witness == _ResumeWitness.joinedExpiredSelection) {
                  expect(state.currentItem!.id, '27');
                } else if (joinedExpiry && !expiredAfterInstall) {
                  expect(state.currentItem, same(measuredItem));
                  expect(state.position.inMilliseconds, resume);
                } else {
                  expect(state.currentItem!.extras!['url'],
                      fresh.source.toString());
                  expect(state.snapshot.currentCueId, a.cueId);
                }
                if (retire == null) {
                  expect(
                      state.snapshot.cues[0].sourceEnd.inMilliseconds, endMs);
                }
                if (shouldRefuse) {
                  expect(
                      joinedError,
                      isA<SignedAudioUrlException>()
                          .having((e) => e.code, 'code', 'PLAYBACK_URL_EXPIRED')
                          .having((e) => e.trackId, 'trackId', 19));
                  expect(state.playbackError,
                      (joinedError as SignedAudioUrlException).message);
                  expect(notice, findsOneWidget);
                  await _routeCapture(tester, 'resume-${witness.name}');
                  tester
                      .state<ScaffoldMessengerState>(
                          find.byType(ScaffoldMessenger))
                      .removeCurrentSnackBar();
                  await tester.pumpAndSettle();
                  expect(notice, findsNothing,
                      reason: 'No second queued notice');
                } else {
                  expect(joinedError, isNull);
                  expect(state.playbackError, isNull);
                  expect(notice, findsNothing);
                }
                renewMeasuredNow = false;
                break;
              }
              if (expiredBeforeInstall) {
                await until(() => renewalLoad.entered.isCompleted,
                    'Single Resume reached Load without publishing');
                expect(state.currentItem, same(measuredItem));
                expect(original.isCompleted, isFalse);
                await waitForExpiry();
                renewalLoad.release.complete();
              }
              if (expiredAfterInstall) {
                await until(() => afterRenewalPublished.entered.isCompleted,
                    'Observe the installed grant before Play settles');
                expect(state.currentItem, isNot(same(measuredItem)));
                expect(
                    state.currentItem!.extras!['url'], fresh.source.toString());
                expect(loads, [...loadsAtRelease, fresh]);
                expect(f.plays, playsAtRelease);
                expect(original.isCompleted, isFalse);
                await waitForExpiry();
                afterRenewalPublished.release.complete();
              }
              await until(() => original.isCompleted,
                  'Original mounted Resume settles after the signer release');
              final originalError =
                  (await tester.runAsync(() => original.future));
              if (successor != null) await tester.runAsync(() => successor!);
              final shouldStart =
                  nonColdIdentity || witness == _ResumeWitness.matching;
              final shouldToast = retry ||
                  expired ||
                  const {
                    _ResumeWitness.mini,
                    _ResumeWitness.full,
                    _ResumeWitness.desktop,
                    _ResumeWitness.space,
                    _ResumeWitness.editor,
                    _ResumeWitness.completeMismatch,
                  }.contains(witness);
              if (shouldToast ||
                  witness == _ResumeWitness.navigation ||
                  witness == _ResumeWitness.pauseAtRefusal) {
                expect(
                    originalError,
                    isA<SignedAudioUrlException>()
                        .having(
                            (e) => e.code,
                            'code',
                            expired
                                ? 'PLAYBACK_URL_EXPIRED'
                                : 'PLAYBACK_RENDITION_UNVERIFIED')
                        .having((e) => e.trackId, 'trackId', 19));
                if (!expired) {
                  expect((originalError as SignedAudioUrlException).message,
                      _renditionRefusal);
                }
              }
              if (witness == _ResumeWitness.pauseAtRefusal) {
                expect(pauseAtRefusal, isNotNull);
                await tester.runAsync(() => pauseAtRefusal!);
              }
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 300));
              expect(signed, [
                ...previousRequests,
                [19],
                if (successor != null) [19]
              ]);
              if (shouldStart) {
                expect(loads, [...previousLoads, fresh]);
                expect(f.plays, [...previousPlays, fresh]);
                expect(f.engine.isPlaying, isTrue);
                expect(issuedColdQueueMp3Source(state.currentItem!), isNull);
                expect(
                    measuredQueueRendition(state.currentItem!)
                        ?.source
                        .sourceRevision,
                    revision);
              } else {
                expect(loads, [
                  ...loadsAtRelease,
                  if (expiredBeforeInstall || expiredAfterInstall) fresh
                ]);
                expect(f.plays, playsAtRelease);
                expect(state.isPlaying, isFalse);
                if (!expiredAfterInstall &&
                    witness != _ResumeWitness.account &&
                    witness != _ResumeWitness.queue) {
                  expect(state.currentItem, same(measuredItem));
                  expect(state.snapshot.currentCueId, a.cueId);
                  expect(state.position.inMilliseconds, resume);
                }
              }
              if (witness == _ResumeWitness.superseded) {
                expect(
                    successorError,
                    isA<SignedAudioUrlException>().having((error) => error.code,
                        'code', 'PLAYBACK_RENDITION_UNVERIFIED'));
              }
              print(
                  'RESUME ${witness.name} escaped=${escaped.map((e) => e is SignedAudioUrlException ? e.code : e.runtimeType).toList()} visible=${notice.evaluate().isNotEmpty} loads=${loads.length - loadsAtRelease.length} plays=${f.plays.length - playsAtRelease.length}');
              if (witness == _ResumeWitness.mini ||
                  witness == _ResumeWitness.desktop ||
                  witness == _ResumeWitness.editor ||
                  witness == _ResumeWitness.completeMismatch ||
                  expired) {
                await _routeCapture(tester, 'resume-${witness.name}');
              }
              if (witness == _ResumeWitness.unrelatedFailure) {
                expect(
                    escaped.single,
                    isA<SignedAudioUrlException>().having((error) => error.code,
                        'code', 'PLAYBACK_URL_REQUEST_FAILED'));
              } else {
                expect(escaped, isEmpty,
                    reason: 'Rendered Resume owns its rendition refusal');
              }
              expect(notice, shouldToast ? findsOneWidget : findsNothing);
              if (retry) {
                expect(state.playbackError, _renditionRefusal);
                final sameTextNewerError =
                    witness == _ResumeWitness.retryWithNewerError;
                if (sameTextNewerError) {
                  f.pool.afterRenewalPublished = () async {
                    f.engine.reportSignedQueueError(_renditionRefusal);
                    // Allow the real engine error subscription to publish its
                    // identical text before the retry's Play settles.
                    await Future<void>.microtask(() {});
                  };
                }
                final retrySettled = Completer<Object?>();
                await tester.runAsync(() async {
                  unawaited(state.play().then<void>(
                      (_) => retrySettled.complete(null),
                      onError: (Object error) => retrySettled.complete(error)));
                });
                await until(() => retrySettled.isCompleted,
                    'Await the successful ordinary Resume retry');
                expect(
                    await tester.runAsync(() => retrySettled.future), isNull);
                expect(f.engine.isPlaying, isTrue);
                expect(loads, [...previousLoads, fresh]);
                expect(f.plays, [...previousPlays, fresh]);
                expect(state.playbackError,
                    sameTextNewerError ? _renditionRefusal : isNull);
              }
              renewMeasuredNow = false;
              break;
            }
            renewMeasuredNow = true;
            Object? playError;
            late Future<void> attempt;
            await tester.runAsync(() async {
              attempt =
                  state.play().then<void>((_) {}, onError: (Object error) {
                playError = error;
              });
            });
            try {
              await until(() => renewalEntered.isCompleted,
                  'Hold ordinary Play signer for measured A');
              expect(f.plays, previousPlays);
              expect(state.currentItem, same(measuredItem));
            } finally {
              releaseRenewal.complete();
              await tester.runAsync(() => attempt);
              renewMeasuredNow = false;
            }
            expect(signed, [
              ...previousRequests,
              [19]
            ]);
            expect(state.snapshot.currentCueId, a.cueId);
            expect(state.snapshot.cues[0].sourceEnd.inMilliseconds, endMs);
            expect(state.snapshot.cues[1].timelineStart.inMilliseconds, endMs);
            expect(state.position.inMilliseconds, resume);
            if (mode == _ColdMp3.measuredRenewOtherRendition ||
                mode == _ColdMp3.measuredRenewNoRevision) {
              expect(state.currentItem, same(measuredItem));
              expect(loads, previousLoads);
              expect(f.plays, previousPlays);
              expect(state.isPlaying, isFalse);
              if (mode == _ColdMp3.measuredRenewNoRevision ||
                  mode == _ColdMp3.measuredRenewOtherRendition) {
                expect(
                    playError,
                    isA<SignedAudioUrlException>()
                        .having((error) => error.code, 'code',
                            'PLAYBACK_RENDITION_UNVERIFIED')
                        .having((error) => error.trackId, 'trackId', 19)
                        .having((error) => error.message, 'message',
                            'Could not verify that the renewed link is for the same audio.'));
                expect(state.playbackError, isNotEmpty);
              }
            } else {
              expect(playError, isNull);
              final fresh = (source: uri(19, renewed: true), at: resume);
              expect(f.plays, [...previousPlays, fresh]);
              expect(loads, [...previousLoads, fresh]);
              expect(state.isPlaying, isTrue);
              expect(issuedColdQueueMp3Source(state.currentItem!) != null,
                  mode == _ColdMp3.measuredRenewComplete);
              expect(
                  measuredQueueRendition(state.currentItem!)
                      ?.source
                      .sourceRevision,
                  revision);
            }
            break;
          }
          gates[27]!.complete();
          await tester.runAsync(state.skipToNext);
          expect(state.snapshot.currentCueId, b.cueId);
          expect(f.clock.positionMs, endMs);
          break;
        case _ColdMp3.fractionalContinue || _ColdMp3.fractionalContinueAtEof:
          expect(deckA, findsOneWidget);
          final stems = _rk('queue_dj_stem_toggle');
          expect(tester.widget<OutlinedButton>(stems).onPressed, isNull);
          expect(calls.where((m) => m.startsWith('stem')), isEmpty);
          final button = _rk('queue_dj_continue');
          expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
          await tap(button);
          await until(
              () =>
                  !state.signedQueueTransportInUse &&
                  (mode == _ColdMp3.fractionalContinueAtEof ||
                      f.plays.length == 2),
              'Drain and map exact MP3 terminal cursor');
          expect(
              calls.where((m) => m == 'primaryContinueVacant'), hasLength(1));
          expect(state.snapshot.currentCueId, a.cueId);
          expect(f.plays, [
            initialPlay,
            if (mode == _ColdMp3.fractionalContinue)
              (source: uri(19), at: 1999),
          ]);
          if (mode == _ColdMp3.fractionalContinue) {
            expect(state.position.inMilliseconds, 1999);
          }
          break;
        case _ColdMp3.splitCertifiedReplay ||
              _ColdMp3.splitFinalReplay ||
              _ColdMp3.splitFinalReplaySeek:
          expect(deckA, findsOneWidget);
          eofSnapshot = true;
          await until(
              () =>
                  !state.signedQueueTransportInUse &&
                  f.clock.positionMs == aDuration,
              'Drained final split EOF');
          expect(
              state.snapshot.continuationDisposition,
              certified
                  ? ContinuationDisposition.completed
                  : isNot(ContinuationDisposition.completed));
          expect(state.snapshot.currentCueId, a.cueId);
          expect(f.plays, [initialPlay]);
          final grant = issuedColdQueueMp3Source(state.queue.single)!;
          expect(hasIssuedColdQueueMp3Grant(grant), isTrue);
          splitGrantTime = expiry!.add(const Duration(milliseconds: 1));
          expect(hasIssuedColdQueueMp3Grant(grant), isFalse);
          renewMeasuredNow = true;
          rejectReplayLoad = mode == _ColdMp3.splitFinalReplay;
          Future<Completer<Object?>> pressPlay() async {
            final result = Completer<Object?>();
            await tester.runAsync(() async {
              unawaited(state.play().then<void>((_) => result.complete(null),
                  onError: (Object e) => result.complete(e)));
            });
            return result;
          }
          final attempt = await pressPlay();
          await until(() => renewalEntered.isCompleted, 'Hold replay renewal');
          expect(f.clock.positionMs, aDuration);
          expect(f.plays, [initialPlay]);
          if (mode == _ColdMp3.splitFinalReplaySeek) {
            await tester
                .runAsync(() => state.seek(const Duration(milliseconds: 700)));
          }
          releaseRenewal.complete();
          await until(() => attempt.isCompleted, 'Settle replay renewal');
          final error = await attempt.future;
          final fresh = uri(19, renewed: true);
          if (certified) {
            expect(error, isNull);
            expect(loads.where((load) => load.source == fresh),
                [(source: fresh, at: 0)]);
            expect(f.plays, [initialPlay, (source: fresh, at: 0)]);
          } else if (rejectReplayLoad) {
            expect(error, isA<StateError>());
            expect(loads.where((load) => load.source == fresh),
                [(source: fresh, at: 0)]);
            expect(f.plays, [initialPlay]);
            expect(f.clock.positionMs, aDuration);
            expect(state.snapshot.cues.single.audioUri, uri(19));
            rejectReplayLoad = false;
            final retried = await pressPlay();
            await until(
                () => retried.isCompleted, 'Settle fresh explicit replay');
            expect(await retried.future, isNull);
            expect(loads.where((load) => load.source == fresh),
                [(source: fresh, at: 0), (source: fresh, at: 0)]);
            expect(f.plays, [initialPlay, (source: fresh, at: 0)]);
          } else {
            expect(error, isNull);
            expect(f.clock.positionMs, 700);
            expect(loads.where((load) => load.source == fresh), isEmpty);
            expect(f.plays, [initialPlay]);
          }
          expect(state.snapshot.currentCueId, a.cueId);
          expect(calls.where((m) => m == 'close'), hasLength(1));
          break;
        case _ColdMp3.fractionalEof || _ColdMp3.measuredEof:
          expect(deckA, findsOneWidget);
          if (measuredEof) {
            final observed = calls.where((call) => call == 'snapshot').length;
            tailSnapshot = true;
            await until(
                () =>
                    calls.where((call) => call == 'snapshot').length > observed,
                'Pass the catalog endpoint without native EOF');
            expect(state.snapshot.currentCueId, a.cueId);
            expect(f.plays, [initialPlay]);
          }
          gates[27]!.complete();
          eofSnapshot = true;
          await until(
              () => f.plays.length == 2, 'Verified native EOF advances to B');
          expect(calls.where((m) => m == 'close'), hasLength(1));
          expect(state.snapshot.currentCueId, b.cueId);
          expect(f.plays, [initialPlay, (source: uri(27), at: 0)]);
          expect(f.clock.positionMs, 2000);
          break;
        case _ColdMp3.admittedExpiry || _ColdMp3.admittedAuthRetired:
          expect(deckA, findsOneWidget);
          final button = _rk('queue_dj_continue');
          expect(tester.widget<IconButton>(_rk('queue_dj_play_A')).onPressed,
              isNotNull);
          if (admittedExpiry) {
            await waitForExpiry();
          } else {
            storage.beginAuthIntent();
          }
          await tester.pump();
          if (!admittedExpiry) {
            expect(state.signedQueueDeckHostReady, isFalse);
            expect(
                await tester.runAsync(() =>
                    state.continueQueueFromDj(null, routeCurrent: () => true)),
                isFalse);
            expect(calls, isNot(contains('primaryContinueVacant')));
            break;
          }
          expect(state.signedQueueDeckHostReady, isTrue);
          expect(tester.widget<IconButton>(_rk('queue_dj_play_A')).onPressed,
              isNotNull);
          final aControl = _rk('queue_dj_play_A');
          await tap(aControl);
          await until(() => find.byTooltip('Play Deck A').evaluate().isNotEmpty,
              'Acknowledge Deck A Pause after the source URL expired');
          await tap(aControl);
          await until(
              () => find.byTooltip('Pause Deck A').evaluate().isNotEmpty,
              'Acknowledge Deck A Play after the source URL expired');
          expect(
              calls.where((method) =>
                  method == 'primaryPause' || method == 'primaryPlay'),
              ['primaryPause', 'primaryPlay']);
          expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
          await tap(button);
          await until(() => f.plays.length == 2,
              'Continue through a fresh exact remote URL');
          final resumed = (source: uri(19, renewed: true), at: 400);
          expect(loads, [initialPlay, resumed]);
          expect(f.plays, [initialPlay, resumed]);
          expect(state.snapshot.currentCueId, a.cueId);
          expect(state.position.inMilliseconds, 400);
          expect(calls.where((method) => method == 'primaryContinueVacant'),
              hasLength(1));
          expect(signed, [
            [19, 27],
            [19]
          ]);
          return;
        case _ColdMp3.sharedWarm ||
              _ColdMp3.measuredBoth ||
              _ColdMp3.measuredPeerWrongRate ||
              _ColdMp3.wrongDuration ||
              _ColdMp3.detachedFallback ||
              _ColdMp3.fractional ||
              _ColdMp3.fractionalPeer ||
              _ColdMp3.fractionalPeerWrongRate ||
              _ColdMp3.catalogMilliseconds ||
              _ColdMp3.peerClear ||
              _ColdMp3.peerAvailabilityClear:
          expect(deckA, findsOneWidget);
          expect(calls.take(3), ['prepare', 'activate', 'play']);
          expect(f.voices.any((voice) => voice.isPlaying), isFalse);
          final loadB = _rk('queue_dj_load_B_${b.queueItemId}');
          await tap(loadB);
          await until(() => wire.count('deckBAvailability') == 1,
              'Admit selected B while its warm is held');
          expect(wire.count('deckBStage'), 0);
          expect(f.store.entries, isNot(contains(27)));
          final deckB = _rk('queue_dj_assignment_B_${b.queueItemId}');
          expect(deckB, findsNothing);
          if (mode == _ColdMp3.peerClear ||
              mode == _ColdMp3.peerAvailabilityClear) {
            if (mode == _ColdMp3.peerAvailabilityClear) {
              await until(() => availability.isCompleted,
                  'Hold actual B Availability reply');
            }
            final clear = (await tester.runAsync(f.cache.clear))!;
            expect(clear.deferredFiles, 2);
            if (mode == _ColdMp3.peerAvailabilityClear) {
              releaseAvailability.complete();
            }
            final refused = find.text('Deck B load not confirmed');
            await until(() => refused.evaluate().isNotEmpty,
                'Refuse B on cache clear without waiting for its ordinary warm');
            await tester.runAsync(() async {
              gates[27]!.complete();
              await f.cache.waitForPendingWarm(27);
            });
            expect(deckA, findsOneWidget);
            expect(deckB, findsNothing);
            expect(wire.count('deckBStage'), 0);
            expect(wire.count('deckBCommit'), 0);
            expect(wire.count('deckBPlay'), 0);
            expect(statuses, [0]);
            expect(downloads, unorderedEquals([19, 27]));
            expect(f.plays, [initialPlay]);
            expect(derived[19]!.existsSync(), isTrue);
            await tester.runAsync(state.returnToLegacyQueueBackend);
            expect(derived[19]!.existsSync(), isFalse);
            expect(encoded[19]!.existsSync(), isFalse);
            break;
          }
          gates[27]!.complete();
          if (mode == _ColdMp3.fractionalPeerWrongRate ||
              mode == _ColdMp3.measuredPeerWrongRate) {
            await until(
                () => find
                    .text('Deck B load not confirmed')
                    .evaluate()
                    .isNotEmpty,
                'Reject a wrong primed sample rate before B Commit');
            expect(wire.count('deckBStage'), 1);
            expect(wire.count('deckBCommit'), 0);
            expect(deckB, findsNothing);
            expect(deckA, findsOneWidget);
            expect(statuses, [0, 0]);
            break;
          }
          await until(() => deckB.evaluate().isNotEmpty,
              'Stage and commit selected cold B');
          expect(wire.count('deckBStage'), 1);
          expect(wire.count('deckBCommit'), 1);
          expect(wire.count('deckBPlay'), 0);
          await tap(_rk('queue_dj_play_B'));
          await until(
              () => find.byTooltip('Pause Deck B').evaluate().isNotEmpty,
              'Play B');
          expect(wire.count('deckBPlay'), 1);
          expect(statuses, [0, 0]);
          expect(
              downloads,
              unorderedEquals(
                  [19, 27, if (mode == _ColdMp3.detachedFallback) 19]));
          expect(f.plays, [initialPlay]);
          expect(state.snapshot.currentCueId, a.cueId);
          expect([
            for (final cue in state.snapshot.cues)
              (cue.queueItemId, cue.audioUri, cue.timelineStart, cue.sourceEnd)
          ], installed);
          await tester.runAsync(state.returnToLegacyQueueBackend);
          expect(derived.values.any((file) => file.existsSync()), isFalse);
          expect(encoded[19]!.existsSync(), mode != _ColdMp3.detachedFallback);
          expect(encoded[27]!.existsSync(), isTrue);
        case _ColdMp3.activateClear ||
              _ColdMp3.activateAuthRetired ||
              _ColdMp3.rollbackHeldFresh ||
              _ColdMp3.rollbackHeldExpired ||
              _ColdMp3.rollbackHeldRetired:
          expect(unavailable, findsOneWidget);
          expect(deckA, findsNothing);
          expect(calls, ['prepare', 'activate', 'park', 'close']);
          expect(state.signedQueueTransportInUse, isFalse);
          expect(state.snapshot.currentCueId, a.cueId);
          expect(state.position.inMilliseconds, cursorMs);
          final ordinary = [
            initialPlay,
            if (mode == _ColdMp3.activateClear ||
                mode == _ColdMp3.rollbackHeldFresh)
              (source: uri(19), at: cursorMs)
          ];
          expect(f.plays, ordinary);
          expect(loads, ordinary);
          expect(f.store.entries, isEmpty);
          expect(derived[19]!.existsSync(), isFalse);
          expect(encoded[19]!.existsSync(), isFalse);
        default:
          expect(unavailable, findsOneWidget);
          expect(deckA, findsNothing);
          expect(calls, isEmpty);
          expect(statuses, refusesAtDecoder ? [2] : isEmpty);
          expect(f.plays, [initialPlay]);
          expect(voice.isPlaying,
              mode != _ColdMp3.pause && mode != _ColdMp3.detachedCanceled);
          expect(voice.currentLocalPositionMs, cursorMs);
          expect(
              downloads,
              unorderedEquals(
                  [19, 27, if (mode == _ColdMp3.detachedCanceled) 19]));
          if (mode == _ColdMp3.detachedCanceled) {
            expect((await detached.future).existsSync(), isFalse);
          }
          if (mode == _ColdMp3.pause) expect(f.store.entries, contains(19));
          expect(state.signedQueueTransportInUse, isFalse);
      }
      expect(signed, [
        [19, 27],
        if (nonColdIdentity) [19],
        if (renewedMeasured || splitFinal) [19],
        if (mode == _ColdMp3.splitFinalReplay) [19],
        if (const {
          _ResumeWitness.superseded,
          _ResumeWitness.retry,
          _ResumeWitness.retryWithNewerError,
        }.contains(witness))
          [19],
      ]);
    } finally {
      for (final gate in gates.values) {
        if (!gate.isCompleted) gate.complete();
      }
      if (!releaseActivation.isCompleted) releaseActivation.complete();
      if (!releaseClose.isCompleted) releaseClose.complete();
      if (!releaseSetup.isCompleted) releaseSetup.complete();
      if (!releaseAvailability.isCompleted) releaseAvailability.complete();
      if (!releaseRenewal.isCompleted) releaseRenewal.complete();
      if (!renewalLoad.release.isCompleted) renewalLoad.release.complete();
      if (!afterRenewalPublished.release.isCompleted) {
        afterRenewalPublished.release.complete();
      }
      abortFixture.complete();
      await tester.runAsync(() async {
        await state.returnToLegacyQueueBackend();
        await Future.wait(bytes.keys.map(f.cache.waitForPendingWarm));
      });
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  }, skip: !Platform.isMacOS);
}
