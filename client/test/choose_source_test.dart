import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/features/discovery/choose_source.dart';
import 'package:open_music_player/features/discovery/discover_adds.dart';
import 'package:open_music_player/features/discovery/discover_copy.dart';
import 'package:open_music_player/features/discovery/discover_navigation.dart';
import 'package:open_music_player/features/discovery/upload_row.dart';
import 'package:open_music_player/shared/models/track.dart';

import 'support/catalog_fixture.dart' show jsonReply;
import 'support/discover_fixture.dart';

const uploadsPath = '/catalog/recordings/$popOff/uploads';
const addPath = '/catalog/recordings/$popOff/add';

/// A server whose answers each test replaces.
class Server {
  FutureOr<ResponseBody> Function(RequestOptions) uploads = (_) => songUploads([
        songUpload('a', 'Pop Off Pop Off', delta: 715),
        songUpload('b', "'Pop Off Pop Off' MV", ms: 147000, delta: 5715),
        songUpload('kiiikiii/c', 'Pop off (sped up)',
            provider: 'soundcloud',
            uploader: 'Someone',
            ms: 117000,
            delta: -24000,
            word: 'sped up',
            differs: true),
      ]);
  FutureOr<ResponseBody> Function(RequestOptions) add = (request) =>
      (request.data as Map).containsKey('url')
          ? accepted('job-1')
          : refusal(409, 'NO_SOURCE_FOUND');
  FutureOr<ResponseBody> Function(RequestOptions) jobs =
      (_) => job('job-1', 'downloading');

  FutureOr<ResponseBody> call(RequestOptions request) {
    if (request.path == uploadsPath) return uploads(request);
    if (request.path == addPath) return add(request);
    if (request.path.startsWith('/downloads/')) return jobs(request);
    if (request.path.startsWith('/discover/releases/')) return release();
    return music([popOffRow(), musicSong('Other song', id: uuid(3))]);
  }
}

Finder action(String tooltip, [String title = 'Pop Off Pop Off']) =>
    find.bySemanticsLabel(RegExp('^${RegExp.escape(tooltip)}.*$title'));
Finder get sheet => find.byType(ChooseSource);
Finder get use => find.byKey(const ValueKey('use_source'));
bool ready(WidgetTester tester) =>
    tester.widget<FilledButton>(use).onPressed != null;
Finder row(String title) => find.ancestor(
    of: find.descendant(of: sheet, matching: find.text(title)),
    matching: find.byType(UploadRow));

Future<void> tapAdd(WidgetTester tester) async {
  await tester.tap(find.byTooltip(DiscoverCopy.addToLibrary).first);
  await rest(tester);
}

