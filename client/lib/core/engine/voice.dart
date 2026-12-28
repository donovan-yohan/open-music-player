import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

import '../api/catalog_api.dart' show CatalogAudio;
import 'web_playback_clock_stub.dart'
    if (dart.library.js_interop) 'web_playback_clock.dart';

/// Injection seam so VoicePool never constructs real audio in tests.
typedef VoiceFactory = Voice Function();

enum VoiceEventKind { ready, buffering, stalled, completed, error, started }

class VoiceCapacityException implements Exception {
  const VoiceCapacityException(this.message);

  final String message;

  @override
  String toString() => 'VoiceCapacityException: $message';
}

class VoiceEvent {
  final VoiceEventKind kind;
  final Object? error;

  const VoiceEvent(this.kind, {this.error});
}

/// One deck in the mix proof: exactly one just_audio AudioPlayer.
abstract class Voice {
  String get debugId;

  bool get isLoaded;
  bool get isReady;
  bool get isPlaying;

  Stream<VoiceEvent> get events;

  Future<void> load(Uri source, {int initialLocalPositionMs = 0});
  Future<void> seekLocal(int localPositionMs);
  Future<void> setVolume(double linearGain);
  Future<void> setSpeed(double rate);
  Future<bool> setPitch(double factor);
  Future<void> play();
  Future<void> pause();
  Future<void> release();
  Future<void> dispose();

  int? get currentLocalPositionMs;

  /// The length of the audio this voice actually holds, once the backend knows
  /// it, or null while it does not.
  ///
  /// The deck's own duration comes from the queue payload, which omits it for
  /// an item with no source row (#425). The voice is the second, independent
  /// authority: it has the file open, so it can answer even when the API
  /// could not. Nullable rather than 0 on purpose - "not known yet" and "zero
  /// long" are different facts, and a deck that treats the first as the second
  /// clamps every position it will ever hold onto 0.
  int? get currentDurationMs;

  int? driftMs(int expectedLocalPositionMs);
  Future<void> resync(int expectedLocalPositionMs);
}

/// just_audio exposes byte ranges through its existing loopback transport on
/// desktop and a revocable object on web. The handler outlives an assignment
/// on some platforms, so detach it instead of retaining a song in the proxy.
// The app pins just_audio and exercises this range API end to end.
// ignore: experimental_member_use
final class CatalogStreamSource extends StreamAudioSource {
  CatalogStreamSource(this._audio);
  CatalogAudio? _audio;
  AudioSource get playable {
    final url = _audio!.decoderObjectUrl;
    return url == null ? this : AudioSource.uri(url);
  }

  void detach() => _audio = null;
  @override
  // ignore: experimental_member_use
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final audio = _audio;
    if (audio == null || !audio.available) throw StateError('Retired stream');
    final first = start ?? 0;
    final last = math.min(end ?? audio.length, audio.length);
    if (first < 0 || last <= first) throw RangeError('Invalid audio range');
    // ignore: experimental_member_use
    return StreamAudioResponse(
        sourceLength: audio.length,
        contentLength: last - first,
        offset: first,
        stream: audio.range(first, last),
        contentType: 'audio/mpeg');
  }
}

class JustAudioVoice implements Voice {
  JustAudioVoice({required this.debugId, AudioPlayer? player})
      : _player = player ??
            AudioPlayer(
              handleInterruptions: false,
              audioLoadConfiguration: const AudioLoadConfiguration(
                androidLoadControl: AndroidLoadControl(
                  minBufferDuration: Duration(seconds: 20),
                  maxBufferDuration: Duration(seconds: 60),
                  bufferForPlaybackDuration: Duration(seconds: 2),
                  bufferForPlaybackAfterRebufferDuration: Duration(seconds: 4),
                  prioritizeTimeOverSizeThresholds: true,
                ),
                darwinLoadControl: DarwinLoadControl(
                  automaticallyWaitsToMinimizeStalling: true,
                  preferredForwardBufferDuration: Duration(seconds: 20),
                ),
              ),
            ) {
    _observesPlaybackClock = _player.enableSoundqPlaybackClock();
    _stateSubscription = _player.playerStateStream.listen(
      (state) {
        if (!state.playing && !_player.playing) _retireStartObservation();
        switch (state.processingState) {
          case ProcessingState.idle:
            _isReady = false;
            break;
          case ProcessingState.loading:
          case ProcessingState.buffering:
            _isReady = false;
            _events.add(const VoiceEvent(VoiceEventKind.buffering));
            break;
          case ProcessingState.ready:
            _isReady = true;
            _events.add(const VoiceEvent(VoiceEventKind.ready));
            break;
          case ProcessingState.completed:
            if (_player.processingState != ProcessingState.completed) break;
            _retireStartObservation();
            _events.add(const VoiceEvent(VoiceEventKind.completed));
            break;
        }
      },
      onError: (Object error) {
        _retireStartObservation();
        _events.add(VoiceEvent(VoiceEventKind.error, error: error));
      },
    );
  }

