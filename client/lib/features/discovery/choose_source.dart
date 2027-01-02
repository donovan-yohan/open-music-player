import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsService;
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/api/catalog_api.dart';
import 'discover_adds.dart';
import 'discover_copy.dart';
import 'discover_song.dart';
import 'discover_visit.dart';
import 'discover_widgets.dart';
import 'release_screen.dart' show DiscoverSheetTitle;
import 'song_controls.dart';
import 'upload_row.dart';
import 'uploads_tab.dart';

/// Opens a link outside SoundQ. Replaced in tests.
@visibleForTesting
Future<void> Function(Uri link)? openUploadForTest;

Future<void> _openUpload(Uri link) async {
  try {
    await (openUploadForTest?.call(link) ??
        launchUrl(link,
            mode: LaunchMode.externalApplication, webOnlyWindowName: '_blank'));
  } catch (_) {
    // The sheet stays as it was either way.
  }
}

/// Lets the listener pick the upload for [song]. Picking one adds the song, so
/// there is nothing to do after it closes.
Future<void> showChooseSource(BuildContext context, DiscoverSong song) {
  Widget body(BuildContext context) => ListenableBuilder(
      listenable: song.api.scope.changes,
      builder: (context, _) {
        if (song.api.isCurrent) return ChooseSource(song: song);
        // Another account must not see or finish this choice.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) Navigator.of(context).pop();
        });
        return const SizedBox.shrink();
      });
  if (!discoverWide(context)) {
    return showDiscoverSheet<void>(context, body,
        full: true, label: DiscoverCopy.chooseSourceFor(song.title));
  }
  final colors = DiscoverColors.of(context);
  final still = MediaQuery.disableAnimationsOf(context);
  final router = GoRouter.maybeOf(context);
  return showGeneralDialog<void>(
      context: context,
      // The page's own navigator, so the player and the sidebar stay clear.
      useRootNavigator: false,
      barrierDismissible: true,
      barrierLabel: DiscoverCopy.close,
      barrierColor: Colors.black.withValues(alpha: .64),
      transitionDuration:
          still ? Duration.zero : const Duration(milliseconds: 160),
      transitionBuilder: (context, motion, _, child) =>
          FadeTransition(opacity: motion, child: child),
      pageBuilder: (context, _, __) => ClosesWithPage(
          router: router,
          child: Align(
              alignment: Alignment.centerRight,
              child: Semantics(
                  scopesRoute: true,
                  namesRoute: true,
                  explicitChildNodes: true,
                  label: DiscoverCopy.chooseSourceFor(song.title),
                  child: Material(
                      color: colors.page,
                      shape: Border(left: BorderSide(color: colors.line)),
                      child: SizedBox(
                          width: 520,
                          height: double.infinity,
                          child: body(context)))))));
}

class ChooseSource extends StatefulWidget {
  const ChooseSource({super.key, required this.song});
  final DiscoverSong song;
  @override
  State<ChooseSource> createState() => _ChooseSourceState();
}

class _ChooseSourceState extends State<ChooseSource> {
  late final _field = TextEditingController(
      text: [widget.song.artist, widget.song.title].nonNulls.join(' '));
  final _fieldFocus = FocusNode();
  final _rowFocus = <String, FocusNode>{};
  final _rows = <SongUpload>[];
  Set<UploadProvider> _failed = const {};
  UploadProvider? _filter;
  DiscoverProblem? _problem;
  DiscoverException? _notAdded;
  String? _selected, _answeredUrl, _asked;
  CancelToken? _request;
  Timer? _typing;

  /// The words the list answers.
  late String _listed = _words;
  bool _loading = true, _adding = false, _already = false, _wantsLink = false;

  DiscoverSong get _song => widget.song;
  DiscoverAdds get _adds => DiscoverAdds.of(_song.api);

