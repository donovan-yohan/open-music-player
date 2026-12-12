import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/services/library_service.dart';
import 'package:open_music_player/core/services/playlist_service.dart';
import 'package:open_music_player/features/library/library_sort_logic.dart';

/// Captures the endpoint/params a service asked for and returns a canned parsed
/// body, so we can assert routing + param forwarding without a real HTTP call
/// (mirrors the fake in search_service_test.dart).
class _CapturingApiClient extends ApiClient {
  _CapturingApiClient(this.envelope) : super();

  final Map<String, dynamic> envelope;
  String? capturedEndpoint;
  Map<String, dynamic>? capturedParams;

  @override
  Future<Response<T>> get<T>(
    String path, {
    Map<String, dynamic>? queryParameters,
    Map<String, dynamic>? headers,
    Duration? receiveTimeout,
  }) async {
    capturedEndpoint = path;
    capturedParams = queryParameters;
    return Response<T>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: envelope as T,
    );
  }
}

Map<String, dynamic> _envelope(List<Map<String, dynamic>> tracks) => {
      'tracks': tracks,
      'total': tracks.length,
      'limit': 20,
      'offset': 0,
    };

void main() {
  test('ordinary browsing retains legacy IDs, size and missing total',
      () async {
    final detail = await PlaylistService(
        api: _CapturingApiClient({
      'id': '9',
      'name': 'Weekend',
      'tracks': [
        {'id': '27', 'title': 'First'},
        {'id': 27, 'title': 'Repeat'}
      ],
    })).getPlaylist(9);
    expect(detail.id, 9);
    expect(detail.tracks!.map((t) => t.id), [27, 27]);
    final page = await LibraryService(_CapturingApiClient({
      'tracks': [
        {'id': 27, 'title': 'First', 'file_size_bytes': '2048'}
      ],
    })).getLibraryPage();
    expect(page.total, 1);
    expect(page.tracks.single.fileSizeBytes, 2048);
  });

  group('LibraryService.getLibraryPage routing', () {
    test('DJ pages require a bounded response for the requested offset',
        () async {
      final page = {
        'tracks': [
          {'id': 43, 'title': 'Last track'}
        ],
        'limit': 20,
        'offset': 40,
        'total': 41,
      };
      for (final malformed in [
        Map.of(page)..remove('total'),
        Map.of(page)..remove('offset'),
        {...page, 'total': 40},
        {...page, 'total': 42},
        {...page, 'total': 80},
        {...page, 'offset': 40.0},
        {...page, 'limit': 50},
        {...page, 'tracks': []},
        {
          ...page,
          'total': 61,
          'tracks': [
            for (var i = 0; i < 21; i++) {'id': i + 1, 'title': 'Row $i'}
          ],
        },
      ]) {
        await expectLater(
            LibraryService(_CapturingApiClient(malformed))
                .getLibraryPage(offset: 40, requirePageBounds: true),
            throwsFormatException,
            reason: '$malformed');
      }
      final api = _CapturingApiClient(page);
      final last = await LibraryService(api)
          .getLibraryPage(offset: 40, query: ' Last ', requirePageBounds: true);
      expect(last.total, 41);
      expect(last.tracks.single.id, 43);
      expect(api.capturedParams, {'offset': '40', 'limit': '20', 'q': 'Last'});
    });

    test('selecting Title issues /library with sort=title&order=asc', () async {
      final api = _CapturingApiClient(_envelope([
        {'id': 1, 'title': 'Highway to Hell'}
      ]));

      // The selection the sort control produces when the user taps "Title".
      final selection =
          LibrarySortOption.defaultOption.selecting(LibrarySortField.title);

      final page = await LibraryService(api).getLibraryPage(
        sort: selection.field.apiValue,
        order: selection.order.apiValue,
      );

      expect(api.capturedEndpoint, '/library');
      expect(api.capturedParams?['sort'], 'title');
      expect(api.capturedParams?['order'], 'asc');
      expect(page.tracks, hasLength(1));
      expect(page.total, 1);
    });

    test('forwards paging, mb_verified and fields projection', () async {
      final api = _CapturingApiClient(_envelope([]));

      await LibraryService(api).getLibraryPage(
        limit: 20,
        offset: 40,
        sort: 'artist',
        order: 'desc',
        mbVerified: false,
        fields: const ['id', 'title', 'artist'],
      );

      expect(api.capturedParams?['limit'], '20');
      expect(api.capturedParams?['offset'], '40');
      expect(api.capturedParams?['sort'], 'artist');
      expect(api.capturedParams?['order'], 'desc');
      expect(api.capturedParams?['mb_verified'], 'false');
      expect(api.capturedParams?['fields'], 'id,title,artist');
    });

    test('omits optional params when not provided', () async {
      final api = _CapturingApiClient(_envelope([]));

      await LibraryService(api).getLibraryPage();

      expect(api.capturedParams?.containsKey('sort'), isFalse);
      expect(api.capturedParams?.containsKey('order'), isFalse);
      expect(api.capturedParams?.containsKey('mb_verified'), isFalse);
      expect(api.capturedParams?.containsKey('fields'), isFalse);
    });

    test('default Library projection requests the shared artwork descriptor',
        () {
      expect(LibraryService.libraryListFields, contains('artwork_url'));
      expect(LibraryService.libraryListFields, contains('artwork_kind'));
      expect(LibraryService.libraryListFields, contains('cover_art_url'));
    });
  });
}
