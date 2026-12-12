part of 'macos_signed_queue_transport.dart';

enum SignedQueueLoopAction {
  markIn('in'),
  markOut('out'),
  range('range'),
  exit('exit');

  const SignedQueueLoopAction(this.operation);
  final String operation;
}

enum SignedQueueLoopSize {
  one(1),
  two(2),
  four(4),
  eight(8),
  sixteen(16);

  const SignedQueueLoopSize(this.beats);
  final int beats;
}

typedef SignedQueueLoopRange = ({double start, double end});
typedef SignedQueueLoopMarks = ({double start, double? end});
typedef SignedQueueLoopGrid = ({
  DesktopDjSourceKey key,
  bool Function() current,
  SignedQueueLoopRange? Function(double, SignedQueueLoopSize) rangeAt
});

typedef _LoopMarks = ({_HotCueKey key, int sequence, double start, double end});

// The slot survives modal coverage. A replacement view may observe an exact
// admitted ticket, never retry an unsent edge belonging to the old view.
final class _ManualLoopJournal {
  ({_HotCueKey key, SignedQueueLoopSize size})? refusedRange;
  _LoopIntent? intent;
  int traversalFloor = 0;
  _LoopMarks? _marks;
  _LoopMarks? get marks => _marks;
  set marks(_LoopMarks? value) {
    _marks =
        value != null && value.key.traversal >= traversalFloor ? value : null;
  }

  // Continue observing admitted edges, but a late receipt cannot redraw
  // a loop that the renderer already cleared on scratch Begin.
  void retireBefore(int traversal) {
    traversalFloor = max(traversalFloor, traversal);
    _marks = null;
  }
}

final class _LoopIntent {
  _LoopIntent(this.key, this.action, this.current, this.physical,
      this.previousIn, this.range, this.size);
  static int _serial = 0;
  final int request = ++_serial;
  final SignedQueueLoopRange? range;
  final SignedQueueLoopSize size;
  final _HotCueKey key;
  final double? previousIn;
  final SignedQueueLoopAction action;
  final bool Function() current;
  final SignedQueueFLX4Command? physical;
  bool uncertain = false;
  int? sequence;
  _LoopMarks? receipt;
}

extension SignedQueueManualLoops on MacosSignedQueueHotCues {
  ValueListenable<double?> get loopCursor => _loopFrame;
  bool get supportsManualLoops => _owner._supportsManualLoop;

  _LoopMarks? get _marks {
    final marks = _slotCues.loop.marks;
    return marks?.key == _key ? marks : null;
  }

  bool get hasLoopIn => (_marks?.start ?? -1) >= 0;
  SignedQueueLoopSize? get refusedLoopSize {
    final refused = _slotCues.loop.refusedRange;
    return refused?.key == _key ? refused?.size : null;
  }

  bool get looping => (_marks?.end ?? -1) >= 0;

  /// The independent waveform poll can see a settled top grab before
  /// deckBObserve returns. A delayed frame must not clear a successor loop.
  VoidCallback? captureLoopScratch(DesktopDjSourceSnapshot source) {
    final journal = _slotCues.loop;
    if (_b == null || (journal.marks == null && journal.intent == null)) {
      return null;
    }
    final key = _assignmentKey;
    if (key == null || !_matchesSource(source.key, source.extent)) return null;
    return () {
      if (!_matchesSource(source.key, source.extent) || key != _assignmentKey) {
        return;
      }
      journal.retireBefore(key.traversal + 1);
      _peerCursorAccepted = false;
      _peerLoopKeyBeingRefreshed = null;
      _publish();
    };
  }

  /// The last settled renderer marks on this traversal. A null end means IN
  /// is armed. Plot reads must not use the input gate (_key can retire it).
  SignedQueueLoopMarks? loopMarksFor(DesktopDjSourceSnapshot source) {
    final marks = _slotCues.loop.marks;
    if (marks == null ||
        marks.start < 0 ||
        !_matchesSource(source.key, source.extent) ||
        marks.key != _assignmentKey ||
        marks.start >= source.extent.frames ||
        marks.end > source.extent.frames) {
      return null;
    }
    return (start: marks.start, end: marks.end == -1 ? null : marks.end);
  }

