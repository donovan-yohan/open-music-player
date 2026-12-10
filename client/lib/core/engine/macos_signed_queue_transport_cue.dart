part of 'macos_signed_queue_transport.dart';

final class MacosSignedQueueTransportCue extends ChangeNotifier {
  MacosSignedQueueTransportCue._(this._bank);
  final MacosSignedQueueHotCues _bank;
  _SignedQueue get _owner => _bank._owner;
  String get _slot => _bank._slot;
  String get _token => _bank._token;
  Timer? _retiringTimer;
  SignedQueueFLX4Command? _physical;
  _HotCueKey? _ready, _contact;
  String? _pressId;
  double _target = 0;
  int? _sequence;
  bool _released = false, _observing = false, _returning = false;
  bool _staging = false, _staged = false;
  bool _pressInFlight = false;
  bool _held = false, _busy = false, _disposed = false, _unavailable = false;
  (bool, bool, bool)? _published;

  _HotCueKey? get _key => _bank._assignmentKey;
  bool get isCurrent => !_disposed && _bank.isCurrent;
  bool get _ordinaryReady => _bank._ordinaryReady;
  double get _anchor => _bank._b == null && _owner._primary == null
      ? _owner.clip.placement.sourceStartMs * _owner._rate / 1000
      : 0;
  bool get _rolling =>
      _bank._b?._sample?.playing ?? _bank._aSample?.playing ?? false;
  bool get blocking =>
      identical(_bank._slotCues.transportContact, this) && _key != null;
  bool get held => _held;
  void observePhysical(Object? contact) {
    if (_physical != null && _physical!.id != contact) cancelContact();
  }

  bool get ready =>
      isCurrent &&
      !_unavailable &&
      _bank._acceptsInput() &&
      _ready == _key &&
      _ordinaryReady &&
      _bank._slotCues.transportContact == null &&
      _bank._slotCues.loop.intent == null &&
      _bank._slotCues.recall == null;

  /// Bind down to the traversal visible when this control was built.
  VoidCallback? Function()? pressAction(bool Function() inputCurrent,
      {SignedQueueFLX4Command? physical}) {
    if (!ready) return null;
    final key = _ready;
    return () =>
        key == _key && inputCurrent() && (physical?.canSubmit() ?? true)
            ? _press(physical)
            : null;
  }

  VoidCallback? _press(SignedQueueFLX4Command? physical) {
    if (!ready) return null;
    _physical = physical;
    _contact = _key;
    _target = _anchor;
    _bank._slotCues.transportContact = this;
    _owner._straight?.veto();
    _released = _observing = _returning = _staging = _staged = false;
    _sequence = null;
    // A retained release owns only this capture, never a later press.
    final contact = _pressId = _newSignedQueueId();
    notifyListeners(); // Fence competing actions before a pending Press RPC.
    unawaited(_poll());
    return () {
      if (identical(_pressId, contact)) cancelContact();
    };
  }

  void cancelContact() {
    final captured = _contact;
    if (captured == null || _released) return;
    _released = true;
    // Fence ingress without waiting for either staged Press RPC. An ordinary
    // refill can restore the taps before the initial Submit reaches native.
    // The exact outcome still decides whether a real Release is owed.
    if (_pressInFlight && _key != null) {
      unawaited(_call('Cancel', _edge(captured, 'press'))
          .then<void>((_) {}, onError: (Object _, StackTrace __) {}));
    }
    unawaited(_poll());
  }

  Map<String, Object> _edge(_HotCueKey captured, String operation) => {
        'outputEpoch': captured.epoch,
        'sourceId': captured.source,
        'generation': captured.generation,
        'traversalRevision': captured.traversal,
        'targetFrame': _target,
        'operation': operation,
        'contactId': _pressId!,
      };

  void _finish() {
    if (identical(_bank._slotCues.transportContact, this)) {
      _bank._slotCues.transportContact = null;
    }
    _contact = _ready = null;
    _pressId = null;
    _held = false;
    _physical = null;
    _retiringTimer?.cancel();
  }

