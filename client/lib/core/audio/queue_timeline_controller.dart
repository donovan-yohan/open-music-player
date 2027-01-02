import 'dart:async';
import 'queue_ordering.dart';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';
import 'package:rxdart/rxdart.dart';

import '../cache/playback_cache_manager.dart' show PlaybackCacheLease;
import '../engine/playback_engine.dart';
import '../engine/native_playback_backend.dart';
import '../engine/tempo_automation.dart';
import '../engine/timeline_clock.dart';
import '../engine/timeline_model.dart';
import '../../models/timeline_clip.dart';
import '../../models/stem_edits.dart';
import '../storage/secure_storage.dart' show AuthSessionScope;
import 'playback_media_item_source.dart';
import 'signed_audio_url_service.dart'
    show
        SignedAudioDescriptor,
        SignedAudioUrlException,
        isCachedMp3IssuingSessionCurrent;
import 'playback_session.dart';
import 'queue_persistence.dart';

enum _QueueUpdate { replacement, signedUrlRenewal, authoredRenewal, analysis }

/// A renewal that reached the Queue lane but whose grant could not be used.
/// Its receipt fences observation, not permission to load or start transport.
final class QueueSourceRenewalRefusal extends SignedAudioUrlException {
  QueueSourceRenewalRefusal.expired({
    required super.trackId,
    required this.isCurrent,
  }) : super(
          code: 'PLAYBACK_URL_EXPIRED',
          message: 'The playback link expired. Try again to refresh it.',
        );

  final bool Function() isCurrent;
}

typedef QueueSourceRenewalSettlement = ({
  bool Function() isCurrent,
  QueueSourceRenewalRefusal? refusal,
});

typedef _EofRenewalReplay = ({
  PlaybackCue cue,
  TimelineModel model,
  TimelineClock clock,
  int selectionRevision,
});

final class _QueueExhaustion {
  _QueueExhaustion(this.queueItemId, this.selectionRevision, this.traversed,
      this.provisionalPosition,
      {this.explicitNext = false});

  final bool explicitNext;

  final String? queueItemId;
  final int selectionRevision;
  final bool traversed;
  final bool provisionalPosition;
  bool radio = false;
}

final class _SignedNextIntent {
  _SignedNextIntent(this.incumbent, this.model, this.signedSelection);

  final MixClip incumbent;
  final TimelineModel model;
  final int signedSelection;
  late bool Function() isCurrent;
  bool canTransfer = false;
  MixClip? positioned;
}

/// An in-memory Queue loan. Only its owning controller can capture or return
/// it; unlike a durable checkpoint it always carries the accepted traversal.
class BorrowedMixPreviewQueue {
  const BorrowedMixPreviewQueue._({
    required QueueTimelineController owner,
    required int incarnation,
    required int ordinaryEditRevision,
    required List<MediaItem> queue,
    required MixSession session,
    required List<int> playOrder,
    required PlaybackSnapshot cursor,
    required bool replayAtEnd,
    required bool radioNext,
    required bool shuffleEnabled,
    required LoopMode loopMode,
    required bool deferredDefaultAdoption,
    required bool wasPreviewQueue,
  })  : _owner = owner,
        _incarnation = incarnation,
        _ordinaryEditRevision = ordinaryEditRevision,
        _queue = queue,
        _session = session,
        _playOrder = playOrder,
        _cursor = cursor,
        _replayAtEnd = replayAtEnd,
        _radioNext = radioNext,
        _shuffleEnabled = shuffleEnabled,
        _loopMode = loopMode,
        _deferredDefaultAdoption = deferredDefaultAdoption,
        _wasPreviewQueue = wasPreviewQueue;

  final QueueTimelineController _owner;
  final int _incarnation;
  final int _ordinaryEditRevision;
  final List<MediaItem> _queue;
  final MixSession _session;
  final List<int> _playOrder;
  final PlaybackSnapshot _cursor;
  // The command may already have dismissed the continuation indicator.
  final bool _replayAtEnd;
  final bool _radioNext;
  final bool _shuffleEnabled;
  final LoopMode _loopMode;
  final bool _deferredDefaultAdoption;
  // A stopped preview borrowed again is still not eligible for persistence.
  final bool _wasPreviewQueue;

  bool get wasPlaying => _cursor.playing;
  Iterable<String> get trackIds => _queue.map((item) => item.id);
  bool get hasRequests => _playOrder.lastOrNull != _cursor.currentQueueIndex;
  Iterable<({MediaItem item, String queueItemId})> get requests sync* {
    final at = _playOrder.indexOf(_cursor.currentQueueIndex ?? -1);
    for (final index in _playOrder.skip(at + 1)) {
      yield (
        item: _queue[index],
        queueItemId: _session.clips[index].queueItemId
      );
    }
  }

  List<MediaItem> manualCarryOver() =>
      unplayedManualItems(_queue, _cursor.currentQueueIndex,
          playOrder: _shuffleEnabled ? _playOrder : null);
  bool get hasNewOrdinaryEdit =>
      _ordinaryEditRevision != _owner._ordinaryEditRevision;
  bool get signedSourcesCurrent => _queue
      .every((item) => playbackSourceAuthorityForItem(item)?.call() != false);

  int _targetFor(TimelineModel model, String cueId, int localMs) {
    final clip = model.clips.firstWhere((clip) => clip.id == cueId);
    final placement = clip.placement;
    final globalMs = _cursor.globalPosition.inMilliseconds;
    // Plain Queue geometry needs no arrangement-wide override.
    if (!model.isStraightListeningQueue &&
        globalMs >= 0 &&
        globalMs <= model.durationMs &&
        (clip.isActiveAt(globalMs) || model.overlapDepthAt(globalMs) == 0) &&
        clip.sourcePositionAt(globalMs) - placement.sourceStartMs == localMs) {
      return globalMs;
    }
    // A legacy listening layout needs only its selected trim-relative cursor.
    return clip.timelineMsForSourcePosition(placement.sourceStartMs + localMs);
  }
}

class QueueTimelineController {
  QueueTimelineController(this._engine, {math.Random? shuffleRandom})
      : _shuffleRandom = shuffleRandom ?? math.Random() {
    _bind();
    _subscriptions
        .add(_engine.ordinaryPlaybackAdvances.listen(_recordRadioAdvance));
  }

  final PlaybackEngine _engine;
  final math.Random _shuffleRandom;
  final List<StreamSubscription<dynamic>> _subscriptions = [];

  final BehaviorSubject<List<MediaItem>> _queueSubject = BehaviorSubject.seeded(
    const [],
  );
  final BehaviorSubject<int?> _currentIndexSubject = BehaviorSubject.seeded(
    null,
  );
  final BehaviorSubject<bool> _shuffleEnabledSubject = BehaviorSubject.seeded(
    false,
  );
  final BehaviorSubject<LoopMode> _loopModeSubject = BehaviorSubject.seeded(
    LoopMode.off,
  );
  final BehaviorSubject<Duration> _positionSubject = BehaviorSubject.seeded(
    Duration.zero,
  );
  final BehaviorSubject<Duration> _bufferedPositionSubject =
      BehaviorSubject.seeded(Duration.zero);
  final BehaviorSubject<Duration?> _durationSubject = BehaviorSubject.seeded(
    Duration.zero,
  );
  final BehaviorSubject<MediaItem?> _currentMediaItemSubject =
      BehaviorSubject.seeded(null);
  final BehaviorSubject<PlayerState> _playerStateSubject =
      BehaviorSubject.seeded(PlayerState(false, ProcessingState.idle));
  final BehaviorSubject<PlaybackSnapshot> _snapshotSubject =
      BehaviorSubject.seeded(PlaybackSnapshot.empty());

  /// Fires when the mix clock runs off the end of a non-empty queue with repeat
  /// off. Deliberately not a [BehaviorSubject]: this is an event, and a late
  /// subscriber must not be handed a stale "the queue already ended".
  final StreamController<Object> _queueExhaustedController =
      StreamController<Object>.broadcast();
  final _queueRetirements = StreamController<int>.broadcast(sync: true);
  _QueueExhaustion? _exhaustion;
  // The clock reports advances synchronously, but delivers completion later.
  // A command in that gap must still be able to veto automatic Catalog play.
  MixSession? _discoveryEnd;
  int _continuationRevision = 0;

  bool _disposed = false;
  ContinuationDisposition _continuationDisposition =
      ContinuationDisposition.none;

  bool isCurrentExhaustion(Object event) =>
      !_disposed && identical(event, _exhaustion);

  /// Automatic radio requires traversal. A tail Next is a separate command.
  /// Shuffle keeps the historical repeat-off completion contract.
  bool isCurrentRadioExhaustion(Object event) =>
      isCurrentExhaustion(event) &&
      event is _QueueExhaustion &&
      (event.traversed || event.explicitNext) &&
      event.queueItemId != null &&
      event.selectionRevision == _selectionRevision &&
      _currentCue()?.queueItemId == event.queueItemId;

  /// A signed DJ cutoff can also earn Library radio, but must never open
  /// Catalog listening, even after its signed lease has been released.
  bool isCurrentDiscoveryExhaustion(Object event) =>
      isCurrentRadioExhaustion(event) &&
      identical(_discoveryEnd, _session) &&
      _session.continuationAllowed &&
      !_session.hasExplicitPlacements &&
      (!_isMixPreviewQueue || _currentClip()?.catalogAudio != null) &&
      _loopMode == LoopMode.off &&
      _playOrder.lastOrNull == _currentIndex &&
      _signedStaging == null &&
      !_engine.hasSignedQueueLease &&
      !_engine.usesNativeBackend;

  bool get ordinaryRadioPlaying => !_isMixPreviewQueue && _radioPlaying;

  bool get catalogRadioActive =>
      _isMixPreviewQueue &&
      _engine.positionMs < _engine.durationMs &&
      _currentClip()?.catalogAudio?.available == true &&
      (_engine.isPlaying
          ? _radioPlaying
          : _radioSession && _processingState == ProcessingState.ready);

  bool get _radioSession =>
      !_disposed &&
      _loopMode == LoopMode.off &&
      _session.continuationAllowed &&
      !_session.hasExplicitPlacements &&
      _signedStaging == null &&
      !_engine.hasSignedQueueLease &&
      !_engine.usesNativeBackend;

  bool get _radioPlaying {
    if (!_radioSession || !_engine.isPlaying) return false;
    final clip = _currentClip();
    return clip != null && _engine.pool.startedForAdvance(clip);
  }

  /// Park the selected occurrence without seeking or reporting a natural end.
  Future<Object?> parkRadioNext(bool Function() current) {
    final session = _session;
    final selection = _selectionRevision;
    final revision = _continuationRevision;
    bool owns() =>
        !_disposed &&
        current() &&
        identical(session, _session) &&
        selection == _selectionRevision &&
        revision == _continuationRevision &&
        !canSkipNext &&
        _playOrder.lastOrNull == _currentIndex;
    return _enqueueCommand<Object?>(() async {
      if (!owns() || !ordinaryRadioPlaying) return null;
      await _pause();
      if (!owns() || _engine.isPlaying) return null;
      _discoveryEnd = session;
      return _exhaustion = _QueueExhaustion(
          _currentCue()?.queueItemId, selection, false, false,
          explicitNext: true);
    }, admission: (
      isCurrent: () => owns() && ordinaryRadioPlaying,
      refused: null
    ));
  }

  /// Next can return an active radio loan without fabricating a stream end.
  Object? Function()? captureRadioSkip(
      MediaItem? item, BorrowedMixPreviewQueue borrowed) {
    final audio = catalogAudioForItem(item);
    if (_disposed ||
        item?.extras?['discoveryRadio'] != true ||
        audio == null ||
        !audio.available ||
        !identical(audio, _currentClip()?.catalogAudio) ||
        _loopMode != LoopMode.off ||
        _signedStaging != null ||
        _engine.hasSignedQueueLease ||
        _engine.usesNativeBackend) {
      return null;
    }
    return _captureRadioReturn(borrowed);
  }

  Object? Function() captureRadioReturn(
      Object event, BorrowedMixPreviewQueue borrowed) {
    if (!isCurrentDiscoveryExhaustion(event)) return () => null;
    return _captureRadioReturn(borrowed);
  }

  /// Transfer only to the paused Queue that lent the renderer at EOF or Next.
  /// A plain Exit can never mint this callback.
  Object? Function() _captureRadioReturn(BorrowedMixPreviewQueue borrowed) {
    if (!_isMixPreviewQueue ||
        (!borrowed._replayAtEnd && !borrowed._radioNext) ||
        borrowed._wasPreviewQueue ||
        borrowed._owner != this) {
      return () => null;
    }
    final incarnation = _queueIncarnation;
    var spent = false;
    return () {
      if (spent ||
          _disposed ||
          _isMixPreviewQueue ||
          _engine.isPlaying ||
          _queueIncarnation != incarnation + 1 ||
          snapshot.currentCueId != borrowed._cursor.currentCueId ||
          !borrowed.signedSourcesCurrent ||
          !identical(_session, borrowed._session) ||
          (borrowed.hasRequests &&
              itemOrigin(borrowed.requests.first.item) != queueOriginManual) ||
          _loopMode != LoopMode.off ||
          !_session.continuationAllowed) {
        return null;
      }
      spent = true;
      _discoveryEnd = _session;
      return _exhaustion = _QueueExhaustion(_currentCue()?.queueItemId,
          _selectionRevision, !borrowed._radioNext, false,
          explicitNext: borrowed._radioNext);
    };
  }

  void beginContinuation(Object event, {bool radio = false}) {
    if (!isCurrentExhaustion(event)) return;
    _exhaustion!.radio = radio;
    _continuationDisposition = ContinuationDisposition.waiting;
    _publishSnapshot(_engine.positionMs);
  }

  void finishContinuation(Object event) {
    if (!isCurrentExhaustion(event)) return;
    _discoveryEnd = null;
    if (_exhaustion!.explicitNext ||
        (_exhaustion!.radio && !isCurrentRadioExhaustion(event))) {
      cancelContinuation();
      return;
    }
    _continuationDisposition = ContinuationDisposition.completed;
    _processingState = ProcessingState.completed;
    _publishPlayerState();
  }

  void cancelContinuation() {
    _retireContinuation();
    if (!_disposed) _publishSnapshot(_engine.positionMs);
  }

  void _retireContinuation() {
    _discoveryEnd = null;
    _exhaustion = null;
    _continuationRevision++;
    _continuationDisposition = ContinuationDisposition.none;
  }

  List<MediaItem> _queue = const [];
  bool _isMixPreviewQueue = false;

  /// Persistence eligibility belongs to the installed Queue, not the preview
  /// request: Close, Stop or replacement can retire the request before its
  /// installed Queue has been removed.
  bool get isMixPreviewQueue => _isMixPreviewQueue;
  List<int> _playOrder = const [];
  MixSession _session = MixSession.empty();
  CueTimeline _cueTimeline = CueTimeline.empty;
  int _sessionGeneration = 0;
  int _queueIncarnation = 0;
  // In-place ordinary row edits supersede a pending loan without replacing the
  // Queue. Source renewal and edits inside an installed preview do not.
  int _ordinaryEditRevision = 0;
  int _queueSourceGeneration = 0;
  int _playAlongQueueLifetime = 0;
  String _sessionId = 'session_0';
  int? _configuredDefaultCrossfadeMs;
  int? _selectedIndex;
  int _selectionRevision = 0;
  int _publishedCueRevision = 0;
  int _commandSelectionRevision = 0;
  int? get _currentIndex => _selectedIndex;
  set _currentIndex(int? index) {
    if (index != _selectedIndex) _commandSelectionRevision++;
    _projectCurrentIndex(index);
  }

  void _projectCurrentIndex(int? index) {
    if (index != _selectedIndex) _selectionRevision++;
    _selectedIndex = index;
  }

  ({
    int index,
    String? cueId,
    MediaItem previous,
    Future<QueueSourceRenewalSettlement?> settled
  })? _pendingSourceRenewal;
  bool _shuffleEnabled = false;
  LoopMode _loopMode = LoopMode.off;
  ProcessingState _processingState = ProcessingState.idle;
  // Earned placement only, not a ready voice, a cue read, or Play intent.
  _EofRenewalReplay? _eofRenewalReplay;
  int _eofTraversalRevision = 0;
  bool _positionedAtEnd = false;
  bool _started = false;
  bool _suppressPositionSync = false;
  bool _authoredSourceTrial = false;
  bool _nativeCandidatePending = false;
  // Only the checkpoint transaction owns these trial renderer reads. A
  // rejected trial stays masked until its rollback settles on this lane.
  ({TimelineModel model, int positionMs, bool prepared})? _restoreIncumbent;
  final _timelinePositions = StreamController<int>.broadcast();
  int? _restoredPausedPositionMs;
  TimelineClock? _admittedPreparedClock;
  bool _deferredLegacyDefaultCrossfadeAdoption = false;
  Future<void> _commandChain = Future<void>.value();
  _SignedNextIntent? _signedNextIntent;
  // One active Jam's bounded, ephemeral admission history, not another queue.
  // Keep receipts/tombstones after row removal and queue replacement: neither
  // permits reapproval. Only a newly designated Jam ID resets this history.
  // Callers must retire old host identities monotonically (never revive an old
  // stillCurrent closure). Restart loses history; never auto-replay approvals.
  String? _jamAdmissionId;
  final Map<String, ({String trackId, String? receipt})> _jamAdmissions = {};

  int _signedCommandRevision = 0;
  int _signedSelectionRevision = 0;
  int get signedSelectionRevision => _signedSelectionRevision;
  Future<bool>? _signedStaging;
  // A surviving suffix can still depend on the measurement even after the
  // measured row is removed. Keep the last safe checkpoint until a fresh
  // layout with no provisional inputs or an empty Queue actually settles.
  bool get _positionSyncSuppressed =>
      _suppressPositionSync || _restoreIncumbent != null;
  bool _settledProvisionalQueueGeometry = false;
  bool get canPersistQueueGeometry =>
      !_positionSyncSuppressed &&
      !_nativeCandidatePending &&
      !_settledProvisionalQueueGeometry &&
      !_session.hasProvisionalQueueGeometry;

  // Pending model loads expose a candidate session to some read paths. Only
  // the owning command can retire the last settled checkpoint veto.
  void _settleCheckpointGeometry() =>
      _settledProvisionalQueueGeometry = _session.hasProvisionalQueueGeometry;

  Future<bool> trySelectSignedQueueBackend({
    required PrepareSignedQueueBackend prepare,
    required bool Function() ownerCurrent,
    required bool Function() transportCurrent,
  }) async {
    if (_disposed || _signedStaging != null) return false;
    _discoveryEnd = null;
    ++_signedSelectionRevision;
    final revision = _signedCommandRevision;
    final staging = _stageSignedQueue(prepare, ownerCurrent,
        () => revision == _signedCommandRevision && transportCurrent());
    _signedStaging = staging;
    try {
      return await staging;
    } finally {
      _signedStaging = null;
    }
  }

  Future<bool> _stageSignedQueue(PrepareSignedQueueBackend prepare,
      bool Function() ownerCurrent, bool Function() transportCurrent) async {
    await _commandChain;
    final model = _engine.model;
    final session = _session;
    final generation = _sessionGeneration;
    final clip = _currentClip();
    bool current() =>
        !_disposed &&
        ownerCurrent() &&
        transportCurrent() &&
        generation == _sessionGeneration &&
        identical(session, _session) &&
        identical(model, _engine.model) &&
        identical(clip, _currentClip());
    if (!current() ||
        !_engine.canStageSignedQueueBackend ||
        clip == null ||
        !_engine.isPlaying && !_started ||
        !clip.isActiveAt(_engine.positionMs) ||
        _shuffleEnabled ||
        _loopMode != LoopMode.off ||
        _processingState != ProcessingState.ready ||
        _session.defaultCrossfadeMs != 0 ||
        _deferredLegacyDefaultCrossfadeAdoption) {
      return false;
    }
    // Warming/priming is independent of the ordinary command lane. Only the
    // still-current prepared lease may enter and park the voice.
    final backend = await prepare(clip, current);
    if (backend == null) return false;
    if (!current()) {
      backend.park();
      await backend.close();
      return false;
    }
    return _enqueueCommand(() async {
      _nativeCandidatePending = true;
      var accepted = false;
      Object? failure;
      StackTrace? failureStack;
      try {
        accepted = await _engine.activateSignedQueueBackend(backend, clip,
            stillCurrent: () => current() && backend.sourceAdmissionCurrent,
            ownerCurrent: () =>
                !_disposed &&
                ownerCurrent() &&
                generation == _sessionGeneration &&
                identical(model, _engine.model));
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
      }
      try {
        if (!accepted) {
          if (_engine.hasSignedQueueLease) {
            await _engine.rollbackSignedQueueActivation(stillCurrent: current);
          } else {
            backend.park();
            await backend.close();
          }
        }
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      } finally {
        _nativeCandidatePending = false;
        if (!_disposed) {
          _publishPosition(_engine.positionMs);
          _publishQueueState(includeQueue: false);
        }
      }
      if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
      return accepted;
    }, signedCommand: true);
  }

  Future<void> returnToLegacyQueueBackend() async {
    final staging = _signedStaging;
    await _enqueueCommand(() async {});
    if (staging != null) {
      // Its caller owns the preparation outcome. The transport separately
      // checks orphaned native custody after this staging barrier.
      try {
        await staging;
      } catch (_) {}
    }
  }

