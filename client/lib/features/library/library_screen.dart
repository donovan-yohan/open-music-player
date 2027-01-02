import '../../shared/widgets/app_snack_bar.dart';
import '../../shared/widgets/adaptive_desktop_app_bar.dart';

import '../../shared/widgets/now_playing_row.dart';
import '../../shared/widgets/song_list_item.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';
import '../../core/storage/offline_database.dart';
import '../../core/storage/search_history.dart';
import '../../shared/widgets/recent_searches.dart';
import '../../core/network/connectivity_service.dart';
import '../../core/audio/playback_context.dart';
import '../../core/audio/playback_state.dart';
import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import '../../core/commands/app_command.dart';
import '../../core/commands/command_registry.dart';
import '../../core/commands/command_widgets.dart';
import '../../core/services/services.dart' as services;
import '../../core/services/liked_tracks_state.dart';
import '../../core/services/playlist_import_service.dart';
import '../../core/services/playlist_service.dart';
import '../../shared/models/models.dart';
import '../../shared/widgets/widgets.dart';
import '../discovery/discover_adds.dart';
import '../discovery/discover_navigation.dart';
import '../playlists/add_to_playlist.dart';
import '../playlists/playlist_creation_dialog.dart';
import 'library_filter_logic.dart';
import 'liked_songs_screen.dart';
import 'local_browse_navigation.dart';
import 'library_sort_logic.dart';
import 'library_track_actions.dart';
import 'track_metadata_edit_sheet.dart';

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

enum LibraryTrackLoadSource { remote, local }

/// Applies liked annotations only for backend collection responses.
///
/// The local database intentionally has no liked-state authority. Keeping this
/// decision in the same helper used by both load paths makes that boundary
/// directly testable.
@visibleForTesting
void seedLikedTracksFromLibraryLoad({
  required LikedTracksState likedState,
  required Iterable<Track> tracks,
  required LibraryTrackLoadSource source,
  int? responseToSeedVersion,
}) {
  if (source != LibraryTrackLoadSource.remote) return;
  likedState.seed(
    tracks,
    responseToSeedVersion: responseToSeedVersion,
  );
}

@visibleForTesting
Future<void> cacheRemoteLibraryTrackMetadata({
  required OfflineDatabase offlineDatabase,
  required List<Track> tracks,
}) async {
  try {
    await offlineDatabase.updateTrackArtworks(tracks);
  } catch (_) {
    // Artwork caching is best-effort and cannot hide a remote Library page.
  }
  try {
    await offlineDatabase.updateTrackAnalyses(
      tracks.where((track) => track.analysis != null),
    );
  } catch (_) {
    // Analysis caching is independent so an artwork write failure cannot
    // prevent a newer analysis revision from reaching offline storage.
  }
}

class _LibraryScreenState extends State<LibraryScreen> {
  static const _pageSize = 20;

  bool _downloadedOnly = false;
  VerificationFilter _verificationFilter = VerificationFilter.all;
  LibraryFilterState _filter = LibraryFilterState.cleared;
  LibrarySortOption _sortOption = LibrarySortOption.defaultOption;
  List<Track> _tracks = [];
  Map<VerificationFilter, int> _counts = {};
  bool _isLoading = true;
  bool _isLoadingMore = false;
  bool _hasMore = true;
  bool _hasError = false;
  int _totalCount = 0;

  final LibrarySortStore _sortStore = LibrarySortStore();
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final SearchHistoryStore _history =
      SearchHistoryStore(kind: SearchHistoryKind.library);

  bool get _hasActiveFilters =>
      _downloadedOnly ||
      _verificationFilter != VerificationFilter.all ||
      _filter.hasActiveFilters;

