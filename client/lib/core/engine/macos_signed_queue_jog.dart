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

/// Keep one in-flight turn and one unsent target. The signed native lane owns
/// motion, terminal retries and the lost-contact timeout after view teardown.
final class DesktopDjJogContact {
  DesktopDjJogContact._(
      this._bank, this._current, this._acceptedTraversal, this._wire);
  final MacosSignedQueueHotCues _bank;
  final bool Function() _current;
  final Map<String, Object> _wire;
  int _acceptedTraversal;
  var _phase = _JogPhase.held;
  bool _released = false, _sending = false;
  double? _pending;
  bool get top => _wire['top'] == true;
  bool get playing => _wire['playing'] == true;
  bool get active => _phase == _JogPhase.held && _canSend;
  bool get draining => _phase == _JogPhase.draining;
  bool get _canSend =>
      _phase != _JogPhase.ended &&
      _current() &&
      _bank.isCurrent &&
      identical(_bank._slotCues.jog, this);

  void turn(double value) {
    if (!active) return finish(cancel: true);
    if (_sending) {
      _pending =
          top || playing ? value : ((_pending ?? 0) + value).clamp(-45.0, 45.0);
    } else {
      unawaited(_send('turn', value));
    }
  }

  Future<void> _send(String action, double value) async {
    _sending = true;
    try {
      for (var attempt = 0; attempt < 5 && _canSend; attempt++) {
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
            traversal < _acceptedTraversal) {
          break;
        }
        _acceptedTraversal = traversal;
        _sending = false;
        final next = _pending;
        _pending = null;
        if (!_canSend) return finish(cancel: true);
        if (next != null && next != 0) {
          unawaited(_send('turn', next));
        } else if (draining) {
          finish();
        }
        return;
      }
    } on Exception {
      // Never retry an uncertain submission as a fresh grab.
    } on StateError {
      // A malformed receipt cannot authorize more motion.
    }
    finish(cancel: true);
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
    _pending = null;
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
