import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';

import 'support/mock_dio_client.dart' show mockQueueApiClient;

void main() {
  group('ordinary playlist signer budget', () {
    const unavailable = SignedAudioUrlException(
      code: 'TRACK_NOT_FOUND',
      message: 'track not found',
      statusCode: 404,
    );
    final limit = isA<PlaylistPlaybackUnavailable>().having(
        (error) => error.code, 'code', 'PLAYLIST_AVAILABILITY_CHECK_LIMIT');

    test('a strictly unresolved queue never splits a 404', () async {
      final requests = <List<int>>[];
      final service = SignedAudioUrlService(mockQueueApiClient((request) async {
        requests
            .add((jsonDecode(request.body)['trackIds'] as List).cast<int>());
        return http.Response('{"code":"TRACK_NOT_FOUND"}', 404);
      }));
      await expectLater(
          service.requireDescriptors([1, 2]),
          throwsA(
            isA<SignedAudioUrlException>()
                .having((error) => error.statusCode, 'status', 404),
          ));
      expect(requests, [
        [1, 2]
      ]);
    });

    test(
        'serial splitting has a hard request cap even with a wrong server limit',
        () async {
      final ids = List.generate(51, (i) => i + 1);
      final requests = <List<int>>[];
      final service = SignedAudioUrlService.withRequester((body) async {
        requests.add((body['trackIds'] as List).cast<int>());
        // Never overlap calls, even if the test transport yields before failing.
        final countAtDispatch = requests.length;
        await Future<void>.value();
        expect(requests, hasLength(countAtDispatch));
        throw unavailable;
      });
      await expectLater(
          service.resolvePlaylistDescriptors(ids, stillCurrent: () => true),
          throwsA(limit));
      expect(requests.first, ids);
      expect(requests, hasLength(99));
      expect(requests.expand((batch) => batch).every(ids.contains), isTrue);
    });

    testWidgets('split deadline fails closed and refuses late subdivisions',
        (tester) async {
      final entered = Completer<void>(), release = Completer<void>();
      final requests = <List<int>>[];
      final service = SignedAudioUrlService.withRequester((body) async {
        final batch = (body['trackIds'] as List).cast<int>();
        requests.add(batch);
        if (batch.first == 3) {
          entered.complete();
          await release.future;
        }
        if (batch.length != 2 || batch.first != 1) throw unavailable;
        return {
          'urls': [
            for (final id in batch)
              {
                'trackId': id,
                'url': 'https://objects.invalid/$id.mp3',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(minutes: 5))
                    .toIso8601String(),
              }
          ]
        };
      });
      var completed = false;
      Object? failure;
      final result = service
          .resolvePlaylistDescriptors([1, 2, 3, 4], stillCurrent: () => true);
      unawaited(
          result.then<void>((_) => completed = true, onError: (Object error) {
        failure = error;
        completed = true;
      }));
      try {
        await tester.pump();
        expect(entered.isCompleted, isTrue);
        expect(requests, [
          [1, 2, 3, 4],
          [1, 2],
          [3, 4]
        ]);
        await tester.pump(const Duration(seconds: 10));
        expect(completed, isTrue);
        expect(failure, limit);
      } finally {
        release.complete();
        await tester.pump();
      }
      expect(requests, [
        [1, 2, 3, 4],
        [1, 2],
        [3, 4]
      ]);
    });
  });

  group('SignedAudioUrlService', () {
    test('uses only a literal lowercase 64-hex optional source revision', () {
      final revision = List.filled(64, 'a').join();
      final json = <String, dynamic>{
        'trackId': 42,
        'url': 'https://objects.example/object',
        'expiresAt': '2037-01-01T00:00:00Z',
      };
      expect(SignedAudioDescriptor.fromJson(json).sourceRevision, isNull);
      for (final value in [
        null,
        42,
        {},
        '',
        ' $revision',
        '$revision\n',
        revision.toUpperCase(),
        '42',
        revision
      ]) {
        final descriptor = SignedAudioDescriptor.fromJson({
          ...json,
          'sourceRevision': value,
        });
        expect(descriptor.sourceRevision, value == revision ? revision : null);
        expect(descriptor.sourceBinding, isNull);
        expect(descriptor.url, json['url']);
      }
    });
    test(
      'requests signed playback descriptors with normalized track IDs',
      () async {
        final revision = List.filled(64, 'a').join();
        Map<String, dynamic>? capturedBody;
        final service = SignedAudioUrlService.withRequester((body) async {
          capturedBody = body;
          return {
            'urls': [
              {
                'trackId': 42,
                'url': 'https://objects.example/signed-track-42',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(minutes: 5))
                    .toIso8601String(),
                'contentType': 'audio/mpeg',
                'sizeBytes': 1234,
                'codec': 'mp3',
                'bitrateKbps': 137,
                'sampleRateHz': 44100,
                'channels': 2,
                'etag': 'etag-42',
                'storageKeyVersion': 'v7',
                'sourceRevision': revision,
              },
            ],
          };
        });

        final descriptor = await service.requireDescriptor(42);

        expect(capturedBody, {
          'trackIds': [42],
          'ttlSeconds': defaultSignedAudioTtlSeconds,
        });
        expect(descriptor.trackId, 42);
        expect(descriptor.url, 'https://objects.example/signed-track-42');
        expect(descriptor.contentType, 'audio/mpeg');
        expect(descriptor.sizeBytes, 1234);
        expect(descriptor.codec, 'mp3');
        expect(descriptor.bitrateKbps, 137);
        expect(descriptor.sampleRateHz, 44100);
        expect(descriptor.channels, 2);
        expect(descriptor.etag, 'etag-42');
        expect(descriptor.storageKeyVersion, 'v7');
        expect(descriptor.sourceRevision, revision);
        expect(descriptor.sourceBinding, isNull);
      },
    );

    test(
      'throws explicit unavailable errors instead of returning stream fallback',
      () async {
        final service = SignedAudioUrlService.withRequester((_) async {
          return {
            'urls': [],
            'unavailable': [
              {
                'trackId': 7,
                'code': 'OBJECT_UNAVAILABLE',
                'message': 'stored audio object is unavailable',
              },
            ],
          };
        });

        expect(
          () => service.requireDescriptor(7),
          throwsA(
            isA<SignedAudioUrlException>()
                .having((error) => error.code, 'code', 'OBJECT_UNAVAILABLE')
                .having((error) => error.trackId, 'trackId', 7)
                .having(
                  (error) => error.message,
                  'message',
                  'stored audio object is unavailable',
                ),
          ),
        );
      },
    );

    test(
      'rejects expired descriptors so callers refresh before playback',
      () async {
        final service = SignedAudioUrlService.withRequester((_) async {
          return {
            'urls': [
              {
                'trackId': 9,
                'url': 'https://objects.example/expired',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .subtract(const Duration(seconds: 1))
                    .toIso8601String(),
              },
            ],
          };
        });

        expect(
          () => service.requireDescriptor(9),
          throwsA(
            isA<SignedAudioUrlException>().having(
              (error) => error.code,
              'code',
              'PLAYBACK_URL_EXPIRED',
            ),
          ),
        );
      },
    );

    test('signed playback URL response maps storageKeyVersion', () {
      final response = SignedAudioUrlResponse.fromJson({
        'urls': [
          {
            'trackId': 123,
            'url': 'https://objects.example/audio.mp3?sig=abc',
            'expiresAt': '2026-06-03T04:12:00Z',
            'contentType': 'audio/mpeg',
            'sizeBytes': 1234567,
            'etag': 'abc123',
            'storageKeyVersion': 'v7',
          },
        ],
        'unavailable': [],
      });

      final descriptor = response.byTrackId[123]!;
      expect(descriptor.storageKeyVersion, 'v7');
      expect(descriptor.url, contains('sig=abc'));
    });

    test('signed playback descriptor parses backend storageKeyVersion', () {
      final descriptor = SignedAudioDescriptor.fromJson({
        'trackId': 42,
        'url': 'http://localhost:9000/audio.mp3',
        'expiresAt': DateTime.now()
            .toUtc()
            .add(const Duration(minutes: 5))
            .toIso8601String(),
        'contentType': 'audio/mpeg',
        'sizeBytes': 44,
        'etag': 'etag-1',
        'storageKeyVersion': 'qa-version-d69a-d1fe-2ed82',
      });

      expect(descriptor.storageKeyVersion, 'qa-version-d69a-d1fe-2ed82');
    });

    test('signed playback descriptor flags URLs close to expiry', () {
      final descriptor = SignedAudioDescriptor(
        trackId: 123,
        url: 'https://objects.example/audio.mp3?sig=old',
        expiresAt: DateTime.utc(2026, 6, 3, 4, 0, 45),
      );

      expect(
        descriptor.shouldRefreshSoon(now: DateTime.utc(2026, 6, 3, 4, 0, 0)),
        isTrue,
      );
    });
  });
}
