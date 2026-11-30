import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/audio/playback_state.dart';
import '../../core/play_along/play_along_client.dart';
import '../../core/storage/secure_storage.dart' show AuthSessionScope;

typedef RetainedPlayAlong = ({
  PlayAlongRead? lyrics,
  PlayAlongRead? chords,
  bool lyricError,
  bool checkChords,
  bool unavailable,
});

typedef _ChordRequestTarget = ({int trackId, String sourceRevision});

/// `Retry-After` belongs to the authenticated POST target, not the dock or
/// playback capture. A fresh visit still needs its own authoritative GET.
class DesktopChordCooldown extends ChangeNotifier {
  DesktopChordCooldown(this._acceptsAuthSession);

  final bool Function(AuthSessionScope) _acceptsAuthSession;
  final _entries =
      <_ChordRequestTarget, ({AuthSessionScope scope, Timer timer})>{};

  static _ChordRequestTarget _target(ActivePlayAlongSource source) =>
      (trackId: source.trackId, sourceRevision: source.sourceRevision);

  bool blocks(ActivePlayAlongSource source) {
    final entry = _entries[_target(source)];
    // Scope objects are not value-equal. Both must be accepted by the same
    // current API session (owner + epoch); rotating bearer text keeps it.
    return entry != null &&
        _acceptsAuthSession(entry.scope) &&
        _acceptsAuthSession(source.authScope);
  }

  void start(ActivePlayAlongSource source, Duration duration) {
    final scope = source.authScope;
    if (!_acceptsAuthSession(scope)) return;
    final target = _target(source);
    _entries[target]?.timer.cancel();
    final timer = Timer(duration, () {
      _entries.remove(target);
      notifyListeners();
    });
    _entries[target] = (scope: scope, timer: timer);
    notifyListeners();
  }

  @override
  void dispose() {
    for (final entry in _entries.values) {
      entry.timer.cancel();
    }
    _entries.clear();
    super.dispose();
  }
}

/// One open dock + one exact admitted source. Only explicit chord actions can
/// write. Position projection lives separately and cannot enqueue I/O.
class DesktopPlayAlongVisit extends ChangeNotifier {
  DesktopPlayAlongVisit(
      this.source, this._client, this._ownsVisit, this._cooldown,
      {RetainedPlayAlong? retained}) {
    _cooldown.addListener(_cooldownChanged);
    if (retained != null) {
      lyricRead = _admitRetained(retained.lyrics);
      chordRead = _admitRetained(retained.chords);
      lyricError = retained.lyricError;
      chordReadError = retained.checkChords;
      unavailable = retained.unavailable;
    }
  }

  final ActivePlayAlongSource source;
  final PlayAlongClient _client;
  final bool Function() _ownsVisit;
  bool _retired = false;
  bool get isCurrent => !_retired && _ownsVisit() && source.isCurrent;

  PlayAlongRead? lyricRead;
  PlayAlongRead? chordRead;
  PlayAlongLyricStatus? get lyrics => lyricRead?.document.lyrics.status;
  PlayAlongChordStatus? get chords => chordRead?.document.chords.status;
  bool lyricLoading = false;
  bool lyricError = false;
  bool chordChecking = false;
  bool chordReadError = false;
  bool chordSubmitError = false;
  final DesktopChordCooldown _cooldown;
  bool get chordBusy => _cooldown.blocks(source);
  bool chordPending = false;
  bool chordSubmitting = false;
  bool _confirmingChordReceipt = false;
  bool get confirmingChordReceipt => _confirmingChordReceipt;
  bool unavailable = false;
  bool get inFlight => lyricLoading || chordChecking || chordSubmitting;
  Timer? _poll;
  int _polls = 0;

  void _cooldownChanged() {
    if (isCurrent) notifyListeners();
  }

  PlayAlongRead? _admitRetained(PlayAlongRead? read) =>
      read != null && read.source.isCurrent && source.sameLifetime(read.source)
          ? read
          : null;

  // An eligibility dip can preserve accepted data, never an in-flight reply
  // or job admission. The host can re-admit this only for the same lifetime.
  RetainedPlayAlong get retained => (
        lyrics: lyricRead,
        chords: chordRead,
        lyricError: lyricError,
        checkChords: chordReadError ||
            chordSubmitError ||
            chordSubmitting ||
            _confirmingChordReceipt ||
            chordPending ||
            chordBusy,
        unavailable: unavailable,
      );

  Future<void> resolveLyrics() async {
    if (!isCurrent || inFlight || unavailable) return;
    final initial = chordRead == null && !chordReadError;
    _poll?.cancel();
    lyricLoading = true;
    lyricError = false;
    if (initial) chordChecking = true;
    notifyListeners();
    try {
      final read =
          await _client.resolveLyrics(source, stillCurrent: () => isCurrent);
      if (!isCurrent) return;
      lyricRead = read;
      if (initial) _acceptChords(read);
    } on PlayAlongException catch (error) {
      if (!isCurrent || !_applyReadFailure(error)) return;
      lyricError = true;
      if (initial) chordReadError = true;
    } finally {
      if (isCurrent) {
        lyricLoading = false;
        if (initial) chordChecking = false;
        _schedulePoll();
        notifyListeners();
      }
    }
  }

