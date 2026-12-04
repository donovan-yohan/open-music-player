import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/engine_audio_source_resolver.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/models/mix_plan.dart';
import 'package:open_music_player/models/timeline_clip.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire, client, reply;
import 'support/fake_voice.dart';

const _deadline = Duration(seconds: 3);

class _Voice extends FakeVoice {
  _Voice(this.log, this.seekFailure, this.beforeLoad) : super('recorded');
  final List<(String, Uri)> log;
  final Object? Function() seekFailure;
  final Future<void> Function(Uri) beforeLoad;
  Uri? _source;

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    _source = source;
    log.add(('load', source));
    await beforeLoad(source);
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> seekLocal(int localPositionMs) async {
    final error = seekFailure();
    if (_source?.path == '/2.mp3' &&
        _source?.query == 'sig=initial' &&
        error != null) {
      throw error;
    }
    await super.seekLocal(localPositionMs);
  }

  @override
  Future<void> release() async {
    final source = _source!;
    await super.release();
    log.add(('unloaded', source));
    _source = null;
  }

  @override
  Future<void> play() async {
    await super.play();
    log.add(('played', _source!));
  }
}

class _Fixture {
  _Fixture({Set<int> due = const {2}}) {
    SharedPreferences.setMockInitialValues({});
    wire = Wire((request) async {
      expect(request.path, '/playback/urls');
      expect(request.headers['Authorization'], 'Bearer old');
      final ids = (request.data as Map)['trackIds'] as List<int>;
      requests.add(List.of(ids));
      if (requests.length == 1) {
        return startup ??
            reply(_response(
                [for (final id in ids) _grant(id, due: due.contains(id))]));
      }
      return renewal(ids);
    });
    final signer = SignedAudioUrlService(client(storage, wire));
    clock = DefaultTimelineClock(
        now: () => DateTime.utc(2026),
        uiTickInterval: const Duration(hours: 1));
    engine = PlaybackEngine.withClock(
      clock: clock,
      resolver: DirectEngineAudioSourceResolver(signedAudioUrlService: signer),
      voiceFactory: () => _Voice(log, () => seekFailure, (source) async {
        await beforeLoad?.call(source);
      }),
    );
    playback = PlaybackState(engine, signedAudioUrlService: signer);
    addTearDown(() async {
      await clock.pause();
      playback.dispose();
      try {
        await engine.dispose();
      } finally {
        await clock.dispose();
      }
    });
  }

  final storage = SecureStorage(tokenStorage: MemoryTokens());
  final requests = <List<int>>[];
  final log = <(String, Uri)>[];
  late final Wire wire;
  late final DefaultTimelineClock clock;
  late final PlaybackEngine engine;
  late final PlaybackState playback;
  Object? seekFailure;
  Future<void> Function(Uri)? beforeLoad;
  ResponseBody? startup;
  FutureOr<ResponseBody> Function(List<int>) renewal = (ids) =>
      reply(_response([for (final id in ids) _grant(id, fresh: true)]));

  Future<void> start() => playback.playMixPlan([
        for (final id in [1, 2])
          {'id': id, 'title': 'Track $id', 'duration': 10},
      ], _mix);

  Future<void> park() async {
    await start();
    await playback.pause();
    await playback.seekSessionTimeline(playback.snapshot, 3400);
    await engine.pool.syncAt(3400);
    expect(engine.activeClips.map((clip) => clip.trackId),
        unorderedEquals(['1', '2']));
    expect(playback.snapshot.globalPosition.inMilliseconds, 3400);
    log.clear();
  }

  List<Object> get geometry => [
        playback.snapshot.sessionId,
        engine.model.durationMs,
        engine.model.clips
            .map((clip) => (clip.id, clip.queueItemId, clip.placement))
            .toList(),
      ];
}

