import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/api/api_client.dart';
import '../../core/audio/library_deck_source.dart';
import '../../core/engine/tempo_automation.dart';
import '../../core/audio/signed_audio_url_service.dart';
import '../../core/auth/auth_state.dart';
import '../../core/network/connectivity_service.dart';
import '../../core/services/library_service.dart';
import '../../core/storage/secure_storage.dart';
import '../../shared/models/track.dart';
import '../../shared/widgets/track_tile.dart';

/// The in-DJ browser's first Library page and owned server search. This never
/// selects a Queue row, warms media or starts playback while browsing.
class DesktopQueueDjLibrary extends StatefulWidget {
  const DesktopQueueDjLibrary({
    super.key,
    required this.active,
    required this.loadA,
    required this.loadB,
    required this.replaceA,
    required this.replaceB,
  });

  final bool Function() active;
  final ValueChanged<LibraryDeckSource>? loadA, loadB;
  final bool replaceA, replaceB;

  @override
  State<DesktopQueueDjLibrary> createState() => _DesktopQueueDjLibraryState();
}

class _DesktopQueueDjLibraryState extends State<DesktopQueueDjLibrary> {
  static const _limit = 20;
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
  int _total = 0;
  Track? _selected;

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
    _scope = scope;
    _authRevision = revision;
    _online = online;
    if (retired) _editor.clear();
    _scheduleRead(Duration.zero);
  }

  void _scheduleRead(Duration delay) {
    final request = ++_queryRevision;
    _debounce?.cancel();
    _rows = const [];
    _total = 0;
    _selected = null;
    _failed = false;
    final api = _api, scope = _scope, auth = _auth;
    final revision = _authRevision;
    final term = _editor.text.trim();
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
        final page = await api.inAuthSession(
          scope,
          () => LibraryService(api).getLibraryPage(
            limit: _limit,
            query: term,
            fields: [...LibraryService.libraryListFields, 'source_revision'],
          ),
        );
        if (!current()) return;
        if (page.tracks.length > _limit ||
            page.tracks.any((row) => row.id <= 0) ||
            page.tracks.map((row) => row.id).toSet().length !=
                page.tracks.length ||
            (page.tracks.isEmpty && page.total > 0)) {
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

  static bool _ownerCurrent(ApiClient api, AuthSessionScope scope,
          AuthState auth, int? revision) =>
      auth.isAuthenticated &&
      !auth.isBiometricLocked &&
      !auth.isLoading &&
      auth.sessionRevision == revision &&
      api.acceptsAuthSession(scope);

  LibraryDeckSource? _captureSelection() {
    final row = _selected, api = _api, scope = _scope, auth = _auth;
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
        identical(_selected, row);
    if (!selectionCurrent()) return null;
    return LibraryDeckSource(
      trackId: row.id,
      title: row.title,
      artist: row.artist,
      durationMs: duration,
      nativeBpm: row.analysis == null
          ? null
          : ClipTempoMetadata.fromTrackAnalysis(row.analysis!).nativeBpm,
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
    _editor.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final source = _captureSelection();
    // Keep the rendered action as well as the rendered selection. Reading
    // widget.loadA at tap time could rebind an old callback to a new host.
    final loadA = widget.loadA, loadB = widget.loadB;
    if (_scope == null) return const Center(child: Text('Library unavailable'));
    if (!_online) return const Center(child: Text('Library is offline'));
    final revision = _queryRevision;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(children: [
          Expanded(
              child: TextField(
            key: const ValueKey('queue_dj_library_search'),
            controller: _editor,
            decoration: const InputDecoration(
              isDense: true,
              prefixIcon: Icon(Icons.search, size: 17),
              hintText: 'Search Library tracks',
            ),
            onChanged: (_) => setState(
                () => _scheduleRead(const Duration(milliseconds: 250))),
          )),
          if (source != null && loadA != null)
            _LibraryPickButton(
              key: const ValueKey('library_pick_a'),
              buttonKey: const ValueKey('queue_dj_library_load_a'),
              activate: () {
                if (source.selectionCurrent()) loadA(source);
              },
              label: widget.replaceA ? 'Replace A' : 'Load A',
            ),
          if (source != null && loadB != null)
            _LibraryPickButton(
              key: const ValueKey('library_pick_b'),
              buttonKey: const ValueKey('queue_dj_library_load_b'),
              activate: () {
                if (source.selectionCurrent()) loadB(source);
              },
              label: widget.replaceB ? 'Replace B' : 'Load B',
            ),
        ]),
      ),
      Expanded(
          child: _loading
              ? const Center(
                  child: CircularProgressIndicator(
                      semanticsLabel: 'Loading Library'))
              : _failed
                  ? Center(
                      child: TextButton(
                          onPressed: () =>
                              setState(() => _scheduleRead(Duration.zero)),
                          child: const Text('Could not load Library · Retry')))
                  : _rows.isEmpty
                      ? Center(
                          child: Text(_editor.text.isEmpty
                              ? 'No Library tracks'
                              : 'No matching Library tracks'))
                      : ListView.builder(
                          primary: false,
                          itemCount: _rows.length,
                          itemBuilder: (context, index) {
                            final row = _rows[index];
                            return Semantics(
                              selected: identical(_selected, row),
                              child: ColoredBox(
                                color: identical(_selected, row)
                                    ? Theme.of(context)
                                        .colorScheme
                                        .surfaceContainerHighest
                                    : Colors.transparent,
                                child: TrackTile(
                                  fullRowArtwork: true,
                                  title: row.title,
                                  artist: row.artist,
                                  album: row.album,
                                  duration: row.durationMs == null
                                      ? '—'
                                      : row.formattedDuration,
                                  coverArtUrl: row.displayArtworkUrl,
                                  artworkKind: row.artworkKind,
                                  onTap: () {
                                    if (!widget.active() ||
                                        revision != _queryRevision ||
                                        !identical(_rows.elementAtOrNull(index),
                                            row)) {
                                      return;
                                    }
                                    setState(() {
                                      if (!identical(_selected, row)) {
                                        ++_selectionRevision;
                                      }
                                      _selected = row;
                                    });
                                  },
                                ),
                              ),
                            );
                          },
                        )),
      if (_total > _rows.length)
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Text('Search to find more Library tracks'),
        ),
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
