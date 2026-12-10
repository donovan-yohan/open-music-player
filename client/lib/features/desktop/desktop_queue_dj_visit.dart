import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/audio/playback_media_item_source.dart';
import '../../core/audio/playback_queue_projection.dart';
import '../../core/audio/playback_session.dart';
import '../../core/audio/library_deck_source.dart';
import '../../core/audio/playback_state.dart';
import '../../core/auth/auth_state.dart';
import '../../core/engine/macos_signed_queue_transport.dart';

typedef DesktopQueueDjMixInput = ({
  bool Function() isCurrent,
  ValueChanged<double> commit,
});

typedef DesktopQueueDjFaderInput = ({
  bool Function() isCurrent,
  ValueChanged<double> submit,
  VoidCallback cancel,
});

typedef _StripControl = (DesktopDjSlot, SignedQueueToneControl);

/// Per-router route-exit hook. The mounted desktop host owns the visit and
/// dialog; a route that has no desktop host has nothing to retire.
class DesktopQueueDjExit {
  DesktopQueueDjExit(this.auth);

  final AuthState auth;
  FutureOr<bool> Function()? confirm;
  bool Function()? keepDesktop;
}

// Holds only the UI's outstanding return work, not a copy of native custody.
// A shell removed by auth can still own that Future when a new shell mounts.
class _OutputReturn extends ChangeNotifier {
  bool _pending = false;
  bool get pending => _pending;

  Future<T> run<T>(Future<T> Function() action) async {
    assert(!_pending);
    _pending = true;
    notifyListeners();
    try {
      return await action();
    } finally {
      _pending = false;
      notifyListeners();
    }
  }
}

/// Presentation and in-flight intent only. PlaybackState and the signed
/// tickets remain the only owners of output, assignments and handback.
class DesktopQueueDjVisit extends ChangeNotifier {
  DesktopQueueDjVisit(
      this.playback, this._isQueueRoute, this._auth, this._captureAuthScope) {
    _observedBlock = blocksOrdinaryTransport;
    playback.addListener(_observe);
    _return.addListener(_observe);
    _auth.addListener(syncFLX4Authority);
  }

  static final _returns = Expando<_OutputReturn>();
  final PlaybackState playback;
  late final _OutputReturn _return = _returns[playback] ??= _OutputReturn();
  final bool Function() _isQueueRoute;
  final AuthState _auth;
  final bool Function() Function() _captureAuthScope;
  bool _disposed = false, _shown = false, _acknowledged = false;
  bool _compactRail = false;
  bool get compactRail => _compactRail;
  void toggleRail() {
    if (!_shown) return;
    _compactRail = !_compactRail;
    _changed();
  }

  bool _observing = false, _observedBlock = false, _activating = false;
  bool _returnAttempted = false;
  Object? _leaveIntent;
  bool Function()? _flx4Scope;
  bool _flx4Active = false;
  Future<void>? _flx4RoutePublication;
  Object? _flx4View;
  bool _flx4ViewCurrent = false;
  final _hotCues = <DesktopDjSlot, MacosSignedQueueHotCues>{};
  int _hotCueInputRevision = 0;

  MacosSignedQueueHotCues? hotCuesFor(DesktopDjSlot slot) {
    final previous = _hotCues[slot];
    if (previous?.owns(_primary, _peer) == true) return previous;
    _hotCues.remove(slot)?.dispose();
    final visit = _visit, scope = _flx4Scope, view = _flx4View;
    if (scope == null || view == null || !_acknowledged) return null;
    bool current() =>
        _current(visit) &&
        _acknowledged &&
        identical(view, _flx4View) &&
        identical(scope, _flx4Scope) &&
        scope();
    final next = playback.captureSignedQueueHotCues(slot, _primary, _peer,
        current, () => current() && _flx4Active && !busy);
    if (next != null) {
      _hotCues[slot] = next;
      // Marks and ordinary pad readiness belong to the bank. Only a recall
      // that changes this deck's transport eligibility is structural.
      var blocksTransport = next.blocksTransport;
      next.addListener(() {
        final blocks = next.blocksTransport;
        if (blocks == blocksTransport) return;
        blocksTransport = blocks;
        _changed();
      });
    }
    return next;
  }

  bool Function() captureHotCueInput(Object view) {
    final revision = _hotCueInputRevision;
    return () =>
        revision == _hotCueInputRevision &&
        identical(view, _flx4View) &&
        _flx4Active;
  }

  void _retireHotCueViews() {
    ++_hotCueInputRevision;
    for (final cue in _hotCues.values) {
      cue.dispose();
    }
    _hotCues.clear();
  }

  void attachFLX4View(Object view) {
    _retireHotCueViews();
    ++_mixerViewEpoch;
    _flx4View = view;
    _flx4ViewCurrent = false;
    syncFLX4Authority();
  }

  void updateFLX4View(Object view, {required bool current}) {
    if (!identical(_flx4View, view)) return;
    if (_flx4ViewCurrent != current) ++_mixerViewEpoch;
    _flx4ViewCurrent = current;
    syncFLX4Authority();
  }

  void detachFLX4View(Object view) {
    if (!identical(_flx4View, view)) return;
    _retireHotCueViews();
    ++_mixerViewEpoch;
    _flx4View = null;
    _flx4ViewCurrent = false;
    syncFLX4Authority();
  }

  void syncFLX4Authority() {
    if (_flx4Scope != null &&
        (!_auth.isAuthenticated || _auth.isBiometricLocked || !_flx4Scope!())) {
      _flx4Scope = null;
    }
    final active = !_disposed &&
        _flx4ViewCurrent &&
        _shown &&
        _acknowledged &&
        _ready &&
        _leaveIntent == null &&
        !_return.pending &&
        _flx4Scope != null &&
        _isQueueRoute();
    if (_flx4Active == active) return;
    ++_hotCueInputRevision;
    _flx4Active = active;
    _flx4RoutePublication =
        MacosSignedQueueTransport.setFLX4RouteAuthority(active);
    if (!active) {
      for (final cues in _hotCues.values) {
        cues.retireInputIntent();
      }
    }
  }

