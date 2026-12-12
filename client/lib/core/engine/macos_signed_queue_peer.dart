part of 'macos_signed_queue_transport.dart';

/// An exact assignment installed in slot B, with optional Queue origin.
/// A detached ticket cannot be rebound.
final class MacosSignedQueueDeckB {
  MacosSignedQueueDeckB._(
      this._owner, this._queueClip, this._key, this._ownerCurrent);

  final _SignedQueue _owner;
  final _hotCues = _HotCueAssignment();
  final MixClip? _queueClip;
  final _PrimaryKey _key;
  final bool Function() _ownerCurrent;
  _QueueDeckExtent? _extent;
  PlaybackCacheLease? _pin;
  int? _assignment;
  _PeerSample? _sample;
  bool _retiring = false, _uncertain = false;
  int? _detachSequence;
  String? _playedTicket;

  bool get hasQueueOrigin => _queueClip != null;
  String? get queueItemId => _queueClip?.queueItemId;
  String? get occurrenceId => _queueClip?.id;
  bool get playing => _sample?.playing == true;
  bool get pausedAtStart => isCurrent && _sample?.frame == 0 && !playing;

  int get positionMs =>
      _sample == null ? 0 : (_sample!.frame * 1000 / _extent!.rateHz).floor();
  bool get isCurrent => _sample != null && !_retiring && !_uncertain && _owned;
  bool get acceptsPlaybackInput => isCurrent;

  /// A retained manual A pick cannot rebase to a later B traversal.
  bool Function() capturePlayingForPrimary() {
    final traversal = _sample?.traversal;
    var retired = false;
    return () {
      retired |= !isCurrent ||
          !playing ||
          traversal == null ||
          _sample?.traversal != traversal ||
          _sample?.cueAudition != false;
      return !retired;
    };
  }

  bool get _owned =>
      !_owner.parked && identical(_owner._peer, this) && _ownerCurrent();
  Map<String, Object> get _identity => _key.assignmentWire;

  Future<Map<Object?, Object?>> _call(String verb,
      [Map<String, Object> fields = const {}]) async {
    final reply =
        await _owner._command('deckB$verb', {..._identity, ...fields});
    if (reply['token'] != _owner._token || !_key.matchesAssignment(reply)) {
      throw _SignedQueue._badReceipt();
    }
    return reply;
  }

  Future<bool> _load(PlaybackCacheLease pin, _QueueDeckExtent extent,
      bool Function() current, int frontier, SignedQueuePlayedLoad? played,
      {VoidCallback? onStagePending}) async {
    _pin = pin;
    _extent = extent;
    _owner._pins.add(pin);
    final ticket = _owner._played?.reserve(
        played,
        (slot: 'B', source: _key.sourceId, generation: _key.generation),
        _key.epoch);
    _playedTicket = ticket?.ticket;
    Map<Object?, Object?> stage;
    try {
      stage = await _call('Stage', {
        'path': pin.localPath,
        'localFileAuthorized': true,
        'baseRate': 1.0,
        if (ticket != null) 'playedTicket': ticket.ticket,
      });
    } on PlatformException catch (error) {
      final details = error.details;
      if (details is Map<Object?, Object?> &&
          details['token'] == _owner._token &&
          details['stageNotAdopted'] == true &&
          _key.matchesAssignment(details)) {
        _owner._played?.notAdopted(ticket);
        await _finish();
      }
      return false;
    }
    if (stage['status'] == 'pending' &&
        !stage.containsKey('sequence') &&
        !stage.containsKey('assignmentSequence')) {
      _owner._played?.notAdopted(ticket);
      // Runner did not take the descriptor; nothing may reuse this ticket.
      await _finish();
      onStagePending?.call();
      return false;
    }
    if (!current() || stage['status'] != 'staged') return false;
    for (var i = 0; i < _SignedQueue._pairAttempts && current(); ++i) {
      final observed = await _call('Observe');
      if (!current()) return false;
      switch (observed['status']) {
        case 'pending':
        case 'preparing':
          break;
        case 'primed':
          _checkExtent(observed);
          ticket?.enteringAssignment(frontier);
          final commit = await _call('Commit');
          final sequence = commit['sequence'];
          if (commit['status'] == 'submitted' &&
              sequence is int &&
              sequence > frontier) {
            // An admitted assignment still owns its retire sequence even if
            // selection was revoked while the Commit reply was in flight.
            _assignment = sequence;
            ticket?.observeAssignment(_key.epoch, sequence);
          } else if (commit['status'] == 'pending') {
            ticket?.refusedAssignment();
          }
          if (!current()) return false;
          if (commit['status'] == 'pending') break; // Explicit non-admission.
          if (commit['status'] != 'submitted') return false;
          if (_assignment == null) throw _SignedQueue._badReceipt();
          final sample = await _waitForCursor(_assignment!, current);
          if (sample == null ||
              sample.traversal != _assignment ||
              sample.frame != 0 ||
              sample.playing ||
              sample.cueAudition) {
            return false;
          }
          _sample = sample;
          return true;
        default:
          return false;
      }
      await Future<void>.delayed(_owner.pollInterval);
    }
    return false;
  }

