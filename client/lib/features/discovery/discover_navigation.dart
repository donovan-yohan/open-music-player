import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import 'artist_screen.dart';
import 'discover_visit.dart';
import 'release_screen.dart';

/// What a row already knows about the page it opens, so the header is there
/// before the answer is. It travels with the browser's own history entry, and
/// so holds plain public facts only.
class ArtistHeader {
  const ArtistHeader({this.name, this.about});
  factory ArtistHeader.from(Object? extra) =>
      ArtistHeader(name: _fact(extra, 'name'), about: _fact(extra, 'about'));
  final String? name, about;
  Map<String, String> toMap() => {
        if (name != null) 'name': name!,
        if (about != null) 'about': about!,
      };
}

class ReleaseHeader {
  const ReleaseHeader(
      {this.title, this.artist, this.artistMbid, this.type, this.date});
  factory ReleaseHeader.from(Object? extra) => ReleaseHeader(
      title: _fact(extra, 'title'),
      artist: _fact(extra, 'artist'),
      artistMbid: _fact(extra, 'artistMbid'),
      type: _fact(extra, 'type'),
      date: _fact(extra, 'date'));
  final String? title, artist, artistMbid, type, date;
  Map<String, String> toMap() => {
        if (title != null) 'title': title!,
        if (artist != null) 'artist': artist!,
        if (artistMbid != null) 'artistMbid': artistMbid!,
        if (type != null) 'type': type!,
        if (date != null) 'date': date!,
      };
}

String? _fact(Object? extra, String key) =>
    extra is Map && extra[key] is String ? extra[key] as String : null;

/// A release, or one edition of it. Library songs know only the edition.
sealed class ReleaseRef {
  const ReleaseRef();
}

final class ReleaseByGroup extends ReleaseRef {
  const ReleaseByGroup(this.id);
  final ReleaseGroupId id;
}

final class ReleaseByEdition extends ReleaseRef {
  const ReleaseByEdition(this.id);
  final EditionId id;
}

const _search = '/search';
const _artists = '/search/artist';
const _releases = '/search/release';
const _editions = '/search/edition';

Future<void> _open(BuildContext context, String location, Object? extra,
    Widget Function() page) async {
  if (GoRouter.maybeOf(context) case final router?) {
    await router.push(location, extra: extra);
  } else {
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => page()));
  }
}

/// Opens an artist. A name alone is not an identity, so there is no such call.
Future<void> openArtist(BuildContext context, ApiClient client, String mbid,
        {ArtistHeader header = const ArtistHeader()}) =>
    _open(context, '$_artists/$mbid', header.toMap(),
        () => ArtistScreen(client: client, mbid: mbid, header: header));

/// Opens every release or song of an artist.
Future<void> openArtistList(
        BuildContext context, ApiClient client, String mbid, CatalogKind kind,
        {ArtistHeader header = const ArtistHeader(), String query = ''}) =>
    _open(
        context,
        Uri(
                path:
                    '$_artists/$mbid/${kind == CatalogKind.album ? 'releases' : 'songs'}',
                queryParameters: query.isEmpty ? null : {'q': query})
            .toString(),
        header.toMap(),
        () => ArtistListScreen(
            client: client,
            mbid: mbid,
            kind: kind,
            query: query,
            header: header));

Future<void> openRelease(
        BuildContext context, ApiClient client, ReleaseRef release,
        {ReleaseHeader header = const ReleaseHeader()}) =>
    _open(
        context,
        switch (release) {
          ReleaseByGroup(:final id) => '$_releases/${id.value}',
          ReleaseByEdition(:final id) => '$_editions/${id.value}',
        },
        header.toMap(),
        () => ReleaseScreen(client: client, release: release, header: header));

final _opened = Expando<bool>();

