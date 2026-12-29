import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/api/catalog_api.dart';
import '../../core/audio/playback_state.dart';
import '../discovery/catalog_rows.dart';

/// Dismissal belongs to this one panel visit. Only the row's Add command
/// carries a write capability, with a fresh private playlist readback.
class CatalogSuggestions extends StatefulWidget {
  const CatalogSuggestions(
      {super.key,
      required this.api,
      required this.target,
      this.onStart,
      required this.onAdded});
  final CatalogApi api;
  final CatalogPlaylist target;
  final ValueChanged<CatalogSave> onAdded;
  final Future<void> Function(int)? onStart;
  @override
  State<CatalogSuggestions> createState() => _CatalogSuggestionsState();
}

class _CatalogSuggestionsState extends State<CatalogSuggestions> {
  final _exclude = <String>{};
  List<CatalogEntry> _rows = [];
  List<LibraryStarter> _starters = const [];
  int? _adding;
  CancelToken? _request;
  bool _failed = false, _starting = false;
  bool get _active => mounted && widget.target.isCurrent;
  @override
  void initState() {
    super.initState();
    widget.api.changes.addListener(_sourceDisposition);
    _read();
  }

  @override
  void didUpdateWidget(CatalogSuggestions oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(widget.target, oldWidget.target)) return;
    // A successful add replaces the playlist snapshot, not the panel visit.
    // Drop any other row that a concurrent playlist edit added too.
    final tracks = widget.target.playlist.tracks!;
    final ids = tracks.map((t) => t.id).toSet();
    final recordings =
        tracks.map((t) => t.mbRecordingId).whereType<String>().toSet();
    _rows.removeWhere(
        (s) => ids.contains(s.trackId) || recordings.contains(s.mbid));
  }

  @override
  void dispose() {
    _request?.cancel();
    widget.api.changes.removeListener(_sourceDisposition);
    super.dispose();
  }

  void _sourceDisposition() {
    final change = widget.api.changes.value;
    // This panel's own Add still needs its row to deliver the playlist
    // readback. A Keep elsewhere only changes the action on that row.
    if (!_active ||
        change == null ||
        change.playlistId == widget.target.playlist.id) {
      return;
    }
    final i =
        _rows.indexWhere((song) => song.identity == change.entry.identity);
    if (i >= 0) setState(() => _rows[i] = _rows[i].withDisposition(change));
  }

  Future<void> _read({bool more = false}) async {
    if (!_active ||
        _adding != null ||
        _request != null ||
        _rows.any((e) => widget.api.writing(e.mbid))) {
      return;
    }
    if (more) _exclude.addAll(_rows.map((song) => song.mbid));
    final request = _request = CancelToken();
    setState(() => _failed = false);
    try {
      final empty =
          widget.onStart != null && widget.target.playlist.tracks!.isEmpty;
      List<CatalogEntry> rows;
      try {
        rows = await widget.api
            .suggestions(widget.target, exclude: _exclude, cancel: request);
      } catch (error) {
        if (!empty || !widget.api.missingIndex(error)) rethrow;
        rows = [];
      }
      if (!_active) return;
      // The catalog request owns its token until the entire response drains.
      // A missing catalog cancels that token; the Library read needs its own.
      final starters = empty && rows.isEmpty && _exclude.isEmpty
          ? await widget.api
              .tasteStarters(widget.target, cancel: _request = CancelToken())
          : const <LibraryStarter>[];
      if (_active) {
        setState(() {
          _rows = rows;
          _starters = starters;
        });
      }
    } catch (_) {
      if (_active) setState(() => _failed = true);
    } finally {
      if (_active) setState(() => _request = null);
    }
  }

  Future<void> _start(LibraryStarter song) async {
    final add = widget.onStart;
    if (!_active ||
        add == null ||
        _request != null ||
        _adding != null ||
        !_starters.contains(song) ||
        widget.target.playlist.tracks!.isNotEmpty ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return;
    }
    setState(() => _adding = song.id);
    try {
      await add(song.id);
    } finally {
      if (mounted) setState(() => _adding = null);
    }
  }

  Future<void> _radio() async {
    if (!_active || _starting) return;
    final ids = widget.target.playlist.tracks!.reversed
        .map((t) => t.id)
        .toSet()
        .take(8)
        .toList();
    if (ids.isEmpty) return;
    final route = ModalRoute.of(context);
    setState(() => _starting = true);
    bool current() => _active && (route?.isCurrent ?? true);
    final started = await context
        .read<PlaybackState>()
        .startLibraryDiscoveryRadio(widget.api, ids, current: current);
    if (!mounted) return;
    setState(() => _starting = false);
    if (current() && !started) {
      catalogFeedback(context, 'No radio songs available');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton.icon(
                    onPressed: _request == null && _adding == null
                        ? () => _read(more: true)
                        : null,
                    icon: const Icon(Icons.refresh),
                    label: const Text('Refresh suggestions')),
                if (_exclude.isNotEmpty)
                  TextButton(
                      onPressed: _request == null
                          ? () {
                              _exclude.clear();
                              _read();
                            }
                          : null,
                      child: const Text('Reset')),
                if (widget.target.playlist.tracks!.isNotEmpty)
                  TextButton.icon(
                      onPressed: _starting ? null : _radio,
                      icon: const Icon(Icons.sensors),
                      label: const Text('Discovery radio')),
              ])),
      if (_request != null)
        const LinearProgressIndicator()
      else if (_failed)
        CatalogNotice('Could not load suggestions', retry: _read)
      else if (_starters.isNotEmpty) ...[
        Padding(
            padding: const EdgeInsets.all(16),
            child: Text('From your Library',
                style: Theme.of(context).textTheme.titleMedium)),
        for (final song in _starters)
          CatalogRow(
              key: ValueKey(song.id),
              title: song.title,
              subtitle: song.artist,
              icon: Icons.music_note,
              actions: [
                TextButton.icon(
                    onPressed: _adding == null ? () => _start(song) : null,
                    icon: const Icon(Icons.playlist_add, size: 20),
                    label: Text(_adding == song.id ? 'Adding…' : 'Add',
                        semanticsLabel: 'Add ${song.title} to playlist')),
              ]),
      ] else if (_rows.isEmpty)
        const CatalogNotice('No more suggestions'),
      for (final entry in _rows)
        CatalogSongRow(
            key: ObjectKey(entry),
            entry: entry,
            target: widget.target,
            current: () =>
                _active &&
                _request == null &&
                _rows.contains(entry) &&
                !_rows.any((other) =>
                    other != entry && widget.api.writing(other.mbid)),
            onSaved: (result) {
              if (!_active ||
                  !_rows.any((row) => row.identity == entry.identity)) {
                return;
              }
              setState(() {
                _rows.removeWhere((row) => row.identity == entry.identity);
                _exclude.add(entry.mbid);
              });
              widget.onAdded(result);
            },
            onDismiss: () {
              if (!_active || widget.api.writing(entry.mbid)) return;
              setState(() {
                _exclude.add(entry.mbid);
                _rows.remove(entry);
              });
            }),
    ]);
  }
}