  void _checkExtent(Map<Object?, Object?> reply) {
    if (_SignedQueue._int(reply, 'sourceFrames') != _extent!.frames ||
        _SignedQueue._int(reply, 'sourceRateHz') != _extent!.rateHz) {
      throw _SignedQueue._badReceipt();
    }
  }

  // The passive pad observer can follow a new acknowledged traversal. Operation
  // waits and handback still validate against their captured key.
  _PeerSample _read(Map<Object?, Object?> reply,
          {bool straight = false,
          bool allowUnready = false,
          bool followTraversal = false,
          bool passive = false}) =>
      _observeCursor(reply,
              straight: straight,
              allowUnready: allowUnready,
              followTraversal: followTraversal,
              passive: passive)
          .settled ??
      (throw _SignedQueue._badReceipt());

  // A gesture can prove traversal supersession, never a transport sample.
  ({int traversal, _PeerSample? settled}) _observeCursor(
      Map<Object?, Object?> reply,
      {bool straight = false,
      bool allowUnready = false,
      bool followTraversal = false,
      bool passive = false}) {
    _checkExtent(reply);
    final assignment = _assignment!;
    final previous = _sample;
    final frame = reply['sourceFrame'];
    final traversal =
        _SignedQueue._int(reply, 'traversalRevision', min: assignment);
    final sequence =
        _SignedQueue._int(reply, 'structuralSequence', min: traversal);
    final rendered = _SignedQueue._int(reply, 'renderedFrames');
    final playing = _SignedQueue._flag(reply, 'playing');
    final cueAudition = reply.containsKey('cueAudition') &&
        _SignedQueue._flag(reply, 'cueAudition');
    final eof = _SignedQueue._flag(reply, 'eof');
    final endCount = _SignedQueue._int(reply, 'naturalEndCount');
    final ready = _SignedQueue._flag(reply, 'ready');
    if (_SignedQueue._int(reply, 'assignmentSequence') != assignment ||
        _SignedQueue._int(reply, 'outputEpoch') != _key.epoch ||
        (!allowUnready && !ready) ||
        (!straight &&
            !passive &&
            (eof || endCount != (previous?.endCount ?? 0))) ||
        frame is! double ||
        !frame.isFinite ||
        frame < 0 ||
        (eof
            ? (frame != _extent!.frames ||
                playing ||
                cueAudition ||
                endCount == 0)
            : frame > _extent!.frames ||
                (frame == _extent!.frames && (playing || !cueAudition))) ||
        (previous != null &&
            (traversal < previous.traversal ||
                (!passive &&
                    !followTraversal &&
                    traversal != previous.traversal) ||
                sequence < previous.sequence ||
                rendered < previous.rendered ||
                (!passive && !followTraversal && frame < previous.frame) ||
                endCount < previous.endCount))) {
      throw _SignedQueue._badReceipt();
    }
    if (_SignedQueue._flag(reply, 'inGesture')) {
      return (traversal: traversal, settled: null);
    }
    final sample = (
      frame: frame,
      ready: ready,
      playing: playing,
      traversal: traversal,
      sequence: sequence,
      rendered: rendered,
      cueAudition: cueAudition,
      eof: eof,
      endCount: endCount,
      appliedPlaySequence: _SignedQueue._readPlaySequence(reply),
    );
    return (traversal: traversal, settled: sample);
  }