  /// The only native-to-Queue selection/resume path. A late positive drain
  /// retires custody but cannot carry a superseded Play or occurrence.
  Future<bool> continueFromSignedQueue(SignedQueueHandbackRequest request,
      {required bool Function() stillCurrent,
      required bool Function(PlaybackCue) requiresRemoteRead,
      required Map<String, CachedQueueMp3Grant> cachedSources,
      required bool Function() cachedIntentCurrent,
      required Future<({MediaItem item, bool Function() mayRead})?> Function(
              PlaybackCue)
          resolveRemoteRead}) async {
    final model = _engine.model;
    final session = _session;
    final queue = _queue;
    final generation = _sessionGeneration;
    final incumbent = _currentClip();
    if (_disposed ||
        !stillCurrent() ||
        incumbent == null ||
        !model.isStraightListeningQueue) {
      return false;
    }
    final revision = ++_signedCommandRevision;
    bool current() =>
        !_disposed &&
        revision == _signedCommandRevision &&
        generation == _sessionGeneration &&
        identical(session, _session) &&
        identical(model, _engine.model) &&
        identical(incumbent, _currentClip()) &&
        stillCurrent();
    return _enqueueCommand(() async {
      _nativeCandidatePending = true;
      int? parked;
      var committed = false;
      final bridges = <String, PlaybackCacheLease>{};
      try {
        // Close drains the signed assignment's encoded/WAV pins. Hold the
        // exact candidate rows across that drain until the selected ordinary
        // voice has acquired its own pin. The terminal receipt alone picks
        // the winner; holding a row does not authorize a replacement read.
        for (final entry in cachedSources.entries) {
          if (!current()) break;
          final pin = await entry.value.acquireLocal();
          if (pin != null) bridges[entry.key] = pin;
        }
        // Pin waits can outlive the captured route, pair or contact. Only
        // reserve signed input once all waits finish and the owner still agrees.
        if (!current()) return false;
        final drain = await _engine.closeSignedQueueHandback(request);
        if (drain == null) return false;
        final receipt = drain.cursor;
        parked = _engine.positionMs;
        if (!current() ||
            receipt == null ||
            !receipt.sourceFrame.isFinite ||
            receipt.sourceFrame < 0 ||
            receipt.sourceFrame >= receipt.sourceFrames ||
            receipt.sourceRateHz <= 0) {
          return false;
        }
        final cue = _cueTimeline.cueForQueueItemId(receipt.queueItemId);
        final target = model.clips
            .where((clip) =>
                clip.id == receipt.cueId &&
                clip.queueItemId == receipt.queueItemId)
            .singleOrNull;
        if (cue == null || cue.cueId != receipt.cueId || target == null) {
          return false;
        }
        var sourceMs =
            (receipt.sourceFrame * 1000 / receipt.sourceRateHz).floor();
        final measured = receipt.decodedDurationOverrideMs;
        final endMs = measured ?? target.placement.sourceEndMs;
        if (measured != null &&
            (!allowsMeasuredQueueExtent ||
                measured !=
                    receipt.sourceFrames * 1000 ~/ receipt.sourceRateHz ||
                session.clipAt(cue.queueIndex)?.queueItemId !=
                    cue.queueItemId)) {
          return false;
        }
        if (receipt.fractionalMp3 && sourceMs == endMs) {
          // Ordinary Queue time is integer and half-open. A certified playing
          // cursor in the MP3-only remainder still belongs to this occurrence,
          // not the next row. Use its last representable ordinary tick.
          final scaledEnd = receipt.sourceFrames * 1000;
          if (scaledEnd ~/ receipt.sourceRateHz != endMs ||
              scaledEnd % receipt.sourceRateHz == 0) {
            return false;
          }
          sourceMs = endMs - 1;
        }
        if (sourceMs < target.placement.sourceStartMs || sourceMs >= endMs) {
          return false;
        }
        final global = measured == null
            ? target.timelineMsForSourcePosition(sourceMs)
            : target.timelineStartMs + sourceMs;
        if (measured == null &&
            !identical(model.dominantClipAt(global), target)) {
          return false;
        }
        final cached = cachedSources[cue.queueItemId];
        if (requiresRemoteRead(cue) || cached != null || measured != null) {
          // Native drain picked exactly this occurrence. Reopen only its
          // authorized rendition, not the prior cursor's or the other deck's.
          final source = requiresRemoteRead(cue)
              ? await resolveRemoteRead(cue)
              : cached == null ||
                      !bridges.containsKey(cue.queueItemId) ||
                      !identical(
                          issuedCachedQueueMp3Source(cue.mediaItem), cached)
                  ? null
                  : (
                      item: cue.mediaItem,
                      mayRead: () =>
                          cachedIntentCurrent() && cached.localReadCurrent
                    );
          if (source == null || !current() || !source.mayRead()) return false;
          bool canLoad() => current() && source.mayRead();
          final measuredSource = measured == null
              ? null
              : (issuedColdQueueMp3Source(source.item) ??
                  issuedCachedQueueMp3Source(source.item)?.descriptor);
          if (measured != null && measuredSource == null) return false;
          final item = measured == null
              ? source.item
              : copyPlaybackSourceBinding(
                  source.item,
                  source.item
                      .copyWith(duration: Duration(milliseconds: measured)));
          if (measuredSource != null) {
            bindMeasuredQueueRendition(item, (
              source: measuredSource,
              catalogDuration:
                  measuredQueueRendition(cue.mediaItem)?.catalogDuration ??
                      cue.mediaItem.duration ??
                      Duration(milliseconds: target.placement.sourceDurationMs),
            ));
          }
          final items = List<MediaItem>.of(_queue)..[cue.queueIndex] = item;
          final installed = await _setQueue(items,
              session: measured == null
                  ? session
                  : session.withMeasuredPlainExtent(cue.queueIndex, measured),
              initialIndex: cue.queueIndex,
              initialPosition: Duration(milliseconds: sourceMs),
              renewalCanPublish: canLoad,
              renewalCanLoad: canLoad,
              measuredHandback: measured != null,
              update: _QueueUpdate.signedUrlRenewal);
          if (!installed) return false;
          parked = global;
          final installedModel = _engine.model;
          final installedGeneration = _sessionGeneration;
          final selected = _currentClip();
          bool resumeCurrent() =>
              !_disposed &&
              revision == _signedCommandRevision &&
              installedGeneration == _sessionGeneration &&
              identical(installedModel, _engine.model) &&
              identical(_queue[cue.queueIndex], item) &&
              identical(selected, _currentClip()) &&
              source.mayRead();
          if (selected == null ||
              selected.queueItemId != cue.queueItemId ||
              _engine.positionMs != global ||
              !resumeCurrent()) {
            return false;
          }
          await _engine.playQueueHandbackGuarded(selected,
              stillCurrent: resumeCurrent, alreadyPrepared: true);
          if (!resumeCurrent() || !_engine.isPlaying) return false;
          _positionEofTraversal(global);
          return committed = true;
        }
        await _engine.rebaseSignedQueueHandback(global);
        if (!current()) return false;
        await _engine.playQueueHandbackGuarded(target, stillCurrent: current);
        if (!current() || !_engine.isPlaying) return false;
        _positionEofTraversal(global);
        _currentIndex = cue.queueIndex;
        _processingState = ProcessingState.ready;
        return committed = true;
      } finally {
        try {
          for (final pin in bridges.values) {
            await pin.release();
          }
          if (!committed && parked != null) {
            if (_engine.isPlaying) await _engine.pause();
            if (_engine.positionMs != parked) {
              await _engine.rebaseSignedQueueHandback(parked);
            }
          }
        } finally {
          _nativeCandidatePending = false;
          if (!_disposed) {
            _publishPosition(_engine.positionMs);
            _publishQueueState(includeQueue: !identical(queue, _queue));
          }
        }
      }
    }, signedCommand: true);
  }

  void finishSignedStraightPlay(MixClip clip) {
    if (_nextQueueIndex() == null) _onSignedQueueEnd(clip);
  }

  // A suppressed split-output crossing belongs to the selection and command
  // that reached it, not the selection in effect when CUE eventually clears.
  bool Function() captureSignedEndSelection() {
    final clip = _currentClip(), model = _engine.model;
    final selection = _selectionRevision, command = _signedCommandRevision;
    final continuation = _continuationRevision;
    return () =>
        !_disposed &&
        selection == _selectionRevision &&
        command == _signedCommandRevision &&
        continuation == _continuationRevision &&
        identical(model, _engine.model) &&
        identical(clip, _currentClip());
  }

  void _onSignedQueueEnd(MixClip clip) {
    final revision = _signedCommandRevision;
    final continuation = _continuationRevision;
    final model = _engine.model;
    bool intentCurrent() =>
        !_disposed &&
        revision == _signedCommandRevision &&
        continuation == _continuationRevision &&
        identical(model, _engine.model);
    bool incumbentCurrent() =>
        intentCurrent() && identical(clip, _currentClip());
    if (!incumbentCurrent()) return;
    final cutoff = _engine.captureSignedNaturalCutoff(clip);
    if (cutoff == null && _engine.cueBlocksSignedNaturalCutoff) return;
    final qualifiesEnd = cutoff?.qualifiesEnd;
    if (cutoff == null) _engine.parkSignedQueueBackend();
    void attempt() => unawaited(_enqueueCommand(() async {
          if (!incumbentCurrent()) return;
          if (cutoff == null) {
            await _engine.releaseSignedQueueBackend();
          } else if (!await cutoff.tryClose(attempt)) {
            return; // Release the command lane. Only this captured attempt can resume.
          }
          if (!incumbentCurrent()) return;
          final finalSplit = cutoff?.splitOutput == true &&
              _nextQueueIndex() == null &&
              _engine.positionMs == clip.timelineEndMs;
          final replay =
              finalSplit ? _captureEofRenewalReplay(_currentCue()) : null;
          if (qualifiesEnd?.call() == false) {
            // A stopped final occurrence can be replayed by explicit Play. Do not
            // publish queue exhaustion or select a successor without master EOF.
            if (replay != null) {
              _eofRenewalReplay = replay;
              _processingState = ProcessingState.completed;
              _publishPlayerState();
            }
            return;
          }
          final next = _nextQueueIndex();
          if (next == null) {
            await _handleCompleted(signedNaturalEnd: clip, splitReplay: replay);
          } else {
            await _skipToIndexAndResume(next, model,
                () => intentCurrent() && qualifiesEnd?.call() != false);
          }
        }, signedCommand: true)
            .catchError((Object error) {
          if (!_disposed) _engine.reportSignedQueueError(error);
        }));
    attempt();
  }

  PlaybackEngine get engine => _engine;
  MixSession get session => _session;

  bool get allowsMeasuredQueueExtent =>
      timelineModel.isStraightListeningQueue &&
      !_shuffleEnabled &&
      _loopMode == LoopMode.off &&
      _session.defaultCrossfadeMs == 0 &&
      _session.clips.length == _queue.length &&
      _hasCanonicalPlayOrder &&
      !_deferredLegacyDefaultCrossfadeAdoption;

  /// Incarnation fence even when a saved mix reuses its persisted session ID.
  int get sessionGeneration => _sessionGeneration;

  /// Increments on replacement, not ordinary edits or descriptor renewals.
  int get queueIncarnation => _queueIncarnation;

  void _recordRadioAdvance(({int fromMs, int toMs}) advance) {
    if (_disposed ||
        _positionSyncSuppressed ||
        _engine.usesNativeBackend ||
        _engine.isPreparingQueueContinuation) {
      return;
    }
    if (advance.toMs != _engine.durationMs) return;
    // Credit the occurrence sounding at the start of the sampled interval only.
    // A coarse tick can cross other cues without identifying their playback.
    final clip = _engine.model.dominantClipAt(advance.fromMs);
    final occurrence = clip?.queueItemId;
    if (clip == null ||
        occurrence == null ||
        _cueTimeline.cueForQueueItemId(occurrence) == null ||
        clip.sourcePositionAt(advance.toMs) <=
            clip.sourcePositionAt(advance.fromMs)) {
      return;
    }
    if (clip.timelineEndMs == advance.toMs &&
        _cueTimeline.cues.lastOrNull?.queueItemId == occurrence &&
        _loopMode == LoopMode.off &&
        !_engine.hasSignedQueueLease &&
        _engine.pool.startedForAdvance(clip)) {
      _discoveryEnd = _session;
    }
  }

  /// The retired incarnation, sent at installation before renderer work can
  /// publish successor status. Ordinary Queue publication still awaits load.
  Stream<int> get queueRetirements => _queueRetirements.stream;

  /// Unlike the canonical session generation, this is unchanged by analysis
  /// that retains the ordinary Queue's sources and mapping.
  int get queueSourceGeneration => _queueSourceGeneration;
  int get playAlongQueueLifetime => _playAlongQueueLifetime;

  /// The legacy voice renderer does not execute saved stem automation.
  /// Metadata acceptance must not be presented as audible replay.
  bool get hasUnsupportedStemEdits =>
      _session.clips.any((clip) => clip.stemEdits != null) &&
      !_engine.usesNativeBackend;

  /// Prepared Play addresses the installed mix, not its changing display cue.
  /// A newly selected backend is not authoritative until its model load ACKs.
  bool Function()? capturePreparedPlayTarget() {
    if (_restoreIncumbent != null) return null;
    final clock = _engine.clock;
    final session = _session;
    final model = _engine.model;
    final generation = _queueSourceGeneration;
    if (!_engine.usesNativeBackend ||
        !identical(_admittedPreparedClock, clock) ||
        _queue.isEmpty ||
        model.clips.isEmpty) {
      return null;
    }
    return () =>
        !_disposed &&
        _restoreIncumbent == null &&
        _engine.usesNativeBackend &&
        identical(_admittedPreparedClock, clock) &&
        identical(_engine.clock, clock) &&
        identical(_engine.model, model) &&
        identical(_session, session) &&
        generation == _queueSourceGeneration;
  }

  TimelineModel get timelineModel => _restoreIncumbent?.model ?? _engine.model;
  int get timelinePositionMs =>
      _restoreIncumbent?.positionMs ?? _engine.positionMs;
  Stream<int> get timelinePositionMsStream => _timelinePositions.stream;
  bool get usesNativePreparedPlayback =>
      _restoreIncumbent?.prepared ?? _engine.usesNativeBackend;
  Map<String, Map<String, double>> get liveStemOverrides =>
      _restoreIncumbent == null ? _engine.liveStemOverrides : const {};

  List<String>? get checkpointShuffleTraversal => _shuffleEnabled
      ? List.unmodifiable([
          for (final index in _playOrder) _session.clips[index].queueItemId,
        ])
      : null;

  List<MediaItem> get queue => _queue;
  List<MediaItem> manualCarryOver() =>
      unplayedManualItems(_queue, _currentIndex,
          playOrder: _shuffleEnabled ? _playOrder : null);
  int? get currentIndex => _currentIndex;
  MediaItem? get currentMediaItem => _currentMediaItemSubject.valueOrNull;
  bool get shuffleEnabled => _shuffleEnabled;
  LoopMode get loopMode => _loopMode;
  bool get canSkipNext =>
      _queue.isNotEmpty &&
      (_loopMode != LoopMode.off || _nextQueueIndex() != null);
  // Unselected Library rows before the cursor are browse history, not
  // requests. Keep the remaining play order and all deliberate occurrences.
  Iterable<MediaItem> radioExclusions(
      {required bool implicitLibrary, BorrowedMixPreviewQueue? loan}) {
    final items = loan?._queue ?? _queue;
    if (!implicitLibrary) return items.reversed;
    final order = loan?._playOrder ?? _playOrder;
    final at =
        order.indexOf(loan?._cursor.currentQueueIndex ?? _currentIndex ?? -1);
    if (at < 0) return items.reversed;
    return order.reversed
        .take(order.length - at)
        .map((index) => items[index])
        .followedBy(items.reversed
            .where((item) => itemOrigin(item) != queueOriginContext));
  }

  bool get canSkipPrevious =>
      _queue.isNotEmpty &&
      (_loopMode != LoopMode.off || _previousQueueIndex() != null);
  bool get hasPreviousInPlayOrder => _previousQueueIndex() != null;
  BeatSnapMode get transitionSnapMode => _session.transitionSnapMode;
  int get defaultCrossfadeMs => _session.defaultCrossfadeMs;
  Duration get position => _positionSubject.value;
  Duration get livePosition =>
      Duration(milliseconds: _localForGlobal(timelinePositionMs));
  Duration get bufferedPosition => _bufferedPositionSubject.value;
  Duration get duration => _durationSubject.value ?? Duration.zero;

  Stream<List<MediaItem>> get queueStream => _queueSubject.stream;
  Stream<int?> get currentIndexStream => _currentIndexSubject.stream;
  Stream<bool> get shuffleEnabledStream => _shuffleEnabledSubject.stream;
  Stream<LoopMode> get loopModeStream => _loopModeSubject.stream;
  Stream<Duration> get positionStream => _positionSubject.stream;
  Stream<Duration> get bufferedPositionStream =>
      _bufferedPositionSubject.stream;
  Stream<Duration?> get durationStream => _durationSubject.stream;
  Stream<MediaItem?> get currentMediaItemStream =>
      _currentMediaItemSubject.stream;
  Stream<PlayerState> get playerStateStream => _playerStateSubject.stream;
  ValueStream<PlaybackSnapshot> get snapshotStream => _snapshotSubject.stream;
  PlaybackSnapshot get snapshot => _snapshotSubject.value;

  /// Identity of the displayed selection, independent of a cue's Queue index.
  ({int incarnation, int cueRevision}) get publishedSelection =>
      (incarnation: _queueIncarnation, cueRevision: _publishedCueRevision);

  /// Emits the historical repeat-off completion once per clock traversal.
  /// A Seek to the endpoint may also complete the clock; Radio additionally
  /// requires [isCurrentRadioExhaustion] before it can start work.
  Stream<Object> get queueExhaustedStream => _queueExhaustedController.stream;

  Future<void> start() async {
    if (_started) return;
    _started = true;
    await _engine.start();
  }

  /// Capture the actually installed Queue, not a reconstruction from the Mix
  /// geometry or its last durable checkpoint. Traversal and placement can
  /// differ, even for multiple occurrences of the same track.
  Future<BorrowedMixPreviewQueue> captureQueueForMixPreview({
    AuthSessionScope? legacySignerScope,
  }) =>
      _commandChain.then((_) => BorrowedMixPreviewQueue._(
            owner: this,
            incarnation: _queueIncarnation,
            ordinaryEditRevision: _ordinaryEditRevision,
            queue: List.unmodifiable(
                _queue.map((item) => _borrowItem(item, legacySignerScope))),
            session: _session,
            playOrder: List.unmodifiable(_playOrder),
            cursor: snapshot,
            radioNext: _exhaustion?.explicitNext == true,
            replayAtEnd: _eofRenewalReplay != null &&
                _ownsEofRenewalReplay(_eofRenewalReplay!),
            shuffleEnabled: _shuffleEnabled,
            loopMode: _loopMode,
            deferredDefaultAdoption: _deferredLegacyDefaultCrossfadeAdoption,
            wasPreviewQueue: _isMixPreviewQueue,
          ));

  static MediaItem _borrowItem(MediaItem item, AuthSessionScope? scope) {
    // A reborrow cannot recapture a legacy URI under a new signer.
    if (borrowedSourceAuthorityForItem(item) != null) return item;
    final authorities = _borrowedSignedAuthority(item, scope).toList();
    return authorities.isEmpty
        ? item
        : copyWithBorrowedSourceAuthority(
            item, () => authorities.every((isCurrent) => isCurrent()));
  }

  /// Edit the parked ordinary session, never the temporary decoder timeline.
  /// Build and validate the entire replacement before handing it to the owner.
  BorrowedMixPreviewQueue insertRadioRequests(
      BorrowedMixPreviewQueue loan, List<MediaItem> items,
      {required bool next, required AuthSessionScope scope}) {
    if (captureRadioSkip(currentMediaItem, loan) == null ||
        loan._owner != this ||
        loan._wasPreviewQueue ||
        !loan.signedSourcesCurrent ||
        !scope.isCurrent) {
      throw StateError('Queue radio is no longer active');
    }
    final current = loan._cursor.currentQueueIndex!;
    final index = next ? current + 1 : manualEnqueueIndex(loan._queue, current);
    final requests = [
      for (final item in items)
        _borrowItem(markOrigin(item, queueOriginManual), scope)
    ];
    final queue = List<MediaItem>.unmodifiable(
        List.of(loan._queue)..insertAll(index, requests));
    final order = _playOrderForInsert(index, requests.length, queue, current,
        shuffle: loan._shuffleEnabled, previous: loan._playOrder);
    final session = loan._session
        .insertAllInPlayOrder(index, requests, order,
            minimumStartMs: loan._cursor.globalDuration.inMilliseconds,
            provisionalMinimumStart: loan._session.hasProvisionalQueueGeometry)
        .normalizedForQueue(queue);
    _validateSession(session, queue: queue, playOrder: order);
    return BorrowedMixPreviewQueue._(
        owner: this,
        incarnation: loan._incarnation,
        ordinaryEditRevision: loan._ordinaryEditRevision,
        queue: queue,
        session: session,
        playOrder: List.unmodifiable(order),
        cursor: loan._cursor,
        radioNext: loan._radioNext,
        replayAtEnd: loan._replayAtEnd,
        shuffleEnabled: loan._shuffleEnabled,
        loopMode: loan._loopMode,
        deferredDefaultAdoption: loan._deferredDefaultAdoption,
        wasPreviewQueue: false);
  }

