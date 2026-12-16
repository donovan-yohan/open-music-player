import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/audio/playback_queue_projection.dart';
import '../../core/audio/playback_session.dart';
import '../../core/engine/macos_signed_queue_transport.dart';
import '../../shared/models/track.dart'
    show TrackArtworkKind, trackArtworkKindFromPayload;
import '../../shared/widgets/song_list_item.dart';
import '../../shared/widgets/track_artwork.dart';
import 'desktop_queue_dj_beats.dart';
import 'desktop_queue_dj_browse.dart';
import 'desktop_queue_dj_control_region.dart';
import 'desktop_queue_dj_fader.dart';
import 'desktop_queue_dj_dial.dart';
import 'desktop_queue_dj_library.dart';
import 'desktop_queue_dj_motion.dart';
import 'desktop_queue_dj_phones.dart';
import 'desktop_queue_dj_tempo.dart';
import 'desktop_queue_dj_timing.dart';
import 'desktop_queue_dj_tone.dart';
import 'desktop_queue_dj_visit.dart';
import 'desktop_queue_dj_waveform.dart';

part 'desktop_queue_dj_match_bpm.dart';
part 'desktop_queue_dj_stem_controls.dart';
part 'desktop_queue_dj_meters.dart';

/// The existing Queue route's DJ presentation. It borrows physical input only
/// from the already active signed output; mounting creates no MIDI port.
enum _Browser { queue, library, playlists, recommendations }

class DesktopQueueDjView extends StatefulWidget {
  const DesktopQueueDjView({
    super.key,
    required this.visit,
    required this.onRail,
    required this.onList,
  });
  final DesktopQueueDjVisit visit;
  final VoidCallback? onRail;
  final VoidCallback onList;

  @override
  State<DesktopQueueDjView> createState() => _DesktopQueueDjViewState();
}

