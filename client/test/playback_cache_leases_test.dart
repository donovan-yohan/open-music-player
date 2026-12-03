import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/cache/playback_cache_entry.dart';

import 'support/fake_playback_cache_store.dart';

SignedAudioDescriptor audio(int id, {String version = 'v1', int size = 100}) =>
    SignedAudioDescriptor(
      trackId: id,
      url: 'https://objects.example/$id?signature=$version',
      expiresAt: DateTime.utc(2030),
      storageKeyVersion: version,
      etag: version,
      sizeBytes: size,
    );

class _RecencyFaultStore extends FakePlaybackCacheStore {
  Future<void> Function(int, DateTime)? failTouch;
  Future<PlaybackCacheEntry?> Function(int)? readEntry;
  bool rejectDelete = false;
  bool rejectNextDelete = false;
  int rejectedDeletes = 0;
  final deleteAttempts = <int>[];
  final installedTracks = <int>[];

  @override
  Future<void> upsertEntry(PlaybackCacheEntry entry) async {
    installedTracks.add(entry.trackId);
    await super.upsertEntry(entry);
  }

  @override
  Future<void> deleteEntry(int trackId) async {
    deleteAttempts.add(trackId);
    if (trackId == 1 && (rejectDelete || rejectNextDelete)) {
      rejectNextDelete = false;
      rejectedDeletes++;
      throw StateError('fixture: cache row deletion failed');
    }
    await super.deleteEntry(trackId);
  }

  @override
  Future<PlaybackCacheEntry?> getEntry(int trackId) =>
      readEntry?.call(trackId) ?? super.getEntry(trackId);

  @override
  Future<void> touchEntry(int trackId, DateTime accessedAt) async {
    final fault = failTouch;
    if (fault == null) return super.touchEntry(trackId, accessedAt);
    await fault(trackId, accessedAt);
    throw StateError('fixture: recency acknowledgement failed');
  }

  Future<void> writeRecency(int trackId, DateTime accessedAt) =>
      super.touchEntry(trackId, accessedAt);
}