  VoidCallback? loopAction(SignedQueueLoopAction action,
      {required bool Function() inputCurrent,
      SignedQueueLoopGrid? grid,
      SignedQueueLoopSize size = SignedQueueLoopSize.four,
      SignedQueueFLX4Command? physical}) {
    final key = _loopReady, journal = _slotCues.loop, marks = journal.marks;
    bool inputValid() =>
        inputCurrent() &&
        (action != SignedQueueLoopAction.range ||
            (_supportsRange &&
                grid != null &&
                grid.current() &&
                grid.key.output == _WaveformIdentity(_owner) &&
                grid.key.outputEpoch == key?.epoch &&
                grid.key.sourceId == key?.source &&
                grid.key.generation == key?.generation &&
                grid.key.slot ==
                    (_b == null ? DesktopDjSlot.a : DesktopDjSlot.b)));
    SignedQueueLoopRange? bounds() {
      if (action != SignedQueueLoopAction.range) return null;
      final frame = _setFrame;
      return frame == null ? null : grid?.rangeAt(frame, size);
    }

    bool eligible(SignedQueueLoopRange? range) =>
        key != null &&
        key == _key &&
        _loopReady == key &&
        (_ordinaryReady ||
            (_owner._pairIdle && _peerLoopKeyBeingRefreshed == key)) &&
        _acceptsInput() &&
        inputValid() &&
        identical(marks, journal.marks) &&
        journal.intent == null &&
        _slotCues.transportContact == null &&
        _slotCues.recall == null &&
        switch (action) {
          SignedQueueLoopAction.range => !hasLoopIn && range != null,
          SignedQueueLoopAction.markIn => !looping,
          SignedQueueLoopAction.markOut => hasLoopIn && !looping,
          SignedQueueLoopAction.exit => physical == null ? hasLoopIn : looping,
        };
    if (key == null || !eligible(bounds())) return null;
    return () {
      // Freeze the accepted cursor's measured bounds before any refresh or veto.
      final range = bounds();
      if (!eligible(range)) return;
      _owner._straight?.veto();
      journal.refusedRange = null;
      journal.intent = _LoopIntent(
          key, action, inputValid, physical, marks?.start, range, size);
      _publish();
      unawaited(_poll());
    };
  }

