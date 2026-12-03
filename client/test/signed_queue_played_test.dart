import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/auth/auth_service.dart';
import 'package:open_music_player/core/auth/auth_state.dart';
import 'package:open_music_player/core/cache/playback_cache_entry.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/macos_signed_queue_transport.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/platform/desktop_initialization.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/core/storage/token_storage_backend.dart';
import 'package:open_music_player/core/storage/token_storage_secure.dart';
import 'package:open_music_player/main.dart' show bindPlaybackAccountRetirement;
import 'package:open_music_player/models/track_analysis.dart';

import 'connect_auth_scope_test.dart' as auth_fixture;
import 'support/fake_playback_cache_store.dart';
import 'support/fake_voice.dart';
import 'support/signed_queue_build.dart';

part 'played_bootstrap_probe.dart';

const _signed = signedQueueInBuild;
const _played = signedQueuePlayedInBuild;
const _channel = MethodChannel('soundq/signed_queue_transport');
const _finalToken = 'BE10776C-834C-49E3-8905-19CF050802CD';
const _vacantToken = 'D60BB9E4-E060-4E24-9C25-AFCAC01B5DFE';
const _unavailableToken = '7988BF48-FA0C-4A98-B280-16493CDAF525';
const _cutoverToken = '5C0B5C35-8B32-41AA-93E9-F79888C3362B';
const _nextToken = '4d276470-de5d-44e1-bbca-76cc6ace547c';
const _track = {'id': 71, 'title': 'Original', 'duration': 1};

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  test(
      'exact authenticated Prepare attaches a Played ticket only when permitted',
      () async {
    final f = await _Fixture.create(binding);
    expect(await f.activate(), _signed);
    final prepare = f.calls.where((c) => c.method == 'prepare').singleOrNull;
    expect(prepare != null, _signed);
    expect(prepare?.fields.containsKey('playedTicket') ?? false,
        _signed && _played);
    await f.list();
    if (!_signed || !_played) expect(f.journalCalls, isEmpty);
  });

  _bootstrapProbes(binding);
  if (!_signed || !_played) return;

  test('without an authenticated owner transport remains usable but unbound',
      () async {
    final f = await _Fixture.create(binding, bindAuth: false);
    expect(await f.activate(), true);
    expect(f.tickets.values, [null]);
    await f.list();
    expect(f.journalCalls, isEmpty);
  });

  test(
      'credential retirement during held Prepare cannot rebind the incumbent Queue',
      () async {
    final f = await _Fixture.create(binding);
    final entered = Completer<void>();
    final release = Completer<void>();
    f.transportHook = (call) async {
      if (call.method == 'prepare' && !entered.isCompleted) {
        entered.complete();
        await release.future;
      }
      return null;
    };
    final oldScope = f.auth.captureSession();
    final activating = f.activate();
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      await activating;
    });
    await entered.future.timeout(const Duration(seconds: 2));
    final replacing = f.login('B');
    expect(oldScope.isCurrent, false);
    release.complete();
    await replacing;
    expect(await activating, true);
    expect(f.tickets[1], isNotNull);
    await f.list();
    f.token = _nextToken;
    expect(await f.activate(), true);
    expect(f.tickets[2], isNull);
    await f.list();
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    expect(
        f.journalCalls.where((c) => c.fields['token'] == _nextToken), isEmpty);
  });

  test('Swift pending, live and finished pages recover a lost exact final ACK',
      () async {
    final f = await _Fixture.create(binding);
    final gate = _Gate(f);
    final raw = _Witness.load('final');
    expect(await f.activate(), true);
    final ticket = f.tickets[1]!;
    expect(ticket, matches(RegExp(r'^[a-f0-9-]{36}$')));
    (await gate.take('playedRead')).replay(raw[0]);
    final live = await gate.take('playedRead');
    expect(live.call.fields, {'token': _finalToken}); // discovery, not a hint
    await f.list(); // ordinary rebind does not wait on Read
    expect(f.state.signedQueueTransportInUse, false);
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    live.replay(raw[1], discovery: true);
    (await gate.take('playedRead'))
        .replay(raw[2], aliases: {_capturedA: ticket});
    final ack = await gate.take('playedAck');
    expect(ack.call.fields, raw[3].request);
    expect(f.state.signedQueuePlayedOccurrences.single.queueItemId,
        f.state.snapshot.cues.single.queueItemId);
    // Applied per Swift row 23; a synthetic silent reply exercises the actual
    // channel deadline before another invocation with the same exact tuple.
    gate.dropAppliedReply(ack);
    (await gate.take('playedAck', wait: const Duration(seconds: 5)))
        .replay(raw[4]);
    await gate.expectStopped(_finalToken);
  });

  for (final closeBeforeValidation in [false, true]) {
    test(
        'early available cannot choose the transport epoch (close '
        '${closeBeforeValidation ? 'before' : 'after'} validation)', () async {
      final f = await _Fixture.create(binding);
      final gate = _Gate(f);
      final raw = _Witness.load('final');
      final entered = Completer<void>();
      final release = Completer<void>();
      f.transportHook = (call) async {
        if (call.method == 'activate') {
          entered.complete();
          await release.future;
        }
        return null;
      };
      final activating = f.activate();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await activating;
      });
      await entered.future.timeout(const Duration(seconds: 2));
      (await gate.take('playedRead')).replay(raw[0]);
      final bad = await gate.take('playedRead');
      expect(bad.call.fields, {'token': _finalToken});
      bad.complete(_page(_finalToken, epoch: 2));
      final retry = await gate.take('playedRead');
      expect(f.state.signedQueuePlayedOccurrences, isEmpty);
      expect(f.count('playedAck'), 0);
      release.complete();
      expect(await activating, true);
      if (closeBeforeValidation) await f.list();
      if (retry.call.fields.containsKey('outputEpoch')) {
        // Match Runner's actual wrong-hint refusal (final raw wire, row 6).
        retry.reply.completeError(PlatformException(
            code: 'stale_epoch',
            details: {'token': _finalToken, 'drained': false}));
      } else {
        retry.complete(_page(_finalToken,
            epoch: 2,
            finished: closeBeforeValidation,
            receipts: [
              {..._receipt(1, ticket: f.tickets[1]), 'outputEpoch': 2}
            ]));
      }
      final corrected = await gate.take('playedRead');
      expect(retry.call.fields, {'token': _finalToken},
          reason:
              'an unverified hint must not survive exact transport activation');
      expect(corrected.call.fields, {'token': _finalToken});
      expect(f.state.signedQueuePlayedOccurrences, isEmpty);
      expect(f.count('playedAck'), 0);
      if (!closeBeforeValidation) {
        corrected.replay(raw[1], discovery: true);
        final terminal = await gate.take('playedRead');
        await f.list();
        terminal.replay(raw[2], aliases: {_capturedA: f.tickets[1]!});
      } else {
        corrected.replay(raw[2],
            discovery: true, aliases: {_capturedA: f.tickets[1]!});
      }
      expect(f.closed, {_finalToken});
      (await gate.take('playedAck')).replay(raw[3]);
      expect(f.state.signedQueuePlayedOccurrences.single.queueItemId,
          f.state.snapshot.cues.single.queueItemId);
      await gate.expectStopped(_finalToken);
    });
  }

  test('lost Activate waits for exact drained close snapshot authority',
      () async {
    final f = await _Fixture.create(binding);
    final gate = _Gate(f);
    final activationEntered = Completer<void>();
    final loseActivation = Completer<void>();
    final closeEntered = Completer<void>();
    final releaseClose = Completer<void>();
    f.transportHook = (call) async {
      if (call.method == 'activate') {
        activationEntered.complete();
        await loseActivation.future;
        throw PlatformException(code: 'reply_lost');
      }
      if (call.method == 'close') {
        f.closed.add(f.token);
        closeEntered.complete();
        await releaseClose.future;
        return {
          'token': f.token,
          'drained': true,
          'snapshot': f.sample(1, 1, false),
        };
      }
      return null;
    };
    final activating = f.activate();
    Future<void>? listing;
    addTearDown(() async {
      if (!loseActivation.isCompleted) loseActivation.complete();
      if (!releaseClose.isCompleted) releaseClose.complete();
      await activating;
      await listing;
    });
    await activationEntered.future.timeout(const Duration(seconds: 2));
    final read = await gate.take('playedRead');
    listing =
        f.list(); // Retire the pending Dart adoption, not the native token.
    loseActivation.complete();
    await closeEntered.future.timeout(const Duration(seconds: 2));
    final finished = _page(_finalToken, epoch: 1, finished: true);
    read.complete(finished); // Runner drained, but the close reply is held.
    final retry = await gate.next();
    final earlyAcks = f.count('playedAck');
    // Settle the false-positive invocation as well on the predecessor.
    if (retry.call.method == 'playedAck') retry.successAck();
    expect(earlyAcks, 0,
        reason: 'a finished page cannot authenticate its own positive epoch');
    expect(retry.call.method, 'playedRead');
    expect(retry.call.fields, {'token': _finalToken});
    releaseClose.complete();
    expect(await activating, false);
    await listing;
    expect(f.state.signedQueueTransportInUse, false);
    expect(f.count('play'), 0);
    retry.complete(finished);
    final ack = await gate.take('playedAck');
    expect(ack.call.fields,
        {'token': _finalToken, 'outputEpoch': 1, 'through': 0, 'final': true});
    ack.successAck();
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    await gate.expectStopped(_finalToken);
  });

  test('a retired valid Activate identifies only the original mailbox',
      () async {
    final f = await _Fixture.create(binding);
    final gate = _Gate(f);
    final entered = Completer<void>();
    final release = Completer<void>();
    f.transportHook = (call) async {
      if (call.method == 'activate') {
        entered.complete();
        await release.future;
      }
      return null;
    };
    final activating = f.activate();
    Future<void>? listing;
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      await activating;
      await listing;
    });
    await entered.future.timeout(const Duration(seconds: 2));
    final read = await gate.take('playedRead');
    listing = f.list();
    release.complete();
    expect(await activating, false);
    await listing;
    expect(f.closed, {_finalToken});
    expect(f.count('play'), 0);
    expect(f.state.signedQueueTransportInUse, false);
    // The fixture's close has no optional snapshot. Only Activate supplies 1.
    read.complete(_page(_finalToken, epoch: 1, finished: true));
    final ack = await gate.take('playedAck');
    expect(ack.call.fields,
        {'token': _finalToken, 'outputEpoch': 1, 'through': 0, 'final': true});
    ack.successAck();
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    await gate.expectStopped(_finalToken);
  });

  test(
      'Swift retired traversal and same-source A cutover credit two exact Queue occurrences',
      () async {
    final f =
        await _Fixture.create(binding, token: _vacantToken, duplicates: true);
    final raw = _Witness.load('vacant-cutover');
    final gate = _Gate(f);
    expect(await f.activate(), true);
    final cues = f.state.snapshot.cues;
    expect(cues.map((c) => c.trackId).toSet(), {'71'});
    expect(cues.map((c) => c.queueItemId).toSet(), hasLength(3));
    (await gate.take('playedRead')).replay(raw[0]);
    final live = await gate.take('playedRead');
    live.replay(raw[1], discovery: true);
    f.transportHook = (call) {
      if (call.method != 'primaryCommit') return null;
      f.primaryGeneration = call.fields['generation'] as int;
      f.primaryAssignment = f.sequence = 5;
      f.primaryPlaying = false;
      throw PlatformException(code: 'reply_lost');
    };
    expect(await f.primary(1),
        isNotNull); // exact READY Observe reconciles lost Commit
    expect(f.count('primaryCommit'), 1);
    expect(f.state.currentIndex, 0);
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    final held = await gate.take('playedRead');
    await f.list();
    held.replay(raw[2], aliases: {
      _capturedA: f.tickets[1]!,
      'F505A62E-D49A-4FA8-80B8-E52203C02FB5': f.tickets[2]!,
    });
    (await gate.take('playedAck')).replay(raw[3]);
    final earned = f.state.signedQueuePlayedOccurrences;
    expect(earned.map((e) => e.queueItemId).toSet(),
        {cues[0].queueItemId, cues[1].queueItemId});
    expect(earned.map((e) => e.queueIncarnation).toSet(), hasLength(1));
    expect(f.state.currentIndex, 0);
    await f.state
        .skipToNext(); // no Played-driven selection or ordinary Next change
    expect(f.state.currentIndex, 1);
    await gate.expectStopped(_vacantToken);
  });

  test(
      'full page validation precedes credit; lost partial ACK retries exact tuple; gap stays uncredited',
      () async {
    final f =
        await _Fixture.create(binding, token: _cutoverToken, duplicates: true);
    final raw =
        _Witness.load('cutover'); // actual ACK replies; synthetic pages below
    final gate = _Gate(f);
    expect(await f.activate(), true);
    final held = await gate.take('playedRead');
    final a = f.state.snapshot.cues[0].queueItemId;
    final b = f.state.snapshot.cues[1].queueItemId;
    final first = await f.peer(1);
    expect(first, isNotNull);
    final b1 = f.peerAssignment;
    expect(await first!.detach(), true);
    final second = await f.peer(2);
    expect(second, isNotNull);
    final aRow = _receipt(1, ticket: f.tickets[1]);
    final bRow = _receipt(2,
        slot: 'B',
        generation: 2,
        sequence: b1,
        ticket: f.tickets[2]); // previously detached B, not the visible peer
    final secondBTicket = f.tickets[3]!;
    final secondBRow = _receipt(3,
        slot: 'B',
        generation: 3,
        sequence: f.peerAssignment,
        ticket: secondBTicket);
    final contradictory = {...secondBRow, 'binding': 'unbound'}
      ..remove('playedTicket');
    final unresolved = _receipt(4,
        slot: 'B',
        generation: 4,
        sequence: f.peerAssignment + 3,
        binding: 'unresolved');
    final rows = [aRow, bRow, secondBRow, unresolved];
    _Fields page(List<_Fields> values,
            {int acked = 0, bool finished = false}) =>
        _page(_cutoverToken,
            epoch: 1,
            status: 'gap',
            reason: 'assignment_unresolved',
            acked: acked,
            finished: finished,
            receipts: values);
    held.complete(page([
      aRow,
      {
        ...bRow,
        'assignmentSequence': b1 + 1,
        'traversalRevision': b1 + 1,
        'structuralSequence': b1 + 1
      },
      secondBRow,
      unresolved
    ]));
    final trailed = await gate.take('playedRead');
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    expect(f.count('playedAck'), 0);
    expect(trailed.call.fields,
        {'token': _cutoverToken}); // invalid page did not latch epoch
    trailed.complete(page([aRow, bRow, contradictory, unresolved]));
    final corrected = await gate.next();
    expect(f.state.signedQueuePlayedOccurrences, isEmpty,
        reason: 'an omitted ticket must reject even the earlier valid prefix');
    expect(f.count('playedAck'), 0);
    expect(corrected.call.method, 'playedRead');
    expect(corrected.call.fields, {'token': _cutoverToken});
    corrected.complete(page(rows));
    final partial = await gate.take('playedAck');
    expect(partial.call.fields, raw[0].request);
    expect(
        f.state.signedQueuePlayedOccurrences.map((e) => e.queueItemId).toSet(),
        {a, b});
    partial.lost();
    (await gate.take('playedAck')).replay(raw[0]);
    final suffix = await gate.take('playedRead');
    expect(suffix.call.fields, {'token': _cutoverToken, 'outputEpoch': 1});
    await f.list();
    suffix.complete(page(rows.sublist(2), acked: 2, finished: true));
    (await gate.take('playedAck')).replay(raw[1]);
    expect(
        f.state.signedQueuePlayedOccurrences.map((e) => e.queueItemId).toSet(),
        {a, b, second!.queueItemId});
    await gate.expectStopped(_cutoverToken);
  });

  test('a genuinely unticketed B after a ticketed same-source B is ACKed',
      () async {
    final f = await _Fixture.create(binding, duplicates: true);
    final gate = _Gate(f);
    expect(await f.activate(), true);
    final held = await gate.take('playedRead');
    final first = await f.peer(1);
    expect(first, isNotNull);
    final firstSequence = f.peerAssignment;
    final ticket = f.tickets[2]!;
    await f
        .login('B'); // Same native token; this Queue cannot reuse credentials.
    final second = await f.peer(2);
    expect(second, isNotNull);
    expect(f.count('deckBCommit'), 2);
    expect(f.tickets.keys, contains(3));
    expect(f.tickets[3], isNull);
    await f.list();
    held.complete(_page(_finalToken, epoch: 1, finished: true, receipts: [
      _receipt(1,
          slot: 'B', generation: 2, sequence: firstSequence, ticket: ticket),
      _receipt(2,
          slot: 'B',
          generation: 3,
          sequence: f.peerAssignment,
          binding: 'unbound'),
    ]));
    final ack = await gate.take('playedAck');
    expect(ack.call.fields,
        {'token': _finalToken, 'outputEpoch': 1, 'through': 2, 'final': true});
    ack.successAck();
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    await gate.expectStopped(_finalToken);
  });

  test(
      'malformed pending with the real transport epoch cannot poison Swift epochless unavailable',
      () async {
    final f = await _Fixture.create(binding,
        token: _unavailableToken, duplicates: true);
    final gate = _Gate(f);
    final raw = _Witness.load('unavailable');
    expect(await f.activate(), true);
    final bad = await gate.take('playedRead');
    bad.complete(_page(_unavailableToken, epoch: 1, status: 'pending'));
    final unavailable = await gate.take('playedRead');
    final discoveryRequest = unavailable.call.fields;
    final earlyAcks = f.count('playedAck');
    unavailable.complete(raw[0].reply);
    final count = f.count('playedRead');
    await Future<void>.delayed(const Duration(milliseconds: 350));
    for (final index in [1, 2, 1]) {
      expect(await f.peer(index), isNotNull);
    }
    final liveExtraReads = f.count('playedRead') - count;
    final ticketedStages = f.calls
        .where((c) =>
            c.method == 'deckBStage' && c.fields.containsKey('playedTicket'))
        .length;
    await f.list();
    final terminal = await gate.take('playedRead');
    terminal.complete(raw[1].reply);
    final settlement = await gate.next();
    final finalRequest =
        settlement.call.method == 'playedAck' ? settlement.call.fields : null;
    if (finalRequest != null) settlement.replay(raw[2]);
    expect({
      'earlyAcks': earlyAcks,
      'discoveryRequest': discoveryRequest,
      'liveExtraReads': liveExtraReads,
      'ticketedStages': ticketedStages,
      'commits': f.count('deckBCommit'),
      'finishedRead': terminal.call.fields,
      'finalAck': finalRequest,
    }, {
      'earlyAcks': 0,
      'discoveryRequest': raw[0].request,
      'liveExtraReads': 0,
      'ticketedStages': 0,
      'commits': 3,
      'finishedRead': raw[1].request,
      'finalAck': raw[2].request,
    });
    f.token = _nextToken;
    expect(await f.activate(), true);
    final fresh = await gate.take('playedRead');
    final generation = f.initialGeneration;
    expect(f.tickets[generation], isNotNull);
    fresh.complete(_page(_nextToken, epoch: 1, receipts: [
      _receipt(1, generation: generation, ticket: f.tickets[generation])
    ]));
    (await gate.take('playedAck')).successAck();
    expect(f.state.signedQueuePlayedOccurrences, hasLength(1));
    await f.list();
    (await gate.take('playedRead'))
        .complete(_page(_nextToken, epoch: 1, acked: 1, finished: true));
    (await gate.take('playedAck')).successAck();
    await gate.expectStopped(_nextToken);
  });

  test(
      'Swift opened-epoch refusal finalizes at the exact epoch without a credit',
      () async {
    const token = '9EB8F980-4F7F-4410-A3C3-AE1CC90DA722';
    final f = await _Fixture.create(binding, token: token);
    final gate = _Gate(f);
    final raw = _Witness.load('reader-refused');
    expect(await f.activate(), true);
    (await gate.take('playedRead')).replay(raw[0], discovery: true);
    await gate.expectStopped(token);
    await f.list();
    (await gate.take('playedRead')).replay(raw[1], knownEpoch: 1);
    (await gate.take('playedAck')).replay(raw[2]);
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    await gate.expectStopped(token);
  });

  test(
      'A/B controls and either crossfader direction cannot earn Played without a receipt',
      () async {
    final f = await _Fixture.create(binding, duplicates: true);
    final gate = _Gate(f);
    expect(await f.activate(), true);
    final read = await gate.take('playedRead');
    final b = (await f.peer(1))!;
    expect(await b.setPlaying(true), true);
    for (final value in <double>[0, 1]) {
      expect(
          await f.state.setSignedQueueCrossfader(null, b, value,
              routeCurrent: () => true),
          true);
      expect(f.state.signedQueuePlayedOccurrences, isEmpty);
      expect(f.count('playedAck'), 0);
    }
    expect(f.count('mixerObserve'), 2);
    await f.list();
    read.complete(_page(_finalToken, epoch: 1, finished: true, receipts: [
      _receipt(1,
          slot: 'B',
          generation: 2,
          sequence: f.peerAssignment,
          ticket: f.tickets[2])
    ]));
    (await gate.take('playedAck')).successAck();
    expect(
        f.state.signedQueuePlayedOccurrences.single.queueItemId, b.queueItemId);
    await gate.expectStopped(_finalToken);
  });

  test('metadata-only Queue refresh preserves the deduplication incarnation',
      () async {
    final f = await _Fixture.create(binding);
    final gate = _Gate(f);
    expect(await f.activate(), true);
    final a = await gate.take('playedRead');
    await f.list();
    a.complete(_page(_finalToken,
        epoch: 1,
        finished: true,
        receipts: [_receipt(1, ticket: f.tickets[1])]));
    (await gate.take('playedAck')).successAck();
    final earned = f.state.signedQueuePlayedOccurrences.single;
    final generation = f.state.sessionGeneration;
    await f.state.refreshTrackAnalysis(
        '71',
        const TrackAnalysis(
            status: TrackAnalysisStatus.analyzed,
            summary: TrackAnalysisSummary()));
    expect(f.state.sessionGeneration, greaterThan(generation));
    expect(f.state.snapshot.cues.single.queueItemId, earned.queueItemId);
    f.token = _nextToken;
    expect(await f.activate(), true);
    final b = await gate.take('playedRead', token: _nextToken);
    await f.list();
    b.complete(_page(_nextToken, epoch: 1, finished: true, receipts: [
      _receipt(1, generation: 2, ticket: f.tickets[2]),
    ]));
    (await gate.take('playedAck', token: _nextToken)).successAck();
    expect(f.state.signedQueuePlayedOccurrences, {earned});
    await gate.expectStopped(_nextToken);
  });

  test('exact bound receipt reconciles the sequence while A READY is held',
      () async {
    final f = await _Fixture.create(binding, duplicates: true);
    final gate = _Gate(f);
    expect(await f.activate(), true);
    final read = await gate.take('playedRead');
    final readyEntered = Completer<void>();
    final releaseReady = Completer<void>();
    addTearDown(() {
      if (!releaseReady.isCompleted) releaseReady.complete();
    });
    f.transportHook = (call) async {
      if (call.method == 'primaryCommit') {
        f.primaryGeneration = call.fields['generation'] as int;
        f.primaryAssignment = f.sequence = 5;
        f.primaryPlaying = false;
        throw PlatformException(code: 'reply_lost');
      }
      if (call.method == 'primaryObserve' && f.primaryGeneration == 2) {
        if (!readyEntered.isCompleted) readyEntered.complete();
        await releaseReady.future;
      }
      return null;
    };
    final loading = f.primary(1);
    await readyEntered.future.timeout(const Duration(seconds: 2));
    final row = _receipt(1, generation: 2, sequence: 5, ticket: f.tickets[2]);
    read.complete(_page(_finalToken, epoch: 1, receipts: [
      {...row, 'slot': 'B'}
    ]));
    final exact = await gate.take('playedRead');
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    expect(f.count('playedAck'), 0);
    exact.complete(_page(_finalToken, epoch: 1, receipts: [row]));
    (await gate.take('playedAck')).successAck();
    expect(f.state.signedQueuePlayedOccurrences.single.queueItemId,
        f.state.snapshot.cues[1].queueItemId);
    expect(f.state.currentIndex, 0);
    releaseReady.complete();
    expect(await loading, isNotNull);
    await f.list();
    (await gate.take('playedRead'))
        .complete(_page(_finalToken, epoch: 1, acked: 1, finished: true));
    (await gate.take('playedAck')).successAck();
    await gate.expectStopped(_finalToken);
  });

  for (final mode in [
    'same account',
    'retire during Read',
    'retire during ACK'
  ]) {
    test('held exact old token coexists with successor: $mode', () async {
      final f = await _Fixture.create(binding);
      final raw = _Witness.load('final');
      final gate = _Gate(f);
      expect(await f.activate(), true);
      final old = f.state.snapshot.cues.single.queueItemId;
      final ticket = f.tickets[1]!;
      (await gate.take('playedRead')).replay(raw[1], discovery: true);
      final read = await gate.take('playedRead');
      _Held? oldAck;
      if (mode == 'retire during ACK') {
        // Finished page and exact original final ACK are already in flight.
        await f.list();
        read.replay(raw[2], aliases: {_capturedA: ticket});
        oldAck = await gate.take('playedAck');
        expect(f.state.signedQueuePlayedOccurrences.single.queueItemId, old);
      }
      if (mode == 'same account') {
        await f.queue(
            duplicates:
                false); // implicitly closes old output while Read is held
      } else {
        await f.login('B');
        await f.login(
            'A'); // same account string, different credential incarnation
        expect(f.state.signedQueuePlayedOccurrences, isEmpty);
        await f.state.retireAccount();
        await f.queue(duplicates: false);
      }
      expect(f.closed, contains(_finalToken));
      f.token = _nextToken;
      expect(await f.activate(), true);
      final next = f.state.snapshot.cues.single.queueItemId;
      final now = await gate.take('playedRead', token: _nextToken);
      now.complete(_page(_nextToken,
          epoch: 1,
          receipts: [_receipt(1, generation: 2, ticket: f.tickets[2])]));
      (await gate.take('playedAck', token: _nextToken)).successAck();
      expect(f.state.signedQueuePlayedOccurrences.single.queueItemId, next);
      if (oldAck == null) {
        read.replay(raw[2], aliases: {_capturedA: ticket});
        oldAck = await gate.take('playedAck', token: _finalToken);
      }
      oldAck.replay(raw[3]);
      final credits = f.state.signedQueuePlayedOccurrences;
      if (mode == 'same account') {
        expect(credits.map((e) => e.queueItemId).toSet(), {old, next});
        expect(credits.map((e) => e.queueIncarnation).toSet(), hasLength(2));
      } else {
        expect(credits.single.queueItemId, next);
      }
      await f.list();
      (await gate.take('playedRead', token: _nextToken))
          .complete(_page(_nextToken, epoch: 1, acked: 1, finished: true));
      (await gate.take('playedAck', token: _nextToken)).successAck();
      await gate.expectStopped(_finalToken);
      await gate.expectStopped(_nextToken);
    });
  }

  for (final slot in ['A', 'B']) {
    test('$slot exact pre-assignment drain restores ticket capacity', () async {
      final f = await _Fixture.create(binding, duplicates: true);
      final gate = _Gate(f);
      // Force the first read to enter while Activate is still pending.
      f.transportHook = (call) async {
        if (call.method == 'activate') {
          await gate.firstRead.future.timeout(const Duration(seconds: 2));
        }
        return null;
      };
      gate.autoEmpty = true;
      expect(await f.activate(), true);
      await gate.firstRead.future.timeout(const Duration(seconds: 2));
      expect(gate.entries, isEmpty,
          reason: 'the early read must be answered before the capacity loop');
      var cancelA = false;
      var drained = 0;
      var notAssignedB = false;
      f.transportHook = (call) {
        final ids = {'token': f.token, ...call.fields}..remove('playedTicket');
        switch (call.method) {
          case 'primaryStage' when slot == 'A' && cancelA:
            // Revoke the original click after Stage entered, before any Commit.
            cancelA = false;
          case 'primaryCancel':
            drained++;
            return {...ids, 'status': 'drained'};
          case 'deckBCommit' when slot == 'B' && notAssignedB:
            // An entered, lost Commit reply is not evidence by itself.
            throw PlatformException(code: 'reply_lost');
          case 'deckBDetach' when slot == 'B':
            expect(f.peerAssignment, 0);
            return {...ids, 'status': 'submitted', 'sequence': 0};
          case 'deckBObserve'
              when slot == 'B' &&
                  f.calls.lastIndexWhere((c) =>
                          c.method == 'deckBDetach' &&
                          c.fields['generation'] ==
                              call.fields['generation']) >=
                      0:
            drained++;
            return {...ids, 'status': 'drained'};
        }
        return null;
      };
      const cancelled = 258;
      for (var i = 0; i < cancelled; i++) {
        if (slot == 'A') {
          cancelA = true;
          expect(await f.primary(1, selectionCurrent: () => cancelA), isNull);
        } else {
          notAssignedB = true;
          expect(await f.peer(1), isNull);
        }
      }
      notAssignedB = false;
      expect(slot == 'A' ? await f.primary(2) : await f.peer(2), isNotNull);
      expect(drained, cancelled);
      expect(f.count(slot == 'A' ? 'primaryCommit' : 'deckBCommit'),
          slot == 'A' ? 1 : cancelled + 1);
      final sent = f.tickets.values.whereType<String>().toSet();
      expect(sent.length, cancelled + 2,
          reason:
              'every exact cancellation returns a reservation for the next Stage');
      final candidate = f.tickets[cancelled + 2]!;
      final assignment = slot == 'A' ? f.primaryAssignment : f.peerAssignment;
      gate.autoEmpty = false;
      final read = await gate.take('playedRead');
      await f.list();
      read.complete(_page(_finalToken, epoch: 1, finished: true, receipts: [
        _receipt(1,
            ticket: f.tickets[1]), // Never cancel the playing incumbent.
        _receipt(2,
            slot: slot,
            generation: cancelled + 2,
            sequence: assignment,
            ticket: candidate),
      ]));
      final ack = await gate.take('playedAck');
      expect(ack.call.fields, {
        'token': _finalToken,
        'outputEpoch': 1,
        'through': 2,
        'final': true
      });
      ack.successAck();
      expect(
          f.state.signedQueuePlayedOccurrences
              .map((e) => e.queueItemId)
              .toSet(),
          {
            f.state.snapshot.cues[0].queueItemId,
            f.state.snapshot.cues[2].queueItemId
          });
      await gate.expectStopped(_finalToken);
    }, timeout: const Timeout(Duration(seconds: 75)));
  }

  for (final detach in ['lost', 'malformed', 'positive', 'earlier Played']) {
    test('B $detach detach evidence preserves an admitted Played ticket',
        () async {
      final f = await _Fixture.create(binding, duplicates: true);
      final gate = _Gate(f);
      expect(await f.activate(), true);
      var read = await gate.take('playedRead');
      var detaches = 0;
      f.transportHook = (call) {
        final ids = {'token': f.token, ...call.fields};
        if (call.fields['generation'] != 2) return null;
        switch (call.method) {
          case 'deckBCommit':
            f.peerGeneration = 2;
            f.peerAssignment = ++f.sequence;
            throw PlatformException(code: 'reply_lost');
          case 'deckBDetach':
            if (++detaches > 1) return {...ids, 'status': 'drained'};
            final sequence = ++f.sequence;
            if (detach == 'lost') {
              throw PlatformException(code: 'reply_lost');
            }
            return {
              ...ids,
              'status': 'submitted',
              'sequence': switch (detach) {
                'malformed' => 0.0,
                // A receiving fault, contradictory to the earlier valid page.
                'earlier Played' => 0,
                _ => sequence,
              },
            };
          case 'deckBObserve' when detaches > 0:
            return {...ids, 'status': 'drained'};
        }
        return null;
      };
      expect(await f.peer(1), isNull);
      expect(f.count('deckBCommit'), 1);
      final b = _receipt(2,
          slot: 'B',
          generation: 2,
          sequence: f.peerAssignment,
          ticket: f.tickets[2]!);
      final a = _receipt(1, ticket: f.tickets[1]!);
      _Held? prefixAck;
      if (detach == 'earlier Played') {
        read.complete(_page(_finalToken, epoch: 1, receipts: [a, b]));
        prefixAck = await gate.take('playedAck');
        expect(prefixAck.call.fields, {
          'token': _finalToken,
          'outputEpoch': 1,
          'through': 1,
          'final': false
        });
      }
      if (detach == 'lost' || detach == 'malformed') {
        expect(await f.peer(2), isNull); // No successor Stage before join.
        expect(f.count('deckBStage'), 1);
      }
      expect(await f.peer(2), isNotNull);
      expect(detaches, detach == 'lost' || detach == 'malformed' ? 2 : 1);
      expect(f.count('deckBCommit'), 2);
      await f.list();
      var acked = 0;
      if (prefixAck != null) {
        prefixAck.lost();
        final retry = await gate.take('playedAck');
        expect(retry.call.fields, prefixAck.call.fields);
        retry.successAck();
        read = await gate.take('playedRead');
        acked = 1;
      }
      read.complete(_page(_finalToken,
          epoch: 1,
          finished: true,
          acked: acked,
          receipts: [if (acked == 0) a, b]));
      final ack = await gate.take('playedAck');
      expect(ack.call.fields, {
        'token': _finalToken,
        'outputEpoch': 1,
        'through': 2,
        'final': true
      });
      ack.successAck();
      expect(
          f.state.signedQueuePlayedOccurrences
              .map((e) => e.queueItemId)
              .toSet(),
          {
            f.state.snapshot.cues[0].queueItemId,
            f.state.snapshot.cues[1].queueItemId
          });
      await gate.expectStopped(_finalToken);
    });
  }

  test(
      'ticket reserve omits the overflow Stage without losing the first owed load',
      () async {
    final f = await _Fixture.create(binding, duplicates: true);
    final gate = _Gate(f);
    expect(await f.activate(), true);
    final initial = await gate.take('playedRead');
    initial.complete(_page(_finalToken, epoch: 1));
    // 256 actual routed commits (each with exact detach before replacing B).
    for (var i = 0; i < 256; i++) {
      expect(await f.peer(1 + (i % 2)), isNotNull);
    }
    expect(f.count('deckBCommit'), 256);
    final reserved = f.tickets.values.whereType<String>().toList();
    expect(reserved.toSet(), hasLength(256));
    expect(f.tickets[257], isNull);
    final owed = await gate.take('playedRead');
    await f.list();
    owed.complete(_page(_finalToken,
        epoch: 1,
        finished: true,
        receipts: [_receipt(1, ticket: f.tickets[1])]));
    (await gate.take('playedAck')).successAck();
    expect(f.state.signedQueuePlayedOccurrences.single.queueItemId,
        f.state.snapshot.cues.first.queueItemId);
    await gate.expectStopped(_finalToken);
  });
}

