import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire, client, reply;

void main() {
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
    test('authored batching stops when the caller retires between batches',
        () async {
      var current = true;
      final batches = <List<int>>[];
      final service = SignedAudioUrlService.withRequester((body) async {
        final ids = List<int>.of(body['trackIds'] as List<int>);
        batches.add(ids);
        current = false;
        return {
          'urls': [
            for (final id in ids)
              {
                'trackId': id,
                'url': 'https://objects.example/$id.mp3',
                'expiresAt': DateTime.now()
                    .add(const Duration(minutes: 5))
                    .toIso8601String(),
              }
          ]
        };
      });
      await expectLater(
          service.availableDescriptors(List.generate(51, (i) => i + 1),
              stillCurrent: () => current),
          throwsA(isA<SignedAudioUrlException>().having(
              (error) => error.code, 'code', 'PLAYBACK_URL_REQUEST_RETIRED')));
      expect(batches, [List.generate(50, (i) => i + 1)]);
    });

    test('authored silence requires one explicit expected row', () async {
      final available = {
        'trackId': 1,
        'url': 'https://objects.example/1.mp3',
        'expiresAt':
            DateTime.now().add(const Duration(minutes: 5)).toIso8601String(),
      };
      const missing = {'trackId': 2, 'code': 'artifact_missing'};
      Future<Map<int, SignedAudioDescriptor>> resolve(
              List<Object> unavailable) =>
          SignedAudioUrlService.withRequester((_) async => {
                'urls': [available],
                'unavailable': unavailable,
              }).availableDescriptors([1, 2]);
      expect((await resolve([missing])).keys, [1]);
      for (final rows in <List<Object>>[
        [],
        [
          {'trackId': 2}
        ],
        [
          {'trackId': 2, 'code': 'forbidden'}
        ],
        [missing, missing],
        [
          missing,
          {'trackId': 99, 'code': 'artifact_missing'}
        ],
        [
          missing,
          {'trackId': 1, 'code': 'artifact_missing'}
        ],
      ]) {
        await expectLater(
            resolve(rows), throwsA(isA<SignedAudioUrlException>()));
      }
      final storage = SecureStorage(tokenStorage: MemoryTokens());
      final wire = Wire((_) async => reply({'code': 'not_found'}, 404));
      final signer = SignedAudioUrlService(client(storage, wire));
      await expectLater(
          signer.availableDescriptors([1]),
          throwsA(isA<SignedAudioUrlException>()
              .having((e) => e.statusCode, 'status', 404)));
    });

    test('remaining descriptor batches cannot cross an account change',
        () async {
      final storage = SecureStorage(tokenStorage: MemoryTokens());
      final entered = Completer<void>();
      final release = Completer<void>();
      final authorizations = <Object?>[];
      final wire = Wire((request) async {
        authorizations.add(request.headers['Authorization']);
        if (authorizations.length == 1) {
          entered.complete();
          await release.future;
        }
        final body = request.data as Map<String, dynamic>;
        return reply({
          'urls': [
            for (final id in body['trackIds'] as List<int>)
              {
                'trackId': id,
                'url': 'https://objects.example/$id.mp3',
                'expiresAt': DateTime.now()
                    .add(const Duration(minutes: 5))
                    .toIso8601String(),
              },
          ],
        });
      });
      final service = SignedAudioUrlService(client(storage, wire));
      final pending =
          service.requireDescriptors(List.generate(51, (i) => i + 1));
      final result =
          pending.then<Object>((value) => value, onError: (Object e) => e);
      try {
        await entered.future.timeout(const Duration(seconds: 2));
        await storage.saveTokens(
            accessToken: 'new', refreshToken: 'new-refresh');
      } finally {
        release.complete();
      }
      expect(await result, isA<SignedAudioUrlException>());
      expect(authorizations, ['Bearer old']);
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
