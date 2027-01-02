import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/features/discovery/discover_adds.dart';
import 'package:open_music_player/features/discovery/discover_copy.dart';
import 'package:open_music_player/features/discovery/discover_navigation.dart';

import 'support/catalog_fixture.dart' show jsonReply;
import 'support/discover_fixture.dart';

/// Saved songs whose files are not as long as the catalog says.
class Server {
  Server(this.saved);
  final Map<String, int> saved;
  final lengths = <int, int>{};

  /// Songs the Library files under another album name.
  final elsewhere = <int>{};
  FutureOr<void> Function()? hold;
  bool down = false;

  FutureOr<ResponseBody> call(RequestOptions request) async {
    final query = request.queryParameters;
    if (request.path.startsWith('/discover/releases/')) {
      return release(saved: saved);
    }
    if (request.path == '/library') {
      // A browser ends a request that is given up.
      await Future.any([
        Future.sync(() => hold?.call()),
        request.cancelToken!.whenCancel.then((error) => throw error)
      ]);
      if (down) return refusal(503, 'INTERNAL_ERROR');
      final only = int.tryParse('${query['track_id']}');
      return jsonReply({
        'total': 1,
        'tracks': [
          for (final MapEntry(key: id, value: ms) in lengths.entries)
            if (only == null ? !elsewhere.contains(id) : only == id)
              {'id': id, 'duration_ms': ms}
        ]
      });
    }
    return music([popOffRow(trackId: saved[popOff])]);
  }
}

Future<DiscoverBench> openAlbum(WidgetTester tester, Server server,
    {Size size = phone}) async {
  final bench = await openDiscover(tester, server.call, size: size);
  unawaited(openRelease(tester.element(find.byType(Scaffold).first),
      bench.wire.api, ReleaseByGroup(ReleaseGroupId(whyGroup))));
  await rest(tester);
  return bench;
}

void main() {
  for (final size in [phone, desktop]) {
    testWidgets(
        '${size.width.toInt()} wide: a saved song has the length of its '
        'own file', (tester) async {
      final semantics = tester.ensureSemantics();
      final server = Server({popOff: 9})..lengths[9] = 168000;
      final bench = await openAlbum(tester, server, size: size);
      expect(find.text('2:48'), findsOneWidget);
      expect(find.text('2:21'), findsNothing);
      expect(
          find.bySemanticsLabel(
              RegExp('^Track 3, Pop Off Pop Off, 2 minutes 48 seconds')),
          findsOneWidget);
      // The others are still as long as the album says, and so is the sum.
      expect(find.text('2:50'), findsOneWidget);
      expect(find.text('6 songs · 16:04'), findsOneWidget);
      // The player is told the same, or it would stop before the end.
      await tester.tap(find.text('Play 1 song'));
      await rest(tester, 100);
      expect(bench.playback.lengths, [168]);
      semantics.dispose();
      await closeDiscover(tester);
    });
  }

  testWidgets('an album is asked for once, and its strays one by one',
      (tester) async {
    final server = Server({whyTracks[0].$1: 1, whyTracks[1].$1: 2, popOff: 9})
      ..lengths.addAll({1: 61000, 2: 122000, 9: 168000})
      ..elsewhere.add(9);
    final bench = await openAlbum(tester, server);
    for (final length in ['1:01', '2:02', '2:48']) {
      expect(find.text(length), findsOneWidget);
    }
    expect([
      for (final request in bench.asked('/library'))
        request.queryParameters['album'] ?? request.queryParameters['track_id']
    ], [
      'WhyKiiiKiii',
      9
    ]);
    await closeDiscover(tester);
  });

  testWidgets('the wrong length is never shown first', (tester) async {
    final held = Completer<void>();
    final server = Server({popOff: 9})
      ..lengths[9] = 168000
      ..hold = () => held.future;
    await openAlbum(tester, server);
    expect(find.text('Pop Off Pop Off'), findsOneWidget);
    expect(find.text('2:21'), findsNothing);
    expect(find.text('6 songs'), findsOneWidget);
    final row = tester.getRect(find.text('Blue Hour'));
    held.complete();
    await rest(tester, 200);
    expect(find.text('2:48'), findsOneWidget);
    expect(tester.getRect(find.text('Blue Hour')), row);
    await closeDiscover(tester);
  });

  testWidgets(
      'without an answer the catalog has to do, and it is not asked '
      'over and over', (tester) async {
    final server = Server({popOff: 9})..down = true;
    final bench = await openAlbum(tester, server);
    expect(find.text('2:21'), findsOneWidget);
    await rest(tester, 5000);
    expect(bench.asked('/library'), hasLength(1));
    await closeDiscover(tester);
  });

  testWidgets('a song played from a list stops where its file does',
      (tester) async {
    final server = Server({popOff: 9})..lengths[9] = 168000;
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await tester.tap(find.text('Pop Off Pop Off'));
    await rest(tester, 200);
    expect(bench.playback.calls, ['play 9 Pop Off Pop Off']);
    expect(bench.playback.lengths, [168]);
    await tester.tap(find.byTooltip(DiscoverCopy.more).first);
    await rest(tester);
    await tester.tap(find.text(DiscoverCopy.playNext));
    await rest(tester, 200);
    expect(bench.playback.calls.last, 'next 9');
    await closeDiscover(tester);
  });

  testWidgets('a slow Library neither empties the row nor holds Play for long',
      (tester) async {
    final server = Server({popOff: 9})
      ..lengths[9] = 168000
      ..hold = () => Completer<void>().future;
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await tester.tap(find.text('Pop Off Pop Off'));
    // Anything may draw the row again meanwhile.
    DiscoverAdds.of(CatalogApi(bench.wire.api)).dismiss();
    await rest(tester, 1000);
    expect(find.text('2:21'), findsOneWidget);
    await rest(tester, 4200);
    expect(bench.playback.calls, ['play 9 Pop Off Pop Off']);
    expect(bench.playback.lengths, [141]);
    await closeDiscover(tester);
  });
}
