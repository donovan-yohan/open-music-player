import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire, reply;
import 'support/fake_voice.dart';

final _initial = Uri.parse('https://objects.invalid/42.mp3?sig=initial');
final _renewed = Uri.parse('https://objects.invalid/42.mp3?sig=renewed');
final _other = Uri.parse('https://objects.invalid/43.mp3?sig=other');
const _deadline = Duration(seconds: 15);
const _lastMillisecond = Duration(milliseconds: 1);

Matcher _expired(int trackId) => isA<SignedAudioUrlException>()
    .having((error) => error.code, 'code', 'PLAYBACK_URL_EXPIRED')
    .having((error) => error.trackId, 'track ID', trackId);
final _loadTimeout = isA<TimeoutException>()
    .having((error) => error.message, 'message',
        'Renewed source did not acknowledge load')
    .having((error) => error.duration, 'duration', _deadline);

void main() {
  testWidgets('Resume refusal retires on B selection and cannot recur on A',
      (tester) async {
    final f = _Fixture();
    try {
      await f.start(tester);
      final a = f.state.snapshot.currentCueId;
      final refusal = await f.showRefusal(tester);
      final feedback = f.state.ordinaryResumeRefusalGuard(refusal)!;
      expect(feedback(), isTrue);

      await _command(tester, f.state.skipToIndex(1));
      expect(f.state.currentItem?.id, '43');
      expect(f.state.snapshot.currentCueId, isNot(a));
      final errorAtBSelection = f.state.playbackError;
      expect(feedback(), isFalse);
      await _command(tester, f.state.play());
      expect(f.plays, [_initial, _other]);
      final errorAfterBPlay = f.state.playbackError;
      await _command(tester, f.state.pause());
      await _command(tester, f.state.skipToIndex(0));
      expect(f.state.snapshot.currentCueId, a);
      expect(feedback(), isFalse);
      expect(f.requests, [
        [42, 43],
        [42]
      ]);
      expect(
        [errorAtBSelection, errorAfterBPlay, f.state.playbackError],
        [null, null, null],
        reason: 'The displayed A refusal must retire at B, not hide until ABA',
      );
    } finally {
      await f.close(tester);
    }
  });

  testWidgets('unobserved A to B to A permanently retires the old refusal',
      (tester) async {
    final f = _Fixture();
    try {
      await f.start(tester);
      final a = f.state.snapshot.currentCueId;
      await f.showRefusal(tester);
      await _command(tester, f.state.skipToIndex(1));
      expect(f.state.snapshot.currentCueId, isNot(a));
      // No feedback reads or Play while B owns selection.
      await _command(tester, f.state.skipToIndex(0));
      expect(f.state.snapshot.currentCueId, a);
      expect(f.plays, [_initial]);
      expect(f.state.playbackError, isNull);
    } finally {
      await f.close(tester);
    }
  });

  testWidgets('B can publish its own refusal after retiring A', (tester) async {
    final f = _Fixture(otherRefreshSoon: true);
    try {
      await f.start(tester);
      final a = await f.showRefusal(tester);
      await _command(tester, f.state.skipToIndex(1));
      final b = await f.showRefusal(tester, trackId: 43);
      expect(f.state.ordinaryResumeRefusalGuard(a)!(), isFalse);
      expect(f.state.ordinaryResumeRefusalGuard(b)!(), isTrue);
      expect(f.state.currentItem?.id, '43');
      expect(f.requests, [
        [42, 43],
        [42],
        [43]
      ]);
      expect(f.plays, [_initial]);
    } finally {
      await f.close(tester);
    }
  });

  testWidgets(
      'reindexing the same selected cue preserves its displayed refusal',
      (tester) async {
    final f = _Fixture();
    try {
      await f.start(tester);
      final a = f.state.snapshot.currentCueId;
      final refusal = await f.showRefusal(tester);
      await _command(tester, f.state.reorderPlaybackQueue(0, 1));
      expect(f.state.snapshot.currentQueueIndex, 1);
      expect(f.state.snapshot.currentCueId, a);
      expect(f.state.playbackError, refusal.message);
      expect(f.plays, [_initial]);
    } finally {
      await f.close(tester);
    }
  });

  testWidgets('new generic playback failure survives selection',
      (tester) async {
    final f = _Fixture();
    try {
      await f.start(tester);
      final refusal = await f.showRefusal(tester);
      f.engine.reportSignedQueueError(refusal.message);
      await tester.idle();
      expect(f.state.ordinaryResumeRefusalGuard(refusal)!(), isFalse);
      await _command(tester, f.state.skipToIndex(1));
      await _command(tester, f.state.play());
      expect(f.plays, [_initial, _other]);
      expect(f.state.playbackError, refusal.message);
    } finally {
      await f.close(tester);
    }
  });

  for (final newerFailure in [false, true]) {
    testWidgets(
        'successful same-cue Resume retry ${newerFailure ? 'preserves a newer generic failure' : 'clears only the prior refusal'}',
        (tester) async {
      final f = _Fixture();
      try {
        await f.start(tester);
        final a = f.state.snapshot.currentCueId;
        final refusal = await f.showRefusal(tester);
        if (newerFailure) {
          f.beforeRenewedPlay = () async {
            f.engine.reportSignedQueueError(refusal.message);
            await Future<void>.microtask(() {});
          };
        }
        f.nextExpiry = () => DateTime.now().add(const Duration(hours: 1));
        await _command(tester, f.state.play());
        expect(f.state.snapshot.currentCueId, a);
        expect(f.plays, [_initial, _renewed]);
        expect(f.state.playbackError, newerFailure ? refusal.message : null);
      } finally {
        await f.close(tester);
      }
    });
  }

  testWidgets('older same-cue retry cannot erase a newer typed refusal',
      (tester) async {
    final f = _Fixture();
    final releaseReply = Completer<void>();
    try {
      await f.start(tester);
      final a = f.state.snapshot.currentCueId;
      final originalRefusal = await f.showRefusal(tester);
      final replyHeld = Completer<void>();
      f.nextExpiry = () => DateTime.now().add(const Duration(hours: 1));
      f.beforeReply = () {
        replyHeld.complete();
        return releaseReply.future;
      };
      final old = _Outcome(f.state.play());
      await tester.idle();
      expect(replyHeld.isCompleted, isTrue);
      expect(old.done, isFalse);
      final newRefusal = await f.showRefusal(tester);
      expect(newRefusal, isNot(same(originalRefusal)));
      expect(f.state.ordinaryResumeRefusalGuard(newRefusal)!(), isTrue);
      releaseReply.complete();
      await _command(tester, old.settled);
      expect(old.error, isNull);
      expect(f.state.snapshot.currentCueId, a);
      expect(f.state.ordinaryResumeRefusalGuard(newRefusal)!(), isTrue);
      expect(f.state.playbackError, newRefusal.message);
      expect(f.plays, [_initial]);
      expect(f.requests, [
        [42, 43],
        [42],
        [42],
        [42]
      ]);
    } finally {
      if (!releaseReply.isCompleted) releaseReply.complete();
      await f.close(tester);
    }
  });

  for (final scenario in _Timeout.values) {
    testWidgets('ordinary Resume Load timeout ${scenario.name}',
        (tester) async {
      final f = _Fixture();
      final load = _HeldLoad();
      try {
        await f.start(tester);
        final a = f.state.snapshot.currentCueId;
        final incumbent = f.state.currentItem;
        final inWindow = scenario == _Timeout.inWindow ||
            scenario == _Timeout.joinedInWindow;
        final expiry = DateTime.now().add(
            inWindow ? const Duration(hours: 1) : const Duration(seconds: 3));
        f.nextExpiry = () => expiry;
        f.heldLoad = load;
        final publishedErrors = <String>[];
        f.state.addListener(() {
          if (f.state.playbackError case final error?) {
            publishedErrors.add(error);
          }
        });
        final first = _Outcome(f.state.play());
        await tester.idle();
        expect(load.entered.isCompleted, isTrue);
        expect(DateTime.now().isBefore(expiry), isTrue);
        expect(f.state.currentItem, same(incumbent));
        expect(f.loads.where((url) => url == _renewed), [_renewed]);
        expect(f.plays, [_initial]);

        final joined = scenario == _Timeout.unjoinedExpired ||
                scenario == _Timeout.inWindow
            ? null
            : _Outcome(f.state.play());
        await tester.idle();
        expect(joined?.done ?? false, isFalse);
        _Outcome? newer;
        bool? sliderAdmitted;
        const seek = Duration(milliseconds: 100);
        switch (scenario) {
          case _Timeout.newerPause:
            newer = _Outcome(f.state.pause());
          case _Timeout.newerSelection:
            newer = _Outcome(f.state.skipToIndex(1));
          case _Timeout.newerQueue:
            newer = _Outcome(f.state.playQueue([_Fixture.other]));
          case _Timeout.newerAccount:
            newer = _Outcome(f.state.retireAccount());
          case _Timeout.newerAdmittedSlider:
          case _Timeout.newerRefusedSlider:
            newer = _Outcome(f.state
                .seekDesktopSlider(seek, f.state.snapshot,
                    transportGeneration: f.state.transportCommandGeneration,
                    stillCurrent: () =>
                        scenario == _Timeout.newerAdmittedSlider)
                .then<void>((admitted) => sliderAdmitted = admitted));
          default:
            break;
        }
        await tester.pump(_deadline - _lastMillisecond);
        expect(first.done, isFalse);
        expect(joined?.done ?? false, isFalse);
        expect(newer?.done ?? false, isFalse);
        if (!inWindow) {
          // Signed descriptors read wall time, unlike the virtual native
          // timeout above. Observe the actual crossing while Load is held.
          await tester.runAsync(() async {
            final remaining = expiry.difference(DateTime.now());
            if (!remaining.isNegative) {
              await Future<void>.delayed(remaining + _lastMillisecond);
            }
          });
          expect(DateTime.now().isBefore(expiry), isFalse);
          expect(first.done, isFalse);
        }
        await tester.pump(_lastMillisecond);
        await tester.idle();
        expect(first.done, isTrue,
            reason: 'Deadline must beat held native ACK');
        expect(joined?.done ?? true, isTrue);
        expect(load.release.isCompleted, isFalse);
        expect(load.unloaded.isCompleted, isFalse);
        // Capture boundary observations before late ACK or successor drain.
        final errorAtTimeout = f.state.playbackError;
        final playsAtTimeout = f.plays.toList();
        final firstError = first.error;
        final joinedError = joined?.error;
        expect(DateTime.now().isBefore(expiry), inWindow);

        load.release.complete();
        await _command(tester, load.unloaded.future);
        if (newer != null) {
          await _command(tester, newer.settled);
          expect(newer.error, isNull);
        }
        expect(f.loads.where((url) => url == _renewed), [_renewed]);
        expect(
            f.plays, [_initial, if (scenario == _Timeout.newerQueue) _other]);
        expect(playsAtTimeout.where((uri) => uri == _renewed), isEmpty);
        expect(f.requests, [
          [42, 43],
          [42],
          if (scenario == _Timeout.newerQueue) [43],
        ]);
        if (scenario == _Timeout.newerAccount) {
          expect(f.state.queue, isEmpty);
        } else if (scenario == _Timeout.newerSelection ||
            scenario == _Timeout.newerQueue) {
          expect(f.state.currentItem?.id, '43');
        } else {
          expect(f.state.currentItem, same(incumbent));
          expect(f.state.snapshot.currentCueId, a);
        }
        if (scenario == _Timeout.newerAdmittedSlider ||
            scenario == _Timeout.newerRefusedSlider) {
          final admits = scenario == _Timeout.newerAdmittedSlider;
          expect(sliderAdmitted, admits);
          expect(f.state.position, admits ? seek : Duration.zero);
        }
        final refuses = scenario == _Timeout.unjoinedExpired ||
            scenario == _Timeout.joinedExpired ||
            scenario == _Timeout.newerRefusedSlider;
        print('RESUME_TIMEOUT ${scenario.name} first=$firstError '
            'joined=$joinedError visibleAtDeadline=$errorAtTimeout '
            'sliderAdmitted=$sliderAdmitted '
            'trialLoads=${f.loads.where((url) => url == _renewed).length} '
            'trialPlays=${f.plays.where((url) => url == _renewed).length} '
            'lateUnload=${load.unloaded.isCompleted}');
        if (refuses) {
          final ownerError = joined == null ? firstError : joinedError;
          expect(ownerError, _expired(42));
          if (joined != null) expect(firstError, isNull);
          final refusal = ownerError as SignedAudioUrlException;
          expect(errorAtTimeout, refusal.message);
          expect(f.state.ordinaryResumeRefusalGuard(refusal)!(), isTrue);
          expect(publishedErrors.toSet(), {refusal.message});
        } else {
          expect(firstError, inWindow ? _loadTimeout : isNull);
          expect(joinedError, isNull);
          expect(errorAtTimeout, isNull);
          expect(publishedErrors, isEmpty);
        }
      } finally {
        if (!load.release.isCompleted) load.release.complete();
        await f.close(tester);
      }
    });
  }
}

