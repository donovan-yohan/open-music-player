import 'dart:io' show Directory, File, Platform;
import 'dart:async';
import 'dart:convert' show base64Encode, utf8;
import 'dart:math' show Random, max;

import 'package:audio_service/audio_service.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../audio/audio_file_extension.dart';
import '../audio/library_deck_source.dart';
import '../api/api_client.dart';
import '../audio/playback_media_item_source.dart';
import '../audio/signed_audio_url_service.dart'
    show
        SignedAudioDescriptor,
        SignedAudioUrlService,
        hasIssuedColdQueueMp3Grant;
import '../cache/playback_cache_manager.dart';
import '../services/stems_service.dart';
import 'signed_queue_stem_decoder_stub.dart'
    if (dart.library.io) '../stems/native_stem_decoder.dart'
    show NativeStemDecoder;
import '../stems/prepared_stem_manifest.dart';
import '../stems/prepared_stem_assets.dart';
import '../storage/secure_storage.dart' show AuthSessionScope;
import 'native_playback_backend.dart';
import 'playback_engine.dart';
import 'signed_queue_browse.dart';
export 'signed_queue_browse.dart';
import 'signed_queue_source_extent.dart';
import 'timeline_clock.dart';
import 'timeline_model.dart';

part 'macos_signed_queue_primary.dart';
part 'macos_signed_queue_peer.dart';
part 'macos_signed_queue_hot_cue.dart';
part 'macos_signed_queue_jog.dart';
part 'macos_signed_queue_transport_cue.dart';
part 'macos_signed_queue_manual_loop.dart';
part 'macos_signed_queue_played.dart';
part 'macos_signed_queue_phones.dart';
part 'macos_signed_queue_waveform_readback.dart';
part 'macos_signed_queue_straight.dart';
part 'macos_signed_queue_stems.dart';

// Normal macOS builds expose DJ. The build overrides are for explicit opt-out
// (including CI refusal tests); neither bypasses runtime output admission.
bool get macosSignedQueueEnabled =>
    const bool.fromEnvironment(
      'SOUNDQ_SIGNED_QUEUE_TRANSPORT',
      defaultValue: true,
    ) &&
    !kIsWeb &&
    defaultTargetPlatform == TargetPlatform.macOS;

bool get macosSignedQueuePlayedEnabled =>
    macosSignedQueueEnabled &&
    const bool.fromEnvironment(
      'SOUNDQ_SIGNED_QUEUE_PLAYED',
      defaultValue: true,
    );

/// The physical request did not write the renderer. A fresh gesture may retry.
final class SignedQueueFLX4Unadmitted implements Exception {
  const SignedQueueFLX4Unadmitted();
}

// The submission guard is not receipt authority. An already-admitted write
// still owes its observation even when the physical input scope retires.
typedef SignedQueueFLX4Command = ({String id, bool Function() canSubmit});

typedef SignedQueueFLX4Intent = ({
  String id,
  DesktopDjSlot? slot, // null = pair
  double? value,
  bool pfl,
  SignedQueueToneControl? strip,
  SignedQueueLoopAction? loop,
  bool transportCue,
  ({int index, bool clear})? pad,
  bool Function() isCurrent,
});

