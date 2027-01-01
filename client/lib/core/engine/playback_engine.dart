import 'dart:async';

import 'click_audition_projection.dart';
import 'click_auditioner.dart';
import 'engine_audio_source_resolver.dart';
import 'procedural_click_audio_source.dart';
import 'timeline_clock.dart';
import 'timeline_model.dart';
import 'voice.dart';
import 'voice_pool.dart';
import 'native_playback_backend.dart';

/// Discrete monitoring separates deck EOF from master EOF. A backend can
/// require an additional certificate from the same drained output lifetime.
typedef SignedNaturalCutoff = ({
  Future<bool> Function(void Function() whenRetryable) tryClose,
  bool splitOutput,
  bool Function() qualifiesEnd
});

abstract interface class SignedQueueNaturalCutoff {
  bool get cueBlocksNaturalCutoff;
  SignedNaturalCutoff? captureNaturalCutoff(MixClip clip);
}

/// A single staged listening occurrence, not a prepared-stem mix. Its clock
/// uses canonical global milliseconds (including the occurrence's offset).
abstract class SignedQueueBackend implements NativePlaybackBackend {
  /// Test both ordinary occurrence bounds and the staged decoder's own EOF.
  bool canActivateAt(int globalMs);

  /// A preparation-only fence; it does not replace accepted output custody.
  bool get sourceAdmissionCurrent;

  /// The cached MP3 authorization for an already-owned ordinary source.
  /// Cache retirement revokes DJ admission, not an incumbent renderer lease.
  bool Function()? get ordinaryRollbackAuthorized;

  /// Exact ordinary remote URI qualified for an automatic failed-Start
  /// rollback. Its authorization includes URL freshness at a new Load.
  Uri? get ordinaryRollbackRemoteUri;

  /// Once activated, [activeClips] reports exactly the staged [MixClip]. The
  /// clock's `isPlaying` reports canonical play intent, not paused jog motion.
  /// Emit `completedStream` only for acknowledged forward source EOF.
  ///
  /// Claim the Runner lane and bind the final cursor after legacy drain. A
  /// successful receipt returns the exact accepted initial global cursor,
  /// independently of any subsequently published position. Null is refusal.
  /// Check [stillCurrent] at native admission/receipt, not just at dispatch.
  /// Until that receipt, neither jog input nor output may be enabled.
  Future<int?> activate({
    required int globalPositionMs,
    required int canonicalDurationMs,
    required bool playing,
    required bool Function() stillCurrent,
  });

  /// Apply Play/Pause to the active assignment without reopening output.
  /// Return true only after its own native ACK passed [stillCurrent]. Never
  /// publish a late receipt or retry an uncertain command on another owner.
  Future<bool> setTransportPlaying(bool playing,
      {required bool Function() stillCurrent});

  /// Retire jog input and any unaccepted activation immediately. Does not
  /// imply drain. Retain the last accepted cursor until [close] acknowledges
  /// output drain and lane release. A failed close must be retryable.
  void park();

  /// Also relinquishes the Runner lane. Keep [clock.positionMs] readable and
  /// frozen at the final accepted cursor after drain, including on pause/EOF.
  @override
  Future<void> close();
}

/// Terminal renderer time, not a Queue seek coordinate. Fraction and the
/// selected slot's decoded sample rate survive until canonical conversion.
typedef SignedQueueHandbackCursor = ({
  String cueId,
  String queueItemId,
  double sourceFrame,
  int sourceRateHz,
  int sourceFrames,
  bool fractionalMp3,
  int? decodedDurationOverrideMs,
});

/// A certified drain, with or without a usable terminal observation.
typedef SignedQueueHandbackDrain = ({SignedQueueHandbackCursor? cursor});

/// An intent against the incumbent backend, captured before input retirement.
typedef SignedQueueHandbackRequest = ({
  SignedQueueBackend backend,
  bool Function() fence,
  // Null means positive nonadmission. An uncertain reply must throw.
  Future<SignedQueueHandbackDrain?> Function() close,
});

/// Resolve and stage the exact supplied occurrence with input/output disabled.
/// Preparation is bounded by the provider (IO, bytes and time); honor the
/// predicate while staging and clean up if throwing or returning null.
/// Returning transfers custody even if the request has since retired.
typedef PrepareSignedQueueBackend = Future<SignedQueueBackend?> Function(
    MixClip clip, bool Function() stillCurrent);

class _SignedQueueLease {
  _SignedQueueLease(this.backend, this.clip, this.ownerCurrent, this.position,
      this.wasPlaying);

