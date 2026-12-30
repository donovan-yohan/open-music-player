import 'dart:async';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';

import '../../core/api/catalog_api.dart';
import '../../shared/formatters/byte_formatter.dart';
import 'catalog_rows.dart';
import 'podcast_section.dart';
import 'screens/artist_detail_screen.dart';

/// One query visit. Tabs retain their own pending or accepted pages. A
/// continuation advances by raw length, even when two pages overlap.
class _Batch {
  final rows =
      <(CatalogKind, String), ({CatalogEntry entry, CatalogPage page})>{};
  int offset = 0;
  CatalogPage? first;
  CancelToken? request;
  bool more = false, failed = false, changed = false;
  final scroll = ScrollController(keepScrollOffset: false);
  void dispose() {
    request?.cancel();
    scroll.dispose();
  }
}

class CatalogBrowser extends StatefulWidget {
  static Duration typingPause(String draft) =>
      Duration(milliseconds: draft.runes.length == 1 ? 180 : 50);

  const CatalogBrowser(
      {super.key,
      required this.catalog,
      required this.query,
      this.snapshot = false,
      this.within,
      this.onOtherUploads,
      this.onUnavailable,
      this.openOriginal,
      this.current,
      this.podcasts,
      this.personal,
      this.firstPage});
  final bool snapshot;
  final Widget? personal;
  final PodcastVisit? podcasts;
  final CatalogApi catalog;
  final FutureOr<CatalogPage?> firstPage;
  final String query;
  final CatalogEntry? within;
  final VoidCallback? onOtherUploads, onUnavailable;
  final OpenOriginal? openOriginal;
  final bool Function()? current;
  @override
  State<CatalogBrowser> createState() => _CatalogBrowserState();
}

class _CatalogBrowserState extends State<CatalogBrowser> {
  final _tabs = <CatalogKind?, _Batch>{};
  CatalogKind? _kind;
  bool _expanded = false;
  bool get _releases => widget.query.isEmpty && widget.within == null;
  bool get _active =>
      mounted && widget.catalog.isCurrent && (widget.current?.call() ?? true);
  @override
  void initState() {
    super.initState();
    widget.catalog.changes.addListener(_disposition);
    widget.catalog.scope.changes.addListener(_auth);
    _kind = widget.within == null && !widget.snapshot ? null : CatalogKind.song;
    _read(_kind, initial: widget.firstPage);
  }

  @override
  void dispose() {
    widget.catalog.scope.changes.removeListener(_auth);
    widget.catalog.changes.removeListener(_disposition);
    for (final batch in _tabs.values) {
      batch.dispose();
    }
    super.dispose();
  }

  void _auth() {
    if (mounted && !widget.catalog.isCurrent) setState(() {});
  }

  void _disposition() {
    final change = widget.catalog.changes.value;
    if (!_active || change == null) return;
    final key = change.entry.identity;
    for (final batch in _tabs.values) {
      final row = batch.rows[key];
      if (row != null) {
        batch.rows[key] =
            (entry: row.entry.withDisposition(change), page: row.page);
      }
    }
    setState(() {});
  }

  Future<void> _read(CatalogKind? kind,
      {bool restart = false, FutureOr<CatalogPage?> initial}) async {
    if (!_active) return;
    if (restart) _tabs.remove(kind)?.dispose();
    final batch = _tabs.putIfAbsent(kind, _Batch.new);
    if (batch.request != null) return;
    final request = batch.request = CancelToken();
    bool current() =>
        _active &&
        identical(_tabs[kind], batch) &&
        identical(batch.request, request);
    setState(() => batch.failed = false);
    try {
      final page = initial is CatalogPage
          ? initial
          : widget.snapshot
              ? await widget.catalog.sourceSearch(widget.query,
                  kind: kind!,
                  offset: batch.offset,
                  current: current,
                  cancel: request)
              : await (initial ??
                  widget.catalog.browse(
                      query: widget.query,
                      kind: kind,
                      within: widget.within,
                      releases: _releases,
                      offset: batch.offset,
                      current: current,
                      cancel: request));
      if (!current()) return;
      if (page == null) {
        batch.failed = true;
        return;
      }
      final first = batch.first ??= page;
      if (page.sequence != first.sequence || page.asOf != first.asOf) {
        batch.changed = true;
        return;
      }
      for (final entry in page.results) {
        batch.rows
            .putIfAbsent(entry.identity, () => (entry: entry, page: page));
      }
      batch.offset += page.results.length;
      batch.more = page.hasMore && batch.offset <= 200;
    } catch (error) {
      if (!current()) return;
      if (widget.onUnavailable != null &&
          batch.first == null &&
          widget.catalog.missingIndex(error)) {
        widget.onUnavailable!();
      } else {
        batch.failed = true;
      }
    } finally {
      if (current()) setState(() => batch.request = null);
    }
  }

