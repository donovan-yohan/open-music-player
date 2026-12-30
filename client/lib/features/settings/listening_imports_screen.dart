import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import '../../core/discovery/takeout.dart';
import 'takeout_review.dart';

Future<bool> openMusicPreferences(BuildContext context, CatalogApi api) async {
  if (!supportsTakeout || !api.isCurrent) return false;
  final discover = await Navigator.of(context).push<bool>(MaterialPageRoute(
    builder: (_) => _MusicPreferences(api: api),
  ));
  return discover == true && api.isCurrent;
}

class _MusicPreferences extends StatefulWidget {
  const _MusicPreferences({required this.api});
  final CatalogApi api;

  @override
  State<_MusicPreferences> createState() => _MusicPreferencesState();
}

final class _Confirm {
  const _Confirm.match() : removing = null;
  const _Confirm.remove(TasteSource source) : removing = source;
  final TasteSource? removing;
}

enum _Write { save, match, withdraw }

class _MusicPreferencesState extends State<_MusicPreferences> {
  TasteProfile? _profile;
  TakeoutRead? _picker;
  TakeoutDraft? _draft;
  CancelToken? _read;
  _Confirm? _confirm;
  String? _message;
  _Write? _writing;
  bool _retired = false;

  bool get _active => mounted && !_retired && widget.api.isCurrent;
  bool get _busy => _writing != null || _picker != null || _read != null;

