import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/core/storage/token_storage_backend.dart';

import 'mock_dio_client.dart';

Map<String, dynamic> rankedRadioTrack(Object id) => {
      'track': {'id': id, 'title': 'Ranked $id', 'durationMs': 5412},
      'reason': id == 90 ? 'same_artist' : 'harmonic_tempo',
    };

http.Response radioReplyWithRanks(List<Map<String, dynamic>> ranked) =>
    http.Response(
        jsonEncode({
          'algorithmVersion': 'context-radio-v3',
          'recommendations': ranked
        }),
        200);

class RadioRequestFixture {
  RadioRequestFixture({this.radioReply, this.signingGate, this.unavailableId});

  final Future<http.Response> Function()? radioReply;
  final Completer<void>? signingGate;
  final int? unavailableId;
  final storage = SecureStorage(tokenStorage: _RadioTokens());
  final radioRequests = <http.Request>[];
  final signingRequests = <http.Request>[];
  final signingBatches = <List<int>>[];

  late final api = ApiClient(
      storage: storage,
      dio: mockQueueDio((request) async {
        expect(request.method, 'POST');
        switch (request.url.path) {
          case '/api/v1/radio/recommendations':
            radioRequests.add(request);
            return await radioReply?.call() ??
                radioReplyWithRanks(
                    [rankedRadioTrack(91), rankedRadioTrack(90)]);
          case '/api/v1/playback/urls':
            signingRequests.add(request);
            final ids =
                (jsonDecode(request.body)['trackIds'] as List).cast<int>();
            signingBatches.add(ids);
            if (ids.contains(91)) await signingGate?.future;
            return http.Response(
                jsonEncode({
                  // The descriptor reply need not be in rank order.
                  'urls': [
                    for (final id
                        in ids.reversed.where((id) => id != unavailableId))
                      {
                        'trackId': id,
                        'url': 'https://example.com/$id.mp3',
                        'expiresAt': DateTime.now()
                            .toUtc()
                            .add(const Duration(hours: 1))
                            .toIso8601String(),
                        'sourceRevision': 'a' * 64
                      },
                  ],
                  'unavailable': [
                    if (ids.contains(unavailableId))
                      {'trackId': unavailableId, 'code': 'AUDIO_UNAVAILABLE'},
                  ],
                }),
                200);
          default:
            fail('Unexpected wire request: ${request.url.path}');
        }
      }));
}

class _RadioTokens implements TokenStorageBackend {
  String? _access = 'fixture-A';
  String? _refresh = 'A';

  @override
  Future<String?> getAccessToken() async => _access;
  @override
  Future<String?> getRefreshToken() async => _refresh;
  @override
  Future<void> saveTokens(
      {required String accessToken, required String refreshToken}) async {
    _access = accessToken;
    _refresh = refreshToken;
  }

  @override
  Future<void> clearTokens() async {
    _access = _refresh = null;
  }

  @override
  Future<bool> hasTokens() async => _access != null;
  @override
  Future<bool> isBiometricUnlockEnabled() async => false;
  @override
  Future<void> setBiometricUnlockEnabled(bool enabled) async {}
}
