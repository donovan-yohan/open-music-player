import 'dart:async';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/audio/song_row_presentation.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/models/mix_plan.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_voice.dart';

const second = Duration(seconds: 4);
Future<void> turn() => Future<void>.delayed(Duration.zero);
Future<void> reached(bool Function() predicate) async {
  for (var i = 0; i < 500; i++) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 8));
  }
  fail('predicate did not settle');
}

Map<String, Object> track(int id) => {
      'trackId': '$id',
      'id': id,
      'title': 'Track $id',
      'artist': 'Fixture',
      'duration': 10,
    };

class Gate {
  final entered = Completer<void>();
  final allow = Completer<void>();
  Future<void> wait() {
    if (!entered.isCompleted) entered.complete();
    return allow.future;
  }

  void open() {
    if (!allow.isCompleted) allow.complete();
  }
}

class ClockTime {
  var now = DateTime.utc(2026);
  DateTime read() => now;
}

class Clock extends DefaultTimelineClock {
  Clock(ClockTime time)
      : super(now: time.read, uiTickInterval: const Duration(hours: 1));
  final seekGate = Gate();
  final log = <String>[];
  @override
  Future<void> seek(int ms) async {
    log.add('seek:$ms');
    if (!seekGate.entered.isCompleted) await seekGate.wait();
    await super.seek(ms);
    log.add('seekAck:$ms');
  }

  @override
  Future<void> play() async {
    log.add('play:$positionMs');
    await super.play();
  }
}

class Fixture {
  Fixture({this.slots});
  final int? slots;
  final bPlay = Gate();
  final freshProcessingB = Gate();
  bool holdFreshProcessing = false;
  final completions = <Object>[];
  bool holdBPlay = false;
  bool holdAnyBSeek = false;
  final loadB = Gate(),
      unloadB = Gate(),
      freshSeekB = Gate(),
      freshReadyB = Gate();
  final time = ClockTime();
  late final clock = Clock(time);
  final calls = <String>[];
  final voices = <ProbeVoice>[];
  final snaps = <PlaybackSnapshot>[];
  int bLoads = 0;
  bool holdFreshSeek = false;
  bool holdFreshReady = false;
  bool earlyReady = false;
  bool rejectOldB = true;
  ProbeVoice makeVoice() {
    final v = ProbeVoice(this, '${voices.length}');
    voices.add(v);
    return v;
  }

