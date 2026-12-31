import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:open_music_player/core/api/radio_recommendations.dart';

import 'support/radio_request_fixture.dart';

Map<String, dynamic> song(Object id, String reason) => {
      'track': {
        'id': id,
        'title': 'Song $id',
        'artist': 'Artist',
        'album': 'Album',
        'durationMs': 191000
      },
      'reason': reason,
    };

http.Response reply(List<Object> rows, {String version = 'context-radio-v3'}) =>
    http.Response(
        jsonEncode({'algorithmVersion': version, 'recommendations': rows}),
        200);

void main() {
  test('In-flight recommendations lose authority on account replacement',
      () async {
    final entered = Completer<void>();
    final held = Completer<http.Response>();
    final fixture = RadioRequestFixture(radioReply: () {
      entered.complete();
      return held.future;
    });
    final rows = RadioRecommendations(fixture.api).forPlaylist(
        mode: SongRadioMode.playlist,
        trackIdsNewestFirst: [1],
        stillCurrent: () => true);
    await entered.future.timeout(const Duration(seconds: 2));
    await fixture.storage
        .saveTokens(accessToken: 'fixture-B', refreshToken: 'B');
    held.complete(reply([song(2, 'same_artist')]));
    expect(await rows, isEmpty);
    expect(fixture.radioRequests, hasLength(1));
  });
  test(
      'Playlist radio preserves rank and excludes all members beyond the wire cap',
      () async {
    final fixture = RadioRequestFixture(
        radioReply: () async => reply([
              song(1, 'same_artist'),
              song(150, 'similar_vibe'),
              song(149, 'harmonic_tempo'),
              song(151, 'same_artist'),
              song(155, 'close_tempo'),
            ]));
    final rows = await RadioRecommendations(fixture.api).forPlaylist(
        mode: SongRadioMode.playlist,
        trackIdsNewestFirst: [140, for (int id = 140; id > 0; id--) id],
        stillCurrent: () => true);
    final request = fixture.radioRequests.single;
    expect(request.headers['authorization'], 'Bearer fixture-A');
    expect(jsonDecode(request.body), {
      'mode': 'playlist',
      'context': 'song',
      'sources': 'library',
      'seedTrackIds': [140, 139, 138, 137, 136, 135, 134, 133],
      'excludeTrackIds': [for (int id = 140; id >= 13; id--) id],
      'limit': 5,
    });
    expect(rows.map((r) => r.id), [150, 149, 151, 155]);
    expect(rows.map((r) => r.reason), [
      RadioReason.similarVibe,
      RadioReason.harmonicTempo,
      RadioReason.sameArtist,
      RadioReason.closeTempo
    ]);
    expect(rows.first.album, 'Album');
    expect(fixture.signingRequests, isEmpty);
  });

  test('Only mix requests include a valid live BPM', () async {
    for (final mode in SongRadioMode.values) {
      final fixture = RadioRequestFixture(
          radioReply: () async => reply([], version: 'context-radio-v3'));
      for (final bpm in [
        30.0,
        122.75,
        300.0,
        29.9,
        300.1,
        double.nan,
        double.infinity
      ]) {
        await RadioRecommendations(fixture.api).forPlaylist(
            mode: mode,
            trackIdsNewestFirst: [19, 27, 19],
            mixBpm: bpm,
            stillCurrent: () => true);
        expect(jsonDecode(fixture.radioRequests.last.body), {
          'mode': mode.name,
          'context': 'song',
          'sources': 'library',
          'seedTrackIds': [19, 27],
          'excludeTrackIds': [19, 27],
          'limit': 5,
          if (mode == SongRadioMode.mix && bpm >= 30 && bpm <= 300)
            'mixBpm': bpm,
        });
      }
    }
  });

  test('Mix radio admits each tempo-qualified explanation in order', () async {
    final fixture = RadioRequestFixture(
        radioReply: () async => reply([
              {...song(9, 'close_tempo'), 'bpm': 120},
              {...song(10, 'similar_vibe'), 'bpm': 120.25},
              {...song(11, 'harmonic_tempo'), 'bpm': 121},
            ], version: 'context-radio-v3'));
    final rows = await RadioRecommendations(fixture.api).forPlaylist(
        mode: SongRadioMode.mix,
        trackIdsNewestFirst: [1],
        stillCurrent: () => true);
    expect(rows.map((r) => r.reason), [
      RadioReason.closeTempo,
      RadioReason.similarVibe,
      RadioReason.harmonicTempo,
    ]);
    expect(rows.map((r) => r.bpm), [120, 120.25, 121]);
    expect(jsonDecode(fixture.radioRequests.single.body), {
      'mode': 'mix',
      'context': 'song',
      'sources': 'library',
      'seedTrackIds': [1],
      'excludeTrackIds': [1],
      'limit': 5
    });
  });

  for (final (label, mode, response) in [
    (
      'legacy version',
      SongRadioMode.playlist,
      reply([], version: 'owned-radio-v1')
    ),
    ('wrong mode', SongRadioMode.mix, reply([song(9, 'close_tempo')])),
    ('unknown reason', SongRadioMode.playlist, reply([song(9, 'fallback')])),
    (
      'tempo on similarity response',
      SongRadioMode.playlist,
      reply([
        {...song(9, 'same_artist'), 'bpm': 120}
      ], version: 'context-radio-v3')
    ),
    for (final value in [null, 0, 301, '121'])
      (
        'invalid mix tempo $value',
        SongRadioMode.mix,
        reply([
          {...song(9, 'close_tempo'), 'bpm': value}
        ], version: 'context-radio-v3')
      ),
    (
      'duplicate',
      SongRadioMode.playlist,
      reply([song(9, 'same_artist'), song(9, 'similar_vibe')])
    ),
    (
      'fractional identity',
      SongRadioMode.playlist,
      reply([song(9.5, 'same_artist')])
    ),
    (
      'missing duration',
      SongRadioMode.playlist,
      reply([
        {
          'track': {'id': 9, 'title': 'Song'},
          'reason': 'same_artist'
        }
      ])
    ),
    (
      'excess rows',
      SongRadioMode.playlist,
      reply([for (int id = 2; id <= 7; id++) song(id, 'same_artist')])
    ),
  ]) {
    test('Radio rejects $label', () async {
      final fixture = RadioRequestFixture(radioReply: () async => response);
      await expectLater(
          RadioRecommendations(fixture.api).forPlaylist(
              mode: mode, trackIdsNewestFirst: [1], stillCurrent: () => true),
          throwsFormatException);
    });
  }

  test('Empty, invalid and obsolete reads make no request', () async {
    final fixture = RadioRequestFixture();
    final service = RadioRecommendations(fixture.api);
    for (final ids in [
      <int>[],
      [0, 1],
      [1]
    ]) {
      expect(
          await service.forPlaylist(
              mode: SongRadioMode.playlist,
              trackIdsNewestFirst: ids,
              stillCurrent: () => ids.length != 1),
          isEmpty);
    }
    expect(fixture.radioRequests, isEmpty);
  });
}