  static Iterable<bool Function()> _borrowedSignedAuthority(
      MediaItem item, AuthSessionScope? legacySignerScope) sync* {
    final cache = issuedCachedQueueMp3Source(item);
    if (cache != null) {
      yield () => cache.authorizationCurrent;
      return;
    }
    if (localArtifactPath(item) != null ||
        item.extras?['preparedAudio'] == true ||
        item.extras?['audioUnavailable'] == true) {
      return;
    }
    final issuer = issuedRemoteUrlForItem(item);
    final source = signedSourceBindingForItem(item);
    final cold = issuedColdQueueMp3Source(item);
    final authored = authoredPlaybackScopeForItem(item);
    if (authored != null) yield () => authored.isCurrent;
    if (issuer != null) {
      yield issuer.isCurrent;
    } else if (source != null) {
      yield () => source.authScope.isCurrent;
    }
    if (cold != null) yield () => isCachedMp3IssuingSessionCurrent(cold);
    // Only an unissued row may use the legacy signer-at-loan fallback. A
    // retired issued URL must never borrow a different credential later.
    if (issuer == null &&
        source == null &&
        cold == null &&
        authored == null &&
        legacySignerScope != null &&
        item.extras?['url'] is String) {
      yield () => legacySignerScope.isCurrent;
    }
  }

  /// A pending preview loses ownership when the ordinary rows change.
  /// An installed preview instead proves its replacement receipt.
  bool ownsMixPreviewIncumbent(BorrowedMixPreviewQueue borrowed,
          {required int? installedIncarnation}) =>
      !_disposed &&
      identical(borrowed._owner, this) &&
      (installedIncarnation == null
          ? _queueIncarnation == borrowed._incarnation &&
              !borrowed.hasNewOrdinaryEdit
          : _queueIncarnation == installedIncarnation && _isMixPreviewQueue);

  /// Return a borrowed Queue through the same paused candidate installer as a
  /// checkpoint, but with live ownership instead of startup admission.
  Future<bool> returnQueueFromMixPreview(
    BorrowedMixPreviewQueue borrowed, {
    required int? installedIncarnation,
    required bool Function() guard,
    required bool Function() installedCurrent,
    required void Function() onInstall,
  }) {
    bool current() =>
        ownsMixPreviewIncumbent(borrowed,
            installedIncarnation: installedIncarnation) &&
        !_engine.isPlaying &&
        !_engine.hasSignedQueueLease &&
        _signedStaging == null &&
        guard();
    return _enqueueCommand(
      () => _setQueue(
        borrowed._queue,
        initialIndex: borrowed._cursor.currentQueueIndex ?? 0,
        initialPosition: borrowed._cursor.localPosition,
        session: borrowed._session,
        isMixPreview: borrowed._wasPreviewQueue,
        handback: (
          queue: borrowed,
          isCurrent: current,
          installedCurrent: installedCurrent,
          onInstall: onInstall,
        ),
      ),
      admission: (isCurrent: current, refused: false),
    );
  }

  /// A full catalog song borrows the queue like a seam, but requires the
  /// selected decoder's Load acknowledgement before publishing the new row.
  Future<bool> installCatalogSong(
    MediaItem item, {
    required bool Function() guard,
    required void Function(int incarnation) onInstall,
    ({MixSession session, Duration position})? rollback,
  }) {
    bool current() =>
        guard() &&
        catalogAudioForItem(item)?.available == true &&
        !_engine.usesNativeBackend &&
        !_engine.hasSignedQueueLease &&
        !_engine.isPlaying;
    return _enqueueCommand(
        () => _setQueue([item],
            session: rollback?.session,
            initialPosition: rollback?.position ?? Duration.zero,
            isMixPreview: true,
            measuredHandback: true,
            renewalCanLoad: current,
            renewalCanPublish: current,
            onPreviewInstall: onInstall),
        admission: (isCurrent: current, refused: false));
  }

  /// Install or clear a transient preview and deliver its exact receipt before
  /// publishing the accepted replacement to listeners.
  Future<bool> installMixPreviewQueue(
    List<MediaItem> items, {
    int initialIndex = 0,
    MixSession? session,
    required bool Function() guard,
    required void Function(int incarnation) onInstall,
  }) =>
      _enqueueCommand(
        () => _setQueue(items,
            initialIndex: initialIndex,
            session: session,
            isMixPreview: true,
            onPreviewInstall: onInstall),
        admission: (isCurrent: guard, refused: false),
      );

  /// Replaces the queue.
  ///
  /// When [preserveCurrentTransport] is true, the current index and live local
  /// position are captured inside this controller's serialized command. The
  /// caller-supplied [initialIndex] and [initialPosition] are ignored.
  Future<bool> setQueue(
    List<MediaItem> items, {
    int initialIndex = 0,
    Duration initialPosition = Duration.zero,
    bool preserveCurrentTransport = false,
    bool preserveTimelineEdits = false,
    int? reflowDefaultTransitionsFromIndex,
    MixSession? session,
    bool Function()? guard,
  }) async {
    final candidate = List<MediaItem>.unmodifiable(items);
    final cached = [
      for (final item in candidate)
        if (issuedCachedQueueMp3Source(item) case final grant?) grant,
    ];
    void requireCurrentCacheSources() {
      // Use the issued identity, not the active-grant lookup: that would
      // hide a retired row and let it appear to be an ordinary local path.
      // A live local grant does not depend on the remote URL's expiry.
      if (cached.any((grant) => !grant.localReadCurrent)) {
        throw StateError('The selected Queue cache row is no longer available');
      }
    }

    bool admit() {
      if (guard?.call() == false) return false;
      requireCurrentCacheSources();
      return true;
    }

    // An unconditional command can park signed transport at dispatch. An
    // already retired candidate must not claim even that early side effect.
    if (guard == null && !_disposed) requireCurrentCacheSources();
    return _enqueueCommand(
      () => _setQueue(
        candidate,
        initialIndex: initialIndex,
        initialPosition: initialPosition,
        preserveCurrentTransport: preserveCurrentTransport,
        preserveTimelineEdits: preserveTimelineEdits,
        reflowDefaultTransitionsFromIndex: reflowDefaultTransitionsFromIndex,
        session: session,
        cacheReplacementAdmission: cached.isEmpty ? null : admit,
      ),
      // Cached replacements are conditional even without a caller guard.
      // Check the row on the lane before it can park or drain signed playback.
      admission: guard == null && cached.isEmpty
          ? null
          : (isCurrent: admit, refused: false),
    );
  }

  /// Stage a paused checkpoint on the existing Queue command lane. The
  /// renderer acknowledgement is not by itself permission to publish.
  Future<bool> restoreQueue(
    List<MediaItem> items, {
    required QueueSnapshot checkpoint,
    required MixSession? session,
    required bool Function() guard,
  }) {
    bool current() =>
        !_disposed &&
        _queue.isEmpty &&
        !_engine.isPlaying &&
        !_engine.hasSignedQueueLease &&
        _signedStaging == null &&
        guard();
    return _enqueueCommand(
      () => _setQueue(
        items,
        initialIndex: checkpoint.currentIndex,
        initialPosition: Duration(milliseconds: checkpoint.positionMs),
        session: session,
        restore: (checkpoint: checkpoint, isCurrent: current),
      ),
      admission: (isCurrent: current, refused: false),
    );
  }

  /// A Play targeting the published incumbent may wait for this exact
  /// renewal, not acquire whatever source or selection is present later.
  Future<QueueSourceRenewalSettlement?>? capturePlayDuringSourceRenewal(
      PlaybackSnapshot selected) {
    final renewing = _pendingSourceRenewal;
    if (renewing == null ||
        selected.currentQueueIndex != renewing.index ||
        selected.currentCueId != renewing.cueId ||
        !identical(selected.currentMediaItem, renewing.previous)) {
      return null;
    }
    final selectionRevision = _selectionRevision;
    // Observe the existing lane tail at admission, including any selection
    // already queued ahead of this Play. No signed IO is part of this wait.
    return _commandChain.then((_) async {
      final settled = await renewing.settled;
      return settled == null
          ? null
          : (
              isCurrent: () =>
                  selectionRevision == _selectionRevision &&
                  settled.isCurrent(),
              refusal: settled.refusal,
            );
    });
  }

  /// A pending replacement can be canceled while waiting for Pause. Retire
  /// a borrowed catalog queue only at the accepted empty installation.
  Future<bool> clearForPlaybackReplacement(bool Function() current,
          {void Function(int)? onPreviewClear}) =>
      _enqueueCommand(() async {
        await _pause();
        if (!current()) return false;
        await _engine.selectLegacyBackend();
        if (!current()) return false;
        return _setQueue(const [],
            authoredAdmission: current, onPreviewInstall: onPreviewClear);
      }, admission: (isCurrent: current, refused: false));

  Future<bool> installAuthoredArrangement(
    List<MediaItem> items, {
    required MixSession session,
    required int initialIndex,
    required bool Function() current,
    Map<String, String>? preparedHashes,
  }) =>
      _enqueueCommand(() async {
        final incumbent = _engine.model;
        final position = _engine.positionMs;
        var installed = false;
        try {
          if (preparedHashes != null) {
            _nativeCandidatePending = true;
            await _engine.selectPreparedBackend(
                expectedSourceHashes: preparedHashes);
            if (!current()) return false;
          }
          installed = await _setQueue(items,
              initialIndex: initialIndex,
              session: session,
              renewalCanLoad: preparedHashes == null ? current : null,
              renewalCanPublish: preparedHashes == null ? current : null,
              authoredAdmission: current);
          return installed;
        } finally {
          try {
            if (!installed &&
                preparedHashes != null &&
                _engine.usesNativeBackend) {
              await _engine.selectLegacyBackend();
              await _engine.loadMix(incumbent);
              if (_engine.positionMs != position) await _engine.seek(position);
            }
          } finally {
            if (preparedHashes != null) {
              _nativeCandidatePending = false;
              if (!_disposed) _publishQueueState();
            }
          }
        }
      }, admission: (isCurrent: current, refused: false));

  /// Renew just the admitted occurrence using its live metadata. Return the
  /// exact installed source generation from inside the lane, not a later read.
  Future<int?> renewQueueItemSource(
    int index,
    ({MediaItem item, bool differentRendition}) Function(MediaItem) renew, {
    required bool Function() guard,
    required bool Function() canPublish,
    SignedAudioDescriptor? descriptor,
  }) =>
      _enqueueCommand<int?>(() async {
        final previous = _queue[index];
        final cueId = snapshot.currentCueId;
        final incarnation = _queueIncarnation;
        final selection = publishedSelection;
        final settlement = Completer<QueueSourceRenewalSettlement?>();
        bool ownsSettlement(int generation) =>
            !_disposed &&
            incarnation == _queueIncarnation &&
            generation == _queueSourceGeneration &&
            _currentIndex == index &&
            snapshot.currentCueId == cueId &&
            canPublish();
        bool ownsIncumbent(int generation) =>
            ownsSettlement(generation) &&
            selection == publishedSelection &&
            identical(snapshot.currentMediaItem, previous);
        Never refuseExpired() {
          // Rollback can advance the renderer generation without replacing
          // the incumbent. Seal feedback to the exact post-rollback owner.
          final generation = _queueSourceGeneration;
          bool current() => ownsIncumbent(generation);
          final refusal = QueueSourceRenewalRefusal.expired(
              trackId: int.tryParse(previous.id), isCurrent: current);
          settlement.complete((isCurrent: current, refusal: refusal));
          throw refusal;
        }

        var rejectedByExpiry = false;
        bool expired() {
          if (descriptor?.isExpired() != true) return false;
          rejectedByExpiry = true;
          return true;
        }

        if (expired()) refuseExpired();
        final replacement = renew(previous);
        final measuredSource = measuredQueueRendition(previous);
        final sourceAuthority =
            playbackSourceAuthorityForItem(replacement.item);
        bool publishCurrent() => canPublish() && !expired();
        // The same fresh URL must still be usable at both Load and ACK.
        bool canLoad() => publishCurrent() && sourceAuthority?.call() != false;
        if (measuredSource != null) {
          final fresh = coldQueueMp3GrantFor(replacement.item);
          final sameRendition = fresh != null
              ? sameQueueMp3Rendition(measuredSource.source, fresh)
              : descriptor != null &&
                  matchesOrdinaryMeasuredQueueMp3Renewal(
                      replacement.item, measuredSource.source, descriptor);
          if (!sameRendition) {
            if (expired()) refuseExpired();
            // Never retag an extent on different or unverified bytes.
            throw SignedAudioUrlException(
              code: 'PLAYBACK_RENDITION_UNVERIFIED',
              message:
                  'Could not verify that the renewed link is for the same audio.',
              trackId: int.tryParse(previous.id),
            );
          }
          bindMeasuredQueueRendition(replacement.item, (
            source: fresh ?? measuredSource.source,
            catalogDuration: measuredSource.catalogDuration,
          ));
        }
        final items = List<MediaItem>.of(_queue)..[index] = replacement.item;
        _pendingSourceRenewal = (
          index: index,
          cueId: cueId,
          previous: previous,
          settled: settlement.future,
        );
        try {
          final accepted = await _setQueue(items,
              preserveCurrentTransport: true,
              preserveTimelineEdits: true,
              replacedSourceIndex:
                  replacement.differentRendition ? index : null,
              renewalCanLoad: descriptor == null ? sourceAuthority : canLoad,
              renewalCanPublish: publishCurrent,
              update: _QueueUpdate.signedUrlRenewal);
          if (!accepted) {
            if (rejectedByExpiry) refuseExpired();
            return null;
          }
          final installed = _queueSourceGeneration;
          settlement.complete((
            isCurrent: () => ownsSettlement(installed),
            refusal: null,
          ));
          return installed;
        } on TimeoutException {
          if (descriptor?.isExpired() != true) rethrow;
          // The native deadline can win without an ACK ever checking expiry.
          // Settle the expired grant for the still-owned row, not the old
          // Play intent (a newer Play may have joined this exact renewal).
          if (!ownsIncumbent(_queueSourceGeneration)) return null;
          refuseExpired();
        } finally {
          if (!settlement.isCompleted) settlement.complete(null);
          _pendingSourceRenewal = null;
        }
      }, admission: (isCurrent: guard, refused: null));

  /// Puts another copy of the same song in the place of each row [copyOf]
  /// answers for. Rows, order and authored placements stay. A copy has its own
  /// length, so the rows that simply follow it move with its end, and a row
  /// that is sounding goes on from the same position.
  Future<bool> replaceCopies(MediaItem? Function(MediaItem live) copyOf,
          {required bool Function() guard}) =>
      _enqueueCommand(() async {
        final items = List<MediaItem>.of(_queue);
        final changed = <int>{};
        for (var index = 0; index < items.length; index++) {
          final copy = copyOf(items[index]);
          if (copy == null) continue;
          items[index] = copy;
          changed.add(index);
        }
        if (changed.isEmpty) return false;
        return _setQueue(items,
            preserveCurrentTransport: true,
            preserveTimelineEdits: true,
            replacedSourceIndices: changed,
            reflowFromOrderIndex: _playOrder.indexWhere(changed.contains),
            update: _QueueUpdate.signedUrlRenewal);
      }, admission: (isCurrent: guard, refused: false));

  /// Only occurrences present at request time are eligible. Their metadata is
  /// derived from the live items after older commands settle; no captured
  /// queue, source, selection, or transport can be reinstalled by a refresh.
  Future<void> refreshQueueAnalysis(
    MediaItem? Function(String queueItemId, MediaItem captured, MediaItem live)
        refresh, {
    required bool Function() guard,
  }) async {
    final incarnation = _queueIncarnation;
    final capturedQueue = _queue;
    final capturedIndices = {
      for (var index = 0; index < capturedQueue.length; index++)
        if (_session.clipAt(index) case final clip?) clip.queueItemId: index,
    };
    await _enqueueCommand(() async {
      final changedIndices = <int>{};
      final items = List<MediaItem>.of(_queue);
      for (var index = 0; index < items.length; index++) {
        final queueItemId = _session.clipAt(index)?.queueItemId;
        if (queueItemId == null) continue;
        final capturedIndex = capturedIndices[queueItemId];
        if (capturedIndex == null) continue;
        final refreshed =
            refresh(queueItemId, capturedQueue[capturedIndex], items[index]);
        if (refreshed == null) continue;
        changedIndices.add(index);
        items[index] = refreshed;
      }
      final firstChangedOrderIndex =
          _playOrder.indexWhere(changedIndices.contains);
      if (firstChangedOrderIndex >= 0) {
        await _setQueue(items,
            preserveCurrentTransport: true,
            preserveTimelineEdits: true,
            analysisReflowFromOrderIndex: firstChangedOrderIndex,
            update: _QueueUpdate.analysis);
      }
      return true;
    }, admission: (
      isCurrent: () => incarnation == _queueIncarnation && guard(),
      refused: false,
    ));
  }

