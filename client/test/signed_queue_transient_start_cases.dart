part of 'signed_queue_core_test.dart';

enum _SignerCase {
  healthy,
  transient,
  persistent,
  expiredSecond,
  wrongCode,
  wrongStatus,
  pauseFirst,
  pauseSecond,
  replaceSecond,
  reauthenticateFirst,
  reauthenticateSecond,
  refreshRefused,
  pauseDuringRefresh,
  reauthenticateDuringRefresh,
  stale401AfterUnrelatedRefresh,
}

void _transientStartCases(TestWidgetsFlutterBinding binding) {
  group('cold ordinary playlist Play', () {
    for (final mode in _SignerCase.values) {
      testWidgets(
          mode == _SignerCase.transient
              ? 'recovers from one signer 503'
              : mode.name, (tester) async {
        final previousHttp = HttpOverrides.current;
        HttpOverrides.global = PlaylistFixtureHttp(
          empty: false,
          name: 'Harbor pair',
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
        var now = DateTime.utc(2026);
        final heldAttempt = switch (mode) {
          _SignerCase.transient ||
          _SignerCase.pauseFirst ||
          _SignerCase.reauthenticateFirst =>
            1,
          _SignerCase.pauseSecond ||
          _SignerCase.replaceSecond ||
          _SignerCase.reauthenticateSecond =>
            2,
          _ => null,
        };
        final requests = <List<int>>[];
        final authCases = switch (mode) {
          _SignerCase.refreshRefused ||
          _SignerCase.pauseDuringRefresh ||
          _SignerCase.reauthenticateDuringRefresh ||
          _SignerCase.stale401AfterUnrelatedRefresh =>
            true,
          _ => false,
        };
        final unrelated = mode == _SignerCase.stale401AfterUnrelatedRefresh;
        final authWire = <String>[];
        final entered = Completer<void>(), release = Completer<void>();
        final signerEntered = Completer<void>(),
            releaseSigner = Completer<void>();
        Uri object(int id) =>
            Uri.parse('https://audio.invalid/$id.wav?sig=fixture');
        final (f, storage, api) = (await tester.runAsync(() async {
          final storage = SecureStorage(tokenStorage: MemoryTokens());
          await storage.saveTokens(
              accessToken: 'fixture-a', refreshToken: 'fixture-r');
          final api = ApiClient(
            storage: storage,
            dio: mockQueueDio((request) async {
              expectSync(request.method, 'POST');
              if (request.url.path == '/api/v1/auth/refresh') {
                expectSync(authCases, isTrue);
                expectSync(
                    jsonDecode(request.body), {'refreshToken': 'fixture-r'});
                authWire.add('refresh');
                entered.complete();
                await release.future;
                return http.Response(
                    jsonEncode({'code': 'INVALID_REFRESH_TOKEN'}), 401);
              }
              expectSync(request.url.path, '/api/v1/playback/urls');
              expectSync(request.headers['authorization'], 'Bearer fixture-a');
              final ids =
                  (jsonDecode(request.body)['trackIds'] as List).cast<int>();
              requests.add(ids);
              final attempt = requests.length;
              if (authCases) {
                authWire.add('signer');
                if (unrelated && attempt == 1) {
                  signerEntered.complete();
                  await releaseSigner.future;
                }
                return http.Response(
                    jsonEncode({
                      'code': 'UNAUTHORIZED',
                      'message': 'fixture access token refused',
                    }),
                    401);
              }
              if (attempt == heldAttempt) {
                entered.complete();
                await release.future;
              }
              if (attempt == 1 && mode != _SignerCase.healthy ||
                  attempt == 2 && mode == _SignerCase.persistent) {
                return http.Response(
                    jsonEncode({
                      'code': mode == _SignerCase.wrongCode
                          ? 'TRACK_NOT_FOUND'
                          : 'SERVICE_UNAVAILABLE',
                      'message': 'fixture refusal',
                    }),
                    mode == _SignerCase.wrongStatus ? 500 : 503);
              }
              final expires = DateTime.now().toUtc().add(
                    mode == _SignerCase.expiredSecond
                        ? const Duration(minutes: -1)
                        : const Duration(minutes: 5),
                  );
              return http.Response(
                  jsonEncode({
                    'urls': [
                      for (final id in ids)
                        {
                          'trackId': id,
                          'url': object(id).toString(),
                          'expiresAt': expires.toIso8601String(),
                          'contentType': 'audio/wav',
                        }
                    ]
                  }),
                  200);
            }),
          );
          final f = await _Fixture.create(
            binding,
            startPlaying: false,
            signedUrls: SignedAudioUrlService(api),
            downloader: (_, __, {cancelToken, onProgress}) async {},
            now: () => now,
          );
          await f.store.deleteEntry(19);
          f.paths.overrides.addAll({19: null, 27: null});
          return (f, storage, api);
        }))!;
        final state = f.state;
        final router =
            await _mountQueue(tester, state, location: '/playlists/7');
        final errors = <String>{};
        void observe() {
          if (state.playbackError case final String error) errors.add(error);
        }

        state.addListener(observe);
        Object? outcome;
        var completed = false;
        var submitted = false;
        Future<bool>? otherRefresh;
        final originalScope = storage.captureSession();
        Iterable<Uri> loads() => f.voices.expand((voice) => voice.loads);
        try {
          final play = find.widgetWithText(FilledButton, 'Play');
          await _routeUntil(tester, () => play.evaluate().isNotEmpty);
          final playElement = tester.element(play);
          expect(state.snapshot.cues, isEmpty);
          expect(requests, isEmpty);
          expect(loads(), isEmpty);
          expect(f.plays, isEmpty);
          await tester.runAsync(() async {
            // Invoke the actual bound action once. Observe its Future so a
            // refusal is data, not an unhandled gesture callback exception.
            final start =
                Function.apply(tester.widget<FilledButton>(play).onPressed!, [])
                    as Future<void>;
            submitted = true;
            unawaited(
                start.then((_) => completed = true, onError: (Object error) {
              outcome = error;
              completed = true;
            }));
          });
          if (unrelated) {
            await _routeUntil(
                tester, () => signerEntered.isCompleted || completed);
            expect(signerEntered.isCompleted, isTrue);
            await tester.runAsync(() async {
              otherRefresh = api.refreshSession();
            });
          }
          if (heldAttempt != null || authCases) {
            await _routeUntil(tester, () => entered.isCompleted || completed);
            expect(entered.isCompleted, isTrue,
                reason: authCases
                    ? 'expected actual refresh dispatch'
                    : 'expected signer attempt $heldAttempt');
            await tester
                .runAsync(() => tester.tap(find.byTooltip('Open queue')));
            await _routeUntil(
                tester,
                () =>
                    router.routerDelegate.currentConfiguration.uri.path ==
                        '/queue' &&
                    !playElement.mounted);
            expect(state.isResolvingSignedUrl, isTrue);
            expect(state.snapshot.cues, isEmpty);
            expect(errors, isEmpty);
            expect(loads(), isEmpty);
            expect(f.plays, isEmpty);
            expect(requests, List.filled(heldAttempt ?? 1, [19, 27]));
            if (authCases) {
              expect(authWire, ['signer', 'refresh']);
              expect(originalScope.isCurrent, isTrue);
            }
            switch (mode) {
              case _SignerCase.pauseFirst ||
                    _SignerCase.pauseSecond ||
                    _SignerCase.pauseDuringRefresh:
                await tester.runAsync(state.pause);
              case _SignerCase.replaceSecond:
                await tester.runAsync(() => state.playQueue([
                      {'id': 32, 'title': 'Replacement', 'duration': 2},
                    ]));
              case _SignerCase.reauthenticateFirst ||
                    _SignerCase.reauthenticateSecond ||
                    _SignerCase.reauthenticateDuringRefresh:
                await tester.runAsync(() async {
                  final old = storage.captureSession();
                  await storage.clearTokens();
                  await storage.saveTokens(
                      accessToken: 'fixture-a', refreshToken: 'fixture-r');
                  expectSync(old.isCurrent, isFalse);
                });
              default:
                break;
            }
            release.complete();
            if (unrelated) {
              expect(await tester.runAsync(() => otherRefresh!), isFalse);
              expect(originalScope.isCurrent, isFalse);
              expect(completed, isFalse);
              releaseSigner.complete();
            }
          }
          await _routeUntil(tester, () => completed);
          expect(state.isResolvingSignedUrl, isFalse);
          final attempts = switch (mode) {
            _SignerCase.transient ||
            _SignerCase.persistent ||
            _SignerCase.expiredSecond ||
            _SignerCase.pauseSecond ||
            _SignerCase.replaceSecond ||
            _SignerCase.reauthenticateSecond =>
              2,
            _ => 1,
          };
          expect(requests, List.filled(attempts, [19, 27]));
          switch (mode) {
            case _SignerCase.healthy || _SignerCase.transient:
              expect(outcome, isNull);
              expect(state.isPlaying, isTrue);
              expect(state.currentIndex, 0);
              expect(state.playbackContext?.id, '7');
              expect(
                  state.snapshot.cues.map((cue) => cue.trackId), ['19', '27']);
              expect(f.plays, [(source: object(19), at: 0)]);
              expect(loads(), [object(19)]);
              if (mode == _SignerCase.transient) {
                // No second transport gesture: advance the existing ordinary clock.
                await tester.runAsync(() async {
                  now = now.add(const Duration(seconds: 2));
                  f.clock.tickForTest();
                });
              } else {
                await tester.runAsync(() => tester.tap(find.byTooltip('Next')));
              }
              await _routeUntil(
                  tester, () => f.plays.length >= 2 && state.currentIndex == 1);
              expect(state.isPlaying, isTrue);
              expect(f.plays,
                  [(source: object(19), at: 0), (source: object(27), at: 0)]);
              expect(loads(), unorderedEquals([object(19), object(27)]));
              expect(requests, List.filled(attempts, [19, 27]));
              expect(errors, isEmpty);
            case _SignerCase.persistent ||
                  _SignerCase.expiredSecond ||
                  _SignerCase.wrongCode ||
                  _SignerCase.wrongStatus:
              final (code, status) = switch (mode) {
                _SignerCase.expiredSecond => ('PLAYBACK_URL_EXPIRED', null),
                _SignerCase.wrongCode => ('TRACK_NOT_FOUND', 503),
                _SignerCase.wrongStatus => ('SERVICE_UNAVAILABLE', 500),
                _ => ('SERVICE_UNAVAILABLE', 503),
              };
              expect(
                  outcome,
                  isA<SignedAudioUrlException>()
                      .having((e) => e.code, 'code', code)
                      .having((e) => e.statusCode, 'status', status));
              expect(errors, [
                switch (mode) {
                  _SignerCase.expiredSecond =>
                    'The playback link expired. Try playing the track again.',
                  _SignerCase.wrongCode => 'This track is no longer available.',
                  _ => 'Could not prepare a signed playback URL.',
                }
              ]);
              expect(state.isPlaying, isFalse);
              expect(state.snapshot.cues, isEmpty);
              expect(loads(), isEmpty);
              expect(f.plays, isEmpty);
            case _SignerCase.pauseFirst ||
                  _SignerCase.pauseSecond ||
                  _SignerCase.reauthenticateFirst ||
                  _SignerCase.reauthenticateSecond:
              expect(outcome, isNull);
              expect(state.isPlaying, isFalse);
              expect(state.snapshot.cues, isEmpty);
              expect(loads(), isEmpty);
              expect(f.plays, isEmpty);
              expect(errors, isEmpty);
            case _SignerCase.replaceSecond:
              expect(outcome, isNull);
              expect(state.isPlaying, isTrue);
              expect(state.snapshot.cues.map((cue) => cue.trackId), ['32']);
              expect(loads(), [f.old.uri]);
              expect(f.plays, [(source: f.old.uri, at: 0)]);
              expect(errors, isEmpty);
            case _SignerCase.refreshRefused ||
                  _SignerCase.pauseDuringRefresh ||
                  _SignerCase.reauthenticateDuringRefresh ||
                  _SignerCase.stale401AfterUnrelatedRefresh:
              expect(authWire, ['signer', 'refresh']);
              expect(originalScope.isCurrent, isFalse);
              expect(state.isPlaying, isFalse);
              expect(state.snapshot.cues, isEmpty);
              expect(loads(), isEmpty);
              expect(f.plays, isEmpty);
              if (mode == _SignerCase.refreshRefused) {
                expect(
                    outcome,
                    isA<SignedAudioUrlException>()
                        .having((e) => e.code, 'code', 'UNAUTHORIZED')
                        .having((e) => e.statusCode, 'status', 401));
                expect(errors, [
                  'Your session expired. Sign in again to play this playlist.'
                ]);
              } else {
                expect(outcome, isNull);
                expect(errors, isEmpty);
              }
              expect(
                  await tester.runAsync(storage.getAccessToken),
                  mode == _SignerCase.reauthenticateDuringRefresh
                      ? 'fixture-a'
                      : isNull);
              expect(
                  await tester.runAsync(storage.getRefreshToken),
                  mode == _SignerCase.reauthenticateDuringRefresh
                      ? 'fixture-r'
                      : isNull);
          }
          expect(f.wire.calls, isEmpty);
        } finally {
          // Release the held response even on failure, and settle the actual
          // request before retiring the fixture owners.
          if (!release.isCompleted) release.complete();
          if (!releaseSigner.isCompleted) releaseSigner.complete();
          try {
            if (otherRefresh != null)
              await tester.runAsync(() => otherRefresh!);
            if (submitted && !completed) {
              await _routeUntil(tester, () => completed);
            }
          } finally {
            state.removeListener(observe);
            await tester.pumpWidget(const SizedBox.shrink());
            debugDefaultTargetPlatformOverride = null;
          }
        }
      });
    }
  });
}
