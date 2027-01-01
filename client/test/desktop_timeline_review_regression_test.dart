import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/audio/song_row_presentation.dart';
import 'package:open_music_player/core/engine/engine_audio_source_resolver.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/models/mix_plan.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_voice.dart';

Map<String, dynamic> track(int id) =>
    {'id': id, 'title': 'Track $id', 'duration': 10};
MixPlan plan(int n, {bool overlap = false, List<int>? starts}) => MixPlan(
    id: 'plan',
    schemaVersion: 1,
    name: 'mix',
    clips: [
      for (var i = 1; i <= n; i++)
        MixPlanClip(
            clipId: 'clip-$i',
            queueItemId: 'queue-$i',
            trackId: '$i',
            sourceStartMs: 0,
            sourceEndMs: 10000,
            timelineStartMs: starts?[i - 1] ?? (overlap ? 0 : (i - 1) * 10000))
    ],
    summary: MixPlanSummary(
        clipCount: n,
        trackIds: [for (var i = 1; i <= n; i++) '$i'],
        durationMs: starts == null
            ? (overlap ? 10000 : n * 10000)
            : starts.last + 10000),
    version: 1,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026));
Map<String, dynamic> descriptors(List<int> ids, {bool soon = false}) => {
      'urls': [
        for (final id in ids)
          {
            'trackId': id,
            'url': 'https://example.test/$id.mp3',
            'expiresAt': DateTime.now()
                .add(Duration(seconds: soon ? 30 : 1200))
                .toIso8601String()
          }
      ],
      'unavailable': []
    };
PlaybackState owner(Future<Map<String, dynamic>> Function(List<int>) request,
    {FakeVoice Function()? voiceFactory}) {
  SharedPreferences.setMockInitialValues({});
  final c = DefaultTimelineClock(
      now: () => DateTime.utc(2026), uiTickInterval: const Duration(hours: 1));
  final e = PlaybackEngine.withClock(
      clock: c, voiceFactory: voiceFactory ?? () => FakeVoice('voice'));
  final p = PlaybackState(e,
      signedAudioUrlService: SignedAudioUrlService.withRequester(
          (body) => request((body['trackIds'] as List).cast<int>())));
  addTearDown(() => _closePlayback(p, e, c));
  return p;
}

class _ExpiringVoice extends FakeVoice {
  _ExpiringVoice(this.expired, this.attempted) : super('voice');
  final bool Function() expired;
  final List<Uri> attempted;
  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    attempted.add(source);
    if (source.path == '/2.mp3' && expired() && source.query.isEmpty) {
      throw StateError('403 expired');
    }
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }
}

class _RejectingSeekVoice extends FakeVoice {
  _RejectingSeekVoice(this.reject) : super('voice');

  final bool Function() reject;

  @override
  Future<void> seekLocal(int localPositionMs) async {
    if (reject() && loads.last.path == '/2.mp3' && loads.last.query.isEmpty) {
      throw Exception('HTTP Status Error: 403');
    }
    await super.seekLocal(localPositionMs);
  }
}

class _LoopbackHttp extends HttpOverrides {}

class _DownloadedA implements LocalAudioArtifactResolver {
  @override
  Future<String?> localAudioPath(int trackId) async =>
      trackId == 1 ? '/offline/1.mp3' : null;
}

class _ObservedVoice extends FakeVoice {
  _ObservedVoice(
    this.onLoad,
    this.onSeek,
    this.beforeUnload,
    this.onUnload,
    this.beforeSeek,
    this.beforePlay,
    this.onPlayed,
    this.log,
  ) : super('voice');

  final Future<void> Function(Uri)? onLoad;
  final void Function(Uri)? onSeek;
  final Future<void> Function(Uri)? beforeUnload;
  final void Function(Uri)? onUnload;
  final Future<void> Function(Uri, int)? beforeSeek;
  final Future<void> Function(Uri)? beforePlay;
  final void Function(_ObservedVoice, Uri)? onPlayed;
  final List<(String, Uri)> log;
  Uri? source;
  int eventListeners = 0;
  double gain = 0;

  @override
  Stream<VoiceEvent> get events => Stream.multi((subscriber) {
        eventListeners++;
        final relay = super.events.listen(subscriber.addSync,
            onError: subscriber.addErrorSync, onDone: subscriber.closeSync);
        subscriber.onCancel = () {
          eventListeners--;
          return relay.cancel();
        };
      }, isBroadcast: true);

  @override
  Future<void> setVolume(double value) async => gain = value;