final _mix = MixPlan(
  id: 'authored-resume',
  schemaVersion: 1,
  name: 'Resume',
  clips: [
    for (final id in [1, 2])
      MixPlanClip(
        clipId: 'clip-$id',
        queueItemId: 'item-$id',
        trackId: '$id',
        sourceStartMs: id * 100,
        sourceEndMs: 10000 - id * 100,
        timelineStartMs: (id - 1) * 1200,
      ),
  ],
  summary: const MixPlanSummary(
      clipCount: 2, trackIds: ['1', '2'], durationMs: 10800),
  version: 1,
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
);

Map<String, Object> _grant(int id,
        {bool due = false, bool fresh = false, String? path, String? etag}) =>
    {
      'trackId': id,
      'url':
          'https://objects.test${path ?? '/$id.mp3'}?sig=${fresh ? 'fresh' : 'initial'}',
      'expiresAt': DateTime.now()
          .add(Duration(seconds: due ? 40 : 1200))
          .toIso8601String(),
      'etag': etag ?? 'same-tag',
      'sizeBytes': 900,
      'sourceRevision': List.filled(64, 'a').join(),
    };

Map<String, Object> _response(List<Map<String, Object>> urls,
        {List<Object> unavailable = const []}) =>
    {'urls': urls, 'unavailable': unavailable};

Map<String, Object> _missing(int id) =>
    {'trackId': id, 'code': 'artifact_missing'};

class _SilentTrialResolver implements EngineAudioSourceResolver {
  _SilentTrialResolver(this.resolveClip);
  final ResolvedAudioSource Function(MixClip) resolveClip;

  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) async => resolveClip(clip);

  @override
  Future<void> warm(
    String audioSourceRef, {
    required Set<String> protect,
  }) async {}
}

class _SilentTrialVoice extends FakeVoice {
  _SilentTrialVoice(this.fixture, super.debugId);
  final _SilentTrial fixture;
  int unloads = 0;
  Uri? source;

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    this.source = source;
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> release() async {
    unloads++;
    await fixture.beforeUnload?.call(this);
    await super.release();
    source = null;
  }
}

class _SilentTrial {
  _SilentTrial() {
    pool = VoicePool(
      clock: clock,
      maxVoices: 2,
      warmSpareVoices: 0,
      voiceFactory: () => _SilentTrialVoice(this, 'slot-${slots++}'),
      resolver: _SilentTrialResolver((clip) {
        resolutions.add(clip);
        return ResolvedAudioSource.local(
          Uri.parse(clip.audioSourceRef),
          onRelease: () async {
            await beforeLeaseRelease?.call(clip);
            released.add(clip);
          },
        );
      }),
    );
    addTearDown(() async {
      await pool.dispose();
      await clock.dispose();
    });
  }

  final clock = DefaultTimelineClock(now: () => DateTime.utc(2026));
  late final VoicePool pool;
  int slots = 0;
  final resolutions = <MixClip>[];
  final released = <MixClip>[];
  Future<void> Function(_SilentTrialVoice)? beforeUnload;
  Future<void> Function(MixClip)? beforeLeaseRelease;
  late final a = _trialClip('A', 0, 8000);
  late final b = _trialClip('B', 1200, 2800);
  late final c = _trialClip('C', 4500, 4500);
  late final incumbent = _trialModel([a, b, c]);
  late final missing = _silentReplacement(b);
  late final candidate = _trialModel([a, missing, c]);

  Future<void> park([int positionMs = 1200]) async {
    await pool.loadMix(incumbent);
    await clock.seek(positionMs);
    await pool.start();
  }

  _SilentTrialVoice voice(String cueId) =>
      pool.activeVoices[cueId]! as _SilentTrialVoice;

  Future<bool> prepare(
    bool Function() commit, {
    TimelineModel? model,
  }) =>
      pool.prepareSourceRenewal(
        model ?? candidate,
        clock.positionMs,
        cueId: 'A',
        authoredRenewalCueIds: const {'B'},
        commit: commit,
      );
}

TimelineModel _trialModel(List<MixClip> clips) =>
    TimelineModel(clips: clips, autoTempoTransitions: false);

