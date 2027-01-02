import 'package:flutter_test/flutter_test.dart';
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
      'artist': 'Artist',
      'duration': seconds,
    };

/// The real queue and timeline. Only the sound and the server are not.
class Player {
  Player() {
    SharedPreferences.setMockInitialValues({});
    playback = PlaybackState(
        PlaybackEngine(
            clock: clock = DefaultTimelineClock(
                now: () => now, uiTickInterval: const Duration(hours: 1)),
            voiceFactory: () {
              voices.add(FakeVoice('v${voices.length}'));
              return voices.last;
            }),
        signedAudioUrlService:
            SignedAudioUrlService.withRequester((body) async {
      final ids = (body['trackIds'] as List).cast<int>();
      asked.addAll(ids);
      if (offline) throw StateError('offline');
      return {
        'urls': [
          for (final id in ids)
            {
              'trackId': id,
              'url': 'https://example.com/$id.mp3',
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(days: 1))
                  .toIso8601String(),
            }
        ],
        'unavailable': <Map<String, dynamic>>[],
      };
    }),
        persistence: QueuePersistenceStore(),
        persistenceDebounce: Duration.zero);
    addTearDown(playback.dispose);
  }
  late final PlaybackState playback;
  late final DefaultTimelineClock clock;
  final voices = <FakeVoice>[];
  final asked = <int>[];
  bool offline = false;
  DateTime now = DateTime.utc(2027);

  void listen(int seconds) {
    now = now.add(Duration(seconds: seconds));
    clock.tickForTest();
  }

  List<String> get ids => [for (final item in playback.queue) item.id];
  List<int> get starts => [
        for (final cue in playback.snapshot.cues)
          cue.timelineStart.inMilliseconds
      ];
  List<String> get occurrences =>
      [for (final cue in playback.snapshot.cues) cue.queueItemId];
  Duration get position {
    final snapshot = playback.snapshot;
    final cue = snapshot.cues
        .firstWhere((cue) => cue.queueIndex == snapshot.currentQueueIndex);
    return Duration(milliseconds: playback.timelinePositionMs) -
        cue.timelineStart;
  }

  int loads(int id) => voices
      .expand((voice) => voice.loads)
      .where((uri) => uri.path == '/$id.mp3')
      .length;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a copy ahead takes its place without touching what is playing',
      () async {
    final player = Player();
    final playback = player.playback;
    await playback.playQueue([track(1), track(9), track(2)]);
    await playback.enqueue(track(9));
    // The manual one goes before the rest of the list.
    expect(player.ids, ['1', '9', '9', '2']);
    final occurrences = player.occurrences;
    player.listen(3);
    final loads = player.loads(1);
    await playback.replaceTrack(9, track(88, seconds: 14));
    expect(player.ids, ['1', '88', '88', '2']);
    expect(player.occurrences, occurrences);
    // Each copy has its own length, and what follows starts at its end.
    expect(player.starts, [0, 10000, 24000, 38000]);
    expect(playback.queue.map(itemOrigin).toList(), [
      queueOriginContext,
      queueOriginManual,
      queueOriginContext,
      queueOriginContext
    ]);
    expect(playback.snapshot.playing, isTrue);
    expect(playback.currentIndex, 0);
    expect(player.loads(1), loads);
    player.listen(1);
    expect(player.position, const Duration(seconds: 4));
  });

  for (final playing in [true, false]) {
    test(
        'the song that is ${playing ? 'playing' : 'paused'} goes on from the '
        'same place', () async {
      final player = Player();
      final playback = player.playback;
      await playback.playQueue([track(9), track(2)]);
      player.listen(4);
      if (!playing) await playback.pause();
      await playback.replaceTrack(9, track(88, seconds: 14));
      expect(player.ids, ['88', '2']);
      expect(playback.snapshot.currentMediaItem!.id, '88');
      expect(playback.snapshot.currentMediaItem!.duration,
          const Duration(seconds: 14));
      expect(player.position, const Duration(seconds: 4));
      expect(playback.snapshot.playing, playing);
      expect(player.starts, [0, 14000]);
      if (!playing) await playback.play();
      expect(player.loads(88), greaterThan(0));
      expect(playback.snapshot.playing, isTrue);
    });
  }

  test('a place past the end of a shorter copy does not skip the song',
      () async {
    final player = Player();
    final playback = player.playback;
    await playback.playQueue([track(9, seconds: 20), track(2)]);
    player.listen(15);
    await playback.replaceTrack(9, track(88, seconds: 12));
    expect(playback.snapshot.currentMediaItem!.id, '88');
    expect(player.position, lessThan(const Duration(seconds: 12)));
  });

  test('shuffle keeps its order', () async {
    final player = Player();
    final playback = player.playback;
    await playback.playQueue([for (var id = 1; id < 9; id++) track(id)]);
    await playback.toggleShuffle();
    final order = [for (final cue in playback.snapshot.cues) cue.queueIndex];
    await playback.replaceTrack(5, track(88, seconds: 14));
    expect([for (final cue in playback.snapshot.cues) cue.queueIndex], order);
    expect(player.ids, contains('88'));
    expect(player.ids, isNot(contains('5')));
  });

  test('a list read before plays the new copy, twice replaced or not',
      () async {
    final player = Player();
    final playback = player.playback;
    await playback.replaceTrack(9, track(88, seconds: 14));
    await playback.replaceTrack(88, track(90, seconds: 16));
    expect(player.asked, isEmpty);
    await playback.playTrack(track(9));
    expect(player.ids, ['90']);
    expect(playback.queue.single.duration, const Duration(seconds: 16));
    expect(player.asked, [90]);
    // The first upload chosen again can come back under its first ID.
    await playback.replaceTrack(90, track(9));
    expect(player.ids, ['9']);
    await playback.playTrack(track(88));
    expect(player.ids, ['9']);
  });

  test('without a link the old copy stays, and Play asks again', () async {
    final player = Player();
    final playback = player.playback;
    await playback.playQueue([track(9), track(2)]);
    await playback.pause();
    player.offline = true;
    await playback.replaceTrack(9, track(88));
    expect(player.ids, ['9', '2']);
    await playback.play();
    expect(player.ids, ['9', '2']);
    expect(playback.snapshot.playing, isTrue);
    await playback.pause();
    player.offline = false;
    await playback.play();
    expect(player.ids, ['88', '2']);
    expect(playback.snapshot.playing, isTrue);
  });

  test('the next account knows nothing of it', () async {
    final player = Player();
    final playback = player.playback;
    await playback.playQueue([track(1)]);
    await playback.replaceTrack(9, track(88));
    await playback.retireAccount();
    await playback.playTrack(track(9));
    expect(player.ids, ['9']);
  });
}