  @override
  Future<void> load(Uri uri, {int initialLocalPositionMs = 0}) async {
    source = uri;
    log.add(('Load', uri));
    await onLoad?.call(uri);
    await super.load(uri, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> seekLocal(int localPositionMs) async {
    onSeek?.call(source!);
    await beforeSeek?.call(source!, localPositionMs);
    await super.seekLocal(localPositionMs);
  }

  @override
  Future<void> play() async {
    final uri = source!;
    log.add(('Play', uri));
    await beforePlay?.call(uri);
    await super.play();
    onPlayed?.call(this, uri);
  }

  @override
  Future<void> release() async {
    final uri = source;
    if (uri != null) {
      log.add(('Unload', uri));
      final gate = beforeUnload;
      if (gate != null) await gate(uri);
    }
    source = null;
    await super.release();
    if (uri != null) onUnload?.call(uri);
  }
}

// A receipt at the source-release boundary; the original remote source has
// no local cache lease. Local-lease drain has separate VoicePool controls.
class _ObservedRemoteSource extends ResolvedAudioSource {
  _ObservedRemoteSource(Uri uri, this.onRelease) : super.remote(uri, null);
  final FutureOr<void> Function(Uri) onRelease;
  @override
  Future<void> release() async {
    await onRelease(uri);
    await super.release();
  }
}

class _ObservedAuthoredResolver extends DirectEngineAudioSourceResolver {
  const _ObservedAuthoredResolver({
    required super.signedAudioUrlService,
    required super.now,
    required this.onRelease,
  });
  final FutureOr<void> Function(Uri) onRelease;

  @override
  Future<ResolvedAudioSource> resolveForDemand(MixClip clip,
      {required bool Function() stillCurrent}) async {
    final source =
        await super.resolveForDemand(clip, stillCurrent: stillCurrent);
    return !source.isLocal && source.descriptor == null
        ? _ObservedRemoteSource(source.uri, onRelease)
        : source;
  }
}

class _AuthoredFixture {
  _AuthoredFixture(
    Future<Map<String, dynamic>> Function(List<int>) request, {
    bool localA = false,
    Future<void> Function(Uri)? onLoad,
    void Function(Uri)? onSeek,
    Future<void> Function(Uri)? beforeUnload,
    void Function(Uri)? onUnload,
    Future<void> Function(Uri, int)? beforeSeek,
    Future<void> Function(Uri)? beforePlay,
    void Function(_ObservedVoice, Uri)? onPlayed,
    FutureOr<void> Function(Uri)? onSourceRelease,
    Duration? prepareTimeout,
    int maxVoices = TimelineModel.maxConcurrentVoices,
    int warmSpareVoices = 1,
    bool deferCleanup = true,
  }) {
    SharedPreferences.setMockInitialValues({});
    signer = SignedAudioUrlService.withRequester((body) {
      final ids = (body['trackIds'] as List).cast<int>();
      requests.add(ids);
      return request(ids);
    });
    clock = DefaultTimelineClock(
      now: () => transportNow,
      uiTickInterval: const Duration(hours: 1),
    );
    final resolver = onSourceRelease == null
        ? DirectEngineAudioSourceResolver(
            signedAudioUrlService: signer, now: () => clientNow)
        : _ObservedAuthoredResolver(
            signedAudioUrlService: signer,
            now: () => clientNow,
            onRelease: onSourceRelease);
    FakeVoice makeVoice() {
      final voice = _ObservedVoice(onLoad, onSeek, beforeUnload, onUnload,
          beforeSeek, beforePlay, onPlayed, log);
      voices.add(voice);
      return voice;
    }

    engine = prepareTimeout == null
        ? PlaybackEngine.withClock(
            clock: clock,
            voiceFactory: makeVoice,
            resolver: resolver,
          )
        : PlaybackEngine(
            clock: clock,
            voicePool: VoicePool(
              clock: clock,
              voiceFactory: makeVoice,
              resolver: resolver,
              prepareTimeout: prepareTimeout,
              maxVoices: maxVoices,
              warmSpareVoices: warmSpareVoices,
            ),
          );
    playback = PlaybackState(
      engine,
      signedAudioUrlService: signer,
      localResolver: localA ? _DownloadedA() : null,
    );
    if (deferCleanup) addTearDown(close);
  }

  Future<void> close() => _closePlayback(playback, engine, clock);

  DateTime transportNow = DateTime.utc(2026);
  DateTime clientNow = DateTime.now();
  late final DefaultTimelineClock clock;
  late final PlaybackEngine engine;
  late final PlaybackState playback;
  late final SignedAudioUrlService signer;
  final requests = <List<int>>[];
  final voices = <_ObservedVoice>[];
  final log = <(String, Uri)>[];

  List<String> commands(String filename) => [
        for (final (command, uri) in log)
          if (uri.pathSegments.last == filename) command,
      ];

  Future<void> seek(int ms) async {
    await playback.seekSessionTimeline(playback.snapshot, ms);
    await settle();
  }

  // The real scrub callback queues the forced sync before this barrier; the
  // extra sync drains that chain without seeking or starting an old voice.
  Future<void> settle() => engine.pool.syncAt(clock.positionMs);

  Future<void> tickAndSettle(int advanceMs) async {
    final generation = engine.pool.generation;
    transportNow = transportNow.add(Duration(milliseconds: advanceMs));
    final position = clock.positionMs;
    final receipt = clock.voiceSyncPositionMsStream.first;
    clock.tickForTest();
    expect(await receipt.timeout(const Duration(seconds: 2)), position);
    await settle().timeout(const Duration(seconds: 2));
    // The clock's real sync and then our trailing sync have both run.
    expect(engine.pool.generation, greaterThanOrEqualTo(generation + 2));
  }
}

// The precursor reports its owned 403 from a detached clock callback. Forward
// the body's result across the error-zone boundary even when an assertion fails.
Future<void> _captureDetachedObject403(
    List<Object> rejections, Future<void> Function() body) {
  final result = Completer<void>();
  runZoned(() {
    unawaited(
        body().then((_) => result.complete(), onError: result.completeError));
  }, zoneSpecification: ZoneSpecification(
    handleUncaughtError: (self, parent, zone, error, stack) {
      if (error is StateError && error.message == 'Object HTTP 403') {
        rejections.add(error);
      } else {
        parent.handleUncaughtError(zone, error, stack);
      }
    },
  ));
  return result.future;
}

Future<void> _eventTurn() => Future<void>.delayed(Duration.zero);

Future<void> _closePlayback(PlaybackState playback, PlaybackEngine engine,
    DefaultTimelineClock clock) async {
  await clock.pause();
  // PlaybackState starts controller-owned disposal. The engine closes this
  // stream last, after controller queues, engine subscriptions and voices
  // have drained. Observe that shutdown instead of initiating a second one.
  final drained = engine.signedQueueEnds.drain<void>();
  playback.dispose();
  try {
    await drained.timeout(const Duration(seconds: 2));
  } finally {
    await clock.dispose();
  }
}

void main() {
  test('authored fixture waits for controller-owned shutdown', () async {
    final f =
        _AuthoredFixture((ids) async => descriptors(ids), deferCleanup: false);
    final pending = f.playback.timelinePositionMsStream.listen((_) {})..pause();
    final controllerClosing = f.playback.snapshotStream.drain<void>();
    var completed = false;
    final closing = f.close().whenComplete(() {
      completed = true;
    });
    try {
      // The controller has closed the preceding stream and cannot pass the
      // paused timeline subscription to reach engine teardown yet.
      await controllerClosing.timeout(const Duration(seconds: 2));
      await _eventTurn();
      expect(completed, isFalse,
          reason: 'controller timeline stream has not drained');
    } finally {
      pending.resume();
      await closing.timeout(const Duration(seconds: 2));
      await pending.cancel();
    }
  });

  for (final expires in [false, true]) {
    testWidgets(
        'ruler admits after exact unload and source release '
        '(${expires ? 'deadline' : 'ACK within budget'})', (tester) async {
      final target = Uri.parse('https://example.test/2.mp3');
      final unload = Completer<void>();
      final sourceRelease = Completer<void>();
      var rejected = false;
      var releaseEntered = false;
      var releaseReturned = false;
      var unloadReturned = false;
      final f = _AuthoredFixture(
        (ids) async => descriptors(ids),
        prepareTimeout: const Duration(milliseconds: 20),
        maxVoices: 1,
        warmSpareVoices: 0,
        deferCleanup: false,
        onLoad: (uri) async {
          if (uri != target || rejected) return;
          rejected = true;
          throw StateError('Object HTTP 403');
        },
        beforeUnload: (uri) async {
          if (uri == target) await unload.future;
        },
        onUnload: (uri) {
          if (uri == target) unloadReturned = true;
        },
        onSourceRelease: (uri) async {
          if (uri != target) return;
          releaseEntered = true;
          await sourceRelease.future;
          releaseReturned = true;
        },
      );
      Future<void> drain(Future<void> action) async {
        var done = false;
        AsyncError? error;
        unawaited(action.then<void>((_) => done = true,
            onError: (Object failure, StackTrace stack) {
          error = AsyncError(failure, stack);
          done = true;
        }));
        for (var i = 0; !done && i < 20; i++) {
          await tester.pump();
          if (!done) await tester.runAsync(_eventTurn);
        }
        expect(done, isTrue);
        if (error case final failure?) {
          Error.throwWithStackTrace(failure.error, failure.stackTrace);
        }
      }

      try {
        final p = f.playback;
        final pool = f.engine.pool;
        await drain(p.playMixPlan([track(1), track(2)], plan(2)));
        f.transportNow = f.transportNow.add(const Duration(seconds: 10));
        f.clock.tickForTest();
        await tester.pump();
        expect(f.commands('2.mp3'), ['Load', 'Unload']);
        final voice = pool.activeVoices['clip-2'];
        expect(voice, same(f.voices.single));
        await tester.pump(const Duration(milliseconds: 30));
        await drain(p.pause());
        expect(f.clock.isPlaying, isFalse);
        await drain(p.seekSessionTimeline(p.snapshot, 10500));
        await tester.pump();
        expect(pool.activeVoices, isEmpty, reason: 'ruler detached the trial');

        var resumed = false;
        if (expires) {
          final resume = p.play().then<void>((_) => resumed = true);
          await tester.pump();
          await tester.pump(const Duration(seconds: 14));
          expect(resumed, isFalse);
          await tester.pump(const Duration(seconds: 1));
          final settledBeforeAck = resumed;
          expect(f.commands('2.mp3'), ['Load', 'Unload']);
          expect(unloadReturned || releaseEntered, isFalse);
          unload.complete();
          await tester.pump();
          expect(unloadReturned && releaseEntered, isTrue);
          expect(releaseReturned, isFalse);
          expect(pool.activeVoices, isEmpty);
          sourceRelease.complete();
          await tester.pump();
          expect(settledBeforeAck, isTrue,
              reason: 'queued Play cannot await the quarantined unload');
          await drain(resume);
          await drain(p.pause());
        } else {
          await tester.pump(const Duration(seconds: 1));
          unload.complete();
          await tester.pump();
          expect(unloadReturned && releaseEntered, isTrue);
          expect(pool.activeVoices, isEmpty);
          expect(f.commands('2.mp3'), ['Load', 'Unload']);
          sourceRelease.complete();
          await tester.pump();
          expect(pool.activeVoices['clip-2'], same(voice),
              reason: 'the current ruler can reuse the exact slot in budget');
        }
        expect(releaseReturned, isTrue);
        await drain(p.play());
        await tester.pump();
        expect(pool.activeVoices['clip-2'], same(voice));
        expect(f.commands('2.mp3'), ['Load', 'Unload', 'Load', 'Play']);
        expect((voice! as _ObservedVoice).seeks.last, 500);
      } finally {
        if (!unload.isCompleted) unload.complete();
        if (!sourceRelease.isCompleted) sourceRelease.complete();
        await tester.pump();
        await drain(f.close());
        await tester.idle();
      }
    });
  }

  test('first rejected B Load retires before its exact unload ACK', () async {
    final held = Completer<void>();
    final unloaded = Completer<void>();
    final initial = Uri.parse('https://example.test/2.mp3');
    final releasedSources = <Uri>[];
    var reject = true;
    final f = _AuthoredFixture(
      (ids) async => descriptors(ids),
      prepareTimeout: const Duration(milliseconds: 20),
      maxVoices: 1,
      deferCleanup: false,
      onSourceRelease: releasedSources.add,
      onLoad: (uri) async {
        if (uri == initial && reject) {
          reject = false;
          throw StateError('Object HTTP 403');
        }
      },
      beforeUnload: (uri) async {
        if (uri == initial) await held.future;
      },
      onUnload: (uri) {
        if (uri == initial && !unloaded.isCompleted) unloaded.complete();
      },
    );
    try {
      final p = f.playback;
      await p.playMixPlan([track(1), track(2), track(3)], plan(3));
      final pool = f.engine.pool;
      final canonical = pool.model;
      final statuses = <Map<String, VoiceEventKind>>[];
      final refused = Completer<void>();
      final statusSub = pool.voiceStatusStream.listen((status) {
        statuses.add(status);
        if (status['clip-2'] == VoiceEventKind.error && !refused.isCompleted) {
          refused.complete();
        }
      });
      addTearDown(statusSub.cancel);
      expect(f.clock.isBufferingHeld, isFalse);
      final buffering =
          f.clock.isBufferingHeldStream.firstWhere((held) => held);
      f.transportNow = f.transportNow.add(const Duration(seconds: 10));
      f.clock.tickForTest();
      await _eventTurn();
      final b = f.voices.singleWhere((voice) => voice.source == initial);
      expect(f.commands('2.mp3'), ['Load', 'Unload']);
      expect(pool.activeVoices['clip-2'], same(b));
      expect(unloaded.isCompleted, isFalse);
      await buffering.timeout(const Duration(seconds: 2));
      expect(f.clock.isBufferingHeld, isTrue);
      expect(pool.activeVoices['clip-2'], same(b));
      await refused.future.timeout(const Duration(seconds: 16));
      expect(pool.activeVoices['clip-2'], isNull,
          reason: 'refusal must settle before the first native unload ACK');
      expect(statuses.last['clip-2'], VoiceEventKind.error);
      expect(f.clock.isBufferingHeld, isFalse);
      f.clock.tickForTest();
      await _eventTurn();
      expect(f.commands('2.mp3'), ['Load', 'Unload']);
      f.transportNow = f.transportNow.add(const Duration(seconds: 10));
      f.clock.tickForTest();
      await _eventTurn();
      expect(f.commands('3.mp3'), ['Load', 'Play']);
      expect(pool.activeVoices['clip-3'], isNot(same(b)));
      expect(b.source, initial);
      expect(releasedSources, isNot(contains(initial)));
      expect(unloaded.isCompleted, isFalse);
      expect(f.requests.single, unorderedEquals([1, 2, 3]));
      held.complete();
      await _eventTurn();
      expect(unloaded.isCompleted, isTrue);
      expect(releasedSources.where((uri) => uri == initial), [initial]);
      expect(f.commands('2.mp3'), ['Load', 'Unload']);
      expect(b.source, isNull);
      expect(pool.model, same(canonical));
      await p.seekSessionTimeline(p.snapshot, 10500);
      await _eventTurn();
      expect(pool.activeVoices['clip-2'], same(b));
      expect(f.commands('2.mp3'), ['Load', 'Unload', 'Load', 'Play']);
    } finally {
      if (!held.isCompleted) held.complete();
      await f.close();
    }
  });

  for (final retire in [false, true]) {
    test(
        'held signer has bounded readiness observation (${retire ? 'retire' : 'timeout and join'})',
        () async {
      final held = Completer<void>();
      final refreshed = Uri.parse('https://example.test/2.mp3?issue=2');
      final played = <_ObservedVoice>[];
      var calls = 0;
      final f = _AuthoredFixture(
        (ids) async {
          final result = descriptors(ids);
          if (++calls == 2) {
            await held.future;
            result['urls'].single['url'] = refreshed.toString();
          }
          return result;
        },
        localA: true,
        prepareTimeout: const Duration(milliseconds: 20),
        deferCleanup: false,
        onLoad: (uri) async {
          if (uri.path == '/2.mp3' && !uri.hasQuery) {
            throw StateError('Object HTTP 403');
          }
        },
        onPlayed: (voice, uri) {
          if (uri == refreshed) played.add(voice);
        },
      );
      try {
        final p = f.playback;
        await p.playMixPlan([track(1), track(2)], plan(2, starts: [0, 3000]));
        final pool = f.engine.pool;
        final a = pool.activeVoices['clip-1'];
        f.transportNow = f.transportNow.add(const Duration(seconds: 4));
        f.clock.tickForTest();
        await _eventTurn();
        expect(calls, 2);
        final b = pool.activeVoices['clip-2']! as _ObservedVoice;
        expect(f.commands('2.mp3'), ['Load', 'Unload']);
        expect(b.eventListeners, 1);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        for (var i = 0; i < 8; i++) {
          final generation = pool.generation;
          f.transportNow = f.transportNow.add(const Duration(milliseconds: 50));
          f.clock.tickForTest();
          await _eventTurn();
          expect(pool.generation, greaterThan(generation));
          expect(pool.activeVoices['clip-2'], same(b));
          expect(b.eventListeners, inInclusiveRange(1, 2));
        }
        expect(calls, 2);
        expect(a?.isPlaying, isTrue);
        if (retire) {
          await p.seekSessionTimeline(p.snapshot, 1000);
          await _eventTurn();
          expect(pool.activeVoices['clip-2'], isNull);
          expect(b.eventListeners, 1,
              reason: 'retirement cancels readiness now');
          held.complete();
          await _eventTurn();
          expect(played, isEmpty);
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 1050));
          expect(b.eventListeners, 1, reason: 'timeout cancels the listener');
          f.clock.tickForTest();
          await _eventTurn();
          expect(b.eventListeners, inInclusiveRange(1, 2));
          held.complete();
          await _eventTurn();
          expect(played, [same(b)]);
          expect(b.eventListeners, 1);
          f.clock.tickForTest();
          await _eventTurn();
          expect(played, [same(b)]);
        }
      } finally {
        if (!held.isCompleted) held.complete();
        await f.close();
      }
    });
  }