  final SignedQueueBackend backend;
  final MixClip clip;
  final bool Function() ownerCurrent;
  int position;
  final bool wasPlaying;
  // While signed output is accepted, its original is independently pinned
  // already. Retire this reference on Close, without widening READY admission.
  ResolvedAudioSource? rollbackSource;
  bool parked = false;
  Completer<void>? handback;
  bool accepted = false;
}

class ClipCompletionEvent {
  final String clipId;
  final String trackId;
  final bool wasSkipped;

  const ClipCompletionEvent({
    required this.clipId,
    required this.trackId,
    required this.wasSkipped,
  });
}

abstract class PlaybackEngineControls {
  bool get isPlaying;
  int get positionMs;
  int get durationMs;
  Stream<int> get positionMsStream;
  Stream<bool> get isPlayingStream;

  Future<void> play();
  Future<void> pause();
  Future<void> seek(int globalMs);
}

class PlaybackEngine implements PlaybackEngineControls {
  factory PlaybackEngine({
    TimelineClock? clock,
    NativePlaybackBackendFactory? nativeBackendFactory,
    VoicePool? voicePool,
    VoiceFactory? voiceFactory,
    ClickAudioOutputFactory clickAudioOutputFactory = JustAudioClickOutput.new,
    EngineAudioSourceResolver resolver =
        const DirectEngineAudioSourceResolver(),
  }) {
    final actualClock = clock ?? DefaultTimelineClock();
    return PlaybackEngine._(
      nativeBackendFactory: nativeBackendFactory,
      clock: actualClock,
      ownsClock: clock == null,
      pool: voicePool ??
          VoicePool(
            clock: actualClock,
            voiceFactory: voiceFactory ??
                () => JustAudioVoice(
                      debugId: 'mix-${DateTime.now().microsecondsSinceEpoch}',
                    ),
            resolver: resolver,
          ),
      clickAuditioner: ClickAuditioner(
        clock: actualClock,
        outputFactory: clickAudioOutputFactory,
      ),
    );
  }

  PlaybackEngine.withClock({
    required TimelineClock clock,
    required VoiceFactory voiceFactory,
    ClickAudioOutputFactory clickAudioOutputFactory = JustAudioClickOutput.new,
    EngineAudioSourceResolver resolver =
        const DirectEngineAudioSourceResolver(),
  }) : this._(
          clock: clock,
          ownsClock: false,
          pool: VoicePool(
              clock: clock, voiceFactory: voiceFactory, resolver: resolver),
          clickAuditioner: ClickAuditioner(
            clock: clock,
            outputFactory: clickAudioOutputFactory,
          ),
        );

  PlaybackEngine._({
    required TimelineClock clock,
    required bool ownsClock,
    required VoicePool pool,
    required ClickAuditioner clickAuditioner,
    NativePlaybackBackendFactory? nativeBackendFactory,
  })  : _clock = clock,
        _ownsClock = ownsClock,
        _pool = pool,
        _clickAuditioner = clickAuditioner,
        _nativeFactory = nativeBackendFactory {
    _bind();
  }

  final TimelineClock _clock;
  final NativePlaybackBackendFactory? _nativeFactory;
  NativePlaybackBackend? _native;
  bool _nativeOpening = false;
  _SignedQueueLease? _signed;
  bool _legacyPoolNeedsStart = false;
  bool _signedActivationBusy = false;
  bool _disposed = false;
  final _positionEvents = StreamController<int>.broadcast();
  final _playingEvents = StreamController<bool>.broadcast();
  final _completionEvents = StreamController<void>.broadcast();
  final _runtimeEvents = StreamController<void>.broadcast();
  final _errors = StreamController<Object>.broadcast();
  Map<String, String> _expectedHashes = {};
  bool get usesNativeBackend => _native != null;
  bool get supportsNativePreparedPlayback => _nativeFactory != null;
  int get preparedNativeBytes => _native?.preparedBytes ?? 0;
  int get nativeDecoderCount => _native?.decoderCount ?? 0;
  List<MixClip> get activeClips =>
      (_signed?.accepted == true ? _signed!.backend.activeClips : null) ??
      _native?.activeClips ??
      List.unmodifiable(_pool.activeClips.values);
  int get activeVoiceCount => activeClips.length;

  bool hasStartedCue(String? clipId) =>
      _signed?.accepted == true ||
      _native != null ||
      _pool.hasStartedCue(clipId);

  bool isCueStartRefused(String? clipId) =>
      _signed?.accepted != true &&
      _native == null &&
      _pool.isCueStartRefused(clipId);
  Set<String> get pitchFallbackClipIds =>
      usesNativeBackend ? const {} : _pool.pitchFallbackClipIds;
  bool get hasPitchFallback => pitchFallbackClipIds.isNotEmpty;
  Stream<void> get runtimeStateStream => _runtimeEvents.stream;
  Stream<void> get completedStream => _completionEvents.stream;
  Stream<Object> get playbackErrors => _errors.stream;

