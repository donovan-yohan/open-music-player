part of 'macos_signed_queue_transport.dart';

/// Occurrence identity in the installed Queue, not a track, slot or traversal.
typedef SignedQueuePlayedOccurrence = ({
  int queueIncarnation,
  String queueItemId
});

/// Captured by the Queue/account owner at load intent. Transport retains this
/// custody after deck replacement and close, but never owns the account writer.
final class SignedQueuePlayedLoad {
  const SignedQueuePlayedLoad(
      {required this.account,
      required this.occurrence,
      required this.isCurrent,
      required this.publish});

  final Object account;
  final SignedQueuePlayedOccurrence occurrence;
  final bool Function() isCurrent;
  final void Function(SignedQueuePlayedOccurrence) publish;
}

final _playedUuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');

String _newPlayedTicket() {
  final random = Random.secure();
  final bytes = List.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex =
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

typedef _PlayedKey = ({String slot, int source, int generation});

final class _PlayedBinding {
  _PlayedBinding(this.ticket, this.load, this.key, this.epoch);
  final String ticket;
  final SignedQueuePlayedLoad load;
  final _PlayedKey key;
  int? epoch, assignment;
  int? _floor;
  bool _conflict = false;

  // Stage is not admission. A lost result can be reconciled only after this
  // exact assignment operation entered, and only above its captured floor.
  void enteringAssignment(int floor) => _floor ??= floor;

  void refusedAssignment() {
    if (assignment == null) _floor = null;
  }

  void observeAssignment(int epoch, int sequence) {
    if ((this.epoch != null && this.epoch != epoch) ||
        (assignment != null && assignment != sequence)) {
      _conflict = true;
      return;
    }
    this.epoch = epoch;
    assignment = sequence;
  }

  bool matches(_PlayedReceipt receipt) =>
      !_conflict &&
      _floor != null &&
      receipt.assignment > _floor! &&
      key == receipt.key &&
      (epoch == null || epoch == receipt.epoch) &&
      (assignment == null || assignment == receipt.assignment);
}

typedef _PlayedReceipt = ({
  int id,
  _PlayedKey key,
  int epoch,
  int assignment,
  int traversal,
  int structural,
  int frame,
  String binding,
  String? ticket
});
typedef _PlayedAck = ({int? epoch, int through, bool finalAck});
typedef _PlayedPage = ({
  int? epoch,
  String status,
  String? reason,
  bool finished,
  bool more,
  List<_PlayedReceipt> receipts
});

/// Single-flight, exact-token mailbox. None of these retries wait on, own, or
/// mutate playback, close, handback, or the file-pin lane.
final class _PlayedJournal {
  _PlayedJournal(this.account, this._onDone);

  // Runner holds eight opened archives and one latest unopened archive. Also
  // allow one live reservation. Never evict an archive or an unsettled load.
  static const mailboxCapacity = 10;
  static const _ticketCapacity = 256;
  static const _pageSize = 16;
  static const _period = Duration(milliseconds: 125);
  static const _retry = Duration(milliseconds: 300);
  final Object account;
  final void Function(_PlayedJournal) _onDone;
  final _tickets = <String, _PlayedBinding>{};
  String? _token, _status, _reason;
  int? _readerEpoch, _transportEpoch;
  int _acknowledged = 0;
  _PlayedReceipt? _lastHandled;
  List<_PlayedReceipt> _suffix = const [];
  _PlayedAck? _pendingAck;
  final _handledTickets = <String>{};
  Timer? _timer;
  bool _inFlight = false,
      _closingVerified = false,
      _finished = false,
      _done = false;

  _PlayedBinding? reserve(
      SignedQueuePlayedLoad? load, _PlayedKey key, int? epoch) {
    if (_done ||
        _finished ||
        _status == 'unavailable' ||
        _status == 'gap' ||
        load == null ||
        !identical(load.account, account) ||
        !load.isCurrent() ||
        _tickets.length >= _ticketCapacity) {
      return null;
    }
    try {
      final ticket = _newPlayedTicket();
      if (_tickets.containsKey(ticket)) return null;
      return _tickets[ticket] = _PlayedBinding(ticket, load, key, epoch);
    } on UnsupportedError {
      return null; // No weak or identifying fallback for a missing RNG.
    }
  }

  void notAdopted(_PlayedBinding? binding) {
    if (binding != null && binding._floor == null) {
      _tickets.remove(binding.ticket);
    }
  }

  // Only the exact joined, pre-assignment cancellation may override an
  // entered assignment whose reply was lost. Earlier Played evidence wins.
  void drainedUnadopted(String? ticket) {
    final binding = _tickets[ticket];
    if (binding == null ||
        binding.assignment != null ||
        binding._conflict ||
        _suffix.any((receipt) => receipt.ticket == binding.ticket)) {
      return;
    }
    _tickets.remove(binding.ticket);
  }

  void attach(String? token) {
    if (token == null || token.length != 36 || !_playedUuid.hasMatch(token)) {
      return;
    }
    if (_token != null) return;
    _token = token;
    _schedule(Duration.zero);
  }

  bool get needsTransportEpoch => _transportEpoch == null;

  void observeEpoch(int epoch) => _transportEpoch ??= epoch;

  void closeVerified() {
    _closingVerified = true;
    if (_token == null) {
      _finish();
      return;
    }
    _timer?.cancel();
    _timer = null;
    _schedule(Duration.zero);
  }

  void _finish() {
    if (_done) return;
    _done = true;
    _timer?.cancel();
    _timer = null;
    _tickets.clear();
    _onDone(this);
  }

  void _schedule(Duration delay) {
    if (_done ||
        _inFlight ||
        _timer != null ||
        _token == null ||
        (_status == 'unavailable' && !_closingVerified && !_finished)) {
      return;
    }
    _timer = Timer(delay, () {
      _timer = null;
      unawaited(_step());
    });
  }

  Future<void> _step() async {
    assert(!_inFlight);
    _inFlight = true;
    var delay = _period;
    try {
      if (_pendingAck == null) {
        // Only a validated reader page supplies its hint and the ACK shape.
        // The transport receipt authenticates positive epochs independently.
        final page = _validate(await _SignedQueue._call('playedRead', {
          'token': _token!,
          if (_readerEpoch case final epoch?) 'outputEpoch': epoch,
        }));
        _readerEpoch = page.epoch;
        _status = page.status;
        _reason = page.reason;
        _finished = page.finished;
        if (page.receipts.isNotEmpty || (page.finished && !page.more)) {
          // Checkpoint the first half of a multi-receipt live delivery once.
          // This bounds a lossy retry to a prefix; the next Read must show the
          // exact still-owed suffix, even if newer PCM reached the FIFO.
          final count =
              !page.finished && _suffix.isEmpty && page.receipts.length > 1
                  ? (page.receipts.length + 1) ~/ 2
                  : page.receipts.length;
          for (final receipt in page.receipts.take(count)) {
            final binding = _tickets[receipt.ticket];
            if (binding != null) {
              _handledTickets.add(binding.ticket);
              binding.observeAssignment(receipt.epoch, receipt.assignment);
              // No await from the account check to the owner's write.
              if (binding.load.isCurrent()) {
                binding.load.publish(binding.load.occurrence);
              }
            }
            _lastHandled = receipt;
          }
          _suffix = page.receipts.skip(count).toList(growable: false);
          _pendingAck = (
            epoch: page.epoch,
            through: _lastHandled?.id ?? 0,
            finalAck: page.finished && !page.more
          );
        }
      }
      if (_pendingAck case final ack?) {
        final reply = await _SignedQueue._call('playedAck', {
          'token': _token!,
          if (ack.epoch case final epoch?) 'outputEpoch': epoch,
          'through': ack.through,
          'final': ack.finalAck,
        });
        _envelope(reply);
        if (_epoch(reply) != ack.epoch ||
            _integer(reply, 'acknowledgedThrough') != ack.through ||
            _boolean(reply, 'finalAcknowledged') != ack.finalAck) {
          _bad();
        }
        for (final ticket in _handledTickets) {
          _tickets.remove(ticket);
        }
        _handledTickets.clear();
        _acknowledged = ack.through;
        _pendingAck = null;
        if (ack.finalAck) _finish();
        delay = Duration.zero;
      }
    } on PlatformException catch (error) {
      final details = error.details;
      // A final-ACKed native archive may be reclaimed before its lost reply
      // is retried. An exact closed token may also lose the zero-credit
      // unopened archive. Neither return is authority to credit anything.
      if (error.code == 'stale_lease' &&
          details is Map &&
          details['token'] == _token &&
          (_pendingAck?.finalAck == true ||
              (_closingVerified &&
                  _pendingAck == null &&
                  (_status == null ||
                      _status == 'pending' ||
                      _status == 'unavailable')))) {
        _finish();
      }
      delay = _retry;
    } catch (_) {
      // Malformed responses and timed-out replies cannot mutate validation
      // state or release a pending ACK. Ordinary transport is independent.
      delay = _retry;
    } finally {
      _inFlight = false;
      _schedule(delay);
    }
  }

  _PlayedPage _validate(Map<Object?, Object?> wire) {
    _envelope(wire);
    final epoch = _epoch(wire);
    final status = wire['status'];
    final reason = wire['reason'];
    final finished = _boolean(wire, 'finished');
    final more = _boolean(wire, 'hasMore');
    final acked = _integer(wire, 'acknowledgedThrough');
    final end = _integer(wire, 'deliveredThrough');
    final rows = wire['receipts'];
    if (status is! String ||
        rows is! List ||
        rows.length > _pageSize ||
        acked != _acknowledged ||
        end < acked ||
        end - acked != rows.length ||
        (more && rows.isEmpty) ||
        (_finished && !finished) ||
        (_readerEpoch != null && epoch != _readerEpoch) ||
        (epoch != null && epoch != _transportEpoch)) {
      _bad();
    }
    if ((_status == 'available' && status != 'available' && status != 'gap') ||
        ((_status == 'gap' || _status == 'unavailable') &&
            (status != _status || reason != _reason))) {
      _bad();
    }
    switch (status) {
      case 'pending':
        if (epoch != null ||
            wire.containsKey('reason') ||
            finished ||
            more ||
            end != 0) {
          _bad();
        }
      case 'available':
        if (epoch == null || wire.containsKey('reason')) _bad();
      case 'unavailable':
        if (end != 0 ||
            more ||
            !const {
              'not_requested',
              'symbols_unavailable',
              'mailbox_capacity',
              'epoch_unavailable',
              'reader_refused',
              'not_started'
            }.contains(reason) ||
            ((reason == 'reader_refused') != (epoch != null)) ||
            (reason == 'not_started' && !finished)) {
          _bad();
        }
      case 'gap':
        if (epoch == null ||
            !const {
              'native_exhausted',
              'native_read_failed',
              'native_receipt_invalid',
              'native_capacity_mismatch',
              'assignment_unresolved'
            }.contains(reason)) {
          _bad();
        }
      default:
        _bad();
    }
    final receipts = <_PlayedReceipt>[];
    final tickets = <String>{};
    var prev = _lastHandled;
    for (final (index, row) in rows.indexed) {
      if (row is! Map) _bad();
      final id = _integer(row, 'receiptId', min: 1);
      final outputEpoch = _integer(row, 'outputEpoch', min: 1);
      final slot = row['slot'];
      final source = _integer(row, 'sourceId', min: 1);
      final generation = _integer(row, 'generation', min: 1);
      final assignment = _integer(row, 'assignmentSequence', min: 1);
      final traversal = _integer(row, 'traversalRevision', min: assignment);
      final structural = _integer(row, 'structuralSequence', min: traversal);
      final frame = _integer(row, 'outputFrame');
      final binding = row['binding'];
      final ticket = row['playedTicket'];
      if (id != acked + index + 1 ||
          outputEpoch != epoch ||
          slot is! String ||
          (slot != 'A' && slot != 'B') ||
          binding is! String ||
          (prev != null &&
              (frame < prev.frame ||
                  (frame == prev.frame &&
                      !(prev.key.slot == 'A' && slot == 'B'))))) {
        _bad();
      }
      final receipt = (
        id: id,
        key: (slot: slot, source: source, generation: generation),
        epoch: outputEpoch,
        assignment: assignment,
        traversal: traversal,
        structural: structural,
        frame: frame,
        binding: binding,
        ticket: ticket is String ? ticket : null
      );
      switch (binding) {
        case 'bound':
          if (ticket is! String ||
              !tickets.add(ticket) ||
              _tickets[ticket]?.matches(receipt) != true) {
            _bad();
          }
        case 'unbound':
          // A slot/source/generation is minted once per lease. If we sent a
          // ticket for that load, omitting it cannot turn the row into unbound.
          if (row.containsKey('playedTicket') ||
              _tickets.values
                  .any((candidate) => candidate.key == receipt.key)) {
            _bad();
          }
        case 'unresolved':
          if (row.containsKey('playedTicket') ||
              status != 'gap' ||
              reason != 'assignment_unresolved' ||
              more ||
              index != rows.length - 1) {
            _bad();
          }
        default:
          _bad();
      }
      if (_suffix.isNotEmpty &&
          (rows.length != _suffix.length || receipt != _suffix[index])) {
        _bad();
      }
      receipts.add(receipt);
      prev = receipt;
    }
    if (_suffix.isNotEmpty && receipts.length != _suffix.length) _bad();
    if (reason == 'assignment_unresolved' &&
        !more &&
        prev?.binding != 'unresolved') {
      _bad();
    }
    return (
      epoch: epoch,
      status: status,
      reason: reason as String?,
      finished: finished,
      more: more,
      receipts: receipts
    );
  }

  void _envelope(Map wire) {
    if (_integer(wire, 'schema', min: 1) != 1 || wire['token'] != _token) {
      _bad();
    }
  }

  static int? _epoch(Map wire) => wire.containsKey('outputEpoch')
      ? _integer(wire, 'outputEpoch', min: 1)
      : null;

  static int _integer(Map wire, String key, {int min = 0}) {
    final value = wire[key];
    if (value is! int || value < min) _bad();
    return value;
  }

  static bool _boolean(Map wire, String key) {
    final value = wire[key];
    if (value is! bool) _bad();
    return value;
  }

  static Never _bad() =>
      throw const FormatException('Invalid signed Queue Played wire');
}