/// The search in the address the app was opened with, once. From then on the
/// page knows better: an older step of the browser's history must not bring a
/// search back, least of all another account's.
({String words, DiscoverSection section})? searchToRestore(
    BuildContext context) {
  final router = GoRouter.maybeOf(context);
  if (router == null || _opened[router] == true) return null;
  _opened[router] = true;
  final asked = router.routerDelegate.currentConfiguration.uri.queryParameters;
  final words = asked['q']?.trim() ?? '';
  return words.isEmpty
      ? null
      : (
          words: words,
          section: DiscoverSection.values.asNameMap()[asked['tab']] ??
              DiscoverSection.all
        );
}

/// Keeps the search in the address, so a refresh finds it again. It changes the
/// current step of the history and never adds one.
void keepSearchInAddress(BuildContext context, DiscoverVisit visit) {
  final router = GoRouter.maybeOf(context);
  if (router == null) return;
  final shown = router.routerDelegate.currentConfiguration;
  final top = shown.last;
  if (top is ImperativeRouteMatch || top.matchedLocation != _search) return;
  final address = Uri(
          path: _search,
          queryParameters: visit.older || visit.words.isEmpty
              ? null
              : {
                  'q': visit.words,
                  if (visit.section != DiscoverSection.all)
                    'tab': visit.section.name
                })
      .toString();
  if (shown.uri.toString() != address) {
    Router.neglect(context, () => router.go(address));
  }
}

/// Gives the page of release [from] the address of the one it was merged into,
/// in the same step of the history. Does nothing, and says so, while another
/// page is on top.
bool renameRelease(BuildContext context, ReleaseGroupId from, ReleaseGroupId to,
    ReleaseHeader header) {
  final router = GoRouter.maybeOf(context);
  if (router == null) return true;
  final top = router.routerDelegate.currentConfiguration.last;
  if (top.matchedLocation != '$_releases/${from.value}') return false;
  final address = '$_releases/${to.value}';
  Router.neglect(
      context,
      () => top is ImperativeRouteMatch
          ? router.replace(address, extra: header.toMap())
          : router.go(address, extra: header.toMap()));
  return true;
}

/// Leaves a page. Opened from its own address it has nothing under it.
void leaveDiscoverPage(BuildContext context) {
  final router = GoRouter.maybeOf(context);
  if (router != null && !router.canPop()) {
    router.go(_search);
  } else {
    Navigator.of(context).maybePop();
  }
}

/// Mounted inside the shell, so the player stays and each page is one entry
/// in the browser's history.
List<GoRoute> discoverRoutes() {
  String? known(BuildContext _, GoRouterState state) =>
      CatalogApi.validRecordingId(state.pathParameters['id']!) ? null : _search;
  GoRoute page(
          String path,
          Widget Function(ApiClient client, String id, GoRouterState state)
              build) =>
      GoRoute(
          path: path,
          redirect: known,
          pageBuilder: (context, state) => NoTransitionPage(
              key: state.pageKey,
              child: Builder(
                  builder: (context) => build(Provider.of<ApiClient>(context),
                      state.pathParameters['id']!, state))));
  return [
    page(
        '$_artists/:id',
        (client, id, state) => ArtistScreen(
            client: client, mbid: id, header: ArtistHeader.from(state.extra))),
    for (final kind in [CatalogKind.album, CatalogKind.song])
      page(
          '$_artists/:id/${kind == CatalogKind.album ? 'releases' : 'songs'}',
          (client, id, state) => ArtistListScreen(
              client: client,
              mbid: id,
              kind: kind,
              query: state.uri.queryParameters['q'] ?? '',
              header: ArtistHeader.from(state.extra))),
    page(
        '$_releases/:id',
        (client, id, state) => ReleaseScreen(
            client: client,
            release: ReleaseByGroup(ReleaseGroupId(id)),
            header: ReleaseHeader.from(state.extra))),
    page(
        '$_editions/:id',
        (client, id, state) => ReleaseScreen(
            client: client,
            release: ReleaseByEdition(EditionId(id)),
            header: ReleaseHeader.from(state.extra))),
  ];
}