  bool _aUncertain = false, _bUncertain = false, _mixerUncertain = false;
  int _visit = 0;
  int? _generation;
  Future<void>? _operation;
  PlaybackCue? _parked, _a, _b;
  MacosSignedQueueDeckA? _manualPrimary, _observedStraightPrimary;
  MacosSignedQueueDeckB? _manualPeer, _observedStraightPeer;
  MacosSignedQueueDeckA? get _primary =>
      _manualPrimary ?? (_acknowledged ? playback.signedStraightPrimary : null);
  set _primary(MacosSignedQueueDeckA? value) => _manualPrimary = value;
  MacosSignedQueueDeckB? get _peer =>
      _manualPeer ?? (_acknowledged ? playback.signedStraightPeer : null);
  set _peer(MacosSignedQueueDeckB? value) => _manualPeer = value;
  ({
    MacosSignedQueueDeckA? primary,
    MacosSignedQueueDeckB peer,
    bool Function() keysCurrent,
    double value
  })? _appliedMix;
  final _appliedTone = <_StripControl, double>{};
  // One trailing value per target; null is the pair. The in-flight item
  // keeps its original receipt and is never replaced by a newer offer.
  final _pendingMixer = <_StripControl?, (Object, Future<void> Function())>{};
  bool _runningMixer = false;
  int _mixerRevision = 0, _mixerViewEpoch = 0;
  final _continueChanges = ValueNotifier<int?>(null);
  final _mixerNoticeChanges = ValueNotifier<String?>(null);
  final _pairMixChanges = ValueNotifier<int>(0);
  final _stripChanges = <_StripControl, ValueNotifier<int>>{};
  final _stripPreviews = <_StripControl,
      ({
    Object contact,
    Object intent,
    double value,
    bool Function() current,
  })>{};
  Listenable get continueChanges => _continueChanges;
  Listenable get mixerNoticeChanges => _mixerNoticeChanges;
  Listenable get pairMixChanges => _pairMixChanges;

  Listenable stripChanges(DesktopDjSlot slot, SignedQueueToneControl control) =>
      _stripChanges.putIfAbsent((slot, control), () => ValueNotifier(0));

  double? submittedStripPreview(
      DesktopDjSlot slot, SignedQueueToneControl control) {
    final preview = _stripPreviews[(slot, control)];
    return preview?.current() == true ? preview!.value : null;
  }

  void _stripChanged(_StripControl key) {
    final notifier = _stripChanges[key];
    if (!_disposed && notifier != null) notifier.value++;
  }

  ({Object intent, double value, bool Function() current})? _mixPreview;
  double? get submittedMixPreview {
    final preview = _mixPreview;
    return preview?.current() == true ? preview!.value : null;
  }

  void _mixChanged() {
    if (_disposed) return;
    _continueChanges.value = canContinue ? _mixerRevision : null;
    _mixerNoticeChanges.value = notice;
  }

  void _enqueueMixer(
      _StripControl? target, Object intent, Future<void> Function() action) {
    // Replace the value in place: fresh samples must not move a waiting
    // target behind a peer that's already had a turn.
    _pendingMixer[target] = (intent, action);
    ++_mixerRevision;
    if (_runningMixer) return;
    _runningMixer = true;
    _run(() async {
      while (_pendingMixer.isNotEmpty) {
        final next = _pendingMixer.keys.first;
        await _pendingMixer.remove(next)!.$2();
        _mixChanged();
      }
    }, liveMixer: true);
  }

  void _enqueueStrip(_StripControl key, Object contact, double value,
      bool Function() current, Future<bool> Function() action,
      {required bool showPreview}) {
    final previous = _stripPreviews.remove(key);
    final preview = showPreview
        ? (contact: contact, intent: Object(), value: value, current: current)
        : null;
    if (preview != null) _stripPreviews[key] = preview;
    if (previous != null || preview != null) _stripChanged(key);
    _enqueueMixer(key, contact, () async {
      var changed = false;
      try {
        if (current()) changed = await action();
      } finally {
        if (preview != null &&
            identical(_stripPreviews[key]?.intent, preview.intent)) {
          _stripPreviews.remove(key);
          changed = true;
        }
        if (changed) _stripChanged(key);
      }
    });
  }

  int _faderEpoch = 0;
  String? _notice;

  // The console can reparent its panel on resize; selection belongs to the
  // visit, not to either of the console layouts.
  final _queuePanelShowsPlayed = ValueNotifier(false);
  ValueListenable<bool> get queuePanelShowsPlayed => _queuePanelShowsPlayed;

  void selectQueuePanel({required bool played}) {
    if (!_disposed && _shown && macosSignedQueuePlayedEnabled) {
      _queuePanelShowsPlayed.value = played;
    }
  }

  final _playedVisitChanges = ValueNotifier<int>(0);
  late final playedChanges = Listenable.merge([
    playback.signedQueuePlayedChanges,
    _playedVisitChanges,
    _auth,
  ]);

  ({int incarnation, List<PlaybackCue> cues})? get playedRows => !_disposed &&
          _shown &&
          _isQueueRoute() &&
          _auth.isAuthenticated &&
          !_auth.isBiometricLocked
      ? playback.signedQueuePlayedRows
      : null;

  bool get available => playback.signedQueueTransportAvailable;
  bool get shown => _shown || (_isQueueRoute() && blocksOrdinaryTransport);
  bool get busy => _operation != null || _return.pending;
  // Analog traffic does not flash the surrounding chrome. Conflicting
  // dispatch still checks busy; Continue also projects the mixer fence.
  bool get structureBusy =>
      _return.pending || (_operation != null && !_runningMixer);
  bool get _custody => playback.signedQueueTransportInUse;
  bool get _ready => playback.signedQueueDeckHostReady;
  bool get ownsDock => _acknowledged && (_custody || busy);
  // Starting DJ has not yet parked the ordinary dock at the UI boundary.
  // Only this visit's live activation gets that exception, never a remount.
  bool get blocksOrdinaryTransport =>
      ownsDock || _ready || (!_activating && _custody) || _return.pending;
  bool get keepDesktop => shown && (busy || blocksOrdinaryTransport);
  bool get needsLeave => !_activating && (_custody || _return.pending);
  int _inputEpoch = 0;
  int get inputEpoch => _inputEpoch;
  bool get _acceptsInput => !busy && _leaveIntent == null && _isQueueRoute();
  bool get _offersStructure =>
      !structureBusy && _leaveIntent == null && _isQueueRoute();
  bool get _acceptsMixer => _offersStructure && (!busy || _runningMixer);
  bool get canActivate =>
      _shown &&
      _acceptsInput &&
      !_custody &&
      _canPrepare(currentCueFor(playback.snapshot));
  static bool _canPrepare(PlaybackCue? cue) =>
      cue != null &&
      (cue.audioUri.isScheme('file') ||
          coldQueueMp3GrantFor(cue.mediaItem) != null);
  String? get notice =>
      _notice ??
      (!_shown && needsLeave
          ? (_return.pending
              ? 'Releasing DJ output…'
              : 'DJ output is still held')
          : null);
  bool get aUncertain => _aUncertain;
  bool get bUncertain => _bUncertain;
  ({String title, String? artist})? _libraryTrackA, _libraryTrackB;
  double? _libraryBpmA, _libraryBpmB;
  double? libraryBpm(DesktopDjSlot slot) => slot == DesktopDjSlot.a
      ? (libraryA == null ? null : _libraryBpmA)
      : (libraryB == null ? null : _libraryBpmB);
  ({String title, String? artist, bool pausedAtStart})? get libraryA {
    final track = _libraryTrackA;
    final ticket = _primary;
    return !_ready || _aUncertain || ticket?.isCurrent != true || track == null
        ? null
        : (
            title: track.title,
            artist: track.artist,
            pausedAtStart: ticket!.pausedAtStart
          );
  }

