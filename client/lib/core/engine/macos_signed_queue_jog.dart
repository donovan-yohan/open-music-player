part of 'macos_signed_queue_transport.dart';

extension DesktopDjJogInput on MacosSignedQueueHotCues {
  bool get supportsJog => _owner._supportsJog;

  DesktopDjJogContact? grabJog(DesktopDjSourceKey source,
      {required bool top, required bool Function() inputCurrent}) {
    final key = _key;
    if (!supportsJog ||
        key == null ||
        !inputCurrent() ||
        !_acceptsInput() ||
        !_owner._pairIdle ||
        blocksTransport ||
        transportCueActive ||
        _slotCues.recall != null ||
        _slotCues.loop.intent != null ||
        source.output != _WaveformIdentity(_owner) ||
        source.slot.name.toUpperCase() != _slot ||
        source.outputEpoch != key.epoch ||
        source.sourceId != key.source ||
        source.generation != key.generation ||
        source.assignmentSequence !=
            (_b?._assignment ??
                _owner._primary?._assignment ??
                _owner._assignment)) {
      return null;
    }
    final contact = DesktopDjJogContact._(this, inputCurrent, key.traversal, {
      'token': _token,
      'outputEpoch': key.epoch,
      'slot': _slot,
      'sourceId': key.source,
      'generation': key.generation,
      'assignmentSequence': source.assignmentSequence,
      'traversalRevision': key.traversal,
      'contact': ++_owner._nextJogContact,
      'top': top,
      'playing': _b?.playing ?? _aSample!.playing,
    });
    _slotCues.jog = contact;
    _owner._straight?.veto();
    _publish();
    unawaited(contact._send('begin', 0));
    return contact;
  }
}

enum _JogPhase { held, draining, ended }

/// Serialize turns behind Begin. Keep the latest velocity, but preserve paused
/// reversals because native clamps each relative seek at the source bounds.
final class DesktopDjJogContact {
  DesktopDjJogContact._(
      this._bank, this._current, this._acceptedTraversal, this._wire);
  final MacosSignedQueueHotCues _bank;
  final bool Function() _current;
  final Map<String, Object> _wire;
  int _acceptedTraversal;
  var _phase = _JogPhase.held;
  bool _released = false, _sending = false;
  final _pending = <double>[];
  bool _renew = false;
  bool get top => _wire['top'] == true;
  bool get playing => _wire['playing'] == true;
  bool get active => _phase == _JogPhase.held && _canSend;
  bool get draining => _phase == _JogPhase.draining;
  bool get _canSend =>
      _phase != _JogPhase.ended &&
      _current() &&
      _bank.isCurrent &&
      identical(_bank._slotCues.jog, this);

  void continuePausedRim() {
    if (!active || top || playing) return;
    if (_sending) {
      // One unsent renewal at most. Any queued detent will renew it instead.
      _renew = _pending.isEmpty;
    } else {
      unawaited(_send('contact', 0));
    }
  }

  void turn(double value) {
    if (!active) return finish(cancel: true);
    _renew = false;
    if (!_sending) {
      unawaited(_send('turn', value));
    } else if (top || playing) {
      _pending
        ..clear()
        ..add(value);
    } else {
      // Bound the entire backlog to half a revolution, even when alternating.
      final remaining = _pending.fold(45.0, (left, run) => left - run.abs());
      final steps = value.clamp(-remaining, remaining);
      if (steps == 0) return;
      if (_pending.isNotEmpty && _pending.last.sign == steps.sign) {
        _pending.last += steps;
      } else {
        _pending.add(steps);
      }
    }
  }

  Future<void> _send(String action, double value) async {
    _sending = true;
    try {
      for (var attempt = 0; attempt < 5 && _canSend; attempt++) {
        if (action == 'contact' && draining) return _advance();
        final args = {..._wire, 'action': action, 'value': value};
        final result = await _SignedQueue._call('djDeckJog', args);
        if (!args.entries.every((e) => result[e.key] == e.value)) break;
        if (result['status'] == 'pending') {
          await Future<void>.delayed(const Duration(milliseconds: 4));
          continue;
        }
        final traversal = result['acceptedTraversal'];
        if (result['status'] != 'accepted' ||
            traversal is! int ||
            traversal < _acceptedTraversal ||
            (action == 'contact' && traversal != _acceptedTraversal)) {
          break;
        }
        _acceptedTraversal = traversal;
        return _advance();
      }
    } on Exception {
      // Never retry an uncertain submission as a fresh grab.
    } on StateError {
      // A malformed receipt cannot authorize more motion.
    }
    finish(cancel: true);
  }

  void _advance() {
    _sending = false;
    if (!_canSend) return finish(cancel: true);
    if (_pending.isNotEmpty) {
      unawaited(_send('turn', _pending.removeAt(0)));
    } else if (draining) {
      finish();
    } else if (_renew) {
      _renew = false;
      unawaited(_send('contact', 0));
    }
  }

  void finish({bool cancel = false}) {
    if (_phase == _JogPhase.ended) return;
    // Paused navigation is relative. Up commits already captured detents;
    // Cancel and live velocity controls never replay motion after release.
    if (!cancel && !top && !playing && _sending) {
      _phase = _JogPhase.draining;
      return;
    }
    _phase = _JogPhase.ended;
    _pending.clear();
    unawaited(_release(cancel));
  }

  Future<void> _release(bool cancel) async {
    try {
      await _SignedQueue._call('djDeckJog', {
        ..._wire,
        'action': cancel ? 'cancel' : 'end',
        'value': 0.0,
      }).timeout(const Duration(milliseconds: 850));
    } on Exception {
      // Settle through the ordinary passive cursor, never an optimistic ACK.
    } on StateError {
      // Same recovery as a lost reply.
    } finally {
      _released = true;
    }
  }
}
