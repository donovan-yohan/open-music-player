import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/core/audio/playback_source_resolver.dart'
    show NewCopy;
import 'package:open_music_player/core/auth/auth_state.dart';
import 'package:open_music_player/features/discovery/choose_source.dart';
import 'package:open_music_player/features/discovery/discover_adds.dart';
import 'package:open_music_player/features/discovery/discover_copy.dart';
import 'package:open_music_player/features/discovery/discover_rows.dart';
import 'package:open_music_player/features/discovery/discover_widgets.dart';
import 'package:open_music_player/features/discovery/recording_imports.dart';
import 'package:open_music_player/features/discovery/saved_copies_host.dart';
import 'package:open_music_player/features/discovery/upload_row.dart';

import 'support/catalog_fixture.dart' show CatalogWire, jsonReply;
import 'support/discover_fixture.dart';

const title = 'Pop Off Pop Off';
const addPath = '/catalog/recordings/$popOff/add';
const cover = 'https://coverartarchive.org/release/$whyEdition/front-250';
const a = 'https://www.youtube.com/watch?v=a';

Map<String, dynamic> download(String id, String status,
        {String mbid = popOff,
        String name = title,
        String? chosen = 'automatic',
        bool named = true,
        bool full = true,
        String at = '2027-01-02T10:00:00Z',
        int? trackId}) =>
    {
      'job_id': id,
      'status': status,
      'progress': 40,
      'url': a,
      'source_type': 'youtube',
      if (trackId != null) 'track_id': trackId,
      'created_at': at,
      if (named)
        'recording': {
          'mbid': mbid,
          'title': name,
          if (full) ...{
            'artist': 'KiiiKiii',
            'album': 'WhyKiiiKiii',
            'editionMbid': whyEdition,
            'coverArtUrl': cover,
            'durationMs': 141285,
            'chosen': chosen,
          }
        }
    };

/// A server that went on adding while the page was away.
class Server {
  List<Map<String, dynamic>> downloads = [];
  int? saved;
  int listFailures = 0;
  FutureOr<ResponseBody> Function(Map body) add = (_) => accepted('job-2');

  FutureOr<ResponseBody> call(RequestOptions request) {
    final path = request.path;
    if (path == '/downloads') {
      if (listFailures > 0) {
        listFailures--;
        return refusal(502, 'BAD_GATEWAY');
      }
      return jsonReply({'jobs': downloads});
    }
    if (path.startsWith('/downloads/')) {
      return jsonReply(
          downloads.firstWhere((job) => job['job_id'] == path.split('/').last));
    }
    if (path == '/library') {
      return jsonReply({
        'total': saved == null ? 0 : 1,
        'tracks': [
          if (saved != null)
            {'id': saved, 'duration_ms': 141000, 'recording_mbid': popOff}
        ]
      });
    }
    if (path == addPath) return add(request.data as Map);
    if (path.endsWith('/uploads')) {
      return songUploads([songUpload('b', 'Another upload')]);
    }
    return music([popOffRow(trackId: saved)]);
  }
}

Future<void> openImports(WidgetTester tester, DiscoverBench bench) async {
  bench.router.go('/queue/imports');
  await rest(tester);
}

Finder get row => find.byType(DiscoverRow);
Finder inRow(Finder what) => find.descendant(of: row, matching: what);

