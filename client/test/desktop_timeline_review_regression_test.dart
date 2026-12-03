import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/engine_audio_source_resolver.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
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
  addTearDown(() async {
    p.dispose();
    await c.dispose();
  });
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
      throw StateError('403 from noncurrent overlapping clip');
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
    this.log,
  ) : super('voice');

  final Future<void> Function(Uri)? onLoad;
  final void Function(Uri)? onSeek;
  final Future<void> Function(Uri)? beforeUnload;
  final void Function(Uri)? onUnload;
  final List<(String, Uri)> log;
  Uri? source;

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
    await super.seekLocal(localPositionMs);
  }

  @override
  Future<void> play() async {
    log.add(('Play', source!));
    await super.play();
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

class _AuthoredFixture {
  _AuthoredFixture(
    Future<Map<String, dynamic>> Function(List<int>) request, {
    bool localA = false,
    Future<void> Function(Uri)? onLoad,
    void Function(Uri)? onSeek,
    Future<void> Function(Uri)? beforeUnload,
    void Function(Uri)? onUnload,
    Duration? prepareTimeout,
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
    final resolver = DirectEngineAudioSourceResolver(
      signedAudioUrlService: signer,
      now: () => clientNow,
    );
    FakeVoice makeVoice() =>
        _ObservedVoice(onLoad, onSeek, beforeUnload, onUnload, log);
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
            ),
          );
    playback = PlaybackState(
      engine,
      signedAudioUrlService: signer,
      localResolver: localA ? _DownloadedA() : null,
    );
    if (deferCleanup) addTearDown(close);
  }

  Future<void> close() async {
    await clock.pause();
    playback.dispose();
    try {
      await engine.dispose();
    } finally {
      await clock.dispose();
    }
  }

  DateTime transportNow = DateTime.utc(2026);
  DateTime clientNow = DateTime.now();
  late final DefaultTimelineClock clock;
  late final PlaybackEngine engine;
  late final PlaybackState playback;
  late final SignedAudioUrlService signer;
  final requests = <List<int>>[];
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

void main() {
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
    addTearDown(() async {
      p.dispose();
      await c.dispose();
    });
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
    addTearDown(() async {
      p.dispose();
      await c.dispose();
    });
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
      final rejectedCandidate = StateError('403 for the renewed B');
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
              throw StateError('403 seeking B');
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
              throw StateError('403 for authored B');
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
            held.complete();
            await ready.timeout(const Duration(seconds: 2));
            await f.tickAndSettle(100);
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
          f.transportNow = f.transportNow.add(const Duration(seconds: 4));
          final terminal = f.engine.pool.voiceStatusStream.firstWhere(
            (status) =>
                status['clip-2'] == VoiceEventKind.error ||
                status['clip-2'] == VoiceEventKind.ready,
          );
          f.clock.tickForTest();
          final status = await terminal.timeout(const Duration(seconds: 2));
          try {
            await f.settle();
            f.clock.tickForTest();
            await f.settle();
          } on StateError catch (error) {
            if (error.message != 'Object HTTP 403') rethrow;
            backgroundRejections.add(error);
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