  late final PlaybackEngine engine = PlaybackEngine(
    clock: clock,
    voiceFactory: makeVoice,
    voicePool: slots == null
        ? null
        : VoicePool(
            clock: clock,
            voiceFactory: makeVoice,
            maxVoices: slots!,
            warmSpareVoices: 0),
  );
  late final PlaybackState state = PlaybackState(
    engine,
    signedAudioUrlService: SignedAudioUrlService.withRequester((body) async {
      final ids = (body['trackIds'] as List).cast<int>();
      calls.add('sign:${ids.join(',')}');
      return {
        'urls': [
          for (final id in ids)
            {
              'trackId': id,
              'url': 'https://example.invalid/$id.mp3',
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(days: 1))
                  .toIso8601String(),
            },
        ],
        'unavailable': <Map<String, dynamic>>[],
      };
    }),
    persistence: QueuePersistenceStore(),
    persistenceDebounce: Duration.zero,
  );

  void saved({int startB = 4000}) {
    final now = DateTime.utc(2026);
    final plan = MixPlan(
      id: 'restoreFixture',
      schemaVersion: 1,
      version: 1,
      name: 'Fixture',
      createdAt: now,
      updatedAt: now,
      summary: MixPlanSummary(
        clipCount: 2,
        trackIds: ['1', '2'],
        durationMs: startB + 8000,
      ),
      clips: [
        MixPlanClip(
          clipId: 'A',
          queueItemId: 'occ-A',
          trackId: '1',
          sourceStartMs: 0,
          sourceEndMs: 10000,
          timelineStartMs: 0,
        ),
        MixPlanClip(
          clipId: 'B',
          queueItemId: 'occ-B',
          trackId: '2',
          sourceStartMs: 2000,
          sourceEndMs: 10000,
          timelineStartMs: startB,
          gainDb: -12,
        ),
      ],
    );
    SharedPreferences.setMockInitialValues({
      QueuePersistenceStore.storageKey: QueueSnapshot(
        tracks: [track(1), track(2)],
        currentIndex: 1,
        positionMs: 711,
        session: MixSession.fromMixPlan(
          plan: plan,
          queue: const [
            MediaItem(id: '1', title: 'A', duration: Duration(seconds: 10)),
            MediaItem(id: '2', title: 'B', duration: Duration(seconds: 10)),
          ],
        ),
      ).encode(),
    });
    final sub = state.snapshotStream.listen(snaps.add);
    final completed = engine.clipCompletionStream.listen(completions.add);
    addTearDown(() async {
      clock.seekGate.open();
      loadB.open();
      unloadB.open();
      freshSeekB.open();
      freshReadyB.open();
      bPlay.open();
      freshProcessingB.open();
      await turn();
      await completed.cancel();
      await sub.cancel();
      state.dispose();
      await clock.dispose();
      print('TRACE ${clock.log} $calls');
      print(
        'PUBLIC ${snaps.where((s) => s.cues.isNotEmpty).map((s) => (
              s.currentCueId,
              s.globalPosition.inMilliseconds,
              s.localPosition.inMilliseconds,
              s.playing,
              s.processingState.name,
              s.activeVoiceCount
            )).toSet()}',
      );
    });
  }

  Future<void> atClock(int ms) async {
    await clock.seekGate.entered.future.timeout(second);
    expect(clock.log, ['seek:$ms']);
    expect(calls.where((v) => v.contains('/2.mp3')), isEmpty);
    expect(state.queue, isEmpty);
    expect(state.timelineModel.clips, isEmpty);
    expect(snaps.where((s) => s.cues.isNotEmpty), isEmpty);
    expect(calls.where((v) => v.startsWith('load:')), isEmpty);
    clock.seekGate.open();
  }

  Future<void> accepted(int ms, Future<void> restore) async {
    await loadB.entered.future.timeout(second);
    await restore.timeout(second);
    expect(loadB.allow.isCompleted, isFalse);
    expect(clock.log, ['seek:$ms', 'seekAck:$ms']);
    expect(state.snapshot.currentCueId, 'B');
    expect(state.snapshot.cues[1].queueItemId, 'occ-B');
    expect(state.position.inMilliseconds, 711);
    expect(state.timelinePositionMs, ms);
    expect(state.isPlaying, isFalse);
    expect(calls.where((v) => v.startsWith('play:')), isEmpty);
    expect(
      snaps
          .where((s) => s.cues.isNotEmpty)
          .map(
            (s) => (
              s.currentCueId,
              s.globalPosition.inMilliseconds,
              s.localPosition.inMilliseconds,
              s.playing,
            ),
          )
          .toSet(),
      {('B', ms, 711, false)},
    );
  }
}

