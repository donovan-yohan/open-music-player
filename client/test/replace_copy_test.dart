import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/features/discovery/choose_source.dart';
import 'package:open_music_player/features/discovery/discover_adds.dart';
import 'package:open_music_player/features/discovery/discover_copy.dart';
import 'package:open_music_player/features/discovery/discover_navigation.dart';
import 'package:open_music_player/features/discovery/discover_rows.dart';
import 'package:open_music_player/features/discovery/upload_row.dart';

import 'support/catalog_fixture.dart' show jsonReply;
import 'support/discover_fixture.dart';

const addPath = '/catalog/recordings/$popOff/add';
const a = 'https://www.youtube.com/watch?v=a',
    b = 'https://www.youtube.com/watch?v=b';
const title = 'Pop Off Pop Off';

/// A Library that holds one upload of a song and can be given another.
class Server {
  /// The upload each job downloads, and how it stands.
  final jobs = <String, ({String status, int? trackId})>{};
  int? trackId;
  FutureOr<ResponseBody> Function(String? url) add =
      (url) => accepted(url == a ? 'job-a' : 'job-b');

  FutureOr<ResponseBody> call(RequestOptions request) {
    final path = request.path;
    if (path.endsWith('/uploads')) {
      return songUploads(
          [songUpload('a', 'First upload'), songUpload('b', 'Second upload')]);
    }
    if (path == addPath) return add((request.data as Map)['url'] as String?);
    if (path.startsWith('/downloads/')) {
      final id = path.split('/').last;
      final at = jobs[id] ?? (status: 'downloading', trackId: null);
      return job(id, at.status, trackId: at.trackId);
    }
    if (path == '/me/discovery/picks') {
      return picks([pick(title, id: popOff, album: 'WhyKiiiKiii')]);
    }
    if (path.startsWith('/discover/releases/')) {
      return release(saved: {if (trackId != null) popOff: trackId!});
    }
    return music([popOffRow(trackId: trackId)]);
  }
}

Finder get sheet => find.byType(ChooseSource);
Finder get use => find.byKey(const ValueKey('use_source'));
Finder upload(String name) => find.ancestor(
    of: find.descendant(of: sheet, matching: find.text(name)),
    matching: find.byType(UploadRow));

Future<void> openSheet(WidgetTester tester) async {
  await tester.tap(find.byTooltip(DiscoverCopy.more).first);
  await rest(tester);
  await tester.tap(find.text(DiscoverCopy.chooseSource));
  await rest(tester);
}

Future<void> choose(WidgetTester tester, String name) async {
  await tester.tap(upload(name));
  await tester.pump();
  await tester.tap(use);
  await rest(tester);
}