  Future<_PeerSample?> _waitForCursor(int floor, bool Function() current,
      {bool straight = false, _PeerSample? automaticFrom}) async {
    final automatic = automaticFrom != null;
    for (var i = 0; i < _SignedQueue._pairAttempts && current(); ++i) {
      final reply = await _call('Observe');
      if (!current()) return null;
      if ((straight || automatic) && reply['straightPlayVetoed'] == true) {
        _owner._straight?.veto();
      }
      switch (reply['status']) {
        case 'cursor':
          final next = _read(reply,
              straight: straight || automatic, allowUnready: automatic);
          if (next.sequence < floor) break;
          if (automaticFrom != null &&
              !_isStraightPlayApplication(
                  _straightSample(next), _straightSample(automaticFrom),
                  sequence: floor, frames: _extent!.frames)) {
            return null;
          }
          if (next.ready || (automatic && next.eof)) return next;
        case 'pending':
          break;
        case 'committing' when _sample == null:
          if (_SignedQueue._int(reply, 'sequence', min: 1) != _assignment) {
            return null;
          }
        default:
          return null;
      }
      await Future<void>.delayed(_owner.pollInterval);
    }
    return null;
  }

  _Sample _straightSample(_PeerSample sample) => _Sample(
        frame: sample.frame,
        rate: _extent!.rateHz,
        epoch: _key.epoch,
        traversal: sample.traversal,
        sequence: sample.sequence,
        rendered: sample.rendered,
        ready: sample.ready,
        playing: sample.playing,
        rendererPlaying: sample.playing,
        cueAudition: sample.cueAudition,
        eof: sample.eof,
        endCount: sample.endCount,
        appliedPlaySequence: sample.appliedPlaySequence,
      );

  /// Explicit Play/Pause; admission alone never publishes an intent.
  Future<bool> setPlaying(bool playing,
      {SignedQueueFLX4Command? flx4Intent}) async {
    _owner._straight?.veto();
    return _setPlaying(playing, flx4Intent: flx4Intent);
  }

  Future<bool> _setPlaying(bool playing,
      {bool Function()? automatic, SignedQueueFLX4Command? flx4Intent}) async {
    bool current() => isCurrent && (automatic?.call() ?? true);
    if (!current() || this.playing == playing || !_owner._beginPairWork()) {
      if (flx4Intent != null) throw const SignedQueueFLX4Unadmitted();
      return false;
    }
    var admitted = false, submitted = false;
    try {
      final previous = _sample!;
      final key = {
        'outputEpoch': _key.epoch,
        'traversalRevision': previous.traversal,
        if (automatic != null) 'straightPlay': true,
        if (flx4Intent != null) 'flx4Intent': flx4Intent.id,
      };
      for (var i = 0; i < _SignedQueue._pairAttempts && current(); ++i) {
        if (flx4Intent?.canSubmit() == false) {
          throw const SignedQueueFLX4Unadmitted();
        }
        admitted = true; // A lost submit can have entered the native owner.
        final reply = await _call(playing ? 'Play' : 'Pause', key);
        if (reply['status'] == 'pending') {
          admitted = false;
          // Retry only explicit non-admission with the original intent key.
          await Future<void>.delayed(_owner.pollInterval);
          continue;
        }
        if (reply['status'] != 'submitted') return false;
        submitted = true;
        final sequence = _SignedQueue._int(reply, 'sequence',
            min: (previous.sequence > _owner._pairFrontier
                    ? previous.sequence
                    : _owner._pairFrontier) +
                1);
        // The intent predicate limits submission/retries, not observation of
        // a command already admitted by Runner on this still-owned deck.
        final next = await _waitForCursor(sequence, () => isCurrent,
            automaticFrom: automatic != null ? previous : null);
        if (next == null ||
            (automatic == null && (next.playing != playing || next.eof))) {
          return false;
        }
        _sample = next;
        admitted = false;
        return true;
      }
      if (flx4Intent != null && !admitted) {
        throw const SignedQueueFLX4Unadmitted();
      }
      return false;
    } on SignedQueueFLX4Unadmitted {
      rethrow;
    } on PlatformException catch (error) {
      if (!submitted && flx4Intent != null && _owner._expiredFLX4(error)) {
        admitted = false;
        throw const SignedQueueFLX4Unadmitted();
      }
      final details = error.details;
      if (!submitted &&
          (error.code == 'at_end' || error.code == 'not_ready') &&
          details is Map<Object?, Object?> &&
          details['token'] == _owner._token) {
        admitted = false;
      }
      return false;
    } catch (_) {
      return false;
    } finally {
      if (admitted) _uncertain = true;
      _owner._pairBusy = false;
    }
  }

