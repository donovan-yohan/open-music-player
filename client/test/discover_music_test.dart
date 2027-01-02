import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/features/discovery/discover_copy.dart';
import 'package:open_music_player/features/discovery/discover_navigation.dart';
import 'package:open_music_player/features/discovery/discover_rows.dart';

import 'support/catalog_fixture.dart' show askAi, jsonReply, oldCatalogRoute;
import 'support/discover_fixture.dart';
import 'support/podcast_fixture.dart';

/// Rows from the top of the screen down, by title.
List<String> titles(WidgetTester tester, Iterable<String> wanted) {
  final seen = [
    for (final title in wanted)
      if (find.text(title).evaluate().isNotEmpty)
        (title, tester.getTopLeft(find.text(title).first).dy)
  ]..sort((a, b) => a.$2.compareTo(b.$2));
  return [for (final (title, _) in seen) title];
}

Finder tab(String label) => find.byKey(ValueKey('discover_tab_$label'));

Future<void> openTab(WidgetTester tester, String label) async {
  await tester.ensureVisible(tab(label));
  await tester.pump();
  await tester.tap(tab(label));
  await rest(tester);
}

Finder more() => find.descendant(
    of: find.byType(MusicRow), matching: find.byTooltip(DiscoverCopy.more));

void main() {
  for (final size in [phone, desktop]) {
    final at = '${size.width.toInt()} wide';

    testWidgets('W1 $at: KiiiKiii opens as an artist, then six ordered tracks',
        (tester) async {
      final bench = await openDiscover(tester, size: size, (request) {
        if (request.path == '/discover/releases/$whyGroup') return release();
        final query = request.queryParameters;
        if (query['artistMbid'] != null) {
          expect(query['artistMbid'], kiiikiii);
          return query['kind'] == 'album'
              ? music(
                  [musicAlbum('WhyKiiiKiii', id: whyGroup, date: '2026-08-10')])
              : music([popOffRow()]);
        }
        return music([
          musicArtist('KiiiKiii',
              id: kiiikiii, about: 'South Korean girl group'),
          popOffRow()
        ]);
      });
      await searchMusic(tester, 'KiiiKiii');
      await tester.tap(find.textContaining('South Korean girl group'));
      await rest(tester);
      // The header carries what the row knew.
      expect(find.text('South Korean girl group'), findsOneWidget);
      expect(find.text(DiscoverCopy.releases), findsOneWidget);
      await tester.tap(find.text('WhyKiiiKiii').first);
      await rest(tester);
      expect(bench.place, '/search/release/$whyGroup');
      expect(titles(tester, [for (final track in whyTracks) track.$2]),
          [for (final track in whyTracks) track.$2]);
      expect(find.text('EP · 10 Aug 2026'), findsOneWidget);
      expect(find.text('6 songs · 15:37'), findsOneWidget);
      expect(find.text('Digital · Worldwide · 10 Aug 2026'), findsOneWidget);
      // Nothing is saved, so nothing can play.
      expect(find.text(DiscoverCopy.play), findsNothing);
      // No page here ever passes a release group off as an edition.
      expect(bench.wire.requests.where((r) => r.path.startsWith('/albums/')),
          isEmpty);
      await closeDiscover(tester);
    });

    testWidgets('W2 $at: an unsaved song opens its menu and nothing else',
        (tester) async {
      final bench = await openDiscover(tester, size: size, (request) {
        if (request.path.startsWith('/discover/releases')) return release();
        return music([popOffRow()]);
      });
      await searchMusic(tester, 'pop off');
      final before = bench.wire.requests.length;
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      await tester.tap(find.text('Pop Off Pop Off'));
      await rest(tester);
      expect(find.text(DiscoverCopy.openAlbum), findsOneWidget);
      expect(find.text(DiscoverCopy.openArtist), findsOneWidget);
      expect(find.textContaining('Preview'), findsNothing);
      expect(find.textContaining('Play'), findsNothing);
      expect(bench.playback.calls, isEmpty);
      expect(bench.wire.requests, hasLength(before));
      await tester.tap(find.text(DiscoverCopy.openAlbum));
      await rest(tester);
      expect(bench.asked('/discover/releases/$whyGroup'), hasLength(1));
      await closeDiscover(tester);
    });

    testWidgets(
        'W4 $at: love keeps the server order and the words that tell '
        'rows apart', (tester) async {
      final bench = await openDiscover(tester, size: size, (_) {
        return music([
          musicSong('Love', artist: 'Lana Del Rey', album: 'Lust for Life'),
          musicSong('Love', id: uuid(2), artist: 'John Lennon', ms: 203000),
          musicSong('Love',
              id: uuid(3), artist: 'Mosaic', version: 'live, 1999', ms: 61000),
          musicAlbum('LOVE',
              artist: 'The Beatles', type: 'Album', date: '2006'),
          musicArtist('Love', about: '60s US psychedelic rock band'),
          musicArtist('Love', id: uuid(9), about: 'Japanese pop singer'),
        ]);
      });
      await searchMusic(tester, 'love');
      expect(
          titles(tester, [
            'Lust for Life',
            'Lana Del Rey · Lust for Life',
            'John Lennon',
            'Mosaic',
          ]),
          isNotEmpty);
      final y = [
        for (final text in [
          'Lana Del Rey',
          'John Lennon',
          'Mosaic',
          'The Beatles'
        ])
          tester.getTopLeft(find.textContaining(text).first).dy
      ];
      expect(y, [...y]..sort());
      expect(find.textContaining('live, 1999'), findsOneWidget);
      expect(find.textContaining('60s US psychedelic'), findsOneWidget);
      expect(find.textContaining('Japanese pop singer'), findsOneWidget);
      expect(find.textContaining('Album · 2006'), findsOneWidget);
      expect(bench.uploadRequests, isEmpty);
      await closeDiscover(tester);
    });

    testWidgets(
        'W5 $at: each of three things called Black Sabbath opens its '
        'own page', (tester) async {
      final group = uuid(21), band = uuid(20);
      final bench = await openDiscover(tester, size: size, (request) {
        if (request.path.startsWith('/discover/releases')) {
          return refusal(503, 'MUSIC_UNAVAILABLE');
        }
        if (request.queryParameters['artistMbid'] != null) return music([]);
        return music([
          musicArtist('Black Sabbath',
              id: band, about: 'English heavy metal band'),
          musicAlbum('Black Sabbath',
              id: group, artist: 'Black Sabbath', type: 'Album', date: '1970'),
          musicSong('Black Sabbath', id: uuid(22), artist: 'Black Sabbath'),
        ]);
      });
      await searchMusic(tester, 'black sabbath');
      final searches = bench.musicRequests.length;
      await tester.tap(find.textContaining('English heavy metal band'));
      await rest(tester);
      expect(bench.place, '/search/artist/$band');
      await tester.tap(find.byTooltip(DiscoverCopy.back));
      await rest(tester);
      expect(bench.place, '/search');
      await tester.tap(find.textContaining('Album · 1970'));
      await rest(tester);
      expect(bench.place, '/search/release/$group');
      // A tap is never another search.
      expect(
          bench.musicRequests
              .where((r) => r.queryParameters['artistMbid'] == null),
          hasLength(searches));
      await closeDiscover(tester);
    });

    testWidgets('W6 $at: length and version text stay in view', (tester) async {
      await openDiscover(tester, size: size, (_) {
        return music([
          musicSong('About a Girl',
              artist: 'Nirvana', album: 'Bleach', ms: 168000),
          musicSong('About a Girl',
              id: uuid(31),
              artist: 'Nirvana',
              album: 'MTV Unplugged in New York',
              version: 'live, 1993-11-18: Sony Music Studios',
              ms: 217000),
        ]);
      });
      await searchMusic(tester, 'about a girl nirvana');
      final version = find.textContaining('live, 1993-11-18');
      expect(version.hitTestable(), findsOneWidget);
      for (final length in ['2:48', '3:37']) {
        expect(find.textContaining(length).hitTestable(), findsOneWidget);
      }
      if (size == phone) {
        // Length first, so a long version cannot push it off.
        expect(
            find.text('3:37 · live, 1993-11-18: Sony Music Studios',
                findRichText: true),
            findsOneWidget);
      }
      expect(tester.takeException(), isNull);
      await closeDiscover(tester);
    });

    testWidgets(
        'W7 $at: nothing in MusicBrainz leads to uploads, which are '
        'asked only then', (tester) async {
      final bench = await openDiscover(tester, size: size, (request) {
        if (request.path == '/discovery/search') {
          return jsonReply({
            'query': 'nobody knows this',
            'providers': [],
            'results': [
              {
                'candidateId': 'youtube:x',
                'provider': 'youtube',
                'sourceId': 'x',
                'sourceUrl': 'https://www.youtube.com/watch?v=x',
                'title': 'A demo nobody knows',
                'uploader': 'Someone',
                'durationMs': 61000,
                'downloadable': true
              }
            ]
          });
        }
        return music([]);
      });
      await searchMusic(tester, 'nobody knows this');
      expect(find.text(DiscoverCopy.noMatches), findsOneWidget);
      expect(bench.uploadRequests, isEmpty);
      await tester
          .tap(find.text(DiscoverCopy.searchUploadsFor('nobody knows this')));
      await rest(tester);
      expect(bench.uploadRequests.single.queryParameters['q'],
          'nobody knows this');
      expect(find.text('A demo nobody knows'), findsOneWidget);
      expect(find.text('Someone'), findsOneWidget);
      await tester.tap(find.byTooltip(DiscoverCopy.openUpload));
      await rest(tester);
      expect(
          bench.opened.single.toString(), 'https://www.youtube.com/watch?v=x');
      expect(find.text('A demo nobody knows'), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets(
        'W8 $at: a failed search says so, offers Retry and never shows '
        'uploads as music', (tester) async {
      var down = true;
      final bench = await openDiscover(tester, size: size, (_) {
        return down ? refusal(503, 'MUSIC_UNAVAILABLE') : music([popOffRow()]);
      });
      await searchMusic(tester, 'pop off');
      expect(find.text(DiscoverCopy.musicFailed), findsOneWidget);
      expect(find.text(DiscoverCopy.noMatches), findsNothing);
      expect(
          find.text(DiscoverCopy.searchUploadsFor('pop off')), findsOneWidget);
      expect(bench.uploadRequests, isEmpty);
      expect(bench.asked('/catalog/search'), isEmpty);
      down = false;
      await tester.tap(find.text(DiscoverCopy.retry));
      await rest(tester);
      expect(find.text('Pop Off Pop Off'), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets(
        'W9 $at: a missing cover keeps its size and shows no broken '
        'image', (tester) async {
      await openDiscover(tester, size: size, (_) {
        return music([
          musicSong('Uncovered', album: 'None'),
          popOffRow(),
          musicAlbum('Bare', type: 'Single', cover: false),
        ]);
      });
      await searchMusic(tester, 'cover');
      final rows = [
        for (final title in ['Uncovered', 'Pop Off Pop Off', 'Bare'])
          tester.getTopLeft(find.text(title)).dx
      ];
      expect(rows.toSet(), hasLength(1));
      expect(find.byIcon(Icons.broken_image), findsNothing);
      expect(find.byIcon(Icons.music_note), findsWidgets);
      await closeDiscover(tester);
    });

    testWidgets('W10 $at: podcasts have their own tab and stay out of All',
        (tester) async {
      final bench = await openDiscover(
          tester,
          size: size,
          (_) => music([popOffRow()]),
          podcasts: (_) => episodes([1]));
      await searchMusic(tester, 'harbour');
      expect(find.text('Episode 1'), findsNothing);
      expect(bench.wire.podcastRequests, isEmpty);
      await openTab(tester, DiscoverCopy.podcasts);
      expect(bench.wire.podcastRequests.single.queryParameters['q'], 'harbour');
      expect(find.text('Episode 1'), findsOneWidget);
      expect(find.text('Pop Off Pop Off'), findsNothing);
      await closeDiscover(tester);
    });
  }

  testWidgets('a loose match looks once, and late rows move nothing',
      (tester) async {
    final live = Completer<ResponseBody>();
    final bench = await openDiscover(tester, (request) {
      if (request.queryParameters['live'] == 1) return live.future;
      return music(
          [for (var i = 0; i < 4; i++) musicSong('Loose $i', id: uuid(i))],
          match: 'weak');
    });
    await searchMusic(tester, 'pop off remix');
    Iterable<RequestOptions> looks() =>
        bench.musicRequests.where((r) => r.queryParameters['live'] == 1);
    expect(looks(), isEmpty);
    await rest(tester, 1000);
    expect(looks(), hasLength(1));
    double top(String text) => tester.getTopLeft(find.text(text)).dy;
    // The offer leads, so nothing that arrives later can push it down.
    final offer = find.text(DiscoverCopy.searchUploadsFor('pop off remix'));
    expect(tester.getTopLeft(offer).dy, lessThan(top('Loose 0')));
    final before = [for (var i = 0; i < 4; i++) top('Loose $i')];
    live.complete(music(
        [musicSong('Loose 2', id: uuid(2)), musicSong('Late', id: uuid(40))],
        source: 'musicbrainz', match: 'weak', live: false));
    await rest(tester);
    expect([for (var i = 0; i < 4; i++) top('Loose $i')], before);
    expect(top('Late'), greaterThan(top('Loose 3')));
    expect(find.text('Loose 2'), findsOneWidget);
    await rest(tester, 2000);
    expect(looks(), hasLength(1));
    await closeDiscover(tester);
  });

  testWidgets('a look nobody asked for ends quietly', (tester) async {
    await openDiscover(tester, (request) {
      return request.queryParameters['live'] == 1
          ? music([], source: 'musicbrainz', live: false)
          : music([musicSong('Loose')], match: 'weak');
    });
    await searchMusic(tester, 'pop off remix');
    await rest(tester, 1500);
    expect(find.text(DiscoverCopy.nothingNewer), findsNothing);
    expect(find.text('Loose'), findsOneWidget);
    await closeDiscover(tester);
  });

  testWidgets('a refused look for newer music can be retried', (tester) async {
    var busy = true;
    final bench = await openDiscover(tester, (request) {
      if (request.queryParameters['live'] != 1) return music([popOffRow()]);
      return busy
          ? music([popOffRow()], partial: true)
          : music([musicSong('New song', id: uuid(5))],
              source: 'musicbrainz', live: false);
    });
    await searchMusic(tester, 'pop off');
    expect(find.text('This list is from 29 Dec 2026'), findsOneWidget);
    expect(bench.musicRequests.where((r) => r.queryParameters['live'] == 1),
        isEmpty);
    await tester.tap(find.text(DiscoverCopy.lookNewer));
    await rest(tester);
    expect(find.text(DiscoverCopy.newerFailed), findsOneWidget);
    busy = false;
    await tester.tap(find.text(DiscoverCopy.retry));
    await rest(tester);
    expect(find.text('New song'), findsOneWidget);
    expect(find.text(DiscoverCopy.newerFailed), findsNothing);
    expect(find.text('Pop Off Pop Off'), findsOneWidget);
    await closeDiscover(tester);
  });

  testWidgets('no rows from a partial search is a failure, not an answer',
      (tester) async {
    await openDiscover(tester, (_) => music([], partial: true));
    await searchMusic(tester, 'anything');
    expect(find.text(DiscoverCopy.musicFailed), findsOneWidget);
    expect(find.text(DiscoverCopy.noMatches), findsNothing);
    await closeDiscover(tester);
  });

  testWidgets('only the plain missing route opens the older Discover',
      (tester) async {
    for (final (reply, older) in [
      (() => oldCatalogRoute(), true),
      (() => jsonReply({'code': 'CATALOG_NOT_PUBLISHED'}, 404), false),
      (
        () => ResponseBody.fromString('404 page not found\n', 404, headers: {
              'content-type': ['text/plain; charset=utf-8']
            }),
        false
      ),
      (
        () => ResponseBody.fromString('<html>404</html>', 404, headers: {
              'content-type': ['text/html'],
              'x-request-id': ['proxy']
            }),
        false
      ),
      (() => jsonReply({}, 500), false),
    ]) {
      final bench = await openDiscover(tester, (request) {
        return request.path == '/discover/music'
            ? reply()
            : jsonReply({'query': 'x', 'results': [], 'providers': []});
      });
      await searchMusic(tester, 'signal');
      expect(bench.asked('/catalog/search').isNotEmpty, older);
      expect(bench.asked('/discovery/search').isNotEmpty, older);
      expect(find.text(DiscoverCopy.musicFailed),
          older ? findsNothing : findsOneWidget);
      await closeDiscover(tester);
    }
  });

  testWidgets('a lost connection says so', (tester) async {
    await openDiscover(tester, (request) {
      throw DioException.connectionError(
          requestOptions: request, reason: 'fixture');
    });
    await searchMusic(tester, 'signal');
    expect(find.text(DiscoverCopy.unreachable), findsOneWidget);
    await closeDiscover(tester);
  });

  testWidgets('each tab asks once, and Back brings back words, tab and place',
      (tester) async {
    final bench = await openDiscover(tester, (request) {
      if (request.path.startsWith('/discover/releases')) return release();
      return music([
        for (var i = 0; i < 20; i++)
          musicAlbum('Release $i', id: i == 15 ? whyGroup : uuid(100 + i))
      ]);
    });
    await searchMusic(tester, 'release');
    await openTab(tester, DiscoverCopy.albums);
    expect(bench.musicRequests.map((r) => r.queryParameters['kind']),
        ['all', 'album']);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -900));
    await rest(tester);
    final place = tester.getTopLeft(find.text('Release 15')).dy;
    await tester.tap(find.text('Release 15'));
    await rest(tester);
    expect(find.text('Hey Hi'), findsOneWidget);
    await tester.tap(find.byTooltip(DiscoverCopy.back));
    await rest(tester);
    expect(tester.getTopLeft(find.text('Release 15')).dy, place);
    expect(find.text('release'), findsOneWidget);
    await openTab(tester, DiscoverCopy.all);
    expect(bench.musicRequests, hasLength(2));
    await closeDiscover(tester);
  });

  testWidgets('a new account sees none of the last one', (tester) async {
    final held = Completer<ResponseBody>();
    final bench = await openDiscover(tester, (_) => held.future);
    await searchMusic(tester, 'secret');
    bench.wire.storage.beginAuthIntent();
    await rest(tester);
    held.complete(music([popOffRow()]));
    await rest(tester);
    expect(find.text('Pop Off Pop Off'), findsNothing);
    expect(find.text('secret'), findsNothing);
    await closeDiscover(tester);
  });

  testWidgets('a server that sends no types or groups still reads well',
      (tester) async {
    await openDiscover(tester, (_) {
      return music([
        musicAlbum('Untyped', artist: 'Someone', date: '2001-02'),
        musicAlbum('Odd', artist: 'Someone', type: 'Other', date: '2002'),
      ]);
    });
    await searchMusic(tester, 'untyped');
    expect(find.text('Release · 2001'), findsOneWidget);
    expect(find.text('Release · 2002'), findsOneWidget);
    await closeDiscover(tester);
  });

  testWidgets('a published catalog keeps its full songs and Keep',
      (tester) async {
    final source = uuid(70);
    final bench = await openDiscover(tester, (_) {
      return music([
        musicSong('Signal',
            id: uuid(71), more: {'sourceId': source, 'canSave': true})
      ], source: 'catalog', live: false);
    });
    await searchMusic(tester, 'signal');
    expect(find.byTooltip('Keep in Library'), findsOneWidget);
    expect(find.text(DiscoverCopy.lookNewer), findsNothing);
    await tester.tap(find.text('Signal'));
    await rest(tester);
    expect(bench.playback.calls, ['catalog ${uuid(71)}']);
    await closeDiscover(tester);
  });

  testWidgets('a saved song plays and has Library actions', (tester) async {
    final bench =
        await openDiscover(tester, (_) => music([popOffRow(trackId: 41)]));
    await searchMusic(tester, 'pop off');
    await tester.tap(find.text('Pop Off Pop Off'));
    await rest(tester);
    expect(bench.playback.calls, ['play 41 Pop Off Pop Off']);
    await tester.tap(more());
    await rest(tester);
    expect(find.text(DiscoverCopy.addToPlaylist), findsOneWidget);
    await tester.tap(find.text(DiscoverCopy.playNext));
    await rest(tester);
    expect(bench.playback.calls.last, 'next 41');
    await closeDiscover(tester);
  });

  group('release page', () {
    testWidgets(
        'keeps the row\'s facts while a busy MusicBrainz answers, and '
        'Retry works', (tester) async {
      tester.view.reset();
      final held = Completer<ResponseBody>();
      var asks = 0;
      final bench = await openDiscover(tester, (request) {
        if (!request.path.startsWith('/discover/releases')) {
          return music([
            musicAlbum('WhyKiiiKiii',
                id: whyGroup, type: 'EP', date: '2026-08-10')
          ]);
        }
        asks++;
        if (asks == 1) return held.future;
        return release();
      });
      await searchMusic(tester, 'why');
      await tester.tap(find.text('WhyKiiiKiii'));
      // The server may take ten and a half seconds to answer.
      await rest(tester, 11000);
      expect(bench.wire.requests.last.receiveTimeout,
          anyOf(isNull, greaterThanOrEqualTo(const Duration(seconds: 12))));
      expect(find.text('WhyKiiiKiii'), findsOneWidget);
      expect(find.text('KiiiKiii'), findsOneWidget);
      expect(find.text('EP · 10 Aug 2026'), findsOneWidget);
      expect(find.text(DiscoverCopy.tracksFailed), findsNothing);
      held.complete(refusal(503, 'MUSIC_UNAVAILABLE'));
      await rest(tester);
      expect(find.text(DiscoverCopy.tracksFailed), findsOneWidget);
      expect(find.text('WhyKiiiKiii'), findsOneWidget);
      await rest(tester, 5000);
      // No retry of its own.
      expect(asks, 1);
      await tester.tap(find.text(DiscoverCopy.retry));
      await rest(tester);
      expect(asks, 2);
      expect(find.text('Hey Hi'), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets(
        'counts songs as the server does and never offers a track '
        'with no recording', (tester) async {
      final bench = await openDiscover(tester, (_) {
        Map<String, dynamic> track(int disc, int at, String title, String kind,
                {String? id, int? ms, int? saved}) =>
            {
              'disc': disc,
              'position': at,
              'number': '$at',
              'kind': kind,
              'title': title,
              'artist': title == 'Guest' ? 'Someone else' : 'KiiiKiii',
              if (id != null) 'recordingMbid': id,
              if (ms != null) 'durationMs': ms,
              if (saved != null) 'trackId': saved,
            };
        return release(count: 3, editions: [
          edition(whyEdition, discs: 2, tracks: 3)
        ], tracks: [
          track(1, 0, 'Hidden intro', 'pregap', id: uuid(50), ms: 9000),
          track(1, 1, 'First', 'track', id: uuid(51), ms: 60000, saved: 7),
          track(1, 2, 'Guest', 'track', id: uuid(52), ms: 60000),
          track(2, 1, 'Second disc', 'track', id: uuid(53), ms: 60000),
          track(2, 2, 'Video files', 'data'),
        ]);
      });
      unawaited(openRelease(tester.element(find.byType(Scaffold)),
          bench.wire.api, ReleaseByGroup(ReleaseGroupId(whyGroup))));
      await rest(tester);
      expect(find.text('3 songs · 3:00'), findsOneWidget);
      expect(find.text('Disc 1'), findsOneWidget);
      expect(find.text('Disc 2'), findsOneWidget);
      expect(find.text('Someone else'), findsOneWidget);
      expect(find.text(DiscoverCopy.cannotAdd), findsOneWidget);
      // One edition needs no choice.
      expect(find.text(DiscoverCopy.edition), findsNothing);
      await tester.tap(find.text('Play 1 song'));
      await rest(tester);
      expect(bench.playback.calls, ['queue 7']);
      await closeDiscover(tester);
    });

    testWidgets('changes edition in place and never opens the wrong one',
        (tester) async {
      tester.view.reset();
      final bench = await openDiscover(tester, size: desktop, (request) {
        final wanted = request.queryParameters['edition'];
        return release(id: wanted as String? ?? whyEdition);
      });
      unawaited(openRelease(tester.element(find.byType(Scaffold)),
          bench.wire.api, ReleaseByGroup(ReleaseGroupId(whyGroup))));
      await rest(tester);
      await tester.tap(find.text('Digital · Worldwide · 10 Aug 2026'));
      await rest(tester);
      expect(find.text('10 Aug 2026 · 6 songs'), findsNWidgets(2));
      await tester.tap(find.text('CD · South Korea'));
      await rest(tester);
      expect(bench.wire.requests.last.queryParameters, {'edition': whyCd});
      expect(find.text('CD · South Korea · 10 Aug 2026'), findsOneWidget);
      expect(find.text('Hey Hi'), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('editions that read the same show a code', (tester) async {
      final bench = await openDiscover(tester, (_) {
        return release(truncated: true, editions: [
          edition(whyEdition),
          edition(whyCd),
          edition(uuid(8), country: 'KR')
        ]);
      });
      unawaited(openRelease(tester.element(find.byType(Scaffold)),
          bench.wire.api, ReleaseByGroup(ReleaseGroupId(whyGroup))));
      await rest(tester);
      await tester.tap(find.text('Digital · Worldwide · 10 Aug 2026'));
      await rest(tester);
      expect(find.text('10 Aug 2026 · 6 songs · ID 2025d2a5'), findsOneWidget);
      expect(find.text('10 Aug 2026 · 6 songs · ID e25de900'), findsOneWidget);
      expect(find.text('10 Aug 2026 · 6 songs'), findsOneWidget);
      expect(find.text(DiscoverCopy.someEditions), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('a Library edition finds its release first', (tester) async {
      final bench = await openDiscover(tester, (request) {
        return request.path == '/albums/$whyCd/tracklist'
            ? jsonReply({'releaseMbid': whyCd, 'releaseGroupMbid': whyGroup})
            : release(id: whyCd);
      });
      unawaited(openRelease(tester.element(find.byType(Scaffold)),
          bench.wire.api, ReleaseByEdition(EditionId(whyCd))));
      await rest(tester);
      final ask = bench.wire.requests.last;
      expect(ask.path, '/discover/releases/$whyGroup');
      expect(ask.queryParameters, {'edition': whyCd});
      expect(find.text('Hey Hi'), findsOneWidget);
      await closeDiscover(tester);
    });

    testWidgets('on an older server a release opens its first edition',
        (tester) async {
      final bench = await openDiscover(tester, (request) {
        if (request.path == '/release-groups/$whyGroup/editions') {
          return jsonReply({
            'results': [
              {'releaseMbid': whyEdition, 'title': 'WhyKiiiKiii'}
            ]
          });
        }
        return request.path == '/albums/$whyEdition'
            ? jsonReply(
                {'id': whyEdition, 'title': 'WhyKiiiKiii', 'tracks': []})
            : oldCatalogRoute();
      });
      unawaited(openRelease(tester.element(find.byType(Scaffold)),
          bench.wire.api, ReleaseByGroup(ReleaseGroupId(whyGroup))));
      await rest(tester);
      expect(bench.wire.requests.last.path, '/albums/$whyEdition');
      await closeDiscover(tester);
    });
  });

  group('artist page', () {
    Future<DiscoverBench> artist(WidgetTester tester, Size size,
        FutureOr<ResponseBody> Function(RequestOptions) reply) async {
      final bench = await openDiscover(tester, reply, size: size);
      unawaited(openArtist(
          tester.element(find.byType(Scaffold)), bench.wire.api, kiiikiii,
          header: const ArtistHeader(name: 'KiiiKiii')));
      await rest(tester);
      return bench;
    }

    testWidgets('one Releases list whose types fill in without moving',
        (tester) async {
      final live = Completer<ResponseBody>();
      await artist(tester, desktop, (request) {
        if (request.queryParameters['kind'] == 'song') {
          return music([popOffRow()]);
        }
        if (request.queryParameters['live'] == 1) return live.future;
        return music([
          musicAlbum('UNCUT GEM', id: uuid(61), date: '2025-03-24'),
          musicAlbum('DANCING ALONE', id: uuid(62), date: '2025-08-06'),
        ]);
      });
      expect(find.text('Top tracks'), findsNothing);
      expect(find.text('2025'), findsNWidgets(2));
      final before = tester.getTopLeft(find.text('DANCING ALONE'));
      live.complete(music([
        musicAlbum('DANCING ALONE', id: uuid(62), type: 'Single'),
        musicAlbum('UNCUT GEM', id: uuid(61), type: 'EP'),
      ], source: 'musicbrainz', live: false));
      await rest(tester);
      expect(find.text('EP · 2025'), findsOneWidget);
      expect(find.text('Single · 2025'), findsOneWidget);
      expect(tester.getTopLeft(find.text('DANCING ALONE')), before);
      await closeDiscover(tester);
    });

    testWidgets('View all keeps filters to the types there are',
        (tester) async {
      await artist(tester, phone, (request) {
        return request.queryParameters['kind'] == 'song'
            ? music([])
            : music([
                for (var i = 0; i < 6; i++)
                  musicAlbum('Release $i',
                      id: uuid(80 + i), type: i.isEven ? 'EP' : 'Album')
              ]);
      });
      expect(find.text(DiscoverCopy.songs), findsNothing);
      expect(find.text('Release 5'), findsNothing);
      await tester.tap(find.text(DiscoverCopy.allReleases));
      await rest(tester);
      expect(find.text('Release 5'), findsOneWidget);
      expect(tab(DiscoverCopy.other), findsNothing);
      await openTab(tester, DiscoverCopy.singlesAndEps);
      expect(find.text('Release 4'), findsOneWidget);
      expect(find.text('Release 5'), findsNothing);
      await closeDiscover(tester);
    });

    testWidgets('searches inside the artist, and Back leaves the search first',
        (tester) async {
      final bench = await artist(tester, phone, (request) {
        final found = request.queryParameters['q'] != null;
        return request.queryParameters['kind'] == 'song'
            ? music([if (found) popOffRow() else musicSong('BTG')])
            : music([]);
      });
      await tester.enterText(
          find.byKey(const ValueKey('artist_search')), 'pop off');
      await rest(tester);
      expect(
          bench.musicRequests
              .where((r) => r.queryParameters['q'] == 'pop off')
              .every((r) => r.queryParameters['artistMbid'] == kiiikiii),
          isTrue);
      expect(find.text('Pop Off Pop Off'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await rest(tester);
      expect(find.text('BTG'), findsOneWidget);
      expect(find.text('Pop Off Pop Off'), findsNothing);
      await closeDiscover(tester);
    });

    testWidgets('one failed section leaves the other and can be retried',
        (tester) async {
      var down = true;
      await artist(tester, phone, (request) {
        if (request.queryParameters['kind'] == 'song') {
          return music([popOffRow()]);
        }
        return down
            ? refusal(503, 'MUSIC_UNAVAILABLE')
            : music([musicAlbum('UNCUT GEM')]);
      });
      expect(find.text(DiscoverCopy.releasesFailed), findsOneWidget);
      expect(find.text('Pop Off Pop Off'), findsOneWidget);
      down = false;
      await tester.tap(find.text(DiscoverCopy.retry));
      await rest(tester);
      expect(find.text('UNCUT GEM'), findsOneWidget);
      await closeDiscover(tester);
    });
  });

  testWidgets('Ask AI sits in the More menu', (tester) async {
    await openDiscover(tester, (_) => music([]));
    expect(find.text(DiscoverCopy.askAi), findsNothing);
    await askAi(tester);
    await rest(tester);
    await closeDiscover(tester);
  });

  testWidgets(
      'keyboard opens a song menu on its first action and gives focus '
      'back', (tester) async {
    await openDiscover(tester, size: desktop, (_) => music([popOffRow()]));
    await searchMusic(tester, 'pop off');
    for (var i = 0; i < 20; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      if (FocusManager.instance.primaryFocus?.debugLabel == 'Discover song') {
        break;
      }
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await rest(tester);
    expect(find.text(DiscoverCopy.openAlbum), findsOneWidget);
    expect(FocusManager.instance.primaryFocus?.debugLabel,
        'Discover song, first action');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await rest(tester);
    expect(find.text(DiscoverCopy.openAlbum), findsNothing);
    expect(FocusManager.instance.primaryFocus?.debugLabel,
        startsWith('Discover song'));
    await closeDiscover(tester);
  });

  testWidgets('360 wide at 150% text cuts no status and overflows nowhere',
      (tester) async {
    await loadRealFonts(tester);
    final bench = await openDiscover(tester, textScale: 1.5, (request) {
      return request.path.startsWith('/discover/releases')
          ? release()
          : music([popOffRow(), musicArtist('KiiiKiii', id: kiiikiii)]);
    });
    await searchMusic(tester, 'pop off');
    expect(tester.takeException(), isNull);
    unawaited(openRelease(tester.element(find.byType(Scaffold)), bench.wire.api,
        ReleaseByGroup(ReleaseGroupId(whyGroup))));
    await rest(tester);
    expect(find.text('2:21'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await closeDiscover(tester);
  });

  test('copy reads lengths, dates and places as people do', () {
    expect(DiscoverCopy.length(3723000), '1:02:03');
    expect(DiscoverCopy.spokenLength(141285), '2 minutes 21 seconds');
    expect(DiscoverCopy.date('2026-08'), 'Aug 2026');
    expect(DiscoverCopy.date('2026-08-10', spoken: true), '10 August 2026');
    expect(DiscoverCopy.difference(-24000), '0:24 shorter');
    expect(DiscoverCopy.searchUploadsFor('x' * 50), contains('${'x' * 40}…”'));
    expect(
        jsonEncode(const ReleaseHeader(title: 'A').toMap()), '{"title":"A"}');
  });
}
