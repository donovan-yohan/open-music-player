part of 'signed_queue_core_test.dart';

class _LoopbackClient extends HttpOverrides {}

final _fixtureStores = <String>{};

// Start the compiled authenticated router; the only substitutes are the SQL
// fixture, object storage and the private TLS root. No qualification injection.
Future<
    ({
      ApiClient api,
      Dio dio,
      Future<void> Function(Future<void> Function()) withIO,
      List<String> gets
    })> _stemPeer(SecureStorage secure, String mode, {String? pair}) async {
  final env = Platform.environment;
  final dir = await Directory.systemTemp.createTemp('estimate-route-');
  final hello = File('${dir.path}/ready');
  final server = await Process.start(env['SOUNDQ_STEM_API']!, [
    r'-test.run=^TestEstimatedStemLoopback$'
  ], environment: {
    if (pair != null) 'SOUNDQ_STEM_PAIR': pair,
    'SOUNDQ_STEM_HANDSHAKE': hello.path,
    'SOUNDQ_STEM_CASE': mode
  });
  final stdout = server.stdout.transform(utf8.decoder).join(),
      stderr = server.stderr.transform(utf8.decoder).join();
  addTearDown(() async {
    await server.stdin.close();
    final code = await server.exitCode;
    await dir.delete(recursive: true);
    expect(code, 0, reason: '${await stdout} ${await stderr}');
  });
  for (var i = 0; i < 150 && !await hello.exists(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  final h = jsonDecode(await hello.readAsString());
  await secure.saveTokens(accessToken: h['token'], refreshToken: 'offline');
  final gets = <String>[];
  final dio = Dio()
    ..httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () => _LoopbackClient().createHttpClient(null)
          ..findProxy = (_) => 'DIRECT');
  final api = ApiClient(storage: secure, dio: dio);
  dio.options.baseUrl = h['api'];
  dio.interceptors.add(InterceptorsWrapper(onResponse: (r, next) {
    gets.add(
        '${r.requestOptions.uri.path}:${r.requestOptions.queryParameters['includeUrls']}:${r.statusCode}');
    next.next(r);
  }, onError: (e, next) {
    gets.add(
        '${e.requestOptions.uri.path}:${e.requestOptions.queryParameters['includeUrls']}:${e.response?.statusCode}');
    next.next(e);
  }));
  addTearDown(() => dio.close(force: true));
  final bundle = env['SOUNDQ_STEM_BUNDLE']!;
  _fixtureStores.add(h['objects'] as String);
  addTearDown(() => _fixtureStores.remove(h['objects']));
  final ca = SecurityContext()
    ..setTrustedCertificatesBytes(utf8.encode(h['cert']));
  Future<void> withIO(Future<void> Function() action) async {
    final outer = Zone.current;
    await IOOverrides.runZoned(
        () => HttpOverrides.runZoned(action,
            createHttpClient: (_) => _LoopbackClient().createHttpClient(ca)
              ..findProxy = (uri) {
                if (!_fixtureStores.contains(uri.origin)) {
                  throw StateError('Not the fixture object store');
                }
                return 'DIRECT';
              }),
        fseGetType: (path, follow) =>
            outer.run(() => FileSystemEntity.type(path, followLinks: follow)),
        createFile: (path) => outer.run(() => File(
            path == Platform.resolvedExecutable
                ? '$bundle/Contents/MacOS/Runner'
                : path)));
  }

  return (api: api, dio: dio, withIO: withIO, gets: gets);
}

// Keep the normal Dio session/adapter stack; only the endpoint and synthetic
// token storage differ. No presigned URL returned by this fixture is fetched.
Future<ApiClient> _loopbackStemApi(SecureStorage storage, String token,
    Future<Object?> Function(HttpRequest) respond) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    expectSync(request.headers.value('authorization'), 'Bearer $token');
    final body = await respond(request);
    request.response.persistentConnection = false;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  });
  final dio = Dio()
    ..httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () => _LoopbackClient().createHttpClient(null)
          ..findProxy = (_) => 'DIRECT');
  final api = ApiClient(storage: storage, dio: dio);
  dio.options.baseUrl = 'http://127.0.0.1:${server.port}/api/v1';
  addTearDown(() => dio.close(force: true));
  return api;
}

