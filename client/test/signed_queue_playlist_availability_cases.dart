part of 'signed_queue_core_test.dart';

void _playlistAvailabilityCases(TestWidgetsFlutterBinding binding) {
  for (final size in [50, 51]) {
    _availabilityTest('healthy mounted playlist signs $size remote tracks',
        (tester) async {
      final ids = List.generate(size, (i) => 19 + i);
      final f = await _mountAvailabilityPlaylist(tester, binding, ids: ids);
      expect(f.audio.plays, isEmpty);
      final error = await _runMountedPlaylistPlay(tester);
      debugPrint('PLAYLIST_BOUNDARY size=$size '
          'batches=${f.requests.map((batch) => batch.length).toList()} '
          'plays=${f.audio.plays.length} '
          'status=${error is SignedAudioUrlException ? error.statusCode : null}');
      expect(f.requests,
          [ids.take(50).toList(), if (size > 50) ids.skip(50).toList()]);
      expect(error, isNull);
      expect(f.audio.state.snapshot.cues.map((cue) => cue.trackId),
          ids.map((id) => '$id'));
      expect(f.audio.plays, [(source: _availabilityUri(ids.first), at: 0)]);
      expect(f.audio.state.isPlaying, isTrue);
      expect(f.audio.wire.calls, isEmpty);
      expect(f.http.requests.map((call) => call.method), ['GET']);
    });
  }

  _availabilityTest('mounted playlist splits only the refused signer batch',
      (tester) async {
    final ids = List.generate(53, (i) => 19 + i);
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: ids, refused: {70});
    final error = await _runMountedPlaylistPlay(tester);
    expect(f.requests, [
      ids.take(50).toList(),
      [69, 70, 71],
      [69],
      [70, 71],
      [70],
      [71],
    ]);
    expect(error, isNull);
    expect(f.audio.state.snapshot.cues.map((cue) => cue.trackId),
        ids.where((id) => id != 70).map((id) => '$id'));
    expect(f.audio.plays, [(source: _availabilityUri(ids.first), at: 0)]);
    expect(f.http.ids, ids);
    expect(f.http.requests.map((call) => call.method), ['GET']);
  });

  _availabilityTest(
      'later playlist signer response cannot replace an earlier grant',
      (tester) async {
    final ids = List.generate(51, (i) => 19 + i);
    final f = await _mountAvailabilityPlaylist(tester, binding, ids: ids,
        reply: (batch) async {
      if (batch.length != 1 || batch.single != ids.last) return null;
      return http.Response(
          jsonEncode({
            'urls': [
              _availabilityUrlRow(ids.last),
              {
                ..._availabilityUrlRow(ids.first),
                'url': 'https://audio.invalid/extra.wav'
              },
            ],
          }),
          200);
    });
    final error = await _runMountedPlaylistPlay(tester);
    expect(f.requests, [
      ids.take(50).toList(),
      [ids.last]
    ]);
    expect(error, isNull);
    final state = f.audio.state;
    expect(
        state.snapshot.cues.map((cue) => cue.trackId), ids.map((id) => '$id'));
    expect(f.audio.plays, [(source: _availabilityUri(ids.first), at: 0)]);
    final item = state.currentItem!;
    final issuer = issuedRemoteUrlForItem(item);
    expect(issuer?.trackId, ids.first);
    expect(issuer?.url, _availabilityUri(ids.first).toString());
    expect(issuer?.isCurrent(), isTrue);
    expect(signedSourceBindingForItem(item)?.sourceRevision,
        _availabilityRevision);
    expect(f.http.requests.map((call) => call.method), ['GET']);
  });

  for (final splitFirst in [false, true]) {
    _availabilityTest(
        'mounted playlist later 503 retries only before fallback (split=$splitFirst)',
        (tester) async {
      final ids = List.generate(51, (i) => 19 + i);
      final first = ids.take(50).toList();
      var tailCalls = 0;
      final f = await _mountAvailabilityPlaylist(tester, binding,
          ids: ids,
          refused: splitFirst ? {ids.first} : {}, reply: (batch) async {
        if (batch.length == 1 && batch.single == ids.last && tailCalls++ == 0) {
          return http.Response('{"code":"SERVICE_UNAVAILABLE"}', 503);
        }
        return null;
      });
      final error = await _runMountedPlaylistPlay(tester);
      expect(f.requests.where((batch) => batch.length >= 50),
          [first, if (!splitFirst) first]);
      expect(tailCalls, splitFirst ? 1 : 2);
      if (splitFirst) {
        expect(
            error,
            isA<SignedAudioUrlException>()
                .having((e) => e.statusCode, 'status', 503)
                .having((e) => e.code, 'code', 'SERVICE_UNAVAILABLE'));
        expect(f.audio.state.snapshot.cues, isEmpty);
        expect(f.audio.plays, isEmpty);
      } else {
        expect(error, isNull);
        expect(f.requests, [
          first,
          [ids.last],
          first,
          [ids.last]
        ]);
        expect(f.audio.plays, [(source: _availabilityUri(ids.first), at: 0)]);
      }
      expect(f.http.requests.map((call) => call.method), ['GET']);
    });
  }
  _availabilityTest(
      'playlist Play starts the first admitted track after a batch 404',
      (tester) async {
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: [19, 27, 33], refused: {27});
    expect(f.audio.plays, isEmpty);
    final error = await _runMountedPlaylistPlay(tester);
    expect(f.requests.first, [19, 27, 33]);
    expect(f.audio.plays, [(source: _availabilityUri(19), at: 0)],
        reason: 'the first admitted track must reach Play; outcome: $error');
    expect(error, isNull);
    expect(f.audio.state.isPlaying, isTrue);
    expect(f.audio.state.snapshot.cues.map((cue) => cue.trackId), ['19', '33']);
    final grant = signedSourceBindingForItem(f.audio.state.currentItem!);
    expect(grant?.trackId, 19);
    expect(grant?.uri, _availabilityUri(19));
    expect(grant?.sourceRevision, _availabilityRevision);
    expect(grant?.authScope.isCurrent, isTrue);
    expect(f.audio.wire.calls, isEmpty);
    expect(f.http.requests.map((call) => call.method), ['GET']);
    expect(find.text('Track 27'), findsOneWidget);
  });

  _availabilityTest('a healthy playlist uses one batch and retains duplicates',
      (tester) async {
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: [19, 27, 19, 33]);
    expect(await _runMountedPlaylistPlay(tester), isNull);
    expect(f.requests, [
      [19, 27, 33]
    ]);
    expect(f.audio.state.snapshot.cues.map((cue) => cue.trackId),
        ['19', '27', '19', '33']);
    expect(f.audio.state.currentIndex, 0);
    expect(f.audio.plays, [(source: _availabilityUri(19), at: 0)]);
  });

  for (final unavailableSelection in [false, true]) {
    _availabilityTest(
        unavailableSelection
            ? 'an unavailable selected row starts at the next playable occurrence'
            : 'the selected duplicate keeps its exact occurrence after filtering',
        (tester) async {
      final f = await _mountAvailabilityPlaylist(tester, binding,
          ids: [19, 27, 19, 33], refused: {27});
      final index = unavailableSelection ? 1 : 2;
      final id = unavailableSelection ? 27 : 19;
      expect(
          await _runMountedPlaylistPlay(tester,
              callback: _availabilityRow(tester, id, index)),
          isNull);
      final snapshot = f.audio.state.snapshot;
      expect(snapshot.cues.map((cue) => cue.trackId), ['19', '19', '33']);
      expect(snapshot.currentQueueIndex, 1);
      expect(snapshot.currentCueId, snapshot.cues[1].cueId);
      expect(snapshot.currentCueId, isNot(snapshot.cues[0].cueId));
      expect(f.audio.plays, [(source: _availabilityUri(19), at: 0)]);
    });
  }

  _availabilityTest(
      'playlist Play shows actionable feedback when every row is unavailable',
      (tester) async {
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: [19, 27], refused: {19, 27});
    expect(await _runMountedPlaylistPlay(tester), isNull);
    expect(f.requests, [
      [19, 27],
      [19],
      [27]
    ]);
    expect(f.audio.plays, isEmpty);
    expect(f.audio.state.snapshot.cues, isEmpty);
    final feedback =
        find.text('No tracks in this playlist can play. Check your Library.');
    await _routeUntil(tester, () => feedback.evaluate().isNotEmpty);
    await _routeFrames(tester);
    expect(feedback, findsOneWidget);
    await _routeCapture(tester, 'playlist-unavailable-feedback');
    expect(f.http.requests.map((call) => call.method), ['GET']);
  });

  _availabilityTest('a root delete dialog suppresses held playlist feedback',
      (tester) async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: [19, 27], missingArtifact: {19, 27}, reply: (_) async {
      entered.complete();
      await release.future;
      return null;
    });
    final action = await _submitMountedPlaylistPlay(tester);
    try {
      await _routeUntil(tester, () => entered.isCompleted);
      expect(action.completed(), isFalse);
      final playContext = tester.element(_playlistPlayButton);
      final leaf = ModalRoute.of(playContext)!;
      final enclosing = ModalRoute.of(leaf.navigator!.context)!;
      expect((leaf.isCurrent, enclosing.isCurrent), (true, true));
      await tester.tap(find.byType(PopupMenuButton<String>));
      await _routeFrames(tester);
      await tester.tap(find.text('Delete'));
      await _routeFrames(tester);
      expect(find.text('Delete playlist?'), findsOneWidget);
      expect((leaf.isCurrent, enclosing.isCurrent), (true, false));
      release.complete();
      await _routeUntil(tester, action.completed);
      expect(action.outcome(), isNull);
      expect(f.requests, [
        [19, 27]
      ]);
      expect(f.audio.plays, isEmpty);
      const message =
          'No tracks in this playlist can play. Check your Library.';
      expect(f.audio.state.playbackError, message);
      expect(find.text(message, skipOffstage: false), findsNothing);
      await tester.tap(find.text('Cancel'));
      await _routeFrames(tester);
      expect(find.text(message), findsNothing);
      expect(f.http.requests.map((call) => call.method), ['GET']);
    } finally {
      if (!release.isCompleted) release.complete();
      await _routeUntil(tester, action.completed);
    }
  });

  _availabilityTest('an unavailable last row does not wrap to earlier tracks',
      (tester) async {
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: [19, 27], refused: {27});
    expect(
        await _runMountedPlaylistPlay(tester,
            callback: _availabilityRow(tester, 27, 1)),
        isNull);
    expect(f.audio.plays, isEmpty);
    expect(f.audio.state.snapshot.cues, isEmpty);
    expect(find.text('No tracks can play from here. Choose an earlier track.'),
        findsOneWidget);
  });

  _availabilityTest(
      'a successful response may explicitly mark a row unavailable',
      (tester) async {
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: [19, 27, 33], missingArtifact: {27});
    expect(await _runMountedPlaylistPlay(tester), isNull);
    expect(f.requests, [
      [19, 27, 33]
    ]);
    expect(f.audio.state.snapshot.cues.map((cue) => cue.trackId), ['19', '33']);
    expect(f.audio.plays, [(source: _availabilityUri(19), at: 0)]);
  });

  for (final status in [401, 500]) {
    _availabilityTest(
        'a $status after partial signer admission still aborts the playlist',
        (tester) async {
      final f = await _mountAvailabilityPlaylist(tester, binding,
          ids: [19, 27, 33], refused: {27}, reply: (batch) async {
        if (batch.length == 2) {
          // Identical code, wrong status. Only the exact opaque 404 can split.
          return http.Response(jsonEncode({'code': 'TRACK_NOT_FOUND'}), status);
        }
        return null;
      });
      final error = await _runMountedPlaylistPlay(tester);
      expect(
          error,
          isA<SignedAudioUrlException>()
              .having((e) => e.statusCode, 'status', status));
      expect(f.requests, [
        [19, 27, 33],
        [19],
        [27, 33]
      ]);
      expect(f.refreshRequests(), status == 401 ? 1 : 0);
      expect(f.audio.plays, isEmpty);
      expect(f.audio.state.snapshot.cues, isEmpty);
      expect(find.byType(SnackBar), findsNothing);
    });
  }

  _availabilityTest('playlist split late 401 after Pause cannot refresh',
      (tester) async {
    final entered = Completer<void>(), release = Completer<void>();
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: [19, 27], refused: {27}, reply: (batch) async {
      if (batch.length != 1) return null;
      entered.complete();
      await release.future;
      return http.Response('{"code":"UNAUTHORIZED"}', 401);
    });
    final scope = f.storage.captureSession();
    final started = await _submitMountedPlaylistPlay(tester);
    try {
      await _routeUntil(
          tester, () => entered.isCompleted || started.completed());
      expect(entered.isCompleted, isTrue);
      expect(f.refreshRequests(), 0);
      await tester.runAsync(f.audio.state.pause);
      expect(scope.isCurrent, isTrue);
    } finally {
      release.complete();
      await _routeUntil(tester, started.completed);
    }
    expect(f.refreshRequests(), 0, reason: 'retired Play cannot start refresh');
    expect(scope.isCurrent, isTrue);
    expect(await tester.runAsync(f.storage.getRefreshToken), 'fixture-r');
    expect(await tester.runAsync(f.storage.getAccessToken), 'fixture-a');
    expect(f.requests, [
      [19, 27],
      [19]
    ]);
    expect(started.outcome(), isNull);
    expect(f.audio.state.playbackError, isNull);
    expect(f.audio.plays, isEmpty);
  });

  for (final pause in [true, false]) {
    _availabilityTest(
        'later playlist batch after artifact_missing ${pause ? 'cannot refresh after Pause' : 'can refresh and replay while current'}',
        (tester) async {
      final ids = List.generate(51, (i) => i + 19);
      final batches = [
        ids.take(50).toList(),
        [ids.last]
      ];
      final entered = Completer<void>(), release = Completer<void>();
      var tailCalls = 0;
      final f = await _mountAvailabilityPlaylist(tester, binding,
          ids: ids,
          missingArtifact: {ids.first},
          rotateTokens: !pause, reply: (batch) async {
        if (batch.length != 1 || tailCalls++ != 0) return null;
        entered.complete();
        await release.future;
        return http.Response('{"code":"UNAUTHORIZED"}', 401);
      });
      final scope = f.storage.captureSession();
      final started = await _submitMountedPlaylistPlay(tester);
      try {
        await _routeUntil(
            tester, () => entered.isCompleted || started.completed());
        expect(entered.isCompleted, isTrue);
        expect(f.requests, batches);
        expect(f.refreshRequests(), 0);
        expect(f.audio.plays, isEmpty);
        if (pause) await tester.runAsync(f.audio.state.pause);
      } finally {
        release.complete();
        await _routeUntil(tester, started.completed);
      }
      expect(f.refreshRequests(), pause ? 0 : 1,
          reason: 'only a current Play may admit refresh');
      expect(scope.isCurrent, isTrue);
      expect(await tester.runAsync(f.storage.getAccessToken),
          pause ? 'fixture-a' : 'rotated-a');
      expect(await tester.runAsync(f.storage.getRefreshToken),
          pause ? 'fixture-r' : 'rotated-r');
      expect(f.requests, [
        ...batches,
        if (!pause) [ids.last]
      ]);
      expect(started.outcome(), isNull);
      expect(f.audio.state.playbackError, isNull);
      expect(f.audio.state.snapshot.cues.map((cue) => cue.trackId),
          pause ? isEmpty : ids.skip(1).map((id) => '$id'));
      expect(f.audio.plays,
          [if (!pause) (source: _availabilityUri(ids[1]), at: 0)]);
      expect(f.http.requests.map((call) => call.method), ['GET']);
    });
  }

  _availabilityTest(
      'a later playlist batch after fallback cannot refresh after Pause',
      (tester) async {
    final ids = List.generate(51, (i) => 19 + i);
    final entered = Completer<void>(), release = Completer<void>();
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: ids, refused: {ids.first}, reply: (batch) async {
      if (batch.length != 1 || batch.single != ids.last) return null;
      entered.complete();
      await release.future;
      return http.Response('{"code":"UNAUTHORIZED"}', 401);
    });
    final scope = f.storage.captureSession();
    final started = await _submitMountedPlaylistPlay(tester);
    final heldRequests = <List<int>>[];
    try {
      await _routeUntil(
          tester, () => entered.isCompleted || started.completed());
      expect(entered.isCompleted, isTrue);
      expect(f.requests.first, ids.take(50).toList());
      expect(f.requests.last, [ids.last]);
      expect(f.requests, contains(equals([ids.first])));
      heldRequests.addAll(f.requests);
      expect(f.audio.plays, isEmpty);
      expect(f.refreshRequests(), 0);
      await tester.runAsync(f.audio.state.pause);
    } finally {
      release.complete();
      await _routeUntil(tester, started.completed);
    }
    expect(started.outcome(), isNull);
    expect(f.requests, heldRequests);
    expect(f.refreshRequests(), 0);
    expect(scope.isCurrent, isTrue);
    expect(await tester.runAsync(f.storage.getRefreshToken), 'fixture-r');
    expect(f.audio.state.snapshot.cues, isEmpty);
    expect(f.audio.state.playbackError, isNull);
    expect(f.audio.plays, isEmpty);
    expect(f.http.requests.map((call) => call.method), ['GET']);
  });

  for (final pauseAfterRefreshDispatch in [false, true]) {
    _availabilityTest(
        'playlist split admitted refresh settles with ${pauseAfterRefreshDispatch ? 'Pause' : 'live failed-refresh feedback'}',
        (tester) async {
      final entered = Completer<void>(), release = Completer<void>();
      final f = await _mountAvailabilityPlaylist(tester, binding,
          ids: [19, 27], refused: {27}, reply: (batch) async {
        if (batch.length != 1) return null;
        return http.Response('{"code":"UNAUTHORIZED"}', 401);
      }, onRefresh: () async {
        entered.complete();
        await release.future;
      });
      final scope = f.storage.captureSession();
      final started = await _submitMountedPlaylistPlay(tester);
      try {
        await _routeUntil(
            tester, () => entered.isCompleted || started.completed());
        expect(entered.isCompleted, isTrue);
        expect(f.refreshRequests(), 1);
        if (pauseAfterRefreshDispatch) {
          await tester.runAsync(f.audio.state.pause);
        }
      } finally {
        release.complete();
        await _routeUntil(tester, started.completed);
      }
      expect(f.refreshRequests(), 1);
      expect(scope.wasRetiredByFailedRefresh, isTrue);
      expect(await tester.runAsync(f.storage.getRefreshToken), isNull);
      expect(f.requests, [
        [19, 27],
        [19]
      ]);
      expect(f.audio.plays, isEmpty);
      if (pauseAfterRefreshDispatch) {
        expect(started.outcome(), isNull);
        expect(f.audio.state.playbackError, isNull);
      } else {
        expect(
            started.outcome(),
            isA<SignedAudioUrlException>()
                .having((error) => error.statusCode, 'status', 401)
                .having((error) => error.code, 'code', 'UNAUTHORIZED')
                .having((error) => error.isFailedRefreshRetirement, 'receipt',
                    true));
        expect(f.audio.state.playbackError,
            'Your session expired. Sign in again to play this playlist.');
      }
    });
  }

  _availabilityTest('playlist split final 503 never restarts the signer budget',
      (tester) async {
    final ids = List.generate(50, (index) => 101 + index);
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: ids, refused: ids.toSet(), reply: (batch) async {
      if (batch.length == 1 && batch.single == ids.last) {
        return http.Response(
            '{"code":"SERVICE_UNAVAILABLE","message":"fixture signer busy"}',
            503);
      }
      return null;
    });
    final failure = await _runMountedPlaylistPlay(tester);
    expect(f.requests, hasLength(99));
    expect(f.requests.where((batch) => batch.length == 50), [ids]);
    expect(f.requests.last, [ids.last]);
    expect(
        failure,
        isA<SignedAudioUrlException>()
            .having((error) => error.statusCode, 'status', 503)
            .having((error) => error.code, 'code', 'SERVICE_UNAVAILABLE')
            .having(
                (error) => error.message, 'message', 'fixture signer busy'));
    expect(f.audio.plays, isEmpty);
    expect(f.audio.state.snapshot.cues, isEmpty);
  });

  _availabilityTest('playlist initial 503 still retries before an opaque split',
      (tester) async {
    var first = true;
    final f = await _mountAvailabilityPlaylist(tester, binding,
        ids: [19, 27], refused: {27}, reply: (batch) async {
      if (!first) return null;
      first = false;
      return http.Response('{"code":"SERVICE_UNAVAILABLE"}', 503);
    });
    expect(await _runMountedPlaylistPlay(tester), isNull);
    expect(f.requests, [
      [19, 27],
      [19, 27],
      [19],
      [27]
    ]);
    expect(f.audio.plays, [(source: _availabilityUri(19), at: 0)]);
  });

  for (final retirement in ['reauthentication', 'Pause', 'new Play']) {
    _availabilityTest('$retirement retires a held playlist split',
        (tester) async {
      final entered = Completer<void>(), release = Completer<void>();
      final f = await _mountAvailabilityPlaylist(tester, binding,
          ids: [19, 27, 33], refused: {27}, reply: (batch) async {
        if (batch.length == 1 && batch.single == 19) {
          entered.complete();
          await release.future;
        }
        return null;
      });
      final oldScope = f.storage.captureSession();
      final started = await _submitMountedPlaylistPlay(tester);
      try {
        await _routeUntil(
            tester, () => entered.isCompleted || started.completed());
        expect(entered.isCompleted, isTrue);
        expect(f.requests, [
          [19, 27, 33],
          [19]
        ]);
        expect(f.audio.state.isResolvingSignedUrl, isTrue);
        await tester.runAsync(() async {
          switch (retirement) {
            case 'reauthentication':
              await f.storage.saveTokens(
                  accessToken: 'fixture-a', refreshToken: 'fixture-r');
            case 'Pause':
              await f.audio.state.pause();
            case 'new Play':
              await f.audio.state
                  .playTrack({'id': 32, 'title': 'Replacement', 'duration': 2});
          }
        });
        expect(oldScope.isCurrent, retirement != 'reauthentication');
      } finally {
        release.complete();
        await _routeUntil(tester, started.completed);
      }
      expect(started.outcome(), isNull);
      expect(f.requests, [
        [19, 27, 33],
        [19]
      ]);
      expect(f.audio.state.isResolvingSignedUrl, isFalse);
      expect(f.audio.state.playbackError, isNull);
      if (retirement == 'new Play') {
        expect(f.audio.plays, [(source: f.audio.old.uri, at: 0)]);
        expect(f.audio.state.snapshot.cues.map((cue) => cue.trackId), ['32']);
      } else {
        expect(f.audio.plays, isEmpty);
        expect(f.audio.state.snapshot.cues, isEmpty);
      }
      expect(find.byType(SnackBar), findsNothing);
    });
  }
}

