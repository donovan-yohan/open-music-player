import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/api/api_client.dart';
import '../../core/api/radio_recommendations.dart';
import '../../core/download/download_state.dart';
import '../../core/audio/library_deck_source.dart';
import '../../core/engine/signed_queue_browse.dart';
import 'desktop_queue_dj_browse.dart';
import '../../core/engine/tempo_automation.dart';
import '../../core/audio/signed_audio_url_service.dart';
import '../../core/auth/auth_state.dart';
import '../../core/network/connectivity_service.dart';
import '../../core/services/library_service.dart';
import '../../core/services/playlist_service.dart';
import '../../shared/models/playlist.dart';
import '../../core/storage/secure_storage.dart';
import '../../shared/models/track.dart';
import '../../shared/widgets/track_tile.dart';
import '../../shared/widgets/song_list_item.dart';

part 'desktop_queue_dj_recommendations.dart';

enum _Qualification { none, checking, unavailable }

enum _PageAction { previous, next }

/// Owned Library search and paged saved playlists inside the DJ console.
/// Browsing never selects a Queue occurrence or acquires audio.

class DesktopQueueDjLibrary extends StatefulWidget {
  const DesktopQueueDjLibrary({
    super.key,
    required this.active,
    this.playlists = false,
    this.mix,
    this.dismissals,
    this.structureBusy,
    this.browser,
    this.nextTab,
    required this.loadA,
    required this.loadB,
    required this.replaceA,
    required this.replaceB,
  }) : assert(mix == null || (!playlists && dismissals != null));

  final bool Function() active;
  final bool playlists;
  final DesktopDjMix? mix;
  final DesktopDjDismissals? dismissals;
  final bool Function()? structureBusy;
  final DesktopDjBrowseInput? browser;
  final VoidCallback? nextTab;
  final ValueChanged<LibraryDeckSource>? loadA, loadB;
  final bool replaceA, replaceB;

  @override
  State<DesktopQueueDjLibrary> createState() => _DesktopQueueDjLibraryState();
}

class _DesktopQueueDjLibraryState extends State<DesktopQueueDjLibrary> {
  static const _limit = 20;
  final _scroll = ScrollController(keepScrollOffset: false);
  List<GlobalKey> _crateKeys = const [];
  int _crateIndex = -1, _offset = 0, _selectedPosition = 0;
  _PageAction? _pageFocus;
  final _editor = TextEditingController();
  ApiClient? _api;
  AuthState? _auth;
  ConnectivityService? _connectivity;
  AuthSessionScope? _scope;
  int? _authRevision;
  int _queryRevision = 0, _selectionRevision = 0;
  bool _online = true, _loading = false, _failed = false;
  Timer? _debounce;
  List<Track> _rows = const [];
  List<Track> _ranked = const [];
  Map<int, double> _bpms = const {};
  Set<int> get _hidden => widget.dismissals!._hidden;
  int _total = 0;
  Track? _selected, _qualified;
  Playlist? _crate;
  List<Playlist> _crates = const [];
  _Qualification _qualification = _Qualification.none;
  int get _end => _offset + (_crateList ? _crates.length : _rows.length);
  bool get _previous => _offset > 0;
  bool get _next => _end < _total;
  int get _crateRows => _crates.length + (_previous ? 1 : 0) + (_next ? 1 : 0);

  bool _canPage(_PageAction action) =>
      !_loading && (action == _PageAction.previous ? _previous : _next);

  void _changePage(_PageAction action) {
    if (!_canPage(action)) return;
    setState(() {
      _offset = action == _PageAction.previous
          ? (_offset - _limit).clamp(0, _offset)
          : _end;
      _scheduleRead(Duration.zero);
    });
  }

  void _openCrateRow(int index) {
    if (index < 0 || index >= _crateKeys.length) return;
    final i = index - (_previous ? 1 : 0);
    if (i >= 0 && i < _crates.length) {
      _openCrate(_crates[i]);
      return;
    }
    _changePage(i < 0 ? _PageAction.previous : _PageAction.next);
  }

  bool get _crateList => widget.playlists && _crate == null;

