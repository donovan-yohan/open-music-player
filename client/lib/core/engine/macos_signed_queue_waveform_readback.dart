part of 'macos_signed_queue_transport.dart';

enum DesktopDjSlot { a, b }

/// A current, post-acknowledgement assignment. The two opaque identities are
/// scoped to this output and this pinned rendition, respectively; neither a
/// catalog ID nor a matching display duration can stand in for either one.
typedef DesktopDjSourceKey = ({
  DesktopDjSlot slot,
  Object output,
  int outputEpoch,
  int sourceId,
  int generation,
  int assignmentSequence,
  String? occurrenceId,
  String? queueItemId,
  Object rendition,
});

typedef DesktopDjSourceSnapshot = ({
  DesktopDjSourceKey key,
  SignedQueueExtent extent,
  double? sourceFrame,
});

extension DesktopDjTimingSourceReadback on DesktopDjSourceSnapshot {
  DesktopDjTimingSource? get timingSource {
    final rendition = key.rendition;
    return rendition is _WaveformIdentity ? rendition._timingSource : null;
  }
}

/// Measured encoded input identity, not an indication that timing exists.
/// A consumer must also match the analyzer's decoded coordinate proof.
final class DesktopDjTimingSource {
  const DesktopDjTimingSource._(this.trackId, this.sha256, this.encodedBytes);

  static final _sha256 = RegExp(r'^sha256:[0-9a-f]{64}$');
  final int trackId;
  final String sha256;
  final int encodedBytes;
}

typedef DesktopDjTempoSample = ({
  int? tempoSequence,
  double baseRate,
  double rate,
  double minSpeed,
  double maxSpeed,
});

enum DesktopDjJogMotion { scratch, rimBend }

typedef DesktopDjPeak = ({
  double left,
  double right,
  double displayLeft,
  double displayRight,
  int clip,
});

typedef DesktopDjMeters = ({
  int end,
  (int, int, int)? peer,
  DesktopDjPeak a,
  DesktopDjPeak? b,
  DesktopDjPeak master,
});

// Optional on A's already keyed frame. Refuse malformed meters independently
// of cursor/tempo, including a pair with a missing assignment or channel.
DesktopDjMeters? _readMeters(Object? wire) {
  if (wire is! Map || wire['end'] is! int) return null;
  final end = wire['end'] as int;
  DesktopDjPeak? peak(Object? data) {
    if (data is! Map) return null;
    final l = data['left'], r = data['right'], clip = data['clip'];
    final dl = data['displayLeft'], dr = data['displayRight'];
    bool valid(Object? raw, Object? display) =>
        raw is num &&
        raw.isFinite &&
        raw >= 0 &&
        display is num &&
        display >= raw.clamp(0, 1) &&
        display <= 1;
    if (!valid(l, dl) ||
        !valid(r, dr) ||
        clip is! int ||
        clip < 0 ||
        clip > 3) {
      return null;
    }
    return (
      left: (l as num).toDouble(),
      right: (r as num).toDouble(),
      displayLeft: (dl as num).toDouble(),
      displayRight: (dr as num).toDouble(),
      clip: clip,
    );
  }

  final a = peak(wire['a']), master = peak(wire['master']);
  if (end <= 0 || a == null || master == null) return null;
  final b = peak(wire['b']);
  (int, int, int)? peer;
  if (wire.containsKey('peer') || wire.containsKey('b')) {
    if (wire['peer'] case [int id, int generation, int assignment]
        when id > 0 && generation > 0 && assignment > 0 && b != null) {
      peer = (id, generation, assignment);
    } else {
      return null;
    }
  }
  return (end: end, peer: peer, a: a, b: b, master: master);
}

typedef DesktopDjDeckFrame = ({
  double sourceFrame,
  DesktopDjTempoSample tempo,
  DesktopDjJogMotion? jog,
  DesktopDjMeters? meters,
  bool metersOmitted,
  int? scratchTraversal,
});

typedef DesktopDjDeckRead = ({DesktopDjDeckFrame? frame, bool pending});

enum DesktopDjTempoResult { submitted, pending, refused }

/// Min/max pairs across the decoded stereo source, not a track analysis cache.
final class DesktopDjPcmPeaks {
  DesktopDjPcmPeaks._(this.key, this.extent, this._minMax, this._bands);
  final DesktopDjSourceKey key;
  final SignedQueueExtent extent;
  final Float32List _minMax;
  final Float32List? _bands;
  int get count => _minMax.length ~/ 2;
  double low(int i) => _minMax[i * 2];
  double high(int i) => _minMax[i * 2 + 1];
  bool get hasSpectrum => _bands != null;
  ({double low, double mid, double high})? spectrumAt(int bin) {
    final bands = _bands;
    if (bands == null) return null;
    final start = bin * 3;
    return (low: bands[start], mid: bands[start + 1], high: bands[start + 2]);
  }
}

