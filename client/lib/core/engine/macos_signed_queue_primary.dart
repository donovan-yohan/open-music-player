part of 'macos_signed_queue_transport.dart';

/// A native replacement assignment with optional canonical Queue origin.
/// Loading does not select an ordinary Queue item.
final class MacosSignedQueueDeckA {
  MacosSignedQueueDeckA._(this._owner, this._incumbent, int track,
      int generation, this._ownerCurrent, this._selectionCurrent, this._acquire,
      {this.clip})
      : _key =
            (epoch: _incumbent.epoch, sourceId: track, generation: generation);

  final _SignedQueue _owner;
  final _hotCues = _HotCueAssignment();
  final MixClip? clip;
  final _PrimaryKey _incumbent, _key;
  final bool Function() _ownerCurrent, _selectionCurrent;
  final Future<_AcquiredQueueSource?> Function(bool Function()) _acquire;
  PlaybackCacheLease? _pin;
  _QueueDeckExtent? _extent;
  _Sample? _sample;
  int? _assignment;
  bool _commitFenced = false, _busy = false, _uncertain = false;
  bool get _current => !_owner.parked && _ownerCurrent();
  bool get isCurrent => identical(_owner._primary, this) && _current;
  bool get hasQueueOrigin => clip != null;
  String? get queueItemId => clip?.queueItemId;
  String? get occurrenceId => clip?.id;
  bool get playing => _sample?.playing == true;
  bool get pausedAtStart =>
      isCurrent && !_uncertain && _sample?.frame == 0 && !playing;
  int get positionMs =>
      _sample == null ? 0 : (_sample!.frame * 1000 / _sample!.rate).floor();

