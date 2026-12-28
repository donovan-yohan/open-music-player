part of 'playback_state.dart';

/// The incumbent can reach EOF before an audition has earned the transport.
/// Cancellation drops the event together with this particular request.
final class _CatalogIntent {
  _CatalogIntent(_CatalogBuffer buffer)
      : opening = buffer,
        automatic = buffer.queueOwner != null;
  final bool automatic;
  _CatalogBuffer? opening;
  bool get installed => opening == null;
  Object? deferredEnd;
}

/// Metadata and a single future buffer, never a second queue or cursor. The
/// audible copy is attached to the controller's accepted MediaItem only.
final class _CatalogBuffer {
  _CatalogBuffer(this.api,
      {this.direct, this.seed, this.tracks, this.queueOwner});
  final CatalogApi api;
  final CatalogEntry? direct, seed;
  final List<int>? tracks;
  // Only a station started by Queue exhaustion follows the opt-in lifetime.
  final String? queueOwner;
  bool get radio => direct == null;
  final _remaining = <CatalogEntry>[];
  final _played = <String>[];
  Future<CatalogAudio?>? _slot;
  CatalogAudio? _ready;
  CancelToken? _request;
  bool exhausted = false;
  Future<void>? returning;
  int? replacement;

  Future<CatalogAudio?> prepare(bool Function() current) =>
      _slot ??= _fetch(current);
  Future<CatalogAudio?> _fetch(bool Function() current) async {
    final token = _request = CancelToken();
    bool active() => identical(token, _request) && current() && api.isCurrent;
    try {
      if (!active()) return null;
      if (radio && _remaining.isEmpty) {
        final rows = await api.radio(
            seed: seed,
            tracks: tracks,
            exclude: _played,
            current: active,
            cancel: token);
        if (!active()) return null;
        _remaining.addAll(rows);
        if (rows.isEmpty) {
          exhausted = true;
          return null;
        }
      }
      final song = direct ?? _remaining.first;
      final audio = await api.stream(song, current: active, cancel: token);
      if (!active()) {
        audio.release();
        return null;
      }
      return _ready = audio;
    } catch (_) {
      return null;
    }
  }

  // An audition releases the prefetch bytes, not the next recommendation.
  // Consume its rank only when listening actually attempts the handoff.
  void consumeCandidate() {
    if (_remaining.isEmpty) return;
    _played.add(_remaining.removeAt(0).mbid);
    if (_played.length > 100) _played.removeAt(0);
  }

  Future<bool> authorized(CatalogAudio audio, bool Function() current) async {
    if (!audio.available || !identical(_ready, audio)) return false;
    final result =
        await api.sources(audio.song, current: current, cancel: _request);
    return current() &&
        audio.available &&
        result.recording.trackId == null &&
        result.sources.any((s) =>
            s.id == audio.song.sourceId &&
            s.match == CatalogMatch.authorized &&
            (!audio.song.canSave || s.selection?.canSave == true));
  }

  void clear({bool adopted = false}) {
    _request?.cancel();
    _request = null;
    if (!adopted) _ready?.release();
    _ready = null;
    _slot = null;
  }
}

extension _CatalogListening on PlaybackState {
  // A tap must supersede other selections without invalidating the transport
  // generations that are still restoring the paused queue.
  bool Function() _selectAfterCatalogReturn() {
    _cancelCatalogRequest();
    final selection = _selectionAfterReturn = Object();
    final account = _accountGeneration;
    final request = _playRequestGeneration;
    final transport = _transportCommandGeneration;
    return () =>
        identical(_selectionAfterReturn, selection) &&
        _isCurrentPlayRequest(request) &&
        _isCurrentAccount(account) &&
        transport == _transportCommandGeneration;
  }

  void _cancelCatalogRequest() {
    _selectionAfterReturn = null;
    _openingCatalog?.clear();
    _catalogIntent = null;
  }

  void _releaseCatalog() {
    _cancelCatalogRequest();
    _releaseInstalledCatalog();
  }

  void _releaseInstalledCatalog() {
    _catalog?.clear();
    _catalog?.api.scope.changes.removeListener(_catalogAccountChanged);
    _catalog?.api.changes.removeListener(_catalogSourceChanged);
    _catalog = null;
    catalogAudioForItem(currentItem)?.release();
  }

  void _catalogAccountChanged() {
    if (_catalog?.api.isCurrent == false) {
      // Credential retirement can precede the app-level AuthState event.
      // Never hand a parked queue to another account.
      unawaited(retireAccount().catchError((Object _) {}));
    }
  }

