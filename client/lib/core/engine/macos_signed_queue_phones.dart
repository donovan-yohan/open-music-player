part of 'macos_signed_queue_transport.dart';

typedef SignedQueueEndIntent = ({
  bool Function() current,
  bool Function() selected
});

// Polls may wake the owner of this exact crossing. On split output, only
// a master certificate from its admitted drain authorizes Queue or Radio.
final class _QueueEnd {
  _QueueEnd(this.sample, this.intent, this.current, this.waitingForPeer,
      this.publish);
  final _Sample sample;
  final SignedQueueEndIntent? intent;
  final bool Function() current, waitingForPeer;
  bool published = false, deferred = false;
  final void Function() publish;
  void Function()? retry;
}

extension on _SignedQueue {
  void _observeQueueEnd(_Sample sample,
      {required bool fresh,
      required bool deferredReady,
      void Function()? publish}) {
    if (fresh && sample.eof && !sample.cueAudition) {
      final peer = _peer, traversal = _peer?._sample?.traversal;
      final intent = _captureEndIntent?.call();
      bool waitingForPeer() =>
          peer != null &&
          peer.isCurrent &&
          peer._sample!.rendered < sample.rendered;
      bool current() {
        final a = _accepted;
        return !parked &&
            !_legacyAFrozen &&
            identical(clock.clip, clip) &&
            (intent?.selected() ?? true) &&
            (intent?.current() ?? true) &&
            a != null &&
            a.eof &&
            !a.cueAudition &&
            a.epoch == sample.epoch &&
            a.traversal == sample.traversal &&
            a.endCount == sample.endCount &&
            // Native's returned natural span can extend through silence, but
            // not through an intervening structural command on either deck.
            a.sequence == sample.sequence &&
            identical(peer, _peer) &&
            (peer == null ||
                peer.isCurrent &&
                    peer._sample?.traversal == traversal &&
                    peer._sample!.sequence <= sample.sequence &&
                    (waitingForPeer() ||
                        peer._sample!.sequence == sample.sequence &&
                            !peer.playing &&
                            !peer._sample!.cueAudition));
      }

      _queueEnd = _QueueEnd(sample, intent, current, waitingForPeer,
          publish ?? () => clock._completed.add(null));
    }
    final owed = _queueEnd;
    if (owed == null) return;
    if (!owed.current()) {
      _queueEnd = null;
    } else if (!owed.waitingForPeer() && !cueBlocksNaturalCutoff) {
      if (!owed.published) {
        owed.published = true;
        owed.publish();
      } else if (!owed.deferred || deferredReady) {
        final resume = owed.retry;
        owed.retry = null;
        resume?.call(); // Wake the original Queue command, not a second EOF.
      }
    }
  }

  // B is observed independently from A. An older callback cannot veto or
  // authorize this crossing, even if it still shows B playing.
  Future<void> _refreshEndPeer(
      _QueueEnd end, MacosSignedQueueDeckB peer, int revision) async {
    final before = peer._sample;
    try {
      final wire = await peer._call('Observe');
      if (!identical(end, _queueEnd) ||
          _revision != revision ||
          !end.current() ||
          !identical(before, peer._sample) ||
          wire['status'] != 'cursor') {
        return;
      }
      peer._sample = peer._read(wire, passive: true, allowUnready: true);
      _observeQueueEnd(_accepted!, fresh: false, deferredReady: false);
    } on StateError {
      // Malformed or stale B observation. No authority to close the lease.
    } on PlatformException {
      // A later poll can still qualify the original callback.
    }
  }

  // The stereo drain carries its ordinary A snapshot, not a split selector.
  bool _isDrainedStereoEnd(Object? raw, _Sample ended) {
    if (raw is! Map<Object?, Object?>) return false;
    try {
      final last = _readSample(raw);
      return last.eof &&
          !last.cueAudition &&
          _follows(last) &&
          last.sequence == ended.sequence &&
          last.traversal == ended.traversal &&
          last.endCount == ended.endCount;
    } on StateError {
      return false; // Drained, but no longer the original tagged crossing.
    }
  }

  bool _isReturnedNaturalMaster(Object? raw, _Sample ended) {
    if (raw is! Map) return false;
    bool integer(Map row, String field, int value) =>
        row[field] is int && row[field] == value;
    final rendered = raw['renderedFrames'], a = raw['slotA'];
    final peer = _peer, b = raw['slotB'];
    return raw['onAir'] == 'AEnded' &&
        integer(raw, 'schema', 1) &&
        integer(raw, 'outputEpoch', ended.epoch) &&
        integer(raw, 'structuralSequence', ended.sequence) &&
        rendered is int &&
        rendered > 0 &&
        rendered >= ended.rendered &&
        a is Map &&
        integer(a, 'sourceId', sourceId) &&
        integer(a, 'generation', generation) &&
        integer(a, 'traversalRevision', ended.traversal) &&
        integer(a, 'sourceRateHz', _rate) &&
        a['playing'] == false &&
        a['sourceFrame'] is double &&
        a['sourceFrame'] == ended.frame &&
        (peer == null
            ? !raw.containsKey('slotB')
            : b is Map &&
                peer._key.matchesAssignment(b) &&
                integer(
                    b, 'traversalRevision', peer._sample?.traversal ?? -1) &&
                integer(b, 'sourceRateHz', peer._extent?.rateHz ?? -1) &&
                b['playing'] == false &&
                b['sourceFrame'] is double &&
                b['sourceFrame'] == peer._sample?.frame);
  }
}