const _capturedA = 'db2a5171-5dee-4d42-9390-24275fe682bf';

class _Witness {
  _Witness(this.method, this.request, this.reply);
  final String method;
  final _Fields request, reply;
  static List<_Witness> load(String name) =>
      File('test/fixtures/signed_queue_played/$name.ndjson')
          .readAsLinesSync()
          .map((line) {
        final row = jsonDecode(line) as Map<String, dynamic>;
        return _Witness(
            row['method'] as String,
            Map.of(row['request'] as Map<String, dynamic>),
            Map.of(row['success'] as Map<String, dynamic>));
      }).toList();
}

class _Held {
  _Held(this.call);
  final _Call call;
  final reply = Completer<_Fields>();
  void complete(_Fields fields) => reply.complete(fields);
  void lost() => reply.completeError(PlatformException(code: 'reply_lost'));
  void replay(_Witness row,
      {Map<String, String> aliases = const {},
      bool discovery = false,
      int? knownEpoch}) {
    expect(call.method, row.method);
    final expected = Map<String, Object?>.of(row.request);
    if (discovery) expect(expected.remove('outputEpoch'), 1);
    if (knownEpoch != null) {
      expect(expected.containsKey('outputEpoch'), false);
      expected['outputEpoch'] = knownEpoch;
    }
    expect(call.fields, expected);
    final response = Map<String, Object?>.of(row.reply);
    if (response['receipts'] case final List receipts) {
      // Only opaque tickets are aliased to UUIDs minted by this process.
      // Keep every source, epoch, slot, native sequence, frame and mark literal.
      response['receipts'] = receipts.map((raw) {
        final receipt = Map<String, Object?>.from(raw as Map);
        if (receipt['playedTicket'] case final String ticket) {
          receipt['playedTicket'] = aliases[ticket] ??
              (throw StateError('Missing fixture ticket alias'));
        }
        return receipt;
      }).toList();
    }
    complete(response);
  }

