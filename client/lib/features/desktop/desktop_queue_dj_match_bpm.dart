part of 'desktop_queue_dj_view.dart';

typedef _MatchDeck = ({
  DesktopDjBeatGrid grid,
  DesktopDjTempoControl control,
  double bpm,
  double rate,
});
typedef _MatchPair = ({int epoch, _MatchDeck a, _MatchDeck b});

extension _MatchBpm on _DesktopQueueDjViewState {
  _MatchDeck? _matchDeck(DesktopDjSlot slot, DesktopDjBeatGrids grids) {
    final owner = widget.visit;
    final source = owner.waveformSource(slot);
    final grid = grids.forSlot(slot);
    if (source == null ||
        grid == null ||
        !grid.matches(source.key, source.extent)) {
      return null;
    }
    // Only the authenticated, byte-bound timing read grants commands. A
    // presentation grid or an occurrence's compact BPM alone is insufficient.
    final grant = grids.commandForSlot?.call(slot);
    if (grant == null || grant.key != source.key || !grant.current()) {
      return null;
    }
    final cue = slot == DesktopDjSlot.a ? owner.a : owner.b;
    final tempo = cue?.tempo ?? owner.libraryTempo(slot);
    if (tempo == null ||
        !tempo.hasReliableBpm ||
        (tempo.bpmConfidence ?? 0) > 1) {
      return null;
    }
    final bpm = tempo.nativeBpm!;
    final capture = (source.key, _flx4Visit);
    final control = _deckTempos[slot]!.value;
    final rate = _deckRates[slot]!.value;
    final cursor = _deckCursors[slot]!.value;
    final motion = _deckJogs[slot]!.value;
    if (control?.$1 != capture ||
        control?.$2?.tempoSequence == null ||
        rate?.$1 != capture ||
        rate?.$2 == null ||
        cursor?.$1 != capture ||
        cursor?.$2 == null ||
        motion?.$1 != capture ||
        motion?.$2 != null) {
      return null;
    }
    // Check cadence, not phase. Average the longest available local span
    // (at least two intervals). Allow 2% marker jitter, never octave folding.
    final size = grid.largestLoopAt(cursor!.$2);
    if (size == null || size.beats < 2) return null;
    final span = grant.rangeAt(cursor.$2!, size);
    if (span == null) return null;
    final measured =
        60 * size.beats * source.extent.rateHz / (span.end - span.start);
    if ((measured - bpm).abs() > .02 * bpm) return null;
    return (grid: grid, control: control!.$2!, bpm: bpm, rate: rate!.$2!);
  }

  _MatchPair? _pair(DesktopDjBeatGrids? grids) {
    if (!mounted ||
        !_ownsFLX4Route ||
        widget.visit.structureBusy ||
        grids?.commandForSlot == null ||
        grids?.a == null ||
        grids?.b == null) {
      return null;
    }
    final a = _matchDeck(DesktopDjSlot.a, grids!);
    final b = _matchDeck(DesktopDjSlot.b, grids);
    if (a == null ||
        b == null ||
        a.grid.key.output != b.grid.key.output ||
        a.grid.key.outputEpoch != b.grid.key.outputEpoch) {
      return null;
    }
    return (epoch: _flx4Visit, a: a, b: b);
  }

  bool _editing(_MatchPair pair, DesktopDjSlot slot) {
    final target = slot == DesktopDjSlot.a ? pair.a : pair.b;
    return _manualTempo[slot]!.value?.$1 == (target.grid.key, pair.epoch);
  }

  Future<void> _submitMatch(
      _MatchPair pair, DesktopDjSlot slot, double speed) async {
    bool current() =>
        mounted &&
        !_editing(pair, slot) &&
        _pair(context.read<DesktopDjBeatGrids?>()) == pair;
    if (!current() || _matchPending.value?.$1 == pair) return;
    final request = (pair, slot, Object());
    _matchPending.value = request;
    _matchStarts[slot]!.value++;
    final target = slot == DesktopDjSlot.a ? pair.a : pair.b;
    try {
      for (var attempt = 0; attempt < 8; attempt++) {
        if (_matchPending.value != request || !current()) return;
        final result = await widget.visit.playback.setDesktopDjTempo(
            target.grid.key, speed,
            expectedTempoSequence: target.control.tempoSequence!);
        // Submission is not a rate ACK. Only the ordinary live samples can
        // change the displayed tempo. Retry only an explicit busy refusal.
        if (result != DesktopDjTempoResult.pending) return;
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
    } finally {
      if (mounted && _matchPending.value == request) _matchPending.value = null;
    }
  }

  Widget _matchButton(DesktopDjSlot slot) {
    final side = slot.name.toUpperCase();
    final peer = slot == DesktopDjSlot.a ? 'B' : 'A';
    return SizedBox(
      width: 90,
      height: 34,
      child: DesktopQueueDjControlRegion(
        child: Consumer<DesktopDjBeatGrids?>(builder: (context, grids, _) {
          // Cursor motion can cross the last usable interval. Only replace
          // the button when its command or availability actually changes.
          (_MatchPair?, bool)? previous;
          late Widget button;
          return ListenableBuilder(
            listenable: Listenable.merge([
              _matchPending,
              _manualTempo[slot]!,
              if (grids?.a != null && grids?.b != null) ...[
                ..._deckTempos.values,
                ..._deckRates.values,
                ..._deckJogs.values,
                ..._deckCursors.values,
              ],
            ]),
            builder: (context, _) {
              final pair = _pair(grids);
              final pending = pair != null &&
                  (pair == _matchPending.value?.$1 || _editing(pair, slot));
              if (previous == (pair, pending)) return button;
              previous = (pair, pending);
              VoidCallback? press;
              var hint = 'Both decks need verified tempo and beat timing';
              if (pair != null) {
                final (target, reference) = slot == DesktopDjSlot.a
                    ? (pair.a, pair.b)
                    : (pair.b, pair.a);
                final speed = reference.bpm * reference.rate / target.bpm;
                if (!speed.isFinite ||
                    speed < target.control.minSpeed ||
                    speed > target.control.maxSpeed) {
                  hint = 'Deck $peer BPM is outside Deck $side’s tempo range';
                } else if (pending) {
                  hint = 'Requesting tempo change';
                } else {
                  hint =
                      'Match Deck $side to Deck $peer once. Changes pitch without aligning beats.';
                  press = () => unawaited(_submitMatch(pair, slot, speed));
                }
              }
              button = Tooltip(
                key: ValueKey(pair),
                message: hint,
                child: OutlinedButton(
                  key: ValueKey('queue_dj_match_bpm_$side'),
                  style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
                  onPressed: press,
                  child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('Match BPM',
                          semanticsLabel:
                              'Match Deck $side BPM to Deck $peer once')),
                ),
              );
              return button;
            },
          );
        }),
      ),
    );
  }
}
