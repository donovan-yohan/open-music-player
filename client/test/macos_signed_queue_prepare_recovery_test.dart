import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/cache/playback_cache_entry.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/engine/macos_signed_queue_transport.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/models/timeline_clip.dart';

import 'support/fake_playback_cache_store.dart';
import 'support/signed_queue_build.dart';

const _channel = MethodChannel('soundq/signed_queue_transport');
const _token = '00000000-0000-4000-8000-000000000001';
const _enabled = signedQueueInBuild;
const _skip = _enabled ? false : 'requires SOUNDQ_SIGNED_QUEUE_TRANSPORT';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('off-profile Prepare leaves the local WAV unpinned and sends no wire',
      () async {
    if (_enabled) debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final f = await _Fixture.create();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call.method);
      return null;
    });
    expect(macosSignedQueueEnabled, isFalse);
    expect(await f.prepare(), isNull);
    await f.transport.retryParkedClose();
    expect(f.transport.hasCustody, isFalse);
    expect((await f.cache.clear()).deferredFiles, 0);
    expect(await f.file.exists(), isFalse);
    expect(calls, isEmpty);
  });

  test(
    'lost accepted Prepare retries only exact drain and retires its WAV',
    () async {
      final f = await _Fixture.create();
      final accepted = Completer<Map<String, Object?>>();
      final lateReply = Completer<void>();
      final expiredRecoveryReply = Completer<void>();
      addTearDown(() {
        if (!lateReply.isCompleted) lateReply.complete();
        if (!expiredRecoveryReply.isCompleted) expiredRecoveryReply.complete();
      });
      final recoveryEntered = Completer<void>();
      final drainReceipt = Completer<Map<String, Object?>>();
      addTearDown(() {
        if (!drainReceipt.isCompleted) drainReceipt.complete({});
      });
      final calls = <String>[];
      var recoveries = 0;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        final args = Map<String, Object?>.from(call.arguments as Map);
        if (call.method == 'prepare') {
          expect(args['path'], f.file.path);
          // Producer accepts and owns the WAV before the response is withheld.
          accepted.complete({
            'prepareRequestId': args['prepareRequestId'],
            'sourceId': args['sourceId'],
            'generation': args['generation'],
          });
          await lateReply.future;
          return f.prepared(args);
        }
        expect(call.method, 'recoverPrepare');
        final key = await accepted.future;
        expect(args, key);
        final drained = {...key, 'status': 'drained'};
        switch (++recoveries) {
          case 1:
            throw MissingPluginException(); // An old Runner cannot prove drain.
          case 2:
            return {...key, 'status': 'unknown'};
          case 3:
            throw PlatformException(code: 'close_failed', details: key);
          case 4:
            return {...drained, 'prepareRequestId': _token};
          case 5:
            return {...drained, 'sourceId': 20};
          case 6:
            return {...drained, 'generation': 2};
          case 7:
            await expiredRecoveryReply.future;
            return drained;
          default:
            recoveryEntered.complete();
            return drainReceipt.future;
        }
      });

      final preparing = expectLater(
        f.prepare(),
        throwsA(isA<TimeoutException>()),
      );
      final key = await accepted.future;
      expect(
        await f.cache.clear(),
        isA<PlaybackCacheClearResult>().having(
          (r) => r.deferredFiles,
          'pins',
          1,
        ),
      );
      expect(await f.file.exists(), true);
      await preparing;
      expect(lateReply.isCompleted, false);
      expect(f.transport.hasCustody, true);
      expect(calls, ['prepare']);
      expect(await f.prepare(), isNull); // No reopening or restaging.

      final replacement = await f.sameTrackReplacement();
      for (final failure in [
        isA<MissingPluginException>(),
        isA<StateError>(),
        isA<PlatformException>(),
        isA<StateError>(),
        isA<StateError>(),
        isA<StateError>(),
        isA<TimeoutException>(),
      ]) {
        await expectLater(f.transport.retryParkedClose(), throwsA(failure));
        expect(f.transport.hasCustody, true);
        expect(await f.file.exists(), true);
        expect(
          await f.cache.currentSizeBytes(),
          await f.file.length() + await replacement.length(),
        );
      }

      expect(key['prepareRequestId'], matches(r'^[a-f0-9-]{36}$'));
      expiredRecoveryReply.complete();
      final closing = f.transport.retryParkedClose();
      await recoveryEntered.future;
      final concurrent = f.transport.retryParkedClose();
      expect(f.transport.hasCustody, true);
      expect(await f.file.exists(), true);
      expect(recoveries, 8);
      expect(lateReply.isCompleted, false);
      drainReceipt.complete({...key, 'status': 'drained'});
      await Future.wait([closing, concurrent]);
      lateReply.complete(); // The original success is too late to adopt.
      expect(f.transport.hasCustody, false);
      expect(await f.file.exists(), false);
      expect(await replacement.exists(), true);
      expect(await f.cache.currentSizeBytes(), await replacement.length());
      await f.transport.retryParkedClose();
      expect(calls, ['prepare', ...List.filled(8, 'recoverPrepare')]);
    },
    skip: _skip,
  );

  test(
    'ambiguous error waits for exact proved Prepare non-admission',
    () async {
      final f = await _Fixture.create();
      late Map<String, Object?> key;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        final args = Map<String, Object?>.from(call.arguments as Map);
        if (call.method == 'prepare') {
          key = {
            'prepareRequestId': args['prepareRequestId'],
            'sourceId': args['sourceId'],
            'generation': args['generation'],
          };
          throw PlatformException(code: 'transport_lost', details: {});
        }
        expect(call.method, 'recoverPrepare');
        expect(args, key);
        return {...key, 'status': 'not_admitted'};
      });
      await expectLater(f.prepare(), throwsA(isA<PlatformException>()));
      expect((await f.cache.clear()).deferredFiles, 1);
      expect(await f.file.exists(), true);
      expect(f.transport.hasCustody, true);
      await f.transport.retryParkedClose();
      expect(f.transport.hasCustody, false);
      expect(await f.file.exists(), false);
      expect(calls, ['prepare', 'recoverPrepare']);
    },
    skip: _skip,
  );

  test(
    'wrong direct Prepare key cannot close a foreign Runner token',
    () async {
      final f = await _Fixture.create();
      final calls = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        final args = Map<String, Object?>.from(call.arguments as Map);
        if (call.method == 'prepare') {
          return {...f.prepared(args), 'prepareRequestId': _token};
        }
        throw MissingPluginException();
      });
      await expectLater(f.prepare(), throwsA(isA<StateError>()));
      expect((await f.cache.clear()).deferredFiles, 1);
      await expectLater(
        f.transport.retryParkedClose(),
        throwsA(isA<MissingPluginException>()),
      );
      expect(f.transport.hasCustody, true);
      expect(await f.file.exists(), true);
      expect(calls, ['prepare', 'recoverPrepare']);
    },
    skip: _skip,
  );

  test('old Runner direct Prepare and token Close stay compatible', () async {
    final f = await _Fixture.create();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call.method);
      final args = Map<String, Object?>.from(call.arguments as Map);
      if (call.method == 'prepare') {
        return f.prepared(args)..remove('prepareRequestId');
      }
      expect(args, {'token': _token});
      return {'token': _token, 'drained': true};
    });
    final prepared = await f.prepare();
    expect(prepared, isNotNull);
    expect((await f.cache.clear()).deferredFiles, 1);
    await prepared!.close();
    expect(await f.file.exists(), false);
    expect(f.transport.hasCustody, false);
    expect(calls, ['prepare', 'park', 'close']);
  }, skip: _skip);
}

