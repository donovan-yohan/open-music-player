part of 'playback_state.dart';

const _radioPageLimit = 3;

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

/// A manual winner or an installed rank retires the old EOF before Catalog
/// releases the queue. Edits follow that queue, not the outgoing cue.
final class _RadioHandback {
  _RadioHandback(this.loan);
  final _MixPreviewLoan loan;
  late final bool Function() selected;
  final cancelled = Completer<void>();
  int? incarnation;
  var decoder = Completer<void>();
  bool transportReturned = false;
  ({int command, Future<void> done})? advance;
  Object? deferredEnd;

  bool owns(PlaybackState player) =>
      !cancelled.isCompleted &&
      loan.queue.signedSourcesCurrent &&
      (incarnation == null
          ? identical(player._mixPreview, loan)
          : player._mixPreview == null &&
              incarnation == player._queueController.queueIncarnation);
}

/// Metadata and a single future buffer, never a second queue or cursor. The
/// audible copy is attached to the controller's accepted MediaItem only.
final class _CatalogBuffer {
  _CatalogBuffer(this.api,
      {this.direct, this.seed, this.tracks, this.queueOwner, this.page});
  final RecommendationPage? page;
  StreamPick? _candidate;
  Object? _candidateEpoch;
  bool get candidateCurrent =>
      _candidate == null ||
      (page!.current &&
          page!.revision == _candidateEpoch &&
          !page!.dismissed(_candidate!.recording.mbid) &&
          page!.api.allows(_candidate!.recording));
  final CatalogApi api;
  final CatalogEntry? direct, seed;
  final List<int>? tracks;
  // Only a station started by Queue exhaustion follows the opt-in lifetime.
  final String? queueOwner;
  bool get radio => direct == null;
  // Mixed pages yield one stream at a time; only streams-only radio owns a spare.
  bool get mixed => direct != null && page != null && queueOwner != null;
  bool get stationSong => radio || mixed;
  bool get canSkip =>
      radio ||
      (mixed &&
          !exhausted &&
          returning == null &&
          page!.current &&
          (page!.rows?.isEmpty != true || page!.depleted));
  final _remaining = <CatalogEntry>[];
  final _played = <String>[];
  final _window = RadioWindow();
  Future<CatalogAudio?>? _slot;
  CatalogAudio? _ready;
  CancelToken? _request;
  bool _requestedStream = false;
  bool exhausted = false;
  bool awaitingOptInSource = false;
  Object? pendingNext;
  Future<void>? returning;
  // After handback the ordinary queue owns edits, even while Radio still
  // retains the outgoing copy for rollback of a refused decoder Load.
  _RadioHandback? returnedRank;
  Future<void>? editing;
  int? replacement;

  Future<CatalogAudio?> prepare(bool Function() current) {
    // A refresh, Mix change or edit can replace the page while the last song
    // plays. Drop both stale bytes and cached empty prefetch results.
    if (_slot != null && _candidateEpoch != page?.revision) clearCandidate();
    return _slot ??= _fetch(current);
  }

  Future<CatalogAudio?> _fetch(bool Function() current) async {
    final token = _request = CancelToken();
    bool active() => identical(token, _request) && current() && api.isCurrent;
    try {
      if (!active()) return null;
      final origin = page;
      if (radio && origin != null) {
        if (origin.sources != RadioSources.catalog) return null;
        _candidateEpoch = origin.revision;
        await origin.read(next: true);
        if (!active() ||
            !origin.current ||
            origin.revision != _candidateEpoch) {
          return null;
        }
        _candidate = origin.rows?.whereType<StreamPick>().firstOrNull;
        if (_candidate == null) return null;
        if (!candidateCurrent) return null;
      } else if (radio && _remaining.isEmpty) {
        final rows = await api.radio(
            seed: seed,
            tracks: tracks,
            exclude: _played,
            window: _window,
            current: active,
            cancel: token);
        if (!active()) return null;
        _remaining.addAll(rows);
        if (rows.isEmpty) {
          exhausted = true;
          return null;
        }
      }
      final song = direct ?? _candidate?.recording ?? _remaining.first;
      _requestedStream = true;
      final audio = await api.stream(song, current: active, cancel: token);
      if (!active()) {
        audio.release();
        return null;
      }
      return _ready = audio;
    } catch (error) {
      if (radio && api.unpublished(error)) exhausted = true;
      return null;
    }
  }