enum _Timeout {
  unjoinedExpired,
  joinedExpired,
  inWindow,
  joinedInWindow,
  newerPause,
  newerSelection,
  newerQueue,
  newerAccount,
  newerAdmittedSlider,
  newerRefusedSlider,
}

class _HeldLoad {
  final entered = Completer<void>();
  final release = Completer<void>();
  final unloaded = Completer<void>();
}

class _Voice extends FakeVoice {
  _Voice(this.fixture) : super('queue-${fixture.voiceCount++}');

  final _Fixture fixture;
  _HeldLoad? held;

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    fixture.loads.add(source);
    held = source == _renewed ? fixture.heldLoad : null;
    if (held case final load?) {
      load.entered.complete();
      await load.release.future;
    }
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> release() async {
    await super.release();
    held?.unloaded.complete();
    held = null;
  }

  @override
  Future<void> play() async {
    final source = loads.last;
    fixture.plays.add(source);
    if (source == _renewed) await fixture.beforeRenewedPlay?.call();
    await super.play();
  }
}

class _Fixture {
  _Fixture({bool otherRefreshSoon = false}) {
    engine = PlaybackEngine(
      clock: clock,
      voicePool: VoicePool(
        clock: clock,
        voiceFactory: () => _Voice(this),
        maxVoices: 2,
        warmSpareVoices: 2,
      ),
    );
    final wire = Wire((request) async {
      expectSync(request.uri.path, endsWith('/playback/urls'));
      expectSync(request.headers['Authorization'], 'Bearer old');
      final ids = (request.data['trackIds'] as List).cast<int>();
      final initial = requests.isEmpty;
      requests.add(ids);
      final grantExpiry = nextExpiry?.call();
      final holdReply = beforeReply;
      nextExpiry = null;
      beforeReply = null;
      await holdReply?.call();
      return reply({
        'urls': [
          for (final id in ids)
            {
              'trackId': id,
              'url': (id == 43
                      ? _other
                      : initial
                          ? _initial
                          : _renewed)
                  .toString(),
              'expiresAt': (grantExpiry ??
                      DateTime.now().add(id == 43 && !otherRefreshSoon
                          ? const Duration(hours: 1)
                          : const Duration(seconds: 30)))
                  .toUtc()
                  .toIso8601String(),
            },
        ],
      });
    });
    state = PlaybackState(engine,
        signedAudioUrlService: SignedAudioUrlService(ApiClient(
            storage: SecureStorage(tokenStorage: MemoryTokens()),
            dio: Dio()
              ..httpClientAdapter = wire
              ..transformer = SyncTransformer())));
  }