  @override
  void didUpdateWidget(DesktopQueueDjLibrary oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Two tab changes before a frame can leave the same keyed State mounted.
    if (oldWidget.mix != widget.mix) {
      _scheduleRead(const Duration(milliseconds: 300));
    } else if (oldWidget.playlists != widget.playlists ||
        (!oldWidget.active() && widget.active())) {
      _sync(replaced: true);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final api = context.watch<ApiClient?>();
    final auth = context.watch<AuthState?>();
    final connectivity = context.watch<ConnectivityService?>();
    final replaced = !identical(_api, api) || !identical(_auth, auth);
    if (!identical(_api, api)) {
      _api?.authSessionChanges.removeListener(_sessionChanged);
      _api = api;
      _api?.authSessionChanges.addListener(_sessionChanged);
    }
    _auth = auth;
    _connectivity = connectivity;
    _sync(replaced: replaced);
  }

  void _sessionChanged() {
    if (mounted) setState(_sync);
  }

  void _sync({bool replaced = false}) {
    final auth = _auth, api = _api;
    final scope = auth?.isAuthenticated == true &&
            auth?.isBiometricLocked == false &&
            auth?.isLoading == false
        ? api?.captureAuthSession()
        : null;
    final revision = auth?.sessionRevision;
    final online = _connectivity?.isOnline != false;
    final retired =
        replaced || scope?.epoch != _scope?.epoch || revision != _authRevision;
    if (!retired && online == _online) return;
    widget.dismissals?._bind((api, auth, scope?.epoch, revision));
    _scope = scope;
    _authRevision = revision;
    _online = online;
    if (retired) {
      _editor.clear();
      _crate = null;
      _offset = 0;
    }
    _scheduleRead(Duration.zero);
  }

  bool get _unsupportedTempo {
    final bpm = widget.mix?.bpm;
    return bpm != null && !RadioRecommendations.validMixBpm(bpm);
  }

  void _scheduleRead(Duration delay) {
    widget.browser?.retire();
    _crateIndex = -1;
    _pageFocus = null;
    final request = ++_queryRevision;
    _debounce?.cancel();
    _rows = _ranked = const [];
    _bpms = const {};
    _total = 0;
    _selected = _qualified = null;
    _crates = const [];
    _crateKeys = const [];
    _qualification = _Qualification.none;
    _failed = false;
    final api = _api, scope = _scope, auth = _auth;
    final revision = _authRevision;
    final term = _editor.text.trim();
    final offset = _offset;
    final mix = widget.mix;
    if (mix != null && (mix.anchor == null || _unsupportedTempo)) {
      _loading = false;
      return;
    }
    _loading = api != null && scope != null && _online;
    if (api == null || scope == null || auth == null || !_online) return;
    bool current() =>
        mounted &&
        widget.active() &&
        request == _queryRevision &&
        identical(_api, api) &&
        identical(_auth, auth) &&
        _connectivity?.isOnline != false &&
        _ownerCurrent(api, scope, auth, revision);
    _debounce = Timer(delay, () async {
      if (!current()) return;
      try {
        if (mix != null) {
          final suggestions = await RadioRecommendations(api).forPlaylist(
            mode: SongRadioMode.mix,
            trackIdsNewestFirst: [
              mix.anchor!,
              if (mix.peer case final peer?) peer
            ],
            mixBpm: mix.bpm,
            stillCurrent: current,
          );
          if (!current()) return;
          // Radio supplies rank and BPM, not artwork or a Library revision.
          // Hydrate at most one five-song page and preserve server order.
          final service = LibraryService(api);
          final tracks = await Future.wait(suggestions.map((suggestion) =>
              api.inAuthSession(
                  scope, () => service.getExactDeckTrack(suggestion.id))));
          if (!current()) return;
          setState(() {
            _ranked = tracks.whereType<Track>().toList();
            _bpms = {for (final song in suggestions) song.id: song.bpm!};
            _filterRecommendations();
            _loading = false;
          });
          return;
        }
        if (widget.playlists) {
          final service = PlaylistService.forDeckPicker(api: api);
          final crate = _crate;
          if (crate == null) {
            final page = await api.inAuthSession(
                scope,
                () => service.getPlaylists(
                    limit: _limit, offset: offset, q: term));
            if (!current()) return;
            if (page.offset != offset ||
                page.playlists.length > _limit ||
                page.total < 0 ||
                (page.playlists.isEmpty && offset < page.total) ||
                page.playlists.any((p) => p.id <= 0) ||
                page.playlists.map((p) => p.id).toSet().length !=
                    page.playlists.length) {
              throw const FormatException('Invalid playlist list');
            }
            setState(() {
              _crates = page.playlists;
              _total = page.total;
              _crateKeys = List.generate(_crateRows, (_) => GlobalKey());
              _loading = false;
            });
          } else {
            final detail = await api.inAuthSession(
                scope, () => service.getPlaylist(crate.id));
            if (!current()) return;
            if (detail.id != crate.id ||
                detail.tracks == null ||
                detail.tracks!.any((t) => t.id <= 0)) {
              throw const FormatException('Invalid playlist');
            }
            setState(() {
              _crate = detail;
              _rows = detail.tracks!;
              _total = _rows.length;
              _loading = false;
            });
          }
          return;
        }
        final page = await api.inAuthSession(
          scope,
          () => LibraryService(api).getLibraryPage(
            limit: _limit,
            offset: offset,
            requirePageBounds: true,
            query: term,
            fields: LibraryService.deckListFields,
          ),
        );
        if (!current()) return;
        if (page.tracks.any((row) => row.id <= 0) ||
            page.tracks.map((row) => row.id).toSet().length !=
                page.tracks.length) {
          throw const FormatException('Invalid Library page');
        }
        setState(() {
          _rows = List.unmodifiable(page.tracks);
          _total = page.total;
          _loading = false;
        });
      } catch (_) {
        if (current()) {
          setState(() {
            _failed = true;
            _loading = false;
          });
        }
      }
    });
  }

  void _filterRecommendations() {
    _rows = _ranked.where((row) => !_hidden.contains(row.id)).toList();
    _total = _rows.length;
    _selected = _qualified = null;
    ++_selectionRevision;
    widget.browser?.retire();
  }

  static bool _ownerCurrent(ApiClient api, AuthSessionScope scope,
          AuthState auth, int? revision) =>
      auth.isAuthenticated &&
      !auth.isBiometricLocked &&
      !auth.isLoading &&
      auth.sessionRevision == revision &&
      api.acceptsAuthSession(scope);

  void _openCrate(Playlist? crate) => setState(() {
        _crate = crate;
        _scheduleRead(Duration.zero);
      });

  // Like the playlist picker, a turn beyond the tracks highlights a page
  // action. Only Open follows it; Load must never use the last track instead.
  void _turnTracks(int steps) {
    final count = _rows.length;
    if (_loading || (count == 0 && (widget.playlists || !_previous))) return;
    final index = switch (_pageFocus) {
      _PageAction.previous => -1,
      _PageAction.next => count,
      null =>
        _selected == null ? (steps < 0 ? count : -1) : _selectedPosition - 1,
    };
    final next = (index + steps).clamp(!widget.playlists && _previous ? -1 : 0,
        !widget.playlists && _next ? count : count - 1);
    if (next >= 0 && next < count) {
      _selectRow(next);
      DesktopDjBrowseInput.reveal(
          _scroll, next, SongListItem.fullArtworkExtent(context));
      return;
    }
    final action = next < 0 ? _PageAction.previous : _PageAction.next;
    if (_pageFocus == action) return;
    widget.browser?.retire();
    setState(() {
      ++_selectionRevision;
      _selected = _qualified = null;
      _pageFocus = action;
    });
  }

  void _selectRow(int index) {
    final row = _rows[index];
    // A second click on the very same row isn't a new occurrence. Preserve a
    // held Load contact; only retry an explicitly unavailable playlist pick.
    if (identical(_selected, row) &&
        (_qualified != null ||
            !widget.playlists ||
            _qualification == _Qualification.checking)) {
      return;
    }
    final api = _api, scope = _scope, auth = _auth, account = _authRevision;
    if (api == null || scope == null || auth == null || !widget.active()) {
      return;
    }
    final request = _queryRevision;
    widget.browser?.retire();
    final selection = ++_selectionRevision;
    setState(() {
      _pageFocus = null;
      _selected = row;
      _selectedPosition = index + 1;
      _qualified = widget.playlists ? null : row;
      _qualification =
          widget.playlists ? _Qualification.checking : _Qualification.none;
    });
    if (!widget.playlists) return;
    bool current() =>
        mounted &&
        widget.active() &&
        selection == _selectionRevision &&
        request == _queryRevision &&
        identical(_selected, row) &&
        identical(_api, api) &&
        identical(_auth, auth) &&
        _ownerCurrent(api, scope, auth, account) &&
        _connectivity?.isOnline != false;
    // Playlist membership is a browse location, not an audio grant. Only the
    // selected occurrence asks the signed Library owner for its exact row.
    () async {
      Track? qualified;
      try {
        final track = await api.inAuthSession(
            scope, () => LibraryService(api).getExactDeckTrack(row.id));
        if (track != null &&
            parsePlaybackRevision(track.librarySourceRevision) != null &&
            (track.durationMs ?? 0) > 0 &&
            (track.fileSizeBytes ?? 0) > 0) {
          qualified = track;
        }
      } catch (_) {/* A playlist track need not be in the current Library. */}
      if (current()) {
        setState(() {
          _qualified = qualified;
          _qualification = qualified == null
              ? _Qualification.unavailable
              : _Qualification.none;
        });
      }
    }();
  }

  LibraryDeckSource? _captureSelection() {
    final selected = _selected,
        row = _qualified,
        api = _api,
        scope = _scope,
        auth = _auth;
    final revision = parsePlaybackRevision(row?.librarySourceRevision);
    final duration = row?.durationMs, size = row?.fileSizeBytes;
    if (row == null ||
        api == null ||
        scope == null ||
        auth == null ||
        revision == null ||
        duration == null ||
        duration <= 0 ||
        size == null ||
        size <= 0) {
      return null;
    }
    final account = _authRevision;
    final query = _queryRevision, selection = _selectionRevision;
    // Owner validity survives switching tabs after ACK. Pending admission also
    // requires the exact row and selection in this active, mounted browser.
    bool ownerCurrent() => _ownerCurrent(api, scope, auth, account);
    bool selectionCurrent() =>
        mounted &&
        widget.active() &&
        identical(_api, api) &&
        identical(_auth, auth) &&
        _connectivity?.isOnline != false &&
        ownerCurrent() &&
        query == _queryRevision &&
        selection == _selectionRevision &&
        identical(_selected, selected) &&
        identical(_qualified, row);
    if (!selectionCurrent()) return null;
    return LibraryDeckSource(
      trackId: row.id,
      playlistLocation: _crate == null
          ? null
          : (
              playlistId: _crate!.id,
              name: _crate!.name,
              position: _selectedPosition
            ),
      title: row.title,
      artist: row.artist,
      durationMs: duration,
      tempo: row.analysis == null
          ? ClipTempoMetadata.empty
          : ClipTempoMetadata.fromTrackAnalysis(row.analysis!),
      sizeBytes: size,
      libraryRevision: revision,
      api: api,
      scope: scope,
      ownerCurrent: ownerCurrent,
      selectionCurrent: selectionCurrent,
    );
  }

  @override
  void dispose() {
    _api?.authSessionChanges.removeListener(_sessionChanged);
    _debounce?.cancel();
    _scroll.dispose();
    _editor.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final source = _captureSelection();
    // Keep the rendered action as well as the rendered selection. Reading
    // widget.loadA at tap time could rebind an old callback to a new host.
    final loadA = widget.loadA, loadB = widget.loadB;
    final revision = _queryRevision;
    final selection = _selectionRevision;
    final loading = _loading;
    final mix = widget.mix;
    final rows = _rows, crates = _crates, crateIndex = _crateIndex;
    final api = _api, scope = _scope, auth = _auth, account = _authRevision;
    bool tabCurrent() => mounted && widget.active();
    bool pageCurrent() =>
        tabCurrent() &&
        (mix == null ||
            (api != null &&
                scope != null &&
                auth != null &&
                _ownerCurrent(api, scope, auth, account) &&
                _connectivity?.isOnline != false)) &&
        revision == _queryRevision &&
        identical(rows, _rows);

    // The settled Mix remains visible while a load joins. Disable selection
    // too: a tap on a disabled Hide button can reach the enclosing row.
    bool pageEditable() =>
        pageCurrent() && widget.structureBusy?.call() != true;
    VoidCallback? pageAction(VoidCallback action) {
      if (widget.structureBusy?.call() == true) return null;
      return () {
        if (pageEditable()) action();
      };
    }

    VoidCallback? refresh() =>
        pageAction(() => setState(() => _scheduleRead(Duration.zero)));

    Widget songRow(BuildContext context, int index) {
      final row = rows[index];
      final draggable = mix != null &&
          (loadA != null || loadB != null) &&
          parsePlaybackRevision(row.librarySourceRevision) != null &&
          (row.fileSizeBytes ?? 0) > 0 &&
          (row.durationMs ?? 0) > 0;
      final tile = Semantics(
        key: ObjectKey(row),
        selected: identical(_selected, row),
        child: ColoredBox(
          color: identical(_selected, row)
              ? Theme.of(context).colorScheme.surfaceContainerHighest
              : Colors.transparent,
          child: TrackTile(
            fullRowArtwork: true,
            title: row.title,
            artist: row.artist,
            album: row.album,
            duration: row.durationMs == null ? '—' : row.formattedDuration,
            coverArtUrl: row.displayArtworkUrl,
            artworkKind: row.artworkKind,
            trailing: mix == null
                ? null
                : Row(mainAxisSize: MainAxisSize.min, children: [
                    if (draggable)
                      const Tooltip(
                          message: 'Drag onto a deck',
                          child: Icon(Icons.drag_indicator, size: 18)),
                    const SizedBox(width: 8),
                    Text('${_bpms[row.id]!.toStringAsFixed(1)} BPM',
                        style: Theme.of(context).textTheme.labelMedium),
                    const SizedBox(width: 12),
                    _RecommendationDownload(
                        key: ObjectKey(row),
                        track: row,
                        current: pageCurrent,
                        // Device signing happens after directory and DB work.
                        // It must never inherit a later account during that wait.
                        start: (downloads) => api!.inAuthSession(
                            scope!, () => downloads.downloadTrack(row))),
                    IconButton(
                        tooltip: 'Hide ${row.title}',
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: pageAction(() => setState(() {
                              _hidden.add(row.id);
                              _filterRecommendations();
                            }))),
                  ]),
            onTap: pageAction(() => _selectRow(index)),
          ),
        ),
      );
      if (!draggable) return tile;
      bool current() => pageEditable() && selection == _selectionRevision;
      void drop(ValueChanged<LibraryDeckSource> load) {
        if (!current()) return;
        _selectRow(index);
        final pick = _captureSelection();
        if (pick != null && identical(_selected, row)) {
          load(pick);
        }
      }

      return Draggable<_RecommendationDrag>(
        key: ObjectKey(row),
        data: _RecommendationDrag(
            current,
            loadA == null ? null : () => drop(loadA),
            loadB == null ? null : () => drop(loadB)),
        maxSimultaneousDrags: 1,
        dragAnchorStrategy: pointerDragAnchorStrategy,
        feedback: Material(
            elevation: 4,
            child: Container(
                constraints: const BoxConstraints(maxWidth: 320),
                padding: const EdgeInsets.all(10),
                child: Text(row.title,
                    maxLines: 1, overflow: TextOverflow.ellipsis))),
        child: tile,
      );
    }

    Widget pageButton(_PageAction action) {
      final previous = action == _PageAction.previous;
      return IconButton(
        key: ValueKey('queue_dj_library_${action.name}'),
        tooltip: previous ? 'Previous Library page' : 'Next Library page',
        isSelected: _pageFocus == action,
        onPressed: _canPage(action)
            ? () {
                if (pageCurrent()) _changePage(action);
              }
            : null,
        icon: Icon(previous ? Icons.chevron_left : Icons.chevron_right),
      );
    }

    void pick(ValueChanged<LibraryDeckSource>? load) {
      if (source != null && source.selectionCurrent()) load?.call(source);
    }

    widget.browser?.publish((
      this,
      revision,
      loading,
      rows,
      crates
    ), (
      selection,
      crateIndex,
      _qualified,
      loadA != null,
      loadB != null
    ), (action, steps) {
      // Tab navigation only needs the current browser, not online row access.
      final current =
          action == SignedQueueBrowseAction.nextTab ? tabCurrent : pageEditable;
      if (!current() ||
          loading != _loading ||
          selection != _selectionRevision) {
        return;
      }
      switch (action) {
        case SignedQueueBrowseAction.nextTab:
          widget.nextTab?.call();
        case SignedQueueBrowseAction.open:
          if (widget.playlists && !_crateList) {
            _openCrate(null);
          } else if (_crateList) {
            _openCrateRow(crateIndex);
          } else if (_pageFocus != null) {
            _changePage(_pageFocus!);
          } else if (_failed) {
            setState(() => _scheduleRead(Duration.zero));
          }
        case SignedQueueBrowseAction.turn:
          if (_crateList) {
            if (_crateKeys.isEmpty) return;
            final next = DesktopDjBrowseInput.movedIndex(
                crateIndex, steps, _crateKeys.length);
            widget.browser?.retire();
            setState(() => _crateIndex = next);
            // A page is bounded (20 playlists plus paging controls). Reveal the
            // selected tile after layout, including wrapped names and subtitles.
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted ||
                  revision != _queryRevision ||
                  _crateIndex != next ||
                  next < 0 ||
                  next >= _crateKeys.length) {
                return;
              }
              final box = _crateKeys[next].currentContext?.findRenderObject();
              if (box == null || !_scroll.hasClients) return;
              for (final policy in [
                ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
                ScrollPositionAlignmentPolicy.keepVisibleAtStart
              ]) {
                _scroll.position.ensureVisible(box, alignmentPolicy: policy);
              }
            });
          } else {
            _turnTracks(steps);
          }
        case SignedQueueBrowseAction.loadA:
          pick(loadA);
        case SignedQueueBrowseAction.loadB:
          pick(loadB);
      }
    });
    if (_scope == null) return const Center(child: Text('Library unavailable'));
    if (!_online) return const Center(child: Text('Library is offline'));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(children: [
          if (mix != null) ...[
            Expanded(
                child: Text(mix.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium)),
            if (_hidden.isNotEmpty)
              TextButton.icon(
                onPressed: pageAction(() => setState(() {
                      _hidden.clear();
                      _filterRecommendations();
                    })),
                icon: const Icon(Icons.undo, size: 18),
                label: const Text('Restore hidden'),
              ),
            IconButton(
                tooltip: 'Refresh recommendations',
                icon: const Icon(Icons.refresh, size: 18),
                onPressed: loading || _unsupportedTempo ? null : refresh()),
          ] else if (widget.playlists && !_crateList)
            Expanded(
                child: TextButton.icon(
                    onPressed: () => _openCrate(null),
                    icon: const Icon(Icons.arrow_back),
                    label: Text(_crate!.name, overflow: TextOverflow.ellipsis)))
          else
            Expanded(
                child: TextField(
              key: const ValueKey('queue_dj_library_search'),
              controller: _editor,
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.search, size: 17),
                hintText: widget.playlists
                    ? 'Search playlists'
                    : 'Search Library tracks',
              ),
              onChanged: (_) => setState(() {
                _offset = 0;
                _scheduleRead(const Duration(milliseconds: 250));
              }),
            )),
          if (!widget.playlists && !_loading && (_previous || _next)) ...[
            pageButton(_PageAction.previous),
            if (rows.isNotEmpty)
              Text('${_offset + 1}–$_end of $_total',
                  style: Theme.of(context).textTheme.labelMedium),
            pageButton(_PageAction.next),
          ],
          if (source != null && loadA != null)
            _LibraryPickButton(
              key: const ValueKey('library_pick_a'),
              buttonKey: const ValueKey('queue_dj_library_load_a'),
              activate: () => pick(loadA),
              label: widget.replaceA ? 'Replace A' : 'Load A',
            ),
          if (source != null && loadB != null)
            _LibraryPickButton(
              key: const ValueKey('library_pick_b'),
              buttonKey: const ValueKey('queue_dj_library_load_b'),
              activate: () => pick(loadB),
              label: widget.replaceB ? 'Replace B' : 'Load B',
            ),
        ]),
      ),
      if (_qualification != _Qualification.none)
        Text(_qualification == _Qualification.checking
            ? 'Checking Library…'
            : 'Unavailable in Library'),
      Expanded(
          child: _loading
              ? const Center(
                  child: CircularProgressIndicator(
                      semanticsLabel: 'Loading Library'))
              : _failed
                  ? Center(
                      child: TextButton(
                          onPressed: refresh(),
                          child: Text(mix == null
                              ? 'Could not load Library · Retry'
                              : 'Could not load recommendations · Retry')))
                  : _crateList
                      ? (_crateRows == 0
                          ? const Center(child: Text('No matching playlists'))
                          : SingleChildScrollView(
                              controller: _scroll,
                              primary: false,
                              child: Column(
                                  children: List.generate(_crateRows, (i) {
                                final index = i - (_previous ? 1 : 0);
                                final crate =
                                    index < 0 || index >= _crates.length
                                        ? null
                                        : _crates[index];
                                return ListTile(
                                    key: _crateKeys[i],
                                    selected: _crateIndex == i,
                                    title: Text(crate?.name ??
                                        (index < 0
                                            ? 'Previous playlists'
                                            : 'More playlists')),
                                    subtitle: crate == null
                                        ? null
                                        : Text(crate.trackCountLabel),
                                    onTap: () {
                                      if (revision == _queryRevision &&
                                          widget.active()) {
                                        _openCrateRow(i);
                                      }
                                    });
                              }))))
                      : _rows.isEmpty
                          ? Center(
                              child: Text(mix != null
                                  ? switch (mix.anchor) {
                                      null =>
                                        'Start DJ to get recommendations.',
                                      _ when _unsupportedTempo =>
                                        'Recommendations unavailable at this tempo.',
                                      _ when _ranked.isEmpty =>
                                        'No tempo matches found.',
                                      _ => 'All matches hidden.',
                                    }
                                  : widget.playlists
                                      ? 'No playlist tracks'
                                      : _previous
                                          ? 'No tracks on this page'
                                          : _editor.text.isEmpty
                                              ? 'No Library tracks'
                                              : 'No matching Library tracks'))
                          : ListView.builder(
                              key: ValueKey(revision),
                              controller: _scroll,
                              primary: false,
                              padding: EdgeInsets.zero,
                              itemExtent:
                                  SongListItem.fullArtworkExtent(context),
                              itemCount: _rows.length,
                              itemBuilder: songRow,
                            )),
    ]);
  }
}