  Future<void> _poll() async {
    if (_busy || !_owner._supportsTransportCue || _unavailable) return;
    _busy = true;
    try {
      final key = _key;
      if (key == null) {
        _finish();
        _retiringTimer?.cancel();
        return;
      }
      if (_contact == null) {
        if (isCurrent &&
            !_unavailable &&
            _ordinaryReady &&
            (_ready != key || _rolling)) {
          final wire = await _call('State', {'targetFrame': _anchor});
          if (_key != key || !_owns(wire)) return;
          if ((wire['status'] == 'ready' || wire['status'] == 'stageable') &&
              _matches(wire, key, 'traversalRevision')) {
            _ready = key;
          } else if (wire['status'] == 'target_unavailable') {
            _ready = null;
          } else if (wire['status'] == 'unavailable') {
            _unavailable = true;
            _retiringTimer?.cancel();
          }
        }
        return;
      }
      if (!isCurrent) _released = true;
      if (_held && !_released) return;
      final captured = _contact!;
      final submit = !_observing;
      final operation = _returning ? 'release' : 'press';
      final args = _edge(captured, operation);
      if (submit && !_returning && _physical != null) {
        args['flx4Intent'] = _physical!.id;
      }
      if (_sequence case final sequence?) args['sequence'] = sequence;
      if (submit && !_returning && (_released || key != captured)) {
        // No FIFO admission. An entered decode still owns its page bank, but
        // its successful reply must never be published from this retired hold.
        if (_staging) {
          final cancellation = await _call('Cancel', _edge(captured, 'press'));
          if (!_owns(cancellation) || cancellation['status'] != 'cancelled') {
            return;
          }
        }
        _finish();
        return;
      }
      _observing = true; // unknown reply => observe this edge, never resend it
      _pressInFlight = submit && !_returning;
      final wire = await _call(
          submit ? (_staged ? 'Commit' : 'Submit') : 'Observe', args);
      _pressInFlight = false;
      if (_key == null || !_owns(wire)) return;
      final status = wire['status'];
      if (wire.length == 3) {
        if (status == 'pending' && submit) {
          _observing = false; // positively not queued
        } else if (status == 'not_submitted' &&
            !submit &&
            _returning &&
            _sequence == null &&
            _key!.traversal <= captured.traversal) {
          // Only authoritative nonadmission can rearm this exact Release. A
          // passive cursor may lag the Press ACK; never recapture its key.
          _observing = false;
        } else if ((status == 'not_submitted' && _sequence == null) ||
            status == 'superseded' ||
            status == 'unavailable') {
          _finish();
        }
        return;
      }
      if (!_matches(wire, captured, 'commandTraversalRevision') ||
          wire['operation'] != operation ||
          wire['targetFrame'] != _target) {
        return;
      }
      if (submit &&
          !_returning &&
          wire['sequence'] == null &&
          (status == 'staging' || status == 'staged')) {
        // A prepared bank is not admission. Commit requires a later owner
        // turn while this exact physical contact is still down.
        _staging = true;
        _staged = status == 'staged';
        _observing = false;
        return;
      }
      final ack = wire['sequence'];
      if (ack is! int ||
          ack <= captured.traversal ||
          (_sequence != null && ack != _sequence)) {
        return;
      }
      if (submit) {
        if (status == 'submitted') _sequence = ack;
        return;
      }
      final frontier = wire['structuralSequence'];
      if (frontier is! int || frontier < ack) return;
      if (status == 'refused' &&
          MacosSignedQueueHotCues._sameInt(
              wire, 'traversalRevision', captured.traversal)) {
        _finish();
      } else if (status == 'applied' &&
          MacosSignedQueueHotCues._sameInt(wire, 'traversalRevision', ack) &&
          wire['audition'] is bool) {
        // The receipt can precede the passive A/B cursor refresh.
        if ((_owner._queueEnd?.sample.sequence ?? ack) < ack) {
          _owner._queueEnd = null;
        }
        if (_returning || wire['audition'] == false) {
          _finish();
        } else {
          _held = true;
          _returning = true;
          _contact = (
            epoch: captured.epoch,
            source: captured.source,
            generation: captured.generation,
            traversal: ack
          );
          _sequence = null;
          _observing = _staging = _staged = false;
        }
      }
    } on MissingPluginException {
      _unavailable = true;
      _finish();
    } on PlatformException catch (error) {
      final detail = error.details;
      if (detail is Map &&
          detail['token'] == _token &&
          const {
            'flx4_expired',
            'stale_lease',
            'not_active',
            'retiring',
            'stale_epoch',
            'stale_source',
            'stale_traversal',
            'cue_conflict',
            'hotcue_target_unavailable',
            'output_failed',
          }.contains(error.code)) {
        if (_staging && _contact != null) {
          unawaited(_call('Cancel', _edge(_contact!, 'press'))
              .then<void>((_) {}, onError: (Object _, StackTrace __) {}));
        }
        _finish();
      }
    } on Exception {
      // Some adapters can lose an admitted reply without a PlatformException.
      // The next poll observes this command rather than submitting it again.
    } on StateError {
      // Missing/malformed map: recover only by observing the original edge.
    } finally {
      _pressInFlight = false;
      _busy = false;
      final projection = (ready, held, blocking);
      if (!_disposed && projection != _published) {
        _published = projection;
        notifyListeners();
      }
    }
  }

  bool _owns(Map<Object?, Object?> wire) =>
      wire['token'] == _token && wire['slot'] == _slot;

  bool _matches(Map<Object?, Object?> wire, _HotCueKey key, String traversal) =>
      wire['outputEpoch'] is int &&
      wire['outputEpoch'] == key.epoch &&
      wire['sourceId'] is int &&
      wire['sourceId'] == key.source &&
      wire['generation'] is int &&
      wire['generation'] == key.generation &&
      wire[traversal] is int &&
      wire[traversal] == key.traversal;

  Future<Map<Object?, Object?>> _call(String suffix,
          [Map<String, Object> args = const {}]) =>
      _owner._command('transportCue$suffix', {'slot': _slot, ...args});

  @override
  void dispose() {
    _disposed = true;
    if (_contact == null) {
      _retiringTimer?.cancel();
    } else {
      _retiringTimer =
          Timer.periodic(_owner.pollInterval, (_) => unawaited(_poll()));
      cancelContact(); // close/retire wins, or the exact old edge returns
    }
    super.dispose();
  }
}
