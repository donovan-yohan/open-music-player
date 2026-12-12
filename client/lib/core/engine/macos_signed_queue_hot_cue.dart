part of 'macos_signed_queue_transport.dart';

typedef _HotCueKey = ({int epoch, int source, int generation, int traversal});

final class MacosSignedQueueHotCues extends ChangeNotifier {
  MacosSignedQueueHotCues._(this._owner, this._a, this._b, this._token,
      this._epoch, DesktopDjSlot deck, this._stillCurrent, this._acceptsInput)
      : _slot = deck == DesktopDjSlot.a ? 'A' : 'B',
        _slotCues =
            _b?._hotCues ?? _owner._primary?._hotCues ?? _owner._hotCues {
    transportCue = MacosSignedQueueTransportCue._(this)
      ..addListener(_cueChanged);
    _timer = Timer.periodic(_owner.pollInterval, (_) => unawaited(_poll()));
    unawaited(_poll());
  }

  late final MacosSignedQueueTransportCue transportCue;
  void _cueChanged() {
    if (!_disposed) notifyListeners();
  }

  static const padCount = 8;
  final _SignedQueue _owner;
  final _PrimaryKey? _a;
  _Sample? get _aSample => _a == null ? null : _owner._hotCueSample(_a!);
  final MacosSignedQueueDeckB? _b;
  final String _token, _slot;
  final int _epoch;
  final bool Function() _stillCurrent, _acceptsInput;
  List<_HotCuePad> get _pads => _slotCues.pads;
  late final Timer _timer;
  final _origin = Object();
  bool _disposed = false, _retired = false, _unavailable = false;
  (
    _HotCueKey?,
    bool,
    bool,
    bool,
    bool,
    bool,
    _HotCueKey?,
    _LoopMarks?,
    _LoopIntent?
  )? _shown;
  _HotCueKey? _loopReady;
  bool _supportsRange = false;
  final _loopFrame = ValueNotifier<double?>(null);
  bool _loopUnavailable = false;
  _HotCueKey? _ready;
  bool _peerCursorAccepted = false;
  _HotCueKey? _peerLoopKeyBeingRefreshed;

  final _HotCueAssignment _slotCues;

  // The native lease/slot can survive loss of the current input view.
  _HotCueKey? get _assignmentKey {
    final b = _b;
    final a = _aSample;
    if (_owner.parked ||
        _owner._token != _token ||
        _owner._accepted?.epoch != _epoch ||
        (b == null ? a == null : !b.isCurrent || b._key.epoch != _epoch)) {
      return null;
    }
    return (
      epoch: _epoch,
      source: b?._key.sourceId ?? _a!.sourceId,
      generation: b?._key.generation ?? _a!.generation,
      traversal: b?._sample?.traversal ?? a!.traversal,
    );
  }

  bool get isCurrent => _key != null;

  _HotCueKey? get _key {
    if (!_disposed && !_retired && _stillCurrent()) {
      final key = _assignmentKey;
      if (key != null) return key;
    }
    _retireInput();
    return null;
  }

  void _retireInput() {
    _retired = true;
    _timer.cancel();
    retireInputIntent();
  }

  /// Drops only this view's unsent pad intent. Already admitted/uncertain
  /// structural receipts remain assignment-owned even under modal coverage.
  void retireInputIntent() {
    transportCue.cancelContact();
    final jog = _slotCues.jog;
    if (jog?._bank == this) jog!.finish(cancel: true);
    final recall = _slotCues.recall;
    if (recall != null && recall.origin == _origin) {
      if (recall.phase == _HotCuePhase.unsubmitted || recall.isPrivate) {
        _settle();
      } else if (recall.phase == _HotCuePhase.uncertain) {
        // A concurrent commit may already be admitted. Cancel only its private
        // pages, without dropping assignment-level uncertainty or receipts.
        _cancelPreparation(recall);
      }
    }
  }

  bool get available => _ready != null;

  // A view can retire before the assignment's exact Release settles.
  bool get transportCueActive =>
      _slotCues.jog != null ||
      _slotCues.transportContact != null ||
      (_b?._sample?.cueAudition ?? _aSample?.cueAudition) == true;

