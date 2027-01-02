import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_source_resolver.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/queue_ordering.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_voice.dart';

Map<String, dynamic> track(int id, {int seconds = 10}) => {
      'id': id,
      'title': 'Track $id',
      'artist': 'Artist $id',
      'duration': seconds,
    };

DioException refusedWith(int status, [Object? data]) {
  final request = RequestOptions(path: '/playback/urls');
  return DioException.badResponse(
      statusCode: status,
      requestOptions: request,
      response:
          Response(requestOptions: request, statusCode: status, data: data));
}

/// The account's Library, as `/playback/urls` sees it. One track it does not
/// have refuses the whole request, without saying which.
class Library {
  Library(this.tracks);
  final Set<int> tracks;
  final unavailable = <int, String>{};

  /// What to answer instead, by the number of the request.
  Object? Function(int request)? failure;
  final asked = <List<int>>[];

  Future<Map<String, dynamic>> call(Map<String, dynamic> body) async {
    final ids = (body['trackIds'] as List).cast<int>();
    asked.add(ids);
    if (failure?.call(asked.length) case final error?) throw error;
    if (!ids.every(tracks.contains)) {
      throw refusedWith(
          404, {'code': 'TRACK_NOT_FOUND', 'message': 'track not found'});
    }
    return {
      'urls': [
        for (final id in ids)
          if (!unavailable.containsKey(id))
            {
              'trackId': id,
              'url': 'https://example.com/$id.mp3',
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(days: 1))
                  .toIso8601String(),
            }
      ],
      'unavailable': [
        for (final id in ids)
          if (unavailable[id] case final code?)
            {'trackId': id, 'code': code, 'message': code}
      ],
    };
  }
}

/// The app, from its start. The real queue, timeline and storage.
class App {
  App(this.library, {this.copies, LocalAudioArtifactResolver? downloads}) {
    playback = PlaybackState(
        PlaybackEngine(
            clock: clock = DefaultTimelineClock(
                now: () => now, uiTickInterval: const Duration(hours: 1)),
            voiceFactory: () {
              voices.add(FakeVoice('v${voices.length}'));
              return voices.last;
            }),
        signedAudioUrlService:
            SignedAudioUrlService.withRequester(library.call),
        replacedCopies: copies == null
            ? null
            : (gone) {
                lookedFor.add(gone.toList()..sort());
                return copies!(gone);
              },
        localResolver: downloads,
        persistence: QueuePersistenceStore(),
        persistenceDebounce: Duration.zero);
  }

  final Library library;
  final Future<Map<int, NewCopy>> Function(Set<int> gone)? copies;
  final lookedFor = <List<int>>[];
  late final PlaybackState playback;
  late final DefaultTimelineClock clock;
  final voices = <FakeVoice>[];
  DateTime now = DateTime.utc(2027);

  void listen(int seconds) {
    now = now.add(Duration(seconds: seconds));
    clock.tickForTest();
  }

  /// Goes away, as a page does, with what it last saved.
  Future<void> close() async {
    await playback.pause();
    await settle();
    playback.dispose();
  }

  List<String> get ids => [for (final item in playback.queue) item.id];
  List<int> get starts => [
        for (final cue in playback.snapshot.cues)
          cue.timelineStart.inMilliseconds
      ];
  List<String> get occurrences =>
      [for (final cue in playback.snapshot.cues) cue.queueItemId];

  /// The rows in the order they play.
  List<String> get order =>
      [for (final cue in playback.snapshot.cues) ids[cue.queueIndex]];
  Duration get position {
    final snapshot = playback.snapshot;
    final cue = snapshot.cues
        .firstWhere((cue) => cue.queueIndex == snapshot.currentQueueIndex);
    return Duration(milliseconds: playback.timelinePositionMs) -
        cue.timelineStart;
  }
}

Future<void> settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<String?> checkpoint() async => (await SharedPreferences.getInstance())
    .getString(QueuePersistenceStore.storageKey);
Future<List<Object?>> savedIds() async => [
      for (final row in QueueSnapshot.decode(await checkpoint()).tracks)
        row['id']
    ];