  void successAck() {
    expect(call.method, 'playedAck');
    complete({
      'schema': 1,
      'token': call.fields['token'],
      'acknowledgedThrough': call.fields['through'],
      'finalAcknowledged': call.fields['final'],
      if (call.fields.containsKey('outputEpoch'))
        'outputEpoch': call.fields['outputEpoch'],
    });
  }
}

class _Gate {
  _Gate(this.fixture) {
    fixture.journal = (call) async {
      final token = call.fields['token'] as String;
      if (call.method == 'playedRead') {
        if (!firstRead.isCompleted) firstRead.complete();
        if (autoEmpty) return _page(token, epoch: 1);
      }
      final held = _Held(call);
      expect(active.containsKey(token), false,
          reason: 'single-flight for $token');
      active[token] = held;
      entries.add(held);
      _holds.add(held);
      signal?.complete();
      signal = null;
      try {
        return await held.reply.future;
      } finally {
        if (identical(active[token], held)) active.remove(token);
        _holds.remove(held);
      }
    };
    addTearDown(() {
      fixture.journal = null;
      for (final entry in _holds.toList()) {
        if (!entry.reply.isCompleted) entry.lost();
      }
    });
  }
  final _Fixture fixture;
  final firstRead = Completer<void>();
  bool autoEmpty = false;
  final entries = Queue<_Held>();
  final active = <String, _Held>{};
  final _holds = <_Held>{};
  Completer<void>? signal;
  void dropAppliedReply(_Held held) {
    final token = held.call.fields['token'] as String;
    expect(active.remove(token), same(held));
  }