  Future<bool> _load(SignedQueuePlayedLoad? played,
      {MacosSignedQueueDeckB? playingPeer}) async {
    final peerCurrent = playingPeer?.capturePlayingForPrimary();
    bool Function()? sourceCurrent;
    bool selectionCurrent() =>
        _current &&
        _selectionCurrent() &&
        (peerCurrent?.call() ?? true) &&
        identical(_owner._work, this);
    bool current() => selectionCurrent() && (sourceCurrent?.call() ?? true);
    Future<Map<String, Object>?> admission() async {
      if (playingPeer case final peer?) {
        try {
          for (var attempt = 0;
              attempt < _SignedQueue._pairAttempts && current();
              ++attempt) {
            if (!peer.isCurrent ||
                !peer.playing ||
                peer._key.epoch != _key.epoch) {
              return null;
            }
            final reply = await peer._call('Observe');
            if (!current() || !peer.isCurrent) return null;
            if (reply['status'] == 'cursor') {
              final cursor = peer._read(reply);
              if (!cursor.playing ||
                  cursor.cueAudition ||
                  cursor.traversal != peer._sample?.traversal) {
                return null;
              }
              final revision = _SignedQueue._int(reply, 'primaryPeerRevision');
              if (revision > 0) {
                peer._sample = cursor;
                return {
                  'peerSourceId': peer._key.sourceId,
                  'peerGeneration': peer._key.generation,
                  'peerRevision': revision,
                  'peerTraversal': cursor.traversal,
                  'peerPlaying': true
                };
              }
              // The first post-Play cursor may settle ordinary input while
              // still carrying no stable peer fence. Observe the next turn.
            } else if (reply['status'] != 'pending') {
              return null;
            }
            await Future<void>.delayed(_owner.pollInterval);
          }
        } on StateError {
          return null;
        } on PlatformException {
          return null;
        }
        return null;
      }
      return (await _owner._readVacancy(_incumbent))?.wire;
    }

    var canRelease = true;
    final old = _owner._primary;
    try {
      final capability = await _owner._command('primaryAvailability');
      if (!current() ||
          capability['token'] != _owner._token ||
          capability['status'] != 'available') {
        return false;
      }
      final capturedAdmission = await admission();
      if (capturedAdmission == null || !current()) return false;
      final source = await _acquire(selectionCurrent);
      if (source == null) return false;
      sourceCurrent = source.admissionCurrent;
      final pin = _pin = source.pin;
      _owner._pins.add(pin);
      if (!current() ||
          !mapEquals(await admission(), capturedAdmission) ||
          !current()) {
        await _owner._releasePin(pin);
        return false;
      }
      final fields = {
        ..._key.wire,
        ...capturedAdmission,
        'incumbentSourceId': _incumbent.sourceId,
        'incumbentGeneration': _incumbent.generation,
      };
      Future<Map<Object?, Object?>> call(String verb,
          [Map<String, Object> extra = const {}]) async {
        final reply =
            await _owner._command('primary$verb', {...fields, ...extra});
        if (reply['token'] != _owner._token ||
            fields.entries.any((entry) =>
                reply[entry.key] != entry.value ||
                (entry.value is int && reply[entry.key] is! int))) {
          throw _SignedQueue._badReceipt();
        }
        return reply;
      }

      final ticket = _owner._played?.reserve(
          played,
          (slot: 'A', source: _key.sourceId, generation: _key.generation),
          _key.epoch);
      canRelease = false; // Even a lost Stage may own this pin.
      var next = 'Observe';
      try {
        final stage = await call('Stage', {
          'path': pin.localPath,
          'localFileAuthorized': true,
          'baseRate': 1.0,
          if (ticket != null) 'playedTicket': ticket.ticket,
        });
        if (stage['status'] == 'pending') {
          _owner._played?.notAdopted(ticket);
          await _owner._releasePin(pin);
          canRelease = true;
          return false;
        }
        if (stage['status'] != 'staged') next = 'Cancel';
      } catch (_) {
        next = 'Cancel';
      }
      int? incumbentFrontier;
      var commitUnknown = false, cancelling = next == 'Cancel';
      var errors = 0;
      for (var tries = 0; tries < 120 && !_owner.parked; tries++) {
        if (!current() && _assignment == null) cancelling = true;
        final verb = cancelling && !commitUnknown && _assignment == null
            ? 'Cancel'
            : next;
        next = 'Observe';
        try {
          if (verb == 'Commit') {
            if (_owner._commandPending || old?._busy == true) {
              cancelling = true;
              continue;
            }
            // Retire the exact predecessor's outstanding observations before
            // submission, not at the delayed READY reply.
            _commitFenced = true;
            _owner._fenceLegacyPrimary();
            incumbentFrontier ??= max(
                old?._sample?.sequence ?? _owner._accepted!.sequence,
                playingPeer?._sample?.sequence ?? 0);
            ticket?.enteringAssignment(incumbentFrontier);
            commitUnknown = true;
          }
          final reply = await call(verb);
          if (_owner.parked) return false;
          switch (reply['status']) {
            case 'pending':
              if (verb == 'Commit') {
                ticket?.refusedAssignment();
                commitUnknown = false;
                next = 'Commit';
              }
            case 'preparing':
              commitUnknown = false;
            case 'primed':
              if (_SignedQueue._int(reply, 'sourceRateHz') !=
                      source.extent.rateHz ||
                  _SignedQueue._int(reply, 'sourceFrames') !=
                      source.extent.frames ||
                  commitUnknown) {
                cancelling = true;
              }
              _extent = source.extent;
              commitUnknown = false;
              if (!cancelling) next = 'Commit';
            case 'submitted':
            case 'committing':
            case 'ready':
              final sequence = _SignedQueue._int(reply, 'sequence', min: 1);
              if (incumbentFrontier == null ||
                  sequence <= incumbentFrontier ||
                  _extent == null ||
                  (_assignment != null && sequence != _assignment)) {
                throw _SignedQueue._badReceipt();
              }
              _assignment = sequence;
              commitUnknown = false;
              if (reply['status'] != 'ready') {
                ticket?.observeAssignment(_key.epoch, sequence);
                break;
              }
              final traversal =
                  _SignedQueue._int(reply, 'traversalRevision', min: sequence);
              final frontier =
                  _SignedQueue._int(reply, 'structuralSequence', min: sequence);
              if (traversal != sequence ||
                  _SignedQueue._int(reply, 'assignmentSequence') != sequence ||
                  _SignedQueue._int(reply, 'sourceRateHz') != _extent!.rateHz ||
                  _SignedQueue._int(reply, 'sourceFrames') != _extent!.frames ||
                  reply['sourceFrame'] != 0.0 ||
                  reply['ready'] != true ||
                  reply['playing'] != false ||
                  reply['eof'] != false) {
                throw _SignedQueue._badReceipt();
              }
              final outgoingDrained =
                  _SignedQueue._flag(reply, 'outgoingDrained');
              ticket?.observeAssignment(_key.epoch, sequence);
              if (!outgoingDrained) break;
              await _owner._releasePin(old?._pin ?? _owner.original);
              if (_owner.parked) return false;
              canRelease = true;
              _commitFenced = false;
              // A manual load parks the incumbent projection. Straight
              // play already follows the still-playing B, not the old A.
              if (_owner._straight?.promoted != true) {
                _owner.clock.setPlaying(false);
              }
              if (!current()) {
                _owner._primary =
                    null; // Irreversible native adoption, cleanup only.
                return false;
              }
              _sample = _Sample(
                  frame: 0,
                  rate: _extent!.rateHz,
                  playing: false,
                  rendererPlaying: false,
                  cueAudition: false,
                  ready: true,
                  epoch: _key.epoch,
                  traversal: traversal,
                  eof: false,
                  endCount: 0,
                  sequence: frontier,
                  rendered: _SignedQueue._int(reply, 'renderedFrames'));
              _owner._primary = this;
              return true;
            case 'failed':
            case 'draining':
              commitUnknown = false;
              cancelling = true;
            case 'drained':
              if (_assignment != null) throw _SignedQueue._badReceipt();
              // Runner reports an admitted replacement as submitted,
              // committing or ready, never as this exact pre-commit drain.
              if (!reply.containsKey('sequence') &&
                  !reply.containsKey('assignmentSequence')) {
                _owner._played?.drainedUnadopted(ticket?.ticket);
              }
              await _owner._releasePin(pin);
              canRelease = true;
              _commitFenced = false;
              if (old == null) {
                _owner._legacyAFrozen = false;
                _owner._beginObserving();
              }
              return false;
            default:
              throw _SignedQueue._badReceipt();
          }
        } catch (_) {
          if (++errors == 3) {
            return false; // Still retain uncertain native custody.
          }
          // A lost Commit is reconciled by observing, never by resubmission.
          if (!commitUnknown && _assignment == null) cancelling = true;
        }
        await Future<void>.delayed(_owner.pollInterval);
      }
      return false;
    } finally {
      if (canRelease && identical(_owner._work, this)) _owner._work = null;
    }
  }

