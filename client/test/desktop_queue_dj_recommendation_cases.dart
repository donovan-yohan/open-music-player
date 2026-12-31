part of 'signed_queue_core_test.dart';

class _RadioDownloads extends FakeOfflineDownloadStore
    implements OfflineDatabase {
  @override
  Future<int> getTotalDownloadedSize() async =>
      downloads.values.fold<int>(0, (sum, d) => sum + d.fileSizeBytes);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _OfflineRadio extends ChangeNotifier implements ConnectivityService {
  @override
  bool get isOnline => false;
  @override
  bool get isOffline => true;
  @override
  bool get isWifi => false;
  @override
  Future<bool> checkConnectivity() async => false;
}

void _recommendationCases(TestWidgetsFlutterBinding binding) {
  testWidgets('desktop Playlists opens Song radio from a saved playlist',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    final playlist = PlaylistFixtureHttp(empty: false, name: 'Night ferry')
      ..radio = (mode) => {
            'algorithmVersion': 'context-radio-v3',
            'recommendations': [
              {
                'track': {
                  'id': 303,
                  'title': 'Headlights',
                  'durationMs': 181000
                },
                'reason': 'similar_vibe'
              }
            ]
          };
    final previous = HttpOverrides.current;
    HttpOverrides.global = playlist;
    addTearDown(() => HttpOverrides.global = previous);
    FlutterSecureStorage.setMockInitialValues({});
    await SecureStorage()
        .saveTokens(accessToken: 'fixture-A', refreshToken: 'fixture-R');
    final f = (await tester
        .runAsync(() => _Fixture.create(binding, startPlaying: false)))!;
    try {
      final router = await _mountQueue(tester, f.state,
          location: '/queue',
          auth: _LibraryRouteAuth(),
          api: ApiClient(storage: SecureStorage()),
          theme: AppTheme.darkTheme);
      Future<void> tap(String label) async {
        final target = find.text(label).hitTestable();
        await _routeUntil(tester, () => target.evaluate().isNotEmpty);
        await tester.tap(target);
      }

      await tap('Playlists');
      await tap('Night ferry');
      await tap('Song radio');
      await _routeUntil(
          tester, () => find.text('Headlights').evaluate().isNotEmpty);
      expect(router.canPop(), isTrue);
      expect(GoRouterState.of(tester.element(find.text('Song radio'))).uri.path,
          '/playlists/7');
      expect(jsonDecode(playlist.requests.last.body)['playlistId'], 7);
      expect(f.plays, isEmpty);
      expect(f.state.snapshot.cues, isEmpty);
      await _routeCapture(tester, 'desktop-playlist-song-radio');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });

  if (!_enabled) return;
  for (final (offline, name) in [
    (true, 'FLX4 Next Tab works offline'),
    (false, 'only fall back when live tempo is unknown'),
  ]) {
    testWidgets('desktop /queue Recommendations $name', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      await loadFlightFonts(tester);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final connection = offline ? _OfflineRadio() : null;
      if (connection != null) addTearDown(connection.dispose);
      final radio = RadioRequestFixture(
          radioReply: () async => http.Response(
              jsonEncode({
                'algorithmVersion': 'context-radio-v3',
                'recommendations': []
              }),
              200));
      final match = _MatchReplay()..rates['A'] = offline ? 1.0 : 1.16;
      final physical = _BrowseWire();
      final f = (await tester.runAsync(() async {
        final f = await _Fixture.create(binding, djSourceBpm: 270);
        await f.seedRecordedGeneration();
        return f;
      }))!;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
          (call) async {
        if (call.method == 'activate') {
          return {
            ...await f.wire.handle(call) as Map,
            ...physical.caps,
            'djDeckFrameVersion': 1
          };
        }
        if (call.method == 'djDeckFrame') {
          return match.handle(
              call.method, Map<String, dynamic>.from(call.arguments as Map));
        }
        if (call.method == 'flx4Input') {
          return physical
              .poll(Map<String, dynamic>.from(call.arguments as Map));
        }
        return f.wire.handle(call);
      });
      try {
        await _mountQueue(tester, f.state,
            api: radio.api,
            auth: _LibraryRouteAuth(),
            connectivity: connection,
            theme: SoundQDesktopTheme.apply(AppTheme.darkTheme));
        await _routeFrames(tester);
        await tester.tap(_rk('queue_dj_view_switch'));
        await _routeFrames(tester);
        await tester.runAsync(() => tester.tap(_rk('queue_dj_activate')));
        await _routeUntil(
            tester, () => _rk('queue_dj_dock').evaluate().isNotEmpty);
        if (!offline) {
          await _routeUntil(
              tester, () => find.text('313.2').evaluate().isNotEmpty);
          await tester.tap(find.widgetWithText(TextButton, 'Recommendations'));
          await _routeFrames(tester);
          await tester.pump(const Duration(milliseconds: 350));
          expect(radio.radioRequests, isEmpty);
          expect(find.text('Recommendations unavailable at this tempo.'),
              findsOneWidget);
          // No accepted rate: let the server use the seed analysis.
          match.deny = 'A';
          final empty = find.text('No tempo matches found.');
          await _routeUntil(tester, () => empty.evaluate().isNotEmpty);
          expect(jsonDecode(radio.radioRequests.single.body), {
            'mode': 'mix',
            'context': 'song',
            'sources': 'library',
            'seedTrackIds': [19],
            'excludeTrackIds': [19],
            'limit': 5,
          });
          match.deny = null;
          match.rates['A'] = 1.0;
          await _routeUntil(tester, () => radio.radioRequests.length == 2);
          expect(jsonDecode(radio.radioRequests.last.body)['mixBpm'], 270);
          return;
        }
        await physical.send(tester, 'nextTab');
        final old = physical.lastDeliveredRevision!;
        final signs = radio.signingRequests.length;
        await tester.tap(find.widgetWithText(TextButton, 'Recommendations'));
        await _routeFrames(tester);
        expect(find.text('Library is offline'), findsOneWidget);
        await physical.send(tester, 'nextTab', stale: old);
        await physical.send(tester, 'turn', steps: 1);
        await physical.send(tester, 'loadB');
        expect(find.text('Library is offline'), findsOneWidget);
        await physical.send(tester, 'nextTab');
        expect(_rk('queue_dj_search'), findsOneWidget);
        expect(radio.radioRequests, isEmpty);
        expect(radio.signingRequests, hasLength(signs));
        expect(f.wire.calls, isNot(contains('deckBStage')));
      } finally {
        await tester.runAsync(f.state.returnToLegacyQueueBackend);
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
  _recommendationDeckCase(binding, dragB: true);
  _recommendationDeckCase(binding, dragB: false);
}

void _recommendationDeckCase(TestWidgetsFlutterBinding binding,
    {required bool dragB,
    String Function()? decoder,
    bool wrongReceipt = false}) {
  final mp3 = decoder != null;
  final extension = mp3 ? 'mp3' : 'wav';
  testWidgets(
      'desktop /queue Recommendations ${dragB ? 'download and drag B then drag A' : 'stale reads and explicit Load B'} ($extension)${wrongReceipt ? ' rejects wrong SHA' : ''}',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize =
        dragB ? const Size(1440, 900) : const Size(1280, 740);
    addTearDown(tester.view.reset);
    await loadFlightFonts(tester);
    await _primeDjArtwork();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final sim = _ManualOccupiedAWire('Library', incomingA: 28);
    final match = _MatchReplay()..rates['A'] = 1.05;
    match.frames['B'] = 0;
    final requests = <Map<String, dynamic>>[];
    final reads = <int>[], signs = <int>[], transfers = <String>[];
    final stale = Completer<void>();
    final db = _RadioDownloads();
    final storage = SecureStorage(tokenStorage: MemoryTokens());
    late List<int> bytes;
    Future<void> transfer(String url, String path,
        {CancelToken? cancelToken, void Function(int, int)? onProgress}) async {
      transfers.add(url);
      await File(path).writeAsBytes(bytes);
      onProgress?.call(bytes.length, bytes.length);
    }

    late final _PairFixture pair;
    final api = ApiClient(
        storage: storage,
        dio: mockQueueDio((request) async {
          expectSync(request.headers['authorization'], 'Bearer fixture-A');
          http.Response ok(Object data) => http.Response(jsonEncode(data), 200);
          if (request.url.path.endsWith('/radio/recommendations')) {
            expectSync(request.method, 'POST');
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            requests.add(body);
            final held = !dragB && requests.length == 1;
            if (held) await stale.future;
            final paired = dragB && (body['seedTrackIds'] as List).length == 2;
            final ids = held
                ? [99]
                : [
                    27,
                    28,
                    if (paired) ...[29, 30]
                  ];
            return ok({
              'algorithmVersion': 'context-radio-v3',
              'recommendations': [
                for (final id in ids)
                  {
                    'track': {
                      'id': id,
                      'title': 'Radio $id',
                      'durationMs': 6000
                    },
                    'bpm': id == 27 ? 125.5 : 124.0,
                    'reason': 'close_tempo'
                  }
              ]
            });
          }
          if (request.url.path.endsWith('/library')) {
            final id = int.parse(request.url.queryParameters['track_id']!);
            reads.add(id);
            return ok({
              'total': 1,
              'tracks': [
                {
                  'id': id,
                  'title': switch (id) {
                    27 => 'Afterimage',
                    29 => 'Circles',
                    30 => 'Blue hour',
                    _ => 'Last train'
                  },
                  'artist': 'Mira Vale',
                  'album': 'Night ferry',
                  'artwork_url': _artworkUrl(id == 27 ? 'cyan' : 'rose'),
                  'artwork_kind': 'cover_art',
                  'duration_ms': 6000,
                  'file_size_bytes': bytes.length,
                  'source_revision': _ExactLibraryRoute.revision,
                  'analysis_status': 'analyzed',
                  'analysis_summary': {
                    'bpm': {'value': 125.5, 'confidence': .96}
                  }
                }
              ]
            });
          }
          if (!request.url.path.endsWith('/playback/urls')) {
            return http.Response('{}', 404);
          }
          final body = jsonDecode(request.body) as Map;
          final id = (body['trackIds'] as List).single as int;
          if (id == 19 && !body.containsKey('librarySourceRevision')) {
            return http.Response('{}', 404);
          }
          final exact = body.containsKey('librarySourceRevision');
          if (exact) {
            signs.add(id);
            expectSync(
                body['librarySourceRevision'], _ExactLibraryRoute.revision);
          }
          return ok({
            'urls': [
              {
                'trackId': id,
                'url':
                    'https://fixture.invalid/${exact ? 'deck' : 'device'}-$id.$extension',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(minutes: 3))
                    .toIso8601String(),
                'contentType': mp3 ? 'audio/mpeg' : 'audio/wav',
                'etag': md5.convert(bytes).toString(),
                'sizeBytes': bytes.length,
                'sourceRevision': 'b' * 64,
                'sourceSha256': 'sha256:${sha256.convert(bytes)}',
                if (exact) 'librarySourceRevision': _ExactLibraryRoute.revision,
              }
            ]
          });
        }));
    final service = DownloadService(
        db: db,
        signedAudioUrlService: SignedAudioUrlService(api),
        downloadDirectoryProvider: () async => pair.f.old.parent.path,
        downloader: transfer);
    addTearDown(service.dispose);
    pair = (await tester.runAsync(() async {
      await storage.saveTokens(
          accessToken: 'fixture-A', refreshToken: 'fixture-refresh');
      return _PairFixture.create(binding, mp3 ? 'stale' : 'rate',
          activate: false,
          withDjBpm: true,
          explicitDownloads: service,
          downloader: transfer, wrap: (wire, call) async {
        switch (call.method) {
          case 'activate':
            return {...await wire.handle(call) as Map, 'djDeckFrameVersion': 1};
          case 'flx4RouteAuthority':
            return null;
          case 'djDeckFrame':
            final args = Map<String, dynamic>.from(call.arguments as Map);
            return {
              ...await match.handle(call.method, args),
              if (!mp3 && args['sourceId'] != 19) ...{
                'sourceRateHz': 24000,
                'sourceFrames': 144000
              }
            };
        }
        return sim.handle(wire, call);
      });
    }))!;
    sim.queuePeerPath = pair.peerFile.path;
    final decoded = <Map>[];
    if (decoder != null) {
      bytes = File('test/fixtures/queue-cache-b.mp3').readAsBytesSync();
      final messenger = binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_mp3Channel, (call) async {
        final worker = await Process.start(decoder(), ['--timing-source']);
        worker.stdin.write(jsonEncode(call.arguments));
        await worker.stdin.close();
        final [result, errors, code] = await Future.wait<Object>([
          utf8.decoder.bind(worker.stdout).join(),
          utf8.decoder.bind(worker.stderr).join(),
          worker.exitCode,
        ]);
        expectSync(code, 0, reason: '$errors');
        decoded.add(jsonDecode(result as String) as Map);
        return {
          ...decoded.last,
          if (wrongReceipt) 'sourceSha256': 'sha256:${'0' * 64}'
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_mp3Channel, null));
    } else {
      bytes = (await tester.runAsync(pair.peerFile.readAsBytes))!..[44] ^= 1;
    }
    final state = pair.f.state;
    final before = state.snapshot;

    final downloads = DownloadState(downloadService: service, db: db);
    Future<void> visible(Finder finder) =>
        _routeUntil(tester, () => finder.hitTestable().evaluate().isNotEmpty);
    Future<void> tap(Finder finder) async {
      await visible(finder);
      await tester.runAsync(() => tester.tap(finder.hitTestable().last));
    }

    Finder tab(String label) => find.widgetWithText(TextButton, label);
    final rec = tab('Recommendations');
    Finder song(String title) => find.descendant(
        of: find.byType(DesktopQueueDjLibrary), matching: find.text(title));
    final first = song('Afterimage'), second = song('Last train');
    Future<TestGesture> drag(Finder row, String side) async {
      final gesture = await tester.startGesture(tester.getCenter(row),
          kind: ui.PointerDeviceKind.mouse);
      await gesture.moveBy(const Offset(0, -24));
      await tester.pump();
      await gesture.moveTo(tester.getCenter(_rk('queue_dj_drop_$side')));
      await tester.pump();
      return gesture;
    }

    try {
      await _mountQueue(tester, state,
          api: api,
          auth: _LibraryRouteAuth(),
          deviceDownloads: downloads,
          theme: SoundQDesktopTheme.apply(AppTheme.darkTheme));
      await tap(_rk('queue_dj_view_switch'));
      await tap(_rk('queue_dj_activate'));
      await visible(find.text('126.0'));
      expect(requests, isEmpty);
      await tap(rec);
      await _routeUntil(tester, () => requests.isNotEmpty);
      expect(requests.single, {
        'mode': 'mix',
        'context': 'song',
        'sources': 'library',
        'seedTrackIds': [19],
        'excludeTrackIds': [19],
        'limit': 5,
        'mixBpm': 126
      });
      if (!dragB) {
        match.rates['A'] = 1.025;
        await visible(first);
        stale.complete();
        await _routeFrames(tester);
        expect(requests.last['mixBpm'], closeTo(123, .0001));
        expect(reads, isNot(contains(99)));
      }
      await visible(first);
      expect(find.text('125.5 BPM'), findsOneWidget);
      expect(find.text('Mira Vale • Night ferry'), findsWidgets);
      expect(signs, isEmpty);
      expect(transfers, isEmpty);
      expect(sim.calls, isNot(contains('deckBStage')));
      if (dragB) {
        await tap(find.byTooltip('Download to device').first);
        await visible(find.byTooltip('Downloaded'));
        expect(db.tracks.keys, [27]);
        expect(
            await tester.runAsync(
                () => File(db.downloads[27]!.localPath).readAsBytes()),
            bytes);
        expect(transfers, ['https://fixture.invalid/device-27.wav']);
        await tester.runAsync(() => downloads.deleteDownload(27));
        await tester.pump();
        expect(downloads.getProgress(27), isNull);
        expect(downloads.isDownloading(27), isFalse);
        expect(find.byTooltip('Downloaded'), findsNothing);
        expect(find.byTooltip('Download to device'), findsNWidgets(2));
        await tap(find.byTooltip('Download to device').first);
        await visible(find.byTooltip('Downloaded'));
        expect(downloads.downloadedTrackIds, {27});
        expect(
            transfers, List.filled(2, 'https://fixture.invalid/device-27.wav'));
        expect(signs, isEmpty);
        expect(sim.calls, isNot(contains('deckBStage')));
        await _routeCapture(tester, 'recommendations-1440');
        final held = await drag(first, 'b');
        await _routeCapture(tester, 'recommendations-drop-b');
        await tester.runAsync(held.up);
      } else {
        final held = await drag(first, 'b');
        match.rates['A'] = 1.0;
        await _routeUntil(
            tester, () => requests.length >= 3 && first.evaluate().isNotEmpty);
        await tester.runAsync(held.up);
        await _routeFrames(tester);
        expect(signs, isEmpty);
        await tap(first);
        final load = _rk('queue_dj_library_load_b');
        await visible(load);
        final old = tester.widget<TextButton>(load).onPressed!;
        await tap(find.byTooltip('Hide Afterimage'));
        await tester.pump();
        expect(first, findsNothing);
        await tap(tab('Queue'));
        await tester.pump();
        await tap(rec);
        await visible(second);
        expect(first, findsNothing);
        await tap(find.text('Restore hidden'));
        await visible(first);
        old();
        await _routeFrames(tester);
        expect(signs, isEmpty);
        await tap(first);
        await visible(load);
        if (!mp3) {
          await _routeCapture(tester, 'recommendations-1280');
        } else if (wrongReceipt) {
          // A real decode with a mismatched source receipt is still inadmissible.
          await tap(load);
          await visible(find.text('Deck B load not confirmed'));
          expect(sim.calls, isNot(contains('deckBStage')));
          expect(sim.manualBPlays, 0);
          expect(decoded.single['sourceSha256'],
              'sha256:${sha256.convert(bytes)}');
          expect(signs, [27]);
          expect(state.snapshot.currentCueId, before.currentCueId);
          expect(find.byTooltip('Pause Deck A'), findsOneWidget);
          return;
        }
        await tap(load);
      }
      await visible(_rk('queue_dj_library_b_zero'));
      expect(signs, [27]);
      expect(
          transfers,
          dragB
              ? List.filled(2, 'https://fixture.invalid/device-27.wav')
              : ['https://fixture.invalid/deck-27.$extension']);
      if (mp3) {
        expect(decoded, hasLength(1));
        expect(decoded.last['sourceSha256'], 'sha256:${sha256.convert(bytes)}');
        expect(decoded.last['sourceFrames'], 96000);
      }
      expect(sim.manualBPlays, 0);
      expect(sim.calls.where((c) => c == 'deckBStage'), hasLength(1));
      expect(find.byTooltip('Pause Deck A'), findsOneWidget);
      await visible(second);
      expect(first, findsNothing);
      expect(requests.last['seedTrackIds'], [19, 27]);
      if (dragB) {
        await tap(_rk('queue_dj_play_B'));
        await visible(find.byTooltip('Pause Deck B'));
        await visible(second);
        await tap(find.byTooltip('Hide Circles'));
        final restore = find.widgetWithText(TextButton, 'Restore hidden');
        await visible(restore);
        Finder icon(String tooltip) => find
            .byWidgetPredicate((w) => w is IconButton && w.tooltip == tooltip);
        final hide = icon('Hide Blue hour');
        final refresh = icon('Refresh recommendations');
        final actions = [
          tester.widget<IconButton>(hide).onPressed!,
          tester.widget<TextButton>(restore).onPressed!,
          tester.widget<IconButton>(refresh).onPressed!,
        ];
        final beforeLoad = requests.length;
        match.frames['A'] = 0;
        final held = await drag(second, 'a');
        await _routeCapture(tester, 'recommendations-drop-a');
        await tester.runAsync(held.up);
        await _routeUntil(
            tester,
            () =>
                sim.sawAJoinPending ||
                find.text('Deck A load not confirmed').evaluate().isNotEmpty);
        expect(sim.committed, isTrue,
            reason: 'signs=$signs, calls=${sim.calls}');
        expect(sim.sawAJoinPending, isTrue);
        expect(_rk('queue_dj_library_a_zero'), findsNothing);
        expect(tester.widget<IconButton>(hide).onPressed, isNull);
        expect(tester.widget<TextButton>(restore).onPressed, isNull);
        expect(tester.widget<IconButton>(refresh).onPressed, isNull);
        for (final control in [hide, restore, refresh]) {
          await tester.tapAt(tester.getCenter(control));
        }
        // A callback captured just before the drop must also be inert.
        for (final action in actions) {
          action();
        }
        await _routeFrames(tester);
        expect(second, findsOneWidget);
        final selectedRow = find.ancestor(
            of: second,
            matching: find.byWidgetPredicate(
                (w) => w is Semantics && w.properties.selected == true));
        expect(selectedRow, findsOneWidget,
            reason: 'Disabled Hide must not select its enclosing row');
        expect(song('Blue hour'), findsOneWidget);
        expect(song('Circles'), findsNothing);
        expect(requests, hasLength(beforeLoad));
        sim.holdAJoin = false;
        await visible(_rk('queue_dj_library_a_zero'));
        expect(signs, [27, 28]);
        expect(sim.stage!['sourceId'], 28);
        expect(sim.manualAPlays, 0);
        expect(sim.manualBPlays, 1);
        await _routeUntil(
            tester, () => requests.last['seedTrackIds'].first == 27);
        expect(requests.last['seedTrackIds'], [27, 28]);
        expect(requests.last['mixBpm'], 125.5);
        await visible(song('Blue hour'));
        expect(song('Circles'), findsNothing);
        expect(requests, hasLength(beforeLoad + 1));
        expect(find.text('Deck A load not confirmed'), findsNothing);
        await tap(restore);
        await visible(song('Circles'));
        await tap(refresh);
        await _routeUntil(tester, () => requests.length == beforeLoad + 2);
      }
      expect(state.snapshot.currentCueId, before.currentCueId);
      expect(state.snapshot.cues.map((cue) => cue.queueItemId),
          before.cues.map((cue) => cue.queueItemId));
      expect(pair.f.plays, hasLength(1));
      expect(tester.takeException(), isNull);
    } finally {
      sim.holdAJoin = false;
      if (!stale.isCompleted) stale.complete();
      await tester.runAsync(state.returnToLegacyQueueBackend);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
