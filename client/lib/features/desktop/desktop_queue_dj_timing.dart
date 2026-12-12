import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/api/api_client.dart';
import '../../core/engine/macos_signed_queue_transport.dart';
import '../../core/engine/tempo_automation.dart';
import '../../core/storage/secure_storage.dart';
import 'desktop_queue_dj_beats.dart';
import 'desktop_queue_dj_visit.dart';

typedef DeckStemObservations = ({
  DeckStemObservation? a,
  DeckStemObservation? b
});

/// Non-blocking, assignment-scoped source metadata: beat grids and aggregate
/// stem measurements. This owns no audio, playback commands or track cache.
class DesktopQueueDjTiming extends StatefulWidget {
  const DesktopQueueDjTiming({
    super.key,
    required this.visit,
    required this.child,
  });

  final DesktopQueueDjVisit visit;
  final Widget child;

  @override
  State<DesktopQueueDjTiming> createState() => _DesktopQueueDjTimingState();
}

class _DesktopQueueDjTimingState extends State<DesktopQueueDjTiming>
    with WidgetsBindingObserver {
  static final _budgets = Expando<_TimingBudget>();
  final _publication = ValueNotifier(const DesktopDjBeatGrids());
  final _stems = ValueNotifier<DeckStemObservations>((a: null, b: null));
  // The current admission is also the one-shot receipt, even for a refusal.
  // Retirement discards that receipt; a returning source can be read anew.
  final _admitted = <DesktopDjSlot, _TimingRead>{};
  late _TimingBudget _budget;
  ApiClient? _api;
  ModalRoute<dynamic>? _route;
  DesktopDjBeatGrids? _fixtures;
  bool _scheduled = false, _disposed = false;

  bool get _onRoute =>
      !_disposed &&
      _route?.isCurrent == true &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  bool _current(DesktopDjSlot slot, _TimingRead read) {
    if (!_onRoute ||
        !identical(_admitted[slot], read) ||
        !identical(widget.visit, read.visit) ||
        !identical(_api, read.api) ||
        !read.api.acceptsAuthSession(read.auth)) {
      return false;
    }
    final live = read.visit.waveformSource(slot);
    return live?.key == read.source.key && live?.extent == read.source.extent;
  }

  void _retire(DesktopDjSlot slot) {
    final read = _admitted.remove(slot);
    read?.cancel.cancel();
  }

  void _retireAll() {
    for (final slot in DesktopDjSlot.values) {
      _retire(slot);
    }
  }

  void _observe() {
    // Undo admission immediately, even if the route/account returns before
    // the next frame. Publish in a post-frame turn, not during provider build.
    if (!_onRoute) {
      _retireAll();
    } else {
      for (final slot in DesktopDjSlot.values) {
        final read = _admitted[slot];
        if (read != null && !_current(slot, read)) _retire(slot);
      }
    }
    _schedule();
  }

  void _schedule() {
    if (_scheduled || _disposed) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (_disposed) return;
      final a = _reconcile(DesktopDjSlot.a), b = _reconcile(DesktopDjSlot.b);
      DeckStemObservation? observation(DesktopDjSlot slot) {
        final read = _admitted[slot];
        return read != null && _current(slot, read) ? read.observation : null;
      }

      _stems.value =
          (a: observation(DesktopDjSlot.a), b: observation(DesktopDjSlot.b));
      final old = _publication.value;
      if (a != old.a || b != old.b) {
        _publication.value = DesktopDjBeatGrids(
            a: a,
            b: b,
            commandForSlot: (slot) =>
                _command(slot, slot == DesktopDjSlot.a ? a : b));
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  SignedQueueLoopGrid? _command(DesktopDjSlot slot, DesktopDjBeatGrid? grid) {
    final read = _admitted[slot];
    if (read == null ||
        read.source.timingSource == null ||
        grid == null ||
        !identical(read.grid, grid) ||
        !_current(slot, read)) {
      return null;
    }
    return (
      key: grid.key,
      rangeAt: grid.loopAt,
      current: () => _current(slot, read) && identical(read.grid, grid)
    );
  }

  DesktopDjBeatGrid? _reconcile(DesktopDjSlot slot) {
    final read = _admitted[slot];
    if (read != null) {
      if (_current(slot, read)) {
        if (read.refreshStems && _budget.acquire(slot)) {
          read.refreshStems = false;
          unawaited(_fetch(slot, read, _budget, stemsOnly: true));
        }
        return read.grid;
      }
      _retire(slot);
    }
    if (!_onRoute) return null;
    final source = widget.visit.waveformSource(slot);
    if (source == null) return null;
    // The existing raster-only grid fallback has no bearing on discovery.
    final fixture =
        source.timingSource == null ? _fixtures?.forSlot(slot) : null;
    final grid =
        fixture?.matches(source.key, source.extent) == true ? fixture : null;
    final api = _api;
    if (api == null ||
        source.timingSource == null && !source.supportsStemDiscovery) {
      return grid;
    }
    final auth = api.captureAuthSession();
    if (!api.acceptsAuthSession(auth) || !_budget.acquire(slot)) return null;
    final next = _admitted[slot] = _TimingRead(widget.visit, source, api, auth)
      ..grid = grid;
    unawaited(_fetch(slot, next, _budget));
    return grid;
  }

  Future<void> _fetch(
      DesktopDjSlot slot, _TimingRead read, _TimingBudget budget,
      {bool stemsOnly = false}) async {
    try {
      await Future.wait([
        if (!stemsOnly && read.source.timingSource != null)
          _fetchGrid(slot, read),
        if (read.source.supportsStemDiscovery)
          _fetchStemObservation(slot, read),
      ]);
    } finally {
      budget.release(slot);
    }
  }

  Future<void> _fetchStemObservation(
      DesktopDjSlot slot, _TimingRead read) async {
    bool current() => _current(slot, read);
    try {
      final evidence = await read.source
          .discoverStemPublication(read.api, read.auth, read.cancel, current);
      if (evidence != null && current()) {
        late final DeckStemObservation observation;
        bool ownsObservation() =>
            current() && identical(read.observation, observation);
        observation =
            DeckStemObservation(() => ownsObservation() ? evidence : null, () {
          if (!ownsObservation()) return;
          read.observation = null;
          read.refreshStems = true;
          _schedule(); // Metadata only. A fresh gesture must request members.
        });
        read.observation = observation;
        _schedule();
      }
    } on Exception {
      // Optional evidence: no read error can interrupt the original.
    } on StateError {
      // Pin or assignment retired during the hash pass.
    }
  }

  Future<void> _fetchGrid(DesktopDjSlot slot, _TimingRead read) async {
    try {
      final proof = read.source.timingSource!;
      final response = await read.api.sessionRequest<Object?>(
        read.auth,
        '/tracks/${proof.trackId}/analysis',
        method: 'GET',
        cancelToken: read.cancel,
        stillCurrent: () => _current(slot, read),
        retryAuthentication: false,
        followRedirects: false,
      );
      if (response.statusCode == 200 && _current(slot, read)) {
        read.grid = _qualifiedGrid(response.data, read.source, proof);
        _schedule();
      }
    } on DioException {
      // Optional presentation. Refusals settle once; no refresh/timing poll.
    }
  }

  @override
  void initState() {
    super.initState();
    widget.visit.addListener(_observe);
    _bindBudget();
    WidgetsBinding.instance.addObserver(this);
  }

  void _bindBudget() {
    _budget = _budgets[widget.visit.playback] ??= _TimingBudget();
    _budget.addListener(_schedule);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    final api = context.watch<ApiClient?>();
    _fixtures = context.watch<DesktopDjBeatGrids?>();
    if (!identical(_route, route)) _retireAll();
    _route = route;
    if (!identical(_api, api)) {
      _retireAll();
      _api?.authSessionChanges.removeListener(_observe);
      _api = api;
      api?.authSessionChanges.addListener(_observe);
    }
    _observe();
  }

  @override
  void didUpdateWidget(covariant DesktopQueueDjTiming oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.visit, widget.visit)) {
      _retireAll();
      oldWidget.visit.removeListener(_observe);
      widget.visit.addListener(_observe);
      _budget.removeListener(_schedule);
      _bindBudget();
      _observe();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _observe();

  @override
  void dispose() {
    _disposed = true;
    _retireAll();
    widget.visit.removeListener(_observe);
    _budget.removeListener(_schedule);
    _api?.authSessionChanges.removeListener(_observe);
    WidgetsBinding.instance.removeObserver(this);
    _publication.dispose();
    _stems.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      ValueListenableProvider<DesktopDjBeatGrids>.value(
        value: _publication,
        child: ValueListenableProvider<DeckStemObservations>.value(
            value: _stems, child: widget.child),
      );
}

/// One current read and room for a replacement while a cancelled adapter
/// owes settlement. Capacity follows playback across widget remount, and no
/// deferred request owns anything until reconciliation sees the live source.
final class _TimingBudget extends ChangeNotifier {
  final _pending = <DesktopDjSlot, int>{};

  bool acquire(DesktopDjSlot slot) {
    final count = _pending[slot] ?? 0;
    if (count >= 2) return false;
    _pending[slot] = count + 1;
    return true;
  }

  void release(DesktopDjSlot slot) {
    _pending[slot] = _pending[slot]! - 1;
    notifyListeners();
  }
}

final class _TimingRead {
  _TimingRead(this.visit, this.source, this.api, this.auth);
  final DesktopQueueDjVisit visit;
  final DesktopDjSourceSnapshot source;
  final ApiClient api;
  final AuthSessionScope auth;
  final cancel = CancelToken();
  bool refreshStems = false;
  DesktopDjBeatGrid? grid;
  DeckStemObservation? observation;
}

const _observedModel =
    'beat-this-final0-v1.1.0-audio2frames-postprocessor-dynamic-meter-posterior-v3';
const _maximumMarkers = 32768;

/// Only wire contract boundary. Neither effective_timing nor overrides (nor a
/// compact Queue summary) can borrow this receipt to grant live beat phase.
DesktopDjBeatGrid? _qualifiedGrid(
    Object? json, DesktopDjSourceSnapshot source, DesktopDjTimingSource proof) {
  if (json is! Map ||
      json['track_id'] is! int ||
      json['track_id'] != proof.trackId ||
      json['schema_version'] is! int ||
      json['schema_version'] != 1 ||
      json['status'] != 'analyzed') {
    return null;
  }
  final provenance = json['provenance'];
  if (provenance is! Map || provenance['analyzer'] != 'omp-mir-analyzer') {
    return null;
  }
  final receipt = provenance['source_timing_receipt'];
  final versions = provenance['model_versions'];
  final extent = source.extent;
  if (receipt is! Map ||
      receipt['version'] is! int ||
      receipt['version'] != 1 ||
      receipt['source_time_origin_frame'] is! int ||
      receipt['source_time_origin_frame'] != 0 ||
      receipt['source_sha256'] != proof.sha256 ||
      receipt['encoded_bytes'] is! int ||
      receipt['encoded_bytes'] != proof.encodedBytes ||
      receipt['source_rate_hz'] is! int ||
      receipt['source_rate_hz'] != extent.rateHz ||
      receipt['source_frames'] is! int ||
      receipt['source_frames'] != extent.frames ||
      versions is! Map ||
      versions['tempo'] != _observedModel) {
    return null;
  }

  final summary = json['summary'];
  if (summary is! Map) return null;
  final wireGrid = summary['beat_grid'];
  if (wireGrid is! Map || wireGrid['provenance'] != _observedModel) return null;
  final confidence = wireGrid['confidence'];
  final markers = wireGrid['beats_ms'];
  if (!_acceptedConfidence(confidence, reliableBpmConfidenceFloor) ||
      markers is! List ||
      markers.length < minReliableBeatGridMarkers ||
      markers.length > _maximumMarkers) {
    return null;
  }
  final beatMs = <int>[], frames = <int>[];
  final maxMs = extent.frames * 1000 ~/ extent.rateHz;
  for (final ms in markers) {
    if (ms is! int || ms < 0 || ms > maxMs) return null;
    // Nearest source frame, once from the original integer milliseconds.
    final frame = (ms * extent.rateHz + 500) ~/ 1000;
    if (frame >= extent.frames || (frames.isNotEmpty && frame <= frames.last)) {
      return null;
    }
    beatMs.add(ms);
    frames.add(frame);
  }
  if (!ClipTempoMetadata(
    beatsMs: beatMs,
    bpmConfidence: (confidence as num).toDouble(),
    beatGridProvenance: _observedModel,
  ).hasReliableBeatGrid) {
    return null;
  }

  final phase = versions['downbeat'] == _observedModel
      ? _qualifiedBar(summary, beatMs)
      : null;
  final observedEnd = phase?.observedEnd;
  return DesktopDjBeatGrid.fromQualifiedSource(
    key: source.key,
    extent: extent,
    beatFrames: frames,
    meter: phase != null && observedEnd == null
        ? (beatsPerBar: 4, beatUnit: 4)
        : null,
    barAnchorFrame: phase == null ? null : frames[phase.index],
    cycleOriginFrame: phase?.cycle == true ? frames[phase!.index] : null,
    observedEndFrame: observedEnd == null ? null : frames[observedEnd],
  );
}

bool _acceptedConfidence(Object? value, double floor) =>
    value is num && value.isFinite && value >= floor && value <= 1;

({int index, bool cycle, int? observedEnd})? _qualifiedBar(
    Map summary, List<int> beats) {
  final meter = summary['meter'];
  final phase = summary['downbeat_phase'];
  final downbeats = summary['downbeats'];
  if (meter is! Map ||
      meter['provenance'] != _observedModel ||
      phase is! Map ||
      phase['provenance'] != _observedModel ||
      downbeats is! Map ||
      downbeats['provenance'] != _observedModel ||
      !_acceptedConfidence(
          downbeats['confidence'], reliableDownbeatConfidenceFloor)) {
    return null;
  }
  final ordinal = phase['index'];
  final markers = downbeats['positions_ms'];
  if (markers is! List ||
      markers.length < 2 ||
      markers.length > _maximumMarkers) {
    return null;
  }
  // Current MIR exports unknown global meter and phase, but its reliable
  // downbeats can establish the bounds of a local four-beat count. Nothing
  // outside that interval inherits a meter or phrase boundary.
  final observed = meter['beats_per_bar'] == null &&
      meter['beat_unit'] == null &&
      meter['confidence'] == null &&
      ordinal == null &&
      phase['confidence'] == null;
  if (!observed &&
      (meter['beats_per_bar'] is! int ||
          meter['beats_per_bar'] != 4 ||
          meter['beat_unit'] is! int ||
          meter['beat_unit'] != 4 ||
          !_acceptedConfidence(
              meter['confidence'], reliableDownbeatConfidenceFloor) ||
          ordinal is! int ||
          ordinal < 0 ||
          ordinal >= 4 ||
          !_acceptedConfidence(
              phase['confidence'], reliableDownbeatConfidenceFloor))) {
    return null;
  }
  final first = beats.indexOf(markers.first);
  if (markers.first is! int ||
      first < 0 ||
      (!observed && first % 4 != ordinal)) {
    return null;
  }
  for (var i = 1; i < markers.length; i++) {
    final index = first + i * 4;
    if (index >= beats.length ||
        markers[i] is! int ||
        markers[i] != beats[index]) {
      return null;
    }
  }
  // Count from an observed start with four complete verified bars. This is
  // a visual 16-beat count, not a claim about musical phrase boundaries.
  return (
    index: first,
    cycle: markers.length >= 5,
    observedEnd: observed ? first + (markers.length - 1) * 4 : null,
  );
}
