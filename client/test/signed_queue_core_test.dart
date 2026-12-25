import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, pi;
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:cached_network_image/cached_network_image.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken, InterceptorsWrapper, Dio;
import 'package:dio/io.dart' show IOHttpClientAdapter;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_riverpod/flutter_riverpod.dart' as riverpod;
import 'package:open_music_player/app/router.dart';
import 'package:open_music_player/app/desktop_theme.dart';
import 'package:open_music_player/app/theme.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_context.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/queue_continuation.dart'
    show defaultQueueContinuationBatchSize;
import 'package:open_music_player/core/audio/queue_ordering.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/queue_timeline_controller.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/audio/similar_track_radio_continuation.dart';
import 'package:open_music_player/core/cache/playback_cache_entry.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/engine/engine_audio_source_resolver.dart';
import 'package:open_music_player/core/engine/macos_signed_queue_transport.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/timeline_model.dart';
import 'package:open_music_player/core/engine/voice_pool.dart';
import 'package:open_music_player/core/auth/auth_service.dart';
import 'package:open_music_player/core/auth/auth_state.dart';
import 'package:open_music_player/core/download/download_state.dart';
import 'package:open_music_player/core/download/download_service.dart'
    show DownloadService;
import 'package:open_music_player/core/storage/offline_database.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:open_music_player/core/network/connectivity_service.dart';
import 'package:open_music_player/core/providers/settings_provider.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/features/desktop/desktop_play_along_host.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_beats.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_dial.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_library.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_motion.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_view.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_visit.dart';
import 'package:open_music_player/features/desktop/desktop_transport.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_timing.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_waveform.dart';
import 'package:open_music_player/features/player/player_screen.dart';
import 'package:open_music_player/features/player/widgets/mini_player.dart';
import 'package:open_music_player/features/settings/settings_screen.dart';
import 'package:open_music_player/core/commands/app_command.dart';
import 'package:open_music_player/core/commands/command_registry.dart';
import 'package:open_music_player/core/commands/command_widgets.dart';
import 'package:open_music_player/models/queue_state.dart';
import 'package:open_music_player/models/track.dart' show QueueTrack;
import 'package:open_music_player/models/track_analysis.dart';
import 'package:open_music_player/providers/queue_provider.dart';
import 'package:open_music_player/shared/widgets/song_list_item.dart';
import 'package:open_music_player/shared/widgets/playback_resume_feedback.dart';
import 'package:open_music_player/shared/widgets/track_artwork.dart';
import 'package:open_music_player/shared/widgets/track_tile.dart';
import 'package:open_music_player/widgets/analysis_correction_sheet.dart';
import 'package:open_music_player/widgets/stacked_waveform_timeline.dart';
import 'package:open_music_player/widgets/timeline_waveform_painter.dart'
    show seratoWaveformColorForChannels;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens;
import 'flight_theme_typography_test.dart' show loadFlightFonts;
import 'hotate_playlist_detail_header_test.dart' show PlaylistFixtureHttp;
import 'support/fake_playback_cache_store.dart';
import 'support/fake_offline_download_store.dart';
import 'support/fake_voice.dart';
import 'support/mock_dio_client.dart' show mockQueueDio;
import 'support/radio_request_fixture.dart';
import 'support/signed_queue_build.dart';
import 'support/signed_queue_legacy_prepare_replay.dart';
import 'support/signed_queue_pair_runner_replies.dart';
import 'support/signed_queue_runner_replies.dart';

part 'signed_queue_pair_cases.dart';
part 'signed_queue_pfl_cases.dart';
part 'signed_queue_flx4_route_case.dart';
part 'signed_queue_hot_cue_route_case.dart';
part 'signed_queue_manual_loop_route_case.dart';
part 'signed_queue_transport_cue_route_case.dart';
part 'signed_queue_playlist_journey_case.dart';
part 'signed_queue_cached_mp3_cases.dart';
part 'desktop_queue_dj_match_bpm_cases.dart';
part 'signed_queue_cold_mp3_cases.dart';
part 'signed_queue_transient_start_cases.dart';
part 'signed_queue_playlist_availability_cases.dart';
part 'signed_queue_played_panel_cases.dart';
part 'signed_queue_route_cases.dart';
part 'signed_queue_qualified_stem_cases.dart';
part 'signed_queue_qualified_return_cases.dart';
part 'signed_queue_dj_artwork_cases.dart';
part 'signed_queue_dry_eq_cases.dart';
part 'signed_queue_filter_cases.dart';
part 'signed_queue_channel_fader_cases.dart';
part 'signed_queue_library_route_cases.dart';
part 'desktop_queue_dj_recommendation_cases.dart';
part 'signed_queue_library_contact_cases.dart';
part 'signed_queue_manual_replace_route_cases.dart';
part 'signed_queue_manual_occupied_a_cases.dart';
part 'signed_queue_gain_cases.dart';
part 'desktop_queue_dj_waveform_route_cases.dart';
part 'desktop_queue_dj_beat_route_cases.dart';
part 'desktop_queue_dj_live_deck_cases.dart';
part 'desktop_queue_dj_retirement_contact_cases.dart';
part 'signed_queue_straight_play_cases.dart';
part 'signed_queue_mix_in_cases.dart';
part 'signed_queue_rotated_continue_cases.dart';