  bool get hasSignedQueueLease => _signed != null;

  /// For a visit retired during a conditional return: only its original,
  /// positively unparked lease may still owe explicit teardown.
  bool Function() captureUnparkedSignedLease() {
    final lease = _signed;
    return () =>
        lease != null &&
        identical(_signed, lease) &&
        !lease.parked &&
        lease.handback == null;
  }

  bool get acceptsSignedQueueInput =>
      _signed?.accepted == true &&
      !_signed!.parked &&
      _signed!.handback == null &&
      _signed!.ownerCurrent();
  bool get canStageSignedQueueBackend =>
      !_disposed &&
      !_signedActivationBusy &&
      _signed == null &&
      _native == null &&
      !_nativeOpening &&
      !hasClickOutputCustody &&
      _model.isStraightListeningQueue &&
      _clock.rate == 1 &&
      !_clock.isScrubbing;

  /// Transfer output custody only on the Queue command lane. Preparation does
  /// not park the ordinary player; opening native output waits for voice drain.
  Future<bool> activateSignedQueueBackend(
      SignedQueueBackend backend, MixClip clip,
      {required bool Function() stillCurrent,
      required bool Function() ownerCurrent}) async {
    if (!canStageSignedQueueBackend ||
        !stillCurrent() ||
        !clip.isActiveAt(_clock.positionMs) ||
        backend.clock.isPlaying ||
        backend.decoderCount != 1 ||
        backend.preparedBytes <= 0) {
      return false;
    }
    final lease = _signed = _SignedQueueLease(
        backend, clip, ownerCurrent, _clock.positionMs, _clock.isPlaying);
    bool current() =>
        identical(_signed, lease) &&
        !lease.parked &&
        ownerCurrent() &&
        stillCurrent();
    if (_legacyPoolNeedsStart && !_clock.isPlaying) {
      await _startLegacyPool();
      if (!current()) return false;
      await _pool.syncAt(lease.position, forceSeek: true);
    }
    if (!current()) return false;
    final capture =
        _pool.captureSingleSourceRead(clip.id, clip.queueItemId, clip.trackId);
    if (capture == null) return false;
    _signedActivationBusy = true;
    try {
      await _clock.pause();
      lease.position = _clock.positionMs;
      await _pool.pauseActive();
      if (!current() || !clip.isActiveAt(lease.position)) return false;
      final local =
          await capture.read((voice) async => voice.currentLocalPositionMs);
      if (!current() ||
          local == null ||
          local < 0 ||
          local >= clip.selectedDurationMs) {
        return false;
      }
      final global = clip.timelineStartMs + local;
      lease.position = global;
      if (!backend.canActivateAt(global)) return false;
      if (lease.wasPlaying && backend.ordinaryRollbackAuthorized != null) {
        lease.rollbackSource = _pool.retainSignedQueueRollbackSource(clip,
            remoteUri: backend.ordinaryRollbackRemoteUri);
        if (lease.rollbackSource == null) return false;
      }
      _legacyPoolNeedsStart = true;
      await _pool.stop();
      await _pool
          .syncAt(global); // Also crosses any entered pool reconciliation.
      if (!current()) return false;
      final ack = await backend.activate(
          globalPositionMs: global,
          canonicalDurationMs: _model.durationMs,
          playing: lease.wasPlaying,
          stillCurrent: current);
      if (!current() || ack == null) return false;
      if (ack != global ||
          backend.activeClips.length != 1 ||
          !identical(backend.activeClips.single, clip) ||
          backend.clock.durationMs != _model.durationMs ||
          backend.clock.isPlaying != lease.wasPlaying) {
        throw StateError('Invalid signed Queue activation');
      }
      lease.accepted = true;
      await _rebind();
      return current();
    } finally {
      _signedActivationBusy = false;
    }
  }

  Future<void> _startLegacyPool({bool syncInitialPosition = true}) async {
    if (!_legacyPoolNeedsStart) return;
    await _pool.start(syncInitialPosition: syncInitialPosition);
    _legacyPoolNeedsStart = false;
  }

  bool get cueBlocksSignedNaturalCutoff {
    final backend = _signed?.backend;
    return backend is SignedQueueNaturalCutoff &&
        (backend as SignedQueueNaturalCutoff).cueBlocksNaturalCutoff;
  }

