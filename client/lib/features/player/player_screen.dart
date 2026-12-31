import '../../shared/widgets/app_snack_bar.dart';

import 'dart:async';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' as riverpod;
import 'package:go_router/go_router.dart';
import 'package:just_audio/just_audio.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import '../../app/theme.dart';
import '../../core/api/api_client.dart';
import '../../core/audio/playback_context.dart';
import '../../core/audio/playback_media_item_source.dart';
import '../discovery/catalog_transport_actions.dart';
import '../../core/audio/playback_state.dart';
import '../../core/audio/player_presentation.dart';
import 'widgets/radio_waiting.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/services/liked_tracks_state.dart';
import '../../core/services/library_service.dart';
import '../../core/services/playlist_service.dart';
import '../../models/track_analysis.dart';
import '../playlists/add_to_playlist.dart';
import '../library/local_browse_navigation.dart';
import '../library/track_metadata_edit_sheet.dart';
import '../../shared/formatters/source_quality_formatter.dart';
import '../../shared/widgets/playback_resume_feedback.dart';
import 'widgets/song_info_sheet.dart';
import '../dj/dj_entry_hint.dart';

enum _PlayerTimeMode { song, queue }

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key, this.playlistService});

  /// Injectable for tests; defaults to a service over the app-wide
  /// [ApiClient], matching how the library rows build theirs.
  final PlaylistService? playlistService;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  _PlayerTimeMode _timeMode = _PlayerTimeMode.song;
  String? _pendingLikedSeedItem;

  @override
  Widget build(BuildContext context) {
    final player = Consumer<PlaybackState>(
      builder: (context, playback, _) {
        final colors = Theme.of(context).colorScheme;
        final background = Theme.of(context).scaffoldBackgroundColor;
        final item = playback.currentItem;
        final presentation = PlayerPresentation.fromSnapshot(playback.snapshot);
        final queueModeAvailable = _queueModeAvailable(playback);
        final activeTimeMode =
            queueModeAvailable ? _timeMode : _PlayerTimeMode.song;

        return Scaffold(
          backgroundColor: background,
          appBar: AppBar(
            backgroundColor: background,
            leading: IconButton(
              icon: const Icon(Icons.keyboard_arrow_down),
              onPressed: () => Navigator.of(context).pop(),
            ),
            title: Column(
              children: [
                Text(
                  'FROM',
                  style: TextStyle(
                    fontSize: 11,
                    color: colors.onSurfaceVariant,
                    letterSpacing: 1.2,
                  ),
                ),
                Text(
                  playback.playbackContext?.label ??
                      item?.album ??
                      'Unknown Album',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: colors.onSurface,
                  ),
                ),
              ],
            ),
            centerTitle: true,
            actions: [
              if (catalogAudioForItem(item) == null) ...[
                const _DjModeAction(),
                const _DjSessionAction(),
              ],
              IconButton(
                icon: const Icon(Icons.info_outline),
                tooltip: 'Song info',
                onPressed:
                    item == null ? null : () => _showSongInfo(context, item),
              ),
              IconButton(
                icon: const Icon(Icons.queue_music),
                // Queue lives inside the ShellRoute (_shellNavigatorKey). Using
                // push() from this root-level player route re-instantiates the
                // shell navigator, reserving that GlobalKey twice and tripping
                // navigator.dart's keyReservation assertion. go() switches to
                // the queue tab on the single shell, matching the mini-player.
                onPressed: () => context.go('/queue'),
              ),
            ],
          ),
          body: presentation == PlayerPresentation.waiting
              ? Center(
                  child: SingleChildScrollView(
                      child: RadioWaiting(playback: playback)))
              : item == null
                  ? Center(
                      child: Text(
                        'No track playing',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  : SafeArea(
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final horizontalPadding =
                              constraints.maxWidth <= 360 ? 20.0 : 24.0;
                          final artExtent = (constraints.maxHeight * 0.38)
                              .clamp(208.0, 440.0)
                              .toDouble();

                          return SingleChildScrollView(
                            padding: EdgeInsets.symmetric(
                              horizontal: horizontalPadding,
                              vertical: 12,
                            ),
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                minHeight: constraints.maxHeight - 24,
                              ),
                              child: Column(
                                children: [
                                  if (presentation == PlayerPresentation.ended)
                                    Semantics(
                                      liveRegion: true,
                                      child: Text(presentation.label),
                                    ),
                                  const SizedBox(height: 12),
                                  SizedBox.square(
                                    dimension: artExtent,
                                    child: _buildAlbumArt(
                                      context,
                                      item.artUri?.toString(),
                                    ),
                                  ),
                                  const SizedBox(height: 16),
                                  _buildTrackInfo(
                                    context,
                                    _displayTitle(
                                        item, playback, activeTimeMode),
                                    _displaySubtitle(playback, activeTimeMode),
                                    _sourceQuality(item),
                                    // Only the song view's subtitle is an artist;
                                    // the queue view shows a context label, which
                                    // addresses no artist page.
                                    browseArtist:
                                        activeTimeMode == _PlayerTimeMode.song
                                            ? item.artist
                                            : null,
                                  ),
                                  if (playback
                                      .snapshot.pitchPreservationFallback) ...[
                                    const SizedBox(height: 12),
                                    _buildPitchFallbackWarning(context),
                                  ],
                                  const SizedBox(height: 24),
                                  _buildProgressBar(
                                    context,
                                    playback,
                                    activeTimeMode,
                                    queueModeAvailable: queueModeAvailable,
                                  ),
                                  const SizedBox(height: 24),
                                  _buildControls(context, playback),
                                  const SizedBox(height: 16),
                                  _buildSecondaryControls(context, playback),
                                  const SizedBox(height: 12),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
        );
      },
    );
    if (MediaQuery.sizeOf(context).width >= 960) return player;
    return Theme(data: AppTheme.darkTheme, child: player);
  }

  Widget _buildPitchFallbackWarning(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final warning = SoundQPlayerTheme.of(context).queuePending;
    return Container(
      key: const ValueKey('player_pitch_fallback_warning'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: warning.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: warning.withValues(alpha: 0.55)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.tune, size: 18, color: warning),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              'Pitch lock unavailable. Tempo match may alter pitch.',
              style: TextStyle(
                color: colors.onSurface,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ),
    );
  }

  bool _queueModeAvailable(PlaybackState playback) {
    final snapshot = playback.snapshot;
    return snapshot.globalDuration.inMilliseconds > 0 &&
        (playback.queue.length > 1 ||
            playback.playbackContext != null ||
            snapshot.globalDuration != playback.duration);
  }

  void _showSongInfo(BuildContext context, MediaItem item) {
    final trackId = int.tryParse(item.id);
    final apiClient = context.read<ApiClient>();
    final editableTrackId = trackId != null && trackId > 0 ? trackId : null;
    showModalBottomSheet(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      showDragHandle: false,
      isScrollControlled: true,
      builder: (_) => SongInfoSheet(
        title: item.title,
        artist: item.artist,
        sourceQuality: _sourceQuality(item),
        onEditMetadata: editableTrackId == null
            ? null
            : () => _editMetadata(context, item, editableTrackId),
        analysisLoader: () {
          if (trackId == null || trackId <= 0) {
            // No numeric track id (e.g. a placeholder item) — surface the
            // read-only "unavailable" state without hitting the API.
            return Future<TrackAnalysis>.error(StateError('missing track id'));
          }
          return apiClient.getTrackAnalysis(trackId);
        },
      ),
    );
  }

  /// Opens the per-user metadata editor for the playing item.
  ///
  /// The already-loaded [MediaItem] is the only metadata this screen has, so
  /// the editor is seeded from it. A saved edit does not rewrite the live
  /// media item — the player keeps showing the queued title until the track is
  /// queued again — so the confirmation says so rather than implying otherwise.
  Future<void> _editMetadata(
    BuildContext context,
    MediaItem item,
    int trackId,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final result = await showTrackMetadataEditSheet(
      context: context,
      trackId: trackId,
      title: item.title,
      artist: item.artist,
      album: item.album,
      // The playback payload carries no override flag, so "Reset to original"
      // stays a Library-row action.
      hasMetadataOverride: false,
      libraryService: LibraryService(context.read<ApiClient>()),
    );
    if (result == null) return;
    messenger.showSnackBar(
      const AppSnackBar(
        content: Text('Updated metadata. The player refreshes on replay.'),
      ),
    );
  }

  Widget _buildAlbumArt(BuildContext context, String? artUrl) {
    return AspectRatio(
      aspectRatio: 1,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          border: Border.fromBorderSide(BorderSide(color: AppTheme.orange)),
        ),
        child: artUrl != null
            ? Image.network(
                artUrl,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => _buildArtPlaceholder(context),
              )
            : _buildArtPlaceholder(context),
      ),
    );
  }

  Widget _buildArtPlaceholder(BuildContext context) {
    return Container(
      key: const ValueKey('player_art_placeholder'),
      color: AppTheme.surfaceRaised,
      child: const Center(
        child: Icon(Icons.music_note, size: 80, color: AppTheme.orange),
      ),
    );
  }

  String _displayTitle(
    MediaItem item,
    PlaybackState playback,
    _PlayerTimeMode mode,
  ) {
    if (mode == _PlayerTimeMode.queue) {
      return playback.playbackContext?.label ?? 'Playback Queue';
    }
    return item.title;
  }

  String? _displaySubtitle(PlaybackState playback, _PlayerTimeMode mode) {
    final item = playback.currentItem;
    if (mode == _PlayerTimeMode.song) {
      return item?.artist ?? 'Unknown Artist';
    }

    final count = playback.queue.length;
    final kind = switch (playback.playbackContext?.kind) {
      PlaybackContextKind.playlist => 'Playlist',
      PlaybackContextKind.album => 'Album',
      PlaybackContextKind.artist => 'Artist',
      PlaybackContextKind.library => 'Library',
      PlaybackContextKind.queue => 'Queue',
      PlaybackContextKind.search => 'Discover',
      null => 'Queue',
    };
    if (count <= 0) return kind;
    final countLabel = count == 1 ? '1 track' : '$count tracks';
    return '$kind · $countLabel';
  }

  Widget _buildTrackInfo(
    BuildContext context,
    String title,
    String? artist,
    String? sourceQuality, {
    String? browseArtist,
  }) {
    final colors = Theme.of(context).colorScheme;
    final artistText = Text(
      artist ?? 'Unknown Artist',
      key: const ValueKey('player_track_artist'),
      style: TextStyle(fontSize: 15, color: colors.onSurfaceVariant),
      textAlign: TextAlign.center,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    return Column(
      children: [
        Text(
          title,
          key: const ValueKey('player_track_title'),
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w800,
            color: colors.onSurface,
          ),
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 8),
        if (canBrowseLocalName(browseArtist))
          InkWell(
            key: const ValueKey('player_artist_link'),
            borderRadius: BorderRadius.circular(8),
            onTap: () => openLocalArtist(context, browseArtist),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: artistText,
            ),
          )
        else
          artistText,
        if (sourceQuality != null) ...[
          const SizedBox(height: 6),
          Text(
            sourceQuality,
            key: const ValueKey('player_source_quality'),
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ],
    );
  }

  String? _sourceQuality(MediaItem item) {
    final extras = item.extras;
    return formatSourceQuality(
      codec: _optionalQualityString(extras?['codec']),
      bitrateKbps: _optionalQualityInt(
        extras?['bitrateKbps'] ?? extras?['bitrate_kbps'],
      ),
      sampleRateHz: _optionalQualityInt(
        extras?['sampleRateHz'] ?? extras?['sample_rate_hz'],
      ),
      channelCount: _optionalQualityInt(
        extras?['channels'] ?? extras?['channelCount'],
      ),
      contentType: _optionalQualityString(
        extras?['contentType'] ?? extras?['content_type'],
      ),
      sizeBytes: _optionalQualityInt(
        extras?['sizeBytes'] ?? extras?['file_size_bytes'] ?? extras?['size'],
      ),
    );
  }

  Widget _buildProgressBar(
    BuildContext context,
    PlaybackState playback,
    _PlayerTimeMode mode, {
    required bool queueModeAvailable,
  }) {
    final snapshot = playback.snapshot;
    final colors = Theme.of(context).colorScheme;
    final playerTheme = SoundQPlayerTheme.of(context);
    final position = mode == _PlayerTimeMode.queue
        ? snapshot.globalPosition
        : playback.position;
    final duration = mode == _PlayerTimeMode.queue
        ? snapshot.globalDuration
        : playback.duration;
    final canSeek = duration.inMilliseconds > 0;

    Duration positionForValue(double value) {
      return Duration(milliseconds: (value * duration.inMilliseconds).round());
    }

    return Column(
      children: [
        if (queueModeAvailable) ...[
          SegmentedButton<_PlayerTimeMode>(
            key: const ValueKey('player_time_mode_switch'),
            segments: const [
              ButtonSegment(
                value: _PlayerTimeMode.song,
                icon: Icon(Icons.music_note),
                label: Text('Song'),
              ),
              ButtonSegment(
                value: _PlayerTimeMode.queue,
                icon: Icon(Icons.queue_music),
                label: Text('Queue'),
              ),
            ],
            selected: {mode},
            showSelectedIcon: false,
            onSelectionChanged: (selection) {
              setState(() => _timeMode = selection.single);
            },
          ),
          const SizedBox(height: 12),
        ],
        SliderTheme(
          data: SliderThemeData(
            trackHeight: 8,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
            activeTrackColor: playerTheme.playhead,
            inactiveTrackColor: playerTheme.waveformBase,
            thumbColor: AppTheme.orange,
            overlayColor: playerTheme.selection,
          ),
          child: Slider(
            key: const ValueKey('player_graphic_progress'),
            value: canSeek
                ? (position.inMilliseconds / duration.inMilliseconds).clamp(
                    0.0,
                    1.0,
                  )
                : 0.0,
            onChangeStart: canSeek
                ? (_) {
                    if (mode == _PlayerTimeMode.queue) {
                      playback.beginTimelineScrub();
                    } else {
                      playback.beginLocalScrub();
                    }
                  }
                : null,
            onChanged: canSeek
                ? (value) {
                    final target = positionForValue(value);
                    if (mode == _PlayerTimeMode.queue) {
                      playback.updateTimelineScrub(target.inMilliseconds);
                    } else {
                      playback.updateLocalScrub(target);
                    }
                  }
                : null,
            onChangeEnd: canSeek
                ? (value) {
                    final target = positionForValue(value);
                    if (mode == _PlayerTimeMode.queue) {
                      unawaited(
                        playback.endTimelineScrub(target.inMilliseconds),
                      );
                    } else {
                      unawaited(playback.endLocalScrub(target));
                    }
                  }
                : null,
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                _formatDuration(position),
                style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
              ),
              Text(
                _formatDuration(duration),
                style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildControls(BuildContext context, PlaybackState playback) {
    final presentation = PlayerPresentation.fromSnapshot(playback.snapshot);
    final item = playback.snapshot.currentMediaItem;
    if (item != null && catalogAudioForItem(item) != null) {
      return Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        IconButton(
            tooltip: presentation.actionLabel,
            iconSize: 40,
            onPressed: playback.togglePlayPause,
            icon: Icon(playback.isPlaying ? Icons.pause : Icons.play_arrow)),
        CatalogTransportActions(item: item, showNext: true, showLike: true),
      ]);
    }
    return PlaybackControls(
      actionLabel: presentation.actionLabel,
      isPlaying: playback.isPlaying,
      shuffleEnabled: playback.shuffleEnabled,
      loopMode: playback.loopMode,
      onShuffle: playback.toggleShuffle,
      onPrevious: playback.previous,
      onPlayPause: () => withPlaybackResumeFeedback(
        context,
        playback,
        presentation == PlayerPresentation.ended
            ? playback.play
            : playback.togglePlayPause,
      ),
      onNext: playback.skipToNext,
      onLoop: playback.cycleLoopMode,
    );
  }

  Widget _buildSecondaryControls(BuildContext context, PlaybackState playback) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    final item = playback.currentItem;
    if (catalogAudioForItem(item) != null) return const SizedBox.shrink();
    final trackId = item == null ? null : int.tryParse(item.id);
    final likedState = context.watch<LikedTracksState?>();
    final payloadLiked = item?.extras?['isLiked'];
    final payloadLikedAccountId = item?.extras?['likedAccountId'] as String?;
    final payloadLikedValue = payloadLiked is bool &&
            likedState?.acceptsPlaybackAccount(payloadLikedAccountId) == true
        ? payloadLiked
        : null;
    final liked = trackId == null
        ? null
        : likedState?.isLiked(trackId) ?? payloadLikedValue;
    final isToggling =
        trackId != null && likedState?.isToggling(trackId) == true;
    if (trackId != null &&
        likedState != null &&
        likedState.isLiked(trackId) == null &&
        payloadLikedValue != null &&
        _pendingLikedSeedItem != item!.id) {
      _pendingLikedSeedItem = item.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        likedState.seedPlaybackValue(
          trackId,
          payloadLikedValue,
          sourceAccountId: payloadLikedAccountId,
        );
      });
    }
    final rawSourceUrl = item?.extras?['sourceUrl'];
    final sourceUrl =
        likedState?.acceptsPlaybackAccount(payloadLikedAccountId) == true &&
                rawSourceUrl is String &&
                rawSourceUrl.trim().isNotEmpty
            ? rawSourceUrl.trim()
            : null;

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        IconButton(
          key: const ValueKey('player_favorite_action'),
          icon: Icon(
            liked == true ? Icons.favorite : Icons.favorite_border,
            color:
                liked == true ? Theme.of(context).colorScheme.primary : color,
          ),
          tooltip: trackId == null
              ? 'Liked status unavailable for local-only track'
              : liked == null
                  ? 'Liked status not loaded yet'
                  : liked
                      ? 'Unlike'
                      : 'Like',
          onPressed: trackId == null ||
                  liked == null ||
                  likedState == null ||
                  isToggling
              ? null
              : () async {
                  try {
                    if (likedState.isLiked(trackId) == null &&
                        payloadLikedValue != null) {
                      likedState.seedPlaybackValue(
                        trackId,
                        payloadLikedValue,
                        sourceAccountId: payloadLikedAccountId,
                      );
                    }
                    await likedState.toggle(trackId);
                  } catch (_) {
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const AppSnackBar(
                        content: Text('Could not update liked status'),
                      ),
                    );
                  }
                },
        ),
        IconButton(
          key: const ValueKey('player_add_to_playlist_action'),
          icon: Icon(Icons.playlist_add, color: color),
          tooltip: trackId == null
              ? 'Playlists need a library track'
              : 'Add to playlist',
          onPressed:
              trackId == null ? null : () => _addToPlaylist(context, trackId),
        ),
        if (item != null)
          SavedSongDiscoveryRadio(key: ObjectKey(item), item: item),
        IconButton(
          key: const ValueKey('player_share_action'),
          icon: Icon(Icons.share, color: color),
          tooltip: sourceUrl == null ? 'Source link unavailable' : 'Share',
          onPressed: sourceUrl == null || item == null
              ? null
              : () async {
                  try {
                    await _shareTrack(context, item, sourceUrl);
                  } catch (_) {
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const AppSnackBar(
                        content: Text('Could not open the share sheet'),
                      ),
                    );
                  }
                },
        ),
      ],
    );
  }

  /// Sits beside the like button rather than behind an AppBar overflow: this
  /// row is where "I am listening to this and want to keep it" already lives,
  /// and a playlist is the other half of that intent.
  Future<void> _addToPlaylist(BuildContext context, int trackId) {
    return showAddToPlaylistSheet(
      context,
      playlistService: widget.playlistService ??
          PlaylistService(api: context.read<ApiClient>()),
      trackIds: [trackId],
    );
  }

  Future<ShareResult> _shareTrack(
    BuildContext context,
    MediaItem item,
    String sourceUrl,
  ) {
    final renderBox = context.findRenderObject() as RenderBox?;
    return SharePlus.instance.share(
      ShareParams(
        text: '${item.title} — $sourceUrl',
        mailToFallbackEnabled: false,
        sharePositionOrigin: renderBox == null
            ? null
            : renderBox.localToGlobal(Offset.zero) & renderBox.size,
      ),
    );
  }

  String _formatDuration(Duration duration) {
    final minutes = duration.inMinutes;
    final seconds = duration.inSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }
}

