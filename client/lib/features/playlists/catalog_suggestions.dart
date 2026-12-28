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
      required this.onAdded});
  final CatalogApi api;
  final CatalogPlaylist target;
  final ValueChanged<CatalogSave> onAdded;
  @override
  State<CatalogSuggestions> createState() => _CatalogSuggestionsState();
}

class _CatalogSuggestionsState extends State<CatalogSuggestions> {
  final _exclude = <String>{};
  List<CatalogEntry> _rows = [];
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
        _request != null ||
        _rows.any((e) => widget.api.writing(e.mbid))) {
      return;
    }
    if (more) _exclude.addAll(_rows.map((song) => song.mbid));
    final request = _request = CancelToken();
    setState(() => _failed = false);
    try {
      final rows = await widget.api
          .suggestions(widget.target, exclude: _exclude, cancel: request);
      if (_active) setState(() => _rows = rows);
    } catch (_) {
      if (_active) setState(() => _failed = true);
    } finally {
      if (_active) setState(() => _request = null);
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
                    onPressed:
                        _request == null ? () => _read(more: true) : null,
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
                TextButton.icon(
                    onPressed: _starting ? null : _radio,
                    icon: const Icon(Icons.sensors),
                    label: const Text('Discovery radio')),
              ])),
      if (_request != null)
        const LinearProgressIndicator()
      else if (_failed)
        CatalogNotice('Could not load suggestions', retry: _read)
      else if (_rows.isEmpty)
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
