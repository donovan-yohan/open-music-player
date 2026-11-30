import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/engine_audio_source_resolver.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/models/timeline_clip.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire, reply;
import 'support/fake_voice.dart';

final _initialUri = Uri.parse('https://audio.invalid/object-42?signature=a');
final _renewedUri = Uri.parse('https://audio.invalid/object-42?signature=b');
final _otherUri = Uri.parse('https://audio.invalid/object-43?signature=c');
final _initialRevision = List.filled(64, 'a').join();
final _newRevision = List.filled(64, 'b').join();
const _initialTrack = {'id': 42, 'title': 'Incumbent', 'duration': 24};
const _otherTrack = {'id': 43, 'title': 'Successor', 'duration': 24};
const _deadline = Duration(seconds: 15);

void main() {
  for (final sameRevision in [false, true]) {
    testWidgets(
        'same signed URI with ${sameRevision ? 'same' : 'new'} revision '
        'must have a fresh assignment and capture', (tester) async {
      final f = _QueueFixture();
      try {
        await f.start(tester);
        final incumbent = f.state.capturePlayAlongSource()!;
        final item = f.state.currentItem!;
        final admitted = signedSourceBindingForItem(item)!;
        final priorLoads = f.rig.loads.toList();
        final priorPlays = f.rig.plays.toList();
        f.renewedUri = _initialUri;
        f.renewedRevision = sameRevision ? _initialRevision : _newRevision;
        await _command(tester, f.state.play(), 'ordinary Play');
        await tester.idle();
        final renewed = signedSourceBindingForItem(f.state.currentItem!)!;
        expect(renewed, isNot(same(admitted)));
        expect(renewed.uri, admitted.uri);
        expect(renewed.sourceRevision, f.renewedRevision);
        expect(f.state.snapshot.playing, isTrue);
        expect(f.rig.plays.skip(priorPlays.length), [_initialUri]);
        expect(f.rig.loads.skip(priorLoads.length), [_initialUri],
            reason: 'A newly issued binding needs its own load ACK');
        final capture = f.state.capturePlayAlongSource()!;
        expect(capture.sourceRevision, f.renewedRevision);
        expect(capture.sameLifetime(incumbent), isFalse);
        expect(incumbent.isCurrent, isFalse);
        expect(f.wire.requests, hasLength(2));
        expect(f.localLookups, 0);
      } finally {
        await f.close(tester);
      }
    });
  }

  testWidgets('paused exact cue end refuses renewal with no selected ACK',
      (tester) async {
    final f = _QueueFixture();
    try {
      await f.start(tester);
      await _command(tester, f.state.seek(f.state.duration), 'endpoint seek');
      await tester.idle();
      final before = f.state.snapshot;
      final model = f.rig.engine.model;
      final loads = f.rig.loads.toList();
      expect(before.playing, isFalse);
      expect(before.localPosition, before.localDuration);
      expect(before.processingState.name, 'ready',
          reason: 'A paused endpoint seek is not an ordinary EOF replay');
      expect(model.activeClipsAt(f.rig.clock.positionMs), isEmpty);

      final play = _Outcome(f.state.play());
      await tester.idle();
      expect(play.done, isTrue);
      expect(f.wire.requests, hasLength(2));
      expect(f.rig.loads, loads, reason: 'No voice ever loaded the candidate');
      expect(play.error, isA<StateError>());
      expect(f.state.currentItem, same(before.currentMediaItem));
      expect(f.rig.engine.model, same(model));
      expect(f.state.snapshot.playing, isFalse);
      expect(f.state.snapshot.globalPosition, before.globalPosition);
    } finally {
      await f.close(tester);
    }
  });

  testWidgets('held descriptor IO is outside the Queue command lane',
      (tester) async {
    final f = _QueueFixture();
    final held = Completer<void>();
    try {
      await f.start(tester);
      await _command(tester, f.rig.engine.play(), 'start incumbent');
      final incumbent = f.state.currentItem;
      final loads = f.rig.loads.toList();
      f.heldDescriptor = held.future;
      final play = _Outcome(f.state.play());
      await tester.idle();
      expect(f.wire.requests, hasLength(2));
      expect(play.done, isFalse);
      final pause = _Outcome(f.state.pause());
      await tester.idle();
      expect(pause.done, isTrue);
      expect(pause.error, isNull);
      held.complete();
      await tester.idle();
      expect(play.done, isTrue);
      expect(play.error, isNull);
      expect(f.state.currentItem, same(incumbent));
      expect(f.rig.loads, loads);
    } finally {
      if (!held.isCompleted) held.complete();
      await f.close(tester);
    }
  });

  testWidgets(
      'selected Load deadline unblocks Pause without reusing its '
      'voice before the late Load and unload settle', (tester) async {
    final f = _QueueFixture();
    final hold = _LoadHold(_renewedUri);
    f.rig.hold = hold;
    try {
      await f.start(tester);
      await _command(tester, f.rig.engine.play(), 'start incumbent');
      final before = f.state.snapshot;
      final incumbent = f.state.capturePlayAlongSource()!;
      final normalPlayCount = f.rig.plays.length;
      final play = _Outcome(f.state.play());
      await tester.idle();
      expect(hold.entered.isCompleted, isTrue);
      final detached = await hold.entered.future;
      expect(f.rig.clock.isPlaying, isFalse);
      expect(f.rig.clock.positionMs, before.globalPosition.inMilliseconds);
      expect(f.state.currentItem, same(before.currentMediaItem));
      expect(f.localLookups, 0);
      expect(f.wire.requests, hasLength(2));

      final pause = _Outcome(f.state.pause());
      await tester.pump(_deadline - const Duration(milliseconds: 1));
      expect(play.done, isFalse);
      expect(pause.done, isFalse);
      expect(detached.releaseAttempts, 0);
      expect(f.rig.plays, hasLength(normalPlayCount));
      await tester.pump(const Duration(milliseconds: 1));
      await tester.idle();
      expect(play.done, isTrue, reason: 'Queue cannot wait on the held Load');
      expect(play.error, isA<TimeoutException>());
      expect(pause.done, isTrue);
      expect(pause.error, isNull);
      expect(f.state.currentItem, same(before.currentMediaItem));
      expect(f.state.snapshot.playing, isFalse);
      expect(f.rig.pool.activeVoices, isEmpty);
      expect(incumbent.isCurrent, isFalse);
      expect(detached.releaseAttempts, 0, reason: 'Unload must wait for Load');

      await _command(
          tester, f.state.playQueue([_otherTrack]), 'successor Play');
      await tester.idle();
      final successor = f.rig.pool.activeVoices.values.single;
      expect(successor, isNot(same(detached)));
      expect(f.state.snapshot.playing, isTrue);
      final successorCapture = f.state.capturePlayAlongSource()!;
      final unloadGate = detached.unloadGate = Completer<void>();
      hold.finish();
      await tester.idle();
      expect(detached.loads, [_renewedUri]);
      expect(detached.releaseAttempts, 1);
      expect(detached.successfulReleases, 0);
      expect(f.rig.pool.activeVoices.values.single, same(successor));
      expect(successorCapture.isCurrent, isTrue);
      expect(f.rig.plays.skip(normalPlayCount), [_otherUri]);

      unloadGate.complete();
      await tester.idle();
      expect(detached.successfulReleases, 1);
      expect(detached.isLoaded, isFalse);
      expect(successorCapture.isCurrent, isTrue);
      expect(f.state.currentItem?.id, '43');
      expect(f.state.snapshot.playing, isTrue);
    } finally {
      hold.finish();
      for (final voice in f.rig.voices) {
        final gate = voice.unloadGate;
        if (gate != null && !gate.isCompleted) gate.complete();
      }
      await f.close(tester);
    }
  });

  testWidgets('slow successful Load can publish and only joined Play runs',
      (tester) async {
    final f = _QueueFixture();
    final hold = _LoadHold(_renewedUri);
    f.rig.hold = hold;
    try {
      await f.start(tester);
      final before = f.state.currentItem;
      final previousPlayCount = f.rig.plays.length;
      final play = _Outcome(f.state.play());
      await tester.idle();
      expect(hold.entered.isCompleted, isTrue);
      final second = _Outcome(f.state.play());
      await tester.pump(_deadline - const Duration(milliseconds: 1));
      expect(play.done, isFalse);
      expect(second.done, isFalse);
      expect(f.state.currentItem, same(before));
      expect(f.rig.clock.isPlaying, isFalse);
      expect(f.rig.plays, hasLength(previousPlayCount));
      hold.finish();
      await tester.idle();
      expect(play.done, isTrue);
      expect(second.done, isTrue);
      expect([play.error, second.error], [null, null]);
      expect(f.wire.requests, hasLength(2));
      expect(f.rig.plays.skip(previousPlayCount), [_renewedUri]);
      expect(f.state.capturePlayAlongSource()?.sourceRevision, _newRevision);
    } finally {
      hold.finish();
      await f.close(tester);
    }
  });

  testWidgets('a detached Load retains its lease until the owned drain',
      (tester) async {
    final trace = <String>[];
    final f = _Rig(
        resolver: _LeasedResolver(trace), warmSpareVoices: 0, trace: trace);
    final incumbent = _mix('incumbent');
    final candidate = _mix('candidate');
    final hold = f.hold = _LoadHold(Uri.file('/candidate.wav'));
    Future<void>? disposal;
    try {
      await _command(tester, f.engine.start(), 'start engine');
      await _command(tester, f.engine.loadMix(incumbent), 'load incumbent');
      var publications = 0;
      Future<bool> renew(TimelineModel model) =>
          f.engine.prepareSourceRenewal(model, 1000,
              cueId: 'selected',
              canPublish: () => true,
              publish: () => publications++);

      final renewal = _Outcome(renew(candidate));
      await tester.idle();
      expect(hold.entered.isCompleted, isTrue);
      await tester.pump(_deadline);
      expect(renewal.done, isTrue);
      expect(renewal.error, isA<TimeoutException>());
      expect(f.pool.activeVoices, isEmpty);
      expect(trace, ['unload:incumbent.wav', 'lease:incumbent']);

      final noVoice = _Outcome(renew(_mix('successor')));
      await tester.idle();
      expect(noVoice.done, isTrue);
      expect(noVoice.error, isA<StateError>());
      expect(publications, 0);
      expect(f.loads, [Uri.file('/incumbent.wav'), Uri.file('/candidate.wav')]);

      final disposing = _Outcome(disposal = f.engine.dispose());
      await tester.idle();
      expect(disposing.done, isFalse);
      expect(trace, isNot(contains('lease:candidate')));
      hold.finish();
      await _command(tester, disposal, 'drained disposal');
      expect(disposing.done, isTrue);
      expect(trace.skip(2),
          ['unload:candidate.wav', 'lease:candidate', 'dispose']);
    } finally {
      hold.finish();
      if (disposal != null) await _command(tester, disposal, 'finish disposal');
      await _command(tester, f.close(), 'close rig');
    }
  });

  testWidgets('retired candidate auth cannot publish over an unbound incumbent',
      (tester) async {
    final f = _QueueFixture()..initialRevision = null;
    final hold = _LoadHold(_renewedUri);
    f.rig.hold = hold;
    try {
      await f.start(tester);
      final before = f.state.snapshot;
      final previousPlayCount = f.rig.plays.length;
      expect(signedSourceBindingForItem(before.currentMediaItem!), isNull);
      final play = _Outcome(f.state.play());
      await tester.idle();
      expect(hold.entered.isCompleted, isTrue);
      final source = f.rig.pool.activeClips.values.single.signedSource!;
      expect(source.uri, _renewedUri);
      expect(source.authScope.isCurrent, isTrue);
      await f.storage
          .saveTokens(accessToken: 'old', refreshToken: 'old-refresh');
      expect(source.authScope.isCurrent, isFalse);
      hold.finish();
      await tester.idle();
      expect(play.done, isTrue);
      expect(play.error, isNull);
      expect(f.state.currentItem, same(before.currentMediaItem));
      expect(f.state.capturePlayAlongSource(), isNull);
      expect(f.rig.pool.activeVoices, isEmpty);
      expect(f.state.snapshot.playing, isFalse);
      expect(f.rig.plays, hasLength(previousPlayCount));
    } finally {
      hold.finish();
      await f.close(tester);
    }
  });

  testWidgets(
      'post-ACK publication refusal lets queued Pause settle during unload',
      (tester) async {
    final f = _QueueFixture()..initialRevision = null;
    final hold = f.rig.hold = _LoadHold(_renewedUri);
    final unload = Completer<void>();
    final published = <Object?>[];
    final snapshots = f.state.snapshotStream.listen((snapshot) {
      published.add(snapshot.currentMediaItem?.extras?['url']);
    });
    var pauseSettledWhileHeld = false;
    try {
      await f.start(tester);
      await _command(tester, f.rig.engine.play(), 'start incumbent');
      final before = f.state.snapshot;
      final incumbent = f.rig.engine.model;
      final playCount = f.rig.plays.length;
      final renewal = _Outcome(f.state.play());
      await tester.idle();
      expect(hold.entered.isCompleted, isTrue);
      final trial = await hold.entered.future;
      trial.unloadGate = unload;
      final binding = f.rig.pool.activeClips.values.single.signedSource!;
      expect(binding.uri, _renewedUri);
      expect(binding.authScope.isCurrent, isTrue);
      expect(f.state.currentItem, same(before.currentMediaItem));
      // Rotate only the synthetic request scope; the queued Pause does not
      // itself retire publication authority for an authorized renewal.
      await f.storage
          .saveTokens(accessToken: 'old', refreshToken: 'old-refresh');
      expect(binding.authScope.isCurrent, isFalse);
      final pause = _Outcome(f.state.pause());
      await tester.idle();
      expect(pause.done, isFalse,
          reason: 'Pause is queued behind the held Load');
      hold.finish();
      await tester.idle();

      expect(trial.loads, [_renewedUri], reason: 'Selected Load acknowledged');
      expect(trial.releaseAttempts, 1, reason: 'Exact unload has entered');
      expect(unload.isCompleted, isFalse);
      expect(trial.successfulReleases, 0);
      expect(trial.isReady, isTrue);
      expect(trial.isPlaying, isFalse);
      expect(f.rig.pool.activeVoices, isEmpty);
      pauseSettledWhileHeld = pause.done;
      if (!pauseSettledWhileHeld) {
        // Drain the predecessor's command chain before fixture disposal, but
        // keep the result from the earlier, still-held observation.
        unload.complete();
        await tester.idle();
        expect(pause.done, isTrue, reason: 'Unload release unblocks Pause');
      }
      expect(pause.error, isNull);
      expect(renewal.done, isTrue);
      expect(renewal.error, isNull,
          reason: 'Scope refusal is not an unload error');
      expect(f.state.snapshot.playing, isFalse);
      expect(f.state.currentItem, same(before.currentMediaItem));
      expect(f.state.snapshot.globalPosition, before.globalPosition);
      expect(f.rig.engine.model, same(incumbent));
      expect(f.rig.pool.model, same(incumbent));
      expect(f.state.capturePlayAlongSource(), isNull);
      expect(f.rig.plays, hasLength(playCount));

      if (pauseSettledWhileHeld) {
        await _command(
            tester, f.state.playQueue([_otherTrack]), 'successor Play');
        final successor = f.rig.pool.activeVoices.values.single;
        expect(successor, isNot(same(trial)));
        final accepted = f.state.currentItem;
        final capture = f.state.capturePlayAlongSource()!;
        final lateReady = trial.events
            .firstWhere((event) => event.kind == VoiceEventKind.ready);
        trial.emitLateReady();
        await tester.idle();
        await lateReady;
        expect(unload.isCompleted, isFalse);
        expect(f.rig.pool.activeVoices.values.single, same(successor));
        expect(capture.isCurrent, isTrue);
        expect(f.state.currentItem, same(accepted));
        expect(f.rig.plays.skip(playCount), [_otherUri]);

        unload.complete();
        await tester.idle();
        expect(trial.releaseAttempts, 1);
        expect(trial.successfulReleases, 1);
        expect(trial.isLoaded, isFalse);
        expect(f.rig.pool.activeVoices.values.single, same(successor));
        expect(capture.isCurrent, isTrue);
        expect(f.state.currentItem, same(accepted));
        expect(f.state.snapshot.playing, isTrue);
        expect(published,
            containsAll([_initialUri.toString(), _otherUri.toString()]));
        expect(published, isNot(contains(_renewedUri.toString())));
        expect(f.rig.loads, [_initialUri, _renewedUri, _otherUri]);
      }
    } finally {
      hold.finish();
      if (!unload.isCompleted) unload.complete();
      unawaited(snapshots.cancel());
      await f.close(tester);
    }
    expect(pauseSettledWhileHeld, isTrue,
        reason:
            'Queued Pause must settle before the entered unload is released');
  });

  for (final unloadFails in [false, true]) {
    testWidgets(
        'post-ACK publication error keeps the exact lease until '
        '${unloadFails ? 'dispose after unload failure' : 'unload ACK'}',
        (tester) async {
      final trace = <String>[];
      final f = _Rig(
          resolver: _LeasedResolver(trace), warmSpareVoices: 0, trace: trace);
      final incumbent = _mix('incumbent');
      final candidate = _mix('candidate');
      final successor = _mix('successor');
      final unload = Completer<void>();
      final rejected = StateError('original publication rejection');
      late final bool settledWhileHeld;
      try {
        await _command(tester, f.engine.start(), 'start engine');
        await _command(tester, f.engine.loadMix(incumbent), 'load incumbent');
        final voice = f.voices.single;
        voice.failCandidateUnload = unloadFails;
        var publications = 0;
        Uri? sourceAtPublication;
        var loadedAtPublication = false;
        final renewal = _Outcome(f.engine.prepareSourceRenewal(candidate, 1000,
            cueId: 'selected',
            canPublish: () {
              sourceAtPublication = voice.loads.last;
              loadedAtPublication = voice.isLoaded;
              voice.unloadGate = unload;
              Error.throwWithStackTrace(rejected,
                  StackTrace.fromString('original-publication-stack'));
            },
            publish: () => publications++));
        await tester.idle();
        expect(sourceAtPublication, Uri.file('/candidate.wav'));
        expect(loadedAtPublication, isTrue);
        expect(trace, [
          'unload:incumbent.wav',
          'lease:incumbent',
          'unload:candidate.wav',
        ]);
        settledWhileHeld = renewal.done;
        if (!settledWhileHeld) {
          unload.complete();
          await tester.idle();
          expect(renewal.done, isTrue,
              reason: 'Unload release unblocks renewal');
        }
        expect(renewal.error, same(rejected));
        expect(
            renewal.stack.toString(), contains('original-publication-stack'));
        expect(publications, 0);
        expect(f.engine.model, same(incumbent));
        expect(f.pool.model, same(incumbent));
        expect(f.clock.positionMs, 0);
        expect(f.pool.activeVoices, isEmpty);
        expect(f.pool.captureSingleSourceRead('selected', 'queue-42', '42'),
            isNull);
        if (settledWhileHeld) {
          await _command(
              tester, f.engine.loadMix(successor), 'sync without a spare');
          expect(f.pool.activeVoices, isEmpty);
          expect(voice.loads,
              [Uri.file('/incumbent.wav'), Uri.file('/candidate.wav')]);
          expect(trace, isNot(contains('lease:candidate')));

          unload.complete();
          await tester.idle();
          expect(voice.releaseAttempts, 2,
              reason: 'Incumbent and candidate only');
          expect(voice.successfulReleases, unloadFails ? 1 : 2);
          expect(trace.where((event) => event == 'lease:candidate'),
              hasLength(unloadFails ? 0 : 1));
          await _command(
              tester, f.engine.loadMix(successor), 'sync after unload');
          expect(voice.loads, [
            Uri.file('/incumbent.wav'),
            Uri.file('/candidate.wav'),
            if (!unloadFails) Uri.file('/successor.wav'),
          ]);
          expect(f.pool.activeVoiceCount, unloadFails ? 0 : 1);
          await _command(tester, f.engine.dispose(), 'dispose engine');
          expect(trace.where((event) => event == 'unload:candidate.wav'),
              hasLength(1));
          expect(
              trace.where((event) => event == 'lease:candidate'), hasLength(1));
          if (unloadFails) {
            expect(trace.indexOf('dispose'),
                lessThan(trace.indexOf('lease:candidate')));
          }
        }
      } finally {
        if (!unload.isCompleted) unload.complete();
        await _command(tester, f.close(), 'close rig');
      }
      expect(settledWhileHeld, isTrue,
          reason: 'Publication error must settle without the held unload');
    });
  }

  for (final unloadFails in [false, true]) {
    testWidgets(
        'discard mute rejects and unload ${unloadFails ? 'fails' : 'ACKs'}',
        (tester) async {
      final trace = <String>[];
      final resolver = _LeasedResolver(trace);
      final f = _Rig(resolver: resolver, warmSpareVoices: 0, trace: trace);
      final incumbent = _mix('incumbent');
      final candidate = _mix('candidate');
      final successor = _mix('successor');
      try {
        await _command(tester, f.engine.start(), 'start engine');
        await _command(tester, f.engine.loadMix(incumbent), 'load incumbent');
        final voice = f.voices.single;
        expect(voice.loads, [Uri.file('/incumbent.wav')]);
        voice.failCandidateGain = true;
        voice.failCandidateUnload = unloadFails;
        var publications = 0;
        final renewal = _Outcome(f.engine.prepareSourceRenewal(candidate, 1000,
            cueId: 'selected',
            canPublish: () => true,
            publish: () => publications++));
        await tester.idle();
        expect(renewal.done, isTrue);
        expect(renewal.error, same(voice.gainError));
        expect(renewal.stack.toString(), contains('original-gain-stack'));
        expect(publications, 0);
        expect(f.engine.model, same(incumbent));
        expect(f.pool.model, same(incumbent));
        expect(f.pool.activeVoices, isEmpty);
        expect(f.clock.isPlaying, isFalse);
        expect(f.clock.positionMs, 0);
        expect(trace, [
          'unload:incumbent.wav',
          'lease:incumbent',
          'failed-gain:candidate.wav',
          'failed-mute:candidate.wav',
          'unload:candidate.wav',
          if (!unloadFails) 'lease:candidate',
        ]);
        await _command(tester, f.engine.loadMix(successor), 'load successor');
        expect(voice.loads, [
          Uri.file('/incumbent.wav'),
          Uri.file('/candidate.wav'),
          if (!unloadFails) Uri.file('/successor.wav'),
        ]);
        expect(f.pool.activeVoiceCount, unloadFails ? 0 : 1);
        await _command(tester, f.engine.dispose(), 'dispose engine');
        expect(
            trace.where((event) => event == 'lease:candidate'), hasLength(1));
        if (unloadFails) {
          expect(trace.indexOf('dispose'),
              lessThan(trace.indexOf('lease:candidate')));
        }
      } finally {
        await _command(tester, f.close(), 'close rig');
      }
    });
  }
}

