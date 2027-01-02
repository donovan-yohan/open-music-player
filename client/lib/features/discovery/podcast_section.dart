import 'dart:async';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/api/catalog_api.dart';
import '../../shared/formatters/byte_formatter.dart';
import '../../core/api/podcast_download.dart'
    if (dart.library.io) '../../core/api/podcast_download_io.dart';
import 'catalog_rows.dart';
import 'discover_copy.dart';
import 'discover_widgets.dart';

/// Retain the same query and page when Discover falls back to uploads.
class PodcastVisit extends ChangeNotifier {
  PodcastVisit(this.catalog, this.openOriginal) {
    catalog.podcastsConfigured.addListener(_sourcesChanged);
  }
  final CatalogApi catalog;
  final OpenOriginal? openOriginal;
  final _rows = <String, PodcastEpisode>{};
  String? _query, _period;
  int _offset = 0;
  bool _disabled = false, _failed = false, _more = false, _partial = false;
  CancelToken? _pending, _transfer;
  bool _retryRefresh = false;
  bool get configured =>
      catalog.podcastsConfigured.value && !_disabled && catalog.isCurrent;
  bool get suppressEmptyState =>
      active && (_pending != null || _failed || _partial || _rows.isNotEmpty);
  bool get active => configured && _query != null;

  void _sourcesChanged() {
    _disabled = false;
    final query = _query;
    if (query == null) {
      notifyListeners();
      return;
    }
    _query = null;
    search(query);
  }

  void search(String? term) {
    final query = term != null &&
            term.runes.length <= 160 &&
            !RegExp(r'^https?://', caseSensitive: false).hasMatch(term)
        ? term
        : null;
    if (_query == query) return;
    _cancel();
    _transfer?.cancel();
    _query = query;
    _rows.clear();
    _period = null;
    _offset = 0;
    _more = _failed = _partial = false;
    if (active) {
      unawaited(_read());
    } else {
      notifyListeners();
    }
  }

  Future<void> _read({bool refresh = false}) async {
    if (!active || _pending != null) return;
    final request = _pending = CancelToken();
    final offset = refresh ? 0 : _offset;
    bool current() => identical(_pending, request) && active;
    _failed = false;
    notifyListeners();
    try {
      final page = await PodcastPage.load(catalog, _query!, offset, request);
      if (!current()) return;
      if (page == null) {
        _disabled = true;
        _rows.clear();
        return;
      }
      if (refresh) _rows.clear();
      for (final row in page.episodes) {
        _rows.putIfAbsent(row.id, () => row);
      }
      _offset = offset + page.episodes.length;
      _more = page.more && _offset <= 100000;
      _partial = page.partial || (!refresh && _partial);
      _period = page.period;
    } catch (_) {
      if (current()) {
        _failed = true;
        _retryRefresh = refresh;
      }
    } finally {
      if (identical(_pending, request)) {
        _pending = null;
        notifyListeners();
      }
    }
  }

  void _cancel() {
    _pending?.cancel();
    _pending = null;
  }

  void closeList() {
    if (active && _pending != null) {
      _cancel();
      notifyListeners();
    }
  }

  @override
  void dispose() {
    catalog.podcastsConfigured.removeListener(_sourcesChanged);
    _cancel();
    _transfer?.cancel();
    _query = null;
    super.dispose();
  }
}

String _facts(PodcastEpisode episode) {
  final time = Duration(milliseconds: episode.durationMs ?? 0);
  String pad(int n) => n.toString().padLeft(2, '0');
  return [
    episode.show,
    if (episode.date.isNotEmpty) episode.date,
    if (time.inSeconds > 0)
      [
        if (time.inHours > 0) pad(time.inHours),
        pad(time.inMinutes % 60),
        pad(time.inSeconds % 60)
      ].join(':'),
    if (episode.sizeBytes case final int bytes) formatBytes(bytes),
  ].join(' · ');
}

