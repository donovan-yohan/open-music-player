import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/engine/engine_audio_source_resolver.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/models/timeline_clip.dart';

import 'support/fake_voice.dart';

// Hardware-only facade. Like JustAudioVoice, native control errors need not
// publish processing errors; ready delivery uses an ordinary async broadcast.
class _NativeGate {
  final entered = Completer<void>();
  final released = Completer<void>();
  final settled = Completer<void>();

  Future<void> wait() async {
    entered.complete();
    await released.future;
  }

  void open() {
    if (!released.isCompleted) released.complete();
  }
}

class _ControlVoice extends FakeVoice {
  _ControlVoice() : super('untrusted-identical-debug-id');
  final stream = StreamController<VoiceEvent>.broadcast();
  String? failOperation;
  final nativeError = StateError('native-control-failure');
  final nativeStack = StackTrace.fromString('native-control-origin');
  Completer<void>? pauseGate;
  Completer<void>? paused;
  Completer<void>? awaitingReady;
  bool? readyOverride;
  int releaseCalls = 0;
  int? reportedDrift;
  _NativeGate? gainGate;
  _NativeGate? muteGate;
  _NativeGate? playGate;
  _NativeGate? tuningGate;
  _NativeGate? resyncGate;
  _NativeGate? loadGate;
  final gates = <_NativeGate>[];
  int playCalls = 0;
  int gainCalls = 0;
  double gain = 0;

  @override
  Future<void> setVolume(double gain) async {
    gainCalls++;
    final gate = gain > 0 ? gainGate : muteGate;
    if (gain > 0) {
      gainGate = null;
    } else {
      muteGate = null;
    }
    final fails = failOperation == (gain > 0 ? 'gain' : 'mute');
    try {
      if (gate != null) await gate.wait();
      if (fails) Error.throwWithStackTrace(nativeError, nativeStack);
      await super.setVolume(gain);
      this.gain = gain;
    } finally {
      gate?.settled.complete();
    }
  }

  @override
  Future<void> setSpeed(double rate) async {
    final gate = tuningGate;
    tuningGate = null;
    final fails = failOperation == 'tuning';
    try {
      if (gate != null) await gate.wait();
      if (fails) Error.throwWithStackTrace(nativeError, nativeStack);
      await super.setSpeed(rate);
    } finally {
      gate?.settled.complete();
    }
  }

  @override
  Future<void> play() async {
    playCalls++;
    final gate = playGate;
    playGate = null;
    final fails = failOperation == 'play';
    try {
      if (gate != null) await gate.wait();
      if (fails) Error.throwWithStackTrace(nativeError, nativeStack);
      await super.play();
    } finally {
      gate?.settled.complete();
    }
  }

  _NativeGate hold(String operation) {
    final gate = _NativeGate();
    gates.add(gate);
    switch (operation) {
      case 'gain':
        gainGate = gate;
      case 'mute':
        muteGate = gate;
      case 'play':
        playGate = gate;
      case 'tuning':
        tuningGate = gate;
      case 'resync':
        resyncGate = gate;
      case 'load':
        loadGate = gate;
    }
    return gate;
  }

  @override
  int? driftMs(int expectedLocalPositionMs) => reportedDrift;

  @override
  Future<void> resync(int expectedLocalPositionMs) async {
    final gate = resyncGate;
    final fails = failOperation == 'resync';
    resyncGate = null;
    try {
      if (gate != null) await gate.wait();
      if (fails) Error.throwWithStackTrace(nativeError, nativeStack);
      await seekLocal(expectedLocalPositionMs);
    } finally {
      gate?.settled.complete();
    }
  }

  @override
  bool get isReady => readyOverride ?? super.isReady;

