import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/analysis/track_analysis_store.dart';
import 'package:open_music_player/core/analysis/waveform_peak_cache.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/audio/playback_analysis_origin.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/models/track.dart';
import 'package:open_music_player/models/track_analysis.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire, reply;

const _removedId = 'removed';
const _replacementId = 'replacement';
const _siblingId = 'sibling';
const _media = MediaItem(id: '42', title: 'Same track');
const _peaks = [0.2, 0.8];
const _oldBeats = [80, 580, 1080];
const _freshBeats = [215, 715, 1215];

Map<String, Object?> _response({
  List<int>? beats = _oldBeats,
  bool detailed = false,
  String updatedAt = '2026-11-29T12:00:00Z',
  int overrideRevision = 0,
}) =>
    {
      'track_id': 42,
      'status': 'analyzed',
      'updated_at': updatedAt,
      'override_revision': overrideRevision,
      'summary': {
        'key': {'value': 'C minor'},
        if (beats != null) ...{
          'bpm': {'value': 120},
          'beat_grid': {
            'bpm': 120,
            'offset_ms': beats.first,
            'beats_ms': beats
          },
        },
        if (detailed) 'waveform': {'peaks': _peaks},
      },
    };

class _Fixture {
  _Fixture() {
    final dio = Dio()
      ..httpClientAdapter = Wire((request) {
        requestCount++;
        entered.complete(request);
        return response.future;
      });
    store = TrackAnalysisStore(
      ApiClient(storage: storage, dio: dio),
      waveforms: WaveformPeakCache(),
      onChanged: () => changed.complete(),
    )..capturePlayback = (trackId, auth) {
        expect(trackId, '42');
        final captured = {...occurrences};
        return origin = claimEmpty
            ? PlaybackAnalysisOrigin.none
            : PlaybackAnalysisOrigin(captured.keys, (id, item) {
                return auth.isCurrent &&
                    captured.containsKey(id) &&
                    identical(captured[id], occurrences[id]) &&
                    identical(item, occurrences[id]);
              });
      };
    addTearDown(store.dispose);
    addTearDown(dio.close);
  }

  final storage = SecureStorage(tokenStorage: MemoryTokens());
  final occurrences = {_removedId: _media, _siblingId: _media};
  late final TrackAnalysisStore store;
  late PlaybackAnalysisOrigin origin;
  bool claimEmpty = false;
  int requestCount = 0;
  late Completer<RequestOptions> entered;
  late Completer<ResponseBody> response;
  late Completer<void> changed;

  final track = QueueTrack(
    id: '42',
    title: 'Same track',
    artist: 'Fixture artist',
    duration: 24,
    addedAt: DateTime.utc(2026, 11, 29),
  );

  void arm() {
    entered = Completer();
    response = Completer();
    changed = Completer();
  }

  void replaceOccurrence() {
    occurrences.remove(_removedId);
    occurrences[_replacementId] = _media;
  }

  TrackAnalysis? get cached =>
      store.trackWithAnalysis(track, requestHydration: false).analysis;

  Future<void> settle(Map<String, Object?> body, {String token = 'old'}) async {
    final request = await entered.future;
    expect(request.method, 'GET');
    expect(request.path, '/tracks/42/analysis');
    expect(request.headers['Authorization'], 'Bearer $token');
    expect(request.queryParameters, isEmpty);
    response.complete(reply(body));
    await changed.future;
  }

  Future<TrackAnalysis> refresh(Map<String, Object?> body) async {
    arm();
    final result = store.refreshAuthoritatively(track);
    await settle(body);
    return result;
  }

  Future<void> hydrate(Map<String, Object?> body,
      {bool addSecondRoot = false}) async {
    arm();
    store.retain('timeline', [track]);
    if (addSecondRoot) store.retain('other', [track]);
    await settle(body);
  }
}

