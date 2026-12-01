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

    for (final outcome in ['empty', '503', 'malformed', 'unavailable']) {
      test('$outcome settles silently without falling back to Shuffle',
          () async {
        final fixture = RadioRequestFixture(
          radioReply: () async => switch (outcome) {
            'empty' => radioReplyWithRanks([]),
            '503' => http.Response('{"code":"RADIO_UNAVAILABLE"}', 503),
            'malformed' => radioReplyWithRanks(
                [rankedRadioTrack(91), rankedRadioTrack('90')]),
            _ =>
              radioReplyWithRanks([rankedRadioTrack(91), rankedRadioTrack(90)]),
          },
          unavailableId: outcome == 'unavailable' ? 90 : null,
        );
        final shuffle = _RecordingContinuationSource(batches: [
          [_track(80, seconds: 5)]
        ]);
        final h = fixture.ordinaryHarness(shuffle: shuffle);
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
        final fixture = RadioRequestFixture(radioReply: () => reply.future);
        final h = fixture.ordinaryHarness();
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
      final fixture = RadioRequestFixture(signingGate: signing);
      final h = fixture.ordinaryHarness();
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
      final fixture = RadioRequestFixture(
        radioReply: () async => radioReplyWithRanks(
            [rankedRadioTrack(1000), rankedRadioTrack(900)]),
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

void _testRadioReviewRegressions() {
  test(
      'review: removing the exact EOF row retires held rank without retargeting',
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
      expect(jsonDecode(fixture.radioRequests.single.body)['seedTrackIds'],
          [2, 1]);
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
    await h.playback.play();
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
      await h.playback.seek(const Duration(seconds: 5));
      expect(h.playback.isPlaying, isTrue);
      await pumpEventQueue(); // settle the seek's voice-sync/buffering hold
      h.tick(); // completion at the explicitly positioned endpoint, no elapsed step
      await pumpEventQueue();
      expect(fixture.radioRequests, isEmpty);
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

  test(
      'review: an earlier advancing row seeds Radio but immediate Next does not',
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
    expect(body['seedTrackIds'], [3, 1]);
    expect(body['excludeTrackIds'], contains(2));
    expect(h.playback.currentItem?.id, '91');
  });
}

extension on RadioRequestFixture {
  _Harness ordinaryHarness(
          {EndOfQueueMode mode = EndOfQueueMode.similarRadio,
          QueueContinuationSource? shuffle,
          Future<void> Function(Uri)? beforeVoiceLoad}) =>
      _Harness(
        continuationSource: shuffle,
        radioContinuationSource: SimilarTrackRadioContinuationSource(api),
        signedAudioUrlService: SignedAudioUrlService(api),
        accountIdProvider: () async => 'same-account',
        beforeVoiceLoad: beforeVoiceLoad,
      )..playback.setEndOfQueueMode(mode);
}