  /// Retire B only. Failure retains its native and cache custody. A successor
  /// may only stage after this exact generation's worker join.
  Future<bool> detach() async {
    if (!_owned || !_owner._beginPairWork()) return false;
    try {
      return await _detach(() => !_owner.parked);
    } catch (_) {
      return false;
    } finally {
      _owner._pairBusy = false;
    }
  }

  Future<bool> _detach(bool Function() current,
      {bool requireUnassign = false}) async {
    _retiring = true;
    // Runner explicitly makes exact detach idempotent (including a retained
    // unassign sequence); do not mistake a stale-source error for a join.
    for (var i = 0; i < _SignedQueue._pairAttempts && current(); ++i) {
      final reply = await _call(_detachSequence == null ? 'Detach' : 'Observe');
      switch (reply['status']) {
        case 'drained':
          // Manual replacement cannot treat a bare drain on the initial
          // request as the unassign admission it needs to authorize Stage.
          // Existing close/recovery callers can still reconcile a retained
          // drain after an earlier reply was lost.
          final sequence = _detachSequence;
          if (requireUnassign &&
              (sequence == null ||
                  (reply.containsKey('sequence') &&
                      _SignedQueue._int(reply, 'sequence') != sequence))) {
            return false;
          }
          // Only a preceding exact zero unassign proves no B assignment was
          // admitted. An ordinary (even joined) detach still owes Played.
          if (sequence == 0 &&
              !reply.containsKey('sequence') &&
              !reply.containsKey('assignmentSequence')) {
            _owner._played?.drainedUnadopted(_playedTicket);
          }
          if (requireUnassign) {
            _owner._pairFrontier = max(_owner._pairFrontier, sequence!);
          }
          await _finish();
          return true;
        case 'submitted' when _detachSequence == null:
          final assignment = _assignment;
          final floor = assignment == null
              ? 0
              : requireUnassign
                  ? max(_sample?.sequence ?? assignment, _owner._pairFrontier) +
                      1
                  : assignment + 1;
          final sequence = _SignedQueue._int(reply, 'sequence', min: floor);
          // A captured candidate without an acknowledged assignment needs the
          // explicit pre-assignment cancellation, not an unknown positive one.
          if (requireUnassign && assignment == null && sequence != 0) {
            return false;
          }
          _detachSequence = sequence;
        case 'draining' when _detachSequence != null:
          if (_SignedQueue._int(reply, 'sequence') != _detachSequence) {
            return false;
          }
        case 'pending':
          break;
        default:
          return false;
      }
      await Future<void>.delayed(_owner.pollInterval);
    }
    return false;
  }

  Future<void> _finish() async {
    if (_pin case final pin?) {
      await _owner._releasePin(pin);
      _pin = null;
    }
    if (identical(_owner._peer, this)) _owner._peer = null;
  }
}