  ({String title, String? artist, bool pausedAtStart})? get libraryB {
    final track = _libraryTrackB;
    final ticket = _peer;
    return !_ready || _bUncertain || ticket?.isCurrent != true || track == null
        ? null
        : (
            title: track.title,
            artist: track.artist,
            pausedAtStart: ticket!.pausedAtStart
          );
  }

  bool get hasDeckA => a != null || libraryA != null;
  bool get hasDeckB => b != null || libraryB != null;
  PlaybackCue? get parked => ownsDock ? _parked : null;
  PlaybackCue? _cue(String? cueId, String? queueItemId) =>
      playback.snapshot.cues
          .where((cue) => cue.cueId == cueId && cue.queueItemId == queueItemId)
          .singleOrNull;
  PlaybackCue? get a {
    if (!_ready || _aUncertain || _primary?.isCurrent == false) return null;
    final primary = _primary;
    final cue =
        primary == null ? _a : _cue(primary.occurrenceId, primary.queueItemId);
    return _contains(cue) ? cue : null;
  }

  PlaybackCue? get b {
    final peer = _peer;
    if (!_ready || _bUncertain || peer?.isCurrent != true) return null;
    final cue = _b ?? _cue(peer!.occurrenceId, peer.queueItemId);
    return _contains(cue) ? cue : null;
  }

  DesktopDjSourceSnapshot? waveformSource(DesktopDjSlot slot) {
    if (!_current(_visit) ||
        !_acknowledged ||
        _flx4Scope?.call() != true ||
        _leaveIntent != null ||
        !_auth.isAuthenticated ||
        _auth.isBiometricLocked) {
      return null;
    }
    final cue = slot == DesktopDjSlot.a ? a : b;
    final library = slot == DesktopDjSlot.a ? libraryA : libraryB;
    return cue == null && library == null
        ? null
        : playback.signedQueueWaveformSource(slot, cue,
            primary: _primary, peer: _peer);
  }

  // Original A is the signed clock bound by PlaybackEngine at activation. It
  // is NOT a source-position read. Once replaced, only the exact ticket may
  // describe its acknowledged play intent.
  bool get aPlaying =>
      hasDeckA &&
      (_primary?.playing ??
          playback.signedStraightOriginalAPlaying ??
          playback.isPlaying);
  bool get bPlaying => hasDeckB && _peer!.playing;
  bool get canToggleA =>
      _offersStructure &&
      hasDeckA &&
      _hotCues[DesktopDjSlot.a]?.blocksTransport != true;
  bool get canToggleB =>
      _offersStructure &&
      hasDeckB &&
      _hotCues[DesktopDjSlot.b]?.blocksTransport != true;
  bool get canMix => _acceptsMixer && !_mixerUncertain && hasDeckA && hasDeckB;

  double? appliedTone(DesktopDjSlot slot, SignedQueueToneControl control) {
    if (!_current(_visit) ||
        !_acknowledged ||
        _mixerUncertain ||
        !_auth.isAuthenticated ||
        _auth.isBiometricLocked ||
        !(slot == DesktopDjSlot.a ? hasDeckA : hasDeckB) ||
        !playback.signedQueueHasTone(slot, control)) {
      return null;
    }
    // Each newly admitted native assignment starts at the control's neutral.
    // All edits come from this visit's exact post-block mixer receipts.
    return _appliedTone[(slot, control)] ?? control.neutral;
  }

  bool _canOfferTone(DesktopDjSlot slot, SignedQueueToneControl control) =>
      _offersStructure && appliedTone(slot, control) != null;

  Future<void> _discoverTone(DesktopDjSlot slot, int visit) async {
    _appliedTone.removeWhere((key, _) => key.$1 == slot);
    final scope = _captureAuthScope();
    await playback.discoverSignedQueueTone(slot, _primary, _peer,
        routeCurrent: () => _current(visit) && scope());
  }

  DesktopQueueDjMixInput? captureTone(
      DesktopDjSlot slot, SignedQueueToneControl control,
      {SignedQueueFLX4Command? physical}) {
    if (!_canOfferTone(slot, control)) return null;
    final label = switch (control) {
      SignedQueueToneControl.gain => 'Gain',
      SignedQueueToneControl.filter => 'Filter',
      _ => 'EQ',
    };
    final visit = _visit, primary = _primary, peer = _peer;
    final input = _inputEpoch, authRevision = _auth.sessionRevision;
    final viewEpoch = _mixerViewEpoch;
    final generation = playback.sessionGeneration;
    final scope = _captureAuthScope();
    final key = (slot, control);
    bool ownsStrip() =>
        _current(visit) &&
        scope() &&
        _auth.sessionRevision == authRevision &&
        _auth.isAuthenticated &&
        !_auth.isBiometricLocked &&
        playback.sessionGeneration == generation &&
        (slot == DesktopDjSlot.a
            ? hasDeckA && identical(primary, _primary)
            : hasDeckB && identical(peer, _peer));
    bool canSubmit() =>
        input == _inputEpoch &&
        viewEpoch == _mixerViewEpoch &&
        ownsStrip() &&
        _acceptsMixer &&
        _canOfferTone(slot, control) &&
        physical?.canSubmit() != false;
    return (
      isCurrent: canSubmit,
      commit: (value) {
        if (!canSubmit()) return;
        _enqueueStrip(key, Object(), value, canSubmit, () async {
          final result = await playback.setSignedQueueTone(
              slot, control, value, primary, peer,
              routeCurrent: ownsStrip,
              canSubmit: canSubmit,
              flx4Intent: physical);
          if (!ownsStrip()) return false;
          switch (result) {
            case SignedQueueMixerOutcome.applied:
              if (appliedTone(slot, control) == value) return false;
              _appliedTone[key] = value;
              return true;
            case SignedQueueMixerOutcome.uncertain:
              _mixerFailed('$label change not confirmed');
            case SignedQueueMixerOutcome.refused:
              if (physical == null && canSubmit()) {
                _notice = '$label change not applied';
              }
          }
          return false;
        }, showPreview: physical == null);
      },
    );
  }