void main() {
  for (final size in [phone, desktop]) {
    final at = '${size.width.toInt()} wide';

    testWidgets('$at: a running add is still there after a refresh',
        (tester) async {
      final server = Server()..downloads = [download('job-1', 'downloading')];
      final bench = await openDiscover(tester, server.call, size: size);
      await openImports(tester, bench);
      expect(find.text('No imports pending'), findsNothing);
      expect(inRow(find.text(title)), findsOneWidget);
      expect(inRow(find.text('KiiiKiii · WhyKiiiKiii')), findsOneWidget);
      expect(
          tester
              .widget<DiscoverCover>(inRow(find.byType(DiscoverCover)))
              .urls
              .first,
          cover);
      expect(inRow(find.byType(CircularProgressIndicator)), findsOneWidget);
      // And on the song, wherever it is listed.
      bench.router.go('/search');
      await rest(tester);
      await searchMusic(tester, 'pop off');
      expect(
          find.descendant(
              of: find.byType(SongRow),
              matching: find.byType(CircularProgressIndicator)),
          findsOneWidget);
      server.downloads = [download('job-1', 'complete', trackId: 41)];
      await rest(tester, 6000);
      expect(find.byTooltip(DiscoverCopy.addToLibrary), findsNothing);
      await tester.tap(find.text(title).first);
      await rest(tester, 100);
      expect(bench.playback.calls.last, 'play 41 $title');
      // Nothing was added again.
      expect(bench.asked(addPath), isEmpty);
      await closeDiscover(tester);
    });

    testWidgets('$at: a failed add keeps its song and both ways on',
        (tester) async {
      final server = Server()..downloads = [download('job-1', 'failed')];
      final bench = await openDiscover(tester, server.call, size: size);
      await searchMusic(tester, 'pop off');
      expect(find.textContaining(DiscoverCopy.couldNotAdd, findRichText: true),
          findsOneWidget);
      await openImports(tester, bench);
      expect(inRow(find.text(title)), findsOneWidget);
      await tester.tap(find.byTooltip(DiscoverCopy.chooseSource));
      await rest(tester);
      expect(find.byType(ChooseSource), findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(ChooseSource),
              matching: find.text('Another upload')),
          findsOneWidget);
      await tester.tap(find.byTooltip(DiscoverCopy.close));
      await rest(tester);
      server.downloads
          .add(download('job-2', 'downloading', at: '2027-01-02T11:00:00Z'));
      await tester.tap(find.byTooltip(DiscoverCopy.retry));
      await rest(tester);
      // The same add: the server matched it then, and does so again.
      expect(bench.asked(addPath).single.data, {'editionMbid': whyEdition});
      expect(inRow(find.byType(CircularProgressIndicator)), findsOneWidget);
      await closeDiscover(tester);
    });
  }

  testWidgets('only the newest download of a song counts', (tester) async {
    final server = Server()
      ..downloads = [
        download('new', 'complete', at: '2027-01-02T12:00:00Z', trackId: 41),
        download('old', 'failed', at: '2027-01-02T10:00:00Z'),
        download('tie-failed', 'failed', mbid: uuid(3), name: 'Other song'),
        download('tie', 'queued', mbid: uuid(3), name: 'Other song'),
      ];
    final bench = await openDiscover(tester, server.call);
    await openImports(tester, bench);
    expect(find.text(title), findsNothing);
    expect(inRow(find.text('Other song')), findsOneWidget);
    expect(inRow(find.byType(CircularProgressIndicator)), findsOneWidget);
    await closeDiscover(tester);
  });

  testWidgets('a download without a song changes nothing', (tester) async {
    final server = Server()
      ..downloads = [
        download('link', 'downloading', named: false),
        {'job_id': 'odd', 'recording': 7},
      ];
    final bench = await openDiscover(tester, server.call);
    await openImports(tester, bench);
    expect(find.byType(RecordingImports), findsNothing);
    expect(find.text('No imports pending'), findsOneWidget);
    await closeDiscover(tester);
  });

  testWidgets('a title is enough', (tester) async {
    final server = Server()
      ..downloads = [download('job-1', 'failed', full: false)];
    final bench = await openDiscover(tester, server.call);
    await openImports(tester, bench);
    expect(inRow(find.text(title)), findsOneWidget);
    await tester.tap(find.byTooltip(DiscoverCopy.retry));
    await rest(tester);
    expect(bench.asked(addPath).single.data, <String, dynamic>{});
    await closeDiscover(tester);
  });

  testWidgets('a replacement is still one, and the player moves on with it',
      (tester) async {
    final server = Server()
      ..saved = 9
      ..downloads = [download('job-1', 'downloading', chosen: 'listener')];
    final bench = await openDiscover(tester, server.call);
    server.downloads = [download('job-1', 'complete', trackId: 88)];
    await rest(tester, 2500);
    expect(bench.playback.calls, ['replace 9 with 88 $title']);
    expect(find.text('Replaced $title'), findsOneWidget);
    await closeDiscover(tester);
  });

  testWidgets('a failed replacement says what happened, and Retry repeats it',
      (tester) async {
    final server = Server()
      ..saved = 9
      ..downloads = [download('job-1', 'failed', chosen: 'listener')];
    final bench = await openDiscover(tester, server.call);
    await openImports(tester, bench);
    expect(
        find.textContaining('Couldn’t replace $title. Your copy is still here.',
            findRichText: true),
        findsOneWidget);
    await tester.tap(find.byTooltip(DiscoverCopy.retry));
    await rest(tester);
    expect(bench.asked(addPath).single.data,
        {'url': a, 'editionMbid': whyEdition});
    await closeDiscover(tester);
  });

  testWidgets('a failed match for a song that is saved now is over',
      (tester) async {
    final server = Server()
      ..saved = 9
      ..downloads = [download('job-1', 'failed')];
    final bench = await openDiscover(tester, server.call);
    await openImports(tester, bench);
    expect(find.text('No imports pending'), findsOneWidget);
    await closeDiscover(tester);
  });

  testWidgets('a list that cannot be read is asked for again, not for ever',
      (tester) async {
    final server = Server()
      ..listFailures = 1
      ..downloads = [download('job-1', 'downloading')];
    final bench = await openDiscover(tester, server.call);
    await openImports(tester, bench);
    await rest(tester, 4000);
    expect(inRow(find.text(title)), findsOneWidget);
    await closeDiscover(tester);

    final down = Server()..listFailures = 1000;
    final other = await openDiscover(tester, down.call);
    await rest(tester, 120000);
    expect(other.asked('/downloads'), hasLength(5));
    await closeDiscover(tester);
  });

  group('a reply that never came', () {
    Future<DiscoverBench> lose(WidgetTester tester, Server server,
        {void Function()? meanwhile}) async {
      server.add = (_) {
        meanwhile?.call();
        throw DioException.connectionError(
            requestOptions: RequestOptions(path: addPath), reason: 'fixture');
      };
      final bench = await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tester.tap(find.byTooltip(DiscoverCopy.addToLibrary));
      await rest(tester);
      return bench;
    }

    final failed =
        find.textContaining(DiscoverCopy.couldNotAdd, findRichText: true);

    testWidgets('is looked for, and a download found goes on', (tester) async {
      final server = Server();
      final bench = await lose(tester, server,
          meanwhile: () =>
              server.downloads = [download('job-1', 'downloading')]);
      expect(failed, findsNothing);
      expect(find.text(DiscoverCopy.adding(title)), findsOneWidget);
      server.downloads = [download('job-1', 'complete', trackId: 41)];
      await rest(tester, 2500);
      expect(find.text(DiscoverCopy.added(title)), findsOneWidget);
      expect(bench.asked(addPath), hasLength(1));
      await closeDiscover(tester);
    });

    testWidgets('is not taken for an earlier download of that song',
        (tester) async {
      final server = Server()
        ..downloads = [download('job-0', 'complete', trackId: 41)];
      await lose(tester, server);
      expect(failed, findsOneWidget);
      expect(find.byIcon(Icons.check), findsNothing);
      await closeDiscover(tester);
    });

    testWidgets('closes the sheet only once it is found', (tester) async {
      final server = Server()..add = (_) => refusal(409, 'NO_SOURCE_FOUND');
      await openDiscover(tester, server.call);
      await searchMusic(tester, 'pop off');
      await tester.tap(find.byTooltip(DiscoverCopy.addToLibrary));
      await rest(tester);
      server.add = (_) {
        server.downloads = [
          download('job-1', 'downloading', chosen: 'listener')
        ];
        throw DioException.connectionError(
            requestOptions: RequestOptions(path: addPath), reason: 'fixture');
      };
      await tester.tap(find.byType(UploadRow));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('use_source')));
      await rest(tester);
      expect(find.byType(ChooseSource), findsNothing);
      expect(find.text(DiscoverCopy.adding(title)), findsOneWidget);
      await closeDiscover(tester);
    });
  });

  testWidgets('another account does not see them', (tester) async {
    final server = Server()..downloads = [download('job-1', 'downloading')];
    final bench = await openDiscover(tester, server.call);
    final before = DiscoverAdds.of(CatalogApi(bench.wire.api));
    expect(before.imports, hasLength(1));
    server.downloads = [];
    await bench.wire.storage
        .saveTokens(accessToken: 'new', refreshToken: 'fixture');
    await rest(tester, 3000);
    expect(before.imports, isEmpty);
    expect(DiscoverAdds.of(CatalogApi(bench.wire.api)).imports, isEmpty);
    await closeDiscover(tester);
  });

  testWidgets('nothing is asked until somebody is signed in', (tester) async {
    final server = Server();
    final wire = CatalogWire((request) => server.call(request));
    final auth = _Auth();
    addTearDown(auth.dispose);
    Iterable<RequestOptions> asked() =>
        wire.requests.where((request) => request.path == '/downloads');
    await tester.pumpWidget(MaterialApp(
        home: SavedCopiesHost(
            client: wire.api,
            auth: auth,
            playback: RecordedPlayback(),
            child: const SizedBox())));
    await rest(tester, 5000);
    expect(asked(), isEmpty);
    auth.signIn(true);
    await rest(tester);
    expect(asked(), hasLength(1));
    auth.signIn(false);
    await wire.storage.saveTokens(accessToken: 'new', refreshToken: 'fixture');
    await rest(tester, 5000);
    expect(asked(), hasLength(1));
    await closeDiscover(tester);
  });

  group('copies that were replaced while the app was closed', () {
    Map<String, dynamic> done(String id, int track, String at,
            {String mbid = popOff, String? finished, bool named = true}) =>
        {
          ...download(id, 'complete',
              mbid: mbid,
              chosen: 'listener',
              named: named,
              at: '2027-01-02T$at:00Z',
              trackId: track),
          if (finished != null) 'completed_at': '2027-01-02T$finished:00Z',
        };
    Future<(Map<int, NewCopy>, CatalogWire)> ask(
        WidgetTester tester, List<Map<String, dynamic>> jobs, Set<int> gone,
        {int? saved}) async {
      final server = Server()
        ..downloads = jobs
        ..saved = saved;
      final wire = CatalogWire((request) => server.call(request));
      Map<int, NewCopy>? found;
      unawaited(DiscoverAdds.of(CatalogApi(wire.api))
          .copiesFor(gone)
          .then((copies) => found = copies));
      await rest(tester);
      return (found!, wire);
    }

    testWidgets('the one finished last is the copy, as long as its own file is',
        (tester) async {
      // Started first, finished last. The list has no order.
      final (found, _) = await ask(
          tester,
          [
            done('b', 88, '09:00', finished: '12:00'),
            done('a', 9, '10:00', finished: '11:00'),
            done('c', 7, '08:00', finished: '08:30'),
          ],
          {9, 7},
          saved: 88);
      expect(found, {
        9: (trackId: 88, durationMs: 141000),
        7: (trackId: 88, durationMs: 141000)
      });
    });

    testWidgets('the one created last, where both finished at once',
        (tester) async {
      final (found, _) = await ask(tester, [
        done('b', 88, '10:00', finished: '12:00'),
        done('a', 9, '09:00', finished: '12:00'),
      ], {
        9
      });
      // The Library did not say, so the catalog has to.
      expect(found, {9: (trackId: 88, durationMs: 141285)});
    });

    testWidgets('only the ones asked for, and never the newest itself',
        (tester) async {
      final jobs = [
        done('a', 9, '09:00', finished: '09:30'),
        done('b', 88, '10:00', finished: '10:30'),
        {...done('d', 99, '11:00'), 'status': 'failed'},
      ];
      expect((await ask(tester, jobs, {5})).$1, isEmpty);
      expect((await ask(tester, jobs, {88})).$1, isEmpty);
      expect((await ask(tester, jobs, {9})).$1.keys, [9]);
    });

    testWidgets('one upload that was two songs says nothing', (tester) async {
      final (found, _) = await ask(tester, [
        done('a', 9, '09:00', finished: '09:30'),
        done('b', 88, '10:00', finished: '10:30'),
        done('c', 9, '11:00', finished: '11:30', mbid: uuid(3)),
      ], {
        9
      });
      expect(found, isEmpty);
    });

    testWidgets('jobs without a song say nothing', (tester) async {
      final (found, _) = await ask(tester, [
        done('a', 9, '09:00', finished: '09:30', named: false),
        done('b', 88, '10:00', finished: '10:30', named: false),
      ], {
        9
      });
      expect(found, isEmpty);
    });

    testWidgets('they are in the list that is read anyway', (tester) async {
      final server = Server()
        ..downloads = [
          done('a', 9, '09:00', finished: '09:30'),
          done('b', 88, '10:00', finished: '10:30'),
        ];
      final bench = await openDiscover(tester, server.call);
      final adds = DiscoverAdds.of(CatalogApi(bench.wire.api));
      Map<int, NewCopy>? found;
      unawaited(adds.copiesFor({9}).then((copies) => found = copies));
      await rest(tester);
      expect(found!.keys, [9]);
      expect(bench.asked('/downloads'), hasLength(1));
      await closeDiscover(tester);
    });
  });
}

class _Auth extends ChangeNotifier implements AuthState {
  @override
  bool isAuthenticated = false;
  @override
  bool get isLoading => false;
  void signIn(bool value) {
    isAuthenticated = value;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
