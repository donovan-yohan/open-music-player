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
  String occurrenceId,
  String queueItemId,
  Object rendition,
});

typedef DesktopDjSourceSnapshot = ({
  DesktopDjSourceKey key,
  SignedQueueExtent extent,
  double? sourceFrame,
});

final class _WaveformIdentity {
  const _WaveformIdentity(this._owner);
  final Object _owner;

  @override
  bool operator ==(Object other) =>
      other is _WaveformIdentity && identical(_owner, other._owner);

  @override
  int get hashCode => identityHashCode(_owner);
}

extension MacosSignedQueueWaveformReadback on MacosSignedQueueTransport {
  /// Pure readback of existing producer samples. Never drives a native call,
  /// changes custody, or turns the ordinary timeline into a source clock.
  DesktopDjSourceSnapshot? acceptedWaveformSource(
    DesktopDjSlot slot, {
    required String occurrenceId,
    required String queueItemId,
    required MacosSignedQueueDeckA? primary,
    required MacosSignedQueueDeckB? peer,
  }) {
    final owner = _lease;
    if (owner == null || !owner._activated || owner.parked) return null;

    DesktopDjSourceSnapshot? capture({
      required MixClip clip,
      required _PrimaryKey key,
      required PlaybackCacheLease? pin,
      required SignedQueueExtent? extent,
      required int? assignment,
      required double? sourceFrame,
    }) {
      if (clip.id != occurrenceId ||
          clip.queueItemId != queueItemId ||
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
          rendition: _WaveformIdentity(pin),
        ),
        extent: extent,
        sourceFrame: sourceFrame,
      );
    }

    if (slot == DesktopDjSlot.b) {
      if (peer == null || !identical(owner._peer, peer) || !peer.isCurrent) {
        return null;
      }
      final clip = peer._queueClip;
      if (clip == null) return null;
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
      if (clip == null ||
          sample == null ||
          !sample.ready ||
          primary._uncertain) {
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