  SignedNaturalCutoff? captureSignedNaturalCutoff(MixClip clip) {
    final lease = _signed;
    final backend = lease?.backend;
    if (lease == null || backend is! SignedQueueNaturalCutoff) return null;
    final admitted = lease.ownerCurrent();
    final cutoff =
        (backend as SignedQueueNaturalCutoff).captureNaturalCutoff(clip);
    if (cutoff == null) return null;
    return (
      tryClose: (whenRetryable) async {
        if (!identical(lease, _signed) ||
            lease.parked ||
            !lease.ownerCurrent()) {
          return false;
        }
        try {
          if (!await cutoff.tryClose(whenRetryable)) return false;
        } catch (_) {
          // No affirmative nonadmission: never resume input or ordinary audio.
          if (identical(lease, _signed)) parkSignedQueueBackend();
          rethrow;
        }
        if (!identical(lease, _signed)) return false;
        await _finishSignedRelease(lease, lease.clip);
        return true;
      },
      splitOutput: cutoff.splitOutput,
      qualifiesEnd: () => admitted && cutoff.qualifiesEnd(),
    );
  }

  void parkSignedQueueBackend() {
    final lease = _signed;
    if (lease == null || lease.parked) return;
    lease.parked = true;
    // A typed close already at Runner owns the next answer. If it loses,
    // deliver this explicit Park then; never race it with a second close.
    if (lease.handback == null) lease.backend.park();
  }

  Future<SignedQueueHandbackDrain?> closeSignedQueueHandback(
      SignedQueueHandbackRequest request) async {
    final lease = _signed;
    if (lease == null ||
        !acceptsSignedQueueInput ||
        !identical(lease.backend, request.backend) ||
        !request.fence()) {
      return null;
    }
    final handback = lease.handback = Completer<void>();
    final onAir = lease.backend.activeClips.singleOrNull ?? lease.clip;
    try {
      final drain = await request.close();
      if (drain == null) {
        if (lease.parked) lease.backend.park();
        return null;
      }
      await _finishSignedRelease(lease, onAir);
      return drain;
    } catch (_) {
      lease.parked = true; // Unknown admission is never permission to resume.
      rethrow;
    } finally {
      lease.handback = null;
      handback.complete();
    }
  }

  /// Close error retains the exclusive lease. No caller may resume ordinary
  /// output on an uncertain drain. This is separate from selecting a cursor.
  Future<void> releaseSignedQueueBackend() async {
    final lease = _signed;
    if (lease == null) return;
    final onAir = lease.backend.activeClips.singleOrNull ?? lease.clip;
    parkSignedQueueBackend();
    if (lease.handback case final pending?) {
      await pending.future;
      if (!identical(lease, _signed)) return;
    }
    await lease.backend.close();
    await _finishSignedRelease(lease, onAir);
  }

  Future<void> _finishSignedRelease(
      _SignedQueueLease lease, MixClip onAir) async {
    if (!identical(_signed, lease)) return;
    final observed = lease.backend.clock.positionMs;
    final position = lease.accepted &&
            observed >= onAir.timelineStartMs &&
            observed <= onAir.timelineEndMs
        ? observed
        : lease.position;
    _signed = null;
    if (lease.rollbackSource case final source?) await source.release();
    await _rebind();
    await rebaseSignedQueueHandback(position);
  }

  /// Settle only the failed Start command. Later cleanup of an uncertain native
  /// Close does not inherit the original automatic Play intent.
  Future<void> rollbackSignedQueueActivation({
    required bool Function() stillCurrent,
  }) async {
    final lease = _signed;
    if (lease == null) return;
    final source = lease.rollbackSource;
    lease.rollbackSource = null;
    try {
      await releaseSignedQueueBackend();
      final authorized = lease.backend.ordinaryRollbackAuthorized;
      bool current() => stillCurrent() && (authorized?.call() ?? true);
      if (!lease.wasPlaying ||
          !current() ||
          isPlaying ||
          (authorized != null && _legacyPoolNeedsStart && source == null)) {
        return;
      }
      await _playGuarded(
          stillCurrent: current,
          rollback: source == null ? null : (clip: lease.clip, source: source));
    } finally {
      if (source != null) await source.release();
    }
  }

  Future<void> rebaseSignedQueueHandback(int globalMs) async {
    _requireNoSignedQueueLease();
    _forgetCompletionsAfter(globalMs);
    _lastPositionMs = globalMs;
    _manualPositionJumpPending = false;
    await _clock.seek(globalMs);
  }

  final _signedEnds = StreamController<MixClip>.broadcast(sync: true);
  Stream<MixClip> get signedQueueEnds => _signedEnds.stream;
  void reportSignedQueueError(Object error) => _errors.add(error);

  void _requireNoSignedQueueLease() {
    if (_signed != null) {
      throw StateError('Return the signed Queue lease on the Queue lane first');
    }
  }