  void _select(CatalogKind? value) {
    if (_kind == value) return;
    setState(() => _kind = value);
    if (!_tabs.containsKey(value)) _read(value);
  }

  void _detail(CatalogEntry entry, CatalogPage page) {
    if (!_active) return;
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => _CatalogDetail(
            entry: entry, page: page, openOriginal: widget.openOriginal)));
  }

  Widget _row(CatalogEntry entry, CatalogPage page) {
    if (widget.snapshot && entry.kind == CatalogKind.album) {
      return CatalogRow(
          key: ObjectKey(entry),
          title: entry.displayTitle,
          subtitle: [
            if (entry.artist != null) entry.artist!,
            if (entry.releaseDate != null) entry.releaseDate!
          ].join(' · '),
          icon: Icons.album_outlined,
          actions: [
            if (page.offersEnabled)
              TextButton.icon(
                  icon: const Icon(Icons.search),
                  label: const Text('Find release'),
                  onPressed: () {
                    if (!_active ||
                        !identical(
                            _tabs[_kind]?.rows[entry.identity]?.entry, entry)) {
                      return;
                    }
                    Navigator.of(context).push(MaterialPageRoute<void>(
                        builder: (_) => _Offers(album: entry, page: page)));
                  })
          ]);
    }
    if (entry.kind == CatalogKind.song) {
      return CatalogSongRow(
          key: ObjectKey(entry),
          entry: entry,
          openOriginal: widget.openOriginal,
          current: () =>
              _active &&
              identical(_tabs[_kind]?.rows[entry.identity]?.entry, entry));
    }
    final artist = entry.kind == CatalogKind.artist;
    final subtitle = [
      if (artist) 'Artist' else if (!_releases) 'Album',
      if (entry.artist != null) entry.artist!,
      if (entry.releaseDate != null) entry.releaseDate!
    ];
    return CatalogRow(
        key: ObjectKey(entry),
        title: entry.displayTitle,
        subtitle: subtitle.join(' · '),
        icon: artist ? Icons.person_outline : Icons.album_outlined,
        actions: const [Icon(Icons.chevron_right)],
        onTap: () => _detail(entry, page));
  }

  Widget _filters() {
    final kinds = <CatalogKind?, String>{
      if (!widget.snapshot && widget.within == null) null: 'All',
      CatalogKind.song: 'Songs',
      if (!widget.snapshot && widget.within == null)
        CatalogKind.artist: 'Artists',
      if (!widget.snapshot ||
          _tabs[CatalogKind.song]?.first?.offersEnabled == true)
        CatalogKind.album: 'Albums'
    };
    return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [
          for (final option in kinds.entries)
            Semantics(
                selected: _kind == option.key,
                child: TextButton(
                    key: ValueKey('catalog_kind_${option.key?.name ?? 'all'}'),
                    style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        foregroundColor: _kind == option.key
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).colorScheme.onSurface),
                    onPressed: () => _select(option.key),
                    child: Text(option.value))),
          if (widget.onOtherUploads != null)
            TextButton.icon(
                style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                onPressed: widget.onOtherUploads,
                icon: const Icon(Icons.travel_explore),
                label: const Text('Other uploads')),
        ]));
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.catalog.isCurrent) return const CatalogNotice('Sign in again');
    final kind = _kind;
    final batch = _tabs[kind];
    if (batch == null) return const SizedBox.shrink();
    final asOf = batch.first?.asOf;
    final stale = asOf != null &&
        DateTime.now().toUtc().difference(asOf) >= const Duration(hours: 48);
    final preview =
        _releases && !_expanded && (batch.rows.length > 5 || batch.more);
    final rows = batch.rows.values
        .take(preview ? 5 : batch.rows.length)
        .toList(growable: false);
    final podcasts = kind == null ? widget.podcasts : null;
    final slot =
        podcasts != null && !_releases ? rows.length.clamp(0, 3) : null;
    void expand() => setState(() => _expanded = true);
    final personal = _releases ? widget.personal : null;
    final header = <Widget>[
      if (_releases || widget.within?.kind == CatalogKind.album)
        InkWell(
            onTap: preview ? expand : null,
            child: Semantics(
                header: true,
                child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(_releases ? 'New releases' : 'Songs',
                        style: Theme.of(context).textTheme.titleLarge))))
      else
        _filters(),
      if (widget.snapshot &&
          kind == CatalogKind.album &&
          batch.first?.offersEnabled == true)
        const CatalogNotice(
            'Find release sends the artist and album title to Prowlarr.'),
      if (stale && !widget.snapshot)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(
              'Catalog as of ${asOf.toIso8601String().split('T').first} UTC',
              style: Theme.of(context).textTheme.bodySmall),
        ),
      const Divider(height: 1),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (personal == null) ...header,
      Expanded(
          child: RefreshIndicator(
              onRefresh: () => _read(kind, restart: true),
              child: CustomScrollView(
                key: ObjectKey(batch),
                controller: batch.scroll,
                physics: const AlwaysScrollableScrollPhysics(),
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                slivers: [
                  if (personal != null) ...[
                    SliverToBoxAdapter(child: personal),
                    SliverToBoxAdapter(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: header)),
                  ],
                  SliverList.builder(
                      itemCount: rows.length + (slot == null ? 0 : 1),
                      itemBuilder: (_, i) {
                        if (i == slot) return PodcastSection(podcasts!);
                        final row = rows[slot != null && i > slot ? i - 1 : i];
                        return _row(row.entry, row.page);
                      }),
                  SliverToBoxAdapter(
                      child: switch (batch) {
                    _Batch(request: != null) => const CatalogLoading(),
                    _Batch(changed: true) => CatalogNotice('Catalog updated',
                        retry: () => _read(kind, restart: true)),
                    _Batch(failed: true) => CatalogNotice(
                        _releases
                            ? 'Could not load new releases'
                            : 'Catalog unavailable',
                        retry: () => _read(kind)),
                    _ when preview => CatalogRow(
                        title: 'View all',
                        subtitle: 'New releases',
                        icon: Icons.arrow_forward,
                        onTap: expand),
                    _ when rows.isEmpty && slot != null => ListenableBuilder(
                        listenable: podcasts!,
                        builder: (_, __) => podcasts.suppressEmptyState
                            ? const SizedBox.shrink()
                            : const CatalogNotice('No matches')),
                    _ when rows.isEmpty => CatalogNotice(
                        _releases ? 'No new releases' : 'No matches'),
                    _Batch(more: true) => CatalogRow(
                        title: 'Show more',
                        subtitle: widget.query,
                        icon: Icons.expand_more,
                        onTap: () => _read(kind)),
                    _ => const SizedBox.shrink(),
                  }),
                  if (_releases && podcasts != null)
                    SliverToBoxAdapter(child: PodcastSection(podcasts)),
                ],
              )))
    ]);
  }
}