final class _WaveformIdentity {
  const _WaveformIdentity(this._owner, [this._timingSource, this._stemSource]);
  final _StemSource? _stemSource;
  final Object _owner;
  final DesktopDjTimingSource? _timingSource;

  @override
  bool operator ==(Object other) =>
      other is _WaveformIdentity && identical(_owner, other._owner);

  @override
  int get hashCode => identityHashCode(_owner);
}

extension MacosSignedQueueWaveformReadback on MacosSignedQueueTransport {
  bool get supportsDesktopDjPeaks => _lease?._supportsDjPeaks == true;

  Future<({DesktopDjPcmPeaks? peaks, bool pending})> readDesktopDjPeaks(
      DesktopDjSourceSnapshot source) async {
    const unavailable = (peaks: null, pending: false);
    final wire = _desktopDeckWire(source.key);
    if (!supportsDesktopDjPeaks || wire == null) return unavailable;
    try {
      final reply = await MacosSignedQueueTransport._channel
          .invokeMapMethod<Object?, Object?>('djDeckPeaks', wire)
          .timeout(const Duration(seconds: 14));
      if (reply == null ||
          !wire.entries.every((e) => reply[e.key] == e.value)) {
        return unavailable;
      }
      if (reply['status'] == 'pending') return (peaks: null, pending: true);
      final values = reply['minMax'];
      if (reply['status'] != 'measured' ||
          reply['sourceRateHz'] != source.extent.rateHz ||
          reply['sourceFrames'] != source.extent.frames ||
          values is! List ||
          values.isEmpty ||
          values.length.isOdd ||
          values.length > 65536 ||
          values.length ~/ 2 > source.extent.frames) {
        return unavailable;
      }
      final pairs = Float32List(values.length);
      for (var i = 0; i < values.length; i += 2) {
        final lo = values[i], hi = values[i + 1];
        if (lo is! num ||
            hi is! num ||
            !lo.isFinite ||
            !hi.isFinite ||
            lo < -1 ||
            hi > 1 ||
            lo > hi) {
          return unavailable;
        }
        pairs[i] = lo.toDouble();
        pairs[i + 1] = hi.toDouble();
      }
      // Optional, aligned triples on the already-qualified min/max frame
      // grid. Older peers (or invalid optional data) keep amplitude ink.
      final wireBands = reply['lowMidHighF32V1'];
      final bands = wireBands is Float32List &&
              wireBands.length == pairs.length ~/ 2 * 3 &&
              wireBands
                  .every((value) => value.isFinite && value >= 0 && value <= 1)
          ? wireBands // Channel-owned buffer; never exposed for mutation.
          : null;
      return (
        peaks: DesktopDjPcmPeaks._(source.key, source.extent, pairs, bands),
        pending: false
      );
    } catch (_) {
      return unavailable;
    }
  }

  Map<String, Object>? _desktopDeckWire(DesktopDjSourceKey key) {
    final owner = _lease;
    if (owner == null ||
        !owner._supportsDjFrames ||
        owner._token == null ||
        _WaveformIdentity(owner) != key.output) {
      return null;
    }
    return {
      'token': owner._token!,
      'slot': key.slot.name.toUpperCase(),
      'outputEpoch': key.outputEpoch,
      'sourceId': key.sourceId,
      'generation': key.generation,
      'assignmentSequence': key.assignmentSequence,
    };
  }

  Future<DesktopDjDeckRead?> readDesktopDjDeck(
      DesktopDjSourceSnapshot source) async {
    final wire = _desktopDeckWire(source.key);
    if (wire == null) return null;
    const unavailable = (frame: null, pending: false);
    try {
      final reply = await _SignedQueue._call('djDeckFrame', wire);
      if (!wire.entries.every((e) => reply[e.key] == e.value)) {
        return unavailable;
      }
      if (reply['status'] == 'pending') return (frame: null, pending: true);
      if (reply['status'] != 'sample' ||
          reply['sourceRateHz'] != source.extent.rateHz ||
          reply['sourceFrames'] != source.extent.frames) {
        return unavailable;
      }
      double read(String field) => (reply[field] as num).toDouble();
      final frame = read('sourceFrame'), base = read('baseRate');
      final sequence = reply['tempoSequence'];
      final scratch = reply['scratchTraversal'];
      final rate = read('rate'), min = read('minSpeed'), max = read('maxSpeed');
      if (!frame.isFinite ||
          frame < 0 ||
          frame > source.extent.frames ||
          !base.isFinite ||
          base <= 0 ||
          !rate.isFinite ||
          rate <= 0 ||
          !min.isFinite ||
          !max.isFinite ||
          min <= 0 ||
          min >= 1 ||
          max <= 1) {
        return unavailable;
      }
      return (
        frame: (
          sourceFrame: frame,
          meters: _readMeters(reply['metersV1']),
          metersOmitted: !reply.containsKey('metersV1'),
          scratchTraversal: reply['jogMotion'] == 'scratch' &&
                  scratch is int &&
                  scratch > source.key.assignmentSequence
              ? scratch
              : null,
          tempo: (
            tempoSequence: sequence is int && sequence >= 0 ? sequence : null,
            baseRate: base,
            rate: rate,
            minSpeed: min,
            maxSpeed: max,
          ),
          // Optional wire field: old Runners still publish cursor and tempo.
          jog: switch (reply['jogMotion']) {
            'scratch' => DesktopDjJogMotion.scratch,
            'rimBend' => DesktopDjJogMotion.rimBend,
            _ => null,
          },
        ),
        pending: false,
      );
    } catch (_) {
      return unavailable;
    }
  }