  Future<void> selectPreparedBackend(
      {Map<String, String> expectedSourceHashes = const {}}) async {
    _requireNoSignedQueueLease();
    if (_native != null) {
      _expectedHashes = {..._expectedHashes, ...expectedSourceHashes};
      return;
    }
    if (_nativeFactory == null) {
      throw UnsupportedError(
          'Native prepared-stem playback is unavailable on this platform.');
    }
    if (_nativeOpening) throw StateError('Native prepared output is opening');
    // This backend opens via FFI, outside the macOS just_audio retirement seal.
    // Reserve its opening before yielding with _native still null.
    _nativeOpening = true;
    try {
      await _clock.pause();
      await _pool.loadMix(TimelineModel());
      await _pool.stop();
      final backend = _nativeFactory!();
      _native = backend;
      _expectedHashes = Map.of(expectedSourceHashes);
      await _rebind();
    } finally {
      _nativeOpening = false;
    }
  }

  Future<void> selectLegacyBackend() async {
    _requireNoSignedQueueLease();
    final native = _native;
    if (native == null) return;
    final position = native.clock.positionMs;
    await native.close(); // Failure retains current ownership, never fallback.
    _native = null;
    _expectedHashes = {};
    _clock.durationMs = _model.durationMs;
    await _clock.seek(position);
    await _rebind();
    await _pool.start();
  }

  Future<StemGainAcknowledgement> setStemGain(
      String queueItemId, String channel, double gain,
      {int rampMs = 8}) {
    final native = _native;
    if (native == null) {
      return Future.error(UnsupportedError('Native stems are not active.'));
    }
    return native.setStemGain(queueItemId, channel, gain, rampMs: rampMs);
  }

  Map<String, Map<String, double>> get liveStemOverrides =>
      _native?.liveStemOverrides ?? const {};

  Future<void> clearStemOverrides(String queueItemId) {
    final native = _native;
    if (native == null) {
      return Future.error(UnsupportedError('Native stems are not active.'));
    }
    return native.clearStemOverrides(queueItemId);
  }

  void cancelPreparedRequests() => _native?.cancelPreparation();

  Future<void> loadPreparedMixAt(
      TimelineModel model, int initialPositionMs) async {
    final native = _native;
    if (native == null) throw StateError('Prepared backend not selected.');
    await native.load(model,
        expectedSourceHashes: _expectedHashes,
        initialPositionMs: initialPositionMs);
    _model = model;
    _lastPositionMs = initialPositionMs;
    _completedClipIds.clear();
  }

  Future<void> replacePreparedMix(TimelineModel model) async {
    final native = _native;
    if (native == null) {
      throw UnsupportedError('Native prepared backend is not selected.');
    }
    await native.load(model,
        preserveActivePlayback: true, expectedSourceHashes: _expectedHashes);
    _model = model;
  }

  Future<void> _rebind() async {
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
    _bind();
  }

  final bool _ownsClock;
  final VoicePool _pool;
  final ClickAuditioner _clickAuditioner;
  final List<StreamSubscription> _subscriptions = [];
  final _clipCompletionController =
      StreamController<ClipCompletionEvent>.broadcast();

  TimelineModel _model = TimelineModel();
  int? _parkedContinuationPosition;
  int _lastPositionMs = 0;
  bool _manualPositionJumpPending = false;
  final Set<String> _completedClipIds = {};

  VoicePool get pool => _pool;
  TimelineClock get clock => _signed?.accepted == true
      ? _signed!.backend.clock
      : _native?.clock ?? _clock;
  TimelineModel get model => _model;
  bool get isPreparingQueueContinuation => _parkedContinuationPosition != null;
  Stream<({int fromMs, int toMs})> get ordinaryPlaybackAdvances {
    final clock = _clock;
    return clock is DefaultTimelineClock
        ? clock.playbackAdvances
        : const Stream.empty();
  }

  ClickAuditionState get clickAuditionState => _clickAuditioner.state;
  bool get hasClickOutputCustody => _clickAuditioner.hasOutputCustody;
  Stream<void> get clickOutputCustodyChanges =>
      _clickAuditioner.outputCustodyChanges;
  Stream<ClickAuditionState> get clickAuditionStateStream =>
      _clickAuditioner.stateStream;
  Stream<ClipCompletionEvent> get clipCompletionStream =>
      _clipCompletionController.stream;

  @override
  int get positionMs => _parkedContinuationPosition ?? clock.positionMs;
  @override
  int get durationMs =>
      isPreparingQueueContinuation ? _model.durationMs : clock.durationMs;
  @override
  bool get isPlaying => clock.isPlaying;
  @override
  Stream<int> get positionMsStream => _positionEvents.stream;
  @override
  Stream<bool> get isPlayingStream => _playingEvents.stream;