/// Every episode for the words, in the Podcasts tab.
class PodcastList extends StatelessWidget {
  const PodcastList(this.visit, {super.key});
  final PodcastVisit visit;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: visit,
      builder: (context, _) {
        if (!visit.active) return const SizedBox.shrink();
        final section = PodcastSection(visit);
        final rows = visit._rows.values.toList(growable: false);
        final searched = visit._pending == null &&
            !visit._failed &&
            !visit._partial &&
            rows.isEmpty &&
            visit._query!.isNotEmpty;
        return NotificationListener<ScrollUpdateNotification>(
            onNotification: (notice) {
              if (notice.metrics.extentAfter < 800 &&
                  visit._more &&
                  !visit._failed) {
                unawaited(visit._read());
              }
              return false;
            },
            child: ListView.builder(
                itemCount: rows.length + 1,
                itemBuilder: (context, i) => i < rows.length
                    ? section._row(context, rows[i])
                    : searched
                        ? const DiscoverNotice(DiscoverCopy.noPodcasts)
                        : Column(children: [
                            section._status(),
                            if (visit._more &&
                                visit._pending == null &&
                                !visit._failed)
                              CatalogRow(
                                  title: 'Show more',
                                  subtitle: 'Episodes',
                                  icon: Icons.expand_more,
                                  onTap: visit._read),
                          ])));
      });
}

class PodcastSection extends StatelessWidget {
  const PodcastSection(this.visit, {super.key});
  final PodcastVisit visit;

  Widget _row(BuildContext context, PodcastEpisode episode) => CatalogRow(
      title: episode.title,
      subtitle: _facts(episode),
      icon: Icons.podcasts,
      actions: const [Icon(Icons.chevron_right)],
      onTap: () {
        if (!visit.active || !identical(visit._rows[episode.id], episode)) {
          return;
        }
        showDialog<void>(
            context: context, builder: (_) => _EpisodeDetails(visit, episode));
      });

  Widget _status() {
    if (visit._pending != null) return const LinearProgressIndicator();
    if (visit._failed || visit._partial) {
      return CatalogNotice(
          visit._failed
              ? 'Could not load episodes'
              : 'Some shows are unavailable',
          retry: () =>
              visit._read(refresh: !visit._failed || visit._retryRefresh));
    }
    if (visit._rows.isEmpty) {
      return CatalogNotice(visit._period?.isNotEmpty == true
          ? 'No episodes for ${visit._period}'
          : 'No episodes found');
    }
    return const SizedBox.shrink();
  }

  Future<void> _all(BuildContext context) async {
    if (!visit.active) return;
    await showDialog<void>(
        context: context,
        builder: (context) => Dialog(
            child: SizedBox(
                width: 720,
                child: ListenableBuilder(
                    listenable: visit,
                    builder: (context, _) {
                      final rows = visit._rows.values.toList(growable: false);
                      return Column(children: [
                        ListTile(
                            title: const Text('Podcasts'),
                            subtitle: visit.active && visit._query!.isNotEmpty
                                ? Text(visit._query!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis)
                                : null,
                            trailing: const CloseButton()),
                        const Divider(height: 1),
                        if (visit.active)
                          Expanded(
                              child: ListView.builder(
                                  itemCount: rows.length + 1,
                                  itemBuilder: (context, i) => i < rows.length
                                      ? _row(context, rows[i])
                                      : Column(children: [
                                          _status(),
                                          if (visit._more &&
                                              visit._pending == null &&
                                              !visit._failed)
                                            CatalogRow(
                                                title: 'Show more',
                                                subtitle: 'Episodes',
                                                icon: Icons.expand_more,
                                                onTap: visit._read),
                                        ]))),
                      ]);
                    }))));
    visit.closeList();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: visit,
      builder: (context, _) {
        if (!visit.active) return const SizedBox.shrink();
        if (visit._pending != null && visit._rows.isEmpty) {
          return const CatalogNotice('Searching podcasts…');
        }
        final rows = visit._rows.values;
        final preview = visit._period == null ? 3 : 5;
        void open() => _all(context);
        return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                  onTap: rows.isEmpty ? null : open,
                  child: Semantics(
                      header: true,
                      child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Row(children: [
                            Expanded(
                                child: Text('Podcasts',
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleLarge)),
                            if (rows.isNotEmpty && visit._period != null)
                              Text(visit._period!),
                          ])))),
              for (final episode in rows.take(preview)) _row(context, episode),
              _status(),
              if (rows.length > preview || visit._more)
                CatalogRow(
                    title: 'View all episodes',
                    subtitle: visit._query!.isEmpty
                        ? 'Latest episodes'
                        : visit._query!,
                    icon: Icons.arrow_forward,
                    onTap: open),
            ]);
      });
}