  Future<DesktopDjTempoResult> setDesktopDjTempo(
      DesktopDjSourceKey key, double speed,
      {int? expectedTempoSequence}) async {
    final wire = _desktopDeckWire(key);
    if (wire == null || !speed.isFinite) return DesktopDjTempoResult.refused;
    if (expectedTempoSequence != null) {
      wire['expectedTempoSequence'] = expectedTempoSequence;
    }
    try {
      final reply =
          await _SignedQueue._call('djDeckTempo', {...wire, 'speed': speed});
      if (!wire.entries.every((e) => reply[e.key] == e.value)) {
        return DesktopDjTempoResult.refused;
      }
      return switch (reply['status']) {
        'submitted' || 'unchanged' => DesktopDjTempoResult.submitted,
        'pending' => DesktopDjTempoResult.pending,
        _ => DesktopDjTempoResult.refused,
      };
    } catch (_) {
      return DesktopDjTempoResult.refused;
    }
  }

  /// Pure readback of existing producer samples. Never drives a native call,
  /// changes custody, or turns the ordinary timeline into a source clock.
  DesktopDjSourceSnapshot? acceptedWaveformSource(
    DesktopDjSlot slot, {
    required String? occurrenceId,
    required String? queueItemId,
    required MacosSignedQueueDeckA? primary,
    required MacosSignedQueueDeckB? peer,
  }) {
    final owner = _lease;
    if (owner == null || !owner._activated || owner.parked) return null;

    DesktopDjSourceSnapshot? capture({
      required MixClip? clip,
      required _PrimaryKey key,
      required PlaybackCacheLease? pin,
      required _QueueDeckExtent? extent,
      required int? assignment,
      required double? sourceFrame,
    }) {
      if (clip == null && !owner._supportsDjFrames ||
          clip?.id != occurrenceId ||
          clip?.queueItemId != queueItemId ||
          pin == null ||
          !owner._pins.contains(pin) ||
          extent == null ||
          assignment == null) {
        return null;
      }
      return (
        key: (
          slot: slot,
          output: _WaveformIdentity(owner),
          outputEpoch: key.epoch,
          sourceId: key.sourceId,
          generation: key.generation,
          assignmentSequence: assignment,
          occurrenceId: occurrenceId,
          queueItemId: queueItemId,
          rendition: _WaveformIdentity(pin, extent.timingSource,
              _StemSource.capture(key.sourceId, pin, extent, clip)),
        ),
        extent: extent.wave,
        sourceFrame: sourceFrame,
      );
    }

    if (slot == DesktopDjSlot.b) {
      if (peer == null || !identical(owner._peer, peer) || !peer.isCurrent) {
        return null;
      }
      final clip = peer._queueClip;
      final sample = peer._sample!;
      return capture(
        clip: clip,
        key: peer._key,
        pin: peer._pin,
        extent: peer._extent,
        assignment: peer._assignment,
        // deckBObserve is consumed by Load and transport commands, not by
        // a continuous presentation observer. Do not render a stale Play ACK.
        sourceFrame: !sample.playing && !owner._pairBusy ? sample.frame : null,
      );
    }

    final key = owner._primaryKey;
    if (key == null || !identical(owner._primary, primary)) return null;
    if (primary != null) {
      final clip = primary.clip;
      final sample = primary._sample;
      if (sample == null || !sample.ready || primary._uncertain) {
        return null;
      }
      return capture(
        clip: clip,
        key: key,
        pin: primary._pin,
        extent: primary._extent,
        assignment: primary._assignment,
        // primarySnapshot is an explicit read for replacement A, not a
        // mounted continuous feed. READY/paused ACKs are still useful.
        sourceFrame: !sample.playing &&
                !sample.rendererPlaying &&
                !sample.cueAudition &&
                !primary._busy
            ? sample.frame
            : null,
      );
    }

    final sample = owner._accepted!;
    if (owner._legacyPrimaryUncertain) return null;
    return capture(
      clip: owner.clip,
      key: key,
      pin: owner.original,
      extent: owner.extent,
      assignment: owner._assignment,
      // The incumbent already consumes validated `snapshot` replies. Use
      // their raw source frame, never the anchor or clamped Queue position.
      sourceFrame: !owner._commandPending &&
              !sample.cueAudition &&
              (!sample.playing || owner._poll != null)
          ? sample.frame
          : null,
    );
  }
}