  Future<void> start() async {
    _requireNoSignedQueueLease();
    if (!usesNativeBackend) await _pool.start();
  }

  Future<void> loadMix(
    TimelineModel model, {
    bool preserveActivePlayback = false,
  }) async {
    _requireNoSignedQueueLease();
    if (_native != null) {
      await _native!.load(model,
          preserveActivePlayback: preserveActivePlayback,
          expectedSourceHashes: _expectedHashes);
      _model = model;
      return;
    }
    _model = model;
    if (preserveActivePlayback) {
      final clipIds = model.clips.map((clip) => clip.id).toSet();
      _completedClipIds.removeWhere((clipId) => !clipIds.contains(clipId));
    } else {
      _lastPositionMs = 0;
      _manualPositionJumpPending = false;
      _completedClipIds.clear();
    }
    final clickReplacement = _clickAuditioner.beginModelReplacement(model);
    try {
      await _pool.loadMix(
        model,
        preserveActivePlayback: preserveActivePlayback,
      );
    } finally {
      // Canonical voice readiness defines loadMix completion. Click audition
      // is reconciled only afterwards and never holds up model replacement.
      unawaited(
        _clickAuditioner.completeModelReplacement(clickReplacement),
      );
    }
  }

  /// Legacy signed-URL renewal prepares at a parked cursor. Only the exact
  /// completed pool sync can install the model and publish its Queue owner.
  Future<bool> prepareSourceRenewal(
    TimelineModel model,
    int positionMs, {
    required String cueId,
    required bool Function() canPublish,
    required void Function() publish,
    bool Function()? canLoad,
    bool classifyLoadFailure = false,
    Set<String>? authoredRenewalCueIds,
  }) async {
    _requireNoSignedQueueLease();
    assert(!usesNativeBackend);
    if (_legacyPoolNeedsStart) {
      if (!canPublish()) return false;
      // Only after certified drain. The parked preparation owns the first
      // sync: starting at the incumbent cursor would load the old URL first.
      await _startLegacyPool(syncInitialPosition: false);
      if (!canPublish()) return false;
    }
    var replacement = _clickAuditioner.beginModelReplacement(_model);
    try {
      return await _pool.prepareSourceRenewal(model, positionMs,
          cueId: cueId,
          canLoad: canLoad,
          classifyLoadFailure: classifyLoadFailure,
          authoredRenewalCueIds: authoredRenewalCueIds, commit: () {
        if (!canPublish()) return false;
        _model = model;
        replacement = _clickAuditioner.beginModelReplacement(model);
        publish();
        return true;
      });
    } finally {
      unawaited(_clickAuditioner.completeModelReplacement(replacement));
    }
  }

  /// Use the existing parked load/rollback transaction, but keep the trial's
  /// clock coordinates private until the Queue accepts the prepared model.
  Future<bool> prepareQueueContinuation(
    TimelineModel model,
    int positionMs, {
    required String cueId,
    required bool Function() canPublish,
    required void Function() publish,
    bool Function()? canLoad,
    bool classifyLoadFailure = false,
  }) async {
    if (usesNativeBackend || isPlaying || !canPublish()) return false;
    _parkedContinuationPosition = this.positionMs;
    try {
      return await prepareSourceRenewal(model, positionMs,
          cueId: cueId,
          classifyLoadFailure: classifyLoadFailure,
          canPublish: canPublish,
          canLoad: canLoad, publish: () {
        _lastPositionMs = clock.positionMs;
        _parkedContinuationPosition = null;
        publish();
        _positionEvents.add(clock.positionMs);
      });
    } finally {
      _parkedContinuationPosition = null;
    }
  }

  void replaceMixMetadata(TimelineModel model) {
    _requireNoSignedQueueLease();
    if (_native != null) {
      throw StateError(
          'Native metadata requires acknowledged replacePreparedMix.');
    }
    _model = model;
    final clickReplacement = _clickAuditioner.beginModelReplacement(model);
    try {
      _pool.replaceMixMetadata(model);
    } finally {
      unawaited(
        _clickAuditioner.completeModelReplacement(clickReplacement),
      );
    }
  }

  ClickAuditionLease openClickAudition(ClickAuditionRequest request) {
    _requireNoSignedQueueLease();
    if (_native != null) {
      throw UnsupportedError(
          'Click audition is unavailable on native prepared playback.');
    }
    return _clickAuditioner.open(request);
  }

  @override
  Future<void> play() => playGuarded(stillCurrent: () => true);

  /// Checks intent immediately before clock and voice dispatch, not afterwards.
  Future<void> playGuarded({required bool Function() stillCurrent}) =>
      _playGuarded(stillCurrent: stillCurrent);