  @override
  Stream<VoiceEvent> get events {
    if (!isReady && !(awaitingReady?.isCompleted ?? true)) {
      awaitingReady!.complete();
    }
    return stream.stream;
  }

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    final gate = loadGate;
    loadGate = null;
    try {
      await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
      stream.add(const VoiceEvent(VoiceEventKind.ready));
      if (gate != null) await gate.wait();
    } finally {
      gate?.settled.complete();
    }
  }

  @override
  Future<void> pause() async {
    final fails = failOperation == 'pause';
    final gate = pauseGate;
    if (!(paused?.isCompleted ?? true)) paused!.complete();
    await gate?.future;
    if (fails) Error.throwWithStackTrace(nativeError, nativeStack);
    await super.pause();
  }

  @override
  Future<void> seekLocal(int localPositionMs) async {
    if (failOperation == 'seek') {
      Error.throwWithStackTrace(nativeError, nativeStack);
    }
    await super.seekLocal(localPositionMs);
  }

  @override
  Future<void> release() async {
    releaseCalls++;
    await super.release();
  }

  @override
  Future<void> dispose() async {
    await stream.close();
    await super.dispose();
  }
}

class _ControlResolver implements EngineAudioSourceResolver {
  int releases = 0;
  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) async =>
      ResolvedAudioSource.local(Uri.file('/synthetic-control-source.wav'),
          onRelease: () async {
        releases++;
      });
  @override
  Future<void> warm(String audioSourceRef,
      {required Set<String> protect}) async {}
}

MixClip _clip(
        {String id = 'a',
        String source = 'source',
        double rate = 1,
        bool authored = false}) =>
    MixClip(
      authoredArrangement: authored,
      playbackRate: rate,
      queueItemId: 'queue-$id',
      audioSourceRef: source,
      placement: TimelineClip.clamped(
        id: id,
        trackId: 'track-$id',
        sourceDurationMs: 600000,
        sourceStartMs: 0,
        sourceEndMs: 600000,
        timelineStartMs: 0,
      ),
    );

class _Rig {
  _Rig({
    Duration driftInterval = const Duration(hours: 1),
    int maxVoices = 2,
    bool holdFirstLoad = false,
  }) {
    pool = VoicePool(
      clock: clock,
      voiceFactory: () {
        final voice = _ControlVoice();
        if (holdFirstLoad && voices.isEmpty) voice.hold('load');
        voices.add(voice);
        return voice;
      },
      resolver: resolver,
      maxVoices: maxVoices,
      prepareTimeout: Duration(milliseconds: holdFirstLoad ? 40 : 900),
      warmSpareVoices: 0,
      gainUpdateInterval: const Duration(hours: 1),
      driftCheckInterval: driftInterval,
    );
    addTearDown(() async {
      for (final voice in voices) {
        voice.failOperation = null;
        for (final gate in voice.gates) {
          gate.open();
        }
        if (!(voice.pauseGate?.isCompleted ?? true)) {
          voice.pauseGate!.complete();
        }
      }
      await pool.dispose();
      await clock.dispose();
    });
  }
  DateTime now = DateTime.utc(2026);
  late final clock = DefaultTimelineClock(
      now: () => now, uiTickInterval: const Duration(hours: 1));
  final resolver = _ControlResolver();
  final voices = <_ControlVoice>[];
  late final VoicePool pool;
  _ControlVoice get voice => pool.activeVoices['a']! as _ControlVoice;
  VoiceSourceReadCapture? capture({String id = 'a'}) =>
      pool.captureSingleSourceRead(id, 'queue-$id', 'track-$id');

  Future<void> start() async {
    await pool.start();
    await pool.loadMix(TimelineModel(clips: [_clip()]));
    expect(voice.isLoaded, isTrue);
    expect(capture(), isNotNull);
  }

  Future<void> readyAndSync() async {
    final delivered = pool.voiceStatusStream
        .firstWhere((status) => status['a'] == VoiceEventKind.ready);
    voice.stream.add(const VoiceEvent(VoiceEventKind.ready));
    await delivered;
    await pool.syncAt(0);
  }
}

Future<void> _refused(VoiceSourceReadCapture old) async {
  var calls = 0;
  await expectLater(old.read((_) async {
    calls++;
    return 73;
  }), throwsStateError);
  expect(calls, 0);
}

Future<void> _originalFailure(Future<void> action, _ControlVoice voice) async {
  Object? caught;
  StackTrace? stack;
  try {
    await action;
  } catch (error, trace) {
    caught = error;
    stack = trace;
  }
  expect(caught, same(voice.nativeError));
  expect(stack.toString(), voice.nativeStack.toString());
}

