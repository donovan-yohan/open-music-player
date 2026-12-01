import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/cache/playback_cache_entry.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';

import 'support/fake_playback_cache_store.dart';
import 'support/fake_voice.dart';

const _channel = MethodChannel('soundq/signed_queue_transport');
const _seek = Duration(milliseconds: 350);
const _deadline = Duration(seconds: 3);
const _rate = 48000;
const _frames = _rate;

enum _Intent { next, seek, uncanceled }

typedef _Submission = ({Uri source, int at});

void main() {
  const enabled = bool.fromEnvironment('SOUNDQ_SIGNED_QUEUE_TRANSPORT');
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  for (final intent in _Intent.values) {
    test('signed natural EOF: ${intent.name} during ordinary successor Load',
        () async {
      final temp = await Directory.systemTemp.createTemp('signed-queue-eof-');
      addTearDown(() => temp.delete(recursive: true));
      final path = await temp.resolveSymbolicLinks();
      final files = [
        for (final name in ['native', 'successor', 'next'])
          File('$path/$name.wav')
      ];
      for (final file in files) {
        await file.writeAsBytes(_pcmWave());
      }
      final wire = _Runner(files.first.path);
      messenger.setMockMethodCallHandler(_channel, wire.handle);
      final store = FakePlaybackCacheStore();
      await store.upsertEntry(PlaybackCacheEntry(
        trackId: 1,
        localPath: files.first.path,
        fileSizeBytes: files.first.lengthSync(),
        lastAccessedAt: DateTime.utc(2026),
      ));
      final clock = DefaultTimelineClock(
          now: () => DateTime.utc(2026),
          uiTickInterval: const Duration(hours: 1));
      final load = _Load(files[1].uri);
      final plays = <_Submission>[];
      final voice = _Voice(load, plays);
      final pool = VoicePool(
          clock: clock,
          voiceFactory: () => voice,
          maxVoices: 1,
          warmSpareVoices: 0);
      final engine = PlaybackEngine(clock: clock, voicePool: pool);
      final state = PlaybackState(engine,
          cacheManager: PlaybackCacheManager(
              store: store, cacheDirectoryProvider: () async => path),
          localResolver: _Paths(files),
          signedAudioUrlService: SignedAudioUrlService.withRequester(
              (_) async =>
                  throw StateError('No remote source in EOF fixture')));
      final signedEnds = <String?>[];
      final ends = engine.signedQueueEnds
          .listen((clip) => signedEnds.add(clip.queueItemId));
      addTearDown(() async {
        load.release();
        await ends.cancel();
        await state.retireAccount();
        state.dispose();
        await engine.dispose();
        await clock.dispose();
      });
      await state.restore();
      await state.playQueue([
        for (var i = 0; i < files.length; i++)
          {'id': i + 1, 'title': 'Track ${i + 1}', 'duration': 1},
      ]);
      final cues = state.snapshot.cues;
      expect(plays, [(source: files.first.uri, at: 0)]);
      expect(await state.activateSignedQueueTransport(() => true), isTrue);
      expect(state.signedQueueTransportInUse, isTrue);
      expect(engine.isPlaying, isTrue);

      // Use the real signed transport's poll and completion validation. The
      // synthetic Runner reports exact same-assignment natural EOF, not Seek.
      wire.atEnd = true;
      Future<void>? deliberate;
      try {
        expect(await load.entered.future.timeout(_deadline),
            (source: files[1].uri, at: 0));
        expect(signedEnds, [cues[0].queueItemId]);
        expect(wire.calls.skip(wire.calls.indexOf('eof')),
            ['eof', 'park', 'close']);
        expect(state.signedQueueTransportInUse, isFalse);
        expect(state.snapshot.currentCueId, cues[1].cueId);
        expect(engine.positionMs, 1000);
        expect(engine.isPlaying, isFalse);
        expect(plays.skip(1), isEmpty);

        // These actual public commands cancel continuation now, but their
        // lane work cannot start until the old automatic Play leaves Load.
        deliberate = switch (intent) {
          _Intent.next => state.skipToNext(),
          _Intent.seek => state.seek(_seek),
          _Intent.uncanceled => null,
        };
      } finally {
        load.release();
      }
      if (deliberate == null) {
        // This no-op Queue lane barrier settles the automatic handoff.
        await state.returnToLegacyQueueBackend().timeout(_deadline);
        expect(state.snapshot.currentCueId, cues[1].cueId);
        expect(plays.skip(1), [(source: files[1].uri, at: 0)]);
        expect(engine.isPlaying, isTrue);
        // Once autoplay was accepted, ordinary Next and Seek keep playing
        // from their own targets; these submissions are not EOF autoplay.
        await state.skipToNext().timeout(_deadline);
        await pool.syncAt(engine.positionMs).timeout(_deadline);
        await state.seek(_seek).timeout(_deadline);
        await pool.syncAt(engine.positionMs).timeout(_deadline);
        expect(plays.skip(1), [
          (source: files[1].uri, at: 0),
          (source: files[2].uri, at: 0),
          (source: files[2].uri, at: _seek.inMilliseconds),
        ]);
      } else {
        await deliberate.timeout(_deadline);
        await pool.syncAt(engine.positionMs).timeout(_deadline);
        final submissions = plays.skip(1).toList();
        expect(
            submissions.where((play) => play == (source: files[1].uri, at: 0)),
            hasLength(0),
            reason: 'Superseded EOF must not submit Voice.play on the old '
                'successor at zero. All submissions: $submissions');
        expect(submissions, isEmpty);
        expect(engine.isPlaying, isFalse);
        expect(voice.isPlaying, isFalse);
        final index = intent == _Intent.next ? 2 : 1;
        final local = intent == _Intent.next ? 0 : _seek.inMilliseconds;
        expect(state.snapshot.currentCueId, cues[index].cueId);
        expect(engine.positionMs, index * 1000 + local);
        await state.play().timeout(_deadline);
        expect(plays.skip(1), [(source: files[index].uri, at: local)],
            reason:
                'Only the new deliberate Play may start the selected source');
        expect(engine.isPlaying, isTrue);
      }
      expect(state.playbackError, isNull);
      expect(wire.calls.where((call) => call == 'play'), ['play']);
    }, skip: enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT');
  }
}

final class _Paths implements LocalAudioArtifactResolver {
  _Paths(this.files);
  final List<File> files;

  @override
  Future<String?> localAudioPath(int trackId) async => files[trackId - 1].path;
}

final class _Load {
  _Load(this.target);
  final Uri target;
  final entered = Completer<_Submission>();
  final _released = Completer<void>();

  void release() {
    if (!_released.isCompleted) _released.complete();
  }
}

final class _Voice extends FakeVoice {
  _Voice(this.heldLoad, this.plays) : super('signed-eof-ordinary');
  final _Load heldLoad;
  final List<_Submission> plays;

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    if (source == heldLoad.target && !heldLoad.entered.isCompleted) {
      heldLoad.entered.complete((source: source, at: initialLocalPositionMs));
      await heldLoad._released.future;
    }
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> play() {
    plays.add((source: loads.last, at: currentLocalPositionMs!));
    return super.play();
  }
}

// Only the Runner boundary is synthetic. The validated Dart transport, clock,
// engine and VoicePool are the same owners used by the application's Queue.
final class _Runner {
  _Runner(this.incumbent);
  final String incumbent;
  final calls = <String>[];
  bool atEnd = false;
  static const _identity = {
    'token': 'signed-eof-test',
    'sourceId': 1,
    'generation': 1
  };
  static const _extent = {'sourceFrames': _frames, 'sourceRateHz': _rate};

  Map<String, Object> _sample(int sequence, double frame,
          {bool playing = false, bool eof = false}) =>
      {
        ..._identity,
        ..._extent,
        'assignmentSequence': 1,
        'outputEpoch': 1,
        'traversalRevision': 2,
        'structuralSequence': sequence,
        'sourceFrame': frame,
        'renderedFrames': frame.toInt(),
        'naturalEndCount': eof ? 1 : 0,
        'eof': eof,
        'playing': playing,
        'rendererPlaying': playing,
        'ready': true,
        'missingPcm': false,
      };

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method == 'snapshot' && atEnd ? 'eof' : call.method);
    if (call.method == 'prepare') {
      expect(call.arguments, {
        'path': incumbent,
        'localFileAuthorized': true,
        'sourceId': 1,
        'generation': 1,
        'baseRate': 1.0,
      });
      return {..._identity, ..._extent};
    }
    expect(call.arguments, {
      'token': _identity['token'],
      if (call.method == 'activate') 'sourceFrame': 0.0,
    });
    return switch (call.method) {
      'activate' => {..._sample(2, 0.0), 'acceptedSourceFrame': 0.0},
      'play' => _sample(3, 1.0, playing: true),
      'snapshot' => atEnd
          ? _sample(4, _frames.toDouble(), eof: true)
          : _sample(3, 1.0, playing: true),
      'park' => <String, Object>{},
      'close' => {'token': _identity['token'], 'drained': true},
      _ => throw StateError('Unexpected signed Runner call: ${call.method}'),
    };
  }
}

Uint8List _pcmWave() {
  const pcmBytes = _frames * 2;
  final bytes = Uint8List(44 + pcmBytes);
  final fields = ByteData.sublistView(bytes);
  void text(int offset, String value) =>
      bytes.setRange(offset, offset + value.length, value.codeUnits);
  void word(int offset, int value) =>
      fields.setUint32(offset, value, Endian.little);
  void short(int offset, int value) =>
      fields.setUint16(offset, value, Endian.little);
  text(0, 'RIFF');
  word(4, bytes.length - 8);
  text(8, 'WAVEfmt ');
  word(16, 16);
  short(20, 1);
  short(22, 1);
  word(24, _rate);
  word(28, _rate * 2);
  short(32, 2);
  short(34, 16);
  text(36, 'data');
  word(40, pcmBytes);
  return bytes;
}