  Future<void> playQueueHandbackGuarded(MixClip clip,
          {required bool Function() stillCurrent,
          bool alreadyPrepared = false}) =>
      _playGuarded(
          stillCurrent: stillCurrent,
          requiredReadyClip: clip,
          alreadyPrepared: alreadyPrepared);

  Future<void> _playGuarded(
      {required bool Function() stillCurrent,
      MixClip? requiredReadyClip,
      bool alreadyPrepared = false,
      ({MixClip clip, ResolvedAudioSource source})? rollback}) async {
    _requireNoSignedQueueLease();
    if (!stillCurrent()) return;
    if (_native != null) {
      await clock.play();
      if (!stillCurrent()) await clock.pause();
      return;
    }
    if (_model.clips.any((clip) =>
        clip.stemEdits != null ||
        Uri.tryParse(clip.audioSourceRef)?.scheme == 'soundq-prepared')) {
      throw UnsupportedError(
          'Prepared stem playback requires the native backend.');
    }
    _pool.beginCoordinatedResume(stillCurrent: stillCurrent);
    var completed = false;
    try {
      if (_legacyPoolNeedsStart) {
        await _startLegacyPool(syncInitialPosition: rollback == null);
        if (!stillCurrent()) return;
      }
      if (rollback == null) {
        if (!alreadyPrepared) {
          await _pool.syncAt(_clock.positionMs, forceSeek: true);
        }
      } else if (!await _pool.prepareSignedQueueRollback(
          rollback.clip, _clock.positionMs, rollback.source,
          stillCurrent: stillCurrent)) {
        return;
      }
      final readyClip = rollback?.clip ?? requiredReadyClip;
      if (!stillCurrent() ||
          (readyClip != null &&
              _pool.captureSingleSourceRead(
                      readyClip.id, readyClip.queueItemId, readyClip.trackId) ==
                  null)) {
        return;
      }
      // Refuse transport when all actual demand is retired. A healthy peer
      // or a timeline gap keeps its ordinary Play behavior.
      final demanded = _model.activeClipsAt(_clock.positionMs);
      if (demanded.isNotEmpty &&
          !demanded.any((clip) => clip.borrowedSourceCurrent)) {
        return;
      }
      _pool.holdClockForFirstStart();
      await _clock.play();
      if (!stillCurrent()) return;
      await _pool.playActiveFromClock();
      completed = true;
      if (!stillCurrent()) return;
      unawaited(_clickAuditioner.transportChanged(forceSeek: true));
    } finally {
      // A clock already dispatched before cancellation is stopped; voice
      // dispatch itself is independently fenced inside VoicePool.
      if (!completed || !stillCurrent()) {
        await _clock.pause();
        await _pool.pauseActive();
      }
      _pool.endCoordinatedResume();
    }
  }

  @override
  Future<void> pause() async {
    _requireNoSignedQueueLease();
    if (_native != null) {
      await clock.pause();
      return;
    }
    await _clock.pause();
    await _pool.pauseActive();
    unawaited(_clickAuditioner.transportChanged(forceSeek: true));
  }

  void beginScrub() {
    _requireNoSignedQueueLease();
    clock.beginScrub();
    unawaited(_clickAuditioner.transportChanged(forceSeek: true));
  }

  void updateScrub(int globalMs) {
    _requireNoSignedQueueLease();
    _markManualPositionJump();
    clock.updateScrub(globalMs);
  }

  Future<void> endScrub(int globalMs) async {
    _requireNoSignedQueueLease();
    _markManualPositionJump();
    await clock.endScrub(globalMs);
    unawaited(_clickAuditioner.transportChanged(forceSeek: true));
  }

  @override
  Future<void> seek(int globalMs) async {
    _requireNoSignedQueueLease();
    _markManualPositionJump();
    await clock.seek(globalMs);
    unawaited(_clickAuditioner.transportChanged(forceSeek: true));
  }

  bool _seekingPausedRestore = false;

  /// Position the startup trial without granting its target voices until the
  /// independent clock receipt and the restore intent are both current.
  Future<void> seekPausedRestore(TimelineModel model, int globalMs) async {
    _requireNoSignedQueueLease();
    assert(_native == null);
    _seekingPausedRestore = true;
    // Park click output across the trial cursor. The accepted install or the
    // existing rollback will complete a newer model replacement.
    _clickAuditioner.beginModelReplacement(_model);
    try {
      await _pool.seekPausedRestore(globalMs, durationMs: model.durationMs);
      // This is initial placement, not traversal of the clips before it.
      _lastPositionMs = _clock.positionMs;
      _manualPositionJumpPending = false;
    } finally {
      _seekingPausedRestore = false;
    }
  }