void main() {
  test(
      'late old gain failure cannot terminalize owner installed before gain drain',
      () async {
    final reported = <Object>[];
    final scenario = Completer<void>();
    late _ControlVoice voice;
    runZonedGuarded(() {
      () async {
        final r =
            _Rig(maxVoices: 1, driftInterval: const Duration(milliseconds: 1));
        await r.start();
        voice = r.voice;
        final old = r.capture()!;
        await r.clock.play();
        await r.pool.syncAt(0);
        final gate = voice.hold('gain');
        voice.failOperation = 'gain';
        voice.reportedDrift = 1000;
        await gate.entered.future;
        voice.reportedDrift = null;
        await r.pool.stop();
        expect(voice.releaseCalls, 1);
        expect(r.resolver.releases, 1);
        voice.failOperation = null;
        final preparing = r.pool.voiceStatusStream
            .firstWhere((status) => status['a'] == VoiceEventKind.buffering);
        final restarting = r.pool.start();
        await preparing;
        expect(r.pool.activeVoices['a'], same(voice));
        expect(voice.loads, hasLength(1),
            reason: 'replacement is installed but native load must drain gain');
        final statuses = <Map<String, VoiceEventKind>>[];
        final sub = r.pool.voiceStatusStream.listen(statuses.add);
        addTearDown(sub.cancel);
        gate.open();
        await gate.settled.future;
        await restarting;
        expect(reported, isEmpty);
        expect(
            statuses.map((s) => s['a']), isNot(contains(VoiceEventKind.error)));
        expect(voice.loads, hasLength(2));
        expect(r.resolver.releases, 1);
        await _refused(old);
        final fresh = r.capture();
        expect(fresh, isNotNull,
            reason: 'old gain catch must not terminalize replacement owner');
        expect(await fresh!.read((_) async => 31), 31);
        await r.pool.syncAt(0, forceSeek: true);
        expect(await r.capture()!.read((_) async => 32), 32);
      }()
          .then<void>((_) => scenario.complete(),
              onError: scenario.completeError);
    }, (error, stack) => reported.add(error));
    await scenario.future;
  });

  test('late old play failure cannot publish error for same voice and clip ABA',
      () async {
    final r = _Rig(maxVoices: 1);
    await r.start();
    final voice = r.voice;
    final old = r.capture()!;
    final gate = voice.hold('play');
    voice.failOperation = 'play';
    await r.clock.play();
    await gate.entered.future;
    await r.pool.stop();
    expect(voice.releaseCalls, 1);
    expect(r.resolver.releases, 1);
    voice.failOperation = null;
    await r.pool.start();
    expect(r.voice, same(voice));
    expect(voice.loads, hasLength(2));
    expect(voice.playCalls, greaterThan(1));
    final fresh = r.capture()!;
    final statuses = <Map<String, VoiceEventKind>>[];
    final sub = r.pool.voiceStatusStream.listen(statuses.add);
    addTearDown(sub.cancel);
    gate.open();
    await gate.settled.future;
    // A FIFO ready event positively follows the play catch's async status add.
    final delivered = r.pool.voiceStatusStream
        .firstWhere((status) => status['a'] == VoiceEventKind.ready);
    voice.stream.add(const VoiceEvent(VoiceEventKind.ready));
    await delivered;
    expect(statuses.where((s) => s['a'] == VoiceEventKind.error), isEmpty,
        reason: 'old play failure does not belong to replacement feedback');
    await _refused(old);
    expect(await fresh.read((_) async => 41), 41);
    await r.pool.syncAt(0, forceSeek: true);
    expect(await r.capture()!.read((_) async => 42), 42);
    expect(r.resolver.releases, 1);
  });

  for (final operation in ['gain', 'tuning']) {
    test(
        'current commit $operation failure retains original cause and refuses reads',
        () async {
      final r = _Rig();
      await r.start();
      final voice = r.voice;
      final old = r.capture()!;
      if (operation == 'tuning') {
        r.pool.replaceMixMetadata(TimelineModel(clips: [_clip(rate: 1.25)]));
      }
      final gate = voice.hold(operation);
      voice.failOperation = operation;
      final result = _originalFailure(r.pool.syncAt(0, forceSeek: true), voice);
      await gate.entered.future;
      voice.failOperation = null;
      gate.open();
      await result;
      await _refused(old);
      expect(r.capture(), isNull);
      await r.readyAndSync();
      expect(r.capture(), isNull);
      expect(voice.releaseCalls, 0);
      expect(r.resolver.releases, 0);
    });
  }

  for (final operation in ['gain', 'tuning']) {
    test('held commit $operation failure preserves drain before replacement',
        () async {
      final r = _Rig(maxVoices: 1);
      await r.start();
      final voice = r.voice;
      final old = r.capture()!;
      if (operation == 'tuning') {
        r.pool.replaceMixMetadata(TimelineModel(clips: [_clip(rate: 1.25)]));
      }
      final gate = voice.hold(operation);
      voice.failOperation = operation;
      final syncing =
          _originalFailure(r.pool.syncAt(0, forceSeek: true), voice);
      await gate.entered.future;
      voice.failOperation = null;
      await r.pool.stop();
      expect(voice.releaseCalls, 1);
      expect(r.resolver.releases, 1);
      final restarting = r.pool.start();
      gate.open();
      await syncing;
      await restarting;
      expect(r.voice, same(voice));
      expect(voice.loads, hasLength(2));
      await _refused(old);
      expect(await r.capture()!.read((_) async => 51), 51);
      await r.pool.syncAt(0, forceSeek: true);
      expect(await r.capture()!.read((_) async => 52), 52);
      expect(r.resolver.releases, 1);
    });
  }

  test('current play failure remains visible and read-terminal', () async {
    final r = _Rig();
    await r.start();
    final old = r.capture()!;
    final voice = r.voice;
    final gate = voice.hold('play');
    voice.failOperation = 'play';
    final failed = r.pool.voiceStatusStream
        .firstWhere((status) => status['a'] == VoiceEventKind.error);
    await r.clock.play();
    await gate.entered.future;
    voice.failOperation = null;
    // Ordinary synchronization advances pool generation without changing this
    // submitted play's owner; a real current failure must still be visible.
    await r.pool.syncAt(0);
    gate.open();
    await failed;
    expect(voice.playCalls, greaterThan(0));
    await _refused(old);
    voice.failOperation = null;
    await r.readyAndSync();
    expect(r.capture(), isNull);
    expect(voice.releaseCalls, 0);
    expect(r.resolver.releases, 0);
  });

  for (final operation in ['pause', 'seek']) {
    test('failed forced $operation stays read-terminal after ready and sync',
        () async {
      final r = _Rig();
      await r.start();
      final old = r.capture()!;
      final voice = r.voice;
      voice.failOperation = operation;
      await _originalFailure(r.pool.syncAt(0, forceSeek: true), voice);
      expect(r.capture(), isNull);
      await _refused(old);
      voice.failOperation = null;
      await r.readyAndSync();
      expect(voice.loads, hasLength(1));
      expect(voice.releaseCalls, 0);
      expect(r.resolver.releases, 0);
      expect(r.capture(), isNull,
          reason: 'ready and ordinary sync cannot validate a failed owner');
      // Even a later successful forced control does not heal a terminal owner.
      await r.pool.syncAt(0, forceSeek: true);
      expect(r.capture(), isNull);
      await r.pool.loadMix(TimelineModel(clips: [_clip(source: 'new-source')]));
      expect(voice.loads, hasLength(1)); // New assignment may use the spare.
      expect(r.resolver.releases, 1); // Retired old lease, not control failure.
      expect(await r.capture()!.read((_) async => 9), 9);
    });
  }

  test('successful forced validation revokes old scope and admits new scope',
      () async {
    final r = _Rig();
    await r.start();
    final old = r.capture()!;
    await r.pool.syncAt(0, forceSeek: true);
    await _refused(old);
    expect(await r.capture()!.read((_) async => 9), 9);
    expect(r.voice.loads, hasLength(1));
    expect(r.resolver.releases, 0);
  });

  for (final operation in ['pause', 'resume-seek']) {
    test('failed $operation revokes loaded reads without a processing error',
        () async {
      final r = _Rig();
      await r.start();
      final old = r.capture()!;
      r.voice.failOperation = operation == 'pause' ? 'pause' : 'seek';
      if (operation == 'resume-seek') r.pool.beginCoordinatedResume();
      await _originalFailure(
          operation == 'pause'
              ? r.pool.pauseActive()
              : r.pool.playActiveFromClock(),
          r.voice);
      r.pool.endCoordinatedResume();
      await _refused(old);
      r.voice.failOperation = null;
      await r.readyAndSync();
      expect(r.capture(), isNull);
      expect(r.voice.loads, hasLength(1));
      expect(r.voice.releaseCalls, 0);
      expect(r.resolver.releases, 0);
    });
  }

  test('late old-owner pause failure cannot terminalize a reused voice owner',
      () async {
    final r = _Rig();
    await r.start();
    final old = r.capture()!;
    final voice = r.voice;
    voice.failOperation = 'pause';
    voice.pauseGate = Completer<void>();
    voice.paused = Completer<void>();
    final pausing = _originalFailure(r.pool.pauseActive(), voice);
    await voice.paused!.future;
    await r.pool.stop();
    voice.failOperation = null;
    final gate = voice.pauseGate!;
    voice.pauseGate = null;
    // Occupy the other idle voice first, then assign the released voice to a.
    await r.pool.loadMix(TimelineModel());
    await r.pool.start();
    await r.pool.loadMix(TimelineModel(clips: [_clip(id: 'b')]));
    await r.pool.loadMix(TimelineModel(clips: [_clip(source: 'replacement')]));
    expect(r.voice, same(voice));
    final fresh = r.capture()!;
    gate.complete();
    await pausing;
    await _refused(old);
    expect(await fresh.read((_) async => 11), 11);
    await r.readyAndSync();
    expect(await r.capture()!.read((_) async => 12), 12);
  });

  test('one failed pause does not terminalize an unrelated healthy peer',
      () async {
    final r = _Rig();
    await r.start();
    await r.pool.loadMix(TimelineModel(clips: [_clip(), _clip(id: 'b')]),
        preserveActivePlayback: true);
    r.voice.failOperation = 'pause';
    await _originalFailure(r.pool.pauseActive(), r.voice);
    r.voice.failOperation = null;
    await r.pool.loadMix(TimelineModel(clips: [_clip(id: 'b')]),
        preserveActivePlayback: true);
    expect(await r.capture(id: 'b')!.read((_) async => 13), 13);
  });

  test('late-join seek failure retains async error and prevents read remint',
      () async {
    final reported = Completer<void>();
    late _Rig r;
    Object? observed;
    StackTrace? observedStack;
    final scenario = Completer<void>();
    runZonedGuarded(() {
      () async {
        r = _Rig();
        await r.start();
        final old = r.capture()!;
        r.voice.readyOverride = false;
        r.voice.awaitingReady = Completer<void>();
        await r.pool.syncAt(0);
        await r.voice.awaitingReady!.future;
        r.voice.failOperation = 'seek';
        r.voice.readyOverride = null;
        r.voice.stream.add(const VoiceEvent(VoiceEventKind.ready));
        await reported.future;
        expect(observed, same(r.voice.nativeError));
        expect(observedStack.toString(), r.voice.nativeStack.toString());
        await _refused(old);
        r.voice.failOperation = null;
        // Processing Ready no longer clears an owned late-join refusal.
        r.voice.stream.add(const VoiceEvent(VoiceEventKind.ready));
        await Future<void>.delayed(Duration.zero);
        await r.pool.syncAt(0);
        expect(r.pool.isCueStartRefused('a'), isTrue);
        expect(r.capture(), isNull);
        expect(r.voice.loads, hasLength(1));
        expect(r.voice.releaseCalls, 0);
        expect(r.resolver.releases, 0);
      }()
          .then<void>((_) => scenario.complete(),
              onError: scenario.completeError);
    }, (error, stack) {
      observed = error;
      observedStack = stack;
      if (!reported.isCompleted) reported.complete();
    });
    await scenario.future;
  });

  for (final (control, reject, supersede) in [
    ('mute', true, false),
    ('tuning', true, false),
    ('gain', true, false),
    ('gain', false, false),
    ('gain', true, true),
  ]) {
    final disposition = supersede
        ? 'retires old'
        : reject
            ? 'rejects'
            : 'waits for';
    test(
        'authored late join $disposition $control '
        'after Load ACK without disturbing the peer', () async {
      final reported = <Object>[];
      final scenario = Completer<void>();
      runZonedGuarded(() {
        () async {
          final r = _Rig(holdFirstLoad: true);
          await r.pool.start();
          await r.pool.loadMix(TimelineModel(clips: [
            _clip(authored: true, rate: 1.2),
            _clip(id: 'b', authored: true),
          ]));
          final voice = r.voice;
          final load = voice.gates.single;
          await load.entered.future.timeout(const Duration(seconds: 2));
          expect(voice.isReady, isTrue);
          expect(load.settled.isCompleted, isFalse);
          await r.clock.play();
          await r.pool.syncAt(0);
          final peer = r.pool.activeVoices['b']! as _ControlVoice;
          expect(r.pool.hasStartedCue('b'), isTrue);
          expect(voice.playCalls, 0);
          expect(r.pool.hasStartedCue('a'), isFalse);
          expect(r.clock.isBufferingHeld, isFalse);
          final gate = voice.hold(control);
          if (reject) voice.failOperation = control;
          load.open();
          await gate.entered.future.timeout(const Duration(seconds: 2));
          await r.pool.syncAt(0); // Tick must not bypass the held control.
          final playsAtControl = voice.playCalls;
          voice.failOperation = null;
          if (supersede) {
            await r.pool.pauseActive();
            await r.pool.playActiveFromClock();
            expect(r.voice, same(voice));
            expect(r.pool.hasStartedCue('a'), isTrue);
          }
          gate.open();
          await gate.settled.future;
          await Future<void>.delayed(Duration.zero);
          expect(reported, isEmpty);
          expect(playsAtControl, 0);
          final refused = reject && !supersede;
          expect(r.pool.isCueStartRefused('a'), refused);
          expect(r.pool.hasStartedCue('a'), !refused);
          expect(voice.playCalls, refused ? 0 : 1);
          expect(voice.loads, hasLength(1));
          expect(peer.playCalls, supersede ? 2 : 1);
          expect(r.pool.hasStartedCue('b'), isTrue);
          final at = r.clock.positionMs;
          r.now = r.now.add(const Duration(milliseconds: 50));
          expect(r.clock.positionMs, at + 50);
          if (supersede) {
            await r.pool.loadMix(
                TimelineModel(clips: [_clip(authored: true, rate: 1.2)]),
                preserveActivePlayback: true);
            expect(r.voice, same(voice));
            expect(voice.loads, hasLength(1));
            expect(await r.capture()!.read((_) async => 94), 94);
          }
        }()
            .then<void>((_) => scenario.complete(),
                onError: scenario.completeError);
      }, (error, _) => reported.add(error));
      await scenario.future;
    });
  }

  for (final (replace, operation) in [
    (false, 'mute'),
    (false, 'resync'),
    (true, 'resync'),
    (false, 'gain'),
  ]) {
    test(
        'old ${operation == 'resync' ? 'resync' : 'hard resync $operation'} failure cannot revoke the '
        '${replace ? 'reused Voice owner' : 'new seek on the same owner'}',
        () async {
      final reported = <Object>[];
      final scenario = Completer<void>();
      runZonedGuarded(() {
        () async {
          final r = _Rig(
              maxVoices: 1, driftInterval: const Duration(milliseconds: 1));
          await r.start();
          await r.clock.play();
          await r.pool.syncAt(0);
          final voice = r.voice;
          final old = r.capture()!;
          final resync = voice.hold(operation);
          voice.failOperation = operation;
          voice.reportedDrift = 1000;
          await resync.entered.future.timeout(const Duration(seconds: 2));
          voice.reportedDrift = null;
          voice.failOperation = null;
          if (replace) {
            await r.pool.stop();
            await r.pool.start();
          }
          await r.pool.syncAt(0, forceSeek: true);
          expect(r.voice, same(voice));
          expect(voice.loads, hasLength(replace ? 2 : 1));
          expect(r.pool.hasStartedCue('a'), isTrue);
          final fresh = r.capture()!;
          final plays = voice.playCalls;
          await _refused(old);
          final status = <Map<String, VoiceEventKind>>[];
          final sub = r.pool.voiceStatusStream.listen(status.add);
          addTearDown(sub.cancel);
          resync.open();
          await resync.settled.future.timeout(const Duration(seconds: 2));
          await Future<void>.delayed(Duration.zero);
          expect(
              status.map((s) => s['a']), isNot(contains(VoiceEventKind.error)));
          expect(await fresh.read((_) async => 91), 91);
          expect(r.pool.hasStartedCue('a'), isTrue);
          expect(r.clock.isBufferingHeld, isFalse);
          expect(voice.gain, greaterThan(0));
          expect(voice.playCalls, plays);
          expect(reported, isEmpty);
        }()
            .then<void>((_) => scenario.complete(),
                onError: scenario.completeError);
      }, (error, stack) {
        reported.add(error);
      });
      await scenario.future;
    });
  }

  for (final (overlap, operation) in [
    (false, 'mute'),
    (true, 'mute'),
    (false, 'resync'),
    (true, 'resync'),
    (false, 'gain'),
    (true, 'gain'),
  ]) {
    test(
        'current hard resync${operation == 'resync' ? '' : ' $operation'} rejection settles only the exact '
        '${overlap ? 'overlap' : 'solo'} owner', () async {
      final reported = <Object>[];
      final scenario = Completer<void>();
      runZonedGuarded(() {
        () async {
          final r = _Rig(driftInterval: const Duration(milliseconds: 1));
          await r.start();
          final old = r.capture()!;
          if (overlap) {
            await r.pool.loadMix(
                TimelineModel(clips: [_clip(), _clip(id: 'b')]),
                preserveActivePlayback: true);
          }
          await r.clock.play();
          await r.pool.syncAt(0);
          final status = <Map<String, VoiceEventKind>>[];
          final sub = r.pool.voiceStatusStream.listen(status.add);
          addTearDown(sub.cancel);
          final voice = r.voice;
          final peer = r.pool.activeVoices['b'] as _ControlVoice?;
          expect(r.pool.hasStartedCue('a'), isTrue);
          expect(r.pool.hasStartedCue('b'), overlap);
          final plays = (voice.playCalls, peer?.playCalls);
          final resync = voice.hold(operation);
          voice.failOperation = operation;
          voice.reportedDrift = 1000;
          await resync.entered.future.timeout(const Duration(seconds: 2));
          voice.reportedDrift = null;
          voice.failOperation = null;
          voice.stream.add(const VoiceEvent(VoiceEventKind.ready));
          await Future<void>.delayed(Duration.zero);
          expect(r.pool.hasStartedCue('a'), operation == 'mute');
          expect(r.clock.isBufferingHeld, !overlap && operation != 'mute');
          await r.pool.syncAt(0); // A real peer refresh must not unmute resync.
          final gainWhileHeld = voice.gain;
          resync.open();
          await resync.settled.future;
          await Future<void>.delayed(Duration.zero);
          expect(status.last['a'], VoiceEventKind.error);
          expect(r.clock.isBufferingHeld, isFalse);
          final cursor = r.clock.positionMs;
          r.now = r.now.add(const Duration(milliseconds: 300));
          expect(r.clock.positionMs, cursor + 300);
          await _refused(old);
          voice.stream.add(const VoiceEvent(VoiceEventKind.ready));
          await Future<void>.delayed(Duration.zero);
          await r.pool.syncAt(r.clock.positionMs);
          expect(status.last['a'], VoiceEventKind.error);
          expect(r.capture(), isNull);
          expect(r.pool.hasStartedCue('a'), isFalse);
          expect(r.pool.hasStartedCue('b'), overlap);
          if (operation != 'mute') {
            expect(gainWhileHeld, 0);
            expect(voice.gain, 0);
          }
          if (peer != null) expect(peer.gain, greaterThan(0));
          expect((voice.playCalls, peer?.playCalls), plays);
          expect(voice.loads, hasLength(1));
          expect(voice.releaseCalls, 0);
          expect(r.resolver.releases, 0);
          expect(reported, isEmpty);
          if (overlap) {
            // While B is assigned, any single-source read for A is refused.
            await r.pool.loadMix(TimelineModel(clips: [_clip()]),
                preserveActivePlayback: true);
            expect(r.pool.activeVoices.keys, ['a']);
            expect(r.voice, same(voice));
            expect(voice.loads, hasLength(1));
            expect(voice.releaseCalls, 0);
            expect(r.capture(), isNull);
          }
        }()
            .then<void>((_) => scenario.complete(),
                onError: scenario.completeError);
      }, (error, stack) {
        reported.add(error);
      });
      await scenario.future;
    });
  }

  test('successful overlap resync admits a fresh read after only peer leaves',
      () async {
    final r = _Rig(driftInterval: const Duration(milliseconds: 1));
    await r.start();
    await r.pool.loadMix(TimelineModel(clips: [_clip(), _clip(id: 'b')]),
        preserveActivePlayback: true);
    await r.clock.play();
    await r.pool.syncAt(0);
    final voice = r.voice;
    final plays = voice.playCalls;
    final gain = voice.hold('gain');
    voice.reportedDrift = 1000;
    await gain.entered.future.timeout(const Duration(seconds: 2));
    voice.reportedDrift = null;
    gain.open();
    await gain.settled.future;
    await Future<void>.delayed(Duration.zero);
    expect(r.pool.hasStartedCue('a'), isTrue);
    expect(r.pool.hasStartedCue('b'), isTrue);
    expect(r.capture(), isNull);
    await r.pool
        .loadMix(TimelineModel(clips: [_clip()]), preserveActivePlayback: true);
    expect(r.pool.activeVoices.keys, ['a']);
    expect(r.voice, same(voice));
    expect(voice.loads, hasLength(1));
    expect(voice.releaseCalls, 0);
    expect(voice.playCalls, plays);
    expect(await r.capture()!.read((_) async => 92), 92);
  });

  for (final operation in ['resync', 'gain']) {
    test('preserving install retains solo hard resync through $operation ACK',
        () async {
      final r = _Rig(driftInterval: const Duration(milliseconds: 1));
      await r.start();
      await r.clock.play();
      await r.pool.syncAt(0);
      final voice = r.voice;
      final plays = voice.playCalls;
      final read = r.capture()!;
      expect(r.pool.hasStartedCue('a'), isTrue);
      final gate = voice.hold(operation);
      voice.reportedDrift = 1000;
      await gate.entered.future.timeout(const Duration(seconds: 2));
      voice.reportedDrift = null;
      expect(voice.gain, 0);
      expect(r.pool.hasStartedCue('a'), isFalse);

      final replacement = TimelineModel(clips: [_clip()]);
      expect(replacement.clips.single, isNot(same(r.pool.model.clips.single)));
      await r.pool.loadMix(replacement, preserveActivePlayback: true);
      expect(r.pool.model, same(replacement));
      expect(r.voice, same(voice));
      expect(r.clock.isBufferingHeld, isTrue);
      expect(voice.gain, 0);

      gate.open();
      await gate.settled.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(r.pool.hasStartedCue('a'), isTrue);
      expect(r.clock.isBufferingHeld, isFalse);
      expect(voice.gain, greaterThan(0));
      expect(voice.playCalls, plays);
      expect(voice.loads, hasLength(1));
      expect(voice.releaseCalls, 0);
      expect(await read.read((observed) async => observed), same(voice));
      final cursor = r.clock.positionMs;
      r.now = r.now.add(const Duration(milliseconds: 300));
      expect(r.clock.positionMs, cursor + 300);
    });
  }
}