class CatalogLoading extends StatelessWidget {
  const CatalogLoading({super.key});
  @override
  Widget build(BuildContext context) => Semantics(
      label: 'Loading results',
      child: Column(children: [
        for (var i = 0; i < 3; i++)
          Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(children: [
                ColoredBox(
                    color:
                        Theme.of(context).colorScheme.surfaceContainerHighest,
                    child: const SizedBox.square(dimension: 40)),
                const SizedBox(width: 16),
                Expanded(
                    child: FractionallySizedBox(
                        widthFactor: [.48, .26, .38][i],
                        alignment: Alignment.centerLeft,
                        child: ColoredBox(
                            color: Theme.of(context)
                                .colorScheme
                                .surfaceContainerHighest,
                            child: const SizedBox(height: 12))))
              ]))
      ]));
}

class _CatalogDetail extends StatefulWidget {
  const _CatalogDetail(
      {required this.entry, required this.page, this.openOriginal});
  final CatalogEntry entry;
  final CatalogPage page;
  final OpenOriginal? openOriginal;
  @override
  State<_CatalogDetail> createState() => _CatalogDetailState();
}

class _CatalogDetailState extends State<_CatalogDetail> {
  final _field = TextEditingController();
  String _query = '';
  Timer? _timer;
  bool _editing = false;
  @override
  void dispose() {
    _timer?.cancel();
    _field.dispose();
    super.dispose();
  }

  void _changed(String value) {
    _timer?.cancel();
    setState(() => _editing = value.trim().isNotEmpty);
    final delay =
        _editing ? CatalogBrowser.typingPause(value.trim()) : Duration.zero;
    _timer = Timer(delay, () {
      if (mounted) {
        setState(() {
          _query = value.trim();
          _editing = false;
        });
      }
    });
  }