  void _catalogSourceChanged() {
    final audio = catalogAudioForItem(currentItem);
    audio?.acceptDisposition();
    final pending = _catalog;
    if (pending != null && pending._ready?.available == false) pending.clear();
    _retireRejectedCopy();
  }

  void _retireRejectedCopy() {
    final active = _catalog;
    if (active == null ||
        active.returning != null ||
        active.replacement != null ||
        catalogAudioForItem(currentItem)?.available != false) {
      return;
    }
    // Stop this station's own successor, not a different audition still opening.
    final opening = _openingCatalog;
    final returning = opening != null && !identical(opening, active)
        ? _returnCatalog(keepAudition: true)
        : leaveCatalog();
    unawaited(returning.catchError((Object _) {}));
  }

  Future<void> _startQueueDiscovery(Object event) async {
    final api = _discoveryRadioSource;
    final item = currentItem;
    final owner = item?.extras?['likedAccountId'];
    final scope = _signedAudioUrlService.captureRequestScope();
    if (api == null ||
        item == null ||
        owner is! String ||
        owner.isEmpty ||
        scope == null ||
        !api.client.acceptsAuthSession(scope) ||
        _mixPreview != null ||
        _isResolvingSignedUrl ||
        _resolvingQueueEdits != 0 ||
        item.extras?['audioUnavailable'] == true ||
        item.extras?['preparedAudio'] == true ||
        (localArtifactPath(item) == null &&
            issuedRemoteUrlForItem(item) == null)) {
      return;
    }
    final id = int.tryParse(item.id, radix: 10);
    if (id == null || id <= 0 || id.toString() != item.id) return;
    bool current() =>
        _queueController.isCurrentDiscoveryExhaustion(event) &&
        identical(currentItem, item) &&
        (playbackSourceAuthorityForItem(item)?.call() ?? true) &&
        (signedSourceBindingForItem(item)?.authScope.isCurrent ?? true) &&
        (issuedCachedQueueMp3Source(item)?.authorizationCurrent ?? true);
    if (!current()) return;
    final buffer = _CatalogBuffer(api, tracks: [id], queueOwner: owner);
    try {
      await _listen(buffer, current: current, exhaustion: event)
          .timeout(_continuationTimeout, onTimeout: () {
        if (identical(_openingCatalog, buffer)) _cancelCatalogRequest();
        return false;
      });
    } finally {
      _finishDiscovery(event);
    }
  }

  void _finishDiscovery(Object event) {
    if (_queueController.isCurrentDiscoveryExhaustion(event)) {
      _queueController.finishContinuation(event);
    } else if (_queueController.isCurrentExhaustion(event)) {
      _queueController.cancelContinuation();
    }
  }