Future<void> _command(
    WidgetTester tester, Future<void> operation, String label) async {
  final outcome = _Outcome(operation);
  for (var turn = 0; turn < 40 && !outcome.done; turn++) {
    await tester.idle();
    await tester.pump();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
  }
  expect(outcome.done, isTrue, reason: '$label must settle');
  if (outcome.error case final error?) {
    Error.throwWithStackTrace(error, outcome.stack!);
  }
}

class _Outcome {
  _Outcome(Future<void> future) {
    unawaited(future.then<void>((_) {
      done = true;
    }, onError: (Object err, StackTrace st) {
      error = err;
      stack = st;
      done = true;
    }));
  }
  bool done = false;
  Object? error;
  StackTrace? stack;
}

class _LoadHold {
  _LoadHold(this.uri);
  final Uri uri;
  final entered = Completer<_Voice>();
  final release = Completer<void>();

  void finish() {
    if (!release.isCompleted) release.complete();
  }
}

class _Voice extends FakeVoice {
  _Voice(super.debugId, this.rig) {
    _forwardEvents = super.events.listen(_events.add);
  }
  final _Rig rig;
  final _events = StreamController<VoiceEvent>.broadcast();
  late final StreamSubscription<VoiceEvent> _forwardEvents;
  final gainError = StateError('original candidate gain rejection');
  bool failCandidateGain = false;
  bool failCandidateUnload = false;
  int releaseAttempts = 0;
  int successfulReleases = 0;
  Completer<void>? unloadGate;