/// A queue as the app itself saved it, after [seconds] of row [at].
Future<void> save(List<Map<String, dynamic>> tracks,
    {int at = 0, int seconds = 3, bool shuffle = false, int? added}) async {
  final app = App(Library(
      {for (final row in tracks) row['id'] as int, if (added != null) added}));
  await app.playback.restore();
  await app.playback.playQueue(tracks, startIndex: at);
  if (added != null) await app.playback.enqueue(track(added));
  if (shuffle) await app.playback.toggleShuffle();
  app.listen(seconds);
  await app.close();
}

Future<App> open(Library library,
    {Future<Map<int, NewCopy>> Function(Set<int> gone)? copies,
    LocalAudioArtifactResolver? downloads}) async {
  final app = App(library, copies: copies, downloads: downloads);
  addTearDown(app.playback.dispose);
  await app.playback.restore();
  await settle();
  return app;
}

Future<Map<int, NewCopy>> Function(Set<int>) moved(
        Map<int, (int, int?)> copies) =>
    (_) async => {
          for (final MapEntry(key: id, value: (to, ms)) in copies.entries)
            id: (trackId: to, durationMs: ms)
        };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('a song replaced while the app was closed', () {
    test('comes back as the new copy in the same place', () async {
      await save([track(1), track(9), track(2)], added: 9);
      final before = QueueSnapshot.decode(await checkpoint());
      expect(await savedIds(), [1, 9, 9, 2]);
      final app =
          await open(Library({1, 2, 88}), copies: moved({9: (88, 14000)}));
      expect(app.ids, ['1', '88', '88', '2']);
      expect(app.occurrences,
          [for (final clip in before.session!.clips) clip.queueItemId]);
      expect(app.starts, [0, 10000, 24000, 38000]);
      // It is the song it was, and was put there the way it was.
      expect(app.playback.queue[1].title, 'Track 9');
      expect(app.playback.queue[1].artist, 'Artist 9');
      expect(app.playback.queue[1].duration, const Duration(seconds: 14));
      expect(app.playback.queue.map(itemOrigin), [
        queueOriginContext,
        queueOriginManual,
        queueOriginContext,
        queueOriginContext
      ]);
      expect(app.playback.currentIndex, 0);
      expect(app.position, const Duration(seconds: 3));
      expect(app.playback.isPlaying, isFalse);
      expect(app.lookedFor, [
        [9]
      ]);
      // The next start has nothing left to learn.
      expect(await savedIds(), [1, 88, 88, 2]);
      await app.playback.play();
      expect(app.playback.isPlaying, isTrue);
    });

    for (final (where, seconds, position) in [
      ('goes on from the same place', 8, 8),
      ('starts over where a shorter copy has no such place', 18, 0),
    ]) {
      test('the current song $where', () async {
        await save([track(1), track(9, seconds: 20), track(2)],
            at: 1, seconds: seconds);
        final app =
            await open(Library({1, 2, 88}), copies: moved({9: (88, 12000)}));
        expect(app.ids, ['1', '88', '2']);
        expect(app.playback.currentIndex, 1);
        expect(app.position, Duration(seconds: position));
        expect(app.starts, [0, 10000, 22000]);
      });
    }

    test('a queue of that one song comes back', () async {
      await save([track(9)]);
      final app = await open(Library({88}), copies: moved({9: (88, 14000)}));
      expect(app.ids, ['88']);
      expect(app.position, const Duration(seconds: 3));
    });

    test('shuffle goes on in the order it had', () async {
      await save([for (var id = 1; id < 9; id++) track(id)], shuffle: true);
      final saved = QueueSnapshot.decode(await checkpoint());
      final order = [
        for (final occurrence in saved.shuffleTraversal!)
          saved.session!.clips
              .firstWhere((clip) => clip.queueItemId == occurrence)
              .trackId
      ];
      final app = await open(Library({1, 2, 3, 4, 6, 7, 8, 88}),
          copies: moved({5: (88, 14000)}));
      expect(app.playback.shuffleEnabled, isTrue);
      expect(app.order, [for (final id in order) id == '5' ? '88' : id]);
      var end = 0;
      for (final cue in app.playback.snapshot.cues) {
        expect(cue.timelineStart.inMilliseconds, end);
        end += lengthAt(app, cue.queueIndex);
      }
    });

    test('is looked for only when a row does not play', () async {
      await save([track(1), track(9), track(2)]);
      final library = Library({1, 2, 9});
      final app = await open(library,
          copies: (_) => throw StateError('must not be asked'));
      expect(app.ids, ['1', '9', '2']);
      expect(app.lookedFor, isEmpty);
      expect(library.asked, [
        [1, 9, 2]
      ]);
    });

    test('a track the account still has is never changed', () async {
      await save([track(1), track(9), track(2)]);
      // Both were replaced once. The Library has the first one again.
      final app = await open(Library({1, 2, 77, 88}),
          copies: moved({1: (77, 14000), 9: (88, 14000)}));
      expect(app.ids, ['1', '88', '2']);
      await app.playback.playTrack(track(1));
      expect(app.ids, ['1']);
    });

    test('a list read before plays the new copy too', () async {
      await save([track(1), track(9)]);
      final app = await open(Library({1, 88}), copies: moved({9: (88, 14000)}));
      await app.playback.playTrack(track(9));
      expect(app.ids, ['88']);
    });

    test('a download of the new copy has its own length', () async {
      await save([track(1), track(9), track(2)]);
      await rewrite((saved) =>
          (saved['tracks'] as List)[1]['playlistDownloadDurationMs'] = 10400);
      final app = await open(Library({1, 2, 88}),
          copies: moved({9: (88, 14000)}), downloads: const Downloads({88}));
      expect(app.ids, ['1', '88', '2']);
      expect(app.starts, [0, 10000, 24000]);
    });

    test('an arranged mix is not changed, and nothing is looked for', () async {
      await save([track(1), track(9), track(2)]);
      await arrange();
      final before = await checkpoint();
      final app =
          await open(Library({1, 2, 88}), copies: moved({9: (88, 14000)}));
      expect(app.ids, isEmpty);
      expect(app.lookedFor, isEmpty);
      expect(await checkpoint(), before);
    });

    test('is not told to the next account', () async {
      await save([track(1), track(9), track(2)]);
      final held = Completer<Map<int, NewCopy>>();
      final app = App(Library({1, 2, 88}), copies: (_) => held.future);
      addTearDown(app.playback.dispose);
      final restoring = app.playback.restore();
      await settle();
      expect(app.lookedFor, hasLength(1));
      await app.playback.retireAccount();
      held.complete({9: (trackId: 88, durationMs: 14000)});
      await restoring;
      await settle();
      expect(app.ids, isEmpty);
      app.library.tracks.add(9);
      await app.playback.playTrack(track(9));
      expect(app.ids, ['9']);
    });

    test('what the listener starts meanwhile wins', () async {
      await save([track(1), track(9), track(2)]);
      final held = Completer<Map<int, NewCopy>>();
      final app = App(Library({1, 2, 5, 88}), copies: (_) => held.future);
      addTearDown(app.playback.dispose);
      final restoring = app.playback.restore();
      await settle();
      expect(app.lookedFor, hasLength(1));
      await app.playback.playQueue([track(5)]);
      held.complete({9: (trackId: 88, durationMs: 14000)});
      await restoring;
      await settle();
      expect(app.ids, ['5']);
      expect(await savedIds(), [5]);
    });
  });
}

/// Changes what was saved, before the next start.
Future<void> rewrite(void Function(Map<String, dynamic> saved) change) async {
  final saved = jsonDecode((await checkpoint())!) as Map<String, dynamic>;
  change(saved);
  SharedPreferences.setMockInitialValues(
      {QueuePersistenceStore.storageKey: jsonEncode(saved)});
}

/// The same rows as an arrangement: nothing may move, and nothing follows it.
Future<void> arrange() => rewrite((saved) =>
    (saved['session'] as Map<String, dynamic>)['continuationAllowed'] = false);

class Downloads implements LocalAudioArtifactResolver {
  const Downloads(this.tracks);
  final Set<int> tracks;
  @override
  Future<String?> localAudioPath(int trackId) async =>
      tracks.contains(trackId) ? '/downloads/$trackId.mp3' : null;
}

int lengthAt(App app, int index) => app.ids[index] == '88' ? 14000 : 10000;