  double? appliedFader(DesktopDjSlot slot) =>
      appliedTone(slot, SignedQueueToneControl.fader);

  DesktopQueueDjFaderInput? captureFader(DesktopDjSlot slot,
      {SignedQueueFLX4Command? flx4Intent}) {
    if (!_acceptsMixer || appliedFader(slot) == null) {
      return null;
    }
    final visit = _visit, primary = _primary, peer = _peer;
    final epoch = _faderEpoch, revision = _auth.sessionRevision;
    final viewEpoch = _mixerViewEpoch;
    final scope = _captureAuthScope();
    final contact = Object();
    const control = SignedQueueToneControl.fader;
    final key = (slot, control);
    var canceled = false;
    bool ownsStrip() =>
        _current(visit) &&
        epoch == _faderEpoch &&
        _leaveIntent == null &&
        scope() &&
        revision == _auth.sessionRevision &&
        _auth.isAuthenticated &&
        !_auth.isBiometricLocked &&
        (slot == DesktopDjSlot.a
            ? hasDeckA && identical(primary, _primary)
            : hasDeckB && identical(peer, _peer));
    bool canSubmit() =>
        !canceled &&
        viewEpoch == _mixerViewEpoch &&
        ownsStrip() &&
        appliedFader(slot) != null &&
        flx4Intent?.canSubmit() != false;
    return (
      isCurrent: canSubmit,
      cancel: () {
        canceled = true;
        if (identical(_pendingMixer[key]?.$1, contact)) {
          _pendingMixer.remove(key);
        }
        if (identical(_stripPreviews[key]?.contact, contact)) {
          _stripPreviews.remove(key);
          _stripChanged(key);
        }
      },
      submit: (value) {
        if (!canSubmit() || !_acceptsMixer) return;
        _enqueueStrip(key, contact, value, canSubmit, () async {
          final result = await playback.setSignedQueueTone(
              slot, control, value, primary, peer,
              routeCurrent: ownsStrip,
              canSubmit: canSubmit,
              flx4Intent: flx4Intent);
          if (!ownsStrip()) return false;
          // Cancellation cannot undo an admitted command. Its exact receipt
          // may still settle this assignment, but no queued movement survives.
          switch (result) {
            case SignedQueueMixerOutcome.applied:
              if (appliedFader(slot) != value) {
                _appliedTone[key] = value;
                return true;
              }
            case SignedQueueMixerOutcome.uncertain:
              _mixerFailed('Channel volume change not confirmed');
            case SignedQueueMixerOutcome.refused:
              if (flx4Intent == null && canSubmit()) {
                _notice = 'Channel volume change not applied';
              }
          }
          return false;
        }, showPreview: flx4Intent == null);
      },
    );
  }

  double? get appliedMix {
    final mix = _appliedMix;
    if (mix == null ||
        !_auth.isAuthenticated ||
        _auth.isBiometricLocked ||
        !mix.keysCurrent() ||
        _mixerUncertain ||
        !hasDeckA ||
        !hasDeckB ||
        !identical(mix.primary, _primary) ||
        !identical(mix.peer, _peer)) {
      return null;
    }
    return mix.value;
  }

  // Runner already applied this physical input. Publish readback only; do not
  // enqueue the value or invalidate the console-wide visit presentation.
  void _publishAppliedMix(MacosSignedQueueDeckA? primary,
      MacosSignedQueueDeckB peer, bool Function() keysCurrent, double value) {
    final previous = _appliedMix;
    if (previous != null &&
        identical(primary, previous.primary) &&
        identical(peer, previous.peer) &&
        previous.keysCurrent() &&
        previous.value == value) {
      return;
    }
    _appliedMix =
        (primary: primary, peer: peer, keysCurrent: keysCurrent, value: value);
    ++_mixerRevision;
    _pairMixChanges.value++;
    // Continue is the only non-thumb action that depends on this receipt.
    if (value == 0 ||
        value == 1 ||
        previous?.value == 0 ||
        previous?.value == 1) {
      _mixChanged();
    }
  }

  bool get canContinue {
    // _acceptsInput stays false through a newer mix command and its ACK.
    if (!_acceptsInput ||
        _aUncertain ||
        _bUncertain ||
        _mixerUncertain ||
        a == null ||
        _primary?.hasQueueOrigin == false ||
        (_peer != null && b == null)) {
      return false;
    }
    return _hasContinueEndpoint;
  }

  // A fresh assignment starts at unity, including on renderers without Gain.
  // Only master-path controls can veto here; the returned native master
  // receipt, never this preflight or the pre-fader cue, selects the handback.
  bool _stripCanReachMaster(DesktopDjSlot slot) =>
      _appliedTone[(slot, SignedQueueToneControl.fader)] != 0 &&
      _appliedTone[(slot, SignedQueueToneControl.gain)] != 0;

  bool get _hasContinueEndpoint => switch (_peer == null ? 0.0 : appliedMix) {
        0.0 => aPlaying && _stripCanReachMaster(DesktopDjSlot.a),
        1.0 => bPlaying && _stripCanReachMaster(DesktopDjSlot.b),
        _ => false,
      };

  bool _contains(PlaybackCue? cue) =>
      cue != null &&
      playback.sessionGeneration == _generation &&
      _sameCue(
          playback.snapshot.cues
              .where((live) =>
                  live.cueId == cue.cueId &&
                  live.queueItemId == cue.queueItemId)
              .singleOrNull,
          cue);