String _newSignedQueueId() {
  final random = Random.secure();
  final bytes = List.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex =
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

enum SignedQueueToneControl {
  eqHigh(-6, 6, 1),
  eqMid(-6, 6, 1),
  eqLow(-6, 6, 1),
  filter(-1, 1, .05),
  fader(0, 1, .05, neutral: 1),
  gain(0, 2, .05, neutral: 1);

  const SignedQueueToneControl(this.minimum, this.maximum, this.step,
      {this.neutral = 0});

  final double minimum, maximum, step, neutral;
  bool get requiresEq => switch (this) {
        eqHigh || eqMid || eqLow => true,
        filter || fader || gain => false,
      };
}

enum SignedQueueMixerOutcome { applied, refused, uncertain }

typedef _AcquiredQueueSource = ({
  PlaybackCacheLease pin,
  _QueueDeckExtent extent,
  bool Function()? admissionCurrent,
  bool Function()? ordinaryRollbackAuthorized,
  Uri? ordinaryRollbackRemoteUri,
});

// A prepared MP3 can extend into its canonical millisecond endpoint. Its
// decoder geometry (not the installed duration) owns native EOF and cursors.
final class _QueueDeckExtent {
  const _QueueDeckExtent(
    this.wave, {
    this.fractionalMp3 = false,
    this.decodedDurationOverrideMs,
    this.timingSource,
    this.derived = false,
    this.publicationSource,
  });

  final SignedQueueExtent wave;
  final bool fractionalMp3;
  final int? decodedDurationOverrideMs;
  final DesktopDjTimingSource? timingSource;
  final bool derived;
  final ({String revision, AuthSessionScope scope})? publicationSource;
  int get rateHz => wave.rateHz;
  int get frames => wave.frames;
}

// Each preparation owns its receipt. Library requires the decoded geometry
// and the encoded SHA to match before admitting the derived WAV.
final class _QueueMp3Decoder {
  _QueueMp3Decoder(this.descriptor, this.durationMs, this.measureFullSource);
  final SignedAudioDescriptor descriptor;
  final int durationMs;
  final bool measureFullSource;
  DesktopDjTimingSource? timingSource;
  SignedQueueExtent? preparedExtent;
  Future<int?> derive(String input, String output, int limit) async {
    final reply = await MacosSignedQueueTransport._mp3Preparation
        .invokeMethod<Object>('prepare', {
      'input': input,
      'output': output,
      'encodedBytes': descriptor.sizeBytes,
      'etag': descriptor.etag,
      'maxWaveBytes': limit,
      'durationMs': durationMs,
      'timingSourceV1': true,
      if (measureFullSource) 'measureFullSource': true,
    });
    if (reply is int) return reply; // Pre-receipt Runner; keep ordinary DJ.
    if (reply is! Map || reply['waveBytes'] is! int) return null;
    final sha = reply['sourceSha256'];
    final rate = reply['sourceRateHz'];
    final frames = reply['sourceFrames'];
    final bytes = reply['encodedBytes'];
    if (bytes is int &&
        bytes == descriptor.sizeBytes &&
        bytes > 0 &&
        sha is String &&
        DesktopDjTimingSource._sha256.hasMatch(sha) &&
        (descriptor.sourceSha256 == null || sha == descriptor.sourceSha256) &&
        rate is int &&
        rate > 0 &&
        frames is int &&
        frames > 0) {
      timingSource = DesktopDjTimingSource._(descriptor.trackId, sha, bytes);
      preparedExtent = (rateHz: rate, frames: frames);
    }
    return reply['waveBytes'] as int;
  }
}

/// One signed Runner output with independently pinned Queue occurrences.
/// The app still owns ordinary Queue selection and transport.
final class MacosSignedQueueTransport {
  MacosSignedQueueTransport(this._cache);

  final PlaybackCacheManager _cache;
  static const _channel = MethodChannel('soundq/signed_queue_transport');
  static const _mp3Preparation = MethodChannel('soundq/queue_mp3_preparation');

  // Do not queue this behind output RPCs or await the previous edge: the
  // window's native MIDI inbox must see a close even during a false/true turn.
  static Future<void> setFLX4RouteAuthority(bool active) async {
    try {
      await _channel.invokeMethod<void>('flx4RouteAuthority', {
        'active': active,
      });
    } on MissingPluginException {
      // No matching Runner (e.g. an engine-only fixture).
    } on PlatformException catch (error) {
      debugPrint('Could not publish FLX4 route authority: ${error.code}');
    }
  }

  static const _maxFileBytes = 256 * 1024 * 1024;
  static const _pollInterval = Duration(milliseconds: 75);
  _SignedQueue? _lease;
  final _playedJournals = <_PlayedJournal>{};
  bool _preparing = false;
  int _generation = 0;

  bool get hasCustody => _preparing || _lease != null;

  // Capture at deck demand, before any command lane or native availability
  // wait. A cache clear cannot turn an already-started load into a fresh read.
  bool Function()? captureColdQueueAdmission(MediaItem item) {
    final descriptor = coldQueueMp3GrantFor(item);
    if (descriptor == null) return null;
    final epochCurrent = _cache.captureQueueSourceEpoch();
    return () =>
        epochCurrent() && identical(coldQueueMp3GrantFor(item), descriptor);
  }

  Future<_AcquiredQueueSource?> _acquire(
    MixClip clip,
    MediaItem item,
    bool Function() current, {
    required bool measureFullSource,
  }) async {
    final path = localArtifactPath(item);
    final track = int.tryParse(clip.trackId);
    if (!current() ||
        track == null ||
        track <= 0 ||
        '$track' != clip.trackId ||
        item.id != clip.trackId ||
        clip.queueItemId == null ||
        clip.placement.sourceStartMs != 0 ||
        clip.selectedDurationMs != clip.timelineDurationMs ||
        clip.placement.sourceEndMs != clip.placement.sourceDurationMs) {
      return null;
    }
    final grant = cachedQueueMp3GrantFor(item);
    final cold = path == null ? coldQueueMp3GrantFor(item) : null;
    if (path == null) {
      if (cold == null ||
          Uri.parse(cold.url).toString() != clip.audioSourceRef) {
        return null;
      }
    } else if (!path.startsWith('/') ||
        path.contains('\u0000') ||
        Uri.file(path, windows: false).toString() != clip.audioSourceRef) {
      return null;
    }
    final descriptor = grant?.descriptor ?? cold;
    final decoder = descriptor == null
        ? null
        : _QueueMp3Decoder(
            descriptor, clip.placement.sourceDurationMs, measureFullSource);
    final derived = cold != null
        ? await _cache.prepareColdQueueMp3(
            cold,
            () => current() && identical(coldQueueMp3GrantFor(item), cold),
            decoder!.derive,
          )
        : grant != null
            ? await _cache.prepareCachedQueueMp3(
                path!,
                grant.descriptor,
                () =>
                    current() && identical(cachedQueueMp3GrantFor(item), grant),
                decoder!.derive,
              )
            : null;
    // No failed MP3 preparation falls back to the legacy WAV parser.
    final pin = descriptor == null && path != null
        ? await _cache.acquirePath(path, trackId: track)
        : derived?.pin;
    if (pin == null) return null;
    final admissible = derived?.current ?? current;
    var accepted = false;
    try {
      if (!admissible() || pin.sizeBytes > _maxFileBytes) return null;
      final extent = await readSignedQueueWaveExtent(pin);
      if (!admissible() || extent == null) return null;
      final scaledFrames = extent.frames * 1000;
      final decodedMs = scaledFrames ~/ extent.rateHz;
      final differs = decodedMs != clip.placement.sourceDurationMs;
      if (decodedMs <= 0 ||
          (differs && (derived == null || !measureFullSource))) {
        return null;
      }
      accepted = true;
      return (
        pin: pin,
        extent: _QueueDeckExtent(
          extent,
          decodedDurationOverrideMs: differs ? decodedMs : null,
          derived: derived != null,
          fractionalMp3: derived != null && scaledFrames % extent.rateHz != 0,
          timingSource:
              decoder?.preparedExtent == extent ? decoder?.timingSource : null,
        ),
        admissionCurrent: derived?.current,
        ordinaryRollbackAuthorized: cold != null
            ? () => hasIssuedColdQueueMp3Grant(cold)
            : grant == null
                ? null
                : () => grant.authorizationCurrent,
        ordinaryRollbackRemoteUri: cold == null ? null : Uri.parse(cold.url),
      );
    } finally {
      if (!accepted) await pin.release();
    }
  }

  Future<SignedQueueBackend?> prepare(
    MixClip clip,
    MediaItem selected,
    bool Function() stillCurrent, {
    SignedQueuePlayedLoad? played,
    bool measureFullSource = false,
    SignedQueueHeadphoneOutput? headphoneOutput,
    SignedQueueEndIntent Function()? captureEndIntent,
    SignedStraightQueuePlan? straight,
  }) async {
    if (!macosSignedQueueEnabled || hasCustody || !stillCurrent()) return null;
    _preparing = true;
    try {
      if (headphoneOutput != null) {
        final available = await headphoneOutputs();
        if (!stillCurrent() || !available.any(headphoneOutput.matches)) {
          return null; // Do not park stereo or silently substitute another UID.
        }
      }
      final source = await _acquire(
        clip,
        selected,
        stillCurrent,
        measureFullSource: measureFullSource,
      );
      if (source == null) return null;
      final candidate = _lease = _SignedQueue(
        clip,
        source.pin,
        source.extent,
        int.parse(clip.trackId),
        ++_generation,
        source.admissionCurrent,
        source.ordinaryRollbackAuthorized,
        source.ordinaryRollbackRemoteUri,
        measureFullSource,
        headphoneOutput,
        captureEndIntent,
      );
      // Split-output EOF needs a returned-master certificate (only initial A
      // has that terminal ABI). Keep stereo straight rotation unchanged.
      if (straight != null && headphoneOutput == null) {
        candidate._straight = _StraightQueueRun(this, candidate, straight);
      }
      if (macosSignedQueuePlayedEnabled &&
          played != null &&
          _playedJournals.length < _PlayedJournal.mailboxCapacity) {
        final journal = _PlayedJournal(played.account, _playedJournals.remove);
        final ticket = journal.reserve(
            played,
            (
              slot: 'A',
              source: candidate.sourceId,
              generation: candidate.generation,
            ),
            null);
        if (ticket != null) {
          _playedJournals.add(journal);
          candidate._played = journal;
          candidate._initialPlayed = ticket;
        }
      }
      candidate.onDrained = () {
        if (identical(_lease, candidate)) _lease = null;
      };
      if (!candidate.sourceAdmissionCurrent) {
        await candidate.close();
        return null;
      }
      try {
        await candidate.prime();
      } catch (error, stack) {
        // An entered Prepare can keep a token on a failed drain. An unknown
        // tokenless reply cannot open output (Activate requires the token),
        // but it also cannot authorize freeing potentially borrowed bytes.
        try {
          await candidate.close();
        } catch (_) {
          /* Retain exact custody. */
        }
        if (error is MissingPluginException) return null;
        Error.throwWithStackTrace(error, stack);
      }
      if (!candidate.sourceAdmissionCurrent) {
        await candidate.close();
        return null;
      }
      return candidate;
    } finally {
      _preparing = false;
    }
  }

  Future<MacosSignedQueueDeckA?> loadPrimary(
    MixClip clip,
    MediaItem selected, {
    required bool Function() ownerCurrent,
    required bool Function() selectionCurrent,
    SignedQueuePlayedLoad? played,
    MacosSignedQueueDeckB? playingPeer,
    SignedQueueTrackPickHost? host,
  }) async {
    final owner = _lease;
    final key = owner?._primaryKey;
    final track = int.tryParse(clip.trackId);
    if (track == null ||
        track <= 0 ||
        '$track' != clip.trackId ||
        owner == null ||
        key == null ||
        (host != null && (!identical(owner, host._owner) || !host.isCurrent)) ||
        !identical(owner._peer, playingPeer) ||
        (playingPeer != null &&
            (!playingPeer.isCurrent || !playingPeer.playing)) ||
        owner._pairBusy ||
        owner._work != null ||
        !ownerCurrent() ||
        !selectionCurrent()) {
      return null;
    }
    final coldCurrent = captureColdQueueAdmission(selected);
    final work = owner._work = MacosSignedQueueDeckA._(
      owner,
      key,
      track,
      ++_generation,
      ownerCurrent,
      selectionCurrent,
      (current) => _acquire(
        clip,
        selected,
        () => current() && (coldCurrent?.call() ?? true),
        measureFullSource: owner.measureFullSource,
      ),
      clip: clip,
    );
    return await work._load(played, playingPeer: playingPeer) ? work : null;
  }

  String? get primaryOccurrenceId {
    final lease = _lease;
    final primary = lease?._primary;
    return primary == null ? lease?.clip.id : primary.occurrenceId;
  }

  Future<MacosSignedQueueDeckA?> loadLibraryPrimary(
    LibraryDeckSource source,
    SignedQueueTrackPickHost host, {
    required bool Function() ownerCurrent,
    required bool Function() selectionCurrent,
    MacosSignedQueueDeckB? playingPeer,
  }) async {
    final lease = host._owner;
    if (!identical(_lease, lease) ||
        !host.isCurrent ||
        !identical(host._outgoing, playingPeer) ||
        (playingPeer != null && !playingPeer.playing) ||
        lease._pairBusy ||
        lease._work != null ||
        !ownerCurrent() ||
        !selectionCurrent() ||
        !source.selectionCurrent() ||
        !_validLibrarySource(source)) {
      return null;
    }
    // Owner (route/account) survives ACK. The captured original A and browser
    // selection authorize this admission only, not the lifetime of new A.
    final work = lease._work = MacosSignedQueueDeckA._(
      lease,
      host._key,
      source.trackId,
      ++_generation,
      ownerCurrent,
      () => source.selectionCurrent() && selectionCurrent(),
      (current) => _acquireLibrary(source, current),
    );
    return await work._load(null, playingPeer: playingPeer) ? work : null;
  }

  void vetoStraightPlay() => _lease?._straight?.veto();

  Future<SignedStraightPlaySettlement?> settleStraightPlay() async =>
      _lease?._straightTurn;

  MacosSignedQueueDeckA? get straightPrimary =>
      _lease?._straight != null ? _lease?._primary : null;
  MacosSignedQueueDeckB? get straightPeer =>
      _lease?._straight != null ? _lease?._peer : null;
  bool get straightToneDiscoveryIdle =>
      _lease?._straight != null && _lease?._pairIdle == true;
  bool? get straightOriginalAPlaying =>
      _lease?._straight?.promoted == true ? _lease?._accepted?.playing : null;

  Future<MacosSignedQueueDeckB?> loadPeer(
    MixClip clip,
    MediaItem item, {
    required bool Function() ownerCurrent,
    required bool Function() selectionCurrent,
    SignedQueueTrackPickHost? host,
    SignedQueuePlayedLoad? played,
  }) =>
      _loadQueuePeer(
        clip,
        item,
        ownerCurrent: ownerCurrent,
        selectionCurrent: selectionCurrent,
        host: host,
        played: played,
      );

  Future<MacosSignedQueueDeckB?> _loadQueuePeer(
    MixClip clip,
    MediaItem item, {
    required bool Function() ownerCurrent,
    required bool Function() selectionCurrent,
    SignedQueueTrackPickHost? host,
    SignedQueuePlayedLoad? played,
    VoidCallback? onStagePending,
  }) async {
    final lease = _lease;
    final incumbent = lease?._primaryKey;
    final track = int.tryParse(clip.trackId);
    if (lease == null ||
        incumbent == null ||
        track == null ||
        track <= 0 ||
        '$track' != clip.trackId ||
        (host != null && (!identical(lease, host._owner) || !host.isCurrent)) ||
        !ownerCurrent() ||
        !selectionCurrent()) {
      return null;
    }
    final outgoing = host == null ? lease._peer : host._outgoing;
    final coldCurrent = captureColdQueueAdmission(item);
    return _loadPeer(
      lease,
      incumbent,
      outgoing,
      track,
      ownerCurrent,
      selectionCurrent,
      (current) => _acquire(
        clip,
        item,
        () => current() && (coldCurrent?.call() ?? true),
        measureFullSource: lease.measureFullSource,
      ),
      queueClip: clip,
      played: played,
      capturedPick: host != null,
      onStagePending: onStagePending,
    );
  }

  // The exact host and outgoing B represented by a rendered track action.
  SignedQueueTrackPickHost? captureTrackPickHost({
    MacosSignedQueueDeckB? outgoing,
  }) {
    final owner = _lease;
    final key = owner?._primaryKey;
    if (owner == null ||
        key == null ||
        !identical(owner._peer, outgoing) ||
        (outgoing != null && !outgoing.acceptsPlaybackInput) ||
        owner._legacyPrimaryUncertain ||
        owner._primary?._uncertain == true ||
        owner._pairBusy ||
        owner._work != null) {
      return null;
    }
    return SignedQueueTrackPickHost._(owner, key, outgoing);
  }

  Future<MacosSignedQueueDeckB?> loadLibraryPeer(
    LibraryDeckSource source,
    SignedQueueTrackPickHost host, {
    required bool Function() ownerCurrent,
  }) async {
    final lease = host._owner;
    if (!identical(_lease, lease) ||
        !host.isCurrent ||
        !_validLibrarySource(source)) {
      return null;
    }
    return _loadPeer(
      lease,
      host._key,
      host._outgoing,
      source.trackId,
      // _loadPeer fences admission against this A. Once B is accepted,
      // its Library ticket owns B independently of a later A replacement.
      ownerCurrent,
      source.selectionCurrent,
      (current) => _acquireLibrary(source, current),
      capturedPick: true,
    );
  }

  bool _validLibrarySource(LibraryDeckSource source) =>
      source.trackId > 0 &&
      source.durationMs > 0 &&
      source.sizeBytes > 0 &&
      source.sizeBytes <= _maxFileBytes;

  Future<_AcquiredQueueSource?> _acquireLibrary(
    LibraryDeckSource source,
    bool Function() current,
  ) async {
    final cancel = CancelToken();
    final deadline = Timer(const Duration(seconds: 20), cancel.cancel);
    try {
      final descriptor = await source.resolve(current, cancel);
      if (descriptor == null || !current()) return null;
      final decoder = audioFileExtension(descriptor) == 'mp3'
          ? _QueueMp3Decoder(descriptor, source.durationMs, true)
          : null;
      final prepared = decoder == null
          ? null
          : await _cache.prepareExactLibraryMp3(
              descriptor, cancel, current, decoder.derive);
      final pin = decoder == null
          ? await _cache.acquireExactStored(descriptor, cancel,
              stillCurrent: current)
          : prepared?.pin;
      if (pin == null) return null;
      var accepted = false;
      try {
        if (!current() || cancel.isCancelled) return null;
        // The Library revision binds catalog duration, not the decoded WAV's
        // extent. Match these byte-derived frames/rate against Runner instead.
        final extent = await readSignedQueueWaveExtent(pin);
        if (extent == null ||
            (decoder != null && decoder.preparedExtent != extent) ||
            !(prepared?.current() ?? current()) ||
            cancel.isCancelled ||
            descriptor.isExpired()) {
          return null;
        }
        accepted = true;
        return (
          pin: pin,
          extent: _QueueDeckExtent(
            extent,
            derived: decoder != null,
            fractionalMp3:
                decoder != null && extent.frames * 1000 % extent.rateHz != 0,
            publicationSource: (
              revision: descriptor.sourceRevision!,
              scope: source.scope
            ),
            timingSource: decoder?.timingSource ??
                DesktopDjTimingSource._(
                  source.trackId,
                  descriptor.sourceSha256!,
                  pin.sizeBytes,
                ),
          ),
          admissionCurrent: prepared?.current,
          ordinaryRollbackAuthorized: null,
          ordinaryRollbackRemoteUri: null,
        );
      } finally {
        if (!accepted) await pin.release();
      }
    } finally {
      deadline.cancel();
    }
  }

  // Queue and Library share the one B reservation and staged/paused-zero ACK.
  // Only the acquisition and the optional canonical Queue origin differ.
  Future<MacosSignedQueueDeckB?> _loadPeer(
    _SignedQueue lease,
    _PrimaryKey incumbent,
    MacosSignedQueueDeckB? outgoing,
    int track,
    bool Function() ownerCurrent,
    bool Function() selectionCurrent,
    Future<_AcquiredQueueSource?> Function(bool Function()) acquire, {
    required bool capturedPick,
    MixClip? queueClip,
    SignedQueuePlayedLoad? played,
    VoidCallback? onStagePending,
  }) async {
    var retired = false;
    bool current() {
      retired |= lease._primaryKey != incumbent ||
          !ownerCurrent() ||
          !selectionCurrent();
      return !retired;
    }

    if (!current() ||
        !identical(lease._peer, outgoing) ||
        !lease._beginPairWork()) {
      return null;
    }
    try {
      final peer = MacosSignedQueueDeckB._(
          lease,
          queueClip,
          (
            epoch: incumbent.epoch,
            sourceId: track,
            generation: ++_generation,
          ),
          ownerCurrent);
      final available = await peer._call('Availability');
      if (!current() || available['status'] != 'available') return null;
      final candidate = await acquire(current);
      if (candidate == null) return null;
      bool admissionCurrent() =>
          current() && (candidate.admissionCurrent?.call() ?? true);
      var transferred = false;
      try {
        if (!admissionCurrent() || !identical(lease._peer, outgoing)) {
          return null;
        }
        // Once retirement is entered, finish only that exact old B's drain.
        // A selection lost during the join must not stage a successor.
        if (outgoing != null &&
            !await outgoing._detach(
              capturedPick ? () => !lease.parked : current,
              requireUnassign: capturedPick,
            )) {
          return null;
        }
        if (!admissionCurrent()) return null;
        lease._peer = peer;
        transferred = true;
        final a = lease._primary?._sample ?? lease._accepted!;
        final floor =
            a.sequence > lease._pairFrontier ? a.sequence : lease._pairFrontier;
        final loaded = await peer._load(
          candidate.pin,
          candidate.extent,
          admissionCurrent,
          floor,
          played,
          onStagePending: onStagePending,
        );
        if (loaded && admissionCurrent()) return peer;
        // Retire the captured candidate even when B was vacant at admission.
        // The stale selection cannot adopt it or prove its file is no longer
        // borrowed. Only the exact detach and worker join can release its pin.
        if ((capturedPick || candidate.admissionCurrent != null) &&
            !admissionCurrent() &&
            identical(lease._peer, peer)) {
          await peer._detach(() => !lease.parked, requireUnassign: true);
        }
        return null;
      } finally {
        if (!transferred) await candidate.pin.release();
      }
    } catch (_) {
      return null; // Potentially adopted bytes stay pinned until proven drain.
    } finally {
      lease._pairBusy = false;
    }
  }

  Future<bool> setPrimaryPlaying(
    MacosSignedQueueDeckA? primary,
    bool playing,
    bool Function() current, {
    SignedQueueFLX4Command? flx4Intent,
  }) async {
    final lease = _lease;
    final key = lease?._primaryKey;
    if (lease == null ||
        key == null ||
        !current() ||
        lease._pairBusy ||
        lease._work != null ||
        !identical(lease._primary, primary)) {
      return false;
    }
    if (primary != null) {
      return primary._control(
        playing ? 'Play' : 'Pause',
        playing: playing,
        stillCurrent: current,
        flx4Intent: flx4Intent,
      );
    }
    if (lease._legacyPrimaryUncertain ||
        lease._commandPending ||
        lease._accepted!.playing == playing) {
      return false;
    }
    try {
      final accepted = await lease._runControl(
        playing ? 'primaryPlay' : 'primaryPause',
        {...key.wire, if (flx4Intent != null) 'flx4Intent': flx4Intent.id},
        (reply, sample) {
          final old = lease._accepted!;
          if (sample.sequence <= old.sequence ||
              sample.traversal != old.traversal ||
              !sample.ready ||
              sample.playing != playing ||
              sample.rendererPlaying != playing ||
              sample.eof) {
            throw _SignedQueue._badReceipt();
          }
        },
        stillCurrent: () => current() && lease._primaryKey == key,
      );
      if (!accepted) lease._legacyPrimaryUncertain = true;
      return accepted;
    } on PlatformException catch (error) {
      if (flx4Intent != null && lease._expiredFLX4(error)) {
        throw const SignedQueueFLX4Unadmitted();
      }
      lease._legacyPrimaryUncertain = true;
      return false;
    } catch (_) {
      lease._legacyPrimaryUncertain = true;
      return false;
    }
  }

  bool get supportsFLX4 => _lease?._supportsFLX4 == true;

  MacosSignedQueueHotCues? captureHotCues(
    DesktopDjSlot slot,
    MacosSignedQueueDeckA? primary,
    MacosSignedQueueDeckB? peer,
    bool Function() stillCurrent,
    bool Function() acceptsInput,
  ) {
    final lease = _lease;
    final token = lease?._token;
    final epoch = lease?._accepted?.epoch;
    if (lease == null ||
        (!lease._supportsHotCue &&
            !lease._supportsManualLoop &&
            !lease._supportsTransportCue &&
            !lease._supportsJog) ||
        token == null ||
        epoch == null ||
        !stillCurrent()) {
      return null;
    }
    if (slot == DesktopDjSlot.a) {
      final key = lease._primaryKey;
      if (!identical(primary, lease._primary) ||
          key == null ||
          lease._hotCueSample(key) == null) {
        return null;
      }
      return MacosSignedQueueHotCues._(
        lease,
        key,
        null,
        token,
        epoch,
        slot,
        stillCurrent,
        acceptsInput,
      );
    }
    if (peer == null ||
        !identical(peer, lease._peer) ||
        !peer.isCurrent ||
        peer._key.epoch != epoch) {
      return null;
    }
    return MacosSignedQueueHotCues._(
      lease,
      null,
      peer,
      token,
      epoch,
      slot,
      stillCurrent,
      acceptsInput,
    );
  }

  Future<SignedQueueFLX4Intent?> pollFLX4(
    int visit,
    MacosSignedQueueDeckA? primary,
    MacosSignedQueueDeckB? peer, {
    bool Function(double)? onCrossfader,
    SignedQueueBrowseOffer? browser,
  }) async {
    final lease = _lease;
    if (lease == null || !lease._supportsFLX4 || !lease._pairIdle) return null;
    final a = identical(primary, lease._primary) ? lease._primaryKey : null;
    final b = identical(peer, lease._peer) && peer?.isCurrent == true
        ? peer!._key
        : null;
    final aTraversal = a == null ? null : lease._hotCueSample(a)?.traversal;
    final bTraversal = b == null ? null : peer!._sample?.traversal;
    if (a == null && b == null) return null;
    // A late poll describes the contacts at its sample, not a subsequent
    // press on the same assignment (or a new visit to the same deck).
    final aContact = (primary?._hotCues ?? lease._hotCues).transportContact;
    final bContact = peer?._hotCues.transportContact;
    final aPress = aContact?._pressId, bPress = bContact?._pressId;
    try {
      final nativeCrossfader = lease._supportsNativeCrossfader;
      final reply = await lease._command('flx4Input', {
        'visit': visit,
        if (nativeCrossfader) 'nativeCrossfader': true,
        if (lease._supportsPflInput) 'pflInput': true,
        if (lease._supportsBrowse && browser != null)
          'browserRevision': browser.revision,
      });
      if (reply['token'] != lease._token || !identical(lease, _lease)) {
        return null;
      }
      final contacts = reply['cueContacts'];
      if (lease._supportsTransportCue &&
          contacts is Map &&
          contacts.entries.every(
              (e) => (e.key == 'A' || e.key == 'B') && e.value is String)) {
        if (aPress != null && identical(aContact?._pressId, aPress)) {
          aContact?.observePhysical(contacts['A']);
        }
        if (bPress != null && identical(bContact?._pressId, bPress)) {
          bContact?.observePhysical(contacts['B']);
        }
      }
      final physical = reply['crossfader'];
      if (nativeCrossfader &&
          onCrossfader != null &&
          physical is Map<Object?, Object?> &&
          a != null &&
          b != null &&
          lease._pairIdle &&
          lease._ownsPair(a, primary, peer!) &&
          a.matchesAssignment(physical['slotA']) &&
          b.matchesAssignment(physical['slotB']) &&
          physical['visit'] is int &&
          physical['visit'] == visit &&
          physical['outputEpoch'] is int &&
          physical['outputEpoch'] == a.epoch) {
        final sequence = physical['sequence'];
        final frontier = physical['structuralSequence'];
        final value = physical['value'];
        if (sequence is int &&
            frontier is int &&
            frontier >= sequence &&
            sequence > lease._crossfaderSequence &&
            value is double &&
            value.isFinite &&
            value >= 0 &&
            value <= 1 &&
            onCrossfader(value)) {
          lease._crossfaderSequence = sequence;
        }
      }
      final browse = reply['browse'];
      if (lease._supportsBrowse &&
          browser != null &&
          browse is Map &&
          reply['status'] == 'idle' &&
          browse['revision'] is int &&
          (browse['revision'] == browser.revision ||
              (browse['action'] == 'turn' &&
                  (browse['revision'] as int) >= browser.firstTurnRevision &&
                  (browse['revision'] as int) < browser.revision)) &&
          browse['visit'] is int &&
          browse['visit'] == visit &&
          a != null &&
          browse['outputEpoch'] is int &&
          browse['outputEpoch'] == a.epoch &&
          a.matchesAssignment(browse['slotA']) &&
          lease._primaryKey == a &&
          identical(lease._primary, primary) &&
          identical(lease._peer, peer) &&
          (b == null
              ? peer == null && !browse.containsKey('slotB')
              : peer!.isCurrent && b.matchesAssignment(browse['slotB'])) &&
          !lease.parked &&
          lease._pairIdle) {
        final action = SignedQueueBrowseAction.values
            .where((a) => a.name == browse['action'])
            .singleOrNull;
        final steps = browse['steps'];
        if (action != null &&
            (action == SignedQueueBrowseAction.turn
                ? steps is int && steps != 0 && steps.abs() <= 4096
                : !browse.containsKey('steps'))) {
          browser.dispatch(action, steps is int ? steps : 0);
        }
      }
      if (reply['status'] != 'intent' ||
          reply['intent'] is! String ||
          reply['outputEpoch'] is! int) {
        return null;
      }
      final epoch = reply['outputEpoch'];
      bool currentA() =>
          a != null &&
          epoch == a.epoch &&
          a.matchesAssignment(reply['slotA']) &&
          lease._primaryKey == a &&
          identical(primary, lease._primary);
      bool currentB() =>
          b != null &&
          epoch == b.epoch &&
          b.matchesAssignment(reply['slotB']) &&
          peer!.isCurrent &&
          identical(peer, lease._peer);
      final slot = switch (reply['slot']) {
        'A' => DesktopDjSlot.a,
        'B' => DesktopDjSlot.b,
        'pair' => null,
        _ => throw _SignedQueue._badReceipt(),
      };
      if (nativeCrossfader && slot == null) {
        return null; // Readback is never an offer.
      }
      final value = reply['value'];
      final index = reply['pad'], clear = reply['clear'];
      final hasPad = reply.containsKey('pad') || reply.containsKey('clear');
      final hasOperation = reply.containsKey('operation');
      final operation = reply['operation'];
      // Play and the crossfader keep their legacy shape. Strip analog controls
      // name their operation, and only a pad carries the pad/clear pair.
      final strip = switch (operation) {
        'gain' => SignedQueueToneControl.gain,
        'fader' => SignedQueueToneControl.fader,
        'filter' => SignedQueueToneControl.filter,
        'eqHigh' => SignedQueueToneControl.eqHigh,
        'eqMid' => SignedQueueToneControl.eqMid,
        'eqLow' => SignedQueueToneControl.eqLow,
        _ => null,
      };
      final loop = switch (operation) {
        'in' => SignedQueueLoopAction.markIn,
        'out' => SignedQueueLoopAction.markOut,
        'exit' => SignedQueueLoopAction.exit,
        'range' => SignedQueueLoopAction.range,
        _ => null,
      };
      final cue = operation == 'cuePress';
      if (cue &&
          (contacts is! Map || contacts[reply['slot']] != reply['intent'])) {
        return null;
      }
      if ((cue || loop != null) &&
          ((cue ? !lease._supportsTransportCue : !lease._supportsManualLoop) ||
              slot == null ||
              reply['traversalRevision'] is! int ||
              reply['traversalRevision'] !=
                  (slot == DesktopDjSlot.a ? aTraversal : bTraversal))) {
        return null;
      }
      if (!cue && loop == null && reply.containsKey('traversalRevision')) {
        return null;
      }
      final pfl = operation == 'pfl' && lease._supportsPflInput;
      final analog = slot == null || strip != null;
      if ((hasOperation &&
              (slot == null ||
                  (!cue && !pfl && strip == null && loop == null))) ||
          (slot == DesktopDjSlot.a && reply.containsKey('slotB')) ||
          (slot == DesktopDjSlot.b && reply.containsKey('slotA')) ||
          (hasPad &&
              (!lease._supportsHotCue ||
                  slot == null ||
                  hasOperation ||
                  index is! int ||
                  index < 1 ||
                  index > MacosSignedQueueHotCues.padCount ||
                  clear is! bool)) ||
          (analog
              ? value is! double ||
                  !value.isFinite ||
                  value < (strip?.minimum ?? 0) ||
                  value > (strip?.maximum ?? 1)
              : reply.containsKey('value'))) {
        return null;
      }
      bool currentLoopMark() {
        if (loop == null) return true;
        final marks = (slot == DesktopDjSlot.a
                ? primary?._hotCues ?? lease._hotCues
                : peer?._hotCues)
            ?.loop
            .marks;
        final version =
            marks != null && marks.key.traversal == reply['traversalRevision']
                ? marks.sequence
                : 0;
        return reply['loopMarkSequence'] is int &&
            reply['loopMarkSequence'] == version;
      }

      bool current() =>
          identical(lease, _lease) &&
          !lease.parked &&
          currentLoopMark() &&
          (slot == DesktopDjSlot.a
              ? currentA() &&
                  ((!cue && !hasPad && loop == null) ||
                      aTraversal != null &&
                          lease._hotCueSample(a!)?.traversal == aTraversal)
              : slot == DesktopDjSlot.b
                  ? currentB() &&
                      ((!cue && !hasPad && loop == null) ||
                          bTraversal != null &&
                              peer!._sample?.traversal == bTraversal)
                  : currentA() && currentB());
      if (!current()) return null;
      return (
        id: reply['intent'] as String,
        slot: slot,
        value: analog ? value as double : null,
        strip: strip,
        loop: loop,
        pfl: pfl,
        transportCue: cue,
        pad: hasPad ? (index: index as int, clear: clear as bool) : null,
        isCurrent: current,
      );
    } catch (_) {
      return null; // Optional ingress; never disturb the incumbent transport.
    }
  }

  // Freeze the original-A key too: its public ticket can be null while the
  // renderer still has a real, exact assignment.
  bool Function()? capturePairMixerOwner(
    MacosSignedQueueDeckA? primary,
    MacosSignedQueueDeckB peer,
  ) {
    final lease = _lease;
    final a = lease?._primaryKey;
    if (lease == null || a == null) return null;
    bool current() =>
        identical(lease, _lease) &&
        !lease.parked &&
        lease._ownsPair(a, primary, peer);
    return current() ? current : null;
  }

  bool get supportsMixIn => _lease?._supportsMixIn == true;

  Future<SignedQueueMixerOutcome> startMixIn(MacosSignedQueueDeckA? primary,
      MacosSignedQueueDeckB peer, bool left, bool Function() current) async {
    final lease = _lease, a = lease?._primaryKey;
    if (lease == null ||
        a == null ||
        !supportsMixIn ||
        !current() ||
        !lease._ownsPair(a, primary, peer) ||
        !lease._beginPairWork()) {
      return SignedQueueMixerOutcome.refused;
    }
    bool owned() => !lease.parked && lease._ownsPair(a, primary, peer);
    final initialA = primary?._sample ?? lease._accepted!;
    final initialB = peer._sample!;
    final initial = left ? initialA : peer._straightSample(initialB);
    var entered = false;
    try {
      if (lease._hasCueContact ||
          initialA.cueAudition ||
          initialB.cueAudition ||
          initial.playing ||
          initial.eof) {
        return SignedQueueMixerOutcome.refused;
      }
      entered = true;
      final wire = await lease._command('mixerStartIncoming', {
        'slot': left ? 'A' : 'B',
        'outputEpoch': a.epoch,
        'slotA': a.assignmentWire,
        'slotB': peer._key.assignmentWire,
        'traversalRevision': initial.traversal,
      });
      if (wire['token'] != lease._token) throw _SignedQueue._badReceipt();
      if ((wire['status'] == 'unavailable' || wire['status'] == 'pending') &&
          !wire.containsKey('sequence')) {
        entered = false;
        return SignedQueueMixerOutcome.refused;
      }
      if (wire['status'] != 'submitted' ||
          _SignedQueue._int(wire, 'outputEpoch') != a.epoch) {
        throw _SignedQueue._badReceipt();
      }
      final sequence = _SignedQueue._int(wire, 'sequence',
          min: max(initial.sequence, lease._pairFrontier) + 1);
      // Never resubmit. Observe even after manual takeover; consume only the
      // actual Play receipt for the original assignment and traversal.
      for (var i = 0; i < _SignedQueue._pairAttempts && owned(); ++i) {
        final reply = left
            ? await lease._command('primarySnapshot', a.wire)
            : await peer._call('Observe');
        if (!owned()) break;
        if (!left && reply['straightPlayVetoed'] == true) {
          lease._straight?.veto();
        }
        if (!left && reply['status'] == 'pending') {
          await Future<void>.delayed(lease.pollInterval);
          continue;
        }
        if (!left && reply['status'] != 'cursor') break;
        final b =
            left ? null : peer._read(reply, straight: true, allowUnready: true);
        final sample = b == null
            ? (primary?._read(reply) ?? lease._readSample(reply))
            : peer._straightSample(b);
        if (sample.sequence >= sequence) {
          // A consumed conditional Play can lose to the outgoing EOF. On its
          // exact frontier an unchanged paused traversal with the old Play
          // receipt is a refusal, not an unknown write. A later frontier or a
          // changed receipt cannot establish that negative result.
          if (sample.sequence == sequence &&
              sample.epoch == initial.epoch &&
              sample.traversal == initial.traversal &&
              sample.frame == initial.frame &&
              sample.rendered > initial.rendered &&
              sample.endCount == initial.endCount &&
              sample.ready &&
              !sample.eof &&
              !sample.cueAudition &&
              !sample.playing &&
              !sample.rendererPlaying &&
              (initial.appliedPlaySequence == null
                  ? !reply.containsKey('appliedPlaySequence')
                  : reply['appliedPlaySequence'] is int &&
                      sample.appliedPlaySequence ==
                          initial.appliedPlaySequence)) {
            entered = false;
            return SignedQueueMixerOutcome.refused;
          }
          if (!_isStraightPlayApplication(sample, initial,
              sequence: sequence,
              frames: left
                  ? (primary?._extent!.frames ?? lease._frames)
                  : peer._extent!.frames)) {
            break;
          }
          if (sample.ready || sample.eof) {
            if (b != null) {
              peer._sample = b;
            } else if (primary != null) {
              primary._sample = sample;
            } else {
              if (!lease._follows(sample)) break;
              lease._accept(sample);
            }
            entered = false;
            return SignedQueueMixerOutcome.applied;
          }
        }
        await Future<void>.delayed(lease.pollInterval);
      }
      return SignedQueueMixerOutcome.uncertain;
    } catch (_) {
      return SignedQueueMixerOutcome.uncertain;
    } finally {
      if (entered && owned()) {
        if (!left) {
          peer._uncertain = true;
        } else if (primary != null) {
          primary._uncertain = true;
        } else {
          lease._legacyPrimaryUncertain = true;
        }
      }
      lease._pairBusy = false;
    }
  }

  Future<SignedQueueMixerOutcome> setCrossfader(
    MacosSignedQueueDeckA? primary,
    MacosSignedQueueDeckB peer,
    double value,
    bool Function() current, {
    bool Function()? canSubmit,
    bool entrance = false,
    SignedQueueFLX4Command? flx4Intent,
  }) async =>
      await _lease?._setMixer(
        primary,
        peer,
        value,
        current,
        canSubmit: canSubmit,
        entrance: entrance,
        flx4Intent: flx4Intent,
      ) ??
      SignedQueueMixerOutcome.refused;

  bool hasTone(DesktopDjSlot slot, SignedQueueToneControl control) =>
      _lease?._hasTone(slot, control) == true;

  Future<void> discoverTone(
    DesktopDjSlot slot,
    MacosSignedQueueDeckA? primary,
    MacosSignedQueueDeckB? peer,
    bool Function() current,
  ) async =>
      await _lease?._discoverTone(slot, primary, peer, current);

  Future<SignedQueueMixerOutcome> setTone(
    DesktopDjSlot slot,
    SignedQueueToneControl control,
    double value,
    MacosSignedQueueDeckA? primary,
    MacosSignedQueueDeckB? peer,
    bool Function() current, {
    bool Function()? canSubmit,
    SignedQueueFLX4Command? flx4Intent,
  }) async =>
      await _lease?._setMixer(
        primary,
        peer,
        value,
        current,
        tone: (slot, control),
        canSubmit: canSubmit,
        flx4Intent: flx4Intent,
      ) ??
      SignedQueueMixerOutcome.refused;

  Future<SignedQueueHandbackRequest?> capturePairTerminalReturn(
    MacosSignedQueueDeckA? primary,
    MacosSignedQueueDeckB peer,
    bool Function() current,
  ) async =>
      await _lease?._capturePairReturn(primary, peer, current);

  Future<SignedQueueHandbackRequest?> captureVacantTerminalReturn(
    MacosSignedQueueDeckA? primary,
    bool Function() current,
  ) async {
    final lease = _lease;
    final key = lease?._primaryKey;
    if (lease == null ||
        key == null ||
        !current() ||
        !identical(lease._primary, primary) ||
        primary?.hasQueueOrigin == false ||
        lease._peer != null ||
        lease._pairBusy ||
        lease._work != null ||
        lease._commandPending ||
        (primary?._busy ?? false)) {
      return null;
    }
    final revision = lease._pairRevision;
    bool vacantCurrent() =>
        current() &&
        !lease._hasCueContact &&
        lease._peer == null &&
        !lease._pairBusy &&
        revision == lease._pairRevision;
    final vacancy = await lease._readVacancy(key);
    if (vacancy == null || !vacancy.supportsContinue || !vacantCurrent()) {
      return null;
    }
    return lease._captureReturn(vacancy, primary, vacantCurrent);
  }

  Future<void> retryParkedClose() async {
    final lease = _lease;
    if (!_preparing && lease != null && lease.parked) {
      await lease._closeOnce(recoverPrepare: true);
    }
  }
}

/// Exact rendered A host and B assignment (or vacancy); never retargets a pick.
final class SignedQueueTrackPickHost {
  const SignedQueueTrackPickHost._(this._owner, this._key, this._outgoing);
  final _SignedQueue _owner;
  final _PrimaryKey _key;
  final MacosSignedQueueDeckB? _outgoing;
  bool get _ownsPrimary =>
      _owner._primaryKey == _key &&
      !_owner._legacyPrimaryUncertain &&
      _owner._primary?._uncertain != true;
  bool get isCurrent =>
      _ownsPrimary &&
      identical(_owner._peer, _outgoing) &&
      (_outgoing?.acceptsPlaybackInput ?? true);
  bool get peerVacant => _ownsPrimary && _owner._peer == null;
  bool get primaryLoadUnconfirmed => !isCurrent || _owner._work != null;
}

typedef _PrimaryKey = ({int epoch, int sourceId, int generation});

extension on _PrimaryKey {
  Map<String, Object> get wire => {
        'outputEpoch': epoch,
        'sourceId': sourceId,
        'generation': generation,
      };
}

typedef _Vacancy = ({
  _PrimaryKey key,
  int callback,
  int accepted,
  bool supportsContinue,
});

extension on _Vacancy {
  Map<String, Object> get wire => {
        'vacancyCallbackGeneration': callback,
        'vacancyAcceptedGeneration': accepted,
      };
}

class _SignedQueue implements SignedQueueBackend, SignedQueueNaturalCutoff {
  _SignedQueue(
    this.clip,
    this.original,
    this.extent,
    this.sourceId,
    this.generation,
    this._sourceAdmission,
    this.ordinaryRollbackAuthorized,
    this.ordinaryRollbackRemoteUri,
    this.measureFullSource,
    this.headphoneOutput,
    this._captureEndIntent,
  ) {
    clock = _SignedQueueClock(clip, _clockCommand, seek, _beginObserving);
    _pins.add(original);
  }
  final MixClip clip;
  final PlaybackCacheLease original;
  final _QueueDeckExtent extent;
  final int sourceId, generation;
  final bool Function()? _sourceAdmission;
  @override
  bool get sourceAdmissionCurrent => _sourceAdmission?.call() ?? true;
  @override
  final bool Function()? ordinaryRollbackAuthorized;
  @override
  final Uri? ordinaryRollbackRemoteUri;
  final bool measureFullSource;
  final SignedQueueHeadphoneOutput? headphoneOutput;
  final SignedQueueEndIntent Function()? _captureEndIntent;
  _QueueEnd? _queueEnd;
  final _errors = StreamController<Object>.broadcast();
  final _pins = <PlaybackCacheLease>{};
  final pollInterval = MacosSignedQueueTransport._pollInterval;
  String? _token;
  _PlayedJournal? _played;
  _PlayedBinding? _initialPlayed;
  int get _rate => extent.rateHz;
  int get _frames => extent.frames;
  int _revision = 0;
  _Sample? _accepted, _earlyEnd;
  _StraightQueueRun? _straight;
  Future<SignedStraightPlaySettlement?>? _straightTurn;
  Timer? _poll;
  bool _activated = false, _polling = false, _commandPending = false;
  bool parked = false, drained = false, _legacyAFrozen = false;
  bool _preparePossiblyEntered = false;
  late final _prepareKey = <String, Object>{
    'prepareRequestId': _newSignedQueueId(),
    'sourceId': sourceId,
    'generation': generation,
  };
  Future<void>? _parkReply, _closing;
  MacosSignedQueueDeckA? _primary, _work;
  MacosSignedQueueDeckB? _peer;
  static const _pairAttempts = 24;
  bool _pairBusy = false,
      _mixerUncertain = false,
      _legacyPrimaryUncertain = false;
  int _pairRevision = 0, _pairFrontier = 0;
  // A confirmed native PFL refusal clears both slot selections on this lease.
  int _pflClearedThrough = 0;
  void Function()? onDrained;

  bool get _pairIdle =>
      !parked &&
      !_pairBusy &&
      _work == null &&
      !_commandPending &&
      _primary?._busy != true;

  bool _beginPairWork() {
    if (!_pairIdle) return false;
    _pairBusy = true;
    ++_pairRevision;
    ++_revision; // An already-entered legacy read cannot park the pair.
    return true;
  }

  _PrimaryKey? get _primaryKey {
    if (!_activated || parked || _work?._commitFenced == true) return null;
    if (_primary case final primary?) {
      return primary.isCurrent ? primary._key : null;
    }
    final sample = _accepted;
    return !_legacyAFrozen && sample != null && sample.ready
        ? (epoch: sample.epoch, sourceId: sourceId, generation: generation)
        : null;
  }

  Future<_Vacancy?> _readVacancy(_PrimaryKey key) async {
    if (_primaryKey != key) return null;
    try {
      final reply = await _command('primaryVacancy', key.wire);
      if (_primaryKey != key ||
          reply['status'] != 'vacant' ||
          !_matchesKey(reply, key)) {
        return null;
      }
      final callback = _int(reply, 'vacancyCallbackGeneration');
      return (
        key: key,
        callback: callback,
        accepted: _int(reply, 'vacancyAcceptedGeneration', min: callback),
        supportsContinue: _flag(reply, 'vacantContinue'),
      );
    } catch (_) {
      return null;
    }
  }

  bool _matchesKey(Map<Object?, Object?> reply, _PrimaryKey key) =>
      reply['token'] == _token &&
      key.wire.entries.every(
        (e) => reply[e.key] is int && reply[e.key] == e.value,
      );

  void _fenceLegacyPrimary() {
    _legacyAFrozen = true;
    _queueEnd = null;
    if (_straight?.promoted != true) {
      _poll?.cancel();
      _poll = null;
    }
    _earlyEnd = null;
    _revision++;
  }

  @override
  late final _SignedQueueClock clock;
  @override
  Stream<Object> get errors => _errors.stream;
  @override
  int get preparedBytes => _token == null ? 0 : original.sizeBytes;
  @override
  int get decoderCount => _token == null ? 0 : 1;
  @override
  List<MixClip> get activeClips => _activated ? [clock.clip] : const [];
  @override
  Map<String, Map<String, double>> get liveStemOverrides => const {};

  Future<void> prime() async {
    final key = _prepareKey;
    final Map<Object?, Object?> reply;
    _preparePossiblyEntered = true;
    try {
      reply = await _call('prepare', {
        'path': original.localPath,
        'localFileAuthorized': true,
        ...key,
        'baseRate': 1.0,
        if (headphoneOutput case final output?) 'headphoneOutput': output.wire,
        if (_initialPlayed case final binding?) 'playedTicket': binding.ticket,
      });
    } on MissingPluginException {
      // An unimplemented initial Prepare cannot have acquired native custody.
      // The caller can close locally without a token or a recovery request.
      _preparePossiblyEntered = false;
      rethrow;
    } on PlatformException catch (error) {
      if (error.details case final Map<Object?, Object?> details) {
        // Legacy Runner's specific direct refusals never retain a token in
        // this empty shape. A generic map/error is not non-admission.
        final legacyRefusal = details.isEmpty &&
            const {
              'unavailable',
              'occupied',
              'invalid_arguments',
              'route_unavailable',
              'file_unavailable',
            }.contains(error.code);
        if (legacyRefusal || _settlesPrepare(details)) {
          _preparePossiblyEntered = false;
        }
      }
      rethrow;
    }
    final token = _tokenFrom(reply);
    // Old Runner ignores the optional ID on a directly delivered Prepare.
    // Neither an unvalidated success nor an error token can authorize Close.
    if (token == null ||
        _int(reply, 'sourceId') != sourceId ||
        _int(reply, 'generation') != generation ||
        (reply.containsKey('prepareRequestId') &&
            reply['prepareRequestId'] != key['prepareRequestId']) ||
        _int(reply, 'sourceRateHz') != _rate ||
        _int(reply, 'sourceFrames') != _frames) {
      throw _badReceipt();
    }
    _token = token;
    _played?.attach(token);
  }

  bool _settlesPrepare(Map<Object?, Object?> reply) =>
      (reply['status'] == 'drained' || reply['status'] == 'not_admitted') &&
      !reply.containsKey('token') &&
      !reply.containsKey('drained') &&
      reply['sourceId'] is int &&
      reply['generation'] is int &&
      _prepareKey.entries.every((e) => reply[e.key] == e.value);

  int? _assignment, _eqEpoch, _gainEpoch;
  final _toneAssignments =
      <DesktopDjSlot, ({_PrimaryKey key, bool eq, bool gain})>{};

  bool _supportsManualLoop = false, _supportsTransportCue = false;
  bool _supportsFLX4 = false, _supportsHotCue = false, _supportsBrowse = false;
  bool _supportsNativeCrossfader = false, _supportsPflInput = false;
  int? _pflBlendEpoch;
  int _crossfaderSequence = 0;
  bool _supportsMixIn = false;
  bool _supportsDjFrames = false, _supportsJog = false;
  int _nextJogContact = 0;
  bool _supportsDjPeaks = false;
  bool _supportsHotCueWindow = false;
  int _nextHotCuePreparation = 0;
  final _hotCues = _HotCueAssignment();

  bool get _hasCueContact =>
      (_primary?._hotCues ?? _hotCues).transportContact != null ||
      _peer?._hotCues.transportContact != null;

  _Sample? _hotCueSample(_PrimaryKey key) {
    if (!_activated || parked) return null;
    if (_primary case final primary?) {
      return primary.isCurrent && primary._key == key ? primary._sample : null;
    }
    final sample = _accepted;
    return !_legacyAFrozen &&
            sample?.epoch == key.epoch &&
            sourceId == key.sourceId &&
            generation == key.generation
        ? sample
        : null;
  }

  bool _expiredFLX4(PlatformException error) =>
      error.code == 'flx4_expired' &&
      error.details is Map &&
      (error.details as Map)['token'] == _token;

  static bool _supportsEq(Map<Object?, Object?> reply) =>
      reply['mixerEqVersion'] is int && reply['mixerEqVersion'] == 1;

  static bool _supportsGain(Map<Object?, Object?> reply) =>
      reply['mixerGainVersion'] is int && reply['mixerGainVersion'] == 1;

  @override
  Future<int?> activate({
    required int globalPositionMs,
    required int canonicalDurationMs,
    required bool playing,
    required bool Function() stillCurrent,
  }) async {
    bool current() => !parked && stillCurrent();
    if (!current() || !canActivateAt(globalPositionMs)) return null;
    final frame = _targetFrame(globalPositionMs);
    try {
      _initialPlayed?.enteringAssignment(0);
      final reply = await _command('activate', {'sourceFrame': frame});
      final active = current();
      if (!active && _played == null) return null;
      final paused = _readSample(reply);
      _checkPlacement(reply, paused, frame);
      final assignment = _int(reply, 'assignmentSequence', min: 1);
      if (assignment > paused.traversal) throw _badReceipt();
      if (!playing || reply['straightPlayWithReceipt'] != true) {
        _straight = null;
      }
      _straight?.initialTraversal = paused.traversal;
      // A superseded Activate can still identify the original mailbox. It
      // must not restore transport authority or publish a playback sample.
      _initialPlayed?.observeAssignment(paused.epoch, assignment);
      _played?.observeEpoch(paused.epoch);
      if (!active) return null;
      _assignment = assignment;
      _supportsMixIn =
          reply['mixInVersion'] is int && reply['mixInVersion'] == 1;
      _eqEpoch = _supportsEq(reply) ? paused.epoch : null;
      _supportsFLX4 = reply['flx4BasicInput'] == true;
      _supportsPflInput = headphoneOutput != null &&
          reply['pflInputVersion'] is int &&
          reply['pflInputVersion'] == 1;
      _pflBlendEpoch = headphoneOutput != null &&
              reply['pflBlendVersion'] is int &&
              reply['pflBlendVersion'] == 1
          ? paused.epoch
          : null;
      _supportsBrowse =
          reply['flx4BrowseVersion'] is int && reply['flx4BrowseVersion'] == 1;
      final nativeCrossfader = reply['flx4NativeCrossfaderVersion'];
      _supportsNativeCrossfader =
          nativeCrossfader is int && nativeCrossfader == 1;
      _supportsTransportCue = reply['transportCueVersion'] is int &&
          reply['transportCueVersion'] == 1;
      _supportsManualLoop =
          reply['manualLoopVersion'] is int && reply['manualLoopVersion'] == 1;
      _supportsHotCue =
          reply['hotCueVersion'] is int && reply['hotCueVersion'] == 1;
      _supportsDjFrames = reply['djDeckFrameVersion'] == 1;
      _supportsJog = _supportsDjFrames && reply['djDeckJogVersion'] == 1;
      _supportsDjPeaks = reply['djDeckPeaksVersion'] == 1;
      _supportsHotCueWindow = reply['hotCueWindowVersion'] is int &&
          reply['hotCueWindowVersion'] == 1;
      _gainEpoch = _supportsGain(reply) ? paused.epoch : null;
      _accepted = paused;
      clock.durationMs = canonicalDurationMs;
      clock.anchor(globalPositionMs, frame);
      clock.accept(paused);
      if (playing) {
        // Runner publishes the paused, source-ready assignment first. Only
        // this still-current canonical command can then issue ordinary Play.
        if (!current()) return null;
        final played = await _command('play');
        if (!current()) return null;
        final sample = _readSample(played);
        if (!_follows(sample) ||
            sample.sequence <= paused.sequence ||
            (!sample.eof && (!sample.playing || !sample.rendererPlaying))) {
          throw _badReceipt();
        }
        // An immediate real EOF must not outrun the engine's clock binding.
        if (sample.eof) {
          _earlyEnd = sample;
          clock.setPlaying(true);
        } else {
          _accepted = sample;
          clock.accept(sample);
        }
      }
      _activated = true;
      return globalPositionMs;
    } catch (_) {
      if (!current()) return null;
      rethrow;
    }
  }

  void _beginObserving() {
    if (parked || _legacyAFrozen || !_activated) return;
    scheduleMicrotask(() {
      if (parked || _legacyAFrozen) return;
      final ended = _earlyEnd;
      _earlyEnd = null;
      if (ended != null && _straight?.current != true) _accept(ended);
    });
    _poll ??= Timer.periodic(pollInterval, (_) => unawaited(_sample()));
  }

  Future<void> _sample() async {
    if (parked ||
        _naturalAttempt != null ||
        (_legacyAFrozen && _straight?.promoted != true) ||
        _polling ||
        _commandPending ||
        _pairBusy ||
        _work != null ||
        _primary?._busy == true) {
      return;
    }
    _polling = true;
    final revision = _revision;
    try {
      if (_straight case final run? when run.current || run.promoted) {
        final turn = _straightTurn = run.poll(revision);
        try {
          await turn;
        } finally {
          _straightTurn = null;
        }
        return;
      }
      if (!identical(clock.clip, clip)) return;
      final owed = _queueEnd;
      final reply = await _command('snapshot', {
        if (owed != null && owed.deferred)
          'deferredCutoffSequence': owed.sample.sequence,
      });
      if (!parked && revision == _revision) {
        _accept(_readSample(reply),
            deferredReady: identical(owed, _queueEnd) &&
                reply['deferredCutoffReady'] == true);
        final end = _queueEnd, peer = _peer;
        if (end != null && peer != null && end.waitingForPeer()) {
          await _refreshEndPeer(end, peer, revision);
        }
      }
    } catch (error) {
      if (!parked && revision == _revision) {
        if (headphoneOutput == null && _queueEnd != null) {
          _fenceInput(); // An unreadable stereo retry probe is not a drain grant.
        } else {
          park();
        }
        _errors.add(error);
      }
    } finally {
      _polling = false;
    }
  }

  // Top-scratch begin creates a real new traversal even without a Dart seek.
  // Accept only the Runner's same-epoch forward sequence, not monotonic cursor.
  bool _follows(_Sample sample) {
    final previous = _accepted;
    return previous != null &&
        sample.epoch == previous.epoch &&
        sample.traversal >= previous.traversal &&
        sample.sequence >= previous.sequence &&
        sample.rendered >= previous.rendered &&
        sample.endCount >= previous.endCount;
  }

  void _accept(_Sample sample, {bool deferredReady = false}) {
    if (!_follows(sample)) return;
    final previous = _accepted!;
    _accepted = sample;
    final stereoEligible = _peer == null && _straight?.current != true;
    if (headphoneOutput != null ||
        (stereoEligible &&
            (_supportsTransportCue ||
                cueBlocksNaturalCutoff ||
                _queueEnd != null))) {
      clock.accept(sample, allowCompletion: false);
      _observeQueueEnd(sample,
          fresh: sample.endCount > previous.endCount,
          deferredReady: deferredReady);
      return;
    }
    _queueEnd = null;
    clock.accept(sample,
        allowCompletion: stereoEligible && sample.endCount > previous.endCount);
  }

  @override
  Future<void> seek(int globalMs) async {
    final target = globalMs.clamp(clip.timelineStartMs, clip.timelineEndMs);
    final frame = _targetFrame(target).clamp(0.0, _frames.toDouble());
    await _runControl('seek', {'sourceFrame': frame, 'playing': false}, (
      reply,
      sample,
    ) {
      _checkPlacement(reply, sample, frame);
      if (sample.traversal <= _accepted!.traversal) throw _badReceipt();
      clock.anchor(target, frame);
    });
  }

  Future<void> _clockCommand(bool playing) =>
      setTransportPlaying(playing, stillCurrent: () => true);

  @override
  Future<bool> setTransportPlaying(
    bool playing, {
    required bool Function() stillCurrent,
  }) =>
      _runControl(playing ? 'play' : 'pause', const {}, (_, sample) {
        final previous = _accepted!;
        final ended = playing &&
            sample.eof &&
            sample.endCount > previous.endCount &&
            !sample.playing &&
            !sample.rendererPlaying;
        // Runner waits for the submitted structural sequence on this token.
        // Reject a previous snapshot even if it already shows the same intent.
        // Unrelated native work can also advance the shared frontier.
        if (sample.sequence <= previous.sequence ||
            (!ended &&
                (sample.playing != playing ||
                    sample.rendererPlaying != playing ||
                    (playing && sample.eof)))) {
          throw _badReceipt();
        }
      }, stillCurrent: stillCurrent);

  Future<bool> _runControl(
    String method,
    Map<String, Object> args,
    void Function(Map<Object?, Object?>, _Sample) verify, {
    bool Function()? stillCurrent,
  }) async {
    bool current() =>
        !parked && !_legacyAFrozen && (stillCurrent?.call() ?? true);
    if (_legacyAFrozen || _pairBusy || (stillCurrent != null && !current())) {
      return false;
    }
    if (!current() || !_activated || _commandPending) {
      throw StateError('Signed queue command unavailable');
    }
    _commandPending = true;
    final revision = ++_revision;
    final token = _token;
    try {
      final reply = await _command(method, args);
      if (!current() || revision != _revision) return false;
      final sample = _readSample(reply);
      if (!_follows(sample)) throw _badReceipt();
      verify(reply, sample);
      _accept(sample);
      return true;
    } on PlatformException catch (error) {
      final details = error.details;
      if (method == 'play' &&
          error.code == 'at_end' &&
          token != null &&
          details is Map &&
          details['token'] == token &&
          current() &&
          revision == _revision) {
        // Runner positively refused Play at the decoded endpoint. Keep the
        // accepted lease usable without granting playback or a legacy retry.
        return false;
      }
      if (!current() || revision != _revision) return false;
      rethrow;
    } catch (_) {
      if (!current() || revision != _revision) return false;
      rethrow;
    } finally {
      _commandPending = false;
    }
  }

  double _targetFrame(int globalMs) =>
      (((globalMs - clip.timelineStartMs) * _rate) ~/ 1000).toDouble();

  @override
  bool canActivateAt(int globalMs) =>
      clip.isActiveAt(globalMs) && _targetFrame(globalMs) < _frames;

  void _checkPlacement(
    Map<Object?, Object?> reply,
    _Sample sample,
    double frame,
  ) {
    if (reply['acceptedSourceFrame'] != frame ||
        sample.frame != frame ||
        !sample.ready ||
        sample.rendererPlaying ||
        sample.playing ||
        sample.eof) {
      throw _badReceipt();
    }
  }

  SignedQueueHandbackRequest? _captureReturn(
    _Vacancy vacancy,
    MacosSignedQueueDeckA? primary,
    bool Function() current,
  ) {
    final key = vacancy.key;
    final sample = primary?._sample ?? _accepted;
    final target = primary == null ? clip : primary.clip;
    if (target == null) return null;
    final item = target.queueItemId;
    final sourceExtent = primary?._extent ?? extent;
    final rate = sourceExtent.rateHz, frames = sourceExtent.frames;
    if (_primaryKey != key ||
        _work != null ||
        !current() ||
        item == null ||
        sample == null ||
        !sample.ready ||
        !sample.playing ||
        !sample.rendererPlaying ||
        sample.eof ||
        sample.cueAudition ||
        _legacyPrimaryUncertain ||
        primary?._uncertain == true ||
        _commandPending ||
        primary?._busy == true) {
      return null;
    }
    final revision = _revision;
    var latest = sample;
    SignedQueueHandbackCursor? read(Object? wire) {
      if (wire is! Map<Object?, Object?>) return null;
      try {
        // This is the certified block's end, not its start. If no further
        // callback returned after the last sample, the same block is valid.
        final rendered = _int(wire, 'renderedFrames', min: latest.rendered);
        final first = _int(wire, 'masterBlockFirstFrame');
        final count = _int(wire, 'masterBlockFrames', min: 1);
        final gain = wire['masterGain'];
        final a = wire['slotA'];
        if (_int(wire, 'schema') != 1 ||
            _int(wire, 'outputEpoch') != key.epoch ||
            _int(wire, 'structuralSequence') != sample.sequence ||
            _int(wire, 'vacancyCallbackGeneration') != vacancy.callback ||
            _int(wire, 'vacancyAcceptedGeneration') != vacancy.accepted ||
            first >= rendered ||
            rendered - first != count ||
            gain is! double ||
            !gain.isFinite ||
            gain <= 0 ||
            wire.containsKey('slotB') ||
            wire.containsKey('onAir') ||
            a is! Map<Object?, Object?> ||
            _int(a, 'sourceId') != key.sourceId ||
            _int(a, 'generation') != key.generation ||
            _int(a, 'traversalRevision') != sample.traversal ||
            _int(a, 'sourceRateHz') != rate ||
            !_flag(a, 'playing')) {
          return null;
        }
        final frame = a['sourceFrame'];
        if (frame is! double ||
            !frame.isFinite ||
            frame <= 0 ||
            frame < latest.frame ||
            frame >= frames) {
          return null;
        }
        return (
          cueId: target.id,
          queueItemId: item,
          sourceFrame: frame,
          sourceRateHz: rate,
          sourceFrames: frames,
          fractionalMp3: sourceExtent.fractionalMp3,
          decodedDurationOverrideMs: sourceExtent.decodedDurationOverrideMs,
        );
      } on StateError {
        return null; // Optional certificate; exact drain still owns cleanup.
      }
    }

    var fenced = false, consumed = false;
    return (
      backend: this,
      fence: () {
        final live = primary?._sample ?? _accepted;
        if (!current() ||
            _primaryKey != key ||
            _work != null ||
            _commandPending ||
            primary?._busy == true ||
            _revision != revision ||
            live == null ||
            !live.ready ||
            !live.playing ||
            !live.rendererPlaying ||
            live.eof ||
            live.cueAudition ||
            live.sequence != sample.sequence ||
            live.traversal != sample.traversal ||
            live.endCount != sample.endCount ||
            live.rendered < sample.rendered ||
            live.frame < sample.frame) {
          return false;
        }
        latest =
            live; // Passive progress on the captured traversal may cross the pin wait.
        // Reserve competing input without retiring the clock or the lease.
        return fenced = _beginPairWork();
      },
      close: () async {
        if (!fenced || consumed || drained || _closing != null) {
          throw _badReceipt();
        }
        consumed = true;
        SignedQueueHandbackCursor? cursor;
        Future<void> reserve() async {
          Map<Object?, Object?>? confirmed;
          try {
            final reply = await _command('primaryContinueVacant', {
              ...key.wire,
              ...vacancy.wire,
              'primaryTraversal': sample.traversal,
              'structuralSequence': sample.sequence,
            });
            if (_deferredContinue(reply)) return;
            if (reply['token'] == _token && reply['drained'] == true) {
              confirmed = reply;
            }
          } catch (_) {
            // Lost or refused vacant reservation: preserve cleanup-only Close.
          }
          _fenceInput();
          await _close(
            drainedSingle: confirmed,
            read: confirmed != null && !confirmed.containsKey('status')
                ? (wire) => cursor = read(wire)
                : null,
          );
        }

        try {
          await (_closing = reserve());
          return drained ? (cursor: cursor) : null;
        } finally {
          _closing = null;
          _pairBusy = false;
        }
      },
    );
  }

  @override
  bool get cueBlocksNaturalCutoff =>
      _hasCueContact ||
      _accepted?.cueAudition == true ||
      _peer?._sample?.cueAudition == true;

  Future<bool>? _naturalAttempt;
  @override
  SignedNaturalCutoff? captureNaturalCutoff(MixClip ended) {
    final split = headphoneOutput != null;
    // Legacy stereo has no physical CUE producer. A CUE-capable original A
    // must reserve even if Dart has not polled the Down yet.
    if (!split && (!_supportsTransportCue || !identical(ended, clip))) {
      return null;
    }
    final owed = _queueEnd;
    bool returned = false;
    Future<bool> attempt(void Function() whenRetryable) async {
      if (owed == null ||
          !identical(owed, _queueEnd) ||
          !identical(clip, ended) ||
          !owed.current() ||
          !owed.published) {
        return false;
      }
      if (cueBlocksNaturalCutoff) {
        owed.retry = whenRetryable; // A local down raced completion delivery.
        return false;
      }
      final current = _accepted!;
      final reply = await _command('close', {
        'terminalObservation': true,
        if (owed.deferred)
          'deferredCutoffSequence': owed.sample.sequence
        else
          'observedCutoffSequence': owed.sample.sequence,
      });
      if (reply['token'] == _token &&
          reply['drained'] == false &&
          reply['status'] == 'deferred') {
        // Nonadmission keeps the lease live, but only a current native CUE
        // veto can return this particular EOF to the poller.
        if (reply.length == 3) {
          if (identical(owed, _queueEnd)) _queueEnd = null;
          return false;
        }
        if (reply.length != 4 ||
            reply['deferredCutoffSequence'] is! int ||
            reply['deferredCutoffSequence'] != owed.sample.sequence) {
          throw _badReceipt();
        }
        owed.deferred = true;
        owed.retry = whenRetryable;
        return false;
      }
      if (reply['token'] != _token || reply['drained'] != true) {
        throw _badReceipt();
      }
      returned = identical(owed, _queueEnd) &&
          owed.current() &&
          (split
              ? _isReturnedNaturalMaster(reply['terminal'], current)
              : _isDrainedStereoEnd(reply['snapshot'], current));
      _fenceInput(); // Only a confirmed drain retires the poll and the visit.
      await _close(drainedSingle: reply);
      return true;
    }

    return (
      splitOutput: split,
      tryClose: (whenRetryable) {
        if (_naturalAttempt != null) return Future.value(false);
        return _naturalAttempt =
            attempt(whenRetryable).catchError((Object error) {
          // Park on the wire is an unconditional native drain. An ambiguous
          // stereo reservation must fence local input until explicit cleanup.
          if (!split) _fenceInput();
          throw error;
        }).whenComplete(() => _naturalAttempt = null);
      },
      qualifiesEnd: () =>
          drained && returned && owed?.intent?.current() == true,
    );
  }

  bool _deferredContinue(Map<Object?, Object?> reply) =>
      reply.length == 3 &&
      reply['token'] == _token &&
      reply['drained'] == false &&
      reply['status'] == 'deferred';

  void _fenceInput() {
    _queueEnd = null;
    parked = true;
    _revision++;
    _poll?.cancel();
    clock.setPlaying(false);
  }

  @override
  void park() {
    if (parked) return;
    _fenceInput();
    if (_token != null) {
      _parkReply = _command(
        'park',
      ).then<void>((_) {}, onError: (Object _, StackTrace __) {});
    }
  }

  @override
  Future<void> close() {
    park(); // Explicit retirement is unconditional, including after a veto.
    return _closeOnce();
  }

  Future<void> _closeOnce({bool recoverPrepare = false}) async {
    if (_naturalAttempt case final pending?) {
      try {
        await pending;
      } catch (_) {/* Explicit cleanup may recover a lost drain. */}
    }
    if (drained) return;
    return _closing ??= _close(
      recoverPrepare: recoverPrepare,
    ).whenComplete(() => _closing = null);
  }

  Future<void> _close({
    Map<Object?, Object?>? drainedSingle,
    Map<Object?, Object?>? drainedPair,
    bool recoverPrepare = false,
    void Function(Object?)? read,
  }) async {
    await _parkReply;
    if (_token != null) {
      bool drainedReply(Map<Object?, Object?> reply) =>
          reply['token'] == _token && reply['drained'] == true;
      final reply = drainedPair ?? drainedSingle ?? await _command('close');
      if (!drainedReply(reply)) throw _badReceipt();
      final snapshot = reply['snapshot'];
      final freeze =
          _activated && !_legacyAFrozen && identical(clock.clip, clip);
      final played = _played;
      final needsEpoch =
          played?.needsTransportEpoch == true && _initialPlayed?._floor != null;
      if ((freeze || needsEpoch) && snapshot is Map<Object?, Object?>) {
        try {
          final sample = _readSample(snapshot);
          if (needsEpoch) {
            // A lost Activate can leave this exact transport snapshot as the
            // only independent epoch proof. A bare drain is not such proof.
            final assignment = _int(snapshot, 'assignmentSequence', min: 1);
            if (assignment <= sample.traversal) {
              _initialPlayed?.observeAssignment(sample.epoch, assignment);
              played!.observeEpoch(sample.epoch);
            }
          }
          if (freeze && _follows(sample)) clock.freeze(sample);
        } on StateError {
          /* Optional cursor cannot invalidate drain. */
        }
      }
      if (drainedPair == null) {
        read?.call(reply['vacantTerminal']);
      } else if (!reply.containsKey('vacantTerminal') &&
          !reply.containsKey('snapshot')) {
        read?.call(reply['terminal']);
      }
    } else if (_preparePossiblyEntered) {
      if (!recoverPrepare) {
        throw StateError('Signed Queue Prepare outcome is uncertain');
      }
      final receipt = await _call('recoverPrepare', _prepareKey);
      if (!_settlesPrepare(receipt)) throw _badReceipt();
      _preparePossiblyEntered = false;
    }
    _played?.closeVerified();
    for (final pin in _pins.toList()) {
      await _releasePin(pin);
    }
    drained = true;
    // Active subscribers belong to PlaybackEngine and are rebound on release.
    await clock.dispose();
    await _errors.close();
    onDrained?.call();
  }

  Future<void> _releasePin(PlaybackCacheLease pin) async {
    await pin.release();
    _pins.remove(pin);
  }

  static Future<Map<Object?, Object?>> _call(
    String method,
    Map<String, Object> args,
  ) async =>
      await MacosSignedQueueTransport._channel
          .invokeMapMethod<Object?, Object?>(method, args)
          .timeout(const Duration(seconds: 3)) ??
      (throw _badReceipt());

  Future<Map<Object?, Object?>> _command(
    String method, [
    Map<String, Object> args = const {},
  ]) =>
      _call(method, {'token': _token!, ...args});

  static String? _tokenFrom(Map<Object?, Object?> reply) =>
      switch (reply['token']) {
        final String token when token.isNotEmpty => token,
        _ => null,
      };

  void _checkIdentity(Map<Object?, Object?> reply) {
    if (_token == null ||
        reply['token'] != _token ||
        reply['sourceId'] != sourceId ||
        reply['generation'] != generation) {
      throw _badReceipt();
    }
  }

  _Sample _readSample(Map<Object?, Object?> reply) {
    _checkIdentity(reply);
    if (_assignment != null &&
        _int(reply, 'assignmentSequence') != _assignment) {
      throw _badReceipt();
    }
    return _parseSample(reply, extent);
  }

  static _Sample _parseSample(
    Map<Object?, Object?> reply,
    _QueueDeckExtent extent,
  ) {
    if (reply['sourceRateHz'] != extent.rateHz ||
        reply['sourceFrames'] != extent.frames) {
      throw _badReceipt();
    }
    final frame = reply['sourceFrame'];
    if (frame is! num ||
        !frame.isFinite ||
        frame < 0 ||
        frame > extent.frames) {
      throw _badReceipt();
    }
    final traversal = _int(reply, 'traversalRevision', min: 1);
    final sequence = _int(reply, 'structuralSequence', min: traversal);
    final eof = _flag(reply, 'eof');
    final count = _int(reply, 'naturalEndCount');
    if (eof &&
        (count == 0 ||
            frame != extent.frames ||
            _flag(reply, 'playing') ||
            _flag(reply, 'rendererPlaying'))) {
      throw _badReceipt();
    }
    return _Sample(
      frame: frame.toDouble(),
      rate: extent.rateHz,
      playing: _flag(reply, 'playing'),
      rendererPlaying: _flag(reply, 'rendererPlaying'),
      cueAudition: reply['cueAudition'] == true,
      settledJogContact:
          reply['jogSettled'] == true && reply['settledJogContact'] is int
              ? reply['settledJogContact'] as int
              : null,
      ready: _flag(reply, 'ready') && !_flag(reply, 'missingPcm'),
      epoch: _int(reply, 'outputEpoch', min: 1),
      traversal: traversal,
      eof: eof,
      endCount: count,
      sequence: sequence,
      rendered: _int(reply, 'renderedFrames'),
      appliedPlaySequence: _readPlaySequence(reply),
    );
  }

  static int? _readPlaySequence(Map<Object?, Object?> reply) {
    final value = reply['appliedPlaySequence'];
    return value is int ? value : null;
  }

  static int _int(Map<Object?, Object?> reply, String field, {int min = 0}) {
    final value = reply[field];
    if (value is! int || value < min) throw _badReceipt();
    return value;
  }

  static bool _flag(Map<Object?, Object?> reply, String field) {
    final value = reply[field];
    if (value is! bool) throw _badReceipt();
    return value;
  }

  static StateError _badReceipt() => StateError('Invalid signed queue receipt');

  @override
  void cancelPreparation() => park();
  @override
  Future<void> load(
    TimelineModel model, {
    bool preserveActivePlayback = false,
    Map<String, String> expectedSourceHashes = const {},
    int? initialPositionMs,
  }) async =>
      throw UnsupportedError('Signed transport owns one selected occurrence');
  @override
  Future<StemGainAcknowledgement> setStemGain(
    String queueItemId,
    String channel,
    double gain, {
    int rampMs = 8,
  }) async =>
      throw UnsupportedError('Signed queue has no stem mixer');
  @override
  Future<void> clearStemOverrides(String queueItemId) async =>
      throw UnsupportedError('Signed queue has no stem mixer');
}

class _Sample {
  const _Sample({
    required this.frame,
    required this.rate,
    required this.playing,
    required this.rendererPlaying,
    required this.cueAudition,
    required this.ready,
    required this.epoch,
    required this.traversal,
    required this.eof,
    required this.endCount,
    required this.sequence,
    required this.rendered,
    this.appliedPlaySequence,
    this.settledJogContact,
  });
  final int? settledJogContact;
  final int? appliedPlaySequence;
  final double frame;
  final int rate, epoch, traversal, endCount, sequence, rendered;
  final bool playing, rendererPlaying, cueAudition, ready, eof;
}

/// Projection only; no wall-clock extrapolation and no endpoint-based EOF.
class _SignedQueueClock implements TimelineClock {
  _SignedQueueClock(
    this.clip,
    this.transport,
    this._seek,
    void Function() onListen,
  ) : _completed = StreamController<void>.broadcast(onListen: onListen);
  MixClip clip;
  final Future<void> Function(bool) transport;
  final Future<void> Function(int) _seek;
  final _positions = StreamController<int>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _buffering = StreamController<bool>.broadcast();
  final StreamController<void> _completed;
  int _position = 0, _anchorMs = 0, _endCount = 0;
  double _anchorFrame = 0;
  bool _running = false, _held = false;

  void anchor(int global, double frame) {
    _anchorMs = global;
    _anchorFrame = frame;
  }

  void follow(MixClip next) {
    clip = next;
    anchor(next.timelineStartMs, 0);
    _endCount = 0;
  }

  void setPlaying(bool playing) {
    if (playing == _running) return;
    _running = playing;
    _playing.add(playing);
  }

  int _project(_Sample sample) => sample.eof && !sample.playing
      ? clip.timelineEndMs
      : _positionForFrame(sample.frame, sample.rate);

  int _positionForFrame(double frame, int rate) => frame == _anchorFrame
      ? _anchorMs
      : (clip.timelineStartMs + (frame * 1000 / rate).floor()).clamp(
          clip.timelineStartMs,
          clip.timelineEndMs - 1,
        );

  void accept(_Sample sample, {bool allowCompletion = true}) {
    // The signed deck can sound during a cue audition without starting (or
    // advancing) a Queue listen. The renderer still owns the actual cursor.
    if (sample.cueAudition) return;
    final position = _project(sample);
    if (position != _position) {
      _position = position;
      _positions.add(position);
    }
    setPlaying(sample.playing);
    final held = sample.playing && !sample.ready;
    if (held != _held) {
      _held = held;
      _buffering.add(held);
    }
    // Count is native and monotonic within this assignment. A new traversal
    // may carry an old count without carrying its EOF receipt.
    if (sample.eof && !sample.playing && sample.endCount > _endCount) {
      _endCount = sample.endCount;
      if (allowCompletion) _completed.add(null);
    }
  }

  void freeze(_Sample sample) {
    if (!sample.cueAudition) _position = _project(sample);
  }

  @override
  int durationMs = 0;
  @override
  int get positionMs => _position;
  @override
  bool get isPlaying => _running;
  @override
  bool get isBufferingHeld => _held;
  @override
  bool get isScrubbing => false;
  @override
  double get rate => 1;
  @override
  Stream<int> get positionMsStream => _positions.stream;
  @override
  Stream<int> get voiceSyncPositionMsStream => const Stream.empty();
  @override
  Stream<bool> get isPlayingStream => _playing.stream;
  @override
  Stream<bool> get isBufferingHeldStream => _buffering.stream;
  @override
  Stream<void> get completedStream => _completed.stream;
  @override
  Stream<int> get scrubCommittedStream => const Stream.empty();
  @override
  Future<void> play() => transport(true);
  @override
  Future<void> pause() => transport(false);
  @override
  Future<void> seek(int globalMs) => _seek(globalMs);
  @override
  void holdForBuffering() => throw UnsupportedError('Runner owns readiness');
  @override
  void releaseHold({bool syncVoices = true}) {}
  @override
  void beginScrub() => throw UnsupportedError('Return to legacy before scrub');
  @override
  void updateScrub(int globalMs) => beginScrub();
  @override
  Future<void> endScrub(int globalMs) async => beginScrub();

  @override
  Future<void> dispose() async {
    await _positions.close();
    await _playing.close();
    await _buffering.close();
    await _completed.close();
  }
}
