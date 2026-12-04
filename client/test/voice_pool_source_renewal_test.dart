import 'dart:async';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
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

  for (final spare in [true, false]) {
    for (final rejectsLoad in [false, true]) {
      testWidgets(
          'pre-ACK ${rejectsLoad ? 'selected Load rejection' : 'same-URI incumbent unload'} '
          'settles queued Pause and Next with ${spare ? 'a spare' : 'no safe slot'}',
          (tester) async {
        final f = _QueueFixture(warmSpareVoices: spare ? 1 : 0);
        final unload = Completer<void>();
        final rejected = StateError('original selected Load rejection');
        final load = _LoadHold(_renewedUri, error: rejected);
        final publishedBindings = <Object>[];
        final snapshots = f.state.snapshotStream.listen((snapshot) {
          final item = snapshot.currentMediaItem;
          final binding =
              item == null ? null : signedSourceBindingForItem(item);
          if (binding != null) publishedBindings.add(binding);
        });
        late final bool settledWhileHeld;
        try {
          await f.start(tester, includeNext: true);
          await _command(tester, f.rig.engine.play(), 'start incumbent');
          final before = f.state.snapshot;
          final binding = signedSourceBindingForItem(before.currentMediaItem!)!;
          final incumbent = f.rig.pool.activeVoices.values.single as _Voice;
          final capture = f.state.capturePlayAlongSource()!;
          final playCount = f.rig.plays.length;
          final priorReleases = incumbent.releaseAttempts;
          expect(incumbent.isPlaying, isTrue);
          if (rejectsLoad) {
            f.rig.hold = load;
          } else {
            f.renewedUri = _initialUri;
            f.renewedRevision = _initialRevision;
            incumbent.unloadGate = unload;
          }

          final play = _Outcome(f.state.play());
          await tester.idle();
          expect(incumbent.isPlaying, isFalse,
              reason: 'Voice Pause acknowledged');
          expect(incumbent.pauseAcks, greaterThan(0));
          expect(incumbent.gain, 0, reason: 'Voice mute acknowledged');
          expect(f.rig.clock.isPlaying, isFalse);
          expect(f.state.currentItem, same(before.currentMediaItem));
          expect(play.done, isFalse);
          final _Voice retiring;
          final int previousSuccessfulReleases;
          if (rejectsLoad) {
            expect(load.entered.isCompleted, isTrue);
            retiring = await load.entered.future;
            expect(retiring.enteredSource, _renewedUri);
            expect(retiring.isLoaded, isFalse);
            expect(retiring.gain, 0);
            expect(retiring.isPlaying, isFalse);
            expect(f.rig.pool.activeVoices.values.single, same(retiring));
            expect(f.rig.pool.activeClips.values.single.signedSource?.uri,
                _renewedUri);
            previousSuccessfulReleases = retiring.successfulReleases;
            retiring.unloadGate = unload;
          } else {
            retiring = incumbent;
            previousSuccessfulReleases = incumbent.successfulReleases;
            expect(incumbent.releaseAttempts, priorReleases + 1);
            expect(incumbent.enteredSource, _initialUri);
            expect(f.rig.loads, [_initialUri],
                reason: 'No replacement Load entered');
          }

          final pause = _Outcome(f.state.pause());
          final next = _Outcome(f.state.skipToNext());
          await tester.idle();
          expect([pause.done, next.done], [false, false],
              reason: 'Queued behind renewal');
          if (rejectsLoad) {
            load.finish();
          } else {
            await tester.pump(_deadline - const Duration(milliseconds: 1));
            expect([play.done, pause.done, next.done], [false, false, false]);
            await tester.pump(const Duration(milliseconds: 1));
          }
          await tester.idle();
          expect(retiring.lastUnloadedSource,
              rejectsLoad ? _renewedUri : _initialUri);
          expect(retiring.successfulReleases, previousSuccessfulReleases);
          expect(unload.isCompleted, isFalse);
          settledWhileHeld = play.done && pause.done && next.done;
          if (settledWhileHeld) {
            if (rejectsLoad) {
              expect(play.error, same(rejected));
              expect(play.stack.toString(),
                  contains('original-selected-load-stack'));
            } else {
              expect(
                  play.error,
                  isA<TimeoutException>()
                      .having((e) => e.duration, 'deadline', _deadline));
            }
            expect([pause.error, next.error], [null, null]);
            expect(f.state.currentItem?.id, '43');
            expect(f.state.snapshot.playing, isFalse);
            expect(capture.isCurrent, isFalse);
            expect(f.rig.plays, hasLength(playCount));
            final accepted = f.state.currentItem!;
            final nextBinding = signedSourceBindingForItem(accepted)!;
            expect(nextBinding.uri, _otherUri);
            final nextCapture = f.state.capturePlayAlongSource();
            expect(nextCapture?.isCurrent, spare ? isTrue : isNull);
            expect(f.rig.loads, [
              _initialUri,
              if (rejectsLoad) _renewedUri,
              if (spare) _otherUri
            ]);
            final active = f.rig.pool.activeVoices.values.toList();
            expect(active, hasLength(spare ? 1 : 0));
            expect(active, isNot(contains(retiring)));
            retiring.emitLateReady();
            await tester.idle();
            expect(f.rig.pool.activeVoices.values, orderedEquals(active));
            expect(f.state.currentItem, same(accepted));
            expect(f.rig.plays, hasLength(playCount));

            unload.complete();
            await tester.idle();
            expect(retiring.successfulReleases, previousSuccessfulReleases + 1);
            expect(retiring.enteredSource, isNull);
            expect(f.state.currentItem, same(accepted));
            expect(nextCapture?.isCurrent, spare ? isTrue : isNull);
            expect(f.rig.pool.activeVoices.values, orderedEquals(active),
                reason: 'Unload completion cannot revive the old command');
            expect(publishedBindings, contains(same(nextBinding)));
            expect(publishedBindings,
                everyElement(anyOf(same(binding), same(nextBinding))),
                reason:
                    'Even an identical URI/revision must not publish a late binding');
            expect(f.rig.plays, hasLength(playCount));
            if (!spare) {
              await _command(
                  tester,
                  f.state.seek(const Duration(milliseconds: 1)),
                  'explicit Next-cue seek after unload ACK');
              expect(f.rig.pool.activeVoices.values.single, same(retiring));
              expect(retiring.enteredSource, _otherUri);
              expect(f.rig.plays, hasLength(playCount));
            }
          }
        } finally {
          load.finish();
          if (!unload.isCompleted) unload.complete();
          unawaited(snapshots.cancel());
          await tester.idle();
          await f.close(tester);
        }
        expect(settledWhileHeld, isTrue,
            reason:
                'Play, queued Pause, and queued Next must settle before the exact unload ACK');
      });
    }
  }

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

  for (final (capacity, unloadFails) in [
    (false, false),
    (true, false),
    (false, true)
  ]) {
    testWidgets(
        'pre-ACK rejected ${capacity ? 'capacity' : 'decoder'} Load '
        'retains the exact lease until ${unloadFails ? 'dispose after failed unload' : 'unload ACK'}',
        (tester) async {
      final trace = <String>[];
      final f = _Rig(
          resolver: _LeasedResolver(trace), warmSpareVoices: 0, trace: trace);
      final incumbent = _mix('incumbent');
      final rejected = capacity
          ? const VoiceCapacityException('synthetic selected capacity')
          : StateError('synthetic selected decode');
      final load =
          f.hold = _LoadHold(Uri.file('/candidate.wav'), error: rejected);
      final unload = Completer<void>();
      late final bool settledWhileHeld;
      try {
        await _command(tester, f.engine.start(), 'start engine');
        await _command(tester, f.engine.loadMix(incumbent), 'load incumbent');
        var publications = 0;
        Future<bool> renew(String source) =>
            f.engine.prepareSourceRenewal(_mix(source), 1000,
                cueId: 'selected',
                canPublish: () => true,
                publish: () => publications++);
        final renewal = _Outcome(renew('candidate'));
        await tester.idle();
        expect(load.entered.isCompleted, isTrue);
        final voice = await load.entered.future;
        expect(voice.enteredSource, Uri.file('/candidate.wav'));
        expect(voice.isLoaded, isFalse);
        voice.unloadGate = unload;
        voice.failCandidateUnload = unloadFails;
        load.finish();
        await tester.idle();
        expect(trace, [
          'unload:incumbent.wav',
          'lease:incumbent',
          'unload:candidate.wav'
        ]);
        if (capacity) {
          // Keep the existing retry path only if the first unload ACKs
          // within the original selected-mutation window.
          expect(renewal.done, isFalse);
          await tester.pump(_deadline);
          await tester.idle();
        }
        settledWhileHeld = renewal.done;
        if (settledWhileHeld) {
          expect(renewal.error, same(rejected));
          expect(renewal.stack.toString(),
              contains('original-selected-load-stack'));
          expect(f.pool.model, same(incumbent));
          expect(f.pool.activeVoiceCount, 0);
          final noVoice = _Outcome(renew('successor'));
          await tester.idle();
          expect(noVoice.done, isTrue);
          expect(noVoice.error, isA<StateError>());
          expect(publications, 0);
          expect(f.loads,
              [Uri.file('/incumbent.wav'), Uri.file('/candidate.wav')]);
          expect(f.plays, isEmpty);
          expect(trace, isNot(contains('lease:candidate')));
          unload.complete();
          await tester.idle();
          expect(f.pool.activeVoiceCount, 0);
          if (unloadFails) {
            expect(voice.enteredSource, Uri.file('/candidate.wav'));
            expect(trace, isNot(contains('lease:candidate')));
            final retry = _Outcome(renew('successor'));
            await tester.idle();
            expect(retry.done, isTrue);
            expect(retry.error, isA<StateError>());
            expect(f.loads,
                [Uri.file('/incumbent.wav'), Uri.file('/candidate.wav')]);
            expect(publications, 0);
            await _command(
                tester, f.engine.dispose(), 'dispose quarantined slot');
            expect(trace.skip(3), ['dispose', 'lease:candidate']);
          } else {
            expect(trace.last, 'lease:candidate');
            expect(voice.enteredSource, isNull);
            await _command(tester, renew('successor'), 'renew on ACKed slot');
            expect(publications, 1);
            expect(f.pool.activeVoices.values.single, same(voice));
          }
          expect(
              trace.where((entry) => entry == 'lease:candidate'), hasLength(1));
          expect(f.plays, isEmpty);
        }
      } finally {
        load.finish();
        if (!unload.isCompleted) unload.complete();
        await tester.idle();
        await _command(tester, f.close(), 'close rig');
      }
      expect(settledWhileHeld, isTrue,
          reason: 'Rejected trial must not make its unload a Queue barrier');
    });
  }

  testWidgets('pre-ACK incumbent unload and selected Load share one deadline',
      (tester) async {
    final trace = <String>[];
    final f = _Rig(
        resolver: _LeasedResolver(trace), warmSpareVoices: 0, trace: trace);
    final incumbent = _mix('incumbent');
    final load = f.hold = _LoadHold(Uri.file('/candidate.wav'));
    final oldUnload = Completer<void>();
    final trialUnload = Completer<void>();
    late final bool settledOnDeadline;
    try {
      await _command(tester, f.engine.start(), 'start engine');
      await _command(tester, f.engine.loadMix(incumbent), 'load incumbent');
      final voice = f.voices.single..unloadGate = oldUnload;
      var publications = 0;
      final renewal = _Outcome(f.engine.prepareSourceRenewal(
          _mix('candidate'), 1000,
          cueId: 'selected',
          canPublish: () => true,
          publish: () => publications++));
      await tester.idle();
      await tester.pump(_deadline - const Duration(milliseconds: 1));
      expect(trace, ['unload:incumbent.wav'],
          reason: 'Incumbent still owns its lease');
      expect(voice.enteredSource, Uri.file('/incumbent.wav'));
      expect(voice.isPlaying, isFalse);
      expect(voice.gain, 0);
      expect(load.entered.isCompleted, isFalse);
      expect(renewal.done, isFalse);
      oldUnload.complete();
      await tester.idle();
      expect(load.entered.isCompleted, isTrue);
      expect(await load.entered.future, same(voice));
      expect(trace, ['unload:incumbent.wav', 'lease:incumbent']);
      voice.unloadGate = trialUnload;
      await tester.pump(const Duration(milliseconds: 1));
      await tester.idle();
      settledOnDeadline = renewal.done;
      if (settledOnDeadline) {
        expect(
            renewal.error,
            isA<TimeoutException>().having((e) => e.message, 'edge',
                'Renewed source did not acknowledge load'));
        expect(f.pool.model, same(incumbent));
        expect(f.pool.activeVoiceCount, 0);
        expect(trace.last, 'lease:incumbent',
            reason: 'Unload must follow Load');
        load.finish();
        await tester.idle();
        expect(trace.last, 'unload:candidate.wav');
        expect(f.pool.activeVoiceCount, 0);
        expect(publications, 0);
        trialUnload.complete();
        await tester.idle();
        expect(trace.last, 'lease:candidate');
        expect(f.plays, isEmpty);
      }
    } finally {
      if (!oldUnload.isCompleted) oldUnload.complete();
      if (!trialUnload.isCompleted) trialUnload.complete();
      load.finish();
      await tester.idle();
      await _command(tester, f.close(), 'close rig');
    }
    expect(settledOnDeadline, isTrue,
        reason: 'Incumbent ACK cannot restart the timer');
  });

  testWidgets('selected capacity retry can use the slot after exact unload ACK',
      (tester) async {
    final trace = <String>[];
    final f = _Rig(
        resolver: _LeasedResolver(trace), warmSpareVoices: 0, trace: trace);
    final uri = Uri.file('/candidate.wav');
    final load = f.hold = _LoadHold(uri,
        error: const VoiceCapacityException(
            'first selected Load exhausted capacity'));
    final unload = Completer<void>();
    try {
      await _command(tester, f.engine.start(), 'start engine');
      await _command(
          tester, f.engine.loadMix(_mix('incumbent')), 'load incumbent');
      var publications = 0;
      final renewal = f.engine.prepareSourceRenewal(_mix('candidate'), 1000,
          cueId: 'selected',
          canPublish: () => true,
          publish: () => publications++);
      final outcome = _Outcome(renewal);
      await tester.idle();
      expect(load.entered.isCompleted, isTrue);
      final voice = await load.entered.future;
      voice.unloadGate = unload;
      f.hold = null; // Only the first selected Load rejects.
      load.finish();
      await tester.idle();
      expect(outcome.done, isFalse);
      expect(f.loads, [Uri.file('/incumbent.wav'), uri]);
      expect(trace,
          ['unload:incumbent.wav', 'lease:incumbent', 'unload:candidate.wav']);
      expect(publications, 0);
      unload.complete();
      await _command(tester, renewal, 'capacity retry after unload');
      expect(trace.last, 'lease:candidate');
      expect(f.loads, [Uri.file('/incumbent.wav'), uri, uri]);
      expect(f.pool.activeVoices.values.single, same(voice));
      expect(publications, 1);
      expect(f.plays, isEmpty);
    } finally {
      load.finish();
      if (!unload.isCompleted) unload.complete();
      await tester.idle();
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

  for (final afterLoadAck in [false, true]) {
    final boundary = afterLoadAck ? 'during restoring gain' : 'at Load ACK';
    testWidgets('renewal authority lost $boundary detaches the exact lease',
        (tester) async {
      final trace = <String>[];
      final leaseAck = Completer<void>();
      final unloadAck = Completer<void>();
      final gain = (entered: Completer<void>(), release: Completer<void>());
      final candidateUri = Uri.file('/candidate.wav');
      final load = _LoadHold(candidateUri);
      final resolver = _LeasedResolver(trace)..candidateLeaseAck = leaseAck;
      final f = _Rig(resolver: resolver, warmSpareVoices: 0, trace: trace)
        ..hold = load;
      final incumbent = _mix('incumbent');
      final candidate = _mix('candidate');
      final successor = _mix('successor');
      var current = true;
      var publications = 0;
      try {
        await _command(tester, f.engine.start(), 'start engine');
        await _command(tester, f.engine.loadMix(incumbent), 'load incumbent');
        final attempt = f.engine.prepareSourceRenewal(candidate, 1000,
            cueId: 'selected',
            canLoad: () => current,
            canPublish: () => current,
            publish: () => publications++);
        final renewal = _Outcome(attempt);
        await tester.idle();
        expect(load.entered.isCompleted, isTrue);
        final voice = await load.entered.future;
        voice.unloadGate = unloadAck;
        expect(voice.isLoaded, isFalse);
        if (afterLoadAck) {
          voice.positiveGainHold = gain;
          load.finish();
          await tester.idle();
          expect(gain.entered.isCompleted, isTrue,
              reason: 'the acknowledged trial reached restoring gain');
          expect(voice.isLoaded, isTrue);
        }
        current = false;
        if (afterLoadAck) gain.release.complete();
        load.finish();
        await tester.idle();
        expect(voice.loads, [Uri.file('/incumbent.wav'), candidateUri]);
        expect(voice.lastUnloadedSource, candidateUri);
        expect(f.pool.activeVoices, isEmpty);
        expect(f.plays, isEmpty);
        expect(trace, [
          'unload:incumbent.wav',
          'lease:incumbent',
          'unload:candidate.wav'
        ]);
        expect(renewal.done, isTrue,
            reason: 'the revoked renewal cannot wait for its entered unload');
        expect(renewal.error, isNull);
        expect(await attempt, isFalse);
        expect(f.pool.model, same(incumbent));
        expect(f.engine.model, same(incumbent));
        expect(f.clock.positionMs, 0);
        expect(publications, 0);
        expect(f.pool.captureSingleSourceRead('selected', 'queue-42', '42'),
            isNull);

        await _command(
            tester, f.engine.loadMix(successor), 'sync during unload');
        expect(f.pool.activeVoiceCount, 0);
        unloadAck.complete();
        await tester.idle();
        expect(trace.last, 'lease:candidate');
        await _command(
            tester, f.engine.loadMix(successor), 'sync during lease release');
        expect(f.pool.activeVoiceCount, 0);
        expect(voice.loads, [Uri.file('/incumbent.wav'), candidateUri]);
        leaseAck.complete();
        await tester.idle();
        await _command(
            tester, f.engine.loadMix(successor), 'sync after both receipts');
        expect(f.pool.activeVoices.values.single, same(voice));
        expect(voice.loads, [
          Uri.file('/incumbent.wav'),
          candidateUri,
          Uri.file('/successor.wav')
        ]);
        expect(trace.where((event) => event == 'unload:candidate.wav'),
            hasLength(1));
        expect(
            trace.where((event) => event == 'lease:candidate'), hasLength(1));
      } finally {
        load.finish();
        for (final gate in [gain.release, unloadAck, leaseAck]) {
          if (!gate.isCompleted) gate.complete();
        }
        await tester.idle();
        await _command(tester, f.close(), 'close rig');
      }
    });
  }

  for (final outcomeName in [
    'uses both ACKs',
    'shares its load deadline',
    'expires while the lease is held',
  ]) {
    testWidgets('saturated renewal retry $outcomeName', (tester) async {
      final trace = <String>[];
      final leaseAck = Completer<void>();
      final f = _Rig(
          resolver: _LeasedResolver(trace)..candidateLeaseAck = leaseAck,
          maxVoices: TimelineModel.maxConcurrentVoices,
          trace: trace);
      final incumbent = _overlappingQueueMix('incumbent');
      final retryMix = _overlappingQueueMix('retry');
      final selected = incumbent.clips.last.id;
      final firstPeer = incumbent.clips.first.id;
      final unloads = <_Voice, Completer<void>>{};
      final retryLoad = _LoadHold(Uri.file('/retry.wav'));
      var published = 0;
      try {
        await _command(tester, f.engine.start(), 'start engine');
        await _command(tester, f.engine.loadMix(incumbent), 'load four voices');
        expect(f.voices, hasLength(5),
            reason: 'four active plus shipping spare');
        expect(f.pool.activeVoiceCount, 4);
        expect(
            incumbent.clips.every((clip) => !clip.authoredArrangement), isTrue);
        late _Voice trial;
        late _Voice spareForRetry;
        var trialLoadedAtPublication = false;
        final refusal = f.engine.prepareSourceRenewal(
            _overlappingQueueMix('candidate'), 0,
            cueId: selected,
            canPublish: () {
              trial = f.pool.activeVoices[selected]! as _Voice;
              spareForRetry = f.voices
                  .singleWhere((v) => !f.pool.activeVoices.values.contains(v));
              trialLoadedAtPublication = trial.isLoaded;
              for (final voice in f.pool.activeVoices.values.cast<_Voice>()) {
                voice.unloadGate = unloads[voice] = Completer<void>();
              }
              return false;
            },
            publish: () => published++);
        await _command(
            tester, refusal, 'refusal while all trial unloads are held');
        expect(await refusal, isFalse);
        expect(trialLoadedAtPublication, isTrue);
        expect(f.pool.activeVoices, isEmpty);
        expect(unloads, hasLength(4));
        expect(trial.lastUnloadedSource, Uri.file('/candidate.wav'));
        expect(unloads.keys.where((v) => v.lastUnloadedSource != null),
            hasLength(4));
        expect(trace, isNot(contains('lease:candidate')));

        f.hold = retryLoad;
        final retry = f.engine.prepareSourceRenewal(retryMix, 0,
            cueId: selected,
            canPublish: () => true,
            publish: () => published++);
        final outcome = _Outcome(retry);
        await tester.idle();
        expect(spareForRetry.loads.last, Uri.file('/peer-0.wav'),
            reason: 'unrelated demand can use the idle voice during retry');
        expect(retryLoad.entered.isCompleted, isFalse);
        expect(outcome.done, isFalse,
            reason:
                'selected retry needs capacity, not an immediate missing-Load error (${outcome.error})');
        expect(f.pool.activeVoices[firstPeer], same(spareForRetry));
        expect(published, 0);
        expect(f.plays, isEmpty);

        unloads[trial]!.complete();
        await tester.idle();
        expect(trace.last, 'lease:candidate');
        expect(trial.isLoaded, isFalse);
        expect(retryLoad.entered.isCompleted, isFalse);
        expect(outcome.done, isFalse);
        await tester.pump(const Duration(seconds: 14));
        final leaseStillHeld = outcomeName == 'expires while the lease is held';
        if (!leaseStillHeld) {
          leaseAck.complete();
          await tester.idle();
          expect(retryLoad.entered.isCompleted, isTrue);
          expect(await retryLoad.entered.future, same(trial));
          expect(
              unloads.entries
                  .where((e) => e.key != trial && !e.value.isCompleted),
              hasLength(3));
          expect(outcome.done, isFalse,
              reason: 'retry needs its actual Load ACK');
        }
        if (outcomeName == 'uses both ACKs') {
          retryLoad.finish();
          await _command(tester, retry, 'in-budget retry');
          expect(await retry, isTrue);
          expect(published, 1);
          expect(f.engine.model, same(retryMix));
          expect(f.pool.activeVoices[selected], same(trial));
          expect(trial.loads.last, retryLoad.uri);
          expect(f.plays, isEmpty, reason: 'the accepted renewal is parked');
          for (final gate in unloads.values.where((g) => !g.isCompleted)) {
            gate.complete();
          }
          await tester.idle();
          await _command(
              tester, f.engine.play(), 'explicit Play after renewal');
          expect(f.pool.activeVoices[selected], same(trial));
          expect(f.plays.where((uri) => uri == retryLoad.uri), hasLength(1));
        } else {
          await tester.pump(const Duration(milliseconds: 1100));
          expect(outcome.done, isTrue);
          expect(outcome.error, isA<TimeoutException>());
          expect(published, 0);
          expect(f.engine.model, same(incumbent));
          if (leaseStillHeld) leaseAck.complete();
          retryLoad.finish();
          await tester.idle();
          expect(retryLoad.entered.isCompleted, !leaseStillHeld,
              reason: 'a late capacity ACK cannot admit an expired retry');
          expect(published, 0, reason: 'late Load cannot publish');
          expect(f.pool.activeVoices, isEmpty);
          expect(f.plays, isEmpty);
        }
        expect(trace.where((e) => e == 'unload:candidate.wav'), hasLength(1));
        expect(trace.where((e) => e == 'lease:candidate'), hasLength(1));
      } finally {
        retryLoad.finish();
        if (!leaseAck.isCompleted) leaseAck.complete();
        for (final gate in unloads.values) {
          if (!gate.isCompleted) gate.complete();
        }
        await tester.idle();
        await _command(tester, f.close(), 'close saturated pool');
      }
    });
  }

  for (final result in _OrdinaryIdleReturn.values) {
    testWidgets(
        'saturated renewal waits for ordinary idle return: ${result.name}',
        (tester) async {
      final trace = <String>[];
      final unloadAck = Completer<void>();
      final leaseAck = Completer<void>();
      final resolver = _LeasedResolver(trace, releaseOrdinary: () async {
        await leaseAck.future;
        trace.add('lease-ack:ordinary');
      });
      final f = _Rig(
          resolver: resolver,
          maxVoices: TimelineModel.maxConcurrentVoices,
          trace: trace);
      final incumbent = _overlappingQueueMix('incumbent');
      final selected = incumbent.clips.last.id;
      final firstPeer = incumbent.clips.first.id;
      var ordinaryCurrent = true;
      final retryMix = _overlappingQueueMix('retry',
          firstPeerAuthority: () => ordinaryCurrent);
      final detached = <_Voice, Completer<void>>{};
      final ordinaryLoad = _LoadHold(Uri.file('/ordinary.wav'));
      final retryLoad = _LoadHold(Uri.file('/retry.wav'));
      var published = 0;
      try {
        await _command(tester, f.engine.start(), 'start engine');
        await _command(tester, f.engine.loadMix(incumbent), 'load four voices');
        expect(f.voices, hasLength(TimelineModel.maxConcurrentVoices + 1));
        expect(f.pool.activeVoices, hasLength(4));
        expect(
            retryMix.clips.every((clip) => !clip.authoredArrangement), isTrue);
        expect(retryMix.clips.first.borrowedSourceCurrent, isTrue);
        late _Voice spare;
        final refusal = f.engine.prepareSourceRenewal(
            _overlappingQueueMix('candidate'), 0,
            cueId: selected,
            canPublish: () {
              spare = f.voices
                  .singleWhere((v) => !f.pool.activeVoices.values.contains(v));
              for (final voice in f.pool.activeVoices.values.cast<_Voice>()) {
                voice.unloadGate = detached[voice] = Completer<void>();
              }
              return false;
            },
            publish: () => published++);
        await _command(tester, refusal, 'refusal detaches all four trials');
        expect(await refusal, isFalse);
        expect(f.pool.activeVoices, isEmpty);
        expect(detached, hasLength(4));
        expect(
            detached.keys.map((v) => v.lastUnloadedSource),
            unorderedEquals([
              for (final name in ['peer-0', 'peer-1', 'peer-2', 'candidate'])
                Uri.file('/$name.wav'),
            ]));
        final detachedReleases = {
          for (final voice in detached.keys) voice: voice.successfulReleases,
        };

        f.hold = ordinaryLoad;
        final retry = f.engine.prepareSourceRenewal(retryMix, 0,
            cueId: selected,
            canPublish: () => true,
            publish: () => published++);
        final outcome = _Outcome(retry);
        await tester.idle();
        expect(ordinaryLoad.entered.isCompleted, isTrue);
        expect(await ordinaryLoad.entered.future, same(spare));
        expect(f.pool.activeVoices[firstPeer], same(spare));
        expect(f.loads, isNot(contains(retryLoad.uri)));
        expect(outcome.done, isFalse);

        // Revoke only the unselected ordinary assignment, with Load entered.
        final releasesBefore = spare.successfulReleases;
        f.hold = retryLoad;
        spare.unloadGate = unloadAck;
        ordinaryCurrent = false;
        expect(retryMix.clips.first.borrowedSourceCurrent, isFalse);
        ordinaryLoad.finish();
        await tester.idle();
        expect(f.pool.activeVoices[firstPeer], isNull);
        expect(spare.lastUnloadedSource, ordinaryLoad.uri);
        expect(spare.isLoaded, isTrue, reason: 'ordinary unload still held');
        expect(trace, isNot(contains('lease:ordinary')));
        expect(retryLoad.entered.isCompleted, isFalse);
        expect(outcome.done, isFalse);

        if (result == _OrdinaryIdleReturn.unloadRejected) {
          unloadAck.completeError(StateError('ordinary unload refused'));
        } else {
          unloadAck.complete();
        }
        await tester.idle();
        final unloadSucceeded = result != _OrdinaryIdleReturn.unloadRejected;
        expect(spare.successfulReleases,
            releasesBefore + (unloadSucceeded ? 1 : 0));
        expect(trace.where((e) => e == 'lease:ordinary'),
            hasLength(unloadSucceeded ? 1 : 0));
        expect(trace, isNot(contains('lease-ack:ordinary')));
        expect(retryLoad.entered.isCompleted, isFalse,
            reason: 'unload alone does not return the slot');
        await tester.pump(const Duration(seconds: 14));
        expect(retryLoad.entered.isCompleted, isFalse);
        expect(outcome.done, isFalse);

        final leaseInBudget = result == _OrdinaryIdleReturn.admitted ||
            result == _OrdinaryIdleReturn.originalDeadline;
        if (leaseInBudget) {
          leaseAck.complete();
          await tester.idle();
          expect(trace.where((e) => e == 'lease-ack:ordinary'), hasLength(1));
          expect(detached.values.every((gate) => !gate.isCompleted), isTrue);
          expect({for (final v in detached.keys) v: v.successfulReleases},
              detachedReleases);
          final enteredOnIdleReturn = retryLoad.entered.isCompleted;
          // On a missed wake, retain the actual deadline outcome in the RED.
          if (!enteredOnIdleReturn) {
            await tester.pump(const Duration(milliseconds: 1100));
          }
          expect(enteredOnIdleReturn, isTrue,
              reason: 'ordinary lease ACK must wake selected Load without any '
                  'detached drain completing (retry error: ${outcome.error})');
          expect(await retryLoad.entered.future, same(spare));
          expect(outcome.done, isFalse, reason: 'selected Load ACK is held');
        }

        if (result == _OrdinaryIdleReturn.admitted) {
          retryLoad.finish();
          await _command(tester, retry, 'admit on the returned spare');
          expect(await retry, isTrue);
          expect(f.engine.model, same(retryMix));
          expect(f.pool.activeVoices[selected], same(spare));
          expect(published, 1);
        } else {
          await tester.pump(const Duration(milliseconds: 1100));
          expect(outcome.done, isTrue);
          expect(
              outcome.error,
              isA<TimeoutException>().having(
                  (e) => e.message,
                  'message',
                  leaseInBudget
                      ? 'Renewed source did not acknowledge load'
                      : 'No voice became available for source renewal'));
          if (!leaseAck.isCompleted) leaseAck.complete();
          retryLoad.finish();
          await tester.idle();
          expect(f.engine.model, same(incumbent));
          expect(f.pool.activeVoices[selected], isNull);
          expect(published, 0);
        }
        expect(f.loads.where((uri) => uri == retryLoad.uri),
            hasLength(leaseInBudget ? 1 : 0));
        expect(trace.where((e) => e == 'lease-ack:ordinary'),
            hasLength(unloadSucceeded ? 1 : 0));
        expect(trace.where((e) => e == 'unload:ordinary.wav'), hasLength(1));
        expect(f.plays, isEmpty);
        expect(detached.values.every((gate) => !gate.isCompleted), isTrue);
        expect({for (final v in detached.keys) v: v.successfulReleases},
            detachedReleases);
      } finally {
        ordinaryLoad.finish();
        retryLoad.finish();
        for (final gate in [unloadAck, leaseAck, ...detached.values]) {
          if (!gate.isCompleted) gate.complete();
        }
        await tester.idle();
        await _command(tester, f.close(), 'close saturated pool');
      }
    });
  }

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
  _LoadHold(this.uri, {this.error});
  final Uri uri;
  final Object? error;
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
  int pauseAcks = 0;
  double? gain;
  Uri? enteredSource;
  Uri? lastUnloadedSource;
  Completer<void>? unloadGate;
  ({Completer<void> entered, Completer<void> release})? positiveGainHold;

  String get _name => enteredSource!.pathSegments.last;

  @override
  Stream<VoiceEvent> get events => _events.stream;

  void emitLateReady() => _events.add(const VoiceEvent(VoiceEventKind.ready));

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    rig.loads.add(source);
    enteredSource = source;
    final gate = rig.hold;
    if (gate != null && gate.uri == source) {
      gate.entered.complete(this);
      await gate.release.future;
      if (gate.error case final error?) {
        Error.throwWithStackTrace(
            error, StackTrace.fromString('original-selected-load-stack'));
      }
    }
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> play() async {
    rig.plays.add(loads.last);
    await super.play();
  }

  @override
  Future<void> pause() async {
    await super.pause();
    pauseAcks++;
  }

  @override
  Future<void> release() async {
    releaseAttempts++;
    lastUnloadedSource = enteredSource;
    rig.trace?.add('unload:${enteredSource?.pathSegments.last}');
    final gate = unloadGate;
    unloadGate = null;
    await gate?.future;
    if (failCandidateUnload &&
        enteredSource != null &&
        _name == 'candidate.wav') {
      throw StateError('discard unload refused');
    }
    await super.release();
    enteredSource = null;
    successfulReleases++;
  }

  bool _failedGain = false;
  @override
  Future<void> setVolume(double gain) async {
    if (positiveGainHold case final hold? when gain > 0) {
      positiveGainHold = null;
      hold.entered.complete();
      await hold.release.future;
    }
    if (failCandidateGain &&
        enteredSource != null &&
        _name == 'candidate.wav') {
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
    this.gain = gain;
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
      int maxVoices = 1,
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
        maxVoices: maxVoices,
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
  _QueueFixture({int warmSpareVoices = 1}) {
    rig = _Rig(
      warmSpareVoices: warmSpareVoices,
      resolver: DirectEngineAudioSourceResolver(acquireLocal: (_) async {
        localLookups++;
        throw StateError('Remote renewal must never acquire a local lease');
      }),
    );
    wire = Wire((request) async {
      expectSync(request.uri.path, endsWith('/playback/urls'));
      expectSync(request.headers['Authorization'], 'Bearer old');
      final ids = (request.data['trackIds'] as List).cast<int>();
      final initial = wire.requests.length == 1;
      if (!initial && ids.contains(42)) await heldDescriptor;
      final revision = initial ? initialRevision : renewedRevision;
      return reply({
        'urls': [
          for (final id in ids)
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

  Future<void> start(WidgetTester tester, {bool includeNext = false}) async {
    await _command(
        tester,
        state.playQueue([_initialTrack, if (includeNext) _otherTrack]),
        'initial Play');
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

enum _OrdinaryIdleReturn { admitted, originalDeadline, expired, unloadRejected }

class _LeasedResolver implements EngineAudioSourceResolver {
  _LeasedResolver(this.trace, {this.releaseOrdinary});
  final List<String> trace;
  final Future<void> Function()? releaseOrdinary;
  Completer<void>? candidateLeaseAck;

  @override
  Future<ResolvedAudioSource> resolve(MixClip clip) async =>
      ResolvedAudioSource.local(Uri.file('/${clip.audioSourceRef}.wav'),
          onRelease: () async {
        trace.add('lease:${clip.audioSourceRef}');
        if (clip.audioSourceRef == 'candidate') await candidateLeaseAck?.future;
        if (clip.audioSourceRef == 'ordinary') await releaseOrdinary?.call();
      });

  @override
  Future<void> warm(String audioSourceRef,
      {required Set<String> protect}) async {}
}

TimelineModel _overlappingQueueMix(String source,
    {bool Function()? firstPeerAuthority}) {
  final sources = [
    firstPeerAuthority == null ? 'peer-0' : 'ordinary',
    'peer-1',
    'peer-2',
    source,
  ];
  final queue = [
    for (var i = 0; i < sources.length; i++)
      MediaItem(
          id: '${40 + i}',
          title: 'Track $i',
          duration: const Duration(seconds: 24),
          extras: {'url': sources[i]}),
  ];
  if (firstPeerAuthority != null) {
    queue[0] = copyWithBorrowedSourceAuthority(queue[0], firstPeerAuthority);
  }
  var session = MixSession.fromQueue(sessionId: 'saturated', queue: queue);
  for (var i = 1; i < queue.length; i++) {
    final placement = session.clipAt(i)!.placement.withTimelineStartMs(0);
    session = session.withPlacementAt(i, placement);
  }
  return CueTimeline.fromSession(
      session: session,
      queue: queue,
      playOrder: const [0, 1, 2, 3]).toTimelineModel();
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