void main() {
  group('compact fallback custody', () {
    for (final (label, oldEmpty, nextEmpty) in [
      ('replacement', false, false),
      ('old explicitly empty', true, false),
      ('next explicitly empty', false, true),
    ]) {
      test('last release and held reacquire keep the latest receipt: $label',
          () async {
        final f = _Fixture()..claimEmpty = oldEmpty;
        final body = _response();
        // Seed the baseline before retaining so the first equal hydration
        // receipt does not advance generation and start another GET.
        await f.refresh(body);
        await f.hydrate(body, addSecondRoot: true);
        final previous = f.cached!;
        final previousOrigin = f.origin;
        expect(playbackAnalysisOriginOf(previous), same(previousOrigin));
        expect(previousOrigin.allows(_removedId, _media), !oldEmpty);

        // A second root keeps the cache live when the timeline clears its pin.
        // The editor GET is independent of the viewport's hydration GET.
        f.replaceOccurrence();
        f.claimEmpty = nextEmpty;
        final received = await f.refresh(body);
        final latestOrigin = f.origin;
        expect(received.toJson(), previous.toJson());
        expect(playbackAnalysisOriginOf(received), same(latestOrigin));
        f.store.release('timeline');
        expect(f.cached, same(received));
        f.store.release('other');

        final retained = f.cached!;
        expect(retained, isNot(same(received)), reason: 'compact fallback');
        expect(retained.toJson(), received.toJson());
        expect(playbackAnalysisOriginOf(retained)?.queueItemIds,
            latestOrigin.queueItemIds);
        expect(playbackAnalysisOriginOf(retained), same(latestOrigin));
        expect(latestOrigin.queueItemIds,
            nextEmpty ? isEmpty : [_siblingId, _replacementId]);
        expect(latestOrigin.allows(_replacementId, _media), !nextEmpty);
        expect(latestOrigin.allows(_removedId, _media), isFalse);
        expect(playbackAnalysisOriginOf(previous), same(previousOrigin));
        expect(f.requestCount, 3, reason: 'the passive read must not hydrate');

        f.arm();
        f.store.retain('timeline', [f.track]);
        await f.entered.future;
        expect(f.cached, same(retained), reason: 'the reacquire GET is held');
        await f.settle(_response(detailed: true, beats: _freshBeats));
        expect(f.cached!.effectiveTiming.beatGrid?.beatsMs, _freshBeats);
        expect(playbackAnalysisOriginOf(retained), same(latestOrigin));
        expect(f.requestCount, 4);
      });
    }

    test('release compacts borrowed timing and keeps only the intersection',
        () async {
      final f = _Fixture();
      final longGrid = List.generate(145, (index) => 80 + 500 * index);
      await f.hydrate(_response(detailed: true, beats: longGrid));
      final original = f.cached!;
      final originalOrigin = f.origin;
      f.replaceOccurrence();
      final merged = await f.refresh(_response(beats: null));
      final intersect = playbackAnalysisOriginOf(merged)!;
      expect(intersect.queueItemIds, [_siblingId]);
      expect(merged.effectiveTiming.beatGrid?.beatsMs, longGrid);
      expect(merged.summary?.waveform?.peaks, _peaks);

      f.store.release('timeline');
      final retained = f.cached!;
      expect(retained.summary?.waveform, isNull);
      expect(retained.effectiveTiming.beatGrid?.beatsMs,
          [...longGrid.take(64), ...longGrid.skip(81)]);
      expect(playbackAnalysisOriginOf(retained)?.queueItemIds, [_siblingId]);
      expect(playbackAnalysisOriginOf(retained), same(intersect));
      expect(intersect.allows(_siblingId, _media), isTrue);
      expect(intersect.allows(_replacementId, _media), isFalse);
      expect(intersect.queueItemIds, isNot(contains(_removedId)));
      expect(playbackAnalysisOriginOf(original), same(originalOrigin));
      expect(original.effectiveTiming.beatGrid?.beatsMs, longGrid);
      expect(merged.summary?.waveform?.peaks, _peaks);
    });

    test('older timestamp or override revision cannot poison the fallback',
        () async {
      final f = _Fixture();
      final current = _response(overrideRevision: 9, detailed: true);
      await f.hydrate(current);
      final previous = f.cached!;
      final previousOrigin = f.origin;
      f.replaceOccurrence();
      f.claimEmpty = true;
      final staleResponses = [
        _response(
          beats: _freshBeats,
          overrideRevision: 9,
          updatedAt: '2026-11-29T11:59:59Z',
        ),
        _response(
          beats: _freshBeats,
          overrideRevision: 8,
          updatedAt: '2026-11-29T12:00:01Z',
        ),
      ];
      for (final stale in staleResponses) {
        expect(await f.refresh(stale), same(previous));
      }
      f.store.release('timeline');
      final retained = f.cached!;
      expect(retained.updatedAt, previous.updatedAt);
      expect(retained.overrideRevision, 9);
      expect(retained.effectiveTiming.beatGrid?.beatsMs, _oldBeats);
      expect(playbackAnalysisOriginOf(retained), same(previousOrigin));
      for (final stale in staleResponses) {
        expect(await f.refresh(stale), same(retained));
      }
    });

    test('an untagged row cannot replace an explicit empty fallback grant',
        () async {
      final f = _Fixture()..claimEmpty = true;
      await f.hydrate(_response(detailed: true));
      f.store.ingestCompact([
        f.track.copyWith(
          analysis: TrackAnalysis.fromJson(
            status: 'analyzed',
            summary: _response(beats: _freshBeats, detailed: true)['summary'],
            updatedAt: '2026-11-29T12:00:00Z',
            overrideRevision: 0,
          ),
        ),
      ]);
      expect(f.cached!.effectiveTiming.beatGrid?.beatsMs, _freshBeats);
      expect(playbackAnalysisOriginOf(f.cached!), isNull);
      f.store.release('timeline');
      final retained = f.cached!;
      expect(retained.effectiveTiming.beatGrid?.beatsMs, _oldBeats);
      expect(playbackAnalysisOriginOf(retained),
          same(PlaybackAnalysisOrigin.none));
    });

    test('complete equal-revision receipt keeps its own origin after release',
        () async {
      final f = _Fixture();
      await f.hydrate(_response(detailed: true));
      final original = f.cached!;
      final oldOrigin = f.origin;
      f.replaceOccurrence();
      final receipt =
          await f.refresh(_response(detailed: true, beats: _freshBeats));
      final receiptOrigin = f.origin;
      expect(playbackAnalysisOriginOf(receipt), same(receiptOrigin));
      f.store.release('timeline');
      final retained = f.cached!;
      expect(retained.summary?.waveform, isNull);
      expect(retained.effectiveTiming.beatGrid?.beatsMs, _freshBeats);
      expect(playbackAnalysisOriginOf(retained), same(receiptOrigin));
      expect(playbackAnalysisOriginOf(original), same(oldOrigin));
    });
  });

  group('compact GET receipt custody', () {
    for (final scenario in ['same account', 'retired auth', 'claimed empty']) {
      test('equal compact bytes after replacement: $scenario', () async {
        final f = _Fixture();
        final body = _response();
        final previous = await f.refresh(body);
        final previousOrigin = f.origin;
        expect(playbackAnalysisOriginOf(previous), same(previousOrigin));
        expect(previousOrigin.allows(_removedId, _media), isTrue);
        expect(previousOrigin.allows(_siblingId, _media), isTrue);
        f.replaceOccurrence();
        final retiresAuth = scenario == 'retired auth';
        if (retiresAuth) {
          await f.storage
              .saveTokens(accessToken: 'fresh', refreshToken: 'fresh-refresh');
        }
        f.claimEmpty = scenario == 'claimed empty';
        f.arm();
        final refresh = f.store.refreshAuthoritatively(f.track);
        final freshOrigin = f.origin;
        expect(f.cached, same(previous), reason: 'the receipt is still held');
        expect(previousOrigin.allows(_replacementId, _media), isFalse);
        expect(previousOrigin.allows(_siblingId, _media), !retiresAuth);
        await f.settle(body, token: retiresAuth ? 'fresh' : 'old');
        final received = await refresh;
        expect(received.toJson(), previous.toJson());
        expect(playbackAnalysisOriginOf(received), same(freshOrigin),
            reason: 'equal data must not return the old request origin');
        expect(f.cached, same(received), reason: 'cache publication agrees');
        expect(received, isNot(same(previous)));
        expect(playbackAnalysisOriginOf(previous), same(previousOrigin));
        expect(freshOrigin.queueItemIds,
            f.claimEmpty ? isEmpty : [_siblingId, _replacementId]);
        expect(freshOrigin.allows(_siblingId, _media), !f.claimEmpty);
        expect(freshOrigin.allows(_replacementId, _media), !f.claimEmpty);
        expect(freshOrigin.allows(_removedId, _media), isFalse);
      });
    }

    test('equal compact hydration publishes the fresh request origin',
        () async {
      final f = _Fixture();
      final body = _response();
      final previous = await f.refresh(body);
      final previousOrigin = f.origin;
      f.replaceOccurrence();
      f.arm();
      f.store.retain('timeline', [f.track]);
      final freshOrigin = f.origin;
      expect(f.cached, same(previous));
      await f.settle(body);
      expect(f.cached?.toJson(), previous.toJson());
      expect(playbackAnalysisOriginOf(f.cached!), same(freshOrigin));
      expect(freshOrigin.allows(_replacementId, _media), isTrue);
      expect(freshOrigin.allows(_siblingId, _media), isTrue);
      expect(freshOrigin.queueItemIds, isNot(contains(_removedId)));
      expect(playbackAnalysisOriginOf(previous), same(previousOrigin));
    });

    test('equal sparse receipt does not regrant borrowed timing', () async {
      final f = _Fixture();
      final original = await f.refresh(_response(detailed: true));
      f.store.retain('timeline', [f.track]);
      final sparse = _response(beats: null);
      final previous = await f.refresh(sparse);
      final previousOrigin = playbackAnalysisOriginOf(previous)!;
      expect(previous.effectiveTiming.beatGrid?.beatsMs, _oldBeats);
      expect(previous.summary?.waveform?.peaks, _peaks);
      expect(previousOrigin.allows(_removedId, _media), isTrue);

      f.replaceOccurrence();
      final received = await f.refresh(sparse);
      final mixed = playbackAnalysisOriginOf(received)!;
      expect(f.cached, same(received));
      expect(received.effectiveTiming.beatGrid?.beatsMs, _oldBeats);
      expect(received.summary?.waveform?.peaks, _peaks);
      expect(mixed.queueItemIds, [_siblingId]);
      expect(mixed.allows(_siblingId, _media), isTrue);
      expect(mixed.allows(_replacementId, _media), isFalse);
      expect(mixed.allows(_removedId, _media), isFalse);
      expect(playbackAnalysisOriginOf(previous), same(previousOrigin));

      final complete = await f.refresh(
        _response(detailed: true, beats: _freshBeats),
      );
      expect(f.cached, same(complete));
      expect(complete.effectiveTiming.beatGrid?.offsetMs, _freshBeats.first);
      expect(complete.effectiveTiming.beatGrid?.beatsMs, _freshBeats);
      expect(playbackAnalysisOriginOf(complete), same(f.origin));
      expect(f.origin.allows(_replacementId, _media), isTrue);
      expect(f.origin.allows(_siblingId, _media), isTrue);
      expect(original.effectiveTiming.beatGrid?.beatsMs, _oldBeats);
    });
  });
}