  // Do not send ordinary transport on an addressed deck with a potentially
  // stale traversal. The peer is independent. A later accepted cursor can
  // restore ordinary transport after a lost reply, but never rearm the pads.
  bool get blocksTransport {
    if (_slotCues.transportContact != null || _slotCues.jog != null) {
      return true;
    }
    final recall = _slotCues.recall;
    final key = _key;
    final intent = _slotCues.loop.intent;
    if (key != null && intent != null) {
      if (!intent.uncertain ||
          intent.sequence != null ||
          intent.key.traversal == key.traversal) {
        return true;
      }
    }
    return key != null &&
        recall != null &&
        (recall.phase != _HotCuePhase.uncertain ||
            key.traversal == recall.key.traversal);
  }

  bool owns(MacosSignedQueueDeckA? primary, MacosSignedQueueDeckB? peer) =>
      isCurrent &&
      (_b == null ? identical(_owner._primary, primary) : identical(_b, peer));

  bool get _ordinaryReady {
    final b = _b;
    return _slotCues.jog == null &&
        _owner._pairIdle &&
        (b == null
            ? _aSample?.ready == true &&
                !(_owner._primary?._uncertain ?? _owner._legacyPrimaryUncertain)
            : _peerCursorAccepted &&
                (b._sample?.ready == true || b._sample?.eof == true));
  }

  double? get _setFrame {
    final b = _b;
    if ((_aSample?.cueAudition ?? b?._sample?.cueAudition) == true) return null;
    final frame = b == null ? _aSample?.frame : b._sample?.frame;
    final extent = b == null
        ? _owner._primary?._extent?.frames ?? _owner._frames
        : b._extent?.frames;
    return frame != null && extent != null && frame < extent ? frame : null;
  }

  bool hasCue(int pad) =>
      pad >= 1 && pad <= padCount && isCurrent && _pads[pad - 1].frame != null;

  bool _matchesSource(DesktopDjSourceKey key, SignedQueueExtent wave) {
    if (_disposed || _retired || !_stillCurrent()) return false;
    final assignment = _assignmentKey;
    final (clip, pin, sequence, extent) = switch ((_b, _owner._primary)) {
      (final b?, _) => (b._queueClip, b._pin, b._assignment, b._extent),
      (_, final a?) => (a.clip, a._pin, a._assignment, a._extent),
      _ => (_owner.clip, _owner.original, _owner._assignment, _owner.extent),
    };
    if (assignment == null ||
        key.slot != (_b == null ? DesktopDjSlot.a : DesktopDjSlot.b) ||
        key.output != _WaveformIdentity(_owner) ||
        key.outputEpoch != assignment.epoch ||
        key.sourceId != assignment.source ||
        key.generation != assignment.generation ||
        key.assignmentSequence != sequence ||
        key.occurrenceId != clip?.id ||
        key.queueItemId != clip?.queueItemId ||
        pin == null ||
        key.rendition != _WaveformIdentity(pin) ||
        wave != extent?.wave) {
      return false;
    }
    return true;
  }

  /// Read the assignment's pad bank, not recall readiness or a particular
  /// traversal. Unlike the input gate, a plot read must never retire intent.
  List<({int pad, double frame})> markersFor(DesktopDjSourceSnapshot source) {
    if (!_matchesSource(source.key, source.extent)) return const [];
    return List.unmodifiable([
      for (final (index, mark) in _pads.indexed)
        if (mark.frame case final frame?
            when frame >= 0 && frame < source.extent.frames)
          (pad: index + 1, frame: frame),
    ]);
  }

  bool get supportsBeatJump => _owner._supportsHotCue && !_unavailable;
  int? get jumpTraversal => _ready?.traversal;