  static const other = {'id': 43, 'title': 'B', 'duration': 24};
  final clock = DefaultTimelineClock(now: () => DateTime.utc(2026));
  late final PlaybackEngine engine;
  late final PlaybackState state;
  final requests = <List<int>>[];
  final loads = <Uri>[];
  final plays = <Uri>[];
  int voiceCount = 0;
  DateTime Function()? nextExpiry;
  Future<void> Function()? beforeReply;
  Future<void> Function()? beforeRenewedPlay;
  _HeldLoad? heldLoad;

  Future<void> start(WidgetTester tester) async {
    await _command(
        tester,
        state.playQueue([
          {'id': 42, 'title': 'A', 'duration': 24},
          other,
        ]));
    await _command(tester, state.pause());
    expect(state.currentItem?.id, '42');
    expect(plays, [_initial]);
  }

  Future<SignedAudioUrlException> showRefusal(WidgetTester tester,
      {int trackId = 42}) async {
    nextExpiry = () => DateTime.now().subtract(const Duration(seconds: 1));
    final attempt = _Outcome(state.play());
    await _command(tester, attempt.settled);
    expect(attempt.error, _expired(trackId));
    final error = attempt.error! as SignedAudioUrlException;
    expect(state.playbackError, error.message);
    return error;
  }

  Future<void> close(WidgetTester tester) async {
    state.dispose();
    await tester.idle();
    await _command(tester, engine.dispose());
    await _command(tester, clock.dispose());
  }
}

Future<void> _command(WidgetTester tester, Future<void> command) async {
  final outcome = _Outcome(command);
  for (var turn = 0; turn < 40 && !outcome.done; turn++) {
    await tester.idle();
    await tester.pump();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
  }
  expect(outcome.done, isTrue, reason: 'Expected command settlement');
  if (outcome.error case final error?) {
    Error.throwWithStackTrace(error, outcome.stack!);
  }
}

class _Outcome {
  _Outcome(Future<void> command) {
    settled = command.then<void>((_) {
      done = true;
    }, onError: (Object failure, StackTrace trace) {
      error = failure;
      stack = trace;
      done = true;
    });
  }

  late final Future<void> settled;
  bool done = false;
  Object? error;
  StackTrace? stack;
}
