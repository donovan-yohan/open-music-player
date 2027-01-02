import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/catalog_api.dart';
import '../../core/discovery/discovery_models.dart';
import 'discover_copy.dart';
import 'discover_rows.dart';
import 'discover_visit.dart';
import 'discover_widgets.dart';
import 'upload_row.dart';

enum UploadState { idle, adding, added, failed }

/// Uploads found by name. Adding one keeps its own title, because nothing
/// says which song it is.
class UploadsTab extends StatefulWidget {
  const UploadsTab(
      {super.key,
      required this.search,
      required this.stateOf,
      required this.onAdd,
      required this.onOpen});
  final UploadSearch search;
  final UploadState Function(DiscoveryCandidate candidate) stateOf;
  final void Function(FoundUpload upload) onAdd;
  final void Function(Uri link) onOpen;
  @override
  State<UploadsTab> createState() => _UploadsTabState();
}

class _UploadsTabState extends State<UploadsTab> {
  late final ScrollController _scroll =
      ScrollController(initialScrollOffset: widget.search.scroll);

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() => widget.search.scroll = _scroll.offset);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: widget.search,
      builder: (context, _) {
        final search = widget.search;
        if (search.loading && search.rows.isEmpty) {
          return const SingleChildScrollView(
              physics: NeverScrollableScrollPhysics(),
              child: DiscoverSkeleton(
                  label: DiscoverCopy.searchingUploads, rows: 12));
        }
        return ListView(
            controller: _scroll,
            padding: const EdgeInsets.only(bottom: 56),
            children: [
              for (final upload in search.rows) _row(context, upload),
              if (search.loading)
                const DiscoverSkeleton(
                    label: DiscoverCopy.searchingUploads, rows: 2)
              else
                UploadOutcome(
                    link: search.link,
                    failure: search.failure,
                    failed: search.failed,
                    empty: search.answered && search.rows.isEmpty,
                    retry: () => unawaited(search.retry())),
            ]);
      });

  Widget _row(BuildContext context, FoundUpload upload) {
    final candidate = upload.candidate;
    final provider = uploadProviderOf(candidate.provider)!;
    final link = Uri.tryParse(candidate.sourceUrl);
    final state = widget.stateOf(candidate);
    final title = candidate.title;
    void open() {
      if (link != null) widget.onOpen(link);
    }

    final add = switch (state) {
      UploadState.adding =>
        DiscoverStatusCell.busy(DiscoverCopy.addingSpoken(title)),
      UploadState.added =>
        DiscoverStatusCell.saved(DiscoverCopy.addedSpoken(title)),
      _ => DiscoverIconButton(
          icon: Icons.add,
          tooltip: DiscoverCopy.addToLibrary,
          label: DiscoverCopy.addSpoken(title, null, null),
          onPressed: () => widget.onAdd(upload)),
    };
    final length = candidate.durationMs;
    return Semantics(
        key: ValueKey(candidate.sourceUrl),
        container: true,
        explicitChildNodes: true,
        label: DiscoverCopy.spoken([
          title,
          candidate.uploader,
          DiscoverCopy.provider(provider),
          length == null
              ? DiscoverCopy.lengthUnknown
              : DiscoverCopy.spokenLength(length)
        ]),
        child: UploadRow(
            provider: provider,
            title: title,
            uploader: candidate.uploader ?? candidate.artist,
            durationMs: (length ?? 0) > 0 ? length : null,
            thumbnailUrl: candidate.thumbnailUrl,
            note: state == UploadState.failed ? DiscoverCopy.couldNotAdd : null,
            noteIsError: true,
            actions: [
              add,
              DiscoverIconButton(
                  icon: Icons.open_in_new,
                  tooltip: DiscoverCopy.openUpload,
                  label: DiscoverCopy.openUploadSpoken(provider, title),
                  onPressed: open),
            ]));
  }
}

/// What the end of an upload list says: who could not be searched, or that
/// there is nothing. A provider is named only when it failed.
class UploadOutcome extends StatelessWidget {
  const UploadOutcome(
      {super.key,
      required this.link,
      required this.failure,
      required this.failed,
      required this.empty,
      required this.retry,
      this.only});
  final bool link, empty;
  final DiscoverProblem? failure;
  final Set<UploadProvider> failed;

  /// The one provider the reader is looking at.
  final UploadProvider? only;
  final VoidCallback retry;

  @override
  Widget build(BuildContext context) {
    if (link) {
      return switch (failure) {
        DiscoverProblem.unsupportedLink =>
          const DiscoverNotice(DiscoverCopy.linkUnsupported),
        DiscoverProblem.protectedLink =>
          const DiscoverNotice(DiscoverCopy.linkProtected),
        null => empty
            ? const DiscoverNotice(DiscoverCopy.linkEmpty)
            : const SizedBox.shrink(),
        _ => DiscoverFailureNotice(
            problem: failure,
            message: DiscoverCopy.linkFailed,
            retryLabel: DiscoverCopy.retryLink,
            retry: retry),
      };
    }
    if (failure != null || failed.length == UploadProvider.values.length) {
      return DiscoverFailureNotice(
          problem: failure,
          message: DiscoverCopy.bothFailed,
          retryLabel: DiscoverCopy.retrySearch,
          retry: retry);
    }
    final shown = failed.where((p) => only == null || p == only);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (empty && shown.isEmpty)
        DiscoverNotice(only == null
            ? DiscoverCopy.noUploads
            : DiscoverCopy.noUploadsFrom(only!)),
      for (final provider in shown)
        DiscoverNotice(DiscoverCopy.providerFailed(provider),
            retryLabel: DiscoverCopy.retryProvider(provider), retry: retry),
    ]);
  }
}