class _DesktopQueueDjViewState extends State<DesktopQueueDjView>
    with WidgetsBindingObserver {
  static int _nextFLX4Visit = 0;
  int _flx4Visit = ++_nextFLX4Visit;
  Timer? _flx4Timer;
  bool _flx4Reading = false;
  bool _routeCurrent = true;
  ModalRoute<dynamic>? _route;
  final _deckCursors = {
    for (final slot in DesktopDjSlot.values)
      slot: ValueNotifier<DesktopDjRead<double?>?>(null),
  };
  final _deckTempos = {
    for (final slot in DesktopDjSlot.values)
      slot: ValueNotifier<DesktopDjRead<DesktopDjTempoControl?>?>(null),
  };
  final _deckRates = {
    for (final slot in DesktopDjSlot.values)
      slot: ValueNotifier<DesktopDjRead<double?>?>(null),
  };
  final _deckJogs = {
    for (final slot in DesktopDjSlot.values)
      slot: ValueNotifier<DesktopDjRead<DesktopDjJogMotion?>?>(null),
  };
  final _readingDeck = <DesktopDjSlot, DesktopDjReadKey>{};
  final _meters = _MeterReadback();
  final _deckPeaks = {
    for (final slot in DesktopDjSlot.values)
      slot: ValueNotifier<DesktopDjPeakInk?>(null),
  };
  final _peakRequest = <DesktopDjSlot, (DesktopDjSourceKey, int)>{};
  static const _waveWindows = [32.0, 16.0, 8.0, 4.0, 2.0];
  int _waveZoom = 2;

  Future<void> _readPeaks(
    DesktopDjSlot slot,
    DesktopQueueDjVisit visit,
    bool Function() active,
  ) async {
    if (!visit.playback.supportsDesktopDjPeaks) return;
    final source = visit.waveformSource(slot);
    if (source == null || _deckPeaks[slot]!.value?.peaks.key == source.key) {
      return;
    }
    final request = (source.key, _flx4Visit);
    if (_peakRequest[slot] == request) return;
    _peakRequest[slot] = request;
    final result = await visit.playback.readDesktopDjPeaks(source);
    if (_peakRequest[slot] != request ||
        !active() ||
        visit.waveformSource(slot)?.key != source.key) {
      return;
    }
    if (result.pending) {
      _peakRequest.remove(slot);
    } else {
      final peaks = result.peaks;
      _deckPeaks[slot]!.value = peaks == null ? null : DesktopDjPeakInk(peaks);
    }
  }

  Widget _sourceLane(
    DesktopDjSlot slot,
    double height, {
    required bool loaded,
    required bool uncertain,
  }) {
    final source = widget.visit.waveformSource(slot);
    final cursor = _sourceCursor(slot, source);
    final peaks = _deckPeaks[slot]!;
    final seconds = _waveWindows[_waveZoom];
    return Selector<DesktopDjBeatGrids?, DesktopDjBeatGrid?>(
      selector: (_, grids) {
        final grid = grids?.forSlot(slot);
        return grid?.matches(source?.key, source?.extent) == true ? grid : null;
      },
      builder: (context, admitted, _) => _SourceLane(
        slot: slot,
        height: height,
        loaded: loaded,
        uncertain: uncertain,
        counter: DesktopDjBeatCounter(
          key: ValueKey('queue_dj_beat_count_${slot.name.toUpperCase()}'),
          slot: slot,
          cursor: cursor,
          grid: admitted,
        ),
        plot: (placeholder) => ValueListenableBuilder(
          valueListenable: peaks,
          child: placeholder,
          builder: (context, ink, placeholder) => DesktopDjSourcePlot(
            slot: slot,
            source: source,
            liveCursor: cursor,
            pcmPeaks: ink,
            hotCues: widget.visit.hotCuesFor(slot),
            beatGrid: admitted,
            detailSeconds: seconds,
            placeholder: placeholder!,
          ),
        ),
      ),
    );
  }

  DesktopDjSourceCursor? _sourceCursor(
    DesktopDjSlot slot,
    DesktopDjSourceSnapshot? source,
  ) =>
      source == null
          ? null
          : DesktopDjSourceCursor(source, _flx4Visit, _deckCursors[slot]!);

  Future<void> _readDeck(
    DesktopDjSlot slot,
    DesktopQueueDjVisit visit,
    bool Function() active,
  ) async {
    final source = visit.waveformSource(slot);
    if (source == null) return;
    final request = (source.key, _flx4Visit);
    if (_readingDeck[slot] == request) return;
    _readingDeck[slot] = request;
    final meterTick = _flx4Timer!.tick;
    final peer = slot == DesktopDjSlot.a
        ? visit.waveformSource(DesktopDjSlot.b)?.key
        : null;
    try {
      final read = await visit.playback.readDesktopDjDeck(source);
      if (active() &&
          _readingDeck[slot] == request &&
          read != null &&
          !read.pending &&
          visit.waveformSource(slot)?.key == source.key) {
        final frame = read.frame;
        if (slot == DesktopDjSlot.a &&
            peer == visit.waveformSource(DesktopDjSlot.b)?.key) {
          _meters.receive((request, peer), frame, meterTick, _flx4Timer!.tick);
        }
        if (frame?.scratchTraversal case final traversal?) {
          visit.hotCuesFor(slot)?.observeLoopScratch(source, traversal);
        }
        // Independently distinct render inputs; no whole-deck invalidation.
        _deckCursors[slot]!.value = (request, frame?.sourceFrame);
        final tempo = frame?.tempo;
        _deckTempos[slot]!.value = (
          request,
          tempo == null
              ? null
              : (
                  tempoSequence: tempo.tempoSequence,
                  baseRate: tempo.baseRate,
                  minSpeed: tempo.minSpeed,
                  maxSpeed: tempo.maxSpeed,
                ),
        );
        _deckRates[slot]!.value = (request, tempo?.rate);
        _deckJogs[slot]!.value = (request, frame?.jog);
        // A scratch or rate change can begin and end within one pending RPC.
        // Retire on observation, not just when the retry wakes up.
        final pending = _matchPending.value;
        if (pending != null &&
            mounted &&
            _pair(context.read<DesktopDjBeatGrids?>()) != pending.$1) {
          _matchPending.value = null;
        }
      }
    } finally {
      if (_readingDeck[slot] == request) _readingDeck.remove(slot);
    }
  }

  final _matchPending =
      ValueNotifier<(_MatchPair, DesktopDjSlot, Object)?>(null);
  final _matchStarts = {
    for (final slot in DesktopDjSlot.values) slot: ValueNotifier<int>(0),
  };
  final _manualTempo = {
    for (final slot in DesktopDjSlot.values)
      slot: ValueNotifier<(DesktopDjReadKey, Object)?>(null),
  };

  Widget _tempo(DesktopDjSlot slot, double? bpm) {
    final owner = widget.visit;
    final epoch = _flx4Visit;
    final key = owner.waveformSource(slot)?.key;
    final side = slot.name.toUpperCase();
    final capture = (key, epoch);
    final column = Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        ValueListenableBuilder(
          valueListenable: _deckTempos[slot]!,
          builder: (context, read, _) {
            final frame = read?.$1 == capture ? read?.$2 : null;
            return DesktopDjTempo(
              key: ValueKey((capture, frame != null)),
              side: side,
              frame: frame,
              matchStarted: _matchStarts[slot]!,
              beginEdit: () {
                final active = _manualTempo[slot]!;
                final edit = ((key!, epoch), Object());
                active.value = edit;
                if (_matchPending.value?.$2 == slot) _matchPending.value = null;
                return () {
                  if (mounted && active.value == edit) active.value = null;
                };
              },
              submit: (speed) async {
                final current = _deckTempos[slot]!.value;
                if (!mounted ||
                    !identical(owner, widget.visit) ||
                    epoch != _flx4Visit ||
                    !_ownsFLX4Route ||
                    key == null ||
                    current?.$1 != capture ||
                    current?.$2 == null ||
                    owner.waveformSource(slot)?.key != key) {
                  return DesktopDjTempoResult.refused;
                }
                return owner.playback.setDesktopDjTempo(key, speed);
              },
            );
          },
        ),
        ValueListenableBuilder(
          valueListenable: _deckRates[slot]!,
          builder: (context, read, _) => DesktopDjLiveBpm(
            side: side,
            nativeBpm: bpm,
            rate: read?.$1 == capture ? read?.$2 : null,
          ),
        ),
      ],
    );
    // This column already fills its deck height. Tighten that slot so a BPM
    // text relayout does not propagate into the adjacent jog and controls.
    return LayoutBuilder(
      builder: (context, constraints) => SizedBox(
        height: constraints.maxHeight,
        child: RepaintBoundary(child: column),
      ),
    );
  }

  bool get _ownsFLX4Route =>
      _route?.isCurrent == true &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  void _publishFLX4Route() =>
      widget.visit.updateFLX4View(this, current: _ownsFLX4Route);

  @override
  void initState() {
    super.initState();
    widget.visit.attachFLX4View(this);
    WidgetsBinding.instance.addObserver(this);
    _flx4Timer =
        Timer.periodic(const Duration(milliseconds: 32), (timer) async {
      _meters.expire(timer.tick);
      final inputVisit = _flx4Visit;
      final owner = widget.visit;
      bool active() =>
          mounted &&
          identical(owner, widget.visit) &&
          inputVisit == _flx4Visit &&
          _ownsFLX4Route;
      if (!active()) return;
      for (final slot in DesktopDjSlot.values) {
        unawaited(_readDeck(slot, owner, active));
        unawaited(_readPeaks(slot, owner, active));
      }
      if (_flx4Reading || !owner.playback.supportsSignedQueueFLX4) return;
      _flx4Reading = true;
      try {
        await owner.pollFLX4(inputVisit, active,
            browser: _browse.offer,
            loopGrid: context.read<DesktopDjBeatGrids?>()?.commandForSlot);
      } finally {
        _flx4Reading = false;
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    final current = ModalRoute.isCurrentOf(context) != false;
    if (_routeCurrent != current) {
      _routeCurrent = current;
      _flx4Visit = ++_nextFLX4Visit;
    }
    _publishFLX4Route();
  }

  @override
  void didUpdateWidget(covariant DesktopQueueDjView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.visit, oldWidget.visit)) {
      _flx4Visit = ++_nextFLX4Visit;
      _settledMix = null;
      oldWidget.visit.detachFLX4View(this);
      widget.visit.attachFLX4View(this);
      _publishFLX4Route();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _flx4Visit = ++_nextFLX4Visit;
    _publishFLX4Route();
    setState(() {});
  }

  final _dismissals = DesktopDjDismissals();
  DesktopDjMix? _settledMix;

  DesktopDjMix _mix() {
    final visit = widget.visit;
    // A pending replacement can temporarily hide a ticket. Retire the old
    // picker on settlement, not halfway through its own signed load.
    if (visit.structureBusy && _settledMix != null) return _settledMix!;
    final bFirst =
        visit.bPlaying && (!visit.aPlaying || (visit.appliedMix ?? .5) > .5);
    final slot = bFirst ? DesktopDjSlot.b : DesktopDjSlot.a;
    final a = visit.waveformSource(DesktopDjSlot.a)?.key;
    final b = visit.waveformSource(DesktopDjSlot.b)?.key;
    final key = bFirst ? b : a;
    final cue = bFirst ? visit.b : visit.a;
    final library = bFirst ? visit.libraryB : visit.libraryA;
    final idA = a?.sourceId ?? visit.libraryA?.trackId;
    final idB = b?.sourceId ?? visit.libraryB?.trackId;
    final id = bFirst ? idB : idA;
    final native = cue?.tempo.nativeBpm ?? visit.libraryBpm(slot);
    final read = _deckRates[slot]!.value;
    final rate = read?.$1 == (key, _flx4Visit) ? read?.$2 : null;
    // Only a missing read permits ranking by the seed's analyzed tempo.
    final bpm = rate == null || native == null ? null : native * rate;
    final side = slot.name.toUpperCase();
    final title = cue?.mediaItem.title ?? library?.title;
    return (
      identity: (_flx4Visit, a, b, slot),
      anchor: id,
      peer: bFirst ? idA : idB,
      label: id == null
          ? 'Mix'
          : 'Deck $side${bpm == null ? '' : ' · ${bpm.toStringAsFixed(1)} BPM'} · $title',
      bpm: bpm,
    );
  }

  final _browse = DesktopDjBrowseInput();
  final _queueScroll = ScrollController();
  List<(String, String)> _queueIdentity = [];
  String? _highlighted;
  int _highlightRevision = 0;
  void _highlight(String id) {
    if (_highlighted == id) return;
    _browse.retire();
    setState(() {
      _highlighted = id;
      ++_highlightRevision;
    });
  }

  void _nextTab() => _selectBrowser(
      _Browser.values[(_browser.index + 1) % _Browser.values.length]);
  final _queueSearch = TextEditingController();
  String _query = '';
  _Browser _browser = _Browser.queue;
  bool get _queue => _browser == _Browser.queue;
  int _browserRevision = 0;

  void _selectBrowser(_Browser value) {
    if (_browser == value) return;
    setState(() {
      _browse.retire();
      _browser = value;
      _settledMix = null;
      ++_browserRevision;
    });
  }

  void _searchQueue(String text) {
    final query = text.toLowerCase().trim();
    if (_query == query) return;
    setState(() {
      _browse.retire();
      _highlighted = null;
      _query = query;
      ++_browserRevision;
    });
  }

  @override
  void dispose() {
    widget.visit.detachFLX4View(this);
    WidgetsBinding.instance.removeObserver(this);
    _flx4Timer?.cancel();
    _matchPending.dispose();
    _meters.dispose();
    for (final slot in DesktopDjSlot.values) {
      _deckCursors[slot]!.dispose();
      _deckTempos[slot]!.dispose();
      _matchStarts[slot]!.dispose();
      _manualTempo[slot]!.dispose();
      _deckRates[slot]!.dispose();
      _deckJogs[slot]!.dispose();
    }
    for (final peaks in _deckPeaks.values) {
      peaks.dispose();
    }
    _queueScroll.dispose();
    _browse.retire();
    _queueSearch.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visit = widget.visit;
    final theme = Theme.of(context);
    final snapshot = visit.playback.snapshot;
    final a = visit.a, b = visit.b;
    final libraryA = visit.libraryA, libraryB = visit.libraryB;
    final hotCueInput = visit.captureHotCueInput(this);
    final browserRevision = _browserRevision;
    bool queueBrowserCurrent() =>
        mounted &&
        _queue &&
        browserRevision == _browserRevision &&
        identical(widget.visit, visit);
    Widget library(DesktopDjMix? mix) => DesktopQueueDjLibrary(
          key: ValueKey(_browser),
          playlists: _browser == _Browser.playlists,
          mix: mix,
          dismissals: mix == null ? null : _dismissals,
          structureBusy: mix == null ? null : () => visit.structureBusy,
          browser: _browse,
          nextTab: _nextTab,
          active: () =>
              mounted &&
              !_queue &&
              browserRevision == _browserRevision &&
              identical(widget.visit, visit) &&
              visit.libraryBrowserActive &&
              (mix == null || (_ownsFLX4Route && _mix() == mix)),
          loadA: visit.libraryLoadAction(primary: true),
          loadB: visit.libraryLoadAction(primary: false),
          replaceA: visit.hasDeckA,
          replaceB: visit.hasDeckB,
        );
    final libraryBrowser = _queue
        ? null
        : _browser == _Browser.recommendations
            ? ListenableBuilder(
                listenable: Listenable.merge(
                    [..._deckRates.values, visit.pairMixChanges]),
                builder: (context, _) => library(_settledMix = _mix()),
              )
            : library(null);
    final current = currentCueFor(snapshot);
    final tracks = snapshot.cues
        .where(
          (cue) =>
              _query.isEmpty ||
              '${cue.mediaItem.title} ${cue.mediaItem.artist ?? ''}'
                  .toLowerCase()
                  .contains(_query),
        )
        .toList()
      ..sort((a, b) => a.queueIndex.compareTo(b.queueIndex));
    if (_queue) {
      final ids = [for (final cue in tracks) (cue.cueId, cue.queueItemId)];
      if (!listEquals(ids, _queueIdentity)) {
        _queueIdentity = ids;
        _highlighted = null;
      }
      final index = tracks.indexWhere((c) => c.queueItemId == _highlighted);
      final cue = index < 0 ? null : tracks[index];
      final highlightRevision = _highlightRevision;
      final renderedIds = _queueIdentity;
      bool selected() =>
          queueBrowserCurrent() &&
          cue != null &&
          highlightRevision == _highlightRevision &&
          identical(renderedIds, _queueIdentity) &&
          _highlighted == cue.queueItemId;
      final loadA = cue == null
          ? null
          : visit.queueLoadAction(cue, primary: true, browserCurrent: selected);
      final loadB = cue == null
          ? null
          : visit.queueLoadAction(cue,
              primary: false, browserCurrent: selected);
      _browse.publish((this, _browserRevision, _queueIdentity),
          (index, loadA != null, loadB != null), (action, steps) {
        if (!queueBrowserCurrent()) return;
        switch (action) {
          case SignedQueueBrowseAction.nextTab:
            _nextTab();
          case SignedQueueBrowseAction.turn:
            if (tracks.isEmpty) return;
            final next =
                DesktopDjBrowseInput.movedIndex(index, steps, tracks.length);
            _highlight(tracks[next].queueItemId);
            DesktopDjBrowseInput.reveal(
                _queueScroll, next, SongListItem.fullArtworkExtent(context));
          case SignedQueueBrowseAction.loadA:
            loadA?.call();
          case SignedQueueBrowseAction.loadB:
            loadB?.call();
          case SignedQueueBrowseAction.open:
            break;
        }
      });
    }
    // The canonical snapshot's cues are in play order, including shuffle.
    // Keep that order for Upcoming, separately from physical Queue rows.
    final currentInPlayOrder = snapshot.cues.indexWhere(
      (cue) => cue.cueId == current?.cueId,
    );
    final upcoming = currentInPlayOrder < 0
        ? null
        : snapshot.cues.skip(currentInPlayOrder + 1).toList();
    return LayoutBuilder(
      builder: (context, constraints) {
        final short = MediaQuery.sizeOf(context).height < 800;
        final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
        final consoleWidth = math.max(900.0, constraints.maxWidth);
        final consoleHeight = math.max(575.0, constraints.maxHeight) +
            math.max(0.0, (scale - 1) * 244);
        final deckHeight =
            (short ? 291.0 : 310.0) + math.max(0.0, (scale - 1) * 180);
        final console = SizedBox(
          width: consoleWidth,
          height: consoleHeight,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _Rule(
                bottom: true,
                child: Row(
                  children: [
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: _label(
                          'Playback Queue',
                          theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                    if (visit.available)
                      DesktopQueueDjOutputPicker(visit: visit),
                    IconButton(
                      key: const ValueKey('queue_dj_wave_zoom_out'),
                      tooltip: 'Zoom both waveforms out',
                      onPressed: _waveZoom == 0
                          ? null
                          : () => setState(() => --_waveZoom),
                      icon: const Icon(Icons.zoom_out, size: 18),
                    ),
                    Text(
                      '${_waveWindows[_waveZoom].toInt()} s',
                      key: const ValueKey('queue_dj_wave_zoom_span'),
                      style: theme.textTheme.labelSmall,
                    ),
                    IconButton(
                      key: const ValueKey('queue_dj_wave_zoom_in'),
                      tooltip: 'Zoom both waveforms in',
                      onPressed: _waveZoom == _waveWindows.length - 1
                          ? null
                          : () => setState(() => ++_waveZoom),
                      icon: const Icon(Icons.zoom_in, size: 18),
                    ),
                    if (widget.onRail != null)
                      IconButton(
                        tooltip: 'Toggle DJ sidebar',
                        onPressed: widget.onRail,
                        style: IconButton.styleFrom(
                          minimumSize: const Size(40, 40),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        icon: const Icon(Icons.view_sidebar_outlined, size: 18),
                      ),
                    TextButton(
                      key: const ValueKey('queue_dj_return_list'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(94, 40),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: visit.structureBusy ? null : widget.onList,
                      child: const Text('List'),
                    ),
                    const _SelectedCell('DJ', icon: Icons.tune),
                  ],
                ),
              ),
              _consolePaintRegion(_sourceLane(
                DesktopDjSlot.a,
                short ? 46 : 57,
                loaded: a != null || libraryA != null,
                uncertain: visit.aUncertain,
              )),
              _consolePaintRegion(_sourceLane(
                DesktopDjSlot.b,
                short ? 46 : 57,
                loaded: b != null || libraryB != null,
                uncertain: visit.bUncertain,
              )),
              _Rule(
                bottom: true,
                child: SizedBox(
                  height: deckHeight,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: _consolePaintRegion(DesktopDjDeckTarget(
                            primary: true,
                            child: _DeckPanel(
                              side: 'A',
                              cue: a,
                              matchBpm: _matchButton(DesktopDjSlot.a),
                              cursor: _sourceCursor(DesktopDjSlot.a,
                                  visit.waveformSource(DesktopDjSlot.a)),
                              jog: _deckJogs[DesktopDjSlot.a]!,
                              peaks: _deckPeaks[DesktopDjSlot.a]!,
                              tempo: _tempo(
                                DesktopDjSlot.a,
                                a?.tempo.nativeBpm ??
                                    visit.libraryBpm(DesktopDjSlot.a),
                              ),
                              library: libraryA,
                              uncertain: visit.aUncertain,
                              playing: visit.aPlaying,
                              hotCues: visit.hotCuesFor(DesktopDjSlot.a),
                              hotCueInput: hotCueInput,
                              mixIn: visit.mixInAction(primary: true),
                              toggle: visit.toggleAction(primary: true),
                            ))),
                      ),
                      SizedBox(
                        key: const ValueKey('queue_dj_mixer'),
                        width: 264,
                        child: _Mixer(
                          visit: visit,
                          compact: short,
                          meters: _MeterBank(_meters, visit, _flx4Visit),
                        ),
                      ),
                      Expanded(
                        child: _consolePaintRegion(DesktopDjDeckTarget(
                            primary: false,
                            child: _DeckPanel(
                              side: 'B',
                              cue: b,
                              matchBpm: _matchButton(DesktopDjSlot.b),
                              cursor: _sourceCursor(DesktopDjSlot.b,
                                  visit.waveformSource(DesktopDjSlot.b)),
                              jog: _deckJogs[DesktopDjSlot.b]!,
                              peaks: _deckPeaks[DesktopDjSlot.b]!,
                              tempo: _tempo(
                                DesktopDjSlot.b,
                                b?.tempo.nativeBpm ??
                                    visit.libraryBpm(DesktopDjSlot.b),
                              ),
                              library: libraryB,
                              uncertain: visit.bUncertain,
                              playing: visit.bPlaying,
                              hotCues: visit.hotCuesFor(DesktopDjSlot.b),
                              hotCueInput: hotCueInput,
                              mixIn: visit.mixInAction(primary: false),
                              toggle: visit.toggleAction(primary: false),
                            ))),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: _consolePaintRegion(Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _Rule(
                            bottom: true,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 4,
                              ),
                              child: Row(
                                children: [
                                  Text(
                                    'Tracks',
                                    style: theme.textTheme.titleSmall,
                                  ),
                                  const SizedBox(width: 10),
                                  _QueuePanelTab(
                                    'Queue',
                                    selected: _queue,
                                    onPressed: () =>
                                        _selectBrowser(_Browser.queue),
                                  ),
                                  _QueuePanelTab(
                                    'Library',
                                    selected: _browser == _Browser.library,
                                    onPressed: () =>
                                        _selectBrowser(_Browser.library),
                                  ),
                                  _QueuePanelTab('Playlists',
                                      selected: _browser == _Browser.playlists,
                                      onPressed: () =>
                                          _selectBrowser(_Browser.playlists)),
                                  _QueuePanelTab('Recommendations',
                                      selected:
                                          _browser == _Browser.recommendations,
                                      onPressed: () => _selectBrowser(
                                          _Browser.recommendations)),
                                  const Spacer(),
                                  if (_queue)
                                    Flexible(
                                      flex: 4,
                                      child: ConstrainedBox(
                                          constraints: const BoxConstraints(
                                              maxWidth: 275),
                                          child: TextField(
                                            key: const ValueKey(
                                                'queue_dj_search'),
                                            controller: _queueSearch,
                                            decoration: const InputDecoration(
                                              isDense: true,
                                              contentPadding:
                                                  EdgeInsets.symmetric(
                                                vertical: 9,
                                              ),
                                              prefixIcon: Icon(
                                                Icons.search,
                                                size: 17,
                                              ),
                                              hintText: 'Search Queue tracks',
                                            ),
                                            onChanged: _searchQueue,
                                          )),
                                    ),
                                ],
                              ),
                            ),
                          ),
                          if (_queue)
                            _Rule(
                              bottom: true,
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  12,
                                  4,
                                  12,
                                  4,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        'Track',
                                        style: theme.textTheme.labelSmall,
                                      ),
                                    ),
                                    const SizedBox(
                                      width: 48,
                                      child: Center(child: Text('BPM')),
                                    ),
                                    const SizedBox(
                                      width: 57,
                                      child: Center(child: Text('Time')),
                                    ),
                                    const SizedBox(
                                      width: 86,
                                      child: Center(child: Text('Load deck')),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          if (!visit.ownsDock)
                            _Rule(
                              bottom: true,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        visit.notice ??
                                            'Queue playback stays active while you browse.',
                                        style: theme.textTheme.bodySmall,
                                      ),
                                    ),
                                    if (visit.needsLeave)
                                      OutlinedButton(
                                        onPressed: visit.busy
                                            ? null
                                            : () => visit.requestLeave(context),
                                        child: const Text('Release DJ output'),
                                      )
                                    else
                                      FilledButton(
                                        key: const ValueKey(
                                          'queue_dj_activate',
                                        ),
                                        onPressed: visit.canActivate
                                            ? visit.activate
                                            : null,
                                        child: Text(
                                          visit.busy
                                              ? 'Starting DJ…'
                                              : 'Start DJ',
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          Expanded(
                            child: libraryBrowser ??
                                (tracks.isEmpty
                                    ? const Center(
                                        child: Text('No matching Queue tracks'),
                                      )
                                    : ListView.builder(
                                        key: const PageStorageKey(
                                          'queue_dj_tracks',
                                        ),
                                        controller: _queueScroll,
                                        padding: EdgeInsets.zero,
                                        itemExtent:
                                            SongListItem.fullArtworkExtent(
                                                context),
                                        primary: false,
                                        itemCount: tracks.length,
                                        itemBuilder: (context, index) {
                                          final cue = tracks[index];
                                          return ColoredBox(
                                              color: _highlighted ==
                                                      cue.queueItemId
                                                  ? theme.colorScheme
                                                      .surfaceContainerHighest
                                                  : Colors.transparent,
                                              child: SongListItem(
                                                key: ValueKey(cue.queueItemId),
                                                onTap: () {
                                                  if (queueBrowserCurrent()) {
                                                    _highlight(cue.queueItemId);
                                                  }
                                                },
                                                fullRowArtwork: true,
                                                leading: TrackArtwork(
                                                  url: cue.mediaItem.artUri
                                                      ?.toString(),
                                                  kind:
                                                      trackArtworkKindFromPayload(
                                                            cue.mediaItem
                                                                .extras,
                                                          ) ??
                                                          TrackArtworkKind.none,
                                                  width: null,
                                                  height: null,
                                                  borderRadius:
                                                      BorderRadius.zero,
                                                ),
                                                title:
                                                    _label(cue.mediaItem.title),
                                                subtitle: _artist(cue),
                                                trailing: Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    SizedBox(
                                                      width: 48,
                                                      child: Center(
                                                        child:
                                                            _bpm(context, cue),
                                                      ),
                                                    ),
                                                    SizedBox(
                                                      width: 57,
                                                      child: Center(
                                                        child:
                                                            _time(context, cue),
                                                      ),
                                                    ),
                                                    _LoadCell(
                                                      side: 'A',
                                                      replacing: visit.hasDeckA,
                                                      cue: cue,
                                                      assigned:
                                                          a?.queueItemId ==
                                                              cue.queueItemId,
                                                      load:
                                                          visit.queueLoadAction(
                                                        cue,
                                                        primary: true,
                                                        browserCurrent:
                                                            queueBrowserCurrent,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 6),
                                                    _LoadCell(
                                                      side: 'B',
                                                      cue: cue,
                                                      replacing: visit.hasDeckB,
                                                      assigned:
                                                          b?.queueItemId ==
                                                              cue.queueItemId,
                                                      load:
                                                          visit.queueLoadAction(
                                                        cue,
                                                        primary: false,
                                                        browserCurrent:
                                                            queueBrowserCurrent,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ));
                                        },
                                      )),
                          ),
                        ],
                      ),
                    ),
                    SizedBox(
                      width: short ? 274 : 315,
                      child: _QueuePanel(visit: visit, upcoming: upcoming),
                    ),
                  ],
                )),
              ),
            ],
          ),
        );
        return Material(
          color: theme.scaffoldBackgroundColor,
          child: consoleWidth > constraints.maxWidth ||
                  consoleHeight > constraints.maxHeight
              ? SingleChildScrollView(
                  primary: false,
                  child: SingleChildScrollView(
                    primary: false,
                    scrollDirection: Axis.horizontal,
                    child: console,
                  ),
                )
              : console,
        );
      },
    );
  }
}