  /// Asked each time it matters: a download can finish behind the open sheet.
  bool get _saved => _adds.trackOf(_song) != null;
  String get _words => _field.text.trim();
  bool get _link => DiscoverVisit.isLink(_words);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _typing?.cancel();
    _request?.cancel();
    _field.dispose();
    _fieldFocus.dispose();
    for (final node in _rowFocus.values) {
      node.dispose();
    }
    super.dispose();
  }

  /// [only] asks one failed provider again. Its uploads go after the rest.
  Future<void> _load({bool retry = false}) async {
    _request?.cancel();
    final cancel = _request = CancelToken();
    bool current() =>
        mounted && _song.api.isCurrent && identical(cancel, _request);
    final again = retry && _problem == null && _failed.length == 1
        ? _failed.single
        : null;
    final link = _link;
    setState(() {
      _loading = true;
      _problem = null;
      if (again == null) {
        _rows.clear();
        _failed = const {};
        _selected = null;
      }
    });
    try {
      final found = await _song.api.uploadsFor(_song.mbid,
          query: _asked,
          provider: again,
          edition: _song.edition,
          indexRef: _song.indexRef,
          current: current,
          cancel: cancel);
      if (!current()) return;
      setState(() {
        final known = _rows.map((row) => row.url).toSet();
        _rows.addAll(found.uploads.where((row) => known.add(row.url)));
        _failed = {
          if (again == null) ...found.failed else ..._failed,
        }..removeWhere((provider) =>
            provider == again && !found.failed.contains(provider));
        // A pasted link is a choice already made.
        if (link && _rows.length == 1) _selected = _rows.single.url;
        // The server names the first credited artist, which finds more.
        if (_asked == null && found.query.isNotEmpty && !_fieldFocus.hasFocus) {
          _field.text = _listed = found.query;
        }
      });
    } catch (error) {
      if (current()) setState(() => _problem = DiscoverException.of(error));
    } finally {
      if (current()) {
        _request = null;
        setState(() => _loading = false);
      }
    }
  }

  void _typed(String value, {bool submitted = false}) {
    _typing?.cancel();
    final words = value.trim();
    if (words == _listed && !submitted) return;
    _listed = words;
    _request?.cancel();
    _request = null;
    setState(() {
      _rows.clear();
      _failed = const {};
      _problem = null;
      _selected = null;
      _loading = words.isNotEmpty;
    });
    if (words.isEmpty) return;
    void ask() {
      if (!mounted) return;
      _asked = words;
      _wantsLink = false;
      unawaited(_load());
    }

    // These words leave SoundQ, so they wait for a pause.
    submitted ? ask() : _typing = Timer(DiscoverVisit.pause, ask);
  }

  void _pasteLink() {
    _field.clear();
    _typed('');
    setState(() => _wantsLink = true);
    _fieldFocus.requestFocus();
  }

  Iterable<SongUpload> get _shown =>
      _rows.where((row) => _filter == null || row.provider == _filter);

  void _select(SongUpload upload, {bool focus = false}) {
    setState(() => _selected = upload.url);
    if (!focus) return;
    final node = _rowFocus[upload.url]!..requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (node.context?.mounted == true) {
        Scrollable.ensureVisible(node.context!, alignment: .5);
      }
    });
  }

  void _step(SongUpload from, int by) {
    final rows = _shown.toList();
    final at = rows.indexOf(from) + by;
    if (at >= 0 && at < rows.length) _select(rows[at], focus: true);
  }

  Future<void> _use() async {
    final url = _selected;
    if (url == null || _adding) return;
    setState(() {
      _adding = true;
      _already = false;
      _notAdded = null;
    });
    final answer = await _adds.add(_song, url: url);
    if (!mounted) return;
    if (answer.refusal == null && !answer.already) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _adding = false;
      _already = answer.already;
      _notAdded = answer.refusal;
      _answeredUrl = url;
    });
    unawaited(SemanticsService.sendAnnouncement(
        View.of(context), _outcome!, Directionality.of(context)));
  }

  /// What came of the last pick, on the upload it was about.
  String? get _outcome => _already
      ? DiscoverCopy.alreadyYours
      : _notAdded == null
          ? null
          : switch (_notAdded!.usedBy) {
              final song? => DiscoverCopy.alreadySaved(song),
              null => _saved
                  ? DiscoverCopy.couldNotReplaceSong(_song.title)
                  : DiscoverCopy.couldNotAdd,
            };

  @override
  Widget build(BuildContext context) {
    final wide = discoverWide(context);
    final extent = wide ? 72.0 : null;
    final text = DiscoverText.of(context);
    final shown = _shown.toList();
    return Padding(
        padding:
            EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          DiscoverSheetTitle(DiscoverCopy.chooseSource,
              onClose: () => Navigator.of(context).pop()),
          DiscoverSongHeader(
              song: _song,
              // Above the upload lengths, to compare at a glance.
              trailing: _song.durationMs == null
                  ? null
                  : Padding(
                      padding: const EdgeInsets.only(right: 52),
                      child: ExcludeSemantics(
                          child: Text(DiscoverCopy.length(_song.durationMs!),
                              style: text.length.copyWith(
                                  color: DiscoverColors.of(context).ink))))),
          DiscoverField(
              fieldKey: const ValueKey('choose_source_field'),
              controller: _field,
              focusNode: _fieldFocus,
              hint: _wantsLink
                  ? DiscoverCopy.linkOnly
                  : DiscoverCopy.searchOrPaste,
              label: _wantsLink
                  ? DiscoverCopy.linkOnly
                  : DiscoverCopy.searchOrPasteSpoken,
              leadWidth: 72,
              maxHintLines: 2,
              minHeight: 48,
              onChanged: _typed,
              onSubmitted: (value) => _typed(value, submitted: true),
              onClear: () {
                _field.clear();
                _typed('');
                _fieldFocus.requestFocus();
              }),
          DiscoverTabs<UploadProvider?>(
              selected: _filter,
              onSelected: (filter) => setState(() {
                    _filter = filter;
                    // What the button would add is always in view.
                    if (!_shown.any((row) => row.url == _selected)) {
                      _selected = null;
                    }
                  }),
              tabs: [
                const DiscoverTab(null, DiscoverCopy.all),
                for (final provider in UploadProvider.values)
                  DiscoverTab(provider, DiscoverCopy.provider(provider),
                      alert: _failed.contains(provider),
                      spoken: _failed.contains(provider)
                          ? DiscoverCopy.providerNotSearched(provider)
                          : null),
              ]),
          Expanded(
              child: ListView(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  children: [
                for (final upload in shown) _row(context, upload, extent),
                if (_loading)
                  DiscoverSkeleton(
                      label: DiscoverCopy.searchingUploads,
                      rows: shown.isEmpty ? 7 : 2,
                      extent: extent)
                else if (_words.isNotEmpty || _problem != null)
                  UploadOutcome(
                      link: _link,
                      // A link nobody could look up is not an empty answer.
                      failure: _problem ??
                          (_link && _rows.isEmpty && _failed.isNotEmpty
                              ? DiscoverProblem.unavailable
                              : null),
                      failed: _link ? const {} : _failed,
                      only: _filter,
                      empty: shown.isEmpty,
                      retry: () => unawaited(_load(retry: true))),
                DiscoverActionRow(
                    icon: Icons.link,
                    title: DiscoverCopy.pasteLink,
                    onTap: _pasteLink),
              ])),
          ListenableBuilder(
              listenable: _adds, builder: (context, _) => _bar(context)),
        ]));
  }

  Widget _row(BuildContext context, SongUpload upload, double? extent) {
    final selected = upload.url == _selected;
    final outcome = upload.url == _answeredUrl ? _outcome : null;
    final delta = upload.deltaMs;
    final longer = delta != null && delta.abs() > 3000;
    final word = upload.versionWord;
    final difference = longer
        ? DiscoverCopy.difference(delta)
        : word == null
            ? null
            : '${word[0].toUpperCase()}${word.substring(1)}';
    final note = outcome ??
        (upload.differs && selected ? DiscoverCopy.maybeDifferent : null);
    final focus = _rowFocus.putIfAbsent(
        upload.url, () => FocusNode(debugLabel: 'Choose source, upload'));
    return CallbackShortcuts(
        key: ValueKey(upload.url),
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
              _step(upload, 1),
          const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
              _step(upload, -1),
        },
        child: Semantics(
            container: true,
            explicitChildNodes: true,
            inMutuallyExclusiveGroup: true,
            checked: selected,
            onTap: () => _select(upload),
            label: DiscoverCopy.spoken([
              upload.title,
              upload.uploader,
              DiscoverCopy.provider(upload.provider),
              upload.durationMs == null
                  ? DiscoverCopy.lengthUnknown
                  : DiscoverCopy.spokenLength(upload.durationMs),
              if (longer) DiscoverCopy.differenceSpoken(delta) else difference,
              outcome,
              // Bold is silent, so this is spoken before it is shown.
              if (upload.differs) DiscoverCopy.maybeDifferent,
            ]),
            child: UploadRow(
                provider: upload.provider,
                title: upload.title,
                uploader: upload.uploader,
                durationMs: upload.durationMs,
                thumbnailUrl: upload.thumbnailUrl,
                difference: difference,
                differs: upload.differs,
                note: note,
                noteIsError: outcome != null && !_already,
                selected: selected,
                extent: extent,
                focusNode: focus,
                onTap: () => _select(upload),
                actions: [
                  DiscoverIconButton(
                      icon: Icons.open_in_new,
                      tooltip: DiscoverCopy.openUpload,
                      label: DiscoverCopy.openUploadSpoken(
                          upload.provider, upload.title),
                      onPressed: () =>
                          unawaited(_openUpload(Uri.parse(upload.url)))),
                ])));
  }

  Widget _bar(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final text = DiscoverText.of(context);
    final ready = _selected != null && !_adding;
    final ink = ready ? colors.onAccent : colors.muted;
    return DecoratedBox(
        decoration:
            BoxDecoration(border: Border(top: BorderSide(color: colors.line))),
        child: FilledButton(
            key: const ValueKey('use_source'),
            onPressed: ready ? _use : null,
            style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(64),
                backgroundColor: colors.accent,
                disabledBackgroundColor: colors.raised,
                shape: const RoundedRectangleBorder()),
            child: Semantics(
                label: _adding
                    ? DiscoverCopy.addingSpoken(_song.title)
                    : _saved
                        ? DiscoverCopy.replaceSpoken(_song.title)
                        : DiscoverCopy.useSourceSpoken,
                excludeSemantics: true,
                child: _adding
                    ? SizedBox.square(
                        dimension: 22,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: ink))
                    : Column(mainAxisSize: MainAxisSize.min, children: [
                        Text(DiscoverCopy.useSource,
                            textAlign: TextAlign.center,
                            style: text.title.copyWith(color: ink)),
                        Text(
                            _saved
                                ? DiscoverCopy.replacesCopy
                                : DiscoverCopy.addsToLibrary,
                            textAlign: TextAlign.center,
                            style: text.fact.copyWith(color: ink)),
                      ]))));
  }
}
