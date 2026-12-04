import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_context.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/models/playback_payload.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_voice.dart';
import 'support/fake_playback_cache_store.dart';

const _account = 'checkpoint-fixture-account';
const _download = '/fixture/playlist-1.mp3';
const _context = PlaybackContext(
  kind: PlaybackContextKind.playlist,
  label: 'Checkpoint playlist',
  id: '7',
);

class _Downloads implements LocalAudioArtifactResolver {
  @override
  Future<String?> localAudioPath(int trackId) async =>
      trackId == 1 ? _download : '/fixture/playlist-2.mp3';
}

QueuePersistenceStore _store() =>
    QueuePersistenceStore(accountIdProvider: () async => _account);

PlaybackState _playback({
  required QueuePersistenceStore store,
  required List<FakeVoice> voices,
  required List<List<int>> requests,
  bool downloaded = false,
  PlaybackCacheManager? cacheManager,
}) =>
    PlaybackState(
      PlaybackEngine.withClock(
        clock: DefaultTimelineClock(
          now: () => DateTime.utc(2026),
          uiTickInterval: const Duration(hours: 1),
        ),
        voiceFactory: () {
          final voice = FakeVoice('voice-${voices.length}');
          voices.add(voice);
          return voice;
        },
      ),
      signedAudioUrlService: SignedAudioUrlService.withRequester((body) async {
        final ids = (body['trackIds'] as List).cast<int>();
        requests.add(ids);
        return {
          'urls': [
            for (final id in ids.toSet())
              {
                'trackId': id,
                'url': 'https://example.com/playlist-$id.mp3',
                'expiresAt': DateTime.utc(2099).toIso8601String(),
                'storageKeyVersion': 'fixture-current',
              },
          ],
        };
      }),
      localResolver: downloaded ? _Downloads() : null,
      cacheManager: cacheManager,
      accountIdProvider: () async => _account,
      persistence: store,
      persistenceDebounce: Duration.zero,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final name in [
    'remote downgrade',
    'cache downgrade',
    'retained download',
    'retained authored trim',
    'remote authored trim refusal',
    'cache tail cursor refusal',
    'shuffled fallback refusal',
    'duplicate successor cursor and Next',
  ]) {
    test('downloaded playlist checkpoint: $name', () async {
      final local = name.startsWith('retained');
      final authored = name.contains('authored');
      final shuffled = name.startsWith('shuffled');
      final duplicate = name.startsWith('duplicate');
      final cacheFallback = name.startsWith('cache');
      final position = name.contains('tail') ? 101620 : 12345;
      final selected = duplicate ? 1 : 0;
      final refuses = (!local && authored) || shuffled || name.contains('tail');
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = _store();
      final startingRequests = <List<int>>[];
      final active = _playback(
        store: store,
        voices: [],
        requests: startingRequests,
        downloaded: true,
      );
      var activeDisposed = false;
      try {
        await active.restore();
        await active.playQueue([
          withPlaylistQueueDurationHint(
            {'id': 1, 'title': 'First', 'duration': 101},
            101731,
          ),
          {'id': 2, 'title': 'Second', 'duration': 60},
          if (duplicate) {'id': 2, 'title': 'Second again', 'duration': 60},
        ], startIndex: selected, context: _context);
        expect(startingRequests, isEmpty);
        expect(active.playbackContext, _context);
        expect(active.queue.first.duration?.inMilliseconds, 101731);
        expect(localArtifactPath(active.queue.first), _download);
        expect(active.timelineModel.clips.first.placement.sourceEndMs, 101731);
        expect(active.timelineModel.clips[1].timelineStartMs, 101731);
        final ids =
            active.timelineModel.clips.map((c) => c.queueItemId).toList();
        expect(ids, everyElement(isNotNull));
        expect(ids.toSet(), hasLength(duplicate ? 3 : 2));

        if (authored) await active.setQueueTrimStartMs(0, 5000);
        final authoredNextStart = active.timelineModel.clips[1].timelineStartMs;
        if (shuffled) await active.setShuffleEnabled(true);
        final cueIds = active.snapshot.cues.map((cue) => cue.cueId).toList();
        await active.seek(Duration(milliseconds: position));
        await active.pause();
        final saved = await store.load();
        expect(saved.accountId, _account);
        expect(saved.currentIndex, selected);
        expect(saved.positionMs, position);
        expect(
            saved.tracks.map((track) => track['id']), [1, 2, if (duplicate) 2]);
        expect(saved.tracks.first['duration'], 101);
        expect(saved.tracks.first.containsKey('duration_ms'), isFalse);
        expect(saved.session!.clips.map((c) => c.queueItemId), ids);
        expect(saved.session!.clips.first.sourceEndMs, 101731);
        expect(saved.session!.clips[1].timelineStartMs, authoredNextStart);
        expect(saved.session!.toJson()['explicitPlacementClipIds'],
            authored ? [saved.session!.clips.first.clipId] : isEmpty);
        final raw = prefs.getString(QueuePersistenceStore.storageKey);
        expect(raw, isNotNull);
        expect(QueueSnapshot.decode(raw).toJson(), saved.toJson());
        // New PlaybackState, clock, voices, store and preferences wrapper;
        // only the accepted checkpoint bytes cross this boundary.
        active.dispose();
        activeDisposed = true;
        SharedPreferences.setMockInitialValues({
          QueuePersistenceStore.storageKey: raw!,
        });
        final reopened = await SharedPreferences.getInstance();
        expect(reopened, isNot(same(prefs)));
        final voices = <FakeVoice>[];
        final requests = <List<int>>[];
        PlaybackCacheManager? cache;
        String? cachePath;
        if (cacheFallback) {
          final dir = await Directory.systemTemp.createTemp('checkpoint-cache');
          addTearDown(() => dir.delete(recursive: true));
          final cacheStore = FakePlaybackCacheStore();
          cache = PlaybackCacheManager(
            store: cacheStore,
            cacheDirectoryProvider: () async => dir.path,
            downloader: (url, path, {cancelToken, onProgress}) async {
              await File(path).writeAsBytes([1, 2, 3]);
            },
          );
          for (final id in [1, 2]) {
            await cache.warm(
              id,
              SignedAudioDescriptor(
                trackId: id,
                url: 'https://example.com/playlist-$id.mp3',
                expiresAt: DateTime.utc(2099),
                storageKeyVersion: 'fixture-current',
              ),
            );
          }
          cachePath = cacheStore.entries[1]!.localPath;
        }
        final freshStore = _store();
        final restored = _playback(
          store: freshStore,
          voices: voices,
          requests: requests,
          downloaded: local,
          cacheManager: cache,
        );
        try {
          await restored.restore();
          expect(restored.playbackError, isNull);
          expect(restored.isPlaying, isFalse);
          expect(voices.any((voice) => voice.isPlaying), isFalse);
          expect(
              requests.expand((ids) => ids).toSet(), local ? <int>{} : {1, 2});
          if (refuses) {
            expect(restored.snapshot.cues, isEmpty);
            expect(restored.hasTrack, isFalse);
            expect(reopened.getString(QueuePersistenceStore.storageKey), raw);
            await Future<void>.delayed(Duration.zero);
            await reopened.reload();
            expect(reopened.getString(QueuePersistenceStore.storageKey), raw);
          } else {
            final expectedEnd = local ? 101731 : 101000;
            final expectedNext = local ? authoredNextStart : expectedEnd;
            final cues = restored.snapshot.cues;
            expect(restored.queue.map((item) => item.id),
                ['1', '2', if (duplicate) '2']);
            expect(cues.map((cue) => cue.queueItemId), ids);
            expect(cues.map((cue) => cue.cueId), cueIds);
            expect(restored.currentIndex, selected);
            expect(restored.snapshot.currentCueId, cueIds[selected]);
            expect(restored.position.inMilliseconds, position);
            final first = restored.timelineModel.clips.first.placement;
            final next = restored.timelineModel.clips[1].timelineStartMs;
            expect(first.sourceStartMs, authored ? 5000 : 0);
            final uri = local
                ? Uri.file(_download)
                : cachePath != null
                    ? Uri.file(cachePath)
                    : Uri.parse('https://example.com/playlist-1.mp3');
            expect(audioSourceUriForItem(restored.queue.first), uri);
            final beforeNext = restored.timelinePositionMs;
            await restored.play();
            expect(restored.isPlaying, isTrue);
            expect(restored.position.inMilliseconds, position);
            await restored.pause();
            await restored.skipToNext();
            expect(restored.currentIndex, selected + 1);
            expect(restored.snapshot.currentCueId, cueIds[selected + 1]);
            expect(restored.snapshot.currentMediaItem?.id, '2');
            expect(restored.position, Duration.zero);
            expect(restored.isPlaying, isFalse);
            expect([
              first.sourceEndMs,
              next,
              restored.timelinePositionMs
            ], [
              expectedEnd,
              expectedNext,
              expectedNext + (duplicate ? 60000 : 0)
            ]);
            expect(beforeNext, position + (duplicate ? expectedNext : 0));
            expect(restored.queue.first.duration?.inMilliseconds, expectedEnd);
            await restored.play();
            expect(restored.isPlaying, isTrue);
            await restored.pause();
            final resaved = await freshStore.load();
            expect(resaved.currentIndex, selected + 1);
            expect(resaved.tracks.first['playlistDownloadDurationMs'],
                local ? 101731 : null);
          }
          expect(saved.tracks.first['playlistDownloadDurationMs'], 101731);
          for (final key in [
            'localPath',
            'url',
            'expiresAt',
            'playlistDurationMs'
          ]) {
            expect(saved.tracks.first, isNot(contains(key)));
          }
        } finally {
          restored.dispose();
        }
      } finally {
        if (!activeDisposed) active.dispose();
      }
    });
  }
}