  static bool _sameCue(PlaybackCue? live, PlaybackCue saved) =>
      live != null &&
      live.cueId == saved.cueId &&
      live.queueItemId == saved.queueItemId &&
      live.audioUri == saved.audioUri &&
      identical(live.mediaItem, saved.mediaItem);

  bool _current(int visit) =>
      !_disposed && _shown && _visit == visit && _isQueueRoute();

  void show() {
    if (_disposed || shown || !available || !_isQueueRoute()) {
      return;
    }
    _shown = true;
    _changed();
  }

  void activate() {
    if (!canActivate || !_isQueueRoute()) return;
    // Admission requires no signed custody or pending return. The old
    // lease's return must not suppress retirement of a new lease.
    _returnAttempted = false;
    final cue = currentCueFor(playback.snapshot)!;
    final visit = _visit;
    _generation = playback.sessionGeneration;
    final accountCurrent = _captureAuthScope();
    final authRevision = _auth.sessionRevision;
    bool current() =>
        _current(visit) &&
        playback.sessionGeneration == _generation &&
        (_acknowledged || _sameCue(currentCueFor(playback.snapshot), cue));
    _run(() async {
      var accepted = false;
      try {
        accepted = await playback.activateSignedQueueTransport(current);
      } catch (_) {
        // The core retains unproved custody. Never assume a failed ACK drains.
      }
      if (!_current(visit)) return;
      if (accepted && _ready) {
        _acknowledged = true;
        _flx4Scope =
            () => _auth.sessionRevision == authRevision && accountCurrent();
        _parked = _a = cue;
        await _discoverTone(DesktopDjSlot.a, visit);
      } else {
        _notice = _custody
            ? 'DJ output could not be confirmed'
            : 'DJ unavailable for this track';
      }
    }, activating: true);
  }

  bool get _canPickTrack =>
      libraryBrowserActive && _offersStructure && hasDeckA && !_bUncertain;

  bool get _canPickA =>
      _canPickTrack &&
      (_peer == null
          ? _primary == null
          : hasDeckB && _peer!.capturePlayingForPrimary()());
  bool get _canPickB =>
      _canPickTrack &&
      (_peer == null
          ? _primary == null
          : hasDeckB && _peer!.acceptsPlaybackInput);

  bool _canLoad(PlaybackCue cue, {required bool primary}) =>
      (primary ? _canPickA : _canPickB) &&
      _contains(cue) &&
      _canPrepare(cue) &&
      cue.queueItemId != a?.queueItemId &&
      cue.queueItemId != b?.queueItemId;

  bool Function() _captureTrackPickOwner() {
    final visit = _visit, generation = playback.sessionGeneration;
    final account = _auth.sessionRevision;
    final authCurrent = _captureAuthScope();
    return () =>
        _current(visit) &&
        authCurrent() &&
        _auth.isAuthenticated &&
        !_auth.isBiometricLocked &&
        _auth.sessionRevision == account &&
        playback.sessionGeneration == generation;
  }

  VoidCallback? queueLoadAction(PlaybackCue cue,
      {required bool primary, required bool Function() browserCurrent}) {
    if (!_canLoad(cue, primary: primary)) return null;
    final peer = _peer;
    final host = playback.captureSignedQueueTrackPickHost(outgoing: peer);
    if (host == null) return null;
    final playingPeer = primary ? peer : null;
    final peerCurrent = playingPeer?.capturePlayingForPrimary();
    final current = _captureTrackPickOwner();
    final input = _inputEpoch;
    bool selection() =>
        current() &&
        browserCurrent() &&
        _contains(cue) &&
        (peerCurrent?.call() ?? true);
    return () {
      if (_acceptsInput &&
          input == _inputEpoch &&
          selection() &&
          host.isCurrent &&
          _canLoad(cue, primary: primary)) {
        _loadQueue(cue,
            primary: primary,
            host: host,
            current: current,
            selection: selection,
            playingPeer: playingPeer);
      }
    };
  }

  void _loadQueue(PlaybackCue cue,
      {required bool primary,
      required SignedQueueTrackPickHost host,
      required bool Function() current,
      required bool Function() selection,
      required MacosSignedQueueDeckB? playingPeer}) {
    _run(() async {
      if (primary) {
        MacosSignedQueueDeckA? ticket;
        try {
          ticket = await playback.loadSignedQueuePrimary(cue.queueItemId,
              routeCurrent: current,
              selectionCurrent: selection,
              host: host,
              playingPeer: playingPeer);
        } catch (_) {/* An unknown outcome is not a deck assignment. */}
        if (!current()) return;
        if (ticket == null || !ticket.isCurrent || !selection()) {
          _aUncertain = host.primaryLoadUnconfirmed;
          if (_aUncertain || selection()) _notice = 'Deck A load not confirmed';
        } else {
          _primary = ticket;
          _a = cue;
          _libraryTrackA = null;
          _appliedMix = null;
          await _discoverTone(DesktopDjSlot.a, _visit);
        }
      } else {
        MacosSignedQueueDeckB? ticket;
        try {
          ticket = await playback.loadSignedQueuePeer(cue.queueItemId,
              routeCurrent: current, selectionCurrent: selection, host: host);
        } catch (_) {/* An unknown outcome is not a deck assignment. */}
        if (!current()) return;
        if (ticket == null || !ticket.isCurrent || !selection()) {
          _refuseB(host, showNotice: selection());
        } else {
          _renewB(ticket);
          _b = cue;
          await _discoverTone(DesktopDjSlot.b, _visit);
        }
      }
    });
  }

  bool get libraryBrowserActive =>
      _current(_visit) && _auth.isAuthenticated && !_auth.isBiometricLocked;

  void _renewB(MacosSignedQueueDeckB? ticket) {
    _peer = ticket;
    _b = null;
    _libraryTrackB = null;
    _appliedMix = null; // Retire the old pair's indication, not the mixer.
    if (ticket == null) {
      _appliedTone.removeWhere((key, _) => key.$1 == DesktopDjSlot.b);
    }
  }

  void _refuseB(SignedQueueTrackPickHost host, {required bool showNotice}) {
    if (!host.isCurrent) {
      _bUncertain = !host.peerVacant;
      if (!_bUncertain) _renewB(null);
    }
    if (_bUncertain || showNotice) _notice = 'Deck B load not confirmed';
  }