  String get _name => loads.last.pathSegments.last;

  @override
  Stream<VoiceEvent> get events => _events.stream;

  void emitLateReady() => _events.add(const VoiceEvent(VoiceEventKind.ready));

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    rig.loads.add(source);
    final gate = rig.hold;
    if (gate != null && gate.uri == source) {
      gate.entered.complete(this);
      await gate.release.future;
    }
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> play() async {
    rig.plays.add(loads.last);
    await super.play();
  }

  @override
  Future<void> release() async {
    releaseAttempts++;
    rig.trace?.add('unload:$_name');
    await unloadGate?.future;
    if (failCandidateUnload && _name == 'candidate.wav') {
      throw StateError('discard unload refused');
    }
    await super.release();
    successfulReleases++;
  }

  bool _failedGain = false;
  @override
  Future<void> setVolume(double gain) async {
    if (failCandidateGain && loads.isNotEmpty && _name == 'candidate.wav') {
      if (gain > 0) {
        _failedGain = true;
        rig.trace?.add('failed-gain:$_name');
        Error.throwWithStackTrace(
            gainError, StackTrace.fromString('original-gain-stack'));
      }
      if (_failedGain) {
        _failedGain = false;
        rig.trace?.add('failed-mute:$_name');
        throw StateError('discard mute refused');
      }
    }
  }

