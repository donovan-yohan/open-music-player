import '../../shared/widgets/app_snack_bar.dart';

import 'dart:async';
import '../../shared/widgets/now_playing_row.dart';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import '../discovery/add_strip.dart';
import '../discovery/catalog_browser.dart';
import '../discovery/discover_copy.dart';
import '../discovery/discover_rows.dart';
import '../discovery/discover_navigation.dart';
import '../discovery/discover_visit.dart';
import '../discovery/discover_widgets.dart';
import '../discovery/song_controls.dart';
import '../discovery/uploads_tab.dart';
import '../discovery/personal_picks.dart';
import '../discovery/podcast_section.dart';
import '../discovery/catalog_rows.dart';
import '../../core/storage/search_history.dart';
import '../../shared/widgets/adaptive_desktop_app_bar.dart';
import '../../shared/widgets/recent_searches.dart';
import '../../core/commands/search_focus_controller.dart';
import '../../core/discovery/discovery_models.dart';
import '../../core/discovery/research_models.dart';
import '../../core/discovery/research_service.dart';
import '../../core/discovery/discovery_service.dart';

import '../../core/services/playlist_service.dart';
import '../../models/track.dart';
import '../../providers/queue_provider.dart';
import '../playlists/add_to_playlist.dart';
import 'search_local_logic.dart';

/// Queues a Discover result, optionally handing the server the playlist the
/// finished download should land in. Rows carry this rather than a plain
/// callback so the overflow's playlist action can reuse the same import path
/// the queue button uses.
typedef _ChooseCandidate = Future<void> Function({int? playlistId});

class SearchScreen extends StatefulWidget {
  final ResearchJobService? researchService;
  final List<Duration> researchPollDelays;
  final SearchFocusController? commandFocusController;

  /// Injection seam for the source-verification link. Production always opens
  /// the provider page in its native application where possible.
  final Future<bool> Function(Uri url)? externalUrlLauncher;

  /// Injectable for tests; production builds one from the provided client.
  final PlaylistService? playlistService;