typedef _PeerSample = ({
  int? appliedPlaySequence,
  bool eof,
  int endCount,
  double frame,
  bool ready,
  bool playing,
  bool cueAudition,
  int traversal,
  int sequence,
  int rendered,
});

extension _AssignmentWire on _PrimaryKey {
  Map<String, Object> get assignmentWire => {
        'sourceId': sourceId,
        'generation': generation,
      };

  bool matchesAssignment(Object? reply) =>
      reply is Map<Object?, Object?> &&
      assignmentWire.entries
          .every((e) => reply[e.key] is int && reply[e.key] == e.value);
}

extension _OccupiedQueue on _SignedQueue {
  bool _ownsPair(_PrimaryKey a, MacosSignedQueueDeckA? primary,
          MacosSignedQueueDeckB peer) =>
      _primaryKey == a &&
      identical(_primary, primary) &&
      identical(_peer, peer) &&
      peer.isCurrent &&
      peer._key.epoch == a.epoch &&
      !_legacyPrimaryUncertain &&
      primary?._uncertain != true;

  _PrimaryKey? _currentToneKey(DesktopDjSlot slot) {
    final key = switch (slot) {
      DesktopDjSlot.a => _legacyPrimaryUncertain || _primary?._uncertain == true
          ? null
          : _primaryKey,
      DesktopDjSlot.b => _peer?.isCurrent == true ? _peer!._key : null,
    };
    return parked ? null : key;
  }

  bool _hasTone(DesktopDjSlot slot, SignedQueueToneControl control) {
    final discovered = _toneAssignments[slot];
    return !_mixerUncertain &&
        discovered != null &&
        _currentToneKey(slot) == discovered.key &&
        (!control.requiresEq || discovered.eq) &&
        (control != SignedQueueToneControl.gain || discovered.gain);
  }

  bool _ownsStrip(DesktopDjSlot slot, MacosSignedQueueDeckA? primary,
          MacosSignedQueueDeckB? peer, _PrimaryKey key) =>
      _currentToneKey(slot) == key &&
      (slot == DesktopDjSlot.a
          ? identical(primary, _primary)
          : identical(peer, _peer));

  bool _matchesMixerState(Map<Object?, Object?> state, int epoch,
          _PrimaryKey? a, _PrimaryKey? b, {SignedQueueToneControl? control}) =>
      state['token'] == _token &&
      state['status'] == 'ready' &&
      (control?.requiresEq != true || _SignedQueue._supportsEq(state)) &&
      (control != SignedQueueToneControl.gain ||
          _SignedQueue._supportsGain(state)) &&
      _SignedQueue._int(state, 'outputEpoch') == epoch &&
      (a == null || a.matchesAssignment(state['slotA'])) &&
      (b == null || b.matchesAssignment(state['slotB']));

  Future<void> _discoverTone(DesktopDjSlot slot, MacosSignedQueueDeckA? primary,
      MacosSignedQueueDeckB? peer, bool Function() ownerCurrent) async {
    final key = _currentToneKey(slot);
    if (key == null) return;
    bool current() => ownerCurrent() && _ownsStrip(slot, primary, peer, key);
    if (!current() || !_beginPairWork()) return;
    _toneAssignments.remove(slot);
    try {
      for (var i = 0; i < _SignedQueue._pairAttempts && current(); i++) {
        final state = await _command('mixerState');
        if (!current() || state['token'] != _token) return;
        if (state['status'] == 'pending') {
          await Future<void>.delayed(pollInterval);
          continue;
        }
        if (_matchesMixerState(
            state,
            key.epoch,
            slot == DesktopDjSlot.a ? key : null,
            slot == DesktopDjSlot.b ? key : null)) {
          // Filter uses the incumbent mixer. Optional controls each require
          // their own version at activation and on this exact keyed read.
          _toneAssignments[slot] = (
            key: key,
            eq: _eqEpoch == key.epoch && _SignedQueue._supportsEq(state),
            gain: _gainEpoch == key.epoch && _SignedQueue._supportsGain(state),
          );
        }
        return;
      }
    } catch (_) {
      // Optional discovery never faults or retires the ordinary dry output.
    } finally {
      _pairBusy = false;
    }
  }

