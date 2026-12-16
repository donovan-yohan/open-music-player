import 'dart:async';
import 'package:flutter/foundation.dart';
import '../storage/offline_download_store.dart';
import 'download_service.dart';
import '../../shared/formatters/byte_formatter.dart';
import '../../shared/models/models.dart';

export 'download_service.dart' show DownloadProgress;

class DownloadState extends ChangeNotifier {
  final DownloadService _downloadService;
  final OfflineDownloadStore _db;

  StreamSubscription<DownloadProgress>? _progressSubscription;

  List<DownloadedTrack> _downloads = [];
  final Map<int, DownloadProgress> _activeProgress = {};
  int _totalSizeBytes = 0;
  // A completed-list snapshot can be in flight when a lookup revokes a row.
  Set<int>? _removedDuringLoad;

  List<DownloadedTrack> get downloads => _downloads;
  Map<int, DownloadProgress> get activeProgress => _activeProgress;
  int get totalSizeBytes => _totalSizeBytes;
  bool get isLoading => _removedDuringLoad != null;
  int get downloadCount => _downloads.length;

  String get formattedTotalSize => formatBytes(_totalSizeBytes);

  DownloadState({
    required DownloadService downloadService,
    required OfflineDownloadStore db,
  })  : _downloadService = downloadService,
        _db = db {
    _init();
  }

  void _init() {
    if (kIsWeb) {
      return;
    }

    _progressSubscription =
        _downloadService.progressStream.listen(_onProgressUpdate);
    loadDownloads();
  }

  void _onProgressUpdate(DownloadProgress progress) {
    final id = progress.trackId;
    switch (progress.status) {
      case DownloadStatus.downloading:
        _activeProgress[id] = progress;
      case DownloadStatus.completed:
        _activeProgress.remove(id);
        loadDownloads();
        return;
      case DownloadStatus.pending:
      case DownloadStatus.failed:
        // A lookup may invalidate a file during loadDownloads itself. Drop
        // just that device copy rather than starting another validation pass.
        _activeProgress.remove(id);
        _removedDuringLoad?.add(id);
        final index = _downloads.indexWhere((d) => d.trackId == id);
        if (index != -1) {
          _totalSizeBytes -= _downloads.removeAt(index).fileSizeBytes;
        }
    }
    notifyListeners();
  }

  Future<void> loadDownloads() async {
    final removed = _removedDuringLoad = <int>{};
    notifyListeners();

    try {
      // Reconcile stored state with the filesystem first so a completed row
      // whose file vanished (or an interrupted download) never surfaces as a
      // usable download.
      await _downloadService.validateStoredArtifacts();
      final rows = await _db.getAllDownloadedTracks();
      if (!identical(_removedDuringLoad, removed)) return;
      _downloads = rows.where((d) => !removed.contains(d.trackId)).toList();
      _totalSizeBytes = _downloads.fold(0, (sum, d) => sum + d.fileSizeBytes);
    } finally {
      if (identical(_removedDuringLoad, removed)) {
        _removedDuringLoad = null;
        notifyListeners();
      }
    }
  }

  Future<void> downloadTrack(Track track) async {
    await _downloadService.downloadTrack(track);
  }

  Future<void> retryDownload(Track track) async {
    await _downloadService.retryDownload(track);
  }

  Future<void> downloadPlaylist(Playlist playlist) async {
    await _downloadService.downloadPlaylist(playlist);
  }

  /// Downloads a whole collection (playlist, Liked Songs, ...), skipping the
  /// tracks already on disk. See [DownloadService.downloadTracks] for why a
  /// repeated call cannot duplicate a job.
  Future<void> downloadTracks(Iterable<Track> tracks) async {
    await _downloadService.downloadTracks(tracks);
  }

  /// Ids with a validated completed artifact on disk.
  ///
  /// The synchronous counterpart to [isDownloaded], for collection-level UI
  /// that would otherwise need one `Future` per row to render a single label.
  Set<int> get downloadedTrackIds => {
        for (final download in _downloads) download.trackId,
      };

  void cancelDownload(int trackId) {
    _downloadService.cancelDownload(trackId);
    _activeProgress.remove(trackId);
    notifyListeners();
  }

  Future<void> deleteDownload(int trackId) =>
      _downloadService.deleteDownload(trackId);

  Future<void> deleteAllDownloads() async {
    await _downloadService.deleteAllDownloads();
    _removedDuringLoad = null;
    _downloads.clear();
    _activeProgress.clear();
    _totalSizeBytes = 0;
    notifyListeners();
  }

  Future<bool> isDownloaded(int trackId) async {
    return _downloadService.isDownloaded(trackId);
  }

  bool isDownloading(int trackId) {
    return _activeProgress.containsKey(trackId);
  }

  DownloadProgress? getProgress(int trackId) {
    return _activeProgress[trackId];
  }

  Future<String?> getLocalPath(int trackId) async {
    return _downloadService.localAudioPath(trackId);
  }

  @override
  void dispose() {
    _removedDuringLoad = null;
    _progressSubscription?.cancel();
    super.dispose();
  }
}