@visibleForTesting
class PlaybackControls extends StatelessWidget {
  const PlaybackControls({
    super.key,
    this.actionLabel,
    required this.isPlaying,
    required this.shuffleEnabled,
    required this.loopMode,
    required this.onShuffle,
    required this.onPrevious,
    required this.onPlayPause,
    required this.onNext,
    required this.onLoop,
  });

  final String? actionLabel;
  final bool isPlaying;
  final bool shuffleEnabled;
  final LoopMode loopMode;
  final VoidCallback onShuffle;
  final VoidCallback onPrevious;
  final VoidCallback onPlayPause;
  final VoidCallback onNext;
  final VoidCallback onLoop;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final playerTheme = SoundQPlayerTheme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final playButtonSize = constraints.maxWidth < 296 ? 64.0 : 72.0;

        return Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            _ControlIconButton(
              icon: Icons.shuffle,
              color: shuffleEnabled
                  ? playerTheme.playhead
                  : colors.onSurfaceVariant,
              iconSize: 28,
              onPressed: onShuffle,
            ),
            _ControlIconButton(
              icon: Icons.skip_previous,
              color: colors.onSurface,
              iconSize: 40,
              onPressed: onPrevious,
            ),
            SizedBox.square(
              dimension: playButtonSize,
              child: DecoratedBox(
                key: const ValueKey('player_play_pause_surface'),
                decoration: const BoxDecoration(color: AppTheme.orange),
                child: IconButton(
                  icon: Icon(
                    isPlaying ? Icons.pause : Icons.play_arrow,
                    color: AppTheme.background,
                  ),
                  tooltip: actionLabel ?? (isPlaying ? 'Pause' : 'Play'),
                  iconSize: playButtonSize < 72 ? 36 : 40,
                  onPressed: onPlayPause,
                ),
              ),
            ),
            _ControlIconButton(
              icon: Icons.skip_next,
              color: colors.onSurface,
              iconSize: 40,
              onPressed: onNext,
            ),
            _ControlIconButton(
              icon: _loopIcon(loopMode),
              color: loopMode != LoopMode.off
                  ? playerTheme.playhead
                  : colors.onSurfaceVariant,
              iconSize: 28,
              onPressed: onLoop,
            ),
          ],
        );
      },
    );
  }

  static IconData _loopIcon(LoopMode mode) {
    switch (mode) {
      case LoopMode.one:
        return Icons.repeat_one;
      case LoopMode.all:
      case LoopMode.off:
        return Icons.repeat;
    }
  }
}

