import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/features/discovery/discover_copy.dart';
import 'package:open_music_player/features/discovery/discover_rows.dart';
import 'package:open_music_player/features/discovery/discover_widgets.dart';

import 'support/catalog_fixture.dart' show jsonReply, oldCatalogRoute;
import 'discover_music_test.dart' show openTab;
import 'support/discover_fixture.dart';
import 'support/podcast_fixture.dart' show episodes;

final field = find.byKey(const ValueKey('search_assist_input'));
String words(WidgetTester tester) =>
    tester.widget<TextField>(field).controller!.text;

/// Enter does what the field told the platform it would.
Future<void> enter(WidgetTester tester) => tester.testTextInput
    .receiveAction(tester.widget<TextField>(field).textInputAction!);

FutureOr<ResponseBody> server(RequestOptions request) =>
    request.path.startsWith('/discover/releases/')
        ? release()
        : request.path == '/discovery/search'
            ? jsonReply({'results': []})
            : music([popOffRow()]);

bool focusedIn(Finder parent) {
  final focused = primaryFocus?.context;
  if (focused == null) return false;
  final target = parent.evaluate().toSet();
  var found = target.contains(focused);
  focused.visitAncestorElements((element) {
    found = found || target.contains(element);
    return !found;
  });
  return found;
}

void main() {
  for (final size in [phone, desktop]) {
    final at = '${size.width.toInt()} wide';

    testWidgets('$at: a refresh brings back the words and the tab',
        (tester) async {
      final first = await openDiscover(tester, server, size: size);
      expect(first.address, '/search');
      await searchMusic(tester, 'pop off & on');
      expect(first.address, '/search?q=pop+off+%26+on');
      await openTab(tester, DiscoverCopy.songs);
      final address = first.address;
      expect(address, '/search?q=pop+off+%26+on&tab=songs');
      await closeDiscover(tester);

      final bench =
          await openDiscover(tester, server, size: size, location: address);
      expect(words(tester), 'pop off & on');
      expect(find.byType(SongRow), findsOneWidget);
      expect(
          bench.musicRequests.single.queryParameters,
          allOf(
              containsPair('q', 'pop off & on'), containsPair('kind', 'song')));
      expect(bench.uploadRequests, isEmpty);
      expect(bench.address, address);
      // Without words there is nothing to keep.
      await tester.tap(find.byTooltip(DiscoverCopy.clearSearch));
      await rest(tester);
      expect(bench.address, '/search');
      await closeDiscover(tester);
    });

    testWidgets('$at: Enter keeps the keyboard where the results are next',
        (tester) async {
      await openDiscover(tester, server, size: size);
      await tester.tap(field);
      await tester.enterText(field, 'pop off');
      await enter(tester);
      await rest(tester);
      expect(focusedIn(field), isTrue);
      // A browser would otherwise lose it for a moment, and not get it back.
      expect(tester.testTextInput.log.map((call) => call.method),
          isNot(contains('TextInput.clearClient')));
      final y = tester.getTopLeft(field).dy;
      var steps = 0;
      for (; steps < 12 && !focusedIn(find.byType(SongRow)); steps++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        // Nothing above the field comes first.
        expect(primaryFocus!.rect.top, greaterThanOrEqualTo(y));
      }
      expect(steps, lessThan(12));
      await closeDiscover(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets('on a phone Enter puts the keyboard away', (tester) async {
    await openDiscover(tester, server);
    await tester.tap(field);
    await tester.enterText(field, 'pop off');
    await enter(tester);
    await rest(tester);
    expect(focusedIn(field), isFalse);
    await closeDiscover(tester);
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('Discover keeps its address when it is opened again',
      (tester) async {
    final bench = await openDiscover(tester, server);
    await searchMusic(tester, 'pop off');
    bench.router.go('/elsewhere');
    await rest(tester);
    bench.router.go('/search');
    await rest(tester);
    expect(words(tester), 'pop off');
    expect(bench.address, '/search?q=pop+off');
    // From a page on top of it as well, and that page is not disturbed.
    await tester.tap(find.byTooltip(DiscoverCopy.more).first);
    await rest(tester);
    await tester.tap(find.text(DiscoverCopy.openAlbum));
    await rest(tester);
    expect(bench.place, startsWith('/search/release/'));
    bench.router.go('/search');
    await rest(tester);
    expect(bench.address, '/search?q=pop+off');
    expect(bench.musicRequests, hasLength(1));
    await closeDiscover(tester);
  });

  testWidgets('the next account gets neither the words nor the address',
      (tester) async {
    final bench = await openDiscover(tester, server);
    await searchMusic(tester, 'pop off');
    final old = bench.address;
    await bench.wire.storage
        .saveTokens(accessToken: 'new', refreshToken: 'fixture');
    await rest(tester);
    expect(bench.address, '/search');
    final asked = bench.musicRequests.length;
    // An earlier step of the browser's history still names them.
    bench.router.go('/elsewhere');
    await rest(tester);
    bench.router.go(old);
    await rest(tester);
    expect(words(tester), isEmpty);
    expect(bench.address, '/search');
    expect(bench.musicRequests, hasLength(asked));
    await closeDiscover(tester);
  });

  testWidgets('podcasts are found again after a refresh', (tester) async {
    final bench = await openDiscover(tester, server,
        location: '/search?q=harbour&tab=podcasts',
        podcasts: (_) => episodes([1]));
    expect(find.text('Episode 1'), findsOneWidget);
    expect(bench.wire.podcastRequests, hasLength(1));
    expect(bench.musicRequests, isEmpty);
    await closeDiscover(tester);
  });

  testWidgets('their tab is there when another one was open', (tester) async {
    final bench = await openDiscover(tester, server,
        location: '/search?q=harbour', podcasts: (_) => episodes([1]));
    expect(find.text(DiscoverCopy.podcasts), findsOneWidget);
    expect(bench.wire.podcastRequests, isEmpty);
    await closeDiscover(tester);
  });

  testWidgets('a tab this server does not have gives way to All',
      (tester) async {
    for (final tab in ['podcasts', 'nonsense']) {
      final bench = await openDiscover(tester, server,
          location: '/search?q=pop+off&tab=$tab');
      expect(find.byType(SongRow), findsOneWidget);
      expect(bench.address, '/search?q=pop+off');
      await closeDiscover(tester);
    }
  });

  testWidgets('an older server keeps the plain address', (tester) async {
    final bench = await openDiscover(tester, (_) => oldCatalogRoute(),
        location: '/search?q=pop+off');
    await rest(tester);
    expect(words(tester), 'pop off');
    expect(find.byType(DiscoverTabs<Object>), findsNothing);
    expect(bench.address, '/search');
    await closeDiscover(tester);
  });
}
