import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/api/api_client.dart' show ApiException;
import '../../core/api/catalog_api.dart';
import '../../core/api/recommendation_page.dart';
import '../../core/audio/playback_state.dart';
import '../../core/audio/playback_media_item_source.dart';
import '../../core/services/liked_tracks_state.dart';
import '../../shared/formatters/byte_formatter.dart';
import '../../shared/formatters/source_quality_formatter.dart';
import '../../shared/widgets/app_snack_bar.dart';
import '../../shared/widgets/now_playing_row.dart';
import '../../shared/widgets/song_list_item.dart';

typedef OpenOriginal = Future<bool> Function(Uri uri);

String? _runningTime(int? durationMs) {
  if (durationMs == null || durationMs <= 0) return null;
  final seconds = durationMs ~/ 1000;
  if (seconds >= 3600) {
    return [seconds ~/ 3600, seconds ~/ 60 % 60, seconds % 60]
        .map((v) => v.toString().padLeft(2, '0'))
        .join(':');
  }
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

void catalogFeedback(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
      .showSnackBar(AppSnackBar(content: Text(message)));
}

/// One set of aligned media cells for catalog results, copies and suggestions.
class CatalogRow extends StatelessWidget {
  const CatalogRow(
      {super.key,
      required this.title,
      required this.subtitle,
      required this.icon,
      this.onTap,
      this.actions = const [],
      this.busy = false,
      this.trackId});
  final String title, subtitle;
  final IconData icon;
  final VoidCallback? onTap;
  final List<Widget> actions;
  final bool busy;
  final String? trackId;
  @override
  Widget build(BuildContext context) {
    final row = SongListItem(
        fullRowArtwork: true,
        leading: Center(
            child: busy
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(icon)),
        title: Tooltip(
            message: title,
            excludeFromSemantics: true,
            child: SongRowTitle(title,
                maxLines: 1, overflow: TextOverflow.ellipsis)),
        subtitle: Tooltip(
            message: subtitle,
            excludeFromSemantics: true,
            child:
                Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis)),
        trailing: actions.isEmpty
            ? null
            : Row(mainAxisSize: MainAxisSize.min, children: actions),
        onTap: busy ? null : onTap);
    return trackId == null ? row : NowPlayingRow(trackId: trackId, child: row);
  }
}

class CatalogSaveButton extends StatefulWidget {
  const CatalogSaveButton(
      {super.key,
      required this.entry,
      this.like = false,
      this.target,
      this.onSaved,
      this.current});
  final CatalogEntry entry;
  final bool like;
  final CatalogPlaylist? target;
  final ValueChanged<CatalogSave>? onSaved;
  final bool Function()? current;
  @override
  State<CatalogSaveButton> createState() => _CatalogSaveButtonState();
}