class _QueuePanel extends StatelessWidget {
  const _QueuePanel({required this.visit, required this.upcoming});
  final DesktopQueueDjVisit visit;
  final List<PlaybackCue>? upcoming;

  @override
  Widget build(BuildContext context) => macosSignedQueuePlayedEnabled
      ? ValueListenableBuilder<bool>(
          valueListenable: visit.queuePanelShowsPlayed,
          builder: (context, showPlayed, _) => _buildPanel(context, showPlayed),
        )
      : _buildPanel(context, false);

  Widget _buildPanel(BuildContext context, bool showPlayed) {
    final theme = Theme.of(context);
    final upcoming = this.upcoming;
    return _Rule(
      key: const ValueKey('queue_dj_panel'),
      left: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Rule(
            bottom: true,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Row(
                children: [
                  Expanded(child: _label('Queue', theme.textTheme.titleSmall)),
                  if (macosSignedQueuePlayedEnabled) ...[
                    _QueuePanelTab(
                      'Upcoming',
                      selected: !showPlayed,
                      onPressed: () => visit.selectQueuePanel(played: false),
                    ),
                    _QueuePanelTab(
                      'Played',
                      selected: showPlayed,
                      onPressed: () => visit.selectQueuePanel(played: true),
                    ),
                  ] else ...[
                    const _SelectedCell('Upcoming'),
                    const TextButton(onPressed: null, child: Text('Played')),
                  ],
                ],
              ),
            ),
          ),
          Expanded(
            child: showPlayed
                ? ListenableBuilder(
                    listenable: visit.playedChanges,
                    builder: (context, _) {
                      final current = visit.playedRows;
                      if (current == null || current.cues.isEmpty) {
                        return const Center(child: Text('No played tracks'));
                      }
                      return ListView.builder(
                        key: ValueKey(('played', current.incarnation)),
                        primary: false,
                        itemCount: current.cues.length,
                        itemBuilder: (context, index) {
                          final cue = current.cues[index];
                          return _QueuePanelRow(
                            key: ValueKey((
                              'played',
                              current.incarnation,
                              cue.queueItemId,
                            )),
                            cue: cue,
                          );
                        },
                      );
                    },
                  )
                : upcoming == null || upcoming.isEmpty
                    ? Center(
                        child: Text(
                          upcoming == null
                              ? 'Upcoming unavailable'
                              : 'No upcoming tracks',
                        ),
                      )
                    : ListView.builder(
                        key: const PageStorageKey('queue_dj_upcoming'),
                        primary: false,
                        itemCount: upcoming.length,
                        itemBuilder: (context, index) => _QueuePanelRow(
                          cue: upcoming[index],
                          upcomingNumber: index + 1,
                        ),
                      ),
          ),
        ],
      ),
    );
  }
}