  Future<bool> _setQueue(
    List<MediaItem> items, {
    int initialIndex = 0,
    Duration initialPosition = Duration.zero,
    bool preserveCurrentTransport = false,
    bool preserveTimelineEdits = false,
    int? reflowDefaultTransitionsFromIndex,
    int? analysisReflowFromOrderIndex,
    int? reflowFromOrderIndex,
    bool Function()? cacheReplacementAdmission,
    MixSession? session,
    bool isMixPreview = false,
    void Function(int incarnation)? onPreviewInstall,
    int? replacedSourceIndex,
    Set<int> replacedSourceIndices = const {},
    bool Function()? renewalCanPublish,
    bool Function()? renewalCanLoad,
    bool measuredHandback = false,
    bool Function()? authoredAdmission,
    Set<String>? authoredRenewalCueIds,
    _QueueUpdate update = _QueueUpdate.replacement,
    ({QueueSnapshot checkpoint, bool Function() isCurrent})? restore,
    ({
      BorrowedMixPreviewQueue queue,
      bool Function() isCurrent,
      bool Function() installedCurrent,
      void Function() onInstall
    })? handback,
  }) async {
    final borrowed = handback?.queue;
    final checkpoint = restore?.checkpoint;
    final previousTimeline = _cueTimeline;
    final previousModel = _engine.model;
    final wasPlaying = _engine.isPlaying;
    final previousCurrentIndex = _currentIndex;
    final previousPositionMs = _engine.positionMs;
    final previousLocalPositionMs = _localForGlobal(previousPositionMs);
    final nextQueue = List<MediaItem>.unmodifiable(items);
    final requestedInitialIndex =
        (preserveCurrentTransport ? previousCurrentIndex ?? 0 : initialIndex)
            .clamp(0, math.max(0, nextQueue.length - 1))
            .toInt();
    final restoreShuffle = checkpoint?.shuffleEnabled == true;
    final shuffleReplacement =
        checkpoint == null ? !isMixPreview && _shuffleEnabled : restoreShuffle;
    final restoredOrder = restoreShuffle
        ? checkpointShuffleOrder(checkpoint?.shuffleTraversal, session,
            [for (final item in nextQueue) item.id])
        : null;
    final nextPlayOrder = borrowed?._playOrder ??
        (update == _QueueUpdate.replacement
            ? restoredOrder ??
                _playOrderKeepingCurrent(
                  queueLength: nextQueue.length,
                  currentIndex: requestedInitialIndex,
                  shuffleEnabled: shuffleReplacement,
                )
            : _playOrder);
    final authoredRenewal = update == _QueueUpdate.authoredRenewal;
    final nextSessionId = session?.sessionId ??
        (authoredRenewal ? _sessionId : 'session_${_sessionGeneration + 1}');
    final transitionSnapMode =
        session?.transitionSnapMode ?? _session.transitionSnapMode;
    final defaultCrossfadeMs = _configuredDefaultCrossfadeMs ??
        session?.defaultCrossfadeMs ??
        _session.defaultCrossfadeMs;
    var deferredAdoption = _deferredLegacyDefaultCrossfadeAdoption;
    MixSession nextSession;
    if (borrowed != null) {
      // These exact items and geometry were already admitted together. Do not
      // reflow authored placement or apply the preview's crossfade defaults.
      nextSession = borrowed._session;
      deferredAdoption = borrowed._deferredDefaultAdoption;
    } else if (session == null) {
      nextSession = preserveTimelineEdits
          ? _session.normalizedForQueue(nextQueue,
              replacedSourceIndex: replacedSourceIndex,
              replacedSourceIndices: replacedSourceIndices,
              newCopies: reflowFromOrderIndex != null,
              reflowTempoChanges:
                  !authoredRenewal && analysisReflowFromOrderIndex == null)
          : MixSession.fromQueue(
              sessionId: nextSessionId,
              queue: nextQueue,
              transitionSnapMode: transitionSnapMode,
              defaultCrossfadeMs: defaultCrossfadeMs,
            );
      if (update == _QueueUpdate.replacement &&
          checkpoint == null &&
          shuffleReplacement &&
          !preserveTimelineEdits) {
        nextSession = nextSession.reflowedByOrder(nextPlayOrder);
      }
      if (!preserveTimelineEdits) deferredAdoption = false;
    } else {
      final restoringAuthored =
          checkpoint != null && !session.continuationAllowed;
      final normalizedSession = session.normalizedForQueue(nextQueue,
          reflowTempoChanges: !restoringAuthored);
      if (restoringAuthored) {
        nextSession = normalizedSession;
        deferredAdoption = false;
      } else if (wasPlaying &&
          normalizedSession.hasPendingLegacyDefaultCrossfadeAdoption) {
        nextSession =
            normalizedSession.deferLegacyDefaultCrossfadeMs(defaultCrossfadeMs);
        deferredAdoption = true;
      } else {
        nextSession =
            normalizedSession.withDefaultCrossfadeMs(defaultCrossfadeMs);
        deferredAdoption = false;
      }
    }
    if (analysisReflowFromOrderIndex != null) {
      // Classify the installed defaults using their old timing in logical
      // order, then derive the replacement suffix from the refreshed timing.
      final analysisSession = nextSession;
      MixSession? realizedPriorDefaults;
      MixSession? realizePriorDefaults() {
        // Only needed when the configured placement did not match.
        if (_session.defaultCrossfadeMs == 0 ||
            _session.transitionSnapMode == BeatSnapMode.free) {
          return null;
        }
        if (realizedPriorDefaults != null) return realizedPriorDefaults;
        final configured = _session.reflowedByOrder(nextPlayOrder);
        if (!_canApplySession(configured, playOrder: nextPlayOrder)) {
          return null;
        }
        return realizedPriorDefaults = _refineSessionRuntimeBeatAlignments(
            configured,
            playOrder: nextPlayOrder);
      }

      MixSession reflow({Set<int> retain = const {}}) {
        final reflowedIndices = <int>{};
        final candidate = analysisSession.reflowDefaultTransitionsFrom(
          analysisReflowFromOrderIndex,
          playOrder: nextPlayOrder,
          placementBaseline: _session,
          realizePriorDefaults: realizePriorDefaults,
          onReflowed: reflowedIndices.add,
          retainedQueueIndices: retain,
        );
        return _refineSessionRuntimeBeatAlignments(candidate,
            queue: nextQueue,
            playOrder: nextPlayOrder,
            onlyIndices: reflowedIndices);
      }

      Set<int> newlyElapsedStarts(MixSession candidate) => {
            for (final index in nextPlayOrder)
              if (_session.clips[index].timelineStartMs > previousPositionMs &&
                  candidate.clips[index].timelineStartMs <= previousPositionMs)
                index,
          };

      nextSession = reflow();
      if (wasPlaying) {
        // Judge the realized starts, not the raw default: runtime beat
        // correction can move a candidate across the same live boundary.
        final elapsed = newlyElapsedStarts(nextSession);
        if (elapsed.isNotEmpty) {
          nextSession = reflow(retain: elapsed);
          if (newlyElapsedStarts(nextSession).isNotEmpty) {
            // A coupled beat correction still crossed the boundary. Adopt the
            // metadata without moving any start in this refresh.
            nextSession = analysisSession;
          }
        }
      }
    } else if (reflowDefaultTransitionsFromIndex != null) {
      nextSession = nextSession
          .reflowDefaultTransitionsFrom(reflowDefaultTransitionsFromIndex);
    } else if (reflowFromOrderIndex != null) {
      // Judge the old placements with the old lengths.
      nextSession = nextSession.reflowDefaultTransitionsFrom(
          reflowFromOrderIndex,
          playOrder: nextPlayOrder,
          placementBaseline: _session);
    }
    if (nextQueue.isEmpty) {
      nextSession = MixSession.empty(
        sessionId: nextSessionId,
        transitionSnapMode: transitionSnapMode,
        defaultCrossfadeMs: defaultCrossfadeMs,
      );
      deferredAdoption = false;
    } else if ((session == null && !preserveTimelineEdits) ||
        reflowDefaultTransitionsFromIndex != null) {
      nextSession = _refineSessionRuntimeBeatAlignments(nextSession,
          queue: nextQueue, playOrder: nextPlayOrder);
    }
    if (restoreShuffle &&
        restoredOrder == null &&
        !nextSession.hasExplicitPlacements &&
        nextSession.continuationAllowed) {
      // Ordinary legacy shuffle used a fresh permutation and reflow. An
      // authored layout is kept, but likewise has no evidence of exact Next.
      nextSession = nextSession.reflowedByOrder(nextPlayOrder);
    }
    // Build and validate the complete candidate before changing queue/session,
    // publishing snapshots, cancelling continuation, or touching the engine.
    final nextTimeline = CueTimeline.fromSession(
      session: nextSession,
      queue: nextQueue,
      playOrder: nextPlayOrder,
    );
    final nextModel = nextTimeline.toTimelineModel();
    final nativeLoaded = _engine.usesNativeBackend;
    final earnedEof = _eofRenewalReplay;

    // A completed legacy occurrence has no active voice at its half-open end.
    // Prepare replay at the cue start; Play itself still requires live intent.
    final replayRenewal = renewalCanPublish != null &&
        _pendingSourceRenewal?.index == previousCurrentIndex &&
        earnedEof != null &&
        _ownsEofRenewalReplay(earnedEof);
    // A shorter copy has no such place, and its end would skip the song.
    final pastNewCopy = reflowFromOrderIndex != null &&
        replacedSourceIndices.contains(requestedInitialIndex) &&
        previousLocalPositionMs >=
            nextSession.clips[requestedInitialIndex].selectedDurationMs;
    final requestedLocalPositionMs = replayRenewal || pastNewCopy
        ? 0
        : preserveCurrentTransport
            ? previousLocalPositionMs
            : initialPosition.inMilliseconds;
    final cue = nextTimeline.cueForQueueIndex(requestedInitialIndex);
    if (borrowed != null && cue?.cueId != borrowed._cursor.currentCueId) {
      return false;
    }
    final int targetMs;
    if (authoredRenewal) {
      targetMs = previousPositionMs;
    } else if (cue == null) {
      targetMs = 0;
    } else if (borrowed != null) {
      targetMs =
          borrowed._targetFor(nextModel, cue.cueId, requestedLocalPositionMs);
    } else if (preserveCurrentTransport || checkpoint != null) {
      final clip = nextModel.clips.firstWhere((clip) => clip.id == cue.cueId);
      final savedGlobal = checkpoint?.globalPositionMs;
      // A checkpoint's extra coordinate cannot extend the admitted model or
      // override the selected occurrence's trim-relative cursor. The same
      // local endpoint can legitimately map to a position inside a real gap.
      targetMs = !nextSession.continuationAllowed &&
              session?.clipAt(requestedInitialIndex)?.placement ==
                  clip.placement &&
              savedGlobal != null &&
              savedGlobal >= 0 &&
              savedGlobal <= nextModel.durationMs &&
              (clip.isActiveAt(savedGlobal) ||
                  nextModel.overlapDepthAt(savedGlobal) == 0) &&
              clip.sourcePositionAt(savedGlobal) -
                      clip.placement.sourceStartMs ==
                  requestedLocalPositionMs
          ? savedGlobal
          : clip.timelineMsForSourcePosition(
              clip.placement.sourceStartMs + requestedLocalPositionMs);
    } else {
      targetMs = nextTimeline
          .globalFor(cue, Duration(milliseconds: requestedLocalPositionMs))
          .inMilliseconds;
    }

    final retiredIncarnation = _queueIncarnation;
    void installQueue({
      required bool retainsOrdinarySource,
      _EofRenewalReplay? retainedReplay,
    }) {
      _eofRenewalReplay = retainedReplay;
      if (!retainsOrdinarySource) {
        _playAlongQueueLifetime++;
        _queueSourceGeneration++;
      }
      if (update == _QueueUpdate.replacement) {
        _queueIncarnation++;
        _isMixPreviewQueue = isMixPreview;
      }
      _sessionGeneration++;
      _queue = nextQueue;
      _playOrder = nextPlayOrder;
      _restoredPausedPositionMs = null;
      _sessionId = nextSessionId;
      _session = nextSession;
      _deferredLegacyDefaultCrossfadeAdoption = deferredAdoption;
      if (onPreviewInstall == null &&
          update == _QueueUpdate.replacement &&
          restore == null &&
          handback == null) {
        _queueRetirements.add(retiredIncarnation);
      }
    }

    if (handback != null) {
      return _preparePausedRestore(
        nextModel,
        targetMs,
        prepared: nextSession.clips.any((clip) => clip.stemEdits != null),
        isCurrent: handback.isCurrent,
        installedCurrent: handback.installedCurrent,
        afterInstall: () => _queueRetirements.add(retiredIncarnation),
        install: () {
          cancelContinuation();
          installQueue(retainsOrdinarySource: false);
          _currentIndex = cue == null ? null : requestedInitialIndex;
          _cueTimeline = nextTimeline;
          _shuffleEnabled = handback.queue._shuffleEnabled;
          _loopMode = handback.queue._loopMode;
          _processingState =
              cue == null ? ProcessingState.idle : ProcessingState.ready;
          if (_engine.usesNativeBackend) _admittedPreparedClock = _engine.clock;
          _positionEofTraversal(targetMs);
          // The parked cursor is at a half-open end. Keep it paused there,
          // but let a subsequent explicit Play (or URL renewal) replay it.
          if (cue != null &&
              targetMs == nextModel.durationMs &&
              handback.queue._replayAtEnd) {
            _processingState = ProcessingState.completed;
            _eofRenewalReplay = _captureEofRenewalReplay(cue);
          }
          _restoredPausedPositionMs = _engine.positionMs;
          _settleCheckpointGeometry();
          _nativeCandidatePending = false;
          handback.onInstall();
        },
      );
    }

    if (restore != null) {
      if (cue == null) return false;
      final accepted = await _preparePausedRestore(
        nextModel,
        targetMs,
        prepared: nextSession.clips.any((clip) => clip.stemEdits != null),
        isCurrent: restore.isCurrent,
        install: () {
          cancelContinuation();
          installQueue(retainsOrdinarySource: false);
          _currentIndex = requestedInitialIndex;
          _cueTimeline = nextTimeline;
          _shuffleEnabled = restore.checkpoint.shuffleEnabled;
          _loopMode = restore.checkpoint.loopMode;
          _processingState = ProcessingState.ready;
          if (_engine.usesNativeBackend) _admittedPreparedClock = _engine.clock;
          _positionEofTraversal(targetMs);
          _restoredPausedPositionMs = _engine.positionMs;
          _settleCheckpointGeometry();
        },
      );
      if (accepted) _queueRetirements.add(retiredIncarnation);
      return accepted;
    }

    if (!nativeLoaded && renewalCanPublish != null && cue != null) {
      await start();
      if (authoredAdmission?.call() == false) return false;
      _suppressPositionSync = true;
      _authoredSourceTrial = !nextSession.continuationAllowed;
      var published = false;
      try {
        // A Catalog trial must keep the earned end cancellable through Load.
        // Only its accepted replacement consumes that end.
        if (onPreviewInstall == null) cancelContinuation();
        bool canPublish() => !_disposed && renewalCanPublish();
        void publish() {
          if (onPreviewInstall != null) _retireContinuation();
          installQueue(retainsOrdinarySource: false);
          _currentIndex = requestedInitialIndex;
          _cueTimeline = nextTimeline;
          _processingState = ProcessingState.ready;
          _settleCheckpointGeometry();
          if (onPreviewInstall != null) {
            _shuffleEnabled = false;
            _loopMode = LoopMode.off;
            _positionEofTraversal(targetMs);
            onPreviewInstall(_queueIncarnation);
            _queueRetirements.add(retiredIncarnation);
          }
          published = true;
          _authoredSourceTrial = false;
          _suppressPositionSync = false;
          _publishPosition(_engine.positionMs);
          _publishQueueState();
        }

        return await (measuredHandback
            ? _engine.prepareQueueContinuation(nextModel, targetMs,
                cueId: cue.cueId,
                canPublish: canPublish,
                canLoad: renewalCanLoad,
                publish: publish)
            : _engine.prepareSourceRenewal(nextModel, targetMs,
                cueId: cue.cueId,
                authoredRenewalCueIds: authoredRenewalCueIds,
                canPublish: canPublish,
                canLoad: renewalCanLoad,
                publish: publish));
      } finally {
        _suppressPositionSync = false;
        _authoredSourceTrial = false;
        if (!published && !_disposed && authoredRenewal) {
          // The old authored rows, cursor and unaffected voices still own the
          // transport. The failed candidate has no publication authority.
          _publishPosition(_engine.positionMs);
          _publishPlayerState();
        } else if (!published && !_disposed) {
          // Both a rejected decoder Load and a deadline can leave a real
          // rollback. Keep earned placement only if the pool has restored
          // the incumbent and retired every trial assignment. The original
          // error propagates unchanged; no Play authority survives.
          final restoredEnd = (replayRenewal || onPreviewInstall != null) &&
              earnedEof != null &&
              _engine.activeVoiceCount == 0 &&
              _ownsEofRenewalReplay(earnedEof);
          if (!restoredEnd) _eofRenewalReplay = null;
          // Candidate failure did not replace the old Queue, but its renderer
          // assignments were retired. Never revive old transport/cue work.
          _sessionGeneration++;
          _queueSourceGeneration++;
          _playAlongQueueLifetime++;
          _processingState = restoredEnd && onPreviewInstall != null
              ? ProcessingState.completed
              : ProcessingState.idle;
          _publishPosition(_engine.positionMs);
          _publishPlayerState();
        }
      }
    }
    if (cacheReplacementAdmission != null) {
      await start();
      // The command lane and startup can both yield. Refuse before changing
      // the incumbent or its renderer; the legacy commit cannot await again
      // between this check and installation. Demand still owns its own lease.
      if (!cacheReplacementAdmission()) return false;
    }
    if (nativeLoaded) {
      // Admit/ACK complete native candidate before publishing canonical state.
      if (wasPlaying) {
        await _engine.replacePreparedMix(nextModel);
      } else {
        await _engine.loadPreparedMixAt(nextModel, targetMs);
      }
      if (authoredAdmission?.call() == false) return false;
      _admittedPreparedClock = _engine.clock;
    }
    cancelContinuation();
    if (cacheReplacementAdmission == null) await start();
    if (authoredAdmission?.call() == false) return false;
    final transportUnchanged = previousCurrentIndex == requestedInitialIndex &&
        previousLocalPositionMs == requestedLocalPositionMs;
    final sameRawMapping =
        _sameTimelinePlacementsAndSources(previousTimeline, nextTimeline);
    // Same raw cues do not imply the same source map: refreshed timing can
    // alter a compiled tempo lock without changing placement or base rate.
    final metadataOnly = transportUnchanged &&
        sameRawMapping &&
        _sameCompiledRateAutomation(previousModel, nextModel);
    // Retain source authority only when the full-source mapping and voice
    // are retained. Canonical session generation still fences deferred cues.
    final retainsOrdinarySource = update == _QueueUpdate.analysis &&
        metadataOnly &&
        !nativeLoaded &&
        previousModel.isStraightListeningQueue &&
        nextModel.isStraightListeningQueue;
    // Replay placement does not inherit Play Along's straight-Queue gate.
    // Carry the incumbent receipt only until metadata adoption is confirmed.
    final retainedReplay = update == _QueueUpdate.analysis &&
            metadataOnly &&
            earnedEof != null &&
            _ownsEofRenewalReplay(earnedEof)
        ? earnedEof
        : null;
    installQueue(
        retainsOrdinarySource: retainsOrdinarySource,
        retainedReplay: retainedReplay);
    void publishPreviewInstall() {
      if (onPreviewInstall == null) return;
      // The incumbent is already committed on the ordinary lane. Bind the
      // receipt (including an empty clear) before reentrant retirement or
      // renderer notifications. Native candidates can still roll back.
      onPreviewInstall(_queueIncarnation);
      _queueRetirements.add(retiredIncarnation);
    }

    if (_queue.isEmpty) {
      _currentIndex = null;
      _cueTimeline = CueTimeline.empty;
      _processingState = ProcessingState.idle;
      if (!nativeLoaded) publishPreviewInstall();
      await _engine.pause();
      await _engine.loadMix(nextModel);
      await _engine.seek(0);
      _settleCheckpointGeometry();
      if (nativeLoaded) publishPreviewInstall();
      _publishQueueState();
      return true;
    }
    _currentIndex = requestedInitialIndex;
    if (!retainsOrdinarySource) _processingState = ProcessingState.ready;
    final preserveActivePlayback = !metadataOnly &&
        transportUnchanged &&
        wasPlaying &&
        _soundingClipMappingsUnchanged(previousModel, nextModel);
    _cueTimeline = nextTimeline;
    publishPreviewInstall();
    if (nativeLoaded) {
      _publishPosition(_engine.positionMs);
    } else if (metadataOnly) {
      _engine.replaceMixMetadata(nextModel);
      _eofRenewalReplay = _reboundEofRenewalReplay(retainedReplay);
      _publishPosition(_engine.positionMs);
    } else {
      await _loadModel(
        seekToCurrent: !preserveActivePlayback,
        localPositionMs: requestedLocalPositionMs,
        // A rate-only refresh can reuse the loaded source. Do not force a
        // seek at the old global coordinate before seeking to the new map.
        preserveActivePlayback: preserveActivePlayback ||
            (update == _QueueUpdate.analysis && sameRawMapping),
      );
    }
    _currentIndex = requestedInitialIndex;
    _settleCheckpointGeometry();
    _publishQueueState();
    return true;
  }

  Future<bool> _preparePausedRestore(
    TimelineModel model,
    int targetMs, {
    required bool prepared,
    required bool Function() isCurrent,
    required void Function() install,
    bool Function()? installedCurrent,
    void Function()? afterInstall,
  }) async {
    final alreadyPrepared = _engine.usesNativeBackend;
    _restoreIncumbent = (
      model: _engine.model,
      positionMs: _engine.positionMs,
      prepared: alreadyPrepared,
    );
    var touchedRenderer = false;
    var accepted = false;
    try {
      await start();
      if (!isCurrent()) return false;
      touchedRenderer = true;
      if (prepared || alreadyPrepared) {
        if (!alreadyPrepared) await _engine.selectPreparedBackend();
        if (!isCurrent()) return false;
        await _engine.loadPreparedMixAt(model, targetMs);
      } else {
        await _engine.seekPausedRestore(model, targetMs);
      }
      // Like _loadModel, drain queued position notifications while sync is
      // suppressed. At B's trim start the sounding clip can still be A.
      await Future<void>.delayed(Duration.zero);
      if (!isCurrent()) return false;
      // Commit the model and Queue in this turn, before retirement or Queue
      // publication can reenter transport. Lazy demand is a separate effect.
      if (!prepared && !alreadyPrepared) _engine.installPausedRestoreMix(model);
      install();
      accepted = true;
      _restoreIncumbent = null;
      afterInstall?.call();
    } finally {
      if (!accepted) {
        if (touchedRenderer) {
          await _rollbackPausedRestore();
        } else {
          _restoreIncumbent = null;
        }
      }
    }
    _nativeCandidatePending = false;
    _publishPosition(_engine.positionMs);
    _publishQueueState();
    _timelinePositions.add(_engine.positionMs);
    if (!prepared && !alreadyPrepared) {
      // A publication listener may retire signed authority synchronously, or
      // when it consumes the just-posted Queue snapshot. Only the accepted
      // model/intent can start the lazy target sync after those callbacks.
      if (installedCurrent != null) await Future<void>.delayed(Duration.zero);
      if (!_disposed && identical(model, _engine.model)) {
        _engine.settlePausedRestoreMix(stillCurrent: installedCurrent);
      }
    }
    return true;
  }

  Future<void> _rollbackPausedRestore() async {
    final incumbent = _restoreIncumbent;
    if (incumbent == null) return;
    // A close refusal leaves the native backend selected. Keep its reads and
    // callbacks masked and retry retirement before admitting another command.
    if (incumbent.prepared) {
      await _engine.loadPreparedMixAt(incumbent.model, incumbent.positionMs);
    } else {
      if (_engine.usesNativeBackend) await _engine.selectLegacyBackend();
      await _engine.loadMix(incumbent.model);
      await _engine.seek(incumbent.positionMs);
    }
    // Both teardown and the incumbent's model/cursor must settle before any
    // queued command or passive position callback can see the renderer again.
    await Future<void>.delayed(Duration.zero);
    _restoreIncumbent = null;
  }

  Future<void> addToQueue(MediaItem item) async {
    await _enqueueCommand(() => _insertIntoQueue(_queue.length, item));
  }

  Future<void> insertIntoQueue(int index, MediaItem item,
      {bool Function()? guard}) async {
    await _enqueueCommand(
        () => _insertAllIntoQueue(index, [item], guard: guard));
  }

  /// Inserts [items] contiguously at [index] in a single command, preserving
  /// their given order.
  ///
  /// The bulk form of [insertIntoQueue]. Looping it would rebuild the mix model
  /// — and re-run the O(queue) downbeat-alignment refinement — once per item,
  /// so a bulk add would cost a quadratic reload storm; it would also let a
  /// context tail sort itself between two items of the same batch, because each
  /// single insert recomputes where the *next* manual item belongs. Splice
  /// order here is the caller's order.
  Future<void> insertAllIntoQueue(int index, List<MediaItem> items,
      {bool Function()? guard}) async {
    if (items.isEmpty) return;
    await _enqueueCommand(
        () => _insertAllIntoQueue(index, items, guard: guard));
  }