  Future<_Held> take(String method,
      {String? token, Duration wait = const Duration(seconds: 2)}) async {
    final found = await next(token: token, wait: wait);
    expect(found.call.method, method);
    return found;
  }

  Future<_Held> next(
      {String? token, Duration wait = const Duration(seconds: 2)}) async {
    while (true) {
      final found = entries
          .where((e) => token == null || e.call.fields['token'] == token)
          .firstOrNull;
      if (found != null) {
        entries.remove(found);
        return found;
      }
      await (signal ??= Completer<void>()).future.timeout(wait);
    }
  }

  Future<void> expectStopped(String token) async {
    int count() =>
        fixture.journalCalls.where((c) => c.fields['token'] == token).length;
    final before = count();
    // Two poll intervals and one full malformed/failed reply backoff.
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(count(), before);
    expect(active.containsKey(token), false);
  }
}

_Fields _receipt(int id,
        {String slot = 'A',
        int generation = 1,
        int sequence = 1,
        String binding = 'bound',
        String? ticket}) =>
    {
      'receiptId': id,
      'slot': slot,
      'outputEpoch': 1,
      'sourceId': 71,
      'generation': generation,
      'assignmentSequence': sequence,
      'traversalRevision': sequence,
      'structuralSequence': sequence,
      'outputFrame': id * 10,
      'binding': binding,
      if (ticket != null) 'playedTicket': ticket,
    };