class _QueuePanelTab extends StatelessWidget {
  const _QueuePanelTab(
    this.label, {
    required this.selected,
    required this.onPressed,
  });
  final String label;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return MergeSemantics(
      child: Semantics(
        selected: selected,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            border: selected
                ? Border(bottom: BorderSide(color: colors.primary, width: 2))
                : null,
          ),
          child: TextButton(
            onPressed: onPressed,
            style: ButtonStyle(
              foregroundColor: WidgetStatePropertyAll(colors.onSurface),
              backgroundColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.pressed) ||
                    states.contains(WidgetState.hovered)) {
                  return colors.surfaceContainerHighest;
                }
                return selected ? colors.surfaceContainerHigh : colors.surface;
              }),
              side: WidgetStateProperty.resolveWith(
                (states) => BorderSide(
                  color: states.contains(WidgetState.focused)
                      ? colors.secondary
                      : colors.outlineVariant,
                ),
              ),
              minimumSize: const WidgetStatePropertyAll(Size(0, 36)),
              padding: const WidgetStatePropertyAll(
                EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              ),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: const WidgetStatePropertyAll(RoundedRectangleBorder()),
              textStyle: WidgetStatePropertyAll(theme.textTheme.labelMedium),
            ),
            child: Text(label),
          ),
        ),
      ),
    );
  }
}