  Future<bool> _listen(_CatalogBuffer buffer,
      {required bool Function() current,
      bool advancing = false,
      Object? exhaustion}) async {
    final api = buffer.api;
    final queueOwner = advancing ? null : buffer.queueOwner;
    bool canListen() =>
        api.isCurrent &&
        current() &&
        !_disposed &&
        _accountRetirement == null &&
        !signedQueueTransportInUse &&
        !_queueController.engine.usesNativeBackend &&
        (_mixPreview == null || _catalog != null);
    if (!canListen()) return false;
    final returning = _catalog?.returning;
    if (returning != null) {
      if (advancing || exhaustion != null) return false;
      final selected = _selectAfterCatalogReturn();
      try {
        await returning;
      } catch (_) {
        return false;
      }
      if (!selected() || !canListen()) return false;
    }
    if (advancing &&
        (_catalogIntent != null ||
            !buffer.radio ||
            !identical(_catalog, buffer))) {
      return false;
    }
    if (exhaustion == null) {
      _cancelContinuation();
    } else {
      if (!_queueController.isCurrentDiscoveryExhaustion(exhaustion)) {
        return false;
      }
      _queueController.beginContinuation(exhaustion, radio: true);
    }
    if (advancing && buffer.exhausted) {
      await leaveCatalog();
      return false;
    }
    if (!advancing) _catalog?.clear();
    final intent = _catalogIntent = _CatalogIntent(buffer);
    final account = _accountGeneration;
    final generation = ++_playRequestGeneration;
    final transport = ++_transportCommandGeneration;
    _isResolvingSignedUrl = false;
    bool ownsIntent() =>
        identical(intent, _catalogIntent) &&
        _isCurrentAccount(account) &&
        _isCurrentPlayRequest(generation) &&
        transport == _transportCommandGeneration &&
        api.isCurrent;
    bool valid() => ownsIntent() && (intent.installed || current());
    try {
      if (queueOwner != null &&
          (await _accountIdProvider?.call() != queueOwner || !valid())) {
        return false;
      }
      final song = buffer.direct;
      if (song != null && song.trackId != null) {
        final track = await api.ownedTrack(song, current: valid);
        if (!valid()) return false;
        await api.client
            .inAuthSession(api.scope, () => playTrack(track.toPlaybackJson()));
        return api.isCurrent && currentItem?.id == track.id.toString();
      }
      // An unavailable or revoked item may be followed by a good one. Never
      // spin through an unbounded recommendation list or backfill excerpts.
      for (var attempt = 0;
          attempt < (buffer.radio ? 3 : 1) && valid();
          attempt++) {
        final audio = await buffer.prepare(valid);
        if (!valid()) return false;
        buffer.consumeCandidate();
        if (audio == null) {
          buffer.clear();
          if (buffer.exhausted ||
              (intent.automatic && buffer._remaining.isEmpty)) {
            break;
          }
          continue;
        }
        try {
          if (advancing && !await buffer.authorized(audio, valid)) continue;
          if (queueOwner != null &&
              await _accountIdProvider?.call() != queueOwner) {
            return false;
          }
          final returning = _catalog?.returning;
          if (returning != null) await returning;
          if (!valid()) return false;
          if (!audio.available) continue;
          final previous = catalogAudioForItem(currentItem);
          final prior = _catalog;
          final priorLoan = _mixPreview;
          bool canPark() =>
              valid() &&
              audio.available &&
              identical(_catalog, prior) &&
              identical(_mixPreview, priorLoan) &&
              !signedQueueTransportInUse &&
              !_queueController.engine.usesNativeBackend;
          if (!canPark()) return false;
          await _queueController.pause(guard: canPark);
          if (!audio.available) continue;
          if (!canPark()) return false;
          final loan = priorLoan ??
              _MixPreviewLoan(
                  await _queueController.captureQueueForMixPreview(
                      legacySignerScope:
                          _signedAudioUrlService.captureRequestScope()),
                  _playbackContext,
                  account);
          bool canInstall() =>
              canPark() && loan.ownsIncumbent(_queueController);
          if (!canInstall()) return false;
          if (_persistenceTimer != null) _flushPersistence();
          final item = catalogMediaItem(audio, radio: buffer.radio);
          final accepted = await _queueController.installCatalogSong(item,
              guard: canInstall, onInstall: (incarnation) {
            intent.opening = null;
            buffer.clear(adopted: true);
            previous?.release();
            if (!identical(prior, buffer)) {
              prior?.api.scope.changes.removeListener(_catalogAccountChanged);
              prior?.api.changes.removeListener(_catalogSourceChanged);
              _catalog = buffer;
              api.scope.changes.addListener(_catalogAccountChanged);
              api.changes.addListener(_catalogSourceChanged);
            }
            loan.installedIncarnation = incarnation;
            loan.resumeListening = false;
            _mixPreview = loan;
            _playbackContext = PlaybackContext(
                kind: PlaybackContextKind.search,
                label: buffer.radio ? 'Discovery radio' : 'Discover');
            _playbackError = null;
          });
          bool canPlay() =>
              valid() &&
              identical(_catalog, buffer) &&
              audio.available &&
              loan.ownsIncumbent(_queueController) &&
              identical(currentItem, item);
          // A rejection during Load retires only this copy. The bounded
          // loop rechecks the original command before trying the next one.
          if (!accepted && !audio.available) continue;
          if (!accepted || !canPlay()) return false;
          await _queueController.play(guard: canPlay);
          if (!canPlay()) return false;
          if (buffer.radio) {
            unawaited(buffer.prepare(() =>
                !_disposed &&
                identical(_catalog, buffer) &&
                identical(currentItem, item) &&
                audio.available));
          }
          return true;
        } catch (_) {
          if (intent.installed || !valid()) return false;
        } finally {
          if (!intent.installed && identical(intent, _catalogIntent)) {
            buffer.clear();
          }
        }
      }
      if (advancing && valid()) await leaveCatalog();
      return false;
    } catch (_) {
      return false;
    } finally {
      if (identical(_catalogIntent, intent)) {
        final end = intent.deferredEnd;
        final resume = !intent.installed && !advancing && ownsIntent();
        _cancelCatalogRequest();
        if (resume && end != null) unawaited(_handleQueueExhausted(end));
      }
    }
  }
}