  @override
  Future<void> dispose() async {
    rig.trace?.add('dispose');
    await _forwardEvents.cancel();
    await _events.close();
    await super.dispose();
  }
}

class _Rig {
  _Rig(
      {required EngineAudioSourceResolver resolver,
      int warmSpareVoices = 1,
      this.trace}) {
    pool = VoicePool(
        clock: clock,
        voiceFactory: () {
          final voice = _Voice('voice-${voices.length}', this)
            ..reportedDurationMs = 24000;
          voices.add(voice);
          return voice;
        },
        resolver: resolver,
        maxVoices: 1,
        warmSpareVoices: warmSpareVoices);
    engine = PlaybackEngine(clock: clock, voicePool: pool);
  }

  final clock = DefaultTimelineClock(now: () => DateTime.utc(2026));
  late final VoicePool pool;
  late final PlaybackEngine engine;
  final List<String>? trace;
  final voices = <_Voice>[];
  final loads = <Uri>[];
  final plays = <Uri>[];
  _LoadHold? hold;

  Future<void> close() async {
    await engine.dispose();
    await clock.dispose();
  }
}

class _QueueFixture {
  _QueueFixture() {
    rig =
        _Rig(resolver: DirectEngineAudioSourceResolver(acquireLocal: (_) async {
      localLookups++;
      throw StateError('Remote renewal must never acquire a local lease');
    }));
    wire = Wire((request) async {
      expectSync(request.uri.path, endsWith('/playback/urls'));
      expectSync(request.headers['Authorization'], 'Bearer old');
      final id = (request.data['trackIds'] as List).single as int;
      final initial = wire.requests.length == 1;
      if (!initial && id == 42) await heldDescriptor;
      final revision = initial ? initialRevision : renewedRevision;
      return reply({
        'urls': [
          {
            'trackId': id,
            'url': (id == 43
                    ? _otherUri
                    : initial
                        ? _initialUri
                        : renewedUri)
                .toString(),
            'expiresAt': DateTime.now()
                .toUtc()
                .add(initial
                    ? const Duration(seconds: 30)
                    : const Duration(hours: 1))
                .toIso8601String(),
            if (revision != null) 'sourceRevision': revision,
          },
        ],
      });
    });
    state = PlaybackState(rig.engine,
        signedAudioUrlService: SignedAudioUrlService(ApiClient(
            storage: storage,
            dio: Dio()
              ..httpClientAdapter = wire
              ..transformer = SyncTransformer())));
  }
  final storage = SecureStorage(tokenStorage: MemoryTokens());
  late final _Rig rig;
  late final Wire wire;
  late final PlaybackState state;
  String? initialRevision = _initialRevision;
  String renewedRevision = _newRevision;
  Uri renewedUri = _renewedUri;
  Future<void>? heldDescriptor;
  int localLookups = 0;

