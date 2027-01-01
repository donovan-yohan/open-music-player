import 'dart:async';

import 'package:dio/dio.dart';
import 'package:open_music_player/core/api/catalog_api.dart';
import 'package:open_music_player/core/audio/library_shuffle_continuation.dart';
import 'package:open_music_player/core/audio/local_audio_artifact_resolver.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/queue_persistence.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/services/library_service.dart';

import 'catalog_fixture.dart';
import 'fake_voice.dart';

Map<String, dynamic> local(int id) =>
    {'id': id, 'title': 'Owned $id', 'duration': 60};

class _Downloads implements LocalAudioArtifactResolver {
  @override
  Future<String?> localAudioPath(int id) async => '/fixture/$id.mp3';
}

class _Voice extends FakeVoice {
  _Voice(this.fixture) : super('catalog-test');
  final CatalogPlaybackFixture fixture;
  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    fixture.loads.add(source);
    if (source == fixture.rejectLoad) throw StateError('Load refused');
    final gate = fixture.sourceLoadGate;
    if (gate != null) await gate(source);
    if (source.scheme == 'soundq-catalog') await fixture.loadGate?.call();
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
  }

  @override
  Future<void> play() async {
    fixture.plays.add(loads.last);
    if (loads.last == fixture.rejectPlay) throw StateError('Play refused');
    final gate = fixture.sourcePlayGate;
    if (gate != null) await gate(loads.last);
    if (loads.last.scheme == 'soundq-catalog') await fixture.playGate?.call();
    await super.play();
  }
}

class CatalogPlaybackFixture {
  CatalogPlaybackFixture({this.override, this.store, this.remote = false});
  final bool remote;
  String? accountId;
  final FutureOr<ResponseBody?> Function(RequestOptions)? override;
  final QueuePersistenceStore? store;
  final loads = <Uri>[], plays = <Uri>[];
  Uri? rejectPlay, rejectLoad;
  Future<void> Function(Uri)? sourceLoadGate, sourcePlayGate;
  Future<void> Function()? loadGate, playGate;
  var now = DateTime.utc(2026);
  late final clock = DefaultTimelineClock(
      now: () => now, uiTickInterval: const Duration(hours: 1));
  late final wire = CatalogWire((o) async {
    final custom = await override?.call(o);
    if (custom != null) return custom;
    const copiesById = {songId: copyId, nextId: nextCopy, lastId: lastCopy};
    if (remote && o.path == '/playback/urls') {
      return jsonReply({
        'urls': [
          for (final id in o.data['trackIds'])
            {
              'trackId': id,
              'url': 'https://fixture.invalid/$id.mp3',
              'expiresAt': '2099-01-01T00:00:00Z',
            }
        ]
      });
    }
    if (o.path == '/catalog/releases') return page([album]);
    if (o.path == '/catalog/search') return page([song()]);
    if (o.path == '/radio/recommendations') {
      return radioPage([
        song(id: nextId, source: nextCopy, title: 'Pulse'),
        song(id: lastId, source: lastCopy, title: 'Relay'),
        song(id: artistId, source: albumId, title: 'Echo')
      ]);
    }
    if (o.path.endsWith('/stream')) {
      final id = o.uri.pathSegments[o.uri.pathSegments.length - 2];
      return fullSong(id: id, source: copiesById[id] ?? albumId);
    }
    if (o.path.endsWith('/sources')) {
      final id = o.uri.pathSegments[o.uri.pathSegments.length - 2];
      final source = copiesById[id] ?? albumId;
      return copies(song(id: id, source: source), [authorized(source)]);
    }
    return jsonReply({}, 404);
  });
  late final catalog = CatalogApi(wire.api);
  late final engine =
      PlaybackEngine.withClock(clock: clock, voiceFactory: () => _Voice(this));
  late final player = PlaybackState(engine,
      signedAudioUrlService: SignedAudioUrlService(wire.api),
      continuationSource:
          LibraryShuffleContinuationSource(LibraryService(wire.api)),
      accountIdProvider: accountId == null ? null : () async => accountId,
      localResolver: remote ? null : _Downloads(),
      persistence: store,
      persistenceDebounce: Duration.zero);
  Future<CatalogEntry> seed() async =>
      (await catalog.browse(query: 'circuit')).results.first;
  Future<bool> start() async =>
      player.startDiscoveryRadio(await seed(), current: () => true);
  Iterable<String> get streamed => wire.requests
      .where((o) => o.path.endsWith('/stream'))
      .map((o) => o.queryParameters['sourceId'] as String);
  void advance(int ms) {
    now = now.add(Duration(milliseconds: ms));
    clock.tickForTest();
  }

  Future<void> dispose() async {
    final drained = engine.playbackErrors.drain<void>();
    player.dispose();
    await drained;
    await clock.dispose();
  }
}