void main() {
  late Directory dir;
  late _RecencyFaultStore store;
  late int calls;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('cache_leases_');
    store = _RecencyFaultStore();
    calls = 0;
  });
  tearDown(() async => dir.delete(recursive: true));

  PlaybackCacheManager manager({
    int maxBytes = 300,
    AudioArtifactDownloader? downloader,
  }) =>
      PlaybackCacheManager(
        store: store,
        maxBytes: maxBytes,
        cacheDirectoryProvider: () async => dir.path,
        downloader: downloader ??
            (url, path, {cancelToken, onProgress}) async {
              calls++;
              await File(path).writeAsBytes(List.filled(100, calls));
            },
      );

  test('acquirePath pins only an exact verified current cache entry', () async {
    final cache = manager();
    await cache.warm(1, audio(1));
    final path = store.entries[1]!.localPath;
    final external = File('${dir.path}/unmanaged/1.audio');
    await external.parent.create();
    await external.writeAsBytes(List.filled(100, 9));
    expect(await cache.acquirePath(external.path), isNull);
    expect(await cache.acquirePath('$path-other'), isNull);
    expect(store.entries.containsKey(1), isTrue);
    final lease = (await cache.acquirePath(path))!;
    await cache.clear();
    expect(await File(path).exists(), isTrue);
    expect(await external.exists(), isTrue);
    await lease.release();
    expect(await File(path).exists(), isFalse);
    expect(await external.exists(), isTrue);
  });

  test('a Queue row claim stays retired after warming the same pathname',
      () async {
    final cache = manager();
    final prior = audio(1), next = audio(1, version: 'v2');
    await cache.warm(1, prior);
    final oldRow = (await cache.lookupQueueMp3(1, prior))!;
    final readable = (await oldRow.acquire())!;
    await readable.release();
    await cache.warm(1, next);
    final newRow = (await cache.lookupQueueMp3(1, next))!;
    expect(newRow.path, oldRow.path);
    expect(oldRow.isCurrent, isFalse);
    expect(await oldRow.acquire(), isNull);
    final newLease = (await newRow.acquire())!;
    expect(await File(newLease.localPath).readAsBytes(), List.filled(100, 2));
    await newLease.release();
  });

  test('Queue row custody does not require sparse legacy rows to certify DJ',
      () async {
    final cache = manager();
    final descriptor = audio(1);
    await cache.warm(1, descriptor);
    final seeded = store.entries[1]!;
    await store.upsertEntry(PlaybackCacheEntry(
        trackId: 1,
        localPath: seeded.localPath,
        fileSizeBytes: seeded.fileSizeBytes,
        lastAccessedAt: seeded.lastAccessedAt));
    final observed = (await cache.lookupQueueMp3(1, descriptor))!;
    final lease = (await observed.acquire())!;
    expect(lease.localPath, observed.path);
    expect(lease.sizeBytes, 100);
    await lease.release();
  });

  final issuedBytes = List<int>.filled(100, 1);
  final mp3 = SignedAudioDescriptor(
    trackId: 1,
    url: 'https://objects.example/1.mp3?signature=v1',
    expiresAt: DateTime.utc(2030),
    storageKeyVersion: 'v1',
    etag: md5.convert(issuedBytes).toString(),
    sizeBytes: issuedBytes.length,
    contentType: 'audio/mpeg',
  );

  group('Queue MP3 recency failure', () {
    late PlaybackCacheManager cache;
    late QueueMp3CacheRow observed;

    setUp(() async {
      cache = manager(
          maxBytes: 100,
          downloader: (url, path, {cancelToken, onProgress}) async {
            final isSelected = Uri.parse(url).path == '/1.mp3';
            await File(path).writeAsBytes(
                isSelected ? issuedBytes : List<int>.filled(100, 2));
          });
      await cache.warm(1, mp3);
      observed = (await cache.lookupQueueMp3(1, mp3))!;
      expect(await File(observed.path).readAsBytes(), issuedBytes);
    });

    test('metadata-only write still hands off an exact pin', () async {
      final before = store.entries[1]!;
      final touched = before.lastAccessedAt.add(const Duration(seconds: 1));
      store.failTouch = (id, _) => store.writeRecency(id, touched);

      final lease = await observed.acquire();
      expect(store.entries[1]!.lastAccessedAt, touched);
      expect(lease, isNotNull);
      expect(lease!.localPath, observed.path);
      final clear = await cache.clear();
      expect(clear.deferredFiles, 1);
      expect(await File(lease.localPath).readAsBytes(), issuedBytes);
      await lease.release();
      expect(await File(observed.path).exists(), isFalse);
    });

    test('absent persisted row does not borrow unmanaged bytes', () async {
      store.failTouch = (id, _) => store.deleteEntry(id);
      expect(await observed.acquire(), isNull);
      expect(store.entries, isEmpty);
      expect(observed.isCurrent, isFalse);
      expect(await File(observed.path).readAsBytes(), issuedBytes);
    });

    test('different persisted row at the same path cannot claim the pin',
        () async {
      final before = store.entries[1]!;
      store.failTouch = (id, at) => store.upsertEntry(PlaybackCacheEntry(
            trackId: id,
            localPath: before.localPath,
            fileSizeBytes: before.fileSizeBytes,
            storageKeyVersion: 'v2',
            lastAccessedAt: at,
          ));
      expect(await observed.acquire(), isNull);
      final successor = store.entries[1]!;
      expect(successor.storageKeyVersion, 'v2');
      expect(observed.isCurrent, isFalse);
      store.failTouch = null;
      final fresh = (await cache.lookupQueueMp3(1, audio(1, version: 'v2')))!;
      expect(fresh.path, observed.path);
      expect(await observed.acquire(), isNull);
      final lease = (await fresh.acquire())!;
      expect(await File(lease.localPath).readAsBytes(), issuedBytes);
      await lease.release();
    });

    test('observing a same-path successor keeps its generation independent',
        () async {
      final old = store.entries[1]!;
      await store.upsertEntry(PlaybackCacheEntry(
        trackId: old.trackId,
        localPath: old.localPath,
        fileSizeBytes: old.fileSizeBytes,
        storageKeyVersion: 'v2',
        lastAccessedAt: old.lastAccessedAt,
      ));
      final fresh = (await cache.lookupQueueMp3(1, audio(1, version: 'v2')))!;
      expect(await observed.acquire(), isNull);
      expect(observed.isCurrent, isFalse);
      expect(fresh.isCurrent, isTrue);
      final lease = (await fresh.acquire())!;
      expect(await File(lease.localPath).readAsBytes(), issuedBytes);
      await lease.release();
    });

    test('same-length corruption retires discovery but preserves a held pin',
        () async {
      final owner = (await observed.acquire())!;
      final corrupt = [...issuedBytes]..[0] = 9;
      store.failTouch = (_, __) async {
        await File(observed.path).writeAsBytes(corrupt);
      };
      try {
        expect(await observed.acquire(), isNull);
        store.failTouch = null;
        expect(await observed.acquire(), isNull);
        expect(await cache.lookupQueueMp3(1, mp3), isNull);
        expect(store.entries, isEmpty);
        expect(await cache.currentSizeBytes(), issuedBytes.length);
        expect(await File(owner.localPath).readAsBytes(), corrupt);
      } finally {
        await owner.release();
      }
      expect(await File(owner.localPath).exists(), isFalse);
      await cache.warm(1, mp3);
      final fresh = (await cache.lookupQueueMp3(1, mp3))!;
      expect(fresh.path, observed.path);
      expect(await observed.acquire(), isNull);
      final lease = (await fresh.acquire())!;
      expect(await File(lease.localPath).readAsBytes(), issuedBytes);
      await lease.release();
    });

    test('quarantined row is a read miss without retrying failed deletion',
        () async {
      final owner = (await observed.acquire())!;
      final corrupt = [...issuedBytes]..[0] = 9;
      store.failTouch = (_, __) => File(observed.path).writeAsBytes(corrupt);
      store.rejectDelete = true;
      try {
        expect(await observed.acquire(), isNull);
        expect(store.rejectedDeletes, 1);
        final retainedRow = store.entries[1];
        expect(retainedRow, isNotNull);
        store.failTouch = null;
        final changed = audio(1, version: 'v2');
        for (final descriptor in [mp3, changed, mp3]) {
          expect(await cache.get(1, descriptor), isNull);
          expect(await cache.lookupQueueMp3(1, descriptor), isNull);
          await cache.warm(1, descriptor);
        }
        expect(store.rejectedDeletes, 1);
        expect(store.entries[1], same(retainedRow));
        expect(await File(owner.localPath).readAsBytes(), corrupt);
        store.rejectDelete = false;
        final cleared = await cache.clear();
        expect(cleared.deferredFiles, 1);
        expect(await File(owner.localPath).readAsBytes(), corrupt);
      } finally {
        await owner.release();
      }
      expect(await File(owner.localPath).exists(), isFalse);
      await cache.warm(1, mp3);
      final fresh = (await cache.lookupQueueMp3(1, mp3))!;
      expect(await observed.acquire(), isNull);
      final lease = (await fresh.acquire())!;
      expect(await File(lease.localPath).readAsBytes(), issuedBytes);
      await lease.release();
    });

    test(
        'size change during recency recovery is not a confirmed digest mismatch',
        () async {
      store.failTouch = (_, __) => File(observed.path).writeAsBytes([9]);
      expect(await observed.acquire(), isNull);
      expect(observed.isCurrent, isTrue);
      expect(store.entries.containsKey(1), isTrue);
      expect(await File(observed.path).readAsBytes(), [9]);
    });

    test('same-path successor at final corruption admission is not deleted',
        () async {
      final entered = Completer<void>(), release = Completer<void>();
      final before = store.entries[1]!;
      final successor = PlaybackCacheEntry(
        trackId: 1,
        localPath: before.localPath,
        fileSizeBytes: before.fileSizeBytes,
        storageKeyVersion: 'v2',
        lastAccessedAt: before.lastAccessedAt,
      );
      var readsAfterFailure = 0;
      store.failTouch = (_, __) async {
        await File(observed.path).writeAsBytes([...issuedBytes]..[0] = 9);
        store.readEntry = (id) async {
          if (++readsAfterFailure == 2) {
            entered.complete();
            await release.future;
          }
          return store.entries[id];
        };
      };
      final acquiring = observed.acquire();
      try {
        await entered.future.timeout(const Duration(seconds: 3));
        await File(observed.path).writeAsBytes(issuedBytes);
        await store.upsertEntry(successor);
      } finally {
        release.complete();
        await acquiring;
      }
      expect(await acquiring, isNull);
      expect(observed.isCurrent, isFalse);
      expect(store.entries[1], same(successor));
      expect(await File(observed.path).readAsBytes(), issuedBytes);
    });

    test('Clear Cache retires a held recency failure before pinning', () async {
      final entered = Completer<void>(), release = Completer<void>();
      store.failTouch = (_, __) {
        entered.complete();
        return release.future;
      };
      final acquiring = observed.acquire();
      await entered.future;
      final clearing = cache.clear();
      release.complete();
      expect(await acquiring, isNull);
      expect((await clearing).isComplete, isTrue);
      expect(observed.isCurrent, isFalse);
      expect(await File(observed.path).exists(), isFalse);
    });

    test('eviction and same-path rewarm cannot revive the old row', () async {
      await cache.warm(2, audio(2), protect: {2});
      expect(store.entries.keys, [2]);
      await cache.warm(1, mp3, protect: {1});
      final fresh = (await cache.lookupQueueMp3(1, mp3))!;
      expect(fresh.path, observed.path);
      expect(observed.isCurrent, isFalse);
      expect(await observed.acquire(), isNull);
      final lease = (await fresh.acquire())!;
      expect(await File(lease.localPath).readAsBytes(), issuedBytes);
      await lease.release();
    });
  });

  group('Quarantined playback cache capacity', () {
    final corrupt = [...issuedBytes]..[0] = 9;

    Future<PlaybackCacheLease> quarantine(PlaybackCacheManager cache,
        {bool persistent = false}) async {
      final observed = (await cache.lookupQueueMp3(1, mp3))!;
      final owner = (await observed.acquire())!;
      store.rejectDelete = persistent;
      store.rejectNextDelete = !persistent;
      store.failTouch = (_, __) => File(observed.path).writeAsBytes(corrupt);
      try {
        expect(await observed.acquire(), isNull);
        expect(store.deleteAttempts, [1]);
        expect(store.rejectedDeletes, 1);
        expect(observed.isCurrent, isFalse);
        return owner;
      } catch (_) {
        await owner.release();
        rethrow;
      } finally {
        store.failTouch = null;
      }
    }

    for (final persistent in [false, true]) {
      final failure = persistent ? 'persistent' : 'fail-once';
      test('$failure deletion: cross-track warm counts quarantined bytes',
          () async {
        final cache = manager();
        await cache.warm(1, mp3);
        await cache.warm(2, audio(2));
        final retired = (await cache.acquire(2, audio(2)))!;
        try {
          await cache.warm(2, audio(2, version: 'v2'));
          final healthy = store.entries[2]!;
          store.deleteAttempts.clear(); // The healthy replacement is complete.
          await (await quarantine(cache, persistent: persistent)).release();
          // Make the retained corrupt row the first LRU candidate, independent
          // of wall-clock resolution and the fixture's prior lease touches.
          await store.writeRecency(1, DateTime.utc(2000));
          final quarantined = store.entries[1]!;
          expect(await cache.currentSizeBytes(), 300);

          store.installedTracks.clear();
          final priorCalls = calls;
          await cache.warm(3, audio(3), protect: {2});
          expect(calls, priorCalls + 1);
          expect({
            'delete attempts': store.deleteAttempts,
            'installed tracks': store.installedTracks,
            'committed bytes': await cache.currentSizeBytes(),
          }, {
            'delete attempts': [1],
            'installed tracks': <int>[],
            'committed bytes': 300,
          });
          expect(store.entries[1], same(quarantined));
          expect(store.entries[2], same(healthy));
          expect(await File(quarantined.localPath).readAsBytes(), corrupt);
          expect(
              await File(healthy.localPath).readAsBytes(), List.filled(100, 3));
          expect(
              (await dir.list().toList()).map((file) => file.path),
              unorderedEquals([
                quarantined.localPath,
                healthy.localPath,
                retired.localPath
              ]));

          await cache.warm(3, audio(3));
          expect(store.deleteAttempts, [1, 2]);
          expect(store.installedTracks, [3]);
          expect(store.entries[1], same(quarantined));
          expect(store.entries[2], isNull);
          expect(await File(healthy.localPath).exists(), isFalse);
          expect(await File(quarantined.localPath).readAsBytes(), corrupt);
          expect(
              await File(retired.localPath).readAsBytes(), List.filled(100, 2));
          expect(await cache.currentSizeBytes(), 300);
          expect(await cache.get(3, audio(3)), store.entries[3]!.localPath);

          store.rejectDelete = false;
          final result = await cache.clear();
          expect(store.deleteAttempts.where((id) => id == 1), [1, 1]);
          expect(result.deferredFiles, 1);
          expect(result.failedFiles, 0);
          expect(await File(quarantined.localPath).exists(), isFalse);
        } finally {
          await retired.release();
        }
        expect(await cache.currentSizeBytes(), 0);
        expect(await dir.list().toList(), isEmpty);
      });
    }

    test('one fixed charge for a quarantined row also pinned and protected',
        () async {
      final cache = manager(maxBytes: 200);
      await cache.warm(1, mp3);
      final owner = await quarantine(cache);
      try {
        await cache.warm(2, audio(2), protect: {1});
        expect(store.deleteAttempts, [1]);
        expect(await File(owner.localPath).readAsBytes(), corrupt);
        expect(await cache.get(2, audio(2)), store.entries[2]!.localPath);
        expect(await cache.currentSizeBytes(), 200);
      } finally {
        await owner.release();
      }
    });

    test('a changed exact row at the same path remains eligible for LRU',
        () async {
      final cache = manager(maxBytes: 100);
      await cache.warm(1, mp3);
      await (await quarantine(cache)).release();
      final path = store.entries[1]!.localPath;
      await File(path).writeAsBytes(issuedBytes);
      await store.upsertEntry(PlaybackCacheEntry(
        trackId: 1,
        localPath: path,
        fileSizeBytes: 100,
        storageKeyVersion: 'v2',
        lastAccessedAt: DateTime.utc(2000),
      ));
      expect(await cache.get(1, audio(1, version: 'v2')), path);

      await cache.warm(2, audio(2));
      expect(store.deleteAttempts, [1, 1]);
      expect(store.rejectedDeletes, 1);
      expect(store.entries.keys, [2]);
      expect(await File(path).exists(), isFalse);
      expect(await cache.get(2, audio(2)), store.entries[2]!.localPath);
      expect(await cache.currentSizeBytes(), 100);
    });

    test('cross-track warm never overwrites a quarantined pathname', () async {
      final cache = manager();
      await cache.warm(1, mp3);
      final seeded = store.entries[1]!;
      // A persisted row owns its stored path, even if it is not the name the
      // current warmer would generate for that track.
      final path = '${dir.path}/2.mp3';
      await File(seeded.localPath).rename(path);
      await store.upsertEntry(PlaybackCacheEntry(
        trackId: 1,
        localPath: path,
        fileSizeBytes: seeded.fileSizeBytes,
        storageKeyVersion: seeded.storageKeyVersion,
        etag: seeded.etag,
        expectedSizeBytes: seeded.expectedSizeBytes,
        urlIdentity: seeded.urlIdentity,
        lastAccessedAt: seeded.lastAccessedAt,
      ));
      await (await quarantine(cache)).release();
      final next = SignedAudioDescriptor(
        trackId: 2,
        url: 'https://objects.example/2.mp3',
        expiresAt: DateTime.utc(2030),
        sizeBytes: 100,
        contentType: 'audio/mpeg',
      );
      await cache.warm(2, next);
      expect(store.deleteAttempts, [1]);
      expect(await File(path).readAsBytes(), corrupt);
      final nextPath = store.entries[2]!.localPath;
      expect(nextPath, isNot(path));
      expect(await cache.get(2, next), nextPath);
      expect(await cache.currentSizeBytes(), 200);
    });
  });

  test('acquirePath rejects changed bytes without invalidating the row',
      () async {
    final cache = manager();
    await cache.warm(1, audio(1));
    final entry = store.entries[1]!;
    await File(entry.localPath).writeAsBytes([1]);
    expect(await cache.acquirePath(entry.localPath), isNull);
    expect(store.entries[1], same(entry));
    expect(await File(entry.localPath).exists(), isTrue);
  });

  test(
      'same-identity concurrent preparation has independent pins with one transfer',
      () async {
    final started = Completer<void>();
    final gate = Completer<void>();
    final cache =
        manager(downloader: (url, path, {cancelToken, onProgress}) async {
      calls++;
      started.complete();
      await gate.future;
      await File(path).writeAsBytes(List.filled(100, 1));
    });
    final first = cache.warmAndAcquire(1, audio(1));
    await started.future;
    final second = cache.warmAndAcquire(1, audio(1));
    gate.complete();
    final leases = await Future.wait([first, second]);
    expect(calls, 1);
    await cache.clear();
    await leases[0]!.release();
    expect(await File(leases[1]!.localPath).exists(), isTrue);
    await leases[1]!.release();
    expect(await File(leases[1]!.localPath).exists(), isFalse);
  });

  test('empty stored bytes never become a verified lease', () async {
    final cache = manager();
    await cache.warm(1, audio(1));
    final entry = store.entries[1]!;
    await File(entry.localPath).writeAsBytes([]);
    store.entries[1] = PlaybackCacheEntry(
      trackId: 1,
      localPath: entry.localPath,
      fileSizeBytes: 0,
      lastAccessedAt: DateTime.utc(2026),
    );
    expect(await cache.acquire(1, audio(1)), isNull);
  });

  test('overlapping version preparation hands each caller its own version pin',
      () async {
    final started = Completer<void>();
    final gate = Completer<void>();
    final cache =
        manager(downloader: (url, path, {cancelToken, onProgress}) async {
      calls++;
      if (calls == 1) {
        started.complete();
        await gate.future;
      }
      await File(path).writeAsBytes(List.filled(100, calls));
    });
    final first = cache.warmAndAcquire(1, audio(1));
    await started.future;
    final second = cache.warmAndAcquire(1, audio(1, version: 'v2'));
    gate.complete();
    final leases = await Future.wait([first, second]);
    expect(leases.every((lease) => lease != null), isTrue);
    expect(leases[0]!.localPath, isNot(leases[1]!.localPath));
    expect((await File(leases[0]!.localPath).readAsBytes()).first, 1);
    expect((await File(leases[1]!.localPath).readAsBytes()).first, 2);
    await leases[0]!.release();
    await leases[1]!.release();
  });

  test(
      'cancel releases an incoming reservation before a shared transfer finishes',
      () async {
    final started = Completer<void>();
    final gate = Completer<void>();
    final cache =
        manager(downloader: (url, path, {cancelToken, onProgress}) async {
      started.complete();
      await gate.future;
      await File(path).writeAsBytes(List.filled(100, 1));
    });
    final token = CancelToken();
    final pending = cache.warmAndAcquire(1, audio(1), cancelToken: token);
    await started.future;
    token.cancel();
    expect(await pending.timeout(const Duration(seconds: 1)), isNull);
    gate.complete();
    await cache.warm(1, audio(1));
    expect((await cache.clear()).isComplete, isTrue);
  });

  test('warmAndAcquire pins an incoming file before another warm can evict it',
      () async {
    final cache = manager(maxBytes: 100);
    final incoming = cache.warmAndAcquire(1, audio(1));
    final lease = (await incoming)!;
    await cache.warm(2, audio(2));
    expect(await File(lease.localPath).exists(), isTrue);
    expect(store.entries.containsKey(1), isTrue);
    expect(store.entries.containsKey(2), isFalse);
    await lease.release();
  });

  test('different versions in flight do not incorrectly deduplicate', () async {
    final started = Completer<void>();
    final gate = Completer<void>();
    final cache =
        manager(downloader: (url, path, {cancelToken, onProgress}) async {
      calls++;
      if (calls == 1) {
        started.complete();
        await gate.future;
      }
      await File(path).writeAsBytes(List.filled(100, calls));
    });
    final first = cache.warm(1, audio(1));
    await started.future;
    final second = cache.warm(1, audio(1, version: 'v2'));
    gate.complete();
    await Future.wait([first, second]);
    expect(calls, 2);
    expect(await cache.get(1, audio(1, version: 'v2')), isNotNull);
  });

  test('clear fences an already running warm and it cannot repopulate later',
      () async {
    final started = Completer<void>();
    final gate = Completer<void>();
    final cache =
        manager(downloader: (url, path, {cancelToken, onProgress}) async {
      started.complete();
      await gate.future;
      await File(path).writeAsBytes(List.filled(100, 1));
    });
    final warm = cache.warm(1, audio(1));
    await started.future;
    final cleared = await cache.clear();
    expect(cleared.isComplete, isFalse);
    expect(cleared.pendingTransfers, 1);
    gate.complete();
    await warm;
    expect(store.entries, isEmpty);
    expect(await dir.list().toList(), isEmpty);
  });

  test('live pins defeat eviction and insufficient space rejects only the warm',
      () async {
    final cache = manager(maxBytes: 100);
    await cache.warm(1, audio(1));
    final lease = (await cache.acquire(1, audio(1)))!;
    await cache.warm(2, audio(2));
    expect(store.entries.containsKey(1), isTrue);
    expect(store.entries.containsKey(2), isFalse);
    expect(await File(lease.localPath).exists(), isTrue);
    expect(await cache.currentSizeBytes(), 100);
    await lease.release();
  });

  test(
      'replacement never overwrites a leased version and accounts retired bytes',
      () async {
    final cache = manager();
    await cache.warm(1, audio(1));
    final lease = (await cache.acquire(1, audio(1)))!;
    final before = await File(lease.localPath).readAsBytes();
    await cache.warm(1, audio(1, version: 'v2'));
    final next = (await cache.acquire(1, audio(1, version: 'v2')))!;
    expect(next.localPath, isNot(lease.localPath));
    expect(await File(lease.localPath).readAsBytes(), before);
    expect(await cache.currentSizeBytes(), 200);
    await lease.release();
    expect(await File(lease.localPath).exists(), isFalse);
    expect(await cache.currentSizeBytes(), 100);
    expect(await File(next.localPath).exists(), isTrue);
    await next.release();
  });

  test('clear defers pinned bytes until the last independent lease releases',
      () async {
    final cache = manager();
    await cache.warm(1, audio(1));
    final first = (await cache.acquire(1, audio(1)))!;
    final second = (await cache.acquire(1, audio(1)))!;
    expect(first.localPath, second.localPath);
    final result = await cache.clear();
    expect(result.deferredFiles, 1);
    expect(result.deferredBytes, 100);
    expect(result.isComplete, isFalse);
    expect(store.entries, isEmpty);
    expect(await cache.currentSizeBytes(), 100);
    expect(await File(first.localPath).exists(), isTrue);
    await first.release();
    await first.release(); // Idempotent; cannot release the second owner's pin.
    expect(await File(second.localPath).exists(), isTrue);
    await second.release();
    expect(await File(second.localPath).exists(), isFalse);
    expect(await cache.currentSizeBytes(), 0);
  });
}