class _EpisodeDetails extends StatefulWidget {
  const _EpisodeDetails(this.visit, this.episode);
  final PodcastVisit visit;
  final PodcastEpisode episode;
  @override
  State<_EpisodeDetails> createState() => _EpisodeDetailsState();
}

class _EpisodeDetailsState extends State<_EpisodeDetails> {
  CancelToken? _download;
  String? _message;
  bool _saved = false;
  bool get _current =>
      mounted &&
      widget.visit.active &&
      identical(widget.visit._rows[widget.episode.id], widget.episode);
  @override
  void dispose() {
    _download?.cancel();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_current || _download != null || _saved) return;
    final cancel = widget.visit._transfer = CancelToken();
    setState(() {
      _download = cancel;
      _message = null;
    });
    try {
      final name = await downloadPodcast(widget.episode, cancel);
      if (_current) {
        setState(() {
          _saved = true;
          _message = 'Saved to Downloads: $name';
        });
      }
    } catch (_) {
      if (_current) {
        setState(() => _message = 'Could not save this episode to Downloads.');
      }
    } finally {
      if (identical(widget.visit._transfer, cancel)) {
        widget.visit._transfer = null;
      }
      if (mounted) setState(() => _download = null);
    }
  }

  Future<void> _open(Uri uri) async {
    if (!_current) return;
    try {
      if (await (widget.visit.openOriginal?.call(uri) ??
          launchUrl(uri, mode: LaunchMode.externalApplication))) {
        return;
      }
    } catch (_) {
      // Keep launcher errors and the publisher URL out of user feedback.
    }
    if (_current) {
      setState(() => _message = 'Could not open the publisher page.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final episode = widget.episode;
    return PopScope(
        onPopInvokedWithResult: (popped, _) {
          if (popped) _download?.cancel();
        },
        child: Dialog(
            child: SizedBox(
                width: 560,
                child: ListenableBuilder(
                    listenable: widget.visit,
                    builder: (context, _) => SingleChildScrollView(
                        padding: const EdgeInsets.all(20),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(children: [
                                Expanded(
                                    child: Text(
                                        _current
                                            ? episode.title
                                            : 'Episode unavailable',
                                        style: Theme.of(context)
                                            .textTheme
                                            .titleLarge)),
                                if (_download == null)
                                  const CloseButton()
                                else
                                  IconButton(
                                      tooltip: 'Cancel download',
                                      icon: const Icon(Icons.close),
                                      onPressed: () => Navigator.pop(context)),
                              ]),
                              if (_current) ...[
                                Text(_facts(episode)),
                                const SizedBox(height: 16),
                                Wrap(spacing: 12, runSpacing: 8, children: [
                                  if (canDownloadPodcasts && !_saved)
                                    FilledButton.icon(
                                        onPressed:
                                            _download == null ? _save : null,
                                        icon:
                                            const Icon(Icons.download_outlined),
                                        label: Text(_download == null
                                            ? 'Download episode'
                                            : 'Downloading…')),
                                  if (episode.page case final Uri page)
                                    TextButton.icon(
                                        onPressed: () => _open(page),
                                        icon: const Icon(Icons.open_in_new),
                                        label: const Text('Publisher page')),
                                ]),
                                if (_message != null)
                                  Semantics(
                                      liveRegion: true, child: Text(_message!)),
                                if (episode.summary?.isNotEmpty == true) ...[
                                  const SizedBox(height: 16),
                                  SelectableText(episode.summary!)
                                ],
                              ]
                            ]))))));
  }
}
