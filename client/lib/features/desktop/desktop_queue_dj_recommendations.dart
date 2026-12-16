part of 'desktop_queue_dj_library.dart';

/// The first deck sets the tempo. The peer is context, not an alternate clock.
typedef DesktopDjMix = ({
  Object identity,
  int? anchor,
  int? peer,
  String label,
  double? bpm,
});

/// Kept by the console (not the tab), never persisted or shared across accounts.
class DesktopDjDismissals {
  Object? _owner;
  final _hidden = <int>{};

  void _bind(Object owner) {
    if (_owner == owner) return;
    _owner = owner;
    _hidden.clear();
  }
}

// A drag holds both rendered destination offers. Never ask the drop target
// for a new offer after an assignment, selection or account change.
class _RecommendationDrag {
  const _RecommendationDrag(this.current, this.a, this.b);
  final bool Function() current;
  final VoidCallback? a, b;
}

class DesktopDjDeckTarget extends StatelessWidget {
  const DesktopDjDeckTarget(
      {super.key, required this.primary, required this.child});
  final bool primary;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    VoidCallback? offer(_RecommendationDrag drag) => primary ? drag.a : drag.b;
    return DragTarget<_RecommendationDrag>(
      key: ValueKey('queue_dj_drop_${primary ? 'a' : 'b'}'),
      onWillAcceptWithDetails: (details) =>
          details.data.current() && offer(details.data) != null,
      onAcceptWithDetails: (details) {
        if (details.data.current()) offer(details.data)?.call();
      },
      builder: (context, candidates, _) => DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: candidates.isEmpty
              ? null
              : Border.all(
                  color: Theme.of(context).colorScheme.primary, width: 3),
        ),
        child: child,
      ),
    );
  }
}

/// A separate device download. Completion never submits a deck action.
class _RecommendationDownload extends StatefulWidget {
  const _RecommendationDownload(
      {required super.key,
      required this.track,
      required this.current,
      required this.start});
  final Future<void> Function(DownloadState) start;
  final Track track;
  final bool Function() current;

  @override
  State<_RecommendationDownload> createState() =>
      _RecommendationDownloadState();
}

class _RecommendationDownloadState extends State<_RecommendationDownload> {
  bool _pending = false, _failed = false;

  Future<void> _download(
      DownloadState downloads, Track track, bool Function() current) async {
    if (!mounted ||
        _pending ||
        !current() ||
        downloads.isDownloading(track.id)) {
      return;
    }
    setState(() => _pending = true);
    var complete = false;
    try {
      if (!await downloads.isDownloaded(track.id)) {
        if (!mounted ||
            !current() ||
            !identical(context.read<DownloadState?>(), downloads)) {
          return;
        }
        await widget.start(downloads);
      }
      // A handled transfer failure also completes the service future.
      complete = await downloads.isDownloaded(track.id);
    } catch (_) {
      complete = false;
    } finally {
      if (mounted) {
        setState(() {
          _pending = false;
          _failed = !complete;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final downloads = context.watch<DownloadState?>();
    final track = widget.track, current = widget.current;
    if (downloads == null) return const SizedBox.shrink();
    if (downloads.downloadedTrackIds.contains(track.id)) {
      return const Tooltip(
          message: 'Downloaded',
          child: SizedBox.square(
              dimension: 40, child: Icon(Icons.download_done, size: 20)));
    }
    if (_pending || downloads.isDownloading(track.id)) {
      return const Center(
          widthFactor: 2,
          child: SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(
                  strokeWidth: 2, semanticsLabel: 'Downloading')));
    }
    return IconButton(
      tooltip: _failed ? 'Retry download' : 'Download to device',
      icon: Icon(_failed ? Icons.refresh : Icons.download_outlined, size: 20),
      onPressed: () => _download(downloads, track, current),
    );
  }
}