// The caller supplies verified private media. Only the channel and HTTP
// adapter are replaced; the route, pin, member acquisition and decoder run.
void _qualifiedStemCases(TestWidgetsFlutterBinding binding) {
  final input = Platform.environment['SOUNDQ_STEM_PAIR'];
  if (!_enabled || input == null) return;
  for (final mode in [
    'A',
    'B',
    'discover A',
    'discover B',
    'discover swapped A',
    'discover retire B'
  ]) {
    final discover = mode.startsWith('discover');
    final side = mode.endsWith('A') ? 'A' : 'B';
    testWidgets('desktop /queue qualified five roles: $mode', (tester) async {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      final row = jsonDecode(
          File('$input/route-bindings.json').readAsStringSync())[side];
      final track = row['track_id'] as int,
          revision = row['publication_source_revision'] as String;
      final status =
          jsonDecode(File('$input/$side/scoped-route.json').readAsStringSync())
              as Map<String, dynamic>;
      final storage = SecureStorage(tokenStorage: MemoryTokens());
      await tester.runAsync(() => storage.saveTokens(
          accessToken: 'private-fixture', refreshToken: 'fake'));
      final requests = <String>[];
      final entered = Completer<void>(), release = Completer<void>();
      final peer = discover
          ? null
          : await tester.runAsync(() => _stemPeer(storage, "normal"));
      final api = discover
          ? (await tester.runAsync(() =>
              _loopbackStemApi(storage, 'private-fixture', (request) async {
                final path = request.uri.path;
                requests.add(path);
                final dynamic body;
                expectSync(request.method,
                    path.endsWith('/playback/urls') ? 'POST' : 'GET');
                if (path.endsWith('/playback/urls')) {
                  expectSync(
                      jsonDecode(
                          await utf8.decoder.bind(request).join())['trackIds'],
                      [track]);
                  body = {
                    'urls': [
                      {
                        'trackId': track,
                        'sourceRevision': revision,
                        'url': 'https://fixture.invalid/original',
                        'expiresAt': DateTime.now()
                            .toUtc()
                            .add(const Duration(minutes: 5))
                            .toIso8601String()
                      }
                    ]
                  };
                } else {
                  expectSync(path, '/api/v1/tracks/$track/stems');
                  expectSync(request.uri.queryParameters, {
                    'includeUrls': '0',
                    'channelSet': 'stems5-hybrid-v1',
                    'sourceRevision': revision
                  });
                  if (!entered.isCompleted) entered.complete();
                  if (mode.contains('retire')) await release.future;
                  // Synthetic versioned metadata; the unchanged sealed-version
                  // control runs through the real router in the return cases.
                  body = Map.of(status)
                    ..remove('memberDownloads')
                    ..['publicationMarker'] = 'f' * 64;
                  body['publishedManifest']['provenance']['inference_provider']
                      ['version'] = '0.47.0';
                  if (mode.contains('swapped')) {
                    // A producer that misnames two outputs still reconstructs exactly
                    // the same sum. Keep every label-to-descriptor echo consistent.
                    final manifest = body['publishedManifest'];
                    final artifacts = manifest['artifacts'];
                    final hashes = manifest['provenance']
                        ['reconstruction_landmarks']['member_sha256'];
                    final objects = artifacts['objects'] as List;
                    final vocal = objects
                            .singleWhere((o) => o['channel'] == 'vocals'),
                        melody = objects
                            .singleWhere((o) => o['channel'] == 'melody');
                    for (final field in ['bytes', 'sha256']) {
                      final tmp = vocal[field];
                      vocal[field] = melody[field];
                      melody[field] = tmp;
                    }
                    for (final object in [vocal, melody]) {
                      hashes[object['channel']] = object['sha256'];
                      object['key'] = (object['key'] as String).replaceFirst(
                          RegExp(r'[a-f0-9]{64}\.opus$'),
                          '${object['sha256']}.opus');
                    }
                    final energy = artifacts['energy']['channels'];
                    final tmp = energy['vocals'];
                    energy['vocals'] = energy['melody'];
                    energy['melody'] = tmp;
                    body['artifacts'] = artifacts;
                  }
                }
                return body;
              })))!
          : peer!.api;
      final f = (await tester.runAsync(() async {
        final f = await _Fixture.create(binding, startPlaying: false);
        await File('$input/$side/source.wav').copy(f.old.path);
        f.paths.overrides[track] = f.old.path;
        await f.store.upsertEntry(f.entry(f.old, trackId: track));
        await f.state.playQueue([
          {'id': track, 'title': 'Fixture', 'duration': 3, 'duration_ms': 3000}
        ]);
        return f;
      }))!;
      final wire = <Map<String, Object?>>[];
      final token = f.wire.data['stereo:1']['reply']['token'] as String;
      var sequence = 3, cursor = 11890;
      final key = {
        'sourceId': track,
        'generation': 1,
        'assignmentSequence': 1,
        'traversalRevision': 2
      };
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
          (call) async {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        if (call.method.startsWith('stem')) {
          expect(args['token'], token);
          wire.add({'method': call.method, 'arguments': args});
          final base = {'token': token, 'attempt': 1};
          return switch (call.method) {
            'stemCapture' => {
                ...base,
                'status': 'captured',
                'outputStreamEpoch': 1,
                'slots': [
                  {
                    ...key,
                    'sourceFrames': 144000,
                    'sourceRateHz': 48000,
                    'sourceFrame': cursor.toDouble()
                  },
                  {}
                ]
              },
            'stemPosition' => {
                ...base,
                'status': 'current',
                'frames': [cursor.toDouble(), 0.0]
              },
            'stemBind' || 'stemRefill' || 'stemGain' => {
                ...base,
                'status': 'submitted',
                'sequence': ++sequence
              },
            'stemObserve' => {
                ...base,
                'status': 'applied',
                'sequence': sequence
              },
            'stemArm' => {...base, 'status': 'admitted'},
            'stemDisable' => {...base, 'status': 'disabled'},
            _ => throw StateError(call.method),
          };
        }
        if (call.method == 'flx4RouteAuthority' || call.method == 'park') {
          return <String, Object?>{};
        }
        if (call.method == 'primaryAvailability') {
          return {'token': token, 'status': 'available'};
        }
        if (call.method == 'mixerState') {
          return _stripDiscovery(
              {'token': token, 'outputEpoch': 1, ...key}, const {});
        }
        final name = {
          'prepare': 'stereo:0',
          'activate': 'stereo:1',
          'play': 'stereo:2',
          'snapshot': 'stereo:4',
          'close': 'stereo:32'
        }[call.method];
        if (name == null) throw MissingPluginException(call.method);
        final record = f.wire.data[name];
        if (call.method == 'prepare') {
          expect(args['path'], f.old.path);
          expect(args['sourceId'], track);
        }
        final r = Map<String, dynamic>.from(record['reply'] as Map);
        if (r.containsKey('sourceId')) {
          r.addAll(
              {'sourceId': track, 'generation': 1, 'sourceFrames': 144000});
        }
        for (final field in record['replyDoubles'] as List) {
          r[field.single] = (r[field.single] as num).toDouble();
        }
        return r;
      });
      await _mountQueue(tester, f.state, api: api);
      try {
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        if (discover) {
          final notice = find.byTooltip('Deck A: Estimated stems available.');
          await _routeUntil(tester, () => entered.isCompleted);
          if (mode.contains('retire')) {
            await tester.runAsync(() => storage.clearTokens());
            release.complete();
            await _routeFrames(tester);
            expect(notice, findsNothing);
          } else {
            await _routeUntil(tester, () => notice.evaluate().isNotEmpty);
            expect(notice, findsOneWidget);
            final accepted =
                tester.element(notice).read<DeckStemObservations>().a!;
            final evidence = accepted()!;
            expect(evidence.trackId, track);
            expect(evidence.generation, row['generation']);
            expect(evidence.revision, revision);
            expect(evidence.sourceHash, row['source_sha256']);
            expect(evidence.frames, 144000);
            expect(evidence.observations, hasLength(8));
            final expected = {
              for (final m in status['memberDownloads'])
                m['channel']: m['sha256']
            };
            if (mode.contains('swapped')) {
              final tmp = expected['vocals'];
              expected['vocals'] = expected['melody'];
              expected['melody'] = tmp;
            }
            expect(evidence.memberHashes, expected);
            expect(
                tester
                    .widget<OutlinedButton>(_rk('queue_dj_stem_toggle'))
                    .onPressed,
                isNotNull);
            await tester.runAsync(() => storage.clearTokens());
            expect(accepted(), isNull);
            await _routeUntil(tester, () => notice.evaluate().isEmpty);
          }
          expect(requests,
              ['/api/v1/playback/urls', '/api/v1/tracks/$track/stems']);
          expect(wire, isEmpty);
          return;
        }
        final toggle = _rk('queue_dj_stem_toggle');
        await _routeUntil(tester,
            () => tester.widget<OutlinedButton>(toggle).onPressed != null);
        await tester.runAsync(() => peer!.withIO(() async {
              await tester.tap(toggle);
              for (var i = 0;
                  i < 250 && !wire.any((r) => r['method'] == 'stemArm');
                  i++) {
                await Future<void>.delayed(const Duration(milliseconds: 10));
              }
            }));
        expect(wire.map((r) => r['method']), contains('stemArm'));
        await _routeFrames(tester);
        for (var r = 0; r < 5; r++) {
          await tester.runAsync(() =>
              tester.tap(_rk('queue_dj_stem_a_${signedQueueStemRoles[r]}')));
          await _routeUntil(
              tester,
              () =>
                  tester
                      .getSemantics(
                          _rk('queue_dj_stem_a_${signedQueueStemRoles[r]}'))
                      .value ==
                  '0%');
          final gain = wire
              .lastWhere((r) => r['method'] == 'stemGain')['arguments'] as Map;
          expect([gain['slot'], gain['role'], gain['gain']], [0, r, 0.0]);
        }
        cursor += 10000;
        await tester.runAsync(() async {
          for (var i = 0;
              i < 150 && !wire.any((r) => r['method'] == 'stemRefill');
              i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        expect(wire.where((r) => r['method'] == 'stemRefill'), hasLength(1));
        await tester.runAsync(() => tester.tap(toggle));
        await _routeUntil(
            tester, () => wire.any((r) => r['method'] == 'stemDisable'));
        await tester.runAsync(() async {
          Iterable<FileSystemEntity> assets() => Directory.systemTemp
              .listSync()
              .where((f) => RegExp(r'/(?:ready-|\.staging-)[0-9a-f]{64}-')
                  .hasMatch(f.path));
          for (var i = 0; i < 200 && assets().isNotEmpty; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(assets(), isEmpty);
        });
        expect(wire.where((r) => r['method'] == 'stemGain'), hasLength(5));
      } finally {
        if (!release.isCompleted) release.complete();
        if (f.state.signedQueueTransportInUse) {
          await tester.runAsync(() => f.state
              .returnToLegacyQueueBackend()
              .timeout(const Duration(seconds: 4)));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}