class _LibraryPickButton extends StatefulWidget {
  const _LibraryPickButton({
    required super.key,
    required this.buttonKey,
    required this.activate,
    required this.label,
  });

  final Key buttonKey;
  final VoidCallback activate;
  final String label;

  @override
  State<_LibraryPickButton> createState() => _LibraryPickButtonState();
}

class _LibraryPickButtonState extends State<_LibraryPickButton> {
  final _presses = <int, VoidCallback>{};
  ({int pointer, VoidCallback? activate})? _release;

  @override
  Widget build(BuildContext context) {
    final activate = widget.activate;
    return Listener(
      onPointerDown: (event) {
        if (event.buttons == kPrimaryButton) _presses[event.pointer] = activate;
      },
      onPointerCancel: (event) => _presses.remove(event.pointer),
      onPointerUp: (event) {
        if (!mounted) return;
        // The hit-test path delivers this before Flutter routes the up to the
        // tap recognizer and sweeps the arena. Only Material's accepted tap
        // can consume the captured action; an unrecognized up just expires.
        _release =
            (pointer: event.pointer, activate: _presses.remove(event.pointer));
        scheduleMicrotask(() {
          if (_release?.pointer == event.pointer) _release = null;
        });
      },
      child: TextButton(
        key: widget.buttonKey,
        onPressed: () {
          final release = _release;
          _release = null;
          if (release == null) {
            activate(); // Material keyboard/semantics, not a held contact.
          } else {
            release.activate?.call();
          }
        },
        child: Text(widget.label),
      ),
    );
  }

  @override
  void dispose() {
    _presses.clear();
    _release = null;
    super.dispose();
  }
}
