import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/playback_source_resolver.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/models/playback_payload.dart';

class _FakeLocalResolver implements LocalAudioArtifactResolver {
  final Map<int, String> paths;
  _FakeLocalResolver(this.paths);

  @override
  Future<String?> localAudioPath(int trackId) async => paths[trackId];
}

Map<String, dynamic> trackMap(
  int id, {
  Map<String, dynamic>? analysisSummary,
  Map<String, dynamic>? analysisOverrides,
  String? analysisUpdatedAt,
  bool? isLiked,
  String? sourceUrl,
  String? artworkUrl,
  String? artworkKind,
}) =>
    {
      'id': id,
      'title': 'Track $id',
      'artist': 'Artist $id',
      'album': 'Album $id',
      'duration': 100 + id,
      if (analysisSummary != null) 'analysisSummary': analysisSummary,
      if (analysisOverrides != null) 'analysisOverrides': analysisOverrides,
      if (analysisUpdatedAt != null) 'analysisUpdatedAt': analysisUpdatedAt,
      if (isLiked != null) 'isLiked': isLiked,
      if (sourceUrl != null) 'sourceUrl': sourceUrl,
      if (artworkUrl != null) 'artwork_url': artworkUrl,
      if (artworkKind != null) 'artwork_kind': artworkKind,
    };

