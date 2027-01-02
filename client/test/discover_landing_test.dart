import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/features/discovery/choose_source.dart';
import 'package:open_music_player/features/discovery/discover_copy.dart';
import 'package:open_music_player/features/discovery/discover_rows.dart';
import 'package:open_music_player/features/discovery/discover_widgets.dart';
import 'package:open_music_player/features/discovery/personal_picks.dart';
import 'package:open_music_player/features/discovery/upload_row.dart';

import 'support/catalog_fixture.dart' show jsonReply, oldCatalogRoute;
import 'support/discover_fixture.dart';

const picksPath = '/me/discovery/picks';
const uploadsPath = '/catalog/recordings/$popOff/uploads';
const addPath = '/catalog/recordings/$popOff/add';

final popOffPick = pick('Pop Off Pop Off',
    id: popOff, album: 'WhyKiiiKiii', group: whyGroup, ms: 141285);
Map<String, dynamic> extra(int n) =>
    pick('Song $n', id: uuid(n), album: 'Album $n', group: uuid(100 + n));
final radar =
    pick('Lanterns', id: uuid(50), album: 'Lanterns', date: '2026-12-26');

/// A server with a metadata file, before anything is typed.
class Landing {
  FutureOr<ResponseBody> Function() shelf = () =>
      picks([popOffPick, extra(1), extra(2), extra(3)], releases: [radar]);

  /// What `/discover/…` says. Asked with no words it refuses, as Go does.
  FutureOr<ResponseBody> Function(RequestOptions) discover =
      (request) => request.path.startsWith('/discover/releases/')
          ? release()
          : request.queryParameters.isEmpty
              ? refusal(400, 'INVALID_REQUEST')
              : music([popOffRow()]);
  FutureOr<ResponseBody> Function(RequestOptions) add = (request) =>
      (request.data as Map).containsKey('url')
          ? accepted('job-1')
          : refusal(409, 'NO_SOURCE_FOUND');
  FutureOr<ResponseBody> Function() jobs = () => job('job-1', 'downloading');

  FutureOr<ResponseBody> call(RequestOptions request) {
    final path = request.path;
    if (path == picksPath) return shelf();
    if (path.startsWith('/discover/')) return discover(request);
    if (path.endsWith('/uploads')) {
      return songUploads([songUpload('b', "'Pop Off Pop Off' MV", ms: 147000)]);
    }
    if (path.endsWith('/add')) return add(request);
    if (path.startsWith('/downloads/')) return jobs();
    return jsonReply({'results': []});
  }
}

Finder rowOf(String title) =>
    find.ancestor(of: find.text(title), matching: find.byType(SongRow));
Finder inRow(String title, Finder what) =>
    find.descendant(of: rowOf(title), matching: what);
Finder get sheet => find.byType(ChooseSource);
double top(WidgetTester tester, String title) =>
    tester.getTopLeft(rowOf(title)).dy;

Future<void> tapAdd(WidgetTester tester, [String title = 'Pop Off Pop Off']) =>
    tester.tap(inRow(title, find.byTooltip(DiscoverCopy.addToLibrary)));
Future<void> refresh(WidgetTester tester) async {
  await tester.tap(find.byTooltip('Refresh recommendations'));
  await rest(tester);
}