  // The offline Library can mount without the signed-in app shell.
  late final ApiClient _apiClient = context.read<ApiClient?>() ?? ApiClient();
  late final services.LibraryService _libraryService =
      services.LibraryService(_apiClient);
  CatalogApi? _catalog;
  int _loadRevision = 0;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _apiClient.authSessionChanges.addListener(_bindCatalog);
    _bindCatalog();
    _restoreSortThenLoad();
  }

  void _bindCatalog() {
    final catalog = CatalogApi(_apiClient);
    if (identical(catalog, _catalog)) return;
    final previous = _catalog;
    previous?.changes.removeListener(_onCatalogChange);
    previous?.savedCopies.removeListener(_onSavedCopy);
    _catalog = catalog;
    catalog.changes.addListener(_onCatalogChange);
    catalog.savedCopies.addListener(_onSavedCopy);
    if (previous == null) return;
    // Invalidate pending list and count reads before the next session opens.
    ++_loadRevision;
    if (catalog.isCurrent) {
      unawaited(_loadTracks());
    } else {
      setState(() {
        _tracks = [];
        _counts = {};
        _totalCount = 0;
        _hasMore = false;
        _isLoadingMore = false;
        _isLoading = false;
      });
    }
  }

  void _onCatalogChange() {
    final change = _catalog?.changes.value;
    // Only confirmed saves affect Library membership. Ask the server for
    // the active sort and filters rather than inserting an unfiltered row.
    if (change != null &&
        change.entry.trackId != null &&
        change.changedSource == null &&
        change.entry.catalog.isCurrent &&
        !_downloadedOnly &&
        context.read<ConnectivityService>().isOnline) {
      unawaited(_loadTracks(afterSave: true));
    }
  }

  /// A song from Discover is in the Library now, or has another copy there.
  void _onSavedCopy() {
    if (_catalog?.isCurrent == true &&
        !_downloadedOnly &&
        context.read<ConnectivityService>().isOnline) {
      unawaited(_loadTracks(afterSave: true));
    }
  }

  /// Restores the persisted sort selection (so it survives re-open) before the
  /// first fetch, then loads the initial page.
  Future<void> _restoreSortThenLoad() async {
    final restored = await _sortStore.load();
    if (!mounted) return;
    _sortOption = restored;
    await _loadTracks();
  }

  @override
  void dispose() {
    _apiClient.authSessionChanges.removeListener(_bindCatalog);
    _catalog?.changes.removeListener(_onCatalogChange);
    _catalog?.savedCopies.removeListener(_onSavedCopy);
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 200) {
      _loadMoreTracks();
    }
  }

  Future<void> _loadTracks({bool afterSave = false}) async {
    final revision = ++_loadRevision;
    bool current() => mounted && revision == _loadRevision;
    // A save can finish under an open page or a pending append. Keep the
    // visible rows until replacement; retire all older page offsets now.
    final retain = afterSave && _tracks.isNotEmpty;
    setState(() {
      _isLoading = !retain;
      _isLoadingMore = retain;
      _hasError = false;
      if (!retain) {
        _tracks = [];
        _hasMore = true;
      }
    });

    try {
      if (!_downloadedOnly && context.read<ConnectivityService>().isOnline) {
        try {
          final likedState = context.read<LikedTracksState>();
          final seedVersion = likedState.seedVersion;
          final remote = await _loadRemoteTracks(offset: 0, current: current);
          if (!current() || remote == null) return;
          seedLikedTracksFromLibraryLoad(
            likedState: likedState,
            tracks: remote.tracks,
            source: LibraryTrackLoadSource.remote,
            responseToSeedVersion: seedVersion,
          );
          setState(() {
            _tracks = remote.tracks;
            _totalCount = remote.total;
            _hasMore = _tracks.length < _totalCount;
            _counts = remote.counts;
            _isLoading = false;
            _isLoadingMore = false;
          });
          return;
        } catch (_) {
          if (!current()) return;
          if (retain) {
            setState(() => _isLoadingMore = false);
            return;
          }
          // Connectivity can report online while the API is unavailable. Keep
          // the Library useful by falling back to cached/offline tracks.
        }
      }

      final local = await _loadLocalTracks(offset: 0, includeCounts: true);
      if (!mounted || revision != _loadRevision) return;
      seedLikedTracksFromLibraryLoad(
        likedState: context.read<LikedTracksState>(),
        tracks: local.tracks,
        source: LibraryTrackLoadSource.local,
      );
      setState(() {
        _tracks = local.tracks;
        _totalCount = local.total;
        _hasMore = _tracks.length < _totalCount;
        _counts = local.counts ?? _counts;
        _isLoading = false;
        _isLoadingMore = false;
      });
    } catch (_) {
      if (!current()) return;
      setState(() {
        _isLoading = false;
        _isLoadingMore = false;
        _hasError = true;
      });
    }
  }

  Future<void> _loadMoreTracks() async {
    if (_isLoading || _isLoadingMore || !_hasMore) return;
    final revision = _loadRevision;
    bool current() => mounted && revision == _loadRevision;

    setState(() => _isLoadingMore = true);
    try {
      if (!_downloadedOnly && context.read<ConnectivityService>().isOnline) {
        final likedState = context.read<LikedTracksState>();
        final seedVersion = likedState.seedVersion;
        final remote =
            await _loadRemoteTracks(offset: _tracks.length, current: current);
        if (!current() || remote == null) return;
        seedLikedTracksFromLibraryLoad(
          likedState: likedState,
          tracks: remote.tracks,
          source: LibraryTrackLoadSource.remote,
          responseToSeedVersion: seedVersion,
        );
        setState(() {
          _tracks.addAll(remote.tracks);
          _hasMore = _tracks.length < remote.total;
          _isLoadingMore = false;
        });
        return;
      }

      final local = await _loadLocalTracks(
        offset: _tracks.length,
        includeCounts: false,
      );
      if (!mounted || revision != _loadRevision) return;
      seedLikedTracksFromLibraryLoad(
        likedState: context.read<LikedTracksState>(),
        tracks: local.tracks,
        source: LibraryTrackLoadSource.local,
      );
      setState(() {
        _tracks.addAll(local.tracks);
        _hasMore = _tracks.length < local.total;
        _isLoadingMore = false;
      });
    } catch (_) {
      if (current()) setState(() => _isLoadingMore = false);
    }
  }

  Future<
      ({
        List<Track> tracks,
        int total,
        Map<VerificationFilter, int>? counts,
      })> _loadLocalTracks({
    required int offset,
    required bool includeCounts,
  }) async {
    final db = context.read<OfflineDatabase>();
    final trackResult = await db.getLibraryTracksWithCount(
      downloadedOnly: _downloadedOnly,
      verificationFilter: _verificationFilter,
      limit: _pageSize,
      offset: offset,
    );
    final counts = includeCounts ? await db.getLibraryTrackCounts() : null;
    return (
      tracks: trackResult.tracks,
      total: trackResult.total,
      counts: counts,
    );
  }

  Future<
      ({
        List<Track> tracks,
        int total,
        Map<VerificationFilter, int> counts,
      })?> _loadRemoteTracks({
    required int offset,
    required bool Function() current,
  }) async {
    final offlineDatabase = context.read<OfflineDatabase>();
    bool? mbVerified;
    switch (_verificationFilter) {
      case VerificationFilter.verifiedOnly:
        mbVerified = true;
        break;
      case VerificationFilter.unverifiedOnly:
        mbVerified = false;
        break;
      case VerificationFilter.all:
        break;
    }

    final page = await _libraryService.getLibraryPage(
      limit: _pageSize,
      offset: offset,
      sort: _sortOption.field.apiValue,
      order: _sortOption.order.apiValue,
      mbVerified: mbVerified,
      liked: _filter.liked,
      genre: _filter.genre,
      query: _filter.query,
      fields: services.LibraryService.libraryListFields,
    );
    if (!current()) return null;
    unawaited(
      cacheRemoteLibraryTrackMetadata(
        offlineDatabase: offlineDatabase,
        tracks: page.tracks,
      ),
    );

    final counts = offset == 0
        ? await _loadRemoteCounts(_apiClient)
        : Map<VerificationFilter, int>.from(_counts);

    return (tracks: page.tracks, total: page.total, counts: counts);
  }

  Future<Map<VerificationFilter, int>> _loadRemoteCounts(
      ApiClient apiClient) async {
    Future<int> count({String? verified}) async {
      final response = await apiClient.get<Map<String, dynamic>>(
        '/library',
        queryParameters: {
          'limit': '1',
          'offset': '0',
          if (verified != null) 'mb_verified': verified,
        },
      );
      return response.data?['total'] as int? ?? 0;
    }

    final totals = await Future.wait([
      count(),
      count(verified: 'true'),
      count(verified: 'false'),
    ]);

    return {
      VerificationFilter.all: totals[0],
      VerificationFilter.verifiedOnly: totals[1],
      VerificationFilter.unverifiedOnly: totals[2],
    };
  }

  Future<void> _showCreatePlaylistDialog() async {
    final messenger = ScaffoldMessenger.of(context);
    await showPlaylistCreationDialog(
      context,
      playlistService: PlaylistService(api: _apiClient),
      playlistImportService: PlaylistImportService(api: _apiClient),
      onBlankCreated: (playlist) {
        messenger.showSnackBar(
          AppSnackBar(content: Text('Created playlist "${playlist.name}"')),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final desktop = MediaQuery.sizeOf(context).width >= 960;
    return Scaffold(
      appBar: adaptiveDesktopAppBar(
        context,
        title: 'Library',
        actions: [
          IconButton(
            icon: const Icon(Icons.favorite_outline),
            onPressed: _openLikedSongs,
            tooltip: 'Liked Songs',
          ),
          IconButton(
            icon: const Icon(Icons.add),
            onPressed: _showCreatePlaylistDialog,
            tooltip: 'Create playlist',
          ),
          if (!desktop) ...[
            _buildSortControl(context),
            _buildVerificationFilter(context),
            _buildFilterChip(context),
          ],
        ],
      ),
      body: Column(
        children: [
          _buildOfflineBanner(context),
          if (desktop)
            _buildDesktopToolbar(context)
          else
            _buildSearchField(context),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: RecentSearches(
              controller: _searchController,
              focusNode: _searchFocusNode,
              store: _history,
              onSelected: (query) {
                _searchController.text = query;
                _searchController.selection =
                    TextSelection.collapsed(offset: query.length);
                _searchFocusNode.unfocus();
                _onSearchSubmitted(query);
              },
            ),
          ),
          if (!desktop) _buildFilterChips(context),
          Expanded(child: _buildBody(context)),
        ],
      ),
    );
  }

  Widget _buildSearchField(BuildContext context) {
    final desktop = MediaQuery.sizeOf(context).width >= 960;
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding:
          desktop ? EdgeInsets.zero : const EdgeInsets.fromLTRB(12, 12, 12, 0),
      child: TextField(
        controller: _searchController,
        focusNode: _searchFocusNode,
        onChanged: (_) => setState(() {}),
        textInputAction: TextInputAction.search,
        onSubmitted: _onSearchSubmitted,
        decoration: InputDecoration(
          isDense: true,
          contentPadding: desktop
              ? const EdgeInsets.symmetric(horizontal: 8, vertical: 10)
              : null,
          hintText: 'Search your library',
          prefixIcon:
              Icon(Icons.search, color: desktop ? colors.secondary : null),
          prefixIconConstraints: desktop
              ? const BoxConstraints(minWidth: 40, minHeight: 40)
              : null,
          suffixIcon: _searchController.text.isEmpty
              ? null
              : IconButton(
                  icon: const Icon(Icons.clear),
                  tooltip: 'Clear search',
                  onPressed: () {
                    setState(() => _searchController.clear());
                    _onSearchSubmitted('');
                  },
                ),
          border: const OutlineInputBorder(),
          enabledBorder: desktop
              ? OutlineInputBorder(
                  borderRadius: BorderRadius.zero,
                  borderSide: BorderSide(color: colors.outline),
                )
              : null,
          focusedBorder: desktop
              ? OutlineInputBorder(
                  borderRadius: BorderRadius.zero,
                  borderSide: BorderSide(color: colors.secondary),
                )
              : null,
        ),
      ),
    );
  }

  Widget _buildDesktopToolbar(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      key: const ValueKey('library_desktop_toolbar'),
      padding: const EdgeInsets.all(8),
      child: LayoutBuilder(builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(1);
        final searchWidth = (280 * scale).clamp(0.0, constraints.maxWidth);
        return Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(width: searchWidth, child: _buildSearchField(context)),
            IconTheme(
              data: IconThemeData(color: colors.secondary),
              child: _buildSortControl(context),
            ),
            IconTheme(
              data: IconThemeData(color: colors.secondary),
              child: _buildVerificationFilter(context),
            ),
            _desktopFilter(
              context,
              'Downloaded',
              _downloadedOnly,
              (selected) {
                setState(() => _downloadedOnly = selected);
                _loadTracks();
              },
              icon: Icons.download_done,
            ),
            _desktopFilter(
                context, 'Liked', _filter.liked, (_) => _onLikedToggled(),
                icon: Icons.favorite_border),
            for (final genre in LibraryFilterState.genreChips)
              _desktopFilter(context, genre, _filter.genre == genre,
                  (_) => _onGenreSelected(genre)),
          ],
        );
      }),
    );
  }

  Widget _desktopFilter(BuildContext context, String label, bool selected,
      ValueChanged<bool> onSelected,
      {IconData? icon}) {
    final colors = Theme.of(context).colorScheme;
    final color = selected ? colors.primary : colors.secondary;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: FilterChip(
        label: Text(label),
        selected: selected,
        onSelected: onSelected,
        avatar: icon == null ? null : Icon(icon, size: 18, color: color),
        labelStyle: TextStyle(color: color),
        selectedColor: colors.primary.withValues(alpha: 0.16),
        checkmarkColor: colors.primary,
        shape: const RoundedRectangleBorder(),
        side: BorderSide(color: selected ? colors.primary : colors.outline),
        visualDensity: VisualDensity.compact,
      ),
    );
  }

  Widget _buildFilterChips(BuildContext context) {
    return SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        children: [
          FilterChip(
            label: const Text('Liked'),
            selected: _filter.liked,
            avatar: Icon(
              _filter.liked ? Icons.favorite : Icons.favorite_border,
              size: 18,
            ),
            onSelected: (_) => _onLikedToggled(),
          ),
          const SizedBox(width: 8),
          const VerticalDivider(width: 1),
          const SizedBox(width: 8),
          for (final genre in LibraryFilterState.genreChips) ...[
            FilterChip(
              label: Text(genre),
              selected: _filter.genre == genre,
              onSelected: (_) => _onGenreSelected(genre),
            ),
            const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final state = resolveLibraryVisualState(
      isLoading: _isLoading,
      hasError: _hasError,
      isEmpty: _tracks.isEmpty,
      hasActiveFilters: _hasActiveFilters,
    );

    switch (state) {
      case LibraryVisualState.loading:
        return const Center(child: CircularProgressIndicator());
      case LibraryVisualState.error:
        return _buildErrorState();
      case LibraryVisualState.filteredEmpty:
        return _buildEmptyState(showClearFilters: true);
      case LibraryVisualState.empty:
        return _buildEmptyState();
      case LibraryVisualState.content:
        return _buildTrackList();
    }
  }

  Widget _buildSortControl(BuildContext context) {
    return PopupMenuButton<LibrarySortField>(
      tooltip: 'Sort library',
      icon: const Icon(Icons.sort),
      onSelected: _onSortFieldSelected,
      itemBuilder: (context) => LibrarySortField.values.map((field) {
        final selected = field == _sortOption.field;
        return PopupMenuItem(
          value: field,
          child: Row(
            children: [
              Icon(
                selected
                    ? (_sortOption.order == SortOrder.asc
                        ? Icons.arrow_upward
                        : Icons.arrow_downward)
                    : Icons.sort,
                size: 20,
                color: selected ? Theme.of(context).colorScheme.primary : null,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  field.label,
                  style: TextStyle(
                    fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
              ),
            ],
          ),
        );
      }).toList(),
    );
  }

  void _onSortFieldSelected(LibrarySortField field) {
    final next = _sortOption.selecting(field);
    if (next == _sortOption) return;
    setState(() => _sortOption = next);
    _sortStore.save(next);
    _loadTracks();
  }

  void _clearFilters() {
    setState(() {
      _downloadedOnly = false;
      _verificationFilter = VerificationFilter.all;
      _filter = LibraryFilterState.cleared;
      _searchController.clear();
    });
    _loadTracks();
  }

  void _onLikedToggled() {
    setState(() => _filter = _filter.toggleLiked());
    _loadTracks();
  }

  void _onGenreSelected(String genre) {
    setState(() => _filter = _filter.selectGenre(genre));
    _loadTracks();
  }

  void _onSearchSubmitted(String value) {
    unawaited(_history.add(value));
    final next = _filter.withQuery(value);
    if (next == _filter) return;
    setState(() => _filter = next);
    _loadTracks();
  }

  void _openLikedSongs() {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const LikedSongsScreen()),
    );
  }

  Widget _buildVerificationFilter(BuildContext context) {
    final unverifiedCount = _counts[VerificationFilter.unverifiedOnly] ?? 0;

    return PopupMenuButton<VerificationFilter>(
      tooltip: 'Filter by verification status',
      icon: Stack(
        clipBehavior: Clip.none,
        children: [
          Icon(
            _verificationFilter == VerificationFilter.all
                ? Icons.filter_list
                : (_verificationFilter == VerificationFilter.verifiedOnly
                    ? Icons.verified
                    : Icons.info_outline),
            color: _verificationFilter != VerificationFilter.all
                ? Theme.of(context).colorScheme.primary
                : null,
          ),
          if (unverifiedCount > 0 &&
              _verificationFilter == VerificationFilter.all)
            Positioned(
              right: -6,
              top: -6,
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: Colors.orange[400],
                  shape: BoxShape.circle,
                ),
                constraints: const BoxConstraints(minWidth: 16, minHeight: 16),
                child: Text(
                  unverifiedCount > 99 ? '99+' : '$unverifiedCount',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
        ],
      ),
      onSelected: (filter) {
        setState(() => _verificationFilter = filter);
        _loadTracks();
      },
      itemBuilder: (context) => [
        PopupMenuItem(
          value: VerificationFilter.all,
          child: _buildFilterMenuItem(
            'All tracks',
            Icons.library_music,
            _verificationFilter == VerificationFilter.all,
            _counts[VerificationFilter.all] ?? 0,
          ),
        ),
        PopupMenuItem(
          value: VerificationFilter.verifiedOnly,
          child: _buildFilterMenuItem(
            'Verified only',
            Icons.verified,
            _verificationFilter == VerificationFilter.verifiedOnly,
            _counts[VerificationFilter.verifiedOnly] ?? 0,
          ),
        ),
        PopupMenuItem(
          value: VerificationFilter.unverifiedOnly,
          child: _buildFilterMenuItem(
            'Unverified only',
            Icons.info_outline,
            _verificationFilter == VerificationFilter.unverifiedOnly,
            _counts[VerificationFilter.unverifiedOnly] ?? 0,
          ),
        ),
      ],
    );
  }

  Widget _buildFilterMenuItem(
      String label, IconData icon, bool selected, int count) {
    return Row(
      children: [
        Icon(
          icon,
          size: 20,
          color: selected ? Theme.of(context).colorScheme.primary : null,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              fontWeight: selected ? FontWeight.bold : FontWeight.normal,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          '$count',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        ),
      ],
    );
  }

  Widget _buildFilterChip(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: FilterChip(
        label: const Text('Downloaded'),
        selected: _downloadedOnly,
        onSelected: (selected) {
          setState(() => _downloadedOnly = selected);
          _loadTracks();
        },
        avatar: _downloadedOnly
            ? const Icon(Icons.check, size: 18)
            : const Icon(Icons.download_done, size: 18),
      ),
    );
  }

  Widget _buildOfflineBanner(BuildContext context) {
    return Consumer<ConnectivityService>(
      builder: (context, connectivity, _) {
        if (connectivity.isOnline) return const SizedBox.shrink();

        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          color: Theme.of(context).colorScheme.secondaryContainer,
          child: Row(
            children: [
              Icon(
                Icons.cloud_off,
                size: 16,
                color: Theme.of(context).colorScheme.onSecondaryContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Offline mode - showing downloaded tracks only',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSecondaryContainer,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildEmptyState({bool showClearFilters = false}) {
    final (icon, title, subtitle) = _getEmptyStateContent();

    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            icon,
            size: 64,
            color: Colors.grey[600],
          ),
          const SizedBox(height: 16),
          Text(
            title,
            style: TextStyle(
              fontSize: 18,
              color: Colors.grey[600],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            subtitle,
            style: TextStyle(
              color: Colors.grey[500],
            ),
            textAlign: TextAlign.center,
          ),
          if (showClearFilters) ...[
            const SizedBox(height: 16),
            TextButton.icon(
              onPressed: _clearFilters,
              icon: const Icon(Icons.filter_alt_off),
              label: const Text('Clear filters'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildErrorState() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.error_outline,
            size: 64,
            color: Colors.grey[600],
          ),
          const SizedBox(height: 16),
          Text(
            'Something went wrong',
            style: TextStyle(
              fontSize: 18,
              color: Colors.grey[600],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            "We couldn't load your library.",
            style: TextStyle(
              color: Colors.grey[500],
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _loadTracks,
            icon: const Icon(Icons.refresh),
            label: const Text('Retry'),
          ),
        ],
      ),
    );
  }

  (IconData, String, String) _getEmptyStateContent() {
    if (_filter.query.trim().isNotEmpty) {
      return (
        Icons.search_off,
        'No matches',
        'No tracks match "${_filter.query.trim()}"'
      );
    }

    if (_filter.liked || _filter.genre != null) {
      return (
        Icons.filter_alt,
        'No tracks match your filters',
        'Try clearing a filter to see more of your library'
      );
    }

    if (_downloadedOnly) {
      return (
        Icons.download_done,
        'No downloaded tracks',
        'Download tracks to listen offline'
      );
    }

    switch (_verificationFilter) {
      case VerificationFilter.verifiedOnly:
        return (
          Icons.verified,
          'No verified tracks',
          'Tracks with MusicBrainz metadata will appear here'
        );
      case VerificationFilter.unverifiedOnly:
        return (
          Icons.check_circle,
          'All tracks verified!',
          'All your tracks have verified metadata'
        );
      case VerificationFilter.all:
        return (
          Icons.library_music,
          'Your Library',
          'Your collection will appear here'
        );
    }
  }

  /// Keep the visible list when a saved radio preference cannot run offline.
  Future<void> _playFrom(int index) async {
    if (index < 0 || index >= _tracks.length) return;
    final playback = context.read<PlaybackState>();
    final messenger = ScaffoldMessenger.of(context);
    try {
      final radio = playback.canStartLibraryRadio;
      await playback.playQueue(
        (radio ? [_tracks[index]] : _tracks)
            .map((track) => track.toPlaybackJson())
            .toList(),
        startIndex: radio ? 0 : index,
        context: PlaybackContext(
          implicitLibrary: !_hasActiveFilters,
          kind: PlaybackContextKind.library,
          label: 'Library',
        ),
      );
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(
        AppSnackBar.error(
          content: Text(playback.playbackError ?? 'Could not play this track.'),
        ),
      );
    }
  }

  Widget _buildTrackList() {
    return RefreshIndicator(
      onRefresh: _loadTracks,
      child: ListView.builder(
        controller: _scrollController,
        // Add 1 for loading indicator if has more
        itemCount: _tracks.length + (_hasMore ? 1 : 0),
        // Use scrollCacheExtent for smooth scrolling
        scrollCacheExtent: const ScrollCacheExtent.pixels(200),
        itemBuilder: (context, index) {
          // Loading indicator at the bottom
          if (index >= _tracks.length) {
            return const Padding(
              padding: EdgeInsets.all(16.0),
              child: Center(child: CircularProgressIndicator()),
            );
          }

          final track = _tracks[index];
          return LibraryTrackListTile(
            key: ValueKey(track.id),
            track: track,
            libraryService: _libraryService,
            detailApiClient: _apiClient,
            onTrackUpdated: _loadTracks,
            onPlay: () => _playFrom(index),
          );
        },
      ),
    );
  }
}

class LibraryTrackListTile extends StatefulWidget {
  final Track track;
  final services.LibraryService libraryService;
  final ApiClient detailApiClient;
  final PlaylistService? playlistService;
  final VoidCallback? onTrackUpdated;

  /// Plays the surrounding list from this row. Null when the row is mounted
  /// outside the library list and there is no surrounding list to play.
  final VoidCallback? onPlay;

  const LibraryTrackListTile({
    super.key,
    required this.track,
    required this.libraryService,
    required this.detailApiClient,
    this.playlistService,
    this.onTrackUpdated,
    this.onPlay,
  });

  @override
  State<LibraryTrackListTile> createState() => _LibraryTrackListTileState();
}

class _LibraryTrackListTileState extends State<LibraryTrackListTile> {
  static const _compactActionBreakpoint = 520.0;

  bool _likeInFlight = false;

  Track get track => widget.track;
  VoidCallback? get onTrackUpdated => widget.onTrackUpdated;
  services.LibraryService get _libraryService => widget.libraryService;

  void _showMatchSuggestions(BuildContext context) {
    if (!track.needsVerification) return;

    MatchSuggestionsSheet.show(
      context,
      track: track,
      onSelectSuggestion: (suggestion) async {
        try {
          final apiClient = context.read<ApiClient>();
          await apiClient.post(
            '/tracks/${track.id}/confirm-match',
            data: {
              'recordingMbid': suggestion.mbRecordingId,
              if (suggestion.artistMbid != null)
                'artistMbid': suggestion.artistMbid,
              if (suggestion.albumMbid != null)
                'releaseMbid': suggestion.albumMbid,
            },
          );
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              AppSnackBar(
                content: Text(
                    'Matched to "${suggestion.title}" by ${suggestion.artist}'),
                backgroundColor: Colors.green,
              ),
            );
          }
          onTrackUpdated?.call();
        } catch (e) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              AppSnackBar.error(
                content: Text('Failed to confirm match: $e'),
              ),
            );
          }
        }
      },
      onManualSearch: () {
        _showUnverifiedTrackSheet(context);
      },
    );
  }

  Future<void> _playTrack(BuildContext context) async {
    final playback = context.read<PlaybackState>();
    try {
      await playback.playTrack(track.toPlaybackJson());
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        AppSnackBar.error(
          content: Text(playback.playbackError ?? 'Could not play this track.'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final liked = context.select<LikedTracksState, bool>(
      (tracks) => tracks.isLiked(track.id) ?? false,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final compactActions =
            constraints.maxWidth < _compactActionBreakpoint ||
                MediaQuery.textScalerOf(context).scale(1) > 1.3;
        final desktop = MediaQuery.sizeOf(context).width >= 960;
        final artworkSize = desktop || compactActions ? 40.0 : 48.0;
        final subtitle = track.displayArtist;

        return QueueSwipeAction(
          actionKey: ValueKey('library_queue_${track.id}'),
          onAddToQueue: () => _addToQueue(),
          onSecondaryTapUp: (details) => showRegistryCommandMenu(
            context: context,
            registry: context.read<CommandRegistry>(),
            commandContext: _commandContext(context),
            position: details.globalPosition,
          ),
          child: NowPlayingRow(
              trackId: track.id.toString(),
              child: SongListItem(
                key: ValueKey('library_track_row_${track.id}'),
                analysis: track.analysis,
                leading: Stack(
                  children: [
                    Container(
                      width: artworkSize,
                      height: artworkSize,
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest,
                        borderRadius: desktop
                            ? BorderRadius.zero
                            : BorderRadius.circular(4),
                      ),
                      child: TrackArtwork.fromTrack(
                        track,
                        width: artworkSize,
                        height: artworkSize,
                        borderRadius: BorderRadius.zero,
                      ),
                    ),
                    if (!track.mbVerified)
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: Container(
                          width: 14,
                          height: 14,
                          decoration: BoxDecoration(
                            color: track.hasSuggestions
                                ? Colors.orange
                                : Colors.grey,
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(
                              color: theme.colorScheme.surface,
                              width: 2,
                            ),
                          ),
                          child: Icon(
                            track.hasSuggestions
                                ? Icons.auto_fix_high
                                : Icons.help_outline,
                            size: 8,
                            color: Colors.white,
                          ),
                        ),
                      ),
                  ],
                ),
                title: Row(
                  children: [
                    Expanded(
                      child: Text(
                        track.title,
                        key: ValueKey('library_track_title_${track.id}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (track.needsVerification && !compactActions) ...[
                      const SizedBox(width: 8),
                      UnverifiedTrackIndicator(
                        onTap: () => _showMatchSuggestions(context),
                      ),
                    ],
                    if (track.hasMetadataOverride && !compactActions) ...[
                      const SizedBox(width: 8),
                      MetadataEditedBadge(
                        key:
                            ValueKey('track_metadata_edited_badge_${track.id}'),
                      ),
                    ],
                  ],
                ),
                subtitle: Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: Wrap(
                  key: ValueKey('library_track_trailing_${track.id}'),
                  spacing: 8,
                  runSpacing: 2,
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(track.formattedDuration,
                        style: theme.textTheme.bodySmall),
                    if (!compactActions) ...[
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        isSelected: desktop ? liked : null,
                        selectedIcon:
                            desktop ? const Icon(Icons.favorite) : null,
                        icon: Icon(
                          liked ? Icons.favorite : Icons.favorite_border,
                          color: !desktop && liked
                              ? theme.colorScheme.primary
                              : null,
                        ),
                        tooltip: liked ? 'Unlike' : 'Like',
                        onPressed: _likeInFlight ? null : _toggleLike,
                      ),
                      DownloadButton(track: track),
                    ],
                    IconButton(
                      key: ValueKey('library_track_more_${track.id}'),
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.more_vert),
                      tooltip: 'More actions',
                      onPressed: () => _showActions(context),
                    ),
                  ],
                ),
                onTap: () => widget.onPlay != null
                    ? widget.onPlay!()
                    : _playTrack(context),
                onLongPress: track.needsVerification
                    ? () => _showMatchSuggestions(context)
                    : () => _showActions(context),
              )),
        );
      },
    );
  }

  Future<void> _addToQueue() async {
    final playback = context.read<PlaybackState>();
    final messenger = ScaffoldMessenger.of(context);
    final mode = playback.swipeQueueMode;
    try {
      await addTrackToQueue(
        (json) => playback.queueTrack(json, mode: mode),
        track,
      );
      if (!mounted) return;
      messenger.showSnackBar(
        AppSnackBar(content: Text(mode.confirmationFor(track.title))),
      );
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(
        const AppSnackBar(content: Text('Could not add to queue')),
      );
    }
  }

  Future<void> _toggleLike() async {
    if (_likeInFlight) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _likeInFlight = true);
    try {
      await context.read<LikedTracksState>().toggle(track.id);
    } catch (_) {
      messenger.showSnackBar(
        const AppSnackBar(content: Text('Could not update liked status')),
      );
    } finally {
      if (mounted) setState(() => _likeInFlight = false);
    }
  }

  void _showActions(BuildContext context) {
    showModalBottomSheet(
      context: context,
      builder: (sheetContext) => RegistryCommandSheet(
        registry: context.read<CommandRegistry>(),
        commandContext: _commandContext(context),
        leading: [
          if (track.needsVerification)
            ListTile(
              key: ValueKey('library_review_match_${track.id}'),
              leading: const Icon(Icons.auto_fix_high),
              title: const Text('Review match'),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _showMatchSuggestions(context);
              },
            ),
        ],
        trailing: [
          ListTile(
            key: ValueKey('library_go_to_artist_${track.id}'),
            leading: const Icon(Icons.person),
            title: const Text('Go to artist'),
            onTap: () {
              Navigator.of(sheetContext).pop();
              _goToArtist();
            },
          ),
          ListTile(
            key: ValueKey('library_go_to_album_${track.id}'),
            leading: const Icon(Icons.album),
            title: const Text('Go to album'),
            onTap: () {
              Navigator.of(sheetContext).pop();
              _goToAlbum();
            },
          ),
          if (track.mbArtistId?.isNotEmpty == true)
            ListTile(
              key: ValueKey('library_artist_details_${track.id}'),
              leading: const Icon(Icons.travel_explore),
              title: const Text('Artist details'),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _goToArtistDetails();
              },
            ),
          if (track.mbReleaseId?.isNotEmpty == true)
            ListTile(
              key: ValueKey('library_album_details_${track.id}'),
              leading: const Icon(Icons.travel_explore),
              title: const Text('Album details'),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _goToAlbumDetails();
              },
            ),
          ListTile(
            key: ValueKey('library_download_action_${track.id}'),
            title: const Text('Download'),
            trailing: DownloadButton(track: track),
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('Remove from library'),
            onTap: () {
              Navigator.of(sheetContext).pop();
              _removeFromLibrary();
            },
          ),
        ],
      ),
    );
  }

  CommandContext _commandContext(BuildContext context) => CommandContext(
        playbackState: context.read<PlaybackState>(),
        likedTracksState: context.read<LikedTracksState>(),
        track: track.toPlaybackJson(),
        trackId: track.id,
        addTrackToPlaylist: (_) => _addToPlaylist(),
        addToQueue: _addToQueue,
        toggleLiked: _toggleLike,
        editMetadata: () => _editMetadata(context),
      );

  /// Opens the per-user metadata editor and, on any successful write, asks the
  /// screen for a full reload. The backend owns the effective values after a
  /// reset, so patching this row locally would be a guess.
  Future<void> _editMetadata(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final result = await showTrackMetadataEditSheet(
      context: context,
      trackId: track.id,
      title: track.title,
      artist: track.artist,
      album: track.album,
      hasMetadataOverride: track.hasMetadataOverride,
      libraryService: _libraryService,
    );
    if (result == null) return;
    onTrackUpdated?.call();
    messenger.showSnackBar(
      AppSnackBar(
        content: Text(
          result.action == TrackMetadataEditAction.reset
              ? 'Restored the original metadata'
              : 'Updated metadata',
        ),
      ),
    );
  }

  Future<void> _addToPlaylist() {
    return showAddToPlaylistSheet(
      context,
      playlistService: widget.playlistService ??
          PlaylistService(api: context.read<ApiClient>()),
      trackIds: [track.id],
    );
  }

  /// Opens the user's own library filtered to this track's artist.
  ///
  /// Deliberately name-keyed rather than MBID-gated: a yt-dlp-heavy library is
  /// mostly unverified, and "go to artist" must work for those rows too. The
  /// MusicBrainz discovery screen stays available under "Artist details" for
  /// the verified rows that have an MBID.
  void _goToArtist() {
    if (!canBrowseLocalName(track.artist)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const AppSnackBar(content: Text('No artist name for this track')),
      );
      return;
    }
    openLocalArtist(context, track.artist);
  }

  /// Opens the user's own library filtered to this track's album. See
  /// [_goToArtist] for why this is name-keyed.
  void _goToAlbum() {
    if (!canBrowseLocalName(track.album)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const AppSnackBar(content: Text('No album name for this track')),
      );
      return;
    }
    openLocalAlbum(context, track.album);
  }

  void _goToArtistDetails() {
    final mbid = track.mbArtistId;
    if (mbid == null || mbid.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const AppSnackBar(content: Text('No artist details for this track')),
      );
      return;
    }
    openArtist(context, widget.detailApiClient, mbid,
        header: ArtistHeader(name: track.artist));
  }

  void _goToAlbumDetails() {
    // A saved song names the edition it came from, not the release.
    final edition = EditionId.tryParse(track.mbReleaseId);
    if (edition == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const AppSnackBar(content: Text('No album details for this track')),
      );
      return;
    }
    openRelease(context, widget.detailApiClient, ReleaseByEdition(edition),
        header: ReleaseHeader(title: track.album, artist: track.artist));
  }

  Future<void> _removeFromLibrary() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final catalog = CatalogApi(widget.detailApiClient);
      await _libraryService.removeTrackFromLibrary(track.id.toString());
      // Discover may still show it as saved.
      DiscoverAdds.of(catalog).removed(track.id);
      messenger.showSnackBar(
        const AppSnackBar(content: Text('Removed from library')),
      );
      onTrackUpdated?.call();
    } catch (_) {
      messenger.showSnackBar(
        const AppSnackBar(content: Text('Failed to remove from library')),
      );
    }
  }

  void _showUnverifiedTrackSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (context) => _UnverifiedTrackSheet(track: track),
    );
  }
}