void main() {
  group('PlaybackSourceResolver', () {
    test(
        'prefers a valid local artifact and excludes it from the signed '
        'URL request', () async {
      final requested = <List<int>>[];
      final signed = SignedAudioUrlService.withRequester((body) async {
        final ids = (body['trackIds'] as List).cast<int>();
        requested.add(ids);
        return {
          'urls': [
            for (final id in ids)
              {
                'trackId': id,
                'url': 'https://objects.example/track-$id',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(minutes: 10))
                    .toIso8601String(),
              },
          ],
        };
      });

      final resolver = PlaybackSourceResolver(
        signedAudioUrlService: signed,
        localResolver: _FakeLocalResolver({2: '/downloads/2.mp3'}),
      );

      final items = await resolver.resolveQueue(
        [trackMap(1), trackMap(2), trackMap(3)],
      );

      // Only the non-local tracks hit the network.
      expect(requested, [
        [1, 3],
      ]);

      // Order is preserved; track 2 is backed by the local file, the rest by
      // signed URLs.
      expect(items.map((i) => i.id).toList(), ['1', '2', '3']);
      expect(items[1].extras?['localPath'], '/downloads/2.mp3');
      expect(items[1].extras?.containsKey('url'), isFalse);
      expect(items[1].extras?.containsKey('expiresAt'), isFalse);
      expect(items[0].extras?['url'], 'https://objects.example/track-1');
      expect(items[2].extras?['url'], 'https://objects.example/track-3');
    });

    test(
        'a fully local queue resolves without any signed URL request '
        '(offline-capable)', () async {
      var requesterCalled = false;
      final signed = SignedAudioUrlService.withRequester((body) async {
        requesterCalled = true;
        return {'urls': []};
      });

      final resolver = PlaybackSourceResolver(
        signedAudioUrlService: signed,
        localResolver: _FakeLocalResolver({1: '/downloads/1.mp3'}),
      );

      final item = await resolver.resolveTrack(trackMap(1));

      expect(requesterCalled, isFalse);
      expect(item.extras?['localPath'], '/downloads/1.mp3');
    });

    test('plain playlist downloads retain milliseconds in Queue geometry',
        () async {
      final resolver = PlaybackSourceResolver(
        signedAudioUrlService: SignedAudioUrlService.withRequester((_) async {
          fail('Explicit downloads must not request a signed URL');
        }),
        localResolver: _FakeLocalResolver({1: '/downloads/1.mp3'}),
      );
      final track = trackMap(1);
      final tagged = withPlaylistQueueDurationHint(track, 101731);
      final queue = await resolver.resolveQueue([tagged, track]);
      final session = MixSession.fromQueue(sessionId: 'playlist', queue: queue);

      expect(localArtifactPath(queue.first), '/downloads/1.mp3');
      expect(queue.first.extras, queue.last.extras);
      expect(signedSourceBindingForItem(queue.first), isNull);
      expect(queue.last.duration, const Duration(seconds: 101));
      expect(session.clips.first.placement.sourceEndMs, 101731);
      expect(session.clips.last.placement.timelineStartMs, 101731);
    });

    test('absent, invalid or unscoped playlist hints keep legacy seconds',
        () async {
      final resolver = PlaybackSourceResolver(
        signedAudioUrlService: SignedAudioUrlService.withRequester((_) async {
          fail('Explicit downloads must not request a signed URL');
        }),
        localResolver: _FakeLocalResolver({1: '/downloads/1.mp3'}),
      );
      final track = trackMap(1);
      final tagged = withPlaylistQueueDurationHint(track, 101731);
      for (final payload in [
        for (final invalid in [null, 0, -1])
          withPlaylistQueueDurationHint(track, invalid),
        for (final invalid in ['101731', 101731.0])
          {...track, 'duration_ms': invalid},
        // A copied map is not an ordinary playlist dispatch.
        {...tagged},
        {...track, 'playlistDownloadDurationMs': 101731},
      ]) {
        final item = await resolver.resolveTrack(payload);
        expect(item.duration, const Duration(seconds: 101));
      }
      final prepared = PlaybackSourceResolver.buildPreparedMediaItem(tagged);
      expect(prepared.duration, const Duration(seconds: 101));
      expect(prepared.extras?['preparedAudio'], isTrue);
    });

    test('playlist hint does not replace the remote descriptor or seconds',
        () async {
      List<int>? requested;
      final signed = SignedAudioUrlService.withRequester((body) async {
        requested = (body['trackIds'] as List).cast<int>();
        return {
          'urls': [
            for (final id in requested!)
              {
                'trackId': id,
                'url': 'https://objects.example/track-$id',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(minutes: 10))
                    .toIso8601String(),
              },
          ],
        };
      });

      final resolver = PlaybackSourceResolver(signedAudioUrlService: signed);

      final items = await resolver.resolveQueue([
        withPlaylistQueueDurationHint(trackMap(1), 101731),
      ]);

      expect(requested, [1]);
      expect(items.single.duration, const Duration(seconds: 101));
      expect(items.single.extras?['url'], 'https://objects.example/track-1');
      expect(items.single.extras?['expiresAt'], isA<String>());
      expect(items.single.extras?.containsKey('localPath'), isFalse);
    });

    test('old fat analysis restores into compact playback media extras',
        () async {
      final signed = SignedAudioUrlService.withRequester((body) async {
        return {
          'urls': [
            {
              'trackId': 1,
              'url': 'https://objects.example/track-1',
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(minutes: 10))
                  .toIso8601String(),
            },
          ],
        };
      });

      final resolver = PlaybackSourceResolver(signedAudioUrlService: signed);
      final analysisSummary = {
        'bpm': {'value': 128, 'confidence': 0.96},
        'beat_grid': {
          'bpm': 128,
          'offset_ms': 15,
          'beats_ms': [for (var beat = 0; beat < 500; beat++) beat * 10],
        },
        'downbeats': {
          'positions_ms': [
            for (var downbeat = 0; downbeat < 500; downbeat++) downbeat * 40,
          ],
        },
        'waveform': {
          'peaks': List<double>.filled(4096, 0.5),
          'rms': List<double>.filled(4096, 0.25),
        },
      };

      final item = await resolver.resolveTrack(
        trackMap(
          1,
          analysisSummary: analysisSummary,
          analysisUpdatedAt: '2026-07-10T11:00:00.123456Z',
        ),
      );

      final compact = item.extras?['analysisSummary'] as Map;
      expect(compact, isNot(contains('waveform')));
      expect((compact['beat_grid'] as Map)['beats_ms'], hasLength(128));
      expect((compact['beat_grid'] as Map)['beats_ms'].last, 4990);
      expect((compact['downbeats'] as Map)['positions_ms'], hasLength(64));
      expect((compact['downbeats'] as Map)['positions_ms'].last, 19960);
      expect((compact['bpm'] as Map)['value'], 128);
      expect(
        item.extras?['analysisUpdatedAt'],
        '2026-07-10T11:00:00.123456Z',
      );
      expect(item.extras?['analysisRef'], '1');
    });

    test('carries manual analysis overrides into playback media extras',
        () async {
      final signed = SignedAudioUrlService.withRequester((body) async {
        return {
          'urls': [
            {
              'trackId': 1,
              'url': 'https://objects.example/track-1',
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(minutes: 10))
                  .toIso8601String(),
            },
          ],
        };
      });

      final resolver = PlaybackSourceResolver(signedAudioUrlService: signed);
      final analysisSummary = {
        'bpm': {'value': 118, 'confidence': 0.44},
        'downbeats': {
          'positions_ms': [0],
        },
      };
      final analysisOverrides = {
        'manual_timing_v2': {
          'schema_version': 2,
          'bpm': 124,
          'beat_anchor_ms': 120,
          'beats_per_bar': 4,
          'downbeat_phase_index': 1,
          'phrase_length_bars': 8,
          'revision': 3,
        },
      };

      final item = await resolver.resolveTrack(
        trackMap(
          1,
          analysisSummary: analysisSummary,
          analysisOverrides: analysisOverrides,
        ),
      );

      expect(item.extras?['analysisSummary'], analysisSummary);
      expect(item.extras?['analysisOverrides'], analysisOverrides);
    });

    test('forwards quality extras with camelCase precedence', () async {
      final resolver = PlaybackSourceResolver(
        signedAudioUrlService: SignedAudioUrlService.withRequester(
          (_) async => throw StateError('local playback must not sign a URL'),
        ),
        localResolver: _FakeLocalResolver({1: '/downloads/1.flac'}),
      );

      final item = await resolver.resolveTrack({
        ...trackMap(1),
        'codec': 'flac',
        'bitrateKbps': 921,
        'bitrate_kbps': 128,
        'sampleRateHz': 96000,
        'sample_rate_hz': 44100,
        'channels': 2,
        'contentType': 'audio/flac',
        'content_type': 'audio/mpeg',
        'sizeBytes': 123456789,
        'file_size_bytes': 4096,
      });

      expect(item.extras?['codec'], 'flac');
      expect(item.extras?['bitrateKbps'], 921);
      expect(item.extras?['sampleRateHz'], 96000);
      expect(item.extras?['channels'], 2);
      expect(item.extras?['contentType'], 'audio/flac');
      expect(item.extras?['sizeBytes'], 123456789);
    });

    test('preserves safe artwork URL and kind in local playback media',
        () async {
      final resolver = PlaybackSourceResolver(
        signedAudioUrlService: SignedAudioUrlService.withRequester(
          (_) async => throw StateError('local playback must not sign a URL'),
        ),
        localResolver: _FakeLocalResolver({1: '/downloads/1.flac'}),
      );

      final item = await resolver.resolveTrack(
        trackMap(
          1,
          artworkUrl: 'https://provider.example/1.jpg',
          artworkKind: 'provider_thumbnail',
        ),
      );

      expect(item.artUri, Uri.parse('https://provider.example/1.jpg'));
      expect(item.extras?['artworkKind'], 'provider_thumbnail');
    });

    test('rejects unsafe artwork before MediaItem construction', () async {
      final resolver = PlaybackSourceResolver(
        signedAudioUrlService: SignedAudioUrlService.withRequester(
          (_) async => throw StateError('local playback must not sign a URL'),
        ),
        localResolver: _FakeLocalResolver({1: '/downloads/1.flac'}),
      );

      final item = await resolver.resolveTrack(
        trackMap(
          1,
          artworkUrl: 'file:///tmp/provider.jpg',
          artworkKind: 'provider_thumbnail',
        ),
      );

      expect(item.artUri, isNull);
      expect(item.extras?['artworkKind'], 'none');
    });

    test('rejects unknown explicit artwork provenance', () async {
      final resolver = PlaybackSourceResolver(
        signedAudioUrlService: SignedAudioUrlService.withRequester(
          (_) async => throw StateError('local playback must not sign a URL'),
        ),
        localResolver: _FakeLocalResolver({1: '/downloads/1.flac'}),
      );

      final item = await resolver.resolveTrack(
        trackMap(
          1,
          artworkUrl: 'https://provider.example/1.jpg',
          artworkKind: 'provider',
        ),
      );

      expect(item.artUri, isNull);
      expect(item.extras?['artworkKind'], 'none');
    });

    test('scopes live liked and source extras to the resolving account',
        () async {
      final signed = SignedAudioUrlService.withRequester((body) async {
        return {
          'urls': [
            {
              'trackId': 1,
              'url': 'https://objects.example/track-1',
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(minutes: 10))
                  .toIso8601String(),
            },
          ],
        };
      });
      final resolver = PlaybackSourceResolver(
        signedAudioUrlService: signed,
        accountIdProvider: () async => 'user-a',
      );

      final item = await resolver.resolveTrack(
        trackMap(
          1,
          isLiked: true,
          sourceUrl: 'https://source.example/1',
        ),
      );

      expect(item.extras?['isLiked'], isTrue);
      expect(item.extras?['sourceUrl'], 'https://source.example/1');
      expect(item.extras?['likedAccountId'], 'user-a');
    });
  });
}
