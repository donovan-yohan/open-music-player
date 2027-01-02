import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:audio_service/audio_service.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:rxdart/rxdart.dart';
import '../api/api_client.dart';
import '../api/catalog_api.dart';
import '../api/radio_recommendations.dart';
import '../api/recommendation_page.dart';
import '../../models/playback_payload.dart';
import '../cache/playback_cache_manager.dart';
import '../engine/click_audition_projection.dart';
import '../engine/click_auditioner.dart';
import '../engine/engine_audio_source_resolver.dart'
    show isAuthoredObjectRejection, requireMatchingAuthoredRendition;
import '../engine/macos_signed_queue_transport.dart';
import '../stems/prepared_stem_manifest.dart';
import '../engine/playback_engine.dart';
import '../engine/voice.dart' show JustAudioVoice;
import '../engine/voice_pool.dart'
    show AuthoredSeekRejection, CandidateLoadFailure, VoicePlayAlongCapture;
import '../storage/secure_storage.dart' show AuthSessionScope, SecureStorage;
import '../engine/native_playback_backend.dart';
import '../engine/tempo_automation.dart';
import '../engine/timeline_model.dart';
import '../../models/mix_plan.dart';
import '../../models/stem_edits.dart';
import '../../models/timeline_clip.dart';
import '../../models/track.dart' show QueueTrack;
import '../../models/track_analysis.dart';
import '../../models/trim_range.dart';
import '../models/settings_model.dart';
import 'audio_focus_playback.dart';
import 'queue_continuation.dart';
import 'library_deck_source.dart';
import 'local_audio_artifact_resolver.dart';
import 'playback_analysis_origin.dart';
import 'playback_media_item_source.dart';
import 'playback_queue_projection.dart';
import 'playback_session.dart';
import 'playback_context.dart';
import 'playback_source_resolver.dart';
import 'queue_timeline_controller.dart';
import 'queue_ordering.dart';
import 'queue_persistence.dart';
import 'signed_audio_url_service.dart';

export 'playback_analysis_origin.dart'
    show PlaybackAnalysisOrigin, PlaybackAnalysisUpdate;

part 'catalog_listening.dart';

class AudioPlaybackDefaults {
  const AudioPlaybackDefaults({this.defaultCrossfadeMs = 0});

  final int defaultCrossfadeMs;
}

/// An unforgeable capture from the selected, loaded ordinary playback source.
/// Compare lifetimes, not track IDs or revision strings, across async work.
final class ActivePlayAlongSource {
  const ActivePlayAlongSource._(this._playback, this._voice, this._current,
      this._queueLifetime, this._stopEpoch, this.queueItemId);

  final PlaybackState _playback;
  final VoicePlayAlongCapture _voice;
  final bool Function() _current;
  final int _queueLifetime;
  final int _stopEpoch;
  final String queueItemId;
  int get trackId => _voice.binding.trackId;
  String get sourceRevision => _voice.binding.sourceRevision;
  AuthSessionScope get authScope => _voice.binding.authScope;
  bool get isCurrent => _current() && _voice.isReady;
  int get readinessEpoch => _voice.readinessEpoch;
  Duration? get sourcePosition =>
      isCurrent ? _playback.snapshot.localPosition : null;

  bool sameLifetime(ActivePlayAlongSource other) =>
      identical(_playback, other._playback) &&
      identical(_voice.lifetime, other._voice.lifetime) &&
      _queueLifetime == other._queueLifetime &&
      _stopEpoch == other._stopEpoch;

  /// Shared display/dispatch bounds for source-timed cues in the ordinary
  /// Queue. A chart duration or a catalog duration is not decoder evidence.
  bool containsCuePosition(Duration position) {
    if (!isCurrent || position.isNegative) return false;
    final decodedMs = _voice.durationMs;
    return decodedMs != null &&
        position < Duration(milliseconds: decodedMs) &&
        position < _playback.snapshot.localDuration;
  }

  /// Explicit half-open source-time seek. True means admitted to existing
  /// transport; use the PlaybackSnapshot stream for accepted position.
  Future<bool> seek(Duration position, {bool Function()? stillCurrent}) =>
      _playback._seekPlayAlong(this, position, stillCurrent);
}

class PlaybackState extends ChangeNotifier implements AudioFocusPlayback {
  final QueueTimelineController _queueController;
  final MacosSignedQueueTransport? _signedQueueTransport;
  int _signedQueueRouteRevision = 0;
  final SecureStorage? _signedQueuePlayedAuth;
  _PlayedAccount? _playedAccount;
  final _signedQueuePlayedChanges = ValueNotifier<int>(0);
  AuthSessionScope? _playedAuthScope;
  bool _playedAwaitingSession = false;
  final SignedAudioUrlService _signedAudioUrlService;
  final PlaybackSourceResolver _sourceResolver;

  /// Local store for the resumable queue snapshot. Null disables persistence
  /// entirely (used in tests and on platforms without a store), keeping every
  /// save/restore a no-op.
  final QueuePersistenceStore? _persistence;

  /// A configured store must be restored before seeded queue-stream emissions
  /// are allowed to write. Otherwise a fresh controller can erase the durable
  /// snapshot before [restore] reads it.
  bool _persistenceReady;
  bool _persistenceDirty = false;

  /// The saved queue could not be brought back, or not yet. Until something
  /// else is queued, an empty player says nothing about it.
  bool _savedQueueWaits = false;
  bool _receivedInitialQueueEmission = false;
  bool _receivedInitialIndexEmission = false;
  bool _receivedInitialShuffleEmission = false;
  bool _receivedInitialLoopModeEmission = false;
  final Duration _persistenceDebounce;
  Timer? _persistenceTimer;

  List<StreamSubscription> _subscriptions = [];

  bool _isPlaying = false;
  ({String message, _OrdinaryResumeRefusal? resume})? _playbackFailure;
  _OrdinaryResumeRefusal? get _currentResumeRefusal {
    final refusal = _playbackFailure?.resume;
    return refusal?.selection == _queueController.publishedSelection
        ? refusal
        : null;
  }

  String? get _playbackError => _playbackFailure?.resume == null
      ? _playbackFailure?.message
      : _currentResumeRefusal?.error.message;
  set _playbackError(String? message) {
    _playbackFailure =
        message == null ? null : (message: message, resume: null);
  }

  final _ordinaryResumeRefusals = Expando<bool Function()>();
  bool _isResolvingSignedUrl = false;
  PlaybackContext? _playbackContext;
  RecommendationPage? _songPage;
  int? _originTrack;
  bool get isQueueRadioLoan => _catalog?.page != null;
  BorrowedMixPreviewQueue? get radioLoan =>
      isQueueRadioLoan ? _mixPreview?.queue : null;
  bool get allowsRadio => _queueController.session.continuationAllowed;

  CatalogApi? get _availableRadioSource {
    final api = _discoveryRadioSource;
    return api != null && api.isCurrent && _endOfQueueMode.radioSources != null
        ? api
        : null;
  }

  bool get canStartLibraryRadio => _availableRadioSource != null;

  RecommendationPage? get recommendations {
    final api = _availableRadioSource;
    if (api == null || !allowsRadio) return null;
    final bound = _catalog?.page ?? _playbackContext?.recommendations;
    if (bound != null) {
      if (!bound.current || !identical(api, bound.api)) return null;
      bound.restrict(_endOfQueueMode.radioSources!);
      return bound;
    }
    if (_mixPreview != null ||
        (_isResolvingSignedUrl && _originTrack == null)) {
      return null;
    }
    final id = _originTrack ?? int.tryParse(currentItem?.id ?? '');
    if (id == null || id <= 0) return null;
    if (!identical(_songPage?.api, api)) {
      _songPage = RecommendationPage.song(api, id,
          library: _playbackContext?.kind == PlaybackContextKind.library);
    }
    _songPage!.restrict(_endOfQueueMode.radioSources!);
    return _songPage;
  }

  /// Monotonic user intent token for direct playback replacement.
  ///
  /// Direct play resolves URLs asynchronously. If the user taps B while A is
  /// playing, A must stop immediately; and if the user then pauses/stops before
  /// B finishes resolving, that stale pending request must not auto-start B.
  int _playRequestGeneration = 0;
  int _transportCommandGeneration = 0;
  int _accountGeneration = 0;
  int _headphoneChoiceRevision = 0;
  SignedQueueHeadphoneOutput? _nextHeadphoneOutput;
  SignedQueueHeadphoneOutput? get nextHeadphoneOutput => _nextHeadphoneOutput;
  Future<void>? _accountRetirement;
  bool _accountPersistenceSuppressed = false;

  /// Native/queue teardown completion. Failure blocks account admission.
  Future<void> get accountRetirement => _accountRetirement ?? Future.value();

