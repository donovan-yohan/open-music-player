import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:http/http.dart' as http;
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';

import 'package:open_music_player/core/storage/secure_storage.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire, client, reply;
import 'support/mock_dio_client.dart' show mockQueueApiClient;

enum _BatchExpiry { none, beforeFirst, duringSecond }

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
    test('legacy URL issuer survives metadata copies but not source changes',
        () async {
      const url = 'https://objects.example/42.mp3?proof=fixture';
      final row = {
        'trackId': 42,
        'url': url,
        'expiresAt':
            DateTime.now().add(const Duration(minutes: 5)).toIso8601String(),
      };
      final response = {
        'urls': [
          row,
          {...row, 'trackId': 43}
        ],
      };
      final storage = SecureStorage(tokenStorage: MemoryTokens());
      final wire = Wire((_) => reply(response));
      final api = client(storage, wire);
      final service = SignedAudioUrlService(api);
      final scope = api.captureRequestAuthSession();
      final result = await api.inAuthSession(
          scope, () => service.requestDescriptors([42]));
      final legacy = result.byTrackId[42]!;
      expect(result.byTrackId[43]?.issuer, isNull);
      expect(SignedAudioDescriptor.fromJson(row).issuer, isNull);
      final fixture =
          SignedAudioUrlService.withRequester((_) async => response);
      expect((await fixture.requireDescriptor(42)).issuer, isNull);
      final issuer = legacy.issuer!;
      expect(issuer.isCurrent(), isTrue);
      expect(legacy.sourceBinding, isNull);
      expect(hasIssuedColdQueueMp3Grant(legacy), isFalse);
      expect(hasIssuedCachedMp3Grant(legacy), isFalse);
      MediaItem fromUrl(String value, {String trackId = '42'}) =>
          MediaItem(id: trackId, title: 'issued', extras: {'url': value});
      final item = bindRemotePlaybackItem(fromUrl(url), legacy);
      expect(item.extras, {'url': url});
      final metadata =
          copyPlaybackSourceBinding(item, item.copyWith(title: 'new title'));
      expect(issuedRemoteUrlForItem(metadata), same(issuer));
      for (final differentSource in [
        fromUrl('$url&other=1'),
        fromUrl(url, trackId: '43'),
        item.copyWith(extras: {'url': url, 'localPath': '/fixture/local.mp3'}),
        item.copyWith(extras: {'url': url, 'preparedAudio': true}),
      ]) {
        expect(
            issuedRemoteUrlForItem(
                copyPlaybackSourceBinding(item, differentSource)),
            isNull);
      }
      await storage.saveTokens(
          accessToken: 'new-owner', refreshToken: 'new-refresh');
      expect(scope.isCurrent, isFalse);
      expect(playbackSourceAuthorityForItem(metadata)?.call(), isFalse);
      final fresh = await service.requireDescriptor(42);
      final replacement = bindRemotePlaybackItem(fromUrl(url), fresh);
      expect(issuedRemoteUrlForItem(replacement), same(fresh.issuer));
      expect(issuedRemoteUrlForItem(replacement), isNot(same(issuer)));
      expect(playbackSourceAuthorityForItem(replacement)?.call(), isTrue);
      expect(playbackSourceAuthorityForItem(metadata)?.call(), isFalse);
      expect(wire.requests.map((request) => request.headers['Authorization']),
          ['Bearer old', 'Bearer new-owner']);
    });

    test('legacy issuer uses the same auth lifetime after actual 401 retry',
        () async {
      final storage = SecureStorage(tokenStorage: MemoryTokens());
      final entered = Completer<void>();
      final allow = Completer<void>();
      final signedHeaders = <Object?>[];
      final wire = Wire((request) async {
        if (request.uri.path.endsWith('/auth/refresh')) {
          return reply(
              {'accessToken': 'rotated', 'refreshToken': 'rotated-refresh'});
        }
        signedHeaders.add(request.headers['Authorization']);
        if (signedHeaders.length == 1) return reply({}, 401);
        entered.complete();
        await allow.future;
        return reply({
          'urls': [
            {
              'trackId': 42,
              'url': 'https://objects.example/42.mp3',
              'expiresAt': DateTime.now()
                  .add(const Duration(minutes: 5))
                  .toIso8601String(),
            }
          ]
        });
      });
      final api = client(storage, wire);
      final scope = api.captureRequestAuthSession();
      final service = SignedAudioUrlService(api);
      final pending = service.requireDescriptor(42);
      addTearDown(() {
        if (!allow.isCompleted) allow.complete();
      });
      try {
        await entered.future.timeout(const Duration(seconds: 3));
        expect(scope.isCurrent, isTrue);
        expect(signedHeaders, ['Bearer old', 'Bearer rotated']);
        expect(wire.requests, hasLength(3));
      } finally {
        allow.complete();
      }
      final descriptor = await pending;
      expect(descriptor.issuer?.isCurrent(), isTrue);
      storage.beginAuthIntent();
      expect(scope.isCurrent, isFalse);
      expect(descriptor.issuer?.isCurrent(), isFalse);
    });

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

    for (final authored in [false, true]) {
      test('batch URL admission is request-scoped (authored=$authored)',
          () async {
        final ids = List.generate(51, (i) => i + 1);
        final batches = <List<int>>[];
        final storage = SecureStorage(tokenStorage: MemoryTokens());
        final expiresAt = DateTime.now()
            .toUtc()
            .add(const Duration(minutes: 5))
            .toIso8601String();
        final etag = List.filled(32, 'a').join();
        final wire = Wire((request) {
          expect(request.uri.path, endsWith('/playback/urls'));
          final batch = (request.data as Map)['trackIds'] as List<int>;
          batches.add(batch);
          return reply({
            'urls': [
              for (final id in batch)
                {
                  'trackId': id,
                  'url': 'https://objects.example/$id.mp3',
                  'expiresAt': expiresAt,
                  'contentType': 'audio/mpeg',
                  'sizeBytes': 1234,
                  'etag': etag,
                },
              if (batch.length == 1 && batch.single == 51) ...[
                {
                  'trackId': 1,
                  'url': 'https://objects.example/replacement.mp3',
                  'expiresAt': expiresAt,
                },
                {
                  'trackId': 99,
                  'url': 'https://objects.example/unrequested.mp3',
                  'expiresAt': expiresAt,
                },
              ],
            ],
          });
        });
        final api = client(storage, wire);
        final scope = api.captureRequestAuthSession();
        final service = SignedAudioUrlService(api);

        if (authored) {
          await expectLater(
              service.requireAuthoredDescriptors(ids,
                  scope: scope, stillCurrent: () => true),
              throwsA(isA<SignedAudioUrlException>().having(
                  (error) => error.code, 'code', 'INVALID_PLAYBACK_URL_ROWS')));
        } else {
          final result = await api.inAuthSession(
              scope, () => service.requireDescriptors(ids));
          final first = result[1]!;
          const originalUrl = 'https://objects.example/1.mp3';
          expect((first.url, first.issuer?.url), (originalUrl, originalUrl));
          expect(result.keys, ids);
          expect(first.issuer?.trackId, 1);
          expect(first.issuer?.isCurrent(), isTrue);
          expect(hasIssuedColdQueueMp3Grant(first), isTrue);
          expect(result[51]?.issuer?.trackId, 51);
          expect(result[51]?.issuer?.isCurrent(), isTrue);
          storage.beginAuthIntent();
          expect(scope.isCurrent, isFalse);
          expect(first.issuer?.isCurrent(), isFalse);
          expect(result[51]?.issuer?.isCurrent(), isFalse);
        }
        expect(batches, [
          ids.take(50).toList(),
          [51]
        ]);
        expect(wire.requests.map((request) => request.headers['Authorization']),
            ['Bearer old', 'Bearer old']);
      });
    }

    for (final partial in [false, true]) {
      for (final expiry in _BatchExpiry.values) {
        test('checks batch expiry (${expiry.name}, partial=$partial)',
            () async {
          final ids = List.generate(51, (i) => i + 1);
          final requests = <List<int>>[];
          final requestedAt = <DateTime>[];
          final initialTime = DateTime.utc(2030, 1, 1);
          final firstExpiry = initialTime.add(const Duration(seconds: 1));
          final secondExpiry = initialTime.add(const Duration(minutes: 5));
          var now =
              expiry == _BatchExpiry.beforeFirst ? firstExpiry : initialTime;
          final service = SignedAudioUrlService.withRequester((body) async {
            final batch = List<int>.of(body['trackIds'] as List<int>);
            requests.add(batch);
            requestedAt.add(now);
            final first = batch.first == 1;
            if (!first && expiry == _BatchExpiry.duringSecond) {
              // First batch was accepted before time advanced; the second
              // response arrives exactly at the first batch's expiry.
              now = firstExpiry;
            }
            return {
              'urls': [
                for (final id in batch)
                  if (!partial || id != 51)
                    {
                      'trackId': id,
                      'url': 'https://objects.example/$id.mp3',
                      'expiresAt': (first ? firstExpiry : secondExpiry)
                          .toIso8601String(),
                    },
              ],
              'unavailable': [
                if (partial && !first)
                  {'trackId': 51, 'code': 'artifact_missing'},
              ],
            };
          }, batchNow: () => now);
          final pending = partial
              ? service.availableDescriptors(ids)
              : service.requireDescriptors(ids);
          if (expiry == _BatchExpiry.none) {
            final result = await pending;
            expect(result.keys, partial ? ids.take(50) : ids);
            expect(result[1]?.expiresAt, firstExpiry);
            expect(result[51]?.expiresAt, partial ? null : secondExpiry);
          } else {
            await expectLater(
                pending,
                throwsA(isA<SignedAudioUrlException>()
                    .having((e) => e.code, 'code', 'PLAYBACK_URL_EXPIRED')
                    .having((e) => e.trackId, 'track ID', 1)));
          }
          expect(requests, [
            ids.take(50).toList(),
            if (expiry != _BatchExpiry.beforeFirst) [51],
          ]);
          expect(
              requestedAt,
              expiry == _BatchExpiry.beforeFirst
                  ? [firstExpiry]
                  : [initialTime, initialTime]);
        });
      }
    }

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