  final AudioPlayer _player;
  CatalogStreamSource? _catalogSource;
  late final StreamSubscription<PlayerState> _stateSubscription;
  late final bool _observesPlaybackClock;
  Timer? _startPoll;
  _StartClockReads _startReads = _StartClockReads();
  int _startEpoch = 0;
  bool _observedStart = false;
  Object? _positionCommand;
  int? Function()? _webClock;

  /// Null means no source clock is bound to this decoder.
  bool? get observedPlaybackStart =>
      _observesPlaybackClock || _webClock != null ? _observedStart : null;

  /// Retire an old arrangement demand without perturbing a surviving renderer.
  /// Only a settled, still-owned demand may ask to sample it again.
  void resetPlaybackStartObservation({bool resample = false}) {
    final epoch = _retireStartObservation();
    if (resample) _observeStart(epoch);
  }

  int _retireStartObservation() {
    _startPoll?.cancel();
    _startPoll = null;
    _startReads.onCapacity = null;
    _observedStart = false;
    return ++_startEpoch;
  }

  void _observeStart(int epoch) {
    final webClock = _webClock;
    if ((!_observesPlaybackClock && webClock == null) ||
        !_isLoaded ||
        _positionCommand != null) {
      return;
    }
    const pollMs = 40;
    var retryMs = pollMs;
    int? previous;
    bool current() => epoch == _startEpoch && _player.playing;

    Future<void> sample() async {
      if (!current()) return;
      if (!_startReads.hasCapacity) {
        _startReads.onCapacity = () {
          _startPoll = Timer(Duration(milliseconds: retryMs), sample);
        };
        return;
      }
      final read = _startReads.track(webClock == null
          ? _player.readSoundqPlaybackClock()
          : Future.value(webClock()));
      int? cursor;
      try {
        cursor = await read.timeout(const Duration(seconds: 1));
        retryMs = pollMs;
      } on MissingPluginException {
        // The bundled producer is required; never substitute Play intent.
        return;
      } on PlatformException {
        // A replied error is not progress, but the clock may still be running.
        retryMs = math.min(retryMs * 2, 640);
      } on TimeoutException {
        // Unknown, not progress. The raw reply still owns its slot.
      }
      if (!current()) return;
      final last = previous;
      if (cursor != null && last != null && cursor > last) {
        _observedStart = true;
        _events.add(const VoiceEvent(VoiceEventKind.started));
        return;
      }
      previous = cursor;
      _startPoll = Timer(Duration(milliseconds: retryMs), sample);
    }

    unawaited(sample());
  }

  /// Explicit fixture-only observation of this voice's existing native player.
  /// The package method enforces profile/compile/capability/source fences.
  Future<Map<String, dynamic>> soundqNativeReadback({
    required String capability,
  }) =>
      // ignore: experimental_member_use
      _player.soundqNativeReadback(capability: capability);

  final _events = StreamController<VoiceEvent>.broadcast();
  bool _isLoaded = false;
  bool _isReady = false;

  @override
  final String debugId;

  @override
  bool get isLoaded => _isLoaded;

  @override
  bool get isReady => _isReady;

  @override
  bool get isPlaying => _player.playing;