  Future<void> checkChords() async {
    if (!isCurrent || inFlight || unavailable) return;
    _polls = 0;
    await _readChords();
  }

  Future<void> _readChords() async {
    if (!isCurrent || inFlight || unavailable) return;
    _poll?.cancel();
    chordChecking = true;
    // The check may be retired by a readiness dip. Keep the GET-only state
    // in the retained snapshot until a current read actually settles it.
    notifyListeners();
    try {
      final read = await _client.read(source, stillCurrent: () => isCurrent);
      if (!isCurrent) return;
      final oldLyrics = lyricRead;
      if (oldLyrics != null) {
        final retained = read.retainLyricsFrom(oldLyrics);
        // Keep the original cue objects/focus while the same verified revision
        // survives. When a poll retires lyrics, leave any qualified chart alone.
        final doc = read.document;
        final previous = oldLyrics.document;
        final sameRevision = doc.lyricRevision != null &&
            doc.lyricRevision == previous.lyricRevision &&
            doc.durationMs == previous.durationMs;
        if (doc.lyrics.status != PlayAlongLyricStatus.notRequested ||
            !sameRevision ||
            (previous.lyrics.status == PlayAlongLyricStatus.ready &&
                retained.document.lyrics.cues == null)) {
          lyricRead = retained;
          lyricError = false;
        }
      } else if (!lyricError || read.document.lyrics.cues != null) {
        lyricRead = read;
        lyricError = false;
      }
      _acceptChords(read);
    } on PlayAlongException catch (error) {
      if (!isCurrent || !_applyReadFailure(error)) return;
      chordReadError = true;
    } finally {
      if (isCurrent) {
        chordChecking = false;
        _schedulePoll();
        notifyListeners();
      }
    }
  }

  void _acceptChords(PlayAlongRead read) {
    chordRead = read;
    chordPending = chords == PlayAlongChordStatus.pending;
    if (chords != PlayAlongChordStatus.invalid) {
      chordReadError = false;
      chordSubmitError = false;
      _confirmingChordReceipt = false;
    }
    if (!chordPending) _polls = 0;
  }

  Future<void> requestChords() async {
    if (!isCurrent ||
        inFlight ||
        unavailable ||
        chordBusy ||
        chordPending ||
        chordReadError ||
        chordSubmitError ||
        _confirmingChordReceipt ||
        (chords != PlayAlongChordStatus.notRequested &&
            chords != PlayAlongChordStatus.failed)) {
      return;
    }
    chordSubmitting = true;
    notifyListeners();
    try {
      final receipt =
          await _client.requestChords(source, stillCurrent: () => isCurrent);
      if (!isCurrent) return;
      switch (receipt.status) {
        case ChordRequestStatus.busy:
          _cooldown.start(source, receipt.retryAfter!);
        case ChordRequestStatus.pending:
          _polls = 0;
          chordPending = true;
        default:
          // The POST acknowledges admission, never display authority. Even
          // already-ready needs a qualified GET before attaching a chart.
          _confirmingChordReceipt = true;
      }
    } on PlayAlongException catch (error) {
      if (!isCurrent || !_applyReadFailure(error)) return;
      // A lost reply may have admitted work. Check by GET, do not replay POST.
      chordSubmitError = true;
    } finally {
      if (isCurrent) {
        chordSubmitting = false;
        _schedulePoll();
        notifyListeners();
      }
    }
    if (_confirmingChordReceipt) await _readChords();
  }

  bool _applyReadFailure(PlayAlongException error) {
    switch (error.failure) {
      case PlayAlongFailure.retired:
        return false;
      case PlayAlongFailure.sourceChanged:
      case PlayAlongFailure.unavailable:
      case PlayAlongFailure.disabled:
        lyricRead = null;
        chordRead = null;
        chordPending = false;
        unavailable = true;
        _poll?.cancel();
        return false;
      case PlayAlongFailure.invalidResponse:
      case PlayAlongFailure.service:
        return true;
    }
  }

  void _schedulePoll() {
    _poll?.cancel();
    if (!isCurrent || !chordPending || chordReadError || inFlight) return;
    if (_polls >= 45) {
      chordReadError = true;
      return;
    }
    _poll = Timer(const Duration(seconds: 2), () {
      if (!isCurrent) return;
      _polls++;
      unawaited(_readChords());
    });
  }

  @override
  void dispose() {
    _retired = true;
    _poll?.cancel();
    _cooldown.removeListener(_cooldownChanged);
    super.dispose();
  }
}
