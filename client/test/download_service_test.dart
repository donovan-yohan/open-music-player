import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/download/download_service.dart';
import 'package:open_music_player/core/download/download_state.dart';
import 'package:open_music_player/shared/models/models.dart';

import 'support/fake_offline_download_store.dart';
import 'support/fake_playback_cache_store.dart';

class _DownloadDb extends FakeOfflineDownloadStore {
  int listReads = 0;
  Future<void> Function()? afterListRead;
  Future<void> Function()? beforeFailure;

  @override
  Future<void> updateDownloadStatus(
    int trackId,
    DownloadStatus status, {
    double? progress,
    String? error,
  }) async {
    if (status == DownloadStatus.failed) await beforeFailure?.call();
    await super.updateDownloadStatus(trackId, status,
        progress: progress, error: error);
  }

  @override
  Future<List<DownloadedTrack>> getAllDownloadedTracks() async {
    listReads++;
    final rows = await super.getAllDownloadedTracks();
    await afterListRead?.call();
    return rows;
  }
}

void main() {
  late Directory tempDir;
  late FakeOfflineDownloadStore store;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('omp_dl_test_');
    store = FakeOfflineDownloadStore();
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Track makeTrack(int id, {int? fileSizeBytes, String title = 'Track'}) {
    return Track(
      id: id,
      identityHash: 'hash-$id',
      title: title,
      fileSizeBytes: fileSizeBytes,
      createdAt: DateTime.utc(2026, 1, 1),
      updatedAt: DateTime.utc(2026, 1, 1),
    );
  }

  SignedAudioUrlService signedService({
    int? sizeBytes = 100,
    String? etag = 'etag-1',
    String? storageKeyVersion = 'v1',
  }) {
    return SignedAudioUrlService.withRequester((body) async {
      final ids = (body['trackIds'] as List).cast<int>();
      return {
        'urls': [
          for (final id in ids)
            {
              'trackId': id,
              'url': 'https://objects.example/track-$id',
              'contentType': 'audio/mpeg',
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(minutes: 10))
                  .toIso8601String(),
              if (sizeBytes != null) 'sizeBytes': sizeBytes,
              if (etag != null) 'etag': etag,
              if (storageKeyVersion != null)
                'storageKeyVersion': storageKeyVersion,
            },
        ],
      };
    });
  }

  AudioArtifactDownloader writeBytes(int count, {List<String>? transfers}) {
    return (
      String url,
      String destinationPath, {
      CancelToken? cancelToken,
      void Function(int received, int total)? onProgress,
    }) async {
      transfers?.add(destinationPath);
      await File(destinationPath).writeAsBytes(List.filled(count, 0x41));
      onProgress?.call(count, count);
    };
  }

  DownloadService service({
    required AudioArtifactDownloader downloader,
    SignedAudioUrlService? signed,
  }) {
    return DownloadService(
      db: store,
      signedAudioUrlService: signed ?? signedService(),
      downloader: downloader,
      downloadDirectoryProvider: () async => tempDir.path,
    );
  }

  group('completed-state integrity', () {
    test('records a validated artifact and reports it completed', () async {
      final svc = service(downloader: writeBytes(100));

      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));

      final row = store.downloads[1]!;
      expect(row.status, DownloadStatus.completed);
      expect(row.fileSizeBytes, 100);
      expect(row.expectedSizeBytes, 100);
      expect(row.etag, 'etag-1');
      expect(row.storageKeyVersion, 'v1');

      final path = await svc.localAudioPath(1);
      expect(path, isNotNull);
      // Path is a stable function of track id (no mutable title), so a retitle
      // re-download overwrites instead of orphaning.
      expect(path!.endsWith('/1.mp3'), isTrue);
      expect(await File(path).exists(), isTrue);
      // No stray .part file is left at the staging path.
      expect(await File('$path.part').exists(), isFalse);
      expect(await svc.isDownloaded(1), isTrue);
      expect(store.libraryTrackIds, contains(1));
    });

    test('throttles persisted progress updates while preserving completion',
        () async {
      final svc = service(
        downloader: (
          String url,
          String destinationPath, {
          CancelToken? cancelToken,
          void Function(int received, int total)? onProgress,
        }) async {
          for (var received = 1; received <= 100; received++) {
            onProgress?.call(received, 100);
          }
          await File(destinationPath).writeAsBytes(List.filled(100, 0x41));
        },
      );

      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));

      expect(store.downloads[1]!.status, DownloadStatus.completed);
      expect(store.downloads[1]!.progress, 1.0);
      // 100 raw callbacks should not become 100 SQLite writes. The exact count
      // is intentionally loose to avoid coupling this test to floating point
      // threshold boundaries; the contract is bounded write amplification.
      expect(store.statusUpdateCount, lessThan(30));
    });

    test(
        'a missing file downgrades the completed row and stops reporting '
        'it as downloaded', () async {
      final svc = service(downloader: writeBytes(100));
      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));

      final path = (await svc.localAudioPath(1))!;
      await File(path).delete();

      expect(await svc.localAudioPath(1), isNull);
      expect(store.downloads[1]!.status, DownloadStatus.failed);
      expect(await svc.isDownloaded(1), isFalse);
      // The library track itself is untouched.
      expect(store.tracks.containsKey(1), isTrue);
    });

    test('a short transfer fails integrity and leaves no completed row or file',
        () async {
      // Descriptor advertises 100 bytes but only 50 arrive.
      final svc = service(downloader: writeBytes(50), signed: signedService());

      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));

      final row = store.downloads[1]!;
      expect(row.status, DownloadStatus.failed);
      expect(row.error, contains('incomplete'));

      final localPath = '${tempDir.path}/1.mp3';
      expect(await File(localPath).exists(), isFalse);
      expect(await File('$localPath.part').exists(), isFalse);
    });

    test('falls back to the library size when the descriptor omits size',
        () async {
      // Descriptor carries no size; the library track size (100) must still
      // catch a truncated transfer instead of marking it completed.
      final svc = service(
        downloader: writeBytes(50),
        signed: signedService(sizeBytes: null),
      );

      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));

      final row = store.downloads[1]!;
      expect(row.status, DownloadStatus.failed);
      expect(row.error, contains('incomplete'));
      expect(await File('${tempDir.path}/1.mp3').exists(), isFalse);
    });

    test('records the library size as expected size when descriptor omits it',
        () async {
      final svc = service(
        downloader: writeBytes(100),
        signed: signedService(sizeBytes: null),
      );

      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));

      final row = store.downloads[1]!;
      expect(row.status, DownloadStatus.completed);
      // The library-provided size is retained rather than discarded as null.
      expect(row.expectedSizeBytes, 100);
    });
  });

  group('descriptor staleness invalidation', () {
    test('a changed etag invalidates the artifact and forces redownload',
        () async {
      final svc = service(downloader: writeBytes(100));
      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));
      final path = (await svc.localAudioPath(1))!;

      final stale = SignedAudioDescriptor(
        trackId: 1,
        url: 'https://objects.example/track-1',
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 10)),
        etag: 'etag-2', // changed
        storageKeyVersion: 'v1',
        sizeBytes: 100,
      );

      expect(await svc.validateAgainstDescriptor(1, stale), isFalse);
      expect(store.downloads[1]!.status, DownloadStatus.failed);
      expect(await File(path).exists(), isFalse);
    });

    test('a changed storage key version invalidates the artifact', () async {
      final svc = service(downloader: writeBytes(100));
      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));

      final stale = SignedAudioDescriptor(
        trackId: 1,
        url: 'https://objects.example/track-1',
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 10)),
        etag: 'etag-1',
        storageKeyVersion: 'v2', // changed
        sizeBytes: 100,
      );

      expect(await svc.validateAgainstDescriptor(1, stale), isFalse);
      expect(store.downloads[1]!.status, DownloadStatus.failed);
    });

    test('a matching descriptor keeps the completed artifact valid', () async {
      final svc = service(downloader: writeBytes(100));
      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));

      final fresh = SignedAudioDescriptor(
        trackId: 1,
        url: 'https://objects.example/track-1',
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 10)),
        etag: 'etag-1',
        storageKeyVersion: 'v1',
        sizeBytes: 100,
      );

      expect(await svc.validateAgainstDescriptor(1, fresh), isTrue);
      expect(store.downloads[1]!.status, DownloadStatus.completed);
      expect(await svc.localAudioPath(1), isNotNull);
    });

    test('absent descriptor identity fields never trigger false invalidation',
        () async {
      // Backend omitted etag/size on download; a later descriptor also omits
      // them. Nothing to compare, so the artifact stays valid.
      final svc = service(
        downloader: writeBytes(100),
        signed:
            signedService(sizeBytes: null, etag: null, storageKeyVersion: null),
      );
      await svc.downloadTrack(makeTrack(1));

      final fresh = SignedAudioDescriptor(
        trackId: 1,
        url: 'https://objects.example/track-1',
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 10)),
      );

      expect(await svc.validateAgainstDescriptor(1, fresh), isTrue);
      expect(store.downloads[1]!.status, DownloadStatus.completed);
    });
  });

  group('cancel / delete / retry lifecycle', () {
    test('a cancelled download removes the row and its partial file', () async {
      Future<void> cancelling(
        String url,
        String destinationPath, {
        CancelToken? cancelToken,
        void Function(int received, int total)? onProgress,
      }) async {
        // Simulate a partially written file before cancellation.
        await File(destinationPath).writeAsBytes(List.filled(30, 0x41));
        throw DioException(
          requestOptions: RequestOptions(path: url),
          type: DioExceptionType.cancel,
        );
      }

      final svc = service(downloader: cancelling);

      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));

      expect(store.downloads.containsKey(1), isFalse);
      final localPath = '${tempDir.path}/1.mp3';
      expect(await File('$localPath.part').exists(), isFalse);
      expect(await File(localPath).exists(), isFalse);
    });

    test('delete during a near-complete in-flight download leaves no orphan',
        () async {
      // Cooperative cancel: the transfer finishes its bytes and returns
      // normally even after delete fires. Nothing must survive on disk.
      final started = Completer<void>();
      final release = Completer<void>();
      Future<void> gated(
        String url,
        String destinationPath, {
        CancelToken? cancelToken,
        void Function(int received, int total)? onProgress,
      }) async {
        await File(destinationPath).writeAsBytes(List.filled(100, 0x41));
        if (!started.isCompleted) started.complete();
        await release.future;
      }

      final svc = service(downloader: gated);
      final dl = svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));
      await started.future;

      final del = svc.deleteDownload(1);
      release.complete();
      await Future.wait([dl, del]);

      expect(store.downloads.containsKey(1), isFalse);
      expect(await File('${tempDir.path}/1.mp3').exists(), isFalse);
      expect(await File('${tempDir.path}/1.mp3.part').exists(), isFalse);
    });

    test('delete removes the artifact and row but keeps the library track',
        () async {
      final svc = service(downloader: writeBytes(100));
      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));
      final path = (await svc.localAudioPath(1))!;

      await svc.deleteDownload(1);

      expect(await File(path).exists(), isFalse);
      expect(store.downloads.containsKey(1), isFalse);
      expect(store.tracks.containsKey(1), isTrue);
    });

    test('deleteAllDownloads sweeps orphan files left by non-completed rows',
        () async {
      final svc = service(downloader: writeBytes(100));
      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));

      // Files that completed-only queries would skip: a leftover artifact from
      // a failed retry and an interrupted .part.
      await File('${tempDir.path}/5.mp3').writeAsBytes(const [1, 2, 3]);
      await File('${tempDir.path}/7.mp3.part').writeAsBytes(const [1]);

      await svc.deleteAllDownloads();

      expect(await tempDir.list().toList(), isEmpty);
      expect(store.downloads, isEmpty);
    });

    test('retry after a failure replaces the row with a single completed entry',
        () async {
      var attempt = 0;
      Future<void> flaky(
        String url,
        String destinationPath, {
        CancelToken? cancelToken,
        void Function(int received, int total)? onProgress,
      }) async {
        attempt++;
        if (attempt == 1) {
          throw DioException(
            requestOptions: RequestOptions(path: url),
            type: DioExceptionType.connectionError,
            message: 'network down',
          );
        }
        await File(destinationPath).writeAsBytes(List.filled(100, 0x41));
        onProgress?.call(100, 100);
      }

      final svc = service(downloader: flaky);

      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));
      expect(store.downloads[1]!.status, DownloadStatus.failed);

      await svc.retryDownload(makeTrack(1, fileSizeBytes: 100));

      expect(store.downloads.length, 1);
      expect(store.downloads[1]!.status, DownloadStatus.completed);
      expect(store.downloads[1]!.fileSizeBytes, 100);
      expect(store.downloads[1]!.error, isNull);
    });
  });

  group('collection download (Download all)', () {
    test('downloads only the tracks that are not already on disk', () async {
      var transfers = 0;
      final svc = service(
        downloader: (
          String url,
          String destinationPath, {
          CancelToken? cancelToken,
          void Function(int received, int total)? onProgress,
        }) async {
          transfers++;
          await File(destinationPath).writeAsBytes(List.filled(100, 0x41));
          onProgress?.call(100, 100);
        },
      );

      final tracks = [makeTrack(1), makeTrack(2), makeTrack(3)];
      await svc.downloadTrack(tracks[1]);
      expect(transfers, 1);

      await svc.downloadTracks(tracks);

      // Track 2 was already complete, so only 1 and 3 were fetched.
      expect(transfers, 3);
      for (final track in tracks) {
        expect(await svc.isDownloaded(track.id), isTrue);
      }
    });

    test('a re-tap while in progress does not duplicate jobs', () async {
      var transfers = 0;
      final gate = Completer<void>();
      final started = Completer<void>();
      final svc = _ObservedDownloadService(
        db: store,
        signedAudioUrlService: signedService(),
        downloadDirectoryProvider: () async => tempDir.path,
        downloader: (
          String url,
          String destinationPath, {
          CancelToken? cancelToken,
          void Function(int received, int total)? onProgress,
        }) async {
          transfers++;
          if (!started.isCompleted) started.complete();
          await gate.future;
          await File(destinationPath).writeAsBytes(List.filled(100, 0x41));
          onProgress?.call(100, 100);
        },
      );

      final tracks = [makeTrack(1), makeTrack(2)];
      // First tap: track 1 parks on the gate, so the run is mid-collection.
      final first = svc.downloadTracks(tracks);
      Future<void>? second;
      try {
        // Real filesystem preparation can outlast any fixed event-queue drain.
        await started.future.timeout(const Duration(seconds: 5));
        expect(transfers, 1);
        expect(svc.isDownloading(1), isTrue);

        // Track 1 is active, so downloadTracks reaches downloadTrack without
        // awaiting a disk check. Observe both real admissions before release.
        second = svc.downloadTracks(tracks);
        expect(svc.firstTrackDownloads, hasLength(2));
        expect(svc.firstTrackDownloads[1], same(svc.firstTrackDownloads[0]));
        expect(transfers, 1, reason: 'in-flight transfer must be shared');
      } finally {
        gate.complete();
        try {
          await Future.wait([first, if (second != null) second]);
        } finally {
          svc.dispose();
        }
      }

      // Two tracks, two transfers total: neither tap queued a second job.
      expect(transfers, 2);
      expect(await svc.isDownloaded(1), isTrue);
      expect(await svc.isDownloaded(2), isTrue);
      expect(store.downloads.length, 2);
    });

    test('downloadPlaylist routes through the same skip rules', () async {
      var transfers = 0;
      final svc = service(
        downloader: (
          String url,
          String destinationPath, {
          CancelToken? cancelToken,
          void Function(int received, int total)? onProgress,
        }) async {
          transfers++;
          await File(destinationPath).writeAsBytes(List.filled(100, 0x41));
          onProgress?.call(100, 100);
        },
      );

      final playlist = Playlist(
        id: 7,
        name: 'Mix',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        tracks: [makeTrack(1), makeTrack(2)],
      );

      await svc.downloadPlaylist(playlist);
      expect(transfers, 2);

      await svc.downloadPlaylist(playlist);
      expect(transfers, 2, reason: 'already-downloaded tracks are skipped');
    });

    test('an empty collection is a no-op', () async {
      final svc = service(downloader: writeBytes(100));
      await svc.downloadTracks(const <Track>[]);
      await svc.downloadPlaylist(
        Playlist(
          id: 1,
          name: 'Empty',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
      );
      expect(store.downloads, isEmpty);
    });
  });

  group('download projection', () {
    late _DownloadDb db;
    late DownloadService svc;
    late List<String> transfers;

    setUp(() {
      db = _DownloadDb();
      store = db;
      transfers = [];
      svc = service(downloader: writeBytes(100, transfers: transfers));
      addTearDown(svc.dispose);
    });

    Future<void> whenLoaded(DownloadState state) {
      final loaded = Completer<void>();
      state.addListener(() {
        if (!state.isLoading && !loaded.isCompleted) loaded.complete();
      });
      return loaded.future.timeout(const Duration(seconds: 5));
    }

    for (final damage in ['missing', 'truncated']) {
      test('exact deck lookup retires only the $damage device download',
          () async {
        await svc.downloadTracks([makeTrack(1), makeTrack(2)]);
        final state = DownloadState(downloadService: svc, db: db);
        addTearDown(state.dispose);
        await whenLoaded(state);
        expect(state.downloadedTrackIds, {1, 2});
        expect(state.totalSizeBytes, 200);
        final reads = db.listReads;
        final artifact = File(db.downloads[1]!.localPath);
        if (damage == 'missing') {
          await artifact.delete();
        } else {
          await artifact.writeAsBytes([0x41]);
        }
        final cache = PlaybackCacheManager(
          store: FakePlaybackCacheStore(),
          explicitDownloads: svc,
          cacheDirectoryProvider: () async => '${tempDir.path}/cache',
          downloader: writeBytes(100),
        );
        final bytes = List.filled(100, 0x41);
        final updates = <Set<int>>[];
        state.addListener(() => updates.add(state.downloadedTrackIds));
        final lease = await cache.acquireExactStored(
          SignedAudioDescriptor(
            trackId: 1,
            url: 'https://fixture.invalid/1.mp3',
            expiresAt: DateTime.now().add(const Duration(minutes: 1)),
            sizeBytes: 100,
            sourceSha256: 'sha256:${sha256.convert(bytes)}',
          ),
          CancelToken(),
        );
        expect(lease, isNotNull);
        addTearDown(lease!.release);
        expect(await File(lease.localPath).readAsBytes(), bytes);
        expect(db.downloads[1]!.status, DownloadStatus.failed);
        expect(state.downloadedTrackIds, {2});
        expect(state.totalSizeBytes, 100);
        expect(state.isDownloading(1), isFalse);
        expect(updates, [
          {2}
        ]);
        expect(db.listReads, reads, reason: 'no full scan on invalidation');
        expect(db.libraryTrackIds, {1, 2});
      });
    }

    test('stale validation cannot revoke a completed replacement', () async {
      final track = makeTrack(1);
      final old = File('${tempDir.path}/1.mp3');
      await old.writeAsBytes([1, 2]);
      db.downloads[1] = DownloadedTrack(
        trackId: 1,
        localPath: old.path,
        fileSizeBytes: 2,
        status: DownloadStatus.completed,
        downloadedAt: DateTime.utc(2025),
      );
      final captured = Completer<void>();
      final resume = Completer<void>();
      db.afterListRead = () async {
        db.afterListRead = null;
        captured.complete();
        await resume.future;
      };
      final validation = svc.validateStoredArtifacts();
      try {
        await captured.future.timeout(const Duration(seconds: 5));
        await svc.retryDownload(track);
        expect(db.downloads[1]!.fileSizeBytes, 100);
      } finally {
        resume.complete();
        await validation;
      }
      expect(db.downloads[1]!.status, DownloadStatus.completed);
      expect(await svc.localAudioPath(1), old.path);
      expect(await old.length(), 100);
    });

    const deadline = Duration(seconds: 5);

    Future<void> holdDowngrade(Future<void> Function() whileHeld,
        {bool fail = false}) async {
      await svc.downloadTrack(makeTrack(1));
      final artifact = File(db.downloads[1]!.localPath);
      await artifact.writeAsBytes([1, 2]);
      final entered = Completer<void>();
      final resume = Completer<void>();
      db.beforeFailure = () async {
        db.beforeFailure = null;
        entered.complete();
        await resume.future;
        if (fail) throw StateError('downgrade failed');
      };
      final validation = expectLater(
          svc.localAudioPath(1), fail ? throwsStateError : completion(isNull));
      try {
        await entered.future.timeout(deadline);
        // Cleanup passed the identity check and unlinked the old file, but
        // the track-ID-only status update has not committed yet.
        expect(await artifact.exists(), isFalse);
        transfers.clear();
        await whileHeld();
      } finally {
        resume.complete();
        await validation.timeout(deadline);
      }
    }

    test('retry cannot overtake a held downgrade on the same track', () async {
      late Future<void> retry;
      late DownloadedTrack original;
      late DownloadedTrack observed;
      await holdDowngrade(() async {
        original = db.downloads[1]!;
        retry = svc.retryDownload(makeTrack(1));
        expect(svc.retryDownload(makeTrack(1)), same(retry));
        expect(svc.isDownloading(1), isTrue);
        await svc.downloadTrack(makeTrack(2)).timeout(deadline);
        expect(await svc.isDownloaded(2), isTrue);
        observed = db.downloads[1]!;
        // If a replacement got through, let it finish before the stale write.
        if (!identical(observed, original)) await retry.timeout(deadline);
      });
      await retry.timeout(deadline);
      expect(db.downloads[1]!.status, DownloadStatus.completed);
      expect(observed, same(original));
      expect(transfers,
          ['${tempDir.path}/2.mp3.part', '${original.localPath}.part']);
      expect(await svc.localAudioPath(1), original.localPath);
      expect(
          await File(original.localPath).readAsBytes(), List.filled(100, 0x41));
      expect(await File('${original.localPath}.part').exists(), isFalse);
    });

    test('cancelling a queued retry still reports the invalid copy', () async {
      late Future<void> retry;
      late Future<DownloadProgress> invalidation;
      await holdDowngrade(() async {
        invalidation = svc.progressStream.first;
        retry = svc.retryDownload(makeTrack(1));
        svc.cancelDownload(1);
      });
      await retry.timeout(deadline);
      expect(transfers, isEmpty);
      expect(svc.isDownloading(1), isFalse);
      expect(db.downloads[1]!.status, DownloadStatus.failed);
      expect(
          (await invalidation.timeout(deadline)).status, DownloadStatus.failed);
    });

    test('a cancelled queued retry cannot retire its successor', () async {
      late Future<void> cancelled;
      late Future<void> replacement;
      late Future<DownloadProgress> terminal;
      await holdDowngrade(() async {
        terminal = svc.progressStream
            .firstWhere((event) => event.status != DownloadStatus.downloading);
        cancelled = svc.retryDownload(makeTrack(1));
        svc.cancelDownload(1);
        replacement = svc.retryDownload(makeTrack(1));
      });
      await cancelled.timeout(deadline);
      final stillActive = svc.isDownloading(1);
      await replacement.timeout(deadline);
      expect(replacement, isNot(same(cancelled)));
      expect(stillActive, isTrue);
      expect(transfers, ['${tempDir.path}/1.mp3.part']);
      expect(svc.isDownloading(1), isFalse);
      expect(await svc.isDownloaded(1), isTrue);
      expect(
          (await terminal.timeout(deadline)).status, DownloadStatus.completed);
    });

    test('delete cancels a retry waiting behind a downgrade', () async {
      late Future<void> retry;
      late Future<void> deletion;
      await holdDowngrade(() async {
        retry = svc.retryDownload(makeTrack(1));
        deletion = svc.deleteDownload(1);
      });
      await Future.wait([retry, deletion]).timeout(deadline);
      expect(transfers, isEmpty);
      expect(svc.isDownloading(1), isFalse);
      expect(db.downloads, isEmpty);
      expect(await tempDir.list().toList(), isEmpty);
    });

    test('a failed downgrade releases a waiting retry', () async {
      late Future<void> retry;
      await holdDowngrade(() async {
        retry = svc.retryDownload(makeTrack(1));
      }, fail: true);
      await retry.timeout(deadline);
      expect(svc.isDownloading(1), isFalse);
      expect(await svc.isDownloaded(1), isTrue);
      expect(db.downloads[1]!.error, isNull);
    });

    test('an older list read cannot restore an invalidated download', () async {
      await svc.downloadTracks([makeTrack(1), makeTrack(2)]);
      final captured = Completer<void>();
      final resume = Completer<void>();
      db.afterListRead = () async {
        // The first read validates the files; the second publishes the list.
        if (db.listReads == 2) {
          captured.complete();
          await resume.future;
        }
      };
      final state = DownloadState(downloadService: svc, db: db);
      addTearDown(state.dispose);
      final loaded = whenLoaded(state);
      try {
        await captured.future.timeout(const Duration(seconds: 5));
        await File(db.downloads[1]!.localPath).delete();
        expect(await svc.localAudioPath(1), isNull);
      } finally {
        resume.complete();
      }
      await loaded;
      expect(state.downloadedTrackIds, {2});
      expect(state.totalSizeBytes, 100);
      expect(db.listReads, 2);
    });
  });

  group('reconciliation', () {
    test('an interrupted in-progress row is failed and its .part removed',
        () async {
      final svc = service(downloader: writeBytes(100));

      // Simulate a row left "downloading" by a killed session, with a partial
      // file on disk and no active in-memory download.
      final localPath = '${tempDir.path}/9_Track.mp3';
      await File('$localPath.part').writeAsBytes(List.filled(10, 0x41));
      store.tracks[9] = makeTrack(9);
      store.downloads[9] = DownloadedTrack(
        trackId: 9,
        localPath: localPath,
        fileSizeBytes: 0,
        status: DownloadStatus.downloading,
        progress: 0.1,
        downloadedAt: DateTime.utc(2026, 1, 1),
      );

      await svc.validateStoredArtifacts();

      expect(store.downloads[9]!.status, DownloadStatus.failed);
      expect(await File('$localPath.part').exists(), isFalse);
    });

    test(
        'validateStoredArtifacts downgrades completed rows whose file vanished',
        () async {
      final svc = service(downloader: writeBytes(100));
      await svc.downloadTrack(makeTrack(1, fileSizeBytes: 100));
      final path = (await svc.localAudioPath(1))!;
      await File(path).delete();

      await svc.validateStoredArtifacts();

      expect(store.downloads[1]!.status, DownloadStatus.failed);
    });
  });
}

/// Observes real admission without replacing the in-flight sharing behavior.
class _ObservedDownloadService extends DownloadService {
  final firstTrackDownloads = <Future<void>>[];

  _ObservedDownloadService({
    required super.db,
    required super.signedAudioUrlService,
    required super.downloader,
    required super.downloadDirectoryProvider,
  });

  @override
  Future<void> downloadTrack(Track track) {
    final download = super.downloadTrack(track);
    if (track.id == 1) firstTrackDownloads.add(download);
    return download;
  }
}
