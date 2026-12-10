// Opt-in offline replay. The caller verifies and supplies private route/member
// inputs. No network, separator, output device or database is used.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart' show ApiException;
import 'package:open_music_player/core/engine/macos_signed_queue_transport.dart';
import 'package:open_music_player/core/stems/prepared_stem_assets.dart';
import 'package:open_music_player/core/stems/prepared_stem_manifest.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import '../connect_auth_scope_test.dart' show MemoryTokens, Wire, client, reply;

void main() {
  for (final side in ['A', 'B']) {
    test('qualified $side: authenticated read, decoder windows and retirement',
        () async {
      final input = Platform.environment['SOUNDQ_STEM_PAIR']!;
      final output =
          Directory('${Platform.environment['SOUNDQ_STEM_OUTPUT']!}/$side');
      await output.create(recursive: true);
      final raw = File('$input/$side/source.wav');
      final hash = 'sha256:${await sha256.bind(raw.openRead()).first}';
      final bank =
          jsonDecode(await File('$input/route-bindings.json').readAsString())
              as Map;
      final row = bank[side] as Map;
      final track = row['track_id'] as int,
          revision = row['publication_source_revision'] as String;
      expect(hash, row['source_sha256']);
      final status = jsonDecode(
              await File('$input/$side/scoped-route.json').readAsString())
          as Map<String, dynamic>;
      // The sealed historical response predates compare-before-sign. This
      // adapter supplies the opaque server marker; the loopback router tests
      // exercise its actual production construction and comparison.
      status['publicationMarker'] = 'f' * 64;
      final now =
          DateTime.parse(status['memberDownloads'][0]['expiresAt'] as String)
              .subtract(const Duration(minutes: 1));
      final auth = SecureStorage(tokenStorage: MemoryTokens());
      await auth.saveTokens(
          accessToken: 'offline-owner', refreshToken: 'offline-refresh');
      var wrong = false, legacyServer = false, wrongEcho = false;
      final signingPaths = <String>[];
      final http = Wire((r) async {
        expect(r.headers['Authorization'], 'Bearer offline-owner');
        if (r.uri.path.endsWith('/playback/urls')) {
          expect(r.data['trackIds'], [track]);
          return reply({
            'urls': [
              {
                'trackId': track,
                'url': 'https://fixture.invalid/source',
                'sourceRevision': revision,
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(minutes: 5))
                    .toIso8601String()
              }
            ]
          });
        }
        signingPaths.add(r.uri.path);
        expect(r.uri.path, endsWith('/tracks/$track/stems/observed-members'));
        expect(r.followRedirects, isFalse);
        expect(r.queryParameters.containsKey('includeUrls'), isFalse);
        if (legacyServer) return reply({}, 404);
        if (wrongEcho) return reply({...status, 'publicationMarker': '0' * 64});
        expect(r.queryParameters['expectedGeneration'],
            status['generation'].toString());
        expect(r.queryParameters['publicationMarker'],
            status['publicationMarker']);
        expect(r.queryParameters['sourceRevision'], revision);
        if (!wrong) return reply(status);
        final copy = jsonDecode(jsonEncode(status));
        copy['publishedManifest']['provenance']['reconstruction_landmarks']
            ['observations'][4]['lag_frames'] = 1;
        return reply(copy);
      });
      final api = client(auth, http);
      final frameCount = ((await raw.length()) - 44) ~/ 4;
      final scope = auth.captureSession();
      var copies = 0;
      final assets = PreparedStemAssets(
          rootDirectory: Directory('${output.path}/assets'),
          now: () => now,
          downloader: (url, path, {cancelToken, onProgress}) async {
            final role = (status['memberDownloads'] as List)
                .singleWhere((r) => r['url'] == url)['channel'];
            await File('$input/$side/$role.opus').copy(path);
            copies++;
          });
      final bankReader = SignedQueueStemReader(
          assets: assets,
          decoderLibrary: Platform.environment['SOUNDQ_STEM_LIBRARY']!,
          now: () => now);
      MeasuredStemPublication observe() =>
          MeasuredStemPublication.fromScopedMetadata(status,
              track: track,
              revision: revision,
              sourceHash: hash,
              frames: frameCount)!;
      final provider =
          status['publishedManifest']['provenance']['inference_provider'];
      expect(provider['version'], 'unknown'); // Actual sealed producer report.
      expect(observe().pinnedProducer, isFalse);
      // Synthetic exact-version control, never evidence about the sealed run.
      provider['version'] = '0.47.0';
      final publication = observe();
      expect(publication.pinnedProducer, isTrue);
      for (final refusal in ['legacy server', 'wrong response marker']) {
        legacyServer = refusal == 'legacy server';
        wrongEcho = refusal == 'wrong response marker';
        signingPaths.clear();
        await expectLater(
            bankReader.open(api, scope, CancelToken(), publication, hash,
                frameCount, () => true),
            legacyServer
                ? throwsA(isA<ApiException>()
                    .having((e) => e.statusCode, "status", 404))
                : throwsFormatException);
        expect(signingPaths, [endsWith('/stems/observed-members')]);
        expect(copies, 0);
      }
      legacyServer = wrongEcho = false;
      for (final version in [null, '0.46.9']) {
        final altered = jsonDecode(jsonEncode(status));
        final provider =
            altered['publishedManifest']['provenance']['inference_provider'];
        if (version == null) {
          provider.remove('version');
        } else {
          provider['version'] = version;
        }
        expect(
            MeasuredStemPublication.fromScopedMetadata(altered,
                    track: track,
                    revision: revision,
                    sourceHash: hash,
                    frames: frameCount)!
                .pinnedProducer,
            isFalse,
            reason: 'installed version $version with otherwise exact pins');
      }
      wrong = true;
      await expectLater(
          bankReader.open(api, scope, CancelToken(), publication, hash,
              frameCount, () => true),
          throwsStateError);
      expect(copies, 0);
      wrong = false;
      // Even a coherent estimate must be the same publication on both reads.
      final changed = jsonDecode(jsonEncode(status))['publishedManifest'];
      final hashes =
          changed['provenance']['reconstruction_landmarks']['member_sha256'];
      final old = hashes['vocals'];
      hashes['vocals'] = hashes['melody'];
      hashes['melody'] = old;
      for (final o in changed['artifacts']['objects']) {
        final digest = hashes[o['channel']];
        o['key'] = (o['key'] as String).replaceFirst(o['sha256'], digest);
        o['sha256'] = digest;
      }
      final stale = MeasuredStemPublication.fromScopedMetadata(
          {...status, 'publishedManifest': changed},
          track: track,
          revision: revision,
          sourceHash: hash,
          frames: frameCount)!;
      await expectLater(
          bankReader.open(
              api, scope, CancelToken(), stale, hash, frameCount, () => true),
          throwsStateError);
      expect(copies, 0);
      final intent = CancelToken();
      final reader = await bankReader.open(
          api, scope, intent, publication, hash, frameCount, () => true);
      try {
        expect(copies, 6);
        final files = {
          for (final role in signedQueueStemRoles)
            role: File('${output.path}/$role.f32').openWrite()
        };
        try {
          for (int first = 0; first < frameCount; first += 16384) {
            final n = (frameCount - first).clamp(0, 16384);
            final page =
                await reader.readWindow(sourceStartFrame: first, frameCount: n);
            expect(page.frameCount, n);
            for (final entry in files.entries) {
              entry.value.add(Uint8List.fromList(
                  Uint8List.sublistView(page.channels[entry.key]!)));
            }
            page.release();
          }
        } finally {
          for (final f in files.values) {
            await f.close();
          }
        }
        final late = reader.readWindow(sourceStartFrame: 1000, frameCount: 128);
        intent.cancel('assignment replaced');
        await expectLater(late, throwsStateError);
      } finally {
        await reader.close();
      }
      expect(Directory('${output.path}/assets').listSync(), isEmpty);
    });
  }
}