  VoidCallback? beatJumpAction({
    required bool Function() inputCurrent,
    required SignedQueueLoopGrid grid,
    required SignedQueueExtent extent,
    required double? Function(double) targetAt,
  }) {
    final key = _ready;
    if (key == null) return null;
    final loop = _slotCues.loop;
    final marks = loop.marks;
    bool current() =>
        inputCurrent() &&
        grid.current() &&
        _matchesSource(grid.key, extent) &&
        _key == key &&
        identical(loop.marks, marks) &&
        !hasLoopIn &&
        loop.intent == null &&
        !transportCueActive &&
        (_ordinaryReady ||
            (_owner._pairIdle && _peerLoopKeyBeingRefreshed == key)) &&
        _setFrame != null;
    double? target() {
      if (_ready != key ||
          _slotCues.recall != null ||
          !_acceptsInput() ||
          !current()) {
        return null;
      }
      final frame = targetAt(_setFrame!);
      return frame != null && frame >= 0 && frame < extent.frames
          ? frame
          : null;
    }

    if (target() == null) return null;
    return () {
      // Freeze the accepted fractional cursor at activation. Refresh and
      // staging may revoke that target, never recompute it on a later beat.
      final frame = target();
      if (frame == null) return;
      _recall(_HotCueRecall(_origin, key, null, frame, current, null));
      notifyListeners();
    };
  }

  void _recall(_HotCueRecall recall) {
    _owner._straight?.veto();
    _slotCues.recall = recall;
    unawaited(_poll());
  }

  VoidCallback? action(int pad,
      {required bool Function() inputCurrent,
      bool clear = false,
      SignedQueueFLX4Command? physical}) {
    if (pad < 1 || pad > padCount) return null;
    final index = pad - 1;
    final mark = _pads[index];
    final key = _ready;
    final previous = _slotCues.recall;
    bool eligible() =>
        inputCurrent() &&
        _acceptsInput() &&
        key != null &&
        _key == key &&
        _ready == key &&
        _ordinaryReady &&
        _slotCues.transportContact == null &&
        _slotCues.loop.intent == null &&
        identical(_slotCues.recall, previous) &&
        (previous == null ||
            (previous.isPrivate &&
                previous.pad != null &&
                previous.pad != pad &&
                !clear &&
                mark.frame != null)) &&
        identical(_pads[index], mark) &&
        (mark.frame != null || !clear && _setFrame != null);
    if (key == null || !eligible()) return null;
    return () {
      // A rendered pointer/menu callback can outlive this traversal or pad.
      if (!eligible()) return;
      final frame = mark.frame;
      if (clear || frame == null) {
        // The latest ordinary, accepted source sample on the captured key.
        // Neither set nor clear issues any command or changes Play intent.
        _pads[index] = _HotCuePad(clear ? null : _setFrame!);
      } else {
        if (previous != null) _cancelPreparation(previous);
        _recall(
            _HotCueRecall(_origin, key, pad, frame, inputCurrent, physical));
      }
      notifyListeners();
    };
  }

  Future<Map<Object?, Object?>> _call(String method,
      [Map<String, Object> fields = const {}]) async {
    final reply = await MacosSignedQueueTransport._channel
        .invokeMethod<Object?>(
            method, {'token': _token, 'slot': _slot, ...fields});
    return reply is Map<Object?, Object?> ? reply : const {};
  }

  bool _envelope(Map<Object?, Object?> reply) =>
      reply['token'] == _token && reply['slot'] == _slot;

  bool _matches(Map<Object?, Object?> reply, _HotCueKey key,
          {required bool command}) =>
      _sameInt(reply, 'outputEpoch', key.epoch) &&
      _sameInt(reply, 'sourceId', key.source) &&
      _sameInt(reply, 'generation', key.generation) &&
      _sameInt(
          reply,
          command ? 'commandTraversalRevision' : 'traversalRevision',
          key.traversal);

  static bool _sameInt(Map<Object?, Object?> wire, String name, int value) =>
      wire[name] is int && wire[name] == value;

  void _disable() {
    _ready = null;
    _unavailable = true;
    if (!_owner._supportsManualLoop &&
        !_owner._supportsTransportCue &&
        !_owner._supportsJog) {
      _timer.cancel();
    }
  }