void main() {
  for (final size in [phone, desktop]) {
    final at = '${size.width.toInt()} wide';

    testWidgets(
        'W1 $at: no match opens Choose source for that song, and '
        'choosing adds it at once', (tester) async {
      final server = Server();
      final bench = await openDiscover(tester, server.call, size: size);
      unawaited(openRelease(tester.element(find.byType(Scaffold).first),
          bench.wire.api, ReleaseByGroup(ReleaseGroupId(whyGroup))));
      await rest(tester);
      await tester.tap(find.byTooltip(DiscoverCopy.addToLibrary).at(2));
      await rest(tester);
      expect(sheet, findsOneWidget);
      expect(bench.asked(addPath).single.data, {'editionMbid': whyEdition});
      Finder inSheet(String text) =>
          find.descendant(of: sheet, matching: find.text(text));
      expect(inSheet('WhyKiiiKiii'), findsOneWidget);
      expect(inSheet(' · Track 3'), findsOneWidget);
      expect(
          tester
              .widget<TextField>(
                  find.byKey(const ValueKey('choose_source_field')))
              .controller!
              .text,
          'KiiiKiii Pop Off Pop Off');
      // Nothing is chosen for the listener.
      expect(ready(tester), isFalse);
      await tester.tap(row("'Pop Off Pop Off' MV"));
      await rest(tester, 100);
      expect(ready(tester), isTrue);
      await tester.tap(use);
      await rest(tester, 300);
      expect(sheet, findsNothing);
      // The song and the upload, and not one word about either.
      expect(bench.asked(addPath).last.data, {
        'url': 'https://www.youtube.com/watch?v=b',
        'editionMbid': whyEdition
      });
      expect(bench.asked(addPath), hasLength(2));
      expect(find.text(DiscoverCopy.adding('Pop Off Pop Off')), findsOneWidget);
      // An accepted download is not a song in the Library yet.
      await rest(tester, 2000);
      expect(find.text(DiscoverCopy.added('Pop Off Pop Off')), findsNothing);
      expect(find.byIcon(Icons.check), findsNothing);
      server.jobs = (_) => job('job-1', 'complete', trackId: 77);
      await rest(tester, 2000);
      expect(find.text(DiscoverCopy.added('Pop Off Pop Off')), findsOneWidget);
      await rest(tester, 5000);
      expect(find.text(DiscoverCopy.added('Pop Off Pop Off')), findsNothing);
      expect(find.byIcon(Icons.check), findsOneWidget);
      await tester.tap(find.text('Play 1 song'));
      await rest(tester, 100);
      expect(bench.playback.calls, ['queue 77']);
      await closeDiscover(tester);
    });

    testWidgets('W2 $at: an unsaved song\'s menu has its four actions in order',
        (tester) async {
      final bench = await openDiscover(tester, Server().call, size: size);
      await searchMusic(tester, 'pop off');
      await tester.tap(find.text('Pop Off Pop Off'));
      await rest(tester);
      final y = [
        for (final label in [
          DiscoverCopy.addToLibrary,
          DiscoverCopy.chooseSource,
          DiscoverCopy.openAlbum,
          DiscoverCopy.openArtist
        ])
          tester.getTopLeft(find.text(label)).dy
      ];
      expect(y, [...y]..sort());
      expect(bench.uploadRequests, isEmpty);
      await tester.tap(find.text(DiscoverCopy.chooseSource));
      await rest(tester);
      expect(sheet, findsOneWidget);
      expect(bench.asked(uploadsPath), hasLength(1));
      expect(bench.asked(addPath), isEmpty);
      await tester.tap(find.byTooltip(DiscoverCopy.close));
      await rest(tester);
      // Closing is a plain no.
      expect(sheet, findsNothing);
      expect(bench.asked(addPath), isEmpty);
      await closeDiscover(tester);
    });

    testWidgets('W3 $at: Open upload leaves the sheet exactly as it was',
        (tester) async {
      final opened = <Uri>[];
      openUploadForTest = (link) async => opened.add(link);
      addTearDown(() => openUploadForTest = null);
      final bench = await openDiscover(tester, Server().call, size: size);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      await tester.tap(row('Pop off (sped up)'));
      await rest(tester, 100);
      final before = bench.wire.requests.length;
      await tester.tap(find.descendant(
          of: row("'Pop Off Pop Off' MV"),
          matching: find.byTooltip(DiscoverCopy.openUpload)));
      await rest(tester);
      expect(opened.single.toString(), 'https://www.youtube.com/watch?v=b');
      expect(
          tester.widget<UploadRow>(row('Pop off (sped up)')).selected, isTrue);
      expect(tester.widget<UploadRow>(row("'Pop Off Pop Off' MV")).selected,
          isFalse);
      expect(bench.wire.requests, hasLength(before));
      await closeDiscover(tester);
    });

    testWidgets('$at: choosing moves nothing, and the warning is never cut',
        (tester) async {
      await loadRealFonts(tester);
      await openDiscover(tester, Server().call, size: size);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      expect(find.text('0:24 shorter'), findsOneWidget);
      expect(find.text('0:05 longer'), findsOneWidget);
      // Within three seconds there is nothing to say.
      expect(find.textContaining('longer'), findsOneWidget);
      expect(find.text(DiscoverCopy.maybeDifferent), findsNothing);
      final semantics = tester.ensureSemantics();
      // Bold alone says nothing to a screen reader.
      expect(
          find.bySemanticsLabel(RegExp(
              'Pop off.*SoundCloud, 1 minute 57 seconds, 24 seconds shorter '
              'than the song, May be a different version')),
          findsOneWidget);
      semantics.dispose();
      Rect place(String title) => tester.getRect(row(title));
      final before = [
        place('Pop off (sped up)'),
        place("'Pop Off Pop Off' MV")
      ];
      await tester.tap(row('Pop off (sped up)'));
      await rest(tester, 100);
      expect(
          [place('Pop off (sped up)'), place("'Pop Off Pop Off' MV")], before);
      final note = tester.renderObject<RenderParagraph>(
          find.text(DiscoverCopy.maybeDifferent));
      expect(note.didExceedMaxLines, isFalse);
      expect(note.size.width, lessThanOrEqualTo(note.constraints.maxWidth));
      expect(note.getMaxIntrinsicWidth(double.infinity),
          lessThanOrEqualTo(note.constraints.maxWidth));
      expect(find.text('Someone'), findsNothing);
      await closeDiscover(tester);
    });
  }

  testWidgets(
      'a match adds with no sheet, and the row sends where it came from',
      (tester) async {
    final server = Server()..add = (_) => accepted('job-1');
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await tapAdd(tester);
    expect(sheet, findsNothing);
    expect(bench.asked(addPath).single.data,
        {'indexRef': '${'a' * 64}.${'b' * 16}'});
    expect(bench.asked(uploadsPath), isEmpty);
    await closeDiscover(tester);
  });

  for (final size in [phone, desktop]) {
    testWidgets(
        '${size.width.toInt()} wide: from an album, uploads are asked for that '
        'edition of the song', (tester) async {
      final bench = await openDiscover(tester, size: size, (request) {
        if (request.path.startsWith('/discover/releases/')) {
          return release(
              id: request.queryParameters['edition'] as String? ?? whyEdition);
        }
        return songUploads([songUpload('a', 'First')], failed: {'soundcloud'});
      });
      unawaited(openRelease(tester.element(find.byType(Scaffold).first),
          bench.wire.api, ReleaseByGroup(ReleaseGroupId(whyGroup))));
      await rest(tester);
      await tester.tap(find.text('Digital · Worldwide · 10 Aug 2026'));
      await rest(tester);
      await tester.tap(find.text('CD · South Korea'));
      await rest(tester);
      await tester.tap(find.text('Pop Off Pop Off'));
      await rest(tester);
      await tester.tap(find.text(DiscoverCopy.chooseSource));
      await rest(tester);
      // The edition on screen, not the one the page opened with.
      expect(bench.asked(uploadsPath).single.queryParameters,
          {'editionMbid': whyCd});
      await tester.tap(find.text(DiscoverCopy.retry));
      await rest(tester);
      expect(bench.asked(uploadsPath).last.queryParameters,
          {'provider': 'soundcloud', 'editionMbid': whyCd});
      await tester.enterText(
          find.byKey(const ValueKey('choose_source_field')), 'pop off live');
      await rest(tester, 2000);
      expect(bench.asked(uploadsPath).last.queryParameters,
          {'q': 'pop off live', 'editionMbid': whyCd});
      await closeDiscover(tester);
    });
  }

  testWidgets('a spinner is a part of its row, not a new kind of row',
      (tester) async {
    final semantics = tester.ensureSemantics();
    final server = Server()..add = (_) => accepted('job-1');
    await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    SemanticsNode song() => tester.getSemantics(
        find.bySemanticsLabel(RegExp('^Pop Off Pop Off, KiiiKiii')).first);
    final before = (song().id, song().role, song().label);
    await tapAdd(tester);
    expect((song().id, song().role, song().label), before);
    expect(find.bySemanticsLabel(DiscoverCopy.addingSpoken('Pop Off Pop Off')),
        findsOneWidget);
    semantics.dispose();
    await closeDiscover(tester);
  });

  testWidgets('a song this account already has is just saved', (tester) async {
    final server = Server()
      ..add = (_) => jsonReply({'recordingMbid': popOff, 'trackId': 9});
    final bench = await openDiscover(tester, server.call);
    await searchMusic(tester, 'pop off');
    await tapAdd(tester);
    expect(bench.wire.requests.where((r) => r.path.startsWith('/downloads/')),
        isEmpty);
    expect(find.byIcon(Icons.check), findsWidgets);
    await tester.tap(find.text('Pop Off Pop Off').first);
    await rest(tester, 100);
    expect(bench.playback.calls, ['play 9 Pop Off Pop Off']);
    // Taking it out of the Library makes it a song to add again.
    DiscoverAdds.of(CatalogApi(bench.wire.api)).removed(9);
    await rest(tester, 5000);
    expect(find.byTooltip(DiscoverCopy.addToLibrary), findsNWidgets(2));
    await closeDiscover(tester);
  });

  group('a late answer never opens the sheet', () {
    for (final (what, leave) in <(String, Future<void> Function(WidgetTester))>[
      (
        'over another page',
        (tester) async {
          await tester.tap(find.byTooltip(DiscoverCopy.more).first);
          await rest(tester);
          await tester.tap(find.text(DiscoverCopy.openArtist));
        }
      ),
      (
        'after another song was touched',
        (tester) async {
          await tester.tap(find.text('Other song'));
          await rest(tester);
          await tester.tap(find.byTooltip(DiscoverCopy.close));
        }
      ),
      (
        'after the search changed',
        (tester) => tester.enterText(
            find.byKey(const ValueKey('search_assist_input')), 'else')
      ),
      (
        'after another tab was opened',
        (tester) => tester.tap(
            find.byKey(const ValueKey('discover_tab_${DiscoverCopy.songs}')))
      ),
    ]) {
      testWidgets(what, (tester) async {
        final held = Completer<ResponseBody>();
        final server = Server()..add = (_) => held.future;
        final bench = await openDiscover(tester, server.call);
        await searchMusic(tester, 'pop off');
        await tapAdd(tester);
        expect(find.byType(CircularProgressIndicator), findsWidgets);
        await leave(tester);
        await rest(tester);
        held.complete(refusal(409, 'NO_SOURCE_FOUND'));
        await rest(tester);
        expect(sheet, findsNothing);
        expect(bench.asked(uploadsPath), isEmpty);
        await closeDiscover(tester);
      });
    }

    testWidgets(
        'the row says what it needs, and its next Add goes straight '
        'there', (tester) async {
      final held = Completer<ResponseBody>();
      final server = Server()..add = (_) => held.future;
      final bench = await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      await tester.tap(find.text('Other song'));
      await rest(tester);
      await tester.tap(find.byTooltip(DiscoverCopy.close));
      held.complete(refusal(503, 'SOURCES_UNAVAILABLE'));
      await rest(tester);
      final status =
          find.textContaining(DiscoverCopy.needsSource, findRichText: true);
      expect(status, findsOneWidget);
      await tapAdd(tester);
      expect(sheet, findsOneWidget);
      expect(bench.asked(addPath), hasLength(1));
      await closeDiscover(tester);
    });
  });

  group('failures', () {
    testWidgets('a lost reply is not sent again by itself', (tester) async {
      final server = Server()
        ..add = (request) => throw DioException.connectionError(
            requestOptions: request, reason: 'fixture');
      final bench = await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      await rest(tester, 10000);
      expect(bench.asked(addPath), hasLength(1));
      expect(sheet, findsNothing);
      expect(find.textContaining(DiscoverCopy.couldNotAdd, findRichText: true),
          findsOneWidget);
      // The Add icon is the retry.
      server.add = (_) => accepted('job-1');
      await tapAdd(tester);
      expect(bench.asked(addPath), hasLength(2));
      await closeDiscover(tester);
    });

    testWidgets('a busy MusicBrainz is not a missing source', (tester) async {
      final server = Server()..add = (_) => refusal(503, 'MUSIC_UNAVAILABLE');
      await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      expect(sheet, findsNothing);
      expect(find.textContaining(DiscoverCopy.couldNotAdd, findRichText: true),
          findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('an upload that will not add keeps the sheet and the choice',
        (tester) async {
      var broken = true;
      final server = Server()
        ..add = (request) => !(request.data as Map).containsKey('url')
            ? refusal(409, 'NO_SOURCE_FOUND')
            : broken
                ? refusal(503, 'DOWNLOAD_UNAVAILABLE')
                : accepted('job-1');
      await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      await tester.tap(row("'Pop Off Pop Off' MV"));
      await tester.pump();
      await tester.tap(use);
      await rest(tester);
      expect(sheet, findsOneWidget);
      expect(tester.widget<UploadRow>(row("'Pop Off Pop Off' MV")).note,
          DiscoverCopy.couldNotAdd);
      expect(ready(tester), isTrue);
      broken = false;
      await tester.tap(use);
      await rest(tester);
      expect(sheet, findsNothing);
      await closeDiscover(tester);
    });

    testWidgets(
        'an upload saved as another song says which, and another can '
        'be chosen', (tester) async {
      await loadRealFonts(tester);
      final server = Server()
        ..add = (request) => switch ((request.data as Map)['url']) {
              null => refusal(409, 'NO_SOURCE_FOUND'),
              'https://www.youtube.com/watch?v=b' => jsonReply({
                  'code': 'UPLOAD_ALREADY_USED',
                  'message': 'fixture',
                  'usedBy': {'recordingMbid': uuid(3), 'title': 'Other song'}
                }, 409),
              _ => accepted('job-1'),
            };
      final bench = await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      await tester.tap(row("'Pop Off Pop Off' MV"));
      await tester.pump();
      await tester.tap(use);
      await rest(tester);
      expect(sheet, findsOneWidget);
      expect(tester.widget<UploadRow>(row("'Pop Off Pop Off' MV")).note,
          'Already saved as Other song');
      expect(find.text(DiscoverCopy.couldNotAdd), findsNothing);
      await tester.tap(row('Pop off (sped up)'));
      await tester.pump();
      await tester.tap(use);
      await rest(tester);
      expect(sheet, findsNothing);
      expect(bench.asked(addPath), hasLength(3));
      await closeDiscover(tester);
    });

    testWidgets('a match saved as another song is not a missing source',
        (tester) async {
      final server = Server()
        ..add = (_) => jsonReply({
              'code': 'UPLOAD_ALREADY_USED',
              'usedBy': {'recordingMbid': uuid(3), 'title': 'Other song'}
            }, 409);
      await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      expect(sheet, findsNothing);
      expect(find.textContaining(DiscoverCopy.couldNotAdd, findRichText: true),
          findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('one failed provider is named, and its retry goes last',
        (tester) async {
      var down = true;
      final server = Server()
        ..uploads = (request) {
          if (request.queryParameters['provider'] == 'soundcloud') {
            return songUploads(
                [songUpload('x/y', 'From the cloud', provider: 'soundcloud')],
                asked: ['soundcloud']);
          }
          return songUploads([songUpload('a', 'Pop Off Pop Off MV')],
              failed: down ? {'soundcloud'} : {});
        };
      final bench = await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      final message =
          find.text(DiscoverCopy.providerFailed(UploadProvider.soundcloud));
      expect(message, findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      await tester.tap(row('Pop Off Pop Off MV'));
      await tester.pump();
      final before = tester.getRect(row('Pop Off Pop Off MV'));
      down = false;
      await tester.tap(find.text(DiscoverCopy.retry));
      await rest(tester);
      expect(bench.asked(uploadsPath).last.queryParameters['provider'],
          'soundcloud');
      expect(message, findsNothing);
      expect(tester.getRect(row('Pop Off Pop Off MV')), before);
      expect(
          tester.widget<UploadRow>(row('Pop Off Pop Off MV')).selected, isTrue);
      expect(
          tester.getTopLeft(row('From the cloud')).dy, greaterThan(before.top));
      await closeDiscover(tester);
    });

    testWidgets('an outage and an empty answer read differently',
        (tester) async {
      final server = Server()
        ..uploads = (_) => songUploads([], failed: {'youtube', 'soundcloud'});
      await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      expect(find.text(DiscoverCopy.bothFailed), findsOneWidget);
      expect(find.text(DiscoverCopy.noUploads), findsNothing);
      expect(find.text(DiscoverCopy.pasteLink), findsOneWidget);
      server.uploads = (_) => songUploads([]);
      await tester.tap(find.text(DiscoverCopy.retry));
      await rest(tester);
      expect(find.text(DiscoverCopy.noUploads), findsOneWidget);
      expect(find.text(DiscoverCopy.bothFailed), findsNothing);
      await tester.tap(find.byKey(const ValueKey('discover_tab_YouTube')));
      await rest(tester, 100);
      expect(find.text('No YouTube uploads found'), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets(
        'a download that fails later stays that song, with both ways on',
        (tester) async {
      final server = Server()..add = (_) => accepted('job-1');
      final bench = await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      server.jobs = (_) => job('job-1', 'failed');
      await rest(tester, 2000);
      expect(sheet, findsNothing);
      expect(find.text(DiscoverCopy.couldNotAddSong('Pop Off Pop Off')),
          findsOneWidget);
      bench.router.go('/queue/imports');
      await rest(tester);
      expect(find.text('Pop Off Pop Off'), findsOneWidget);
      expect(find.text('KiiiKiii · WhyKiiiKiii'), findsOneWidget);
      await tester.tap(find.byTooltip(DiscoverCopy.chooseSource));
      await rest(tester);
      expect(sheet, findsOneWidget);
      await tester.tap(find.byTooltip(DiscoverCopy.close));
      await rest(tester);
      server.jobs = (_) => job('job-1', 'complete', trackId: 5);
      await tester.tap(find.byTooltip(DiscoverCopy.retry));
      await rest(tester, 2000);
      expect(bench.asked(addPath), hasLength(2));
      expect(find.text('Pop Off Pop Off'), findsNothing);
      await closeDiscover(tester);
    });
  });

  group('another pick while one is downloading', () {
    late Server server;
    late DiscoverBench bench;
    final strip = find.text(DiscoverCopy.adding('Pop Off Pop Off'));

    /// The first upload is downloading as job-a, and the sheet is open again.
    Future<void> start(WidgetTester tester) async {
      server = Server()..add = (_) => accepted('job-a');
      server.jobs = (request) => job('job-a', 'downloading');
      bench = await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      expect(strip, findsOneWidget);
      await tester.tap(find.text('Pop Off Pop Off').first);
      await rest(tester);
      // It is being added already.
      expect(find.text(DiscoverCopy.addToLibrary), findsNothing);
      await tester.tap(find.text(DiscoverCopy.chooseSource));
      await rest(tester);
      await tester.tap(row("'Pop Off Pop Off' MV"));
      await tester.pump();
    }

    testWidgets('only the newest one is followed', (tester) async {
      await start(tester);
      server
        ..add = ((_) => accepted('job-b'))
        // What the server says of a download that was replaced.
        ..jobs = (request) => request.path.endsWith('job-a')
            ? job('job-a', 'failed')
            : job('job-b', 'downloading');
      await tester.tap(use);
      await rest(tester);
      expect(sheet, findsNothing);
      final before = bench.asked('/downloads/job-a').length;
      await rest(tester, 5000);
      expect(bench.asked('/downloads/job-a'), hasLength(before));
      expect(bench.asked('/downloads/job-b'), isNotEmpty);
      expect(strip, findsOneWidget);
      expect(find.textContaining(DiscoverCopy.couldNotAdd, findRichText: true),
          findsNothing);
      server.jobs = (_) => job('job-b', 'complete', trackId: 12);
      await rest(tester, 2000);
      expect(find.text(DiscoverCopy.added('Pop Off Pop Off')), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('an answer about the older one that arrives late is dropped',
        (tester) async {
      await start(tester);
      final held = Completer<ResponseBody>();
      server
        ..add = ((_) => accepted('job-b'))
        ..jobs = (request) {
          if (request.path.endsWith('job-a')) return held.future;
          return job('job-b', 'downloading');
        };
      await rest(tester, 2000);
      await tester.tap(use);
      await rest(tester);
      held.complete(job('job-a', 'failed'));
      await rest(tester, 3000);
      expect(strip, findsOneWidget);
      expect(find.textContaining(DiscoverCopy.couldNotAdd, findRichText: true),
          findsNothing);
      expect(bench.asked('/downloads/job-b'), isNotEmpty);
      await closeDiscover(tester);
    });

    testWidgets('a refused pick leaves the older one going', (tester) async {
      await start(tester);
      server
        ..add = ((_) => refusal(400, 'PROTECTED_LINK'))
        ..jobs = (_) => job('job-a', 'complete', trackId: 11);
      await tester.tap(use);
      await rest(tester, 300);
      expect(sheet, findsOneWidget);
      expect(tester.widget<UploadRow>(row("'Pop Off Pop Off' MV")).note,
          DiscoverCopy.couldNotAdd);
      await tester.tap(find.byTooltip(DiscoverCopy.close));
      await rest(tester, 2500);
      expect(find.text(DiscoverCopy.added('Pop Off Pop Off')), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('a lost reply keeps the newest pick as the one to retry',
        (tester) async {
      await start(tester);
      server.add = (request) => throw DioException.connectionError(
          requestOptions: request, reason: 'fixture');
      await tester.tap(use);
      await rest(tester);
      await tester.tap(find.byTooltip(DiscoverCopy.close));
      await rest(tester);
      final before = bench.asked('/downloads/job-a').length;
      await rest(tester, 5000);
      expect(bench.asked('/downloads/job-a'), hasLength(before));
      bench.router.go('/queue/imports');
      await rest(tester);
      server.add = (_) => accepted('job-b');
      await tester.tap(find.byTooltip(DiscoverCopy.retry));
      await rest(tester);
      expect((bench.asked(addPath).last.data as Map)['url'],
          'https://www.youtube.com/watch?v=b');
      await closeDiscover(tester);
    });
  });

  group('links', () {
    Future<DiscoverBench> paste(WidgetTester tester, Server server,
        {String link = 'https://youtu.be/abc'}) async {
      final bench = await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      await tester.scrollUntilVisible(find.text(DiscoverCopy.pasteLink), 100,
          scrollable: find
              .descendant(of: sheet, matching: find.byType(Scrollable))
              .last);
      await tester.tap(find.text(DiscoverCopy.pasteLink));
      await rest(tester, 200);
      final field = find.byKey(const ValueKey('choose_source_field'));
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
      expect(find.text(DiscoverCopy.linkOnly), findsOneWidget);
      await tester.enterText(field, link);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await rest(tester);
      expect(bench.asked(uploadsPath).last.queryParameters['q'], link);
      return bench;
    }

    testWidgets('a good one is already chosen, even with no length',
        (tester) async {
      final server = Server();
      final all = server.uploads;
      server.uploads = (request) => request.queryParameters['q'] == null
          ? all(request)
          : songUploads([songUpload('abc', 'The one', ms: null)],
              asked: ['youtube']);
      await paste(tester, server);
      expect(find.text(DiscoverCopy.lengthUnknown), findsOneWidget);
      expect(ready(tester), isTrue);
      await closeDiscover(tester);
    });

    for (final (what, reply, words) in [
      (
        'unsupported',
        () => refusal(400, 'UNSUPPORTED_LINK'),
        DiscoverCopy.linkUnsupported
      ),
      (
        'protected',
        () => refusal(400, 'PROTECTED_LINK'),
        DiscoverCopy.linkProtected
      ),
      (
        'empty',
        () => songUploads([], asked: ['youtube']),
        DiscoverCopy.linkEmpty
      ),
      (
        'unchecked',
        () => songUploads([], asked: ['youtube'], failed: {'youtube'}),
        DiscoverCopy.linkFailed
      ),
    ]) {
      testWidgets('$what has its own words', (tester) async {
        final server = Server();
        final all = server.uploads;
        server.uploads = (request) =>
            request.queryParameters['q'] == null ? all(request) : reply();
        await paste(tester, server);
        expect(find.text(words), findsOneWidget);
        expect(find.text(DiscoverCopy.noUploads), findsNothing);
        expect(ready(tester), isFalse);
        await closeDiscover(tester);
      });
    }
  });

  testWidgets('new words wait for a pause before they leave SoundQ',
      (tester) async {
    final bench = await openDiscover(tester, Server().call);
    await searchMusic(tester, 'pop off');
    await tapAdd(tester);
    final field = find.byKey(const ValueKey('choose_source_field'));
    await tester.tap(row("'Pop Off Pop Off' MV"));
    await tester.enterText(field, 'pop off live');
    await rest(tester, 400);
    expect(bench.asked(uploadsPath), hasLength(1));
    // What was chosen is no longer on screen.
    expect(ready(tester), isFalse);
    await rest(tester, 1000);
    expect(bench.asked(uploadsPath).last.queryParameters['q'], 'pop off live');
    expect(bench.asked(uploadsPath), hasLength(2));
    await closeDiscover(tester);
  });

  testWidgets('a hidden upload is never the one that is added', (tester) async {
    await openDiscover(tester, Server().call);
    await searchMusic(tester, 'pop off');
    await tapAdd(tester);
    await tester.tap(row("'Pop Off Pop Off' MV"));
    await tester.pump();
    expect(ready(tester), isTrue);
    await tester.tap(find.byKey(const ValueKey('discover_tab_SoundCloud')));
    await rest(tester, 100);
    expect(row("'Pop Off Pop Off' MV"), findsNothing);
    expect(ready(tester), isFalse);
    await closeDiscover(tester);
  });

  for (final size in [phone, desktop]) {
    testWidgets(
        'another account closes the sheet and finishes nothing '
        '${size.width}', (tester) async {
      final bench = await openDiscover(tester, Server().call, size: size);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      expect(sheet, findsOneWidget);
      bench.wire.storage.beginAuthIntent();
      await rest(tester);
      expect(sheet, findsNothing);
      expect(find.text('Pop Off Pop Off'), findsNothing);
      expect(bench.asked(addPath), hasLength(1));
      await closeDiscover(tester);
    });

    testWidgets(
        'opening Discover again keeps the sheet that is open on it '
        '${size.width}', (tester) async {
      final bench = await openDiscover(tester, Server().call, size: size);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      // The sidebar stays in reach beside the panel.
      bench.router.go('/search');
      await rest(tester);
      expect(bench.address, '/search?q=pop+off');
      expect(sheet, findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets(
        'leaving the page by its address closes the sheet '
        '${size.width}', (tester) async {
      final bench = await openDiscover(tester, Server().call, size: size);
      await searchMusic(tester, 'pop off');
      await tapAdd(tester);
      bench.router.go('/queue/imports');
      await rest(tester);
      expect(sheet, findsNothing);
      await closeDiscover(tester);
    });
  }

  testWidgets(
      'keyboard: arrows choose, Escape closes, focus goes back to the '
      'song', (tester) async {
    await openDiscover(tester, Server().call, size: desktop);
    await searchMusic(tester, 'pop off');
    await tapAdd(tester);
    for (var i = 0; i < 20; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      // Focus stays inside the panel.
      expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<ChooseSource>(),
          isNotNull);
      if (FocusManager.instance.primaryFocus?.debugLabel ==
          'Choose source, upload') {
        break;
      }
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(tester.widget<UploadRow>(row('Pop Off Pop Off')).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await rest(tester, 100);
    expect(
        tester.widget<UploadRow>(row("'Pop Off Pop Off' MV")).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await rest(tester);
    expect(sheet, findsNothing);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Discover song');
    await closeDiscover(tester);
  });

  testWidgets('360 wide at 150% text overflows nowhere and keeps every word',
      (tester) async {
    await loadRealFonts(tester);
    await openDiscover(tester, Server().call, textScale: 1.5);
    await searchMusic(tester, 'pop off');
    await tapAdd(tester);
    await tester.scrollUntilVisible(row('Pop off (sped up)'), 80,
        scrollable:
            find.descendant(of: sheet, matching: find.byType(Scrollable)).last);
    await tester.tap(row('Pop off (sped up)'));
    await rest(tester, 200);
    expect(tester.takeException(), isNull);
    expect(find.text(DiscoverCopy.maybeDifferent), findsOneWidget);
    await closeDiscover(tester);
  });

  test('a song added by choice opens the edition it came from', () {
    final track = Track.fromLibraryJson(const {
      'id': 77,
      'title': 'Pop Off Pop Off',
      'artist': 'KiiiKiii',
      'album': 'WhyKiiiKiii',
      'release_mbid': whyEdition,
      'release_group_mbid': whyGroup,
      'recording_mbid': popOff,
      'disc_number': 1,
      'track_number': 3,
      'something_new': {'a': 1},
    });
    expect(track.title, 'Pop Off Pop Off');
    expect(track.mbReleaseId, whyEdition);
    expect(track.mbVerified, isFalse);
  });
}
