import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:http/http.dart' as http;
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/tempo_automation.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:open_music_player/models/timeline_clip.dart';

import 'support/catalog_fixture.dart';

const _limit = Duration(seconds: 3);
const _root = MethodChannel('com.ryanheise.just_audio.methods');
const _session = MethodChannel('com.ryanheise.audio_session');
const _codec = StandardMethodCodec();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('catalog selection reaches just_audio as the exact temporary MP3',
      () async {
    final rig = _Rig();
    final wire = CatalogWire((options) =>
        options.path.endsWith('/stream') ? fullSong() : page([song()]));
    final state = PlaybackState(rig.engine,
        signedAudioUrlService: SignedAudioUrlService(wire.api));
    addTearDown(() async {
      for (final platform in rig.all) {
        platform.unblock();
      }
      final closed = rig.engine.playbackErrors.drain<void>();
      state.dispose();
      await closed.timeout(_limit);
      await rig.dispose();
    });
    final entry =
        (await CatalogApi(wire.api).browse(query: 'signal')).results.single;
    expect(
        await state.playCatalogSong(entry, current: () => true).timeout(_limit),
        isTrue);
    final player = await rig.endpoint.next();
    final selected = player.loadedSource!;
    final child = (selected['children'] as List).single as Map;
    expect(child['headers'], isNull);
    final uri = Uri.parse(child['uri'] as String);
    expect(uri.toString(), isNot(contains(copyId)));
    if (kIsWeb) {
      expect(uri.scheme, 'blob');
      expect((await http.get(uri)).bodyBytes, silence());
    } else {
      expect(uri.scheme, 'http');
      expect(uri.host, InternetAddress.loopbackIPv4.address);
      // Only the randomly addressed local just_audio proxy receives traffic.
      final client = _Loopback().createHttpClient(null)
        ..findProxy = (_) => 'DIRECT';
      try {
        final request = await client.getUrl(uri);
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=94-100');
        final response = await request.close().timeout(_limit);
        expect(response.statusCode, 206);
        expect(response.headers.contentType!.mimeType, 'audio/mpeg');
        expect(await response.expand((chunk) => chunk).toList(),
            silence().sublist(94, 101));
        final full = await (await client.getUrl(uri)).close().timeout(_limit);
        expect(full.statusCode, 200);
        expect(await full.expand((chunk) => chunk).toList(), silence());
      } finally {
        client.close(force: true);
      }
    }
    expect(player.playCount, 1);
    await state.leaveCatalog().timeout(_limit);
    expect(state.queue, isEmpty);
    if (kIsWeb) {
      await expectLater(http.get(uri), throwsA(isA<http.ClientException>()));
    }
  });

  for (final boundary in ['speed', 'pitch', 'neutral', 'current']) {
    test('late-join tuning receipt: $boundary', () async {
      final rig = _Rig(prepareTimeout: const Duration(milliseconds: 30));
      final loadEntered = Completer<void>();
      final loadReply = Completer<void>();
      final tuningEntered = Completer<void>();
      final tuningReply = Completer<void>();
      final returned = Completer<void>();
      final fallback = <Set<String>>[];
      final statuses = <Map<String, VoiceEventKind>>[];
      final pool = rig.engine.pool;
      final fallbackSub = pool.pitchFallbackClipIdsStream.listen(fallback.add);
      final statusSub = pool.voiceStatusStream.listen(statuses.add);
      final neutral = boundary == 'neutral';
      final current = boundary == 'current';
      final heldMethod = boundary == 'pitch' ? 'setPitch' : 'setSpeed';
      MixClip clip(String id, {int at = 0, PlaybackRateAutomation? rate}) =>
          MixClip(
            audioSourceRef: 'https://fixture.invalid/$id.wav',
            rateAutomation: rate ?? const PlaybackRateAutomation(),
            placement: TimelineClip.clamped(
                id: id,
                trackId: id,
                sourceDurationMs: 60000,
                sourceStartMs: 0,
                sourceEndMs: 60000,
                timelineStartMs: at),
          );
      final peer = clip('main');
      final join = clip('join',
          at: 5000,
          rate: PlaybackRateAutomation(
              pitchMode: neutral ? pitchModePreserve : pitchModeFollowTempo,
              segments: neutral
                  ? const [
                      PlaybackRateSegment(
                          startMs: 6000,
                          endMs: 7900,
                          startRate: 1.2,
                          endRate: 1)
                    ]
                  : const [
                      PlaybackRateSegment(
                          startMs: 5000,
                          endMs: 9000,
                          startRate: 1,
                          endRate: 1.4)
                    ]));
      final oldRate = join.playbackRateAt(6000);
      final freshRate = join.playbackRateAt(7900);
      try {
        await rig.engine.start();
        await rig.engine.loadMix(TimelineModel(clips: [peer, join]));
        final main = await rig.endpoint.next();
        await rig.engine.play();
        await main.plays.next();
        (await main.samples.next()).complete(0);
        final started = rig.released;
        (await main.samples.next()).complete(25000);
        await started;

        rig.onNextEndpoint = (endpoint) {
          endpoint.beforeLoadReply = () async {
            loadEntered.complete();
            await loadReply.future;
          };
          endpoint.onTune = (method, value) async {
            if (method == heldMethod &&
                value == oldRate &&
                !tuningEntered.isCompleted) {
              tuningEntered.complete();
              await tuningReply.future;
              endpoint.tuningWire.add(('returned $method', value));
              returned.complete();
            }
            if (neutral && method == 'setPitch') {
              throw MissingPluginException('Darwin has no setPitch');
            }
          };
        };
        rig.advance(6000);
        rig.clock.tickForTest();
        final b = await rig.endpoint.next();
        await loadEntered.future.timeout(_limit);
        await pool.syncAt(6000).timeout(_limit);
        b.tuningWire.clear();
        final voice = pool.activeVoices['join']!;
        Future<void> confirmStart(int offset) async {
          final observed = voice.events
              .firstWhere((event) => event.kind == VoiceEventKind.started)
              .timeout(_limit);
          (await b.samples.next()).complete(offset);
          (await b.samples.next()).complete(offset + 25000);
          await observed;
          expect(pool.hasStartedCue('join'), isTrue);
        }

        loadReply.complete();
        await tuningEntered.future.timeout(_limit);
        final oldCalls = <(String, num)>[
          ('seek', join.sourcePositionAt(6000) * 1000),
          ('setSpeed', oldRate),
          if (heldMethod == 'setPitch') ('setPitch', oldRate),
        ];
        expect(b.tuningWire, oldCalls);
        expect(b.playCount, 0);

        if (current) {
          tuningReply.complete();
          await b.plays.next();
          await confirmStart(join.sourcePositionAt(6000) * 1000);
          expect(b.tuningWire, [
            ...oldCalls,
            ('returned setSpeed', oldRate),
            ('setPitch', oldRate),
            ('play', join.sourcePositionAt(6000) * 1000)
          ]);
          expect(b.playCount, 1);
          return;
        }

        rig.advance(1900);
        rig.clock.tickForTest();
        await pool.syncAt(7900).timeout(_limit);
        expect(rig.clock.positionMs, 7900);
        expect(b.playCount, 0);
        await rig.engine.play().timeout(_limit);
        await b.plays.next();
        expect(tuningReply.isCompleted, isFalse);
        expect(pool.activeVoices['join'], same(voice));
        expect(b.loadCount, 1);
        final submitted = b.tuningWire.skip(oldCalls.length).toList();
        final freshOffset = join.sourcePositionAt(7900) * 1000;
        await confirmStart(freshOffset);
        // Explicit Play's real driver seek/retune/start all overtake the old
        // reply. A neutral target must still be sent if old speed was issued.
        final freshSpeed = submitted.where((e) => e.$1 == 'setSpeed').toList();
        expect(submitted.last, ('play', freshOffset));
        if (!neutral) {
          expect(freshSpeed, [('setSpeed', freshRate)]);
          expect(
              submitted,
              containsAllInOrder([
                ('seek', freshOffset),
                ('setSpeed', freshRate),
                ('setPitch', freshRate),
                ('play', freshOffset),
              ]));
        }
        final beforeReturn = b.tuningWire.length;
        tuningReply.complete();
        await returned.future.timeout(_limit);
        await Future<void>.delayed(Duration.zero);
        expect(b.tuningWire.skip(beforeReturn),
            [('returned $heldMethod', oldRate)],
            reason: 'old successful reply must not submit another control');
        expect(pool.pitchFallbackClipIds, isNot(contains('join')));
        expect(fallback, everyElement(isNot(contains('join'))));
        expect(statuses.map((status) => status['join']),
            isNot(contains(VoiceEventKind.error)));
        expect(freshSpeed, [('setSpeed', freshRate)],
            reason: 'an issued old rate is not the acknowledged neutral cache');
        final settledCalls = b.tuningWire.length;
        await pool.syncAt(7900).timeout(_limit);
        expect(b.tuningWire.skip(settledCalls), isEmpty,
            reason: 'old reply must not replace the successor tuning cache');
        expect(b.playCount, 1);
      } finally {
        if (!loadReply.isCompleted) loadReply.complete();
        if (!tuningReply.isCompleted) tuningReply.complete();
        await fallbackSub.cancel();
        await statusSub.cancel();
        await rig.dispose();
      }
    });
  }

  for (final started in [false, true]) {
    test(
        'decoder EOF before the final Queue tick with start observed: $started',
        () async {
      final rig = _Rig();
      final wire = CatalogWire((o) => o.path == '/playback/urls'
          ? jsonReply({
              'urls': [
                {
                  'trackId': 8,
                  'url': 'https://fixture.invalid/8.mp3',
                  'expiresAt': '2099-01-01T00:00:00Z',
                }
              ]
            })
          : page([]));
      final p = PlaybackState(rig.engine,
          signedAudioUrlService: SignedAudioUrlService(wire.api),
          accountIdProvider: () async => 'A')
        ..setDiscoveryRadioSource(CatalogApi(wire.api))
        ..setEndOfQueueMode(EndOfQueueMode.discoveryRadio);
      addTearDown(() async {
        for (final platform in rig.all) {
          platform.unblock();
        }
        final closed = rig.engine.playbackErrors.drain<void>();
        p.dispose();
        await closed.timeout(_limit);
        await rig.dispose();
      });
      await p.playTrack({'id': 8, 'title': 'Owned 8', 'duration': 60});
      final cue = p.snapshot.currentCueId!;
      final endpoint = await rig.endpoint.next();
      final lifetime = await endpoint.plays.next();
      final first = await endpoint.samples.next();
      if (started) {
        first.complete(0);
        final released = rig.released;
        (await endpoint.samples.next()).complete(25000);
        await released;
      }
      expect(rig.engine.hasStartedCue(cue), started);
      final completed = rig.engine.pool.voiceStatusStream
          .firstWhere((status) => status[cue] == VoiceEventKind.completed);
      await endpoint.emit(4, 60000000);
      lifetime.complete();
      await completed.timeout(_limit);
      if (!started) first.complete(null);
      expect(rig.engine.hasStartedCue(cue), isFalse);
      expect(rig.clock.isBufferingHeld, isFalse);
      rig.advance(60001);
      rig.clock.tickForTest();
      expect(rig.clock.positionMs, 60000);
      await pumpEventQueue();
      expect(wire.requests.map((o) => o.path), [
        '/playback/urls',
        if (started) '/catalog/recommendations',
      ]);
    });
  }

  test('entered Play and Ready cannot release hold; raw advancement can',
      () async {
    final rig = _Rig();
    addTearDown(rig.dispose);
    final endpoint = await rig.load();
    await rig.engine.play();
    final lifetime = await endpoint.plays.next();
    final beforeStart = await endpoint.samples.next();
    expect(rig.mainVoice.isPlaying, isTrue); // Intent only.
    await endpoint.emit(3, 125000); // Untagged Ready/position is not a receipt.
    beforeStart.complete(null);
    final first = await endpoint.samples.next();
    rig.advance(300);
    expect(rig.started, isFalse);
    expect(rig.clock.isBufferingHeld, isTrue);
    expect(rig.clock.positionMs, 0);
    first.complete(500000);
    final unchanged = await endpoint.samples.next();
    unchanged.complete(500000);
    final advancing = await endpoint.samples.next();
    expect(rig.started, isFalse);
    final released = rig.released;
    advancing.complete(525000);
    await released;
    expect(rig.started, isTrue);
    expect(lifetime.isCompleted, isFalse);
    rig.advance(80);
    expect(rig.clock.positionMs, 80);
    expect(endpoint.playCount, 1);

    final finished = rig.mainVoice.events.firstWhere(
      (event) => event.kind == VoiceEventKind.completed,
    );
    await endpoint.emit(4, 60000000);
    lifetime.complete();
    await finished.timeout(_limit);
    expect(rig.started, isFalse);
    expect(rig.clock.isBufferingHeld, isFalse);
  });

  test('clock read errors back off and break the sample pair', () async {
    final rig = _Rig();
    addTearDown(rig.dispose);
    final endpoint = await rig.load();
    await rig.engine.play();
    final lifetime = await endpoint.plays.next();
    (await endpoint.samples.next()).complete(500000);
    var read = await endpoint.samples.next();
    for (final minimumMs in [70, 150, 310]) {
      final elapsed = Stopwatch()..start();
      read.completeError(PlatformException(code: 'error'));
      read = await endpoint.samples.next();
      expect(elapsed.elapsedMilliseconds, greaterThanOrEqualTo(minimumMs));
      expect(rig.clock.isBufferingHeld, isTrue);
    }
    read.complete(600000);
    final advancing = await endpoint.samples.next();
    expect(rig.started, isFalse);
    expect(rig.clock.isBufferingHeld, isTrue);
    final released = rig.released;
    advancing.complete(625000);
    await released;
    expect(rig.started, isTrue);
    expect(lifetime.isCompleted, isFalse);
    expect(endpoint.playCount, 1);
  });

  test('a lost clock reply permits recovery without another Play', () async {
    final rig = _Rig();
    addTearDown(rig.dispose);
    final endpoint = await rig.load();
    await rig.engine.play();
    final lifetime = await endpoint.plays.next();
    final lost = await endpoint.samples.next();
    (await endpoint.samples.next()).complete(125000);
    final advancing = await endpoint.samples.next();
    expect(lost.isCompleted, isFalse);
    expect(rig.clock.isBufferingHeld, isTrue);
    final released = rig.released;
    advancing.complete(150000);
    await released;
    expect(rig.started, isTrue);
    expect(lifetime.isCompleted, isFalse);
    expect(endpoint.playCount, 1);
    lost.complete(900000);
  });

  test('lost clock reads are bounded across Pause and Play on one player',
      () async {
    final rig = _Rig();
    addTearDown(rig.dispose);
    final endpoint = await rig.load();
    await rig.engine.play();
    await endpoint.plays.next();
    final first = await endpoint.samples.next();
    final second = await endpoint.samples.next();
    // A timer retry after the second deadline would be a third outstanding call.
    await Future<void>.delayed(const Duration(milliseconds: 1150));
    expect(endpoint.sampleCount, 2);
    await rig.engine.pause().timeout(_limit);
    await rig.engine.play();
    final lifetime = await endpoint.plays.next();
    await Future<void>.delayed(const Duration(milliseconds: 140));
    expect(endpoint.sampleCount, 2);
    expect(rig.started, isFalse);
    expect(rig.clock.isBufferingHeld, isTrue);

    // The timeout's eventual result releases capacity but cannot prove start.
    first.complete(100000);
    (await endpoint.samples.next()).complete(500000);
    final advanced = await endpoint.samples.next();
    expect(rig.started, isFalse);
    final released = rig.released;
    advanced.complete(525000);
    await released;
    expect(rig.started, isTrue);
    expect(lifetime.isCompleted, isFalse);
    expect(endpoint.playCount, 2);
    second.completeError(PlatformException(code: 'error'));
  });

  for (final retirement in ['Pause', 'Seek', 'replacement']) {
    test('a late clock read error cannot retry after $retirement', () async {
      final rig = _Rig();
      addTearDown(rig.dispose);
      final endpoint = await rig.load();
      await rig.engine.play();
      await endpoint.plays.next();
      final read = await endpoint.samples.next();
      Future<void>? seek;
      Completer<void>? seekAck;
      switch (retirement) {
        case 'Pause':
          await rig.engine.pause();
        case 'Seek':
          endpoint.holdSeek = true;
          seek = rig.engine.seek(4000);
          seekAck = await endpoint.seeks.next();
        case 'replacement':
          final replacement = await rig.load(replacement: true);
          expect(replacement, isNot(same(endpoint)));
      }
      expect(endpoint.sampleCount, 1);
      read.completeError(PlatformException(code: 'error'));
      // Keep the new seek or playback probe pending past the first retry.
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(endpoint.sampleCount, 1);
      expect(rig.started, isFalse);
      seekAck?.complete();
      await seek?.timeout(_limit);
    });
  }

  test('Pause retires held advancement; newer Play needs its own samples',
      () async {
    final rig = _Rig();
    addTearDown(rig.dispose);
    final endpoint = await rig.load();
    await rig.engine.play();
    await endpoint.plays.next();
    (await endpoint.samples.next()).complete(500000);
    final oldAdvance = await endpoint.samples.next();
    await rig.engine.pause();
    await endpoint.emit(3, 900000);
    expect(rig.started, isFalse);
    await rig.engine.play();
    final newLifetime = await endpoint.plays.next();
    final freshBaseline = await endpoint.samples.next();
    oldAdvance.complete(900000);
    freshBaseline.complete(500000);
    final freshAdvance = await endpoint.samples.next();
    expect(rig.started, isFalse);
    expect(rig.clock.isBufferingHeld, isTrue);
    final released = rig.released;
    freshAdvance.complete(520000);
    await released;
    expect(rig.started, isTrue);
    expect(newLifetime.isCompleted, isFalse);
    expect(endpoint.playCount, 2);
  });

  test('Seek retires held advancement before ACK; pending Play is not proof',
      () async {
    final rig = _Rig();
    addTearDown(rig.dispose);
    final endpoint = await rig.load();
    await rig.engine.play();
    await endpoint.plays.next();
    (await endpoint.samples.next()).complete(500000);
    final oldAdvance = await endpoint.samples.next();
    endpoint.holdSeek = true;
    final seek = rig.engine.seek(4000);
    final seekAck = await endpoint.seeks.next();
    oldAdvance.complete(600000);
    await endpoint.emit(3, 4000000);
    expect(rig.started, isFalse);
    expect(rig.clock.isBufferingHeld, isTrue);
    expect(endpoint.playCount, 1);
    seekAck.complete();
    await seek.timeout(_limit);
    final lifetime = await endpoint.plays.next();
    (await endpoint.samples.next()).complete(4000000);
    final moved = await endpoint.samples.next();
    expect(rig.started, isFalse);
    expect(rig.clock.positionMs, 4000);
    final released = rig.released;
    moved.complete(4025000);
    await released;
    expect(rig.started, isTrue);
    expect(lifetime.isCompleted, isFalse);
  });

  test('a healthy peer releases the clock without marking a pending deck',
      () async {
    final rig = _Rig();
    addTearDown(rig.dispose);
    final pending = await rig.load(overlap: true);
    final peer = await rig.endpoint.next();
    await rig.engine.play();
    await pending.plays.next();
    final peerLifetime = await peer.plays.next();
    final heldRead = await pending.samples.next();
    (await peer.samples.next()).complete(125000);
    final peerAdvance = await peer.samples.next();
    final released = rig.released;
    peerAdvance.complete(150000);
    await released;
    expect(rig.engine.hasStartedCue('peer'), isTrue);
    expect(rig.started, isFalse);
    expect(peerLifetime.isCompleted, isFalse);
    // Urgent disposal does not join either observation or Play lifetime.
    await rig.engine.dispose().timeout(_limit);
    final count = pending.sampleCount;
    heldRead.completeError(PlatformException(code: 'error'));
    await Future<void>.delayed(const Duration(milliseconds: 140));
    expect(pending.sampleCount, count);
    expect(rig.started, isFalse);
  });

  test('old platform sample cannot start a removed and re-included cue',
      () async {
    final rig = _Rig(maxVoices: 1);
    addTearDown(rig.dispose);
    final first = await rig.load();
    final voice = rig.mainVoice;
    await rig.engine.play();
    await first.plays.next();
    (await first.samples.next()).complete(100000);
    final oldAdvance = await first.samples.next();
    final oldRetry = await first.samples.next();
    await rig.engine.pause();
    await rig.engine.loadMix(TimelineModel());
    final replacement = await rig.load(replacement: true);
    expect(replacement, isNot(same(first)));
    expect(rig.mainVoice, same(voice));

    await rig.engine.play();
    final lifetime = await replacement.plays.next();
    (await replacement.samples.next()).complete(100000);
    final newAdvance = await replacement.samples.next();
    oldAdvance.complete(200000);
    oldRetry.completeError(PlatformException(code: 'error'));
    await replacement.emit(3, 200000);
    expect(rig.started, isFalse);
    expect(rig.clock.isBufferingHeld, isTrue);
    final released = rig.released;
    newAdvance.complete(125000);
    await released;
    expect(rig.started, isTrue);
    expect(lifetime.isCompleted, isFalse);
  });

  test('edit away and back cannot reuse an outstanding start sample', () async {
    final rig = _Rig();
    addTearDown(rig.dispose);
    final endpoint = await rig.load();
    await rig.engine.play();
    final lifetime = await endpoint.plays.next();
    (await endpoint.samples.next()).complete(100000);
    final oldAdvance = await endpoint.samples.next();
    final original = rig.engine.pool.model;
    final voice = rig.mainVoice;
    final remove =
        rig.engine.loadMix(TimelineModel(), preserveActivePlayback: true);
    final reinclude =
        rig.engine.loadMix(original, preserveActivePlayback: true);
    await Future.wait([remove, reinclude]).timeout(_limit);
    expect(rig.mainVoice, same(voice));
    final baseline = await endpoint.samples.next();
    oldAdvance.complete(200000);
    baseline.complete(100000);
    final freshAdvance = await endpoint.samples.next();
    expect(rig.started, isFalse);
    expect(rig.clock.isBufferingHeld, isTrue);
    final released = rig.released;
    freshAdvance.complete(125000);
    await released;
    expect(rig.started, isTrue);
    expect(endpoint.playCount, 1);
    expect(endpoint.loadCount, 1);
    expect(lifetime.isCompleted, isFalse);
  });

  test('preserving resize retains hard resync but not its old start proof',
      () async {
    final rig = _Rig(driftInterval: const Duration(milliseconds: 10));
    addTearDown(rig.dispose);
    final endpoint = await rig.load();
    final clip = rig.engine.pool.model.clips.single;
    TimelineModel model(int tailEndMs) => TimelineModel(clips: [
          clip,
          MixClip(
            placement: TimelineClip.clamped(
              id: 'tail',
              trackId: 'tail',
              sourceDurationMs: 60000,
              sourceStartMs: 0,
              sourceEndMs: tailEndMs,
              timelineStartMs: 120000,
            ),
          ),
        ]);
    await rig.engine.loadMix(model(60000), preserveActivePlayback: true);
    await rig.engine.play();
    final lifetime = await endpoint.plays.next();
    (await endpoint.samples.next()).complete(10000);
    final started = rig.released;
    (await endpoint.samples.next()).complete(35000);
    await started;
    final voice = rig.mainVoice;
    endpoint.holdSeek = true;
    await endpoint.emit(3, 5000000); // Trigger real drift correction.
    final seekAck = await endpoint.seeks.next();
    expect(rig.started, isFalse);
    await rig.engine.loadMix(model(30000), preserveActivePlayback: true);
    expect(rig.engine.pool.model.durationMs, 150000);
    expect(rig.mainVoice, same(voice));
    expect(endpoint.sampleCount, 2);
    seekAck.complete();
    final baseline = await endpoint.samples.next();
    expect(rig.started, isFalse);
    baseline.complete(0);
    final progress = await endpoint.samples.next();
    expect(rig.clock.isBufferingHeld, isTrue);
    final resumed = rig.released;
    progress.complete(25000);
    await resumed;
    expect(rig.started, isTrue);
    expect(endpoint.playCount, 1);
    expect(endpoint.loadCount, 1);
    expect(lifetime.isCompleted, isFalse);
  });
}