MixClip _trialClip(String id, int startMs, int durationMs) => MixClip(
      placement: TimelineClip.clamped(
        id: id,
        trackId: 'shared',
        sourceDurationMs: durationMs,
        sourceStartMs: 0,
        sourceEndMs: durationMs,
        timelineStartMs: startMs,
      ),
      queueItemId: 'occurrence-$id',
      audioSourceRef: 'file:///$id.mp3',
      authoredArrangement: true,
    );

MixClip _silentReplacement(MixClip clip, {String? queueItemId}) => MixClip(
      placement: clip.placement,
      queueItemId: queueItemId ?? clip.queueItemId,
      audioSourceRef: 'soundq-unavailable:${clip.trackId}',
      audioUnavailable: true,
      authoredArrangement: true,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('explicitly missing B retires while overlapping A resumes', () async {
    final f = _Fixture();
    await f.park();
    final geometry = f.geometry;
    f.renewal = (_) => reply(_response([], unavailable: [_missing(2)]));
    await f.playback.play();
    expect(f.requests, [
      [1, 2],
      [2]
    ]);
    expect(f.playback.snapshot.playing, isTrue);
    expect(f.playback.snapshot.globalPosition.inMilliseconds, 3400);
    expect(f.geometry, geometry);
    expect(f.playback.queue[1].extras?['audioUnavailable'], isTrue);
    expect(
        f.playback.snapshot.cues
            .singleWhere((cue) => cue.trackId == '2')
            .audioUnavailable,
        isTrue);
    expect(f.engine.model.overlapDepthAt(3400), 2);
    expect(f.engine.model.clips.last.audioUnavailable, isTrue);
    expect(f.engine.activeClips.map((clip) => clip.trackId), ['1']);
    expect(f.log.map((entry) => (entry.$1, entry.$2.path)),
        [('unloaded', '/2.mp3'), ('played', '/1.mp3')]);
  });

  for (final accept in [false, true]) {
    test(
      'mixed missing B waits for ${accept ? 'accepted' : 'refused'} A Load ACK',
      () async {
        final f = _Fixture(due: {1, 2});
        await f.park();
        final geometry = f.geometry;
        final incumbent = f.engine.model;
        final b = incumbent.clips.last;
        final voiceB = f.engine.pool.activeVoices[b.id]!;
        final itemB = f.playback.queue[1];
        final entered = Completer<void>();
        final loadAck = Completer<void>();
        final error = StateError('fresh A Load refused');
        final fresh = Uri.parse('https://objects.test/1.mp3?sig=fresh');
        f.renewal = (_) => reply(
              _response([_grant(1, fresh: true)], unavailable: [_missing(2)]),
            );
        f.beforeLoad = (source) async {
          if (source != fresh) return;
          entered.complete();
          await loadAck.future;
          if (!accept) throw error;
        };
        final play = f.playback.play().then<Object?>(
              (_) => null,
              onError: (Object error) => error,
            );
        try {
          // Include early refusal as an explicit failure, not a gate timeout.
          final reachedLoad = await Future.any([
            entered.future.then((_) => true),
            play.then((_) => false),
          ]).timeout(_deadline);
          expect(
            reachedLoad,
            isTrue,
            reason: 'fresh A must enter decoder Load',
          );
          expect(f.requests, [
            [1, 2],
            [1, 2],
          ]);
          expect(f.engine.pool.activeVoices[b.id], same(voiceB));
          expect(f.engine.pool.model, same(incumbent));
          expect(f.playback.queue[1], same(itemB));
          expect(f.log, contains(('load', fresh)));
          expect(f.log.where((entry) => entry.$2.path == '/2.mp3'), isEmpty);
        } finally {
          loadAck.complete();
          await play.timeout(_deadline);
        }
        expect(await play, accept ? isNull : same(error));
        expect(f.geometry, geometry);
        expect(f.playback.snapshot.playing, accept);
        if (accept) {
          expect(f.playback.queue[1].extras?['audioUnavailable'], isTrue);
          expect(f.engine.pool.activeVoices[b.id], isNull);
          expect(f.log.where((entry) => entry.$2.path == '/2.mp3'), [
            ('unloaded', Uri.parse('https://objects.test/2.mp3?sig=initial')),
          ]);
          expect(f.log, contains(('played', fresh)));
        } else {
          expect(f.playback.queue[1], same(itemB));
          expect(f.engine.pool.model, same(incumbent));
          expect(f.engine.pool.activeVoices[b.id], same(voiceB));
          expect(f.log.where((entry) => entry.$2.path == '/2.mp3'), isEmpty);
          expect(f.log.where((entry) => entry.$1 == 'played'), isEmpty);
        }
      },
    );
  }

  test(
    'silent B at its exact start keeps its slot through unload and lease ACKs',
    () async {
      final f = _SilentTrial();
      await f.park();
      final a = f.voice('A');
      final b = f.voice('B');
      final unloadEntered = Completer<void>();
      final unloadAck = Completer<void>();
      final leaseEntered = Completer<void>();
      final leaseAck = Completer<void>();
      f.beforeUnload = (voice) async {
        if (identical(voice, b) && voice.source?.path == '/B.mp3') {
          unloadEntered.complete();
          await unloadAck.future;
        }
      };
      f.beforeLeaseRelease = (clip) async {
        if (identical(clip, f.b)) {
          leaseEntered.complete();
          await leaseAck.future;
        }
      };
      try {
        expect(
          await f.prepare(() {
            expect(f.pool.activeVoices['B'], same(b));
            expect(b.unloads, 0);
            return true;
          }),
          isTrue,
        );
        await unloadEntered.future.timeout(_deadline);
        expect(f.pool.model, same(f.candidate));
        expect(f.pool.model.durationMs, f.incumbent.durationMs);
        expect(f.pool.model.overlapDepthAt(f.clock.positionMs), 2);
        expect(f.pool.activeVoices.keys, ['A']);
        expect(f.voice('A'), same(a));
        expect(f.resolutions, [f.a, f.b]);
        expect(f.released, isEmpty);

        await f.clock.play();
        await f.pool.playActiveFromClock().timeout(_deadline);
        expect(a.isPlaying, isTrue);
        expect(b.isPlaying, isFalse);
        await f.clock.pause();
        await f.pool.pauseActive();

        await f.clock.seek(4500);
        await f.pool.syncAt(4500);
        expect(f.pool.activeVoices.keys, ['A']);
        expect(leaseEntered.isCompleted, isFalse);
        unloadAck.complete();
        await leaseEntered.future.timeout(_deadline);
        expect(b.isLoaded, isFalse);
        await f.pool.syncAt(4500);
        expect(f.pool.activeVoices.keys, ['A']);
        expect(f.resolutions, [f.a, f.b]);

        final drained = f.pool.voiceStatusStream.first;
        leaseAck.complete();
        await drained.timeout(_deadline);
        await f.pool.syncAt(4500);
        expect(f.voice('A'), same(a));
        expect(f.voice('C'), same(b));
        expect(f.released, [f.b]);
        expect(f.resolutions, [f.a, f.b, f.c]);
        expect(a.loads, [Uri.parse(f.a.audioSourceRef)]);
        expect(b.loads, [
          Uri.parse(f.b.audioSourceRef),
          Uri.parse(f.c.audioSourceRef),
        ]);
        expect(b.unloads, 1);
      } finally {
        if (!unloadAck.isCompleted) unloadAck.complete();
        if (!leaseAck.isCompleted) leaseAck.complete();
      }
    },
  );

  test('silent commit refusal leaves the exact B owner attached', () async {
    final f = _SilentTrial();
    await f.park();
    final b = f.voice('B');
    var commits = 0;
    expect(
      await f.prepare(() {
        commits++;
        expect(f.voice('B'), same(b));
        expect(b.unloads, 0);
        return false;
      }),
      isFalse,
    );
    expect(commits, 1);
    expect(f.pool.model, same(f.incumbent));
    expect(f.voice('B'), same(b));
    expect(b.unloads, 0);
    expect(f.released, isEmpty);
  });

  test(
    'reentrant model publication cannot retire B from the successor',
    () async {
      final f = _SilentTrial();
      await f.park();
      final b = f.voice('B');
      final successor = _trialModel([f.a, f.b, f.c]);
      var commits = 0;
      expect(
        await f.prepare(() {
          commits++;
          f.pool.replaceMixMetadata(successor);
          return true;
        }),
        isFalse,
      );
      expect(commits, 1);
      expect(f.pool.model, same(successor));
      expect(f.voice('B'), same(b));
      expect(b.unloads, 0);
      expect(f.released, isEmpty);
    },
  );

  for (final refusal in [
    'end',
    'queue item',
    'unselected',
    'retimed',
    'duplicate',
  ]) {
    test('silent renewal refuses $refusal substitution', () async {
      final f = _SilentTrial();
      await f.park(refusal == 'end' ? f.b.timelineEndMs : 1200);
      final voices = f.pool.activeVoices;
      final candidate = switch (refusal) {
        'queue item' => _trialModel([
            f.a,
            _silentReplacement(f.b, queueItemId: f.a.queueItemId),
            f.c,
          ]),
        'unselected' => _trialModel([_silentReplacement(f.a), f.missing, f.c]),
        'retimed' => _trialModel([
            f.a,
            _silentReplacement(_trialClip('B', 1100, 2800)),
            f.c,
          ]),
        'duplicate' => null,
        _ => f.candidate,
      };
      if (candidate == null) {
        expect(() => _trialModel([f.a, f.b, f.missing, f.c]), throwsStateError);
      } else {
        expect(
          await f.prepare(() {
            fail('invalid candidate was offered to canonical commit');
          }, model: candidate),
          isFalse,
        );
      }
      expect(f.pool.model, same(f.incumbent));
      expect(f.pool.activeVoices, voices);
      expect(f.released, isEmpty);
    });
  }

  for (final change in ['path', 'etag']) {
    test('changed $change is refused before trial Load under the old trims',
        () async {
      final f = _Fixture();
      await f.park();
      final geometry = f.geometry;
      final item = f.playback.queue[1];
      f.renewal = (_) => reply(_response([
            _grant(2,
                fresh: true,
                path: change == 'path' ? '/different.mp3' : null,
                etag: change == 'etag' ? 'different-tag' : null)
          ]));
      final result = await f.playback
          .play()
          .then<Object?>((_) => null, onError: (Object e) => e);
      expect(f.requests, [
        [1, 2],
        [2]
      ]);
      expect(f.log, isEmpty);
      expect(result, isA<StateError>());
      expect(f.playback.queue[1], same(item));
      expect(f.playback.snapshot.playing, isFalse);
      expect(f.geometry, geometry);
    });
  }

  test('same object and rendition with a fresh signature reach Load', () async {
    final f = _Fixture();
    await f.park();
    final geometry = f.geometry;
    await f.playback.play();
    expect(f.requests, [
      [1, 2],
      [2]
    ]);
    expect(f.geometry, geometry);
    expect(f.playback.snapshot.playing, isTrue);
    expect(f.log,
        contains(('load', Uri.parse('https://objects.test/2.mp3?sig=fresh'))));
    expect(
        f.log,
        contains(
            ('played', Uri.parse('https://objects.test/2.mp3?sig=fresh'))));
    expect(
        f.log
            .where((entry) => entry.$2.path == '/1.mp3')
            .map((entry) => entry.$1),
        ['played']);
  });

  for (final retire in ['pause', 'auth']) {
    test('$retire while the signer waits cancels exact Resume', () async {
      final f = _Fixture();
      await f.park();
      final item = f.playback.queue[1];
      final held = Completer<ResponseBody>();
      final entered = Completer<void>();
      f.renewal = (_) {
        entered.complete();
        return held.future;
      };
      final play = f.playback.play();
      try {
        await entered.future.timeout(_deadline);
        if (retire == 'pause') {
          await f.playback.pause();
        } else {
          await f.storage
              .saveTokens(accessToken: 'next', refreshToken: 'next-refresh');
        }
      } finally {
        held.complete(reply(_response([_grant(2, fresh: true)])));
        await play.timeout(_deadline);
      }
      expect(f.requests, [
        [1, 2],
        [2]
      ]);
      expect(f.log, isEmpty);
      expect(f.playback.snapshot.playing, isFalse);
      expect(f.playback.queue[1], same(item));
    });
  }

  test('decoder frame 403 is not an object rejection and never re-signs',
      () async {
    final f = _Fixture(due: {});
    await f.park();
    final error = f.seekFailure = StateError('Invalid frame number 403');
    final result = await f.playback
        .play()
        .then<Object?>((_) => null, onError: (Object e) => e);
    expect(f.requests, [
      [1, 2]
    ]);
    expect(result, same(error));
    expect(f.log.where((entry) => entry.$1 == 'played'), isEmpty);
    expect(f.playback.snapshot.playing, isFalse);
  });

  test('object HTTP 403 at reader boundary still renews exactly once',
      () async {
    final f = _Fixture(due: {});
    await f.park();
    f.seekFailure = StateError('Object HTTP 403');
    await f.playback.play();
    expect(f.requests, [
      [1, 2],
      [2]
    ]);
    expect(f.playback.snapshot.playing, isTrue);
    expect(
        f.log.map((entry) => (entry.$1, entry.$2.path, entry.$2.query)),
        containsAllInOrder([
          ('unloaded', '/2.mp3', 'sig=initial'),
          ('load', '/2.mp3', 'sig=fresh'),
          ('played', '/2.mp3', 'sig=fresh')
        ]));
  });

  test('vendored errors distinguish HTTP status messages from decoder codes',
      () {
    expect(
        isAuthoredObjectRejection(Exception('HTTP Status Error: 403')), isTrue);
    expect(
        isAuthoredObjectRejection(
            PlayerException(-1, 'HTTP Error 403: Forbidden', 0)),
        isTrue);
    expect(isAuthoredObjectRejection(PlayerException(403, 'Invalid frame', 0)),
        isFalse);
    expect(
        isAuthoredObjectRejection(
            PlayerException(-1, 'HTTP Status Error: 404', 0)),
        isFalse);
    expect(
        isAuthoredObjectRejection(const SignedAudioUrlException(
            code: 'forbidden', message: 'HTTP 403', statusCode: 403)),
        isFalse);
  });

  test('all-unavailable authored startup does not install a silent session',
      () async {
    final f = _Fixture();
    f.startup = reply(_response([], unavailable: [_missing(1), _missing(2)]));
    await expectLater(
        f.start(),
        throwsA(isA<SignedAudioUrlException>()
            .having((e) => e.code, 'code', 'AUDIO_UNAVAILABLE')));
    expect(f.playback.queue, isEmpty);
    expect(f.log, isEmpty);
    expect(f.playback.snapshot.playing, isFalse);
  });

  for (final refusal in ['all missing', 'ambiguous', 'auth', 'malformed']) {
    test('$refusal cannot convert the parked arrangement to silence', () async {
      final f = _Fixture(due: refusal == 'all missing' ? {1, 2} : {2});
      await f.park();
      final geometry = f.geometry;
      final item = f.playback.queue[1];
      f.renewal = (_) => switch (refusal) {
            'all missing' =>
              reply(_response([], unavailable: [_missing(1), _missing(2)])),
            'ambiguous' => reply(_response([])),
            'auth' => reply({'code': 'forbidden'}, 403),
            _ => reply(_response([_grant(2)], unavailable: [_missing(2)])),
          };
      await expectLater(
          f.playback.play(), throwsA(isA<SignedAudioUrlException>()));
      expect(f.log, isEmpty);
      expect(f.geometry, geometry);
      expect(f.playback.queue[1], same(item));
      expect(f.playback.snapshot.playing, isFalse);
    });
  }
}
