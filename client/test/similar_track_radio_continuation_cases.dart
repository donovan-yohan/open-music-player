part of 'end_of_queue_continuation_test.dart';

void _testSimilarTrackRadio() {
  group('similar-track Radio on the ordinary queue', () {
    test('natural EOF signs and plays the exact backend rank', () async {
      final fixture = _RadioFixture();
      final h = fixture.harness();
      addTearDown(h.dispose);
      // A previous queue is recent enough to exclude, but not to seed Radio.
      await h.playback.playTrack(_track(7, seconds: 5));
      await pumpEventQueue();
      await h.playback
          .playQueue([_track(1, seconds: 5), _track(2, seconds: 5)]);
      await pumpEventQueue();
      h.advance(const Duration(seconds: 5));
      await pumpEventQueue();
      expect(h.playback.currentItem?.id, '2');
      expect(fixture.radioRequests, isEmpty);
      await h.playToEndOfQueue();

      final request = fixture.radioRequests.single;
      expect(request.method, 'POST');
      expect(request.url.path, '/api/v1/radio/recommendations');
      expect(request.headers['authorization'], 'Bearer fixture-A');
      expect(jsonDecode(request.body), {
        'seedTrackIds': [2, 1],
        'excludeTrackIds': [2, 1, 7],
        'limit': 2,
      });
      expect(fixture.signingBatches, [
        [7],
        [1, 2],
        [91, 90]
      ]);
      expect(h.playback.queue.map((item) => item.id), ['1', '2', '91', '90']);
      expect(h.playback.queue.skip(2).map(itemOrigin),
          [queueOriginContinuation, queueOriginContinuation]);
      expect(h.playback.currentItem?.title, 'Ranked 91');
      expect(h.playback.currentItem?.id, '91');
      expect(h.playback.isPlaying, isTrue);
      expect(h.voices.expand((v) => v.playedSources),
          contains('https://example.com/91.mp3'));
      h.tick();
      await pumpEventQueue();
      expect(fixture.radioRequests, hasLength(1));
    });

    test('deliberate Next at the tail does not produce Radio; natural EOF does',
        () async {
      final fixture = _RadioFixture();
      final h = fixture.harness();
      addTearDown(h.dispose);
      await h.playback
          .playQueue([_track(1, seconds: 5), _track(2, seconds: 5)]);
      await h.playback.skipToNext();
      expect(h.playback.currentItem?.id, '2');
      await h.playback.skipToNext();
      await pumpEventQueue();
      expect(fixture.radioRequests, isEmpty);
      expect(fixture.signingBatches, [
        [1, 2]
      ]);
      await h.playToEndOfQueue();
      expect(fixture.radioRequests, hasLength(1));
      expect(h.playback.currentItem?.id, '91');
    });

    for (final mode in [EndOfQueueMode.off, EndOfQueueMode.shuffleLibrary]) {
      test('${mode.name} never requests Radio', () async {
        final fixture = _RadioFixture();
        final shuffle = _RecordingContinuationSource(batches: [
          [_track(80, seconds: 5)]
        ]);
        final h = fixture.harness(mode: mode, shuffle: shuffle);
        addTearDown(h.dispose);
        await h.playback.playTrack(_track(1, seconds: 5));
        await h.playToEndOfQueue();
        expect(fixture.radioRequests, isEmpty);
        if (mode == EndOfQueueMode.off) {
          expect(shuffle.calls, isEmpty);
          expect(h.playback.isPlaying, isFalse);
          expect(fixture.signingBatches, [
            [1]
          ]);
        } else {
          expect(shuffle.calls, hasLength(1));
          expect(h.playback.currentItem?.id, '80');
          expect(fixture.signingBatches, [
            [1],
            [80]
          ]);
        }
      });
    }

    for (final outcome in ['empty', '503', 'malformed', 'unavailable']) {
      test('$outcome settles silently without falling back to Shuffle',
          () async {
        final fixture = _RadioFixture(
          radioReply: () async => switch (outcome) {
            'empty' => _radioReply([]),
            '503' => http.Response('{"code":"RADIO_UNAVAILABLE"}', 503),
            'malformed' => _radioReply([_rankedTrack(91), _rankedTrack('90')]),
            _ => _radioReply([_rankedTrack(91), _rankedTrack(90)]),
          },
          unavailableId: outcome == 'unavailable' ? 90 : null,
        );
        final shuffle = _RecordingContinuationSource(batches: [
          [_track(80, seconds: 5)]
        ]);
        final h = fixture.harness(shuffle: shuffle);
        addTearDown(h.dispose);
        await h.playback.playTrack(_track(1, seconds: 5));
        await h.playToEndOfQueue();
        expect(fixture.radioRequests, hasLength(1));
        expect(shuffle.calls, isEmpty);
        expect(
            fixture.signingBatches,
            outcome == 'unavailable'
                ? [
                    [1],
                    [91, 90]
                  ]
                : [
                    [1]
                  ]);
        expect(h.playback.queue.map((item) => item.id), ['1']);
        expect(h.playback.isPlaying, isFalse);
        expect(h.playback.playbackError, isNull);
        expect(h.playback.snapshot.continuationDisposition,
            ContinuationDisposition.completed);
      });
    }

    for (final ownerChange in [
      'replace queue',
      'replace auth A → B → A',
      'disable Radio',
    ]) {
      test('held recommendation cannot sign after $ownerChange', () async {
        final reply = Completer<http.Response>();
        final fixture = _RadioFixture(radioReply: () => reply.future);
        final h = fixture.harness();
        addTearDown(h.dispose);
        await h.playback.playTrack(_track(1, seconds: 5));
        await h.playToEndOfQueue();
        expect(fixture.radioRequests, hasLength(1));
        expect(h.playback.snapshot.continuationDisposition,
            ContinuationDisposition.waiting);
        if (ownerChange == 'replace queue') {
          // Reuse the same track ID to exercise the actual occurrence fence.
          await h.playback.playTrack(_track(1, seconds: 5));
        } else if (ownerChange == 'replace auth A → B → A') {
          await fixture.storage
              .saveTokens(accessToken: 'fixture-B', refreshToken: 'B');
          await fixture.storage
              .saveTokens(accessToken: 'fixture-A', refreshToken: 'A');
        } else {
          h.playback.setEndOfQueueMode(EndOfQueueMode.off);
        }
        reply.complete(_radioReply([_rankedTrack(91)]));
        await pumpEventQueue();
        expect(
            fixture.signingBatches,
            ownerChange == 'replace queue'
                ? [
                    [1],
                    [1]
                  ]
                : [
                    [1]
                  ]);
        expect(h.playback.queue.map((item) => item.id), ['1']);
        expect(h.voices.expand((v) => v.playedSources),
            isNot(contains('https://example.com/91.mp3')));
      });
    }

    test('repeat keeps ownership of natural EOF without requesting Radio',
        () async {
      final fixture = _RadioFixture();
      final h = fixture.harness();
      addTearDown(h.dispose);
      await h.playback.playTrack(_track(1, seconds: 5));
      await h.playback.setLoopMode(LoopMode.one);
      await h.playToEndOfQueue();
      expect(h.playback.currentItem?.id, '1');
      expect(h.playback.isPlaying, isTrue);
      expect(fixture.radioRequests, isEmpty);
      expect(fixture.signingBatches, [
        [1]
      ]);
    });

    test('auth retirement during signed preparation cannot start Radio',
        () async {
      final signing = Completer<void>();
      final fixture = _RadioFixture(signingGate: signing);
      final h = fixture.harness();
      addTearDown(h.dispose);
      await h.playback.playTrack(_track(1, seconds: 5));
      await h.playToEndOfQueue();
      expect(fixture.signingBatches, [
        [1],
        [91, 90]
      ]);
      expect(fixture.signingRequests.last.headers['authorization'],
          'Bearer fixture-A');
      await fixture.storage
          .saveTokens(accessToken: 'fixture-B', refreshToken: 'B');
      signing.complete();
      await pumpEventQueue();
      expect(h.playback.queue.map((item) => item.id), ['1']);
      expect(h.playback.isPlaying, isFalse);
      expect(h.voices.expand((v) => v.playedSources),
          isNot(contains('https://example.com/91.mp3')));
    });

    test('manual enqueue during signing wins without a duplicate Radio row',
        () async {
      final signing = Completer<void>();
      final fixture = _RadioFixture(signingGate: signing);
      final h = fixture.harness();
      addTearDown(h.dispose);
      await h.playback.playTrack(_track(1, seconds: 5));
      await h.playToEndOfQueue();
      expect(fixture.signingBatches, [
        [1],
        [91, 90]
      ]);
      await h.playback.enqueue(_track(90, seconds: 5));
      signing.complete();
      await pumpEventQueue();
      expect(h.playback.currentItem?.id, '90');
      expect(h.playback.isPlaying, isTrue);
      expect(h.playback.queue.map((item) => item.id), ['1', '90', '91']);
      expect(h.playback.queue.map(itemOrigin),
          [queueOriginContext, queueOriginManual, queueOriginContinuation]);
    });

    test('wire bounds and numeric IDs do not weaken local exclusions',
        () async {
      final fixture = _RadioFixture(
        radioReply: () async =>
            _radioReply([_rankedTrack(1000), _rankedTrack(900)]),
      );
      final source = SimilarTrackRadioContinuationSource(fixture.api);
      final result = await source.inRequestAuthSession((valid) => source.fetch(
            finalTrackId: '5',
            earlierTrackIdsNewestFirst: [
              '9',
              '5',
              'not-id',
              '0x10',
              '-7',
              '1e2',
              '9223372036854775808',
              '8',
              '7',
              '6',
              '4',
              '3',
              '2',
              '1'
            ],
            queueTrackIds: [for (var id = 2000; id > 1800; id--) '$id', '1000'],
            recentTrackIdsNewestFirst: ['25', '9', '025'],
            limit: 20,
            stillCurrent: valid,
          ));
      final request = fixture.radioRequests.single;
      expect(request.bodyBytes.length, lessThanOrEqualTo(4096));
      final body = jsonDecode(request.body) as Map;
      expect(body['seedTrackIds'], [5, 9, 8, 7, 6, 4, 3, 2]);
      expect(body['limit'], 10);
      expect(body['excludeTrackIds'],
          [5, 9, 8, 7, 6, 4, 3, 2, 25, for (var i = 0; i < 119; i++) 2000 - i]);
      expect(result.map((track) => track['id']), [900]);
      final invalid = await source.inRequestAuthSession((valid) => source.fetch(
            finalTrackId: '0x5',
            earlierTrackIdsNewestFirst: ['9'],
            queueTrackIds: ['9'],
            recentTrackIdsNewestFirst: ['9'],
            limit: 1,
            stillCurrent: valid,
          ));
      expect(invalid, isEmpty);
      expect(fixture.radioRequests, hasLength(1));
    });
  });
}

