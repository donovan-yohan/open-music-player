part of 'end_of_queue_continuation_test.dart';

void _testSimilarTrackRadio() {
  group('similar-track Radio on the ordinary queue', () {
    _testRadioReviewRegressions();

    test('natural EOF signs and plays the exact backend rank', () async {
      final fixture = RadioRequestFixture();
      final h = fixture.ordinaryHarness();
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
        'context': 'song',
        'sources': 'library',
        'mode': 'playlist',
        'seedTrackIds': [1],
        'excludeTrackIds': [2, 1, 7],
        'limit': 5,
      });
      expect(fixture.signingBatches, [
        [7],
        [1, 2],
        [91]
      ]);
      expect(h.playback.queue.map((item) => item.id), ['1', '2', '91']);
      expect(
          h.playback.queue.skip(2).map(itemOrigin), [queueOriginContinuation]);
      expect(
          (h.playback.recommendations!.rows!.single as OwnedPick).track.id, 90);
      expect(h.playback.currentItem?.title, 'Ranked 91');
      expect(h.playback.currentItem?.id, '91');
      expect(h.playback.isPlaying, isTrue);
      expect(h.voices.expand((v) => v.playedSources),
          contains('https://example.com/91.mp3'));
      h.tick();
      await pumpEventQueue();
      expect(fixture.radioRequests, hasLength(1));
    });

    test('a cached preview cannot replay a recent track from the prior queue',
        () async {
      final fixture = RadioRequestFixture(
          radioReply: () async => radioReplyWithRanks([
                rankedRadioTrack(7),
                rankedRadioTrack(91),
                rankedRadioTrack(90)
              ]));
      final h = fixture.ordinaryHarness();
      addTearDown(h.dispose);
      await h.playback.playTrack(_track(7, seconds: 5));
      await h.playback.playTrack(_track(1, seconds: 5));
      final page = h.playback.recommendations!;
      await page.read();
      expect(page.rows!.cast<OwnedPick>().map((p) => p.track.id), [7, 91, 90]);
      await h.playToEndOfQueue();
      expect(fixture.radioRequests, hasLength(1));
      expect(fixture.signingBatches, [
        [7],
        [1],
        [91]
      ]);
      expect(h.playback.currentItem?.id, '91');
      expect((page.rows!.single as OwnedPick).track.id, 90);
    });

    test('deliberate Next at the tail does not produce Radio; natural EOF does',
        () async {
      final fixture = RadioRequestFixture();
      final h = fixture.ordinaryHarness();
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
        final fixture = RadioRequestFixture();
        final shuffle = _RecordingContinuationSource(batches: [
          [_track(80, seconds: 5)]
        ]);
        final h = fixture.ordinaryHarness(mode: mode, shuffle: shuffle);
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

    for (final outcome in [
      'empty',
      '503',
      'malformed',
      'hex id',
      'padded id',
      'unavailable'
    ]) {
      test('$outcome settles silently without falling back to Shuffle',
          () async {
        final fixture = RadioRequestFixture(
          radioReply: () async => switch (outcome) {
            'empty' => radioReplyWithRanks([]),
            '503' => http.Response('{"code":"RADIO_UNAVAILABLE"}', 503),
            'hex id' => radioReplyWithRanks([rankedRadioTrack('0x5')]),
            'padded id' => radioReplyWithRanks([rankedRadioTrack('025')]),
            'malformed' => radioReplyWithRanks(
                [rankedRadioTrack(91), rankedRadioTrack('90')]),
            _ => radioReplyWithRanks([rankedRadioTrack(91)]),
          },
          unavailableId: outcome == 'unavailable' ? 91 : null,
        );
        final shuffle = _RecordingContinuationSource(batches: [
          [_track(80, seconds: 5)]
        ]);
        final h = fixture.ordinaryHarness(shuffle: shuffle);
        addTearDown(h.dispose);
        await h.playback.playTrack(_track(1, seconds: 5));
        await h.playToEndOfQueue();
        expect(
            fixture.radioRequests, hasLength(outcome == 'unavailable' ? 2 : 1));
        if (outcome == 'unavailable') {
          expect(jsonDecode(fixture.radioRequests.last.body)['excludeTrackIds'],
              [91, 1]);
        }
        expect(shuffle.calls, isEmpty);
        expect(
            fixture.signingBatches,
            outcome == 'unavailable'
                ? [
                    [1],
                    [91]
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
      'replace catalog',
      'change account',
      'disable Radio',
    ]) {
      test('held recommendation cannot sign after $ownerChange', () async {
        final reply = Completer<http.Response>();
        final fixture = RadioRequestFixture(radioReply: () => reply.future);
        var account = 'same-account';
        final h =
            fixture.ordinaryHarness(accountIdProvider: () async => account);
        addTearDown(h.dispose);
        await h.playback.playTrack(_track(1, seconds: 5));
        await h.playToEndOfQueue();
        expect(fixture.radioRequests, hasLength(1));
        expect(h.playback.snapshot.continuationDisposition,
            ContinuationDisposition.waiting);
        if (ownerChange == 'replace queue') {
          // Reuse the same track ID to exercise the actual occurrence fence.
          await h.playback.playTrack(_track(1, seconds: 5));
        } else if (ownerChange == 'replace catalog') {
          h.playback.setDiscoveryRadioSource(null);
          h.playback.setDiscoveryRadioSource(CatalogApi(fixture.api));
        } else if (ownerChange == 'change account') {
          account = 'different-account';
        } else if (ownerChange == 'replace auth A → B → A') {
          await fixture.storage
              .saveTokens(accessToken: 'fixture-B', refreshToken: 'B');
          await fixture.storage
              .saveTokens(accessToken: 'fixture-A', refreshToken: 'A');
        } else {
          h.playback.setEndOfQueueMode(EndOfQueueMode.off);
        }
        reply.complete(radioReplyWithRanks([rankedRadioTrack(91)]));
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
      final fixture = RadioRequestFixture();
      final h = fixture.ordinaryHarness();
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
      final fixture = RadioRequestFixture(signingGate: signing);
      final h = fixture.ordinaryHarness();
      addTearDown(h.dispose);
      await h.playback.playTrack(_track(1, seconds: 5));
      await h.playToEndOfQueue();
      expect(fixture.signingBatches, [
        [1],
        [91]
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

    test('a manual row admitted during ranking takes the turn before signing',
        () async {
      final reply = Completer<http.Response>();
      final fixture = RadioRequestFixture(radioReply: () => reply.future);
      final h = fixture.ordinaryHarness();
      addTearDown(h.dispose);
      await h.playback.playTrack(_track(1, seconds: 5));
      await h.playToEndOfQueue();
      expect(fixture.radioRequests, hasLength(1));
      final page = h.playback.recommendations!;
      await h.playback.playNext(_track(90, seconds: 5));
      reply.complete(radioReplyWithRanks([rankedRadioTrack(91)]));
      await pumpEventQueue();
      expect(fixture.signingBatches, [
        [1],
        [90]
      ]);
      expect(h.playback.queue.map((item) => item.id), ['1', '90']);
      expect(h.playback.currentItem?.id, '90');
      expect(h.playback.isPlaying, isTrue);
      expect((page.rows!.single as OwnedPick).track.id, 91);
      await h.playToEndOfQueue();
      expect(h.playback.currentItem?.id, '91');
      expect(fixture.radioRequests, hasLength(1));
      expect(fixture.signingBatches, [
        [1],
        [90],
        [91]
      ]);
    });

    test('a pending manual signature blocks a held page from starting Radio',
        () async {
      final reply = Completer<http.Response>();
      final signing = Completer<void>();
      final fixture = RadioRequestFixture(
          radioReply: () => reply.future, signingGate: signing);
      final h = fixture.ordinaryHarness();
      addTearDown(h.dispose);
      await h.playback.playTrack(_track(1, seconds: 5));
      await h.playToEndOfQueue();
      expect(fixture.radioRequests, hasLength(1));
      final pending = h.playback.enqueue(_track(91, seconds: 5));
      await pumpEventQueue();
      try {
        expect(fixture.signingBatches, [
          [1],
          [91]
        ]);
        reply.complete(radioReplyWithRanks([rankedRadioTrack(90)]));
        await pumpEventQueue();
        expect(h.playback.queue.map((item) => item.id), ['1']);
        expect(h.playback.isPlaying, isFalse);
      } finally {
        signing.complete();
        await pending;
      }
      expect(fixture.signingBatches, [
        [1],
        [91]
      ]);
      expect(h.playback.queue.map((item) => item.id), ['1', '91']);
      expect(itemOrigin(h.playback.queue.last), queueOriginManual);
      expect(h.playback.isPlaying, isFalse);
    });

    test('manual enqueue during signing wins without a duplicate Radio row',
        () async {
      final signing = Completer<void>();
      final fixture = RadioRequestFixture(signingGate: signing);
      final h = fixture.ordinaryHarness();
      addTearDown(h.dispose);
      await h.playback.playTrack(_track(1, seconds: 5));
      await h.playToEndOfQueue();
      expect(fixture.signingBatches, [
        [1],
        [91]
      ]);
      final page = h.playback.recommendations!;
      await h.playback.enqueue(_track(90, seconds: 5));
      signing.complete();
      await pumpEventQueue();
      expect(h.playback.currentItem?.id, '90');
      expect(h.playback.isPlaying, isTrue);
      expect(h.playback.queue.map((item) => item.id), ['1', '90']);
      expect(h.playback.queue.map(itemOrigin),
          [queueOriginContext, queueOriginManual]);
      expect(h.playback.recommendations, same(page));
      expect(page.seeds, [1]);
      expect(page.rows!.cast<OwnedPick>().map((p) => p.track.id), [91, 90]);
      await h.playToEndOfQueue();
      expect(fixture.radioRequests, hasLength(1));
      expect(h.playback.queue.map((item) => item.id), ['1', '90', '91']);
      expect(h.playback.currentItem?.id, '91');
      expect(itemOrigin(h.playback.queue.last), queueOriginContinuation);
      expect(fixture.signingBatches, [
        [1],
        [91],
        [90],
        [91]
      ]);
      await h.playToEndOfQueue();
      expect(h.playback.isPlaying, isFalse);
      expect(h.playback.queue.map((item) => item.id), ['1', '90', '91']);
      expect(jsonDecode(fixture.radioRequests.last.body)['seedTrackIds'], [1]);
      expect(jsonDecode(fixture.radioRequests.last.body)['excludeTrackIds'],
          [90, 91, 1]);
    });

    test('wire bounds and numeric IDs do not weaken local exclusions',
        () async {
      final fixture = RadioRequestFixture(
        radioReply: () async => radioReplyWithRanks(
            [rankedRadioTrack(1000), rankedRadioTrack(900)]),
      );
      final h = fixture.ordinaryHarness();
      addTearDown(h.dispose);
      final tracks = [
        _track(1000, seconds: 5),
        for (var id = 1801; id <= 2000; id++) _track(id, seconds: 5),
        _track(5, seconds: 5),
      ];
      await h.playback.playQueue(tracks, startIndex: tracks.length - 1);
      final page = h.playback.recommendations!;
      await h.playToEndOfQueue();
      final request = fixture.radioRequests.single;
      expect(request.bodyBytes.length, lessThanOrEqualTo(4096));
      final body = jsonDecode(request.body) as Map;
      expect(body['seedTrackIds'], [5]);
      expect(body['limit'], 5);
      expect(
          body['excludeTrackIds'], [5, for (var i = 0; i < 127; i++) 2000 - i]);
      expect(h.playback.currentItem?.id, '900');
      expect(fixture.signingBatches.last, [900]);
      expect(page.rows, isEmpty);
      for (final invalid in ['not-id', '-7', '1e2', '9223372036854775808']) {
        await expectLater(
            h.playback.playTrack({..._track(5, seconds: 5), 'id': invalid}),
            throwsA(isA<SignedAudioUrlException>()
                .having((e) => e.code, 'code', 'INVALID_TRACK_ID')));
        expect(h.playback.playbackError, isNotNull);
      }
      expect(fixture.radioRequests, hasLength(1));
    });
  });
}

void _testRadioReviewRegressions() {
  test(
      'review: removing the exact EOF row retires playback, not the shared page',
      () async {
    final heldRank = Completer<http.Response>();
    var first = true;
    final fixture = RadioRequestFixture(radioReply: () async {
      if (!first) return radioReplyWithRanks([rankedRadioTrack(92)]);
      first = false;
      return heldRank.future;
    });
    final h = fixture.ordinaryHarness();
    addTearDown(h.dispose);
    await h.playback.playQueue([_track(1, seconds: 5), _track(2, seconds: 5)]);
    h.advance(const Duration(seconds: 5));
    await pumpEventQueue();
    late final TimelineModel incumbent;
    try {
      await h.playToEndOfQueue();
      expect(
          jsonDecode(fixture.radioRequests.single.body)['seedTrackIds'], [1]);
      final finalRow =
          h.playback.snapshot.cues.singleWhere((c) => c.trackId == '2');
      await h.playback.removeFromQueueByQueueItemId(finalRow.queueItemId);
      incumbent = h.playback.timelineModel;
    } finally {
      heldRank.complete(radioReplyWithRanks([rankedRadioTrack(91)]));
    }
    await pumpEventQueue();
    expect(h.playback.queue.map((item) => item.id), ['1']);
    expect(h.playback.timelineModel, same(incumbent));
    expect(h.playback.currentItem?.id, '1');
    expect(h.playback.isPlaying, isFalse);
    expect(fixture.signingBatches, [
      [1, 2]
    ]);
    expect(h.voices.expand((v) => v.playedSources),
        isNot(contains('https://example.com/91.mp3')));
    final page = h.playback.recommendations!;
    expect((page.rows!.single as OwnedPick).track.id, 91);
    await h.playback.play();
    await h.playToEndOfQueue();
    expect(h.playback.currentItem?.id, '91');
    expect(h.playback.recommendations, same(page));
    expect(fixture.radioRequests, hasLength(1));
    await h.playToEndOfQueue();
    expect(fixture.radioRequests, hasLength(2));
    expect(jsonDecode(fixture.radioRequests.last.body)['seedTrackIds'], [1]);
    expect(h.playback.currentItem?.id, '92');
    expect(h.playback.isPlaying, isTrue);
  });

  for (final action in ['pause', 'retire auth', 'remove row', 'current']) {
    test('review: signed Radio model load stays private ($action)', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final fixture = RadioRequestFixture(
          radioReply: () async => radioReplyWithRanks([rankedRadioTrack(91)]));
      final h = fixture.ordinaryHarness(beforeVoiceLoad: (uri) async {
        if (uri.path != '/91.mp3' || entered.isCompleted) return;
        entered.complete();
        await release.future;
      });
      addTearDown(h.dispose);
      await h.playback
          .playQueue([_track(1, seconds: 5), _track(2, seconds: 5)]);
      h.advance(const Duration(seconds: 5));
      await pumpEventQueue();
      final queue = h.playback.queue;
      final model = h.playback.timelineModel;
      final seen = <PlaybackSnapshot>[];
      final sub = h.playback.snapshotStream.listen(seen.add);
      addTearDown(sub.cancel);
      final clockStarts = <bool>[];
      var privateWhileHeld = false;
      Future<void>? command;
      try {
        await h.playToEndOfQueue();
        await entered.future.timeout(const Duration(seconds: 2));
        expect(fixture.signingBatches, [
          [1, 2],
          [91]
        ]);
        final clockSub = h.clock.isPlayingStream
            .where((value) => value)
            .listen(clockStarts.add);
        addTearDown(clockSub.cancel);
        final before = h.playback.snapshot;
        privateWhileHeld = identical(h.playback.queue, queue) &&
            identical(h.playback.timelineModel, model) &&
            h.engine.durationMs == 10000 &&
            h.playback.timelinePositionMs == 10000 &&
            before.currentMediaItem?.id == '2' &&
            before.globalPosition == const Duration(seconds: 10) &&
            before.globalDuration == const Duration(seconds: 10) &&
            before.continuationDisposition == ContinuationDisposition.waiting &&
            !before.playing &&
            !h.playback.canSkipNext;
        switch (action) {
          case 'pause':
            command = h.playback.pause();
          case 'retire auth':
            await fixture.storage
                .saveTokens(accessToken: 'fixture-B', refreshToken: 'B');
          case 'remove row':
            final row = before.cues.singleWhere((c) => c.trackId == '2');
            command = h.playback.removeFromQueueByQueueItemId(row.queueItemId);
        }
      } finally {
        release.complete();
        await command;
        await pumpEventQueue();
      }
      final startedRadio = h.voices
          .expand((v) => v.playedSources)
          .where((uri) => uri == 'https://example.com/91.mp3');
      if (action == 'current') {
        expect(h.playback.queue.map((item) => item.id), ['1', '2', '91']);
        expect(h.playback.currentItem?.id, '91');
        expect(h.playback.isPlaying, isTrue);
        expect(startedRadio, hasLength(1));
        expect(clockStarts, [true]);
      } else {
        expect(h.playback.queue.map((item) => item.id),
            action == 'remove row' ? ['1'] : ['1', '2']);
        expect(
            seen.expand((snapshot) => snapshot.cues.map((cue) => cue.trackId)),
            isNot(contains('91')));
        if (action != 'remove row') {
          expect(h.playback.queue, same(queue));
          expect(h.playback.timelineModel, same(model));
          expect(h.engine.pool.model, same(model));
          expect(h.playback.timelinePositionMs, 10000);
          expect(h.playback.currentItem?.id, '2');
        }
        expect(h.playback.isPlaying, isFalse);
        expect(startedRadio, isEmpty);
        expect(clockStarts, isEmpty);
      }
      expect(privateWhileHeld, isTrue,
          reason:
              'no candidate queue/model or transport exposure before Load ACK');
    });
  }

  for (final mode in EndOfQueueMode.values) {
    test('review: playing endpoint Seek retains ${mode.name} completion policy',
        () async {
      final fixture = RadioRequestFixture();
      final shuffle = _RecordingContinuationSource(batches: [
        [_track(80, seconds: 5)]
      ]);
      final h = fixture.ordinaryHarness(mode: mode, shuffle: shuffle);
      addTearDown(h.dispose);
      await h.playback.playTrack(_track(1, seconds: 5));
      h.advance(const Duration(seconds: 1));
      await pumpEventQueue();
      final warmReads = mode == EndOfQueueMode.contextRadio ? 1 : 0;
      expect(fixture.radioRequests, hasLength(warmReads));
      final signs = fixture.signingBatches.length;
      await h.playback.seek(const Duration(seconds: 5));
      expect(h.playback.isPlaying, isTrue);
      await pumpEventQueue(); // settle the seek's voice-sync/buffering hold
      h.tick(); // completion at the explicitly positioned endpoint, no elapsed step
      await pumpEventQueue();
      expect(fixture.radioRequests, hasLength(warmReads));
      expect(fixture.signingBatches,
          hasLength(signs + (mode == EndOfQueueMode.shuffleLibrary ? 1 : 0)));
      if (mode == EndOfQueueMode.shuffleLibrary) {
        expect(shuffle.calls, hasLength(1));
        expect(h.playback.currentItem?.id, '80');
        expect(h.playback.isPlaying, isTrue);
      } else {
        expect(shuffle.calls, isEmpty);
        expect(h.playback.snapshot.continuationDisposition,
            ContinuationDisposition.completed);
        expect(h.playback.isPlaying, isFalse);
        if (mode == EndOfQueueMode.similarRadio) {
          await h.playback.play();
          await h.playback.seek(const Duration(milliseconds: 4500));
          await pumpEventQueue();
          h.advance(const Duration(milliseconds: 500));
          await pumpEventQueue();
          expect(fixture.radioRequests, hasLength(1));
          expect(h.playback.currentItem?.id, '91');
        }
      }
    });
  }

  for (final repeat in [LoopMode.one, LoopMode.all]) {
    test('review: playing endpoint Seek still honors repeat ${repeat.name}',
        () async {
      final fixture = RadioRequestFixture();
      final h = fixture.ordinaryHarness();
      addTearDown(h.dispose);
      await h.playback
          .playQueue([_track(1, seconds: 5), _track(2, seconds: 5)]);
      await h.playback.skipToNext();
      await h.playback.setLoopMode(repeat);
      await h.playback.seek(const Duration(seconds: 5));
      await pumpEventQueue();
      h.tick();
      await pumpEventQueue();
      expect(h.playback.currentItem?.id, repeat == LoopMode.one ? '2' : '1');
      expect(h.playback.position, Duration.zero);
      expect(h.playback.isPlaying, isTrue);
      expect(fixture.radioRequests, isEmpty);
    });
  }

  test('review: Next preserves the chosen seed and excludes skipped rows',
      () async {
    final fixture = RadioRequestFixture();
    final h = fixture.ordinaryHarness();
    addTearDown(h.dispose);
    await h.playback
        .playQueue([for (var id = 1; id <= 3; id++) _track(id, seconds: 5)]);
    h.advance(const Duration(seconds: 1));
    await pumpEventQueue();
    expect(h.playback.position, const Duration(seconds: 1));
    await h.playback.skipToNext();
    await pumpEventQueue();
    expect(h.playback.currentItem?.id, '2');
    expect(h.playback.isPlaying, isTrue);
    expect(h.playback.position, Duration.zero);
    await h.playback.skipToNext();
    await pumpEventQueue();
    expect(h.playback.currentItem?.id, '3');
    await h.playToEndOfQueue();
    final body = jsonDecode(fixture.radioRequests.single.body);
    expect(body['seedTrackIds'], [1]);
    expect(body['excludeTrackIds'], contains(2));
    expect(h.playback.currentItem?.id, '91');
  });
}

extension on RadioRequestFixture {
  _Harness ordinaryHarness(
          {EndOfQueueMode mode = EndOfQueueMode.similarRadio,
          QueueContinuationSource? shuffle,
          Future<String?> Function()? accountIdProvider,
          Future<void> Function(Uri)? beforeVoiceLoad}) =>
      _Harness(
        continuationSource: shuffle,
        signedAudioUrlService: SignedAudioUrlService(api),
        accountIdProvider: accountIdProvider ?? () async => 'same-account',
        beforeVoiceLoad: beforeVoiceLoad,
      )
        ..playback.setDiscoveryRadioSource(CatalogApi(api))
        ..playback.setEndOfQueueMode(mode);
}