  _Sample _read(Map<Object?, Object?> reply) {
    if (!_owner._matchesKey(reply, _key) ||
        _SignedQueue._int(reply, 'assignmentSequence') != _assignment) {
      throw _SignedQueue._badReceipt();
    }
    final next = _SignedQueue._parseSample(reply, _extent!);
    final old = _sample!;
    if (next.sequence < old.sequence ||
        next.traversal < old.traversal ||
        next.rendered < old.rendered ||
        next.endCount < old.endCount) {
      throw _SignedQueue._badReceipt();
    }
    return next;
  }

  Future<bool> refresh() => _control('Snapshot');
  Future<bool> setPlaying(bool playing) {
    _owner._straight?.veto();
    return _control(playing ? 'Play' : 'Pause', playing: playing);
  }

  Future<bool> _autoPlay(bool Function() ownerCurrent) async {
    bool current() => isCurrent && ownerCurrent();
    final initial = _sample;
    if (!current() ||
        initial == null ||
        !initial.ready ||
        initial.frame != 0 ||
        initial.playing ||
        initial.traversal != _assignment ||
        !_owner._beginPairWork()) {
      return false;
    }
    var mayHaveStarted = false, submitted = false;
    try {
      final key = {..._key.wire, 'traversalRevision': initial.traversal};
      int? sequence;
      for (var i = 0; i < _SignedQueue._pairAttempts && current(); ++i) {
        mayHaveStarted = true;
        final wire = await _owner._command('primaryAutoPlay', key);
        if (!_owner._matchesKey(wire, _key) ||
            wire['traversalRevision'] != initial.traversal) {
          return false;
        }
        if (wire['status'] == 'pending') {
          mayHaveStarted = false;
          await Future<void>.delayed(_owner.pollInterval);
          continue;
        }
        if (wire['status'] != 'submitted') return false;
        submitted = true;
        sequence = _SignedQueue._int(wire, 'sequence',
            min: max(initial.sequence, _owner._pairFrontier) + 1);
        break;
      }
      if (sequence == null) return false;
      for (var i = 0; i < _SignedQueue._pairAttempts && isCurrent; ++i) {
        final wire = await _owner._command('primarySnapshot', _key.wire);
        if (!isCurrent) return false;
        if (wire['straightPlayVetoed'] == true) _owner._straight?.veto();
        final sample = _read(wire);
        if (sample.traversal != initial.traversal) return false;
        if (sample.sequence >= sequence) {
          if (!_isStraightPlayApplication(sample, initial,
              sequence: sequence, frames: _extent!.frames)) {
            return false;
          }
          if (sample.ready || sample.eof) {
            _sample = sample;
            mayHaveStarted = false;
            return true;
          }
        }
        await Future<void>.delayed(_owner.pollInterval);
      }
      return false;
    } on PlatformException catch (error) {
      if (!submitted &&
          const {'stale_traversal', 'stale_source', 'not_ready', 'unavailable'}
              .contains(error.code) &&
          error.details is Map &&
          (error.details as Map)['token'] == _owner._token) {
        mayHaveStarted = false;
      }
      return false;
    } catch (_) {
      return false;
    } finally {
      if (mayHaveStarted) _uncertain = true;
      _owner._pairBusy = false;
    }
  }