  for (final rejectSeek in [false, true]) {
    test(
        'authored late join awaits the B-only Seek (${rejectSeek ? 'rejects' : 'ACKs'})',
        () async {
      final background = <Object>[];
      await _captureDetachedObject403(background, () async {
        final signer = Completer<void>();
        final seek = Completer<void>();
        final seekEntered = Completer<int>();
        final refreshed = Uri.parse('https://example.test/2.mp3?issue=2');
        var calls = 0;
        final f = _AuthoredFixture(
          (ids) async {
            final descriptorsForCall = descriptors(ids);
            if (++calls == 2) {
              await signer.future;
              descriptorsForCall['urls'].single['url'] = refreshed.toString();
            }
            return descriptorsForCall;
          },
          localA: true,
          deferCleanup: false,
          prepareTimeout: const Duration(milliseconds: 20),
          onLoad: (uri) async {
            if (uri.path == '/2.mp3' && !uri.hasQuery) {
              throw StateError('Object HTTP 403');
            }
          },
          beforeSeek: (uri, target) async {
            if (uri != refreshed) return;
            seekEntered.complete(target);
            await seek.future;
            if (rejectSeek) throw StateError('Object HTTP 403');
          },
        );
        final pool = f.engine.pool;
        final statuses = <Map<String, VoiceEventKind>>[];
        final sub = pool.voiceStatusStream.listen(statuses.add);
        try {
          await f.playback
              .playMixPlan([track(1), track(2)], plan(2, starts: [0, 3000]));
          final a = pool.activeVoices['clip-1']! as _ObservedVoice;
          f.transportNow = f.transportNow.add(const Duration(seconds: 4));
          f.clock.tickForTest();
          await _eventTurn();
          final b = pool.activeVoices['clip-2']! as _ObservedVoice;
          expect(calls, 2);
          await Future<void>.delayed(const Duration(milliseconds: 30));
          f.transportNow =
              f.transportNow.add(const Duration(milliseconds: 250));
          signer.complete();
          expect(await seekEntered.future.timeout(const Duration(seconds: 2)),
              1250,
              reason: 'seek uses the live timeline-to-source cursor');
          expect(b.eventListeners, 1,
              reason: 'readiness observer is gone while join owns the seek');
          for (var i = 0; i < 3; i++) {
            f.clock.tickForTest();
            await _eventTurn();
            expect(f.commands('2.mp3'), ['Load', 'Unload', 'Load']);
            expect(b.gain, 0);
            expect(a.isPlaying && a.gain > 0, isTrue);
          }
          seek.complete();
          await _eventTurn();
          expect(pool.activeVoices['clip-2'], same(b));
          expect(b.isPlaying, !rejectSeek);
          expect(statuses.last['clip-2'],
              rejectSeek ? VoiceEventKind.error : VoiceEventKind.ready);
          f.clock.tickForTest();
          await _eventTurn();
          expect(f.commands('2.mp3'),
              ['Load', 'Unload', 'Load', if (!rejectSeek) 'Play']);
          expect(a.isPlaying && a.gain > 0, isTrue);
          expect(background, isEmpty);
        } finally {
          if (!signer.isCompleted) signer.complete();
          if (!seek.isCompleted) seek.complete();
          await sub.cancel();
          await f.close();
        }
      });
    });
  }