  void _publish() {
    if (!isCurrent) return;
    if (_supportsRange || _owner._supportsHotCue) _loopFrame.value = _setFrame;
    final shown = (
      _ready,
      _ordinaryReady,
      _setFrame != null,
      blocksTransport,
      transportCueActive,
      _slotCues.recall?.isPrivate == true,
      _loopReady,
      _slotCues.loop.marks,
      _slotCues.loop.intent
    );
    if (shown == _shown) return;
    _shown = shown;
    notifyListeners();
  }

  Future<void> _poll() async {
    if (_key == null ||
        (_unavailable &&
            !_owner._supportsManualLoop &&
            !_owner._supportsTransportCue &&
            !_owner._supportsJog)) {
      return;
    }
    final slot = _slotCues;
    if (slot.reading) {
      _publish();
      return;
    }
    slot.reading = true;
    try {
      final recall = slot.recall;
      // Observe accepted callback cursors without running Deck Play or Seek.
      // B does not have the legacy A engine's passive sample timer.
      if (_owner._pairIdle &&
          (_b != null ||
              _ready != null ||
              recall != null ||
              _owner._supportsManualLoop ||
              _owner._supportsTransportCue ||
              slot.jog != null)) {
        // A dropped passive sample does not excuse observing an admitted
        // receipt or create another submit right.
        try {
          final settling = slot.jog;
          final afterRelease = settling?._released == true;
          await _refreshCursor();
          // A's cache can outlive an entire playing rim without a traversal
          // change. Only a passive sample stamped for this contact counts.
          // B's live Observe rejects inGesture and pre-ACK snapshots.
          if (afterRelease &&
              identical(settling, slot.jog) &&
              (_b == null
                  ? _aSample?.settledJogContact == settling!._wire['contact']
                  : _peerCursorAccepted) &&
              (_key?.traversal ?? 0) >= settling!._acceptedTraversal) {
            slot.jog = null;
          }
        } on PlatformException {
          // Keep the last accepted sample.
        } on StateError {
          // An invalid cursor never replaces the accepted sample.
        }
      }
      if (_owner._supportsTransportCue) await transportCue._poll();
      if (_owner._supportsManualLoop && !_loopUnavailable) await _pollLoop();
      final key = _key;
      if (key == null || !_owner._supportsHotCue || _unavailable) return;
      if (recall != null && recall.phase != _HotCuePhase.uncertain) {
        await _advance(recall, key);
      } else if (_ready != key) {
        // An uncertain assignment can still report READY, but cannot invent
        // an observe ticket or dispatch any new pad action.
        _ready = null;
        if (!_ordinaryReady) return;
        final reply = await _call('hotCueState');
        if (_key != key || !_envelope(reply)) return;
        if (reply['status'] == 'ready' &&
            _matches(reply, key, command: false)) {
          _ready = key;
        } else if (reply.length == 3 && reply['status'] == 'unavailable') {
          _disable();
        }
      }
    } on MissingPluginException {
      if (isCurrent) _disable();
    } on PlatformException catch (error) {
      if (isCurrent &&
          const {'stale_lease', 'not_active', 'retiring'}
              .contains(error.code)) {
        _disable();
      }
    } on Exception {
      // An unsuccessful discovery has no admission authority.
    } finally {
      slot.reading = false;
      _publish();
    }
  }

  Future<void> _refreshCursor() async {
    final revision = _owner._pairRevision;
    bool current() =>
        isCurrent && _owner._pairIdle && revision == _owner._pairRevision;
    if (_b case final b?) {
      final before = b._sample;
      // A loop press can retain intent on the last accepted key while its
      // refresh is entered. The refresh must still succeed before submission.
      _peerLoopKeyBeingRefreshed =
          _peerCursorAccepted && (before?.ready == true || before?.eof == true)
              ? _key
              : null;
      _peerCursorAccepted = false;
      late final Map<Object?, Object?> reply;
      try {
        reply = await b._call('Observe');
      } finally {
        _peerLoopKeyBeingRefreshed = null;
      }
      if (!current() ||
          !identical(before, b._sample) ||
          reply['status'] != 'cursor') {
        return;
      }
      // Follow acknowledged jog/recall traversal independently of pad intent.
      // EOF is already keyed by Runner; its count is cumulative, not a veto on
      // a new traversal. A cursor alone never settles an outstanding write.
      final cursor = b._observeCursor(reply, allowUnready: true, passive: true);
      if (cursor.settled == null) {
        if (before != null && cursor.traversal > before.traversal) {
          _slotCues.loop.retireBefore(cursor.traversal);
        }
        return;
      }
      if (cursor.traversal < _slotCues.loop.traversalFloor) return;
      b._sample = cursor.settled;
      _peerCursorAccepted = true;
    } else if (_owner._primary case final a?) {
      final before = a._sample;
      final reply = await _owner._command('primarySnapshot', a._key.wire);
      if (current() && identical(before, a._sample)) a._sample = a._read(reply);
    }
  }