  Future<bool> _control(String verb,
      {bool? playing,
      bool Function()? stillCurrent,
      SignedQueueFLX4Command? flx4Intent}) async {
    bool current() => isCurrent && (stillCurrent?.call() ?? true);
    if (!current() ||
        _busy ||
        _owner._work != null ||
        _owner._pairBusy ||
        _uncertain) {
      return false;
    }
    if (playing != null && playing == this.playing) return false;
    _busy = true;
    try {
      final reply = await _owner._command('primary$verb', {
        ..._key.wire,
        if (flx4Intent != null) 'flx4Intent': flx4Intent.id,
      });
      if (!current() || _owner._work != null) {
        if (playing != null) _uncertain = true;
        return false;
      }
      final next = _read(reply);
      if (playing != null) {
        final previous = _sample!;
        if (next.sequence <= previous.sequence ||
            next.traversal != previous.traversal ||
            next.playing != playing ||
            next.rendererPlaying != playing ||
            !next.ready) {
          throw _SignedQueue._badReceipt();
        }
      }
      _sample = next;
      return true;
    } on PlatformException catch (error) {
      if (flx4Intent != null && _owner._expiredFLX4(error)) {
        throw const SignedQueueFLX4Unadmitted();
      }
      if (playing == true &&
          error.code == 'at_end' &&
          error.details is Map &&
          (error.details as Map)['token'] == _owner._token) {
        return false;
      }
      if (playing != null && isCurrent) _uncertain = true;
      return false;
    } catch (_) {
      if (playing != null && isCurrent) _uncertain = true;
      return false;
    } finally {
      _busy = false;
    }
  }
}