  /// Auth intent is not stop: revoke pending work synchronously, then retire
  /// metadata through the existing owner. Never save the empty reset against
  /// mutable token storage, or erase the retired account's resumable queue.
  Future<void> retireAccount() {
    _accountGeneration++;
    _sourceResolver.forgetReplacedTracks();
    _songPage = null;
    _originTrack = null;
    _resolvingQueueEdits = 0;
    _releaseCatalog();
    _nextHeadphoneOutput = null;
    _revokePlayedAccount();
    _playedAuthScope = null;
    _playedAwaitingSession = false;
    _accountPersistenceSuppressed = true;
    _persistenceTimer?.cancel();
    _persistenceTimer = null;
    _persistenceDirty = false;
    _mixPreview = null;
    _editedMixPreviewLoan = null;
    _cancelContinuation();
    _transportCommandGeneration++;
    _cancelPendingPlayRequests();
    _playbackContext = null;
    _playbackError = null;
    _recentTrackIds.clear();
    final previous = _accountRetirement;
    final generation = _accountGeneration;
    final retirement = () async {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {/* Retry teardown only. */}
      }
      if (signedQueueTransportInUse) await returnToLegacyQueueBackend();
      await _queueController.stop();
      await _queueController.engine.selectLegacyBackend();
      await _queueController.setQueue(const []);
      if (generation == _accountGeneration) {
        // Only the cleared Queue may join a new credential incarnation.
        _playedAwaitingSession = _signedQueuePlayedAuth != null;
        _playedAuthChanged();
        _playbackContext = null;
        // Retiring a held startup restore also completes its storage decision.
        _persistenceReady = true;
      }
    }();
    _accountRetirement = retirement;
    unawaited(retirement.then((_) {
      if (identical(_accountRetirement, retirement)) _accountRetirement = null;
    }, onError: (Object _, StackTrace __) {}));
    return retirement;
  }

  void _persistAdmittedQueue() {
    _accountPersistenceSuppressed = false;
    _persistQueue();
  }

  /// Shuffle samples the Library independently of ranked radio pages.
  final QueueContinuationSource? _continuationSource;
  final int _continuationBatchSize;
  EndOfQueueMode _endOfQueueMode = EndOfQueueMode.shuffleLibrary;
  QueueInsertMode _swipeQueueMode = QueueInsertMode.addToQueue;
  bool _preserveManualQueue = true;

  /// The listening queue a seam preview borrowed, or null when no preview is
  /// running. Held here — not in the sheet — because the queue it describes is
  /// this object's state.
  _MixPreviewLoan? _mixPreview;
  CatalogApi? _discoveryRadioSource;
  int _resolvingQueueEdits = 0;
  _CatalogBuffer? _catalog;
  _CatalogIntent? _catalogIntent;
  Object? _selectionAfterReturn;
  _CatalogBuffer? get _openingCatalog => _catalogIntent?.opening;
  // A superseded install can carry only its one-shot pause handback to Close.
  _MixPreviewLoan? _editedMixPreviewLoan;
  int? _mixPreviewCaptureRequest;

  /// Guards against a second continuation starting while one is still fetching
  /// or appending. The controller emits at most one exhaustion per completion,
  /// but the fetch is async and an appended batch can itself finish quickly.
  Object? _continuationAttempt;
  bool _disposed = false;
  final List<String> _recentTrackIds = [];
  final Duration _continuationTimeout;
  final Future<String?> Function()? _accountIdProvider;

  @override
  bool get isPlaying => _queueController.snapshot.playing;
  @override
  int get transportCommandGeneration => _transportCommandGeneration;
  Duration get position => _queueController.snapshot.localPosition;
  Duration get bufferedPosition => _queueController.bufferedPosition;
  Duration get duration => _queueController.snapshot.localDuration;
  MediaItem? get currentItem => _queueController.snapshot.currentMediaItem;
  List<MediaItem> get queue => _queueController.queue;
  int? get currentIndex => _queueController.currentIndex;
  bool get shuffleEnabled => _shuffleEnabled;
  LoopMode get loopMode => _queueController.loopMode;
  bool get _shuffleEnabled => _queueController.shuffleEnabled;
  bool get canSkipNext =>
      _drainingRadioEdits != null ||
      _hasRadioRequests ||
      (_catalog?.canSkip ?? (_queueController.canSkipNext || _canSkipToRadio));
  bool get _canSkipToRadio =>
      _endOfQueueMode == EndOfQueueMode.contextRadio &&
      _availableRadioSource != null &&
      _mixPreview == null &&
      _accountRetirement == null &&
      _catalogIntent == null &&
      !_isResolvingSignedUrl &&
      _resolvingQueueEdits == 0 &&
      _hasRadioTail &&
      _queueController.ordinaryRadioPlaying;

  String? _radioOwner(MediaItem? item) {
    final owner = item?.extras?['likedAccountId'];
    if (owner is! String ||
        owner.isEmpty ||
        item == null ||
        item.extras?['audioUnavailable'] == true ||
        item.extras?['preparedAudio'] == true ||
        (localArtifactPath(item) == null &&
            issuedRemoteUrlForItem(item) == null)) {
      return null;
    }
    return owner;
  }

  bool get _hasRadioTail {
    if (_radioOwner(currentItem) == null) return false;
    final page = _playbackContext?.recommendations ?? _songPage;
    if (page == null || page.sources != RadioSources.all) return true;
    return page.current && (page.rows?.isEmpty != true || page.depleted);
  }

  bool get canSkipPrevious => _queueController.canSkipPrevious;
  bool get hasPreviousInPlayOrder => _queueController.hasPreviousInPlayOrder;

  /// The queue index that plays after [queueIndex], or null at the end of the
  /// play order. Surfaces that want "the next track" must ask this rather than
  /// add one to a queue index, which is only the next track when shuffle is off.
  int? nextQueueIndexInPlayOrder(int queueIndex) =>
      _queueController.nextQueueIndexInPlayOrder(queueIndex);

  bool get hasTrack => currentItem != null;
  String? get playbackError => _playbackError;

  /// Only the exact refusal from the guarded ordinary renewal owns feedback.
  /// Its original exception still reaches callers that await transport.
  bool Function()? ordinaryResumeRefusalGuard(SignedAudioUrlException error) =>
      _ordinaryResumeRefusals[error];

  void _publishOrdinaryResumeRefusal(
      SignedAudioUrlException error, bool Function() current) {
    _playbackFailure = (
      message: error.message,
      resume: (
        error: error,
        selection: _queueController.publishedSelection,
      ),
    );
    _ordinaryResumeRefusals[error] =
        () => current() && identical(_currentResumeRefusal?.error, error);
    notifyListeners();
  }

  Never _refuseExpiredOrdinaryResume(int? trackId, bool Function() current) {
    final error = SignedAudioUrlException(
      code: 'PLAYBACK_URL_EXPIRED',
      message: 'The playback link expired. Try again to refresh it.',
      trackId: trackId,
    );
    _publishOrdinaryResumeRefusal(error, current);
    throw error;
  }

  bool get isResolvingSignedUrl => _isResolvingSignedUrl;

  /// Projects [DjPlaybackSignal] from a snapshot the caller already holds.
  ///
  /// Pure and cheap: two cue lookups and the queue length. The next cue comes
  /// from [nextQueueIndexInPlayOrder], so it is the track that will actually
  /// play under shuffle rather than the next queue slot.
  DjPlaybackSignal djPlaybackSignalFor(PlaybackSnapshot snapshot) {
    final currentIndex = snapshot.currentQueueIndex;
    final currentCue = currentCueFor(snapshot);
    final nextCue = currentIndex == null
        ? null
        : cueForQueueIndex(
            snapshot,
            nextQueueIndexInPlayOrder(currentIndex),
          );
    return DjPlaybackSignal(
      currentCueId: currentCue?.cueId,
      nextCueId: nextCue?.cueId,
      queueItemCount: queue.length,
    );
  }

  /// The playing track as a queue row, or null when nothing is loaded.
  QueueTrack? currentPlaybackTrack() => currentTrackFor(snapshot);

  /// The queue row that plays after the current one in **play order**, or null
  /// at the end of the play order.
  QueueTrack? nextPlaybackTrack() {
    final request = radioLoan?.requests.firstOrNull;
    if (request != null) {
      return playbackTrackForMediaItem(request.item,
          queueItemId: request.queueItemId);
    }
    final current = snapshot.currentQueueIndex;
    if (current == null) return null;
    return queueTrackForQueueIndex(
      snapshot,
      nextQueueIndexInPlayOrder(current),
    );
  }

  /// The numeric backend track id at the tail of the playback queue, or null.
  int? playbackQueueTailTrackId() => queueTailTrackId(queue);

  /// Where the current listening queue was launched from (album, playlist, ...),
  /// or null when the queue was started without a context. Drives the
  /// "Playing from <label>" attribution in the mini/full player.
  PlaybackContext? get playbackContext => _playbackContext;

  /// Raw playback streams, exposed so the play-event recorder can observe
  /// position/track-change/completion without reaching into the mix engine
  /// directly. These synthesize the previous just_audio stream contract from
  /// the engine-backed queue timeline.
  Stream<Duration> get positionStream => _queueController.positionStream;
  Stream<MediaItem?> get currentMediaItemStream =>
      _queueController.currentMediaItemStream;
  Stream<PlayerState> get playerStateStream =>
      _queueController.playerStateStream;
  ValueStream<PlaybackSnapshot> get snapshotStream =>
      _queueController.snapshotStream;

  /// The selected renderer can buffer while the canonical queue snapshot's
  /// processing state stays ready. Observe its qualified source separately.
  Stream<void> get playAlongVoiceChanges =>
      _queueController.engine.pool.voiceStatusStream
          .where((_) => !_disposed)
          .map<void>((_) {});

  /// Shuffle/repeat are queue-mode facts rather than snapshot facts, so OS
  /// media-session surfaces observe them separately from [snapshotStream].
  Stream<bool> get shuffleEnabledStream =>
      _queueController.shuffleEnabledStream;
  Stream<LoopMode> get loopModeStream => _queueController.loopModeStream;
  PlaybackSnapshot get snapshot => _queueController.snapshot;

  /// Monotonic canonical incarnation, including reloads of the same saved ID.
  int get sessionGeneration => _queueController.sessionGeneration;

  int _playAlongStopEpoch = 0;
  int _playAlongCueIntent = 0;
  int? _playAlongStopping;

  /// Synchronizes no audio and performs no IO. This does not renew a URL or
  /// look up a Library track; it intersects the canonical cue with its exact
  /// remote descriptor and the VoicePool's acknowledged assignment.
  ActivePlayAlongSource? capturePlayAlongSource() {
    final engine = _queueController.engine;
    final selected = snapshot;
    final cue = currentCueFor(selected);
    final item = selected.currentMediaItem;
    if (cue == null ||
        item == null ||
        !identical(item, cue.mediaItem) ||
        selected.currentCueId != cue.cueId ||
        !_playAlongSelectionAvailable(selected)) {
      return null;
    }
    final binding = signedSourceBindingForItem(item);
    if (binding == null ||
        !binding.authScope.isCurrent ||
        binding.uri != cue.audioUri) {
      return null;
    }
    final voice =
        engine.pool.capturePlayAlongVoice(cue.cueId, cue.queueItemId, binding);
    if (voice == null) return null;
    final queueLifetime = _queueController.playAlongQueueLifetime;
    final account = _accountGeneration;
    final stopEpoch = _playAlongStopEpoch;

    final cueId = cue.cueId;
    bool current() {
      final live = snapshot;
      final liveItem = live.currentMediaItem;
      // Snapshot publishes the item and cue together. Voice ownership also
      // checks the queue occurrence; no per-position lookup across the queue.
      return _isCurrentAccount(account) &&
          binding.authScope.isCurrent &&
          stopEpoch == _playAlongStopEpoch &&
          queueLifetime == _queueController.playAlongQueueLifetime &&
          _playAlongSelectionAvailable(live) &&
          live.currentCueId == cueId &&
          liveItem != null &&
          identical(signedSourceBindingForItem(liveItem), binding) &&
          voice.isCurrent;
    }

    if (!current()) return null;
    return ActivePlayAlongSource._(
        this, voice, current, queueLifetime, stopEpoch, cue.queueItemId);
  }

  bool get signedQueueTransportAvailable => _signedQueueTransport != null;
  void vetoSignedStraightPlay() => _signedQueueTransport?.vetoStraightPlay();
  Future<SignedStraightPlaySettlement?> settleSignedStraightPlay() async =>
      _signedQueueTransport?.settleStraightPlay();
  MacosSignedQueueDeckA? get signedStraightPrimary =>
      _signedQueueTransport?.straightPrimary;
  MacosSignedQueueDeckB? get signedStraightPeer =>
      _signedQueueTransport?.straightPeer;
  bool get signedStraightToneDiscoveryIdle =>
      _signedQueueTransport?.straightToneDiscoveryIdle == true;
  bool? get signedStraightOriginalAPlaying =>
      _signedQueueTransport?.straightOriginalAPlaying;
  bool get signedQueueTransportInUse =>
      _signedQueueTransport?.hasCustody == true;
  bool Function() captureUnparkedSignedLease() =>
      _queueController.engine.captureUnparkedSignedLease();
  bool get signedQueueDeckHostReady =>
      _queueController.engine.acceptsSignedQueueInput;

  DesktopDjSourceSnapshot? signedQueueWaveformSource(
    DesktopDjSlot slot,
    PlaybackCue? cue, {
    required MacosSignedQueueDeckA? primary,
    required MacosSignedQueueDeckB? peer,
  }) =>
      !signedQueueDeckHostReady
          ? null
          : _signedQueueTransport?.acceptedWaveformSource(
              slot,
              occurrenceId: cue?.cueId,
              queueItemId: cue?.queueItemId,
              primary: primary,
              peer: peer,
            );

  Future<DesktopDjDeckRead?> readDesktopDjDeck(
          DesktopDjSourceSnapshot source) async =>
      await _signedQueueTransport?.readDesktopDjDeck(source);

  bool get supportsDesktopDjPeaks =>
      _signedQueueTransport?.supportsDesktopDjPeaks == true;

  Future<({DesktopDjPcmPeaks? peaks, bool pending})> readDesktopDjPeaks(
          DesktopDjSourceSnapshot source) async =>
      await _signedQueueTransport?.readDesktopDjPeaks(source) ??
      (peaks: null, pending: false);

  Future<DesktopDjTempoResult> setDesktopDjTempo(
          DesktopDjSourceKey key, double speed,
          {int? expectedTempoSequence}) async =>
      await _signedQueueTransport?.setDesktopDjTempo(key, speed,
          expectedTempoSequence: expectedTempoSequence) ??
      DesktopDjTempoResult.refused;
  SignedQueueStemControls? captureSignedQueueEstimatedStems(
          Map<DesktopDjSlot, MeasuredStemPublication> publications,
          ApiClient api,
          Map<DesktopDjSlot, DesktopDjSourceSnapshot> sources,
          bool Function() visitCurrent) =>
      !signedQueueDeckHostReady
          ? null
          : _signedQueueTransport?.captureEstimatedStems(
              publications, api, sources, visitCurrent);

  /// In-memory input to an account-owned DJ setlist, not listening history.
  /// A replacement Queue does not retire the authenticated account's credits.
  Set<SignedQueuePlayedOccurrence> get signedQueuePlayedOccurrences {
    final owner = _currentPlayedAccount;
    return owner == null ? const {} : Set.unmodifiable(owner.occurrences);
  }

  _PlayedAccount? get _currentPlayedAccount {
    final owner = _playedAccount;
    return owner != null && _ownsPlayedAccount(owner) ? owner : null;
  }

  /// Credit publication and retirement, independent of position ticks. The
  /// current metadata still follows the ordinary Queue snapshot notifications.
  Listenable get signedQueuePlayedChanges => _signedQueuePlayedChanges;

  /// Read during rendering; a previously returned value cannot be revoked.
  /// Join by occurrence in the installed Queue, not by title, track or slot.
  /// Physical Queue order is a stable presentation order, not play chronology.
  ({int incarnation, List<PlaybackCue> cues})? get signedQueuePlayedRows {
    final owner = _currentPlayedAccount;
    if (owner == null || owner.occurrences.isEmpty) return null;
    final incarnation = _queueController.queueIncarnation;
    final cues = snapshot.cues
        .where((cue) => owner.occurrences.contains((
              queueIncarnation: incarnation,
              queueItemId: cue.queueItemId,
            )))
        .toList()
      ..sort((a, b) => a.queueIndex.compareTo(b.queueIndex));
    return (incarnation: incarnation, cues: cues);
  }

  bool _ownsPlayedAccount(_PlayedAccount owner) =>
      identical(owner, _playedAccount) &&
      _signedQueuePlayedAuth?.acceptedPlayedAccountIdFor(owner.scope) ==
          owner.accountId &&
      _isCurrentAccount(owner.playbackAccount);

  void _revokePlayedAccount() {
    final owner = _playedAccount;
    _playedAccount = null;
    final hadCredit = owner?.occurrences.isNotEmpty == true;
    owner?.occurrences.clear();
    if (!_disposed && hadCredit) _signedQueuePlayedChanges.value++;
  }

  void _playedProjectionInvalidated() {
    if (_playedAccount != null && _currentPlayedAccount == null) {
      _revokePlayedAccount();
    }
  }

  void _playedAuthChanged() {
    if (_disposed) return;
    if (_playedAccount?.scope.isCurrent == false) _revokePlayedAccount();
    // A credential-only retirement revokes immediately, but cannot rebind
    // the incumbent Queue on its own. A cleared playback account can rearm.
    if (!_playedAwaitingSession) return;
    final scope = _signedQueuePlayedAuth?.captureSession();
    if (scope?.isCurrent == true) {
      _playedAuthScope = scope;
      _playedAwaitingSession = false;
    }
  }

  SignedQueuePlayedLoad? _capturePlayedLoad(PlaybackCue cue,
      AuthSessionScope scope, int account, bool Function() current) {
    final occurrence = (
      queueIncarnation: _queueController.queueIncarnation,
      queueItemId: cue.queueItemId
    );
    if (!current() ||
        !_isCurrentAccount(account) ||
        occurrence.queueIncarnation != _queueController.queueIncarnation) {
      return null;
    }
    final accountId = _signedQueuePlayedAuth?.acceptedPlayedAccountIdFor(scope);
    if (accountId == null) return null;
    final owner = _playedAccount;
    final captured = owner != null && _ownsPlayedAccount(owner)
        ? owner
        : _playedAccount = _PlayedAccount(accountId, account, scope);
    return SignedQueuePlayedLoad(
        account: captured,
        occurrence: occurrence,
        isCurrent: () => _ownsPlayedAccount(captured),
        publish: (played) {
          // The publication fence is intentionally independent of route, deck and
          // Queue generation after assignment. Account/session retirement is not.
          if (_ownsPlayedAccount(captured) &&
              captured.occurrences.add(played) &&
              played.queueIncarnation == _queueController.queueIncarnation) {
            _signedQueuePlayedChanges.value++;
          }
        });
  }

  /// Explicit DJ entry only. Mounting Queue or listening never opens this
  /// output. Play Along retains its ordinary voice and analysis ownership.
  Future<bool> activateSignedQueueTransport(bool Function() viewCurrent,
      {bool straightPlay = true,
      bool Function()? naturalReturnViewCurrent}) async {
    final transport = _signedQueueTransport;
    if (transport == null || _mixPreview != null || _isResolvingSignedUrl) {
      return false;
    }
    final account = _accountGeneration;
    final authScope = _playedAuthScope;
    final intent = _transportCommandGeneration;
    final play = _playRequestGeneration;
    final initial = currentCueFor(snapshot);
    final cold =
        initial == null ? null : coldQueueMp3GrantFor(initial.mediaItem);
    final coldAdmission = cold == null
        ? null
        : transport.captureColdQueueAdmission(initial!.mediaItem);
    bool owner() => _isCurrentAccount(account) && viewCurrent();
    // Accepted bytes belong to the issuer session, not the original URL's TTL.
    // Acquisition and a fresh ordinary read keep their own expiry fences.
    bool signerCurrent() =>
        cold == null || isCachedMp3IssuingSessionCurrent(cold);
    bool currentIntent() =>
        owner() &&
        intent == _transportCommandGeneration &&
        play == _playRequestGeneration &&
        _mixPreview == null &&
        !_isResolvingSignedUrl;
    // Capture current intent at the tagged crossing, not at the initial open.
    SignedQueueEndIntent captureEndIntent() {
      final command = _transportCommandGeneration;
      final play = _playRequestGeneration, route = _signedQueueRouteRevision;
      bool current() =>
          _isCurrentAccount(account) &&
          signerCurrent() &&
          (naturalReturnViewCurrent ?? viewCurrent)() &&
          command == _transportCommandGeneration &&
          play == _playRequestGeneration &&
          route == _signedQueueRouteRevision &&
          _mixPreview == null &&
          !_isResolvingSignedUrl;
      return (
        current: current,
        selected: _queueController.captureSignedEndSelection()
      );
    }

    SignedStraightQueueCandidate? next(MixClip incumbent) {
      final target = _queueController.signedStraightSuccessor(incumbent);
      if (target == null) return null;
      final cue = snapshot.cues
          .where((cue) =>
              cue.cueId == target.id && cue.queueItemId == target.queueItemId)
          .singleOrNull;
      if (cue == null) return null;
      final capture = _captureSignedQueueCue(cue, owner);
      bool current() => capture() && signedQueueDeckHostReady;
      return (
        clip: target,
        item: cue.mediaItem,
        current: current,
        played: authScope == null
            ? null
            : _capturePlayedLoad(cue, authScope, account, current)
      );
    }

    int? openingChoice;
    final opened = await _queueController.trySelectSignedQueueBackend(
      ownerCurrent: () => owner() && signerCurrent(),
      transportCurrent: () => currentIntent() && signerCurrent(),
      prepare: (clip, current) async {
        final cue = currentCueFor(snapshot);
        if (cue == null ||
            cue.cueId != clip.id ||
            cue.queueItemId != clip.queueItemId ||
            !identical(coldQueueMp3GrantFor(cue.mediaItem), cold) ||
            cold != null && !identical(cue.mediaItem, initial?.mediaItem)) {
          return null;
        }
        final valid = _captureSignedQueueCue(cue, owner);
        bool loadCurrent() =>
            current() && valid() && (coldAdmission?.call() ?? true);
        final played = authScope == null
            ? null
            : _capturePlayedLoad(cue, authScope, account, loadCurrent);
        if (!loadCurrent() || transport.hasCustody) return null;
        final output = _nextHeadphoneOutput;
        openingChoice = _headphoneChoiceRevision;
        return transport.prepare(clip, cue.mediaItem, loadCurrent,
            headphoneOutput: output,
            captureEndIntent: captureEndIntent,
            measureFullSource: _queueController.allowsMeasuredQueueExtent,
            played: played,
            straight: straightPlay
                ? (
                    owner: () => owner() && signerCurrent(),
                    current: () => currentIntent() && signerCurrent(),
                    next: next,
                    advance: _queueController.advanceSignedStraightPlay,
                    exhaust: _queueController.finishSignedStraightPlay,
                    assignmentsChanged: () {
                      if (!_disposed) notifyListeners();
                    },
                  )
                : null);
      },
    );
    if (opened &&
        _isCurrentAccount(account) &&
        openingChoice == _headphoneChoiceRevision &&
        _nextHeadphoneOutput != null) {
      _nextHeadphoneOutput = null;
      notifyListeners();
    }
    return opened;
  }

  /// Called with the clicked occurrence, never by track ID or selection index.
  Future<MacosSignedQueueDeckA?> loadSignedQueuePrimary(String queueItemId,
      {required bool Function() routeCurrent,
      required bool Function() selectionCurrent,
      SignedQueueTrackPickHost? host,
      MacosSignedQueueDeckB? playingPeer}) async {
    if (!routeCurrent() || !selectionCurrent()) return null;
    vetoSignedStraightPlay();
    final transport = _signedQueueTransport;
    final selected = snapshot.cues
        .where((cue) => cue.queueItemId == queueItemId)
        .singleOrNull;
    final clip = _queueController.engine.model.clips
        .where((clip) =>
            clip.queueItemId == queueItemId && clip.id == selected?.cueId)
        .singleOrNull;
    if (transport == null ||
        !signedQueueDeckHostReady ||
        selected == null ||
        clip == null) {
      return Future.value(null);
    }
    final current = _captureSignedQueueCue(selected, routeCurrent);
    bool owner() => signedQueueDeckHostReady && current();
    final scope = _playedAuthScope;
    final played = scope == null
        ? null
        : _capturePlayedLoad(selected, scope, _accountGeneration,
            () => owner() && selectionCurrent());
    final companion = playingPeer == null ? null : _signedPeerCue(playingPeer);
    if (playingPeer?.hasQueueOrigin == true && companion == null) return null;
    final peerCurrent = companion == null
        ? null
        : _captureSignedQueueCue(companion, routeCurrent);
    return transport.loadPrimary(clip, selected.mediaItem,
        ownerCurrent: owner,
        selectionCurrent: () =>
            selectionCurrent() && (peerCurrent?.call() ?? true),
        host: host,
        playingPeer: playingPeer,
        played: played);
  }

  /// Load only the clicked, byte-qualified Queue occurrence into B. This never
  /// asks the ordinary Queue to select it, and never changes A's Play intent.
  Future<MacosSignedQueueDeckB?> loadSignedQueuePeer(String queueItemId,
      {required bool Function() routeCurrent,
      required bool Function() selectionCurrent,
      SignedQueueTrackPickHost? host}) async {
    final transport = _signedQueueTransport;
    final selected = snapshot.cues
        .where((cue) => cue.queueItemId == queueItemId)
        .singleOrNull;
    final model = _queueController.engine.model;
    final clip = model.clips
        .where((clip) =>
            clip.queueItemId == queueItemId && clip.id == selected?.cueId)
        .singleOrNull;
    if (transport == null ||
        !signedQueueDeckHostReady ||
        selected == null ||
        clip == null ||
        !model.isStraightListeningQueue) {
      return Future.value(null);
    }
    final current = _captureSignedQueueCue(selected, routeCurrent);
    bool owner() => signedQueueDeckHostReady && current();
    final scope = _playedAuthScope;
    final played = scope == null
        ? null
        : _capturePlayedLoad(selected, scope, _accountGeneration,
            () => owner() && selectionCurrent());
    return transport.loadPeer(clip, selected.mediaItem,
        ownerCurrent: owner,
        selectionCurrent: selectionCurrent,
        host: host,
        played: played);
  }

  SignedQueueTrackPickHost? captureSignedQueueTrackPickHost(
          {MacosSignedQueueDeckB? outgoing}) =>
      signedQueueDeckHostReady &&
              _queueController.engine.model.isStraightListeningQueue
          ? _signedQueueTransport!.captureTrackPickHost(outgoing: outgoing)
          : null;

  Future<MacosSignedQueueDeckB?> loadSignedLibraryPeer(
      LibraryDeckSource selected, SignedQueueTrackPickHost host,
      {required bool Function() routeCurrent}) async {
    final transport = _signedQueueTransport;
    if (transport == null ||
        !signedQueueDeckHostReady ||
        !_queueController.engine.model.isStraightListeningQueue) {
      return null;
    }
    return transport.loadLibraryPeer(selected, host,
        ownerCurrent: _captureSignedLibraryOwner(selected, routeCurrent));
  }

  Future<MacosSignedQueueDeckA?> loadSignedLibraryPrimary(
      LibraryDeckSource selected, SignedQueueTrackPickHost host,
      {required bool Function() routeCurrent,
      required bool Function() selectionCurrent,
      MacosSignedQueueDeckB? playingPeer}) async {
    final transport = _signedQueueTransport;
    if (transport == null ||
        !signedQueueDeckHostReady ||
        !_queueController.engine.model.isStraightListeningQueue) {
      return null;
    }
    final companion = playingPeer == null ? null : _signedPeerCue(playingPeer);
    if (playingPeer?.hasQueueOrigin == true && companion == null) return null;
    final peerCurrent = companion == null
        ? null
        : _captureSignedQueueCue(companion, routeCurrent);
    return transport.loadLibraryPrimary(selected, host,
        ownerCurrent: _captureSignedLibraryOwner(selected, routeCurrent),
        selectionCurrent: () =>
            selectionCurrent() && (peerCurrent?.call() ?? true),
        playingPeer: playingPeer);
  }

  bool Function() _captureSignedLibraryOwner(
      LibraryDeckSource selected, bool Function() routeCurrent) {
    final account = _accountGeneration;
    final route = _signedQueueRouteRevision;
    final session = sessionGeneration;
    return () =>
        signedQueueDeckHostReady &&
        _isCurrentAccount(account) &&
        route == _signedQueueRouteRevision &&
        session == sessionGeneration &&
        routeCurrent() &&
        selected.ownerCurrent();
  }

  Future<SignedQueueHeadphoneChoices?> headphoneChoices(
      bool Function() view) async {
    final transport = _signedQueueTransport, account = _accountGeneration;
    bool current() => _isCurrentAccount(account) && view();
    if (transport == null || !current()) return null;
    final outputs = await transport.headphoneOutputs();
    if (!current()) return null;
    return (
      outputs: outputs,
      choose: (output) {
        if (!current() || (output != null && !outputs.contains(output))) return;
        ++_headphoneChoiceRevision;
        _nextHeadphoneOutput = output;
        notifyListeners();
      }
    );
  }

  MacosSignedQueuePfl? capturePfl(
      DesktopDjSlot slot,
      MacosSignedQueueDeckA? primary,
      MacosSignedQueueDeckB? peer,
      bool Function() view) {
    final transport = _signedQueueTransport;
    if (transport == null) return null;
    final owner =
        _captureSignedQueueMixerDeck(transport, primary, peer, slot, view);
    return owner == null
        ? null
        : transport.capturePfl(slot, primary, peer, owner);
  }

  bool get supportsSignedQueueFLX4 =>
      _signedQueueTransport?.supportsFLX4 == true;

  Future<SignedQueueFLX4Intent?> pollSignedQueueFLX4(int visit,
          MacosSignedQueueDeckA? primary, MacosSignedQueueDeckB? peer,
          {bool Function(double)? onCrossfader,
          SignedQueueBrowseOffer? browser}) async =>
      await _signedQueueTransport?.pollFLX4(visit, primary, peer,
          onCrossfader: onCrossfader, browser: browser);

  MacosSignedQueueHotCues? captureSignedQueueHotCues(
          DesktopDjSlot slot,
          MacosSignedQueueDeckA? primary,
          MacosSignedQueueDeckB? peer,
          bool Function() stillCurrent,
          bool Function() acceptsInput) =>
      _signedQueueTransport?.captureHotCues(
          slot, primary, peer, stillCurrent, acceptsInput);

  Future<bool> setSignedQueuePrimaryPlaying(
      MacosSignedQueueDeckA? primary, bool playing,
      {required bool Function() routeCurrent,
      SignedQueueFLX4Command? flx4Intent}) async {
    vetoSignedStraightPlay();
    final transport = _signedQueueTransport;
    if (transport == null || !signedQueueDeckHostReady) return false;
    if (primary?.hasQueueOrigin == false) {
      // This exact ticket carries its own account and route owner.
      return transport.setPrimaryPlaying(
          primary, playing, () => signedQueueDeckHostReady && routeCurrent(),
          flx4Intent: flx4Intent);
    }
    final target = _signedPrimaryCue(transport);
    if (target == null) return false;
    final owner = _captureSignedQueueCue(target, routeCurrent);
    return transport.setPrimaryPlaying(
        primary, playing, () => signedQueueDeckHostReady && owner(),
        flx4Intent: flx4Intent);
  }

  bool get supportsSignedQueueMixIn =>
      _signedQueueTransport?.supportsMixIn == true;

  Future<SignedQueueMixerOutcome> startSignedQueueMixIn(
      MacosSignedQueueDeckA? primary,
      MacosSignedQueueDeckB peer,
      bool left,
      bool Function() routeCurrent) async {
    final transport = _signedQueueTransport;
    if (transport == null) return SignedQueueMixerOutcome.refused;
    final a = _captureSignedQueueMixerDeck(
        transport, primary, peer, DesktopDjSlot.a, routeCurrent);
    final b = _captureSignedQueueMixerDeck(
        transport, primary, peer, DesktopDjSlot.b, routeCurrent);
    if (a == null || b == null) return SignedQueueMixerOutcome.refused;
    return transport.startMixIn(primary, peer, left, () => a() && b());
  }

  bool Function()? captureSignedQueuePairMixerOwner(
          MacosSignedQueueDeckA? primary, MacosSignedQueueDeckB peer) =>
      _signedQueueTransport?.capturePairMixerOwner(primary, peer);

  Future<bool> setSignedQueueCrossfader(
      MacosSignedQueueDeckA? primary, MacosSignedQueueDeckB peer, double value,
      {required bool Function() routeCurrent,
      SignedQueueFLX4Command? flx4Intent}) async {
    final outcome = await setSignedQueuePairMix(primary, peer, value,
        routeCurrent: routeCurrent, flx4Intent: flx4Intent);
    if (flx4Intent != null && outcome == SignedQueueMixerOutcome.refused) {
      throw const SignedQueueFLX4Unadmitted();
    }
    return outcome == SignedQueueMixerOutcome.applied;
  }

  Future<SignedQueueMixerOutcome> setSignedQueuePairMix(
      MacosSignedQueueDeckA? primary, MacosSignedQueueDeckB peer, double value,
      {required bool Function() routeCurrent,
      bool Function()? canSubmit,
      bool entrance = false,
      SignedQueueFLX4Command? flx4Intent}) async {
    vetoSignedStraightPlay();
    final transport = _signedQueueTransport;
    if (transport == null || !signedQueueDeckHostReady) {
      return SignedQueueMixerOutcome.refused;
    }
    final a = _captureSignedQueueMixerDeck(
        transport, primary, peer, DesktopDjSlot.a, routeCurrent);
    final b = _captureSignedQueueMixerDeck(
        transport, primary, peer, DesktopDjSlot.b, routeCurrent);
    if (a == null || b == null) return SignedQueueMixerOutcome.refused;
    return transport.setCrossfader(primary, peer, value, () => a() && b(),
        canSubmit: canSubmit, entrance: entrance, flx4Intent: flx4Intent);
  }

  bool signedQueueHasTone(DesktopDjSlot slot, SignedQueueToneControl control) =>
      signedQueueDeckHostReady &&
      _signedQueueTransport?.hasTone(slot, control) == true;

  Future<void> discoverSignedQueueTone(DesktopDjSlot slot,
      MacosSignedQueueDeckA? primary, MacosSignedQueueDeckB? peer,
      {required bool Function() routeCurrent}) async {
    final transport = _signedQueueTransport;
    if (transport == null) return;
    final owner = _captureSignedQueueMixerDeck(
        transport, primary, peer, slot, routeCurrent);
    if (owner == null) return;
    await transport.discoverTone(slot, primary, peer, owner);
  }

  Future<SignedQueueMixerOutcome> setSignedQueueTone(
      DesktopDjSlot slot,
      SignedQueueToneControl control,
      double value,
      MacosSignedQueueDeckA? primary,
      MacosSignedQueueDeckB? peer,
      {required bool Function() routeCurrent,
      bool Function()? canSubmit,
      SignedQueueFLX4Command? flx4Intent}) async {
    final transport = _signedQueueTransport;
    if (transport == null) return SignedQueueMixerOutcome.refused;
    final owner = _captureSignedQueueMixerDeck(
        transport, primary, peer, slot, routeCurrent);
    if (owner == null) return SignedQueueMixerOutcome.refused;
    return transport.setTone(slot, control, value, primary, peer, owner,
        canSubmit: canSubmit, flx4Intent: flx4Intent);
  }

  bool Function()? _captureSignedQueueMixerDeck(
      MacosSignedQueueTransport transport,
      MacosSignedQueueDeckA? primary,
      MacosSignedQueueDeckB? peer,
      DesktopDjSlot slot,
      bool Function() routeCurrent) {
    if (!signedQueueDeckHostReady) return null;
    final target = slot == DesktopDjSlot.a
        ? _signedPrimaryCue(transport)
        : peer != null
            ? _signedPeerCue(peer)
            : null;
    if (target != null) {
      final current = _captureSignedQueueCue(target, routeCurrent);
      return () => signedQueueDeckHostReady && current();
    }
    final left = slot == DesktopDjSlot.a;
    if ((left ? primary?.hasQueueOrigin : peer?.hasQueueOrigin) != false) {
      return null;
    }
    // Library tickets authorize mixing their own exact assignment, not
    // Continue or any synthetic Queue occurrence.
    final account = _accountGeneration;
    final route = _signedQueueRouteRevision;
    final generation = sessionGeneration;
    return () =>
        signedQueueDeckHostReady &&
        _isCurrentAccount(account) &&
        route == _signedQueueRouteRevision &&
        generation == sessionGeneration &&
        routeCurrent() &&
        (left ? primary!.isCurrent : peer!.isCurrent);
  }

  PlaybackCue? _signedPrimaryCue(MacosSignedQueueTransport? transport) =>
      snapshot.cues
          .where((cue) => cue.cueId == transport?.primaryOccurrenceId)
          .singleOrNull;

  PlaybackCue? _signedPeerCue(MacosSignedQueueDeckB peer) => snapshot.cues
      .where((cue) =>
          cue.queueItemId == peer.queueItemId && cue.cueId == peer.occurrenceId)
      .singleOrNull;

  bool Function() _captureSignedQueueCue(
      PlaybackCue selected, bool Function() routeCurrent) {
    final account = _accountGeneration;
    final generation = sessionGeneration;
    final route = _signedQueueRouteRevision;
    final extras =
        Map<String, dynamic>.of(selected.mediaItem.extras ?? const {});
    final cold = issuedColdQueueMp3Source(selected.mediaItem);
    var retired = false;
    return () {
      if (retired) return false;
      final live = snapshot.cues
          .where((cue) =>
              cue.queueItemId == selected.queueItemId &&
              cue.cueId == selected.cueId)
          .singleOrNull;
      retired = !_isCurrentAccount(account) ||
          cold != null && !isCachedMp3IssuingSessionCurrent(cold) ||
          route != _signedQueueRouteRevision ||
          !routeCurrent() ||
          generation != sessionGeneration ||
          _mixPreview != null ||
          _isResolvingSignedUrl ||
          !identical(live?.mediaItem, selected.mediaItem) ||
          !mapEquals(live?.mediaItem.extras ?? const {}, extras);
      return !retired;
    };
  }

  Future<bool> continueQueueFromDj(MacosSignedQueueDeckA? primary,
      {MacosSignedQueueDeckB? peer,
      required bool Function() routeCurrent}) async {
    vetoSignedStraightPlay();
    final transport = _signedQueueTransport;
    if (transport == null ||
        !signedQueueDeckHostReady ||
        !routeCurrent() ||
        primary?.hasQueueOrigin == false ||
        peer?.hasQueueOrigin == false) {
      return false;
    }
    final target = peer != null
        ? _signedPrimaryCue(transport)
        : primary == null
            ? currentCueFor(snapshot)
            : snapshot.cues
                .where((cue) =>
                    cue.queueItemId == primary.queueItemId &&
                    cue.cueId == primary.occurrenceId)
                .singleOrNull;
    final companion = peer == null ? null : _signedPeerCue(peer);
    if (target == null || (peer != null && companion == null)) return false;
    final primaryOwner = _captureSignedQueueCue(target, routeCurrent);
    final peerOwner = companion == null
        ? null
        : _captureSignedQueueCue(companion, routeCurrent);
    bool owner() => primaryOwner() && (peerOwner?.call() ?? true);
    final intent = _transportCommandGeneration;
    final play = _playRequestGeneration;
    final account = _accountGeneration;
    final route = _signedQueueRouteRevision;
    final coldSources = {
      for (final cue in [target, if (companion != null) companion])
        if (issuedColdQueueMp3Source(cue.mediaItem) case final descriptor?)
          cue.queueItemId: descriptor,
    };
    final cachedSources = {
      for (final cue in [target, if (companion != null) companion])
        if (issuedCachedQueueMp3Source(cue.mediaItem) case final grant?)
          cue.queueItemId: grant,
    };
    // The capture lives through the source install; its old item identity
    // intentionally does not. Only the exact install transfers this intent.
    int? claimed;
    bool intentCurrent() =>
        _isCurrentAccount(account) &&
        route == _signedQueueRouteRevision &&
        routeCurrent() &&
        (claimed ?? intent) == _transportCommandGeneration &&
        play == _playRequestGeneration &&
        coldSources.values.every(isCachedMp3IssuingSessionCurrent);
    bool current() => owner() && intentCurrent();
    final request = peer == null
        ? await transport.captureVacantTerminalReturn(primary, current)
        : await transport.capturePairTerminalReturn(primary, peer, current);
    if (request == null || !current()) return false;
    try {
      return await _queueController.continueFromSignedQueue((
        backend: request.backend,
        close: request.close,
        fence: () {
          if (!current() || !request.fence()) return false;
          claimed = ++_transportCommandGeneration;
          return true;
        },
      ),
          stillCurrent: current,
          cachedSources: cachedSources,
          cachedIntentCurrent: intentCurrent,
          requiresRemoteRead: (cue) => coldSources.containsKey(cue.queueItemId),
          resolveRemoteRead: (cue) async {
            final source = coldSources[cue.queueItemId];
            if (source == null ||
                !identical(issuedColdQueueMp3Source(cue.mediaItem), source) ||
                !current()) {
              return null;
            }
            final SignedAudioDescriptor fresh;
            try {
              fresh = hasIssuedColdQueueMp3Grant(source)
                  ? source
                  : (await _signedAudioUrlService.requireDescriptors(
                      [source.trackId],
                      stillCurrent: current))[source.trackId]!;
            } on SignedAudioUrlException {
              return null;
            }
            bool mayRead() =>
                intentCurrent() && hasIssuedColdQueueMp3Grant(fresh);
            if (!current() ||
                !mayRead() ||
                !sameQueueMp3Rendition(source, fresh)) {
              return null;
            }
            final item = identical(fresh, source)
                ? cue.mediaItem
                : _withRenewedDescriptor(cue.mediaItem, fresh).item;
            return (item: item, mayRead: mayRead);
          });
    } catch (_) {
      // Pair refusal/uncertainty is not a second native call or ordinary Play.
      // Explicit route cleanup may later retire the original token.
      if (peer != null && _queueController.engine.hasSignedQueueLease) {
        return false;
      }
      rethrow;
    }
  }

  Future<void> returnToLegacyQueueBackend() async {
    if (_signedQueueTransport == null) return;
    ++_signedQueueRouteRevision;
    ++_transportCommandGeneration;
    await _queueController.returnToLegacyQueueBackend();
    await _signedQueueTransport?.retryParkedClose();
  }

  bool _playAlongSelectionAvailable(PlaybackSnapshot selection) {
    final engine = _queueController.engine;
    if (engine.hasSignedQueueLease) return false;
    return !_disposed &&
        _accountRetirement == null &&
        _playAlongStopping == null &&
        _mixPreview == null &&
        !engine.usesNativeBackend &&
        engine.model.isStraightListeningQueue &&
        !engine.hasClickOutputCustody &&
        selection.processingState == ProcessingState.ready &&
        selection.playbackSpeed == 1 &&
        !selection.pitchPreservationFallback;
  }

  Future<bool> _seekPlayAlong(ActivePlayAlongSource source, Duration position,
      bool Function()? stillCurrent) {
    final transport = _transportCommandGeneration;
    final session = sessionGeneration;
    bool allowed() =>
        transport == _transportCommandGeneration &&
        session == sessionGeneration &&
        (stillCurrent?.call() ?? true) &&
        source.containsCuePosition(position) &&
        source._voice.canSeek;
    if (!allowed()) return Future.value(false);
    // Order cue taps when requested, without retiring other transport or
    // continuation work until the winning cue is actually admitted.
    final intent = ++_playAlongCueIntent;
    return _queueController.seekSelectedLocal(position,
        stillCurrent: () => intent == _playAlongCueIntent && allowed(),
        onAdmitted: () {
          _transportCommandGeneration++;
          _cancelContinuation();
        });
  }

  /// Read the single active legacy native player under this canonical session.
  /// Caller must also fence its AuthState.sessionRevision around the await.
  Future<Map<String, dynamic>> soundqNativeReadback({
    required String capability,
  }) async {
    if (!kProfileMode ||
        !const bool.fromEnvironment('SOUNDQ_NATIVE_PLAYER_READBACK') ||
        _disposed ||
        _accountRetirement != null) {
      throw StateError('native-readback-unavailable');
    }
    final engine = _queueController.engine;
    final pool = engine.pool;
    final session = sessionGeneration;
    final account = _accountGeneration;
    final command = _transportCommandGeneration;
    final playRequest = _playRequestGeneration;
    final poolGeneration = pool.generation;
    final before = snapshot;
    final cue = currentCueFor(before);
    final voices = pool.activeVoices;
    if (engine.usesNativeBackend ||
        !before.playing ||
        cue == null ||
        voices.length != 1 ||
        voices[cue.cueId] is! JustAudioVoice) {
      throw StateError('native-readback-unavailable');
    }
    final voice = voices[cue.cueId] as JustAudioVoice;
    final capture =
        pool.captureSingleSourceRead(cue.cueId, cue.queueItemId, cue.trackId);
    if (capture == null) {
      throw StateError('native-readback-unavailable');
    }
    final sample = await capture.read((sourceVoice) {
      if (!identical(sourceVoice, voice)) {
        throw StateError('native-readback-stale');
      }
      return voice.soundqNativeReadback(capability: capability);
    });
    if (_disposed ||
        _accountRetirement != null ||
        account != _accountGeneration ||
        command != _transportCommandGeneration ||
        playRequest != _playRequestGeneration ||
        session != sessionGeneration ||
        snapshot.sessionId != before.sessionId ||
        snapshot.currentCueId != before.currentCueId ||
        !snapshot.playing ||
        engine.usesNativeBackend) {
      throw StateError('native-readback-stale');
    }
    return Map.unmodifiable({
      'session_id': before.sessionId,
      'session_generation': session,
      'cue_id': cue.cueId,
      'queue_item_id': cue.queueItemId,
      'track_id': cue.trackId,
      'pool_generation': poolGeneration,
      'native': sample,
    });
  }

  /// Global timeline clock and model, excluding a staged checkpoint trial.
  Stream<int> get timelinePositionMsStream =>
      _queueController.timelinePositionMsStream;
  int get timelinePositionMs => _queueController.timelinePositionMs;
  TimelineModel get timelineModel => _queueController.timelineModel;
  int? sourcePositionMsForQueueItemId(String queueItemId) {
    final clip = uniqueMixClipForQueueItemId(timelineModel, queueItemId);
    if (clip == null || !clip.isActiveAt(timelinePositionMs)) return null;
    return clip.sourcePositionAt(timelinePositionMs);
  }

  ClickAuditionLease openClickAudition(ClickAuditionRequest request) =>
      _queueController.engine.openClickAudition(request);
  BeatSnapMode get transitionSnapMode => _queueController.transitionSnapMode;
  int get defaultCrossfadeMs => _queueController.defaultCrossfadeMs;
  TimelineClip? timelineClipForQueueIndex(int index) =>
      _queueController.timelineClipForIndex(index);
  TrimRange trimRangeForQueueIndex(int index) {
    final clip = _queueController.timelineClipForIndex(index);
    final item = index >= 0 && index < queue.length ? queue[index] : null;
    final durationMs = item?.duration?.inMilliseconds ?? 0;
    if (clip == null) return TrimRange.full(durationMs);
    return TrimRange.clamped(
      trackDurationMs: durationMs,
      startOffsetMs: clip.sourceStartMs,
      endOffsetMs: clip.sourceEndMs,
    );
  }

  Future<void> setQueueTimelineStartMs(
    int index,
    int ms, {
    bool snapToDownbeat = true,
  }) =>
      _queueController.setTimelineStartMs(
        index,
        ms,
        snapToDownbeat: snapToDownbeat,
      );
  Future<void> setQueueTimelineStartMsByQueueItemId(
    String queueItemId,
    int ms, {
    bool snapToDownbeat = true,
  }) =>
      _queueController.setTimelineStartMsByQueueItemId(
        queueItemId,
        ms,
        snapToDownbeat: snapToDownbeat,
      );
  Future<void> setQueueTrimStartMs(int index, int ms) =>
      _queueController.setSourceStartMs(index, ms);
  Future<void> setQueueTrimStartMsByQueueItemId(
    String queueItemId,
    int ms,
  ) =>
      _queueController.setSourceStartMsByQueueItemId(queueItemId, ms);
  Future<void> setQueueTrimEndMs(int index, int ms) =>
      _queueController.setSourceEndMs(index, ms);
  Future<void> setQueueTrimEndMsByQueueItemId(
    String queueItemId,
    int ms,
  ) =>
      _queueController.setSourceEndMsByQueueItemId(queueItemId, ms);
  Future<void> setQueuePitchMode(int index, String pitchMode) =>
      _queueController.setPitchMode(index, pitchMode);
  Future<void> setQueuePitchModeByQueueItemId(
    String queueItemId,
    String pitchMode,
  ) =>
      _queueController.setPitchModeByQueueItemId(queueItemId, pitchMode);
  Future<void> setQueueStemEditsByQueueItemId(
    String queueItemId,
    StemEdits? edits, {
    required String expectedSourceFileHash,
  }) =>
      _queueController.setStemEditsByQueueItemId(
        queueItemId,
        edits,
        expectedSourceFileHash: expectedSourceFileHash,
      );
  Future<StemGainAcknowledgement> setStemGain(
          String queueItemId, String channel, double gain,
          {int rampMs = 8}) =>
      _queueController.setStemGain(queueItemId, channel, gain, rampMs: rampMs);
  bool get supportsNativePreparedPlayback =>
      _queueController.engine.supportsNativePreparedPlayback;
  bool get usesNativePreparedPlayback =>
      _queueController.usesNativePreparedPlayback;

  /// Accepted live targets only, never a second playhead or persisted document.
  Map<String, Map<String, double>> get liveStemOverrides =>
      _queueController.liveStemOverrides;

  /// Restores authored source-time replay after the owning native block ACK.
  Future<void> clearStemOverrides(String queueItemId) =>
      _queueController.clearStemOverrides(queueItemId);
  bool get hasUnsupportedStemEdits => _queueController.hasUnsupportedStemEdits;
  Future<void> setTransitionSnapMode(BeatSnapMode mode) =>
      _queueController.setTransitionSnapMode(mode);
  Future<void> applyAudioDefaults(AudioPlaybackDefaults defaults) =>
      _queueController.setDefaultCrossfadeMs(defaults.defaultCrossfadeMs);
  Future<void> reorderPlaybackQueue(int oldIndex, int newIndex) =>
      _queueController.reorderQueue(oldIndex, newIndex);
  Future<void> movePlaybackQueueItemByQueueItemId(
    String queueItemId,
    int delta,
  ) =>
      _queueController.moveQueueItemByQueueItemId(queueItemId, delta);

  Future<void> beginTimelineScrub() {
    _cancelContinuation();
    _transportCommandGeneration++;
    return _queueController.beginLocalScrub();
  }

  Future<void> updateTimelineScrub(int globalMs) {
    _transportCommandGeneration++;
    return _queueController.updateTimelineScrub(globalMs);
  }

  Future<void> endTimelineScrub(int globalMs) {
    _transportCommandGeneration++;
    return _queueController.endTimelineScrub(globalMs);
  }

  Future<void> seekSessionTimeline(PlaybackSnapshot arrangement, int globalMs) {
    if (snapshot.sessionId != arrangement.sessionId ||
        !identical(snapshot.cues, arrangement.cues)) {
      return Future.value();
    }
    if (_queueController.session.continuationAllowed) return Future.value();
    _cancelContinuation();
    final transport = ++_transportCommandGeneration;
    final account = _accountGeneration;
    final request = _playRequestGeneration;
    return _queueController.seekSessionTimeline(arrangement, globalMs,
        stillCurrent: () =>
            _isCurrentAccount(account) &&
            _isCurrentPlayRequest(request) &&
            transport == _transportCommandGeneration);
  }

  PlaybackState(
    PlaybackEngine engine, {
    required SignedAudioUrlService signedAudioUrlService,
    LocalAudioArtifactResolver? localResolver,
    PlaybackCacheManager? cacheManager,
    QueuePersistenceStore? persistence,
    Future<String?> Function()? accountIdProvider,
    // Supply the same authenticated storage owner as the app, not a new
    // credential store. A missing binding never falls back to track metadata.
    SecureStorage? signedQueuePlayedAuth,
    Future<Map<int, NewCopy>> Function(Set<int> gone)? replacedCopies,
    QueueContinuationSource? continuationSource,
    int continuationBatchSize = defaultQueueContinuationBatchSize,
    Duration continuationTimeout = const Duration(seconds: 15),
    Duration persistenceDebounce = const Duration(milliseconds: 500),
  })  : _queueController = QueueTimelineController(engine),
        _signedQueueTransport = macosSignedQueueEnabled && cacheManager != null
            ? MacosSignedQueueTransport(cacheManager)
            : null,
        _signedQueuePlayedAuth =
            macosSignedQueuePlayedEnabled && cacheManager != null
                ? signedQueuePlayedAuth
                : null,
        _signedAudioUrlService = signedAudioUrlService,
        _persistence = persistence,
        _persistenceReady = persistence == null,
        _persistenceDebounce = persistenceDebounce,
        _continuationSource = continuationSource,
        _continuationBatchSize = continuationBatchSize,
        _continuationTimeout = continuationTimeout,
        _accountIdProvider = accountIdProvider,
        _sourceResolver = PlaybackSourceResolver(
          signedAudioUrlService: signedAudioUrlService,
          localResolver: localResolver,
          cacheManager: cacheManager,
          accountIdProvider: accountIdProvider,
          replacedCopies: replacedCopies,
        ) {
    _playedAuthScope = _signedQueuePlayedAuth?.captureSession();
    _signedQueuePlayedAuth?.sessionChanges.addListener(_playedAuthChanged);
    _signedQueuePlayedAuth?.playedProjectionInvalidations
        .addListener(_playedProjectionInvalidated);
    _init();
  }

  void _init() {
    _subscriptions = [
      _queueController.engine.clickOutputCustodyChanges.listen((_) {
        if (!_disposed) notifyListeners();
      }),
      _queueController.engine.playbackErrors.listen((error) {
        _playbackError = error.toString();
        notifyListeners();
      }),
      _queueController.snapshotStream
          .map((snapshot) => snapshot.continuationDisposition)
          .distinct()
          .listen((_) => notifyListeners()),
      _queueController.playerStateStream.listen((state) {
        final wasPlaying = _isPlaying;
        _isPlaying = state.playing;
        // Persist the resting position whenever playback pauses so a resume
        // picks up where the listener left off. Pause is rare and
        // user-initiated, so flush immediately instead of waiting out the
        // debounce — a process kill right after pausing must not lose it.
        if (wasPlaying && !_isPlaying) {
          _persistQueue();
          _flushPersistence();
        }
        notifyListeners();
      }),
      _queueController.engine.ordinaryPlaybackAdvances.listen((advance) {
        if (advance.toMs < _queueController.engine.durationMs) _warmRadio();
      }),
      _queueController.positionStream.listen((pos) {
        notifyListeners();
      }),
      _queueController.bufferedPositionStream.listen((pos) {
        notifyListeners();
      }),
      _queueController.durationStream.listen((dur) {
        notifyListeners();
      }),
      _queueController.currentMediaItemStream.listen((item) {
        if (item != null && catalogAudioForItem(item) == null) {
          _recentTrackIds.remove(item.id);
          _recentTrackIds.add(item.id);
          if (_recentTrackIds.length > 20) _recentTrackIds.removeAt(0);
        }
        notifyListeners();
      }),
      if (_signedQueuePlayedAuth != null)
        _queueController.queueRetirements.listen((retired) {
          if (!_disposed &&
              _playedAccount?.occurrences
                      .any((entry) => entry.queueIncarnation == retired) ==
                  true) {
            _signedQueuePlayedChanges.value++;
          }
        }),
      _queueController.queueStream.listen((q) {
        final loan = _mixPreview;
        if (loan != null &&
            loan.installedIncarnation == null &&
            loan.queue.hasNewOrdinaryEdit) {
          // An ordinary edit retires preview installation, not its pause.
          // Close can release that pause without reinstalling the old Queue.
          if (loan.pendingPause != null) _editedMixPreviewLoan = loan;
          _mixPreview = null;
        }
        final isStartupSeed = !_receivedInitialQueueEmission;
        _receivedInitialQueueEmission = true;
        _persistQueue(isStartupSeed: isStartupSeed);
        notifyListeners();
      }),
      _queueController.currentIndexStream.listen((index) {
        final isStartupSeed = !_receivedInitialIndexEmission;
        _receivedInitialIndexEmission = true;
        _persistQueue(isStartupSeed: isStartupSeed);
        notifyListeners();
      }),
      _queueController.shuffleEnabledStream.listen((_) {
        final isStartupSeed = !_receivedInitialShuffleEmission;
        _receivedInitialShuffleEmission = true;
        _persistQueue(isStartupSeed: isStartupSeed);
        notifyListeners();
      }),
      _queueController.loopModeStream.listen((_) {
        final isStartupSeed = !_receivedInitialLoopModeEmission;
        _receivedInitialLoopModeEmission = true;
        _persistQueue(isStartupSeed: isStartupSeed);
        notifyListeners();
      }),
      _queueController.snapshotStream
          .map((snapshot) => snapshot.playing || snapshot.cues.isEmpty
              ? null
              : (snapshot.cues, snapshot.globalPosition))
          .distinct()
          .listen((cursor) {
        // A paused ruler move can leave the same occurrence selected and
        // change only global time (including within a silent gap).
        if (cursor != null &&
            _persistenceReady &&
            !_queueController.session.continuationAllowed) {
          _persistQueue();
        }
      }),
      _queueController.queueExhaustedStream.listen((event) {
        unawaited(_handleQueueExhausted(event));
      }),
    ];
  }

  /// The selected end-of-queue behavior (#352). Pushed in from the settings
  /// screen — the playback core never reads preferences itself, mirroring how
  /// crossfade arrives via [applyAudioDefaults].
  EndOfQueueMode get endOfQueueMode => _endOfQueueMode;

  void setEndOfQueueMode(EndOfQueueMode mode) {
    final enable = _endOfQueueMode == EndOfQueueMode.off &&
        mode == EndOfQueueMode.contextRadio;
    if (_endOfQueueMode != mode) _retireLibraryEnd();
    _endOfQueueMode = mode;
    final api = _discoveryRadioSource;
    if (api != null) RecommendationPage.configure(api, mode);
    if (enable) _enableActiveStream();
  }

  // The preference and its account source can arrive in either order. Only
  // an explicit opt-in can renew an active or paused loan, never an old EOF.
  bool get _mixedActive =>
      _catalog?.mixed == true &&
      _catalog?.returning == null &&
      _catalogIntent == null &&
      _accountRetirement == null &&
      _mixPreview?.ownsIncumbent(_queueController) == true &&
      _queueController.catalogRadioActive;

  void _enableActiveStream() {
    if (!_mixedActive) return;
    final buffer = _catalog!;
    if (_discoveryRadioSource == null) {
      buffer.awaitingOptInSource = true;
    } else if (identical(buffer.page, recommendations)) {
      buffer.exhausted = false;
    }
  }

  /// The app supplies the current account's Catalog only during ordinary
  /// online listening. A later return to that context cannot revive an old end.
  void setDiscoveryRadioSource(CatalogApi? source) {
    if (identical(source, _discoveryRadioSource)) return;
    _discoveryRadioSource = source;
    if (source != null) RecommendationPage.configure(source, _endOfQueueMode);
    if (_endOfQueueMode.radioSources != null) {
      final enable = _catalog?.awaitingOptInSource == true;
      _retireLibraryEnd();
      if (enable) _enableActiveStream();
    }
  }

  // The ordinary rank POST also wakes backend preparation. Don't borrow a
  // renderer, hold an expiring grant or consume a row before handoff.
  Object? _warmRank;
  void _warmRadio() {
    if (_disposed ||
        _endOfQueueMode != EndOfQueueMode.contextRadio ||
        _isResolvingSignedUrl ||
        _catalogIntent != null ||
        _accountRetirement != null ||
        _continuationAttempt != null ||
        _resolvingQueueEdits != 0) {
      return;
    }
    // A mixed stream may warm only the consumed page it borrowed. A direct
    // audition, streams-only station or replaced origin cannot rank here.
    if (_mixPreview != null &&
        (_catalog?.page?.depleted != true ||
            _catalog!.exhausted ||
            !_queueController.engine.isPlaying ||
            !_mixedActive)) {
      return;
    }
    final page = recommendations;
    if (page == null || page.failed || (page.rows != null && !page.depleted)) {
      return;
    }
    final rank = page.warmToken;
    if (identical(rank, _warmRank) ||
        (_mixPreview == null &&
            (!_queueController.ordinaryRadioPlaying ||
                _radioOwner(currentItem) == null))) {
      return;
    }
    final scope = _signedAudioUrlService.captureRequestScope();
    if (scope == null || !page.api.client.acceptsAuthSession(scope)) {
      return;
    }
    _warmRank = rank;
    unawaited(page.read(next: true, queue: _radioIds));
  }

  bool get _implicitLibrary {
    final origin = isQueueRadioLoan ? _mixPreview?.context : _playbackContext;
    return _endOfQueueMode == EndOfQueueMode.contextRadio &&
        origin?.kind == PlaybackContextKind.library &&
        origin?.implicitLibrary == true;
  }

  Set<int> get radioExcludedIds => _radioIds;

  Set<int> get _radioIds => _queueController
      .radioExclusions(implicitLibrary: _implicitLibrary, loan: radioLoan)
      .map((item) => item.id)
      .followedBy(_recentTrackIds.reversed)
      .map(int.tryParse)
      .whereType<int>()
      .where(RadioRecommendations.validTrackId)
      .toSet();

  void _retireLibraryEnd() {
    if (_catalog == null) {
      // Retire even a deferred Library end, not the listener's selection.
      _cancelContinuation(keepAudition: true);
    } else if (_catalogIntent?.automatic == true || _returningToRank) {
      // A seek can supersede the return, but not restore the opt-in.
      _catalog!.exhausted = true;
      unawaited(leaveCatalog().catchError((Object _) {}));
    } else if (_catalog?.queueOwner != null) {
      // Finish the current full song, but discard the future copy.
      _catalog!
        ..awaitingOptInSource = false
        ..exhausted = true
        ..clear();
    }
  }

  /// Where a swipe-to-queue gesture drops a track. Pushed in from settings the
  /// same way [endOfQueueMode] is; surfaces read it to word their confirmation.
  QueueInsertMode get swipeQueueMode => _swipeQueueMode;

  void setSwipeQueueMode(QueueInsertMode mode) {
    _swipeQueueMode = mode;
  }

  /// Whether the user queue survives a context switch.
  bool get preserveManualQueue => _preserveManualQueue;

  void setPreserveManualQueue(bool preserve) {
    _preserveManualQueue = preserve;
  }

  /// Adds [track] to the user queue at the position [mode] names.
  ///
  /// Gestures that do not state their own position pass [swipeQueueMode];
  /// explicit "Add to queue" / "Play next" commands pass the mode they mean, or
  /// keep calling [enqueue] / [playNext] directly.
  Future<void> queueTrack(
    Map<String, dynamic> track, {
    required QueueInsertMode mode,
  }) =>
      switch (mode) {
        QueueInsertMode.addToQueue => enqueue(track),
        QueueInsertMode.playNext => playNext(track),
      };

  /// The unplayed user queue to carry into the next context, captured *before*
  /// the running session is torn down. Empty when carry-over is switched off,
  /// which restores the older replace-everything behavior.
  List<MediaItem> _manualCarryOver() {
    if (!_preserveManualQueue || _accountPersistenceSuppressed) return const [];
    if (_catalog != null && _mixPreview != null) {
      return _mixPreview!.queue.manualCarryOver();
    }
    return _queueController.manualCarryOver();
  }

  void _cancelContinuation(
      {bool keepAudition = false, bool transportOnly = false}) {
    if (!keepAudition || _catalogIntent?.automatic == true) {
      _cancelCatalogRequest(
          keepQueueEdits: transportOnly && _drainingRadioEdits != null);
    }
    _continuationAttempt = null;
    _catalog?.pendingNext = null;
    _queueController.cancelContinuation();
  }

  /// Continues playback past the natural end of the queue.
  ///
  /// The shared repeat-off completion path preserves Shuffle's behavior.
  /// Radio additionally requires an earned traversal of the owning row.
  ///
  /// Every failure degrades to the historical silent stop. The listener did not
  /// ask for this fetch, so an offline library must not raise a
  /// [playbackError] or a toast — the queue simply ends, exactly as it did
  /// before the feature existed.
  Future<void> _handleQueueExhausted(Object event) async {
    final intent = _catalogIntent;
    if (intent != null) {
      if ((!intent.automatic || _catalog?.pendingNext != null) &&
          _queueController.isCurrentExhaustion(event)) {
        intent.deferredEnd = event;
      }
      return;
    }
    final buffer = _catalog;
    if (buffer != null) return _advanceCatalog(buffer, end: event);
    final mode = _endOfQueueMode;
    if (mode.radioSources != null) {
      await _continueRecommendations(event);
      return;
    }
    final shuffle =
        mode == EndOfQueueMode.shuffleLibrary ? _continuationSource : null;
    final finalItem = currentItem;
    if (_disposed ||
        shuffle == null ||
        !_queueController.isCurrentExhaustion(event) ||
        !_queueController.session.continuationAllowed ||
        _mixPreview != null ||
        _continuationAttempt != null ||
        finalItem == null) {
      return;
    }
    final attempt = Object();
    _continuationAttempt = attempt;
    _queueController.beginContinuation(event);
    final playGeneration = _playRequestGeneration;
    final transportGeneration = _transportCommandGeneration;
    final accountGeneration = _accountGeneration;
    final queueIncarnation = _queueController.queueIncarnation;
    final hardExcluded = <String>{finalItem.id};
    var next =
        currentIndex == null ? null : nextQueueIndexInPlayOrder(currentIndex!);
    while (next != null) {
      hardExcluded.add(queue[next].id);
      next = nextQueueIndexInPlayOrder(next);
    }
    final deadline = DateTime.now().add(_continuationTimeout);
    Duration remaining() => deadline.difference(DateTime.now());
    try {
      bool stillCurrent() =>
          _isCurrentAccount(accountGeneration) &&
          identical(_continuationAttempt, attempt) &&
          _endOfQueueMode == mode &&
          _queueController.isCurrentExhaustion(event) &&
          queueIncarnation == _queueController.queueIncarnation &&
          playGeneration == _playRequestGeneration &&
          transportGeneration == _transportCommandGeneration;
      if (!stillCurrent()) return;
      final account = await _accountIdProvider?.call();
      if (!stillCurrent()) return;
      Future<bool> sameAccount() async =>
          _accountIdProvider == null ||
          (account != null && account == await _accountIdProvider!.call());
      final tracks = await shuffle
          .fetch(
              excludeTrackIds: hardExcluded,
              recentTrackIds: List.of(_recentTrackIds),
              limit: _continuationBatchSize)
          .timeout(remaining());
      if (tracks.isEmpty || !await sameAccount() || !stillCurrent()) return;
      final resolved =
          await _sourceResolver.resolveQueue(tracks).timeout(remaining());
      if (resolved.isEmpty || !await sameAccount() || !stillCurrent()) return;
      await _queueController.continueExhaustedQueue(
          event,
          [
            for (final item in resolved)
              markOrigin(item, queueOriginContinuation),
          ],
          stillCurrent: stillCurrent);
    } catch (error) {
      if (kDebugMode) {
        debugPrint('End-of-queue continuation skipped (${error.runtimeType})');
      }
    } finally {
      if (identical(_continuationAttempt, attempt)) {
        _continuationAttempt = null;
        _queueController.finishContinuation(event);
      }
    }
  }

  Future<bool> playCatalogSong(CatalogEntry song,
          {required bool Function() current}) =>
      _listen(_CatalogBuffer(song.catalog, direct: song), current: current);

  Future<bool> startDiscoveryRadio(CatalogEntry song,
          {required bool Function() current}) =>
      _listen(_CatalogBuffer(song.catalog, seed: song), current: current);

  Future<bool> startLibraryDiscoveryRadio(CatalogApi api, List<int> tracks,
          {required bool Function() current}) =>
      _listen(_CatalogBuffer(api, tracks: List.unmodifiable(tracks)),
          current: current);

  /// Returning a catalog loan is always paused. A newer manual choice owns
  /// playback and cannot be replaced by a late handback.
  Future<void> leaveCatalog() {
    _cancelCatalogRequest();
    return _returnCatalog(keepAudition: false);
  }

  Future<void> _returnCatalog(
      {required bool keepAudition,
      _RadioHandback? handback,
      Future<void> Function()? beforeRelease}) {
    final active = _catalog;
    if (active == null) return Future.value();
    final audio = catalogAudioForItem(currentItem);
    active.clear();
    // Retain the account listener until the controller actually returns (or
    // discards) this loan. A superseding queue has its own release path.
    final returning = active.returning;
    if (returning != null) return returning;
    var result =
        _returnBorrowedQueue(keepAudition: keepAudition, handback: handback);
    if (handback != null) {
      handback.selected = _selectAfterCatalogReturn();
      active.returnedRank = handback;
    }
    if (beforeRelease != null) result = result.then((_) => beforeRelease());
    return active.returning = result.whenComplete(() async {
      if (handback != null) {
        handback.transportReturned = true;
        if (!handback.decoder.isCompleted) handback.decoder.complete();
        // Drain through the last Play acknowledgement. Release synchronously
        // with the empty check so another tap cannot fall between owners.
        final cancelled = handback.cancelled;
        while (!cancelled.isCompleted && active.editing != null) {
          await Future.any([active.editing!, cancelled.future]);
        }
        active.returnedRank = null;
      }
      active.returning = null;
      if (identical(_catalog, active) && _mixPreview == null) {
        audio?.release();
        _releaseInstalledCatalog();
      }
    });
  }

  Future<void> playTrack(Map<String, dynamic> track) async {
    // Read the user queue first: _beginPlaybackReplacement empties the
    // controller, and after that the manual items are gone for good.
    final carriedOver = _manualCarryOver();
    final request = await _beginPlaybackReplacement(context: null);
    if (request == null) return;
    final generation = request.generation;
    await _resolveSignedUrls(() async {
      await _startWithRecovery(() async {
        final item = await _sourceResolver.resolveTrack(track);
        if (!_isCurrentPlayRequest(generation)) return;
        _originTrack = int.tryParse(item.id);
        await _queueController.setQueue([item, ...carriedOver]);
        if (!_isCurrentPlayRequest(generation)) return;
        _persistAdmittedQueue();
        await _queueController.play();
      });
    }, generation: generation);
  }

  Future<void> playQueue(
    List<Map<String, dynamic>> tracks, {
    int startIndex = 0,
    PlaybackContext? context,
  }) async {
    if (tracks.isEmpty) return;

    // The passive queue is being replaced; the active one is not. Read it
    // before _beginPlaybackReplacement empties the controller.
    final carriedOver = _manualCarryOver();
    final recoverSigner = !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.macOS &&
        context?.kind == PlaybackContextKind.playlist;
    final scope =
        recoverSigner ? _signedAudioUrlService.captureRequestScope() : null;

    // Stamp (or clear) the attribution before playback starts so the player
    // updates immediately and a context-less play never leaves a stale label.
    final request = await _beginPlaybackReplacement(context: context);
    if (request == null) return;
    final generation = request.generation;
    bool current() =>
        _isCurrentPlayRequest(generation) && (scope?.isCurrent ?? true);
    final guard = recoverSigner ? current : null;

    await _resolveSignedUrls(() async {
      var resolvingSources = true;
      var enteredPlaylistSplit = false;
      bool canRetry(Object error) {
        // Once this Play has started a split, startup recovery must not open
        // a second budget, regardless of where the original error surfaced.
        if (!current() || enteredPlaylistSplit) return false;
        if (resolvingSources && error is SignedAudioUrlException) {
          // Only the blocking signer may replay this explicit refusal. It
          // spends the same one retry as existing expired-link recovery.
          return error.code == 'PLAYBACK_URL_EXPIRED' ||
              (error.statusCode == 503 && error.code == 'SERVICE_UNAVAILABLE');
        }
        return _isRecoverableObjectUrlFailure(error);
      }

      await _startWithRecovery(() async {
        if (!current()) return;
        final List<MediaItem> resolved;
        final int startAt;
        if (recoverSigner) {
          final playlist = await _sourceResolver.resolveOrdinaryPlaylist(tracks,
              startIndex: startIndex,
              stillCurrent: current,
              onSplitEntered: () => enteredPlaylistSplit = true);
          resolved = playlist.items;
          startAt = playlist.startIndex;
        } else {
          resolved = await _sourceResolver.resolveQueue(tracks,
              startIndex: startIndex, stillCurrent: guard);
          startAt =
              resolved.isEmpty ? 0 : startIndex.clamp(0, resolved.length - 1);
        }
        resolvingSources = false;
        if (!current()) return;
        if (resolved.isNotEmpty) {
          _originTrack = int.tryParse(resolved[startAt].id);
        }
        final items = withCarriedOverManualItems(
          resolved,
          carriedOver,
          startIndex: startAt,
        );
        await _queueController.setQueue(items,
            initialIndex: startAt, guard: guard);
        if (!current()) return;
        _persistAdmittedQueue();
        await _queueController.play(guard: guard);
        if (current()) context?.recommendations?.beginPlaylistPlayback();
      }, shouldRetry: recoverSigner ? canRetry : null);
    },
        generation: generation,
        stillCurrent: guard,
        reportFailedRefreshRetirement: scope != null);
  }

  /// Validates that the persisted plan retains Slice 1's canonical playlist
  /// order, then loads it through the single queue timeline controller.
  ///
  /// Unlike [playQueue] this never carries the user queue over: a mix plan's
  /// clips are positionally bound to its tracks (see [_validateMixPlanOrder]),
  /// so splicing extra items into the queue would desynchronize the plan.
  Future<void> playMixPlan(
    List<Map<String, dynamic>> tracks,
    MixPlan plan, {
    int startIndex = 0,
    PlaybackContext? context,
  }) async {
    if (tracks.isEmpty || plan.clips.isEmpty) return;
    _validateMixPlanOrder(tracks, plan);
    final prepared = plan.clips.any((clip) => clip.stemEdits != null);
    if (prepared && !_queueController.engine.supportsNativePreparedPlayback) {
      _playbackError =
          'Native prepared-stem playback is unavailable on this platform.';
      notifyListeners();
      throw UnsupportedError(_playbackError!);
    }
    final account = _accountGeneration;
    final scope = _signedAudioUrlService.captureRequestScope();
    final request = await _beginPlaybackReplacement(
        context: context,
        authoredStillCurrent: () =>
            _isCurrentAccount(account) && (scope?.isCurrent ?? true));
    if (request == null) return;
    final (:generation, :transport) = request;
    bool current() =>
        _isCurrentPlayRequest(generation) &&
        _isCurrentAccount(account) &&
        transport == _transportCommandGeneration &&
        (scope?.isCurrent ?? true);
    await _resolveSignedUrls(() async {
      final hashes = prepared
          ? <String, String>{
              for (var i = 0; i < plan.clips.length; i++)
                if (plan.clips[i].stemEdits?.sourceFileHash ??
                        tracks[i]['sourceFileHash'] ??
                        tracks[i]['source_file_hash']
                    case final String hash)
                  plan.clips[i].queueItemId: hash,
            }
          : null;
      var admitted = false;
      await _startWithRecovery(() async {
        if (!current()) return;
        final items = prepared
            ? await _preparedMediaItems(tracks)
            : await _sourceResolver.resolveQueue(tracks,
                startIndex: startIndex,
                keepUnavailableClips: true,
                stillCurrent: current);
        if (!current()) return;
        final session = MixSession.fromMixPlan(plan: plan, queue: items);
        final installed = await _queueController.installAuthoredArrangement(
            items,
            initialIndex: startIndex,
            session: session,
            current: current,
            preparedHashes: hashes);
        if (!installed || !current()) return;
        admitted = true;
        // Capture before persistence: listeners can synchronously take over.
        final sourceGeneration = _queueController.queueSourceGeneration;
        _persistAdmittedQueue();
        if (prepared) {
          await _queueController.play(guard: current);
        } else {
          await _playAuthoredWithRecovery(
              current,
              () =>
                  current() &&
                  sourceGeneration == _queueController.queueSourceGeneration);
        }
      },
          shouldRetry: (error) =>
              !admitted &&
              current() &&
              _queueController.session.continuationAllowed &&
              !prepared &&
              (error is SignedAudioUrlException
                  ? error.code == 'PLAYBACK_URL_EXPIRED'
                  : isAuthoredObjectRejection(error)));
    }, generation: generation, stillCurrent: current);
  }

  Future<List<MediaItem>> _preparedMediaItems(
      List<Map<String, dynamic>> tracks) async {
    final account = await _accountIdProvider?.call();
    return [
      for (final track in tracks)
        PlaybackSourceResolver.buildPreparedMediaItem(track,
            likedAccountId: account)
    ];
  }

  /// Auditions one seam of [plan] through the existing playback session.
  ///
  /// The preview borrows the single playback truth rather than starting a
  /// second controller or session: it snapshots the live queue, loads the plan
  /// as the queue, seeks [leadIn] before the seam using the ordinary
  /// [QueueTimelineController.seek], and plays. [endMixSeamPreview] hands the
  /// snapshot back. Nested calls re-target the same preview, so the snapshot
  /// always describes the listening queue, never another preview.
  Future<void> previewMixSeam(
    List<Map<String, dynamic>> tracks,
    MixPlan plan, {
    required int seamIndex,
    Duration leadIn = const Duration(seconds: 6),
    PlaybackContext? context,
  }) async {
    if (tracks.isEmpty || plan.clips.isEmpty) return;
    if (seamIndex < 0 || seamIndex + 1 >= plan.clips.length) return;
    if (_catalog != null) {
      final handback = leaveCatalog();
      final selected = _selectAfterCatalogReturn();
      await handback;
      if (!selected()) return;
    }
    _validateMixPlanOrder(tracks, plan);

    _cancelContinuation();
    _editedMixPreviewLoan = null;
    final transport = ++_transportCommandGeneration;
    final generation = ++_playRequestGeneration;
    _mixPreviewCaptureRequest = generation;
    final account = _accountGeneration;
    bool current() =>
        _isCurrentPlayRequest(generation) && _isCurrentAccount(account);
    final _MixPreviewLoan loan;
    try {
      await accountRetirement;
      if (!current()) return;
      final retained = _mixPreview;
      if (retained != null && retained.ownsIncumbent(_queueController)) {
        loan = retained;
      } else {
        final borrowed = await _queueController.captureQueueForMixPreview(
          legacySignerScope: _signedAudioUrlService.captureRequestScope(),
        );
        if (!current() || borrowed.hasNewOrdinaryEdit) return;
        loan = _MixPreviewLoan(borrowed, _playbackContext, account);
        _mixPreview = loan;
      }
    } finally {
      if (_mixPreviewCaptureRequest == generation) {
        _mixPreviewCaptureRequest = null;
      }
    }

    bool ownsLoan() =>
        current() &&
        identical(_mixPreview, loan) &&
        loan.ownsIncumbent(_queueController);
    _MixPreviewPause? admittedPause;
    await _queueController.pause(guard: () {
      if (!ownsLoan()) return false;
      // Sample the live transport inside Queue admission, not at capture.
      // A redundant Pause on an already parked cue earns no resume right.
      final engine = _queueController.engine;
      final cueId = snapshot.currentCueId;
      if (loan.installedIncarnation == null &&
          !_queueController.isMixPreviewQueue &&
          !engine.hasSignedQueueLease &&
          engine.isPlaying &&
          cueId != null) {
        admittedPause = (
          incarnation: _queueController.queueIncarnation,
          cueId: cueId,
          request: generation,
          transport: transport,
        );
      }
      return true;
    });
    if (!_queueController.engine.isPlaying && admittedPause != null) {
      loan.pendingPause = admittedPause;
    }
    if (!ownsLoan()) return;
    final scope = _signedAudioUrlService.captureRequestScope();
    bool canPreview() => ownsLoan() && (scope?.isCurrent ?? true);
    final List<MediaItem> items;
    try {
      items = await _sourceResolver.resolveQueue(
        tracks,
        startIndex: seamIndex,
        keepUnavailableClips: true,
        stillCurrent: canPreview,
      );
    } on SignedAudioUrlException {
      // A retired preview owns neither the resolved sources nor their errors.
      if (!canPreview()) return;
      rethrow;
    }
    if (!canPreview()) return;
    final session = MixSession.fromMixPlan(plan: plan, queue: items);
    // Drain an already-scheduled listening write before handing the Queue
    // to the preview. A later timer must not sample the borrowed Queue.
    if (_persistenceTimer != null) _flushPersistence();
    await _queueController.installMixPreviewQueue(
      items,
      initialIndex: seamIndex,
      session: session,
      guard: canPreview,
      onInstall: (incarnation) {
        // An accepted install owns its context and receipt before any
        // listener can submit Close or Retarget from the new Queue.
        if (!identical(_mixPreview, loan)) return;
        loan.installedIncarnation = incarnation;
        _playbackContext = context;
      },
    );
    if (!canPreview()) return;
    // The seam is the end of the outgoing clip. Start [leadIn] before the
    // point where the overlap begins so the run-in is audible too.
    final outgoing = plan.clips[seamIndex];
    final overlapMs = math.max(
      0,
      outgoing.timelineEndMs - plan.clips[seamIndex + 1].timelineStartMs,
    );
    final startMs = math.max(
      0,
      outgoing.selectedDurationMs - overlapMs - leadIn.inMilliseconds,
    );
    await _queueController.seek(Duration(milliseconds: startMs),
        guard: canPreview);
    if (!canPreview()) return;
    await _queueController.play(guard: canPreview);
    if (!canPreview()) return;
    notifyListeners();
  }

  /// Restores the listening queue a seam preview borrowed: same queue, same
  /// item, same position, and playing only if it was playing before. If the
  /// loan's sources retired, dismiss only the preview that still owns playback.
  Future<void> endMixSeamPreview() =>
      _catalog == null ? _returnBorrowedQueue() : Future.value();

  Future<void> _returnBorrowedQueue(
      {bool keepAudition = false, _RadioHandback? handback}) async {
    final loan = _mixPreview ?? _editedMixPreviewLoan;
    final edited = loan != null &&
        loan.installedIncarnation == null &&
        loan.queue.hasNewOrdinaryEdit;
    final pause = loan?.pendingPause;
    final releasePause = pause != null &&
        pause.request == _playRequestGeneration &&
        pause.transport == _transportCommandGeneration;
    if (loan == null ||
        !_isCurrentAccount(loan.accountGeneration) ||
        !(edited ? releasePause : loan.ownsIncumbent(_queueController))) {
      _editedMixPreviewLoan = null;
      // A new capture can be pending while a superseded loan is still
      // visible. Cancel that request without touching the ordinary transport.
      if (_mixPreviewCaptureRequest == _playRequestGeneration) {
        _playRequestGeneration++;
      }
      return;
    }
    final installed = loan.installedIncarnation;
    if (!keepAudition) {
      _transportCommandGeneration++;
      _playRequestGeneration++;
      // The superseded replacement cannot clear its own startup feedback.
      _isResolvingSignedUrl = false;
    }
    final transport = _transportCommandGeneration;
    final generation = _playRequestGeneration;
    bool ownsIntent() =>
        _isCurrentAccount(loan.accountGeneration) &&
        _isCurrentPlayRequest(generation) &&
        transport == _transportCommandGeneration;
    bool ownsIncumbent() =>
        ownsIntent() &&
        identical(_mixPreview, loan) &&
        _queueController.ownsMixPreviewIncumbent(loan.queue,
            installedIncarnation: installed);
    bool ownsPreview() =>
        installed != null &&
        ownsIncumbent() &&
        !_queueController.engine.hasSignedQueueLease &&
        !signedQueueTransportInUse;
    bool canReturn() =>
        (installed == null ? ownsIncumbent() : ownsPreview()) &&
        loan.queue.signedSourcesCurrent;
    bool canDiscard() => ownsPreview() && !loan.queue.signedSourcesCurrent;
    Future<void> resumeEditedQueue() async {
      if (!loan.queue.hasNewOrdinaryEdit) return;
      if (identical(_mixPreview, loan)) _mixPreview = null;
      if (identical(_editedMixPreviewLoan, loan)) {
        _editedMixPreviewLoan = null;
      }
      if (!releasePause) return;
      final engine = _queueController.engine;
      bool canResume() =>
          ownsIntent() &&
          pause.incarnation == _queueController.queueIncarnation &&
          snapshot.currentCueId == pause.cueId &&
          !_queueController.isMixPreviewQueue &&
          !engine.hasSignedQueueLease &&
          !signedQueueTransportInUse &&
          loan.queue.signedSourcesCurrent;
      if (!engine.isPlaying && canResume()) {
        await _queueController.play(guard: canResume);
      }
    }

    Future<void> discardPreview() async {
      if (installed == null && ownsIncumbent()) {
        // Closing pending resolution does not own the incumbent transport.
        _mixPreview = null;
        notifyListeners();
        return;
      }
      if (!canDiscard()) return;
      // The empty result is also transient: never overwrite the durable
      // listening checkpoint with either the preview or its teardown.
      await _queueController.installMixPreviewQueue(const [], guard: canDiscard,
          onInstall: (_) {
        // Bookkeeping belongs to the accepted clear, not the intent waiting
        // for unload. Pause/Seek can win transport without reviving the loan.
        if (!identical(_mixPreview, loan)) return;
        _mixPreview = null;
        _playbackContext = null;
      });
    }

    _cancelContinuation(keepAudition: keepAudition);
    if (edited) {
      await resumeEditedQueue();
      return;
    }
    if (installed != null) {
      if (!ownsPreview()) return;
      await _queueController.pause(guard: ownsPreview);
    }
    if (!canReturn()) {
      await discardPreview();
      return;
    }
    int? incarnation;
    TimelineModel? model;
    bool installedCurrent() =>
        ownsIntent() &&
        incarnation == _queueController.queueIncarnation &&
        identical(model, _queueController.engine.model);
    final accepted = await _queueController.returnQueueFromMixPreview(
      loan.queue,
      installedIncarnation: installed,
      guard: canReturn,
      installedCurrent: installedCurrent,
      onInstall: () {
        // Retargets before commit keep the original loan. After commit, the
        // restored Queue owns both its context and the next preview capture.
        _playbackContext = loan.context;
        _mixPreview = null;
        incarnation = _queueController.queueIncarnation;
        handback?.incarnation = incarnation;
        model = _queueController.engine.model;
      },
    );
    if (!accepted) {
      if (installed == null && loan.queue.hasNewOrdinaryEdit) {
        await resumeEditedQueue();
      } else {
        await discardPreview();
      }
      return;
    }
    if (!installedCurrent()) return;
    if (loan.resumeListening) {
      await _queueController.play(
          guard: () => installedCurrent() && loan.resumeListening);
    }
    if (installedCurrent()) notifyListeners();
  }

  /// True while a seam preview has borrowed the listening queue.
  bool get isPreviewingMixSeam => _mixPreview != null && _catalog == null;

  void _validateMixPlanOrder(
    List<Map<String, dynamic>> tracks,
    MixPlan plan,
  ) {
    if (tracks.length != plan.clips.length) {
      throw FormatException(
        'Mix plan clip count (${plan.clips.length}) does not match playlist '
        'track count (${tracks.length}).',
      );
    }
    for (var index = 0; index < tracks.length; index++) {
      final trackId = PlaybackSourceResolver.readTrackId(tracks[index]);
      final clip = plan.clips[index];
      if (trackId.toString() != clip.trackId) {
        throw FormatException(
          'Mix plan clip ${clip.clipId} does not match playlist position '
          '$index (track $trackId).',
        );
      }
    }
  }

  Future<({int generation, int transport})?> _beginPlaybackReplacement({
    required PlaybackContext? context,
    bool Function()? authoredStillCurrent,
  }) async {
    final returning = _catalog?.returning;
    if (returning != null) {
      final selected = _selectAfterCatalogReturn();
      await returning;
      if (!selected()) return null;
    }
    _cancelCatalogRequest();
    final generation = ++_playRequestGeneration;
    final authored = authoredStillCurrent != null;
    if (authored) _transportCommandGeneration++;
    final transport = _transportCommandGeneration;
    final request = (generation: generation, transport: transport);
    bool current() =>
        _isCurrentPlayRequest(generation) &&
        (!authored ||
            transport == _transportCommandGeneration && authoredStillCurrent());
    final previous = _catalog;
    previous?.replacement = generation;
    try {
      await accountRetirement;
      if (!current()) return request;
      final replacingCatalog = _catalog != null;
      void claimSession() {
        if (replacingCatalog) _releaseCatalog();
        _mixPreview = null;
        _editedMixPreviewLoan = null;
        _playbackContext = context;
        _songPage = null;
        _originTrack = null;
      }

      if (!replacingCatalog) claimSession();
      _cancelContinuation();
      if (!authored) _transportCommandGeneration++;
      _playbackError = null;

      // Include the serialized clear in pending feedback, even on a cold start.
      _isResolvingSignedUrl = true;
      notifyListeners();

      // Stop/release the old session before waiting on signed URL resolution.
      // Otherwise Android keeps playing A while B is still preparing, which makes
      // the pause button appear to "stop A and start B" once the pending request
      // finally resolves.
      if (authored || replacingCatalog) {
        await _queueController.clearForPlaybackReplacement(current,
            onPreviewClear: replacingCatalog ? (_) => claimSession() : null);
      } else {
        await _queueController.pause();
        if (!current()) return request;
        await _queueController.engine.selectLegacyBackend();
        if (!current()) return request;
        await _queueController.setQueue(const []);
      }
    } catch (_) {
      if (_isCurrentPlayRequest(generation)) {
        _isResolvingSignedUrl = false;
        notifyListeners();
      }
      rethrow;
    } finally {
      // If the last Library tap was cancelled, return the parked queue
      // instead of leaving a rejected song selected.
      if (previous != null &&
          identical(_catalog, previous) &&
          previous.replacement == generation) {
        previous.replacement = null;
        _retireRejectedCopy();
      }
    }
    return request;
  }

  bool _isCurrentPlayRequest(int generation) {
    return !_disposed && generation == _playRequestGeneration;
  }

  bool _isCurrentAccount(int generation) =>
      !_disposed &&
      generation == _accountGeneration &&
      _accountRetirement == null;

  void _cancelPendingPlayRequests() {
    _queueController.engine.cancelPreparedRequests();
    _playRequestGeneration += 1;
    if (_isResolvingSignedUrl) {
      _isResolvingSignedUrl = false;
      notifyListeners();
    }
  }

  /// Starts [track] as the only item of a fresh listening queue and begins
  /// playing it.
  ///
  /// This is the shared empty-queue branch of [enqueue] and [playNext]: both
  /// mean "the user asked for this track by name and nothing is playing". The
  /// item is tagged [queueOriginManual] because a user command is user-built,
  /// not ambient listening state — routing it through [playQueue] would tag it
  /// `context` and sort it behind manual items (PR #448's origin semantics).
  ///
  /// It deliberately reuses the same generation-guarded replacement lifecycle as
  /// [playTrack] instead of inserting through [enqueueAll] and starting
  /// transport afterwards. The request token is taken *before* signed-URL
  /// resolution and re-checked after every await, so a `stop()`/`pause()` that
  /// arrives while the URL is still in flight cancels this start instead of
  /// being overridden by a late `play()` ([_isCurrentPlayRequest]). The same
  /// lifecycle stamps the attribution (a context-less manual track must not
  /// inherit a drained playlist's [playbackContext]), and [_resolveSignedUrls]
  /// keeps [isResolvingSignedUrl] and [playbackError] visible to listeners for
  /// the duration of resolution.
  Future<void> _startManualTrack(Map<String, dynamic> track) async {
    // The queue is empty, so there is no unplayed user queue to carry over.
    final request = await _beginPlaybackReplacement(context: null);
    if (request == null) return;
    final generation = request.generation;
    await _resolveSignedUrls(() async {
      await _startWithRecovery(() async {
        final item = markOrigin(
          await _sourceResolver.resolveTrack(track),
          queueOriginManual,
        );
        if (!_isCurrentPlayRequest(generation)) return;
        await _queueController.setQueue([item]);
        if (!_isCurrentPlayRequest(generation)) return;
        _persistAdmittedQueue();
        await _queueController.play();
      });
    }, generation: generation);
  }

  // A queue edit can own the next slot before its source has been signed.
  // Keep that work off the transport lane without letting Discovery pass it.
  Future<T> _resolveQueueEdit<T>(Future<T> Function() resolve,
      {bool manual = false}) async {
    // A signed Library pick can yield its turn to an admitted manual row.
    // Discovery, Jam and a candidate already loading must still be cancelled.
    final canYield = manual &&
        _endOfQueueMode == EndOfQueueMode.similarRadio &&
        _continuationAttempt != null &&
        !_queueController.engine.isPreparingQueueContinuation;
    if (_endOfQueueMode.radioSources != null && !canYield) {
      _retireLibraryEnd();
    }
    final account = _accountGeneration;
    _resolvingQueueEdits++;
    try {
      return await resolve();
    } finally {
      if (_accountGeneration == account) _resolvingQueueEdits--;
    }
  }

  void _acceptRadioRequests(_MixPreviewLoan loan, List<MediaItem> sources,
      {required bool next, required AuthSessionScope scope}) {
    loan.queue = _queueController.insertRadioRequests(loan.queue, sources,
        next: next, scope: scope);
    notifyListeners();
  }

  /// Adds [track] to the active listening queue after the current item and any
  /// already-queued manual items, before the context tail. If nothing is
  /// playing yet, starts a fresh queue with just this track and plays it. This
  /// is the "Add to queue" action; it operates on the real playing queue, not
  /// the separate Redis edit-queue.
  Future<void> enqueue(Map<String, dynamic> track) async {
    if (isQueueRadioLoan) {
      await _queueDuringRadio([track]);
      return;
    }
    final accountGeneration = _accountGeneration;
    if (_catalog != null || _openingCatalog != null) await leaveCatalog();
    await accountRetirement;
    if (!_isCurrentAccount(accountGeneration)) return;
    if (queue.isEmpty) {
      await _startManualTrack(track);
      return;
    }
    final item = markOrigin(
      await _resolveQueueEdit(() => _sourceResolver.resolveTrack(track),
          manual: true),
      queueOriginManual,
    );
    if (!_isCurrentAccount(accountGeneration)) return;
    await _queueController.insertIntoQueue(
      manualEnqueueIndex(queue, currentIndex),
      item,
      guard: () => _isCurrentAccount(accountGeneration),
    );
  }

  /// Admits a host-approved request into the canonical listening queue without
  /// starting transport. [stillCurrent] must bind the captured account auth
  /// session, Jam and designated host identity, and must never revive old work.
  Future<String> admitJamRequest({
    required String jamId,
    required String requestId,
    required Map<String, dynamic> track,
    required String expectedSessionId,
    required bool Function() stillCurrent,
  }) async {
    final generation = _queueController.sessionGeneration;
    final accountGeneration = _accountGeneration;
    if (jamId.trim().isEmpty ||
        jamId.length > 128 ||
        requestId.trim().isEmpty ||
        requestId.length > 128) {
      throw ArgumentError(
          'Jam and request IDs must be nonblank, at most 128 characters');
    }
    void checkCurrent() {
      if (_disposed ||
          accountGeneration != _accountGeneration ||
          _accountRetirement != null ||
          !stillCurrent() ||
          _queueController.sessionGeneration != generation ||
          snapshot.sessionId != expectedSessionId) {
        throw StateError('Jam admission is no longer current');
      }
    }

    checkCurrent();
    // Freeze the JSON track payload before the resolver's first await. Callers
    // may refresh/mutate their management snapshot while approval is pending.
    final frozenTrack = jsonDecode(jsonEncode(track)) as Map<String, dynamic>;
    final item = markOrigin(
      await _resolveQueueEdit(() => _sourceResolver.resolveTrack(frozenTrack)),
      queueOriginManual,
    );
    checkCurrent();
    return _queueController.admitJamRequest(
      jamId: jamId,
      requestId: requestId,
      item: item,
      expectedSessionId: expectedSessionId,
      stillCurrent: () {
        checkCurrent();
        return true;
      },
    );
  }

  /// Adds every track in [tracks] to the active listening queue as **manual**
  /// items, in the order given, skipping tracks already queued. Returns how
  /// many items were added.
  ///
  /// This exists because looping [enqueue] cannot express a bulk manual add.
  /// The whole batch is inserted at once, so every item carries [origin] and
  /// the batch stays contiguous, including when the queue is empty.
  ///
  /// It intentionally does not start or stop transport and does not stamp
  /// [playbackContext]: callers own the surrounding playback lifecycle.
  ///
  /// Resolution is one batched pass ([PlaybackSourceResolver.resolveQueue]), so
  /// the batch costs a single signed-URL request rather than one per track, and
  /// the insert is atomic: a resolution failure adds nothing rather than
  /// leaving a prefix of the batch queued.
  ///
  /// Dedupe is by backend track id against the queue as it is *now*, plus ids
  /// already claimed inside this batch.
  Future<int> enqueueAll(
    List<Map<String, dynamic>> tracks, {
    String origin = queueOriginManual,
  }) async {
    if (isQueueRadioLoan && origin == queueOriginManual) {
      return _queueDuringRadio(tracks, deduplicate: true);
    }
    final accountGeneration = _accountGeneration;
    if (tracks.isNotEmpty && (_catalog != null || _openingCatalog != null)) {
      await leaveCatalog();
    }
    await accountRetirement;
    if (!_isCurrentAccount(accountGeneration) || tracks.isEmpty) return 0;
    final pending = _unqueuedTracks(tracks, queue.map((item) => item.id));
    if (pending.isEmpty) return 0;

    final resolved = await _resolveQueueEdit(
        () => _sourceResolver.resolveQueue(pending),
        manual: origin == queueOriginManual);
    if (!_isCurrentAccount(accountGeneration)) return 0;
    final items = origin == queueOriginContext
        ? resolved
        : [for (final item in resolved) markOrigin(item, origin)];
    if (items.isEmpty) return 0;
    await _queueController.insertAllIntoQueue(
      manualEnqueueIndex(queue, currentIndex),
      items,
      guard: () => _isCurrentAccount(accountGeneration),
    );
    return _isCurrentAccount(accountGeneration) ? items.length : 0;
  }

  List<Map<String, dynamic>> _unqueuedTracks(
      List<Map<String, dynamic>> tracks, Iterable<String> ids) {
    final claimed = {for (final id in ids) id.trim()};
    return [
      for (final track in tracks)
        if (claimed.add(PlaybackSourceResolver.readTrackId(track).toString()))
          track
    ];
  }

  /// Inserts [track] to play immediately after the current item ("Play next").
  /// Starts a fresh queue with just this track and plays it when nothing is
  /// playing yet.
  Future<void> playNext(Map<String, dynamic> track) async {
    if (isQueueRadioLoan) {
      await _queueDuringRadio([track], next: true);
      return;
    }
    final accountGeneration = _accountGeneration;
    if (_catalog != null || _openingCatalog != null) await leaveCatalog();
    await accountRetirement;
    if (!_isCurrentAccount(accountGeneration)) return;
    if (queue.isEmpty) {
      // Identical to [enqueue]'s empty-queue branch: the user named this track,
      // so it is manual rather than context ambient state, and it must begin
      // playing through the guarded replacement lifecycle so an in-flight
      // stop/pause still wins.
      await _startManualTrack(track);
      return;
    }
    final item = markOrigin(
      await _resolveQueueEdit(() => _sourceResolver.resolveTrack(track),
          manual: true),
      queueOriginManual,
    );
    if (!_isCurrentAccount(accountGeneration)) return;
    await _queueController.insertIntoQueue((currentIndex ?? -1) + 1, item,
        guard: () => _isCurrentAccount(accountGeneration));
  }

  /// Runs [start], retrying it once for a stale/expired signed URL or according
  /// to the caller's [shouldRetry] policy. The retry re-resolves the queue from
  /// scratch — re-validating local artifacts and requesting fresh descriptors.
  Future<void> _startWithRecovery(Future<void> Function() start,
      {bool Function(Object)? shouldRetry}) async {
    try {
      await start();
    } catch (error) {
      if (!(shouldRetry ?? _isRecoverableObjectUrlFailure)(error)) rethrow;
      await start();
    }
  }

  bool _isRecoverableObjectUrlFailure(Object error) {
    final message = error.toString().toLowerCase();
    return message.contains('403') ||
        message.contains('forbidden') ||
        message.contains('expired') ||
        message.contains('signature') ||
        message.contains('accessdenied') ||
        message.contains('access denied');
  }

  Future<void> _resolveSignedUrls(
    Future<void> Function() action, {
    int? generation,
    bool Function()? stillCurrent,
    bool reportFailedRefreshRetirement = false,
  }) async {
    bool requestIsCurrent() =>
        generation == null || _isCurrentPlayRequest(generation);
    bool canPublish() => requestIsCurrent() && (stillCurrent?.call() ?? true);

    // A pause/stop, newer replacement, or auth retirement may have won during
    // the queue clear. Only the generation that owns pending feedback may
    // clear it; its auth scope need not still be current for cleanup.
    if (!canPublish()) {
      if (requestIsCurrent() && _isResolvingSignedUrl) {
        _isResolvingSignedUrl = false;
        notifyListeners();
      }
      return;
    }
    _isResolvingSignedUrl = true;
    _playbackError = null;
    notifyListeners();

    try {
      await action();
    } on SignedAudioUrlException catch (error) {
      if (!requestIsCurrent()) return;
      // A rejected refresh can revoke this Play's own auth, without a newer
      // Play or account taking over. The receipt is for feedback only.
      final failedRefresh =
          reportFailedRefreshRetirement && error.isFailedRefreshRetirement;
      if (!failedRefresh && !canPublish()) return;
      _playbackError = failedRefresh
          ? 'Your session expired. Sign in again to play this playlist.'
          : _userFacingPlaybackError(error);
      if (kDebugMode) {
        debugPrint('Playback URL resolution failed: ${error.code}');
      }
      rethrow;
    } catch (error) {
      if (!canPublish()) return;
      _playbackError = error is UnsupportedError || error is StateError
          ? error.toString()
          : 'Playback failed before audio could start.';
      if (kDebugMode) {
        debugPrint('Playback start failed: $error');
      }
      rethrow;
    } finally {
      if (requestIsCurrent()) {
        _isResolvingSignedUrl = false;
        notifyListeners();
      }
    }
  }

  String _userFacingPlaybackError(SignedAudioUrlException error) {
    if (error is PlaylistPlaybackUnavailable) return error.message;
    final code = error.code.toLowerCase();
    switch (code) {
      case 'audio_unavailable':
      case 'artifact_missing':
      case 'audio_unavailable_error':
      case 'object_unavailable':
        return 'Audio is unavailable for this track.';
      case 'playback_url_expired':
        return 'The playback link expired. Try playing the track again.';
      case 'track_not_found':
        return 'This track is no longer available.';
      case 'forbidden':
        return 'You do not have access to play this track.';
      default:
        return 'Could not prepare a signed playback URL.';
    }
  }

  @override
  Future<void> play() async {
    final returning = _catalog?.returning;
    if (returning != null && _drainingRadioEdits == null) return returning;
    if (_holdsReplacedTracks) await _adoptReplacedTracks();
    // Explicit Play takes over an ordinary Queue before renewal waits off-lane.
    // Close can still return an installed preview, but an uninstalled preview
    // can no longer cancel or restore over this ordinary Play.
    final preview = _mixPreview;
    if (!_queueController.isMixPreviewQueue &&
        ((preview != null && preview.installedIncarnation == null) ||
            _mixPreviewCaptureRequest == _playRequestGeneration)) {
      _playRequestGeneration++;
      _mixPreview = null;
      _editedMixPreviewLoan = null;
    }
    final selected = snapshot;
    final priorRefusal = _currentResumeRefusal;
    final nativeSelected = _queueController.engine.usesNativeBackend;
    final preparedTarget = _queueController.capturePreparedPlayTarget();
    final renewing = _queueController.capturePlayDuringSourceRenewal(selected);
    final incumbent = renewing == null ? null : selected.currentMediaItem;
    final incumbentScope = incumbent == null
        ? null
        : signedSourceBindingForItem(incumbent)?.authScope;
    _cancelContinuation(transportOnly: true);
    final commandGeneration = ++_transportCommandGeneration;
    final playRequest = _playRequestGeneration;
    final account = _accountGeneration;
    final signedSelection = _queueController.signedSelectionRevision;
    bool stillOrdinary() =>
        _isCurrentAccount(account) &&
        commandGeneration == _transportCommandGeneration &&
        playRequest == _playRequestGeneration &&
        signedSelection == _queueController.signedSelectionRevision &&
        (incumbentScope?.isCurrent ?? true);
    await accountRetirement;
    if (!stillOrdinary()) return;
    if (nativeSelected) {
      if (preparedTarget != null) {
        await _queueController.play(
            guard: () => stillOrdinary() && preparedTarget());
      }
      return;
    }
    if (!_queueController.session.continuationAllowed) {
      final target = await _renewAuthoredTarget(selected, stillOrdinary);
      if (target != null) {
        await _playAuthoredWithRecovery(stillOrdinary, target);
      }
      return;
    }
    final settled = renewing == null ? null : await renewing;
    bool ownsSettlement() => stillOrdinary() && (settled?.isCurrent() ?? true);
    if (renewing != null && (settled == null || !ownsSettlement())) return;
    final refusal = settled?.refusal;
    if (refusal != null) {
      _publishOrdinaryResumeRefusal(refusal, ownsSettlement);
      throw refusal;
    }

    var target = await _playTarget(
      ownsSettlement,
      sourceAlreadyRenewed: settled != null,
    );
    var canRecover = true;
    while (target != null) {
      final attempt = target;
      bool expired() =>
          attempt.expiresAt?.isAfter(_signedAudioUrlService.grantNow()) ==
          false;
      bool canPlay() => attempt.current() && !expired();
      if (canPlay()) {
        try {
          await _queueController.play(guard: canPlay);
        } catch (error) {
          if (!canRecover || !_isRecoverableObjectUrlFailure(error)) rethrow;
          if (canPlay()) {
            canRecover = false;
            target = await _playTarget(stillOrdinary, forceRefresh: true);
            continue;
          }
        }
      }
      // Expiry is not a superseded intent. Report it only for the still-owned
      // selection, without allowing it to start or spin through renewal.
      if (!attempt.current()) return;
      if (!_queueController.engine.isPlaying) {
        if (expired()) {
          _refuseExpiredOrdinaryResume(attempt.trackId, attempt.current);
        }
      } else if (priorRefusal != null &&
          identical(_currentResumeRefusal?.error, priorRefusal.error)) {
        _playbackError = null;
        notifyListeners();
      }
      return;
    }
  }

  Future<void> _playAuthoredWithRecovery(
      bool Function() requestCurrent, bool Function() target) async {
    final renewedCues = <String>{};
    var current = target;
    while (current()) {
      try {
        await _queueController.play(guard: current);
        return;
      } on AuthoredSeekRejection catch (rejection) {
        if (!current()) return;
        if (!renewedCues.add(rejection.cueId)) rethrow;
        final renewed = await _renewAuthoredTarget(snapshot, requestCurrent,
            rejectedCueId: rejection.cueId);
        if (renewed == null) {
          if (current()) rethrow;
          return;
        }
        current = renewed;
      }
    }
  }

  Future<bool Function()?> _renewAuthoredTarget(
      PlaybackSnapshot arrangement, bool Function() guard,
      {String? rejectedCueId}) async {
    final captured = _queueController.captureAuthoredSourceTarget(arrangement);
    if (captured == null || !guard()) return null;
    final scope = _signedAudioUrlService.captureRequestScope();
    AuthSessionScope? itemScope(MediaItem item) =>
        authoredPlaybackScopeForItem(item) ??
        signedSourceBindingForItem(item)?.authScope;

    final refresh = <int, int>{};
    for (final entry in captured.demand.entries) {
      final item = entry.value.item;
      if (rejectedCueId != null && entry.value.cueId != rejectedCueId) continue;
      if (localArtifactPath(item) != null) continue;
      final id = int.tryParse(item.id);
      if (id == null || id <= 0) continue;
      final expiry = item.extras?['expiresAt'];
      final parsed = expiry is String ? DateTime.tryParse(expiry) : null;
      if (rejectedCueId != null ||
          (parsed != null &&
              SignedAudioDescriptor(trackId: id, url: '', expiresAt: parsed)
                  .shouldRefreshSoon())) {
        refresh[entry.key] = id;
      }
    }
    bool canPlay(int generation) =>
        guard() &&
        (scope?.isCurrent ?? true) &&
        !_queueController.session.continuationAllowed &&
        generation == _queueController.queueSourceGeneration &&
        snapshot.sessionId == arrangement.sessionId &&
        captured.demand.values
            .every((entry) => itemScope(entry.item)?.isCurrent ?? true);
    final generation = _queueController.queueSourceGeneration;
    bool current() => canPlay(generation) && captured.isCurrent();
    if (!current()) return null;
    if (refresh.isEmpty) {
      return rejectedCueId == null ? () => canPlay(generation) : null;
    }

    final incumbentClips = {
      for (final clip in _queueController.engine.model.clips) clip.id: clip,
    };
    AuthSessionScope? admitted;
    for (final index in refresh.keys) {
      admitted = itemScope(captured.demand[index]!.item);
      if (admitted != null) break;
    }
    final Map<int, SignedAudioDescriptor> descriptors;
    try {
      descriptors = await _signedAudioUrlService.availableDescriptors(
          refresh.values,
          stillCurrent: current,
          scope: admitted ?? scope);
    } catch (_) {
      if (!current()) return null;
      rethrow;
    }
    if (!current()) return null;
    final changes = <int, ({MediaItem item, bool differentRendition})>{};
    for (final entry in refresh.entries) {
      final descriptor = descriptors[entry.value];
      final demand = captured.demand[entry.key]!;
      final item = demand.item;
      final ({MediaItem item, bool differentRendition}) replacement;
      if (descriptor == null) {
        // Only a validated explicit missing-audio row can omit a descriptor.
        // Keep the occurrence but do not retain the retired signing grant.
        final extras = Map<String, dynamic>.of(item.extras ?? const {})
          ..remove('url')
          ..remove('expiresAt')
          ..['audioUnavailable'] = true;
        replacement =
            (item: item.copyWith(extras: extras), differentRendition: false);
        copyPlaybackAnalysisOrigin(item, replacement.item);
      } else {
        final incumbent = incumbentClips[demand.cueId];
        if (incumbent == null) return null;
        requireMatchingAuthoredRendition(incumbent, descriptor);
        replacement = _withRenewedDescriptor(item, descriptor);
      }
      bindAuthoredPlaybackScope(replacement.item, itemScope(item) ?? scope);
      changes[entry.key] = replacement;
    }
    if (arrangement.cues.every((cue) =>
        (changes[cue.queueIndex]?.item ?? cue.mediaItem)
            .extras?['audioUnavailable'] ==
        true)) {
      throw const SignedAudioUrlException(
          code: 'AUDIO_UNAVAILABLE',
          message: 'None of the arrangement clips have available audio.');
    }
    bool grantsAreCurrent() => descriptors.values.every(
        (descriptor) => descriptor.sourceBinding?.authScope.isCurrent ?? true);
    bool canInstall() => current() && grantsAreCurrent();
    final installed =
        await _queueController.renewAuthoredSources(changes, guard: canInstall);
    return installed == null
        ? null
        : () => canPlay(installed) && grantsAreCurrent();
  }

  /// Capture the exact ordinary selection before URL I/O; only a successful
  /// guarded replacement can transfer Play authority to a renewed item.
  Future<_OrdinaryPlayTarget?> _playTarget(bool Function() stillOrdinary,
      {bool forceRefresh = false, bool sourceAlreadyRenewed = false}) async {
    final selected = snapshot;
    final item = selected.currentMediaItem;
    final index = selected.currentQueueIndex;
    final trackId = item == null ? null : int.tryParse(item.id);
    final account = _accountGeneration;
    final sourceGeneration = _queueController.queueSourceGeneration;
    final arrangement = !_queueController.session.continuationAllowed;
    final sessionGeneration = _queueController.sessionGeneration;
    final session = _queueController.session;
    final model = _queueController.engine.model;
    final admittedScope =
        item == null ? null : signedSourceBindingForItem(item)?.authScope;
    bool ownsSelection(
        int generation, MixSession targetSession, TimelineModel targetModel) {
      final live = snapshot;
      // A renewed descriptor may be legacy/unbound; it cannot clear the
      // authentication fence already captured by the Play request.
      if (!stillOrdinary() ||
          !(admittedScope?.isCurrent ?? true) ||
          generation != _queueController.queueSourceGeneration) {
        return false;
      }
      if (arrangement) {
        // Passive dominance may promote the louder overlap peer without
        // changing the accepted arrangement or this explicit Play intent.
        if (sessionGeneration != _queueController.sessionGeneration ||
            !identical(targetSession, _queueController.session) ||
            !identical(targetModel, _queueController.engine.model) ||
            live.sessionId != selected.sessionId) {
          return false;
        }
      } else if (live.currentCueId != selected.currentCueId ||
          live.currentQueueIndex != index) {
        return false;
      }
      if (index == null) return live.currentMediaItem == null;
      final liveQueue = queue;
      if (index < 0 || index >= liveQueue.length) return false;
      final liveItem = liveQueue[index];
      return (arrangement || identical(live.currentMediaItem, liveItem)) &&
          (signedSourceBindingForItem(liveItem)?.authScope.isCurrent ?? true);
    }

    bool current() => ownsSelection(sourceGeneration, session, model);
    bool canPlayCurrent() =>
        current() &&
        (index == null ||
            playbackSourceAuthorityForItem(queue[index])?.call() != false);
    _OrdinaryPlayTarget currentTarget([DateTime? expiresAt]) =>
        (current: canPlayCurrent, expiresAt: expiresAt, trackId: trackId);
    if (!current()) return null;
    // A local-backed item plays from an on-device file and never expires, so it
    // must never trigger a signed-URL refresh (which would hit the network and,
    // when offline, mask the real failure).
    if (item == null ||
        index == null ||
        localArtifactPath(item) != null ||
        trackId == null ||
        trackId <= 0) {
      return currentTarget();
    }
    final expiresAt = item.extras?['expiresAt'];
    final parsed = expiresAt is String ? DateTime.tryParse(expiresAt) : null;
    if (sourceAlreadyRenewed ||
        (!forceRefresh &&
            (parsed == null ||
                !SignedAudioDescriptor(
                        trackId: trackId, url: '', expiresAt: parsed)
                    .shouldRefreshSoon(
                        now: _signedAudioUrlService.grantNow())))) {
      return currentTarget(parsed);
    }

    final SignedAudioDescriptor descriptor;
    try {
      descriptor = await _signedAudioUrlService.requireDescriptor(trackId);
    } on SignedAudioUrlException catch (error) {
      if (!current() || error.code == 'PLAYBACK_URL_REQUEST_RETIRED') {
        return null;
      }
      if (error.code == 'PLAYBACK_URL_EXPIRED' && error.trackId == trackId) {
        _publishOrdinaryResumeRefusal(error, current);
      }
      rethrow;
    }
    // A joined Play or newer Pause retires transport, not acknowledged bytes.
    // Keep the existing rendition fence. A legacy incumbent may be replaced
    // by a genuinely fresh issue, but only the new issuer can admit its URL.
    bool canPublish() =>
        _isCurrentAccount(account) &&
        (admittedScope?.isCurrent ?? true) &&
        (descriptor.sourceBinding?.authScope.isCurrent ?? true) &&
        (descriptor.issuer?.isCurrent() ?? true);
    bool canInstall() => current() && canPublish();
    if (!canInstall()) return null;
    final int? installed;
    try {
      installed = await _queueController.renewQueueItemSource(
        index,
        (live) => _withRenewedDescriptor(live, descriptor),
        guard: canInstall,
        canPublish: canPublish,
        descriptor: descriptor,
      );
    } on QueueSourceRenewalRefusal catch (error) {
      bool ownsRefusal() => stillOrdinary() && error.isCurrent();
      if (!ownsRefusal()) return null;
      _publishOrdinaryResumeRefusal(error, ownsRefusal);
      rethrow;
    } on SignedAudioUrlException catch (error) {
      if (error.code == 'PLAYBACK_RENDITION_UNVERIFIED') {
        if (!canInstall()) return null;
        _publishOrdinaryResumeRefusal(error, canInstall);
      }
      rethrow;
    }
    final generation = installed;
    if (generation == null) return null;
    final renewedSession = _queueController.session;
    final renewedModel = _queueController.engine.model;
    return (
      current: () =>
          canPublish() &&
          ownsSelection(generation, renewedSession, renewedModel),
      expiresAt: descriptor.expiresAt,
      trackId: trackId,
    );
  }

  ({MediaItem item, bool differentRendition}) _withRenewedDescriptor(
      MediaItem item, SignedAudioDescriptor descriptor) {
    final previous = signedSourceBindingForItem(item);
    final renewed = descriptor.sourceBinding;
    // An unbound/legacy URL refresh is not evidence of different bytes.
    final differentRendition = previous != null &&
        renewed != null &&
        previous.sourceRevision != renewed.sourceRevision;
    final extras = Map<String, dynamic>.from(item.extras ?? const {});
    if (differentRendition) {
      for (final key in const [
        ..._analysisFields,
        'analysisRef',
        'analysisVersion',
        'analysis_version',
        'analysis_updated_at_us',
      ]) {
        extras.remove(key);
      }
    }
    extras['url'] = descriptor.url;
    extras['expiresAt'] = descriptor.expiresAt.toIso8601String();
    if (descriptor.contentType != null) {
      extras['contentType'] = descriptor.contentType;
    }
    if (descriptor.sizeBytes != null) {
      extras['sizeBytes'] = descriptor.sizeBytes;
    }
    if (descriptor.codec != null) {
      extras['codec'] = descriptor.codec;
    }
    if (descriptor.bitrateKbps != null) {
      extras['bitrateKbps'] = descriptor.bitrateKbps;
    }
    if (descriptor.sampleRateHz != null) {
      extras['sampleRateHz'] = descriptor.sampleRateHz;
    }
    if (descriptor.channels != null) {
      extras['channels'] = descriptor.channels;
    }
    if (descriptor.etag != null) {
      extras['etag'] = descriptor.etag;
    }
    if (descriptor.storageKeyVersion != null) {
      extras['storageKeyVersion'] = descriptor.storageKeyVersion;
    }

    final refreshed =
        bindRemotePlaybackItem(item.copyWith(extras: extras), descriptor);
    if (!differentRendition) copyPlaybackAnalysisOrigin(item, refreshed);
    return (item: refreshed, differentRendition: differentRendition);
  }

  /// The Library keeps [copy] where it kept track [from]. The queue plays the
  /// new one in its place, and so does any list read before that.
  Future<void> replaceTrack(int from, Map<String, dynamic> copy) {
    _sourceResolver.replaceTrack(from, copy);
    if (_originTrack == from) {
      _originTrack = PlaybackSourceResolver.readTrackId(copy);
      _songPage = null;
    }
    return _adoptReplacedTracks();
  }

  bool _adoptingTracks = false;

  // A loan plays over a queue it will hand back, and an arrangement was made
  // for the old audio. Neither is changed under the listener.
  bool get _holdsReplacedTracks =>
      _catalog == null &&
      _openingCatalog == null &&
      _mixPreview == null &&
      _queueController.session.continuationAllowed &&
      queue.any((item) => _sourceResolver.isReplaced(item.id));

  Future<void> _adoptReplacedTracks() async {
    if (_adoptingTracks || !_holdsReplacedTracks) return;
    _adoptingTracks = true;
    final account = _accountGeneration;
    try {
      final copies = <String, MediaItem>{};
      for (final item in queue) {
        if (!_sourceResolver.isReplaced(item.id) ||
            copies.containsKey(item.id)) {
          continue;
        }
        copies[item.id] = await _sourceResolver.resolveTrack({'id': item.id});
        if (!_isCurrentAccount(account)) return;
      }
      await _queueController.replaceCopies((live) {
        final copy = copies[live.id];
        return copy == null ? null : markOrigin(copy, itemOrigin(live));
      }, guard: () => _isCurrentAccount(account) && _holdsReplacedTracks);
    } catch (_) {
      // The old link plays for as long as it lasts. Play asks again.
    } finally {
      _adoptingTracks = false;
    }
  }

  Future<void> refreshTrackAnalysis(
    String trackId,
    TrackAnalysis analysis,
  ) =>
      refreshTrackAnalyses({trackId: analysis});

  PlaybackAnalysisOrigin captureTrackAnalysisOrigin(
    String trackId,
    AuthSessionScope scope,
  ) {
    final account = _accountGeneration;
    final incarnation = _queueController.queueIncarnation;
    if (!scope.isCurrent || !_isCurrentAccount(account)) {
      return PlaybackAnalysisOrigin.none;
    }
    final captured = <String,
        ({
      String id,
      SignedAudioSourceBinding? source,
      String? localPath,
      bool prepared
    })>{};
    final items = _queueController.queue;
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final occurrence = _queueController.session.clipAt(i);
      if (occurrence != null && _mediaItemMatchesAnalysisTrack(item, trackId)) {
        captured[occurrence.queueItemId] = (
          id: item.id,
          source: signedSourceBindingForItem(item),
          localPath: localArtifactPath(item),
          prepared: item.extras?['preparedAudio'] == true,
        );
      }
    }
    return PlaybackAnalysisOrigin(captured.keys, (queueItemId, live) {
      final before = captured[queueItemId];
      if (before == null ||
          !_isCurrentAccount(account) ||
          !scope.isCurrent ||
          incarnation != _queueController.queueIncarnation ||
          before.id != live.id ||
          !_mediaItemMatchesAnalysisTrack(live, trackId) ||
          before.localPath != localArtifactPath(live) ||
          before.prepared != (live.extras?['preparedAudio'] == true)) {
        return false;
      }
      final current = signedSourceBindingForItem(live);
      // Unbound remote URLs may renew without evidence of different bytes.
      return before.source?.sourceRevision == current?.sourceRevision &&
          (before.source?.authScope.isCurrent ?? true) &&
          (current?.authScope.isCurrent ?? true);
    });
  }

  Future<void> refreshCapturedTrackAnalyses(
    Map<String, PlaybackAnalysisUpdate> updatesByOccurrence,
  ) async {
    if (updatesByOccurrence.isEmpty) return;
    final account = _accountGeneration;
    await _queueController.refreshQueueAnalysis((occurrence, _, live) {
      final update = updatesByOccurrence[occurrence];
      if (update == null || !update.origin.allows(occurrence, live)) {
        return null;
      }
      return _mediaItemWithAnalysis(live, update.trackId, update.analysis,
          origin: update.origin);
    }, guard: () => _isCurrentAccount(account));
  }

  Future<void> refreshTrackAnalyses(
    Map<String, TrackAnalysis> analysesByTrackId,
  ) async {
    if (analysesByTrackId.isEmpty || queue.isEmpty) return;
    final normalizedAnalyses = <String, TrackAnalysis>{};
    for (final entry in analysesByTrackId.entries) {
      final trackId = entry.key.trim();
      if (trackId.isNotEmpty) normalizedAnalyses[trackId] = entry.value;
    }
    if (normalizedAnalyses.isEmpty) return;

    final account = _accountGeneration;
    bool ownsAccount() => _isCurrentAccount(account);
    if (!ownsAccount()) return;
    await _queueController.refreshQueueAnalysis((_, captured, live) {
      if (!_sameAnalysisSource(captured, live)) return null;
      for (final entry in normalizedAnalyses.entries) {
        if (_mediaItemMatchesAnalysisTrack(captured, entry.key) &&
            _mediaItemMatchesAnalysisTrack(live, entry.key)) {
          return _mediaItemWithAnalysis(live, entry.key, entry.value);
        }
      }
      return null;
    }, guard: ownsAccount);
  }

  bool _sameAnalysisSource(MediaItem captured, MediaItem live) {
    if (captured.id != live.id ||
        captured.extras?['audioUnavailable'] == true ||
        live.extras?['audioUnavailable'] == true) {
      return false;
    }
    final before = signedSourceBindingForItem(captured);
    final current = signedSourceBindingForItem(live);
    if (before != null || current != null) {
      return before != null &&
          current != null &&
          before.authScope.isCurrent &&
          current.authScope.isCurrent &&
          before.sourceRevision == current.sourceRevision;
    }
    // Local and legacy rows have no signed binding. Do not carry an analysis
    // request across a changed playback URI without rendition evidence.
    return audioSourceUriForItem(captured) == audioSourceUriForItem(live);
  }

  bool _mediaItemMatchesAnalysisTrack(MediaItem item, String trackId) {
    if (item.id == trackId) return true;
    final extras = item.extras ?? const <String, dynamic>{};
    return extras['analysisRef']?.toString() == trackId ||
        extras['trackId']?.toString() == trackId ||
        extras['track_id']?.toString() == trackId;
  }

  static const _analysisFields = [
    'analysisStatus',
    'analysis_status',
    'analysisSummary',
    'analysis_summary',
    'analysisOverrides',
    'analysis_overrides',
    'analysisUpdatedAt',
    'analysis_updated_at',
    'analysisOverrideRevision',
    'analysis_override_revision',
    'analysisOverrideUpdatedAt',
    'analysis_override_updated_at',
  ];

  MediaItem _mediaItemWithAnalysis(
    MediaItem item,
    String trackId,
    TrackAnalysis analysis, {
    PlaybackAnalysisOrigin? origin,
  }) {
    final extras = Map<String, dynamic>.from(item.extras ?? const {});
    extras['analysisRef'] = trackId;
    for (final key in _analysisFields) {
      extras.remove(key);
    }
    extras.addAll(
      trackAnalysisFields(
        analysis,
        summarySerializer: (summary) =>
            compactAnalysisSummary(summary.toJson()),
        overridesSerializer: (overrides) =>
            compactAnalysisOverrides(overrides?.toJson()) ?? const {},
      ),
    );
    final updated =
        copyPlaybackSourceBinding(item, item.copyWith(extras: extras));
    setPlaybackAnalysisOrigin(updated, origin);
    return updated;
  }

  @override
  Future<void> pause() async {
    final returning = _catalog?.returning;
    if (returning != null && _drainingRadioEdits == null) {
      _cancelCatalogRequest(keepQueueEdits: true);
      return returning;
    }
    _mixPreview?.resumeListening = false;
    _cancelContinuation(transportOnly: true);
    _transportCommandGeneration++;
    _cancelPendingPlayRequests();
    await _queueController.pause();
  }

  Future<void> stop() async {
    if (_catalog != null && _drainingRadioEdits == null) return leaveCatalog();
    final stopEpoch = ++_playAlongStopEpoch;
    _playAlongStopping = stopEpoch;
    _cancelContinuation();
    // Stop also revokes the preview's right to restore a playing snapshot.
    _mixPreview = null;
    _editedMixPreviewLoan = null;
    _transportCommandGeneration++;
    _cancelPendingPlayRequests();
    try {
      await _queueController.stop();
      // Explicit stop/account changes end native asset ownership. The saved
      // canonical document stays intact; subsequent play must prepare it again.
      await _queueController.engine.selectLegacyBackend();
    } finally {
      if (_playAlongStopping == stopEpoch) _playAlongStopping = null;
    }
  }

  Future<void> seek(Duration position) {
    _cancelContinuation(transportOnly: true);
    // Revoke submitted recording leases at intent, before this command waits
    // behind a native gain acknowledgement in the controller queue.
    _transportCommandGeneration++;
    return _queueController.seek(position);
  }

  /// A desktop slider is bound to the occurrence that accepted its gesture,
  /// even when it has no Play Along descriptor. Recheck when the command lane
  /// actually grants access to the clock; an ahead-of-us Next can still be
  /// pending at pointer-up. A refused gesture does not alter transport state.
  Future<bool> seekDesktopSlider(Duration position, PlaybackSnapshot selected,
      {required int transportGeneration,
      required bool Function() stillCurrent}) {
    return _queueController.seekSelectedLocal(position, stillCurrent: () {
      final current = snapshot;
      return !_disposed &&
          !isResolvingSignedUrl &&
          transportGeneration == _transportCommandGeneration &&
          current.sessionId == selected.sessionId &&
          current.currentCueId == selected.currentCueId &&
          current.currentMediaItem != null &&
          identical(current.currentMediaItem, selected.currentMediaItem) &&
          !position.isNegative &&
          position <= current.localDuration &&
          stillCurrent();
    }, onAdmitted: () {
      _transportCommandGeneration++;
      _cancelContinuation(transportOnly: true);
    });
  }

  Future<void> beginLocalScrub() {
    _cancelContinuation(transportOnly: true);
    _transportCommandGeneration++;
    return _queueController.beginLocalScrub();
  }

  Future<void> updateLocalScrub(Duration position) {
    _transportCommandGeneration++;
    return _queueController.updateLocalScrub(position);
  }

  Future<void> endLocalScrub(Duration position) {
    _transportCommandGeneration++;
    return _queueController.endLocalScrub(position);
  }

  Future<void> skipToNext() async {
    final buffer = _catalog;
    if (buffer != null) {
      if (_catalogIntent?.installed != false) await _advanceCatalog(buffer);
      return;
    }
    // A second headset Next can arrive after Pause but before the new row
    // exists. It has no ordinary successor and must not revoke that handoff.
    if (!_queueController.canSkipNext &&
        _endOfQueueMode == EndOfQueueMode.contextRadio &&
        _continuationAttempt != null) {
      return;
    }
    if (!_queueController.canSkipNext && _canSkipToRadio) {
      final page = recommendations;
      if (page == null) return;
      _cancelContinuation();
      final command = ++_transportCommandGeneration;
      final play = _playRequestGeneration;
      final revision = page.revision;
      bool current() =>
          !_disposed &&
          command == _transportCommandGeneration &&
          play == _playRequestGeneration &&
          _accountRetirement == null &&
          _resolvingQueueEdits == 0 &&
          identical(page, recommendations) &&
          page.revision == revision;
      final parking = _continuationAttempt = Object();
      Object? event;
      try {
        event = await _queueController.parkRadioNext(current);
        if (event != null && current()) {
          await _continueRecommendations(event, resumeIfEmpty: true);
        }
      } finally {
        if (identical(parking, _continuationAttempt)) {
          _continuationAttempt = null;
        }
        if (event != null && _queueController.isCurrentExhaustion(event)) {
          _queueController.cancelContinuation();
        }
      }
      return;
    }
    _cancelCatalogRequest();
    await _queueController.skipToNext(claimResume: () {
      _cancelContinuation();
      final command = ++_transportCommandGeneration;
      final playRequest = _playRequestGeneration;
      return () =>
          !_disposed &&
          _accountRetirement == null &&
          command == _transportCommandGeneration &&
          playRequest == _playRequestGeneration;
    });
  }

  Future<void> skipToPrevious() async {
    _cancelContinuation();
    _transportCommandGeneration++;
    await _queueController.skipToPrevious();
  }

  /// Previous-button behavior: restart the current track when more than 3s in,
  /// otherwise skip to the previous track (see [previousAction]).
  Future<void> previous() async {
    switch (previousAction(position.inMilliseconds)) {
      case PreviousAction.restart:
        await seek(Duration.zero);
      case PreviousAction.skip:
        await skipToPrevious();
    }
  }

  /// Rebuilds the last persisted listening queue on startup: it restores the
  /// queue at the saved index, seeks to the saved position, and stays PAUSED
  /// (never auto-plays). Remote items are re-resolved through the source
  /// resolver so their signed URLs are fresh. Empty/absent saved state is a
  /// no-op ([hasTrack] stays false) and any restore failure is swallowed so it
  /// can never surface as a [playbackError] or crash startup.
  ///
  /// Auto-continuation and the snapshot (#352 x #339): a continuation segment is
  /// part of the real listening queue, so it is snapshotted and restored like
  /// any other item — dropping it would lose whatever is currently playing. What
  /// it is *not* is user-built, so the per-item origin marker is persisted too
  /// (see `mediaItemToPlaybackJson`) and restamped here. A restored queue
  /// therefore comes back still labelled "Auto-continuation" in the queue
  /// screen rather than masquerading as a queue the listener assembled.
  Future<void> restore() async {
    final store = _persistence;
    if (store == null) return;
    final accountGeneration = _accountGeneration;
    final playGeneration = _playRequestGeneration;
    final transportGeneration = _transportCommandGeneration;
    bool current() =>
        _isCurrentAccount(accountGeneration) &&
        _isCurrentPlayRequest(playGeneration) &&
        transportGeneration == _transportCommandGeneration &&
        !_persistenceDirty;

    _savedQueueWaits = true;
    try {
      await accountRetirement;
      if (!current()) return;
      var snapshot = await store.load();
      if (snapshot.isEmpty) _savedQueueWaits = false;
      if (!current() || snapshot.isEmpty) return;
      final authored = snapshot.session?.continuationAllowed == false;
      final scope =
          authored ? _signedAudioUrlService.captureRequestScope() : null;
      bool restoreCurrent() => current() && (scope?.isCurrent ?? true);
      final prepared =
          snapshot.session?.clips.any((clip) => clip.stemEdits != null) == true;
      Map<int, Duration> downloadDurations() => {
            for (final (i, track) in snapshot.tracks.indexed)
              if (savedPlaylistDownloadDuration(track)
                  case final Duration duration)
                i: duration,
          };
      var savedDownloadDurations = downloadDurations();
      final List<MediaItem> resolved;
      if (prepared) {
        resolved = await _preparedMediaItems(snapshot.tracks);
      } else if (authored) {
        // An arrangement was made for the audio it names, so its rows neither
        // leave nor change.
        resolved = await _sourceResolver.resolveQueue(snapshot.tracks,
            startIndex: snapshot.currentIndex,
            keepUnavailableClips: true,
            stillCurrent: restoreCurrent,
            savedPlaylistDownloadDurations: savedDownloadDurations);
      } else {
        final saved = await _sourceResolver.resolveSavedQueue(snapshot.tracks,
            startIndex: snapshot.currentIndex,
            stillCurrent: restoreCurrent,
            savedPlaylistDownloadDurations: savedDownloadDurations);
        if (!restoreCurrent() || saved.items.isEmpty) return;
        resolved = saved.items;
        snapshot = snapshot.playableAs(resolved, saved.rows);
        savedDownloadDurations = downloadDurations();
      }
      if (!restoreCurrent() || resolved.length != snapshot.tracks.length) {
        return;
      }
      MediaItem restoreRow(int index) {
        var row = resolved[index];
        final clip = authored ? snapshot.session?.clipAt(index) : null;
        // A silent row has no extent to re-prove. Normalize it against the
        // saved geometry rather than the rounded track payload.
        if (clip != null && row.extras?['audioUnavailable'] == true) {
          row = row.copyWith(
              duration: Duration(milliseconds: clip.sourceDurationMs));
        }
        return _withPersistedOrigin(row, snapshot.tracks[index]);
      }

      final items = List.generate(resolved.length, restoreRow);
      if (items.isEmpty) return;
      final index = snapshot.currentIndex.clamp(0, items.length - 1);
      var restoredSession = snapshot.session;
      if (restoredSession != null) {
        final lostPlaylistDurations = <int, int>{
          if (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS)
            for (final (i, track) in snapshot.tracks.indexed)
              if (track['playlistDurationMs'] case final int ms
                  when ms > 0 &&
                      ms % 1000 != 0 &&
                      ms ~/ 1000 == track['duration'] &&
                      items[i].extras?['audioUnavailable'] != true &&
                      items[i].extras?['playlistDurationMs'] != ms)
                i: ms,
          for (final entry in savedDownloadDurations.entries)
            if (items[entry.key].extras?['audioUnavailable'] != true &&
                playlistDownloadDurationForItem(items[entry.key]) !=
                    entry.value &&
                items[entry.key].duration != entry.value)
              entry.key: entry.value.inMilliseconds,
        };
        if (lostPlaylistDurations.isNotEmpty) {
          if (snapshot.shuffleEnabled) return;
          final downgraded = restoredSession.restorePlaylistDurationDowngrade(
              items, lostPlaylistDurations,
              selectedIndex: index, localPositionMs: snapshot.positionMs);
          // No safe automatic restore for authored/incompatible geometry or
          // a position in a missing tail. Leave the durable checkpoint alone.
          if (downgraded == null) return;
          restoredSession = downgraded;
        }
      }
      await _queueController.restoreQueue(
        items,
        checkpoint: snapshot,
        session: restoredSession,
        guard: restoreCurrent,
      );
    } catch (error) {
      // A failed restore leaves the player empty; the queue is re-resolved on
      // the next explicit play. Never turn this into a user-facing error.
      if (kDebugMode) {
        debugPrint('Queue restore failed: $error');
      }
    } finally {
      // The load/restore decision is complete, including empty and failure
      // paths. Future queue changes may now persist, including an empty queue
      // that deliberately clears stale storage.
      if (accountGeneration == _accountGeneration) _persistenceReady = true;
      if (accountGeneration == _accountGeneration && _persistenceDirty) {
        _persistQueue();
      }
    }
  }

  /// Drives the ordinary, nonempty install lane in mounted Queue fixtures
  /// without bypassing startup restore admission or publishing a clear first.
  @visibleForTesting
  Future<bool> installResolvedQueueForTesting(
          List<MediaItem> items, MixSession session) =>
      _queueController.setQueue(items, session: session);

  /// Restamps the persisted queue-item origin onto a re-resolved item.
  ///
  /// The source resolver rebuilds extras from the track payload and only owns
  /// the fields it resolves (URLs, artwork, analysis), so the origin annotation
  /// has to be re-applied from the snapshot row it came from.
  MediaItem _withPersistedOrigin(MediaItem item, Map<String, dynamic> track) {
    final origin = track['itemOrigin'];
    if (origin is! String || origin.isEmpty) return item;
    return markOrigin(item, origin);
  }

  /// Fire-and-forget persistence of the current queue/index/position. A no-op
  /// when no store is configured or when nothing is queued (which clears any
  /// stale saved state).
  void _persistQueue({bool isStartupSeed = false}) {
    final store = _persistence;
    if (store == null || _accountPersistenceSuppressed) return;
    if (_queueController.isMixPreviewQueue) return;
    if (queue.isNotEmpty) _savedQueueWaits = false;
    if (!_persistenceReady) {
      if (!isStartupSeed) _persistenceDirty = true;
      return;
    }

    // A deferred startup write can now run against an admitted listening Queue.
    _persistenceDirty = false;
    _persistenceTimer?.cancel();
    _persistenceTimer = Timer(_persistenceDebounce, _flushPersistence);
  }

  void _flushPersistence() {
    _persistenceTimer?.cancel();
    _persistenceTimer = null;
    final store = _persistence;
    if (store == null || !_persistenceReady || _accountPersistenceSuppressed) {
      return;
    }
    if (_queueController.isMixPreviewQueue ||
        !_queueController.canPersistQueueGeometry) {
      return;
    }
    final currentQueue = queue;
    if (currentQueue.isEmpty && _savedQueueWaits) return;
    final accepted = _queueController.snapshot;
    final session = _queueController.session;
    final snapshot = currentQueue.isEmpty
        ? const QueueSnapshot()
        : QueueSnapshot(
            tracks: currentQueue.map(mediaItemToPlaybackJson).toList(),
            currentIndex: accepted.currentQueueIndex ?? 0,
            positionMs: accepted.localPosition.inMilliseconds,
            globalPositionMs: session.continuationAllowed
                ? null
                : accepted.globalPosition.inMilliseconds,
            shuffleEnabled: shuffleEnabled,
            shuffleTraversal: _queueController.checkpointShuffleTraversal,
            loopMode: loopMode,
            session: session,
          );
    unawaited(store.save(snapshot).catchError((Object _) {
      if (kDebugMode) debugPrint('Queue checkpoint save failed');
    }));
  }

  Future<void> skipToIndex(int index) async {
    _cancelContinuation();
    _transportCommandGeneration++;
    await _queueController.skipToIndex(index);
  }

  Future<bool> playQueueItemByQueueItemId(String queueItemId) async {
    _cancelContinuation();
    final commandGeneration = ++_transportCommandGeneration;
    final selected =
        await _queueController.selectQueueItemByQueueItemId(queueItemId);
    if (!selected || commandGeneration != _transportCommandGeneration) {
      return false;
    }
    await play();
    return true;
  }

  Future<void> removeFromQueue(int index) =>
      _queueController.removeFromQueue(index);
  Future<void> removeFromQueueByQueueItemId(String queueItemId) =>
      _queueController.removeFromQueueByQueueItemId(queueItemId);
  Future<void> toggleShuffle() {
    if (_catalog != null) return Future.value();
    _cancelContinuation();
    return _queueController.toggleShuffle();
  }

  Future<void> cycleLoopMode() {
    if (_catalog != null) return Future.value();
    _cancelContinuation();
    return _queueController.cycleLoopMode();
  }

  /// Idempotent absolute forms of [toggleShuffle] / [cycleLoopMode]. Restore
  /// and OS media-session commands both carry a target mode rather than a
  /// "next" intent, so they must not flip an already-correct mode.
  Future<void> setShuffleEnabled(bool enabled) {
    if (_catalog != null) return Future.value();
    if (enabled != _shuffleEnabled) _cancelContinuation();
    return _queueController.setShuffleMode(enabled);
  }

  Future<void> setLoopMode(LoopMode mode) {
    if (_catalog != null) return Future.value();
    _cancelContinuation();
    return _queueController.setLoopMode(mode);
  }

  Future<void> togglePlayPause() async {
    if (isPlaying || _isResolvingSignedUrl) {
      await pause();
    } else {
      await play();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _releaseCatalog();
    _revokePlayedAccount();
    _signedQueuePlayedAuth?.sessionChanges.removeListener(_playedAuthChanged);
    _signedQueuePlayedAuth?.playedProjectionInvalidations
        .removeListener(_playedProjectionInvalidated);
    _signedQueuePlayedChanges.dispose();
    _cancelContinuation();
    if (_persistenceTimer != null) _flushPersistence();
    for (final sub in _subscriptions) {
      sub.cancel();
    }
    unawaited(_queueController.dispose());
    super.dispose();
  }
}

