import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// Master transport for the mix proof. This is the only source of global
/// playback position; voices never feed their own player positions back into it.
abstract class TimelineClock {
  Stream<int> get positionMsStream;
  Stream<int> get voiceSyncPositionMsStream;
  int get positionMs;

  int get durationMs;
  set durationMs(int value);

  bool get isPlaying;
  Stream<bool> get isPlayingStream;

  double get rate;
  bool get isScrubbing;

  bool get isBufferingHeld;
  Stream<bool> get isBufferingHeldStream;

  void holdForBuffering();
  void releaseHold({bool syncVoices = true});

  Stream<void> get completedStream;
  Stream<int> get scrubCommittedStream;

  Future<void> play();
  Future<void> pause();

  void beginScrub();
  void updateScrub(int globalMs);
  Future<void> endScrub(int globalMs);
  Future<void> seek(int globalMs);

  Future<void> dispose();
}

/// Frame-authoritative projection of the existing engine's native consumer.
/// The timer publishes snapshots only: it never advances time or schedules audio.
class NativeTimelineClock implements TimelineClock {
  NativeTimelineClock(
      {required int Function() readFrames,
      required void Function() startDevice,
      required void Function() pauseDevice,
      required Future<void> Function(int) seekTransport,
      Duration uiTickInterval = const Duration(milliseconds: 100)})
      : _readFrames = readFrames,
        _startDevice = startDevice,
        _pauseDevice = pauseDevice,
        _seekTransport = seekTransport {
    _timer = Timer.periodic(uiTickInterval, (_) => publish());
  }
  final int Function() _readFrames;
  final void Function() _startDevice, _pauseDevice;
  final Future<void> Function(int) _seekTransport;
  final _positions = StreamController<int>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _completed = StreamController<void>.broadcast();
  final _scrubbed = StreamController<int>.broadcast();
  final _buffering = StreamController<bool>.broadcast();
  late final Timer _timer;
  int _duration = 0, _anchorFrame = 0, _anchorMs = 0, _pausedMs = 0;
  bool _running = false,
      _scrubbing = false,
      _resumeScrub = false,
      _done = false;
  int get frameOffset => _anchorFrame - _anchorMs * 48;
  void reanchor(int globalMs) {
    _anchorFrame = _readFrames();
    _anchorMs = _pausedMs = _clamp(globalMs);
    _done = false;
    publish();
  }

  int _clamp(int value) =>
      _duration > 0 ? value.clamp(0, _duration) : math.max(0, value);
  @override
  int get positionMs => _running && !_scrubbing
      ? _clamp(_anchorMs + (_readFrames() - _anchorFrame) ~/ 48)
      : _pausedMs;
  @override
  int get durationMs => _duration;
  @override
  set durationMs(int value) {
    _duration = math.max(0, value);
  }

  @override
  bool get isPlaying => _running;
  @override
  bool get isScrubbing => _scrubbing;
  @override
  double get rate => 1;
  @override
  bool get isBufferingHeld => false;
  @override
  Stream<int> get positionMsStream => _positions.stream;
  @override
  Stream<int> get voiceSyncPositionMsStream => const Stream.empty();
  @override
  Stream<bool> get isPlayingStream => _playing.stream;
  @override
  Stream<bool> get isBufferingHeldStream => _buffering.stream;
  @override
  Stream<void> get completedStream => _completed.stream;
  @override
  Stream<int> get scrubCommittedStream => _scrubbed.stream;
  @override
  void holdForBuffering() =>
      throw UnsupportedError('Native gaps do not pause healthy clips.');
  @override
  void releaseHold({bool syncVoices = true}) {}
  @override
  Future<void> play() async {
    if (_running) return;
    _startDevice();
    _running = true;
    _playing.add(true);
    publish();
  }

  @override
  Future<void> pause() async {
    if (!_running) return;
    // Gate/drain first; then capture the exact last completed native frame.
    try {
      _pauseDevice();
    } finally {
      _pausedMs = positionMs;
      _running = false;
      _playing.add(false);
      publish();
    }
  }