  Future<bool> _insertAllIntoQueue(int index, List<MediaItem> items,
      {bool appendOnly = false,
      bool Function()? guard,
      ({int nextIndex, bool Function() canPublish})? stagedContinuation,
      void Function()? beforeMutation}) async {
    if (items.isEmpty) return false;
    if (catalogAudioForItem(snapshot.currentMediaItem) != null) {
      throw StateError('Leave catalog listening before editing the queue');
    }
    await start();
    final canInstall = stagedContinuation?.canPublish ?? guard;
    if (canInstall != null && !canInstall()) return false;
    final insertIndex = index.clamp(0, _queue.length).toInt();
    final previousCurrent = _currentIndex;
    final previousCurrentQueueItemId = previousCurrent == null
        ? null
        : _session.clipAt(previousCurrent)?.queueItemId;
    final localPosition = livePosition.inMilliseconds;
    final preserveActivePlayback = _canPreserveActivePlaybackForFutureInsert(
      insertIndex,
      previousCurrent,
      previousCurrentQueueItemId,
    );
    final nextQueue = List<MediaItem>.from(_queue)
      ..insertAll(insertIndex, items);
    final exhaustion = _exhaustion;
    // Canceling a Discovery request retires its event, not the completed
    // occurrence. A seek or replacement also retires the replay receipt.
    final replay = _eofRenewalReplay;
    final atEnd = (exhaustion != null && !exhaustion.explicitNext) ||
        (replay != null && _ownsEofRenewalReplay(replay));
    // A deliberate Next parks mid-song; don't re-enter the outgoing voice
    // at the start of a default crossfade. Keep its actual cursor for rollback.
    final minimumStartMs =
        stagedContinuation != null && exhaustion?.explicitNext == true
            ? _engine.durationMs
            : atEnd
                ? _engine.positionMs
                : 0;
    var nextCurrentIndex = previousCurrent;
    if (previousCurrent == null) {
      nextCurrentIndex = 0;
    } else if (insertIndex <= previousCurrent) {
      nextCurrentIndex = previousCurrent + items.length;
    }
    final nextPlayOrder = _playOrderForInsert(
        insertIndex, items.length, nextQueue, nextCurrentIndex,
        shuffle: _shuffleEnabled, previous: _playOrder, appendOnly: appendOnly);
    var nextSession = _session
        .insertAllInPlayOrder(
          insertIndex,
          items,
          nextPlayOrder,
          minimumStartMs: minimumStartMs,
          provisionalMinimumStart: exhaustion?.provisionalPosition ??
              (atEnd && _session.hasProvisionalQueueGeometry),
        )
        .normalizedForQueue(nextQueue);
    nextSession = _refineSessionRuntimeBeatAlignments(nextSession,
        queue: nextQueue, playOrder: nextPlayOrder);
    _validateSession(nextSession, queue: nextQueue, playOrder: nextPlayOrder);
    if (canInstall != null && !canInstall()) return false;
    void install(int? index) {
      beforeMutation?.call();
      _queueSourceGeneration++;
      // Inserting the first ordinary row takes ownership of an empty
      // preview teardown in place. Removing that row cannot revive it.
      if (_queue.isEmpty) _isMixPreviewQueue = false;
      _queue = List.unmodifiable(nextQueue);
      _currentIndex = index;
      _playOrder = nextPlayOrder;
      _session = nextSession;
      _processingState = ProcessingState.ready;
    }

    void publishInsertion() {
      // Advance only for an accepted splice, not at request or candidate load.
      // A splice into a nonempty preview still belongs to that preview.
      if (!_isMixPreviewQueue) _ordinaryEditRevision++;
      _publishQueueState();
    }

    if (stagedContinuation != null) {
      final timeline = CueTimeline.fromSession(
          session: nextSession, queue: nextQueue, playOrder: nextPlayOrder);
      final cue = timeline.cueForQueueIndex(stagedContinuation.nextIndex);
      if (cue == null) return false;
      var published = false;
      try {
        published = await _engine.prepareQueueContinuation(
            timeline.toTimelineModel(), cue.timelineStart.inMilliseconds,
            cueId: cue.cueId,
            classifyLoadFailure: true,
            canLoad: stagedContinuation.canPublish,
            canPublish: stagedContinuation.canPublish, publish: () {
          install(cue.queueIndex);
          _settleCheckpointGeometry();
          _cueTimeline = timeline;
          _positionEofTraversal(_engine.positionMs);
          _publishPosition(_engine.positionMs);
          publishInsertion();
        });
      } finally {
        if (!published && !_disposed) _publishPlayerState();
      }
      return published;
    }
    install(nextCurrentIndex);
    await _loadModel(
      seekToCurrent: !preserveActivePlayback,
      localPositionMs: localPosition,
      preserveActivePlayback: preserveActivePlayback,
    );
    publishInsertion();
    return true;
  }

  /// Appends one approved occurrence; source IO belongs outside this command.
  Future<String> admitJamRequest({
    required String jamId,
    required String requestId,
    required MediaItem item,
    required String expectedSessionId,
    required bool Function() stillCurrent,
  }) {
    final generation = _sessionGeneration;
    return _enqueueCommand(() async {
      if (jamId.trim().isEmpty ||
          jamId.length > 128 ||
          requestId.trim().isEmpty ||
          requestId.length > 128) {
        throw ArgumentError(
            'Jam and request IDs must be nonblank, at most 128 characters');
      }
      bool valid() =>
          !_disposed &&
          _sessionGeneration == generation &&
          _sessionId == expectedSessionId &&
          stillCurrent();
      if (!valid()) throw StateError('Jam admission is no longer current');
      if (_jamAdmissionId != jamId) {
        _jamAdmissions.clear();
        _jamAdmissionId = jamId;
      }
      final previous = _jamAdmissions[requestId];
      if (previous != null) {
        if (previous.trackId != item.id) {
          throw StateError('Jam request track changed');
        }
        final receipt = previous.receipt;
        if (receipt == null) {
          throw StateError('Jam admission outcome is uncertain; do not replay');
        }
        return receipt;
      }
      if (_jamAdmissions.length >= 50) {
        throw StateError('Jam admission capacity reached');
      }
      final index = _queue.length;
      await _insertAllIntoQueue(index, [item], appendOnly: true, guard: () {
        if (!valid()) {
          throw StateError('Jam admission is no longer current');
        }
        return true;
      }, beforeMutation: () {
        // From this point failures (including native rollback) are not
        // safe to automatically replay. Only a completed load confirms
        // the receipt. Keep uncertain markers within the same hard cap.
        _jamAdmissions[requestId] = (trackId: item.id, receipt: null);
      });
      if (!valid()) throw StateError('Jam admission is no longer current');
      final receipt = _session.clips[index].queueItemId;
      _jamAdmissions[requestId] = (trackId: item.id, receipt: receipt);
      return receipt;
    });
  }

  /// Appends [items] to the tail of the queue in a single command.
  ///
  /// This is the bulk, tail-only form of [insertIntoQueue]. Looping
  /// [insertIntoQueue] would be correct but rebuilds the mix model — and re-runs
  /// the O(queue) downbeat-alignment refinement — once per item, so a
  /// continuation batch would cost a quadratic reload storm. Unlike [setQueue]
  /// it preserves the existing play order and places the new tail after its
  /// actual chronological predecessor, not the last physical queue row.
  Future<void> appendToQueue(List<MediaItem> items) async {
    await _enqueueCommand(() => _appendToQueue(items));
  }

  /// IO stays outside serialization. Mutation and next-occurrence selection
  /// are one command, and user cancellation is rechecked after engine awaits.
  Future<void> continueExhaustedQueue(Object event, List<MediaItem> items,
          {required bool Function() stillCurrent,
          bool radio = false,
          bool implicitLibrary = false,
          bool Function()? candidateCurrent}) =>
      _enqueueCommand(() async {
        bool valid() =>
            isCurrentExhaustion(event) &&
            stillCurrent() &&
            _session.continuationAllowed &&
            _loopMode == LoopMode.off;
        bool ownsRadioCandidate() =>
            valid() &&
            isCurrentRadioExhaustion(event) &&
            (candidateCurrent?.call() ?? true);
        if (!(radio ? ownsRadioCandidate() : valid())) return;
        final currentId = _session.clipAt(_currentIndex ?? -1)?.queueItemId;
        final pending = _nextQueueIndex();
        final pendingId =
            pending == null ? null : _session.clipAt(pending)?.queueItemId;
        final oldLength = _queue.length;
        // A manual request admitted during signing owns this turn. Leave the
        // unused pick on the page instead of queuing a second successor.
        final List<MediaItem> additions;
        if (radio) {
          final existingIds = radioExclusions(implicitLibrary: implicitLibrary)
              .map((item) => item.id)
              .toSet();
          additions = pending != null
              ? const []
              : items.where((item) => !existingIds.contains(item.id)).toList();
        } else {
          additions = items;
        }
        if (radio && additions.isNotEmpty) {
          final accepted = await _insertAllIntoQueue(oldLength, additions,
              appendOnly: true,
              stagedContinuation: (
                nextIndex: oldLength,
                canPublish: ownsRadioCandidate,
              ));
          if (!accepted) return;
        } else {
          await _appendToQueue(additions, guard: valid);
          if (!(radio ? ownsRadioCandidate() : valid())) return;
          final nextId = pendingId ?? _session.clipAt(oldLength)?.queueItemId;
          if (nextId == null || currentId == null) return;
          final next =
              _session.clips.indexWhere((clip) => clip.queueItemId == nextId);
          if (next < 0) return;
          await _skipToIndex(next);
        }
        if (!valid()) return;
        await _engine.playGuarded(stillCurrent: valid);
        if (!valid()) return;
        _exhaustion = null;
        _discoveryEnd = null;
        _continuationDisposition = ContinuationDisposition.none;
        _publishSnapshot(_engine.positionMs);
        // Keep the discovery receipt through a failed parked Load. A competing
        // command still revokes it, as does a successful publication above.
      }, completion: candidateCurrent != null);

  Future<void> _appendToQueue(List<MediaItem> items,
          {bool Function()? guard}) =>
      _insertAllIntoQueue(_queue.length, items, appendOnly: true, guard: guard);

  Future<void> _insertIntoQueue(int index, MediaItem item) =>
      _insertAllIntoQueue(index, [item]);

  void _retireRadioForRemoval(String? queueItemId) {
    final exhaustion = _exhaustion;
    if (exhaustion != null &&
        exhaustion.radio &&
        queueItemId != null &&
        exhaustion.queueItemId == queueItemId) {
      cancelContinuation();
    }
  }

  Future<void> removeFromQueue(int index) async {
    _retireRadioForRemoval(_session.clipAt(index)?.queueItemId);
    await _enqueueCommand(() => _removeFromQueue(index));
  }

  Future<void> removeFromQueueByQueueItemId(String queueItemId) async {
    _retireRadioForRemoval(queueItemId);
    await _enqueueCommand(() async {
      final index = _queueIndexForQueueItemId(queueItemId);
      if (index == null) return;
      await _removeFromQueue(index);
    });
  }

  Future<void> _removeFromQueue(int index) async {
    if (index < 0 || index >= _queue.length) return;
    _retireRadioForRemoval(_session.clipAt(index)?.queueItemId);
    final previousCurrent = _currentIndex;
    final previousCurrentQueueItemId = previousCurrent == null
        ? null
        : _session.clipAt(previousCurrent)?.queueItemId;
    final localPosition = livePosition.inMilliseconds;
    final preserveActivePlayback = _canPreserveActivePlaybackForFutureRemove(
      index,
      previousCurrent,
      previousCurrentQueueItemId,
    );
    final nextQueue = List<MediaItem>.from(_queue)..removeAt(index);
    var nextSession = _session.removeAt(index).normalizedForQueue(nextQueue);
    var nextCurrentIndex = previousCurrent;
    if (nextQueue.isEmpty) {
      nextCurrentIndex = null;
      // Do not recycle occurrence IDs when the last row is removed: Jam
      // receipts remain valid historical admissions within this session.
      nextSession = MixSession(
        sessionId: _sessionId,
        clips: const [],
        nextClipOrdinal: nextSession.nextClipOrdinal,
        transitionSnapMode: _session.transitionSnapMode,
        defaultCrossfadeMs:
            _configuredDefaultCrossfadeMs ?? _session.defaultCrossfadeMs,
      );
    } else if (previousCurrent == index) {
      nextCurrentIndex = math.min(index, nextQueue.length - 1);
    } else if (previousCurrent != null && index < previousCurrent) {
      nextCurrentIndex = previousCurrent - 1;
    }
    final nextPlayOrder = _playOrderKeepingCurrent(
        queueLength: nextQueue.length, currentIndex: nextCurrentIndex);
    nextSession = _refineSessionRuntimeBeatAlignments(nextSession,
        queue: nextQueue, playOrder: nextPlayOrder);
    _validateSession(nextSession, queue: nextQueue, playOrder: nextPlayOrder);
    _queueSourceGeneration++;
    _queue = List.unmodifiable(nextQueue);
    _session = nextSession;
    _currentIndex = nextCurrentIndex;
    _playOrder = nextPlayOrder;
    if (!_isMixPreviewQueue) _ordinaryEditRevision++;
    if (_queue.isEmpty) {
      // The outgoing EOF no longer owns either a continuation or a
      // placement floor for the next ordinary Queue.
      _retireContinuation();
      _cueTimeline = CueTimeline.empty;
      _processingState = ProcessingState.idle;
      await _engine.pause();
      await _engine.loadMix(TimelineModel());
      await _engine.seek(0);
      _settleCheckpointGeometry();
    } else {
      _processingState = ProcessingState.ready;
      await _loadModel(
        seekToCurrent: previousCurrent == index || !preserveActivePlayback,
        localPositionMs: previousCurrent == index ? 0 : localPosition,
        preserveActivePlayback:
            previousCurrent != index && preserveActivePlayback,
      );
    }
    _publishQueueState();
  }

  Future<void> reorderQueue(int oldIndex, int newIndex) async {
    await _enqueueCommand(() => _reorderQueue(oldIndex, newIndex));
  }

  Future<void> moveQueueItemByQueueItemId(
    String queueItemId,
    int delta,
  ) async {
    await _enqueueCommand(() async {
      if (delta == 0) return;
      final oldIndex = _queueIndexForQueueItemId(queueItemId);
      if (oldIndex == null || _queue.isEmpty) return;
      final newIndex = (oldIndex + delta).clamp(0, _queue.length - 1).toInt();
      await _reorderQueue(oldIndex, newIndex);
    });
  }

  Future<void> _reorderQueue(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex) return;
    if (oldIndex < 0 || oldIndex >= _queue.length) return;
    if (newIndex < 0 || newIndex >= _queue.length) return;