  for (final stale in [false, true]) {
    test(
        'authored ruler handles a B-only seek rejection (${stale ? 'superseded' : 'current'})',
        () async {
      final entered = Completer<void>();
      final held = Completer<void>();
      final seeks = <int>[];
      final error = StateError('Object HTTP 403');
      var reject = false;
      final f = _AuthoredFixture(
        (ids) async => descriptors(ids),
        localA: true,
        deferCleanup: false,
        beforeSeek: (uri, target) async {
          if (uri.path != '/2.mp3' || !reject) return;
          seeks.add(target);
          entered.complete();
          await held.future;
          // No processing event: only this native seek rejects.
          throw error;
        },
      );
      try {
        final p = f.playback;
        await p.playMixPlan([track(1), track(2)], plan(2, overlap: true));
        final pool = f.engine.pool;
        final a = pool.activeVoices['clip-1']! as _ObservedVoice;
        final b = pool.activeVoices['clip-2']! as _ObservedVoice;
        final statuses = <Map<String, VoiceEventKind>>[];
        final sub = pool.voiceStatusStream.listen(statuses.add);
        try {
          expect(a.isPlaying && b.isPlaying, isTrue);
          reject = true;
          await p.seekSessionTimeline(p.snapshot, 4000);
          await _eventTurn();
          expect(entered.isCompleted, isTrue);
          expect(seeks, [4000]);
          expect([a.isPlaying, b.isPlaying], [false, false]);
          expect([a.gain, b.gain], [0, 0]);
          if (stale) {
            await p.seekSessionTimeline(p.snapshot, 5000);
            reject = false;
          }
          held.complete();
          await _eventTurn();
          expect(a.isPlaying, isTrue,
              reason: 'healthy A must be restored by the current ruler seek');
          expect(a.gain, greaterThan(0));
          expect(
              statuses.any((s) => s['clip-2'] == VoiceEventKind.error), !stale);
          expect(b.isPlaying, stale);
          expect(f.commands('2.mp3').where((e) => e == 'Play'),
              stale ? ['Play', 'Play'] : ['Play']);
          if (stale) {
            expect(b.seeks.last, 5000);
          } else {
            f.clock.tickForTest();
            await _eventTurn();
            expect(b.isPlaying, isFalse);
            expect(b.gain, 0);
          }
          expect(f.requests.single, [2]);
        } finally {
          await sub.cancel();
        }
      } finally {
        if (!held.isCompleted) held.complete();
        await f.close();
      }
    });
  }