final class _PlayedAccount {
  _PlayedAccount(this.accountId, this.playbackAccount, this.scope);
  final String accountId;
  final int playbackAccount;
  final AuthSessionScope scope;
  final occurrences = <SignedQueuePlayedOccurrence>{};
}

/// The DJ deck's lane signal, projected from one [PlaybackSnapshot].
///
/// A value type with `==` so a `Selector` can gate on real change instead of
/// rebuilding on every position tick: the snapshot loop publishes continuously
/// while audio plays, and the deck's entry chrome cares about identity, not
/// position. See ADR 0012 step 3 and `client/test/perf/`.
@immutable
class DjPlaybackSignal {
  const DjPlaybackSignal({
    required this.currentCueId,
    required this.nextCueId,
    required this.queueItemCount,
  });

  /// Nothing playing and nothing queued.
  static const DjPlaybackSignal empty = DjPlaybackSignal(
    currentCueId: null,
    nextCueId: null,
    queueItemCount: 0,
  );

  /// Cue identity of the playing track, or null when nothing is playing.
  final String? currentCueId;

  /// Cue identity of the track that plays after the current one in **play
  /// order**, or null at the end of the play order.
  final String? nextCueId;

  /// How many items the listening queue holds.
  final int queueItemCount;

  /// Whether the playback queue holds anything at all — the fact an empty-deck
  /// lane needs before it tells the listener to add a track.
  bool get hasQueue => queueItemCount > 0;