  Map<String, Object> _fields(_HotCueRecall recall) => {
        'outputEpoch': recall.key.epoch,
        'sourceId': recall.key.source,
        'generation': recall.key.generation,
        'traversalRevision': recall.key.traversal,
        'targetFrame': recall.frame,
      };

  void _cancelPreparation(_HotCueRecall recall) {
    final ticket = recall.preparation;
    if (ticket == null || recall.cancelled || recall.sequence != null) return;
    recall.cancelled = true;
    unawaited(() async {
      try {
        await _call(
            'hotCueCancel', {..._fields(recall), 'preparation': ticket});
      } on Exception {
        // The native stage also retires with its input and file owners.
      }
    }());
  }

  void _settle() {
    if (_slotCues.recall case final recall?) _cancelPreparation(recall);
    _slotCues.recall = null;
    _ready = null;
  }

  bool _ownedNonadmission(PlatformException error) {
    final details = error.details;
    return details is Map &&
        details['token'] == _token &&
        details['drained'] == false &&
        const {
          'stale_source',
          'stale_epoch',
          'stale_traversal',
          'hotcue_conflict',
          'hotcue_target_unavailable',
          'flx4_expired',
          'output_failed',
          'native_refused',
        }.contains(error.code);
  }

  Future<void> _advance(_HotCueRecall recall, _HotCueKey key) async {
    final captured = recall.key;
    final sequence = recall.sequence;
    if (recall.phase == _HotCuePhase.applied) {
      if (key.traversal >= sequence!) _settle();
      return;
    }
    final initial = recall.phase == _HotCuePhase.unsubmitted;
    final preparing = recall.phase == _HotCuePhase.preparing;
    final commit = recall.phase == _HotCuePhase.prepared;
    final submit = initial || commit;
    if (submit || preparing) {
      // Only the originating view may dispatch/resend its confirmed unsent
      // intent. A rebound view may observe an admitted ticket, not submit it.
      if (recall.origin != _origin ||
          !recall.inputCurrent() ||
          recall.physical?.canSubmit() == false ||
          key != captured) {
        _settle();
        return;
      }
      if (!initial && ++recall.preparationPolls > _SignedQueue._pairAttempts) {
        _settle();
        return;
      }
      if (!_ordinaryReady || !_acceptsInput()) return;
      if (submit) recall.phase = _HotCuePhase.uncertain;
    }
    final fields = {
      ..._fields(recall),
      if (sequence != null) 'sequence': sequence,
      if (commit || preparing) 'preparation': recall.preparation!,
      if ((submit || preparing) && recall.physical != null)
        'flx4Intent': recall.physical!.id,
    };
    // A detached view may finish the wire leg it started, but only for its
    // exact still-owned native assignment and intent. The shared read guard
    // stays held until this continuation exits.
    _HotCueKey? replyOwner() =>
        identical(_slotCues.recall, recall) ? _assignmentKey : null;
    Map<Object?, Object?> reply;
    try {
      reply = await _call(
          initial
              ? 'hotCueSubmit'
              : preparing
                  ? 'hotCuePrepare'
                  : commit
                      ? 'hotCueCommit'
                      : 'hotCueObserve',
          fields);
    } on PlatformException catch (error) {
      if (replyOwner() != null && _ownedNonadmission(error)) {
        if (initial &&
            error.code == 'hotcue_target_unavailable' &&
            _owner._supportsHotCueWindow &&
            _key == captured &&
            recall.inputCurrent()) {
          recall.preparation = ++_owner._nextHotCuePreparation;
          recall.phase = _HotCuePhase.preparing;
        } else if (submit || preparing) {
          _settle();
        }
      } else if (preparing && identical(_slotCues.recall, recall)) {
        _settle(); // Prepare cannot admit a structural command.
      }
      return;
    } on Exception {
      if (preparing && identical(_slotCues.recall, recall)) _settle();
      // Lost submit stays uncertain; a known ticket may be observed again.
      return;
    }
    final current = replyOwner();
    if (current == null) return;
    if (!_envelope(reply)) {
      if (preparing) _settle();
      return;
    }
    final status = reply['status'];
    if (preparing) {
      if (reply.length == 3 && status == 'pending') return;
      if (status == 'prepared' &&
          !reply.containsKey('sequence') &&
          _sameInt(reply, 'preparation', recall.preparation!) &&
          _matches(reply, captured, command: true) &&
          reply['targetFrame'] == recall.frame) {
        recall.phase = _HotCuePhase.prepared;
      } else {
        _settle();
      }
      return;
    }
    if (reply.length == 3 && submit && status == 'pending') {
      if (isCurrent && recall.inputCurrent()) {
        recall.phase =
            commit ? _HotCuePhase.prepared : _HotCuePhase.unsubmitted;
      } else {
        _settle();
      }
      return;
    }
    if (reply.length == 3 && submit && status == 'unavailable') {
      _settle();
      if (isCurrent) _disable();
      return;
    }
    if (reply.length == 3 && !submit && status == 'superseded') {
      _settle();
      return;
    }
    final target = reply['targetFrame'];
    if (!_matches(reply, captured, command: true) ||
        target is! num ||
        !target.isFinite ||
        target != recall.frame) {
      return;
    }
    final ack = reply['sequence'];
    if (ack is! int || ack <= captured.traversal) return;
    if (submit) {
      if (status == 'submitted') {
        recall.sequence = ack;
        recall.phase = _HotCuePhase.admitted;
      }
      return;
    }
    if (ack != sequence || (status != 'applied' && status != 'refused')) return;
    final frontier = reply['structuralSequence'];
    final traversal = status == 'applied' ? ack : captured.traversal;
    if (frontier is! int ||
        frontier < ack ||
        !_sameInt(reply, 'traversalRevision', traversal)) {
      return;
    }
    // Ordinary traversal never settles a ticket by itself. Now that the
    // matching receipt is proven, also require ordinary A/B catch-up.
    if (status == 'applied' && current.traversal < ack) {
      recall.phase = _HotCuePhase.applied;
    } else {
      _settle();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _retireInput();
    transportCue.removeListener(_cueChanged);
    transportCue.dispose();
    _loopFrame.dispose();
    super.dispose();
  }
}

final class _HotCuePad {
  _HotCuePad(this.frame);
  final double? frame;
}

/// One operation and wire continuation for the lifetime of a native slot.
final class _HotCueAssignment {
  MacosSignedQueueTransportCue? transportContact;
  DesktopDjJogContact? jog;
  final loop = _ManualLoopJournal();
  final pads =
      List.generate(MacosSignedQueueHotCues.padCount, (_) => _HotCuePad(null));
  _HotCueRecall? recall;
  bool reading = false;
}

enum _HotCuePhase {
  unsubmitted,
  preparing,
  prepared,
  uncertain,
  admitted,
  applied
}

final class _HotCueRecall {
  _HotCueRecall(this.origin, this.key, this.pad, this.frame, this.inputCurrent,
      this.physical);
  final Object origin;
  final _HotCueKey key;
  final int? pad; // A measured jump has no stored pad.
  final double frame;
  final bool Function() inputCurrent;
  final SignedQueueFLX4Command? physical;
  _HotCuePhase phase = _HotCuePhase.unsubmitted;
  int? sequence, preparation;
  int preparationPolls = 0;
  bool cancelled = false;
  bool get isPrivate =>
      phase == _HotCuePhase.preparing || phase == _HotCuePhase.prepared;
}
