import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'context_radio_test.dart' show owned, ranked, stream;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const deadline = Duration(seconds: 3);
  Uri url(int id) => Uri.parse('https://fixture.invalid/$id.mp3');
  late CatalogPlaybackFixture f;
  late PlaybackState player;
  late Completer<void> played, signed;
  late Future<void> handback;
  late Future<int> edit;
  late int before;

  // Interrupt the first Radio rank (11) with request 9. While Play for 9
  // is held, request 10. Hold its signer past the return of the transport.
  Future<void> requestPair(
      {bool prequeued = false,
      bool holdPlay = false,
      bool refuse = false}) async {
    SharedPreferences.setMockInitialValues({});
    final loading = Completer<void>(), loaded = Completer<void>();
    final playing = Completer<void>(), signing = Completer<void>();
    played = Completer<void>();
    signed = Completer<void>();
    f = CatalogPlaybackFixture(
      remote: true,
      override: (o) async {
        if (o.path == '/radio/recommendations') {
          return jsonReply(ranked([stream(), owned(11)]));
        }
        if (o.path == '/playback/urls' && o.data['trackIds'].contains(10)) {
          signing.complete();
          await signed.future;
          if (refuse) {
            return jsonReply({
              'urls': [],
              'unavailable': [
                {'trackId': 10, 'code': 'audio_unavailable'}
              ]
            });
          }
        }
        return null;
      },
    )..accountId = 'A';
    addTearDown(() async {
      for (final gate in [loaded, played, signed]) {
        if (!gate.isCompleted) gate.complete();
      }
      await pumpEventQueue();
      await f.dispose();
    });
    player = f.player
      ..setDiscoveryRadioSource(f.catalog)
      ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
    await player.playQueue([local(7)]);
    f.advance(60001);
    await pumpEventQueue();
    expect(player.currentItem?.id, 'catalog:$songId');
    before = f.plays.length;
    if (prequeued) {
      await player.playNext(local(9));
    } else {
      f.sourceLoadGate = (source) async {
        if (source != url(11) || loading.isCompleted) return;
        loading.complete();
        await loaded.future;
      };
    }
    f.sourcePlayGate = (source) async {
      if (source != url(9) || playing.isCompleted) return;
      playing.complete();
      await played.future;
    };
    handback = player.skipToNext();
    if (!prequeued) {
      await loading.future.timeout(deadline);
      final first = player.playNext(local(9));
      loaded.complete();
      await first.timeout(deadline);
    }
    await playing.future.timeout(deadline);
    edit = player.enqueueAll([local(10)]);
    await signing.future.timeout(deadline);
    if (holdPlay) return;
    played.complete();
    await pumpEventQueue();
    expect(player.currentItem?.id, '9');
    expect(f.engine.isPlaying, isTrue);
    expect(f.plays.skip(before), [url(9)]);
  }

  Future<void> releaseSigner({bool cancelled = false}) async {
    signed.complete();
    expect(await edit.timeout(deadline), cancelled ? 0 : 1);
    await handback.timeout(deadline);
    await pumpEventQueue();
    if (cancelled) {
      expect(player.queue.map((i) => i.id), isNot(contains('10')));
    } else {
      expect(player.queue.map((i) => i.id), ['7', '9', '10']);
    }
  }

  Future<void> finish() async {
    f.advance(60001);
    await pumpEventQueue();
  }

  for (final path in [
    'interrupted',
    'prequeued',
    'held Play',
    'resume before signing'
  ]) {
    test('Pause reaches the returned cue without waiting for a signer: $path',
        () async {
      await requestPair(
          prequeued: path == 'prequeued', holdPlay: path == 'held Play');
      final paused = player.pause();
      if (!played.isCompleted) played.complete();
      await pumpEventQueue();
      expect(f.engine.isPlaying, isFalse);
      expect(player.isPlaying, isFalse);
      await paused.timeout(deadline);
      if (path == 'resume before signing') {
        await player.play().timeout(deadline);
        expect(f.engine.isPlaying, isTrue);
      }
      await releaseSigner();
      if (path != 'resume before signing') {
        expect(f.engine.isPlaying, isFalse);
        await player.play().timeout(deadline);
      }
      expect(player.currentItem?.id, '9');
      await finish();
      expect(player.currentItem?.id, '10');
      await finish();
      expect(f.plays.skip(before), [url(9), url(9), url(10), url(11)]);
    });
  }

  for (final steps in ['Next', 'End', 'Next End', 'End Next', 'Next Next']) {
    test('$steps gives the pending request one playing turn', () async {
      await requestPair();
      final advances = <Future<void>>[];
      for (final step in steps.split(' ')) {
        if (step == 'Next') {
          advances.add(player.skipToNext());
        } else {
          await finish();
        }
      }
      await releaseSigner();
      await Future.wait(advances).timeout(deadline);
      expect(player.currentItem?.id, '10');
      expect(f.engine.isPlaying, isTrue);
      expect(f.plays.skip(before), [url(9), url(10)]);
      await finish();
      expect(f.plays.skip(before), [url(9), url(10), url(11)]);
    });
  }

  for (final natural in [false, true]) {
    test('Refused edit leaves one Radio turn (natural: $natural)', () async {
      await requestPair(refuse: true);
      final refused =
          expectLater(edit, throwsA(isA<SignedAudioUrlException>()));
      final advance = natural ? finish() : player.skipToNext();
      if (natural) await advance;
      signed.complete();
      await refused.timeout(deadline);
      await Future.wait([handback, advance]).timeout(deadline);
      await pumpEventQueue();
      expect(player.queue.map((i) => i.id), ['7', '9', '11']);
      expect(f.plays.skip(before), [url(9), url(11)]);
    });
  }

  test('A fresh Next after Pause and Resume can still win', () async {
    await requestPair();
    final stale = player.skipToNext();
    await player.pause().timeout(deadline);
    await player.play().timeout(deadline);
    final fresh = player.skipToNext();
    await releaseSigner();
    await Future.wait([stale, fresh]).timeout(deadline);
    expect(f.plays.skip(before), [url(9), url(9), url(10)]);
  });

  test('Account retirement discards the pending edit and end', () async {
    await requestPair();
    await finish();
    await player.retireAccount().timeout(deadline);
    await releaseSigner(cancelled: true);
    expect(player.queue, isEmpty);
    expect(f.plays.skip(before), [url(9)]);
  });

  test('Pause retires the waiting Next but keeps the request', () async {
    await requestPair();
    final advance = player.skipToNext();
    await player.pause().timeout(deadline);
    await releaseSigner();
    await advance.timeout(deadline);
    expect(player.currentItem?.id, '9');
    expect(f.engine.isPlaying, isFalse);
    await player.play();
    await finish();
    expect(player.currentItem?.id, '10');
  });

  test('Seek keeps the pending request on the same cue', () async {
    await requestPair();
    const position = Duration(seconds: 5);
    await player.seek(position).timeout(deadline);
    await releaseSigner();
    expect(player.position, position);
    expect(f.engine.isPlaying, isTrue);
    await finish();
    expect(player.currentItem?.id, '10');
  });

  test('Off stops after the signed request, not before it', () async {
    await requestPair();
    player.setEndOfQueueMode(EndOfQueueMode.off);
    await releaseSigner();
    await finish();
    expect(player.currentItem?.id, '10');
    await finish();
    expect(f.engine.isPlaying, isFalse);
    expect(f.plays.skip(before), [url(9), url(10)]);
  });

  test('Stop retires the signer and stops the audible manual cue', () async {
    await requestPair();
    await player.stop().timeout(deadline);
    expect(f.engine.isPlaying, isFalse);
    await releaseSigner(cancelled: true);
    expect(f.engine.isPlaying, isFalse);
  });

  for (final atEnd in [false, true]) {
    test('A replacement wins over late edits and advances (end: $atEnd)',
        () async {
      await requestPair();
      if (atEnd) await finish();
      final pending = player.skipToNext();
      await player.playQueue([local(13)]).timeout(deadline);
      await releaseSigner(cancelled: true);
      await pending.timeout(deadline);
      expect(player.currentItem?.id, '13');
      expect(f.plays.skip(before), [url(9), url(13)]);
    });
  }
}