  void _clear() {
    _field.clear();
    _changed('');
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry, api = entry.catalog;
    final artist = entry.kind == CatalogKind.artist;
    return ListenableBuilder(
        listenable: api.scope.changes,
        builder: (context, _) {
          if (!api.isCurrent) {
            return Scaffold(
                appBar: AppBar(), body: const CatalogNotice('Sign in again'));
          }
          final scoped = _field.text.trim().isNotEmpty;
          return PopScope(
              canPop: !scoped,
              onPopInvokedWithResult: (popped, _) {
                if (!popped) _clear();
              },
              child: Scaffold(
                  appBar: AppBar(title: Text(entry.displayTitle), actions: [
                    if (artist)
                      IconButton(
                          tooltip: 'Discography',
                          icon: const Icon(Icons.library_music_outlined),
                          onPressed: () {
                            if (api.isCurrent) {
                              Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                      builder: (_) => ArtistDetailScreen(
                                          artistMbid: entry.mbid,
                                          apiClient: api.client)));
                            }
                          }),
                    if (!artist && widget.page.offersEnabled)
                      TextButton.icon(
                          icon: const Icon(Icons.search),
                          label: const Text('Find release'),
                          onPressed: () {
                            if (api.isCurrent) {
                              Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                      builder: (_) => _Offers(
                                          album: entry, page: widget.page)));
                            }
                          }),
                  ]),
                  body: Column(children: [
                    if (!artist && widget.page.offersEnabled)
                      const CatalogNotice(
                          'Find release sends the artist and album title to Prowlarr.'),
                    if (artist)
                      Padding(
                          padding: const EdgeInsets.all(16),
                          child: TextField(
                              controller: _field,
                              onChanged: _changed,
                              decoration: InputDecoration(
                                  hintText: 'Search this artist',
                                  prefixIcon: const Icon(Icons.search),
                                  suffixIcon: scoped
                                      ? IconButton(
                                          tooltip: 'Clear search',
                                          onPressed: _clear,
                                          icon: const Icon(Icons.clear))
                                      : null))),
                    Expanded(
                        child: IndexedStack(index: scoped ? 1 : 0, children: [
                      CatalogBrowser(
                          catalog: api,
                          within: entry,
                          query: '',
                          openOriginal: widget.openOriginal),
                      if (scoped)
                        _editing
                            ? const CatalogLoading()
                            : CatalogBrowser(
                                key: ValueKey(_query),
                                catalog: api,
                                within: entry,
                                query: _query,
                                openOriginal: widget.openOriginal),
                    ])),
                  ])));
        });
  }
}

class _Offers extends StatefulWidget {
  const _Offers({required this.album, required this.page});
  final CatalogEntry album;
  final CatalogPage page;
  @override
  State<_Offers> createState() => _OffersState();
}

class _OffersState extends State<_Offers> {
  final _cancel = CancelToken();
  ModalRoute<dynamic>? _route;
  late final _read = widget.album.catalog.offers(widget.album,
      from: widget.page,
      current: () => mounted && (_route?.isCurrent ?? true),
      cancel: _cancel);
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_route == null) {
      _route = ModalRoute.of(context);
      _route?.popped.then((_) {
        _cancel.cancel();
      });
    }
  }

  @override
  void dispose() {
    _cancel.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
      appBar: AppBar(title: const Text('Find release')),
      body: ListenableBuilder(
          listenable: widget.album.catalog.scope.changes,
          builder: (_, __) => !widget.album.catalog.isCurrent
              ? const CatalogNotice('Sign in again')
              : FutureBuilder<CatalogOffers>(
                  future: _read,
                  builder: (_, result) {
                    if (result.hasError) {
                      return const CatalogNotice('Release search unavailable');
                    }
                    final data = result.data;
                    if (data == null) return const CatalogLoading();
                    return ListView(children: [
                      if (widget.album.indexRef != null)
                        CatalogNotice(
                            '${widget.album.displayTitle} · Prowlarr release listings'),
                      if (data.partial)
                        const CatalogNotice('Some results are unavailable')
                      else if (data.offers.isEmpty)
                        const CatalogNotice('No releases found'),
                      for (final offer in data.offers)
                        CatalogRow(
                            title: offer.title,
                            subtitle:
                                '${offer.indexer} · ${formatSourceSize(offer.sizeBytes)}',
                            icon: Icons.album_outlined),
                    ]);
                  })));
}