void main() {
  for (final size in [phone, desktop]) {
    final at = '${size.width.toInt()} wide';

    for (final source in ['index', 'musicbrainz']) {
      testWidgets('$at, $source: recommended songs look like search results',
          (tester) async {
        final server = Landing()
          ..shelf = () => picks([popOffPick, extra(1), extra(2), extra(3)],
              releases: [radar], source: source);
        final bench = await openDiscover(tester, server.call, size: size);
        for (final heading in ['For you', 'Release radar']) {
          expect(
              tester
                  .getSemantics(find.text(heading))
                  .getSemanticsData()
                  .flagsCollection
                  .isHeader,
              isTrue);
        }
        for (final old in ['Local index', 'MusicBrainz', 'Find sources']) {
          expect(find.textContaining(old), findsNothing);
        }
        final cover = tester
            .widget<DiscoverCover>(
                inRow('Pop Off Pop Off', find.byType(DiscoverCover)))
            .urls;
        expect(cover.single, contains('/release-group/$whyGroup/'));
        if (size == phone) {
          expect(inRow('Pop Off Pop Off', find.text('KiiiKiii · WhyKiiiKiii')),
              findsOneWidget);
        } else {
          expect(
              inRow('Pop Off Pop Off', find.text('KiiiKiii')), findsOneWidget);
          expect(inRow('Pop Off Pop Off', find.text('WhyKiiiKiii')),
              findsOneWidget);
        }
        expect(inRow('Pop Off Pop Off', find.text('2:21')), findsOneWidget);
        // Three, then the rest on request, as before.
        expect(rowOf('Song 2'), findsOneWidget);
        expect(rowOf('Song 3'), findsNothing);
        await tester.tap(find.text('Show all 4'));
        await rest(tester, 100);
        expect(rowOf('Song 3'), findsOneWidget);
        expect(find.text('Show fewer'), findsOneWidget);
        // A tap opens the menu. It plays, saves and looks up nothing.
        final before = bench.wire.requests.length;
        await tester.tap(find.text('Pop Off Pop Off'));
        await rest(tester);
        for (final label in [
          DiscoverCopy.addToLibrary,
          DiscoverCopy.chooseSource,
          DiscoverCopy.openAlbum,
          DiscoverCopy.openArtist
        ]) {
          expect(find.text(label), findsOneWidget);
        }
        expect(bench.wire.requests, hasLength(before));
        expect(bench.playback.calls, isEmpty);
        expect(tester.takeException(), isNull);
        await tester.tap(size == phone
            ? find.byTooltip(DiscoverCopy.close)
            : find.byTooltip('Refresh recommendations'));
        await rest(tester);
        await refresh(tester);
        // One question, with no words in it, tells which server this is.
        expect(bench.musicRequests.single.queryParameters, isEmpty);
        await closeDiscover(tester);
      });
    }

    testWidgets('$at: + adds the song and shows its way into the Library',
        (tester) async {
      final server = Landing()..add = (_) => accepted('job-1');
      final bench = await openDiscover(tester, server.call, size: size);
      await tapAdd(tester);
      await rest(tester);
      // The song's ID, and the reference that stands in for MusicBrainz.
      expect(
          bench.asked(addPath).single.data, {'indexRef': indexRefOf(popOff)});
      expect(sheet, findsNothing);
      expect(inRow('Pop Off Pop Off', find.byType(CircularProgressIndicator)),
          findsOneWidget);
      expect(find.text(DiscoverCopy.adding('Pop Off Pop Off')), findsOneWidget);
      server.jobs = () => job('job-1', 'complete', trackId: 41);
      await rest(tester, 2000);
      expect(
          inRow('Pop Off Pop Off', find.byIcon(Icons.check)), findsOneWidget);
      expect(
          inRow('Pop Off Pop Off', find.byTooltip(DiscoverCopy.addToLibrary)),
          findsNothing);
      await tester.tap(find.text('Pop Off Pop Off'));
      await rest(tester);
      expect(bench.playback.calls, ['play 41 Pop Off Pop Off']);
      expect(bench.asked(addPath), hasLength(1));
      await closeDiscover(tester);
    });

    testWidgets('$at: no match opens Choose source for that song',
        (tester) async {
      final bench = await openDiscover(tester, Landing().call, size: size);
      await tapAdd(tester);
      await rest(tester);
      expect(sheet, findsOneWidget);
      expect(bench.asked(uploadsPath).single.queryParameters,
          {'indexRef': indexRefOf(popOff)});
      await tester.tap(find.byType(UploadRow));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('use_source')));
      await rest(tester);
      expect(sheet, findsNothing);
      expect(bench.asked(addPath).last.data, {
        'url': 'https://www.youtube.com/watch?v=b',
        'indexRef': indexRefOf(popOff)
      });
      expect(inRow('Pop Off Pop Off', find.byType(CircularProgressIndicator)),
          findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('$at: an older server keeps its shelf as it was',
        (tester) async {
      final server = Landing()
        ..discover = ((_) => oldCatalogRoute())
        ..shelf = () => picks([popOffPick], releases: [radar], refs: false);
      // The old button names no font, so tests draw it in square letters that
      // are twice as wide as real ones.
      final bench =
          await openDiscover(tester, server.call, size: size, textScale: .6);
      expect(find.text('Local index · Dec 28, 2026'), findsOneWidget);
      expect(find.text('For you'), findsOneWidget);
      expect(find.text('Release radar'), findsOneWidget);
      expect(find.text('Find sources'), findsNWidgets(2));
      expect(find.byType(SongRow), findsNothing);
      expect(find.byTooltip(DiscoverCopy.addToLibrary), findsNothing);
      // It is asked once, without a word of what is on screen.
      expect(bench.musicRequests.single.queryParameters, isEmpty);
      await refresh(tester);
      expect(find.text('Find sources'), findsNWidgets(2));
      expect(bench.musicRequests, hasLength(1));
      await tester.tap(find.text('Find sources').first);
      await rest(tester);
      expect(bench.asked('/discovery/search').last.queryParameters['q'],
          'KiiiKiii Pop Off Pop Off');
      await closeDiscover(tester);
    });

    testWidgets('$at: a new account is told how picks come about',
        (tester) async {
      const line = 'Save a song and picks for you show up here.';
      final held = Completer<void>();
      final server = Landing()
        ..add = ((_) => accepted('job-1'))
        ..shelf = () async {
          await held.future;
          return picks([], source: 'none', status: 'no_profile', refs: false);
        };
      await openDiscover(tester, server.call, size: size);
      // Not while it is unknown.
      expect(find.text(line), findsNothing);
      held.complete();
      await rest(tester);
      expect(find.text(line), findsOneWidget);
      for (final other in [Image, OutlinedButton, FilledButton, TextButton]) {
        expect(
            find.descendant(
                of: find.byType(PersonalPicksSection),
                matching: find.byType(other)),
            findsNothing);
      }
      // A first song brings them, and the line stays until they are there.
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      await tester.tap(find.byTooltip(DiscoverCopy.clearSearch));
      await rest(tester);
      final answer = Completer<ResponseBody>();
      server
        ..shelf = (() => answer.future)
        ..jobs = () => job('job-1', 'complete', trackId: 41);
      await rest(tester, 2500);
      expect(find.text(line), findsOneWidget);
      answer.complete(picks([extra(1)]));
      await rest(tester);
      expect(find.text(line), findsNothing);
      expect(rowOf('Song 1'), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('$at: another account sees none of it', (tester) async {
      final held = Completer<ResponseBody>();
      final server = Landing()..add = (_) => held.future;
      final bench = await openDiscover(tester, server.call, size: size);
      await tapAdd(tester);
      await rest(tester, 200);
      server.shelf =
          () => picks([], source: 'none', status: 'no_profile', refs: false);
      await bench.wire.storage
          .saveTokens(accessToken: 'new', refreshToken: 'fixture');
      await rest(tester);
      held.complete(refusal(409, 'NO_SOURCE_FOUND'));
      await rest(tester);
      expect(find.byType(SongRow), findsNothing);
      expect(find.text('Pop Off Pop Off'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(sheet, findsNothing);
      await closeDiscover(tester);
    });
  }

  group('a refresh while a song is on its way in', () {
    testWidgets('keeps its row where it was, and nothing is sent again',
        (tester) async {
      final server = Landing()
        ..add = ((_) => accepted('job-1'))
        ..shelf = () => picks([extra(1), popOffPick, extra(2), extra(3)]);
      final bench = await openDiscover(tester, server.call);
      await tapAdd(tester);
      await rest(tester);
      final before = {
        for (final title in ['Song 1', 'Pop Off Pop Off', 'Song 2'])
          title: top(tester, title)
      };
      // The server no longer lists it.
      server.shelf = () => picks([extra(1), extra(2), extra(3)]);
      await refresh(tester);
      for (final MapEntry(key: title, value: y) in before.entries) {
        expect(top(tester, title), y);
      }
      expect(inRow('Pop Off Pop Off', find.byType(CircularProgressIndicator)),
          findsOneWidget);
      expect(find.text(DiscoverCopy.adding('Pop Off Pop Off')), findsOneWidget);
      server.jobs = () => job('job-1', 'complete', trackId: 41);
      await rest(tester, 2500);
      // Finishing moves nothing either.
      expect(
          inRow('Pop Off Pop Off', find.byIcon(Icons.check)), findsOneWidget);
      expect(top(tester, 'Song 2'), before['Song 2']);
      // It is in the Library now, so the next refresh may let it go.
      await refresh(tester);
      expect(rowOf('Pop Off Pop Off'), findsNothing);
      expect(rowOf('Song 3'), findsOneWidget);
      expect(bench.asked(addPath), hasLength(1));
      await closeDiscover(tester);
    });

    testWidgets('a late miss waits on the row instead of opening over the page',
        (tester) async {
      final held = Completer<ResponseBody>();
      final server = Landing()..add = (_) => held.future;
      final bench = await openDiscover(tester, server.call);
      await tapAdd(tester);
      await rest(tester, 200);
      server.shelf = () => picks([extra(1), extra(2), extra(3)]);
      await refresh(tester);
      held.complete(refusal(409, 'NO_SOURCE_FOUND'));
      await rest(tester);
      expect(sheet, findsNothing);
      expect(
          inRow(
              'Pop Off Pop Off',
              find.textContaining(DiscoverCopy.needsSource,
                  findRichText: true)),
          findsOneWidget);
      expect(
          find.bySemanticsLabel(
              RegExp('^Pop Off Pop Off, .*, ${DiscoverCopy.needsSource}\$')),
          findsOneWidget);
      await tapAdd(tester);
      await rest(tester);
      expect(sheet, findsOneWidget);
      expect(bench.asked(addPath), hasLength(1));
      await closeDiscover(tester);
    });

    testWidgets('an empty answer keeps it too, in the same kind of row',
        (tester) async {
      final server = Landing()..add = (_) => accepted('job-1');
      await openDiscover(tester, server.call);
      await tapAdd(tester);
      await rest(tester);
      server.shelf = () =>
          picks([], source: 'musicbrainz', status: 'cooldown', refs: false);
      await refresh(tester);
      expect(find.textContaining('No results from the last daily check'),
          findsOneWidget);
      expect(inRow('Pop Off Pop Off', find.byType(CircularProgressIndicator)),
          findsOneWidget);
      expect(rowOf('Song 1'), findsNothing);
      await closeDiscover(tester);
    });

    testWidgets('a failed read loses nothing either', (tester) async {
      final server = Landing()..add = (_) => accepted('job-1');
      await openDiscover(tester, server.call);
      await tapAdd(tester);
      await rest(tester);
      server.shelf = () => refusal(503, 'CATALOG_UNAVAILABLE');
      await refresh(tester);
      expect(find.text('Could not load recommendations'), findsOneWidget);
      expect(find.text(DiscoverCopy.adding('Pop Off Pop Off')), findsOneWidget);
      server.shelf = () => picks([extra(1)]);
      await tester.tap(find.text('Retry'));
      await rest(tester);
      expect(top(tester, 'Pop Off Pop Off'), lessThan(top(tester, 'Song 1')));
      await closeDiscover(tester);
    });
  });

  group('which server it is', () {
    testWidgets('a search already told, so nothing extra is asked',
        (tester) async {
      final bench = await openDiscover(tester, (request) {
        // The shelf is not ready until the search has been answered.
        return request.path == picksPath && !searched
            ? refusal(503, 'CATALOG_UNAVAILABLE')
            : Landing().call(request);
      });
      await searchMusic(tester, 'pop off');
      searched = true;
      addTearDown(() => searched = false);
      await tester.tap(find.byTooltip(DiscoverCopy.clearSearch));
      await rest(tester);
      expect(rowOf('Song 1'), findsOneWidget);
      expect(
          bench.musicRequests.where((r) => r.queryParameters.isEmpty), isEmpty);
      await closeDiscover(tester);
    });

    testWidgets('a published catalog is never asked, and keeps its rows',
        (tester) async {
      final server = Landing()
        ..shelf = () => picks([popOffPick], source: 'catalog');
      final bench = await openDiscover(tester, server.call);
      expect(find.text('For you'), findsOneWidget);
      expect(find.byType(SongRow), findsNothing);
      expect(find.byTooltip('Sources'), findsOneWidget);
      expect(bench.musicRequests, isEmpty);
      await closeDiscover(tester);
    });

    testWidgets('other answers with no songs never ask', (tester) async {
      final server = Landing()
        ..shelf = () =>
            picks([], source: 'musicbrainz', status: 'pending', refs: false);
      final bench = await openDiscover(tester, server.call);
      expect(find.textContaining('preparing your recommendations'),
          findsOneWidget);
      expect(bench.musicRequests, isEmpty);
      await closeDiscover(tester);
    });

    testWidgets('an outage or a proxy never brings back the old shelf',
        (tester) async {
      for (final reply in [
        () => jsonReply({}, 502),
        () => ResponseBody.fromString('404 page not found\n', 404, headers: {
              'content-type': ['text/plain; charset=utf-8']
            }),
      ]) {
        await openDiscover(tester, (Landing()..discover = (_) => reply()).call);
        expect(rowOf('Pop Off Pop Off'), findsOneWidget);
        expect(find.text('Find sources'), findsNothing);
        await closeDiscover(tester);
      }
    });

    testWidgets('if Add is the first to hear it, the older shelf takes over',
        (tester) async {
      final server = Landing()
        ..discover = ((_) => jsonReply({}, 502))
        ..add = (_) => oldCatalogRoute();
      await openDiscover(tester, server.call);
      await tapAdd(tester);
      await rest(tester);
      expect(find.byType(SongRow), findsNothing);
      expect(find.text('Find sources'), findsNothing);
      expect(find.byTooltip('Sources'), findsWidgets);
      await closeDiscover(tester);
    });
  });

  testWidgets('Back from an album returns to the same shelf', (tester) async {
    final bench = await openDiscover(tester, Landing().call);
    await tester.tap(find.text('Show all 4'));
    await rest(tester, 100);
    await tester.tap(find.text('Pop Off Pop Off'));
    await rest(tester);
    await tester.tap(find.text(DiscoverCopy.openAlbum));
    await rest(tester);
    expect(bench.place, '/search/release/$whyGroup');
    await tester.tap(find.byTooltip(DiscoverCopy.back));
    await rest(tester);
    expect(rowOf('Song 3'), findsOneWidget);
    expect(bench.asked(picksPath), hasLength(1));
    await closeDiscover(tester);
  });

  testWidgets('a desktop app keeps Manage preferences beside the heading',
      (tester) async {
    await openDiscover(tester, Landing().call, size: desktop);
    expect(find.text('Manage preferences'), findsOneWidget);
    expect(find.byTooltip('Refresh recommendations'), findsOneWidget);
    expect(
        (tester.getCenter(find.text('For you')).dy -
                tester.getCenter(find.text('Manage preferences')).dy)
            .abs(),
        lessThan(2));
    await closeDiscover(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('360 wide at 150% text overflows nowhere', (tester) async {
    await loadRealFonts(tester);
    await openDiscover(tester, Landing().call, textScale: 1.5);
    expect(rowOf('Pop Off Pop Off'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await closeDiscover(tester);
  });
}

bool searched = false;