class _CatalogSaveButtonState extends State<CatalogSaveButton> {
  bool _saving = false;
  CatalogEntry? _confirmed;
  Future<void> _save() async {
    final entry = widget.entry;
    final target = widget.target;
    final like = widget.like;
    final likes = like ? context.read<LikedTracksState?>() : null;
    final version = likes?.seedVersion;
    final catalog = entry.catalog;
    final route = ModalRoute.of(context);
    bool current() =>
        mounted &&
        identical(widget.entry, entry) &&
        identical(widget.target, target) &&
        catalog.isCurrent &&
        (target?.isCurrent ?? true) &&
        (widget.current?.call() ?? true) &&
        (route?.isCurrent ?? true);
    if (!current() || _saving || catalog.writing(entry.mbid)) return;
    final page = target == null
        ? null
        : RecommendationPage.existing(catalog, target.playlist.id);
    setState(() => _saving = true);
    try {
      final result = await catalog.save(entry,
          target: target, like: like, current: current);
      if (catalog.isCurrent && likes != null && version != null) {
        likes.confirmLike(result.trackId, startedAt: version);
      }
      // Determine feedback ownership before publishing the new membership:
      // the receipt itself retires the originating suggestion.
      final showReceipt = current();
      if (result.playlist case final playlist?) {
        if (page?.current != true) return;
        RecommendationPage.playlist(catalog, playlist);
      }
      if (!showReceipt) return;
      _confirmed = entry;
      // Keep already changes the transport icon. Do not cover Skip or Exit.
      if (mounted && target != null) {
        catalogFeedback(
            context,
            result.added
                ? 'Added to ${target.playlist.name}'
                : 'Already in ${target.playlist.name}');
      }
      widget.onSaved?.call(result);
    } catch (_) {
      if (mounted && current()) {
        catalogFeedback(
            context,
            like
                ? 'Could not confirm Like. Check Liked songs.'
                : target == null
                    ? 'Could not confirm save. Check Library.'
                    : 'Could not confirm add. Check the playlist.');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final owned = widget.entry.trackId != null;
    final playlist = widget.target != null;
    final done = identical(widget.entry, _confirmed) || (!playlist && owned);
    return IconButton(
        tooltip: done
            ? 'In Library'
            : playlist
                ? (owned ? 'Add to playlist' : 'Save and add')
                : widget.like
                    ? 'Like and keep in Library'
                    : 'Keep in Library',
        onPressed: _saving || done ? null : _save,
        icon: _saving
            ? const SizedBox.square(
                dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
            : Icon(done
                ? Icons.check
                : playlist
                    ? Icons.playlist_add
                    : widget.like
                        ? Icons.favorite_border
                        : Icons.add));
  }
}

class CatalogSongRow extends StatefulWidget {
  const CatalogSongRow(
      {super.key,
      required this.entry,
      this.openOriginal,
      this.sourceLabel,
      this.showReleaseDate = false,
      this.onWrongVersion,
      this.target,
      this.onSaved,
      this.onDismiss,
      this.current});
  final CatalogEntry entry;
  final OpenOriginal? openOriginal;
  final String? sourceLabel;
  final bool showReleaseDate;
  final VoidCallback? onWrongVersion, onDismiss;
  final CatalogPlaylist? target;
  final ValueChanged<CatalogSave>? onSaved;
  final bool Function()? current;
  @override
  State<CatalogSongRow> createState() => _CatalogSongRowState();
}

class _CatalogSongRowState extends State<CatalogSongRow> {
  bool _preparing = false;
  bool _active(CatalogEntry entry) =>
      mounted &&
      identical(entry, widget.entry) &&
      entry.catalog.allows(entry) &&
      (widget.current?.call() ?? true) &&
      (widget.target?.isCurrent ?? true);
  void _sources() {
    final song = widget.entry;
    if (!_active(song)) return;
    if (ModalRoute.of(context)?.isCurrent == false) return;
    final route = _Sources(
        song: song,
        current: song.indexRef == null ? null : widget.current,
        openOriginal: widget.openOriginal,
        target: widget.target,
        onAdded: widget.onSaved);
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => route));
  }

  Future<void> _listen({bool radio = false}) async {
    final entry = widget.entry;
    final route = ModalRoute.of(context);
    bool current() => _active(entry) && (route?.isCurrent ?? true);
    if (!current() || _preparing) return;
    final playback = context.read<PlaybackState?>();
    if (playback == null) return;
    setState(() => _preparing = true);
    try {
      final accepted = await (radio
          ? playback.startDiscoveryRadio(entry, current: current)
          : playback.playCatalogSong(entry, current: current));
      if (mounted && current() && !accepted) {
        catalogFeedback(context,
            radio ? 'No radio songs available' : 'This copy is unavailable');
      }
    } finally {
      if (mounted) setState(() => _preparing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final song = widget.entry;
    final source = widget.sourceLabel != null;
    final snapshot = song.indexRef != null;
    final playlist = widget.target != null;
    // Recording rows match any chosen copy; in Sources only that exact
    // authorization may inherit the shared now-playing treatment.
    final selected = context.select<PlaybackState?, CatalogEntry?>(
        (state) => catalogAudioForItem(state?.snapshot.currentMediaItem)?.song);
    final matches = selected != null &&
        identical(selected.catalog, song.catalog) &&
        selected.mbid == song.mbid;
    final mediaId = matches
        ? (source && song.sourceId != selected.sourceId
            ? null
            : selected.mediaId)
        : song.mediaId;
    final info = [
      if (source)
        widget.sourceLabel!
      else if (widget.showReleaseDate && song.releaseDate != null)
        song.releaseDate!
      else if (!playlist)
        'Song',
      if (song.reason != null) song.reason!,
      if (song.artist != null && song.reason != 'More by ${song.artist}')
        song.artist!,
      if (_runningTime(source ? null : song.durationMs) case final time?) time,
      if (song.album != null && song.reason != 'Also on ${song.album}')
        song.album!,
      if (!source && song.trackId != null) 'In Library'
    ];
    final actions = <Widget>[
      if (!source)
        IconButton(
            tooltip: 'Sources',
            onPressed: _sources,
            icon: const Icon(Icons.library_music_outlined)),
      if (!snapshot && !source && !playlist)
        IconButton(
            tooltip: 'Start discovery radio',
            onPressed: _preparing ? null : () => _listen(radio: true),
            icon: const Icon(Icons.sensors)),
      if (!snapshot && (song.canSave || (playlist && song.trackId != null)))
        CatalogSaveButton(
            key: ObjectKey(song),
            entry: song,
            target: widget.target,
            onSaved: widget.onSaved,
            current: widget.current),
      if (widget.onWrongVersion != null)
        IconButton(
            tooltip: 'Wrong version',
            onPressed: widget.onWrongVersion,
            icon: const Icon(Icons.link_off)),
      if (widget.onDismiss != null)
        IconButton(
            tooltip: 'Dismiss suggestion',
            onPressed: widget.onDismiss,
            icon: const Icon(Icons.close)),
    ];
    return LayoutBuilder(builder: (context, size) {
      final width =
          size.maxWidth - SongListItem.fullArtworkExtent(context) - 112;
      final compact = width < actions.length * 48;
      return CatalogRow(
          title: song.displayTitle,
          subtitle: info.join(' · '),
          icon: song.playable && (!snapshot || source)
              ? Icons.play_arrow
              : Icons.music_note,
          trackId: mediaId,
          busy: _preparing,
          onTap: song.playable && (!snapshot || source) ? _listen : _sources,
          // The same Keep action is available under Sources on narrow rows.
          actions: compact && !source && !playlist
              ? actions
                  .where((action) => action is! CatalogSaveButton)
                  .toList(growable: false)
              : actions);
    });
  }
}

class _Sources extends StatefulWidget {
  const _Sources(
      {required this.song,
      this.current,
      this.openOriginal,
      this.target,
      this.onAdded});
  final bool Function()? current;
  final CatalogPlaylist? target;
  final ValueChanged<CatalogSave>? onAdded;
  final CatalogEntry song;
  final OpenOriginal? openOriginal;
  @override
  State<_Sources> createState() => _SourcesState();
}

class _SourcesState extends State<_Sources> {
  CatalogSources? _result;
  bool _loading = false, _failed = false, _providers = false;
  bool _changing = false;
  CancelToken? _cancel, _peerRequest;
  PeerResults? _peers;
  String? _peerError;
  bool _stale = false;
  ModalRoute<dynamic>? _route;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_route == null) {
      _route = ModalRoute.of(context);
      _route?.popped.then((_) {
        _cancel?.cancel();
        _peerRequest?.cancel();
      });
    }
  }

  void _clearPeers() {
    _peerRequest?.cancel();
    _peerRequest = null;
    _peerError = null;
    _peers = null;
    _stale = false;
  }

  Future<void> _searchPeers(CatalogSources result) async {
    bool selected() =>
        mounted &&
        _api.isCurrent &&
        _route?.isCurrent == true &&
        (widget.current?.call() ?? true) &&
        (widget.target?.isCurrent ?? true) &&
        !_failed &&
        identical(result, _result) &&
        !_loading &&
        !_changing;
    if (!selected() || _peerRequest != null || _stale) return;
    final token = CancelToken();
    setState(() {
      _clearPeers();
      _peerRequest = token;
    });
    bool current() => selected() && identical(token, _peerRequest);
    try {
      final peers =
          await _api.searchSoulseek(result, current: current, cancel: token);
      if (current()) setState(() => _peers = peers);
    } catch (error) {
      if (current()) {
        setState(() {
          _stale = error is ApiException && error.statusCode == 409;
          _peerError = _stale
              ? 'Refresh sources before searching again.'
              : 'Soulseek unavailable';
        });
      }
    } finally {
      if (mounted && identical(token, _peerRequest)) {
        setState(() => _peerRequest = null);
      }
    }
  }

  CatalogApi get _api => widget.song.catalog;
  @override
  void initState() {
    super.initState();
    _api.scope.changes.addListener(_changed);
    _load(false);
  }

  void _changed() {
    if (mounted && !_api.isCurrent) {
      setState(() {
        _clearPeers();
        _result = null;
        _failed = true;
        _loading = false;
      });
    }
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _clearPeers();
    _api.scope.changes.removeListener(_changed);
    super.dispose();
  }

  Future<void> _load(bool providers) async {
    if (!mounted || !_api.isCurrent || _route?.isCurrent == false) return;
    _clearPeers();
    _cancel?.cancel();
    final cancel = _cancel = CancelToken();
    bool current() =>
        mounted &&
        _api.isCurrent &&
        (_route?.isActive ?? true) &&
        (widget.current?.call() ?? true) &&
        identical(cancel, _cancel);
    setState(() {
      _loading = true;
      _failed = false;
      _providers = providers;
    });
    try {
      final result = await _api.sources(widget.song,
          providers: providers, cancel: cancel, current: current);
      if (current()) setState(() => _result = result);
    } catch (_) {
      if (current()) setState(() => _failed = true);
    } finally {
      if (current()) setState(() => _loading = false);
    }
  }

  Future<void> _change(CatalogSources result,
      Future<CatalogSources> Function(bool Function() current) send) async {
    if (!mounted || _loading || _changing) return;
    final route = ModalRoute.of(context);
    bool current() =>
        mounted &&
        _api.isCurrent &&
        identical(result, _result) &&
        (route?.isCurrent ?? true);
    if (!current()) return;
    setState(() {
      _clearPeers();
      _changing = true;
    });
    try {
      final fresh = await send(current);
      if (current()) {
        setState(() {
          _result = fresh;
          _providers = false;
        });
      }
    } catch (_) {
      if (mounted && current()) {
        catalogFeedback(context, 'Could not confirm this source change');
        await _load(false);
      }
    } finally {
      if (mounted) setState(() => _changing = false);
    }
  }

  Future<void> _open(CatalogSource source) async {
    if (!_api.isCurrent || _result?.sources.contains(source) != true) return;
    final uri = source.url!;
    try {
      if (await (widget.openOriginal?.call(uri) ??
          launchUrl(uri, mode: LaunchMode.externalApplication))) {
        return;
      }
    } catch (_) {
      /* An inaccessible provider page is not a playback fallback. */
    }
    if (mounted && _api.isCurrent) {
      catalogFeedback(context, 'Could not open source');
    }
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final busy = _loading || _changing;
    final hidden = result?.hidden ?? const <HiddenCatalogSource>[];
    return Scaffold(
        appBar: AppBar(title: const Text('Sources'), actions: [
          TextButton.icon(
              onPressed: busy || !_api.isCurrent ? null : () => _load(true),
              icon: const Icon(Icons.search),
              label: const Text('Find more'))
        ]),
        body: ListView(padding: EdgeInsets.zero, children: [
          if (_api.isCurrent)
            Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                    [
                      widget.song.displayTitle,
                      if (result?.soulseekSearchId != null &&
                          result?.recording.artist != null)
                        result!.recording.artist!
                    ].join(' · '),
                    style: Theme.of(context).textTheme.titleLarge)),
          if (!_failed && result != null && result.soulseekSearchId != null)
            _peerAction(result, busy),
          if (busy) const LinearProgressIndicator(),
          if (!_api.isCurrent)
            const CatalogNotice('Sign in again')
          else if (_failed || result?.partial == true)
            CatalogNotice(
                _failed
                    ? 'Could not load sources'
                    : 'Some sources are unavailable',
                retry: busy ? null : () => _load(_providers))
          else if (result != null &&
              result.sources.isEmpty &&
              hidden.isEmpty &&
              _peers == null)
            const CatalogNotice('No sources found'),
          if (result != null)
            for (final (index, source) in result.sources.indexed)
              AbsorbPointer(
                  absorbing: busy,
                  child: KeyedSubtree(
                      key: ObjectKey(source),
                      child: _row(source, index, result))),
          if (_peers case final peers?) ...[
            const CatalogNotice('Soulseek · Reported by peers, not verified'),
            if (peers.partial)
              const CatalogNotice('Partial Soulseek results')
            else if (peers.listings.isEmpty)
              const CatalogNotice('No Soulseek matches'),
            for (final item in peers.listings)
              CatalogRow(
                  title: item.format.toUpperCase(),
                  subtitle: [
                    if (_runningTime(item.durationMs) case final duration?)
                      duration,
                    if (item.bitDepth != null) '${item.bitDepth}-bit',
                    if (formatSourceQuality(
                            sampleRateHz: item.sampleRateHz,
                            bitrateKbps: item.bitrateKbps)
                        case final quality?)
                      quality,
                    formatSourceSize(item.sizeBytes),
                  ].join(' · '),
                  icon: Icons.graphic_eq),
          ],
          if (result != null && hidden.isNotEmpty) ...[
            const CatalogNotice('Hidden sources'),
            for (final item in hidden)
              ListTile(
                key: ObjectKey(item),
                title: Text(item.label),
                trailing: TextButton(
                  onPressed: busy
                      ? null
                      : () => _change(result,
                          (current) => _api.restore(item, current: current)),
                  child: const Text('Undo'),
                ),
              ),
          ],
        ]));
  }

  Widget _peerAction(CatalogSources result, bool busy) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Wrap(
          spacing: 12,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const Text('Sends the artist and title to Soulseek peers.'),
            if (_peerRequest != null)
              const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2))
            else if (_stale)
              TextButton(
                  onPressed: busy ? null : () => _load(false),
                  child: const Text('Refresh sources'))
            else
              TextButton.icon(
                  onPressed: busy ? null : () => _searchPeers(result),
                  icon: const Icon(Icons.search),
                  label: const Text('Search Soulseek')),
            if (_peerError != null) Text(_peerError!),
          ]));

  Widget _row(CatalogSource source, int index, CatalogSources result) {
    final selection = source.selection;
    void reject() =>
        _change(result, (current) => _api.reject(source, current: current));
    if (selection != null) {
      final audio = source.audio;
      final quality = formatSourceQuality(
          codec: audio?.format,
          bitrateKbps: audio?.bitrateKbps,
          sampleRateHz: audio?.sampleRateHz);
      return CatalogSongRow(
          entry: selection,
          target: widget.target,
          sourceLabel: [
            source.match == CatalogMatch.owned
                ? 'In Library'
                : 'Catalog copy ${index + 1}',
            if (audio?.origin != null &&
                !(audio?.origin == 'catalog' &&
                    source.match == CatalogMatch.authorized))
              switch (audio!.origin) {
                'youtube' => 'YouTube',
                'soundcloud' => 'SoundCloud',
                _ => 'Catalog'
              },
            if (quality != null) quality,
            if (audio?.sizeBytes case final bytes?) formatSourceSize(bytes),
            if (_runningTime(audio?.durationMs) case final duration?) duration,
          ].join(' · '),
          current: () =>
              mounted && identical(_result, result) && !_changing && !_loading,
          onWrongVersion: source.match == CatalogMatch.owned ? null : reject,
          onSaved: (receipt) {
            if (widget.target == null) {
              _load(false);
              return;
            }
            if (widget.target!.isCurrent) {
              widget.onAdded?.call(receipt);
              Navigator.of(context).pop();
            }
          });
    }
    final label =
        source.provider == CatalogProvider.youtube ? 'YouTube' : 'SoundCloud';
    final url = source.url!;
    final detail = [
      if (source.uploadTitle != null) source.uploadTitle!,
      if (source.uploader != null) source.uploader!,
      if (_runningTime(source.durationMs) case final time?) time,
      if (source.provider == CatalogProvider.youtube)
        url.queryParameters['v']!
      else
        url.pathSegments.join('/'),
    ];
    return CatalogRow(
        title:
            '$label · ${source.match == CatalogMatch.linked ? 'Linked' : 'Possible match'}',
        subtitle: detail.join(' · '),
        icon: Icons.link,
        onTap: () => _open(source),
        actions: [
          IconButton(
              tooltip: 'Open $label',
              onPressed: () => _open(source),
              icon: const Icon(Icons.open_in_new)),
          if (widget.song.indexRef == null)
            IconButton(
                tooltip: 'Wrong version',
                onPressed: reject,
                icon: const Icon(Icons.link_off))
        ]);
  }
}

class CatalogNotice extends StatelessWidget {
  const CatalogNotice(this.message, {super.key, this.retry});
  final String message;
  final VoidCallback? retry;
  @override
  Widget build(BuildContext context) => Padding(
      padding: const EdgeInsets.all(16),
      child: Row(children: [
        Expanded(child: Text(message)),
        if (retry != null)
          TextButton(onPressed: retry, child: const Text('Retry'))
      ]));
}