  @override
  void initState() {
    super.initState();
    widget.api.scope.changes.addListener(_accountChanged);
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!identical(context.watch<ApiClient>(), widget.api.client)) _retire();
  }

  void _accountChanged() {
    if (mounted && !widget.api.isCurrent) setState(_retire);
  }

  void _retire() {
    _retired = true;
    _read?.cancel();
    _read = null;
    unawaited(_picker?.cancel());
    _picker = null;
    _draft = null;
    _profile = null;
  }

  @override
  void dispose() {
    widget.api.scope.changes.removeListener(_accountChanged);
    _retire();
    super.dispose();
  }

  Future<void> _load() async {
    if (!_active || _busy) return;
    final request = CancelToken();
    final started = widget.api.pendingArtistMatch;
    setState(() {
      _profile = null;
      _read = request;
      _message = null;
    });
    try {
      final saved = await widget.api.taste(cancel: request);
      if (!_active) return;
      // Reopening Settings can race an already dispatched search. Let the
      // listener stop it, then read back the result rather than sending again.
      final pending = widget.api.pendingArtistMatch ?? started;
      final matching = pending != null && pending.revision == saved.revision;
      setState(() {
        _profile = saved;
        _read = null;
        if (matching) _writing = _Write.match;
      });
      if (matching) {
        await pending.settled;
        if (!_active ||
            !identical(_profile, saved) ||
            _writing != _Write.match) {
          return;
        }
        _writing = null;
        await _load();
      }
    } catch (error) {
      if (!_active) return;
      setState(() => _message = error is ApiException && error.statusCode == 404
          ? 'Update your SoundQ server to manage listening imports.'
          : 'Could not load your preferences. Check your connection and try again.');
    } finally {
      if (_active && identical(_read, request)) setState(() => _read = null);
    }
  }

  Future<void> _choose(TasteSource source) async {
    if (!_active || _busy || _profile == null) return;
    final picker = TakeoutRead();
    setState(() {
      _picker = picker;
      _message = null;
    });
    bool current() => _active && identical(picker, _picker);
    try {
      final draft = await picker.choose(source);
      if (!current() || draft == null) return;
      setState(() {
        if (draft.songs.isEmpty) {
          _message = source == TasteSource.spotify
              ? 'No eligible songs found. Choose saved tracks or music history with plays of at least 30 seconds.'
              : 'No songs found. Try the music library CSV or export your watch history as JSON.';
        } else {
          _draft = draft;
        }
      });
    } catch (error) {
      if (!current()) return;
      setState(() => _message = switch (error) {
            PlatformException(code: 'conflict') => source == TasteSource.spotify
                ? 'Choose files from one Spotify account and only one saved library.'
                : 'Choose one export at a time, with one music library and one watch history at most.',
            PlatformException(code: 'limit') => source == TasteSource.spotify
                ? 'This export is too large. Choose fewer Spotify history files or just YourLibrary.json.'
                : 'This export is too large. Choose just the music library CSV or request a smaller export.',
            PlatformException(code: 'busy') =>
              'The last export is still closing. Try again in a moment.',
            _ when source == TasteSource.spotify =>
              'Could not read this Spotify export. Try the original ZIP or choose saved tracks and music history as JSON.',
            _ =>
              'Could not read this export. Try the original Takeout ZIP, music library CSV or watch history (HTML or JSON).',
          });
    } finally {
      if (current()) setState(() => _picker = null);
    }
  }

  Future<void> _write(
    TasteProfile profile,
    Future<TasteProfile> Function(bool Function()) send,
    String? success, {
    _Write action = _Write.save,
  }) async {
    final stopping = action == _Write.withdraw && _writing == _Write.match;
    if (!_active || !identical(_profile, profile) || (_busy && !stopping)) {
      return;
    }
    bool current() =>
        _active && identical(_profile, profile) && _writing == action;
    setState(() {
      _writing = action;
      _draft = null;
      _confirm = null;
      _message = null;
    });
    try {
      final updated = await send(current);
      if (!current()) return;
      setState(() {
        _writing = null;
        _profile = updated;
        _message = success ??
            (updated.onlineArtistCount == 0
                ? 'No clear artist matches. Try a song with a single artist.'
                : 'Artist matching is on.');
      });
    } catch (error) {
      if (!current()) return;
      // A lost acknowledgement is not permission to repeat a write, especially
      // a lookup. Read the server's revision before offering another action.
      setState(() {
        _writing = null;
        _profile = null;
        _message = !stopping && error is ApiException && error.statusCode == 409
            ? 'Your preferences changed on another device. Check the latest import before trying again.'
            : 'Could not confirm the change. Check your saved preferences before trying again.';
      });
    }
  }

  Future<void> _withdraw(TasteProfile profile) => _write(
      profile,
      (current) => profile.match(false, current: current),
      'Artist matching is off.',
      action: _Write.withdraw);

  Future<void> _openExport(TasteSource source) async {
    final url = switch (source) {
      TasteSource.youtube => Uri.https('takeout.google.com', '/'),
      TasteSource.spotify => Uri.https('www.spotify.com', '/account/privacy/'),
    };
    try {
      if (await launchUrl(url, mode: LaunchMode.externalApplication)) {
        return;
      }
    } catch (_) {
      // The address below also works when there is no default browser.
    }
    if (_active && !_busy) {
      setState(() => _message = 'Open $url in a browser.');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Listening imports')),
      body: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 808),
            child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
                child: _body()),
          )),
    );
  }

  Widget _body() {
    if (!_active) {
      return const Text(
          'Your session changed. Reopen Listening imports from Settings.');
    }
    final profile = _profile;
    if (_busy) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const LinearProgressIndicator(),
        const SizedBox(height: 16),
        Text(switch (_writing) {
          _Write.match => 'Matching artists…',
          _Write.save || _Write.withdraw => 'Saving preferences…',
          null when _read != null => 'Checking preferences…',
          null => 'Reading the export on this Mac…',
        }),
        if (_writing == _Write.match && profile != null)
          TextButton(
              onPressed: () => _withdraw(profile),
              child: const Text('Turn off matching')),
        if (_picker case final picker?)
          TextButton(
              onPressed: () {
                setState(() => _picker = null);
                unawaited(picker.cancel());
              },
              child: const Text('Cancel')),
      ]);
    }
    final draft = _draft;
    if (draft != null && profile != null) {
      void cancel() => setState(() => _draft = null);
      return CallbackShortcuts(
          bindings: {const SingleActivator(LogicalKeyboardKey.escape): cancel},
          child: TakeoutReview(
            draft: draft,
            profile: profile,
            onCancel: cancel,
            onSave: (songs) => _write(
                profile,
                (current) =>
                    profile.replace(draft.source, songs, current: current),
                '${draft.source.label} preferences saved.'),
          ));
    }
    return ListView(padding: const EdgeInsets.only(bottom: 32), children: [
      if (_message != null)
        Semantics(
            liveRegion: true,
            child: Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Text(_message!,
                    style: Theme.of(context).textTheme.titleMedium))),
      if (profile == null)
        Align(
            alignment: Alignment.centerLeft,
            child:
                TextButton(onPressed: _load, child: const Text('Check status')))
      else if (_confirm != null)
        ..._confirmation(profile, _confirm!)
      else
        ..._imports(profile),
    ]);
  }

  List<Widget> _source(TasteProfile profile, TasteSource source) {
    final songs = profile.selection(source).songCount;
    final spotify = source == TasteSource.spotify;
    return [
      const Divider(height: 32),
      Text(source.label, style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 4),
      Text(songs > 0
          ? '$songs ${songs == 1 ? 'song' : 'songs'} imported'
          : spotify
              ? 'Choose a Spotify ZIP or select saved tracks and music history JSON files together.'
              : 'Choose Google Takeout ZIP files, a music library CSV or watch history in HTML or JSON.'),
      const SizedBox(height: 8),
      Wrap(
          spacing: 12,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (songs == 0)
              FilledButton.icon(
                  onPressed: () => _choose(source),
                  icon: const Icon(Icons.folder_open, size: 20),
                  label: Text('Import ${source.label}'))
            else ...[
              OutlinedButton(
                  onPressed: () => _choose(source),
                  child: Text('Replace ${source.label}')),
              TextButton(
                  onPressed: () => _ask(_Confirm.remove(source)),
                  child: Text('Remove ${source.label}')),
            ],
            TextButton.icon(
                onPressed: () => _openExport(source),
                icon: const Icon(Icons.open_in_new, size: 18),
                label: Text(
                    spotify ? 'Request Spotify data' : 'Open Google Takeout')),
          ]),
    ];
  }

  List<Widget> _imports(TasteProfile profile) {
    final songs = profile.songCount, artists = profile.artistCount;
    final linked = profile.onlineArtistCount;
    final theme = Theme.of(context).textTheme;
    return [
      if (songs == 0)
        const Text(
            'Import either service or both to tune Discover and Song radio across your account.')
      else ...[
        Wrap(
            spacing: 24,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                  '$songs ${songs == 1 ? 'song' : 'songs'} · $artists ${artists == 1 ? 'artist' : 'artists'}',
                  style: theme.headlineSmall),
              FilledButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  child: const Text('Open Discover')),
            ]),
        const SizedBox(height: 8),
        const Text(
            'Discover and Song radio use your imports across your account. Shared songs count once.'),
      ],
      for (final source in TasteSource.values) ..._source(profile, source),
      if (songs > 0) ...[
        const Divider(height: 32),
        Text('Top artists', style: theme.titleMedium),
        ..._samples(profile),
      ],
      if (profile.canMatch || linked > 0) ...[
        const Divider(height: 40),
        Text('Artist matching', style: theme.titleMedium),
        const SizedBox(height: 8),
        Text(linked == 0
            ? 'Optional: match artists with MusicBrainz to find songs and recent releases without a local catalog.'
            : '$linked ${linked == 1 ? 'artist matched' : 'artists matched'}. Discover can look up releases on MusicBrainz once a day.'),
        Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: linked == 0
                  ? () => _ask(const _Confirm.match())
                  : () => _withdraw(profile),
              child: Text(
                  linked == 0 ? 'Review artist matching' : 'Turn off matching'),
            )),
      ],
      const Divider(height: 32),
      const Text(
          'Review songs before saving. The files and raw history stay on this Mac. Imports don’t add songs to your Library or count as plays.'),
    ];
  }

  void _ask(_Confirm action) => setState(() {
        _confirm = action;
        _message = null;
      });

  Iterable<Widget> _samples(TasteProfile profile) =>
      profile.samples.map((song) => Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text('${song.artist} · ${song.title}')));

  List<Widget> _confirmation(TasteProfile profile, _Confirm action) {
    final source = action.removing;
    return [
      Text(
          source != null
              ? 'Remove the ${source.label} import?'
              : 'Match artists with MusicBrainz?',
          style: Theme.of(context).textTheme.headlineSmall),
      const SizedBox(height: 8),
      if (source != null)
        Text(
            'SoundQ will remove ${source.label} preferences across your account. '
            '${profile.selection(source.other).songCount > 0 ? 'Your ${source.other.label} import will stay. ' : ''}'
            '${profile.onlineArtistCount > 0 ? 'Artist matching will turn off. ' : ''}'
            'Your Library, playlists and listening history won’t change.')
      else ...[
        const Text(
            'Your server will send these artist and song names to MusicBrainz:'),
        ..._samples(profile),
        const SizedBox(height: 16),
        const Text(
            'Without a local catalog, opening Discover can send matched artist IDs to MusicBrainz once a day. You can turn off matching here.'),
      ],
      const SizedBox(height: 24),
      Wrap(
          spacing: 16,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            TextButton(
                onPressed: () => setState(() => _confirm = null),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => source != null
                    ? _write(
                        profile,
                        (current) => profile.remove(source, current: current),
                        '${source.label} import removed.')
                    : _write(
                        profile,
                        (current) => profile.match(true, current: current),
                        null,
                        action: _Write.match),
                child:
                    Text(source != null ? 'Confirm removal' : 'Match artists')),
          ]),
    ];
  }
}