  const SearchScreen({
    super.key,
    this.researchService,
    this.commandFocusController,
    this.externalUrlLauncher,
    this.playlistService,
    this.researchPollDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 5),
    ],
  });

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final TextEditingController _queryController = TextEditingController();
  final FocusNode _queryFocusNode = FocusNode();
  final SearchHistoryStore _history =
      SearchHistoryStore(kind: SearchHistoryKind.discover);
  final Set<String> _pendingCandidateKeys = <String>{};
  Timer? _debounceTimer;
  Timer? _pollTimer;
  Timer? _researchPollTimer;

  late DiscoveryService _discoveryService;
  late CatalogApi _catalog;
  late DiscoverVisit _visit;
  GlobalKey _personalVisit = GlobalKey();
  late PodcastVisit _podcasts;
  ApiClient? _client;
  CancelToken? _uploadRequest;
  FutureOr<CatalogPage?> _firstPage;
  bool _uploads = false, _legacy = false, _blankUnavailable = false;

  void _resetOwner() {
    if (!mounted) return;
    _visit.removeListener(_visited);
    _debounceTimer?.cancel();
    _queryController.clear();
    _podcasts.search(null);
    _podcasts.dispose();
    _catalog = CatalogApi(_client!);
    _podcasts = PodcastVisit(_catalog, widget.externalUrlLauncher);
    _enter();
    _resetSearch();
    _resetAssist();
    _assistMode = false;
    _blankUnavailable = false;
    _pendingCandidateKeys.clear();
    setState(() {});
  }

  /// Takes up this account's visit where it was left.
  void _enter() {
    _visit = DiscoverVisit.of(_catalog);
    if (searchToRestore(context) case final search? when _visit.words.isEmpty) {
      _visit
        ..open(search.section)
        ..search(search.words, submitted: true);
      // The page without words would have asked this, and the answer says
      // whether there are podcasts.
      _podcastsUnknown = true;
      unawaited(_catalog
          .browse(releases: true)
          .then<void>((_) {}, onError: (_) {})
          .whenComplete(() {
        _podcastsUnknown = false;
        _podcastsGone();
      }));
    }
    _visit.addListener(_visited);
    _wasOlder = _visit.older;
    if (_wasOlder) {
      _podcasts.search('');
    } else if (_visit.words.isNotEmpty) {
      _queryController.text = _visit.words;
      _visit.resume();
    }
    _podcasts.addListener(_podcastsGone);
    _openPodcasts();
    _keepAddress();
  }

  void _keepAddress() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) keepSearchInAddress(context, _visit);
      });

  @override
  void didUpdateWidget(SearchScreen old) {
    super.didUpdateWidget(old);
    _keepAddress();
  }

  bool _wasOlder = false, _podcastsUnknown = false;

  /// A server can turn podcasts off. Its tab goes, so the page must not stay
  /// on it.
  void _podcastsGone() {
    if (!mounted ||
        _podcastsUnknown ||
        _podcasts.configured ||
        _visit.older ||
        _visit.section != DiscoverSection.podcasts) {
      return;
    }
    _visit.open(DiscoverSection.all);
  }

  /// Podcasts are asked only while their own tab is open.
  void _openPodcasts() {
    if (_visit.older) return;
    _podcasts.search(!_assistMode && _visit.section == DiscoverSection.podcasts
        ? _visit.words
        : null);
  }

  void _visited() {
    if (!mounted) return;
    if (_visit.older && !_wasOlder) {
      _wasOlder = true;
      _runSearch(
          query: _visit.words, uploads: DiscoverVisit.isLink(_visit.words));
    } else {
      _openPodcasts();
    }
    setState(() {});
    _keepAddress();
  }

  late ResearchJobService _researchService;
  bool _didPrimeQueue = false;
  bool _isPollingQueue = false;

  SearchResultTab _resultTab = SearchResultTab.song;

  DiscoverySearchResponse? _response;
  int _searchRequestSerial = 0;
  bool _isSearching = false;
  String _query = '';
  String? _searchError;

  // Assist is an explicitly invoked result view, not a search mode. Typing or
  // submitting continues to use normal catalog search unless the sparkle
  // button was deliberately tapped.
  bool _assistMode = false;
  DiscoveryAssistResponse? _assistResponse;
  int _assistRequestSerial = 0;
  bool _isAsking = false;
  String _askedPrompt = '';
  String? _assistError;
  String? _sourceSelectionStatus;
  String? _sourceSelectionRetryDecisionId;

  ResearchSnapshot? _researchSnapshot;
  List<ResearchEvent> _researchEvents = const [];
  List<String> _researchCandidateOrder = const [];
  int _researchEpoch = 0;
  int _researchLastEventSequence = 0;
  int _researchPollStep = 0;
  bool _isCreatingResearch = false;
  DateTime? _researchStartedAt;

  @override
  void initState() {
    super.initState();
    widget.commandFocusController?.register(_queryFocusNode);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final api = context.watch<ApiClient>();
    if (!identical(_client, api)) {
      final previous = _client;
      previous?.authSessionChanges.removeListener(_resetOwner);
      _client = api;
      _catalog = CatalogApi(api);
      api.authSessionChanges.addListener(_resetOwner);
      if (previous != null) {
        _resetOwner();
      } else {
        _podcasts = PodcastVisit(_catalog, widget.externalUrlLauncher);
        _enter();
      }
    }
    _discoveryService = DiscoveryService(api);
    _researchService =
        widget.researchService ?? ResearchService(context.read<ApiClient>());
    if (!_didPrimeQueue) {
      _didPrimeQueue = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _refreshQueue(force: true);
      });
    }
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _pollTimer?.cancel();
    _researchPollTimer?.cancel();
    _client?.authSessionChanges.removeListener(_resetOwner);
    if (_client != null) {
      _visit
        ..removeListener(_visited)
        ..rest();
    }
    _uploadRequest?.cancel();
    widget.commandFocusController?.unregister(_queryFocusNode);
    _podcasts.dispose();
    _queryFocusNode.dispose();
    _queryController.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    if (_sourceSelectionStatus != null ||
        _sourceSelectionRetryDecisionId != null) {
      setState(_clearSourceSelectionStatus);
    }
    // Editing always returns to ordinary search. AI is only invoked by its
    // explicit inline control, never by keystrokes or the keyboard action.
    if (_assistMode) {
      setState(() {
        _assistMode = false;
        _resetAssist();
      });
    }

    final next = value.trim();
    if (!_visit.older) {
      _debounceTimer?.cancel();
      setState(() {});
      if (next == _visit.words || next.isEmpty) {
        _visit.search(next);
        return;
      }
      _debounceTimer = Timer(
          _visit.answersLocally
              ? CatalogBrowser.typingPause(next)
              : const Duration(milliseconds: 350), () {
        if (mounted && _queryController.text.trim() == next) {
          _visit.search(next);
        }
      });
      return;
    }
    if (next == _query && next.isNotEmpty) return;
    _debounceTimer?.cancel();
    setState(_resetSearch);
    _podcasts.search(next.isEmpty ? '' : null);
    if (next.isEmpty) return;
    final visit = _searchRequestSerial;
    // The local index can answer as the listener types. Preserve the longer
    // pause for first-letter drafts and old servers that consult providers.
    final delay = _catalog.indexed
        ? CatalogBrowser.typingPause(next)
        : const Duration(milliseconds: 350);
    _debounceTimer = Timer(delay, () {
      if (!mounted ||
          visit != _searchRequestSerial ||
          _queryController.text.trim() != next) {
        return;
      }
      _runSearch(query: next);
    });
  }

  Future<void> _runSearch(
      {String? query, bool uploads = false, bool legacy = false}) async {
    final text = (query ?? _queryController.text).trim();
    _debounceTimer?.cancel();
    if (!_visit.older) {
      _visit.search(text, submitted: true);
      if (uploads) _visit.open(DiscoverSection.uploads);
      return;
    }
    if (text.isEmpty) {
      setState(_resetSearch);
      return;
    }
    final catalog = _catalog;
    if (!catalog.isCurrent) return;
    _podcasts.search(uploads && !legacy ? null : text);
    if (!uploads) {
      if (_query == text && !_uploads) return;
      setState(() {
        _resetSearch();
        _query = text;
        if (text.runes.length <= 160) {
          final visit = _searchRequestSerial;
          final token = _uploadRequest = CancelToken();
          bool active() =>
              mounted &&
              visit == _searchRequestSerial &&
              catalog.isCurrent &&
              _queryController.text.trim() == text;
          // Dispatch at the debounce boundary rather than a frame later. Only
          // this unavailable first search may downgrade to an older server.
          _firstPage = catalog
              .browse(query: text, cancel: token, current: active)
              .then<CatalogPage?>((page) {
            // If the reply beats the next build, render it immediately. A
            // browser already on screen is awaiting the same future.
            if (active()) _firstPage = page;
            return page;
          }, onError: (Object error) {
            if (active() && catalog.missingIndex(error)) {
              unawaited(_runSearch(query: text, uploads: true, legacy: true));
            }
            return null;
          });
        }
      });
      return;
    }
    _uploadRequest?.cancel();
    final cancel = _uploadRequest = CancelToken();
    final request = ++_searchRequestSerial;
    bool current() =>
        mounted &&
        catalog.isCurrent &&
        identical(catalog, _catalog) &&
        request == _searchRequestSerial &&
        _queryController.text.trim() == text;
    setState(() {
      _clearSourceSelectionStatus();
      _query = text;
      _uploads = true;
      _legacy = legacy;
      _isSearching = true;
      _searchError = null;
      _response = null;
    });
    try {
      final result = await catalog.client.inAuthSession(
          catalog.scope,
          () =>
              _discoveryService.search(text, current: current, cancel: cancel));
      if (current()) setState(() => _response = result);
    } catch (error) {
      if (current()) setState(() => _searchError = _friendlyApiError(error));
    } finally {
      if (current()) setState(() => _isSearching = false);
    }
  }

  Future<void> _retrySection(
    DiscoverySearchResponse original,
    List<String> providers,
  ) async {
    final catalog = _catalog;
    final text = _query;
    bool current() =>
        mounted &&
        identical(original, _response) &&
        catalog.isCurrent &&
        identical(catalog, _catalog) &&
        _queryController.text.trim() == text;
    if (_isSearching || !current()) return;
    final cancel = _uploadRequest = CancelToken();
    setState(() => _isSearching = true);
    try {
      final retry = await catalog.client.inAuthSession(
          catalog.scope,
          () => _discoveryService.search(text,
              providers: providers, current: current, cancel: cancel));
      if (!current() || retry.query != text) return;
      final summaries =
          retry.providers.where((p) => providers.contains(p.provider));
      if (summaries.length != providers.length ||
          !providers
              .every((name) => summaries.any((p) => p.provider == name))) {
        return;
      }
      // A source retry is offered only when no song is selectable. Replace
      // the rows and their selection together; never combine two grants.
      final songs = !providers.contains('musicbrainz');
      if (songs &&
          _collectSourceCandidates(retry)
              .any((c) => !providers.contains(c.provider))) {
        return;
      }
      _response = DiscoverySearchResponse(
        query: original.query,
        results: songs ? retry.results : original.results,
        selection: songs ? retry.selection : original.selection,
        sections: [
          for (final section in original.sections)
            if (!songs || !section.isSources) section,
          for (final section in retry.sections)
            if (songs
                ? section.isSources
                : (section.kind == 'artists' || section.kind == 'albums') &&
                    section.items.every((item) => item.candidate == null) &&
                    !original.sections.any((s) => s.kind == section.kind))
              section,
        ],
        providers: [
          ...original.providers.where((p) => !providers.contains(p.provider)),
          ...summaries,
        ],
      );
    } catch (_) {
      // Keep the original outage and its retry available on transport failure.
    } finally {
      if (mounted && identical(cancel, _uploadRequest)) {
        setState(() => _isSearching = false);
      }
    }
  }

  // Tear down a mode's transient view state in one place: bump its request
  // serial so any in-flight response is ignored on completion, then clear its
  // result/error/prompt/spinner. Callers wrap these in setState. This is the
  // single source of truth the mode toggle, clear, and fallback paths all route
  // through, so the "inactive mode is fully reset" invariant cannot drift.
  void _resetAssist() {
    _clearSourceSelectionStatus();
    _assistRequestSerial++;
    _assistResponse = null;
    _assistError = null;
    _askedPrompt = '';
    _isAsking = false;
    _resetResearch();
  }

  void _resetResearch() {
    _researchEpoch++;
    _researchPollTimer?.cancel();
    _researchPollTimer = null;
    _researchSnapshot = null;
    _researchEvents = const [];
    _researchCandidateOrder = const [];
    _researchLastEventSequence = 0;
    _researchPollStep = 0;
    _isCreatingResearch = false;
    _researchStartedAt = null;
  }

  void _resetSearch() {
    _personalVisit = GlobalKey();
    _uploads = false;
    _legacy = false;
    _firstPage = null;
    _uploadRequest?.cancel();
    _uploadRequest = null;
    _clearSourceSelectionStatus();
    _searchRequestSerial++;
    _response = null;
    _searchError = null;
    _query = '';
    _isSearching = false;
  }

  /// Keyboard submit is intentionally boring: it always runs ordinary search.
  /// AI research is opt-in via the sparkle control beside the field.
  void _onSubmit(String value) {
    final text = value.trim();
    if (text.isEmpty) return;
    unawaited(_history.add(text));
    if (_assistMode) {
      setState(() {
        _assistMode = false;
        _resetAssist();
      });
    }
    final link = Uri.tryParse(text);
    _runSearch(
        query: text,
        uploads: link != null &&
            ['http', 'https'].contains(link.scheme) &&
            link.host.isNotEmpty);
  }

  void _triggerAssist() {
    final prompt = _queryController.text.trim();
    if (prompt.isEmpty) {
      _queryFocusNode.requestFocus();
      return;
    }
    _debounceTimer?.cancel();
    setState(() {
      _podcasts.search(null);
      _assistMode = true;
      _resetSearch();
      _resetAssist();
    });
    _runAssist(prompt: prompt);
  }

  void _dismissAssistResults() {
    final query = _queryController.text.trim();
    setState(() {
      _assistMode = false;
      _resetAssist();
    });
    if (query.isNotEmpty) _runSearch(query: query);
  }

  /// Fall back from a disabled/failing assistant to normal discovery search,
  /// reusing the prompt the user already typed. This is the guarantee that AI
  /// being off or erroring never strands the user.
  void _searchDirectly() {
    final prompt =
        _askedPrompt.isNotEmpty ? _askedPrompt : _queryController.text.trim();
    setState(() {
      _assistMode = false;
      _resetAssist();
    });
    if (prompt.isNotEmpty) {
      _queryController.text = prompt;
      _runSearch(query: prompt);
    }
  }

  Future<void> _runAssist({String? prompt}) async {
    final text = (prompt ?? _queryController.text).trim();
    if (text.startsWith('http://') || text.startsWith('https://')) {
      return _runSynchronousAssist(prompt: text);
    }
    return _runResearch(prompt: text);
  }

  Future<void> _runSynchronousAssist({String? prompt}) async {
    final text = (prompt ?? _queryController.text).trim();
    _debounceTimer?.cancel();
    _resetResearch();
    if (text.isEmpty) {
      setState(_resetAssist);
      return;
    }
    // A monotonic serial (mirroring _runSearch) is the completion guard, not
    // prompt equality: it guarantees a superseded request always releases the
    // spinner and can never overwrite a newer result, even on resubmit of the
    // same prompt or a clear mid-flight.
    final requestId = ++_assistRequestSerial;

    setState(() {
      _clearSourceSelectionStatus();
      _askedPrompt = text;
      _isAsking = true;
      _assistError = null;
    });

    try {
      final response = await _discoveryService.assist(text);
      if (!mounted || requestId != _assistRequestSerial) return;
      setState(() {
        _assistResponse = response;
      });
    } catch (error) {
      if (!mounted || requestId != _assistRequestSerial) return;
      // A transport failure (network/older backend without the route) is not a
      // model "disabled" envelope: surface it as an assist error that still
      // offers the search-directly fallback.
      setState(() {
        _assistResponse = null;
        _assistError = _friendlyApiError(error);
      });
    } finally {
      if (mounted && requestId == _assistRequestSerial) {
        setState(() {
          _isAsking = false;
        });
      }
    }
  }

  Future<void> _runResearch({String? prompt}) async {
    final text = (prompt ?? _queryController.text).trim();
    _debounceTimer?.cancel();
    if (text.isEmpty) {
      setState(_resetAssist);
      return;
    }

    // A natural-language job supersedes any direct-url/synchronous assist
    // request as well as older research polls.
    _assistRequestSerial++;
    final epoch = ++_researchEpoch;
    _researchPollTimer?.cancel();
    _researchPollTimer = null;
    setState(() {
      _clearSourceSelectionStatus();
      _askedPrompt = text;
      _assistResponse = null;
      _assistError = null;
      _isAsking = false;
      _isCreatingResearch = true;
      _researchSnapshot = null;
      _researchEvents = const [];
      _researchCandidateOrder = const [];
      _researchLastEventSequence = 0;
      _researchPollStep = 0;
      _researchStartedAt = DateTime.now();
    });

    try {
      final snapshot = await _researchService.create(query: text);
      if (!_isCurrentResearch(epoch, snapshot.job.id)) return;
      setState(() {
        _applyResearchSnapshot(snapshot);
        _isCreatingResearch = false;
      });
      _scheduleResearchPoll(epoch, snapshot.job.id);
    } on ResearchException catch (error) {
      if (!_isCurrentResearch(epoch, null)) return;
      if (error.canFallBackToAssist) {
        setState(() => _isCreatingResearch = false);
        await _runSynchronousAssist(prompt: text);
        return;
      }
      setState(() {
        _isCreatingResearch = false;
        _assistError = error.message;
      });
    } catch (error) {
      if (!_isCurrentResearch(epoch, null)) return;
      setState(() {
        _isCreatingResearch = false;
        _assistError = _friendlyApiError(error);
      });
    }
  }

  bool _isCurrentResearch(int epoch, String? jobId) {
    if (!mounted || epoch != _researchEpoch || !_assistMode) return false;
    final activeJob = _researchSnapshot?.job.id;
    return jobId == null || activeJob == null || activeJob == jobId;
  }

  void _applyResearchSnapshot(ResearchSnapshot snapshot) {
    final current = _researchSnapshot;
    if (current != null &&
        snapshot.job.id == current.job.id &&
        snapshot.latestRevision.number <= current.latestRevision.number) {
      // Job lifecycle/degradation is mutable, while revisions are immutable.
      // Preserve the rendered revision for equal/older snapshots, but retain
      // authoritative terminal state so polling stops promptly.
      _researchSnapshot = ResearchSnapshot(
        job: snapshot.job,
        revisions: current.revisions,
        latestDegradation: snapshot.latestDegradation,
      );
      return;
    }
    _researchSnapshot = snapshot;
    final latestIds = snapshot.latestRevision.payload.candidates
        .map((candidate) => candidate.candidateId)
        .toList();
    if (_researchCandidateOrder.isEmpty) {
      _researchCandidateOrder = latestIds;
    } else {
      _researchCandidateOrder = [
        ..._researchCandidateOrder.where(latestIds.contains),
        ...latestIds.where((id) => !_researchCandidateOrder.contains(id)),
      ];
    }
  }

  void _scheduleResearchPoll(int epoch, String jobId) {
    _researchPollTimer?.cancel();
    final snapshot = _researchSnapshot;
    if (snapshot == null ||
        !snapshot.job.isActive ||
        !_isCurrentResearch(epoch, jobId)) {
      return;
    }
    final delays = widget.researchPollDelays.isEmpty
        ? const [Duration(seconds: 1)]
        : widget.researchPollDelays;
    final delay = delays[_researchPollStep.clamp(0, delays.length - 1)];
    _researchPollStep++;
    _researchPollTimer = Timer(delay, () => _pollResearch(epoch, jobId));
  }

  Future<void> _pollResearch(int epoch, String jobId) async {
    if (!_isCurrentResearch(epoch, jobId)) return;
    try {
      final results = await Future.wait([
        _researchService.get(jobId),
        _researchService.events(
          jobId,
          afterSequence: _researchLastEventSequence,
        ),
      ]);
      if (!_isCurrentResearch(epoch, jobId)) return;
      final snapshot = results[0] as ResearchSnapshot;
      final page = results[1] as ResearchEventPage;
      setState(() {
        _applyResearchSnapshot(snapshot);
        if (page.events.isNotEmpty) {
          _researchEvents = [..._researchEvents, ...page.events];
          _researchLastEventSequence = page.events.last.sequence;
        }
      });
    } catch (_) {
      // Keep the deterministic revision already on screen. A later poll may
      // recover transient progress transport without replacing it with an error.
    } finally {
      if (_isCurrentResearch(epoch, jobId)) _scheduleResearchPoll(epoch, jobId);
    }
  }

  Future<void> _cancelResearch() async {
    final snapshot = _researchSnapshot;
    if (snapshot == null || !snapshot.job.isActive) return;
    final jobId = snapshot.job.id;
    final epoch = ++_researchEpoch;
    _researchPollTimer?.cancel();
    try {
      final next = await _researchService.cancel(jobId);
      if (!_isCurrentResearchJob(epoch, jobId)) return;
      setState(() {
        _assistError = null;
        _applyResearchSnapshot(next);
      });
      _scheduleResearchPoll(epoch, jobId);
    } catch (error) {
      if (!_isCurrentResearchJob(epoch, jobId)) return;
      setState(() => _assistError = _friendlyApiError(error));
      _scheduleResearchPoll(epoch, jobId);
    }
  }

  Future<void> _retryResearch() async {
    final snapshot = _researchSnapshot;
    if (snapshot == null || !snapshot.job.canRetry) return;
    final jobId = snapshot.job.id;
    final epoch = ++_researchEpoch;
    _researchPollTimer?.cancel();
    try {
      final next = await _researchService.retry(jobId);
      if (!_isCurrentResearchJob(epoch, jobId)) return;
      setState(() {
        _assistError = null;
        _researchPollStep = 0;
        _applyResearchSnapshot(next);
      });
      _scheduleResearchPoll(epoch, jobId);
    } catch (error) {
      if (!_isCurrentResearchJob(epoch, jobId)) return;
      setState(() => _assistError = _friendlyApiError(error));
    }
  }

  bool _isCurrentResearchJob(int epoch, String jobId) {
    return _isCurrentResearch(epoch, jobId) &&
        _researchSnapshot?.job.id == jobId;
  }

  Future<void> _chooseCandidate(
    DiscoveryCandidate candidate,
    DiscoverySelectionSession? selection, {
    int? playlistId,
  }) async {
    if (selection == null || !selection.isPresent || selection.isExpired) {
      _showSelectionRecoveryError();
      return;
    }
    await _submitSourceChoice(
      candidate,
      selection,
      SourceSelectionAction.selected,
      playlistId: playlistId,
    );
  }

  Future<void> _chooseResearchCandidate(
    ResearchCandidate researchCandidate, {
    int? playlistId,
  }) async {
    final snapshot = _researchSnapshot;
    if (snapshot == null) return;
    final candidate = researchCandidate.toDiscoveryCandidate();
    String? recommendedId;
    for (final recommendation
        in snapshot.latestRevision.payload.recommendations) {
      if (recommendation.rank == 1) {
        recommendedId = recommendation.candidateId;
        break;
      }
    }
    if (candidate.candidateId == recommendedId) {
      await _submitResearchChoice(
        candidate,
        SourceSelectionAction.accepted,
        playlistId: playlistId,
      );
      return;
    }
    final reason = await _promptForOverrideReason(candidate, maxLength: 512);
    if (reason == null || !mounted) return;
    await _submitResearchChoice(
      candidate,
      SourceSelectionAction.overridden,
      reason: reason,
      playlistId: playlistId,
    );
  }

  Future<String?> _promptForOverrideReason(
    DiscoveryCandidate candidate, {
    int maxLength = 2000,
  }) async {
    final controller = TextEditingController(text: 'I prefer this version.');
    try {
      return await showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (sheetContext) => Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            0,
            20,
            MediaQuery.viewInsetsOf(sheetContext).bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Choose alternate source',
                style: Theme.of(sheetContext).textTheme.titleLarge,
              ),
              const SizedBox(height: 6),
              Text(
                candidate.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('source_override_reason'),
                controller: controller,
                maxLength: maxLength,
                minLines: 2,
                maxLines: 4,
                textCapitalization: TextCapitalization.sentences,
                decoration: const InputDecoration(
                  labelText: 'Why this source?',
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton(
                  onPressed: () {
                    final value = controller.text.trim();
                    Navigator.of(
                      sheetContext,
                    ).pop(value.isEmpty ? 'I prefer this version.' : value);
                  },
                  child: const Text('Choose source'),
                ),
              ),
            ],
          ),
        ),
      );
    } finally {
      // The modal completes before its dismissal animation stops rebuilding
      // the TextField, so keep the controller alive through that transition.
      await Future<void>.delayed(kThemeAnimationDuration);
      controller.dispose();
    }
  }

  Future<void> _submitResearchChoice(
    DiscoveryCandidate candidate,
    SourceSelectionAction action, {
    String? reason,
    int? playlistId,
  }) async {
    final snapshot = _researchSnapshot;
    if (snapshot == null) return;
    final key = _candidateKey(candidate);
    final provider = context.read<QueueProvider>();
    if (!candidate.downloadable ||
        _pendingCandidateKeys.contains(key) ||
        _queuedTrackFor(provider, candidate) != null) {
      return;
    }
    setState(() => _pendingCandidateKeys.add(key));
    _ensurePolling();
    SourceSelectionDecision? decision;
    try {
      decision = await _researchService.review(
        jobId: snapshot.job.id,
        candidateId: candidate.candidateId,
        action: action,
        reason: reason,
      );
      await provider.addSourceDecision(decision.id, playlistId: playlistId);
      if (!mounted) return;
      setState(() {
        _sourceSelectionStatus = action == SourceSelectionAction.accepted
            ? 'Selected ${candidate.title} as recommended.'
            : 'Selected ${candidate.title}. ${decision?.reason ?? reason ?? ''}';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        if (decision != null) {
          _sourceSelectionRetryDecisionId = decision.id;
          _sourceSelectionStatus =
              'Source choice saved. Queue is unavailable; retry adding it.';
        } else {
          _assistError = 'That source choice could not be saved. Try again.';
        }
      });
      // See _submitSourceChoice: the playlist caller owns that message.
      if (playlistId != null) rethrow;
    } finally {
      if (mounted) {
        setState(() => _pendingCandidateKeys.remove(key));
        _ensurePolling();
      }
    }
  }

  Future<void> _submitSourceChoice(
    DiscoveryCandidate candidate,
    DiscoverySelectionSession selection,
    SourceSelectionAction action, {
    String? reason,
    int? playlistId,
  }) async {
    final key = _candidateKey(candidate);
    final provider = context.read<QueueProvider>();
    if (!candidate.downloadable ||
        _pendingCandidateKeys.contains(key) ||
        _queuedTrackFor(provider, candidate) != null) {
      return;
    }

    setState(() {
      _pendingCandidateKeys.add(key);
      _searchError = null;
    });
    _ensurePolling();

    SourceSelectionDecision? decision;
    try {
      final createdDecision =
          await context.read<ApiClient>().createSourceSelection(
                sessionId: selection.sessionId,
                candidateId: candidate.candidateId,
                action: action,
                reason: reason,
              );
      decision = createdDecision;
      await provider.addSourceDecision(
        createdDecision.id,
        playlistId: playlistId,
      );
      if (!mounted) return;
      setState(() {
        _sourceSelectionStatus = 'Added ${candidate.title} to imports.';
      });
    } catch (error) {
      if (!mounted) return;
      if (decision != null) {
        setState(() {
          _sourceSelectionRetryDecisionId = decision!.id;
          _sourceSelectionStatus =
              'Source choice saved. Queue is unavailable; retry adding it.';
        });
      } else {
        _showSelectionRecoveryError();
      }
      // A playlist-targeted choice has a caller waiting to name the playlist
      // in its own message; the status line above cannot say which one.
      if (playlistId != null) rethrow;
    } finally {
      if (mounted) {
        setState(() {
          _pendingCandidateKeys.remove(key);
        });
        _ensurePolling();
      }
    }
  }

  Future<void> _retrySourceSelectionQueue() async {
    final decisionId = _sourceSelectionRetryDecisionId;
    if (decisionId == null) return;
    try {
      await context.read<QueueProvider>().addSourceDecision(decisionId);
      if (!mounted) return;
      setState(() {
        _sourceSelectionRetryDecisionId = null;
        _sourceSelectionStatus = 'Source choice added to queue.';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _sourceSelectionStatus =
            'Source choice saved. Queue is unavailable; retry adding it.';
      });
    }
  }

  void _clearSourceSelectionStatus() {
    _sourceSelectionStatus = null;
    _sourceSelectionRetryDecisionId = null;
  }

  void _showSelectionRecoveryError() {
    const message =
        'That source choice expired or is unavailable. Run the search again.';
    if (!mounted) return;
    setState(() {
      if (_assistMode) {
        _assistError = message;
      } else {
        _searchError = message;
      }
    });
  }

  Future<void> _refreshQueue({bool force = false}) async {
    if (!mounted || _isPollingQueue) return;
    final provider = context.read<QueueProvider>();
    if (provider.queueServiceDisabled) {
      _pollTimer?.cancel();
      _pollTimer = null;
      return;
    }
    if (!force && !_queueHasActiveWork(provider)) {
      _ensurePolling();
      return;
    }

    _isPollingQueue = true;
    try {
      await provider.loadQueue();
    } finally {
      _isPollingQueue = false;
      if (mounted) {
        _ensurePolling();
      } else {
        _pollTimer?.cancel();
        _pollTimer = null;
      }
    }
  }

  void _ensurePolling() {
    if (!mounted) {
      _pollTimer?.cancel();
      _pollTimer = null;
      return;
    }

    final provider = context.read<QueueProvider>();
    if (provider.queueServiceDisabled || !_queueHasActiveWork(provider)) {
      _pollTimer?.cancel();
      _pollTimer = null;
      return;
    }

    _pollTimer ??= Timer.periodic(const Duration(seconds: 2), (_) {
      _refreshQueue();
    });
  }

  bool _queueHasActiveWork(QueueProvider provider) {
    if (provider.queueServiceDisabled) return false;
    if (_pendingCandidateKeys.isNotEmpty) return true;
    return provider.queue.tracks.any(
      (track) =>
          track.queueStatus == TrackQueueStatus.pending ||
          track.queueStatus == TrackQueueStatus.downloading,
    );
  }

  QueueTrack? _queuedTrackFor(
    QueueProvider provider,
    DiscoveryCandidate candidate,
  ) {
    final key = _candidateKey(candidate);
    for (final track in provider.queue.tracks) {
      if (track.sourceCandidateId != null && track.sourceCandidateId == key) {
        return track;
      }
      if (track.sourceUrl != null && track.sourceUrl == candidate.sourceUrl) {
        return track;
      }
    }
    return null;
  }

  String _candidateKey(DiscoveryCandidate candidate) {
    return candidate.candidateId.isNotEmpty
        ? candidate.candidateId
        : candidate.sourceUrl;
  }

  bool get _noCatalog => _blankUnavailable && !_catalog.indexed;

  @override
  Widget build(BuildContext context) {
    final queue = context.watch<QueueProvider>();
    if (!_visit.older) return _discover(context, queue);
    final showLegacy =
        _assistMode || _uploads || (_query.isEmpty && _noCatalog);
    final catalog = _catalog;
    final query = _query;
    final visit = _searchRequestSerial;
    bool current() =>
        mounted &&
        identical(catalog, _catalog) &&
        catalog.isCurrent &&
        visit == _searchRequestSerial &&
        !_assistMode &&
        !_uploads &&
        _queryController.text.trim() == query;
    final pending = !_assistMode && query != _queryController.text.trim();
    final personal = query.isEmpty && current()
        ? PersonalPicksSection(
            key: _personalVisit,
            api: catalog,
            current: current,
            openOriginal: widget.externalUrlLauncher,
            findSources: (song) {
              if (!current()) return;
              final text = [song.artist, song.displayTitle]
                  .whereType<String>()
                  .join(' ');
              _queryController.text = text;
              _runSearch(query: text, uploads: true);
            })
        : null;
    return Scaffold(
        appBar: AppBar(
            title: const Text('Discover',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            actions: [
              if (showLegacy && !queue.queueServiceDisabled)
                IconButton(
                    tooltip: 'Refresh queue status',
                    onPressed: () => _refreshQueue(force: true),
                    icon: const Icon(Icons.refresh))
            ]),
        body: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Column(children: [
                ListenableBuilder(
                    listenable: _podcasts,
                    builder: (_, __) => _buildSearchBox()),
                RecentSearches(
                    controller: _queryController,
                    focusNode: _queryFocusNode,
                    store: _history,
                    onSelected: (query) {
                      _queryController.text = query;
                      _queryController.selection =
                          TextSelection.collapsed(offset: query.length);
                      _queryFocusNode.unfocus();
                      _onSubmit(query);
                    }),
              ])),
          Expanded(
              child: !catalog.isCurrent
                  ? const CatalogNotice('Sign in again')
                  : pending
                      ? const CatalogLoading()
                      : showLegacy
                          ? _legacyResults(queue, personal)
                          : query.runes.length > 160
                              ? const CatalogNotice(
                                  'Search with up to 160 characters')
                              : CatalogBrowser(
                                  key: ValueKey((catalog, query, visit)),
                                  catalog: catalog,
                                  query: query,
                                  current: current,
                                  firstPage: _firstPage,
                                  personal: personal,
                                  podcasts: _podcasts,
                                  openOriginal: widget.externalUrlLauncher,
                                  onOtherUploads: () {
                                    if (current()) _runSearch(uploads: true);
                                  },
                                  onUnavailable: query.isNotEmpty
                                      ? null
                                      : () {
                                          if (current() && !catalog.indexed) {
                                            setState(
                                                () => _blankUnavailable = true);
                                          }
                                        })),
        ]));
  }

  Widget _discover(BuildContext context, QueueProvider queue) {
    final draft = _queryController.text.trim();
    return Scaffold(
        appBar:
            adaptiveDesktopAppBar(context, title: DiscoverCopy.title, actions: [
          DiscoverIconButton(
              icon: Icons.file_download_outlined,
              tooltip: DiscoverCopy.imports,
              onPressed: _goToImports),
          MenuAnchor(
              controller: _moreMenu,
              style: discoverMenuStyle(context),
              alignmentOffset: const Offset(-312, 0),
              menuChildren: [
                DiscoverMenuItem(
                    key: const ValueKey('search_ai_button'),
                    icon: Icons.auto_awesome,
                    label: DiscoverCopy.askAi,
                    last: true,
                    onPressed: _triggerAssist)
              ],
              child: DiscoverIconButton(
                  key: const ValueKey('discover_more'),
                  icon: Icons.more_vert,
                  tooltip: DiscoverCopy.more,
                  label: DiscoverCopy.moreForDiscover,
                  onPressed: () =>
                      _moreMenu.isOpen ? _moreMenu.close() : _moreMenu.open())),
        ]),
        body: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Divider(height: 1),
          DiscoverField(
              fieldKey: const ValueKey('search_assist_input'),
              controller: _queryController,
              focusNode: _queryFocusNode,
              hint: DiscoverCopy.searchMusic,
              onChanged: _onQueryChanged,
              onSubmitted: _onSubmit,
              onClear: () {
                _queryController.clear();
                _onQueryChanged('');
                _queryFocusNode.requestFocus();
              }),
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: RecentSearches(
                  controller: _queryController,
                  focusNode: _queryFocusNode,
                  store: _history,
                  onSelected: (query) {
                    _queryController.text = query;
                    _queryFocusNode.unfocus();
                    _onSubmit(query);
                  })),
          if (!_assistMode)
            ListenableBuilder(
                listenable: _podcasts,
                builder: (_, __) => DiscoverTabs<DiscoverSection>(
                        selected: _visit.section,
                        onSelected: _visit.open,
                        tabs: [
                          const DiscoverTab(
                              DiscoverSection.all, DiscoverCopy.all),
                          const DiscoverTab(
                              DiscoverSection.songs, DiscoverCopy.songs),
                          const DiscoverTab(
                              DiscoverSection.artists, DiscoverCopy.artists),
                          const DiscoverTab(
                              DiscoverSection.albums, DiscoverCopy.albums),
                          const DiscoverTab(
                              DiscoverSection.uploads, DiscoverCopy.uploads),
                          if (_podcasts.configured)
                            const DiscoverTab(DiscoverSection.podcasts,
                                DiscoverCopy.podcasts),
                        ])),
          Expanded(
              child: !_catalog.isCurrent
                  ? const CatalogNotice('Sign in again')
                  : _assistMode
                      ? ListView(
                          key: const ValueKey('discover_assist'),
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 56),
                          children: _buildCatalogBody(queue))
                      : draft != _visit.words
                          ? const SingleChildScrollView(
                              physics: NeverScrollableScrollPhysics(),
                              child: DiscoverSkeleton(
                                  label: DiscoverCopy.searchingMusic, rows: 12))
                          : AddStripHost(
                              api: _catalog, child: _section(context, queue))),
        ]));
  }

  final _moreMenu = MenuController();

  Widget _section(BuildContext context, QueueProvider queue) {
    final visit = _visit;
    final words = visit.words;
    if (visit.section == DiscoverSection.podcasts) {
      return PodcastList(_podcasts);
    }
    if (words.isEmpty) return _blank();
    if (visit.section == DiscoverSection.uploads) {
      final search = visit.uploads;
      if (search == null) {
        return const SingleChildScrollView(
            physics: NeverScrollableScrollPhysics(),
            child: DiscoverSkeleton(
                label: DiscoverCopy.searchingUploads, rows: 12));
      }
      return UploadsTab(
          key: ObjectKey(search),
          search: search,
          stateOf: (candidate) => _uploadState(queue, candidate),
          onAdd: _addUpload,
          onOpen: (link) => unawaited(_openLink(link)));
    }
    if (words.runes.length > 160) {
      return const CatalogNotice('Search with up to 160 characters');
    }
    final list = visit.list;
    if (list == null) return const SizedBox.shrink();
    return ListenableBuilder(
        listenable: _podcasts,
        builder: (_, __) => MusicResults(
            key: ObjectKey(list),
            list: list,
            words: words,
            emptyText: switch (visit.section) {
              DiscoverSection.songs => DiscoverCopy.noSongs,
              DiscoverSection.artists => DiscoverCopy.noArtists,
              DiscoverSection.albums => DiscoverCopy.noAlbums,
              _ => DiscoverCopy.noMatches,
            },
            onSearchUploads: () => visit.open(DiscoverSection.uploads),
            onSearchPodcasts: _podcasts.configured
                ? () => visit.open(DiscoverSection.podcasts)
                : null));
  }

  /// Before any words: suggestions, then new releases where a catalog is
  /// published.
  Widget _blank() {
    final catalog = _catalog;
    bool current() =>
        mounted &&
        identical(catalog, _catalog) &&
        catalog.isCurrent &&
        !_assistMode &&
        _queryController.text.trim().isEmpty;
    final personal = PersonalPicksSection(
        key: _personalVisit,
        api: catalog,
        current: current,
        openOriginal: widget.externalUrlLauncher,
        alone: _noCatalog,
        findSources: (song) {
          if (!current()) return;
          final text =
              [song.artist, song.displayTitle].whereType<String>().join(' ');
          _queryController.text = text;
          _runSearch(query: text, uploads: true);
        });
    if (_noCatalog) {
      // Room for the strip that reports an Add.
      return ListView(
          padding: const EdgeInsets.only(bottom: 56), children: [personal]);
    }
    return CatalogBrowser(
        key: ObjectKey(catalog),
        catalog: catalog,
        query: '',
        current: current,
        personal: personal,
        openOriginal: widget.externalUrlLauncher,
        onUnavailable: () {
          if (mounted && !catalog.indexed) {
            setState(() => _blankUnavailable = true);
          }
        });
  }

  UploadState _uploadState(QueueProvider queue, DiscoveryCandidate candidate) {
    final key = _candidateKey(candidate);
    if (_pendingCandidateKeys.contains(key)) return UploadState.adding;
    final track = _queuedTrackFor(queue, candidate);
    return switch (track?.queueStatus) {
      // It is in the Library once it has a track, not when a job is accepted.
      TrackQueueStatus.playable when _libraryTrackId(track) != null =>
        UploadState.added,
      TrackQueueStatus.failed => UploadState.failed,
      null =>
        _failedUploads.contains(key) ? UploadState.failed : UploadState.idle,
      _ => UploadState.adding,
    };
  }

  final _failedUploads = <String>{};
  final _usedSelections = <String>{};

  Future<void> _addUpload(FoundUpload upload) async {
    final key = _candidateKey(upload.candidate);
    final queue = context.read<QueueProvider>();
    final search = _visit.uploads;
    final catalog = _catalog;
    if (search == null || _pendingCandidateKeys.contains(key)) return;
    setState(() {
      _pendingCandidateKeys.add(key);
      _failedUploads.remove(key);
    });
    try {
      if (_queuedTrackFor(queue, upload.candidate) case final failed?) {
        await queue.retryTrack(failed);
        return;
      }
      var selection = upload.selection;
      var candidate = upload.candidate;
      if (selection == null ||
          !selection.isPresent ||
          selection.isExpired ||
          _usedSelections.contains(selection.sessionId)) {
        final fresh = await search.renew(upload);
        selection = fresh?.selection;
        candidate = fresh?.candidate ?? candidate;
      }
      if (!mounted || !catalog.isCurrent) return;
      if (selection == null || !selection.isPresent) {
        throw StateError('No selection for this upload');
      }
      _usedSelections.add(selection.sessionId);
      final decision = await catalog.client.createSourceSelection(
          sessionId: selection.sessionId,
          candidateId: candidate.candidateId,
          action: SourceSelectionAction.selected);
      await queue.addSourceDecision(decision.id);
    } catch (_) {
      _failedUploads.add(key);
    } finally {
      if (mounted) {
        setState(() => _pendingCandidateKeys.remove(key));
        _ensurePolling();
      }
    }
  }

  Future<void> _openLink(Uri link) async {
    try {
      await (widget.externalUrlLauncher?.call(link) ??
          launchUrl(link, mode: LaunchMode.externalApplication));
    } catch (_) {
      // The listener stays where they were either way.
    }
  }

  void _findRecordings() {
    final api = _catalog;
    final query = _query;
    final visit = _searchRequestSerial;
    bool current() =>
        mounted &&
        visit == _searchRequestSerial &&
        api.recordingsEnabled &&
        !_assistMode &&
        _legacy &&
        query.isNotEmpty &&
        _queryController.text.trim() == query;
    if (!current()) return;
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => Scaffold(
            appBar: AppBar(title: const Text('Find recordings')),
            body: CatalogBrowser(
                catalog: api,
                query: query,
                snapshot: true,
                current: current,
                openOriginal: widget.externalUrlLauncher))));
  }

  Widget _legacyResults(QueueProvider queue, Widget? personal) {
    final available = !queue.queueServiceDisabled;
    return RefreshIndicator(
        onRefresh: () async {
          await Future.wait([
            if (_assistMode && _askedPrompt.isNotEmpty)
              _runAssist(prompt: _askedPrompt)
            else if (_query.isNotEmpty)
              _runSearch(uploads: true, legacy: _legacy),
            if (available) _refreshQueue(force: true),
          ]);
        },
        child: ListView(
            key: const ValueKey('discover_uploads'),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 112),
            children: [
              if (personal != null) personal,
              if (!_assistMode && (!_uploads || _legacy))
                PodcastSection(_podcasts),
              if (!_assistMode &&
                  _legacy &&
                  _query.isNotEmpty &&
                  _catalog.recordingsEnabled)
                Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                        onPressed: _findRecordings,
                        icon: const Icon(Icons.library_music_outlined),
                        label: const Text('Find recordings')))
              else if (!_assistMode && _legacy)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Text('External search · No local catalog',
                      style: Theme.of(context).textTheme.bodySmall),
                ),
              if (_uploads && !_legacy)
                Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                        onPressed: () {
                          if (_noCatalog) {
                            _queryController.clear();
                            _onQueryChanged('');
                          } else {
                            _runSearch();
                          }
                        },
                        icon: const Icon(Icons.arrow_back),
                        label: Text(_noCatalog
                            ? 'Back to Discover'
                            : 'Back to catalog'))),
              _buildResultTabs(),
              const SizedBox(height: 6),
              if (_assistMode || _query.isNotEmpty) ..._buildCatalogBody(queue),
              const SizedBox(height: 16),
              if (available) _buildQueueAffordance(queue),
            ]));
  }

  List<Widget> _buildCatalogBody(QueueProvider queueProvider) {
    final queueError =
        queueProvider.queueServiceDisabled ? null : queueProvider.error;
    final modeError = _assistMode ? _assistError : _searchError;
    return [
      // A queue-load error is only shown when the active mode is otherwise
      // clean, so the mode's own error card stays the primary message.
      if (modeError == null && queueError != null)
        _buildErrorCard(queueError, () => _refreshQueue(force: true)),
      const SizedBox(height: 12),
      if (_assistMode) ...[
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            key: const ValueKey('search_assist_dismiss'),
            onPressed: _dismissAssistResults,
            icon: const Icon(Icons.arrow_back, size: 16),
            label: const Text('Back to search'),
          ),
        ),
        ..._buildAssistBody(queueProvider),
      ] else
        ..._buildSearchModeBody(queueProvider),
    ];
  }

  List<Widget> _buildSearchModeBody(QueueProvider queueProvider) {
    if (_searchError != null) {
      final request = _searchRequestSerial;
      return [
        _buildErrorCard(
            _legacy && _catalog.recordingsEnabled
                ? 'External search unavailable'
                : _searchError!, () async {
          if (!mounted ||
              request != _searchRequestSerial ||
              _queryController.text.trim() != _query) {
            return;
          }
          await _runSearch(query: _query, uploads: true, legacy: _legacy);
        }),
      ];
    }
    return [
      if (_sourceSelectionStatus != null) _buildSourceSelectionStatus(),
      if (_response != null) _buildProviderRow(_response!.providers),
      const SizedBox(height: 12),
      _buildResultsSection(
        queueProvider,
        queueAvailable: !queueProvider.queueServiceDisabled,
      ),
    ];
  }

  Widget _buildResultTabs() {
    return SizedBox(
      // TabBar reserves a 2dp indicator/divider lane, so the 50dp container
      // leaves each actual tab a full 48dp touch target.
      height: 50,
      child: DefaultTabController(
        key: ValueKey('search_result_tabs_${_resultTab.name}'),
        length: SearchResultTab.values.length,
        initialIndex: _resultTab.index,
        child: TabBar(
          key: const ValueKey('search_result_tabs'),
          onTap: (index) =>
              setState(() => _resultTab = SearchResultTab.values[index]),
          labelPadding: EdgeInsets.zero,
          tabs: [
            for (final tab in SearchResultTab.values)
              Tab(
                key: ValueKey('search_result_tab_${tab.name}'),
                height: 50,
                text: tab.label,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchBox() {
    return TextField(
      key: const ValueKey('search_assist_input'),
      controller: _queryController,
      focusNode: _queryFocusNode,
      minLines: 1,
      maxLines: 1,
      textInputAction: TextInputAction.search,
      onChanged: _onQueryChanged,
      onSubmitted: _onSubmit,
      decoration: InputDecoration(
        hintText: _podcasts.configured
            ? 'Search music and podcasts'
            : 'Search songs, artists and albums',
        prefixIcon: const Icon(Icons.travel_explore),
        suffixIcon: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              key: const ValueKey('search_ai_button'),
              tooltip: 'Ask AI',
              onPressed: _triggerAssist,
              icon: const Icon(Icons.auto_awesome),
            ),
            if (_queryController.text.isNotEmpty)
              IconButton(
                tooltip: 'Clear search',
                onPressed: () {
                  _queryController.clear();
                  _onQueryChanged('');
                },
                icon: const Icon(Icons.clear),
              ),
          ],
        ),
        suffixIconConstraints: const BoxConstraints(minWidth: 48),
        border: const OutlineInputBorder(borderRadius: BorderRadius.zero),
      ),
    );
  }

  List<Widget> _buildAssistBody(QueueProvider queueProvider) {
    if (_isCreatingResearch || _researchSnapshot != null) {
      return _buildResearchBody(queueProvider);
    }
    if (_assistError != null) {
      return [
        _buildAssistStatusBanner(
          icon: Icons.error_outline,
          message: _assistError!,
          tone: _AssistTone.error,
          showRetry: true,
        ),
      ];
    }

    if (_isAsking) {
      return const [
        Padding(
          padding: EdgeInsets.symmetric(vertical: 48),
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }

    final response = _assistResponse;
    if (response == null) {
      return [
        _buildEmptyPanel(
          icon: Icons.auto_awesome,
          title: 'Ask for a song or paste a link',
          body:
              'Describe what you want — "that live Porter Robinson Shelter from YouTube" — or paste a YouTube/SoundCloud link. Results are grounded in your real sources, never invented by the model.',
        ),
      ];
    }

    final widgets = <Widget>[];

    if (_sourceSelectionStatus != null) {
      widgets.add(_buildSourceSelectionStatus());
    }

    // Status banners explain a degraded model and always keep a one-tap path
    // back to normal discovery search.
    if (response.isDisabled) {
      widgets.add(
        _buildAssistStatusBanner(
          icon: Icons.info_outline,
          message: response.assistantText.isNotEmpty
              ? response.assistantText
              : 'AI assist is not configured. You can still discover directly or paste a YouTube/SoundCloud link.',
          tone: _AssistTone.info,
        ),
      );
    } else if (response.isError) {
      widgets.add(
        _buildAssistStatusBanner(
          icon: Icons.error_outline,
          message: response.assistantText.isNotEmpty
              ? response.assistantText
              : 'The assistant is unavailable right now. You can still discover directly or paste a link.',
          tone: _AssistTone.error,
          showRetry: true,
        ),
      );
    } else if (response.assistantText.isNotEmpty) {
      widgets.add(
        _buildAssistantTextCard(
          response.assistantText,
          showProvenanceNote: response.hasGroundedResults,
        ),
      );
    }

    final verification = response.verification;
    if (verification != null) {
      widgets.add(_buildVerificationDisclosure(verification));
    }

    final clarification = response.clarification;
    if (clarification != null && clarification.question.isNotEmpty) {
      widgets.add(_buildClarificationCard(clarification));
    }

    if (response.caveats.isNotEmpty) {
      widgets.add(_buildCaveatsCard(response.caveats));
    }

    final providers =
        response.search?.providers ?? const <DiscoveryProviderSummary>[];
    if (providers.isNotEmpty) {
      widgets.add(_buildProviderRow(providers));
    }

    // Grounded direct-URL candidates (resolver output). Each reuses the same
    // result tile and its explicit queue control as normal search — nothing is
    // ever auto-queued.
    if (response.candidates.isNotEmpty) {
      widgets.add(const SizedBox(height: 8));
      widgets.add(_buildSectionHeader(Icons.link, 'Direct link'));
      for (final candidate in response.candidates) {
        widgets.add(
          _buildResultTile(
            queueProvider,
            candidate,
            selection: response.directSelection,
            queueAvailable: !queueProvider.queueServiceDisabled,
          ),
        );
      }
    }

    // Grounded provider search sections (tracks / artists / albums / sources).
    final sections =
        response.search?.sections ?? const <DiscoverySearchSection>[];
    for (final section in sections) {
      widgets.add(const SizedBox(height: 8));
      widgets.add(
        _buildSearchSection(
          queueProvider,
          section,
          selection: response.searchSelection,
          queueAvailable: !queueProvider.queueServiceDisabled,
        ),
      );
    }

    // Honest empty state: the assistant ran but could ground nothing actionable.
    if (response.isOk &&
        !response.hasGroundedResults &&
        clarification == null) {
      widgets.add(
        _buildEmptyPanel(
          icon: Icons.search_off,
          title: 'No grounded sources',
          body:
              'The assistant could not find queueable sources for that. Try adding an artist, title, or a direct link.',
        ),
      );
    }

    return widgets;
  }

  List<Widget> _buildResearchBody(QueueProvider queueProvider) {
    final snapshot = _researchSnapshot;
    if (snapshot == null) {
      return const [
        Padding(
          padding: EdgeInsets.symmetric(vertical: 48),
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    final latest = snapshot.latestRevision;
    final byId = {
      for (final candidate in latest.payload.candidates)
        candidate.candidateId: candidate,
    };
    final candidates = _researchCandidateOrder
        .map((id) => byId[id])
        .whereType<ResearchCandidate>()
        .toList(growable: false);
    return [
      if (_assistError != null)
        _buildAssistStatusBanner(
          icon: Icons.error_outline,
          message: _assistError!,
          tone: _AssistTone.error,
          showRetry: true,
        ),
      if (_sourceSelectionStatus != null) _buildSourceSelectionStatus(),
      _buildResearchStatus(snapshot),
      const SizedBox(height: 8),
      _buildSectionHeader(Icons.travel_explore, 'Research results'),
      const SizedBox(height: 8),
      for (final researchCandidate in candidates)
        _buildResultTile(
          queueProvider,
          researchCandidate.toDiscoveryCandidate(),
          stableKey: ValueKey(
            'research_candidate_${researchCandidate.candidateId}',
          ),
          onChoose: ({int? playlistId}) => _chooseResearchCandidate(
            researchCandidate,
            playlistId: playlistId,
          ),
          queueAvailable: !queueProvider.queueServiceDisabled,
        ),
      if (candidates.isEmpty)
        _buildEmptyPanel(
          icon: Icons.search_off,
          title: 'No grounded sources',
          body:
              'The deterministic search found no queueable sources for that prompt.',
        ),
    ];
  }

  Widget _buildResearchStatus(ResearchSnapshot snapshot) {
    final colors = Theme.of(context).colorScheme;
    final degradation = snapshot.latestDegradation;
    final elapsed = _researchStartedAt == null
        ? ''
        : ' ${DateTime.now().difference(_researchStartedAt!).inSeconds}s elapsed';
    final event = _researchEvents.isEmpty ? null : _researchEvents.last;
    final stage = snapshot.latestRevision.payload.stage.replaceAll('_', ' ');
    final active = snapshot.job.isActive;
    final message = degradation == null
        ? '${active ? 'Researching' : 'Research'}: $stage.$elapsed'
        : 'Research degraded: ${degradation.code.replaceAll('_', ' ')}. Baseline results remain available.$elapsed';
    return Semantics(
      liveRegion: true,
      label:
          '$message${event == null ? '' : ' Latest progress: ${event.kind.replaceAll('_', ' ')}.'}',
      child: Card(
        key: const ValueKey('research_status'),
        color: degradation == null
            ? colors.secondaryContainer
            : colors.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                degradation == null
                    ? Icons.manage_search
                    : Icons.warning_amber_outlined,
                color: degradation == null
                    ? colors.onSecondaryContainer
                    : colors.onErrorContainer,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  message,
                  style: TextStyle(
                    color: degradation == null
                        ? colors.onSecondaryContainer
                        : colors.onErrorContainer,
                  ),
                ),
              ),
              if (active)
                IconButton(
                  key: const ValueKey('research_cancel'),
                  tooltip: 'Cancel research',
                  onPressed: _cancelResearch,
                  icon: const Icon(Icons.cancel_outlined),
                )
              else if (snapshot.job.canRetry)
                IconButton(
                  key: const ValueKey('research_retry'),
                  tooltip: 'Retry research',
                  onPressed: _retryResearch,
                  icon: const Icon(Icons.refresh),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAssistantTextCard(
    String text, {
    required bool showProvenanceNote,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      key: const ValueKey('assist_text_card'),
      margin: const EdgeInsets.only(bottom: 4),
      color: colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.auto_awesome, size: 20, color: colorScheme.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(text, style: const TextStyle(height: 1.3)),
                  // The provenance note only appears when grounded candidates
                  // actually follow, so it never promises results that the
                  // honest "no grounded sources" empty state then contradicts.
                  if (showProvenanceNote) ...[
                    const SizedBox(height: 4),
                    Text(
                      'AI-assisted. Candidates below come from your sources, not the model.',
                      style: TextStyle(
                        fontSize: 11,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (_sourceSelectionRetryDecisionId != null) ...[
              const SizedBox(width: 8),
              TextButton(
                key: const ValueKey('source_selection_retry'),
                onPressed: _retrySourceSelectionQueue,
                child: const Text('Retry queue'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildAssistStatusBanner({
    required IconData icon,
    required String message,
    required _AssistTone tone,
    bool showRetry = false,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final background = tone == _AssistTone.error
        ? colorScheme.errorContainer
        : colorScheme.secondaryContainer;
    final foreground = tone == _AssistTone.error
        ? colorScheme.onErrorContainer
        : colorScheme.onSecondaryContainer;
    return Card(
      key: const ValueKey('assist_status_banner'),
      color: background,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, color: foreground),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(message, style: TextStyle(color: foreground)),
                ),
              ],
            ),
            const SizedBox(height: 6),
            // Wrap (not Row) so Retry + Discover directly reflow instead of
            // overflowing the narrow mobile-web viewport when both are present.
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                children: [
                  if (showRetry)
                    TextButton(
                      onPressed: () => _runAssist(prompt: _askedPrompt),
                      child: const Text('Retry'),
                    ),
                  TextButton(
                    key: const ValueKey('assist_search_directly'),
                    onPressed: _searchDirectly,
                    child: const Text('Discover directly'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildVerificationDisclosure(
    DiscoveryAssistVerification verification,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('assist_verification_disclosure'),
      margin: const EdgeInsets.only(bottom: 4),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colorScheme.outlineVariant)),
      ),
      child: ExpansionTile(
        initiallyExpanded: false,
        tilePadding: const EdgeInsets.symmetric(horizontal: 4),
        childrenPadding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
        leading: Icon(Icons.fact_check_outlined, color: colorScheme.primary),
        title: const Text(
          'Why this result?',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        children: [
          if (verification.interpretedQuery.isNotEmpty)
            _buildVerificationDetail(
              icon: Icons.manage_search_outlined,
              title: 'Interpreted query',
              detail: verification.interpretedQuery,
            ),
          if (verification.groundingSources.isNotEmpty) ...[
            const SizedBox(height: 8),
            _buildVerificationHeading('Grounded Sources'),
            const SizedBox(height: 4),
            ...verification.groundingSources.map(_buildGroundingSourceRow),
          ],
          if (verification.checks.isNotEmpty) ...[
            const SizedBox(height: 8),
            _buildVerificationHeading('Checks'),
            const SizedBox(height: 4),
            ...verification.checks.map(_buildVerificationCheckRow),
          ],
          if (verification.unverified.isNotEmpty) ...[
            const SizedBox(height: 8),
            _buildVerificationHeading('Not verified'),
            const SizedBox(height: 4),
            ...verification.unverified.map(
              (item) => _buildVerificationDetail(
                icon: Icons.help_outline,
                title: _verificationLabel(item, fallback: 'Unverified item'),
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildVerificationHeading(String text) {
    return Text(
      text,
      style: Theme.of(
        context,
      ).textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
    );
  }

  Widget _buildGroundingSourceRow(DiscoveryAssistGroundingSource source) {
    final provider = source.provider.isNotEmpty ? source.provider : source.kind;
    final label = provider.isNotEmpty ? provider : 'Source';
    final count = source.candidateCount;
    final status = source.status.isNotEmpty ? source.status : 'unknown';
    return _buildVerificationDetail(
      icon: _verificationStatusIcon(status),
      title: '$label • $count ${count == 1 ? 'candidate' : 'candidates'}',
      detail: '${_verificationLabel(source.kind, fallback: 'Source')} • '
          '${_verificationStatusLabel(status)}',
      color: _verificationStatusColor(status),
    );
  }

  Widget _buildVerificationCheckRow(DiscoveryAssistVerificationCheck check) {
    final status = check.status.isNotEmpty ? check.status : 'unknown';
    final title = check.id == 'grounded_sources'
        ? 'Source grounding'
        : _verificationLabel(check.id, fallback: 'Check');
    return _buildVerificationDetail(
      icon: _verificationStatusIcon(status),
      title: title,
      detail: check.detail.isNotEmpty
          ? check.detail
          : _verificationStatusLabel(status),
      color: _verificationStatusColor(status),
    );
  }

  Widget _buildVerificationDetail({
    required IconData icon,
    required String title,
    String? detail,
    Color? color,
  }) {
    final textColor = color ?? Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: textColor),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 13)),
                if (detail != null && detail.isNotEmpty)
                  Text(
                    detail,
                    style: TextStyle(fontSize: 12, color: textColor),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  IconData _verificationStatusIcon(String status) {
    switch (status.trim().toLowerCase()) {
      case 'pass':
      case 'passed':
      case 'ok':
      case 'success':
        return Icons.check_circle_outline;
      case 'warn':
      case 'warning':
      case 'degraded':
        return Icons.warning_amber_outlined;
      case 'fail':
      case 'failed':
      case 'error':
        return Icons.error_outline;
      default:
        return Icons.info_outline;
    }
  }

  Color _verificationStatusColor(String status) {
    final colorScheme = Theme.of(context).colorScheme;
    switch (status.trim().toLowerCase()) {
      case 'pass':
      case 'passed':
      case 'ok':
      case 'success':
        return colorScheme.primary;
      case 'warn':
      case 'warning':
      case 'degraded':
        return colorScheme.tertiary;
      case 'fail':
      case 'failed':
      case 'error':
        return colorScheme.error;
      default:
        return colorScheme.onSurfaceVariant;
    }
  }

  String _verificationStatusLabel(String status) {
    switch (status.trim().toLowerCase()) {
      case 'pass':
      case 'passed':
      case 'ok':
      case 'success':
        return 'Passed';
      case 'warn':
      case 'warning':
      case 'degraded':
        return 'Needs attention';
      case 'fail':
      case 'failed':
      case 'error':
        return 'Did not pass';
      default:
        return 'Status unavailable';
    }
  }

  String _verificationLabel(String value, {required String fallback}) {
    final words = value
        .trim()
        .split(RegExp(r'[_:-]+'))
        .where((word) => word.isNotEmpty)
        .map((word) => '${word[0].toUpperCase()}${word.substring(1)}');
    final label = words.join(' ');
    return label.isEmpty ? fallback : label;
  }

  Widget _buildClarificationCard(DiscoveryAssistClarification clarification) {
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      key: const ValueKey('assist_clarification_card'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.help_outline, size: 20, color: colorScheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    clarification.question,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            if (clarification.options.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: clarification.options.map((option) {
                  return ActionChip(
                    label: Text(option),
                    onPressed: () {
                      _queryController.text = option;
                      _runAssist(prompt: option);
                    },
                  );
                }).toList(),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildCaveatsCard(List<String> caveats) {
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      key: const ValueKey('assist_caveats_card'),
      color: colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.info_outline,
                  size: 18,
                  color: colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Text(
                  'Heads up',
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            ...caveats.map(
              (caveat) => Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  '• $caveat',
                  style: TextStyle(
                    fontSize: 12,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSectionHeader(IconData icon, String title) {
    return Row(
      children: [
        Icon(icon, size: 18),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(
              context,
            ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
        ),
      ],
    );
  }

  Widget _buildResultsSection(
    QueueProvider queueProvider, {
    required bool queueAvailable,
  }) {
    if (_query.isEmpty) {
      return _buildEmptyPanel(
        icon: Icons.search,
        title: 'Find external tracks',
        body:
            'Discover a song, artist, or album, then choose a source to import.',
      );
    }

    final response = _response;
    final tab = _resultTab;
    final kind = tab == SearchResultTab.artist ? 'artists' : 'albums';
    final sections = response?.sections ?? const <DiscoverySearchSection>[];
    final entities = tab == SearchResultTab.song
        ? const <DiscoverySearchItem>[]
        : sections
            .where((section) => section.kind == kind)
            .expand((section) => section.items)
            .where((item) => item.candidate == null)
            .toList(growable: false);
    final candidates = tab == SearchResultTab.song && response != null
        ? _collectSourceCandidates(response)
        : const <DiscoveryCandidate>[];
    final failed = <String>[
      for (final p in response?.providers ?? const <DiscoveryProviderSummary>[])
        if (tab == SearchResultTab.song
            ? candidates.isEmpty &&
                (p.provider == 'youtube' || p.provider == 'soundcloud') &&
                p.status != 'ok'
            : entities.isEmpty &&
                p.provider == 'musicbrainz' &&
                p.unavailableFor(kind))
          p.provider,
    ];
    if (_isSearching && (response == null || failed.isNotEmpty)) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 48),
        child: Center(child: CircularProgressIndicator()),
      );
    }

    if (failed.isNotEmpty && response != null) {
      return _buildErrorCard('${tab.label} search unavailable',
          () => _retrySection(response, failed));
    }
    if (sections.isEmpty &&
        (response?.results.isEmpty ?? true) &&
        (response?.providers.every((p) => p.status == 'ok') ?? true)) {
      return ListenableBuilder(
          listenable: _podcasts,
          builder: (_, __) => _podcasts.suppressEmptyState
              ? const SizedBox.shrink()
              : _buildEmptyPanel(
                  icon: Icons.search_off,
                  title: 'No results',
                  body: 'Try a different query.',
                ));
    }

    if (tab == SearchResultTab.song) {
      if (candidates.isEmpty) {
        return _buildEmptyPanel(
          icon: Icons.cloud_off,
          title: 'No downloadable sources',
          body: 'Try Artist or Album for catalog matches, or refine the song.',
        );
      }
      return Column(
        key: const ValueKey('search_sources_primary'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildSectionHeader(Icons.cloud_download, 'Downloadable sources'),
          const SizedBox(height: 6),
          for (final candidate in candidates)
            _buildResultTile(
              queueProvider,
              candidate,
              selection: response!.selection,
              queueAvailable: queueAvailable,
            ),
        ],
      );
    }

    if (entities.isEmpty) {
      return _buildEmptyPanel(
        icon: tab == SearchResultTab.artist
            ? Icons.person_off
            : Icons.album_outlined,
        title: 'No ${tab.label.toLowerCase()} matches',
        body: 'Try Song for downloadable sources or refine your query.',
      );
    }
    return Column(
      key: ValueKey('search_${tab.name}_entities'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildSectionHeader(_sectionIcon(kind), '${tab.label}s'),
        const SizedBox(height: 6),
        for (final item in entities) _buildEntityTile(item),
      ],
    );
  }

  List<DiscoveryCandidate> _collectSourceCandidates(
    DiscoverySearchResponse response,
  ) {
    final byKey = <String, DiscoveryCandidate>{};
    for (final candidate in response.results) {
      byKey[_candidateKey(candidate)] = candidate;
    }
    for (final section in response.sections) {
      for (final item in section.items) {
        final candidate = item.candidate;
        if (candidate != null) byKey[_candidateKey(candidate)] = candidate;
      }
    }
    return byKey.values
        .where((candidate) => candidate.downloadable)
        .toList(growable: false);
  }

  Widget _buildSearchSection(
    QueueProvider queueProvider,
    DiscoverySearchSection section, {
    DiscoverySelectionSession? selection,
    bool queueAvailable = true,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildSectionHeader(_sectionIcon(section.kind), section.title),
        const SizedBox(height: 8),
        ...section.items.map((item) {
          final candidate = item.candidate;
          if (candidate != null) {
            return _buildResultTile(
              queueProvider,
              candidate,
              selection: selection,
              queueAvailable: queueAvailable,
            );
          }
          return _buildEntityTile(item);
        }),
      ],
    );
  }

  IconData _sectionIcon(String kind) {
    return switch (kind) {
      'tracks' => Icons.music_note,
      'artists' => Icons.person,
      'albums' => Icons.album,
      'sources' => Icons.cloud_download,
      _ => Icons.search,
    };
  }

  Widget _buildEntityTile(DiscoverySearchItem item) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            CircleAvatar(
              radius: 22,
              child: Icon(_entityIcon(item.kind), size: 22),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      height: 1.18,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (item.displaySubtitle.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      item.displaySubtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        fontSize: 12,
                        height: 1.16,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: () {
                _queryController.text = item.title;
                _runSearch(query: item.title);
              },
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('Discover', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
      ),
    );
  }

  IconData _entityIcon(String kind) {
    return switch (kind) {
      'track' => Icons.music_note,
      'artist' => Icons.person,
      'album' => Icons.album,
      _ => Icons.search,
    };
  }

  Widget _buildResultTile(
    QueueProvider queueProvider,
    DiscoveryCandidate candidate, {
    DiscoverySelectionSession? selection,
    Key? stableKey,
    _ChooseCandidate? onChoose,
    bool queueAvailable = true,
  }) {
    final queuedTrack =
        queueAvailable ? _queuedTrackFor(queueProvider, candidate) : null;
    final pending = _pendingCandidateKeys.contains(_candidateKey(candidate));
    final canPreview = _previewUri(candidate) != null;
    return Card(
      key: stableKey,
      margin: const EdgeInsets.only(bottom: 8),
      child: NowPlayingRow(
        trackId: queuedTrack?.queueStatus == TrackQueueStatus.playable
            ? queuedTrack?.playbackTrackId
            : null,
        child: InkWell(
          onTap: canPreview ? () => _previewSource(candidate) : null,
          borderRadius: BorderRadius.circular(12),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final mobile = constraints.maxWidth < 520;
              return Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    _buildThumb(
                      candidate.thumbnailUrl,
                      overlay: queueAvailable
                          ? _queuedOverlay(queuedTrack, pending)
                          : null,
                      size: mobile ? 42 : 48,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            candidate.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14,
                              height: 1.18,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            candidate.displaySubtitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Theme.of(
                                context,
                              ).colorScheme.onSurfaceVariant,
                              fontSize: 12,
                              height: 1.16,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    _buildCandidateActions(
                      queueProvider: queueProvider,
                      candidate: candidate,
                      queuedTrack: queuedTrack,
                      pending: pending,
                      mobile: mobile,
                      canPreview: canPreview,
                      selection: selection,
                      onChoose: onChoose,
                      queueAvailable: queueAvailable,
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildCandidateActions({
    required QueueProvider queueProvider,
    required DiscoveryCandidate candidate,
    required QueueTrack? queuedTrack,
    required bool pending,
    required bool mobile,
    required bool canPreview,
    required DiscoverySelectionSession? selection,
    required bool queueAvailable,
    _ChooseCandidate? onChoose,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (canPreview)
          IconButton(
            key: ValueKey(
              'discover_preview_source_${_candidateKey(candidate)}',
            ),
            tooltip: 'Preview source',
            onPressed: () => _previewSource(candidate),
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 40, height: 40),
            padding: EdgeInsets.zero,
            iconSize: 20,
            icon: const Icon(Icons.play_circle_outline),
          ),
        if (canPreview && queueAvailable) const SizedBox(width: 4),
        if (queueAvailable)
          _buildQueueAction(
            queueProvider,
            candidate,
            queuedTrack,
            pending: pending,
            mobile: mobile,
            selection: selection,
            onChoose: onChoose,
          ),
        if (canPreview || queueAvailable) const SizedBox(width: 4),
        IconButton(
          key: ValueKey('discover_result_more_${_candidateKey(candidate)}'),
          tooltip: 'More actions',
          onPressed: () => _showCandidateActions(
            candidate,
            queuedTrack,
            selection: selection,
            onChoose: onChoose,
          ),
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints.tightFor(width: 40, height: 40),
          padding: EdgeInsets.zero,
          iconSize: 20,
          icon: const Icon(Icons.more_vert),
        ),
      ],
    );
  }

  /// Row overflow for a Discover result.
  ///
  /// Playlists hold library tracks, and a catalog candidate only becomes one
  /// once its import has finished. The action stays enabled regardless and
  /// sequences that import itself, so the affordance means the same thing on
  /// every row.
  void _showCandidateActions(
    DiscoveryCandidate candidate,
    QueueTrack? queuedTrack, {
    DiscoverySelectionSession? selection,
    _ChooseCandidate? onChoose,
  }) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          children: [
            Text(
              candidate.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(
                sheetContext,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            ListTile(
              key: ValueKey(
                'discover_add_to_playlist_${_candidateKey(candidate)}',
              ),
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.playlist_add),
              title: const Text('Add to playlist'),
              subtitle: _libraryTrackId(queuedTrack) == null
                  ? const Text('Imports this result first')
                  : null,
              onTap: () {
                Navigator.of(sheetContext).pop();
                _addCandidateToPlaylist(
                  candidate,
                  queuedTrack,
                  selection: selection,
                  onChoose: onChoose,
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  /// The backend track id behind an imported candidate, when it has one.
  /// Source-backed queue items key their row by queue item UUID, so only the
  /// numeric playback id names a track the playlist API will accept.
  int? _libraryTrackId(QueueTrack? queuedTrack) {
    if (queuedTrack == null) return null;
    return int.tryParse(queuedTrack.playbackTrackId ?? queuedTrack.id);
  }

  PlaylistService get _playlistService =>
      widget.playlistService ?? PlaylistService(api: context.read<ApiClient>());

  /// Adds a Discover result to a playlist.
  ///
  /// A result already in the library is added straight away. One that is still
  /// a catalog entry has no track id yet — a download job only gains one when
  /// it completes, minutes later — so the chosen playlist is handed to the
  /// server with the import instead. The download job carries the target and
  /// the track lands in the playlist on completion, which survives the user
  /// leaving this screen and the app being killed.
  Future<void> _addCandidateToPlaylist(
    DiscoveryCandidate candidate,
    QueueTrack? queuedTrack, {
    DiscoverySelectionSession? selection,
    _ChooseCandidate? onChoose,
  }) async {
    final trackId = _libraryTrackId(queuedTrack);
    if (trackId != null) {
      await showAddToPlaylistSheet(
        context,
        playlistService: _playlistService,
        trackIds: [trackId],
      );
      return;
    }

    final playlist = await pickPlaylist(
      context,
      playlistService: _playlistService,
      title: 'Add to playlist after import',
    );
    if (playlist == null || !mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    try {
      if (onChoose != null) {
        await onChoose(playlistId: playlist.id);
      } else {
        await _chooseCandidate(candidate, selection, playlistId: playlist.id);
      }
    } on ApiException catch (error) {
      _showPlaylistTargetFailure(messenger, error, playlist.name);
      return;
    } catch (_) {
      messenger.showSnackBar(
        AppSnackBar(
          key: const ValueKey('discover_playlist_import_failed'),
          content: Text('Could not import "${candidate.title}".'),
        ),
      );
      return;
    }
    if (!mounted) return;

    messenger.showSnackBar(
      AppSnackBar(
        key: const ValueKey('discover_playlist_deferred_notice'),
        content: Text(
          'Downloading "${candidate.title}". It will be added to '
          '"${playlist.name}" when the download finishes.',
        ),
      ),
    );
  }

  /// Reports a rejected playlist target in the server's own terms, so a
  /// playlist that was deleted or is not the caller's does not read as a
  /// generic queue failure.
  void _showPlaylistTargetFailure(
    ScaffoldMessengerState messenger,
    ApiException error,
    String playlistName,
  ) {
    final message = switch (error.errorCode) {
      'PLAYLIST_NOT_FOUND' => '"$playlistName" no longer exists.',
      'FORBIDDEN' => 'You cannot add to "$playlistName".',
      'PLAYLIST_TARGET_UNAVAILABLE' =>
        'This server cannot add downloads to a playlist yet.',
      _ => 'Could not add this to "$playlistName".',
    };
    messenger.showSnackBar(
      AppSnackBar(
        key: const ValueKey('discover_playlist_import_failed'),
        content: Text(message),
      ),
    );
  }

  Future<void> _previewSource(DiscoveryCandidate candidate) async {
    final uri = _previewUri(candidate);
    if (uri == null) return;
    final opened = await (widget.externalUrlLauncher?.call(uri) ??
        launchUrl(uri, mode: LaunchMode.externalApplication));
    if (!opened && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(
          const AppSnackBar(content: Text('Could not preview source')));
    }
  }

  Uri? _previewUri(DiscoveryCandidate candidate) {
    final uri = Uri.tryParse(candidate.sourceUrl);
    return uri != null &&
            uri.hasAuthority &&
            uri.host.isNotEmpty &&
            (uri.scheme.toLowerCase() == 'http' ||
                uri.scheme.toLowerCase() == 'https')
        ? uri
        : null;
  }

  Widget _buildSourceSelectionStatus() {
    final colors = Theme.of(context).colorScheme;
    return Card(
      key: const ValueKey('source_selection_status'),
      color: colors.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Row(
          children: [
            Icon(Icons.fact_check_outlined, color: colors.onPrimaryContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _sourceSelectionStatus!,
                style: TextStyle(color: colors.onPrimaryContainer),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQueueAction(
    QueueProvider queueProvider,
    DiscoveryCandidate candidate,
    QueueTrack? queuedTrack, {
    required bool pending,
    required bool mobile,
    required DiscoverySelectionSession? selection,
    _ChooseCandidate? onChoose,
  }) {
    final queued = queuedTrack != null || pending;
    if (queued) {
      return ConstrainedBox(
        constraints: BoxConstraints(maxWidth: mobile ? 92 : 120),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            _buildResultStatusPill(candidate, queuedTrack, pending),
            const SizedBox(height: 4),
            TextButton(
              key: ValueKey('search_view_queue_${_candidateKey(candidate)}'),
              onPressed: _goToImports,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('View imports', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
      );
    }

    final choose = onChoose ??
        ({int? playlistId}) =>
            _chooseCandidate(candidate, selection, playlistId: playlistId);
    final onPressed = !candidate.downloadable ? null : () => choose();
    if (mobile) {
      return IconButton.filledTonal(
        tooltip: 'Add to queue',
        onPressed: onPressed,
        constraints: const BoxConstraints.tightFor(width: 48, height: 48),
        padding: EdgeInsets.zero,
        iconSize: 20,
        icon: const Icon(Icons.queue_music),
      );
    }

    return FilledButton.tonalIcon(
      onPressed: onPressed,
      style: FilledButton.styleFrom(
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        minimumSize: const Size(84, 36),
      ),
      icon: const Icon(Icons.queue_music, size: 18),
      label: const Text('Add', style: TextStyle(fontSize: 13)),
    );
  }

  Widget _buildResultStatusPill(
    DiscoveryCandidate candidate,
    QueueTrack? queuedTrack,
    bool pending,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final status = pending
        ? TrackQueueStatus.pending
        : queuedTrack?.queueStatus ?? TrackQueueStatus.pending;
    final (label, icon, background, foreground) = switch (status) {
      TrackQueueStatus.playable => (
          'Playable',
          Icons.check_circle,
          colorScheme.primaryContainer,
          colorScheme.onPrimaryContainer,
        ),
      TrackQueueStatus.failed => (
          'Needs retry',
          Icons.error,
          colorScheme.errorContainer,
          colorScheme.onErrorContainer,
        ),
      TrackQueueStatus.downloading => (
          'Downloading',
          Icons.downloading,
          colorScheme.secondaryContainer,
          colorScheme.onSecondaryContainer,
        ),
      TrackQueueStatus.pending => (
          pending ? 'Pending' : 'Queued',
          Icons.schedule,
          colorScheme.secondaryContainer,
          colorScheme.onSecondaryContainer,
        ),
    };

    return DecoratedBox(
      key: ValueKey('search_queue_status_${_candidateKey(candidate)}'),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: foreground),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: foreground,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQueueAffordance(QueueProvider provider) {
    final count = provider.queue.length + _pendingCandidateKeys.length;
    if (count == 0) return const SizedBox.shrink();

    return Card(
      key: const ValueKey('search_queue_affordance'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            const Icon(Icons.queue_music),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '$count item${count == 1 ? '' : 's'} in Import queue',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            TextButton.icon(
              onPressed: _goToImports,
              icon: const Icon(Icons.open_in_new, size: 18),
              label: const Text('View imports'),
            ),
          ],
        ),
      ),
    );
  }

  IconData? _queuedOverlay(QueueTrack? track, bool pending) {
    if (pending) return Icons.schedule;
    return switch (track?.queueStatus) {
      TrackQueueStatus.playable => Icons.check,
      TrackQueueStatus.failed => Icons.error,
      TrackQueueStatus.downloading => Icons.downloading,
      TrackQueueStatus.pending => Icons.schedule,
      null => null,
    };
  }

  void _goToImports() {
    context.go('/queue/imports');
  }

  Widget _buildProviderRow(List<DiscoveryProviderSummary> providers) {
    if (providers.isEmpty) return const SizedBox.shrink();
    final available =
        providers.where((provider) => provider.status == 'ok').length;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: InkWell(
        key: const ValueKey('search_provider_summary'),
        borderRadius: BorderRadius.circular(8),
        onTap: () => _showProviderDetails(providers),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: [
              Icon(
                available == providers.length
                    ? Icons.check_circle_outline
                    : Icons.info_outline,
                size: 16,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '$available/${providers.length} sources available',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ),
              const Icon(Icons.chevron_right, size: 18),
            ],
          ),
        ),
      ),
    );
  }

  void _showProviderDetails(List<DiscoveryProviderSummary> providers) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          children: [
            Text(
              'Discover sources',
              style: Theme.of(
                sheetContext,
              ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            for (final provider in providers)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  provider.status == 'ok'
                      ? Icons.check_circle_outline
                      : Icons.error_outline,
                ),
                title: Text('${provider.provider} · ${provider.status}'),
                subtitle: Text(
                  [
                    '${provider.resultCount} result${provider.resultCount == 1 ? '' : 's'}',
                    '${provider.elapsedMs}ms',
                    if (provider.errorKind != null)
                      'Error kind: ${provider.errorKind}',
                    if (provider.errorMessage != null) provider.errorMessage!,
                  ].join(' • '),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildThumb(String? url, {IconData? overlay, double size = 48}) {
    return SizedBox(
      width: size,
      height: size,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (url != null)
              Image.network(
                url,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => _thumbPlaceholder(size: size),
              )
            else
              _thumbPlaceholder(size: size),
            if (overlay != null)
              DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.42),
                ),
                child: Icon(overlay, color: Colors.white, size: size * 0.48),
              ),
          ],
        ),
      ),
    );
  }

  Widget _thumbPlaceholder({double size = 48}) {
    return Container(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Icon(
        Icons.music_note,
        size: size * 0.46,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }

  Widget _buildErrorCard(
    String message,
    Future<void> Function() onRetry, {
    String label = 'Retry',
  }) {
    return Card(
      color: Theme.of(context).colorScheme.errorContainer,
      margin: const EdgeInsets.only(top: 12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.error_outline,
              color: Theme.of(context).colorScheme.onErrorContainer,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                message,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onErrorContainer,
                ),
              ),
            ),
            TextButton(onPressed: onRetry, child: Text(label)),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyPanel({
    required IconData icon,
    required String title,
    required String body,
    Key? key,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).dividerColor),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        children: [
          Icon(icon, size: 42, color: Theme.of(context).colorScheme.outline),
          const SizedBox(height: 10),
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          Text(
            body,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  String _friendlyApiError(Object error) {
    if (error is DioException) {
      if (error.type == DioExceptionType.receiveTimeout ||
          error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.sendTimeout) {
        return 'Search took too long to respond. Try again.';
      }
      final data = error.response?.data;
      if (data is Map<String, dynamic>) {
        return data['message'] as String? ?? error.message ?? 'Request failed.';
      }
      return error.message ?? 'Request failed.';
    }
    if (error is DiscoveryException) return error.message;
    return error.toString();
  }
}

/// Tone for an assist status banner: an informational disabled state versus a
/// recoverable error. Both keep the search-directly fallback.
enum _AssistTone { info, error }