typedef _Call = ({String method, Map<String, Object?> fields});
typedef _Fields = Map<String, Object?>;

class _Fixture implements LocalAudioArtifactResolver {
  _Fixture(this.root, this.auth, this.token);
  final Directory root;
  final SecureStorage auth;
  late String token;
  late final PlaybackState state;
  late final File audio;
  late final FakePlaybackCacheStore store;
  final calls = <_Call>[];
  final tickets = <int, String?>{};
  final closed = <String>{};
  int source = 71,
      initialGeneration = 1,
      primaryGeneration = 1,
      primaryAssignment = 1;
  int sequence = 2, peerAssignment = 0, peerTombstone = 0;
  bool primaryPlaying = false, peerPlaying = false;
  int peerGeneration = 0;
  FutureOr<_Fields> Function(_Call call)? journal;
  FutureOr<_Fields?> Function(_Call call)? transportHook;

  Iterable<_Call> get journalCalls =>
      calls.where((c) => c.method == 'playedRead' || c.method == 'playedAck');

  @override
  Future<String?> localAudioPath(int trackId) async => audio.path;

  static Future<_Fixture> create(TestWidgetsFlutterBinding binding,
      {String token = _finalToken,
      bool bindAuth = true,
      _StartupAuth? startup,
      bool cacheAvailable = true,
      bool duplicates = false}) async {
    final tmp = await Directory.systemTemp.createTemp('played-reception-');
    final root = Directory(await tmp.resolveSymbolicLinks());
    addTearDown(() => root.delete(recursive: true));
    final tokens = _CredentialMemory();
    final auth = startup?.storage ?? SecureStorage(tokenStorage: tokens);
    final f = _Fixture(root, auth, token);
    if (startup == null) await f.login('A');
    f.audio = File('${root.path}/owned.wav');
    await f.audio.writeAsBytes(_wav());
    f.store = FakePlaybackCacheStore();
    await f.store.upsertEntry(PlaybackCacheEntry(
        trackId: 71,
        localPath: f.audio.path,
        fileSizeBytes: f.audio.lengthSync(),
        lastAccessedAt: DateTime.utc(2026)));
    final clock = DefaultTimelineClock(
        now: () => DateTime.utc(2026),
        uiTickInterval: const Duration(hours: 1));
    final engine = PlaybackEngine.withClock(
        clock: clock, voiceFactory: () => FakeVoice('played-ordinary'));
    final cache = PlaybackCacheManager(
        store: f.store, cacheDirectoryProvider: () async => root.path);
    f.state = PlaybackState(engine,
        localResolver: f,
        cacheManager: cacheAvailable ? cache : null,
        accountIdProvider: startup?.accountId,
        signedQueuePlayedAuth: bindAuth ? auth : null,
        signedAudioUrlService: SignedAudioUrlService.withRequester(
            (_) async => throw StateError('No remote')));
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, f.handle);
    addTearDown(() async {
      await f.state.retireAccount();
      f.state.dispose();
      await engine.dispose();
      await clock.dispose();
    });
    startup?.bind(f.state);
    await f.queue(duplicates: duplicates);
    return f;
  }

  Future<void> queue({bool duplicates = true}) => state.playQueue([
        _track,
        if (duplicates) {..._track, 'title': 'Duplicate'},
        if (duplicates) {..._track, 'title': 'Sibling'},
      ]);
  Future<bool> activate() => state.activateSignedQueueTransport(() => true);
  int count(String method) => calls.where((c) => c.method == method).length;
  Future<MacosSignedQueueDeckA?> primary(int index,
          {bool Function()? selectionCurrent}) =>
      state.loadSignedQueuePrimary(state.snapshot.cues[index].queueItemId,
          routeCurrent: () => true,
          selectionCurrent: selectionCurrent ?? () => true);
  Future<MacosSignedQueueDeckB?> peer(int index) =>
      state.loadSignedQueuePeer(state.snapshot.cues[index].queueItemId,
          routeCurrent: () => true, selectionCurrent: () => true);
  Future<void> list() => state.returnToLegacyQueueBackend();
  Future<void> login(String id) => auth.saveTokens(
      accessToken: 'fixture.${base64Url.encode(utf8.encode(jsonEncode({
            'user_id': id
          })))}.fixture',
      refreshToken: 'fixture');

  _Fields sample(int generation, int assignment, bool playing,
          {bool peer = false}) =>
      {
        'token': token,
        'sourceId': source,
        'generation': generation,
        'outputEpoch': 1,
        'sourceRateHz': 48000,
        'sourceFrames': 48000,
        'sourceFrame': 0.0,
        'assignmentSequence': assignment,
        'traversalRevision': assignment,
        'structuralSequence': sequence,
        'renderedFrames': 0,
        'naturalEndCount': 0,
        'eof': false,
        'ready': true,
        'missingPcm': false,
        'inGesture': false,
        'playing': playing,
        'rendererPlaying': playing,
      };

  Future<_Fields> handle(MethodCall method) async {
    final call = (
      method: method.method,
      fields: Map<String, Object?>.from(method.arguments as Map)
    );
    final fields = call.fields;
    calls.add(call);
    if (call.method == 'prepare' || call.method.endsWith('Stage')) {
      tickets[fields['generation'] as int] = fields['playedTicket'] as String?;
    }
    if (call.method.startsWith('played')) {
      if (journal case final handler?) return await handler(call);
      return call.method == 'playedRead'
          ? _page(fields['token'] as String,
              finished: closed.contains(fields['token']),
              status: 'unavailable',
              reason: 'symbols_unavailable')
          : {
              'schema': 1,
              'token': fields['token'],
              'acknowledgedThrough': 0,
              'finalAcknowledged': true
            };
    }
    if (await transportHook?.call(call) case final reply?) return reply;
    final ids = {'token': token, ...fields}..remove('playedTicket');
    switch (call.method) {
      case 'prepare':
        primaryGeneration = initialGeneration = fields['generation'] as int;
        primaryAssignment = 1;
        sequence = 2;
        primaryPlaying = false;
        peerTombstone = peerAssignment = 0;
        return {
          'token': token,
          'sourceId': source,
          'generation': initialGeneration,
          'sourceFrames': 48000,
          'sourceRateHz': 48000,
        };
      case 'activate':
        return {
          ...sample(initialGeneration, 1, false),
          'acceptedSourceFrame': fields['sourceFrame']
        };
      case 'snapshot':
        return sample(initialGeneration, 1, primaryPlaying);
      case 'play':
      case 'primaryPlay':
      case 'primaryPause':
        sequence++;
        primaryPlaying = call.method != 'primaryPause';
        return sample(primaryGeneration, primaryAssignment, primaryPlaying);
      case 'park':
        return {'token': token};
      case 'close':
        closed.add(token);
        return {'token': token, 'drained': true};
      case 'primaryAvailability':
      case 'deckBAvailability':
        return {...ids, 'status': 'available'};
      case 'primaryVacancy':
        return {
          ...ids,
          'status': 'vacant',
          'vacantContinue': true,
          'vacancyAcceptedGeneration': peerTombstone,
          'vacancyCallbackGeneration': peerTombstone
        };
      case 'primaryStage':
      case 'deckBStage':
        if (call.method == 'deckBStage') peerAssignment = 0;
        return {...ids, 'status': 'staged'};
      case 'primaryCommit':
        primaryGeneration = fields['generation'] as int;
        primaryAssignment = (sequence += 2);
        primaryPlaying = false;
        return {...ids, 'status': 'submitted', 'sequence': primaryAssignment};
      case 'primaryObserve':
        if (fields['generation'] == primaryGeneration) {
          return {
            ...ids,
            ...sample(primaryGeneration, primaryAssignment, false),
            'status': 'ready',
            'sequence': primaryAssignment,
            'outgoingDrained': true
          };
        }
        return {
          ...ids,
          'status': 'primed',
          'sourceFrames': 48000,
          'sourceRateHz': 48000
        };
      case 'deckBCommit':
        peerGeneration = fields['generation'] as int;
        peerAssignment = ++sequence;
        peerPlaying = false;
        return {...ids, 'status': 'submitted', 'sequence': peerAssignment};
      case 'deckBPlay':
      case 'deckBPause':
        peerPlaying = call.method == 'deckBPlay';
        sequence++;
        return {
          ...ids,
          ...sample(fields['generation'] as int, peerAssignment, peerPlaying),
          'status': 'submitted',
          'sequence': sequence,
        };
      case 'mixerState':
        return {
          'token': token,
          'status': 'ready',
          'outputEpoch': 1,
          'slotA': {'sourceId': source, 'generation': primaryGeneration},
          'slotB': {'sourceId': source, 'generation': peerGeneration},
        };
      case 'mixerSubmit':
        return {
          'token': token,
          'status': 'submitted',
          'outputEpoch': 1,
          'sequence': ++sequence
        };
      case 'mixerObserve':
        return {
          'token': token,
          'status': 'applied',
          'outputEpoch': 1,
          'sequence': sequence,
          'structuralSequence': sequence
        };
      case 'deckBDetach':
        sequence++;
        peerTombstone = fields['generation'] as int;
        return {
          ...ids,
          'status': 'drained',
          'sequence': sequence,
          'structuralSequence': sequence,
          'workerDrained': true
        };
      case 'deckBObserve':
        if (peerAssignment > 0) {
          return {
            ...ids,
            ...sample(fields['generation'] as int, peerAssignment, peerPlaying),
            'status': 'cursor'
          };
        }
        return {
          ...ids,
          'status': 'primed',
          'sourceFrames': 48000,
          'sourceRateHz': 48000
        };
    }
    throw MissingPluginException(call.method);
  }
}