/// Inventory is advisory. Only native initial open can qualify the endpoint.
final class SignedQueueHeadphoneOutput {
  const SignedQueueHeadphoneOutput._(this.uid, this.name, this.nominalRateHz);
  final String uid, name;
  final int nominalRateHz;
  bool matches(SignedQueueHeadphoneOutput other) =>
      uid == other.uid && nominalRateHz == other.nominalRateHz;
  Map<String, Object> get wire => {'uid': uid, 'nominalRateHz': nominalRateHz};
}

typedef SignedQueueHeadphoneChoices = ({
  List<SignedQueueHeadphoneOutput> outputs,
  void Function(SignedQueueHeadphoneOutput?) choose
});

extension SignedQueuePhones on MacosSignedQueueTransport {
  Future<List<SignedQueueHeadphoneOutput>> headphoneOutputs() async {
    try {
      final reply = await _SignedQueue._call('pflOutputs', {});
      final rows = reply['outputs'];
      if (reply['status'] != 'ready' || rows is! List || rows.length > 16) {
        return const [];
      }
      final seen = <String>{}, outputs = <SignedQueueHeadphoneOutput>[];
      for (final row in rows) {
        if (row is! Map) return const [];
        final uid = row['uid'], name = row['name'], rate = row['nominalRateHz'];
        if (uid is! String ||
            uid.isEmpty ||
            uid.contains('\u0000') ||
            utf8.encode(uid).length > 1023 ||
            !seen.add(uid) ||
            name is! String ||
            name.isEmpty ||
            rate is! int ||
            rate < 8000 ||
            rate > 192000) {
          return const [];
        }
        outputs.add(SignedQueueHeadphoneOutput._(uid, name, rate));
      }
      return List.unmodifiable(outputs);
    } catch (_) {
      return const [];
    }
  }

  MacosSignedQueuePfl? capturePfl(
      DesktopDjSlot slot,
      MacosSignedQueueDeckA? primary,
      MacosSignedQueueDeckB? peer,
      bool Function() current) {
    final owner = _lease;
    if (owner == null || owner.headphoneOutput == null || !current()) {
      return null;
    }
    final left = slot == DesktopDjSlot.a;
    final key = left ? owner._primaryKey : peer?._key;
    bool owns() =>
        current() &&
        identical(owner, _lease) &&
        !owner.parked &&
        (left
            ? identical(primary, owner._primary) && owner._primaryKey == key
            : identical(peer, owner._peer) && peer?.isCurrent == true);
    if (key == null || !owns()) return null;
    return MacosSignedQueuePfl._(owner, key, slot, owns);
  }
}

/// One captured source assignment. State reads reconcile native pair-clears;
/// neither a successful submit nor its global frontier is an on/off receipt.
final class MacosSignedQueuePfl extends ChangeNotifier {
  MacosSignedQueuePfl._(this._owner, this._key, this.slot, this._owns) {
    unawaited(_refresh());
  }
  final _SignedQueue _owner;
  final _PrimaryKey _key;
  final DesktopDjSlot slot;
  final bool Function() _owns;
  String get _side => slot == DesktopDjSlot.a ? 'A' : 'B';
  Map<String, Object> get _wire => {'slot': _side, ..._key.wire};
  bool _disposed = false, _busy = false;
  int _revision = 0, _sequence = 0, _read = 0;
  bool? _selected;
  double? _masterShare;
  int _blendSequence = 0;
  bool get current => !_disposed && _owns();
  bool? get selected => current ? _selected : null;
  double? get masterShare => selected == null ? null : _masterShare;
  int get revision => _revision;
  bool _envelope(Map<Object?, Object?> r) =>
      r['token'] == _owner._token && r['slot'] == _side;
  bool _keyed(Map<Object?, Object?> r) =>
      _envelope(r) && _owner._matchesKey(r, _key);

  bool _refreshOwed = false;
  void refresh() {
    if (!current) return;
    if (_selected != null) {
      _selected = null;
      ++_revision; // Revoke even an already-captured button callback now.
      // Peer assignment discovery can request this read during widget build.
      scheduleMicrotask(() {
        if (current && _selected == null) notifyListeners();
      });
    }
    if (_busy) {
      // A peer refusal may have cleared this selection after our captured ACK.
      _refreshOwed = true;
    } else {
      unawaited(_refresh());
    }
  }

