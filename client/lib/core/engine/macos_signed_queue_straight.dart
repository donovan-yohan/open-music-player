part of 'macos_signed_queue_transport.dart';

typedef SignedStraightQueueCandidate = ({
  MixClip clip,
  MediaItem item,
  bool Function() current,
  SignedQueuePlayedLoad? played,
});

typedef SignedStraightQueuePlan = ({
  bool Function() owner,
  bool Function() current,
  SignedStraightQueueCandidate? Function(MixClip) next,
  Future<bool> Function(MixClip, MixClip, bool Function(),
      Future<bool> Function(bool Function()), void Function()) advance,
  void Function(MixClip) exhaust,
  void Function() assignmentsChanged,
});

/// The deck whose submitted automatic Play was acknowledged on this turn.
/// A captured explicit Play for the same assignment can reuse that application,
/// even if it has already reached its own natural end.
final class SignedStraightPlaySettlement {
  const SignedStraightPlaySettlement._(this._deck);
  final Object _deck;

  bool satisfiesPlayFor(Object? deck) => identical(_deck, deck);
}

bool _isStraightPlayApplication(_Sample sample, _Sample previous,
    {required int sequence, required int frames}) {
  // File work can move the shared frontier past Play before our first read.
  // Only the callback receipt identifies the operation; the frontier fences it.
  // Readiness is separate so an applied Play can wait for its original refill.
  if (sample.sequence < sequence ||
      sample.appliedPlaySequence != sequence ||
      sample.traversal != previous.traversal ||
      sample.cueAudition) {
    return false;
  }
  if (sample.eof) {
    // Runner's EOF flag is provenance-checked, not inferred from position.
    // The tagged end must be new and render on this acknowledged traversal.
    return !sample.playing &&
        !sample.rendererPlaying &&
        sample.frame == frames &&
        sample.endCount > previous.endCount &&
        sample.rendered > previous.rendered;
  }
  return sample.playing && sample.rendererPlaying && sample.frame < frames;
}

/// Native assignment custody only. Queue decides order and confirms selection.
final class _StraightQueueRun {
  _StraightQueueRun(this.transport, this.lease, this.plan);

  final MacosSignedQueueTransport transport;
  final _SignedQueue lease;
  final SignedStraightQueuePlan plan;
  bool _vetoed = false, _requested = false, _armed = false, _spent = false;
  int? initialTraversal;
  int _endCount = 0, _bStageAttempts = 0;
  SignedStraightQueueCandidate? _next;

  bool get current => !_vetoed && !lease.parked && plan.current();
  bool get promoted => !identical(lease.clock.clip, lease.clip);
  void veto() => _vetoed = true;