const _enabled = signedQueueInBuild;
const _channel = MethodChannel('soundq/signed_queue_transport');

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  _straightPlayCases(binding);
  _mixInCases(binding);

  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  test('unavailable profile uses ordinary Queue and sends no signed calls',
      () async {
    if (_enabled) debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(macosSignedQueueEnabled, false);
    final f = await _Fixture.create(binding);
    expect(f.state.signedQueueTransportAvailable, false);
    expect(await f.state.activateSignedQueueTransport(() => true), false);
    await f.appendDuplicates();
    await f.state.skipToNext();
    expect(f.state.currentIndex, 1);
    expect(f.state.isPlaying, true);
    expect(f.wire.calls, isEmpty);
  });

  _routeCases(binding);
  if (const bool.fromEnvironment('SOUNDQ_STEM_REPLAY')) {
    _qualifiedStemCases(binding);
    _qualifiedReturnCases(binding);
  }
  _djArtworkCases(binding);
  _transientStartCases(binding);
  _playlistAvailabilityCases(binding);
  _libraryRouteCases(binding);
  _recommendationCases(binding);
  _libraryContactCases(binding);
  _manualReplaceRouteCases(binding);
  _manualOccupiedACases(binding);
  _waveformRouteCases(binding);
  _liveWaveAndTempoRouteCase(binding);
  _beatRouteCases(binding);
  if (!_enabled) return;
  _retirementContactCases(binding);
  _flx4RouteCase(binding);
  _hotCueRouteCase(binding);
  _manualLoopRouteCase(binding);
  _transportCueRouteCase(binding);
  _rotatedContinueCases(binding);
  _pairCases(binding);
  _pflCases(binding);
  _playlistJourneyCase(binding);
  _cachedMp3Cases(binding);
  _coldMp3Cases(binding);
  _cachedReplacementLaneCases(binding);
  _stripReplacementCase(binding);
  _stripReplacementCase(binding, fader: true);

  test('ordinary Play waiting at entry cannot park a newer signed adoption',
      () async {
    final f = await _Fixture.create(binding);
    await f.seedRecordedGeneration();
    final oldPlay = f.state.play();
    final adoption = f.state.activateSignedQueueTransport(() => true);
    await oldPlay;
    expect(await adoption, isTrue);
    expect(f.state.signedQueueDeckHostReady, isTrue);
    expect(f.wire.calls.where((m) => m == 'park' || m == 'close'), isEmpty);
    expect(f.plays, [(source: f.old.uri, at: 0)]);
  });

  test('incumbent retirement refusal closes the candidate and restores Queue',
      () async {
    final f = await _Fixture.create(binding);
    await f.appendDuplicates();
    final before = f.state.snapshot;
    f.wire.refuseActivation = true;
    await expectLater(
        f.activate(),
        throwsA(isA<PlatformException>()
            .having((e) => e.code, 'code', 'activation_refused')));

    expect(f.wire.calls.where((m) => m == 'activate'), hasLength(1));
    expect(f.wire.calls.where((m) => m == 'close'), hasLength(1));
    expect(f.wire.calls, isNot(contains('play')));
    expect(f.state.signedQueueDeckHostReady, false);
    expect(f.state.snapshot.currentCueId, before.currentCueId);
    expect(f.state.snapshot.cues.map((cue) => cue.queueItemId),
        before.cues.map((cue) => cue.queueItemId));
    expect(f.state.isPlaying, true);
    expect(f.plays, List.filled(2, (source: f.old.uri, at: 0)));
  });

  test(
      'ordinary voice drains before Runner activation and clicked duplicate waits for exact close',
      () async {
    final f = await _Fixture.create(binding);
    await f.appendDuplicates();
    final activation = Completer<void>();
    f.wire.activation = activation;
    final activating = f.activate();
    try {
      await f.wire.activationEntered.future;
      expect(f.voices.where((voice) => voice.isPlaying || voice.isLoaded),
          isEmpty);
      expect(f.state.signedQueueDeckHostReady, false);
      expect(f.wire.calls.where((m) => m == 'play'), isEmpty);
    } finally {
      activation.complete();
    }
    expect(await activating, true);
    await f.appendDuplicatesBeforeAdoptionCheck();
    final deck = await f.loadClicked();
    expect(f.state.currentIndex, 0);
    expect(deck.playing, false);
    expect(deck.positionMs, 0);
    await f.playDeck(deck);

    final target = f.state.snapshot.cues[1];
    final sibling = f.state.snapshot.cues[2];
    expect(target.trackId, sibling.trackId);
    expect(target.queueItemId, isNot(sibling.queueItemId));
    expect(deck.queueItemId, target.queueItemId);
    final close = Completer<void>();
    f.wire.close = close;
    final returning =
        f.state.continueQueueFromDj(deck, routeCurrent: () => true);
    try {
      await f.wire.closeEntered.future;
      expect(f.state.currentIndex, 0);
      expect(f.plays, [(source: f.old.uri, at: 0)]);
      expect(f.wire.calls.where((c) => c == 'park' || c == 'close'), isEmpty);
    } finally {
      close.complete();
    }
    expect(await returning, true);
    expect(f.state.currentIndex, 1);
    expect(f.state.snapshot.currentCueId, target.cueId);
    expect(f.state.position.inMilliseconds, 43);
    expect(f.state.timelinePositionMs, 2043);
    expect(f.state.duration.inMilliseconds, 6000);
    expect(f.plays,
        [(source: f.old.uri, at: 0), (source: f.replacement.uri, at: 43)]);
    expect(
        f.wire.calls.where((c) => c == 'primaryContinueVacant'), hasLength(1));
  });

  for (final (scenario, resumes) in [
    ('same returned block', true),
    ('advancing block spans the observation', true),
    ('older certified end', false),
    ('older source cursor', false),
    ('confused block length', false),
    ('deferred status with a drain', false),
    for (final field in [
      'outputEpoch',
      'structuralSequence',
      'vacancyCallbackGeneration',
      'vacancyAcceptedGeneration',
      'sourceId',
      'generation',
      'traversalRevision',
      'sourceRateHz',
    ])
      (field, false),
  ]) {
    test('vacant terminal parser: $scenario', () async {
      final f = await _Fixture.create(binding);
      await f.activateWithDuplicates();
      final deck = await f.loadClicked();
      await f.playDeck(deck);
      final target = f.state.snapshot.cues[1];
      final recorded =
          f.wire.data['stereo:30']['reply']['vacantTerminal'] as Map;
      final end = recorded['renderedFrames'] as int;
      final terminalFrame = recorded['slotA']['sourceFrame'] as double;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
          (call) async {
        final reply = (await f.wire.handle(call)) as Map<String, dynamic>;
        if (call.method == 'primarySnapshot') {
          // Move only the last observation inside/to the end of the captured
          // returned quantum. Success replays the untouched drain dictionary.
          switch (scenario) {
            case 'same returned block' || 'older certified end':
              reply['renderedFrames'] = end;
              reply['sourceFrame'] = terminalFrame;
            case 'advancing block spans the observation':
              reply['renderedFrames'] = end - 1;
              reply['sourceFrame'] = terminalFrame - 0.5;
          }
        } else if (call.method == 'primaryContinueVacant' && !resumes) {
          final terminal = reply['vacantTerminal'] as Map;
          final slot = terminal['slotA'] as Map;
          switch (scenario) {
            case 'older certified end':
              terminal['renderedFrames'] = end - 1;
              terminal['masterBlockFrames'] =
                  (terminal['masterBlockFrames'] as int) - 1;
            case 'deferred status with a drain':
              reply['status'] =
                  'deferred'; // A contradictory certificate cannot resume.
            case 'older source cursor':
              slot['sourceFrame'] = 1023.5; // Last observed cursor is 1024.
            case 'confused block length':
              terminal['masterBlockFrames'] =
                  (terminal['masterBlockFrames'] as int) + 1;
            default:
              final fields = terminal.containsKey(scenario) ? terminal : slot;
              fields[scenario] = (fields[scenario] as int) + 1;
          }
        }
        return reply;
      });

      expect(await deck.refresh(), true);
      if (scenario == 'same returned block') expect(deck.positionMs, 43);
      final resumed =
          await f.state.continueQueueFromDj(deck, routeCurrent: () => true);
      expect(f.wire.calls.where((m) => m == 'primaryContinueVacant'),
          hasLength(1));
      expect(f.wire.calls.where((m) => m == 'close' || m == 'park'), isEmpty);
      expect(f.state.signedQueueTransportInUse, false);
      expect(resumed, resumes, reason: scenario);
      if (resumes) {
        expect(f.state.snapshot.currentCueId, target.cueId);
        expect(f.state.position.inMilliseconds, 43);
        expect(f.plays, [
          (source: f.old.uri, at: 0),
          (source: f.replacement.uri, at: 43),
        ]);
      } else {
        expect(f.state.currentIndex, 0);
        expect(f.state.isPlaying, false);
        expect(f.plays, [(source: f.old.uri, at: 0)]);
      }
    });
  }

  for (final exit in ['Stop', 'Close']) {
    test('explicit $exit can drain a deferred vacant Continue', () async {
      final f = await _Fixture.create(binding);
      await f.activateWithDuplicates();
      final deck = await f.loadClicked();
      await f.playDeck(deck);
      f.wire.terminalMode = 'deferred';
      final hold = f.wire.close = Completer<void>();
      final returning =
          f.state.continueQueueFromDj(deck, routeCurrent: () => true);
      try {
        await f.wire.closeEntered.future;
        expect(await deck.refresh(), false,
            reason: 'typed reservation owns input');
      } finally {
        hold.complete();
      }
      expect(await returning, false);
      expect(await deck.refresh(), true, reason: 'the exact A remains usable');
      expect(f.wire.calls.where((m) => m == 'park' || m == 'close'), isEmpty);
      if (exit == 'Stop') {
        await f.state.stop();
      } else {
        await f.state.returnToLegacyQueueBackend();
      }
      expect(f.wire.calls.where((m) => m == 'park' || m == 'close'),
          ['park', 'close']);
      expect(f.state.signedQueueTransportInUse, false);
      expect(f.plays, [(source: f.old.uri, at: 0)]);
    });
  }

  for (final mode in [
    'aba',
    'partial',
    'stale account',
    'replaced Queue',
    'route retired',
    'deferred malformed',
    'deferred foreign',
    'lost reply',
    'refused',
    'failed close'
  ]) {
    test(
        'held terminal $mode never resumes a retired or uncertified occurrence',
        () async {
      final f = await _Fixture.create(binding);
      await f.activateWithDuplicates();
      final deck = await f.loadClicked();
      await f.playDeck(deck);
      f.wire.terminalMode = mode;
      final close = Completer<void>();
      f.wire.close = close;
      var route = true;
      final returning =
          f.state.continueQueueFromDj(deck, routeCurrent: () => route);
      Future<void>? successor;
      try {
        await f.wire.closeEntered.future;
        expect(f.state.currentIndex, 0);
        expect(f.plays, hasLength(1));
        if (mode == 'stale account') successor = f.state.retireAccount();
        if (mode == 'replaced Queue') {
          successor = f.state.playQueue([
            {'id': 20, 'title': 'Successor', 'duration': 2}
          ]);
        }
        if (mode == 'route retired') route = false;
      } finally {
        close.complete();
      }
      if (mode == 'failed close') {
        await expectLater(
            returning,
            throwsA(isA<PlatformException>()
                .having((e) => e.code, 'code', 'close_failed')));
        expect(f.state.signedQueueTransportInUse, true);
        final result = await f.cache.clear();
        expect(result.deferredFiles, 1);
        expect(f.replacement.existsSync(), true);
        expect(f.plays, hasLength(1));
        f.wire.terminalMode = '';
        await f.state.returnToLegacyQueueBackend();
        expect(f.replacement.existsSync(), false);
        expect(f.state.signedQueueTransportInUse, false);
      } else {
        expect(await returning, false);
      }
      if (const {
        'deferred malformed',
        'deferred foreign',
        'lost reply',
        'refused'
      }.contains(mode)) {
        expect(f.wire.calls.where((m) => m == 'close'), hasLength(1),
            reason: 'uncertified cleanup only');
        expect(f.state.signedQueueTransportInUse, false);
      }
      await successor;
      if (mode == 'replaced Queue') {
        expect(f.state.currentItem?.id, '20');
        expect(
            f.plays, [(source: f.old.uri, at: 0), (source: f.old.uri, at: 0)]);
      } else {
        expect(f.plays, [(source: f.old.uri, at: 0)]);
        expect(f.state.currentIndex, mode == 'stale account' ? null : 0);
      }
      expect(f.wire.calls.where((c) => c == 'primaryContinueVacant'),
          hasLength(1));
    });
  }

  test(
      'coarse placement rejects before Stage and leaves signed incumbent usable',
      () async {
    final f = await _Fixture.create(binding);
    await f.activateWithDuplicates(precise: false);
    final cue = f.state.snapshot.cues[1];
    expect(cue.sourceDuration.inMilliseconds, 6000);
    expect(
        await f.state.loadSignedQueuePrimary(cue.queueItemId,
            routeCurrent: () => true, selectionCurrent: () => true),
        isNull);
    expect(f.wire.calls.where((m) => m == 'primaryVacancy'), isNotEmpty);
    expect(f.wire.calls.where((m) => m == 'primaryStage'), isEmpty);
    expect(f.state.signedQueueDeckHostReady, true);
    expect(f.state.currentIndex, 0);
  });

  test('another track cannot lend its exact pathname to signed Queue',
      () async {
    final f = await _Fixture.create(binding);
    await f.store.deleteEntry(19);
    await f.store.upsertEntry(f.entry(f.old, trackId: 20));
    expect(await f.state.activateSignedQueueTransport(() => true), false);
    expect(f.wire.calls, isEmpty);
    expect(f.state.isPlaying, true);
    expect(f.plays, hasLength(1));
  });
}