  Future<void> _refresh() async {
    final read = ++_read;
    bool valid() => current && !_busy && read == _read;
    for (var i = 0; i < _SignedQueue._pairAttempts && valid(); i++) {
      try {
        final r = await _owner._command('pflState', {'slot': _side});
        if (!valid()) return;
        final seq = r['stateSequence'];
        if (_keyed(r) &&
            r['status'] == 'ready' &&
            r['enabled'] is bool &&
            seq is int &&
            seq >= _sequence &&
            seq >= _owner._pflClearedThrough) {
          final share = r['masterShare'], blendSeq = r['blendSequence'];
          final blendReady = slot == DesktopDjSlot.a &&
              _owner._pflBlendEpoch == _key.epoch &&
              r['pflBlendVersion'] is int &&
              r['pflBlendVersion'] == 1 &&
              blendSeq is int &&
              blendSeq >= max(_blendSequence, _owner._pflClearedThrough) &&
              share is double &&
              share >= 0 &&
              share <= 1 &&
              (blendSeq != 0 || share == 0);
          final changed = _selected != r['enabled'] ||
              _sequence != seq ||
              _masterShare != (blendReady ? share : null);
          _masterShare = blendReady ? share : null;
          if (blendReady) _blendSequence = blendSeq;
          _selected = r['enabled'] as bool;
          _sequence = seq;
          if (changed) {
            ++_revision;
            notifyListeners();
          }
          return;
        }
        if (_envelope(r) &&
            (r['status'] == 'unavailable' || r['status'] == 'unassigned')) {
          break;
        }
      } catch (_) {
        // Retrying a read is safe. Never turn a lost reply into another toggle.
      }
      if (valid()) await Future<void>.delayed(_owner.pollInterval);
    }
  }

  VoidCallback? action(bool Function() accepts, VoidCallback reconcilePeer,
      {SignedQueueFLX4Command? physical, double? blend}) {
    final before = selected, rev = _revision;
    if (blend != null &&
        (masterShare == null ||
            physical != null ||
            !blend.isFinite ||
            blend < 0 ||
            blend > 1 ||
            blend == masterShare)) {
      return null;
    }
    bool valid() => current && accepts() && (physical?.canSubmit() ?? true);
    if (before == null || _busy || !valid()) return null;
    return () {
      if (!valid() || _busy || rev != _revision) return;
      _busy = true;
      ++_revision;
      ++_read;
      notifyListeners();
      unawaited(_write(!before, valid, reconcilePeer, physical, blend));
    };
  }

  Future<void> _write(
      bool desired,
      bool Function() valid,
      VoidCallback reconcilePeer,
      SignedQueueFLX4Command? physical,
      double? blend) async {
    final method = blend == null ? 'pfl' : 'pflBlend';
    int? seq;
    bool reconcile = false;
    try {
      for (var i = 0; i < _SignedQueue._pairAttempts && valid(); i++) {
        final r = await _owner._command('${method}Submit', {
          ..._wire,
          if (blend == null) 'enabled': desired else 'masterShare': blend,
          if (physical != null) 'flx4Intent': physical.id
        });
        if (!_envelope(r)) {
          reconcile = true;
          return;
        }
        if (r['status'] == 'pending' && !r.containsKey('sequence')) {
          await Future<void>.delayed(_owner.pollInterval);
          continue;
        }
        final admitted = r['sequence'];
        if (!_keyed(r) ||
            r['status'] != 'submitted' ||
            admitted is! int ||
            admitted <= max(_sequence, _blendSequence)) {
          reconcile = true;
          return;
        }
        seq = admitted;
        break;
      }
      if (seq == null) return;
      // Observe the admitted keys, never the keys currently under the pointer.
      for (var i = 0; i < _SignedQueue._pairAttempts && !_owner.parked; i++) {
        final r = await _owner
            ._command('${method}Observe', {..._wire, 'sequence': seq});
        final frontier = r['structuralSequence'];
        if (_keyed(r) &&
            r['sequence'] is int &&
            r['sequence'] == seq &&
            frontier is int &&
            frontier >= seq) {
          final matches = blend == null
              ? r['enabled'] == desired && !r.containsKey('masterShare')
              : r['masterShare'] is double &&
                  r['masterShare'] == blend &&
                  !r.containsKey('enabled');
          if (r['status'] == 'applied' && matches) {
            if (current) {
              if (blend == null) {
                _selected = desired;
                _sequence = seq;
              } else {
                _masterShare = blend;
                _blendSequence = seq;
              }
            }
            return;
          }
          if (r['status'] == 'refused' &&
              !r.containsKey('enabled') &&
              !r.containsKey('masterShare')) {
            _owner._pflClearedThrough = max(_owner._pflClearedThrough, seq);
            reconcile = true;
            break;
          }
        }
        if (_envelope(r) &&
            const {'superseded', 'unassigned', 'unavailable'}
                .contains(r['status'])) {
          reconcile = true;
          break;
        }
        await Future<void>.delayed(_owner.pollInterval);
      }
      reconcile = true;
    } catch (_) {
      reconcile = true;
    } finally {
      _busy = false;
      final reread = reconcile || _refreshOwed;
      _refreshOwed = false;
      if (reread) {
        if (current) {
          _selected = null;
          if (blend == null) {
            _sequence = max(_sequence, seq ?? 0);
          } else {
            _blendSequence = max(_blendSequence, seq ?? 0);
          }
          refresh();
        }
        if (reconcile) reconcilePeer();
      }
      if (current) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