  test('explicit Play retries loaded B only after fresh Seek ACK', () async {
    final entered = Completer<void>();
    final held = Completer<void>();
    var rejectPlay = true;
    var holdSeek = false;
    final acknowledged = <int>[];
    final f = _AuthoredFixture(
      (ids) async => descriptors(ids),
      localA: true,
      deferCleanup: false,
      beforePlay: (uri) async {
        if (uri.path == '/2.mp3' && rejectPlay) {
          rejectPlay = false;
          throw StateError('Play rejected without a processing event');
        }
      },
      beforeSeek: (uri, target) async {
        if (uri.path == '/2.mp3' && holdSeek && !entered.isCompleted) {
          entered.complete();
          await held.future;
          acknowledged.add(target);
        }
      },
    );
    final statuses = <Map<String, VoiceEventKind>>[];
    final sub = f.engine.pool.voiceStatusStream.listen(statuses.add);
    try {
      final p = f.playback;
      await p.playMixPlan([track(1), track(2)], plan(2, overlap: true));
      await _eventTurn();
      final b = f.engine.pool.activeVoices['clip-2']!;
      expect(b.isLoaded && b.isReady, isTrue);
      expect(b.isPlaying, isFalse);
      expect(statuses.last['clip-2'], VoiceEventKind.error);
      for (var i = 0; i < 3; i++) {
        f.transportNow = f.transportNow.add(const Duration(milliseconds: 50));
        f.clock.tickForTest();
        await _eventTurn();
        expect(f.commands('2.mp3'), ['Load', 'Play']);
      }
      await p.pause();
      holdSeek = true;
      final retry = p.play();
      await _eventTurn();
      expect(entered.isCompleted, isTrue);
      expect(acknowledged, isEmpty);
      expect(statuses.last['clip-2'], VoiceEventKind.error);
      expect(f.commands('2.mp3'), ['Load', 'Play']);
      held.complete();
      await retry;
      await _eventTurn();
      expect(acknowledged, [150]);
      expect(f.engine.pool.activeVoices['clip-2'], same(b));
      expect(statuses.last['clip-2'], VoiceEventKind.ready);
      expect(b.isPlaying, isTrue);
      f.clock.tickForTest();
      await _eventTurn();
      expect(f.commands('2.mp3'), ['Load', 'Play', 'Play']);
    } finally {
      if (!held.isCompleted) held.complete();
      await sub.cancel();
      await f.close();
    }
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  test('late preview resume must not start the restored paused queue',
      () async {
    final held = Completer<Map<String, dynamic>>();
    addTearDown(() {
      if (!held.isCompleted) held.complete(descriptors([1, 2]));
    });
    final entered = Completer<List<int>>();
    int calls = 0;
    final p = owner((ids) async {
      calls++;
      if (calls == 3) {
        entered.complete(ids);
        return held.future;
      }
      return descriptors(ids, soon: calls == 2);
    });
    await p.playQueue([track(9)]);
    await p.pause();
    await p.previewMixSeam([track(1), track(2)], plan(2), seamIndex: 0);
    await p.pause();
    final stale = p.play();
    final requested = await entered.future.timeout(const Duration(seconds: 2));
    expect(requested, contains(1));
    await p.endMixSeamPreview();
    expect(p.queue.single.id, '9');
    expect(p.snapshot.playing, isFalse);
    held.complete(descriptors(requested));
    await stale;
    await Future<void>.delayed(Duration.zero);
    expect(p.queue.single.id, '9');
    expect(p.snapshot.playing, isFalse,
        reason: 'old Play must not start the restored paused queue');
  });
  test('resume retries rejected URLs for overlapping noncurrent clips',
      () async {
    var reject = false;
    final requests = <List<int>>[];
    final p = owner((ids) async {
      requests.add(ids);
      final response = descriptors(ids);
      if (requests.length > 1) {
        for (final row in response['urls']) {
          row['url'] = '${row['url']}?renewed=1';
        }
      }
      return response;
    }, voiceFactory: () => _RejectingSeekVoice(() => reject));
    await p.playMixPlan([track(1), track(2)], plan(2, overlap: true));
    await p.pause();
    expect(p.currentItem?.id, '1');
    await p.seekSessionTimeline(p.snapshot, 3200);
    final sessionId = p.snapshot.sessionId;
    final order = p.snapshot.cues.map((cue) => cue.queueItemId).toList();
    reject = true;

    await p.play();

    expect(p.snapshot.playing, isTrue);
    expect(p.snapshot.sessionId, sessionId);
    expect(p.snapshot.cues.map((cue) => cue.queueItemId), order);
    expect(p.snapshot.globalPosition.inMilliseconds, 3200);
    expect(requests, [
      [1, 2],
      [2]
    ]);
  });
  test(
      'paused opening clip can resume when separately requested later track is unavailable',
      () async {
    int calls = 0;
    final p = owner((ids) async {
      calls++;
      if (calls == 1) {
        return {
          'urls': [
            ...descriptors([1])['urls'],
            ...descriptors([2], soon: true)['urls']
          ],
          'unavailable': []
        };
      }
      expect(ids, [2]);
      return {
        'urls': [],
        'unavailable': [
          {'trackId': 2, 'code': 'AUDIO_UNAVAILABLE', 'message': 'file removed'}
        ]
      };
    });
    await p.playMixPlan([track(1), track(2)], plan(2));
    await p.pause();
    expect(p.currentItem?.id, '1');
    await p.play();
    expect(p.snapshot.playing, isTrue);
  });
  test('out-of-order completion keeps current row on the still-sounding clip',
      () async {
    SharedPreferences.setMockInitialValues({});
    var now = DateTime.utc(2026);
    final c = DefaultTimelineClock(
        now: () => now, uiTickInterval: const Duration(hours: 1));
    final e = PlaybackEngine.withClock(
        clock: c, voiceFactory: () => FakeVoice('voice'));
    final p = PlaybackState(e,
        signedAudioUrlService: SignedAudioUrlService.withRequester(
            (body) async =>
                descriptors((body['trackIds'] as List).cast<int>())));
    addTearDown(() => _closePlayback(p, e, c));
    final mix = MixPlan(
        id: 'nonlinear',
        schemaVersion: 1,
        name: 'nonlinear',
        clips: [
          for (final (id, start, end) in [
            (1, 0, 2000),
            (2, 0, 1000),
            (3, 0, 10000)
          ])
            MixPlanClip(
                clipId: 'clip-$id',
                queueItemId: 'queue-$id',
                trackId: '$id',
                sourceStartMs: 0,
                sourceEndMs: end,
                timelineStartMs: start),
        ],
        summary: const MixPlanSummary(
            clipCount: 3, trackIds: ['1', '2', '3'], durationMs: 10000),
        version: 1,
        createdAt: now,
        updatedAt: now);
    await p.playMixPlan([track(1), track(2), track(3)], mix);
    for (final ms in [1100, 1100, 300]) {
      now = now.add(Duration(milliseconds: ms));
      c.tickForTest();
      for (var i = 0; i < 3; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    expect(
        e.model.activeClipsAt(e.positionMs).map((clip) => clip.trackId), ['3']);
    expect(p.currentItem?.id, '3');
  });
  test('a saved mix plays around a clip with missing stored audio', () async {
    final voices = <FakeVoice>[];
    final p = owner((ids) async {
      return {
        ...descriptors(ids.where((id) => id != 2).toList()),
        'unavailable': [
          if (ids.contains(2))
            {
              'trackId': 2,
              'code': 'artifact_missing',
              'message': 'stored audio object is unavailable',
            },
        ],
      };
    }, voiceFactory: () {
      final voice = FakeVoice('voice');
      voices.add(voice);
      return voice;
    });

    await p.playMixPlan([track(1), track(2), track(3)], plan(3));
    expect(p.snapshot.playing, isTrue);
    expect(voices.where((voice) => voice.isPlaying).single.loads.last.path,
        '/1.mp3');
    expect(p.snapshot.cues, hasLength(3));

    await p.seekSessionTimeline(p.snapshot, 15000);
    expect(p.snapshot.globalPosition.inMilliseconds, 15000);
    for (var i = 0; i < 20 && voices.any((voice) => voice.isPlaying); i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(p.snapshot.playing, isTrue);
    expect(voices.any((voice) => voice.isPlaying), isFalse);

    await p.seekSessionTimeline(p.snapshot, 22000);
    for (var i = 0; i < 20 && voices.every((voice) => !voice.isPlaying); i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(voices.where((voice) => voice.isPlaying).single.loads.last.path,
        '/3.mp3');
  });

  test('resuming in an arrangement gap needs no future media link', () async {
    final requests = <List<int>>[];
    final p = owner((ids) async {
      requests.add(ids);
      if (requests.length == 1) {
        return {
          'urls': [
            ...descriptors([1])['urls'],
            ...descriptors([2], soon: true)['urls'],
          ],
        };
      }
      return {
        'urls': [],
        'unavailable': [
          {'trackId': 2, 'code': 'artifact_missing', 'message': 'file removed'},
        ],
      };
    });
    final original = plan(2);
    final mix = MixPlan(
        id: original.id,
        schemaVersion: 1,
        name: original.name,
        clips: [
          original.clips[1].withTimelineStartMs(20000),
          original.clips[0]
        ],
        summary: const MixPlanSummary(
            clipCount: 2, trackIds: ['2', '1'], durationMs: 30000),
        version: 1,
        createdAt: original.createdAt,
        updatedAt: original.updatedAt);
    await p.playMixPlan([track(2), track(1)], mix, startIndex: 1);
    await p.pause();
    await p.seekSessionTimeline(p.snapshot, 15000);

    await p.play();

    expect(p.snapshot.playing, isTrue);
    expect(p.snapshot.globalPosition.inMilliseconds, 15000);
    expect(requests, [
      [2, 1]
    ]);
  });

  test('natural handoff renews an expired later URL without explicit Play',
      () async {
    SharedPreferences.setMockInitialValues({});
    var now = DateTime.now();
    final initialExpiry = now.add(const Duration(minutes: 5));
    final requests = <List<int>>[];
    final attempted = <Uri>[];
    final c = DefaultTimelineClock(
        now: () => now, uiTickInterval: const Duration(hours: 1));
    final signer = SignedAudioUrlService.withRequester((body) async {
      final ids = (body['trackIds'] as List).cast<int>();
      requests.add(ids);
      final issued = descriptors(ids);
      for (final row in issued['urls']) {
        if (requests.length == 1) {
          row['expiresAt'] = initialExpiry.toIso8601String();
        } else {
          row['url'] = '${row['url']}?renewed=1';
        }
      }
      return issued;
    });
    final e = PlaybackEngine.withClock(
        clock: c,
        voiceFactory: () =>
            _ExpiringVoice(() => !now.isBefore(initialExpiry), attempted),
        resolver: DirectEngineAudioSourceResolver(
          signedAudioUrlService: signer,
          now: () => now,
        ));
    final p = PlaybackState(e, signedAudioUrlService: signer);
    addTearDown(() => _closePlayback(p, e, c));
    final mix = MixPlan(
        id: 'long',
        schemaVersion: 1,
        name: 'long',
        clips: [
          MixPlanClip(
              clipId: 'clip-1',
              queueItemId: 'queue-1',
              trackId: '1',
              sourceStartMs: 0,
              sourceEndMs: 310000,
              timelineStartMs: 0),
          MixPlanClip(
              clipId: 'clip-2',
              queueItemId: 'queue-2',
              trackId: '2',
              sourceStartMs: 0,
              sourceEndMs: 10000,
              timelineStartMs: 310000),
        ],
        summary: const MixPlanSummary(
            clipCount: 2, trackIds: ['1', '2'], durationMs: 320000),
        version: 1,
        createdAt: now,
        updatedAt: now);
    await p.playMixPlan([
      {...track(1), 'duration': 310},
      track(2)
    ], mix);
    expect(attempted.map((uri) => uri.path), contains('/1.mp3'));
    now = now.add(const Duration(milliseconds: 310500));
    c.tickForTest();
    for (var i = 0;
        i < 20 && e.pool.activeVoices['clip-2']?.isPlaying != true;
        i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(requests, [
      [1, 2],
      [2]
    ]);
    expect(attempted.last, Uri.parse('https://example.test/2.mp3?renewed=1'));
    expect(e.pool.activeVoices['clip-2']?.isPlaying, isTrue);
  });
  for (final failCandidate in [false, true]) {
    test('selected B renewal ${failCandidate ? 'refusal' : 'commit'} keeps A',
        () async {
      var rejectOldSeek = false;
      final rejectedCandidate = Exception('HTTP Status Error: 403');
      final candidate = Uri.parse('https://example.test/2.mp3?new=1');
      final unloadedCandidate = Completer<void>();
      var issued = 0;
      final f = _AuthoredFixture(
          (ids) async {
            final response = descriptors(ids);
            if (++issued == 2) {
              response['urls'].single['url'] =
                  'https://example.test/2.mp3?new=1';
            }
            return response;
          },
          localA: true,
          onSeek: (uri) {
            if (rejectOldSeek && uri.path == '/2.mp3' && !uri.hasQuery) {
              throw Exception('HTTP Status Error: 403');
            }
          },
          onLoad: (uri) async {
            if (failCandidate && uri == candidate) throw rejectedCandidate;
          },
          onUnload: (uri) {
            if (uri == candidate && !unloadedCandidate.isCompleted) {
              unloadedCandidate.complete();
            }
          });
      final p = f.playback;
      await p.playMixPlan(
          [track(1), track(2), track(3)], plan(3, starts: [0, 3000, 13000]));
      await p.pause();
      await f.seek(4000);
      expect(f.engine.pool.activeVoices['clip-2']?.isReady, isTrue);
      final a = f.engine.pool.activeVoices['clip-1'];
      expect(a?.isReady, isTrue);
      expect(f.commands('1.mp3').where((c) => c == 'Load'), ['Load']);
      final before = p.snapshot;
      final model = f.engine.model;
      final aCommands = f.commands('1.mp3');
      rejectOldSeek = true;

      if (failCandidate) {
        await expectLater(p.play(), throwsA(same(rejectedCandidate)));
        await unloadedCandidate.future.timeout(const Duration(seconds: 2));
      } else {
        await p.play();
      }
      expect(f.requests, [
        [2, 3],
        [2]
      ]);
      expect(f.engine.pool.activeVoices['clip-1'], same(a));
      expect(a?.isReady, isTrue);
      expect(f.commands('1.mp3'), [...aCommands, if (!failCandidate) 'Play']);
      expect(p.snapshot.playing, !failCandidate);
      expect(p.snapshot.globalPosition, before.globalPosition);
      expect(p.snapshot.sessionId, before.sessionId);
      expect(p.snapshot.cues.map((cue) => cue.queueItemId),
          before.cues.map((cue) => cue.queueItemId));
      if (failCandidate) {
        expect(f.engine.model, same(model));
        expect(f.engine.pool.model, same(model));
        expect(p.snapshot.cues, same(before.cues));
        expect(f.log.where((e) => e.$2 == candidate).map((e) => e.$1),
            ['Load', 'Unload']);
      } else {
        expect(f.log.where((e) => e.$2 == candidate).map((e) => e.$1),
            ['Load', 'Play']);
        await f.seek(13500);
        expect(f.commands('3.mp3'), ['Load', 'Play']);
      }
    });
  }

  for (final holdLoad in [false, true]) {
    test('new seek fences B with old ${holdLoad ? 'Load' : 'signer'} held',
        () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final expiry = DateTime.now().add(const Duration(minutes: 5));
      var issued = 0;
      final f = _AuthoredFixture(
          (ids) async {
            final request = ++issued;
            if (request == 2 && !holdLoad) {
              entered.complete();
              await release.future;
            }
            final response = descriptors(ids);
            for (final row in response['urls']) {
              if (request == 1) {
                row['expiresAt'] = expiry.toIso8601String();
              } else {
                row['url'] = '${row['url']}?issue=$request';
              }
            }
            return response;
          },
          localA: true,
          onLoad: (uri) async {
            if (holdLoad && uri.query == 'issue=2') {
              entered.complete();
              await release.future;
            }
          });
      final p = f.playback;
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await p.playMixPlan([track(1), track(2)], plan(2, starts: [0, 3000]));
      final canonicalB = p.queue[1];
      f.clientNow = expiry.add(const Duration(seconds: 1));
      await p.seekSessionTimeline(p.snapshot, 4000);
      await entered.future.timeout(const Duration(seconds: 2));
      await p.seekSessionTimeline(p.snapshot, 1000);
      expect(f.clock.positionMs, 1000);
      release.complete();
      await f.settle();

      expect(f.commands('2.mp3'), holdLoad ? ['Load', 'Unload'] : isEmpty);
      expect(f.engine.pool.activeVoices['clip-1']?.isPlaying, isTrue);
      expect(p.snapshot.playing, isTrue);
      expect(p.queue[1], same(canonicalB));
      await f.seek(4000);
      expect(f.requests, [
        [2],
        [2],
        [2]
      ]);
      expect(f.log.where((e) => e.$2.query == 'issue=3').map((e) => e.$1),
          ['Load', 'Play']);
      expect(p.queue[1], same(canonicalB));
    });
  }

  for (final refuse in [false, true]) {
    test(
      refuse
          ? 'passive authored refusal blocks repeat ticks during exact unload'
          : 'passive authored refresh stays on one voice across repeat ticks',
      () async {
        final held = Completer<void>();
        final entered = Completer<void>();
        final unloaded = Completer<void>();
        final firstBPlay = Completer<_ObservedVoice>();
        final refreshed = Uri.parse('https://example.test/2.mp3?issue=2');
        var issued = 0;
        final f = _AuthoredFixture(
          (ids) async {
            final issue = ++issued;
            if (!refuse && issue == 2) {
              entered.complete();
              await held.future;
            }
            final response = descriptors(ids);
            if (issue > 1) {
              response['urls'].single['url'] =
                  'https://example.test/2.mp3?issue=$issue';
            }
            return response;
          },
          localA: true,
          prepareTimeout: const Duration(milliseconds: 20),
          deferCleanup: false,
          onLoad: (uri) async {
            if (uri.path == '/2.mp3' &&
                (!uri.hasQuery || refuse && uri == refreshed)) {
              throw Exception('HTTP Status Error: 403');
            }
          },
          onPlayed: (voice, uri) {
            if (uri == refreshed && !firstBPlay.isCompleted) {
              firstBPlay.complete(voice);
            }
          },
          beforeUnload: (uri) async {
            if (refuse && uri == refreshed && !entered.isCompleted) {
              entered.complete();
              await held.future;
            }
          },
          onUnload: (uri) {
            if (uri == refreshed && !unloaded.isCompleted) unloaded.complete();
          },
        );
        try {
          final p = f.playback;
          await p.playMixPlan([
            track(1),
            track(2),
            track(3),
          ], plan(3, starts: [0, 3000, 0]));
          final pool = f.engine.pool;
          final a = pool.activeVoices['clip-1'];
          final c = pool.activeVoices['clip-3'];
          final aCommands = f.commands('1.mp3');
          final cCommands = f.commands('3.mp3');
          expect(a?.isPlaying, isTrue);
          expect(c?.isPlaying, isTrue);
          final canonicalB = p.queue.singleWhere((item) => item.id == '2');
          expect(f.requests.single, unorderedEquals([2, 3]));
          final model = pool.model;

          f.transportNow = f.transportNow.add(const Duration(seconds: 4));
          f.clock.tickForTest();
          await entered.future.timeout(const Duration(seconds: 2));
          final b = pool.activeVoices['clip-2'];
          expect(b, refuse ? isNull : isNotNull);
          for (var tick = 0; tick < 2; tick++) {
            await f.tickAndSettle(100);
            expect(f.clock.positionMs, 4100 + 100 * tick);
            expect(f.requests.skip(1), [
              [2],
            ]);
            expect(pool.activeVoices['clip-2'], same(b));
            expect(
              f.commands('2.mp3'),
              refuse
                  ? ['Load', 'Unload', 'Load', 'Unload']
                  : ['Load', 'Unload'],
            );
          }
          expect(pool.activeVoices['clip-1'], same(a));
          expect(pool.activeVoices['clip-3'], same(c));
          expect(f.commands('1.mp3'), aCommands);
          expect(f.commands('3.mp3'), cCommands);
          expect(a?.isPlaying, isTrue);
          expect(c?.isPlaying, isTrue);
          expect(f.clock.isPlaying, isTrue);
          expect(
            p.queue.singleWhere((item) => item.id == '2'),
            same(canonicalB),
          );
          expect(pool.model, same(model));

          if (refuse) {
            expect(unloaded.isCompleted, isFalse);
            held.complete();
            await unloaded.future.timeout(const Duration(seconds: 2));
            await f.tickAndSettle(100);
            expect(f.requests.skip(1), [
              [2],
            ]);
            expect(pool.activeVoices['clip-2'], isNull);
            await f.seek(5000).timeout(const Duration(seconds: 2));
            expect(f.requests.skip(1), [
              [2],
              [2],
            ]);
            expect(
              f.log
                  .where((entry) => entry.$2.query == 'issue=3')
                  .map((e) => e.$1),
              ['Load', 'Play'],
            );
            expect(pool.activeVoices['clip-2']?.isPlaying, isTrue);
          } else {
            final ready = pool.voiceStatusStream.firstWhere(
              (status) => status['clip-2'] == VoiceEventKind.ready,
            );
            // Let prior late-join grace expire so the following real clock
            // publication is necessary. A test-only sync cannot stand in.
            await Future<void>.delayed(const Duration(milliseconds: 1050));
            held.complete();
            await ready.timeout(const Duration(seconds: 2));
            expect(firstBPlay.isCompleted, isFalse);
            f.transportNow =
                f.transportNow.add(const Duration(milliseconds: 100));
            f.clock.tickForTest();
            expect(await firstBPlay.future.timeout(const Duration(seconds: 2)),
                same(b));
            expect(f.requests.skip(1), [
              [2],
            ]);
            expect(pool.activeVoices['clip-2'], same(b));
            expect(b?.isPlaying, isTrue);
            expect(
              f.log.where((entry) => entry.$2 == refreshed).map((e) => e.$1),
              ['Load', 'Play'],
            );
            expect(f.commands('1.mp3'), aCommands);
            expect(f.commands('3.mp3'), cCommands);
          }
        } finally {
          if (!held.isCompleted) held.complete();
          await f.close();
        }
      },
    );
  }

  for (final result in [
    'recovers',
    'exhausts',
    'rejects different rendition',
  ]) {
    test('passive object 403 under skew: $result', () {
      final backgroundRejections = <Object>[];
      return _captureDetachedObject403(backgroundRejections, () async {
        final rejectRefreshed = result == 'exhausts';
        final wrongObject = result == 'rejects different rendition';
        final failed = rejectRefreshed || wrongObject;
        final objectExpiry = DateTime.utc(2026, 1, 1, 0, 0, 5);
        final served = <(String, int)>[];
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final client = HttpOverrides.runWithHttpOverrides(
          HttpClient.new,
          _LoopbackHttp(),
        );
        _AuthoredFixture? fixture;
        try {
          final base = 'http://127.0.0.1:${server.port}';
          var objectNow = objectExpiry.subtract(const Duration(seconds: 1));
          server.listen((request) async {
            final uri = request.uri;
            final rejects = uri.path == '/2.mp3' &&
                !objectNow.isBefore(objectExpiry) &&
                (!uri.hasQuery || rejectRefreshed);
            final status = rejects ? HttpStatus.forbidden : HttpStatus.ok;
            served.add((uri.toString(), status));
            request.response.statusCode = status;
            request.response.write(rejects ? 'AccessDenied' : 'fixture audio');
            await request.response.close();
          });
          var issued = 0;
          final firstBPlay = Completer<_ObservedVoice>();
          final f = fixture = _AuthoredFixture(
            (ids) async {
              final call = ++issued;
              final response = descriptors(ids);
              for (final row in response['urls']) {
                row['url'] =
                    '$base/${row['trackId']}.mp3${call == 1 ? '' : '?new=1'}';
                row['etag'] =
                    call > 1 && wrongObject ? 'other-bytes' : 'admitted-bytes';
              }
              return response;
            },
            localA: true,
            deferCleanup: false,
            onPlayed: (voice, uri) {
              if (uri.path == '/2.mp3' &&
                  uri.query == 'new=1' &&
                  !firstBPlay.isCompleted) {
                firstBPlay.complete(voice);
              }
            },
            onLoad: (uri) async {
              if (uri.isScheme('file')) return;
              final response = await (await client.getUrl(uri)).close();
              await response.drain<void>();
              if (response.statusCode != HttpStatus.ok) {
                throw StateError('Object HTTP ${response.statusCode}');
              }
            },
          );
          final p = f.playback;
          await p.playMixPlan([track(1), track(2)], plan(2, starts: [0, 3000]));
          final canonicalB = p.queue[1];
          expect(
            DateTime.parse(
              canonicalB.extras!['expiresAt'] as String,
            ).isAfter(f.clientNow),
            isTrue,
          );
          objectNow = objectExpiry.add(const Duration(seconds: 1));
          // Go beyond the crossover so B is the selected, unstarted row
          // while A still has active demand and keeps playing.
          f.transportNow = f.transportNow.add(const Duration(seconds: 8));
          final terminal = f.engine.pool.voiceStatusStream.firstWhere(
            (status) =>
                status['clip-2'] == VoiceEventKind.error ||
                status['clip-2'] == VoiceEventKind.ready,
          );
          expect(f.commands('2.mp3').where((c) => c == 'Play'), isEmpty);
          f.clock.tickForTest();
          final status = await terminal.timeout(const Duration(seconds: 2));
          // Allow the scheduler's next clock publication to pick up Ready,
          // without a test-issued VoicePool.syncAt that could start B itself.
          final nextTick = f.clock.voiceSyncPositionMsStream.first;
          f.clock.tickForTest();
          expect(await nextTick.timeout(const Duration(seconds: 2)),
              f.clock.positionMs);
          if (failed) {
            await _eventTurn();
            expect(firstBPlay.isCompleted, isFalse);
          } else {
            final b = await firstBPlay.future.timeout(
                const Duration(seconds: 2),
                onTimeout: () => throw StateError(
                    'Clock did not start the renewed B source'));
            expect(f.engine.pool.activeVoices['clip-2'], same(b));
            expect(b.isPlaying, isTrue);
            await _eventTurn();
          }
          expect(served, [
            ('/2.mp3', 403),
            if (!wrongObject) ('/2.mp3?new=1', rejectRefreshed ? 403 : 200),
          ]);
          expect(f.requests, [
            [2],
            [2],
          ]);
          expect(
            status['clip-2'],
            failed ? VoiceEventKind.error : VoiceEventKind.ready,
          );
          expect(
            f.commands('2.mp3').where((c) => c == 'Play'),
            failed ? isEmpty : ['Play'],
          );
          expect(backgroundRejections, isEmpty);
          expect(f.engine.pool.activeVoices['clip-1']?.isPlaying, isTrue);
          expect(p.snapshot.playing, isTrue);
          expect(p.queue[1], same(canonicalB));
          expect(p.snapshot.currentCueId, 'clip-2',
              reason: 'clock=${f.clock.positionMs}, '
                  'projected=${p.snapshot.globalPosition}, '
                  'dominant=${f.engine.model.dominantClipAt(f.clock.positionMs)?.id}, '
                  'index=${p.snapshot.currentQueueIndex}');
          expect(p.snapshot.processingState, ProcessingState.ready,
              reason: 'an exhausted renewal is not a pending cue start');
          expect(
              songRowPresentationFor(p.snapshot, trackId: '2'),
              failed
                  ? SongRowPresentation.selected
                  : SongRowPresentation.playing,
              reason: 'peer playback does not start the refused selected cue');
        } finally {
          client.close(force: true);
          try {
            await server.close(force: true);
          } finally {
            await fixture?.close();
          }
        }
      });
    });
  }

  test('valid 51-clip arrangement fits playback URL request limit', () async {
    final requests = <int>[];
    final p = owner((ids) async {
      requests.add(ids.length);
      if (ids.length > 50) {
        throw const SignedAudioUrlException(
            code: 'INVALID_REQUEST', message: 'too many track IDs requested');
      }
      return descriptors(ids);
    });
    await p.playMixPlan([for (var i = 1; i <= 51; i++) track(i)], plan(51));
    expect(requests, [50, 1]);
    expect(p.queue.length, 51);
  });
}