  ValueChanged<LibraryDeckSource>? libraryLoadAction({required bool primary}) {
    if (!(primary ? _canPickA : _canPickB)) return null;
    final peer = _peer;
    final host = playback.captureSignedQueueTrackPickHost(outgoing: peer);
    if (host == null) return null;
    final playingPeer = primary ? peer : null;
    final peerCurrent = playingPeer?.capturePlayingForPrimary();
    final current = _captureTrackPickOwner();
    final input = _inputEpoch;
    return (source) {
      bool selection() =>
          source.selectionCurrent() && (peerCurrent?.call() ?? true);
      if (_acceptsInput &&
          input == _inputEpoch &&
          current() &&
          host.isCurrent &&
          selection() &&
          (primary ? _canPickA : _canPickB)) {
        _loadLibrary(source, host,
            primary: primary,
            current: current,
            selection: selection,
            playingPeer: playingPeer);
      }
    };
  }

  void _loadLibrary(LibraryDeckSource source, SignedQueueTrackPickHost host,
      {required bool primary,
      required bool Function() current,
      required bool Function() selection,
      required MacosSignedQueueDeckB? playingPeer}) {
    _run(() async {
      if (primary) {
        MacosSignedQueueDeckA? ticket;
        try {
          ticket = await playback.loadSignedLibraryPrimary(source, host,
              routeCurrent: current,
              selectionCurrent: selection,
              playingPeer: playingPeer);
        } catch (_) {/* Core keeps potentially borrowed pins. */}
        if (!current()) return;
        if (ticket == null || !ticket.isCurrent || !selection()) {
          _aUncertain = host.primaryLoadUnconfirmed;
          if (_aUncertain || selection()) {
            _notice = 'Deck A load not confirmed';
          }
          return;
        }
        _primary = ticket;
        _a = null; // The parked Queue cue is not the Library deck's origin.
        _appliedMix = null;
        _libraryTrackA = (title: source.title, artist: source.artist);
        _libraryBpmA = source.nativeBpm;
        await _discoverTone(DesktopDjSlot.a, _visit);
        return;
      }
      MacosSignedQueueDeckB? ticket;
      try {
        ticket = await playback.loadSignedLibraryPeer(source, host,
            routeCurrent: current);
      } catch (_) {/* Core keeps potentially borrowed pins. */}
      if (!current()) return;
      if (ticket == null || !ticket.isCurrent || !source.selectionCurrent()) {
        _refuseB(host, showNotice: source.selectionCurrent());
        return;
      }
      _renewB(ticket);
      _libraryTrackB = (title: source.title, artist: source.artist);
      _libraryBpmB = source.nativeBpm;
      await _discoverTone(DesktopDjSlot.b, _visit);
    });
  }

  Future<void> pollFLX4(int inputVisit, bool Function() viewCurrent) async {
    final visit = _visit;
    final accountCurrent = _captureAuthScope();
    bool current() =>
        _current(visit) &&
        _flx4Active &&
        _acknowledged &&
        _leaveIntent == null &&
        viewCurrent() &&
        accountCurrent();
    if (!current() || busy || !playback.supportsSignedQueueFLX4) return;
    final inputEpoch = _inputEpoch;
    final primary = _primary, peer = _peer;
    final keysCurrent = peer == null
        ? null
        : playback.captureSignedQueuePairMixerOwner(primary, peer);
    final event = await playback.pollSignedQueueFLX4(inputVisit, primary, peer,
        onCrossfader: (value) {
      if (peer == null ||
          keysCurrent == null ||
          !keysCurrent() ||
          !current() ||
          busy ||
          inputEpoch != _inputEpoch ||
          !identical(primary, _primary) ||
          !identical(peer, _peer)) {
        return false;
      }
      _publishAppliedMix(primary, peer, keysCurrent, value);
      return true;
    });
    if (event == null ||
        !current() ||
        busy ||
        inputEpoch != _inputEpoch ||
        !event.isCurrent()) {
      return;
    }
    final command =
        (id: event.id, canSubmit: () => current() && event.isCurrent());
    if (event.pad case final pad?) {
      final slot = event.slot!;
      final inputRevision = _hotCueInputRevision;
      bool inputCurrent() =>
          inputRevision == _hotCueInputRevision && command.canSubmit();
      hotCuesFor(slot)
          ?.action(pad.index,
              clear: pad.clear, inputCurrent: inputCurrent, physical: command)
          ?.call();
      return;
    }
    if ((event.slot, event.value) case (final slot?, final value?)) {
      if (event.strip == SignedQueueToneControl.gain) {
        captureTone(slot, SignedQueueToneControl.gain, physical: command)
            ?.commit(value);
      } else {
        captureFader(slot, flx4Intent: command)?.submit(value);
      }
      return;
    }
    switch (event.slot) {
      case DesktopDjSlot.a:
        if (canToggleA) {
          _toggle(primary: true, flx4Intent: command);
        }
      case DesktopDjSlot.b:
        if (canToggleB) {
          _toggle(primary: false, flx4Intent: command);
        }
      case null:
        captureMix(flx4Intent: command)?.commit(event.value!);
    }
  }

  VoidCallback? toggleAction({required bool primary}) {
    bool allowed() => primary ? canToggleA : canToggleB;
    if (!allowed()) return null;
    final input = _inputEpoch;
    final deck = primary ? _primary : _peer;
    return () {
      if (_acceptsInput &&
          input == _inputEpoch &&
          allowed() &&
          identical(deck, primary ? _primary : _peer)) {
        _toggle(primary: primary);
      }
    };
  }

  void _toggle({required bool primary, SignedQueueFLX4Command? flx4Intent}) {
    final visit = _visit;
    final aTicket = _primary;
    final bTicket = _peer;
    final playing = primary ? aPlaying : bPlaying;
    bool ownsDeck() =>
        _current(visit) &&
        (primary ? identical(_primary, aTicket) : identical(_peer, bTicket));
    _run(() async {
      if (!ownsDeck() || flx4Intent?.canSubmit() == false) return;
      final bool accepted;
      try {
        accepted = primary
            ? await playback.setSignedQueuePrimaryPlaying(aTicket, !playing,
                routeCurrent: () => _current(visit), flx4Intent: flx4Intent)
            : await bTicket!.setPlaying(!playing, flx4Intent: flx4Intent);
      } on SignedQueueFLX4Unadmitted {
        return;
      }
      if (_current(visit) && !accepted) {
        if (primary) {
          _aUncertain = true;
        } else {
          _bUncertain = true;
        }
        _notice = 'Deck ${primary ? 'A' : 'B'} transport not confirmed';
      }
    },
        settledPlaySatisfiesAction: (settled) =>
            !playing &&
            ownsDeck() &&
            settled.satisfiesPlayFor(primary ? aTicket : bTicket));
  }