  @override
  bool operator ==(Object other) =>
      other is DjPlaybackSignal &&
      other.currentCueId == currentCueId &&
      other.nextCueId == nextCueId &&
      other.queueItemCount == queueItemCount;

  @override
  int get hashCode => Object.hash(currentCueId, nextCueId, queueItemCount);

  @override
  String toString() => 'DjPlaybackSignal(current: $currentCueId, '
      'next: $nextCueId, queue: $queueItemCount)';
}

typedef _OrdinaryPlayTarget = ({
  bool Function() current,
  DateTime? expiresAt,
  int? trackId,
});

typedef _OrdinaryResumeRefusal = ({
  SignedAudioUrlException error,
  ({int incarnation, int cueRevision}) selection,
});

typedef _MixPreviewPause = ({
  int incarnation,
  String cueId,
  int request,
  int transport,
});

/// The listening queue captured before a seam preview takes over playback.
class _MixPreviewLoan {
  _MixPreviewLoan(this.queue, this.context, this.accountGeneration)
      : resumeListening = queue.wasPlaying;

  BorrowedMixPreviewQueue queue;
  final PlaybackContext? context;
  final int accountGeneration;
  int? installedIncarnation;
  _MixPreviewPause? pendingPause;
  bool resumeListening;

  bool ownsIncumbent(QueueTimelineController controller) =>
      controller.ownsMixPreviewIncumbent(queue,
          installedIncarnation: installedIncarnation);
}