class _Fixture {
  _Fixture(this.file, this.cache, this.store)
      : transport = MacosSignedQueueTransport(cache);

  final File file;
  final PlaybackCacheManager cache;
  final FakePlaybackCacheStore store;
  final MacosSignedQueueTransport transport;

  static Future<_Fixture> create() async {
    final root = await Directory.systemTemp.createTemp('prepare-recovery-');
    addTearDown(() => root.delete(recursive: true));
    final path = await root.resolveSymbolicLinks();
    final file = File('$path/original.wav');
    const frames = 48000;
    final data = ByteData(44 + frames * 4);
    final bytes = data.buffer.asUint8List();
    void text(int offset, String value) =>
        bytes.setRange(offset, offset + value.length, value.codeUnits);
    void u16(int offset, int value) =>
        data.setUint16(offset, value, Endian.little);
    void u32(int offset, int value) =>
        data.setUint32(offset, value, Endian.little);
    text(0, 'RIFF');
    u32(4, bytes.length - 8);
    text(8, 'WAVEfmt ');
    u32(16, 16);
    u16(20, 1);
    u16(22, 2);
    u32(24, frames);
    u32(28, frames * 4);
    u16(32, 4);
    u16(34, 16);
    text(36, 'data');
    u32(40, frames * 4);
    await file.writeAsBytes(bytes);
    final store = FakePlaybackCacheStore();
    final cache = PlaybackCacheManager(
      store: store,
      downloader: (_, __, {cancelToken, onProgress}) async =>
          throw StateError('No network in Prepare recovery fixture'),
      cacheDirectoryProvider: () async => path,
    );
    final f = _Fixture(file, cache, store);
    await f.record(file);
    return f;
  }

  Future<void> record(File file) async => store.upsertEntry(
        PlaybackCacheEntry(
          trackId: 19,
          localPath: file.path,
          fileSizeBytes: await file.length(),
          lastAccessedAt: DateTime.utc(2026),
        ),
      );

  Future<File> sameTrackReplacement() async {
    final copy = await file.copy('${file.parent.path}/replacement.wav');
    await record(copy);
    return copy;
  }

  Future<SignedQueueBackend?> prepare() => transport.prepare(
        MixClip(
          placement: TimelineClip.clamped(
            id: 'prepare-cue',
            trackId: '19',
            sourceDurationMs: 1000,
            sourceStartMs: 0,
            sourceEndMs: 1000,
            timelineStartMs: 0,
          ),
          queueItemId: 'prepare-occurrence',
          audioSourceRef: file.uri.toString(),
        ),
        MediaItem(
            id: '19', title: 'Private WAV', extras: {'localPath': file.path}),
        () => true,
      );

  Map<String, Object?> prepared(Map<String, Object?> args) => {
        'token': _token,
        'prepareRequestId': args['prepareRequestId'],
        'sourceId': args['sourceId'],
        'generation': args['generation'],
        'sourceRateHz': 48000,
        'sourceFrames': 48000,
      };
}