  Future<void> start(WidgetTester tester) async {
    await _command(tester, state.playQueue([_initialTrack]), 'initial Play');
    await _command(tester, state.pause(), 'initial Pause');
    await tester.idle();
    expect(state.currentItem?.id, '42');
    expect(state.snapshot.playing, isFalse);
    expect(rig.pool.activeVoiceCount, 1);
    expect(rig.loads, [_initialUri]);
    expect(rig.plays, [_initialUri]);
  }

  Future<void> close(WidgetTester tester) async {
    state.dispose();
    await tester.idle();
    await _command(tester, rig.close(), 'close');
  }
}

class _LeasedResolver implements EngineAudioSourceResolver {
  _LeasedResolver(this.trace);
  final List<String> trace;

  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) async =>
      ResolvedAudioSource.local(Uri.file('/${clip.audioSourceRef}.wav'),
          onRelease: () async => trace.add('lease:${clip.audioSourceRef}'));

  @override
  Future<void> warm(String audioSourceRef,
      {required Set<String> protect}) async {}
}

TimelineModel _mix(String source) => TimelineModel(clips: [
      MixClip(
        placement: TimelineClip.clamped(
          id: 'selected',
          trackId: '42',
          sourceDurationMs: 24000,
          sourceStartMs: 0,
          sourceEndMs: 24000,
          timelineStartMs: 0,
        ),
        queueItemId: 'queue-42',
        audioSourceRef: source,
      ),
    ]);