class _QueuePanelRow extends StatelessWidget {
  const _QueuePanelRow({super.key, required this.cue, this.upcomingNumber});
  final PlaybackCue cue;
  final int? upcomingNumber;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return _Rule(
      bottom: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          children: [
            if (upcomingNumber case final number?)
              SizedBox(
                width: 30,
                child: Text(
                  '$number'.padLeft(2, '0'),
                  style: theme.textTheme.labelSmall,
                ),
              ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _label(
                    cue.mediaItem.title,
                    upcomingNumber == null
                        ? theme.textTheme.titleSmall?.copyWith(
                            color: theme.colorScheme.onSurface,
                          )
                        : theme.textTheme.titleSmall,
                  ),
                  if (_artist(cue) case final artist?) artist,
                ],
              ),
            ),
            _time(context, cue),
          ],
        ),
      ),
    );
  }
}

class _SourceLane extends StatelessWidget {
  const _SourceLane({
    required this.slot,
    required this.height,
    required this.loaded,
    required this.uncertain,
    required this.counter,
    required this.plot,
  });
  final DesktopDjSlot slot;
  final double height;
  final bool loaded, uncertain;
  final Widget counter;
  final Widget Function(Widget placeholder) plot;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final side = slot.name.toUpperCase();
    return _Rule(
      key: ValueKey('queue_dj_lane_$side'),
      bottom: true,
      child: SizedBox(
        height: height,
        child: Row(
          children: [
            SizedBox(
              width: 40,
              child: _Rule(
                right: true,
                child: ColoredBox(
                  color: theme.colorScheme.surfaceContainerLow,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: Text(side, style: theme.textTheme.labelLarge),
                      ),
                      const SizedBox(height: 3),
                      counter,
                    ],
                  ),
                ),
              ),
            ),
            Expanded(
              child: plot(
                Stack(
                  alignment: Alignment.centerLeft,
                  children: [
                    Divider(height: 1, color: theme.colorScheme.outlineVariant),
                    Padding(
                      padding: const EdgeInsets.only(left: 12),
                      child: ColoredBox(
                        color: theme.scaffoldBackgroundColor,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            uncertain
                                ? 'Assignment unavailable'
                                : loaded
                                    ? 'Waveform unavailable'
                                    : 'No track loaded',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DeckClock extends StatelessWidget {
  const _DeckClock(this.side, this.cursor, this.libraryStart);

  final String side;
  final DesktopDjSourceCursor? cursor;
  final bool libraryStart;

  @override
  Widget build(BuildContext context) {
    final source = cursor;
    final theme = Theme.of(context).textTheme;
    final style = theme.titleMedium?.copyWith(fontFamily: 'IBM Plex Mono');
    final zeroKey = ValueKey('queue_dj_library_${side.toLowerCase()}_zero');
    final unavailable = Tooltip(
      message: 'Live source clock unavailable',
      child: Text('—:—', style: style),
    );
    if (source == null) {
      return libraryStart
          ? Text('0:00.0', key: zeroKey, style: style)
          : unavailable;
    }
    final (:frames, :rateHz) = source.source.extent;
    // Source time follows the waveform through tempo changes, loops and jog.
    // Keep both the layout and paint of each tick inside the header slot.
    return SizedBox(
      width: frames >= rateHz * 3600 ? 112 : 82,
      height: 34,
      child: DesktopQueueDjControlRegion(
        child: ListenableBuilder(
          listenable: source.samples,
          builder: (context, _) {
            final frame = source.frame;
            if (frame == null ||
                !frame.isFinite ||
                frame < 0 ||
                frame > frames ||
                frames <= 0 ||
                rateHz <= 0) {
              return Align(
                  alignment: Alignment.centerRight, child: unavailable);
            }
            final tenths = frame * 10 ~/ rateHz;
            final left = ((frames - frame) / rateHz).ceil();
            final elapsed = '${_clockText(tenths ~/ 10)}.${tenths % 10}';
            final remaining = _clockText(left);
            return FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Column(
                key: libraryStart && frame == 0 ? zeroKey : null,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(elapsed,
                      key: ValueKey('queue_dj_elapsed_$side'),
                      semanticsLabel: 'Deck $side elapsed $elapsed',
                      style: style),
                  Text('-$remaining',
                      key: ValueKey('queue_dj_remaining_$side'),
                      semanticsLabel: 'Deck $side remaining $remaining',
                      style: theme.labelSmall
                          ?.copyWith(fontFamily: 'IBM Plex Mono')),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _DeckPanel extends StatelessWidget {
  const _DeckPanel({
    required this.side,
    required this.cue,
    this.library,
    required this.tempo,
    required this.matchBpm,
    required this.cursor,
    required this.jog,
    required this.peaks,
    required this.uncertain,
    required this.playing,
    required this.hotCues,
    required this.hotCueInput,
    required this.toggle,
    required this.mixIn,
  });
  final String side;
  final PlaybackCue? cue;
  final DesktopDjLibraryAssignment? library;
  final bool uncertain, playing;
  final VoidCallback? toggle, mixIn;
  final MacosSignedQueueHotCues? hotCues;
  final bool Function() hotCueInput;
  final Widget tempo;
  final Widget matchBpm;
  final DesktopDjSourceCursor? cursor;
  final ValueListenable<DesktopDjRead<DesktopDjJogMotion?>?> jog;
  final ValueListenable<DesktopDjPeakInk?> peaks;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final left = side == 'A';

    final controls = Column(
      mainAxisAlignment: MainAxisAlignment.end,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DesktopQueueDjControlRegion(
            child: _LoopBank(
                key: ObjectKey(hotCues),
                side: side,
                cues: hotCues,
                inputCurrent: hotCueInput)),
        DesktopQueueDjControlRegion(
          child: _HotCueBank(
            key: ObjectKey(hotCues),
            side: side,
            cues: hotCues,
            inputCurrent: hotCueInput,
          ),
        ),
        Row(
          children: [
            IconButton.filled(
              key: ValueKey('queue_dj_play_$side'),
              tooltip: '${playing ? 'Pause' : 'Play'} Deck $side',
              onPressed: toggle,
              isSelected: playing,
              icon: Icon(playing ? Icons.pause : Icons.play_arrow),
            ),
            const SizedBox(width: 4),
            Expanded(
                child: DesktopQueueDjControlRegion(
                    child: ListenableBuilder(
                        listenable: hotCues?.transportCue ??
                            const AlwaysStoppedAnimation(null),
                        builder: (_, __) => _TransportCueCell(
                            side: side,
                            control: hotCues?.transportCue,
                            inputCurrent: hotCueInput)))),
            Expanded(
                child: SizedBox(
                    height: 34,
                    child: OutlinedButton(
                      key: ValueKey('queue_dj_mix_in_$side'),
                      style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
                      onPressed: mixIn,
                      child: const Text('Mix in'),
                    ))),
          ],
        ),
      ],
    );
    return ColoredBox(
      color: colors.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                SizedBox.square(
                  dimension: 34,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border.all(color: colors.outline),
                    ),
                    child: Center(child: Text(side)),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _label(
                        cue?.mediaItem.title ??
                            library?.title ??
                            (uncertain ? 'Deck unavailable' : 'Empty deck'),
                        theme.textTheme.titleMedium,
                      ),
                      if (library?.location case final location?)
                        _label('${location.name} · Track ${location.position}',
                            theme.textTheme.bodySmall)
                      else if (library?.artist case final String artist)
                        _label(artist, theme.textTheme.bodySmall)
                      else if (cue == null && library == null)
                        _label(
                          uncertain ? 'Load not confirmed' : 'Load from Tracks',
                          theme.textTheme.bodySmall,
                        )
                      else if ((cue == null ? null : _artist(cue!))
                          case final artist?)
                        artist,
                    ],
                  ),
                ),
                matchBpm,
                _DeckClock(side, cursor, library?.pausedAtStart == true),
              ],
            ),
            const SizedBox(height: 6),
            SizedBox(
              height: 25,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.surface,
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: ValueListenableBuilder(
                  valueListenable: peaks,
                  child: Center(
                    child: Divider(height: 1, color: colors.outlineVariant),
                  ),
                  builder: (_, ink, placeholder) {
                    if (ink == null || cursor == null) return placeholder!;
                    return DesktopDjSourcePlot(
                      slot: left ? DesktopDjSlot.a : DesktopDjSlot.b,
                      source: cursor?.source,
                      liveCursor: cursor,
                      pcmPeaks: ink,
                      hotCues: hotCues,
                      placeholder: placeholder!,
                    );
                  },
                ),
              ),
            ),
            Expanded(
              child: Row(
                children: [
                  if (left) SizedBox(width: 50, child: tempo),
                  if (!left) SizedBox(width: 176, child: controls),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(8, 12, 8, 8),
                      child: DesktopDjJogMonitor(
                          side: side,
                          cursor: cursor,
                          jog: jog,
                          input: hotCues,
                          inputCurrent: hotCueInput),
                    ),
                  ),
                  if (left) SizedBox(width: 176, child: controls),
                  if (!left) SizedBox(width: 50, child: tempo),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// Keep peer panels on retained layers when one panel's controls relayout.
Widget _consolePaintRegion(Widget child) => RepaintBoundary(child: child);

class _Mixer extends StatelessWidget {
  const _Mixer(
      {required this.visit, required this.compact, required this.meters});
  final Widget meters;
  final DesktopQueueDjVisit visit;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return _Rule(
      left: true,
      right: true,
      child: Padding(
        padding:
            EdgeInsets.symmetric(horizontal: 10, vertical: compact ? 1 : 6),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Mixer',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                Builder(builder: (context) {
                  final evidence = context.watch<DeckStemObservations?>();
                  final tooltip = [
                    for (final slot in DesktopDjSlot.values)
                      if ((slot == DesktopDjSlot.a ? evidence?.a : evidence?.b)
                              ?.call()
                              ?.pinnedProducer ==
                          true)
                        'Deck ${slot.name.toUpperCase()}: Estimated stems available.'
                  ].join('\n');
                  final button = OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    key: const ValueKey('queue_dj_stem_toggle'),
                    onPressed: visit.toggleStems({
                      if (evidence?.a case final a?) DesktopDjSlot.a: a,
                      if (evidence?.b case final b?) DesktopDjSlot.b: b,
                    }),
                    child: Text(visit.hasStemAttempt
                        ? 'Original Mix'
                        : 'Estimated stems'),
                  );
                  return tooltip.isEmpty || visit.hasStemAttempt
                      ? button
                      : Tooltip(message: tooltip, child: button);
                }),
              ],
            ),
            meters,
            if (visit.hasStemAttempt)
              Expanded(child: _StemControls(visit))
            else
              Expanded(
                child: Column(
                  children: [
                    DesktopQueueDjEq(visit: visit),
                    DesktopQueueDjStripToneRow.gain(visit: visit),
                    DesktopQueueDjStripToneRow.filter(visit: visit),
                    DesktopQueueDjPhones(visit: visit),
                    Expanded(
                      child: DesktopQueueDjChannelFaders(visit: visit),
                    ),
                  ],
                ),
              ),
            RepaintBoundary(
              child: ListenableBuilder(
                listenable: visit.pairMixChanges,
                builder: (context, _) => _Crossfader(visit: visit),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Crossfader extends StatelessWidget {
  const _Crossfader({required this.visit});
  final DesktopQueueDjVisit visit;

  @override
  Widget build(BuildContext context) {
    final ack = visit.appliedMix;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (ack != null)
          Text(
            'Crossfader • ${_crossfaderReadback(ack)}',
            key: const ValueKey('queue_dj_mix_ack'),
            style: Theme.of(context).textTheme.labelSmall,
          )
        else
          Text('Crossfader', style: Theme.of(context).textTheme.labelSmall),
        Row(
          children: [
            IconButton(
              key: const ValueKey('queue_dj_mix_A'),
              tooltip: 'Set crossfader to A',
              onPressed: switch (visit.captureMix()) {
                final mix? => () => mix.commit(0),
                null => null,
              },
              icon: const Text('A'),
            ),
            Expanded(child: _CrossfaderTrack(visit: visit)),
            IconButton(
              key: const ValueKey('queue_dj_mix_B'),
              tooltip: 'Set crossfader to B',
              onPressed: switch (visit.captureMix()) {
                final mix? => () => mix.commit(1),
                null => null,
              },
              icon: const Text('B'),
            ),
          ],
        ),
      ],
    );
  }
}

String _crossfaderReadback(double position) => position == .5
    ? 'Center applied'
    : '${(position * 100).round()}% B applied';

/// A completed contact submits one value. Cancellation, a second contact, or
/// a command/leave boundary retires the draft without sending a mixer request.
class _CrossfaderTrack extends StatefulWidget {
  const _CrossfaderTrack({required this.visit});
  final DesktopQueueDjVisit visit;
  @override
  State<_CrossfaderTrack> createState() => _CrossfaderTrackState();
}

class _CrossfaderTrackState extends State<_CrossfaderTrack> {
  final _downPointers = <int>{};
  int? _pointer;
  double? _draft;
  DesktopQueueDjMixInput? _mix;
  void _clearDraft() => setState(() {
        _pointer = null;
        _draft = null;
        _mix = null;
      });

  @override
  Widget build(BuildContext context) {
    final visit = widget.visit;
    final colors = Theme.of(context).colorScheme;
    final ack = visit.appliedMix;
    final draft = _mix?.isCurrent() == true ? _draft : null;
    final preview = draft ?? visit.submittedMixPreview;
    final value = preview ?? ack;
    return Semantics(
      label: 'Crossfader',
      value: ack == null ? 'Position unavailable' : _crossfaderReadback(ack),
      child: LayoutBuilder(
        builder: (context, constraints) {
          const thumbWidth = 10.0;
          final range = constraints.maxWidth - thumbWidth;
          double at(PointerEvent event) {
            final offset = event.localPosition.dx - constraints.maxWidth / 2;
            return offset.abs() <= 1
                ? .5
                : (.5 + offset / range).clamp(0.0, 1.0);
          }

          return MouseRegion(
            cursor: visit.canMix ? SystemMouseCursors.click : MouseCursor.defer,
            child: Listener(
              key: const ValueKey('queue_dj_mix_track'),
              behavior: HitTestBehavior.opaque,
              onPointerDown: (event) {
                if (!_downPointers.add(event.pointer)) return;
                if (_downPointers.length > 1) {
                  // Retire the draft but retain every down contact. Only a
                  // press after the whole overlapping group ends can start one.
                  if (_pointer != null) _clearDraft();
                  return;
                }
                final mix = visit.captureMix();
                if (mix == null ||
                    event.buttons != kPrimaryButton ||
                    range <= 0) {
                  return;
                }
                visit.interruptMixIn();
                setState(() {
                  _pointer = event.pointer;
                  _draft = at(event);
                  _mix = mix;
                });
              },
              onPointerMove: (event) {
                if (event.pointer == _pointer && _mix?.isCurrent() == true) {
                  final value = at(event);
                  if (value != _draft) {
                    visit.interruptMixIn();
                    setState(() => _draft = value);
                  }
                }
              },
              onPointerCancel: (event) {
                _downPointers.remove(event.pointer);
                if (event.pointer == _pointer) _clearDraft();
              },
              onPointerUp: (event) {
                _downPointers.remove(event.pointer);
                if (event.pointer != _pointer) return;
                final mix = _mix;
                _clearDraft();
                mix?.commit(at(event));
              },
              child: SizedBox(
                height: 40,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    SizedBox(
                      width: range,
                      height: 4,
                      child: ColoredBox(color: colors.outlineVariant),
                    ),
                    SizedBox(
                      width: 1,
                      height: 10,
                      child: ColoredBox(color: colors.outline),
                    ),
                    if (value != null)
                      Positioned(
                        left: value * range,
                        child: SizedBox(
                          width: thumbWidth,
                          height: 16,
                          child: ColoredBox(
                            color: preview == null
                                ? colors.onSurface
                                : colors.secondary,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _LoadCell extends StatelessWidget {
  const _LoadCell({
    required this.side,
    required this.cue,
    required this.assigned,
    this.replacing = false,
    required this.load,
  });
  final String side;
  final PlaybackCue cue;
  final bool assigned, replacing;
  final VoidCallback? load;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: assigned
          ? 'Deck $side: ${cue.mediaItem.title}'
          : '${replacing ? 'Replace' : 'Load'} Deck $side: ${cue.mediaItem.title}',
      child: OutlinedButton(
        key: ValueKey('queue_dj_load_${side}_${cue.queueItemId}'),
        onPressed: load,
        style: OutlinedButton.styleFrom(
          fixedSize: const Size(40, 40),
          minimumSize: const Size(40, 40),
          padding: EdgeInsets.zero,
          side: assigned
              ? BorderSide(color: colors.primary)
              : BorderSide(color: colors.outlineVariant),
        ),
        child: Text(
          side,
          key: assigned
              ? ValueKey('queue_dj_assignment_${side}_${cue.queueItemId}')
              : null,
          style: assigned ? TextStyle(color: colors.primary) : null,
        ),
      ),
    );
  }
}

class _HotCueBank extends StatefulWidget {
  const _HotCueBank({
    super.key,
    required this.side,
    required this.cues,
    required this.inputCurrent,
  });

  final String side;
  final MacosSignedQueueHotCues? cues;
  final bool Function() inputCurrent;

  @override
  State<_HotCueBank> createState() => _HotCueBankState();
}

class _HotCueBankState extends State<_HotCueBank> {
  bool Function()? _clearScope;
  int _modeRevision = 0;
  DesktopDjBeatGrid? _grid;
  (bool, bool) _directions = (false, false);

  (bool, bool) _readDirections() {
    final frame = widget.cues?.loopCursor.value;
    if (frame == null) return (false, false);
    return (
      _grid?.jumpAt(frame, forward: false) != null,
      _grid?.jumpAt(frame, forward: true) != null,
    );
  }

  void _onFrame() {
    if (_grid == null) return;
    final next = _readDirections();
    if (next != _directions) setState(() => _directions = next);
  }

  void _refresh() => setState(() {});

  @override
  void initState() {
    super.initState();
    widget.cues?.addListener(_refresh);
    widget.cues?.loopCursor.addListener(_onFrame);
  }

  @override
  void dispose() {
    // ObjectKey(cues) gives the bank a new state on assignment replacement.
    widget.cues?.removeListener(_refresh);
    widget.cues?.loopCursor.removeListener(_onFrame);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), cues = widget.cues, side = widget.side;
    final slot = side == 'A' ? DesktopDjSlot.a : DesktopDjSlot.b;
    final published = context.select<DesktopDjBeatGrids?, DesktopDjBeatGrid?>(
        (g) => g?.forSlot(slot));
    final jumps = cues?.supportsBeatJump == true;
    final command = jumps && published != null
        ? context.read<DesktopDjBeatGrids?>()?.commandForSlot?.call(slot)
        : null;
    final grid =
        command != null && command.key == published?.key ? published : null;
    _grid = grid;
    _directions = _readDirections();
    final viewCurrent = widget.inputCurrent;
    final mode = _modeRevision;
    bool inputCurrent() => mounted && viewCurrent() && mode == _modeRevision;
    const count = MacosSignedQueueHotCues.padCount;
    final anyMarked = List.generate(
      count,
      (i) => i + 1,
    ).any((i) => cues?.hasCue(i) == true);
    if (!anyMarked || _clearScope?.call() == false) _clearScope = null;
    final clear = _clearScope != null;
    final canClear = anyMarked &&
        List.generate(count, (i) => i + 1).any(
          (i) =>
              cues?.action(i, clear: true, inputCurrent: inputCurrent) != null,
        );
    void setClear(bool enabled) => setState(() {
          ++_modeRevision;
          _clearScope = enabled ? viewCurrent : null;
        });
    final style = OutlinedButton.styleFrom(
      padding: EdgeInsets.zero,
      minimumSize: Size.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      shape: const RoundedRectangleBorder(),
      textStyle: theme.textTheme.labelSmall,
    );
    Widget jump(bool forward) {
      final direction = forward ? 'forward' : 'back';
      final label = 'Jump $direction 4 beats on Deck $side';
      final action = grid == null || command == null || clear
          ? null
          : cues?.beatJumpAction(
              inputCurrent: inputCurrent,
              grid: command,
              extent: grid.extent,
              targetAt: (frame) => grid.jumpAt(frame, forward: forward),
            );
      return Padding(
        padding: const EdgeInsets.fromLTRB(3, 1, 0, 1),
        child: SizedBox(
          width: 36,
          height: 34,
          child: Tooltip(
            key: ValueKey((grid, cues?.jumpTraversal, mode, forward)),
            excludeFromSemantics: true,
            message: label,
            child: OutlinedButton(
              key: ValueKey('queue_dj_jump_${side}_$direction'),
              style: style,
              onPressed: action,
              child: Text(forward ? '+4' : '−4', semanticsLabel: label),
            ),
          ),
        ),
      );
    }

    Widget pad(int number) {
      final marked = cues?.hasCue(number) == true;
      final label =
          '${clear ? 'Clear' : marked ? 'Recall' : 'Set'} Hot Cue $number for Deck $side';
      final action = cues?.action(
        number,
        clear: clear,
        inputCurrent: inputCurrent,
      );
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(0, 1, 3, 1),
          child: SizedBox(
            height: 34,
            child: Tooltip(
              message: label,
              child: Semantics(
                label: label,
                selected: marked,
                child: OutlinedButton(
                  key: ValueKey('queue_dj_hot_cue_${side}_$number'),
                  style: marked
                      ? style.copyWith(
                          backgroundColor: WidgetStatePropertyAll(
                            theme.colorScheme.primaryContainer,
                          ),
                        )
                      : style,
                  onPressed: action == null
                      ? null
                      : () {
                          if (!inputCurrent()) return;
                          action();
                          if (clear) setClear(false);
                        },
                  child: ExcludeSemantics(child: Text('$number')),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('Hot cue', style: theme.textTheme.labelSmall),
            const Spacer(),
            if (cues?.available == true)
              SizedBox(
                height: 17,
                child: TextButton(
                  key: ValueKey('queue_dj_hot_cue_clear_$side'),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                    textStyle: theme.textTheme.labelSmall,
                  ),
                  onPressed: clear || canClear
                      ? () {
                          if (inputCurrent()) setClear(!clear);
                        }
                      : null,
                  child: Text(clear ? 'Cancel clear' : 'Clear…'),
                ),
              ),
            if (jumps && !clear) ...[
              const SizedBox(width: 6),
              Text('Jump', style: theme.textTheme.labelSmall),
            ],
          ],
        ),
        for (var row = 0; row < 2; ++row)
          Row(
            children: [
              for (var col = 1; col <= 4; ++col) pad(row * 4 + col),
              if (jumps) jump(row == 1),
            ],
          ),
      ],
    );
  }
}

class _TransportCueCell extends StatefulWidget {
  const _TransportCueCell(
      {required this.side, required this.inputCurrent, required this.control});
  final String side;
  final bool Function() inputCurrent;
  final MacosSignedQueueTransportCue? control;

  @override
  State<_TransportCueCell> createState() => _TransportCueCellState();
}

class _TransportCueCellState extends State<_TransportCueCell> {
  int? _pointer;
  PhysicalKeyboardKey? _key;
  bool _focused = false;
  VoidCallback? _release;

  void _begin(VoidCallback? Function()? press,
      {int? pointer, PhysicalKeyboardKey? key}) {
    if (_release != null) return;
    final release = press?.call();
    if (release == null) return;
    setState(() {
      _pointer = pointer;
      _key = key;
      _release = release;
    });
  }

  void _end() {
    final release = _release;
    _release = null;
    _pointer = null;
    _key = null;
    release?.call();
  }

  @override
  void didUpdateWidget(covariant _TransportCueCell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.control, widget.control)) _end();
  }

  @override
  void dispose() {
    _end();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final press = widget.control?.pressAction(widget.inputCurrent);
    final held = widget.control?.held == true;
    final theme = Theme.of(context);
    // A rolling deck's press can finish without an audition. Unlike a real
    // finger or key, a semantic latch then has no outstanding contact to end.
    if (_pointer == null && _key == null && widget.control?.blocking != true) {
      _release = null;
    }
    final semanticRelease = _pointer == null && _key == null ? _release : null;
    final enabled = press != null || _release != null || held;
    return Focus(
        canRequestFocus: enabled || _focused,
        includeSemantics: false,
        onFocusChange: (focused) {
          if (!focused && _key != null) _end();
          if (mounted) setState(() => _focused = focused);
        },
        onKeyEvent: (_, event) {
          if (event is KeyUpEvent && _key == event.physicalKey) {
            _end();
            return KeyEventResult.handled;
          }
          if (event.logicalKey != LogicalKeyboardKey.space &&
              event.logicalKey != LogicalKeyboardKey.enter &&
              event.logicalKey != LogicalKeyboardKey.numpadEnter) {
            return KeyEventResult.ignored;
          }
          if (event is KeyDownEvent) _begin(press, key: event.physicalKey);
          return KeyEventResult.handled;
        },
        child: Semantics(
          button: true,
          enabled: enabled,
          focusable: enabled,
          focused: _focused,
          selected: held,
          label: 'Transport CUE Deck ${widget.side}',
          hint: semanticRelease != null
              ? 'Activate to release'
              : press != null
                  ? 'Activate to press, then activate again to release'
                  : null,
          onTap: semanticRelease != null
              ? () {
                  if (identical(_release, semanticRelease)) setState(_end);
                }
              : press == null
                  ? null
                  : () => _begin(press),
          onDidLoseAccessibilityFocus: () {
            if (_pointer == null && _key == null && _release != null) {
              setState(_end);
            }
          },
          child: Listener(
            key: ValueKey('queue_dj_cue_${widget.side}'),
            behavior: HitTestBehavior.opaque,
            onPointerDown: (event) {
              if (event.buttons == kPrimaryButton) {
                _begin(press, pointer: event.pointer);
              }
            },
            onPointerUp: (event) {
              if (_pointer == event.pointer) _end();
            },
            onPointerCancel: (event) {
              if (_pointer == event.pointer) _end();
            },
            child: Container(
              height: 34,
              margin: const EdgeInsets.fromLTRB(0, 1, 3, 1),
              decoration: BoxDecoration(
                color: held ? theme.colorScheme.primaryContainer : null,
                border: Border.all(
                    color: _focused
                        ? theme.colorScheme.primary
                        : theme.colorScheme.outlineVariant),
              ),
              alignment: Alignment.center,
              child: Text('CUE',
                  style: theme.textTheme.labelSmall?.copyWith(
                      color: held
                          ? theme.colorScheme.onPrimaryContainer
                          : press == null
                              ? theme.disabledColor
                              : theme.colorScheme.primary)),
            ),
          ),
        ));
  }
}

class _LoopBank extends StatefulWidget {
  const _LoopBank(
      {super.key,
      required this.side,
      required this.cues,
      required this.inputCurrent});
  final String side;
  final MacosSignedQueueHotCues? cues;
  final bool Function() inputCurrent;

  @override
  State<_LoopBank> createState() => _LoopBankState();
}

class _LoopBankState extends State<_LoopBank> {
  // The console can remount inside a scroll view on resize. Retain just the
  // next choice for that exact deck bank, never a grid or command callback.
  static final _sizes = Expando<SignedQueueLoopSize>();
  int _revision = 0;
  DesktopDjBeatGrid? _grid;
  SignedQueueLoopSize? _largest;

  @override
  void initState() {
    super.initState();
    widget.cues?.loopCursor.addListener(_onFrame);
  }

  @override
  void dispose() {
    widget.cues?.loopCursor.removeListener(_onFrame);
    super.dispose();
  }

  void _onFrame() {
    final largest = _grid?.largestLoopAt(widget.cues?.loopCursor.value);
    if (largest != _largest) setState(() => _largest = largest);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final side = widget.side, bank = widget.cues;
    if (bank == null || !bank.supportsManualLoops) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Loop', style: theme.textTheme.labelSmall),
        const _DisabledCells(['IN', 'OUT', '4 BEAT', 'EXIT']),
      ]);
    }
    final slot = side == 'A' ? DesktopDjSlot.a : DesktopDjSlot.b;
    final grid = context.select<DesktopDjBeatGrids?, DesktopDjBeatGrid?>(
        (g) => g?.forSlot(slot));
    final command = grid != null
        ? context.read<DesktopDjBeatGrids?>()?.commandForSlot?.call(slot)
        : null;
    _grid = command == null ? null : grid;
    _largest = _grid?.largestLoopAt(bank.loopCursor.value);
    final size = _sizes[bank] ?? SignedQueueLoopSize.four;
    final revision = _revision, inputCurrent = widget.inputCurrent;
    final colors = theme.colorScheme;
    bool current() => mounted && revision == _revision && inputCurrent();

    VoidCallback? range(SignedQueueLoopSize choice) =>
        bank.loopAction(SignedQueueLoopAction.range,
            inputCurrent: inputCurrent, grid: command, size: choice);

    Widget choice(SignedQueueLoopSize option) {
      final selected = option == size, enabled = range(option) != null;
      final beats = option.beats;
      return Expanded(
          child: Semantics(
        selected: selected,
        child: Tooltip(
          message:
              'Deck $side next loop: $beats ${beats == 1 ? 'beat' : 'beats'}',
          child: TextButton(
            key: ValueKey('queue_dj_loop_${side}_size_$beats'),
            style: TextButton.styleFrom(
              padding: EdgeInsets.zero,
              minimumSize: const Size(0, 22),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: const RoundedRectangleBorder(),
              textStyle: theme.textTheme.labelSmall,
              backgroundColor: selected ? colors.secondary : null,
            ).copyWith(
              side: WidgetStateProperty.resolveWith((states) =>
                  states.contains(WidgetState.focused)
                      ? BorderSide(color: colors.onSurface, width: 2)
                      : BorderSide.none),
              foregroundColor: WidgetStateProperty.resolveWith((states) {
                if (!enabled) return theme.disabledColor;
                if (selected) return colors.onSecondary;
                return states.isEmpty ? colors.onSurface : null;
              }),
            ),
            onPressed: !enabled
                ? null
                : () {
                    if (!selected && current() && range(option) != null) {
                      setState(() {
                        _sizes[bank] = option;
                        _revision++;
                      });
                    }
                  },
            child: Text('$beats'),
          ),
        ),
      ));
    }

    Widget cell(String label, SignedQueueLoopAction action) {
      final isRange = action == SignedQueueLoopAction.range;
      final press = isRange
          ? range(size)
          : bank.loopAction(action, inputCurrent: inputCurrent);
      final selected = switch (action) {
        SignedQueueLoopAction.markIn => bank.hasLoopIn,
        SignedQueueLoopAction.markOut => bank.looping,
        _ => false,
      };
      return Expanded(
          child: Padding(
        padding: const EdgeInsets.fromLTRB(0, 1, 3, 1),
        child: SizedBox(
            height: 34,
            child: Semantics(
              label: 'Deck $side Loop $label',
              selected: selected,
              child: OutlinedButton(
                key: ValueKey(
                    'queue_dj_loop_${side}_${isRange ? size.name : action.operation}'),
                style: OutlinedButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    shape: const RoundedRectangleBorder(),
                    textStyle: theme.textTheme.labelSmall,
                    backgroundColor:
                        selected ? theme.colorScheme.primaryContainer : null),
                onPressed: isRange && press != null
                    ? () {
                        if (current()) press();
                      }
                    : press,
                child: Text(label,
                    textAlign: TextAlign.center,
                    style: isRange ? const TextStyle(height: 1.08) : null),
              ),
            )),
      ));
    }

    return ListenableBuilder(
        listenable: bank,
        builder: (_, __) {
          final refused = bank.refusedLoopSize?.beats;
          return Column(children: [
            Row(children: [
              if (refused == null)
                Text('Loop', style: theme.textTheme.labelSmall)
              else
                Semantics(
                  liveRegion: true,
                  child: Tooltip(
                    message:
                        '$refused ${refused == 1 ? 'beat' : 'beats'} won’t fit in the deck buffer.',
                    child: Text('$refused won’t fit',
                        style: theme.textTheme.labelSmall),
                  ),
                ),
              const SizedBox(width: 4),
              for (final option in SignedQueueLoopSize.values) choice(option),
            ]),
            Row(children: [
              cell('IN', SignedQueueLoopAction.markIn),
              cell('OUT', SignedQueueLoopAction.markOut),
              cell('${size.beats} BEAT', SignedQueueLoopAction.range),
              cell('EXIT', SignedQueueLoopAction.exit),
            ]),
          ]);
        });
  }
}

class _DisabledCells extends StatelessWidget {
  const _DisabledCells(this.labels);
  final List<String> labels;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        for (final label in labels)
          Expanded(
            child: Container(
              height: 34,
              margin: const EdgeInsets.fromLTRB(0, 1, 3, 1),
              decoration: BoxDecoration(
                border: Border.all(color: theme.colorScheme.outlineVariant),
              ),
              child: Center(
                child: Text(
                  label,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.disabledColor,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _SelectedCell extends StatelessWidget {
  const _SelectedCell(this.label, {this.icon});
  final String label;
  final IconData? icon;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      selected: true,
      child: ColoredBox(
        color: colors.primary,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: icon == null ? 10 : 28,
            vertical: 8,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 16, color: colors.onPrimary),
                const SizedBox(width: 8),
              ],
              Text(
                label,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colors.onPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Rule extends StatelessWidget {
  const _Rule({
    super.key,
    this.left = false,
    this.right = false,
    this.bottom = false,
    required this.child,
  });
  final bool left, right, bottom;
  final Widget child;
  @override
  Widget build(BuildContext context) {
    final rule = BorderSide(
      color: Theme.of(context).colorScheme.outlineVariant,
    );
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: Border(
          left: left ? rule : BorderSide.none,
          right: right ? rule : BorderSide.none,
          bottom: bottom ? rule : BorderSide.none,
        ),
      ),
      child: child,
    );
  }
}

Text _label(String text, [TextStyle? style]) =>
    Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
Text? _artist(PlaybackCue cue) => switch (cue.mediaItem.artist) {
      final artist? when artist.isNotEmpty => _label(artist),
      _ => null,
    };
String _clockText(int seconds) {
  String pad(int value) => value.toString().padLeft(2, '0');
  return seconds < 3600
      ? '${seconds ~/ 60}:${pad(seconds % 60)}'
      : '${pad(seconds ~/ 3600)}:${pad(seconds ~/ 60 % 60)}:${pad(seconds % 60)}';
}

Widget _time(BuildContext context, PlaybackCue cue) {
  final seconds = cue.sourceDuration.inSeconds;
  return Text(
    seconds <= 0 ? '—' : _clockText(seconds),
    style: Theme.of(
      context,
    ).textTheme.labelSmall?.copyWith(fontFamily: 'IBM Plex Mono'),
  );
}

Widget _bpm(BuildContext context, PlaybackCue cue) {
  final bpm = cue.tempo.nativeBpm;
  return Text(
    bpm != null && bpm.isFinite && bpm > 0 ? bpm.toStringAsFixed(1) : '—',
    style: Theme.of(
      context,
    ).textTheme.labelSmall?.copyWith(fontFamily: 'IBM Plex Mono'),
  );
}