_Fields _page(String token,
        {int? epoch,
        int acked = 0,
        bool finished = false,
        bool more = false,
        String status = 'available',
        String? reason,
        List<_Fields> receipts = const []}) =>
    {
      'schema': 1,
      'token': token,
      'status': status,
      'finished': finished,
      'hasMore': more,
      'acknowledgedThrough': acked,
      'deliveredThrough': acked + receipts.length,
      'receipts': receipts,
      if (epoch != null) 'outputEpoch': epoch,
      if (reason != null) 'reason': reason,
    };

Uint8List _wav() {
  final data = ByteData(44 + 48000 * 4);
  final bytes = data.buffer.asUint8List();
  void text(int offset, String text) =>
      bytes.setRange(offset, offset + text.length, text.codeUnits);
  void u16(int offset, int value) =>
      data.setUint16(offset, value, Endian.little);
  void u32(int offset, int value) =>
      data.setUint32(offset, value, Endian.little);
  text(0, 'RIFF');
  u32(4, bytes.length - 8);
  text(8, 'WAVE');
  text(12, 'fmt ');
  u32(16, 16);
  u16(20, 1);
  u16(22, 2);
  u32(24, 48000);
  u32(28, 192000);
  u16(32, 4);
  u16(34, 16);
  text(36, 'data');
  u32(40, bytes.length - 44);
  for (var frame = 0; frame < 48000; frame++) {
    data.setInt16(44 + 4 * frame, 4200 + frame * 29 % 4093, Endian.little);
    data.setInt16(46 + 4 * frame, -5300 + frame * 67 % 4093, Endian.little);
  }
  return bytes;
}

class _CredentialMemory implements TokenStorageBackend {
  String? _access, _refresh;
  @override
  Future<void> saveTokens(
      {required String accessToken, required String refreshToken}) async {
    _access = accessToken;
    _refresh = refreshToken;
  }

  @override
  Future<void> clearTokens() async {
    _access = _refresh = null;
  }

  @override
  Future<String?> getAccessToken() async => _access;

  @override
  Future<String?> getRefreshToken() async => _refresh;
  @override
  Future<bool> hasTokens() async => _access != null && _refresh != null;
  @override
  Future<bool> isBiometricUnlockEnabled() async => false;
  @override
  Future<void> setBiometricUnlockEnabled(bool enabled) async {}
}