class ProbeVoice extends FakeVoice {
  final Fixture f;
  Uri? uri;
  bool oldB = false;
  bool freshB = false;
  bool pendingReceipt = false;
  bool _waitingProcessing = false;
  ProbeVoice(this.f, super.debugId);
  @override
  bool get isLoaded => !pendingReceipt && super.isLoaded;
  @override
  bool get isReady => !_waitingProcessing && super.isReady;
  @override
  Stream<VoiceEvent> get events => !f.holdFreshProcessing
      ? super.events
      : super.events.asyncMap((event) async {
          if (event.kind == VoiceEventKind.ready && _waitingProcessing) {
            await f.freshProcessingB.wait();
            _waitingProcessing = false;
          }
          return event;
        });
  String get key => '$debugId:${uri?.path}';
  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    uri = source;
    f.calls.add('load:$key@$initialLocalPositionMs');
    if (source.path == '/2.mp3') {
      oldB = ++f.bLoads == 1;
      freshB = f.bLoads == 2;
      if (oldB) {
        await f.loadB.wait();
        if (f.rejectOldB) {
          f.calls.add('refuse:$key');
          throw StateError('fixture late decoder refusal');
        }
      }
      if (freshB && f.holdFreshReady) {
        pendingReceipt = true;
        if (f.earlyReady) {
          await super.load(
            source,
            initialLocalPositionMs: initialLocalPositionMs,
          );
          f.calls.add('earlyReady:$key');
        }
        await f.freshReadyB.wait();
        pendingReceipt = false;
        if (f.earlyReady) {
          f.calls.add('readyLoadAck:$key');
          return;
        }
      }
    }
    if (freshB && f.holdFreshProcessing) _waitingProcessing = true;
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
    f.calls.add('readyLoadAck:$key');
  }

  @override
  Future<void> seekLocal(int ms) async {
    f.calls.add('seek:$key@$ms');
    if ((freshB && f.holdFreshSeek ||
            uri?.path == '/2.mp3' && f.holdAnyBSeek) &&
        !f.freshSeekB.entered.isCompleted) {
      await f.freshSeekB.wait();
    }
    await super.seekLocal(ms);
    f.calls.add('seekAck:$key@$ms');
  }

  @override
  Future<void> play() async {
    expect(isReady, isTrue);
    f.calls.add('play:$key@$currentLocalPositionMs');
    if (uri?.path == '/2.mp3' && f.holdBPlay) await f.bPlay.wait();
    await super.play();
  }

  @override
  Future<void> release() async {
    if (uri == null) return super.release();
    f.calls.add('unload:$key');
    if (oldB) await f.unloadB.wait();
    await super.release();
    f.calls.add('unloadAck:$key');
    uri = null;
    oldB = false;
    freshB = false;
    _waitingProcessing = false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final start in [4000, 12000]) {
    test(
      'one Resume submits exact saved Voice positions after Load ACKs (start=$start)',
      () async {
        final f = Fixture()
          ..saved(startB: start)
          ..rejectOldB = false;
        final restore = f.state.restore();
        await f.atClock(start + 711);
        await f.accepted(start + 711, restore);
        final b = f.voices.singleWhere((v) => v.oldB);
        final bKey = b.key;
        f.loadB.open();
        f.unloadB.open();
        await reached(() => f.calls.contains('readyLoadAck:$bKey'));
        await turn();
        expect(f.state.snapshot.currentCueId, 'B');
        expect(f.state.isPlaying, isFalse);
        await f.state.play().timeout(second);
        await turn();
        final firstPlays = f.calls.where((x) => x.startsWith('play:')).toList();
        print(
          'SETTLED start=$start afterFirst=${f.state.snapshot.currentCueId}/${f.state.isPlaying} plays=$firstPlays',
        );
        expect(firstPlays.map((call) => call.split(':').last),
            unorderedEquals([if (start == 4000) '/1.mp3@4711', '/2.mp3@2711']));
        expect(f.state.isPlaying, isTrue);
        expect(f.calls.where((s) => s.startsWith('sign:')), ['sign:1,2']);
      },
    );
  }

  test('coincident startup cursor never Loads a superseded restore target',
      () async {
    final f = Fixture()..saved(startB: 12000);
    f.clock.durationMs = 30000;
    f.clock.updateScrub(12711);
    expect(f.clock.positionMs, 12711); // Exact saved B demand before Seek.
    final restore = f.state.restore();
    Future<void>? replacement;
    try {
      // On the predecessor the eager Load blocks the clock command itself.
      // Let it settle so the test can exercise the same held-ACK replacement.
      await Future.any(
              [f.clock.seekGate.entered.future, f.loadB.entered.future])
          .timeout(second);
      f.loadB.open();
      f.unloadB.open();
      await f.clock.seekGate.entered.future.timeout(second);
      expect(f.clock.log, ['seek:12711']);
      expect(f.state.queue, isEmpty);
      replacement = f.state.playQueue([track(3)]);
    } finally {
      f.clock.seekGate.open();
      await restore.timeout(second);
      await replacement?.timeout(second);
    }
    await reached(() => f.calls
        .any((call) => call.startsWith('play:') && call.contains('/3.mp3')));
    expect(f.clock.log, contains('seekAck:12711'));
    expect(f.bLoads, 0, reason: 'unaccepted restore must not dispatch B Load');
    expect(
        f.snaps
            .where((s) => s.cues.isNotEmpty)
            .map((s) => s.currentMediaItem?.id)
            .toSet(),
        {'3'});
  });

  test(
      'replacement before clock ACK never submits retired B Load or publishes the trial',
      () async {
    final f = Fixture()..saved();
    final restore = f.state.restore();
    await f.clock.seekGate.entered.future.timeout(second);
    expect(f.state.timelineModel.clips, isEmpty);
    final replacement = f.state.playQueue([track(3)]);
    f.clock.seekGate.open();
    await Future.any<void>([replacement, f.loadB.entered.future])
        .timeout(second);
    // Allow a violating predecessor to finish rollback before asserting the
    // recorded submission; a blocked replacement is not the RED oracle.
    f.loadB.open();
    f.unloadB.open();
    await restore.timeout(second);
    await replacement.timeout(second);
    await reached(
      () => f.calls.any((x) => x.startsWith('play:') && x.contains('/3.mp3')),
    );
    expect(
      f.calls.where((x) => x.startsWith('play:') && !x.contains('/3.mp3')),
      isEmpty,
    );
    expect(f.bLoads, 0, reason: 'retired target must never enter Voice.load');
    expect(
      f.snaps
          .where((s) => s.cues.isNotEmpty)
          .map((s) => s.currentMediaItem?.id)
          .toSet(),
      {'3'},
    );
  });

  for (final reject in [true, false]) {
    test(
      'real nonempty replacement beats retired B Load (reject=$reject)',
      () async {
        final f = Fixture()
          ..saved()
          ..rejectOldB = reject;
        final restore = f.state.restore();
        await f.atClock(4711);
        await f.accepted(4711, restore);
        final oldKey = f.voices.singleWhere((v) => v.oldB).key;
        await f.state.playQueue([track(3)]).timeout(second);
        await reached(
          () =>
              f.calls.any((x) => x.startsWith('play:') && x.contains('/3.mp3')),
        );
        expect(f.loadB.allow.isCompleted, isFalse);
        expect(f.state.currentItem?.id, '3');
        f.loadB.open();
        await f.unloadB.entered.future.timeout(second);
        expect(
          f.calls.where(
            (x) => x.startsWith('seek:$oldKey') || x.startsWith('play:$oldKey'),
          ),
          isEmpty,
        );
        expect(f.state.currentItem?.id, '3');
        f.unloadB.open();
        await reached(() => f.calls.contains('unloadAck:$oldKey'));
        expect(
          f.voices.where((v) => v.isPlaying).map((v) => v.uri?.path).toSet(),
          {'/3.mp3'},
        );
      },
    );
  }

  for (final processing in ['at-ACK', 'early', 'late']) {
    final early = processing == 'early';
    test(
      'sole B waits for Load and target seek ACK after earlier refusal (processing=$processing)',
      () async {
        final f = Fixture()
          ..saved(startB: 12000)
          ..holdFreshReady = true
          ..earlyReady = early
          ..holdFreshProcessing = processing == 'late'
          ..holdFreshSeek = true;
        final restore = f.state.restore();
        await f.atClock(12711);
        await f.accepted(12711, restore);
        final play = f.state.play();
        await f.freshReadyB.entered.future.timeout(second);
        f.loadB.open();
        await f.unloadB.entered.future.timeout(second);
        f.unloadB.open();
        await play.timeout(second);
        final freshKey = f.voices.singleWhere((v) => v.freshB).key;
        final held = f.clock.isBufferingHeld;
        final beforePlay =
            f.calls.where((s) => s.startsWith('play:$freshKey')).toList();
        final beforeSeek =
            f.calls.where((s) => s.startsWith('seek:$freshKey')).toList();
        final row = songRowPresentationFor(
          f.state.snapshot,
          trackId: '2',
          queueItemId: 'occ-B',
        );
        f.time.now = f.time.now.add(const Duration(milliseconds: 600));
        f.clock.tickForTest();
        await turn();
        final beforeAck = f.state.timelinePositionMs;
        f.freshReadyB.open();
        print(
          'READY_DISCRIMINATOR early=$early held=$held clock=$beforeAck row=${row.label} seekBeforeLoadAck=$beforeSeek playBeforeLoadAck=$beforePlay',
        );
        if (processing == 'late') {
          await f.freshProcessingB.entered.future.timeout(second);
          await reached(() => f.calls.contains('readyLoadAck:$freshKey'));
          expect(f.voices.singleWhere((v) => v.freshB).isLoaded, isTrue);
          expect(f.voices.singleWhere((v) => v.freshB).isReady, isFalse);
          expect(f.clock.isBufferingHeld, isTrue);
          expect(f.calls.where((s) => s.startsWith('seek:$freshKey')), isEmpty);
          expect(f.calls.where((s) => s.startsWith('play:')), isEmpty);
          f.freshProcessingB.open();
        }
        await f.freshSeekB.entered.future.timeout(second);
        final heldUntilSeek = f.clock.isBufferingHeld;
        final rowWhileSeeking = songRowPresentationFor(f.state.snapshot,
            trackId: '2', queueItemId: 'occ-B');
        f.time.now = f.time.now.add(const Duration(milliseconds: 600));
        f.clock.tickForTest();
        await turn();
        final beforeSeekAck = f.state.timelinePositionMs;
        expect(f.calls.where((s) => s.startsWith('play:')), isEmpty);
        f.freshSeekB.open();
        await reached(() => f.calls.any((x) => x.startsWith('play:$freshKey')));
        expect(beforeSeek, isEmpty);
        expect(beforePlay, isEmpty);
        expect(row, isNot(SongRowPresentation.playing));
        expect(rowWhileSeeking, isNot(SongRowPresentation.playing));
        expect(held, isTrue);
        expect(heldUntilSeek, isTrue);
        expect(beforeAck, 12711);
        expect(beforeSeekAck, 12711);
        expect(f.calls.where((s) => s.startsWith('play:')),
            ['play:$freshKey@2711']);
        expect(f.completions, isEmpty);
      },
    );
  }
  test(
    'paused restore owns B until real Play; fresh B seek ACK and late refusal',
    () async {
      final f = Fixture()
        ..saved()
        ..holdFreshSeek = true;
      final restore = f.state.restore();
      await f.atClock(4711);
      await f.accepted(4711, restore);
      final oldKey = f.voices.singleWhere((v) => v.oldB).key;
      final play = f.state.play();
      await f.freshSeekB.entered.future.timeout(second);
      expect(f.loadB.allow.isCompleted, isFalse);
      expect(f.calls.where((x) => x.startsWith('play:')), isEmpty);
      f.freshSeekB.open();
      await play.timeout(second);
      await reached(
        () => f.calls.where((x) => x.startsWith('play:')).length >= 2,
      );
      expect(
        f.calls
            .where((x) => x.startsWith('play:'))
            .map((x) => x.split(':').last)
            .toSet(),
        {'/1.mp3@4711', '/2.mp3@2711'},
      );
      expect(
        f.calls.where((x) => x.startsWith('load:') && x.contains('/2.mp3')),
        hasLength(2),
      );
      expect(f.calls.where((x) => x.startsWith('sign:')), ['sign:1,2']);
      f.loadB.open();
      await f.unloadB.entered.future.timeout(second);
      expect(
        f.calls.where(
          (x) => x.startsWith('seek:$oldKey') || x.startsWith('play:$oldKey'),
        ),
        isEmpty,
      );
      expect(f.calls.where((x) => x.startsWith('load:$oldKey')), hasLength(1));
      f.unloadB.open();
      await reached(() => f.calls.contains('unloadAck:$oldKey'));
      expect(f.state.timelinePositionMs, 4711);
      expect(f.state.isPlaying, isTrue);
      expect(
        f.voices.where((v) => v.isPlaying).map((v) => v.uri?.path).toSet(),
        {'/1.mp3', '/2.mp3'},
      );
    },
  );

  test('healthy overlap A advances while late B has no Load ACK', () async {
    final f = Fixture()
      ..saved()
      ..holdFreshReady = true
      ..earlyReady = true;
    final restore = f.state.restore();
    await f.atClock(4711);
    await f.accepted(4711, restore);
    final play = f.state.play();
    await f.freshReadyB.entered.future.timeout(second);
    final b = f.voices.singleWhere((v) => v.freshB);
    await play.timeout(second);
    expect(b.isReady, isTrue);
    expect(b.isLoaded, isFalse);
    expect(f.calls.where((s) => s.startsWith('play:')), ['play:0:/1.mp3@4711']);
    expect(f.clock.isBufferingHeld, isFalse);
    expect(
        songRowPresentationFor(f.state.snapshot,
            trackId: '1', queueItemId: 'occ-A'),
        SongRowPresentation.playing);
    f.time.now = f.time.now.add(const Duration(milliseconds: 600));
    f.clock.tickForTest();
    await reached(() => f.state.timelinePositionMs == 5311);
    f.freshReadyB.open();
    await reached(() => f.calls.any((v) => v.startsWith('play:${b.key}')));
    expect(f.calls.where((s) => s.startsWith('play:')),
        ['play:0:/1.mp3@4711', 'play:${b.key}@3311']);
    expect(f.completions, isEmpty);
  });

  test('sole B waits for actual Voice start after its target seek ACK',
      () async {
    final f = Fixture()
      ..saved(startB: 12000)
      ..rejectOldB = false
      ..holdBPlay = true;
    final restore = f.state.restore();
    await f.atClock(12711);
    await f.accepted(12711, restore);
    final b = f.voices.singleWhere((v) => v.oldB);
    f.loadB.open();
    await reached(() => f.calls.contains('readyLoadAck:${b.key}'));
    final resume = f.state.play();
    await f.bPlay.entered.future.timeout(second);
    await resume.timeout(second);
    final held = f.clock.isBufferingHeld;
    final row = songRowPresentationFor(f.state.snapshot,
        trackId: '2', queueItemId: 'occ-B');
    f.time.now = f.time.now.add(const Duration(milliseconds: 600));
    f.clock.tickForTest();
    await turn();
    final cursor = f.state.timelinePositionMs;
    f.bPlay.open();
    await reached(() => b.isPlaying && !f.clock.isBufferingHeld);
    expect(held, isTrue);
    expect(cursor, 12711);
    expect(row, SongRowPresentation.selected);
    expect(
        songRowPresentationFor(f.state.snapshot,
            trackId: '2', queueItemId: 'occ-B'),
        SongRowPresentation.playing);
    expect(f.calls.where((s) => s.startsWith('play:')), ['play:${b.key}@2711']);
    expect(f.completions, isEmpty);
  });

  test('one-slot Resume waits for Load retirement before reusing the slot',
      () async {
    final f = Fixture(slots: 1)
      ..saved(startB: 12000)
      ..holdFreshSeek = true;
    final restore = f.state.restore();
    await f.atClock(12711);
    await f.accepted(12711, restore);
    final resume = f.state.play();
    final b = f.voices.single;
    // Wait for Resume to detach its old demand while the Load is still held.
    // No slot is free until the captured Load *and* unload drain.
    await reached(() => f.engine.activeVoiceCount == 0);
    expect(f.bLoads, 1);
    f.loadB.open();
    await f.unloadB.entered.future.timeout(second);
    expect(f.bLoads, 1);
    expect(f.calls.where((s) => s.startsWith('play:')), isEmpty);
    f.unloadB.open();
    await f.freshSeekB.entered.future.timeout(second);
    expect(f.calls.where((s) => s.startsWith('play:')), isEmpty);
    expect(f.state.timelinePositionMs, 12711);
    f.freshSeekB.open();
    await resume.timeout(second);
    await reached(() => b.isPlaying);
    expect(f.bLoads, 2);
    expect(f.calls.where((s) => s.startsWith('play:')), ['play:${b.key}@2711']);
    expect(f.completions, isEmpty);
  });

  for (final select in [false, true]) {
    test(
        'deliberate ${select ? 'selection' : 'Pause'} revokes one Resume at held B seek',
        () async {
      final f = Fixture()
        ..saved(startB: 12000)
        ..rejectOldB = false;
      final restore = f.state.restore();
      await f.atClock(12711);
      await f.accepted(12711, restore);
      final b = f.voices.singleWhere((v) => v.oldB);
      f.loadB.open();
      await reached(() => f.calls.contains('readyLoadAck:${b.key}'));
      await turn();
      f.holdAnyBSeek = true;
      final resume = f.state.play();
      await f.freshSeekB.entered.future.timeout(second);
      final superseder = select ? f.state.skipToIndex(0) : f.state.pause();
      f.freshSeekB.open();
      await resume.timeout(second);
      await superseder.timeout(second);
      expect(f.calls.where((s) => s.startsWith('play:')), isEmpty);
      expect(f.state.isPlaying, isFalse);
      expect(f.state.snapshot.currentCueId, select ? 'A' : 'B');
      expect(f.completions, isEmpty);
    });
  }
}