  Future<SignedStraightPlaySettlement?> poll(int revision) async {
    final onAir = lease.clock.clip;
    final b = lease._peer;
    final a = lease._primary;
    final playingB = b != null && identical(b._queueClip, onAir);
    bool observed() => !lease.parked && revision == lease._revision;
    _Sample sample;
    int? traversal;
    try {
      if (playingB) {
        if (!b.isCurrent) return null;
        final previous = b._sample;
        final wire = await b._call('Observe');
        if (!observed() ||
            !b.isCurrent ||
            !identical(previous, b._sample) ||
            wire['status'] != 'cursor') {
          return null;
        }
        if (wire['straightPlayVetoed'] == true) veto();
        final cursor = b._read(wire, straight: true, followTraversal: _vetoed);
        b._sample = cursor;
        sample = b._straightSample(cursor);
        traversal = b._assignment;
      } else if (identical(onAir, lease.clip)) {
        final reply = await lease._command('snapshot');
        if (!observed()) return null;
        if (reply['straightPlayVetoed'] == true) veto();
        sample = lease._readSample(reply);
        if (!lease._follows(sample)) return null;
        traversal = initialTraversal;
      } else {
        if (a == null || !a.isCurrent || !identical(a.clip, onAir)) return null;
        final previous = a._sample;
        final reply = await lease._command('primarySnapshot', a._key.wire);
        if (!observed() || !a.isCurrent || !identical(previous, a._sample)) {
          return null;
        }
        if (reply['straightPlayVetoed'] == true) veto();
        sample = a._read(reply);
        a._sample = sample;
        traversal = a._assignment;
      }
    } on PlatformException catch (error) {
      if (error.code == 'busy') return null;
      rethrow;
    } on StateError {
      // A stale/malformed observation grants neither Play nor lease release.
      return null;
    }
    if (sample.traversal != traversal || sample.cueAudition) veto();
    if (identical(onAir, lease.clip)) {
      lease._accept(sample);
    } else {
      lease.clock.accept(sample, allowCompletion: false);
    }
    if (!current || _spent) return null;

    if (!_requested) {
      // A pending B stage grants another attempt only at a qualified live
      // sample. A transient A refill doesn't use up that attempt.
      if (_bStageAttempts != 0 && !sample.eof && !sample.ready) return null;
      _requested = true;
      final target = _next ??= plan.next(onAir);
      if (target != null && sample.playing && sample.rendererPlaying) {
        bool ownsLoad() => current && target.current();
        var stagePending = false;
        try {
          if (playingB) {
            await transport.loadPrimary(target.clip, target.item,
                ownerCurrent: plan.owner,
                selectionCurrent: ownsLoad,
                played: target.played,
                playingPeer: b);
          } else {
            // Reuse the existing exact unassign + worker-join path when
            // reusing B. A already owns playback, never the outgoing B.
            final host = transport.captureTrackPickHost(outgoing: b);
            if (host != null) {
              ++_bStageAttempts;
              await transport._loadQueuePeer(target.clip, target.item,
                  ownerCurrent: plan.owner,
                  selectionCurrent: ownsLoad,
                  host: host,
                  played: target.played,
                  onStagePending: () => stagePending = true);
            }
          }
        } catch (_) {
          // This occurrence remains pending. A failed load is not exhaustion.
        } finally {
          // Only keyed Stage BUSY with released custody can reopen acquisition.
          // The next passive on-air read must still show playback before EOF.
          if (stagePending && _bStageAttempts < _SignedQueue._pairAttempts) {
            _requested = false;
          }
          if (!lease.parked) plan.assignmentsChanged();
        }
        return null;
      }
    }

    final target = _next;
    final nextA = playingB ? lease._primary : null;
    final nextB = playingB ? null : lease._peer;
    final readyA = nextA != null &&
        nextA.isCurrent &&
        !nextA._uncertain &&
        identical(nextA.clip, target?.clip) &&
        nextA._sample?.frame == 0 &&
        nextA._sample?.ready == true &&
        !nextA.playing &&
        nextA._sample?.traversal == nextA._assignment;
    final readyB = nextB != null &&
        nextB.isCurrent &&
        identical(nextB._queueClip, target?.clip) &&
        nextB.pausedAtStart &&
        nextB._sample?.traversal == nextB._assignment;
    final preloadFrontier = readyA
        ? nextA._sample!.sequence
        : readyB
            ? nextB._sample!.sequence
            : null;
    if (target != null &&
        preloadFrontier != null &&
        sample.playing &&
        sample.rendererPlaying &&
        !sample.eof &&
        sample.sequence >= preloadFrontier &&
        target.current()) {
      _armed = true;
    }
    if (!sample.eof || sample.endCount <= _endCount) return null;
    _endCount = sample.endCount;
    _spent = true; // A refusal never retries a crossing or selects another row.
    if (target == null) {
      if (!promoted && b == null && lease._supportsTransportCue) {
        // The original lone deck has no rotation left. Its existing passive
        // poll can now reconcile a native CUE deferral at this exact EOF.
        veto();
        lease._observeQueueEnd(sample,
            fresh: true,
            deferredReady: false,
            publish: () => plan.exhaust(onAir));
      } else {
        plan.exhaust(onAir);
      }
      return null;
    }
    if (!_armed || preloadFrontier == null) return null;
    // Veto only future admission. Once submitted, Queue must reconcile an
    // exact application while it still owns the occurrence and assignment.
    bool ownsTarget() =>
        !lease.parked &&
        identical(lease.clock.clip, onAir) &&
        target.current() &&
        (readyA ? nextA.isCurrent : nextB!.isCurrent);
    final settled = await plan.advance(onAir, target.clip, ownsTarget, (owns) {
      bool maySubmit() => current && owns();
      return readyA
          ? nextA._autoPlay(maySubmit)
          : nextB!._setPlaying(true, automatic: maySubmit);
    }, () {
      // Commit on the Queue lane, not in the poll's later continuation.
      final start =
          readyA ? nextA._sample! : nextB!._straightSample(nextB._sample!);
      lease.clock.follow(target.clip);
      lease.clock.accept(start, allowCompletion: false);
      _requested = _armed = _spent = false;
      _endCount = _bStageAttempts = 0;
      _next = null;
    });
    if (!settled) return null;
    if (!lease.parked) plan.assignmentsChanged();
    return SignedStraightPlaySettlement._(readyA ? nextA : nextB!);
  }
}