class _UnverifiedTrackSheet extends StatelessWidget {
  final Track track;

  const _UnverifiedTrackSheet({required this.track});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sourceDisplay = _getSourceDisplay();

    return Padding(
      padding: EdgeInsets.fromLTRB(
          24, 24, 24, MediaQuery.of(context).padding.bottom + 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.info_outline,
                color: Colors.orange[400],
                size: 24,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Unverified Track',
                  style: theme.textTheme.titleLarge,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            'This track\'s metadata has not been verified against MusicBrainz.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 24),
          _buildInfoRow(context, 'Title', track.title),
          _buildInfoRow(context, 'Artist', track.displayArtist),
          if (track.album != null)
            _buildInfoRow(context, 'Album', track.album!),
          _buildInfoRow(context, 'Source', sourceDisplay.name),
          if (sourceDisplay.url != null)
            _buildInfoRow(context, 'URL', sourceDisplay.url!, isUrl: true),
          const SizedBox(height: 24),
          Row(
            children: [
              Expanded(
                child: Tooltip(
                  message: 'Metadata editing is not available yet',
                  child: Semantics(
                    label: 'Fix metadata unavailable: no metadata editor yet',
                    button: true,
                    enabled: false,
                    child: OutlinedButton.icon(
                      onPressed: null,
                      icon: const Icon(Icons.edit),
                      label: const Text('Fix metadata'),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Tooltip(
                  message: 'Manual metadata matching is not available yet',
                  child: Semantics(
                    label:
                        'Find match unavailable: no metadata editor contract yet',
                    button: true,
                    enabled: false,
                    child: FilledButton.icon(
                      onPressed: null,
                      icon: const Icon(Icons.search),
                      label: const Text('Find match'),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  Widget _buildInfoRow(BuildContext context, String label, String value,
      {bool isUrl = false}) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 80,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: isUrl ? theme.colorScheme.primary : null,
              ),
              maxLines: isUrl ? 1 : 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  ({String name, String? url}) _getSourceDisplay() {
    final sourceType = track.sourceType?.toLowerCase();
    final sourceUrl = track.sourceUrl;

    String name;
    switch (sourceType) {
      case 'youtube':
        name = 'YouTube';
        break;
      case 'soundcloud':
        name = 'SoundCloud';
        break;
      case 'bandcamp':
        name = 'Bandcamp';
        break;
      default:
        name = sourceType ?? 'Unknown';
    }

    return (name: name, url: sourceUrl);
  }
}
