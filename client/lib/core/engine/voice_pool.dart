import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../audio/signed_audio_url_service.dart';
import '../cache/playback_cache_manager.dart';
import 'engine_audio_source_resolver.dart';
import 'tempo_automation.dart';
import 'timeline_clock.dart';
import 'timeline_model.dart';
import 'voice.dart';

enum DriftCorrectionKind { speedNudge, hardSeek }

/// A rejected seek on an exact authored remote decoder, not a signer error.
final class AuthoredSeekRejection implements Exception {
  const AuthoredSeekRejection(this.cueId, this.cause);
  final String cueId;
  final Object cause;

  @override
  String toString() => cause.toString();
}

/// A single observation of one loaded source, not a playback or byte lease.
/// Observation never occupies scheduling or native mutation queues.
class VoiceSourceReadCapture {
  VoiceSourceReadCapture._(this._voice, this._isCurrent);

  final Voice _voice;
  final bool Function() _isCurrent;
  bool _used = false;

  Future<T> read<T>(Future<T> Function(Voice) observe) async {
    if (_used) throw StateError('native-readback-stale');
    _used = true;
    if (!_isCurrent()) throw StateError('native-readback-stale');
    final result = await observe(_voice);
    if (!_isCurrent()) throw StateError('native-readback-stale');
    return result;
  }
}

/// One admitted remote assignment, including its selection incarnation.
final class VoicePlayAlongCapture {
  VoicePlayAlongCapture._(this.binding, this.lifetime, this._current,
      this._ready, this._seekSettled, this._readinessEpoch, this._voice);

  final SignedAudioSourceBinding binding;
  final Object lifetime;
  final bool Function() _current;
  final bool Function() _ready;
  final bool Function() _seekSettled;
  final int Function() _readinessEpoch;
  final Voice _voice;

  /// Transient decoder readiness does not change the loaded assignment.
  int get readinessEpoch => _readinessEpoch();
  bool get isCurrent => _current();
  bool get isReady => isCurrent && _ready();
  bool get canSeek => isReady && _seekSettled();
  int? get durationMs => _voice.currentDurationMs;
}

class DriftCorrectionEvent {
  const DriftCorrectionEvent({
    required this.clipId,
    required this.kind,
    required this.globalMs,
    required this.expectedLocalMs,
    required this.driftMs,
  });

  final String clipId;
  final DriftCorrectionKind kind;
  final int globalMs;
  final int expectedLocalMs;
  final int driftMs;
}

class VoicePool {
  VoicePool({
    required TimelineClock clock,
    required VoiceFactory voiceFactory,
    EngineAudioSourceResolver resolver =
        const DirectEngineAudioSourceResolver(),
    int maxVoices = TimelineModel.maxConcurrentVoices,
    int warmSpareVoices = 1,
    Duration prepareTimeout = const Duration(milliseconds: 900),
    Duration lookAhead = const Duration(seconds: 8),
    Duration driftCheckInterval = const Duration(seconds: 2),
    // Resync is a hard player seek, so keep it for obvious drift only. Small
    // per-player position jitter is less harmful than audible stop/start seeks.
    Duration driftSpeedNudgeThreshold = const Duration(milliseconds: 150),
    Duration driftSpeedNudgeDuration = const Duration(milliseconds: 350),
    Duration driftCorrectionThreshold = const Duration(milliseconds: 500),
    Duration driftCorrectionCooldown = const Duration(seconds: 8),
    Duration gainUpdateInterval = const Duration(milliseconds: 100),
  })  : _clock = clock,
        _voiceFactory = voiceFactory,
        _resolver = resolver,
        _maxVoices = math.min(maxVoices, TimelineModel.maxConcurrentVoices),
        _warmSpareVoices = math.max(0, warmSpareVoices),
        _prepareTimeout = prepareTimeout,
        _lookAhead = lookAhead,
        _driftCheckInterval = driftCheckInterval,
        _driftSpeedNudgeThreshold = driftSpeedNudgeThreshold,
        _driftSpeedNudgeDuration = driftSpeedNudgeDuration,
        _driftCorrectionThreshold = driftCorrectionThreshold,
        _driftCorrectionCooldown = driftCorrectionCooldown,
        _gainUpdateInterval = gainUpdateInterval;

  final TimelineClock _clock;
  final VoiceFactory _voiceFactory;
  final EngineAudioSourceResolver _resolver;
  final int _maxVoices;
  final int _warmSpareVoices;
  final Duration _prepareTimeout;
  // Ordinary preparation's soft late-join budget is not a failure deadline
  // for a cold signed load. Selected renewal shares this longer ACK budget.
  static const _renewalLoadTimeout = Duration(seconds: 15);
  final Duration _lookAhead;
  final Duration _driftCheckInterval;
  final Duration _driftSpeedNudgeThreshold;
  final Duration _driftSpeedNudgeDuration;
  final Duration _driftCorrectionThreshold;
  final Duration _driftCorrectionCooldown;
  final Duration _gainUpdateInterval;

  final Map<String, Voice> _activeVoices = {};
  final Map<String, MixClip> _activeClips = {};
  final Map<String, _LoadedSourceIdentity> _activeSourceIdentities = {};
  final Map<Voice, _VoiceSourceOwner> _sourceOwners = {};
  final Map<Voice, Future<void>> _nativeTails = {};