  /// Installs the legacy model at an already acknowledged paused cursor.
  /// Only the accepted Queue can subsequently ask the pool for target demand.
  void installPausedRestoreMix(TimelineModel model) {
    _requireNoSignedQueueLease();
    assert(_native == null);
    _model = model;
    _completedClipIds.clear();
    _pool.installPausedRestoreMix(model);
  }

  /// The accepted model owns click reconciliation; its paused decoder work
  /// additionally requires the captured handback intent and source authority.
  void settlePausedRestoreMix({bool Function()? stillCurrent}) {
    _requireNoSignedQueueLease();
    assert(_native == null);
    final clickReplacement = _clickAuditioner.beginModelReplacement(_model);
    if (stillCurrent?.call() != false) {
      _pool.syncPausedRestoreTarget(stillCurrent: stillCurrent);
    }
    unawaited(_clickAuditioner.completeModelReplacement(clickReplacement));
  }

  Future<void> dispose() async {
    if (_disposed) return;
    await releaseSignedQueueBackend();
    await _native?.close();
    _disposed = true;
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
    await _clickAuditioner.dispose();
    await _pool.dispose();
    if (_ownsClock) await _clock.dispose();
    await _clipCompletionController.close();
    await _positionEvents.close();
    await _playingEvents.close();
    await _completionEvents.close();
    await _runtimeEvents.close();
    await _errors.close();
    await _signedEnds.close();
  }

  void _bind() {
    final signed = _signed;
    if (signed != null && signed.accepted) {
      bool current() =>
          identical(_signed, signed) && !signed.parked && signed.ownerCurrent();
      _subscriptions
        ..add(clock.positionMsStream.listen((position) {
          if (current()) _positionEvents.add(position);
        }))
        ..add(clock.isPlayingStream.listen((playing) {
          if (current()) _playingEvents.add(playing);
        }))
        ..add(clock.completedStream.listen((_) {
          if (current()) _signedEnds.add(signed.clip);
        }))
        ..add(signed.backend.errors.listen((error) {
          if (current()) {
            parkSignedQueueBackend();
            _errors.add(error);
          }
        }));
      return;
    }
    final boundClock = clock;
    _subscriptions
      ..add(boundClock.positionMsStream.listen((position) {
        if (_signed?.accepted == true ||
            isPreparingQueueContinuation ||
            _seekingPausedRestore) {
          return;
        }
        _onPosition(position);
        _positionEvents.add(position);
      }))
      ..add(boundClock.isPlayingStream.listen((playing) {
        if (_signed?.accepted != true) _playingEvents.add(playing);
      }))
      ..add(boundClock.completedStream.listen((_) {
        if (_signed?.accepted == true) return;
        _emitNaturalCompletions();
        _completionEvents.add(null);
      }))
      ..add(_pool.voiceStatusStream.listen((_) => _runtimeEvents.add(null)))
      ..add(_pool.pitchFallbackClipIdsStream
          .listen((_) => _runtimeEvents.add(null)));
    if (_native != null) {
      _subscriptions.add(_native!.errors.listen(_errors.add));
    }
  }

  void _markManualPositionJump() {
    _manualPositionJumpPending = true;
  }

  void _onPosition(int positionMs) {
    final isManualPositionJump =
        _manualPositionJumpPending || clock.isScrubbing;
    if (positionMs < _lastPositionMs) {
      _forgetCompletionsAfter(positionMs);
    }
    for (final clip in _model.clips) {
      if (_lastPositionMs < clip.timelineEndMs &&
          positionMs >= clip.timelineEndMs) {
        if (clip.timelineEndMs == clock.durationMs &&
            positionMs >= clock.durationMs &&
            !isManualPositionJump) {
          continue;
        }
        _emitCompletionForClip(
          clip,
          wasSkipped: isManualPositionJump,
        );
      }
    }
    if (_manualPositionJumpPending || positionMs != _lastPositionMs) {
      _manualPositionJumpPending = false;
    }
    _lastPositionMs = positionMs;
  }

  void _forgetCompletionsAfter(int positionMs) {
    for (final clip in _model.clips) {
      if (positionMs < clip.timelineEndMs) {
        _completedClipIds.remove(clip.id);
      }
    }
  }

  void _emitNaturalCompletions() {
    for (final clip in _model.activeClipsAt(clock.durationMs - 1)) {
      _emitCompletionForClip(clip, wasSkipped: false);
    }
  }

  void _emitCompletionForClip(MixClip clip, {required bool wasSkipped}) {
    if (!_completedClipIds.add(clip.id)) return;
    _clipCompletionController.add(ClipCompletionEvent(
      clipId: clip.id,
      trackId: clip.trackId,
      wasSkipped: wasSkipped,
    ));
  }
}