void _availabilityTest(String name, WidgetTesterCallback body) {
  testWidgets(name, (tester) async {
    try {
      await body(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

const _availabilityRevision =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

Uri _availabilityUri(int id) =>
    Uri.parse('https://audio.invalid/$id.wav?sig=fixture');

Map<String, Object> _availabilityUrlRow(int id) => {
      'trackId': id,
      'url': _availabilityUri(id).toString(),
      'expiresAt': DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 5))
          .toIso8601String(),
      'contentType': 'audio/wav',
      'sourceRevision': _availabilityRevision,
    };

Future<
    ({
      _Fixture audio,
      PlaylistFixtureHttp http,
      List<List<int>> requests,
      SecureStorage storage,
      int Function() refreshRequests,
    })> _mountAvailabilityPlaylist(
  WidgetTester tester,
  TestWidgetsFlutterBinding binding, {
  required List<int> ids,
  Set<int> refused = const {},
  Set<int> missingArtifact = const {},
  Future<http.Response?> Function(List<int>)? reply,
  Future<void> Function()? onRefresh,
  bool rotateTokens = false,
}) async {
  final previousHttp = HttpOverrides.current;
  final playlistHttp =
      PlaylistFixtureHttp(empty: false, name: 'Harbor', tracks: {
    for (final id in ids) id: (title: 'Track $id', durationMs: 2000),
  });
  playlistHttp.ids
    ..clear()
    ..addAll(ids);
  HttpOverrides.global = playlistHttp;
  addTearDown(() => HttpOverrides.global = previousHttp);
  FlutterSecureStorage.setMockInitialValues({});
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(1440, 900);
  addTearDown(tester.view.reset);
  if (const String.fromEnvironment('SOUNDQ_QUEUE_DJ_RASTERS').isNotEmpty) {
    await loadFlightFonts(tester);
  }
  final requests = <List<int>>[];
  var refreshRequests = 0;
  final (audio, storage) = (await tester.runAsync(() async {
    final storage = SecureStorage(tokenStorage: MemoryTokens());
    await storage.saveTokens(
        accessToken: 'fixture-a', refreshToken: 'fixture-r');
    final api = ApiClient(
      storage: storage,
      dio: mockQueueDio((request) async {
        expectSync(request.method, 'POST');
        if (request.url.path == '/api/v1/auth/refresh') {
          refreshRequests++;
          expectSync(jsonDecode(request.body), {'refreshToken': 'fixture-r'});
          await onRefresh?.call();
          if (rotateTokens) {
            return http.Response(
                '{"accessToken":"rotated-a","refreshToken":"rotated-r"}', 200);
          }
          return http.Response(
              jsonEncode({'code': 'INVALID_REFRESH_TOKEN'}), 401);
        }
        expectSync(request.url.path, '/api/v1/playback/urls');
        expectSync(
            request.headers['authorization'],
            rotateTokens && refreshRequests > 0
                ? 'Bearer rotated-a'
                : 'Bearer fixture-a');
        final batch =
            (jsonDecode(request.body)['trackIds'] as List).cast<int>();
        expectSync(batch.every(ids.contains), isTrue);
        requests.add(batch);
        if (batch.length > 50) {
          return http.Response(
              '{"code":"INVALID_REQUEST","message":"too many track IDs requested"}',
              400);
        }
        final override = await reply?.call(batch);
        if (override != null) return override;
        if (batch.any(refused.contains)) {
          return http.Response(jsonEncode({'code': 'TRACK_NOT_FOUND'}), 404);
        }
        return http.Response(
            jsonEncode({
              'urls': [
                for (final id in batch)
                  if (!missingArtifact.contains(id)) _availabilityUrlRow(id),
              ],
              'unavailable': [
                for (final id in batch.where(missingArtifact.contains))
                  {'trackId': id, 'code': 'artifact_missing'},
              ],
            }),
            200);
      }),
    );
    final audio = await _Fixture.create(binding,
        startPlaying: false,
        signedUrls: SignedAudioUrlService(api),
        downloader: (_, __, {cancelToken, onProgress}) async {},
        restoreFromRemote: ids.toSet());
    await audio.store.deleteEntry(19);
    return (audio, storage);
  }))!;
  await _mountQueue(tester, audio.state, location: '/playlists/7');
  await _routeUntil(tester, () => _playlistPlayButton.evaluate().isNotEmpty);
  return (
    audio: audio,
    http: playlistHttp,
    requests: requests,
    storage: storage,
    refreshRequests: () => refreshRequests
  );
}

Finder get _playlistPlayButton => find.widgetWithText(FilledButton, 'Play');

VoidCallback _availabilityRow(WidgetTester tester, int id, int index) => tester
    .widget<TrackTile>(find.descendant(
      of: find.byKey(Key('playlist_queue_7_${id}_$index')),
      matching: find.byType(TrackTile),
    ))
    .onTap!;

Future<({bool Function() completed, Object? Function() outcome})>
    _submitMountedPlaylistPlay(WidgetTester tester,
        {VoidCallback? callback}) async {
  var completed = false;
  Object? outcome;
  callback ??= tester.widget<FilledButton>(_playlistPlayButton).onPressed!;
  await tester.runAsync(() async {
    // Observe the actual mounted action's settlement, including failures.
    final start = Function.apply(callback!, []) as Future<void>;
    unawaited(start.then((_) => completed = true, onError: (Object error) {
      outcome = error;
      completed = true;
    }));
  });
  return (completed: () => completed, outcome: () => outcome);
}

Future<Object?> _runMountedPlaylistPlay(WidgetTester tester,
    {VoidCallback? callback}) async {
  final started = await _submitMountedPlaylistPlay(tester, callback: callback);
  await _routeUntil(tester, started.completed);
  return started.outcome();
}