  @override
  Stream<VoiceEvent> get events => _events.stream;

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) =>
      _load(AudioSource.uri(source), initialLocalPositionMs);

  Future<void> loadCatalog(CatalogAudio audio,
          {required int initialLocalPositionMs}) =>
      _load(CatalogStreamSource(audio), initialLocalPositionMs);

  Future<void> _load(AudioSource source, int initialLocalPositionMs) async {
    _catalogSource?.detach();
    _catalogSource = source is CatalogStreamSource ? source : null;
    _retireStartObservation();
    final command = _positionCommand = Object();
    _isReady = false;
    _events.add(const VoiceEvent(VoiceEventKind.buffering));
    try {
      _webClock = null;
      final webClock = await loadWithWebClock(
          _player,
          () => _player.setAudioSource(
                source is CatalogStreamSource ? source.playable : source,
                initialPosition: Duration(
                  milliseconds: math.max(0, initialLocalPositionMs),
                ),
              ));
      if (!identical(command, _positionCommand)) return;
      _webClock = webClock;
      _isLoaded = true;
      _isReady = true;
      _events.add(const VoiceEvent(VoiceEventKind.ready));
    } catch (error) {
      if (identical(command, _positionCommand)) {
        _isLoaded = false;
        _isReady = false;
        _events.add(VoiceEvent(VoiceEventKind.error, error: error));
      }
      rethrow;
    } finally {
      if (identical(command, _positionCommand)) {
        _positionCommand = null;
        _observeStart(_startEpoch);
      }
    }
  }

  @override
  Future<void> seekLocal(int localPositionMs) async {
    _retireStartObservation();
    final command = _positionCommand = Object();
    try {
      await _player.seek(Duration(milliseconds: math.max(0, localPositionMs)));
    } catch (_) {
      if (identical(command, _positionCommand)) _positionCommand = null;
      rethrow;
    }
    if (identical(command, _positionCommand)) {
      _positionCommand = null;
      _observeStart(_startEpoch);
    }
  }

  @override
  Future<void> setVolume(double linearGain) =>
      _player.setVolume(linearGain.clamp(0.0, 1.0));

  @override
  Future<void> setSpeed(double rate) => _player.setSpeed(rate.clamp(0.5, 2.0));

  @override
  Future<bool> setPitch(double factor) async {
    try {
      await _player.setPitch(factor.clamp(0.5, 2.0));
      return true;
    } catch (_) {
      // Some just_audio backends do not implement pitch shifting. Keep
      // playback alive there; Android supports this path for dogfood builds.
      return false;
    }
  }

  @override
  Future<void> play() {
    final epoch = _retireStartObservation();
    final lifetime = _player.play();
    _observeStart(epoch);
    return lifetime;
  }

  @override
  Future<void> pause() {
    _retireStartObservation();
    return _player.pause();
  }

  @override
  Future<void> release() async {
    _retireStartObservation();
    _positionCommand = null;
    _webClock = null;
    final temporary = _catalogSource;
    temporary?.detach();
    await _player.stop();
    if (temporary != null && identical(temporary, _catalogSource)) {
      await _player.clearAudioSources();
      _catalogSource = null;
    }
    _startReads = _StartClockReads();
    _isLoaded = false;
    _isReady = false;
  }

  @override
  Future<void> dispose() async {
    _retireStartObservation();
    _positionCommand = null;
    _catalogSource?.detach();
    await _stateSubscription.cancel();
    await _events.close();
    await _player.dispose();
  }

  @override
  int? get currentLocalPositionMs => _player.position.inMilliseconds;

  // `AudioPlayer.duration` is populated by `setAudioSource` before it completes
  // and stays null for a source whose length the backend cannot determine, so
  // this is exactly the "known or not" the interface asks for.
  @override
  int? get currentDurationMs => _player.duration?.inMilliseconds;

  @override
  int? driftMs(int expectedLocalPositionMs) {
    final current = currentLocalPositionMs;
    if (current == null) return null;
    return current - expectedLocalPositionMs;
  }

  @override
  Future<void> resync(int expectedLocalPositionMs) =>
      seekLocal(expectedLocalPositionMs);
}

/// Capacity belongs to the native player, not the Play/Seek observation epoch.
/// A spare slot permits recovery from one lost reply. If both are lost, wait
/// for real settlement or Stop; a Dart deadline cannot cancel a channel call.
class _StartClockReads {
  int _pending = 0;
  void Function()? onCapacity;
  bool get hasCapacity => _pending < 2;

  Future<int?> track(Future<int?> read) async {
    _pending++;
    try {
      return await read;
    } finally {
      _pending--;
      final wake = onCapacity;
      onCapacity = null;
      wake?.call();
    }
  }
}