class _ControlIconButton extends StatelessWidget {
  const _ControlIconButton({
    required this.icon,
    required this.color,
    required this.iconSize,
    required this.onPressed,
  });

  final IconData icon;
  final Color color;
  final double iconSize;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: 48,
      child: IconButton(
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
        icon: Icon(icon, color: color),
        iconSize: iconSize,
        onPressed: onPressed,
      ),
    );
  }
}

int? _optionalQualityInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

String? _optionalQualityString(Object? value) => value is String ? value : null;

/// The only way into the DJ deck.
///
/// The deck drives two audio voices directly, outside the
/// `QueueTimelineController` that ADR 0001 makes the single playback authority.
/// The addendum to that ADR sanctions the exception only while it stays behind
/// a switch the user controls, so this affordance — and therefore the deck — is
/// bounded by `SettingsModel.djModeEnabled`.
class _DjModeAction extends StatelessWidget {
  const _DjModeAction();

  @override
  Widget build(BuildContext context) {
    try {
      riverpod.ProviderScope.containerOf(context, listen: false);
    } catch (_) {
      // Narrow widget harnesses mount PlayerScreen without the app-level
      // ProviderScope. With no settings to consult there is no recorded opt-in,
      // so the experimental entry point stays hidden rather than turning itself
      // on by default.
      return const SizedBox.shrink();
    }
    return riverpod.Consumer(
      builder: (context, ref, _) {
        final enabled = ref.watch(
          settingsProvider.select((settings) => settings.djModeEnabled),
        );
        if (!enabled) {
          return const SizedBox.shrink();
        }
        // The deck plays local/cache-backed sources only. Advertise that at
        // the entry point when the current queue row is not downloaded, rather
        // than letting the user discover it as a dead deck (#414).
        final hint = djDeckEntryHintFor(context, djModeEnabled: enabled);
        return DjEntryHintBadge(
          hint: hint,
          child: IconButton(
            key: const ValueKey('player_dj_mode_action'),
            icon: const Icon(Icons.graphic_eq),
            tooltip: hint == null
                ? 'DJ mode (experimental)'
                : 'DJ mode (experimental). $hint.',
            onPressed: () => context.push('/dj'),
          ),
        );
      },
    );
  }
}

/// Queue-backed DJ discovery is gated alongside the deck, while leaving the
/// deck's experimental direct-voice path untouched.
class _DjSessionAction extends StatelessWidget {
  const _DjSessionAction();

  @override
  Widget build(BuildContext context) {
    try {
      riverpod.ProviderScope.containerOf(context, listen: false);
    } catch (_) {
      return const SizedBox.shrink();
    }
    return riverpod.Consumer(
      builder: (context, ref, _) {
        final enabled = ref.watch(
          settingsProvider.select((settings) => settings.djModeEnabled),
        );
        if (!enabled) return const SizedBox.shrink();
        return IconButton(
          key: const ValueKey('player_dj_session_action'),
          icon: const Icon(Icons.auto_awesome),
          tooltip: 'DJ Session',
          onPressed: () => context.push('/dj-session'),
        );
      },
    );
  }
}