Map<String, dynamic> _rankedTrack(Object id) => {
      'track': {'id': id, 'title': 'Ranked $id', 'durationMs': 5412},
      'reason': id == 90 ? 'same_artist' : 'harmonic_tempo',
    };

http.Response _radioReply(List<Map<String, dynamic>> ranked) => http.Response(
    jsonEncode(
        {'algorithmVersion': 'owned-radio-v1', 'recommendations': ranked}),
    200);

class _RadioFixture {
  _RadioFixture({this.radioReply, this.signingGate, this.unavailableId});

  final Future<http.Response> Function()? radioReply;
  final Completer<void>? signingGate;
  final int? unavailableId;
  final storage = SecureStorage(tokenStorage: _RadioTokens());
  final radioRequests = <http.Request>[];
  final signingRequests = <http.Request>[];
  final signingBatches = <List<int>>[];

  late final api = ApiClient(
      storage: storage,
      dio: mockQueueDio((request) async {
        expect(request.method, 'POST');
        switch (request.url.path) {
          case '/api/v1/radio/recommendations':
            radioRequests.add(request);
            return await radioReply?.call() ??
                _radioReply([_rankedTrack(91), _rankedTrack(90)]);
          case '/api/v1/playback/urls':
            signingRequests.add(request);
            final ids =
                (jsonDecode(request.body)['trackIds'] as List).cast<int>();
            signingBatches.add(ids);
            if (ids.contains(91)) await signingGate?.future;
            return http.Response(
                jsonEncode({
                  // The descriptor reply need not be in rank order.
                  'urls': [
                    for (final id
                        in ids.reversed.where((id) => id != unavailableId))
                      {
                        'trackId': id,
                        'url': 'https://example.com/$id.mp3',
                        'expiresAt': DateTime.now()
                            .toUtc()
                            .add(const Duration(hours: 1))
                            .toIso8601String(),
                        'sourceRevision': 'a' * 64
                      },
                  ],
                  'unavailable': [
                    if (ids.contains(unavailableId))
                      {'trackId': unavailableId, 'code': 'AUDIO_UNAVAILABLE'},
                  ],
                }),
                200);
          default:
            fail('Unexpected wire request: ${request.url.path}');
        }
      }));

  _Harness harness(
          {EndOfQueueMode mode = EndOfQueueMode.similarRadio,
          QueueContinuationSource? shuffle}) =>
      _Harness(
        continuationSource: shuffle,
        radioContinuationSource: SimilarTrackRadioContinuationSource(api),
        signedAudioUrlService: SignedAudioUrlService(api),
        accountIdProvider: () async => 'same-account',
      )..playback.setEndOfQueueMode(mode);
}

class _RadioTokens implements TokenStorageBackend {
  String? _access = 'fixture-A';
  String? _refresh = 'A';

  @override
  Future<String?> getAccessToken() async => _access;
  @override
  Future<String?> getRefreshToken() async => _refresh;
  @override
  Future<void> saveTokens(
      {required String accessToken, required String refreshToken}) async {
    _access = accessToken;
    _refresh = refreshToken;
  }

  @override
  Future<void> clearTokens() async {
    _access = _refresh = null;
  }

  @override
  Future<bool> hasTokens() async => _access != null;
  @override
  Future<bool> isBiometricUnlockEnabled() async => false;
  @override
  Future<void> setBiometricUnlockEnabled(bool enabled) async {}
}