class _Loopback extends HttpOverrides {}

class _Rig {
  _Rig(
      {Duration driftInterval = const Duration(hours: 1),
      int? maxVoices,
      Duration prepareTimeout = const Duration(milliseconds: 900)}) {
    clock = DefaultTimelineClock(
      now: () => now,
      uiTickInterval: const Duration(hours: 1),
    );
    engine = PlaybackEngine(
      clock: clock,
      voicePool: VoicePool(
        clock: clock,
        maxVoices: maxVoices ?? TimelineModel.maxConcurrentVoices,
        warmSpareVoices: maxVoices == 1 ? 0 : 1,
        prepareTimeout: prepareTimeout,
        driftCheckInterval: driftInterval,
        voiceFactory: () {
          final voice = JustAudioVoice(
            debugId: 'voice-${voices.length}',
            player: AudioPlayer(
              handleAudioSessionActivation: false,
              handleInterruptions: false,
              androidApplyAudioAttributes: false,
            ),
          );
          voices.add(voice);
          return voice;
        },
      ),
    );
    messenger.setMockMethodCallHandler(_session, (_) async => null);
    messenger.setMockMethodCallHandler(_root, (call) async {
      if (call.method == 'init') {
        final id = (call.arguments as Map)['id'] as String;
        final player = _Endpoint(messenger, id);
        onNextEndpoint?.call(player);
        onNextEndpoint = null;
        all.add(player);
        endpoint.add(player);
      }
      return <String, Object?>{};
    });
  }

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final voices = <JustAudioVoice>[];
  final all = <_Endpoint>[];
  final endpoint = _Mailbox<_Endpoint>();
  void Function(_Endpoint)? onNextEndpoint;
  DateTime now = DateTime.utc(2026);
  late final DefaultTimelineClock clock;
  late final PlaybackEngine engine;
  bool get started => engine.hasStartedCue('main');
  Voice get mainVoice => engine.pool.activeVoices['main']!;
  Future<void> get released =>
      clock.isBufferingHeldStream.firstWhere((held) => !held).timeout(_limit);
  void advance(int ms) => now = now.add(Duration(milliseconds: ms));