  Future<SignedQueueMixerOutcome> _setMixer(MacosSignedQueueDeckA? primary,
      MacosSignedQueueDeckB? peer, double value, bool Function() ownerCurrent,
      {(DesktopDjSlot, SignedQueueToneControl)? tone,
      bool entrance = false,
      bool Function()? canSubmit,
      SignedQueueFLX4Command? flx4Intent}) async {
    final slot = tone?.$1;
    final control = tone?.$2;
    final a = slot == DesktopDjSlot.b ? null : _primaryKey;
    final b = slot == DesktopDjSlot.a ? null : peer?._key;
    final key = a ?? b;
    bool current() =>
        ownerCurrent() &&
        (slot == null
            ? a != null && peer != null && _ownsPair(a, primary, peer)
            : key != null &&
                _hasTone(slot, control!) &&
                _ownsStrip(slot, primary, peer, key));
    if (key == null ||
        canSubmit?.call() == false ||
        !value.isFinite ||
        value < (control?.minimum ?? 0) ||
        value > (control?.maximum ?? 1) ||
        _mixerUncertain ||
        !current() ||
        !_beginPairWork()) {
      return SignedQueueMixerOutcome.refused;
    }
    var possiblyAdmitted = false;
    SignedQueueMixerOutcome missed() => possiblyAdmitted
        ? SignedQueueMixerOutcome.uncertain
        : SignedQueueMixerOutcome.refused;
    try {
      final previous = _crossfaderSequence;
      final state = await _command('mixerState');
      if (!current() ||
          (entrance &&
              (previous <= 0 ||
                  state['mixInVersion'] is! int ||
                  state['mixInVersion'] != 1)) ||
          canSubmit?.call() == false ||
          flx4Intent?.canSubmit() == false ||
          !_matchesMixerState(state, key.epoch, a, b, control: control)) {
        return missed();
      }
      final floor = [
        if (a != null) (primary?._sample ?? _accepted!).sequence,
        if (b != null) peer!._sample!.sequence,
        _pairFrontier,
      ].reduce((a, b) => a > b ? a : b);
      final arguments = <String, Object>{
        'outputEpoch': key.epoch,
        'operation': control?.name ?? 'crossfader',
        if (entrance) 'previousCrossfader': previous,
        if (flx4Intent != null) 'flx4Intent': flx4Intent.id,
        'value': value,
        if (slot != null) 'slot': slot.name.toUpperCase(),
        if (a != null) 'slotA': a.assignmentWire,
        if (b != null) 'slotB': b.assignmentWire,
      };
      late Map<Object?, Object?> admission;
      // A renderer-held physical command can occupy the journal. Retry only
      // proven non-admission and never retarget across a changed owner.
      for (var i = 0;; i++) {
        if (!current() ||
            canSubmit?.call() == false ||
            flx4Intent?.canSubmit() == false) {
          return missed();
        }
        possiblyAdmitted = true;
        admission = await _command(
            entrance ? 'mixerEntrance' : 'mixerSubmit', arguments);
        if (admission['token'] != _token) return missed();
        if (!_supportsNativeCrossfader ||
            admission['status'] != 'pending' ||
            admission['physicalCrossfaderBusy'] != true ||
            i == _SignedQueue._pairAttempts - 1) {
          break;
        }
        possiblyAdmitted = false;
        await Future<void>.delayed(const Duration(milliseconds: 4));
      }
      if (admission['status'] == 'pending' ||
          admission['status'] == 'unavailable') {
        possiblyAdmitted = false;
        return missed();
      }
      if (admission['status'] != 'submitted' ||
          _SignedQueue._int(admission, 'outputEpoch') != key.epoch) {
        return missed();
      }
      final sequence = _SignedQueue._int(admission, 'sequence', min: floor + 1);
      // Read only the original admission, even if its caller retired while
      // Submit or Observe was held. No successor can enter this mixer lane.
      for (var i = 0; i < _SignedQueue._pairAttempts && !parked; ++i) {
        final reply = await _command('mixerObserve', {
          'outputEpoch': key.epoch,
          'sequence': sequence,
        });
        if (reply['token'] != _token) return missed();
        if (reply['status'] == 'pending') {
          await Future<void>.delayed(pollInterval);
          continue;
        }
        if ((reply['status'] != 'applied' && reply['status'] != 'refused') ||
            _SignedQueue._int(reply, 'outputEpoch') != key.epoch ||
            _SignedQueue._int(reply, 'sequence') != sequence) {
          return missed();
        }
        _pairFrontier =
            _SignedQueue._int(reply, 'structuralSequence', min: sequence);
        possiblyAdmitted = false;
        final acknowledged = reply['status'] == 'applied';
        // A retired view cannot publish the result, but the active pair
        // still needs its exact acknowledged sequence at the close cutoff.
        if (acknowledged &&
            slot == null &&
            a != null &&
            peer != null &&
            _ownsPair(a, primary, peer)) {
          _crossfaderSequence = sequence;
        }
        final applied = acknowledged && current();
        return applied ? SignedQueueMixerOutcome.applied : missed();
      }
      return missed();
    } on PlatformException catch (error) {
      if ((entrance || flx4Intent != null) && _expiredFLX4(error)) {
        possiblyAdmitted = false;
      }
      return missed();
    } catch (_) {
      return missed();
    } finally {
      if (possiblyAdmitted) _mixerUncertain = true;
      _pairBusy = false;
    }
  }