  // An audition releases the prefetch bytes, not the next recommendation.
  // Consume its rank only when listening actually attempts the handoff.
  void consumeCandidate() {
    if (_candidate != null) {
      page!.consume(_candidate!);
      return;
    }
    if (_remaining.isEmpty) return;
    _played.add(_remaining.removeAt(0).mbid);
    if (_played.length > RadioWindow.memoryLimit) _played.removeAt(0);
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
    pendingNext = null;
    clearCandidate(adopted: adopted);
  }

  // Retrying a rank must not retire the command that owns the next rank.
  void clearCandidate({bool adopted = false}) {
    _request?.cancel();
    _request = null;
    _requestedStream = false;
    if (!adopted) _ready?.release();
    _ready = null;
    _slot = null;
    _candidate = null;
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

  void _cancelCatalogRequest({bool keepQueueEdits = false}) {
    final returned = _catalog?.returnedRank;
    if (!keepQueueEdits &&
        returned != null &&
        !returned.cancelled.isCompleted) {
      returned.cancelled.complete();
    }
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
    if (pending != null && pending._ready?.available == false) {
      pending.clearCandidate();
    }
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

  // Serialize resolution in tap order, without occupying the decoder lane.
  Future<int> _queueDuringRadio(List<Map<String, dynamic>> tracks,
      {bool next = false, bool deduplicate = false}) {
    final buffer = _catalog!;
    final returned = buffer.returnedRank;
    final loan = returned?.loan ?? _mixPreview;
    if (loan == null) return Future.value(0);
    final item = currentItem;
    Iterable<String> ids() => returned?.incarnation == null
        ? loan.queue.trackIds
        : queue.map((row) => row.id);
    // Pause and Play retire transport commands, not an edit of the same
    // installed occurrence. A different loan, account or copy still wins.
    bool current() =>
        _isCurrentAccount(loan.accountGeneration) &&
        identical(buffer, _catalog) &&
        (returned == null
            ? identical(item, currentItem) &&
                identical(loan, _mixPreview) &&
                loan.ownsIncumbent(_queueController) &&
                buffer.returning == null
            : identical(buffer.returnedRank, returned) &&
                returned.owns(this)) &&
        buffer.replacement == null &&
        buffer.api.isCurrent &&
        _openingCatalog == null;
    // A no-op batch must not interrupt Next. Queued batches still deduplicate
    // against the result of their predecessors when their turn arrives.
    final previous = buffer.editing;
    final batch = deduplicate && previous == null
        ? _unqueuedTracks(tracks, ids())
        : tracks;
    if (batch.isEmpty) return Future.value(0);
    final payload = batch.map(Map<String, dynamic>.of).toList();
    final result = (previous ?? Future<void>.value()).then((_) async {
      if (!current()) return 0;
      final pending = deduplicate && previous != null
          ? _unqueuedTracks(payload, ids())
          : payload;
      if (pending.isEmpty) return 0;
      final List<MediaItem> sources;
      try {
        sources = await buffer.api.client.inAuthSession(buffer.api.scope,
            () => _sourceResolver.resolveQueue(pending, stillCurrent: current));
      } on SignedAudioUrlException {
        if (!current()) return 0;
        rethrow;
      }
      if (!current() || sources.length != pending.length) return 0;
      // Signing may finish before the outgoing Load drains. Check ownership
      // on its far side, immediately before admitting the ordinary splice.
      if (returned != null) {
        await returned.decoder.future;
        if (!current() || returned.incarnation == null) return 0;
      }
      final owner = await _accountIdProvider?.call();
      if (!current()) return 0;
      if (owner != buffer.queueOwner) {
        // The old account cannot resume the retained copy either.
        if (returned != null) _cancelCatalogRequest();
        return 0;
      }
      if (returned == null) {
        _acceptRadioRequests(loan, sources,
            next: next, scope: buffer.api.scope);
      } else {
        await _queueController.insertAllIntoQueue(
            next
                ? (currentIndex ?? -1) + 1
                : manualEnqueueIndex(queue, currentIndex),
            [
              for (final source in sources)
                markOrigin(source, queueOriginManual)
            ],
            guard: current);
        if (!current()) return 0;
      }
      return sources.length;
    });
    // A refused edit reports to its own caller, not the next edit or EOF.
    final settled = result.then<void>((_) {}, onError: (Object _) {});
    buffer.editing = settled;
    // Cancel the pending automatic Next synchronously so Off can finish
    // the incumbent. Preserve its earned EOF and leave the rank unspent.
    // Never cancel an explicit audition or an already installed song.
    final intent = _catalogIntent;
    if (buffer.pendingNext != null &&
        intent != null &&
        intent.automatic &&
        !intent.installed) {
      final end = intent.deferredEnd;
      buffer.pendingNext = null;
      _cancelCatalogRequest();
      if (end != null) {
        // The edit now owns completion, not the cancelled rank walk.
        _continuationAttempt = null;
        unawaited(_handleQueueExhausted(end));
      }
    }
    settled.whenComplete(() {
      if (identical(buffer.editing, settled)) buffer.editing = null;
    });
    return result;
  }

  bool get _hasRadioRequests => radioLoan?.hasRequests == true;

  bool _eligibleRank(RecommendationPage page, RadioPick pick, Set<int> ids) =>
      switch (pick) {
        OwnedPick(:final track) =>
          !ids.contains(track.id) && !page.hidden(track.id),
        StreamPick(:final recording) =>
          !page.dismissed(recording.mbid) && page.api.allows(recording),
      };

  bool get _returningToRank {
    final page = _catalog?.page;
    if (page == null || _catalog?.pendingNext == null || _hasRadioRequests) {
      return false;
    }
    final ids = _radioIds;
    return page.rows?.any((pick) => _eligibleRank(page, pick, ids)) == true;
  }

  // A second request can still be signing after the restored cue starts.
  // Only queue order waits for that edit; the ordinary transport is live.
  _RadioHandback? get _drainingRadioEdits {
    final handback = _catalog?.returnedRank;
    if (handback == null ||
        !handback.transportReturned ||
        handback.incarnation == null ||
        !handback.owns(this)) {
      return null;
    }
    return handback;
  }

  Future<void> _advanceCatalog(_CatalogBuffer buffer, {Object? end}) async {
    final returned = _drainingRadioEdits;
    if (returned != null) {
      // A headset Next and the end of the audible cue can arrive in either
      // order during signing. Join them and retain the earned end: treating
      // that event as a second Next would select a paused row or skip it.
      final command = _transportCommandGeneration;
      final pending = returned.advance;
      if (pending != null && pending.command == command) {
        if (end != null) returned.deferredEnd = end;
        return pending.done;
      }
      returned.deferredEnd = end;
      final request = _playRequestGeneration;
      bool current() =>
          returned.owns(this) &&
          _isCurrentPlayRequest(request) &&
          _isCurrentAccount(returned.loan.accountGeneration) &&
          command == _transportCommandGeneration &&
          buffer.api.isCurrent;
      Future<void> settle() async {
        await buffer.returning;
        if (!current() || _catalog != null) return;
        final completed = returned.deferredEnd;
        if (completed == null) return skipToNext();
        if (!_queueController.isCurrentRadioExhaustion(completed)) return;
        if (!_queueController.canSkipNext) {
          return _handleQueueExhausted(completed);
        }
        await _queueController.continueExhaustedQueue(completed, const [],
            radio: true, stillCurrent: current);
      }

      final done = settle();
      returned.advance = (command: command, done: done);
      return done;
    }
    while (buffer.editing != null) {
      final transport = _transportCommandGeneration;
      final request = _playRequestGeneration;
      await buffer.editing;
      if (!identical(buffer, _catalog) ||
          buffer.returning != null ||
          transport != _transportCommandGeneration ||
          !_isCurrentPlayRequest(request)) {
        return;
      }
    }
    bool current() =>
        end == null || _queueController.isCurrentDiscoveryExhaustion(end);
    if (!current() || buffer.returning != null) return;
    if (!_hasRadioRequests && (buffer.page == null || buffer.exhausted)) {
      if (!buffer.radio) {
        if (end != null) await leaveCatalog();
        return;
      }
      try {
        await _listen(buffer,
            current: current, advancing: true, exhaustion: end);
      } finally {
        if (end != null) _finishDiscovery(end);
      }
      return;
    }
    final loan = _mixPreview;
    if (loan == null || !loan.ownsIncumbent(_queueController)) return;
    // Next keeps the incumbent loan until a successor is admitted. At EOF
    // streams-only also keeps it so the staged copy survives revalidation.
    if (!_hasRadioRequests && (end == null || buffer.radio)) {
      if (!buffer.canSkip || buffer.pendingNext != null) return;
      return _continueRecommendations(end, outgoing: buffer);
    }
    final page = buffer.page!;
    final revision = page.revision;
    final transfer = end == null
        ? _queueController.captureRadioSkip(currentItem, loan.queue)
        : _queueController.captureRadioReturn(end, loan.queue);
    if (transfer == null) return;
    if (loan.queue.hasRequests) {
      final handback = _RadioHandback(loan);
      return _returnCatalog(
          keepAudition: false,
          handback: handback,
          beforeRelease: () async {
            if (!handback.selected() || !identical(buffer, _catalog)) return;
            final restored = transfer();
            if (restored == null) return;
            await _queueController.continueExhaustedQueue(restored, const [],
                radio: true,
                stillCurrent: () =>
                    handback.selected() && loan.queue.signedSourcesCurrent);
          });
    }
    final result = leaveCatalog();
    // Pause, Stop and Exit can join the return without changing its transport.
    final selected = _selectAfterCatalogReturn();
    await result;
    if (!selected() || _catalog != null) return;
    if (buffer.exhausted ||
        !identical(page, recommendations) ||
        revision != page.revision) {
      return;
    }
    final restored = transfer();
    if (restored != null) await _continueRecommendations(restored);
  }

  /// Publish the ordinary handback before advancing, but keep the copy alive
  /// until Load succeeds. Only the same parked receipt may roll back a refusal.
  Future<void> _returnToRank(_MixPreviewLoan loan, MediaItem item,
      RecommendationPage page, OwnedPick pick, MediaItem source) async {
    final transfer = _queueController.captureRadioSkip(item, loan.queue);
    if (transfer == null) return;
    final active = _catalog!;
    final handback = _RadioHandback(loan);
    final revision = page.revision;
    final context = _playbackContext;
    final resume = _queueController.engine.isPlaying;
    final rollback = (
      session: _queueController.session,
      position: _queueController.livePosition
    );
    final implicitLibrary = _implicitLibrary;
    Future<void> advance() async {
      bool current() =>
          handback.selected() &&
          identical(_catalog, active) &&
          !active.exhausted &&
          loan.queue.signedSourcesCurrent &&
          identical(page, recommendations) &&
          revision == page.revision;
      if (!current() || _mixPreview != null) return;
      final event = transfer();
      if (event == null) return;
      bool parked() =>
          current() && _queueController.isCurrentDiscoveryExhaustion(event);
      _queueController.beginContinuation(event, radio: true);
      try {
        await _queueController.continueExhaustedQueue(
            event, [markOrigin(source, queueOriginContinuation)],
            implicitLibrary: implicitLibrary,
            radio: true,
            candidateCurrent: () => active.editing == null && parked(),
            stillCurrent: () => current() && !page.hidden(pick.track.id));
        if (currentItem?.id == source.id && revision == page.revision) {
          page.consume(pick);
        }
      } on CandidateLoadFailure {
        if (active.editing == null && parked()) page.consume(pick);
      } finally {
        handback.decoder.complete();
        // Exit or a new selection must not wait for the old edit's signer.
        final cancelled = handback.cancelled;
        while (!cancelled.isCompleted && active.editing != null) {
          await Future.any([active.editing!, cancelled.future]);
        }
        // A splice retires the discovery receipt but keeps the original
        // Next. Pause cancels that command; Off only cancels Radio.
        if (_queueController.isCurrentRadioExhaustion(event) &&
            _queueController.canSkipNext) {
          // Resolve later taps now, but compute their insertion index only
          // after the winning manual cue has taken the transport.
          handback.decoder = Completer<void>();
          await _queueController.continueExhaustedQueue(event, const [],
              radio: true,
              stillCurrent: () =>
                  handback.selected() &&
                  identical(_catalog, active) &&
                  active.api.isCurrent &&
                  loan.queue.signedSourcesCurrent);
        } else if (parked()) {
          final restored = await _queueController.installCatalogSong(item,
              rollback: rollback, guard: parked, onInstall: (incarnation) {
            loan.installedIncarnation = incarnation;
            _mixPreview = loan;
            _playbackContext = context;
          });
          if (restored && resume) {
            await _queueController.play(
                guard: () => current() && loan.ownsIncumbent(_queueController));
          }
        }
        _finishDiscovery(event);
      }
    }

    await _returnCatalog(
        keepAudition: false, handback: handback, beforeRelease: advance);
  }

  /// Stage only the next eligible rank. Manual and explicit rows therefore
  /// always precede radio, even when the listening queue is shuffled.
  Future<void> _continueRecommendations(Object? event,
      {bool resumeIfEmpty = false, _CatalogBuffer? outgoing}) async {
    final page = recommendations;
    final item = currentItem;
    final owner = outgoing?.queueOwner ?? _radioOwner(item);
    final loan = _mixPreview;
    final resumeStream = outgoing != null && _queueController.engine.isPlaying;
    final scope = _signedAudioUrlService.captureRequestScope();
    final libraryOnly = page?.sources == RadioSources.library;
    bool ownsStream() =>
        outgoing != null &&
        identical(outgoing, _catalog) &&
        outgoing.page != null &&
        outgoing.returning == null &&
        outgoing.replacement == null &&
        loan != null &&
        identical(loan, _mixPreview) &&
        loan.ownsIncumbent(_queueController) &&
        loan.queue.signedSourcesCurrent &&
        _queueController.captureRadioSkip(item, loan.queue) != null;

    bool eligible() {
      if (event != null) {
        return libraryOnly
            ? _queueController.isCurrentRadioExhaustion(event)
            : _queueController.isCurrentDiscoveryExhaustion(event);
      }
      return ownsStream() &&
          !outgoing!.exhausted &&
          outgoing.editing == null &&
          !_hasRadioRequests;
    }

    if (page == null ||
        item == null ||
        owner == null ||
        scope == null ||
        !page.api.client.acceptsAuthSession(scope) ||
        (outgoing == null && loan != null) ||
        _isResolvingSignedUrl ||
        _resolvingQueueEdits != 0 ||
        !eligible()) {
      return;
    }
    final origin = page.playbackOrigin;
    var revision = page.revision;
    final attempt = _continuationAttempt = Object();
    outgoing?.pendingNext = attempt;
    final account = _accountGeneration;
    var request = _playRequestGeneration;
    var command = _transportCommandGeneration;
    final elapsed = Stopwatch()..start();
    var budget = _continuationTimeout;
    Duration remaining() => budget - elapsed.elapsed;
    Future<bool> open(_CatalogBuffer buffer, bool Function() current) {
      final opening = _listen(buffer,
          current: current,
          exhaustion: event,
          advancing: identical(buffer, outgoing),
          automaticNext: outgoing != null);
      // Capture only the command claimed synchronously by this Load. On a
      // timeout we must still own the parked cue, never a later Pause or Stop.
      if (identical(_openingCatalog, buffer) &&
          _playRequestGeneration == request + 1 &&
          _transportCommandGeneration == command + 1) {
        request = _playRequestGeneration;
        command = _transportCommandGeneration;
      }
      // A staged station already has its own bounded requests. In particular,
      // never arm a page timeout against a buffer reused by the next command.
      if (identical(buffer, outgoing)) return opening;
      Never expire() {
        if (identical(_openingCatalog, buffer)) _cancelCatalogRequest();
        throw TimeoutException('Radio continuation expired', budget);
      }

      // A slow ranking must still end on time. Only an actual audio request
      // can borrow one preparation window, shared by all ranks and refills.
      return opening.timeout(remaining(), onTimeout: () {
        if (budget != _continuationTimeout ||
            !identical(_openingCatalog, buffer) ||
            !buffer._requestedStream) {
          expire();
        }
        budget += CatalogApi.preparationBudget;
        return opening.timeout(CatalogApi.preparationBudget, onTimeout: expire);
      });
    }

    bool active() =>
        _isCurrentAccount(account) &&
        scope.isCurrent &&
        page.current &&
        identical(page, recommendations) &&
        page.playbackOrigin == origin &&
        (page.sources == RadioSources.catalog || page.revision == revision) &&
        identical(attempt, _continuationAttempt) &&
        _resolvingQueueEdits == 0 &&
        (event != null
            ? _queueController.isCurrentExhaustion(event)
            : outgoing?.pendingNext == attempt);
    bool valid() =>
        active() &&
        identical(item, currentItem) &&
        eligible() &&
        (playbackSourceAuthorityForItem(item)?.call() ?? true) &&
        (signedSourceBindingForItem(item)?.authScope.isCurrent ?? true) &&
        (issuedCachedQueueMp3Source(item)?.authorizationCurrent ?? true);
    bool commandsCurrent() =>
        request == _playRequestGeneration &&
        command == _transportCommandGeneration;
    bool owned() => valid() && commandsCurrent();
    if (event != null) _queueController.beginContinuation(event, radio: true);
    try {
      // Reuse the staged copy, but claim the same cancellable handoff as a
      // mixed successor before yielding to authorization or the decoder.
      if (outgoing != null && outgoing.radio) {
        await open(outgoing, valid);
        return;
      }
      if (await _accountIdProvider?.call() != owner || !owned()) return;
      // Claim the station before the first read so Exit can cancel it.
      if (page.sources == RadioSources.catalog) {
        final station = _CatalogBuffer(page.api, page: page, queueOwner: owner);
        await open(station, valid);
        return;
      }
      final implicitLibrary = _implicitLibrary;
      final ids = _radioIds;
      // Count a cached preview as page one. Each refused rank is consumed
      // before looking at the next, so refills carry the same EOF exclusions.
      var pages = 0;
      while (owned() && remaining() > Duration.zero) {
        if (pages == 0 || page.rows?.isNotEmpty != true) {
          if (pages == _radioPageLimit) return;
          pages++;
          await page.read(next: true, queue: ids).timeout(remaining());
          // While waiting for metadata only, follow a switch to the other
          // ranking mode. All source, playlist and command guards still apply.
          if (page.playbackOrigin != origin) return;
          revision = page.revision;
          if (!owned() ||
              await _accountIdProvider?.call() != owner ||
              !owned() ||
              remaining() <= Duration.zero) {
            return;
          }
        }
        if (event != null && libraryOnly && canSkipNext) {
          await _queueController.continueExhaustedQueue(event, const [],
              radio: true, stillCurrent: () => active() && commandsCurrent());
          return;
        }
        if (page.depleted || (page.rows == null && !page.failed)) continue;
        final pick = page.rows?.firstOrNull;
        if (pick == null) return;
        if (!_eligibleRank(page, pick, ids)) {
          page.consume(pick);
          continue;
        }
        switch (pick) {
          case OwnedPick(:final track):
            final payload = buildPlaybackPayload(
                id: track.id,
                title: track.title,
                artist: track.artist,
                album: track.album,
                duration: Duration(milliseconds: track.durationMs));
            final List<MediaItem> resolved;
            try {
              resolved = await page.api.client
                  .inAuthSession(
                      scope,
                      () => _sourceResolver
                          .resolveQueue([payload], stillCurrent: owned))
                  .timeout(remaining());
            } on SignedAudioUrlException catch (error) {
              if (!owned() ||
                  error.trackId != track.id ||
                  !const {'audio_unavailable', 'artifact_missing'}
                      .contains(error.code.toLowerCase())) {
                rethrow;
              }
              page.consume(pick);
              continue;
            }
            if (!owned() ||
                await _accountIdProvider?.call() != owner ||
                !owned()) {
              return;
            }
            if (page.hidden(track.id) ||
                resolved.isEmpty ||
                resolved.single.extras?['audioUnavailable'] == true) {
              page.consume(pick);
              continue;
            }
            if (event == null) {
              await _returnToRank(loan!, item, page, pick, resolved.single);
              return;
            }
            try {
              await _queueController.continueExhaustedQueue(
                  event, [markOrigin(resolved.single, queueOriginContinuation)],
                  implicitLibrary: implicitLibrary,
                  candidateCurrent: libraryOnly ? null : owned,
                  radio: true,
                  stillCurrent: () =>
                      active() && !page.hidden(track.id) && commandsCurrent());
            } on CandidateLoadFailure {
              if (page.sources != RadioSources.all || !owned()) return;
              page.consume(pick);
              continue;
            }
            if (currentItem?.id == track.id.toString() &&
                revision == page.revision) {
              page.consume(pick);
            }
            return;
          case StreamPick(:final recording):
            if (libraryOnly) return;
            final buffer = _CatalogBuffer(page.api,
                direct: recording, queueOwner: owner, page: page);
            final prior = request;
            final accepted = await open(
                buffer, () => valid() && !page.dismissed(recording.mbid));
            if (accepted || identical(_catalog, buffer)) {
              if (revision == page.revision) page.consume(pick);
              return;
            }
            if (request == prior || !owned()) return;
            page.consume(pick);
        }
      }
    } catch (_) {
      /* An unavailable page cannot change listening mode. */
    } finally {
      // An edit during Load revokes the rank after Next has paused the
      // incumbent. Only that same command may resume it after rollback.
      bool canResume() =>
          owned() ||
          (resumeStream &&
              outgoing.pendingNext == null &&
              identical(attempt, _continuationAttempt) &&
              commandsCurrent() &&
              _isCurrentAccount(account) &&
              scope.isCurrent &&
              identical(item, currentItem) &&
              position < duration &&
              ownsStream());
      if ((resumeIfEmpty || resumeStream) &&
          !_queueController.engine.isPlaying &&
          canResume()) {
        try {
          if (await _accountIdProvider?.call() == owner && canResume()) {
            await play();
          }
        } catch (_) {
          // Ordinary Play owns renewal and any refusal feedback.
        }
      }
      if (outgoing?.pendingNext == attempt) outgoing!.pendingNext = null;
      if (identical(attempt, _continuationAttempt)) {
        _continuationAttempt = null;
        if (event != null) {
          if (libraryOnly) {
            _queueController.finishContinuation(event);
          } else {
            _finishDiscovery(event);
          }
        }
      }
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
      bool automaticNext = false,
      Object? exhaustion}) async {
    final api = buffer.api;
    final queueOwner = buffer.queueOwner;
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
      if (!automaticNext) _cancelContinuation();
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
    if (!advancing && !automaticNext) _catalog?.clear();
    final intent = _catalogIntent = _CatalogIntent(buffer)
      ..deferredEnd = automaticNext ? exhaustion : null;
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

    // A cancelled HTTP adapter can still be draining. Release Next without
    // waiting for it, but always wait for an actual decoder trial to unwind.
    Future<T> preparing<T>(Future<T> work, T cancelled) {
      final token = buffer._request;
      if (!automaticNext || token == null) return work;
      return Future.any([work, token.whenCancel.then<T>((_) => cancelled)]);
    }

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
      // A dismissed or revoked preview can exhaust a short page. Bound both
      // the page count and individual attempts under the original command.
      final page = buffer.page;
      if (advancing && page?.failed == true) buffer.clearCandidate();
      final tries = !buffer.radio
          ? 1
          : page == null
              ? 3
              : _radioPageLimit * RadioRecommendations.pageSize;
      var pages = 0;
      Object? ranking;
      for (var attempt = 0; attempt < tries && valid(); attempt++) {
        if (page != null &&
            (ranking != page.revision || page.rows?.isNotEmpty != true)) {
          if (pages == _radioPageLimit ||
              (ranking == page.revision && !page.depleted)) {
            break;
          }
          ranking = page.revision;
          pages++;
        }
        final audio = await preparing(buffer.prepare(valid), null);
        if (!valid()) return false;
        if (audio == null || !buffer.candidateCurrent) {
          buffer.consumeCandidate();
          buffer.clearCandidate();
          if (buffer.exhausted) break;
          continue;
        }
        try {
          if ((advancing || buffer.page != null) &&
              !await preparing(buffer.authorized(audio, valid), false)) {
            continue;
          }
          if (queueOwner != null &&
              await _accountIdProvider?.call() != queueOwner) {
            return false;
          }
          final returning = _catalog?.returning;
          if (returning != null) await returning;
          if (!valid()) return false;
          if (!audio.available || !buffer.candidateCurrent) continue;
          final previous = catalogAudioForItem(currentItem);
          final prior = _catalog;
          final priorLoan = _mixPreview;
          bool canPark() =>
              valid() &&
              buffer.candidateCurrent &&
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
          final item = catalogMediaItem(audio, radio: buffer.stationSong);
          final accepted = await _queueController.installCatalogSong(item,
              guard: canInstall, onInstall: (incarnation) {
            intent.opening = null;
            buffer.consumeCandidate();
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
                label: buffer.stationSong ? 'Discovery radio' : 'Discover');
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
            if (valid()) buffer.consumeCandidate();
            buffer.clearCandidate();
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
