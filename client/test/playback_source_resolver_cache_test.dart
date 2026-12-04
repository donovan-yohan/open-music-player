import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_source_resolver.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/models/playback_payload.dart';

import 'support/fake_playback_cache_store.dart';

class _FakeLocalResolver implements LocalAudioArtifactResolver {
  final Map<int, String> paths;
  _FakeLocalResolver(this.paths);

  @override
  Future<String?> localAudioPath(int trackId) async => paths[trackId];
}

class _MissingDescriptorService extends SignedAudioUrlService {
  _MissingDescriptorService() : super.withRequester((_) async => {'urls': []});

  @override
  Future<Map<int, SignedAudioDescriptor>> requireDescriptors(
    Iterable<int> trackIds, {
    int? ttlSeconds,
    bool Function()? stillCurrent,
  }) async {
    return const {};
  }
}

Map<String, dynamic> trackMap(int id) => {
      'id': id,
      'title': 'Track $id',
      'artist': 'Artist $id',
      'album': 'Album $id',
      'duration': 100 + id,
    };

void main() {
  late Directory cacheDir;
  late FakePlaybackCacheStore store;

  setUp(() async {
    cacheDir = await Directory.systemTemp.createTemp('omp_resolver_cache_');
    store = FakePlaybackCacheStore();
  });

  tearDown(() async {
    if (await cacheDir.exists()) {
      await cacheDir.delete(recursive: true);
    }
  });

  /// Signed service returning one descriptor per requested id with controllable
  /// identity fields and a stable object path (volatile query mimics a real
  /// signed URL).
  SignedAudioUrlService signedService({
    int? sizeBytes = 100,
    String etag = 'etag-1',
    String storageKeyVersion = 'v1',
    List<List<int>>? requested,
    String? contentType,
  }) {
    return SignedAudioUrlService.withRequester((body) async {
      final ids = (body['trackIds'] as List).cast<int>();
      requested?.add(ids);
      return {
        'urls': [
          for (final id in ids)
            {
              'trackId': id,
              'url': 'https://objects.example/track-$id?sig=fresh&exp=1',
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(minutes: 10))
                  .toIso8601String(),
              if (sizeBytes != null) 'sizeBytes': sizeBytes,
              'etag': etag,
              'storageKeyVersion': storageKeyVersion,
              if (contentType != null) 'contentType': contentType,
            },
        ],
      };
    });
  }

  AudioArtifactDownloader writeBytes(int count) {
    return (
      String url,
      String destinationPath, {
      CancelToken? cancelToken,
      void Function(int received, int total)? onProgress,
    }) async {
      await File(destinationPath).writeAsBytes(List.filled(count, 0x41));
    };
  }

  PlaybackCacheManager manager({
    LocalAudioArtifactResolver? explicitDownloads,
    int count = 100,
    int maxBytes = 100 * 1024,
  }) {
    return PlaybackCacheManager(
      store: store,
      maxBytes: maxBytes,
      downloader: writeBytes(count),
      cacheDirectoryProvider: () async => cacheDir.path,
      explicitDownloads: explicitDownloads,
    );
  }

  SignedAudioDescriptor matchingDescriptor(int id, {String? contentType}) =>
      SignedAudioDescriptor(
        trackId: id,
        url: 'https://objects.example/track-$id?sig=warm&exp=0',
        expiresAt: DateTime.utc(2030),
        sizeBytes: 100,
        etag: 'etag-1',
        storageKeyVersion: 'v1',
        contentType: contentType,
      );

  test('serves a cache hit as a local item when descriptor metadata matches',
      () async {
    final mgr = manager();
    await mgr.warm(2, matchingDescriptor(2));
    final cachePath = store.entries[2]!.localPath;

    final requested = <List<int>>[];
    final resolver = PlaybackSourceResolver(
      signedAudioUrlService: signedService(requested: requested),
      cacheManager: mgr,
    );

    final items = await resolver.resolveQueue([
      withPlaylistQueueDurationHint(trackMap(2), 102731),
    ]);

    // Played from the on-device cache file, not the signed URL.
    expect(requested, [
      [2]
    ]);
    expect(items.single.duration, const Duration(seconds: 102));
    expect(items.single.extras?['localPath'], cachePath);
    expect(items.single.extras?.containsKey('url'), isFalse);
    expect(store.entries.containsKey(2), isTrue);
  });

  test('macOS signed and cached MP3 timing stays separate from download timing',
      () async {
    final oldPlatform = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = oldPlatform);
    const contentType = 'audio/mpeg';
    final signed = signedService(contentType: contentType);
    final track = withPlaylistQueueDurationHint(
        {...trackMap(2), 'playlistDurationMs': 102250}, 102731);
    final remote = await PlaybackSourceResolver(signedAudioUrlService: signed)
        .resolveTrack(track);
    final mgr = manager();
    await mgr.warm(2, matchingDescriptor(2, contentType: contentType));
    final cached = await PlaybackSourceResolver(
      signedAudioUrlService: signed,
      cacheManager: mgr,
    ).resolveTrack(track);
    expect(remote.extras?['url'], isNotNull);
    expect(cached.extras?['localPath'], store.entries[2]!.localPath);
    for (final item in [remote, cached]) {
      expect(item.duration?.inMilliseconds, 102250);
      final saved = mediaItemToPlaybackJson(item);
      expect(saved['playlistDurationMs'], 102250);
      expect(saved, isNot(contains('playlistDownloadDurationMs')));
    }
  });

  test('prefetch prioritizes the selected queue position and following tracks',
      () async {
    final downloads = <String>[];
    final mgr = PlaybackCacheManager(
      store: store,
      cacheDirectoryProvider: () async => cacheDir.path,
      downloader: (url, path, {cancelToken, onProgress}) async {
        downloads.add(url);
        await File(path).writeAsBytes(List.filled(100, 0x41));
      },
    );
    final resolver = PlaybackSourceResolver(
      signedAudioUrlService: signedService(),
      cacheManager: mgr,
      cachePrefetchLimit: 2,
    );
    final items = await resolver.resolveQueue(
      [for (var id = 1; id <= 6; id++) trackMap(id)],
      startIndex: 4,
    );
    for (var spin = 0; spin < 100 && downloads.length < 2; spin++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(items.map((item) => item.id), ['1', '2', '3', '4', '5', '6']);
    expect(downloads.map((url) => Uri.parse(url).path),
        unorderedEquals(['/track-5', '/track-6']));
    await mgr.warm(5, matchingDescriptor(5));
    await mgr.warm(6, matchingDescriptor(6));
  });

  test('falls back to the signed URL and invalidates on a metadata mismatch',
      () async {
    final mgr = manager();
    // Cache holds an older object (etag-OLD); the backend now reports etag-1.
    await mgr.warm(
      2,
      SignedAudioDescriptor(
        trackId: 2,
        url: 'https://objects.example/track-2?sig=old',
        expiresAt: DateTime.utc(2030),
        sizeBytes: 100,
        etag: 'etag-OLD',
        storageKeyVersion: 'v1',
      ),
    );
    final stalePath = store.entries[2]!.localPath;

    final resolver = PlaybackSourceResolver(
      signedAudioUrlService: signedService(etag: 'etag-1'),
      cacheManager: mgr,
      cachePrefetchLimit: 0, // isolate the miss/fallback decision
    );

    final items = await resolver.resolveQueue([trackMap(2)]);

    // Remote signed URL, not stale cached bytes.
    expect(items.single.extras?['url'], contains('track-2'));
    expect(items.single.extras?.containsKey('localPath'), isFalse);
    // The stale entry was invalidated.
    expect(store.entries.containsKey(2), isFalse);
    expect(await File(stalePath).exists(), isFalse);
  });

  test('an explicit download wins over a cache entry and is not duplicated',
      () async {
    // Cache the track first (manager without download guard so it stores it).
    final mgr = manager();
    await mgr.warm(2, matchingDescriptor(2));
    final cachePath = store.entries[2]!.localPath;
    expect(await File(cachePath).exists(), isTrue);

    final requested = <List<int>>[];
    final resolver = PlaybackSourceResolver(
      signedAudioUrlService: signedService(requested: requested),
      localResolver: _FakeLocalResolver({2: '/downloads/2.mp3'}),
      cacheManager: mgr,
    );

    final items = await resolver.resolveQueue([trackMap(2)]);

    // The durable download wins; the cache path is ignored.
    expect(items.single.extras?['localPath'], '/downloads/2.mp3');
    // A downloaded track never hits the network or the cache lookup/warm path.
    expect(requested, isEmpty);
    // The cache entry is left intact (not deleted, not duplicated).
    expect(store.entries.containsKey(2), isTrue);
    expect(store.entries[2]!.localPath, cachePath);
  });

  test('a track playing from cache is not evicted by the same resolve\'s warms',
      () async {
    // Cap holds two 100-byte artifacts; pre-cache the track about to play.
    final mgr = manager(maxBytes: 250);
    await mgr.warm(1, matchingDescriptor(1));
    final cachePath1 = store.entries[1]!.localPath;

    final resolver = PlaybackSourceResolver(
      signedAudioUrlService: signedService(),
      cacheManager: mgr,
    );

    // Queue: track 1 (cache hit) ahead of three remote misses. The speculative
    // warms for the misses must not evict track 1's in-use cache artifact.
    final items = await resolver.resolveQueue(
      [trackMap(1), trackMap(2), trackMap(3), trackMap(4)],
    );
    expect(items.first.extras?['localPath'], cachePath1);

    // Let fire-and-forget warms settle, then confirm the played track survived.
    await Future.delayed(const Duration(milliseconds: 50));
    expect(store.entries.containsKey(1), isTrue);
    expect(await File(cachePath1).exists(), isTrue);
    expect(await mgr.currentSizeBytes(), lessThanOrEqualTo(250));
  });

  test('a cache miss schedules a bounded warm for the played track', () async {
    final mgr = manager();
    final resolver = PlaybackSourceResolver(
      signedAudioUrlService: signedService(),
      cacheManager: mgr,
    );

    final items = await resolver.resolveQueue([trackMap(5)]);
    // First play is remote (nothing cached yet).
    expect(items.single.extras?.containsKey('url'), isTrue);

    // Warming is fire-and-forget; let it settle, then a second resolve hits.
    await Future.delayed(const Duration(milliseconds: 50));
    expect(store.entries.containsKey(5), isTrue);

    final second = await resolver.resolveQueue([trackMap(5)]);
    expect(second.single.extras?['localPath'], store.entries[5]!.localPath);
    expect(second.single.extras?.containsKey('url'), isFalse);
  });

  test('a missing descriptor throws a clear unavailable playback error',
      () async {
    final resolver = PlaybackSourceResolver(
      signedAudioUrlService: _MissingDescriptorService(),
    );

    await expectLater(
      resolver.resolveQueue([trackMap(9)]),
      throwsA(
        isA<SignedAudioUrlException>()
            .having((error) => error.code, 'code', 'AUDIO_UNAVAILABLE')
            .having(
              (error) => error.message,
              'message',
              contains('No playback descriptor found for track 9'),
            ),
      ),
    );
  });
}