  @override
  void beginScrub() {
    _resumeScrub = _running;
    if (_running) {
      _pauseDevice();
      _pausedMs = positionMs;
      _running = false;
      _playing.add(false);
    }
    _scrubbing = true;
  }

  @override
  void updateScrub(int globalMs) {
    _pausedMs = _clamp(globalMs);
    publish();
  }

  @override
  Future<void> endScrub(int globalMs) async {
    final resume = _resumeScrub;
    _scrubbing = false;
    _resumeScrub = false;
    await seek(globalMs);
    _scrubbed.add(positionMs);
    if (resume) await play();
  }

  @override
  Future<void> seek(int globalMs) => _seekTransport(_clamp(globalMs));
  void publish() {
    if (_positions.isClosed) return;
    final position = positionMs;
    _positions.add(position);
    if (_running && _duration > 0 && position >= _duration && !_done) {
      _done = true;
      unawaited(pause());
      _completed.add(null);
    }
  }

  @override
  Future<void> dispose() async {
    _timer.cancel();
    await _positions.close();
    await _playing.close();
    await _completed.close();
    await _scrubbed.close();
    await _buffering.close();
  }
}

class DefaultTimelineClock implements TimelineClock {
  DefaultTimelineClock({
    DateTime Function() now = DateTime.now,
    Duration uiTickInterval = const Duration(milliseconds: 150),
    Duration bufferingHoldTimeout = const Duration(seconds: 15),
  })  : _now = now,
        _uiTickInterval = uiTickInterval,
        _bufferingHoldTimeout = bufferingHoldTimeout,
        _anchorTime = now();

  final DateTime Function() _now;
  final Duration _uiTickInterval;
  final Duration _bufferingHoldTimeout;

  final _positionController = StreamController<int>.broadcast();
  final _voiceSyncPositionController = StreamController<int>.broadcast();
  final _isPlayingController = StreamController<bool>.broadcast();
  final _isBufferingHeldController = StreamController<bool>.broadcast();
  final _completedController = StreamController<void>.broadcast();
  final _scrubCommittedController = StreamController<int>.broadcast();
  final _playbackAdvances =
      StreamController<({int fromMs, int toMs})>.broadcast(sync: true);

  Timer? _tickTimer;
  Timer? _holdTimeoutTimer;
  int _positionMs = 0;
  int _durationMs = 0;
  bool _isPlaying = false;
  bool _isScrubbing = false;
  bool _isBufferingHeld = false;
  bool _completedEmitted = false;
  DateTime _anchorTime;

  // A position alone cannot distinguish seek-out/seek-back while I/O yields.
  int _seekRevision = 0;
  int get seekRevision => _seekRevision;

  @override
  Stream<int> get positionMsStream => _positionController.stream;

  @override
  Stream<int> get voiceSyncPositionMsStream =>
      _voiceSyncPositionController.stream;

  /// Actual forward playback ticks, never cursor placement or a scrub update.
  /// Synchronous so the Queue can bind the interval to the installed model.
  Stream<({int fromMs, int toMs})> get playbackAdvances =>
      _playbackAdvances.stream;

  @override
  int get positionMs {
    if (!_isPlaying || _isScrubbing || _isBufferingHeld) return _positionMs;
    return _calculatedPositionMs();
  }

  @override
  int get durationMs => _durationMs;

  @override
  set durationMs(int value) {
    _durationMs = math.max(0, value);
    _positionMs = _clampPosition(_positionMs);
    _resetAnchor();
    _publishPosition();
  }

  @override
  bool get isPlaying => _isPlaying;

  @override
  Stream<bool> get isPlayingStream => _isPlayingController.stream;

  @override
  double get rate => 1.0;

  @override
  bool get isScrubbing => _isScrubbing;

  @override
  bool get isBufferingHeld => _isBufferingHeld;

  @override
  Stream<bool> get isBufferingHeldStream => _isBufferingHeldController.stream;

  @override
  Stream<void> get completedStream => _completedController.stream;