  Future<SignedQueueHandbackRequest?> _capturePairReturn(
      MacosSignedQueueDeckA? primary,
      MacosSignedQueueDeckB peer,
      bool Function() ownerCurrent) async {
    final key = _primaryKey;
    final bClip = peer._queueClip;
    if (key == null ||
        bClip == null ||
        _mixerUncertain ||
        !_ownsPair(key, primary, peer) ||
        !ownerCurrent() ||
        !_beginPairWork()) {
      return null;
    }
    final revision = _pairRevision, aRevision = _revision;
    bool current() =>
        ownerCurrent() &&
        !_hasCueContact &&
        _ownsPair(key, primary, peer) &&
        _pairRevision == revision &&
        _revision == aRevision;
    try {
      final priorA = primary?._sample ?? _accepted!;
      final priorB = peer._sample!;
      final wireA = await _command('primarySnapshot', key.wire);
      if (!current()) return null;
      final a = primary?._read(wireA) ?? _readSample(wireA);
      if (a.epoch != key.epoch ||
          a.traversal != priorA.traversal ||
          a.sequence < priorA.sequence ||
          a.rendered < priorA.rendered ||
          a.frame < priorA.frame ||
          !a.ready ||
          a.cueAudition ||
          (a.eof && _straight?.promoted != true) ||
          a.playing != priorA.playing ||
          a.rendererPlaying != a.playing) {
        return null;
      }
      final b = await peer._waitForCursor(a.sequence, current,
          straight: _straight?.promoted == true);
      if (!current() ||
          b == null ||
          b.cueAudition ||
          b.playing != priorB.playing ||
          b.sequence != a.sequence ||
          a.sequence < _pairFrontier ||
          (!a.playing && !b.playing)) {
        return null;
      }
      final aClip = primary == null ? clip : primary.clip;
      if (aClip == null) return null;
      final aExtent = primary?._extent ?? extent;
      final crossfaderSequence = _crossfaderSequence;
      var fenced = false, consumed = false;
      return (
        backend: this,
        fence: () {
          if (!current() ||
              _crossfaderSequence != crossfaderSequence ||
              _pairBusy ||
              _commandPending ||
              _primary?._busy == true ||
              _work != null) {
            return false;
          }
          // Suspend competing work, not the poll timer or clock: Runner may
          // positively refuse this reservation and leave both inputs live.
          _pairBusy = true;
          _revision++;
          return fenced = true;
        },
        close: () async {
          if (!fenced || consumed || drained || _closing != null) {
            throw _SignedQueue._badReceipt();
          }
          consumed = true;
          SignedQueueHandbackCursor? cursor;
          var admitted = false;
          Future<void> reserve() async {
            final reply = await _command('primaryContinue', {
              ...key.wire,
              'primaryTraversal': a.traversal,
              'peerSourceId': peer._key.sourceId,
              'peerGeneration': peer._key.generation,
              'peerTraversal': b.traversal,
              if (_supportsNativeCrossfader && crossfaderSequence > 0)
                'crossfaderSequence': crossfaderSequence,
            });
            if (_deferredContinue(reply)) return;
            _fenceInput();
            await _close(
                drainedPair: reply,
                read: (wire) {
                  cursor = _readPairTerminal(
                      wire, key, a, aClip, aExtent, peer, bClip, b);
                });
            admitted = true;
          }

          try {
            await (_closing = reserve());
            return admitted ? (cursor: cursor) : null;
          } catch (_) {
            // Unknown outcome: retain custody, no retry.
            if (!parked) _fenceInput();
            rethrow;
          } finally {
            _closing = null;
            _pairBusy = false;
          }
        },
      );
    } catch (_) {
      return null;
    } finally {
      _pairBusy = false;
    }
  }