void main() {
  for (final size in [phone, desktop]) {
    final at = '${size.width.toInt()} wide';

    testWidgets(
        '$at: the last pick wins, also when the first finished behind '
        'the open sheet', (tester) async {
      final server = Server();
      final bench = await openDiscover(tester, server.call, size: size);
      await searchMusic(tester, 'pop off');
      await openSheet(tester);
      await choose(tester, 'First upload');
      await openSheet(tester);
      await tester.tap(upload('Second upload'));
      server.jobs['job-a'] = (status: 'complete', trackId: 77);
      await rest(tester, 5000);
      expect(sheet, findsOneWidget);
      await tester.tap(use);
      await rest(tester);
      expect((bench.asked(addPath).last.data as Map)['url'], b);
      expect(sheet, findsNothing);
      // The new copy is on its way, and nothing says it is there.
      expect(find.byType(CircularProgressIndicator), findsWidgets);
      expect(find.text(DiscoverCopy.added(title)), findsNothing);
      // Until then the first one plays.
      await tester.tap(find.text(title).first);
      await rest(tester, 100);
      expect(bench.playback.calls, ['play 77 $title']);
      server.jobs['job-b'] = (status: 'complete', trackId: 88);
      await rest(tester, 2500);
      expect(find.text('Replaced $title'), findsOneWidget);
      await tester.tap(find.text(title).first);
      await rest(tester, 100);
      expect(bench.playback.calls.last, 'play 88 $title');
      await closeDiscover(tester);
    });

    testWidgets('$at: the sheet says what the button does at that moment',
        (tester) async {
      final semantics = tester.ensureSemantics();
      final server = Server();
      await openDiscover(tester, server.call, size: size);
      await searchMusic(tester, 'pop off');
      await openSheet(tester);
      await choose(tester, 'First upload');
      await openSheet(tester);
      await tester.tap(upload('Second upload'));
      await tester.pump();
      expect(find.text(DiscoverCopy.addsToLibrary), findsOneWidget);
      server.jobs['job-a'] = (status: 'complete', trackId: 77);
      await rest(tester, 5000);
      expect(find.text('Replaces your copy'), findsOneWidget);
      expect(find.text(DiscoverCopy.addsToLibrary), findsNothing);
      expect(
          find.bySemanticsLabel(
              'Use this source, replaces your copy of $title'),
          findsOneWidget);
      semantics.dispose();
      await closeDiscover(tester);
    });

    testWidgets('$at: the upload that is already yours says so',
        (tester) async {
      final semantics = tester.ensureSemantics();
      final server = Server()
        ..trackId = 77
        ..add = (_) => jsonReply({'recordingMbid': popOff, 'trackId': 77});
      final bench = await openDiscover(tester, server.call, size: size);
      await searchMusic(tester, 'pop off');
      await openSheet(tester);
      await choose(tester, 'Second upload');
      expect(sheet, findsOneWidget);
      expect(tester.widget<UploadRow>(upload('Second upload')).note,
          'Already your copy');
      expect(tester.widget<UploadRow>(upload('Second upload')).noteIsError,
          isFalse);
      expect(find.bySemanticsLabel(RegExp('Second upload.*Already your copy')),
          findsOneWidget);
      expect(find.text(DiscoverCopy.added(title)), findsNothing);
      // It can still be answered with another one.
      server.add = (_) => accepted('job-b');
      await choose(tester, 'First upload');
      expect(sheet, findsNothing);
      expect(bench.asked(addPath), hasLength(2));
      semantics.dispose();
      await closeDiscover(tester);
    });

    testWidgets('$at: a copy that could not be replaced is still here',
        (tester) async {
      await loadRealFonts(tester);
      final server = Server()..trackId = 9;
      final bench = await openDiscover(tester, server.call, size: size);
      await searchMusic(tester, 'pop off');
      final row = tester.getRect(find.byType(SongRow));
      await openSheet(tester);
      await choose(tester, 'Second upload');
      server.jobs['job-b'] = (status: 'failed', trackId: null);
      await rest(tester, 2000);
      const words = 'Couldn’t replace $title. Your copy is still here.';
      expect(find.text(words), findsOneWidget);
      // It waits for the listener.
      await rest(tester, 10000);
      expect(find.text(words), findsOneWidget);
      expect(tester.getTopLeft(find.byType(SongRow)), row.topLeft);
      expect(find.byIcon(Icons.check), findsOneWidget);
      await tester.tap(find.text(title).first);
      await rest(tester, 100);
      expect(bench.playback.calls, ['play 9 $title']);
      await tester.tap(find.text(DiscoverCopy.chooseSource));
      await rest(tester);
      expect(sheet, findsOneWidget);
      await tester.tap(find.byTooltip(DiscoverCopy.close).last);
      await rest(tester);
      await tester.tap(find.text(DiscoverCopy.retry));
      await rest(tester);
      // The same add again, and the words make room for it.
      expect(bench.asked(addPath), hasLength(2));
      expect((bench.asked(addPath).last.data as Map)['url'], b);
      expect(find.text(words), findsNothing);
      server.jobs['job-b'] = (status: 'complete', trackId: 88);
      await rest(tester, 2000);
      expect(find.text('Replaced $title'), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('$at: every place uses the new copy', (tester) async {
      final server = Server()..trackId = 9;
      final bench = await openDiscover(tester, server.call, size: size);
      await searchMusic(tester, 'pop off');
      await openSheet(tester);
      await choose(tester, 'Second upload');
      server.jobs['job-b'] = (status: 'complete', trackId: 88);
      await rest(tester, 2500);
      expect(bench.playback.calls, ['replace 9 with 88 $title']);
      expect(CatalogApi(bench.wire.api).savedCopies.value,
          (mbid: popOff, trackId: 88, replaced: 9));
      Future<void> plays() async {
        bench.playback.calls.clear();
        expect(find.byTooltip(DiscoverCopy.addToLibrary), findsNothing);
        await tester.tap(find.text(title).first);
        await rest(tester, 100);
        expect(bench.playback.calls, ['play 88 $title']);
      }

      await plays();
      // These still hear the old ID from the server's first answer.
      final context = tester.element(find.byType(SongRow));
      unawaited(openArtist(context, bench.wire.api, kiiikiii));
      await rest(tester);
      await plays();
      await tester.tap(find.byTooltip(DiscoverCopy.back));
      await rest(tester);
      await tester.tap(find.byTooltip(DiscoverCopy.clearSearch));
      await rest(tester);
      expect(find.text('For you'), findsOneWidget);
      await plays();
      unawaited(openRelease(tester.element(find.byType(SongRow)),
          bench.wire.api, ReleaseByGroup(ReleaseGroupId(whyGroup))));
      await rest(tester);
      bench.playback.calls.clear();
      await tester.tap(find.text('Play 1 song'));
      await rest(tester, 100);
      expect(bench.playback.calls, ['queue 88']);
      // Taken out of the Library, the song can be added again.
      DiscoverAdds.of(CatalogApi(bench.wire.api)).removed(88);
      await rest(tester, 100);
      expect(find.byTooltip(DiscoverCopy.addToLibrary), findsNWidgets(6));
      await closeDiscover(tester);
    });
  }

  for (final (where, open)
      in <(String, Future<void> Function(WidgetTester, DiscoverBench))>[
    ('search', (tester, _) => searchMusic(tester, 'pop off')),
    (
      'an artist',
      (tester, bench) async {
        unawaited(openArtist(tester.element(find.byType(Scaffold).first),
            bench.wire.api, kiiikiii));
        await rest(tester);
      }
    ),
    (
      'an album',
      (tester, bench) async {
        unawaited(openRelease(tester.element(find.byType(Scaffold).first),
            bench.wire.api, ReleaseByGroup(ReleaseGroupId(whyGroup))));
        await rest(tester);
        // The third track's More.
        await tester.tap(find.byTooltip(DiscoverCopy.more).at(2));
      }
    ),
    (
      'For you',
      (tester, bench) async {
        DiscoverAdds.of(CatalogApi(bench.wire.api));
        await tester.tap(find.byTooltip(DiscoverCopy.addToLibrary));
        await rest(tester);
      }
    ),
  ]) {
    testWidgets('a saved song on $where can have another source',
        (tester) async {
      final server = Server()
        ..trackId = 9
        ..add = (url) => url == null
            ? jsonReply({'recordingMbid': popOff, 'trackId': 9})
            : accepted('job-b');
      final bench = await openDiscover(tester, server.call);
      await open(tester, bench);
      await rest(tester, 200);
      if (find.text(DiscoverCopy.chooseSource).evaluate().isEmpty) {
        await tester.tap(find.byTooltip(DiscoverCopy.more).first);
        await rest(tester);
      }
      await tester.tap(find.text(DiscoverCopy.chooseSource));
      await rest(tester);
      expect(find.text('Replaces your copy'), findsOneWidget);
      await closeDiscover(tester);
    });
  }

  testWidgets('a pick is sent even if it is the one downloading',
      (tester) async {
    final bench = await openDiscover(tester, Server().call);
    await searchMusic(tester, 'pop off');
    for (var i = 1; i < 3; i++) {
      await openSheet(tester);
      await choose(tester, 'First upload');
      expect(bench.asked(addPath), hasLength(i));
      expect(sheet, findsNothing);
    }
    await closeDiscover(tester);
  });

  testWidgets('no answer is no success, and the copy stays', (tester) async {
    final server = Server()
      ..trackId = 9
      ..add = (_) => throw DioException.connectionError(
          requestOptions: RequestOptions(path: addPath), reason: 'fixture');
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await openSheet(tester);
    await choose(tester, 'Second upload');
    expect(sheet, findsOneWidget);
    expect(tester.widget<UploadRow>(upload('Second upload')).note,
        'Couldn’t replace $title. Your copy is still here.');
    await rest(tester, 5000);
    expect(bench.asked(addPath), hasLength(1));
    for (final word in ['Added', 'Replaced', 'Already']) {
      expect(find.textContaining(word), findsNothing);
    }
    await closeDiscover(tester);
  });

  testWidgets('a refused pick changes nothing', (tester) async {
    final server = Server()
      ..trackId = 9
      ..add = (_) => refusal(400, 'PROTECTED_LINK');
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await openSheet(tester);
    await choose(tester, 'Second upload');
    await tester.tap(find.byTooltip(DiscoverCopy.close));
    await rest(tester);
    expect(find.textContaining('Couldn’t'), findsNothing);
    expect(find.byIcon(Icons.check), findsOneWidget);
    expect(DiscoverAdds.of(CatalogApi(bench.wire.api)).imports, isEmpty);
    await closeDiscover(tester);
  });

  testWidgets('the saved upload takes back a newer pick', (tester) async {
    final server = Server()
      ..trackId = 9
      ..add = (url) => url == a
          ? jsonReply({'recordingMbid': popOff, 'trackId': 9})
          : accepted('job-b');
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await openSheet(tester);
    await choose(tester, 'Second upload');
    await openSheet(tester);
    await choose(tester, 'First upload');
    expect(find.text('Already your copy'), findsOneWidget);
    await tester.tap(find.byTooltip(DiscoverCopy.close));
    await rest(tester);
    // The server ends the other download. That is not a failure.
    server.jobs['job-b'] = (status: 'failed', trackId: null);
    final asked = bench.asked('/downloads/job-b').length;
    await rest(tester, 6000);
    expect(bench.asked('/downloads/job-b'), hasLength(asked));
    expect(find.textContaining('Couldn’t'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await closeDiscover(tester);
  });

  testWidgets('the first upload chosen again can come back under its first ID',
      (tester) async {
    final server = Server()..trackId = 9;
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await openSheet(tester);
    await choose(tester, 'Second upload');
    server.jobs['job-b'] = (status: 'complete', trackId: 88);
    await rest(tester, 2500);
    await openSheet(tester);
    await choose(tester, 'First upload');
    server.jobs['job-a'] = (status: 'complete', trackId: 9);
    await rest(tester, 2500);
    await tester.tap(find.text(title).first);
    await rest(tester, 100);
    expect(bench.playback.calls, [
      'replace 9 with 88 $title',
      'replace 88 with 9 $title',
      'play 9 $title'
    ]);
    await closeDiscover(tester);
  });

  testWidgets('Imports says it in full, with both ways on', (tester) async {
    await loadRealFonts(tester);
    final server = Server()..trackId = 9;
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await openSheet(tester);
    await choose(tester, 'Second upload');
    server.jobs['job-b'] = (status: 'failed', trackId: null);
    await rest(tester, 2000);
    bench.router.go('/queue/imports');
    await rest(tester);
    expect(
        find.textContaining('Couldn’t replace $title. Your copy is still here.',
            findRichText: true),
        findsOneWidget);
    expect(find.byTooltip(DiscoverCopy.chooseSource), findsOneWidget);
    await tester.tap(find.byTooltip(DiscoverCopy.retry));
    await rest(tester);
    expect((bench.asked(addPath).last.data as Map)['url'], b);
    await closeDiscover(tester);
  });

  testWidgets('the row keeps the failure after the notice is closed',
      (tester) async {
    final semantics = tester.ensureSemantics();
    final server = Server()..trackId = 9;
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await openSheet(tester);
    await choose(tester, 'Second upload');
    server.jobs['job-b'] = (status: 'failed', trackId: null);
    await rest(tester, 2000);
    await tester.tap(find.byTooltip(DiscoverCopy.close));
    await rest(tester, 200);
    expect(find.text('Couldn’t replace $title. Your copy is still here.'),
        findsNothing);
    expect(
        find.bySemanticsLabel(
            RegExp('^$title, .*Your copy is still here\\.\$')),
        findsOneWidget);
    await tester.tap(find.byTooltip(DiscoverCopy.more).first);
    await rest(tester);
    await tester.tap(find.text(DiscoverCopy.retry));
    await rest(tester);
    expect((bench.asked(addPath).last.data as Map)['url'], b);
    semantics.dispose();
    await closeDiscover(tester);
  });

  testWidgets('the notice fits 360 wide at 150% text', (tester) async {
    await loadRealFonts(tester);
    final server = Server()..trackId = 9;
    await openDiscover(tester, server.call, textScale: 1.5);
    await searchMusic(tester, 'pop off');
    await openSheet(tester);
    await choose(tester, 'Second upload');
    server.jobs['job-b'] = (status: 'failed', trackId: null);
    await rest(tester, 2000);
    expect(find.text('Couldn’t replace $title. Your copy is still here.'),
        findsOneWidget);
    expect(tester.takeException(), isNull);
    await closeDiscover(tester);
  });

  testWidgets('another account hears nothing of it', (tester) async {
    final server = Server()..trackId = 9;
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await openSheet(tester);
    await choose(tester, 'Second upload');
    server.jobs['job-b'] = (status: 'complete', trackId: 88);
    await bench.wire.storage
        .saveTokens(accessToken: 'new', refreshToken: 'fixture');
    await rest(tester, 3000);
    expect(bench.playback.calls, isEmpty);
    expect(find.textContaining('Replaced'), findsNothing);
    await closeDiscover(tester);
  });
}