  DesktopQueueDjMixInput? captureMix({SignedQueueFLX4Command? flx4Intent}) {
    if (!canMix) return null;
    final input = _inputEpoch, visit = _visit, viewEpoch = _mixerViewEpoch;
    final a = _primary, b = _peer!, generation = playback.sessionGeneration;
    final keysCurrent = playback.captureSignedQueuePairMixerOwner(a, b);
    if (keysCurrent == null) return null;
    final authRevision = _auth.sessionRevision;
    final scope = _captureAuthScope();
    bool ownsPair() =>
        _current(visit) &&
        scope() &&
        _auth.isAuthenticated &&
        !_auth.isBiometricLocked &&
        authRevision == _auth.sessionRevision &&
        playback.sessionGeneration == generation &&
        _ready &&
        !_aUncertain &&
        !_bUncertain &&
        keysCurrent() &&
        identical(a, _primary) &&
        identical(b, _peer);
    bool canSubmit() =>
        input == _inputEpoch &&
        viewEpoch == _mixerViewEpoch &&
        _acceptsMixer &&
        !_mixerUncertain &&
        ownsPair() &&
        flx4Intent?.canSubmit() != false;
    return (
      isCurrent: canSubmit,
      commit: (value) {
        if (!canSubmit()) return;
        final intent = Object();
        final preview = flx4Intent == null
            ? (intent: intent, value: value, current: canSubmit)
            : null;
        if (preview != null) {
          _mixPreview = preview;
          _pairMixChanges.value++;
        }
        _enqueueMixer(null, intent, () async {
          var changed = false;
          try {
            if (!canSubmit()) return;
            final result = await playback.setSignedQueuePairMix(a, b, value,
                routeCurrent: ownsPair,
                canSubmit: canSubmit,
                flx4Intent: flx4Intent);
            if (!ownsPair()) return;
            switch (result) {
              case SignedQueueMixerOutcome.applied:
                changed = appliedMix != value;
                _appliedMix = (
                  primary: a,
                  peer: b,
                  keysCurrent: keysCurrent,
                  value: value
                );
              case SignedQueueMixerOutcome.uncertain:
                _mixerFailed('Crossfader change not confirmed');
              case SignedQueueMixerOutcome.refused:
                if (flx4Intent == null && canSubmit()) {
                  _notice = 'Crossfader change not applied';
                }
            }
          } finally {
            if (identical(_mixPreview?.intent, intent)) {
              _mixPreview = null;
              changed = true;
            }
            if (changed && !_disposed) _pairMixChanges.value++;
          }
        });
      },
    );
  }

  void _mixerFailed(String notice) {
    _mixerUncertain = true;
    _notice = notice;
    // Actual capability loss is structural, unlike ordinary analog traffic.
    _changed();
  }

  VoidCallback? get continueAction {
    if (!canContinue) return null;
    final input = _inputEpoch, mixer = _mixerRevision;
    final a = _primary, b = _peer;
    return () {
      if (input == _inputEpoch &&
          mixer == _mixerRevision &&
          canContinue &&
          identical(a, _primary) &&
          identical(b, _peer)) {
        _continueQueue();
      }
    };
  }

  void _continueQueue() {
    if (!canContinue || !_isQueueRoute()) return;
    final visit = _visit;
    final primary = _primary;
    final peer = _peer;
    _run(() async {
      var resumed = false;
      try {
        if (!identical(primary, _primary) || !identical(peer, _peer)) return;
        // The vacant A cutoff validates against the latest keyed sample.
        // The original A already has a core-owned observation cadence.
        if (primary != null && !await primary.refresh()) {
          if (_current(visit)) _notice = 'Deck A position not confirmed';
          return;
        }
        if (!_current(visit) ||
            !identical(primary, _primary) ||
            !identical(peer, _peer) ||
            !_hasContinueEndpoint) {
          return;
        }
        _returnAttempted = true;
        resumed = await _return.run(() => playback.continueQueueFromDj(primary,
            peer: peer, routeCurrent: () => _current(visit)));
      } catch (_) {
        /* Retained custody can only be left through guarded cleanup. */
      }
      if (!_current(visit)) return;
      if (resumed) {
        _reset();
      } else {
        if (!_custody) _clearAssignments();
        _notice = 'Queue did not resume';
      }
    });
  }