  Future<_Endpoint> load(
      {bool overlap = false, bool replacement = false}) async {
    if (all.isEmpty) await engine.start();
    MixClip clip(String id, String rendition) => MixClip(
          audioSourceRef: 'https://fixture.invalid/$rendition.wav',
          queueItemId: rendition,
          placement: TimelineClip.clamped(
              id: id,
              trackId: rendition,
              sourceDurationMs: 60000,
              sourceStartMs: 0,
              sourceEndMs: 60000,
              timelineStartMs: 0),
        );
    await engine
        .loadMix(TimelineModel(clips: [
          clip('main', replacement ? 'replacement' : 'main'),
          if (overlap) clip('peer', 'peer'),
        ]))
        .timeout(_limit);
    return endpoint.next();
  }

  Future<void> dispose() async {
    for (final player in all) {
      player.unblock();
    }
    await engine.dispose().timeout(_limit);
    await clock.dispose();
    messenger.setMockMethodCallHandler(_root, null);
    messenger.setMockMethodCallHandler(_session, null);
    for (final player in all) {
      player.dispose();
    }
  }
}

class _Endpoint {
  _Endpoint(this.messenger, String id)
      : methods = MethodChannel('com.ryanheise.just_audio.methods.$id'),
        events = MethodChannel('com.ryanheise.just_audio.events.$id'),
        data = MethodChannel('com.ryanheise.just_audio.data.$id') {
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(data, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      switch (call.method) {
        case 'load':
          loadedSource = (call.arguments as Map)['audioSource'] as Map?;
          loadCount++;
          if (beforeLoadReply case final beforeReply?) await beforeReply();
          await emit(3, 0);
          return <String, Object?>{'duration': 60000000};
        case 'play':
          tuningWire.add(('play', position));
          playCount++;
          final play = Completer<void>();
          activePlay = play;
          plays.add(play);
          await play.future;
        case 'pause':
          if (activePlay?.isCompleted == false) activePlay!.complete();
        case 'seek':
          final position = (call.arguments as Map)['position'] as int;
          tuningWire.add(('seek', position));
          if (holdSeek) {
            holdSeek = false;
            final ack = pendingSeek = Completer<void>();
            seeks.add(ack);
            await ack.future;
          }
          this.position = position;
          await emit(3, position);
        case 'setSpeed' || 'setPitch':
          final key = call.method == 'setSpeed' ? 'speed' : 'pitch';
          final value = (call.arguments as Map)[key] as double;
          tuningWire.add((call.method, value));
          if (onTune case final tune?) await tune(call.method, value);
        case 'soundqPlaybackClock':
          sampleCount++;
          final reading = Completer<int?>();
          if (closing) return null;
          expect(activePlay?.isCompleted, isFalse,
              reason: 'Clock read must follow Play dispatch on this player');
          pendingReads.add(reading);
          samples.add(reading);
          return reading.future
              .whenComplete(() => pendingReads.remove(reading));
      }
      return <String, Object?>{};
    });
  }

  final TestDefaultBinaryMessenger messenger;
  final MethodChannel methods, events, data;
  final plays = _Mailbox<Completer<void>>();
  final seeks = _Mailbox<Completer<void>>();
  final samples = _Mailbox<Completer<int?>>();
  final pendingReads = <Completer<int?>>{};
  final tuningWire = <(String, num)>[];
  Future<void> Function()? beforeLoadReply;
  Future<void> Function(String, double)? onTune;
  int position = 0;
  Completer<void>? activePlay, pendingSeek;
  int playCount = 0;
  Map? loadedSource;
  int loadCount = 0;
  int sampleCount = 0;
  bool holdSeek = false;
  bool closing = false;

  Future<void> emit(int state, int position) => messenger.handlePlatformMessage(
      events.name,
      _codec.encodeSuccessEnvelope(<String, Object?>{
        'processingState': state,
        'updatePosition': position,
        'updateTime': DateTime.now().millisecondsSinceEpoch,
        'bufferedPosition': 60000000,
        'duration': 60000000,
        'currentIndex': 0,
      }),
      (_) {});

  void unblock() {
    closing = true;
    if (activePlay?.isCompleted == false) activePlay!.complete();
    if (pendingSeek?.isCompleted == false) pendingSeek!.complete();
    for (final read in pendingReads.toList()) {
      if (!read.isCompleted) read.complete(null);
    }
  }

  void dispose() {
    for (final channel in [methods, events, data]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  }
}

class _Mailbox<T> {
  final _values = <T>[];
  Completer<T>? _reader;
  void add(T value) {
    final reader = _reader;
    _reader = null;
    if (reader == null) {
      _values.add(value);
    } else {
      reader.complete(value);
    }
  }

  Future<T> next() {
    if (_values.isNotEmpty) return Future.value(_values.removeAt(0));
    assert(_reader == null);
    final reader = _reader = Completer<T>();
    return reader.future.timeout(_limit);
  }
}