  SignedQueueHandbackCursor? _readPairTerminal(
      Object? wire,
      _PrimaryKey key,
      _Sample a,
      MixClip aClip,
      _QueueDeckExtent aExtent,
      MacosSignedQueueDeckB peer,
      MixClip bClip,
      _PeerSample b) {
    if (wire is! Map<Object?, Object?>) return null;
    try {
      final rendered = _SignedQueue._int(wire, 'renderedFrames', min: 1);
      if (_SignedQueue._int(wire, 'schema') != 1 ||
          _SignedQueue._int(wire, 'outputEpoch') != key.epoch ||
          _SignedQueue._int(wire, 'structuralSequence') != a.sequence ||
          rendered < a.rendered ||
          rendered < b.rendered) {
        return null;
      }

      SignedQueueHandbackCursor slot(
          String name,
          _PrimaryKey key,
          MixClip clip,
          _QueueDeckExtent extent,
          int traversal,
          double observed,
          bool playing,
          bool taggedEnd) {
        final slot = wire[name];
        if (slot is! Map<Object?, Object?> ||
            !key.matchesAssignment(slot) ||
            _SignedQueue._int(slot, 'sourceRateHz') != extent.rateHz ||
            _SignedQueue._int(slot, 'traversalRevision') != traversal ||
            _SignedQueue._flag(slot, 'playing') != playing) {
          throw _SignedQueue._badReceipt();
        }
        final frame = slot['sourceFrame'];
        if (frame is! double ||
            !frame.isFinite ||
            frame < observed ||
            (frame >= extent.frames &&
                !(taggedEnd && !playing && frame == extent.frames)) ||
            (!playing && frame != observed)) {
          throw _SignedQueue._badReceipt();
        }
        return (
          cueId: clip.id,
          queueItemId: clip.queueItemId!,
          sourceFrame: frame,
          sourceRateHz: extent.rateHz,
          sourceFrames: extent.frames,
          fractionalMp3: extent.fractionalMp3,
          decodedDurationOverrideMs: extent.decodedDurationOverrideMs,
        );
      }

      final left = slot(
          'slotA', key, aClip, aExtent, a.traversal, a.frame, a.playing, a.eof);
      final right = slot('slotB', peer._key, bClip, peer._extent!, b.traversal,
          b.frame, b.playing, b.eof);
      // APPLIED is a command receipt, never an exclusive rendered route.
      // Only the terminal producer may select a slot, from the drained block.
      return switch (wire['onAir']) {
        'A' when a.playing && left.sourceFrame > 0 => left,
        'B' when b.playing && right.sourceFrame > 0 => right,
        _ => null,
      };
    } on StateError {
      return null; // Optional malformed certificate cannot revoke a drain.
    }
  }
}