    final localPosition = livePosition.inMilliseconds;
    final nextQueue = List<MediaItem>.from(_queue);
    final item = nextQueue.removeAt(oldIndex);
    nextQueue.insert(newIndex, item);
    var nextCurrentIndex = _currentIndex;
    if (nextCurrentIndex == oldIndex) {
      nextCurrentIndex = newIndex;
    } else if (nextCurrentIndex != null &&
        oldIndex < nextCurrentIndex &&
        newIndex >= nextCurrentIndex) {
      nextCurrentIndex -= 1;
    } else if (nextCurrentIndex != null &&
        oldIndex > nextCurrentIndex &&
        newIndex <= nextCurrentIndex) {
      nextCurrentIndex += 1;
    }
    final nextPlayOrder = _playOrderKeepingCurrent(
        queueLength: nextQueue.length, currentIndex: nextCurrentIndex);
    var nextSession = _session
        .reorder(oldIndex, newIndex)
        .normalizedForQueue(nextQueue)
        .reflowedByOrder(nextPlayOrder);
    nextSession = _refineSessionRuntimeBeatAlignments(nextSession,
        queue: nextQueue, playOrder: nextPlayOrder);
    _validateSession(nextSession, queue: nextQueue, playOrder: nextPlayOrder);
    _queueSourceGeneration++;
    _queue = List.unmodifiable(nextQueue);
    _session = nextSession;
    _currentIndex = nextCurrentIndex;
    _playOrder = nextPlayOrder;
    _processingState = ProcessingState.ready;
    if (!_isMixPreviewQueue) _ordinaryEditRevision++;
    await _loadModel(seekToCurrent: true, localPositionMs: localPosition);
    _publishQueueState();
  }

  TimelineClip? timelineClipForIndex(int index) =>
      _session.clipAt(index)?.placement;

  int? _queueIndexForQueueItemId(String queueItemId) {
    if (queueItemId.isEmpty) return null;
    int? match;
    for (var index = 0; index < _queue.length; index++) {
      if (_session.clipAt(index)?.queueItemId != queueItemId) continue;
      if (match != null) return null;
      match = index;
    }
    return match;
  }

  Future<void> setTimelineStartMs(
    int index,
    int ms, {
    bool snapToDownbeat = true,
  }) async {
    await _enqueueCommand(
      () => _setTimelineStartMs(index, ms, snapToDownbeat: snapToDownbeat),
    );
  }

  Future<void> setTimelineStartMsByQueueItemId(
    String queueItemId,
    int ms, {
    bool snapToDownbeat = true,
  }) async {
    await _enqueueCommand(() async {
      final index = _queueIndexForQueueItemId(queueItemId);
      if (index == null) return;
      await _setTimelineStartMs(
        index,
        ms,
        snapToDownbeat: snapToDownbeat,
      );
    });
  }

  Future<void> _setTimelineStartMs(
    int index,
    int ms, {
    required bool snapToDownbeat,
  }) async {
    if (index < 0 || index >= _queue.length) return;
    final current = _placementForIndex(index);
    final requested = current.withTimelineStartMs(ms);
    final shouldSnap =
        snapToDownbeat && _session.transitionSnapMode != BeatSnapMode.free;
    final placement =
        shouldSnap ? _snapPlacementToDownbeat(index, requested) : requested;
    final prior = _previousQueueIndexFor(index);
    bool? provisionalStart;
    if (placement != requested &&
        prior != null &&
        _session.clips[prior].hasProvisionalGeometry) {
      provisionalStart = true;
    } else if (!shouldSnap &&
        placement.timelineStartMs != current.timelineStartMs) {
      // A changed free placement supplies its own start. It does not replace
      // the clip's source extent, and an unchanged coordinate supplies none.
      provisionalStart = false;
    }
    await _applyCueOverride(index, placement,
        provisionalTimelineStart: provisionalStart);
  }

  Future<void> setSourceStartMs(int index, int ms) async {
    await _enqueueCommand(() => _setSourceStartMs(index, ms));
  }

  Future<void> setSourceStartMsByQueueItemId(
    String queueItemId,
    int ms,
  ) async {
    await _enqueueCommand(() async {
      final index = _queueIndexForQueueItemId(queueItemId);
      if (index == null) return;
      await _setSourceStartMs(index, ms);
    });
  }

  Future<void> _setSourceStartMs(int index, int ms) async {
    if (index < 0 || index >= _queue.length) return;
    final placement = _placementForIndex(index);
    await _applyCueOverride(
      index,
      placement.withSourceRange(
        sourceStartMs: ms,
        sourceEndMs: placement.sourceEndMs,
      ),
    );
  }

  Future<void> setSourceEndMs(int index, int ms) async {
    await _enqueueCommand(() => _setSourceEndMs(index, ms));
  }

  Future<void> setSourceEndMsByQueueItemId(
    String queueItemId,
    int ms,
  ) async {
    await _enqueueCommand(() async {
      final index = _queueIndexForQueueItemId(queueItemId);
      if (index == null) return;
      await _setSourceEndMs(index, ms);
    });
  }

  Future<void> _setSourceEndMs(int index, int ms) async {
    if (index < 0 || index >= _queue.length) return;
    final placement = _placementForIndex(index);
    await _applyCueOverride(
      index,
      placement.withSourceRange(
        sourceStartMs: placement.sourceStartMs,
        sourceEndMs: ms,
      ),
    );
  }

  Future<void> setPitchMode(int index, String pitchMode) async {
    await _enqueueCommand(() => _setPitchMode(index, pitchMode));
  }

  Future<void> setPitchModeByQueueItemId(
    String queueItemId,
    String pitchMode,
  ) async {
    await _enqueueCommand(() async {
      final index = _queueIndexForQueueItemId(queueItemId);
      if (index == null) return;
      await _setPitchMode(index, pitchMode);
    });
  }

  Future<void> _setPitchMode(int index, String pitchMode) async {
    if (index < 0 || index >= _queue.length) return;
    final normalized = normalizePitchMode(pitchMode);
    final current = _session.clipAt(index);
    if (current == null || current.pitchMode == normalized) return;

    final nextSession = _session.withPitchModeAt(index, normalized);
    _validateSession(nextSession);

    _session = nextSession.normalizedForQueue(_queue);
    await _loadModel(
      seekToCurrent: false,
      preserveActivePlayback: true,
    );
    _publishQueueState();
  }

  /// Saves metadata for exactly one queue occurrence; null explicitly clears it.
  /// The caller supplies real source identity, never a hash derived from trackId.
  /// This does not apply stem gains to the legacy renderer.
  Future<void> setStemEditsByQueueItemId(
    String queueItemId,
    StemEdits? edits, {
    required String expectedSourceFileHash,
  }) =>
      _enqueueCommand(() async {
        final index = _queueIndexForQueueItemId(queueItemId);
        if (index == null) {
          throw ArgumentError.value(queueItemId, 'queueItemId');
        }
        final current = _session.clips[index];
        final extras = _queue[index].extras;
        final sourceHash = extras?['sourceFileHash'] ??
            extras?['source_file_hash'] ??
            current.stemEdits?.sourceFileHash;
        if (!RegExp(r'^sha256:[0-9a-f]{64}$')
                .hasMatch(expectedSourceFileHash) ||
            sourceHash != expectedSourceFileHash ||
            (current.stemEdits != null &&
                current.stemEdits!.sourceFileHash != expectedSourceFileHash) ||
            (edits != null && edits.sourceFileHash != expectedSourceFileHash)) {
          throw StateError('Stem edit source identity is missing or changed.');
        }
        final nextSession = _session.withStemEditsAt(index, edits);
        if (identical(nextSession, _session)) return;
        _validateSession(nextSession);
        final nextTimeline = CueTimeline.fromSession(
          session: nextSession,
          queue: _queue,
          playOrder: _playOrder,
        );
        final nextModel = nextTimeline.toTimelineModel();
        // Stage admission before publication. Native applies and acknowledges
        // the full authored revision; legacy remains explicitly metadata-only.
        if (_engine.usesNativeBackend) {
          await _engine.replacePreparedMix(nextModel);
        } else {
          _engine.replaceMixMetadata(nextModel);
        }
        _session = nextSession;
        _cueTimeline = nextTimeline;
        _publishQueueState();
      });

  Future<StemGainAcknowledgement> setStemGain(
          String queueItemId, String channel, double gain, {int rampMs = 8}) =>
      _enqueueCommand(() =>
          _engine.setStemGain(queueItemId, channel, gain, rampMs: rampMs));

  Future<void> clearStemOverrides(String queueItemId) =>
      _enqueueCommand(() => _engine.clearStemOverrides(queueItemId));

  Future<void> setTransitionSnapMode(BeatSnapMode mode) async {
    await _enqueueCommand(() => _setTransitionSnapMode(mode));
  }

  Future<void> setDefaultCrossfadeMs(int value) async {
    final normalized = math.max(0, value);
    await _enqueueCommand(() async {
      await _setDefaultCrossfadeMs(normalized);
      _configuredDefaultCrossfadeMs = normalized;
    });
  }

  Future<void> _setDefaultCrossfadeMs(int value) async {
    if (_session.defaultCrossfadeMs == value) {
      final nextSession = _session.withDefaultCrossfadeMs(value);
      if (identical(nextSession, _session)) return;
      // Re-applying an unchanged default can still heal pre-#461
      // analysis-derived overlaps. Adopt that placement change before
      // publishing, so the live model and the canonical session agree.
      final needsSettlement = !_session.hasSameClipPlacementsAs(nextSession) ||
          _session.hasProvisionalQueueGeometry !=
              nextSession.hasProvisionalQueueGeometry;
      if (needsSettlement && _queue.isNotEmpty) {
        _validateSession(nextSession);
      }
      _session = nextSession;
      if (needsSettlement && _queue.isNotEmpty) {
        _session = _session.normalizedForQueue(_queue);
        await _reloadDefaultCrossfadeModel();
      }
      _publishQueueState();
      return;
    }
    // Queue indices only describe timeline order for canonical playback.
    // Shuffled placement reflow is deferred until the next queue/order rebuild.
    // On a canonical timeline, protect every active clip: during the first half
    // of an overlap the outgoing clip can still be "current" while the incoming
    // clip is already sounding.
    var firstFutureIndex = _hasCanonicalPlayOrder
        ? _firstIndexAfterActiveAndCurrentClips()
        : _session.clips.length;
    final sourceSession =
        _session.withoutDeferredDefaultTransitionsBefore(firstFutureIndex);
    var nextSession = sourceSession.withDefaultCrossfadeMs(
      value,
      startIndex: firstFutureIndex,
    );
    final positionMs = _engine.positionMs;
    if (firstFutureIndex < _session.clips.length &&
        nextSession.clips[firstFutureIndex].timelineStartMs !=
            _session.clips[firstFutureIndex].timelineStartMs &&
        nextSession.clips[firstFutureIndex].timelineStartMs <= positionMs) {
      // Increasing overlap must not introduce a not-yet-active voice behind
      // the live playhead. Defer this transition and reflow the later prefix.
      final deferredSession =
          sourceSession.withDeferredDefaultTransitionAt(firstFutureIndex);
      firstFutureIndex += 1;
      nextSession = deferredSession.withDefaultCrossfadeMs(
        value,
        startIndex: firstFutureIndex,
      );
    }
    _validateSession(nextSession);

    _session = nextSession.normalizedForQueue(_queue);
    if (_queue.isNotEmpty) {
      await _reloadDefaultCrossfadeModel();
    }
    _publishQueueState();
  }

  Future<void> _reloadDefaultCrossfadeModel() async {
    final earned = _eofRenewalReplay;
    final previousTimeline = _cueTimeline;
    final wasOwned = earned != null && _ownsEofRenewalReplay(earned);
    await _loadModel(seekToCurrent: false, preserveActivePlayback: true);
    // A preference change may replace the model without editing the Queue.
    // Do not transfer placement on actual reflow or after a newer traversal.
    if (wasOwned && identical(_eofRenewalReplay, earned)) {
      _eofRenewalReplay =
          _sameTimelinePlacementsAndSources(previousTimeline, _cueTimeline)
              ? _reboundEofRenewalReplay(earned)
              : null;
    }
  }

  bool get _hasCanonicalPlayOrder {
    if (_playOrder.length != _queue.length) return false;
    for (var index = 0; index < _playOrder.length; index++) {
      if (_playOrder[index] != index) return false;
    }
    return true;
  }

  int _firstIndexAfterActiveAndCurrentClips() {
    var protectedThrough = _currentIndex ?? -1;
    for (final active in _engine.model.activeClipsAt(_engine.positionMs)) {
      final queueItemId = active.queueItemId;
      final queueIndex = queueItemId == null
          ? _session.clips.indexWhere((clip) => clip.clipId == active.id)
          : _queueIndexForQueueItemId(queueItemId);
      if (queueIndex != null && queueIndex > protectedThrough) {
        protectedThrough = queueIndex;
      }
    }
    return protectedThrough + 1;
  }

  Future<void> _setTransitionSnapMode(BeatSnapMode mode) async {
    if (_session.transitionSnapMode == mode) return;
    var nextSession =
        _session.withTransitionSnapMode(mode).normalizedForQueue(_queue);
    nextSession = _refineSessionRuntimeBeatAlignments(nextSession);
    _validateSession(nextSession);

    final localPosition = livePosition.inMilliseconds;
    _session = nextSession;
    await _loadModel(
      seekToCurrent: true,
      localPositionMs: localPosition,
    );
    _publishQueueState();
  }

  Future<void> play({bool Function()? guard}) async {
    await _enqueueCommand(() async {
      await _play(guard: guard);
      return true;
    }, admission: guard == null ? null : (isCurrent: guard, refused: false));
  }

  /// Capture the exact legacy arrangement and its demanded occurrences.
  /// Signing may wait off-lane; only current results can enter the Queue lane.
  ({
    Map<int, ({String cueId, MediaItem item})> demand,
    bool Function() isCurrent
  })? captureAuthoredSourceTarget(PlaybackSnapshot arrangement) {
    final generation = _sessionGeneration;
    final selection = _selectionRevision;
    final position = _engine.positionMs;
    final clock = _engine.clock;
    final seekRevision =
        clock is DefaultTimelineClock ? clock.seekRevision : null;
    final items = _queue;
    bool current() =>
        !_disposed &&
        identical(items, _queue) &&
        !_session.continuationAllowed &&
        !_engine.usesNativeBackend &&
        !_engine.hasSignedQueueLease &&
        !_engine.isPlaying &&
        !clock.isScrubbing &&
        (clock is! DefaultTimelineClock ||
            clock.seekRevision == seekRevision) &&
        _engine.positionMs == position &&
        _sessionGeneration == generation &&
        _selectionRevision == selection &&
        _sessionId == arrangement.sessionId &&
        identical(_cueTimeline.cues, arrangement.cues);
    if (!current()) return null;
    final demand = <int, ({String cueId, MediaItem item})>{};
    for (final clip in _engine.model.activeClipsAt(position)) {
      final id = clip.queueItemId;
      final cue = id == null ? null : _cueTimeline.cueForQueueItemId(id);
      if (cue != null) {
        demand[cue.queueIndex] = (cueId: clip.id, item: _queue[cue.queueIndex]);
      }
    }
    return (demand: Map.unmodifiable(demand), isCurrent: current);
  }

  Future<int?> renewAuthoredSources(
    Map<int, ({MediaItem item, bool differentRendition})> changes, {
    required bool Function() guard,
  }) =>
      _enqueueCommand<int?>(() async {
        final items = List<MediaItem>.of(_queue);
        final changedRenditions = <int>{};
        final cueIds = <String>{};
        for (final entry in changes.entries) {
          final cue = _cueTimeline.cueForQueueIndex(entry.key);
          if (cue == null) return null;
          cueIds.add(cue.cueId);
          items[entry.key] = entry.value.item;
          if (entry.value.differentRendition) changedRenditions.add(entry.key);
        }
        final installed = await _setQueue(items,
            preserveCurrentTransport: true,
            preserveTimelineEdits: true,
            replacedSourceIndices: changedRenditions,
            renewalCanLoad: guard,
            renewalCanPublish: guard,
            authoredRenewalCueIds: cueIds,
            update: _QueueUpdate.authoredRenewal);
        return installed ? _queueSourceGeneration : null;
      }, admission: (isCurrent: guard, refused: null));

  Future<void> _play({bool Function()? guard}) async {
    if (_queue.isEmpty) return;
    await start();
    if (guard != null && !guard()) return;
    if (guard != null) {
      if (hasUnsupportedStemEdits && !await _prepareRetainedMix(guard)) return;
      if (_engine.usesNativeBackend &&
          !identical(_admittedPreparedClock, _engine.clock)) {
        return;
      }
      if (!guard()) return;
    }
    if (_processingState == ProcessingState.completed) {
      await _skipToIndex(_currentIndex ?? 0);
      if (guard != null && !guard()) return;
    }
    // Redundant Play does not position a running clock, even if its computed
    // cursor already reads EOF and the completion tick has not fired yet.
    if (!_engine.isPlaying) _positionEofTraversal(_engine.positionMs);
    _processingState = ProcessingState.ready;
    _publishPlayerState();
    if (guard == null) {
      await _engine.play();
    } else {
      await _engine.playGuarded(stillCurrent: guard);
    }
  }

  Future<bool> _prepareRetainedMix(bool Function() guard) async {
    final model = _engine.model;
    final position = _engine.positionMs;
    var loaded = false;
    try {
      await _engine.selectPreparedBackend();
      if (!guard()) return false;
      await _engine.loadPreparedMixAt(model, position);
      _admittedPreparedClock = _engine.clock;
      loaded = true;
      return true;
    } finally {
      // Selection and model admission share the Queue lane. Pause can revoke
      // the request while selection awaits, but cannot strand an empty backend.
      if (!loaded && _engine.usesNativeBackend) {
        await _engine.selectLegacyBackend();
        if (_engine.positionMs != position) await _engine.seek(position);
      }
    }
  }

  Future<void> pause({bool Function()? guard}) async {
    await _enqueueCommand(_pause,
        admission: guard == null ? null : (isCurrent: guard, refused: null));
  }

  Future<void> _pause() async {
    await _engine.pause();
    await _adoptDeferredLegacyDefaultCrossfade();
  }

  Future<void> stop() async {
    await _enqueueCommand(_stop);
  }

  Future<void> _stop() async {
    _positionEofTraversal(_engine.positionMs);
    await _engine.pause();
    await _adoptDeferredLegacyDefaultCrossfade();
    _processingState = ProcessingState.idle;
    _publishPlayerState();
  }

  Future<void> _adoptDeferredLegacyDefaultCrossfade() async {
    if (!_deferredLegacyDefaultCrossfadeAdoption) return;
    final nextSession = _session
        .adoptDeferredLegacyDefaultCrossfade()
        .normalizedForQueue(_queue);
    _validateSession(nextSession);
    _deferredLegacyDefaultCrossfadeAdoption = false;
    _session = nextSession;
    if (_queue.isNotEmpty) {
      await _loadModel(
        seekToCurrent: false,
        preserveActivePlayback: true,
      );
    }
    _publishQueueState();
  }

  Future<void> seek(Duration position, {bool Function()? guard}) async {
    await _enqueueCommand(() => _seek(position),
        admission: guard == null ? null : (isCurrent: guard, refused: null));
  }

  /// Recheck inside the command lane, before any continuation or clock mutation.
  Future<bool> seekSelectedLocal(
    Duration position, {
    required bool Function() stillCurrent,
    required void Function() onAdmitted,
  }) {
    if (_disposed) return Future.value(false);
    return _enqueueCommand(() async {
      onAdmitted();
      await _seek(position);
      // Admission to canonical transport, not a native decoder/PCM receipt.
      return true;
    }, admission: (
      isCurrent: () => !_engine.clock.isScrubbing && stillCurrent(),
      refused: false,
    ));
  }

  Future<void> _seek(Duration position) async {
    final globalMs = _globalForCurrentLocal(position.inMilliseconds);
    _positionEofTraversal(globalMs);
    await _engine.seek(globalMs);
  }

  Future<void> beginLocalScrub() {
    if (_restoreIncumbent != null || _engine.usesNativeBackend) {
      // Drain an already-submitted gain ACK before scrub gates its only
      // consumer. Pausing first would strand that revision behind silence.
      return _enqueueCommand(() async {
        if (!_engine.usesNativeBackend) {
          _positionEofTraversal(_engine.positionMs);
        }
        _engine.beginScrub();
      });
    }
    _positionEofTraversal(_engine.positionMs);
    _engine.beginScrub();
    return Future.value();
  }

  Future<void> updateTimelineScrub(int globalMs) {
    if (_restoreIncumbent != null || _engine.usesNativeBackend) {
      return _enqueueCommand(() async => _engine.updateScrub(globalMs));
    }
    _engine.updateScrub(globalMs);
    return Future.value();
  }

  Future<void> endTimelineScrub(int globalMs) => _enqueueCommand(() {
        _positionEofTraversal(globalMs);
        return _engine.endScrub(globalMs);
      });

  Future<void> seekSessionTimeline(PlaybackSnapshot arrangement, int globalMs,
      {required bool Function() stillCurrent}) async {
    final generation = _sessionGeneration;
    final selection = _commandSelectionRevision;
    final signedSelection = _signedSelectionRevision;
    final model = _engine.model;
    final clock = _engine.clock;
    // Ruler coordinates belong to the arrangement, not the sounding cue.
    // Selection-bearing work still uses the stricter _selectionRevision.
    bool current() =>
        !_disposed &&
        stillCurrent() &&
        !_session.continuationAllowed &&
        _sessionId == arrangement.sessionId &&
        _sessionGeneration == generation &&
        selection == _commandSelectionRevision &&
        signedSelection == _signedSelectionRevision &&
        !_engine.hasSignedQueueLease &&
        !clock.isScrubbing &&
        identical(_engine.model, model) &&
        identical(_engine.clock, clock) &&
        identical(_cueTimeline.cues, arrangement.cues);
    await _enqueueCommand(() async {
      _positionEofTraversal(globalMs);
      await _engine.seek(globalMs);
      if (current() && _processingState == ProcessingState.completed) {
        _processingState = ProcessingState.ready;
        _publishPlayerState();
      }
      return true;
    }, admission: (isCurrent: current, refused: false));
  }

  Future<void> updateLocalScrub(Duration position) {
    if (_restoreIncumbent != null || _engine.usesNativeBackend) {
      return _enqueueCommand(() async {
        _engine.updateScrub(_globalForCurrentLocal(position.inMilliseconds));
      });
    }
    final globalMs = _globalForCurrentLocal(position.inMilliseconds);
    _engine.updateScrub(globalMs);
    return Future.value();
  }

  Future<void> endLocalScrub(Duration position) {
    return _enqueueCommand(() => _endLocalScrub(position));
  }

  Future<void> _endLocalScrub(Duration position) {
    final globalMs = _globalForCurrentLocal(position.inMilliseconds);
    _positionEofTraversal(globalMs);
    return _engine.endScrub(globalMs);
  }

  /// [claimResume] advances the caller's transport intent synchronously and
  /// returns its veto, after any pending signed intent is checked for transfer.
  Future<void> skipToNext({bool Function() Function()? claimResume}) async {
    // Check the original transport revision before claiming a new one. A
    // deferred command between the hops can still veto when it admits.
    final pending = _signedNextIntent;
    final ownerCurrent =
        pending != null && pending.canTransfer && pending.isCurrent();
    final resumeCurrent = claimResume?.call();
    final inherited = ownerCurrent &&
        identical(pending, _signedNextIntent) &&
        pending.canTransfer;
    // Parking the lease hides its Play state. Sample the actual signed owner
    // before admission, but do not transfer Play until the Queue lane drains it.
    final incumbent = _engine.acceptsSignedQueueInput && _engine.isPlaying
        ? _currentClip()
        : null;
    final intent = inherited
        ? pending
        : incumbent == null
            ? null
            : _SignedNextIntent(
                incumbent, _engine.model, _signedSelectionRevision);
    _signedNextIntent = intent;
    if (intent == null) {
      await _enqueueCommand(_skipToNext);
      return;
    }
    final continuation = _continuationRevision;
    bool sameOwner() =>
        !_disposed &&
        identical(_signedNextIntent, intent) &&
        intent.signedSelection == _signedSelectionRevision &&
        identical(intent.model, _engine.model);
    bool current() =>
        sameOwner() &&
        identical(intent.isCurrent, current) &&
        continuation == _continuationRevision &&
        (resumeCurrent?.call() ?? true);
    intent.isCurrent = current;
    try {
      await _enqueueCommand(
          () => _skipToNext(
              signed: sameOwner() ? intent : null,
              inherited: inherited,
              resumeSigned: current),
          signedNext: intent);
    } finally {
      if (identical(_signedNextIntent, intent) &&
          identical(intent.isCurrent, current)) {
        _signedNextIntent = null;
      }
    }
  }

  Future<void> _skipToNext({
    _SignedNextIntent? signed,
    bool inherited = false,
    bool Function()? resumeSigned,
  }) async {
    if (_queue.isEmpty) return;
    final next = _nextQueueIndex() ??
        switch (_loopMode) {
          LoopMode.one => _currentIndex ?? 0,
          LoopMode.all => _playOrder.isEmpty ? 0 : _playOrder.first,
          LoopMode.off => null,
        };
    final expected = inherited ? signed?.positioned : signed?.incumbent;
    final successor = signed == null ||
            expected == null ||
            !identical(expected, _currentClip())
        ? null
        : next == null
            ? signed.positioned
            : signed.model.dominantClipAt(_clipStartForQueueIndex(next));
    // A failed Close never enters the first hop; a failed hop leaves no
    // positioned successor. At the tail, only an already selected successor
    // may inherit Play; do not seek, create a selection or emit exhaustion.
    if (signed != null) signed.positioned = null;
    final index = next ?? _currentIndex;
    if (next != null) await _skipToIndex(next);
    if (signed == null ||
        successor == null ||
        _currentIndex != index ||
        !identical(successor, _currentClip())) {
      return;
    }
    if (resumeSigned != null && resumeSigned()) {
      await _playSelectionGuarded(index, successor, resumeSigned);
    }
    signed.positioned = successor;
  }

  Future<void> _skipToIndexAndResume(
      int index, TimelineModel model, bool Function() intentCurrent) async {
    final successor = model.dominantClipAt(_clipStartForQueueIndex(index));
    if (successor == null) return;
    await _skipToIndex(index);
    await _playSelectionGuarded(index, successor, intentCurrent);
  }

  Future<void> _playSelectionGuarded(
      int? index, MixClip successor, bool Function() intentCurrent) {
    // The expected hop changes selection, not the original transport intent.
    // Leave its veto in force through ordinary Load and Voice.play.
    return _engine.playGuarded(
        stillCurrent: () =>
            intentCurrent() &&
            _currentIndex == index &&
            identical(successor, _currentClip()));
  }

  Future<void> skipToPrevious() async {
    await _enqueueCommand(_skipToPrevious);
  }

  Future<void> _skipToPrevious() async {
    if (_queue.isEmpty) return;
    final previous = _previousQueueIndex();
    await _skipToIndex(previous ?? (_currentIndex ?? 0));
  }

  Future<void> skipToIndex(int index) async {
    await _enqueueCommand(() => _skipToIndex(index));
  }

  Future<bool> selectQueueItemByQueueItemId(String queueItemId) async {
    var activated = false;
    await _enqueueCommand(() async {
      final index = _queueIndexForQueueItemId(queueItemId);
      if (index == null) return;
      final active = _currentIndex == index &&
          _session.clipAt(index)?.queueItemId == queueItemId;
      if (!active) await _skipToIndex(index);
      activated = true;
    });
    return activated;
  }

  Future<void> _skipToIndex(int index) async {
    if (index < 0 || index >= _queue.length) return;
    // A deliberate re-selection of the same row also claims transport.
    _commandSelectionRevision++;
    _positionEofTraversal(_clipStartForQueueIndex(index));
    await start();
    _currentIndex = index;
    if (!_playOrder.contains(index)) {
      _rebuildPlayOrderKeepCurrent();
      await _loadModel(seekToCurrent: true);
    } else {
      await _engine.seek(_clipStartForQueueIndex(index));
    }
    _processingState = ProcessingState.ready;
    _publishQueueState();
  }

  Future<void> setShuffleMode(bool enabled) async {
    await _enqueueCommand(() => _setShuffleMode(enabled));
  }

  Future<void> _setShuffleMode(bool enabled) async {
    if (_shuffleEnabled == enabled) return;
    final current = _queueIndexForGlobal(_engine.positionMs) ?? _currentIndex;
    final localPosition = livePosition.inMilliseconds;
    final nextCurrentIndex =
        current != null && current >= 0 && current < _queue.length
            ? current
            : _currentIndex;
    final nextPlayOrder = _playOrderKeepingCurrent(
        queueLength: _queue.length,
        currentIndex: nextCurrentIndex,
        shuffleEnabled: enabled);
    final nextSession = _session.reflowedByOrder(nextPlayOrder);
    _validateSession(nextSession, playOrder: nextPlayOrder);
    _shuffleEnabled = enabled;
    _currentIndex = nextCurrentIndex;
    _playOrder = nextPlayOrder;
    _session = nextSession;
    await _loadModel(
        seekToCurrent: true,
        localPositionMs: localPosition,
        settleCheckpoint: false);
    if (current != null && current >= 0 && current < _queue.length) {
      _currentIndex = current;
      await _engine.seek(_globalForCurrentLocal(localPosition));
    }
    _settleCheckpointGeometry();
    _publishQueueState();
  }

  Future<void> setLoopMode(LoopMode mode) async {
    await _enqueueCommand(() => _setLoopMode(mode));
  }

  Future<void> _setLoopMode(LoopMode mode) async {
    _loopMode = mode;
    _loopModeSubject.add(mode);
  }

  Future<void> toggleShuffle() =>
      _enqueueCommand(() => _setShuffleMode(!_shuffleEnabled));

  Future<void> cycleLoopMode() async {
    await _enqueueCommand(() async {
      final modes = [LoopMode.off, LoopMode.all, LoopMode.one];
      final current = modes.indexOf(_loopMode);
      await _setLoopMode(modes[(current + 1) % modes.length]);
    });
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _engine.parkSignedQueueBackend();
    cancelContinuation();
    await _commandChain;
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
    await _queueSubject.close();
    await _currentIndexSubject.close();
    await _shuffleEnabledSubject.close();
    await _loopModeSubject.close();
    await _positionSubject.close();
    await _bufferedPositionSubject.close();
    await _durationSubject.close();
    await _currentMediaItemSubject.close();
    await _playerStateSubject.close();
    await _snapshotSubject.close();
    await _timelinePositions.close();
    await _queueExhaustedController.close();
    await _queueRetirements.close();
    await _engine.dispose();
  }

  void _bind() {
    _subscriptions
      ..add(_engine.signedQueueEnds.listen(_onSignedQueueEnd))
      ..add(_engine.positionMsStream.listen(_onGlobalPosition))
      ..add(_engine.isPlayingStream.listen((_) => _publishPlayerState()))
      ..add(
        _engine.clipCompletionStream.listen((event) {
          if (_suppressPositionSync || _restoreIncumbent != null || _disposed) {
            return;
          }
          unawaited(_onClipCompleted(event));
        }),
      )
      ..add(
        _engine.completedStream.listen((_) {
          if (_suppressPositionSync || _restoreIncumbent != null || _disposed) {
            return;
          }
          unawaited(_onCompleted());
        }),
      )
      ..add(_engine.runtimeStateStream
          .listen((_) => _publishSnapshot(_engine.positionMs)));
  }

  Future<T> _enqueueCommand<T>(Future<T> Function() command,
      {({bool Function() isCurrent, T refused})? admission,
      bool signedCommand = false,
      bool completion = false,
      _SignedNextIntent? signedNext}) {
    if (_disposed) {
      return Future.error(StateError('Playback controller disposed'));
    }
    void parkForOrdinaryCommand() {
      if (!signedCommand &&
          (_engine.hasSignedQueueLease || _signedStaging != null)) {
        ++_signedCommandRevision;
        _engine.parkSignedQueueBackend();
      }
    }

    // A deliberate, unconditional transport command can retire a held
    // Activate now. Deferred source/transport work must first prove its owner
    // on this lane; an already stale admission may not even park the lease.
    if (admission == null) {
      if (!completion) _discoveryEnd = null;
      parkForOrdinaryCommand();
    }
    final pendingNext = _signedNextIntent;
    if (admission == null && pendingNext != null) {
      pendingNext.canTransfer = identical(pendingNext, signedNext);
    }
    // Only a deferred command queued behind a linked Next can interrupt its
    // transfer. Remember that owner, not any new intent created during a guard.
    final competingNext = admission != null && pendingNext?.canTransfer == true
        ? pendingNext
        : null;
    final completer = Completer<T>();
    final next = _commandChain.then((_) async {
      // Deferred work must prove ownership before entering the command, not
      // after native preparation/drain or the first canonical mutation.
      try {
        if (admission != null && (_disposed || !admission.isCurrent())) {
          completer.complete(admission.refused);
          return;
        }
        if (_restoreIncumbent != null) {
          await _rollbackPausedRestore();
          if (admission != null && (_disposed || !admission.isCurrent())) {
            completer.complete(admission.refused);
            return;
          }
          if (_disposed) throw StateError('Playback controller disposed');
        }
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
        return;
      }
      if (admission != null) parkForOrdinaryCommand();
      // Native admission can await bytes and an audio-block ACK. Failed
      // candidates never become canonical queue/session state.
      final rollback = _engine.usesNativeBackend;
      _nativeCandidatePending = rollback;
      final queue = _queue, order = _playOrder;
      final session = _session, timeline = _cueTimeline;
      final index = _currentIndex, id = _sessionId;
      final processing = _processingState, shuffle = _shuffleEnabled;
      final provisional = _settledProvisionalQueueGeometry;
      final previewQueue = _isMixPreviewQueue;
      try {
        if (!signedCommand && _engine.hasSignedQueueLease) {
          _nativeCandidatePending = true;
          try {
            await _engine.releaseSignedQueueBackend();
          } finally {
            _nativeCandidatePending = false;
            if (!_disposed) {
              _publishPosition(_engine.positionMs);
              _publishQueueState(includeQueue: false);
            }
          }
          if (admission != null && (_disposed || !admission.isCurrent())) {
            completer.complete(admission.refused);
            return;
          }
        }
        if (competingNext != null &&
            identical(_signedNextIntent, competingNext)) {
          _signedNextIntent = null;
        }
        completer.complete(await command());
      } catch (error, stackTrace) {
        if (rollback) {
          _queue = queue;
          _playOrder = order;
          _session = session;
          _settledProvisionalQueueGeometry = provisional;
          _cueTimeline = timeline;
          _currentIndex = index;
          _sessionId = id;
          _processingState = processing;
          _shuffleEnabled = shuffle;
          _isMixPreviewQueue = previewQueue;
          _publishQueueState();
        }
        completer.completeError(error, stackTrace);
      } finally {
        _nativeCandidatePending = false;
        if (rollback && !_disposed) _publishQueueState();
      }
    });
    _commandChain = next.then((_) {}, onError: (_) {});
    return completer.future;
  }

  Future<void> _loadModel({
    required bool seekToCurrent,
    int localPositionMs = 0,
    bool preserveActivePlayback = false,
    bool settleCheckpoint = true,
  }) async {
    _session = _session.normalizedForQueue(_queue);
    _cueTimeline = CueTimeline.fromSession(
      session: _session,
      queue: _queue,
      playOrder: _playOrder,
    );
    _suppressPositionSync = true;
    try {
      await _engine.loadMix(
        _cueTimeline.toTimelineModel(),
        preserveActivePlayback: preserveActivePlayback,
      );
      if (seekToCurrent &&
          _currentIndex != null &&
          !(_engine.usesNativeBackend && _engine.isPlaying)) {
        final target = _globalForCurrentLocal(localPositionMs);
        _positionEofTraversal(target);
        await _engine.seek(target);
      }
    } finally {
      await Future<void>.delayed(Duration.zero);
      _suppressPositionSync = false;
    }
    if (settleCheckpoint) _settleCheckpointGeometry();
    _publishPosition(_engine.positionMs);
  }

  bool _sameTimelinePlacementsAndSources(
    CueTimeline previous,
    CueTimeline next,
  ) {
    if (previous.cues.length != next.cues.length) return false;
    for (var index = 0; index < previous.cues.length; index++) {
      final before = previous.cues[index];
      final after = next.cues[index];
      if (before.placement != after.placement ||
          before.queueItemId != after.queueItemId ||
          before.audioUri != after.audioUri ||
          !identical(playbackSourceAuthorityForItem(before.mediaItem),
              playbackSourceAuthorityForItem(after.mediaItem)) ||
          before.playbackRate != after.playbackRate ||
          before.pitchMode != after.pitchMode) {
        return false;
      }
    }
    return true;
  }

  bool _sameCompiledRateAutomation(TimelineModel previous, TimelineModel next) {
    if (previous.clips.length != next.clips.length) return false;
    for (var i = 0; i < previous.clips.length; i++) {
      if (previous.clips[i].id != next.clips[i].id ||
          previous.clips[i].rateAutomation != next.clips[i].rateAutomation) {
        return false;
      }
    }
    return true;
  }

  bool _soundingClipMappingsUnchanged(
    TimelineModel previous,
    TimelineModel next,
  ) {
    final active = previous.activeClipsAt(_engine.positionMs);
    if (active.isEmpty) return false;
    for (final sounding in active) {
      MixClip? replacement;
      for (final candidate in next.clips) {
        if (candidate.id == sounding.id ||
            (sounding.queueItemId != null &&
                candidate.queueItemId == sounding.queueItemId)) {
          replacement = candidate;
          break;
        }
      }
      if (replacement == null ||
          replacement.placement != sounding.placement ||
          replacement.rateAutomation != sounding.rateAutomation) {
        return false;
      }
    }
    return true;
  }

  bool _canPreserveActivePlaybackForFutureInsert(
    int insertIndex,
    int? previousCurrent,
    String? previousCurrentQueueItemId,
  ) {
    if (!_engine.isPlaying || previousCurrent == null) return false;
    if (previousCurrentQueueItemId == null) return false;
    if (insertIndex <= previousCurrent) return false;
    final active = _engine.model.activeClipsAt(_engine.positionMs);
    return active.length == 1 &&
        active.single.queueItemId == previousCurrentQueueItemId;
  }

  bool _canPreserveActivePlaybackForFutureRemove(
    int removeIndex,
    int? previousCurrent,
    String? previousCurrentQueueItemId,
  ) {
    if (!_engine.isPlaying || previousCurrent == null) return false;
    if (previousCurrentQueueItemId == null) return false;
    if (removeIndex <= previousCurrent) return false;
    final active = _engine.model.activeClipsAt(_engine.positionMs);
    return active.length == 1 &&
        active.single.queueItemId == previousCurrentQueueItemId;
  }

  TimelineClip _placementForIndex(int index) {
    final current = _session.clipAt(index)?.placement;
    if (current != null) return current;

    final item = _queue[index];
    final durationMs = item.duration?.inMilliseconds ?? 0;
    return TimelineClip.clamped(
      id: '${_sessionId}_queue_$index',
      trackId: item.id,
      sourceDurationMs: durationMs,
      sourceStartMs: 0,
      sourceEndMs: durationMs,
      timelineStartMs: 0,
    );
  }

  Future<void> _applyCueOverride(int index, TimelineClip placement,
      {bool? provisionalTimelineStart}) async {
    final nextSession = _session.withPlacementAt(index, placement,
        provisionalTimelineStart: provisionalTimelineStart);
    _validateSession(nextSession);

    if (_engine.usesNativeBackend) {
      final nextTimeline = CueTimeline.fromSession(
          session: nextSession, queue: _queue, playOrder: _playOrder);
      await _engine.replacePreparedMix(nextTimeline.toTimelineModel());
      _session = nextSession.normalizedForQueue(_queue);
      _cueTimeline = nextTimeline;
      _settleCheckpointGeometry();
      _publishQueueState();
      return;
    }
    final localPosition = livePosition.inMilliseconds;
    _session = nextSession.normalizedForQueue(_queue);
    await _loadModel(seekToCurrent: true, localPositionMs: localPosition);
    _publishQueueState();
  }

  void _validateSession(
    MixSession session, {
    List<MediaItem>? queue,
    List<int>? playOrder,
  }) {
    CueTimeline.fromSession(
      session: session,
      queue: queue ?? _queue,
      playOrder: playOrder ?? _playOrder,
    ).toTimelineModel();
  }

  bool _canApplySession(
    MixSession session, {
    List<MediaItem>? queue,
    List<int>? playOrder,
  }) {
    try {
      _validateSession(session, queue: queue, playOrder: playOrder);
      return true;
    } on StateError {
      // Automatic beat-alignment proposals may be declined; authored commands
      // use _validateSession directly so their rejection is explicit.
      return false;
    }
  }

  static List<int> _playOrderForInsert(
      int index, int count, List<MediaItem> nextQueue, int? nextCurrentIndex,
      {required bool shuffle,
      required List<int> previous,
      bool appendOnly = false}) {
    if (!shuffle || previous.isEmpty) {
      return [for (var i = 0; i < nextQueue.length; i++) i];
    }
    final order = [
      for (final old in previous) old >= index ? old + count : old
    ];
    var slot = order.length;
    if (!appendOnly &&
        nextQueue
            .skip(index)
            .take(count)
            .every((item) => itemOrigin(item) == queueOriginManual)) {
      slot = order.indexOf(nextCurrentIndex!) + 1;
      while (slot < order.length &&
          order[slot] < index &&
          itemOrigin(nextQueue[order[slot]]) == queueOriginManual) {
        slot++;
      }
    } else if (!appendOnly && index + count < nextQueue.length) {
      slot = order.indexOf(index + count);
    }
    order.insertAll(slot, [for (var i = 0; i < count; i++) index + i]);
    return order;
  }

  void _rebuildPlayOrderKeepCurrent() {
    _playOrder = _playOrderKeepingCurrent(
        queueLength: _queue.length, currentIndex: _currentIndex);
  }

  List<int> _playOrderKeepingCurrent({
    required int queueLength,
    required int? currentIndex,
    bool? shuffleEnabled,
  }) {
    // Explicit mode changes may reshuffle; insertion must not replay history.
    if (queueLength == 0) return const [];
    final current = (currentIndex ?? 0).clamp(0, queueLength - 1).toInt();
    if (shuffleEnabled ?? _shuffleEnabled) {
      return shufflePermutation(queueLength, current, random: _shuffleRandom);
    }
    return [for (var i = 0; i < queueLength; i++) i];
  }

  void _onGlobalPosition(int globalMs) {
    if (_disposed || _restoreIncumbent != null) return;
    // Filter before fan-out; paused subscribers may buffer these events.
    _timelinePositions.add(globalMs);
    if (_suppressPositionSync || _nativeCandidatePending) return;
    final previousIndex = _currentIndex;
    final atRestoredCursor =
        !_engine.isPlaying && globalMs == _restoredPausedPositionMs;
    if (!atRestoredCursor) _restoredPausedPositionMs = null;
    if (!atRestoredCursor &&
        !_engine.hasSignedQueueLease &&
        (!_session.continuationAllowed ||
            !_shouldDeferCurrentIndexSync(globalMs))) {
      _syncCurrentIndexFromGlobal(globalMs);
    }
    _publishPosition(globalMs);
    if (_currentIndex != previousIndex) {
      _publishQueueState(includeQueue: false);
    }
  }

  bool _shouldDeferCurrentIndexSync(int globalMs) {
    final currentClip = _currentClip();
    return currentClip != null &&
        currentClip.timelineEndMs < _engine.durationMs &&
        globalMs >= currentClip.timelineEndMs;
  }

  void _syncCurrentIndexFromGlobal(int globalMs) {
    final index = _queueIndexForGlobal(globalMs);
    if (index != null) _projectCurrentIndex(index);
  }

  int? _queueIndexForGlobal(int globalMs) {
    if (_queue.isEmpty || _playOrder.isEmpty) return null;
    final dominant = _engine.model.dominantClipAt(globalMs);
    final queueItemId = dominant?.queueItemId;
    if (queueItemId != null) {
      final cue = _cueTimeline.cueForQueueItemId(queueItemId);
      if (cue != null) return cue.queueIndex;
    }
    return _cueTimeline
            .currentCueAt(Duration(milliseconds: globalMs))
            ?.queueIndex ??
        _currentIndex ??
        _playOrder.first;
  }

  void _publishPosition(int globalMs) {
    if (_nativeCandidatePending || _restoreIncumbent != null) return;
    final localMs = _localForGlobal(globalMs);
    final position = Duration(milliseconds: localMs);
    final duration = _durationForCurrentItem();
    final mediaItem = _currentIndex == null ? null : _queue[_currentIndex!];
    _positionSubject.add(position);
    // Only the position actually moves on a steady UI tick. Republishing the
    // unchanged duration and media item costs a listener notification each,
    // and every `PlaybackState` watcher on screen rebuilds per notification —
    // so an idle tick used to cost 4x the widget work it needs to.
    if (_bufferedPositionSubject.value != duration) {
      _bufferedPositionSubject.add(duration);
    }
    if (_durationSubject.value != duration) {
      _durationSubject.add(duration);
    }
    if (!identical(_currentMediaItemSubject.value, mediaItem)) {
      _currentMediaItemSubject.add(mediaItem);
    }
    _publishSnapshot(globalMs);
  }

  Duration _durationForCurrentItem() {
    return _currentCue()?.selectedDuration ?? Duration.zero;
  }

  int _localForGlobal(int globalMs) {
    final clip = _currentClip();
    if (clip != null) {
      return clip.sourcePositionAt(globalMs) - clip.placement.sourceStartMs;
    }
    final cue = _currentCue();
    if (cue == null) return 0;
    return _cueTimeline
        .localFor(cue, Duration(milliseconds: globalMs))
        .inMilliseconds;
  }

  int _globalForCurrentLocal(int localMs) {
    final clip = _currentClip();
    if (clip != null) {
      return clip.timelineMsForSourcePosition(
        clip.placement.sourceStartMs + localMs,
      );
    }
    final cue = _currentCue();
    if (cue == null) return 0;
    return _cueTimeline
        .globalFor(cue, Duration(milliseconds: localMs))
        .inMilliseconds;
  }

  int _clipStartForQueueIndex(int queueIndex) {
    return _cueTimeline
            .cueForQueueIndex(queueIndex)
            ?.timelineStart
            .inMilliseconds ??
        0;
  }

  PlaybackCue? _currentCue() {
    final current = _currentIndex;
    if (current == null) return null;
    return _cueTimeline.cueForQueueIndex(current);
  }

  int? _nextQueueIndex() {
    final current = _currentIndex;
    if (current == null) return null;
    return _nextQueueIndexAfter(current);
  }

  /// The queue index that plays after [queueIndex], or null at the end of the
  /// play order.
  ///
  /// Public because "what comes next" is a play-order question and only this
  /// controller knows the play order: under shuffle, queue index + 1 is a
  /// different track than the one that will actually play.
  int? nextQueueIndexInPlayOrder(int queueIndex) =>
      _nextQueueIndexAfter(queueIndex);

  MixClip? signedStraightSuccessor(MixClip incumbent) {
    if (_disposed ||
        !_engine.acceptsSignedQueueInput ||
        !identical(incumbent, _currentClip()) ||
        !_engine.model.isStraightListeningQueue) {
      return null;
    }
    final next = _nextQueueIndex();
    if (next == null) return null;
    final id = _session.clipAt(next)?.queueItemId;
    return id == null
        ? null
        : _engine.model.clips
            .where((clip) => clip.queueItemId == id)
            .singleOrNull;
  }

  Future<bool> advanceSignedStraightPlay(
      MixClip incumbent,
      MixClip target,
      bool Function() owner,
      Future<bool> Function(bool Function()) play,
      void Function() commitClock) {
    final revision = _signedCommandRevision;
    final continuation = _continuationRevision;
    bool ownsOccurrence() =>
        owner() && identical(target, signedStraightSuccessor(incumbent));
    bool maySubmit() =>
        revision == _signedCommandRevision &&
        continuation == _continuationRevision &&
        ownsOccurrence();
    return _enqueueCommand(() async {
      // A newer intent can veto an unsubmitted Play but cannot erase an exact
      // application on the still-owned successor. Lease/Queue retirement can.
      if (!maySubmit() || !await play(maySubmit) || !ownsOccurrence()) {
        return false;
      }
      _currentIndex = _nextQueueIndex();
      _processingState = ProcessingState.ready;
      commitClock();
      _publishPosition(_engine.positionMs);
      _publishQueueState(includeQueue: false);
      return true;
    }, signedCommand: true);
  }

  int? _nextQueueIndexAfter(int current) {
    final orderIndex = _playOrder.indexOf(current);
    if (orderIndex == -1 || orderIndex + 1 >= _playOrder.length) return null;
    return _playOrder[orderIndex + 1];
  }

  MixClip? _clipForCompletion(ClipCompletionEvent event) {
    for (final clip in _engine.model.clips) {
      if (clip.id == event.clipId) return clip;
    }
    return null;
  }

  MixClip? _currentClip() {
    final current = _currentIndex;
    if (current == null) return null;
    final queueItemId = _session.clipAt(current)?.queueItemId;
    if (queueItemId == null) return null;
    for (final clip in timelineModel.clips) {
      if (clip.queueItemId == queueItemId) return clip;
    }
    return null;
  }

  TimelineClip _snapPlacementToDownbeat(int index, TimelineClip requested) {
    final incoming = _session.clipAt(index);
    if (incoming == null) return requested;
    final previousIndex = _previousQueueIndexFor(index);
    if (previousIndex == null) return requested;
    final outgoing = _session.clipAt(previousIndex);
    if (outgoing == null) return requested;

    final snappedStart = snapIncomingStartToNearestDownbeat(
      requestedStartMs: requested.timelineStartMs,
      incomingSourceStartMs: requested.sourceStartMs,
      incomingTempo: incoming.tempo,
      outgoingTimelineStartMs: outgoing.timelineStartMs,
      outgoingSourceStartMs: outgoing.sourceStartMs,
      outgoingTempo: outgoing.tempo,
      outgoingBaseRate: outgoing.playbackRate,
      incomingBaseRate: incoming.playbackRate,
      snapMode: _session.transitionSnapMode,
      toleranceMs: downbeatSnapToleranceMs(
        outgoing.tempo,
        snapMode: _session.transitionSnapMode,
        baseRate: outgoing.playbackRate,
      ),
    );
    if (snappedStart == null) return requested;
    return _refineRuntimeBeatAlignment(
      index,
      requested.withTimelineStartMs(snappedStart),
    );
  }

  TimelineClip _refineRuntimeBeatAlignment(
    int index,
    TimelineClip initialPlacement, {
    MixSession? baseSession,
  }) {
    final previousIndex = _previousQueueIndexFor(index);
    if (previousIndex == null) return initialPlacement;
    final sourceSession = baseSession ?? _session;
    var placement = initialPlacement;

    for (var attempt = 0; attempt < 8; attempt++) {
      final candidateSession = sourceSession.withPlacementAt(
        index,
        placement,
        markExplicit: false,
      );
      final candidateModel = CueTimeline.fromSession(
        session: candidateSession,
        queue: _queue,
        playOrder: _playOrder,
      ).toTimelineModel();
      final incomingSessionClip = candidateSession.clipAt(index);
      final outgoingSessionClip = candidateSession.clipAt(previousIndex);
      if (incomingSessionClip == null || outgoingSessionClip == null) {
        return placement;
      }
      final incoming = _modelClipForSessionClip(
        candidateModel,
        incomingSessionClip,
      );
      final outgoing = _modelClipForSessionClip(
        candidateModel,
        outgoingSessionClip,
      );
      if (incoming == null || outgoing == null) return placement;
      final correctionMs = beatAlignmentCorrectionMs(
        outgoing: outgoing,
        incoming: incoming,
        snapMode: candidateSession.transitionSnapMode,
      );
      if (correctionMs == null) return placement;
      if (correctionMs.abs() <= 1) return placement;
      final correctedStartMs = math.max(
        0,
        placement.timelineStartMs + correctionMs,
      );
      if (correctedStartMs == placement.timelineStartMs) return placement;
      placement = placement.withTimelineStartMs(correctedStartMs);
    }

    return placement;
  }

  MixSession _refineSessionRuntimeBeatAlignments(
    MixSession session, {
    List<MediaItem>? queue,
    List<int>? playOrder,
    Set<int>? onlyIndices,
  }) {
    final candidateQueue = queue ?? _queue;
    final candidateOrder = playOrder ?? _playOrder;
    if (session.transitionSnapMode == BeatSnapMode.free ||
        candidateOrder.length < 2 ||
        (onlyIndices?.isEmpty ?? false)) {
      return session;
    }

    var refined = session;
    for (var attempt = 0; attempt < 8; attempt++) {
      final model = CueTimeline.fromSession(
        session: refined,
        queue: candidateQueue,
        playOrder: candidateOrder,
      ).toTimelineModel();
      final clipsById = <String, MixClip>{
        for (final clip in model.clips) clip.id: clip,
      };
      final clipsByQueueItemId = <String, MixClip>{
        for (final clip in model.clips)
          if (clip.queueItemId != null) clip.queueItemId!: clip,
      };
      final updates = <(int, TimelineClip, bool)>[];

      for (var orderIndex = 1;
          orderIndex < candidateOrder.length;
          orderIndex++) {
        final index = candidateOrder[orderIndex];
        if (onlyIndices != null && !onlyIndices.contains(index)) continue;
        final previousIndex = candidateOrder[orderIndex - 1];
        final incomingSessionClip = refined.clipAt(index);
        final outgoingSessionClip = refined.clipAt(previousIndex);
        if (incomingSessionClip == null || outgoingSessionClip == null) {
          continue;
        }
        final incoming = clipsById[incomingSessionClip.clipId] ??
            clipsByQueueItemId[incomingSessionClip.queueItemId];
        final outgoing = clipsById[outgoingSessionClip.clipId] ??
            clipsByQueueItemId[outgoingSessionClip.queueItemId];
        if (incoming == null || outgoing == null) continue;
        final correctionMs = beatAlignmentCorrectionMs(
          outgoing: outgoing,
          incoming: incoming,
          snapMode: refined.transitionSnapMode,
        );
        if (correctionMs == null || correctionMs.abs() <= 1) continue;
        final correctedStartMs = math.max(
          0,
          incomingSessionClip.timelineStartMs + correctionMs,
        );
        if (correctedStartMs == incomingSessionClip.timelineStartMs) continue;
        updates.add((
          index,
          incomingSessionClip.placement.withTimelineStartMs(correctedStartMs),
          outgoingSessionClip.hasProvisionalGeometry ||
              incomingSessionClip.hasProvisionalGeometry,
        ));
      }

      if (updates.isEmpty) return refined;
      var candidate = refined;
      for (final (index, placement, provisional) in updates) {
        candidate = candidate.withPlacementAt(
          index,
          placement,
          markExplicit: false,
          provisionalTimelineStart: provisional ? true : null,
        );
      }
      if (_canApplySession(candidate,
          queue: candidateQueue, playOrder: candidateOrder)) {
        refined = candidate;
        continue;
      }

      // Retain independent valid corrections if a combined update conflicts.
      var fallback = refined;
      for (final (index, placement, provisional) in updates) {
        final next = fallback.withPlacementAt(
          index,
          placement,
          markExplicit: false,
          provisionalTimelineStart: provisional ? true : null,
        );
        if (_canApplySession(next,
            queue: candidateQueue, playOrder: candidateOrder)) {
          fallback = next;
        }
      }
      if (identical(fallback, refined)) return refined;
      refined = fallback;
    }
    return refined;
  }

  MixClip? _modelClipForSessionClip(
    TimelineModel model,
    MixSessionClip sessionClip,
  ) {
    for (final clip in model.clips) {
      if (clip.id == sessionClip.clipId ||
          clip.queueItemId == sessionClip.queueItemId) {
        return clip;
      }
    }
    return null;
  }

  int? _previousQueueIndexFor(int queueIndex) {
    final orderIndex = _playOrder.indexOf(queueIndex);
    if (orderIndex <= 0) return null;
    return _playOrder[orderIndex - 1];
  }

  int? _previousQueueIndex() {
    final current = _currentIndex;
    if (current == null) return null;
    final orderIndex = _playOrder.indexOf(current);
    if (orderIndex <= 0) return null;
    return _playOrder[orderIndex - 1];
  }

  void _publishQueueState({bool includeQueue = true}) {
    if (_nativeCandidatePending || _restoreIncumbent != null) return;
    if (includeQueue) _queueSubject.add(_queue);
    _currentIndexSubject.add(_currentIndex);
    _shuffleEnabledSubject.add(_shuffleEnabled);
    _loopModeSubject.add(_loopMode);
    _currentMediaItemSubject.add(
      _currentIndex == null ? null : _queue[_currentIndex!],
    );
    _durationSubject.add(_durationForCurrentItem());
    _bufferedPositionSubject.add(_durationForCurrentItem());
    _publishSnapshot(_engine.positionMs);
    _publishPlayerState();
  }

  ProcessingState get _presentedProcessingState {
    final cueId = _currentCue()?.cueId;
    if (_processingState != ProcessingState.ready ||
        !_engine.isPlaying ||
        _engine.hasStartedCue(cueId)) {
      return _processingState;
    }
    final clock = _engine.clock;
    if (!clock.isBufferingHeld &&
        !clock.isScrubbing &&
        _engine.isCueStartRefused(cueId)) {
      return ProcessingState.ready;
    }
    final positionMs = _engine.positionMs;
    // The selected row can outlive its audible interval. Inside an authored
    // gap the clock is the transport, and no Voice is expected to start.
    if (!_session.continuationAllowed &&
        !clock.isBufferingHeld &&
        !clock.isScrubbing &&
        positionMs < _engine.durationMs &&
        _engine.model.activeClipsAt(positionMs).isEmpty) {
      return ProcessingState.ready;
    }
    return ProcessingState.buffering;
  }

  void _publishPlayerState() {
    if (_nativeCandidatePending || _restoreIncumbent != null) return;
    _playerStateSubject
        .add(PlayerState(_engine.isPlaying, _presentedProcessingState));
    _publishSnapshot(_engine.positionMs);
  }

  void _publishSnapshot(int globalMs) {
    // Runtime/continuation events may arrive during a forced renewal sync.
    // Keep the incumbent published until the replacement audio has settled.
    if (_nativeCandidatePending ||
        _restoreIncumbent != null ||
        _engine.isPreparingQueueContinuation ||
        _authoredSourceTrial ||
        (_pendingSourceRenewal != null && _suppressPositionSync)) {
      return;
    }
    final presentation = _presentedProcessingState;
    final playerState = _playerStateSubject.value;
    if (playerState.playing != _engine.isPlaying ||
        playerState.processingState != presentation) {
      _playerStateSubject.add(PlayerState(_engine.isPlaying, presentation));
    }
    final cue = _currentCue();
    final localPosition = cue == null
        ? Duration.zero
        : Duration(milliseconds: _localForGlobal(globalMs));
    if (cue?.cueId != snapshot.currentCueId) _publishedCueRevision++;
    _snapshotSubject.add(
      PlaybackSnapshot(
        sessionId: _sessionId,
        cues: _cueTimeline.cues,
        currentCueId: cue?.cueId,
        currentQueueIndex: _currentIndex,
        currentMediaItem: cue?.mediaItem,
        localPosition: localPosition,
        localDuration: cue?.selectedDuration ?? Duration.zero,
        globalPosition: Duration(milliseconds: globalMs),
        globalDuration: Duration(milliseconds: _engine.durationMs),
        continuationDisposition: _continuationDisposition,
        playing: _engine.isPlaying,
        processingState: presentation,
        activeVoiceCount: _engine.activeVoiceCount,
        currentCueStartRefused: _engine.isCueStartRefused(cue?.cueId),
        playbackSpeed: _playbackSpeedForGlobal(globalMs),
        pitchPreservationFallback: _engine.hasPitchFallback,
        pitchFallbackClipIds: _engine.pitchFallbackClipIds,
        clipTempoStates: _clipTempoStatesForGlobal(globalMs),
      ),
    );
  }

  Map<String, ClipTempoRuntimeState> _clipTempoStatesForGlobal(int globalMs) {
    final pitchFallbacks = _engine.pitchFallbackClipIds;
    return Map.unmodifiable({
      for (final clip in _engine.activeClips)
        clip.id: _clipTempoStateForGlobal(
          clip,
          globalMs,
          pitchFallback: pitchFallbacks.contains(clip.id),
        ),
    });
  }

  ClipTempoRuntimeState _clipTempoStateForGlobal(
    MixClip clip,
    int globalMs, {
    required bool pitchFallback,
  }) {
    final speed = (_engine.clock.rate * clip.playbackRateAt(globalMs))
        .clamp(minTempoAutomationRate, maxTempoAutomationRate)
        .toDouble();
    final nativeBpm = clip.tempo.nativeBpm;
    return ClipTempoRuntimeState(
      clipId: clip.id,
      effectiveSpeed: speed,
      nativeBpm: nativeBpm,
      effectiveBpm: nativeBpm == null
          ? null
          : clip.effectiveBpmAt(globalMs, transportRate: _engine.clock.rate),
      pitchMode: clip.rateAutomation.pitchMode,
      pitchFallback: pitchFallback,
    );
  }

  double _playbackSpeedForGlobal(int globalMs) {
    final clip = _currentClip();
    if (clip == null) return 1;
    return (_engine.clock.rate * clip.playbackRateAt(globalMs))
        .clamp(minTempoAutomationRate, maxTempoAutomationRate)
        .toDouble();
  }

  Future<void> _onClipCompleted(ClipCompletionEvent event) async {
    final traversal = _eofTraversalRevision;
    await _enqueueCommand(() async {
      if (!_ownsCompletionTraversal(traversal, wasSkipped: event.wasSkipped)) {
        return;
      }
      await _handleClipCompleted(event);
    }, completion: true);
  }

  Future<void> _handleClipCompleted(ClipCompletionEvent event) async {
    if (_disposed || _queue.isEmpty) return;
    final clip = _clipForCompletion(event);
    if (clip == null || clip.timelineEndMs >= _engine.durationMs) return;
    if (event.wasSkipped ||
        (!_session.continuationAllowed && _loopMode != LoopMode.one)) {
      _syncCurrentIndexFromGlobal(_engine.positionMs);
      _publishPosition(_engine.positionMs);
      _publishQueueState(includeQueue: false);
      return;
    }
    final completedQueueItemId = clip.queueItemId;
    final completedIndex = completedQueueItemId == null
        ? null
        : _cueTimeline.cueForQueueItemId(completedQueueItemId)?.queueIndex;
    if (completedIndex == null ||
        completedIndex < 0 ||
        completedIndex >= _queue.length) {
      return;
    }

    _currentIndex = completedIndex;
    _processingState = ProcessingState.completed;
    _publishPosition(clip.timelineEndMs);
    _publishQueueState(includeQueue: false);

    if (_loopMode == LoopMode.one) {
      await _skipToIndex(completedIndex);
      await _engine.play();
      return;
    }

    final next = _nextQueueIndexAfter(completedIndex);
    if (next != null) {
      _currentIndex = next;
      _processingState = ProcessingState.ready;
      _publishPosition(_engine.positionMs);
      _publishQueueState(includeQueue: false);
    }
  }

  bool _isStoppedAtEof(TimelineModel model, TimelineClock clock) =>
      !_engine.usesNativeBackend &&
      identical(_engine.clock, clock) &&
      identical(_engine.model, model) &&
      identical(_engine.pool.model, model) &&
      !_engine.isPlaying &&
      !clock.isScrubbing &&
      model.durationMs > 0 &&
      _engine.positionMs == model.durationMs;

  _EofRenewalReplay? _captureEofRenewalReplay(PlaybackCue? cue) => cue == null
      ? null
      : (
          cue: cue,
          model: _engine.model,
          clock: _engine.clock,
          selectionRevision: _selectionRevision
        );

  bool _ownsEofRenewalSelection(_EofRenewalReplay earned) =>
      !_disposed &&
      identical(_eofRenewalReplay, earned) &&
      earned.selectionRevision == _selectionRevision &&
      (signedSourceBindingForItem(earned.cue.mediaItem)?.authScope.isCurrent ??
          true);

  bool _ownsEofRenewalReplay(_EofRenewalReplay earned) =>
      _ownsEofRenewalSelection(earned) &&
      identical(earned.cue, _currentCue()) &&
      _isStoppedAtEof(earned.model, earned.clock);

  _EofRenewalReplay? _reboundEofRenewalReplay(_EofRenewalReplay? earned) {
    final cue = _currentCue();
    final model = _engine.model;
    if (earned == null ||
        cue == null ||
        !_ownsEofRenewalSelection(earned) ||
        !_isStoppedAtEof(model, earned.clock) ||
        !_sameEofRenewalMapping(earned, cue, model)) {
      return null;
    }
    return (
      cue: cue,
      model: model,
      clock: earned.clock,
      selectionRevision: earned.selectionRevision,
    );
  }

  bool _sameEofRenewalMapping(
      _EofRenewalReplay earned, PlaybackCue next, TimelineModel nextModel) {
    if (earned.cue.queueIndex != next.queueIndex ||
        earned.cue.queueItemId != next.queueItemId ||
        earned.cue.cueId != next.cueId ||
        !identical(signedSourceBindingForItem(earned.cue.mediaItem),
            signedSourceBindingForItem(next.mediaItem)) ||
        earned.model.durationMs != nextModel.durationMs) {
      return false;
    }
    final before =
        earned.model.clips.firstWhere((clip) => clip.id == next.cueId);
    final after = nextModel.clips.firstWhere((clip) => clip.id == next.cueId);
    return before.placement == after.placement &&
        before.rateAutomation == after.rateAutomation &&
        after.timelineEndMs == nextModel.durationMs;
  }

  void _positionEofTraversal(int targetMs) {
    _restoredPausedPositionMs = null;
    _eofTraversalRevision++;
    // Explicit positioning retires both renewal placement and the ordinary
    // Play rewind, even if the listener picked the exact same endpoint.
    if (_eofRenewalReplay != null &&
        _processingState == ProcessingState.completed) {
      _processingState = ProcessingState.ready;
    }
    _eofRenewalReplay = null;
    // A clock tick may report completion after an explicit endpoint seek.
    // It does not prove playback traversed to the endpoint.
    _positionedAtEnd = targetMs >= _engine.durationMs;
  }

  // Legacy scrub starts immediately, outside the Queue command lane. Retire
  // the entire pending completion, not just its signed replay placement.
  // Current skipped events still project selection during a scrub preview.
  bool _ownsCompletionTraversal(int traversal, {bool wasSkipped = false}) =>
      _engine.usesNativeBackend ||
      (traversal == _eofTraversalRevision &&
          (wasSkipped || !_engine.clock.isScrubbing));

  Future<void> _onCompleted() async {
    final revision = _continuationRevision;
    final session = _session;
    final traversal = _eofTraversalRevision;
    final model = _engine.model;
    final clock = _engine.clock;
    final observedEof = !_positionedAtEnd && _isStoppedAtEof(model, clock);
    await _enqueueCommand(() async {
      if (_disposed ||
          revision != _continuationRevision ||
          !identical(session, _session) ||
          !_ownsCompletionTraversal(traversal)) {
        return;
      }
      await _handleCompleted(
          ordinaryNaturalEnd: observedEof && _isStoppedAtEof(model, clock));
    }, completion: true);
  }

  Future<void> _handleCompleted(
      {bool ordinaryNaturalEnd = false,
      MixClip? signedNaturalEnd,
      _EofRenewalReplay? splitReplay}) async {
    if (_loopMode == LoopMode.one && _currentIndex != null) {
      await _skipToIndex(_currentIndex!);
      await _engine.play();
      return;
    }
    if (_loopMode == LoopMode.all && _queue.isNotEmpty) {
      await _skipToIndex(_playOrder.isEmpty ? 0 : _playOrder.first);
      await _engine.play();
      return;
    }
    _continuationDisposition = ContinuationDisposition.completed;
    _processingState = ProcessingState.completed;
    _syncCurrentIndexFromGlobal(_engine.positionMs);
    final cue = _currentCue();
    final clip = _currentClip();
    final ordinaryTraversed =
        ordinaryNaturalEnd && clip?.timelineEndMs == _engine.durationMs;
    _eofRenewalReplay =
        ordinaryTraversed ? _captureEofRenewalReplay(cue) : splitReplay;
    _publishQueueState(includeQueue: false);
    // The queue is published as completed *before* the notification so a
    // listener that declines to continue leaves the historical silent-stop
    // behavior exactly as it was.
    if (_queue.isNotEmpty && !_queueExhaustedController.isClosed) {
      // Only the signed clock's confirmed natural-end event can supply this
      // evidence. Radio eligibility does not derive from replay placement.
      final signedTraversed = signedNaturalEnd != null &&
          identical(clip, signedNaturalEnd) &&
          signedNaturalEnd.timelineEndMs == _engine.durationMs &&
          _engine.positionMs == signedNaturalEnd.timelineEndMs;
      final endPosition = _engine.positionMs;
      final endingClips = _engine.model.clips
          .where((clip) => clip.timelineEndMs == endPosition)
          .map((clip) => clip.id)
          .toSet();
      final provisionalPosition = _session.clips.any((clip) =>
          clip.hasProvisionalGeometry &&
          (endingClips.isEmpty || endingClips.contains(clip.clipId)));
      final event = _QueueExhaustion(cue?.queueItemId, _selectionRevision,
          signedTraversed || ordinaryTraversed, provisionalPosition);
      _exhaustion = event;
      _queueExhaustedController.add(event);
    }
  }
}