  Future<void> _pollLoop() async {
    final key = _key;
    if (key == null) return;
    final journal = _slotCues.loop, intent = journal.intent;
    if (journal.marks?.key != key) journal.marks = null;
    if (_loopReady != key) _loopReady = null;
    if (intent == null) {
      if (_loopReady == null && _ordinaryReady) {
        Map<Object?, Object?> reply;
        try {
          reply = await _call('loopState');
        } on MissingPluginException {
          _loopUnavailable = true;
          return;
        } on PlatformException {
          return; // A failed optional read does not retire the hot cue bank.
        }
        if (_key == key &&
            _envelope(reply) &&
            reply.length == 3 &&
            reply['status'] == 'unavailable') {
          _loopUnavailable = true;
          return;
        }
        if (_key == key &&
            _envelope(reply) &&
            reply['status'] == 'ready' &&
            _matches(reply, key, command: false)) {
          _supportsRange = reply['beatLoop'] == true;
          _loopReady = key;
        }
      }
      return;
    }
    final captured = intent.key, seq = intent.sequence;
    final out =
        intent.action == SignedQueueLoopAction.markOut || intent.range != null;
    // The traversal may have changed precisely because the unknown OUT won.
    if (captured.epoch != key.epoch ||
        captured.source != key.source ||
        captured.generation != key.generation) {
      journal.intent = null;
      return;
    }
    final resolving = seq == null && intent.uncertain;
    if (!resolving && key != captured && !(out && seq == key.traversal)) {
      journal.intent = null;
      return;
    }
    if (intent.receipt case final marks?) {
      if (key == marks.key) {
        journal.marks = marks;
        journal.intent = null;
      }
      return;
    }
    if (seq == null && !resolving) {
      if (!intent.current() ||
          !_acceptsInput() ||
          !_ordinaryReady ||
          intent.physical?.canSubmit() == false) {
        journal.intent = null;
        return;
      }
      intent.uncertain = true;
    }
    final fields = <String, Object>{
      'outputEpoch': captured.epoch,
      'sourceId': captured.source,
      'generation': captured.generation,
      'traversalRevision': captured.traversal,
      'operation': intent.action.operation,
      'loopRequest': intent.request,
      if (intent.range case final range?) ...{
        'loopInFrame': range.start,
        'loopOutFrame': range.end
      },
      if (seq != null) 'sequence': seq,
      if (seq == null && !resolving && intent.physical != null)
        'flx4Intent': intent.physical!.id
    };
    Map<Object?, Object?> reply;
    try {
      reply = await _call(
          seq == null && !resolving ? 'loopSubmit' : 'loopObserve', fields);
    } on PlatformException catch (error) {
      final details = error.details;
      if (!resolving &&
          seq == null &&
          details is Map &&
          details['token'] == _token &&
          details['drained'] == false &&
          const {
            'flx4_expired',
            'stale_source',
            'stale_epoch',
            'stale_traversal',
            'loop_conflict',
            'output_failed',
            'beat_loop_unavailable',
            'loop_range_unavailable',
            'native_refused'
          }.contains(error.code) &&
          identical(journal.intent, intent)) {
        if (error.code == 'loop_range_unavailable' &&
            intent.range != null &&
            _key == captured) {
          journal.refusedRange = (key: captured, size: intent.size);
        }
        journal.intent = null;
        _loopReady = null;
      }
      return;
    } on Exception {
      return; // No second submit on an ambiguous reply.
    }
    final current = _assignmentKey;
    if (current == null || !_envelope(reply) || journal.intent != intent) {
      return;
    }
    final status = reply['status'];
    if (resolving) {
      // Only Runner can fence an unadmitted ID or identify its admission.
      // A busy/foreign read must never turn uncertainty into another submit.
      if (!_matches(reply, captured, command: true) ||
          reply['operation'] != intent.action.operation ||
          !MacosSignedQueueHotCues._sameInt(
              reply, 'loopRequest', intent.request)) {
        return;
      }
      if (status == 'not_submitted' || status == 'superseded') {
        journal.intent = null;
        _loopReady = null;
        return;
      }
      if (status != 'submitted') return;
    }
    if (reply.length == 3 && status == 'pending') {
      intent.uncertain = false;
      return;
    }
    if (reply.length == 3 &&
        ((seq == null && status == 'unavailable') ||
            (seq != null && status == 'superseded'))) {
      journal.intent = null;
      journal.marks = null;
      _loopReady = null;
      return;
    }
    if (!_matches(reply, captured, command: true) ||
        reply['operation'] != intent.action.operation) {
      return;
    }
    final ack = reply['sequence'];
    if (ack is! int || ack <= captured.traversal) return;
    if (seq == null) {
      if (status == 'submitted') {
        intent.sequence = ack;
        _loopReady = null; // Rediscover the callback's mark version after ACK.
      }
      return;
    }
    final applied = status == 'applied';
    final traversal = applied && out ? seq : captured.traversal;
    final frontier = reply['structuralSequence'],
        start = reply['loopInFrame'],
        end = reply['loopOutFrame'];
    if (seq != ack ||
        (!applied && status != 'refused') ||
        frontier is! int ||
        frontier < seq ||
        !MacosSignedQueueHotCues._sameInt(
            reply, 'traversalRevision', traversal) ||
        start is! double ||
        end is! double ||
        !start.isFinite ||
        !end.isFinite ||
        (start != -1 && start < 0) ||
        (end != -1 && (start < 0 || end <= start))) {
      return;
    }
    if (applied &&
        !switch (intent.action) {
          SignedQueueLoopAction.range =>
            start == intent.range?.start && end == intent.range?.end,
          SignedQueueLoopAction.markIn => start >= 0 && end == -1,
          SignedQueueLoopAction.markOut =>
            start >= 0 && end > start && start == intent.previousIn,
          SignedQueueLoopAction.exit => start == -1 && end == -1,
        }) {
      return;
    }
    final marks = (
      key: (
        epoch: captured.epoch,
        source: captured.source,
        generation: captured.generation,
        traversal: traversal
      ),
      sequence: seq,
      start: start,
      end: end
    );
    if (current == marks.key) {
      journal.marks = marks;
      journal.intent = null;
    } else {
      intent.receipt = marks;
    }
  }
}