  @override
  Stream<int> get scrubCommittedStream => _scrubCommittedController.stream;

  @override
  Future<void> play() async {
    if (_isPlaying) return;
    _completedEmitted = false;
    _isPlaying = true;
    _resetAnchor();
    _ensureTicker();
    _isPlayingController.add(_isPlaying);
    _publishPosition();
  }

  @override
  Future<void> pause() async {
    if (!_isPlaying) return;
    _commitPosition();
    _isPlaying = false;
    _isPlayingController.add(_isPlaying);
    _publishPosition();
  }

  @override
  void beginScrub() {
    _seekRevision++;
    _commitPosition();
    _isScrubbing = true;
  }

  @override
  void updateScrub(int globalMs) {
    _positionMs = _clampPosition(globalMs);
    _completedEmitted = false;
    _resetAnchor();
    _publishPosition(syncVoices: false);
  }

  @override
  Future<void> endScrub(int globalMs) async {
    _seekRevision++;
    updateScrub(globalMs);
    _isScrubbing = false;
    _resetAnchor();
    _scrubCommittedController.add(_positionMs);
  }

  @override
  Future<void> seek(int globalMs) async {
    beginScrub();
    await endScrub(globalMs);
  }

  @override
  void holdForBuffering() {
    if (_isBufferingHeld) return;
    _commitPosition();
    _isBufferingHeld = true;
    _isBufferingHeldController.add(true);
    _holdTimeoutTimer?.cancel();
    _holdTimeoutTimer = Timer(_bufferingHoldTimeout, () {
      if (_isBufferingHeld) {
        _publishPosition();
      }
    });
  }

  @override
  void releaseHold({bool syncVoices = true}) {
    if (!_isBufferingHeld) return;
    _isBufferingHeld = false;
    _holdTimeoutTimer?.cancel();
    _holdTimeoutTimer = null;
    _resetAnchor();
    _isBufferingHeldController.add(false);
    _publishPosition(syncVoices: syncVoices);
  }

  @visibleForTesting
  void tickForTest() => _onTick();

  @override
  Future<void> dispose() async {
    _tickTimer?.cancel();
    _holdTimeoutTimer?.cancel();
    await _positionController.close();
    await _voiceSyncPositionController.close();
    await _isPlayingController.close();
    await _isBufferingHeldController.close();
    await _completedController.close();
    await _scrubCommittedController.close();
    await _playbackAdvances.close();
  }

  void _ensureTicker() {
    _tickTimer ??= Timer.periodic(_uiTickInterval, (_) => _onTick());
  }

  void _onTick() {
    if (!_isPlaying || _isScrubbing || _isBufferingHeld) return;
    final previous = _positionMs;
    _commitPosition();
    if (_positionMs > previous && _playbackAdvances.hasListener) {
      _playbackAdvances.add((fromMs: previous, toMs: _positionMs));
    }
    _publishPosition();
    if (_durationMs > 0 && _positionMs >= _durationMs && !_completedEmitted) {
      _completedEmitted = true;
      _isPlaying = false;
      _isPlayingController.add(false);
      _completedController.add(null);
    }
  }

  void _commitPosition() {
    if (_isPlaying && !_isScrubbing && !_isBufferingHeld) {
      _positionMs = _calculatedPositionMs();
    }
    _resetAnchor();
  }

  int _calculatedPositionMs() {
    final elapsed = _now().difference(_anchorTime).inMilliseconds;
    return _clampPosition(_positionMs + elapsed);
  }

  int _clampPosition(int value) {
    if (_durationMs <= 0) return math.max(0, value);
    return value.clamp(0, _durationMs);
  }

  void _resetAnchor() {
    _anchorTime = _now();
  }

  void _publishPosition({bool syncVoices = true}) {
    if (!_positionController.isClosed) {
      _positionController.add(positionMs);
    }
    if (syncVoices && !_voiceSyncPositionController.isClosed) {
      _voiceSyncPositionController.add(positionMs);
    }
  }
}