  Future<bool> requestLeave(BuildContext context) async {
    if (!shown) return true;
    if (busy ||
        _leaveIntent != null ||
        !_isQueueRoute() ||
        !_auth.isAuthenticated ||
        _auth.isBiometricLocked) {
      return false;
    }
    if (!needsLeave) {
      _reset();
      _changed();
      return true;
    }
    final scopeCurrent = _captureAuthScope();
    if (!scopeCurrent()) return false;
    final intent = _leaveIntent = Object();
    ++_inputEpoch;
    ++_faderEpoch;
    // The root dialog doesn't make the nested Queue route non-current.
    // Notify readers of the cutoff before awaiting or showing the dialog.
    _changed();
    final visit = _visit;
    final revision = _auth.sessionRevision;
    var retiredByAuth = false;
    void observeAuth() {
      retiredByAuth |= !_auth.isAuthenticated ||
          _auth.isBiometricLocked ||
          _auth.sessionRevision != revision;
    }

    bool current() =>
        !_disposed &&
        _visit == visit &&
        _isQueueRoute() &&
        identical(_leaveIntent, intent) &&
        !retiredByAuth &&
        scopeCurrent();
    _auth.addListener(observeAuth);
    try {
      // The native cut must be installed before presenting the modal. This
      // orders the cutoff after in-progress submissions, not their PCM ACKs.
      final cutoff = _flx4RoutePublication;
      if (cutoff != null) await cutoff;
      if (!current() || !context.mounted) return false;
      final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
                title: const Text('Return to Queue paused?'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('Cancel')),
                  FilledButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: const Text('Return paused')),
                ],
              ));
      if (confirmed != true || !current() || busy) return false;
      var released = false;
      await _run(() async {
        if (!current()) return;
        try {
          _returnAttempted = true;
          await _return.run(playback.returnToLegacyQueueBackend);
          released = !_custody;
        } catch (_) {/* The exact lease remains held. */}
      }, returningPaused: true);
      // A retired visit can also be hidden and drained. Only a successful
      // paused return owned by this still-current request approves the exit.
      if (!current()) return false;
      if (!released || _custody) {
        _notice = 'DJ output is still held';
        return false;
      }
      _reset();
      return true;
    } finally {
      _auth.removeListener(observeAuth);
      if (identical(_leaveIntent, intent)) _leaveIntent = null;
      _changed();
    }
  }

  /// Retire the visit immediately. If a return already entered, its receipt
  /// owns settlement even on failure; only new explicit intent can retry it.
  void retire() {
    if (!_shown) {
      if (_leaveIntent != null) _reset();
      return;
    }
    final pending = _operation;
    final attempted = _returnAttempted || _return.pending;
    _reset();
    if (attempted || (!_custody && pending == null)) return;
    unawaited(_return.run(() async {
      try {
        try {
          await pending;
        } catch (_) {/* Check custody through the core. */}
        if (_custody) await playback.returnToLegacyQueueBackend();
      } catch (_) {
        // Unproved custody remains blocked and can be released explicitly.
      }
    }));
  }

  void _reset() {
    ++_visit;
    ++_inputEpoch;
    ++_faderEpoch;
    _leaveIntent = null;
    _returnAttempted = false;
    final wasShown = _shown;
    _shown = false;
    _flx4Scope = null;
    syncFLX4Authority();
    _compactRail = false;
    _notice = null;
    _clearAssignments();
    if (wasShown && macosSignedQueuePlayedEnabled) {
      _queuePanelShowsPlayed.value = false;
      _playedVisitChanges.value++;
    }
  }

  void _clearAssignments() {
    _retireHotCueViews();
    _acknowledged = false;
    _aUncertain = _bUncertain = _mixerUncertain = false;
    _parked = _a = _b = null;
    _libraryTrackA = _libraryTrackB = null;
    _primary = null;
    _peer = null;
    _appliedMix = null;
    _mixPreview = null;
    _stripPreviews.clear();
    _appliedTone.clear();
    _observedStraightPrimary = null;
    _observedStraightPeer = null;
  }

  Future<void> _run(Future<void> Function() action,
      {bool activating = false,
      bool returningPaused = false,
      bool liveMixer = false,
      bool Function(SignedStraightPlaySettlement)?
          settledPlaySatisfiesAction}) {
    assert(!busy);
    if (!activating) playback.vetoSignedStraightPlay();
    // Capture this turn at input admission; it may finish before the action
    // microtask starts. A later turn cannot satisfy the captured click.
    final straightTurn =
        activating ? null : playback.settleSignedStraightPlay();
    _notice = null;
    _activating = activating;
    if (!liveMixer) {
      ++_inputEpoch;
      ++_faderEpoch;
    }
    final visit = _visit;
    final operation = _operation = Future<void>.microtask(() async {
      try {
        SignedStraightPlaySettlement? settled;
        try {
          settled = await straightTurn;
        } catch (_) {
          // A failed turn cannot authorize another transport or mixer action.
          // Paused return still joins it, then uses the existing guarded drain.
          if (!returningPaused) {
            if (_current(visit)) _notice = 'DJ transport not confirmed';
            return;
          }
        }
        if (settled != null &&
            settledPlaySatisfiesAction?.call(settled) == true) {
          return;
        }
        if (!_disposed) await action();
      } finally {
        if (liveMixer) {
          _pendingMixer.clear();
          final abandoned = _stripPreviews.keys.toList();
          _stripPreviews.clear();
          for (final key in abandoned) {
            _stripChanged(key);
          }
          if (_mixPreview != null) {
            _mixPreview = null;
            if (!_disposed) _pairMixChanges.value++;
          }
          _runningMixer = false;
        }
        _operation = null;
        _activating = false;
        if (liveMixer) {
          _mixChanged();
        } else {
          _changed();
        }
      }
    });
    if (liveMixer) {
      _mixChanged();
    } else {
      _changed();
    }
    return operation;
  }

  void _observe() {
    syncFLX4Authority();
    if (_disposed ||
        _observing ||
        (!_shown && !_observedBlock && !blocksOrdinaryTransport)) {
      return;
    }
    _observing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _observing = false;
      if (_disposed) return;
      _observedBlock = blocksOrdinaryTransport;
      if (!busy && !_custody && _acknowledged) {
        _clearAssignments();
      }
      if (_shown && _acknowledged && !busy) unawaited(_syncStraightTone());
      _changed();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _syncStraightTone() async {
    if (!playback.signedStraightToneDiscoveryIdle) return;
    final visit = _visit;
    final primary = playback.signedStraightPrimary;
    final a = primary?.isCurrent == true ? primary : null;
    var changed = false;
    if (_manualPrimary == null && !identical(a, _observedStraightPrimary)) {
      _observedStraightPrimary = a;
      changed = true;
      if (a != null) await _discoverTone(DesktopDjSlot.a, visit);
    }
    if (!_current(visit)) return;
    final peer = playback.signedStraightPeer;
    final b = peer?.isCurrent == true ? peer : null;
    if (_manualPeer == null && !identical(b, _observedStraightPeer)) {
      _observedStraightPeer = b;
      changed = true;
      if (b != null) await _discoverTone(DesktopDjSlot.b, visit);
    }
    if (changed && _current(visit)) _changed();
  }

  void _changed() {
    if (!_disposed) {
      syncFLX4Authority();
      _mixChanged();
      notifyListeners();
    }
  }

  @override
  void dispose() {
    retire();
    _disposed = true;
    _auth.removeListener(syncFLX4Authority);
    playback.removeListener(_observe);
    _return.removeListener(_observe);
    _queuePanelShowsPlayed.dispose();
    _playedVisitChanges.dispose();
    _continueChanges.dispose();
    _mixerNoticeChanges.dispose();
    _pairMixChanges.dispose();
    for (final notifier in _stripChanges.values) {
      notifier.dispose();
    }
    super.dispose();
  }
}