final class _Paths implements LocalAudioArtifactResolver {
  _Paths(this.path, this.fallback);
  String path, fallback;
  final overrides = <int, String?>{};
  @override
  Future<String?> localAudioPath(int trackId) async =>
      overrides.containsKey(trackId)
          ? overrides[trackId]
          : (trackId == 19 ? path : fallback);
}

typedef _Played = ({Uri source, int? at});

final class _Voice extends FakeVoice {
  _Voice(this.plays, [this.beforeLoad, this.beforeVolume])
      : super('queue-fixture');
  final List<_Played> plays;
  final Future<void> Function(Uri, int)? beforeLoad;
  final Future<void> Function()? beforeVolume;
  final unloaded = <Uri>[];
  late Uri source;
  @override
  Future<void> setVolume(double linearGain) async {
    await beforeVolume?.call();
    await super.setVolume(linearGain);
  }

  @override
  Future<void> load(Uri uri, {int initialLocalPositionMs = 0}) async {
    if (beforeLoad case final observe?) {
      await observe(uri, initialLocalPositionMs);
    }
    if (uri.isScheme('file') && !File.fromUri(uri).existsSync()) {
      throw StateError('Missing assigned bytes');
    }
    source = uri;
    await super.load(uri, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> release() async {
    final wasLoaded = isLoaded;
    await super.release();
    if (wasLoaded) unloaded.add(source);
  }

  @override
  Future<void> play() async {
    plays.add((source: source, at: currentLocalPositionMs));
    await super.play();
  }
}

// Keep the real VoicePool and its runtime/status streams. Delay only the
// return of the requested legacy Load ACK to PlaybackEngine.
final class _FixtureVoicePool extends VoicePool {
  _FixtureVoicePool(
      {required super.clock, required super.voiceFactory, super.resolver});
  _Hold? loadAck;
  void Function(int, Future<void>)? observePositioning;
  Future<void> Function()? afterRenewalPublished;

  @override
  Future<bool> prepareSourceRenewal(TimelineModel model, int positionMs,
      {required String cueId,
      required bool Function() commit,
      bool Function()? canLoad,
      Set<String>? authoredRenewalCueIds}) async {
    final accepted = await super.prepareSourceRenewal(model, positionMs,
        cueId: cueId,
        commit: commit,
        canLoad: canLoad,
        authoredRenewalCueIds: authoredRenewalCueIds);
    if (accepted) await afterRenewalPublished?.call();
    return accepted;
  }

  @override
  Future<void> syncAt(int globalMs,
      {bool forceSeek = false, bool clockDriven = false}) {
    final settled =
        super.syncAt(globalMs, forceSeek: forceSeek, clockDriven: clockDriven);
    if (forceSeek && clockDriven) observePositioning?.call(globalMs, settled);
    return settled;
  }

  @override
  Future<void> loadMix(TimelineModel model,
      {bool preserveActivePlayback = false}) async {
    final hold = loadAck;
    loadAck = null;
    await super.loadMix(model, preserveActivePlayback: preserveActivePlayback);
    if (hold != null) {
      hold.entered.complete();
      await hold.release.future;
    }
  }
}

final class _FixtureClock extends DefaultTimelineClock {
  _FixtureClock({required super.now})
      : super(uiTickInterval: const Duration(hours: 1));
  _Hold? seekAck;

  @override
  Future<void> seek(int globalMs) async {
    final hold = seekAck;
    seekAck = null;
    await super.seek(globalMs);
    if (hold != null) {
      hold.entered.complete();
      await hold.release.future;
    }
  }
}

void _cachedReplacementLaneCases(TestWidgetsFlutterBinding binding) {
  for (final signed in [false, true]) {
    test(
        'queued cached replacement rechecks before ${signed ? 'signed Activate' : 'legacy seek'} settles',
        () async {
      final f = await _Fixture.create(binding, startPlaying: false);
      final clock = _FixtureClock(now: () => DateTime.utc(2026));
      final loads = <_Played>[], plays = <_Played>[];
      final engine = PlaybackEngine.withClock(
          clock: clock,
          voiceFactory: () => _Voice(plays,
              (source, at) async => loads.add((source: source, at: at)), null));
      final controller = QueueTimelineController(engine);
      addTearDown(() async {
        await controller.dispose();
        await clock.dispose();
      });
      final incumbent = MediaItem(
          id: '19',
          title: 'Signed WAV incumbent',
          duration: const Duration(seconds: 2),
          extras: {'localPath': f.old.path});
      await controller.setDefaultCrossfadeMs(0);
      expect(await controller.setQueue([incumbent]), isTrue);
      await controller.play();
      expect(plays, [(source: f.old.uri, at: 0)]);

      // Isolate candidate eviction from the incumbent's own cache and lease.
      final bytes = File('test/fixtures/queue-cache-b.mp3').readAsBytesSync();
      final cacheDir = await f.old.parent.createTemp('replacement-');
      final store = FakePlaybackCacheStore();
      final cache = PlaybackCacheManager(
          store: store,
          cacheDirectoryProvider: () async => cacheDir.path,
          downloader: (_, path, {cancelToken, onProgress}) async =>
              File(path).writeAsBytes(bytes));
      final storage = SecureStorage(tokenStorage: MemoryTokens());
      await storage.saveTokens(accessToken: 'cache-fixture', refreshToken: 'r');
      final signer = SignedAudioUrlService(ApiClient(
          storage: storage,
          dio: mockQueueDio((request) async {
            expectSync(request.url.path, '/api/v1/playback/urls');
            expectSync(
                request.headers['authorization'], 'Bearer cache-fixture');
            return http.Response(
                jsonEncode({
                  'urls': [
                    {
                      'trackId': 27,
                      'url': 'https://objects.invalid/27.mp3?fixture=1',
                      'expiresAt': DateTime.now()
                          .add(const Duration(minutes: 5))
                          .toIso8601String(),
                      'contentType': 'audio/mpeg',
                      'sizeBytes': bytes.length,
                      'etag': md5.convert(bytes).toString(),
                    }
                  ]
                }),
                200);
          })));
      Future<MediaItem> issueCandidate() async {
        final descriptor = await signer.requireDescriptor(27);
        await cache.warm(27, descriptor);
        final row = (await cache.lookupQueueMp3(27, descriptor))!;
        final item = MediaItem(
            id: '27',
            title: 'Cached candidate',
            duration: const Duration(seconds: 2),
            extras: {'localPath': row.path});
        bindCachedQueueMp3(item, descriptor, row);
        expect(issuedCachedQueueMp3Source(item)?.localReadCurrent, isTrue);
        return item;
      }

      final stale = await issueCandidate();
      final oldGrant = issuedCachedQueueMp3Source(stale)!;
      final incumbentQueue = controller.queue;
      final incumbentModel = engine.model;
      final transport = MacosSignedQueueTransport(f.cache);
      Future<bool> activate() => controller.trySelectSignedQueueBackend(
          prepare: (clip, current) =>
              transport.prepare(clip, incumbent, current),
          ownerCurrent: () => true,
          transportCurrent: () => true);
      final seek = _Hold('seek', null);
      Future<bool>? activation;
      Future<void>? seeking;
      if (signed) {
        for (var i = 0; i < 4; i++) {
          await expectLater(activate(), throwsA(isA<PlatformException>()));
        }
        f.wire.calls.clear();
        f.wire.activation = Completer<void>();
        activation = activate();
        await f.wire.activationEntered.future;
        expect(f.wire.calls, ['prepare', 'activate']);
        expect(engine.hasSignedQueueLease, isTrue);
      } else {
        clock.seekAck = seek;
        seeking = controller.seek(const Duration(milliseconds: 250));
        await seek.entered.future;
      }
      final replacing =
          expectLater(controller.setQueue([stale]), throwsStateError);
      try {
        await cache.clear();
        expect(oldGrant.authorizationCurrent, isTrue);
        expect(oldGrant.localReadCurrent, isFalse);
      } finally {
        f.wire.activation?.complete();
        seek.release.complete();
      }
      final signedAccepted = await activation;
      await seeking;
      await replacing;
      expect(
          f.wire.calls.where((method) => method == 'park' || method == 'close'),
          isEmpty,
          reason: 'a retired replacement may not revoke signed custody');
      if (signed) expect(signedAccepted, isTrue);
      expect(engine.hasSignedQueueLease, signed);
      expect(engine.isPlaying, isTrue);
      expect(controller.queue, same(incumbentQueue));
      expect(engine.model, same(incumbentModel));
      expect(controller.timelinePositionMs, signed ? 0 : 250);
      expect(loads.map((load) => load.source),
          isNot(contains(Uri.file(oldGrant.path))));

      final fresh = await issueCandidate();
      expect(oldGrant.localReadCurrent, isFalse);
      expect(await controller.setQueue([fresh]), isTrue);
      if (signed) {
        expect(
            f.wire.calls
                .where((method) => method == 'park' || method == 'close'),
            ['park', 'close']);
      }
      await controller.play();
      expect(controller.currentMediaItem, same(fresh));
      expect(plays.last, (source: Uri.file(localArtifactPath(fresh)!), at: 0));
    }, skip: signed && !_enabled);
  }
}

final class _FixturePlaybackState extends PlaybackState {
  _FixturePlaybackState(super.engine,
      {super.cacheManager,
      super.localResolver,
      super.persistence,
      super.signedQueuePlayedAuth,
      super.accountIdProvider,
      super.radioContinuationSource,
      super.continuationBatchSize,
      required super.signedAudioUrlService});

  void Function(Object?)? settlePlay;

  @override
  Future<void> play() async {
    final settle = settlePlay;
    Object? failure;
    try {
      await super.play();
    } catch (error) {
      failure = error;
      rethrow;
    } finally {
      settle?.call(failure);
    }
  }
}

final class _Fixture {
  _Fixture(
      this.state,
      this.cache,
      this.store,
      this.paths,
      this.wire,
      this.old,
      this.replacement,
      this.voices,
      this.plays,
      this.pool,
      this.clock,
      this.engine);
  final _FixturePlaybackState state;
  final PlaybackEngine engine;
  final PlaybackCacheManager cache;
  final FakePlaybackCacheStore store;
  final _Paths paths;
  final _Wire wire;
  final File old, replacement;
  final _FixtureVoicePool pool;
  final _FixtureClock clock;
  final List<_Voice> voices;
  final List<_Played> plays;
  static const oldTrack = {
    'id': 19,
    'title': 'Old',
    'duration': 2,
  };

  static Future<_Fixture> create(TestWidgetsFlutterBinding binding,
      {QueuePersistenceStore? persistence,
      SecureStorage? playedAuth,
      double? djSourceBpm,
      LocalAudioArtifactResolver? explicitDownloads,
      bool startPlaying = true,
      RadioRequestFixture? radio,
      SignedAudioUrlService? signedUrls,
      AudioArtifactDownloader? downloader,
      Future<void> Function(Uri, int)? beforeLoad,
      Future<void> Function()? beforeVolume,
      Set<int> restoreFromRemote = const {},
      bool pinOrdinaryCache = false,
      int maxCacheBytes = defaultPlaybackCacheMaxBytes,
      FakePlaybackCacheStore? cacheStore,
      DateTime Function()? now}) async {
    final root = await Directory.systemTemp.createTemp('signed-queue-core-');
    addTearDown(() => root.delete(recursive: true));
    final path = await root.resolveSymbolicLinks();
    final old = File('$path/old.wav'),
        replacement = File('$path/replacement.wav');
    await old.writeAsBytes(_wave(96000, 48000, 4200, -5300, 29, 67,
        '0242dbe14ef7556299f01af4db44cdacaeb572a2ef55d31e76c603daf7d751ce'));
    await replacement.writeAsBytes(_wave(144000, 24000, 1900, -2100, 19, 43,
        '9940079e95381dde88dac70f4259279d698103f028bb9cbdf4d7ab9c49853b28'));
    final wire = _Wire();
    binding.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, wire.handle);
    final store = cacheStore ?? FakePlaybackCacheStore();
    final cache = PlaybackCacheManager(
        store: store,
        explicitDownloads: explicitDownloads,
        maxBytes: maxCacheBytes,
        cacheDirectoryProvider: () async => path,
        // Keep Radio on the signed URL path at the Voice boundary: speculative
        // cache warming cannot open network or claim a real audio artifact.
        downloader: downloader ??
            (radio == null
                ? null
                : (_, __, {cancelToken, onProgress}) async => throw StateError(
                    'No cache download in the Radio journey')));
    final paths = _Paths(old.path, old.path);
    for (final id in restoreFromRemote) {
      paths.overrides[id] = null;
    }
    final plays = <_Played>[], voices = <_Voice>[];
    final clock = _FixtureClock(now: now ?? () => DateTime.utc(2026));
    final pool = _FixtureVoicePool(
        clock: clock,
        resolver: DirectEngineAudioSourceResolver(
            acquireLocal:
                radio != null || pinOrdinaryCache ? cache.acquirePath : null),
        voiceFactory: () {
          final voice = _Voice(plays, beforeLoad, beforeVolume);
          voices.add(voice);
          return voice;
        });
    final engine = PlaybackEngine(clock: clock, voicePool: pool);
    final state = _FixturePlaybackState(engine,
        cacheManager: cache,
        localResolver: paths,
        persistence: persistence,
        signedQueuePlayedAuth: playedAuth,
        accountIdProvider: radio == null ? null : () async => 'same-account',
        radioContinuationSource: radio == null
            ? null
            : SimilarTrackRadioContinuationSource(radio.api),
        continuationBatchSize:
            radio == null ? defaultQueueContinuationBatchSize : 2,
        signedAudioUrlService: signedUrls ??
            (radio == null
                ? SignedAudioUrlService.withRequester(
                    (_) async => throw StateError('No remote requests'))
                : SignedAudioUrlService(radio.api)));
    final f = _Fixture(state, cache, store, paths, wire, old, replacement,
        voices, plays, pool, clock, engine);
    addTearDown(() async {
      wire.terminalMode = '';
      await state.retireAccount();
      state.dispose();
      await engine.dispose();
      await clock.dispose();
    });
    await store.upsertEntry(f.entry(old));
    await state.restore();
    if (startPlaying) {
      await state.playQueue([
        {
          ...oldTrack,
          if (playedAuth != null) 'artist': 'Nacre',
          if (djSourceBpm != null) ...{
            'analysis_status': 'complete',
            'analysis_summary': {
              'bpm': {'value': djSourceBpm}
            },
          },
        },
      ]);
      expect(state.isPlaying, true);
    }
    return f;
  }

  PlaybackCacheEntry entry(File file, {int trackId = 19}) => PlaybackCacheEntry(
      trackId: trackId,
      localPath: file.path,
      fileSizeBytes: file.lengthSync(),
      lastAccessedAt: DateTime.utc(2026));

  Future<void> appendDuplicates({bool precise = true}) async {
    if (!precise) {
      await replacement.writeAsBytes(_wave(146219, 24000, 1900, -2100, 19, 43,
          'af6e9dd6dc20bf3c4cbd6a980bdd107333d2136e3f56e09a716588a9e02d559a'));
    }
    paths.path = replacement.path;
    final track = {
      'id': 19,
      'title': 'Clicked',
      'duration': 6,
      if (!precise) 'duration_ms': 6092, // Catalog hint is not a source grant.
    };
    await state.enqueue(track);
    await state.enqueue({...track, 'title': 'Sibling'});
    expect(state.snapshot.cues, hasLength(3));
  }

  Future<void> seedRecordedGeneration() async {
    // Real Prepare transactions consume generations 1–4 through a definitive
    // unadmitted refusal, matching the sealed specimen's literal generation 5.
    for (var i = 0; i < 4; i++) {
      await expectLater(
          state.activateSignedQueueTransport(() => true),
          throwsA(isA<PlatformException>()
              .having((e) => e.code, 'code', 'unavailable')));
      expect(state.isPlaying, true);
    }
  }

  Future<bool> activate() async {
    await seedRecordedGeneration();
    return state.activateSignedQueueTransport(() => true);
  }

  Future<void> activateWithDuplicates({bool precise = true}) async {
    await appendDuplicates(precise: precise);
    expect(await activate(), true);
    await appendDuplicatesBeforeAdoptionCheck();
  }

  Future<void> appendDuplicatesBeforeAdoptionCheck() =>
      store.upsertEntry(entry(replacement));

  Future<MacosSignedQueueDeckA> loadClicked() async {
    final target = state.snapshot.cues[1];
    final deck = await state.loadSignedQueuePrimary(target.queueItemId,
        routeCurrent: () => true, selectionCurrent: () => true);
    expect(deck, isNotNull);
    return deck!;
  }

  Future<void> playDeck(MacosSignedQueueDeckA deck) async {
    expect(await deck.setPlaying(true), true);
    expect(await deck.setPlaying(false), true);
    expect(await deck.setPlaying(true), true);
    expect(await deck.refresh(), true);
    expect(deck.positionMs, 42);
  }
}

// Nearly every case writes the same few files. Build and check each one once.
// Return a copy: some cases flip a byte to make a different recording.
final _waves = <String, Uint8List>{};
Uint8List _wave(
        int frames, int rate, int lb, int rb, int lw, int rw, String digest) =>
    Uint8List.fromList(
        _waves[digest] ??= _buildWave(frames, rate, lb, rb, lw, rw, digest));

Uint8List _buildWave(
    int frames, int rate, int lb, int rb, int lw, int rw, String digest) {
  final data = ByteData(44 + frames * 4);
  final bytes = data.buffer.asUint8List();
  void text(int at, String value) =>
      bytes.setRange(at, at + value.length, value.codeUnits);
  void short(int at, int value) => data.setInt16(at, value, Endian.little);
  void word(int at, int value) => data.setUint32(at, value, Endian.little);
  text(0, 'RIFF');
  word(4, bytes.length - 8);
  text(8, 'WAVEfmt ');
  word(16, 16);
  short(20, 1);
  short(22, 2);
  word(24, rate);
  word(28, rate * 4);
  short(32, 4);
  short(34, 16);
  text(36, 'data');
  word(40, frames * 4);
  for (var i = 0; i < frames; i++) {
    short(44 + 4 * i, lb + i * lw % 4093);
    short(46 + 4 * i, rb + i * rw % 4093);
  }
  expect(sha256.convert(bytes).toString(), digest);
  return bytes;
}

// The captured Runner replies use earlier fractional-duration WAVs. Whole-
// second fixture WAVs have the same sample rates and preserve every tested
// in-range cursor; only their declared source extents are synthetic here.
void _wholeQueueFixtureExtents(Map<String, dynamic> reply) {
  if (reply['sourceFrames'] case final int frames) {
    reply['sourceFrames'] = switch (frames) {
      121337 => 96000,
      126113 => 96000,
      146219 => 144000,
      _ => frames,
    };
  }
  for (final field in reply.values.whereType<Map<String, dynamic>>()) {
    _wholeQueueFixtureExtents(field);
  }
}

Map<String, dynamic> _stripDiscovery(Map a, Map b) => {
      'token': a['token'],
      'outputEpoch': a['outputEpoch'],
      'status': 'ready',
      'slotA': {'sourceId': a['sourceId'], 'generation': a['generation']},
      'slotB': {
        'sourceId': b['sourceId'] ?? 0,
        'generation': b['generation'] ?? 0,
      },
    };

final class _Wire {
  final data = jsonDecode(signedQueueRunnerReplies) as Map<String, dynamic>;
  final calls = <String>[];
  final activationEntered = Completer<void>(), closeEntered = Completer<void>();
  Completer<void>? activation, close;
  _Hold? routeLoadAReady;
  _CloseHold? routeClose;
  bool refuseActivation = false;
  String terminalMode = '';
  int observe = 0, play = 0;