  Future<void> _nativeMutation(Voice voice, Future<void> Function() action) {
    final next =
        (_nativeTails[voice] ?? Future<void>.value()).then((_) => action());
    _nativeTails[voice] =
        next.then((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  final List<Voice> _idleVoices = [];
  final List<Voice> _allVoices = [];
  final List<StreamSubscription> _subscriptions = [];
  final Map<Voice, StreamSubscription<VoiceEvent>> _voiceSubscriptions = {};
  final Map<Voice, _PlaybackTuningState> _voiceTuning = {};
  // Last gain actually pushed to each voice. The gain timer runs at 100ms,
  // so a flat envelope used to cost a platform-channel round trip every
  // 100ms per voice for a value the player already had.
  final Map<Voice, double> _voiceGain = {};
  // Retirement must remain able to mute/unload while a gain ACK is pending.
  // Reuse and disposal, unlike stop, drain those old controls first.
  final Map<Voice, Future<void>> _gainDrains = {};
  final Map<String, VoiceEventKind> _voiceStatus = {};
  final Map<String, MixClip> _terminalClips = {};
  final Map<String, int> _lastDriftCorrectionMs = {};
  int _driftSeekRevision = 0;
  final Set<String> _capacityEvictedClipIds = {};
  final Set<String> _pitchFallbackClipIds = {};
  final _voiceStatusController =
      StreamController<Map<String, VoiceEventKind>>.broadcast();
  final _driftCorrectionController =
      StreamController<DriftCorrectionEvent>.broadcast();
  final _pitchFallbackController = StreamController<Set<String>>.broadcast();

  TimelineModel _model = TimelineModel();
  Timer? _driftTimer;
  Timer? _gainTimer;
  Future<void>? _levelUpdateDrain;
  int? _pendingLevelUpdateMs;
  Future<void> _syncChain = Future<void>.value();
  int _parkedLeavingDrains = 0;
  int _detachedRenewalDrains = 0;
  Completer<void>? _leavingChanged;
  Future<void>? _stopFuture;
  Future<void>? _disposeFuture;
  int _generation = 0;
  int _modelRevision = 0;
  int _pendingReadValidations = 0;
  int _readMappingRevision = 0;
  bool _started = false;
  bool _coordinatedResumeInProgress = false;
  Object? _transportHold;
  bool _suppressClockSync = false;
  bool _skipNextClockPositionSync = false;
  bool _sourceRenewalPending = false;
  bool _authoredRenewalPending = false;

  bool get _isAuthored => _model.clips.firstOrNull?.authoredArrangement == true;

  int? get _seekRevision {
    final clock = _clock;
    return clock is DefaultTimelineClock ? clock.seekRevision : null;
  }

  bool _authoredDemandCurrent(MixClip clip, int? seekRevision) =>
      !clip.authoredArrangement ||
      (_seekRevision == seekRevision &&
          !_clock.isScrubbing &&
          clip.isActiveAt(_clock.positionMs) &&
          (clip.authoredAuthScope?.isCurrent ?? true) &&
          (clip.signedSource?.authScope.isCurrent ?? true));

  TimelineModel get model => _model;
  Map<String, Voice> get activeVoices => Map.unmodifiable(_activeVoices);
  Map<String, MixClip> get activeClips => Map.unmodifiable(_activeClips);
  int get activeVoiceCount => _activeVoices.length;

  bool _loadAcknowledged(String clipId, Voice voice) =>
      _sourceOwners[voice]?.sourceAuthorityCurrent == true &&
      voice.isLoaded &&
      _activeSourceIdentities.containsKey(clipId);

  bool _hasStarted(String clipId, Voice voice) {
    final owner = _sourceOwners[voice];
    final observed =
        voice is JustAudioVoice ? voice.observedPlaybackStart : null;
    return owner != null &&
        owner.startedTraversal == owner.traversal &&
        _loadAcknowledged(clipId, voice) &&
        voice.isReady &&
        (observed == null
            ? voice.isPlaying // Legacy backends without the bundled clock read.
            : observed &&
                !owner.startObservationRetired &&
                _clock.isPlaying &&
                !_clock.isScrubbing &&
                owner.startedSeekRevision == _seekRevision) &&
        _voiceStatus[clipId] == VoiceEventKind.ready;
  }

  bool _observeStart(String clipId, Voice voice) {
    if (!_hasStarted(clipId, voice)) return false;
    final owner = _sourceOwners[voice]!;
    owner.observedStartTraversal = owner.traversal;
    return true;
  }

  /// At a synchronous EOF tick the clip is already outside its half-open
  /// range. The decoder may also have completed before this last clock tick.
  bool startedForAdvance(MixClip clip) {
    final active = _activeClips[clip.id];
    final voice = _activeVoices[clip.id];
    // An unrecognized browser backend may still play, but its optimistic
    // playing flag cannot earn radio, even after a completed notification.
    if (kIsWeb &&
        voice is JustAudioVoice &&
        voice.observedPlaybackStart == null) {
      return false;
    }
    final owner = _sourceOwners[voice];
    return active != null &&
        _sameResyncMapping(active, clip) &&
        voice != null &&
        owner != null &&
        owner.startedSeekRevision == _seekRevision &&
        !owner.startObservationRetired &&
        (_hasStarted(clip.id, voice) ||
            (owner.readCompleted &&
                !owner._readFailed &&
                owner.observedStartTraversal == owner.traversal &&
                _loadAcknowledged(clip.id, voice)));
  }

  bool hasStartedCue(String? clipId) {
    final voice = _activeVoices[clipId];
    return clipId != null &&
        voice != null &&
        _model
            .activeClipsAt(_clock.positionMs)
            .any((clip) => clip.id == clipId) &&
        _hasStarted(clipId, voice);
  }

  /// A settled refusal of the active demand, not a missing or unready voice.
  bool isCueStartRefused(String? clipId) {
    if (clipId == null || _voiceStatus[clipId] != VoiceEventKind.error) {
      return false;
    }
    final demand = _model
        .activeClipsAt(_clock.positionMs)
        .where((clip) => clip.id == clipId)
        .firstOrNull;
    if (demand == null) return false;
    final retired = _terminalClips[clipId];
    if (retired != null && _sameAuthoredDemand(retired, demand)) return true;
    final active = _activeClips[clipId];
    return _sourceOwners[_activeVoices[clipId]]?.controlFailure != null &&
        active != null &&
        _sameResyncMapping(active, demand);
  }

  void holdClockForFirstStart() {
    final demanded = _eligibleClips(_model.activeClipsAt(_clock.positionMs));
    if (demanded.any((clip) => _activeVoices.containsKey(clip.id)) &&
        !demanded.any((clip) => hasStartedCue(clip.id))) {
      _clock.holdForBuffering();
    }
  }

  Iterable<MixClip> _eligibleClips(Iterable<MixClip> active) =>
      active.where((clip) => clip.borrowedSourceCurrent).take(_maxVoices);

  int get generation => _generation;
  bool get hasPitchFallback => _pitchFallbackClipIds.isNotEmpty;
  Set<String> get pitchFallbackClipIds =>
      Set.unmodifiable(_pitchFallbackClipIds);

  /// Renderer status and source-mapping settlement; a map may be repeated.
  Stream<Map<String, VoiceEventKind>> get voiceStatusStream =>
      _voiceStatusController.stream;
  Stream<DriftCorrectionEvent> get driftCorrectionStream =>
      _driftCorrectionController.stream;
  Stream<Set<String>> get pitchFallbackClipIdsStream =>
      _pitchFallbackController.stream;

  /// Captures the exact loaded owner; labels alone never authorize a read.
  VoiceSourceReadCapture? captureSingleSourceRead(
      String clipId, String? queueItemId, String trackId) {
    final voice = _activeVoices[clipId];
    final clip = _activeClips[clipId];
    final owner = _sourceOwners[voice];
    final scope = owner?.readScope;
    final source = owner?.source;
    final identity = _activeSourceIdentities[clipId];
    bool current() =>
        _started &&
        _stopFuture == null &&
        _disposeFuture == null &&
        _pendingReadValidations == 0 &&
        _activeVoices.length == 1 &&
        identical(_activeVoices[clipId], voice) &&
        identical(_sourceOwners[voice], owner) &&
        owner?.sourceAuthorityCurrent == true &&
        identical(owner?.readScope, scope) &&
        scope != null &&
        !scope.revoked &&
        source != null &&
        identical(owner?.source, source) &&
        identity != null &&
        identical(_activeSourceIdentities[clipId], identity) &&
        voice != null &&
        voice.isLoaded &&
        voice.isReady &&
        _voiceStatus[clipId] == VoiceEventKind.ready &&
        owner?.clipId == clipId &&
        owner?.queueItemId == queueItemId &&
        owner?.trackId == trackId &&
        _activeClips[clipId]?.queueItemId == queueItemId &&
        _activeClips[clipId]?.trackId == trackId;
    if (clip == null || !current()) return null;
    return VoiceSourceReadCapture._(voice!, current);
  }

  /// Capture only the exact loaded ordinary source. Local sources require an
  /// independent pin; remote sources require a separately issued exact URL.
  ResolvedAudioSource? retainSignedQueueRollbackSource(MixClip clip,
      {Uri? remoteUri}) {
    final capture =
        captureSingleSourceRead(clip.id, clip.queueItemId, clip.trackId);
    if (capture == null) return null;
    final source = _sourceOwners[capture._voice]?.source;
    if (source == null || source.uri.toString() != clip.audioSourceRef) {
      return null;
    }
    if (remoteUri != null) {
      return !source.isLocal && source.uri == remoteUri
          ? ResolvedAudioSource.remote(source.uri, source.descriptor)
          : null;
    }
    return source.retainLocalLease();
  }

  /// The normal queue opens its exact signed URI through the direct resolver.
  /// Never qualify a replacement URI, an inferred track ID, or a cache lease.
  VoicePlayAlongCapture? capturePlayAlongVoice(
      String clipId, String queueItemId, SignedAudioSourceBinding binding) {
    final voice = _activeVoices[clipId];
    if (voice == null || _resolver is! DirectEngineAudioSourceResolver) {
      return null;
    }
    final owner = _sourceOwners[voice];
    final source = owner?.source;
    final identity = _activeSourceIdentities[clipId];
    if (owner == null ||
        source == null ||
        identity == null ||
        source.isLocal ||
        source.uri != binding.uri ||
        !identical(owner.signedSource, binding) ||
        owner.queueItemId != queueItemId ||
        owner.trackId != binding.trackId.toString()) {
      return null;
    }
    final lifetime = owner.playAlongLifetime ??= Object();
    bool current() {
      final active = _activeClips[clipId];
      final tuning = _voiceTuning[voice];
      return _started &&
          _stopFuture == null &&
          _disposeFuture == null &&
          _model.isStraightListeningQueue &&
          _clock.rate == 1 &&
          _activeVoices.length == 1 &&
          identical(_activeVoices[clipId], voice) &&
          identical(_sourceOwners[voice], owner) &&
          identical(owner.playAlongLifetime, lifetime) &&
          owner.sourceAuthorityCurrent &&
          !owner.readTerminal &&
          identical(_activeSourceIdentities[clipId], identity) &&
          voice.isLoaded &&
          active != null &&
          active.isActiveAt(_clock.positionMs) &&
          active.queueItemId == queueItemId &&
          identical(active.signedSource, binding) &&
          tuning?.speed == 1 &&
          tuning?.pitchFactor == 1 &&
          // The pinned Darwin JustAudio consumer has no pitch-shift command;
          // at unity speed the source is unshifted even when setPitch refused.
          (tuning?.pitchSupported == true ||
              (!kIsWeb &&
                  defaultTargetPlatform == TargetPlatform.macOS &&
                  voice is JustAudioVoice));
    }

    // A same-source seek enters mapping validation without changing decoder
    // readiness. Do not drop an already accepted document during that seek.
    bool ready() =>
        voice.isReady && _voiceStatus[clipId] == VoiceEventKind.ready;
    bool seekSettled() => _pendingReadValidations == 0;
    if (!current() || !ready() || !seekSettled()) return null;
    return VoicePlayAlongCapture._(binding, lifetime, current, ready,
        seekSettled, () => owner.playAlongReadinessEpoch, voice);
  }

  void _revokeSourceReads({bool terminal = false}) {
    for (final owner in _sourceOwners.values) {
      owner.revokeRead(terminal: terminal);
    }
  }

  bool _sameReadMapping(MixClip a, MixClip b) =>
      a.id == b.id &&
      a.queueItemId == b.queueItemId &&
      a.trackId == b.trackId &&
      a.audioSourceRef == b.audioSourceRef &&
      identical(a.borrowedSourceAuthority, b.borrowedSourceAuthority) &&
      a.timelineStartMs == b.timelineStartMs &&
      a.placement.sourceStartMs == b.placement.sourceStartMs &&
      a.placement.sourceEndMs == b.placement.sourceEndMs &&
      a.placement.sourceDurationMs == b.placement.sourceDurationMs &&
      a.rateAutomation == b.rateAutomation;

  bool _sameAuthoredDemand(MixClip a, MixClip b) =>
      a == b &&
      (!a.authoredArrangement ||
          (identical(a.signedSource, b.signedSource) &&
              identical(a.authoredAuthScope, b.authoredAuthScope)));

  bool _sameResyncMapping(MixClip a, MixClip b) =>
      _sameReadMapping(a, b) &&
      a.authoredArrangement == b.authoredArrangement &&
      identical(a.signedSource, b.signedSource) &&
      identical(a.authoredAuthScope, b.authoredAuthScope);

  bool _sameOrdinaryLateJoinControls(MixClip a, MixClip b) =>
      !a.authoredArrangement &&
      _sameResyncMapping(a, b) &&
      a.envelope == b.envelope &&
      identical(a.cachedQueueMp3Source, b.cachedQueueMp3Source) &&
      a.audioSourceExpiresAt == b.audioSourceExpiresAt;

  // Intent-time revocation precedes queued sync and native awaits, including
  // edit-away/edit-back and transient cardinality changes.
  void _revokeChangedReadMapping(TimelineModel model, int globalMs,
      {bool force = false}) {
    final active = model.activeClipsAt(globalMs).take(_maxVoices).toList();
    final mappingChanged = active.length != _activeClips.length ||
        active.any((clip) =>
            _activeClips[clip.id] == null ||
            !_sameReadMapping(_activeClips[clip.id]!, clip));
    if (force || mappingChanged) {
      _readMappingRevision++;
      _revokeSourceReads();
    }
    // A seek within the same admitted source is not a new lane owner. A real
    // mapping change or proof replacement is, even if it returns to A later.
    if (mappingChanged ||
        !model.isStraightListeningQueue ||
        active.any((clip) => !identical(
            _activeClips[clip.id]?.signedSource, clip.signedSource))) {
      for (final owner in _sourceOwners.values) {
        owner.playAlongLifetime = null;
      }
    }
  }

  void _admitSourceReads() {
    if (!_started ||
        _disposeFuture != null ||
        _sourceRenewalPending ||
        _pendingReadValidations != 0) {
      return;
    }
    for (final entry in _activeVoices.entries) {
      final voice = entry.value;
      final owner = _sourceOwners[voice];
      if (owner == null || owner.readTerminal || owner.source == null) continue;
      final clip = _activeClips[entry.key];
      if (clip == null ||
          owner.clipId != clip.id ||
          owner.queueItemId != clip.queueItemId ||
          owner.trackId != clip.trackId ||
          owner.audioSourceRef != clip.audioSourceRef) {
        continue;
      }
      if (_loadAcknowledged(entry.key, voice) &&
          voice.isReady &&
          _voiceStatus[entry.key] == VoiceEventKind.ready &&
          (owner.readScope == null || owner.readScope!.revoked)) {
        owner.readScope = _SourceReadScope();
      }
    }
  }

  Future<void> start({bool syncInitialPosition = true}) async {
    if (_disposeFuture != null) return;
    await _stopFuture;
    if (_started) return;
    _started = true;
    if (_allVoices.isEmpty) {
      final poolSize = _maxVoices + _warmSpareVoices;
      for (var i = 0; i < poolSize; i++) {
        final voice = _voiceFactory();
        _attachVoice(voice);
        _allVoices.add(voice);
        _markVoiceIdle(voice);
      }
    }
    _subscriptions
      ..add(_clock.voiceSyncPositionMsStream.listen((ms) {
        if (_skipNextClockPositionSync) {
          _skipNextClockPositionSync = false;
          return;
        }
        if (_sourceRenewalPending ||
            _seekingPausedRestore ||
            _clock.isScrubbing) {
          return;
        }
        if (!_suppressClockSync) {
          unawaited(syncAt(ms, clockDriven: true));
        }
      }))
      ..add(_clock.scrubCommittedStream.listen((ms) {
        _driftSeekRevision++;
        if (!_sourceRenewalPending && !_seekingPausedRestore) {
          unawaited(syncAt(ms, forceSeek: true, clockDriven: true));
        }
      }))
      ..add(_clock.isPlayingStream.listen((playing) {
        // The renewal's forced sync owns the pause ACK (and its error).
        if (!playing && !_sourceRenewalPending) unawaited(pauseActive());
      }));
    _driftTimer =
        Timer.periodic(_driftCheckInterval, (_) => unawaited(_checkDrift()));
    _gainTimer = Timer.periodic(
      _gainUpdateInterval,
      (_) => _scheduleActiveVoiceLevels(_clock.positionMs),
    );
    if (syncInitialPosition) await syncAt(_clock.positionMs, forceSeek: true);
  }

  Future<void> loadMix(
    TimelineModel model, {
    bool preserveActivePlayback = false,
  }) async {
    _installSyncModel(model, preserveActivePlayback: preserveActivePlayback);
    await _enqueueSyncAt(
      _clock.positionMs,
      forceSeek: !preserveActivePlayback,
      validateResolvedIdentities: !preserveActivePlayback,
    );
  }

  void _installSyncModel(TimelineModel model,
      {bool preserveActivePlayback = false, bool positionStaged = false}) {
    // Revoke an in-flight synchronization before its queued successor runs.
    final positionMs = _clock.positionMs;
    _revokeChangedReadMapping(model, positionMs,
        force: !preserveActivePlayback);
    final retained = preserveActivePlayback
        ? {
            for (final clip in _eligibleClips(model.activeClipsAt(positionMs)))
              clip.id: clip
          }
        : const <String, MixClip>{};
    for (final entry in _activeVoices.entries) {
      final voice = entry.value;
      if (voice is! JustAudioVoice || voice.observedPlaybackStart == null) {
        continue;
      }
      final active = _activeClips[entry.key];
      final next = retained[entry.key];
      if (active != null && next != null && _sameResyncMapping(active, next)) {
        continue;
      }
      voice.resetPlaybackStartObservation();
      _sourceOwners[voice]
        ?..startObservationRetired = true
        ..observedStartTraversal = null;
    }
    if (preserveActivePlayback) {
      for (final clip in retained.values) {
        final active = _activeClips[clip.id];
        if (active == null) continue;
        final voice = _activeVoices[clip.id];
        final owner = _sourceOwners[voice];
        final join = owner?.lateJoin;
        if (voice != null &&
            join != null &&
            join.modelRevision == _modelRevision &&
            !join.cancelled &&
            _loadAcknowledged(clip.id, voice) &&
            _sameOrdinaryLateJoinControls(active, clip)) {
          // A metadata rebind may race Ready while the soft sync is waiting
          // on a peer. Keep the exact join responsible for seeking and Play.
          join.modelRevision = _modelRevision + 1;
        }
        final resync = owner?.hardResync;
        if (resync != null &&
            resync.modelRevision == _modelRevision &&
            _sameResyncMapping(active, clip)) {
          // Preserve only the exact retained assignment's settlement. An
          // edit away (even followed by an edit back) cannot transfer it.
          resync.modelRevision = _modelRevision + 1;
        }
      }
    }
    _advanceModelRevision();
    _model = model;
    _retireTerminalStatuses(model);
    if (!positionStaged) {
      _skipNextClockPositionSync = true;
      _suppressClockSync = true;
      _clock.durationMs = model.durationMs;
      _suppressClockSync = false;
    }
  }

  /// Runs on the Queue command lane. Parking the clock before any candidate
  /// work denies Play to forced sync, late Ready, and passive clock sync alike.
  Future<bool> prepareSourceRenewal(TimelineModel model, int positionMs,
      {required String cueId,
      required bool Function() commit,
      bool Function()? canLoad,
      bool classifyLoadFailure = false,
      Set<String>? authoredRenewalCueIds}) async {
    if (authoredRenewalCueIds != null) {
      return _prepareAuthoredRenewal(
          model, positionMs, authoredRenewalCueIds, commit, canLoad);
    }
    final incumbent = _model;
    final incumbentMs = _clock.positionMs;
    var ownedModelRevision = _modelRevision;
    int? trialModelRevision;
    bool ownsModel() => _started && ownedModelRevision == _modelRevision;
    var preparedForPublication = false;
    var committed = false;
    _sourceRenewalPending = true;
    _revokeChangedReadMapping(model, positionMs, force: true);
    try {
      await _clock.pause();
      await _syncChain;
      if (!ownsModel()) return false;
      _installSyncModel(model);
      trialModelRevision = ownedModelRevision = _modelRevision;
      if (_clock.positionMs != positionMs) await _clock.seek(positionMs);
      if (!ownsModel() || canLoad?.call() == false) return false;
      await _enqueueSyncAt(_clock.positionMs,
          forceSeek: true,
          validateResolvedIdentities: true,
          renewalCueId: cueId,
          classifyLoadFailure: classifyLoadFailure,
          renewalCanLoad: canLoad);
      if (canLoad?.call() == false) return false;
      preparedForPublication = ownsModel();
      committed = preparedForPublication && commit();
      return committed;
    } finally {
      try {
        if (!committed && ownsModel()) {
          // The old model is still canonical; its old assignment may already
          // be gone. Revoke all trial continuations without loading the
          // incumbent URL or rebuilding any prior voice permissions.
          _generation++;
          _revokeSourceReads(terminal: true);
          _installSyncModel(incumbent);
          ownedModelRevision = _modelRevision;
          for (final entry in _activeVoices.entries.toList()) {
            if (!ownsModel()) break;
            final acknowledgedTrial = trialModelRevision != null &&
                _sourceOwners[entry.value]?.parkedRenewalLoadRevision ==
                    trialModelRevision;
            if (preparedForPublication || acknowledgedTrial) {
              // Authorization can retire after native Load ACK but before
              // publication preparation succeeds. The exact parked trial's
              // native tail owns its unload and lease, not the Queue lane.
              _discardDetachedRenewal(entry.key, entry.value);
            } else {
              await _discardClip(entry.key, entry.value);
            }
          }
          if (ownsModel() && _clock.positionMs != incumbentMs) {
            await _clock.seek(incumbentMs);
          }
          if (ownsModel()) {
            _clock.releaseHold(syncVoices: false);
            _publishStatus();
          }
        }
      } finally {
        _sourceRenewalPending = false;
        if (committed) _admitSourceReads();
      }
    }
  }

  Future<bool> _prepareAuthoredRenewal(
      TimelineModel model,
      int positionMs,
      Set<String> cueIds,
      bool Function() commit,
      bool Function()? canLoad) async {
    final incumbent = _model;
    final revision = _modelRevision;
    final seekRevision = _seekRevision;
    if (_sourceRenewalPending ||
        cueIds.isEmpty ||
        model.durationMs != incumbent.durationMs ||
        model.clips.length != incumbent.clips.length) {
      return false;
    }
    final playable = <String, MixClip>{};
    final silent = <String, MixClip>{};
    // Use the positioned arrangement, not activeClipsAt (audio demand only).
    // Both models have unique clip IDs and canonical start/ID ordering.
    for (var i = 0; i < model.clips.length; i++) {
      final clip = model.clips[i];
      final old = incumbent.clips[i];
      if (!cueIds.contains(clip.id)) {
        if (!_sameAuthoredDemand(old, clip)) return false;
        continue;
      }
      if (!clip.authoredArrangement ||
          !old.authoredArrangement ||
          old.audioUnavailable ||
          !clip.isActiveAt(positionMs) ||
          clip.placement != old.placement ||
          clip.queueItemId != old.queueItemId ||
          clip.rateAutomation != old.rateAutomation) {
        return false;
      }
      if (clip.audioUnavailable) {
        silent[clip.id] = old;
      } else {
        playable[clip.id] = clip;
      }
    }
    if (playable.length + silent.length != cueIds.length) return false;

    bool ownsModel() =>
        revision == _modelRevision && identical(_model, incumbent);
    bool ownsPosition() =>
        _started &&
        ownsModel() &&
        _seekRevision == seekRevision &&
        !_clock.isScrubbing &&
        !_clock.isPlaying &&
        _clock.positionMs == positionMs;
    bool current() => (canLoad?.call() ?? true) && ownsPosition();
    var committed = false;
    final incumbents = <String, _VoiceSourceOwner?>{};
    final silentOwners = <String, (Voice?, _VoiceSourceOwner?)>{};
    bool ownsSilentAssignments() => silentOwners.entries.every((entry) {
          final (voice, owner) = entry.value;
          return identical(_activeVoices[entry.key], voice) &&
              identical(_sourceOwners[voice], owner);
        });
    _sourceRenewalPending = _authoredRenewalPending = true;
    try {
      await _syncChain;
      if (!current()) return false;
      for (final id in playable.keys) {
        final voice = _activeVoices[id];
        incumbents[id] = voice == null ? null : _sourceOwners[voice];
      }
      for (final entry in silent.entries) {
        final id = entry.key;
        final old = entry.value;
        final voice = _activeVoices[id];
        final owner = _sourceOwners[voice];
        final active = _activeClips[id];
        if (voice != null &&
            (owner == null ||
                active == null ||
                !_sameReadMapping(active, old) ||
                owner.clipId != id ||
                owner.queueItemId != old.queueItemId ||
                owner.trackId != old.trackId ||
                owner.audioSourceRef != old.audioSourceRef ||
                !identical(owner.signedSource, old.signedSource))) {
          return false;
        }
        silentOwners[id] = (voice, owner);
      }
      // Only playable replacements enter the parked Load/ACK trial. Missing
      // slots have no Load receipt, and still own their incumbent until commit.
      if (playable.isNotEmpty) {
        await _enqueueSyncAt(positionMs,
            forceSeek: true, authoredTrial: playable, renewalCanLoad: current);
      }
      if (!current() || !ownsSilentAssignments() || !commit()) return false;
      // The Queue guard is consumed by a successful commit. Recheck local
      // ownership instead: a reentrant successor must not lose its voice.
      if (!ownsPosition() || !ownsSilentAssignments()) return false;
      committed = true;
      _model = model;
      _advanceModelRevision();
      _retireTerminalStatuses(model);
      for (final entry in silentOwners.entries) {
        final (voice, _) = entry.value;
        if (voice != null) {
          unawaited(_discardClip(entry.key, voice, preservePeerReads: true));
        }
      }
      if (silentOwners.isNotEmpty) _publishStatus();
      return true;
    } finally {
      if (!committed && ownsModel()) {
        for (final entry in incumbents.entries) {
          final id = entry.key;
          final voice = _activeVoices[id];
          if (voice != null &&
              identical(_activeClips[id], playable[id]) &&
              !identical(_sourceOwners[voice], entry.value)) {
            unawaited(_discardClip(id, voice, preservePeerReads: true));
          } else if (voice == null &&
              identical(_terminalClips[id], playable[id])) {
            _terminalClips.remove(id);
            _voiceStatus.remove(id);
          }
        }
        _publishStatus();
      }
      _sourceRenewalPending = _authoredRenewalPending = false;
      _admitSourceReads();
    }
  }

  /// Replaces timeline metadata without scheduling a voice synchronization.
  ///
  /// Callers must prove that clip placements and source identities are
  /// unchanged. Active voice references are refreshed so later gain/tempo
  /// updates consume the new immutable clips.
  void replaceMixMetadata(TimelineModel model) {
    _revokeChangedReadMapping(model, _clock.positionMs);
    _model = model;
    _retireTerminalStatuses(model);
    final clipsById = {for (final clip in model.clips) clip.id: clip};
    for (final clipId in _activeClips.keys.toList(growable: false)) {
      final clip = clipsById[clipId];
      if (clip != null) _activeClips[clipId] = clip;
    }
    if (_clock.durationMs != model.durationMs) {
      _skipNextClockPositionSync = true;
      _suppressClockSync = true;
      try {
        _clock.durationMs = model.durationMs;
      } finally {
        _suppressClockSync = false;
      }
    }
  }

  bool _seekingPausedRestore = false;

  Future<void> seekPausedRestore(int globalMs,
      {required int durationMs}) async {
    _seekingPausedRestore = true;
    try {
      // Only the clock needs the candidate extent before its Seek ACK. Keep
      // the incumbent scheduling model until the Queue accepts the trial.
      _clock.durationMs = durationMs;
      await _clock.seek(globalMs);
      // Drain the clock broadcast while it has no target scheduling authority.
      await Future<void>.delayed(Duration.zero);
    } finally {
      _seekingPausedRestore = false;
    }
  }

  void installPausedRestoreMix(TimelineModel model) {
    _installSyncModel(model, positionStaged: true);
  }

  void syncPausedRestoreTarget({bool Function()? stillCurrent}) {
    unawaited(_enqueueSyncAt(_clock.positionMs,
            forceSeek: true,
            validateResolvedIdentities: true,
            stillCurrent: stillCurrent)
        .then<void>((_) {}, onError: (Object _, StackTrace __) {}));
  }

  Future<void> syncAt(int globalMs,
      {bool forceSeek = false, bool clockDriven = false}) {
    // Capture at enqueue: a later resume cannot lend authority to this sync.
    final ownsResume =
        _coordinatedResumeInProgress && !(clockDriven && _isAuthored);
    return _enqueueSyncAt(globalMs,
        forceSeek: forceSeek,
        stillCurrent: ownsResume ? _resumeIntent : null,
        clockDriven: clockDriven);
  }

  /// One parked Load of an already-owned source after a failed DJ activation.
  /// Never resolve the retired path, open a peer, or retry with a spare voice.
  Future<bool> prepareSignedQueueRollback(
      MixClip clip, int globalMs, ResolvedAudioSource source,
      {required bool Function() stillCurrent}) {
    final model = _model;
    final revision = _modelRevision;
    final next = _syncChain.then((_) async {
      bool current() =>
          _started &&
          _stopFuture == null &&
          _disposeFuture == null &&
          revision == _modelRevision &&
          clip.borrowedSourceCurrent &&
          _clock.positionMs == globalMs &&
          !_clock.isPlaying &&
          stillCurrent();
      if (!current() ||
          _activeVoices.isNotEmpty ||
          !identical(model.activeClipsAt(globalMs).singleOrNull, clip) ||
          source.uri.toString() != clip.audioSourceRef) {
        return false;
      }
      final voice = _acquireIdleVoice();
      if (voice == null) return false;
      final generation = ++_generation;
      final window = _RenewalLoadWindow(_renewalLoadTimeout);
      try {
        final result = await _prepareWithVoice(
            clip, globalMs, generation, voice,
            renewal: window,
            rollback: (
              current: current,
              retain: () => source.isLocal
                  ? source.retainLocalLease()!
                  : ResolvedAudioSource.remote(source.uri, source.descriptor)
            ));
        if (result.prepared == null) return false;
        final owner = _sourceOwners[voice];
        var ready = false;
        try {
          if (!current()) return false;
          await _commitReady([clip], globalMs, generation,
              modelRevision: revision);
          if (!current()) return false;
          _admitSourceReads();
          ready = captureSingleSourceRead(
                  clip.id, clip.queueItemId, clip.trackId) !=
              null;
          if (ready) _publishStatus();
          return ready;
        } finally {
          if (!ready && identical(_sourceOwners[voice], owner)) {
            await _discardClip(clip.id, voice);
          }
        }
      } finally {
        window.close();
      }
    });
    _syncChain = next.then((_) {}, onError: (_) {});
    return next;
  }

  Future<void> _enqueueSyncAt(int globalMs,
      {bool forceSeek = false,
      bool validateResolvedIdentities = false,
      String? renewalCueId,
      bool classifyLoadFailure = false,
      bool Function()? stillCurrent,
      bool Function()? renewalCanLoad,
      Map<String, MixClip>? authoredTrial,
      bool clockDriven = false}) {
    if (stillCurrent?.call() == false) return Future<void>.value();
    if (authoredTrial == null) {
      _revokeChangedReadMapping(_model, globalMs,
          force: forceSeek || validateResolvedIdentities);
    }
    final seekRevision = _seekRevision;
    final authored = _isAuthored;
    // A queued position belongs to the model intent at request time, not the
    // replacement that may be installed while an earlier native load yields.
    final modelRevision = _modelRevision;
    final validatesRead = forceSeek || validateResolvedIdentities;
    final readMappingRevision = _readMappingRevision;
    if (validatesRead) _pendingReadValidations++;
    final next = _syncChain.then<void>((_) async {
      var admitted = false;
      try {
        if (modelRevision != _modelRevision ||
            (authored &&
                (_seekRevision != seekRevision || _clock.isScrubbing))) {
          return;
        }
        // An authored clock publication wakes the scheduler; it does not
        // authorize its old cursor after another clock receipt.
        await _syncAt(authored && clockDriven ? _clock.positionMs : globalMs,
            forceSeek: forceSeek,
            validateResolvedIdentities: validateResolvedIdentities,
            renewalCueId: renewalCueId,
            classifyLoadFailure: classifyLoadFailure,
            stillCurrent: stillCurrent,
            renewalCanLoad: renewalCanLoad,
            authoredTrial: authoredTrial,
            seekRevision: seekRevision,
            clockDriven: clockDriven);
        admitted = modelRevision == _modelRevision &&
            readMappingRevision == _readMappingRevision &&
            stillCurrent?.call() != false;
      } finally {
        if (validatesRead) _pendingReadValidations--;
        if (admitted) {
          _admitSourceReads();
          // Ready can precede the seek ACK. A paused consumer has no next
          // clock event to retry capture after the latest validation drains.
          if (validatesRead &&
              _pendingReadValidations == 0 &&
              _started &&
              _stopFuture == null &&
              _disposeFuture == null) {
            _publishStatus();
          }
        }
      }
    });
    _syncChain = next.then((_) {}, onError: (_) {});
    return next;
  }

  Future<void> _syncAt(int globalMs,
      {bool forceSeek = false,
      bool validateResolvedIdentities = false,
      String? renewalCueId,
      bool classifyLoadFailure = false,
      bool Function()? stillCurrent,
      bool Function()? renewalCanLoad,
      Map<String, MixClip>? authoredTrial,
      required int? seekRevision,
      required bool clockDriven}) async {
    if (!_started ||
        stillCurrent?.call() == false ||
        renewalCanLoad?.call() == false) {
      return;
    }
    final generation = ++_generation;
    final modelRevision = _modelRevision;
    final authored = _isAuthored;
    final selective = authoredTrial != null;
    bool isCurrent() =>
        generation == _generation &&
        modelRevision == _modelRevision &&
        stillCurrent?.call() != false &&
        (!authored || (_seekRevision == seekRevision && !_clock.isScrubbing)) &&
        (!selective || renewalCanLoad?.call() != false);
    _capacityEvictedClipIds.clear();
    final initialAuthoredAdmission =
        !selective && authored && renewalCueId != null;
    bool requiresRenewedVoice(String id) =>
        selective || initialAuthoredAdmission || id == renewalCueId;
    final renewalWindow = renewalCueId == null && !selective
        ? null
        : _RenewalLoadWindow(_renewalLoadTimeout,
            canLoad: renewalCanLoad,
            classifyLoadFailure: classifyLoadFailure,
            preservePeers: selective);
    final active = authoredTrial?.values.toList(growable: false) ??
        _eligibleClips(_model.activeClipsAt(globalMs)).toList(growable: false);
    final activeIds = active.map((clip) => clip.id).toSet();
    if (authored && !selective) {
      final liveMs = _clock.positionMs;
      _terminalClips.removeWhere((id, clip) {
        if (!clip.authoredArrangement || clip.isActiveAt(liveMs)) return false;
        _voiceStatus.remove(id);
        return true;
      });
    }
    final hold = forceSeek && _clock.isPlaying && _clock.positionMs == globalMs
        ? _beginTransportHold()
        : null;
    var settled = false;

    try {
      if (forceSeek) {
        // Preparation can retire a failed voice while another pause yields.
        // A snapshot protects iteration; assignment checks protect its contents.
        final entries = _activeVoices.entries.toList(growable: false);
        for (final entry in entries) {
          if (!isCurrent()) return;
          if (selective && !activeIds.contains(entry.key)) continue;
          final voice = entry.value;
          final owner = _sourceOwners[voice];
          if (!_isCurrentVoice(entry.key, voice, generation)) continue;
          owner?.lateJoin?.cancel();
          if (_activeSourceIdentities[entry.key] == null &&
              owner?.preparingAuthoredSource == null) {
            continue;
          }
          if (!requiresRenewedVoice(entry.key) &&
              owner?.preparingAuthoredSource != null) {
            continue;
          }
          try {
            await voice.pause();
          } catch (_) {
            // Native control errors need not emit a processing error. Retire
            // only the owner submitted to native, never a later replacement.
            owner?.revokeRead(terminal: true);
            rethrow;
          }
          if (!isCurrent() ||
              !_isCurrentVoice(entry.key, voice, generation) ||
              !identical(_sourceOwners[voice], owner)) {
            continue;
          }
          await _setVoiceVolume(voice, 0);
        }
        if (!isCurrent()) return;
      }

      if (!selective) {
        await _releaseLeaving(activeIds,
            stillCurrent: isCurrent,
            requiredSlots: active
                .where((clip) => !_activeVoices.containsKey(clip.id))
                .length);
      }
      if (!isCurrent()) return;
      await _releaseChangedSources(active,
          generation: generation,
          forceSeek: forceSeek,
          validateResolvedIdentities: validateResolvedIdentities,
          stillCurrent: stillCurrent,
          requiresRenewedVoice: requiresRenewedVoice,
          renewalWindow: renewalWindow);
      if (!isCurrent()) return;

      final prepareTasks = <(MixClip, Future<_PreparedVoice?>, bool)>[];
      for (final clip in active) {
        if (!isCurrent()) return;
        final existing = _activeVoices[clip.id];
        if (existing != null) {
          _activeClips[clip.id] = clip;
          if (forceSeek) {
            await _seekBeforePlayback(
              clip,
              existing,
              globalMs,
              generation,
              seekRevision,
              handleAuthoredFailure: clockDriven,
            );
          }
          continue;
        }
        final terminal = _terminalClips[clip.id];
        if (!forceSeek && terminal != null) {
          if (clip.authoredArrangement && _sameAuthoredDemand(terminal, clip)) {
            continue;
          }
          // A new cache grant (even for identical path bytes) is new demand.
          final cached = clip.cachedQueueMp3Source;
          if (clockDriven &&
              !clip.authoredArrangement &&
              cached?.localReadCurrent == false &&
              identical(terminal.cachedQueueMp3Source, cached)) {
            continue;
          }
        }
        final requiresAck = requiresRenewedVoice(clip.id);
        prepareTasks.add((
          clip,
          _prepareNewVoice(clip, globalMs, generation,
              stillCurrent: stillCurrent,
              renewal: requiresAck ? renewalWindow : null,
              seekRevision: seekRevision,
              clockDriven: clockDriven),
          requiresAck,
        ));
      }

      if (prepareTasks.isNotEmpty) {
        try {
          await Future.wait(prepareTasks.map((entry) {
            final (clip, prepare, requiresAck) = entry;
            // Ordinary sync may late-join on timeout. A selected renewal
            // needs its actual load ACK before it can publish.
            return requiresAck
                ? prepare
                : prepare.timeout(_prepareTimeout, onTimeout: () {
                    if (!clip.authoredArrangement && isCurrent()) {
                      final voice = _activeVoices[clip.id];
                      if (voice != null && !voice.isPlaying) {
                        _sourceOwners[voice]?.needsOrdinaryJoinAlignment = true;
                      }
                    }
                    return null;
                  });
          }));
        } catch (error, stack) {
          // Force synchronization already paused/muted surviving assignments.
          // Restore only current peers before returning the preparation error;
          // a secondary control failure must not replace that original object.
          try {
            if (!selective) {
              await _commitReady(active, globalMs, generation,
                  modelRevision: modelRevision, seekRevision: seekRevision);
            }
          } catch (_) {
            // The preparation failure remains the awaited operation's cause.
          }
          if (isCurrent()) {
            _updateBufferingHold();
          }
          Error.throwWithStackTrace(error, stack);
        }
        if (!isCurrent()) return;
      }

      await _commitReady(active, globalMs, generation,
          modelRevision: modelRevision, seekRevision: seekRevision);
      if (!isCurrent()) return;
      if (renewalCanLoad?.call() == false) return;
      final requiredIds = selective || initialAuthoredAdmission
          ? activeIds
          : {if (renewalCueId != null) renewalCueId};
      for (final requiredId in requiredIds) {
        final voice = _activeVoices[requiredId];
        final owner = _sourceOwners[voice];
        final clip = _activeClips[requiredId];
        if (!activeIds.contains(requiredId) ||
            clip == null ||
            voice == null ||
            !voice.isLoaded ||
            owner == null ||
            owner.source == null ||
            !identical(owner.signedSource, clip.signedSource) ||
            _activeSourceIdentities[requiredId] == null ||
            _voiceStatus[requiredId] == VoiceEventKind.error) {
          throw StateError('Renewed source did not acknowledge load');
        }
      }
      if (!selective) {
        _lateJoinTimedOut(active, globalMs, generation, seekRevision,
            clockDriven: clockDriven);
        _warmLookAhead(globalMs, activeIds);
      }
      settled = true;
    } finally {
      renewalWindow?.close();
      _finishTransportHold(hold, settled: settled, syncVoicesOnAbort: true);
    }
  }

  Future<void> stop() {
    _revokeSourceReads();
    final pending = _stopFuture;
    if (pending != null) return pending;
    late final Future<void> stopping;
    stopping = _stop().whenComplete(() {
      if (identical(_stopFuture, stopping)) _stopFuture = null;
    });
    return _stopFuture = stopping;
  }

  Future<void> _stop() async {
    _generation += 1;
    _started = false;
    _wakeLeavingSync();
    _coordinatedResumeInProgress = false;
    _transportHold = null;
    _pendingLevelUpdateMs = null;
    final levelUpdateDrain = _levelUpdateDrain;
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
    _driftTimer?.cancel();
    _gainTimer?.cancel();
    _driftTimer = null;
    _gainTimer = null;
    try {
      if (levelUpdateDrain != null) await levelUpdateDrain;
    } finally {
      try {
        await _releaseLeaving(const {});
        _voiceStatus.clear();
        _terminalClips.clear();
      } finally {
        _clearPitchFallbacks();
        _clock.releaseHold();
        _publishStatus();
      }
    }
  }

  Future<void> playActiveFromClock() {
    final next = _syncChain.then((_) => _setActivePlayback(true));
    _syncChain = next.then((_) {}, onError: (_) {});
    return next;
  }

  bool Function()? _resumeIntent;

  void beginCoordinatedResume({bool Function()? stillCurrent}) {
    _resumeIntent = stillCurrent;
    _coordinatedResumeInProgress = true;
  }

  void endCoordinatedResume() {
    if (_resumeIntent?.call() ?? true) _resumeIntent = null;
    _coordinatedResumeInProgress = false;
  }

  Future<void> pauseActive() => _setActivePlayback(false);

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    try {
      await stop();
    } catch (_) {
      // Failed unload retains its owner; successful native disposal below is
      // the final barrier that permits releasing those bytes.
    }
    await Future.wait(_nativeTails.values.toList());
    await Future.wait(_gainDrains.values.toList());
    for (final sub in _voiceSubscriptions.values) {
      await sub.cancel();
    }
    _voiceSubscriptions.clear();
    for (final voice in _allVoices) {
      await voice.dispose();
      await _sourceOwners.remove(voice)?.source?.release();
    }
    _allVoices.clear();
    _idleVoices.clear();
    await _voiceStatusController.close();
    await _driftCorrectionController.close();
    await _pitchFallbackController.close();
  }

  void _advanceModelRevision() {
    _modelRevision++;
    _wakeLeavingSync();
  }

  void _wakeLeavingSync() {
    final waiter = _leavingChanged;
    _leavingChanged = null;
    waiter?.complete();
  }

  void _markVoiceIdle(Voice voice) {
    if (_idleVoices.contains(voice)) return;
    _idleVoices.add(voice);
    _wakeLeavingSync();
  }

  Future<void> _releaseLeaving(Set<String> activeIds,
      {bool Function()? stillCurrent, int requiredSlots = 0}) async {
    for (final entry in _activeVoices.entries.toList()) {
      if (stillCurrent?.call() == false) return;
      if (activeIds.contains(entry.key)) continue;
      final owner = _sourceOwners[entry.value];
      if (stillCurrent != null &&
          owner?.preparingAuthoredSource == null &&
          _activeSourceIdentities[entry.key] == null) {
        // Detach now; the exact native tail and source lease stay quarantined.
        _parkedLeavingDrains++;
        unawaited(_discardClip(entry.key, entry.value).whenComplete(() {
          _parkedLeavingDrains--;
          _wakeLeavingSync();
        }));
      } else if (owner?.preparingAuthoredSource?.call() == false) {
        unawaited(_discardClip(entry.key, entry.value));
      } else {
        await _releaseClip(entry.key, entry.value);
      }
    }
    while (_idleVoices.length < requiredSlots &&
        _parkedLeavingDrains != 0 &&
        stillCurrent?.call() != false) {
      // Model replacement wakes the lane, not the native drain. Its successor
      // can use already-idle slots or wait on these same quarantined tails.
      // A failed drain can wake us without making a voice reusable.
      await (_leavingChanged ??= Completer<void>()).future;
    }
  }

  Future<void> _releaseChangedSources(List<MixClip> active,
      {required int generation,
      required bool forceSeek,
      required bool validateResolvedIdentities,
      bool Function()? stillCurrent,
      required bool Function(String) requiresRenewedVoice,
      required _RenewalLoadWindow? renewalWindow}) async {
    for (final clip in active) {
      if (generation != _generation || stillCurrent?.call() == false) return;
      final voice = _activeVoices[clip.id];
      if (voice == null) continue;
      final owner = _sourceOwners[voice];
      final mustRenew = requiresRenewedVoice(clip.id);
      final preparing = owner?.preparingAuthoredSource;
      if (!mustRenew && preparing != null) {
        // A grace timeout does not retire this assignment. Only a new
        // authored demand may detach it, leaving its own native tail to drain.
        if (forceSeek || !preparing(clip)) {
          final drain = _discardClip(clip.id, voice);
          if (forceSeek && active.length == 1 && _idleVoices.isEmpty) {
            // Wait for same-slot reuse, but only admission is bounded. The
            // native tail retains the slot and source until unload and release.
            await drain.timeout(_renewalLoadTimeout, onTimeout: () {});
          } else {
            unawaited(drain);
          }
        }
        continue;
      }
      if (!mustRenew &&
          !forceSeek &&
          !validateResolvedIdentities &&
          _activeSourceIdentities[clip.id] == null &&
          identical(_activeClips[clip.id], clip) &&
          owner?.preparingModelRevision == _modelRevision) {
        // A passive clock tick does not retire this ordinary Load.
        continue;
      }
      // A renewal publishes a new binding, even if the signed URI and
      // revision are unchanged. An incumbent ACK cannot vouch for it.
      if (!mustRenew &&
          !await _shouldReloadActiveClip(clip,
              // Late signing can legitimately change the decoder URI without
              // replacing the canonical authored source or its Queue row.
              validateResolvedIdentity:
                  validateResolvedIdentities && !clip.authoredArrangement)) {
        continue;
      }
      if (stillCurrent?.call() == false ||
          !_isCurrentVoice(clip.id, voice, generation) ||
          !identical(_sourceOwners[voice], owner)) {
        continue;
      }
      if (!mustRenew &&
          _activeSourceIdentities[clip.id] == null &&
          _idleVoices.isNotEmpty) {
        unawaited(_discardClip(clip.id, voice));
        continue;
      }
      final unload = _releaseClip(clip.id, voice,
          preservePeerReads: renewalWindow?.preservePeers ?? false);
      if (mustRenew && renewalWindow != null) {
        // The forced sync already acknowledged Pause and mute. Still require
        // this incumbent's unload before loading the replacement, even with
        // a spare. Expiry abandons the renewal, not its quarantined native tail.
        if (!await renewalWindow.acknowledges(unload)) {
          throw TimeoutException('Incumbent source did not acknowledge unload',
              _renewalLoadTimeout);
        }
      } else {
        await unload;
      }
    }
  }

  Future<bool> _shouldReloadActiveClip(MixClip clip,
      {required bool validateResolvedIdentity}) async {
    final currentClip = _activeClips[clip.id];
    final loadedIdentity = _activeSourceIdentities[clip.id];
    if (currentClip == null || loadedIdentity == null) return true;
    if (currentClip.audioSourceRef != clip.audioSourceRef ||
        !identical(currentClip.borrowedSourceAuthority,
            clip.borrowedSourceAuthority)) {
      return true;
    }
    if (clip.authoredArrangement &&
        (currentClip.signedSource?.sourceRevision !=
                clip.signedSource?.sourceRevision ||
            currentClip.authoredObjectIdentity !=
                clip.authoredObjectIdentity)) {
      return true;
    }
    if (!validateResolvedIdentity) return false;

    try {
      final source = await _resolver.resolve(clip);
      try {
        return _LoadedSourceIdentity.from(clip, source) != loadedIdentity;
      } finally {
        await source.release();
      }
    } catch (_) {
      // Keep the already-playing source when re-resolution of an otherwise
      // unchanged source fails. A transient resolver failure should not evict a
      // healthy active voice.
      return false;
    }
  }

  Future<void> _releaseClip(String clipId, Voice voice,
      {bool discard = false,
      bool preservePeerReads = false,
      MixClip? passiveRefusal}) async {
    if (_activeVoices[clipId] != voice) return;
    final owner = _sourceOwners[voice];
    final rejectedLoadUnload = owner?.rejectedLoadUnload;
    if (preservePeerReads) {
      owner?.revokeRead();
    } else {
      _revokeSourceReads();
    }
    owner?.lateJoin?.cancel();
    _activeVoices.remove(clipId);
    _activeClips.remove(clipId);
    _activeSourceIdentities.remove(clipId);
    if (passiveRefusal == null) {
      _voiceStatus.remove(clipId);
      _terminalClips.remove(clipId);
    } else {
      // Refusal and detach are one admission transition. Native unload can
      // yield beyond the preparation grace while healthy peers keep ticking.
      _terminalClips[clipId] = passiveRefusal;
      _voiceStatus[clipId] = VoiceEventKind.error;
      _publishStatus();
      _updateBufferingHold();
    }
    _lastDriftCorrectionMs.remove(clipId);
    _clearPitchFallbackFor(clipId);
    await _nativeMutation(voice, () async {
      if (rejectedLoadUnload != null) {
        // Renewal and retirement refer to the same first unload receipt.
        // A timed-out/failed unload must not free this slot or its source.
        await rejectedLoadUnload;
      } else if (discard) {
        try {
          await _setVoiceVolume(voice, 0);
        } catch (_) {
          // Best effort. Unload, not mute, proves this voice no longer
          // consumes the source. A failed unload still quarantines it.
        }
        await voice.release();
      } else {
        await _setVoiceVolume(voice, 0);
        await _applyNeutralPlaybackTuning(voice);
        await voice.release();
      }
      await owner?.source?.release();
      if (identical(_sourceOwners[voice], owner)) _sourceOwners.remove(voice);
    });
    _markVoiceIdle(voice);
    _publishStatus();
  }

  Future<void> _discardClip(String clipId, Voice voice,
      {bool preservePeerReads = false, MixClip? passiveRefusal}) async {
    try {
      await _releaseClip(clipId, voice,
          discard: true,
          preservePeerReads: preservePeerReads,
          passiveRefusal: passiveRefusal);
    } catch (_) {
      // A rejected unload keeps its owner, lease and slot out of circulation.
      // Never replace the original renewal failure with a drain error.
    }
  }

  void _discardDetachedRenewal(String clipId, Voice voice,
      {bool preservePeerReads = false}) {
    _detachedRenewalDrains++;
    unawaited(_discardClip(clipId, voice, preservePeerReads: preservePeerReads)
        .whenComplete(() {
      _detachedRenewalDrains--;
      // A failed drain changes the pending count without returning a voice.
      _wakeLeavingSync();
    }));
  }

  Future<_PreparedVoice?> _prepareNewVoice(
      MixClip clip, int globalMs, int generation,
      {bool Function()? stillCurrent,
      _RenewalLoadWindow? renewal,
      int? seekRevision,
      bool clockDriven = false}) async {
    final modelRevision = _modelRevision;
    bool ownsSchedule() =>
        _started &&
        generation == _generation &&
        clip.borrowedSourceCurrent &&
        stillCurrent?.call() != false;
    bool canPrepare() =>
        ownsSchedule() &&
        modelRevision == _modelRevision &&
        _authoredDemandCurrent(clip, seekRevision) &&
        renewal?.canLoad?.call() != false;
    if (!canPrepare()) {
      return null;
    }
    if (renewal != null) {
      // A detached trial frees neither capacity nor its bytes until native
      // unload AND lease release settle. Only selected renewal demand waits;
      // a spare is usable immediately, and a failed drain is not capacity.
      while (_idleVoices.isEmpty && _detachedRenewalDrains != 0) {
        if (!await renewal
            .acknowledges((_leavingChanged ??= Completer<void>()).future)) {
          if (!canPrepare()) return null;
          throw TimeoutException('No voice became available for source renewal',
              _renewalLoadTimeout);
        }
        if (!canPrepare()) return null;
      }
      if (renewal.expired) return null;
    }
    final voice = _acquireIdleVoice();
    if (voice == null) return null;

    var result = await _prepareWithVoice(clip, globalMs, generation, voice,
        stillCurrent: stillCurrent,
        renewal: renewal,
        seekRevision: seekRevision,
        clockDriven: clockDriven);
    if (result.prepared != null || !result.shouldRetryAfterFreeingActive) {
      return result.prepared;
    }
    if (!ownsSchedule() ||
        renewal?.preservePeers == true ||
        !_authoredDemandCurrent(clip, seekRevision)) {
      return null;
    }

    final fallback =
        await _dropLowestGainActive(globalMs, excludingClipIds: {clip.id});
    if (fallback == null) return null;
    if (!ownsSchedule()) {
      _markVoiceIdle(fallback);
      return null;
    }
    result = await _prepareWithVoice(clip, globalMs, generation, fallback,
        stillCurrent: stillCurrent,
        renewal: renewal,
        seekRevision: seekRevision,
        clockDriven: clockDriven);
    return result.prepared;
  }

  Future<_PrepareResult> _prepareWithVoice(
    MixClip clip,
    int globalMs,
    int generation,
    Voice voice, {
    required _RenewalLoadWindow? renewal,
    bool Function()? stillCurrent,
    int? seekRevision,
    bool clockDriven = false,
    ({
      bool Function() current,
      ResolvedAudioSource Function() retain
    })? rollback,
  }) async {
    final modelRevision = _modelRevision;
    final owner = _VoiceSourceOwner(clip)
      ..preparingModelRevision = modelRevision;
    final preservePeers = renewal?.preservePeers == true;
    if (!preservePeers) _revokeSourceReads();
    _sourceOwners[voice] = owner;
    bool ownsVoice() =>
        _started &&
        identical(_activeVoices[clip.id], voice) &&
        identical(_sourceOwners[voice], owner) &&
        (clip.borrowedSourceAuthority == null ||
            modelRevision == _modelRevision) &&
        (clip.authoredArrangement
            ? modelRevision == _modelRevision
            : modelRevision == _modelRevision &&
                (renewal == null && rollback == null ||
                    generation == _generation));
    final resumeIntent = _resumeIntent;
    bool authoredCurrent([MixClip? demand]) {
      if (!clip.authoredArrangement) return true;
      final active = _activeClips[clip.id];
      return _authoredDemandCurrent(clip, seekRevision) &&
          ownsVoice() &&
          active != null &&
          _sameAuthoredDemand(clip, active) &&
          (demand == null || _sameAuthoredDemand(clip, demand)) &&
          (resumeIntent?.call() ?? true) &&
          (owner.source?.descriptor?.sourceBinding?.authScope.isCurrent ??
              true);
    }

    bool valid() =>
        authoredCurrent() &&
        ownsVoice() &&
        owner.sourceAuthorityCurrent &&
        stillCurrent?.call() != false &&
        rollback?.current() != false &&
        renewal?.canLoad?.call() != false;
    if (clip.authoredArrangement) {
      owner.preparingAuthoredSource = ([demand]) =>
          authoredCurrent(demand) &&
          owner.sourceAuthorityCurrent &&
          stillCurrent?.call() != false &&
          renewal?.canLoad?.call() != false;
    }
    Future<void> retire() async {
      if (identical(_sourceOwners[voice], owner)) {
        if (owner.parkedRenewalLoadRevision != null) {
          // The decoder acknowledged Load, but this source may no longer be
          // admitted. Detach without publishing or waiting for native reclaim.
          _discardDetachedRenewal(clip.id, voice,
              preservePeerReads: preservePeers);
        } else {
          await _releaseClip(clip.id, voice, preservePeerReads: preservePeers);
        }
      }
    }

    _activeVoices[clip.id] = voice;
    _activeClips[clip.id] = clip;
    _terminalClips.remove(clip.id);
    _voiceStatus[clip.id] = VoiceEventKind.buffering;
    _publishStatus();

    var expired = false;
    var enteredLoad = false;
    try {
      await _gainDrains[voice];
      if (!valid()) {
        await retire();
        return const _PrepareResult();
      }
      await _setVoiceVolume(voice, 0);
      if (!valid()) {
        await retire();
        return const _PrepareResult();
      }
      await _applyNeutralPlaybackTuning(voice);
      if (!valid()) {
        await retire();
        return const _PrepareResult();
      }
      final resolver = _resolver;
      var source = rollback?.retain() ??
          await (clip.authoredArrangement &&
                  resolver is DirectEngineAudioSourceResolver
              ? resolver.resolveForDemand(clip, stillCurrent: valid)
              : resolver.resolve(clip));
      Future<void> loadSource() async {
        // A load resets the decoder's cached gain.
        _voiceGain.remove(voice);
        final load = _nativeMutation(voice, () async {
          if (!authoredCurrent() ||
              rollback?.current() == false ||
              renewal?.expired == true ||
              ((clip.borrowedSourceAuthority != null ||
                      stillCurrent != null ||
                      renewal != null) &&
                  !valid())) {
            return;
          }
          if (rollback == null &&
              clip.cachedQueueMp3Source?.localReadCurrent == false) {
            throw StateError(
                'The selected Queue cache row retired before Load');
          }
          enteredLoad = true;
          final audio = clip.catalogAudio;
          final position = _localPosition(clip, globalMs);
          if (audio != null && voice is JustAudioVoice) {
            await voice.loadCatalog(audio, initialLocalPositionMs: position);
          } else {
            await voice.load(source.uri, initialLocalPositionMs: position);
          }
        });
        if (renewal == null) {
          await load;
        } else if (!await renewal.acknowledges(load)) {
          expired = true;
          if (ownsVoice()) {
            // The native tail still owns any entered Load and exact unload.
            owner.revokeRead(terminal: true);
            unawaited(
                _discardClip(clip.id, voice, preservePeerReads: preservePeers));
          }
          throw TimeoutException(
              'Renewed source did not acknowledge load', _renewalLoadTimeout);
        } else if (enteredLoad &&
            rollback == null &&
            !clip.authoredArrangement) {
          // A native receipt grants cleanup custody, never source authority.
          owner.parkedRenewalLoadRevision = modelRevision;
        }
      }

      if (!valid() ||
          source.descriptor?.sourceBinding?.authScope.isCurrent == false &&
              clip.authoredArrangement) {
        await source.release();
        await retire();
        return const _PrepareResult();
      }
      owner.source = source;
      try {
        await loadSource();
      } catch (error, stack) {
        if (renewal?.classifyLoadFailure == true &&
            enteredLoad &&
            !expired &&
            error is! VoiceCapacityException &&
            error is! TimeoutException &&
            valid()) {
          Error.throwWithStackTrace(CandidateLoadFailure(error), stack);
        }
        if (!clip.authoredArrangement ||
            renewal != null ||
            !enteredLoad ||
            source.isLocal ||
            source.descriptor != null ||
            !valid() ||
            resolver is! DirectEngineAudioSourceResolver ||
            !isAuthoredObjectRejection(error)) {
          rethrow;
        }
        // No recursion and no new voice: unload the rejected decoder before
        // one scoped re-sign and one replacement Load on this same assignment.
        final unload =
            owner.rejectedLoadUnload = _nativeMutation(voice, voice.release);
        try {
          await unload.timeout(_renewalLoadTimeout);
        } catch (_) {
          // The original Load is the rejection. Its native unload still owns
          // the decoder and source even after admission stops waiting for it.
          Error.throwWithStackTrace(error, stack);
        }
        if (!valid()) {
          await retire();
          return const _PrepareResult();
        }
        final fresh =
            await resolver.refreshAuthoredSource(clip, stillCurrent: valid);
        if (fresh == null) rethrow;
        if (!valid() ||
            fresh.descriptor?.sourceBinding?.authScope.isCurrent == false) {
          await fresh.release();
          await retire();
          return const _PrepareResult();
        }
        await source.release();
        if (!valid()) {
          await fresh.release();
          await retire();
          return const _PrepareResult();
        }
        source = fresh;
        owner.source = fresh;
        owner.rejectedLoadUnload = null;
        enteredLoad = false;
        await loadSource();
      }
      if (!valid() ||
          ((clip.borrowedSourceAuthority != null ||
                  stillCurrent != null ||
                  clip.authoredArrangement) &&
              !enteredLoad)) {
        await retire();
        return const _PrepareResult();
      }
      owner.preparingAuthoredSource = null;
      owner.preparingModelRevision = null;
      _activeSourceIdentities[clip.id] =
          _LoadedSourceIdentity.from(clip, source);
      // A load receipt establishes the source, not a newer processing state.
      if (_voiceStatus[clip.id] == VoiceEventKind.buffering && voice.isReady) {
        _voiceStatus[clip.id] = VoiceEventKind.ready;
        _publishStatus();
      }
      if (voice.isReady) owner.lateJoin?.settleReadiness(true);
      _updateBufferingHold();
      return _PrepareResult(prepared: _PreparedVoice(clip, voice));
    } catch (error, stack) {
      if (expired) rethrow; // The detached native tail owns retirement.
      if (!valid() || modelRevision != _modelRevision) {
        if (owner.rejectedLoadUnload != null &&
            identical(_sourceOwners[voice], owner)) {
          unawaited(_discardClip(clip.id, voice, preservePeerReads: true));
        } else {
          await retire();
        }
        return const _PrepareResult();
      }
      owner.revokeRead(terminal: true);
      if (owner.rejectedLoadUnload != null) {
        unawaited(_discardClip(clip.id, voice,
            preservePeerReads: true,
            passiveRefusal: clockDriven ? clip : null));
        if (clockDriven) return const _PrepareResult();
        Error.throwWithStackTrace(error, stack);
      }
      final retiredOrdinaryCache = !clip.authoredArrangement &&
          !enteredLoad &&
          rollback == null &&
          clip.cachedQueueMp3Source?.localReadCurrent == false;
      if (clockDriven &&
          (clip.authoredArrangement || retiredOrdinaryCache) &&
          renewal == null &&
          error is! VoiceCapacityException) {
        try {
          await _releaseClip(clip.id, voice, passiveRefusal: clip);
        } catch (_) {
          // Native disposal owns a rejected unload; it cannot undo refusal.
        }
        return const _PrepareResult();
      }
      _voiceStatus[clip.id] = VoiceEventKind.error;
      _publishStatus();
      var cleanupFailed = false;
      try {
        if (renewal != null && enteredLoad) {
          // This exact trial entered Load from a parked sync. No Play was
          // granted. Revoke it now; only its per-voice tail owns the drain.
          if (error is VoiceCapacityException && !preservePeers) {
            // Retain the ordinary retry only after the exact unload ACK.
            cleanupFailed = !await renewal
                .acknowledges(_releaseClip(clip.id, voice, discard: true));
          } else {
            unawaited(
                _discardClip(clip.id, voice, preservePeerReads: preservePeers));
          }
        } else {
          await retire();
        }
      } catch (_) {
        // Failed native unload retains its owner/lease until native disposal.
        // It is not a successful retirement or permission to retry capacity.
        cleanupFailed = true;
      }
      if ((!clip.authoredArrangement && generation != _generation) ||
          modelRevision != _modelRevision ||
          !_authoredDemandCurrent(clip, seekRevision)) {
        return const _PrepareResult();
      }
      if (error is VoiceCapacityException && !cleanupFailed && !preservePeers) {
        return const _PrepareResult(shouldRetryAfterFreeingActive: true);
      }
      // Keep a terminal status for timed-out preparation too. Its returned
      // Future already has a timeout observer. Do not disguise this as a
      // successful preparation or automatically retry within this sync.
      if (!_activeVoices.containsKey(clip.id)) {
        _terminalClips[clip.id] = clip;
        _voiceStatus[clip.id] = VoiceEventKind.error;
        _publishStatus();
        _updateBufferingHold();
      }
      if (clockDriven && clip.authoredArrangement) {
        // The clock has no awaiting caller. The existing terminal status is
        // its error receipt; a passive tick must not immediately try again.
        return const _PrepareResult();
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  Voice? _acquireIdleVoice() {
    if (_idleVoices.isEmpty) return null;
    return _idleVoices.removeAt(0);
  }

  Future<Voice?> _dropLowestGainActive(int globalMs,
      {Set<String> excludingClipIds = const {}}) async {
    if (_activeVoices.isEmpty) return _acquireIdleVoice();
    MapEntry<String, MixClip>? quietest;
    for (final entry in _activeClips.entries) {
      if (excludingClipIds.contains(entry.key)) continue;
      if (quietest == null ||
          entry.value.gainAt(globalMs) < quietest.value.gainAt(globalMs)) {
        quietest = entry;
      }
    }
    if (quietest == null) return _acquireIdleVoice();
    final voice = _activeVoices[quietest.key];
    if (voice == null) return _acquireIdleVoice();
    _capacityEvictedClipIds.add(quietest.key);
    await _releaseClip(quietest.key, voice);
    return _acquireIdleVoice();
  }

  Future<void> _commitReady(
    List<MixClip> active,
    int globalMs,
    int generation, {
    required int modelRevision,
    int? seekRevision,
  }) async {
    bool isCurrent() =>
        generation == _generation && modelRevision == _modelRevision;
    if (!isCurrent()) return;
    Object? controlError;
    StackTrace? controlStack;
    final restored = <String, Voice>{};
    await Future.wait(active.map((clip) async {
      final voice = _activeVoices[clip.id];
      if (voice == null) return;
      if (!isCurrent() ||
          !_isCurrentVoice(clip.id, voice, generation) ||
          !_authoredDemandCurrent(clip, seekRevision)) {
        return;
      }
      final owner = _sourceOwners[voice];
      if (!voice.isReady || !_loadAcknowledged(clip.id, voice)) {
        // Ready may arrive while another voice still owns the commit barrier.
        // Remember that this incoming decoder missed the synchronized start.
        if (!clip.authoredArrangement && !voice.isPlaying) {
          owner?.needsOrdinaryJoinAlignment = true;
        }
        return;
      }
      if (owner?.blocksBackgroundControls == true) return;
      if (owner?.lateJoin != null ||
          clip.authoredArrangement &&
              (_activeSourceIdentities[clip.id] == null ||
                  _voiceStatus[clip.id] == VoiceEventKind.error)) {
        return;
      }
      try {
        await _applyPlaybackTuning(voice, clip, globalMs);
        if (!isCurrent() ||
            !_isCurrentVoice(clip.id, voice, generation) ||
            owner?.blocksBackgroundControls == true ||
            owner?.lateJoin != null ||
            !_authoredDemandCurrent(clip, seekRevision)) {
          return;
        }
        await _setVoiceVolume(voice, clip.gainAt(globalMs));
        restored[clip.id] = voice;
      } catch (error, stack) {
        controlError ??= error;
        owner?.revokeRead(terminal: true);
        controlStack ??= stack;
      }
    }));
    // Preserve the all-controls barrier, but let each successfully restored
    // peer resume independently of another peer's rejected control.
    if (isCurrent() && _clock.isPlaying && !_coordinatedResumeInProgress) {
      for (final clip in active) {
        final voice = restored[clip.id];
        if (voice == null ||
            !_isCurrentVoice(clip.id, voice, generation) ||
            !voice.isReady ||
            !_authoredDemandCurrent(clip, seekRevision)) {
          continue;
        }
        if (!voice.isPlaying) {
          _requestPlay(clip, voice, seekRevision);
        } else if (voice is JustAudioVoice) {
          final owner = _sourceOwners[voice];
          if (owner != null &&
              owner.startObservationRetired &&
              owner.startedTraversal == owner.traversal &&
              owner.startedSeekRevision == seekRevision) {
            // An edit-away/back can retain the physical assignment if the
            // earlier reconciliation never ran. Never reuse its old sample.
            owner.startObservationRetired = false;
            voice.resetPlaybackStartObservation(resample: true);
          }
        }
      }
    }
    if (controlError != null) {
      Error.throwWithStackTrace(controlError!, controlStack!);
    }
  }

  void _lateJoinTimedOut(
      List<MixClip> active, int globalMs, int generation, int? seekRevision,
      {required bool clockDriven}) {
    for (final clip in active) {
      if (!_authoredDemandCurrent(clip, seekRevision)) continue;
      if (_capacityEvictedClipIds.contains(clip.id)) continue;
      if (_voiceStatus[clip.id] == VoiceEventKind.error) continue;
      final voice = _activeVoices[clip.id];
      if (voice != null) {
        final owner = _sourceOwners[voice];
        // The incumbent Play owns rebuffering during a hard resync. A late
        // join would seek again and could replay Play on its Ready event.
        if (voice.isPlaying &&
            owner != null &&
            owner.hardResync?.traversal == owner.traversal) {
          continue;
        }
        if (!voice.isReady ||
            !_loadAcknowledged(clip.id, voice) ||
            (owner?.needsOrdinaryJoinAlignment == true &&
                owner?.lateJoin == null &&
                _clock.isPlaying &&
                !_coordinatedResumeInProgress)) {
          unawaited(
              _finishLateJoinWhenReady(clip, voice, generation, seekRevision));
        }
        continue;
      }
      unawaited(_prepareNewVoice(clip, globalMs, generation,
              seekRevision: seekRevision, clockDriven: clockDriven)
          .then((prepared) async {
        if (prepared == null ||
            clip.authoredArrangement && generation != _generation) {
          return;
        }
        await _finishLateJoinWhenReady(
            prepared.clip, prepared.voice, generation, seekRevision);
      }));
    }
  }

  Future<void> _finishLateJoinWhenReady(
    MixClip clip,
    Voice voice,
    int generation,
    int? seekRevision,
  ) async {
    final owner = _sourceOwners[voice];
    if (owner == null) return;
    bool ownsDemand(int modelRevision) {
      final active = _activeClips[clip.id];
      return _started &&
          identical(_activeVoices[clip.id], voice) &&
          identical(_sourceOwners[voice], owner) &&
          modelRevision == _modelRevision &&
          active != null &&
          (clip.authoredArrangement
              ? _sameAuthoredDemand(clip, active) &&
                  _authoredDemandCurrent(clip, seekRevision)
              : _seekRevision == seekRevision &&
                  !_clock.isScrubbing &&
                  _sameOrdinaryLateJoinControls(clip, active));
    }

    if (!ownsDemand(_modelRevision)) return;
    final resumeIntent = _resumeIntent;
    final pending = owner.lateJoin;
    if (pending?.isCurrent() == true) return;
    pending?.cancel();
    final join = owner.lateJoin = _LateJoin(_modelRevision, ownsDemand);
    bool current() => identical(owner.lateJoin, join) && join.isCurrent();
    bool loadAcknowledged() => _loadAcknowledged(clip.id, voice);
    final authored = clip.authoredArrangement;
    if (!authored && !voice.isPlaying) owner.needsOrdinaryJoinAlignment = true;
    var traversal = owner.traversal;
    bool ownsControls() => current() && owner.traversal == traversal;
    void playIfAllowed() {
      if ((!authored || !_coordinatedResumeInProgress) &&
          (resumeIntent?.call() ?? true)) {
        _requestPlay(clip, voice, seekRevision);
      }
    }

    try {
      if (!voice.isReady || !loadAcknowledged()) {
        join.wait(voice, _lateJoinTimeout, loadAcknowledged);
        if (!await join.readiness) return;
      }
      if (!voice.isReady ||
          !loadAcknowledged() ||
          !ownsControls() ||
          voice.isPlaying ||
          (clip.authoredArrangement &&
              _voiceStatus[clip.id] != VoiceEventKind.ready)) {
        return;
      }
      await _setVoiceVolume(voice, 0, revokeReadOnFailure: false);
      if (!ownsControls()) return;
      if (!authored) {
        // A paused decoder stays at its acknowledged source offset while a
        // healthy peer can move the timeline during *any* join control. Use
        // the engine's no-correction band (150ms of source time by default),
        // not the much wider threshold for interrupting an incumbent voice.
        int? livePosition() {
          if (!ownsControls() || !loadAcknowledged()) return null;
          final ms = _clock.positionMs;
          if (clip.isActiveAt(ms)) return ms;
          if (ms >= clip.timelineEndMs) {
            unawaited(_discardClip(clip.id, voice, preservePeerReads: true));
            _updateBufferingHold();
          }
          return null;
        }

        // One catch-up for this assignment, not a standing clock-tick retry.
        for (var attempt = 0; attempt < 2; attempt++) {
          final requestedMs = livePosition();
          if (requestedMs == null) return;
          final seekTraversal = ++traversal;
          final sought = await _seekBeforePlayback(
              clip, voice, requestedMs, generation, seekRevision,
              lateJoinCurrent: current);
          if (!sought || !current() || owner.traversal != seekTraversal) return;
          bool alignedAt(int ms) => _ordinaryJoinAligned(clip, requestedMs, ms);

          final tuningMs = livePosition();
          if (tuningMs == null) return;
          if (!alignedAt(tuningMs)) continue;
          await _applyPlaybackTuning(voice, clip, tuningMs,
              revokeReadOnFailure: false, controlsCurrent: ownsControls);
          final playMs = livePosition();
          if (playMs == null) return;
          if (!alignedAt(playMs)) continue;
          // Ordinary late joins start muted. A slow gain ACK must not delay
          // Play or give a newer cursor back to this already-started join.
          if (resumeIntent?.call() == false) return;
          _requestPlay(clip, voice, seekRevision,
              alignment: (traversal: seekTraversal, globalMs: requestedMs));
          if (!ownsControls() || owner.needsOrdinaryJoinAlignment) return;
          await _setVoiceVolume(voice, clip.gainAt(playMs),
              revokeReadOnFailure: false);
          if (ownsControls()) _updateBufferingHold();
          return;
        }
        if (livePosition() != null) _markControlFailure(clip.id, owner);
        return;
      }
      final currentMs = _clock.positionMs;
      final sought = await _seekBeforePlayback(
          clip, voice, currentMs, generation, seekRevision,
          handleAuthoredFailure: true, lateJoinCurrent: current);
      if (!sought || !current()) return;
      traversal = owner.traversal;
      if (!ownsControls()) return;
      await _applyPlaybackTuning(voice, clip, currentMs,
          revokeReadOnFailure: false, controlsCurrent: ownsControls);
      if (!ownsControls()) return;
      await _setVoiceVolume(voice, clip.gainAt(currentMs),
          revokeReadOnFailure: false);
      if (!ownsControls()) return;
      playIfAllowed();
      _updateBufferingHold();
    } catch (_) {
      // A detached join has no awaiting caller. Only its still-owned controls
      // may terminalize this cue, never a newer seek on the same assignment.
      if (ownsControls() &&
          loadAcknowledged() &&
          _voiceStatus[clip.id] != VoiceEventKind.completed &&
          (resumeIntent?.call() ?? true)) {
        _markControlFailure(clip.id, owner);
        // Preserve the ordinary Voice diagnostic (including its stack) only
        // while this traversal still owns the failure.
        if (!authored) rethrow;
      }
    } finally {
      join.cancel();
      if (identical(owner.lateJoin, join)) owner.lateJoin = null;
    }
  }

  Future<bool> _seekBeforePlayback(MixClip clip, Voice voice, int globalMs,
      int generation, int? seekRevision,
      {bool handleAuthoredFailure = false,
      bool Function()? lateJoinCurrent}) async {
    final owner = _sourceOwners[voice];
    final modelRevision = _modelRevision;
    // A late join checks its own model revision, which an exact preserving
    // ordinary install can transfer. Other seeks own this fixed revision.
    bool current() =>
        (lateJoinCurrent?.call() ??
            (modelRevision == _modelRevision &&
                _isCurrentVoice(clip.id, voice, generation))) &&
        owner?.sourceAuthorityCurrent == true &&
        identical(_sourceOwners[voice], owner) &&
        _authoredDemandCurrent(clip, seekRevision);
    if (owner == null || !current()) return false;
    if (clip.authoredArrangement && _activeSourceIdentities[clip.id] == null) {
      return false;
    }
    final wasPaused = !voice.isPlaying;
    owner.hardResync = null;
    final traversal = ++owner.traversal;
    final targetMs = _localPosition(clip, globalMs);
    try {
      await _nativeMutation(voice, () async {
        if (current() && owner.traversal == traversal) {
          await voice.seekLocal(targetMs);
        }
      });
    } catch (error, stack) {
      if ((clip.authoredArrangement || lateJoinCurrent != null) &&
          (!current() || owner.traversal != traversal)) {
        return false;
      }
      if (clip.authoredArrangement && handleAuthoredFailure) {
        _markControlFailure(clip.id, owner);
        return false;
      }
      if (lateJoinCurrent == null && owner.traversal == traversal) {
        owner.revokeRead(terminal: true);
      }
      if (_coordinatedResumeInProgress &&
          clip.authoredArrangement &&
          clip.audioSourceExpiresAt != null &&
          owner.source?.isLocal == false &&
          isAuthoredObjectRejection(error)) {
        Error.throwWithStackTrace(AuthoredSeekRejection(clip.id, error), stack);
      }
      rethrow;
    }
    if (!current() || owner.traversal != traversal) return false;
    owner.acknowledgedTraversal = traversal;
    // EOF can still be observed before a seek out of the ended traversal
    // acknowledges. At the ACK, retire that EOF, not a real buffering/error
    // observation; later events during playback own the new status.
    if (wasPaused) {
      // A same-owner rewind clears only EOF. Ready may already have arrived,
      // but neither it nor this ACK can revive the retired capture or clear
      // an assignment error. Source reads wait for mapping settlement.
      var recoveredRead = false;
      if (owner.readCompleted) {
        final clipEndMs = clip.placement.sourceEndMs;
        final sourceEndMs = voice.currentDurationMs ?? clipEndMs;
        recoveredRead = targetMs < math.min(clipEndMs, sourceEndMs);
        if (recoveredRead) owner.readCompleted = false;
      }
      final restoreStatus = _voiceStatus[clip.id] == VoiceEventKind.completed;
      if (restoreStatus) {
        _voiceStatus[clip.id] =
            voice.isReady ? VoiceEventKind.ready : VoiceEventKind.buffering;
      }
      // A validated seek publishes once from the latest mapping settlement.
      if (_pendingReadValidations == 0 && (restoreStatus || recoveredRead)) {
        if (recoveredRead) _admitSourceReads();
        _publishStatus();
      }
    }
    return true;
  }

  bool _isCurrentVoice(String clipId, Voice voice, int generation) {
    return generation == _generation && _activeVoices[clipId] == voice;
  }

  Duration get _lateJoinTimeout => Duration(
        milliseconds: math.max(_prepareTimeout.inMilliseconds * 4, 1000),
      );

  Future<void> _setActivePlayback(bool playing) async {
    if (playing) {
      if (!_started) return;
      final generation = _generation;
      final globalMs = _clock.positionMs;
      final seekRevision = _seekRevision;
      final modelRevision = _modelRevision;
      final active = _eligibleClips(_model.activeClipsAt(globalMs))
          .toList(growable: false);
      final hold = active.isNotEmpty ? _beginTransportHold() : null;
      var settled = false;
      try {
        bool current(MixClip clip, Voice voice, _VoiceSourceOwner owner) =>
            _isCurrentVoice(clip.id, voice, generation) &&
            identical(_sourceOwners[voice], owner) &&
            (!owner.needsOrdinaryJoinAlignment ||
                (modelRevision == _modelRevision &&
                    _seekRevision == seekRevision &&
                    !_clock.isScrubbing)) &&
            _authoredDemandCurrent(clip, seekRevision) &&
            (_resumeIntent?.call() ?? true);
        Future<(MixClip, Voice, _VoiceSourceOwner, int)?> prepare(
            MixClip clip) async {
          final voice = _activeVoices[clip.id];
          final owner = _sourceOwners[voice];
          if (voice == null ||
              owner == null ||
              !voice.isReady ||
              !_loadAcknowledged(clip.id, voice)) {
            return null;
          }
          owner.lateJoin?.cancel();
          final failed = owner.controlFailure;
          await _setVoiceVolume(voice, 0);
          if (!current(clip, voice, owner)) return null;
          final seekTraversal = owner.traversal + 1;
          final sought = await _seekBeforePlayback(
              clip, voice, globalMs, generation, seekRevision);
          if (!sought || !current(clip, voice, owner)) return null;
          await _applyPlaybackTuning(voice, clip, globalMs);
          if (!current(clip, voice, owner)) return null;
          if (failed != null) {
            // Only explicit Play can recover a synthetic control failure on
            // a loaded owner, and only after the new native preparation ACKs.
            if (!voice.isReady || !identical(owner.controlFailure, failed)) {
              return null;
            }
            await _setVoiceVolume(voice, clip.gainAt(globalMs));
            if (!current(clip, voice, owner) ||
                !voice.isReady ||
                !identical(owner.controlFailure, failed)) {
              return null;
            }
            owner.controlFailure = null;
            _voiceStatus[clip.id] = VoiceEventKind.ready;
            _publishStatus();
          }
          return (clip, voice, owner, seekTraversal);
        }

        final prepared = (await Future.wait(active.map(prepare))).nonNulls;
        if (generation != _generation) return;

        for (final (clip, voice, owner, seekTraversal) in prepared) {
          if (current(clip, voice, owner) && voice.isReady) {
            _requestPlay(clip, voice, seekRevision,
                alignment: modelRevision == _modelRevision
                    ? (traversal: seekTraversal, globalMs: globalMs)
                    : null);
          }
        }
        await Future.wait(prepared.map((entry) async {
          final (clip, voice, owner, _) = entry;
          if (!current(clip, voice, owner) ||
              !voice.isReady ||
              owner.needsOrdinaryJoinAlignment) {
            return;
          }
          await _setVoiceVolume(voice, clip.gainAt(globalMs));
        }));
        if (generation != _generation) return;
        settled = true;
      } finally {
        _finishTransportHold(hold, settled: settled);
      }
    } else {
      final voices = _activeVoices.values.toList(growable: false);
      await Future.wait(voices.map((voice) async {
        final owner = _sourceOwners[voice];
        owner?.hardResync = null;
        try {
          await voice.pause();
        } catch (_) {
          owner?.revokeRead(terminal: true);
          rethrow;
        }
      }));
    }
  }

  void _markControlFailure(String id, _VoiceSourceOwner owner) {
    owner.controlFailure = Object();
    owner.revokeRead(terminal: true);
    _voiceStatus[id] = VoiceEventKind.error;
    _publishStatus();
    _updateBufferingHold();
  }

  void _requestPlay(MixClip clip, Voice voice, int? seekRevision,
      {({int traversal, int globalMs})? alignment}) {
    final clipId = clip.id;
    if (!(_resumeIntent?.call() ?? true) ||
        !_clock.isPlaying ||
        !_authoredDemandCurrent(clip, seekRevision)) {
      return;
    }
    final owner = _sourceOwners[voice];
    if (clip.authoredArrangement &&
        (owner == null ||
            owner.pendingPlayTraversal == owner.traversal ||
            voice.isPlaying ||
            _activeSourceIdentities[clipId] == null ||
            _voiceStatus[clipId] == VoiceEventKind.error ||
            owner.source?.descriptor?.sourceBinding?.authScope.isCurrent ==
                false)) {
      return;
    }
    if (owner == null ||
        !identical(_activeVoices[clipId], voice) ||
        !_loadAcknowledged(clipId, voice) ||
        !voice.isReady ||
        owner.controlFailure != null ||
        _voiceStatus[clipId] == VoiceEventKind.error ||
        _voiceStatus[clipId] == VoiceEventKind.completed) {
      return;
    }
    if (owner.acknowledgedTraversal != owner.traversal) return;
    final traversal = owner.traversal;
    if (voice.isPlaying || owner.pendingPlayTraversal == traversal) return;
    if (owner.needsOrdinaryJoinAlignment) {
      final ms = _clock.positionMs;
      final active = _activeClips[clipId];
      if (alignment == null ||
          alignment.traversal != traversal ||
          _seekRevision != seekRevision ||
          _clock.isScrubbing ||
          active == null ||
          !_sameOrdinaryLateJoinControls(clip, active) ||
          !clip.isActiveAt(ms) ||
          !_ordinaryJoinAligned(clip, alignment.globalMs, ms)) {
        return;
      }
      // Consume the alignment requirement only when this exact Play is
      // admitted; a seek ACK by itself is not a late-start receipt.
      owner.needsOrdinaryJoinAlignment = false;
    }
    owner.pendingPlayTraversal = traversal;
    owner.startedTraversal = traversal;
    owner.observedStartTraversal = null;
    owner.startedSeekRevision = seekRevision;
    owner.startObservationRetired = false;
    unawaited(() async {
      try {
        final played = voice.play();
        // The bundled JustAudio producer confirms start independently of this
        // Play future, which spans the entire playback lifetime.
        _publishStatus();
        await played;
        if (identical(_sourceOwners[voice], owner) &&
            owner.traversal == traversal) {
          _publishStatus();
          _updateBufferingHold();
        }
      } catch (_) {
        if (!identical(_activeVoices[clipId], voice) ||
            !identical(_sourceOwners[voice], owner) ||
            owner.traversal != traversal ||
            _voiceStatus[clipId] == VoiceEventKind.completed) {
          return;
        }
        if (clip.authoredArrangement) {
          _markControlFailure(clipId, owner);
        } else {
          owner.revokeRead(terminal: true);
          _voiceStatus[clipId] = VoiceEventKind.error;
          _publishStatus();
          _updateBufferingHold();
        }
      } finally {
        if (owner.pendingPlayTraversal == traversal) {
          owner.pendingPlayTraversal = null;
        }
      }
    }());
  }

  /// Drives one periodic level update directly, without going through the
  /// clock, so tests can exercise the drain's failure handling.
  @visibleForTesting
  void scheduleActiveVoiceLevelsForTest(int globalMs) =>
      _scheduleActiveVoiceLevels(globalMs);

  void _scheduleActiveVoiceLevels(int globalMs) {
    if (!_started) return;
    _pendingLevelUpdateMs = globalMs;
    if (_levelUpdateDrain != null) return;

    final drain = _drainActiveVoiceLevels();
    _levelUpdateDrain = drain;
    void finishDrain() {
      _levelUpdateDrain = null;
      if (_started && _pendingLevelUpdateMs != null) {
        _scheduleActiveVoiceLevels(_pendingLevelUpdateMs!);
      }
    }

    unawaited(
      drain.then<void>(
        (_) => finishDrain(),
        onError: (Object _, StackTrace __) => finishDrain(),
      ),
    );
  }

  Future<void> _drainActiveVoiceLevels() async {
    while (_started && _pendingLevelUpdateMs != null) {
      final globalMs = _pendingLevelUpdateMs!;
      _pendingLevelUpdateMs = null;
      await _updateActiveVoiceLevels(globalMs);
    }
  }

  Future<void> _updateActiveVoiceLevels(int globalMs) async {
    final generation = _generation;
    final entries = _activeClips.entries.toList(growable: false);
    await Future.wait(entries.map((entry) async {
      final voice = _activeVoices[entry.key];
      if (voice == null || !voice.isReady) return;
      if (!_isCurrentVoice(entry.key, voice, generation)) return;
      final owner = _sourceOwners[voice];
      if (owner?.blocksBackgroundControls == true) return;
      if (owner?.lateJoin != null) return;
      if (entry.value.authoredArrangement &&
          (_activeSourceIdentities[entry.key] == null ||
              _voiceStatus[entry.key] == VoiceEventKind.error)) {
        return;
      }
      await _applyPlaybackTuning(voice, entry.value, globalMs);
      if (!_isCurrentVoice(entry.key, voice, generation) ||
          owner?.blocksBackgroundControls == true ||
          owner?.lateJoin != null) {
        return;
      }
      await _setVoiceVolume(voice, entry.value.gainAt(globalMs));
    }));
    if (generation == _generation) {
      _updateBufferingHold();
    }
  }

  Future<void> _checkDrift() async {
    if (!_clock.isPlaying || _clock.isScrubbing || _transportHold != null) {
      return;
    }
    final globalMs = _clock.positionMs;
    final generation = _generation;
    final modelRevision = _modelRevision;
    final clock = _clock;
    int currentSeekRevision() =>
        clock is DefaultTimelineClock ? clock.seekRevision : _driftSeekRevision;
    final seekRevision = currentSeekRevision();
    for (final entry in _activeClips.entries.toList()) {
      if (generation != _generation || _transportHold != null) return;
      final voice = _activeVoices[entry.key];
      if (voice == null || !voice.isReady) continue;
      final owner = _sourceOwners[voice];
      if (_voiceStatus[entry.key] != VoiceEventKind.ready ||
          owner?.lateJoin != null ||
          owner?.blocksBackgroundControls == true) {
        continue;
      }
      final expected = _localPosition(entry.value, globalMs);
      final signedDrift = voice.driftMs(expected);
      if (signedDrift == null) continue;
      final drift = signedDrift.abs();
      final lastCorrectionMs = _lastDriftCorrectionMs[entry.key];
      final cooldownElapsed = lastCorrectionMs == null ||
          (globalMs - lastCorrectionMs).abs() >=
              _driftCorrectionCooldown.inMilliseconds;
      if (drift > _driftCorrectionThreshold.inMilliseconds && cooldownElapsed) {
        final clip = entry.value;
        final identity = _activeSourceIdentities[clip.id];
        if (owner == null ||
            identity == null ||
            owner.acknowledgedTraversal != owner.traversal ||
            owner.hardResync?.traversal == owner.traversal + 1 ||
            !_hasStarted(clip.id, voice)) {
          continue;
        }
        final resync = _HardResync(owner.traversal + 1, modelRevision);
        // Normal clock ticks can advance _generation without replacing this
        // assignment or traversal. Only a preserving install with the same
        // mapping can transfer the model revision of this in-flight control.
        MixClip? currentClip() {
          final active = _activeClips[clip.id];
          final at = clock.positionMs;
          final current = _started &&
              resync.modelRevision == _modelRevision &&
              currentSeekRevision() == seekRevision &&
              clock.isPlaying &&
              !clock.isScrubbing &&
              _transportHold == null &&
              _pendingReadValidations == 0 &&
              !_sourceRenewalPending &&
              !_coordinatedResumeInProgress &&
              (_resumeIntent?.call() ?? true) &&
              clip.isActiveAt(at) &&
              _authoredDemandCurrent(clip, seekRevision) &&
              active != null &&
              _sameResyncMapping(active, clip) &&
              identical(_activeVoices[clip.id], voice) &&
              identical(_sourceOwners[voice], owner) &&
              identical(_activeSourceIdentities[clip.id], identity) &&
              owner.sourceAuthorityCurrent &&
              !owner.readTerminal &&
              _voiceStatus[clip.id] != VoiceEventKind.completed &&
              _voiceStatus[clip.id] != VoiceEventKind.error;
          if (!current) return null;
          return _eligibleClips(_model.activeClipsAt(at))
              .where((demand) => _sameResyncMapping(demand, clip))
              .firstOrNull;
        }

        if (currentClip() == null) continue;
        owner.hardResync = resync;
        bool ownsResync(int traversal) =>
            identical(owner.hardResync, resync) && owner.traversal == traversal;
        _lastDriftCorrectionMs[entry.key] = globalMs;
        _publishDriftCorrection(
          DriftCorrectionEvent(
            clipId: entry.key,
            kind: DriftCorrectionKind.hardSeek,
            globalMs: globalMs,
            expectedLocalMs: expected,
            driftMs: signedDrift,
          ),
        );
        try {
          try {
            await _setVoiceVolume(voice, 0, revokeReadOnFailure: false);
          } catch (_) {
            if (ownsResync(resync.traversal - 1) && currentClip() != null) {
              _markControlFailure(clip.id, owner);
            }
            continue;
          }
          if (!ownsResync(resync.traversal - 1) ||
              currentClip() == null ||
              !_hasStarted(clip.id, voice)) {
            continue;
          }
          final dispatchMs = clock.positionMs;
          if (!clip.isActiveAt(dispatchMs)) continue;
          owner.traversal = resync.traversal;
          try {
            // The clock can advance while mute waits. Seek to the live offset.
            await voice.resync(_localPosition(clip, dispatchMs));
            bool stillPlaying() =>
                ownsResync(resync.traversal) &&
                voice.isLoaded &&
                voice.isPlaying;
            final restoring = currentClip();
            if (!stillPlaying() || restoring == null) continue;
            await _setVoiceVolume(voice, restoring.gainAt(clock.positionMs),
                revokeReadOnFailure: false);
            if (!stillPlaying() || currentClip() == null) continue;
          } catch (_) {
            // Restore gain is part of the hard-seek receipt, not a separate
            // assignment-level failure. A late rejection cannot revoke a
            // newer traversal on the same voice.
            if (ownsResync(resync.traversal) && currentClip() != null) {
              _markControlFailure(clip.id, owner);
            }
            continue;
          }
          // A hard seek continues the original Play. Keep processing Ready
          // independent: the backend can report it before or after this ACK.
          owner.acknowledgedTraversal =
              owner.startedTraversal = resync.traversal;
          _publishStatus();
          _updateBufferingHold();
        } finally {
          if (identical(owner.hardResync, resync) &&
              (owner.traversal != resync.traversal ||
                  owner.acknowledgedTraversal != resync.traversal)) {
            owner.hardResync = null;
          }
        }
      } else if (drift > _driftSpeedNudgeThreshold.inMilliseconds &&
          !_keepNaturalMacPlaybackRate(entry.value, voice, globalMs)) {
        _publishDriftCorrection(
          DriftCorrectionEvent(
            clipId: entry.key,
            kind: DriftCorrectionKind.speedNudge,
            globalMs: globalMs,
            expectedLocalMs: expected,
            driftMs: signedDrift,
          ),
        );
        await _nudgeVoiceSpeed(entry.key, voice, signedDrift, generation);
      }
    }
  }

  // Short rate changes can interrupt AVPlayer output. Avoid them only for
  // steady ordinary listening, without changing hard-seek correction.
  bool _keepNaturalMacPlaybackRate(MixClip clip, Voice voice, int globalMs) =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.macOS &&
      voice is JustAudioVoice &&
      _model.isStraightListeningQueue &&
      _clock.rate == 1 &&
      !_clock.isBufferingHeld &&
      _activeVoices.length == 1 &&
      voice.isPlaying &&
      clip.isActiveAt(globalMs) &&
      // A newly loaded model may not have reconciled its active voices yet.
      _model.clips.any((candidate) => identical(candidate, clip));

  Future<void> _nudgeVoiceSpeed(
    String clipId,
    Voice voice,
    int signedDrift,
    int generation,
  ) async {
    final nudge = signedDrift > 0 ? -0.02 : 0.02;
    final base = _activeClips[clipId] == null
        ? _clock.rate
        : _targetSpeedFor(_activeClips[clipId]!, _clock.positionMs);
    final clip = _activeClips[clipId];
    await _applySpeedAndPitch(
      voice,
      (base + nudge).clamp(0.5, 2.0).toDouble(),
      clip?.rateAutomation.pitchMode ?? pitchModePreserve,
      clipId: clipId,
    );
    unawaited(Future<void>.delayed(_driftSpeedNudgeDuration, () async {
      if (!_isCurrentVoice(clipId, voice, generation)) return;
      final clip = _activeClips[clipId];
      await _applySpeedAndPitch(
        voice,
        clip == null ? _clock.rate : _targetSpeedFor(clip, _clock.positionMs),
        clip?.rateAutomation.pitchMode ?? pitchModePreserve,
        clipId: clipId,
      );
    }));
  }

  Object _beginTransportHold() {
    // Both explicit hold users run on the same sync chain; stop can retire
    // its current owner while a native control is still outstanding.
    final hold = _transportHold = Object();
    _clock.holdForBuffering();
    return hold;
  }

  void _finishTransportHold(Object? hold,
      {required bool settled, bool syncVoicesOnAbort = false}) {
    if (hold != null) {
      if (!identical(_transportHold, hold)) return;
      _transportHold = null;
    }
    if (settled) {
      _updateBufferingHold(releaseIfUnassigned: hold != null);
    } else if (hold != null) {
      _clock.releaseHold(syncVoices: syncVoicesOnAbort);
    }
  }

  void _updateBufferingHold({bool releaseIfUnassigned = false}) {
    // Voice events and passive timer work cannot settle an explicit command.
    if (!_started || _transportHold != null || _authoredRenewalPending) return;
    // Control work may settle after the clock crosses a boundary. Its old
    // gain/seek cursor cannot decide which voices may freeze the clock now.
    final active = _model.activeClipsAt(_clock.positionMs);
    final demanded = _eligibleClips(active);
    // A passive, paused handback with only retired sources has no eligible
    // owner to settle its existing hold. Leave the clock's timeout wake armed.
    if (!releaseIfUnassigned &&
        !_clock.isPlaying &&
        active.isNotEmpty &&
        demanded.isEmpty) {
      return;
    }
    var hasUnassigned = false;
    var hasBuffering = false;
    for (final clip in demanded) {
      final status = _voiceStatus[clip.id];
      // JustAudio's completed event preserves the previous isReady bit. EOF
      // is neither a playable peer nor a reason to keep waiting for Ready.
      if (status == VoiceEventKind.completed ||
          status == VoiceEventKind.error) {
        continue;
      }
      final voice = _activeVoices[clip.id];
      if (voice == null) {
        hasUnassigned = true;
      } else if (_clock.isPlaying
          ? _observeStart(clip.id, voice)
          : voice.isReady && _loadAcknowledged(clip.id, voice)) {
        _clock.releaseHold(syncVoices: false);
        return;
      } else {
        hasBuffering = true;
      }
    }
    // An unpublished boundary needs the next clock tick to assign its voices.
    // Passively leave the clock alone; an explicit command relinquishing its
    // hold must let that tick run because no assignment can wake it yet.
    if (hasUnassigned && !releaseIfUnassigned) return;
    if (hasBuffering && !hasUnassigned) {
      _clock.holdForBuffering();
    } else {
      // Unassigned, empty or entirely terminal demand: resume at the cursor.
      _clock.releaseHold(syncVoices: false);
    }
  }

  void _warmLookAhead(int globalMs, Set<String> activeRefs) {
    final end = globalMs + _lookAhead.inMilliseconds;
    final protect =
        _activeClips.values.map((clip) => clip.audioSourceRef).toSet();
    for (final clip in _model.clips) {
      if (clip.audioUnavailable ||
          clip.timelineStartMs < globalMs ||
          clip.timelineStartMs > end) {
        continue;
      }
      if (activeRefs.contains(clip.id)) continue;
      unawaited(_resolver.warm(clip.audioSourceRef, protect: protect));
    }
  }

  void _attachVoice(Voice voice) {
    _voiceSubscriptions[voice] = voice.events.listen((event) {
      final clipId = _activeVoices.entries
          .where((entry) => identical(entry.value, voice))
          .map((entry) => entry.key)
          .cast<String?>()
          .firstOrNull;
      if (clipId == null) return;
      final owner = _sourceOwners[voice];
      if (owner?.sourceAuthorityCurrent == false) return;
      // During authored preparation the awaited Load owns readiness and error
      // publication (including a possible first rejected object attempt).
      if (owner?.preparingAuthoredSource != null) return;
      if (owner?.controlFailure != null) {
        // A processing Ready is not an acknowledgement of the failed control.
        // A new processing rejection also invalidates an in-flight Play retry.
        if (event.kind == VoiceEventKind.error) {
          owner!.controlFailure = Object();
        }
        return;
      }
      if (event.kind == VoiceEventKind.started) {
        // A wake, not a processing-state change. Read the current traversal's
        // receipt again, since this callback can follow a seek or replacement.
        if (_observeStart(clipId, voice)) {
          _publishStatus();
          _updateBufferingHold();
        }
        return;
      }
      if (event.kind == VoiceEventKind.error) {
        owner?.revokeRead(terminal: true);
      } else if (event.kind == VoiceEventKind.completed && owner != null) {
        owner
          ..revokeRead()
          ..readCompleted = true
          ..playAlongLifetime = null;
      }
      if (event.kind != VoiceEventKind.ready &&
          _voiceStatus[clipId] == VoiceEventKind.ready) {
        if (owner != null) owner.playAlongReadinessEpoch++;
      }
      _voiceStatus[clipId] = event.kind;
      _publishStatus();
      _updateBufferingHold();
    });
  }

  int _localPosition(MixClip clip, int globalMs) {
    return math.max(0, clip.sourcePositionAt(globalMs));
  }

  bool _ordinaryJoinAligned(MixClip clip, int seekMs, int liveMs) =>
      (_localPosition(clip, liveMs) - _localPosition(clip, seekMs)).abs() <=
      _driftSpeedNudgeThreshold.inMilliseconds;

  double _targetSpeedFor(MixClip clip, int globalMs) {
    return (_clock.rate * clip.playbackRateAt(globalMs))
        .clamp(0.5, 2.0)
        .toDouble();
  }

  /// Pushes [gain] to [voice], skipping the platform call when the player
  /// already holds that value.
  Future<void> _setVoiceVolume(Voice voice, double gain,
      {bool revokeReadOnFailure = true}) async {
    final clamped = gain.clamp(0.0, 1.0).toDouble();
    final previous = _voiceGain[voice];
    final pending = _gainDrains[voice];
    if (pending == null &&
        previous != null &&
        (previous - clamped).abs() < _gainEpsilon) {
      return;
    }
    _voiceGain.remove(voice);
    final owner = revokeReadOnFailure ? _sourceOwners[voice] : null;
    final applying = () async {
      try {
        await voice.setVolume(clamped);
        // Cache acknowledgement, not submission: an older call can finish
        // after retirement's zero and must not leave that zero cached.
        _voiceGain[voice] = clamped;
      } catch (_) {
        _voiceGain.remove(voice);
        owner?.revokeRead(terminal: true);
        rethrow;
      }
    }();
    final settled =
        applying.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    late final Future<void> drain;
    drain =
        Future.wait<void>([if (pending != null) pending, settled]).then((_) {
      if (identical(_gainDrains[voice], drain)) _gainDrains.remove(voice);
    });
    _gainDrains[voice] = drain;
    await applying;
  }

  Future<void> _applyPlaybackTuning(
    Voice voice,
    MixClip clip,
    int globalMs, {
    bool revokeReadOnFailure = true,
    bool Function()? controlsCurrent,
  }) {
    return _applySpeedAndPitch(
      voice,
      _targetSpeedFor(clip, globalMs),
      clip.rateAutomation.pitchMode,
      clipId: clip.id,
      revokeReadOnFailure: revokeReadOnFailure,
      controlsCurrent: controlsCurrent,
    );
  }

  Future<void> _applyNeutralPlaybackTuning(Voice voice) {
    return _applySpeedAndPitch(voice, 1, pitchModePreserve);
  }

  Future<void> _applySpeedAndPitch(Voice voice, double rate, String pitchMode,
      {String? clipId,
      bool revokeReadOnFailure = true,
      bool Function()? controlsCurrent}) async {
    if (controlsCurrent?.call() == false) return;
    final safeRate = rate.clamp(0.5, 2.0).toDouble();
    final pitchFactor = pitchFactorForRate(
      rate: safeRate,
      pitchMode: pitchMode,
    );
    final previous = _voiceTuning[voice];
    final speedChanged = previous == null ||
        (previous.speed - safeRate).abs() >= _tuningRateEpsilon;
    final pitchChanged = previous == null ||
        (previous.pitchFactor - pitchFactor).abs() >= _tuningPitchEpsilon;

    final appliedSpeed = speedChanged ? safeRate : previous.speed;
    final bool pitchSupported;
    final appliedPitchFactor =
        pitchChanged ? pitchFactor : previous.pitchFactor;
    final owner = _sourceOwners[voice];
    if (safeRate != 1 || pitchFactor != 1) owner?.playAlongLifetime = null;
    if (controlsCurrent != null && (speedChanged || pitchChanged)) {
      // A late join may be superseded while a submitted control's reply is
      // held. Its successor cannot skip retuning against the pre-command cache.
      _voiceTuning.remove(voice);
    }
    try {
      if (speedChanged) await voice.setSpeed(safeRate);
      if (controlsCurrent?.call() == false) return;
      pitchSupported = pitchChanged
          ? await voice.setPitch(pitchFactor)
          : previous.pitchSupported;
    } catch (_) {
      if (revokeReadOnFailure) owner?.revokeRead(terminal: true);
      rethrow;
    }
    if (controlsCurrent?.call() == false) return;
    _voiceTuning[voice] = _PlaybackTuningState(
      speed: appliedSpeed,
      pitchFactor: appliedPitchFactor,
      pitchSupported: pitchSupported,
    );

    if (clipId == null) return;
    final needsPitchLock =
        (pitchFactor - 1).abs() < 0.0001 && (safeRate - 1).abs() >= 0.0001;
    _setPitchFallback(clipId, !pitchSupported && needsPitchLock);
  }

  void _publishStatus() {
    if (!_voiceStatusController.isClosed) {
      _voiceStatusController.add(Map.unmodifiable(_voiceStatus));
    }
  }

  void _retireTerminalStatuses(TimelineModel model) {
    if (_terminalClips.isEmpty) return;
    final clipsById = {for (final clip in model.clips) clip.id: clip};
    var changed = false;
    for (final entry in _terminalClips.entries.toList(growable: false)) {
      final replacement = clipsById[entry.key];
      if (replacement != null &&
          _sameAuthoredDemand(entry.value, replacement)) {
        continue;
      }
      _terminalClips.remove(entry.key);
      if (!_activeVoices.containsKey(entry.key)) {
        _voiceStatus.remove(entry.key);
        changed = true;
      }
    }
    if (changed) _publishStatus();
  }

  void _publishDriftCorrection(DriftCorrectionEvent event) {
    if (!_driftCorrectionController.isClosed) {
      _driftCorrectionController.add(event);
    }
  }

  void _setPitchFallback(String clipId, bool enabled) {
    final changed = enabled
        ? _pitchFallbackClipIds.add(clipId)
        : _pitchFallbackClipIds.remove(clipId);
    if (changed) _publishPitchFallbacks();
  }

  void _clearPitchFallbackFor(String clipId) {
    if (_pitchFallbackClipIds.remove(clipId)) {
      _publishPitchFallbacks();
    }
  }

  void _clearPitchFallbacks() {
    if (_pitchFallbackClipIds.isEmpty) return;
    _pitchFallbackClipIds.clear();
    _publishPitchFallbacks();
  }

  void _publishPitchFallbacks() {
    if (!_pitchFallbackController.isClosed) {
      _pitchFallbackController.add(Set.unmodifiable(_pitchFallbackClipIds));
    }
  }
}

const double _tuningRateEpsilon = 0.001;
// Below this the gain change is inaudible, so it is not worth a platform call.
const double _gainEpsilon = 0.0005;
const double _tuningPitchEpsilon = 0.001;

class _PlaybackTuningState {
  const _PlaybackTuningState({
    required this.speed,
    required this.pitchFactor,
    required this.pitchSupported,
  });

  final double speed;
  final double pitchFactor;
  final bool pitchSupported;
}

class _VoiceSourceOwner {
  _VoiceSourceOwner(MixClip clip)
      : clipId = clip.id,
        queueItemId = clip.queueItemId,
        trackId = clip.trackId,
        audioSourceRef = clip.audioSourceRef,
        signedSource = clip.signedSource,
        _borrowedSourceAuthority = clip.borrowedSourceAuthority;

  final String clipId;
  final String? queueItemId;
  final String trackId;
  final String audioSourceRef;
  final SignedAudioSourceBinding? signedSource;
  final bool Function()? _borrowedSourceAuthority;
  bool get sourceAuthorityCurrent => _borrowedSourceAuthority?.call() != false;
  Object? playAlongLifetime;
  int playAlongReadinessEpoch = 0;
  ResolvedAudioSource? source;
  Future<void>? rejectedLoadUnload;
  int? parkedRenewalLoadRevision;
  _LateJoin? lateJoin;
  // The temporary join task may time out or lose its model without granting
  // start authority to the assigned decoder's old Ready/Seek state.
  bool needsOrdinaryJoinAlignment = false;
  Object? controlFailure;
  int? preparingModelRevision;
  int? pendingPlayTraversal;
  bool Function([MixClip?])? preparingAuthoredSource;
  _SourceReadScope? readScope;
  bool _readFailed = false;
  bool readCompleted = false;
  bool get readTerminal => _readFailed || readCompleted;
  int traversal = 0;
  int acknowledgedTraversal = 0;
  int? startedTraversal;
  int? observedStartTraversal;
  int? startedSeekRevision;
  bool startObservationRetired = false;
  _HardResync? hardResync;
  // Background controls cannot unmute an unaligned join, resync or failure.
  bool get blocksBackgroundControls {
    final target = hardResync?.traversal;
    return needsOrdinaryJoinAlignment ||
        controlFailure != null ||
        (target != null &&
            (target == traversal + 1 ||
                (target == traversal && target != acknowledgedTraversal)));
  }

  void revokeRead({bool terminal = false}) {
    readScope?.revoked = true;
    _readFailed |= terminal;
  }
}

class _HardResync {
  _HardResync(this.traversal, this.modelRevision);
  final int traversal;
  int modelRevision;
}

/// One readiness observation and at most one join per assignment. Readiness
/// settlement ends the subscription even while native join controls are pending.
class _LateJoin {
  _LateJoin(this.modelRevision, this._ownsDemand);

  int modelRevision;
  final bool Function(int modelRevision) _ownsDemand;
  bool isCurrent() => !cancelled && _ownsDemand(modelRevision);
  final _readiness = Completer<bool>();
  StreamSubscription<VoiceEvent>? _subscription;
  Timer? _timeout;
  bool cancelled = false;

  Future<bool> get readiness => _readiness.future;

  void wait(Voice voice, Duration timeout, bool Function() loadAcknowledged) {
    _timeout = Timer(timeout, () => settleReadiness(false));
    _subscription = voice.events.listen((event) {
      if (!loadAcknowledged()) return;
      if (event.kind == VoiceEventKind.ready && voice.isReady) {
        settleReadiness(true);
      } else if (event.kind == VoiceEventKind.error) {
        settleReadiness(false);
      }
    },
        onError: (Object _, StackTrace __) => settleReadiness(false),
        onDone: () => settleReadiness(false));
  }

  void settleReadiness(bool ready) {
    if (_readiness.isCompleted) return;
    _timeout?.cancel();
    unawaited(_subscription?.cancel());
    _subscription = null;
    _readiness.complete(ready);
  }

  void cancel() {
    cancelled = true;
    settleReadiness(false);
  }
}

class _SourceReadScope {
  bool revoked = false;
}

/// Only an entered decoder Load that returned an error, never a timeout,
/// resolver failure, lost owner, capacity refusal or failed playback command.
final class CandidateLoadFailure implements Exception {
  const CandidateLoadFailure(this.cause);
  final Object cause;
}

/// One budget for the selected incumbent's retirement and replacement Load.
/// Racing an ACK never cancels or transfers its per-voice native tail.
class _RenewalLoadWindow {
  _RenewalLoadWindow(this.duration,
      {this.canLoad,
      this.classifyLoadFailure = false,
      this.preservePeers = false});
  final bool classifyLoadFailure;

  final Duration duration;
  final bool Function()? canLoad;
  final bool preservePeers;
  final _expiry = Completer<bool>();
  Timer? _timer;

  bool get expired => _expiry.isCompleted;

  Future<bool> acknowledges(Future<void> mutation) {
    _timer ??= Timer(duration, () => _expiry.complete(false));
    return Future.any([_expiry.future, mutation.then((_) => true)]);
  }

  void close() => _timer?.cancel();
}

class _PreparedVoice {
  final MixClip clip;
  final Voice voice;

  const _PreparedVoice(this.clip, this.voice);
}

class _PrepareResult {
  final _PreparedVoice? prepared;
  final bool shouldRetryAfterFreeingActive;

  const _PrepareResult({
    this.prepared,
    this.shouldRetryAfterFreeingActive = false,
  });
}

class _LoadedSourceIdentity {
  final String audioSourceRef;
  final bool isLocal;
  final String uriIdentity;
  final int? descriptorTrackId;
  final String? descriptorEtag;
  final String? descriptorStorageKeyVersion;
  final int? descriptorSizeBytes;
  final String? descriptorContentType;

  const _LoadedSourceIdentity({
    required this.audioSourceRef,
    required this.isLocal,
    required this.uriIdentity,
    required this.descriptorTrackId,
    required this.descriptorEtag,
    required this.descriptorStorageKeyVersion,
    required this.descriptorSizeBytes,
    required this.descriptorContentType,
  });

  factory _LoadedSourceIdentity.from(MixClip clip, ResolvedAudioSource source) {
    final descriptor = source.descriptor;
    return _LoadedSourceIdentity(
      audioSourceRef: clip.audioSourceRef,
      isLocal: source.isLocal,
      uriIdentity: descriptor == null
          ? source.uri.toString()
          : audioObjectIdentity(source.uri.toString()) ?? source.uri.toString(),
      descriptorTrackId: descriptor?.trackId,
      descriptorEtag: descriptor?.etag,
      descriptorStorageKeyVersion: descriptor?.storageKeyVersion,
      descriptorSizeBytes: descriptor?.sizeBytes,
      descriptorContentType: descriptor?.contentType,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is _LoadedSourceIdentity &&
      other.audioSourceRef == audioSourceRef &&
      other.isLocal == isLocal &&
      other.uriIdentity == uriIdentity &&
      other.descriptorTrackId == descriptorTrackId &&
      other.descriptorEtag == descriptorEtag &&
      other.descriptorStorageKeyVersion == descriptorStorageKeyVersion &&
      other.descriptorSizeBytes == descriptorSizeBytes &&
      other.descriptorContentType == descriptorContentType;

  @override
  int get hashCode => Object.hash(
        audioSourceRef,
        isLocal,
        uriIdentity,
        descriptorTrackId,
        descriptorEtag,
        descriptorStorageKeyVersion,
        descriptorSizeBytes,
        descriptorContentType,
      );
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