  Future<Object?> handle(MethodCall call) async {
    final args = Map<String, dynamic>.from(call.arguments as Map);
    if (call.method == 'flx4RouteAuthority') return null;
    if (call.method == 'mixerState') {
      final a = data[observe >= 3 ? 'stereo:13' : 'stereo:1']['reply'] as Map;
      expectSync(args, {'token': a['token']});
      return _stripDiscovery(a, const {});
    }
    calls.add(call.method);
    if (call.method == 'prepare' && (args['generation'] as int) < 5) {
      throw PlatformException(code: 'unavailable', details: <String, Object>{});
    }
    if (call.method == 'park') return <String, Object?>{};
    String key;
    switch (call.method) {
      case 'prepare':
        key = 'stereo:0';
      case 'activate':
        key = 'stereo:1';
        activationEntered.complete();
        await activation?.future;
      case 'play':
        key = 'stereo:2';
      case 'primaryAvailability':
        key = 'stereo:3';
      case 'snapshot':
        key = 'stereo:4';
      case 'primaryVacancy':
        key = args['generation'] == 5 ? 'stereo:5' : 'stereo:22';
      case 'primaryStage':
        key = 'stereo:7';
      case 'primaryObserve':
        key = ['stereo:8', 'stereo:11', 'stereo:13'][observe++];
        if (key == 'stereo:13') {
          final hold = routeLoadAReady;
          hold?.entered.complete();
          await hold?.release.future;
        }
      case 'primaryCommit':
        key = 'stereo:9';
      case 'primaryPlay':
        key = play++ == 0 ? 'stereo:17' : 'stereo:21';
      case 'primaryPause':
        key = 'stereo:19';
      case 'primarySnapshot':
        key = 'stereo:24';
      case 'primaryContinueVacant':
        if (!closeEntered.isCompleted) closeEntered.complete();
        await close?.future;
        key = switch (terminalMode) {
          'aba' => 'aba:33',
          'partial' => 'partial:31',
          'refused' || 'failed close' => 'stereo:28',
          _ => 'stereo:30',
        };
      case 'close':
        key = 'stereo:32';
      default:
        throw StateError('Unexpected method: ${call.method}');
    }
    final record = data[key] as Map<String, dynamic>;
    expectSync(record['method'], call.method);
    final request = Map<String, dynamic>.from(record['request'] as Map);
    if (args['path'] case final String path) {
      args['path'] = path.split('/').last;
    }
    // The refusal was recorded with a different source. Replay only the
    // error outcome, not the deliberately wrong producer request.
    if ((terminalMode == 'refused' || terminalMode == 'failed close') &&
        call.method == 'primaryContinueVacant') {
      request['sourceId'] = 19;
    }
    if (call.method == 'close') request.remove('terminalObservation');
    expectCapturedPrepareKey(call.method, args);
    expectSync(args, request, reason: 'captured Runner request for $key');
    if (call.method == 'primaryContinueVacant') {
      if (terminalMode == 'lost reply') throw PlatformException(code: 'lost');
      if (terminalMode.startsWith('deferred')) {
        return {
          'token':
              terminalMode == 'deferred foreign' ? 'foreign' : args['token'],
          'drained': false,
          'status': 'deferred',
          if (terminalMode == 'deferred malformed') 'vacantTerminal': {},
        };
      }
    }
    if (call.method == 'activate' && refuseActivation) {
      throw PlatformException(
          code: 'activation_refused', details: {'token': args['token']});
    }
    if (call.method == 'close') {
      if (refuseActivation) return {'token': args['token'], 'drained': true};
      final hold = routeClose;
      routeClose = null;
      hold?.entered.complete();
      await hold?.release.future;
      hold?.replied.complete();
      if (terminalMode == 'failed close') {
        throw PlatformException(code: 'close_failed');
      }
    }
    if (record['errorCode'] case final String error) {
      throw PlatformException(code: error);
    }
    // Even a valid cursor from the wrong (cleanup) verb cannot hand back.
    final result = call.method == 'close' && terminalMode == 'lost reply'
        ? data['stereo:30'] as Map<String, dynamic>
        : record;
    final reply =
        jsonDecode(jsonEncode(result['reply'])) as Map<String, dynamic>;
    for (final path in result['replyDoubles'] as List) {
      var map = reply;
      for (final key in (path as List).take(path.length - 1)) {
        map = map[key] as Map<String, dynamic>;
      }
      map[path.last] = (map[path.last] as num).toDouble();
    }
    _wholeQueueFixtureExtents(reply);
    return reply;
  }
}
