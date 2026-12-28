import 'package:dio/dio.dart';
import 'catalog_fixture.dart';

Map<String, dynamic> episode(int n) => {
      'id': n.toRadixString(16).padLeft(64, 'a'),
      'showId': 'show-$n',
      'show': n == 1 ? 'Castle Super Beast' : 'Field Recordings',
      'title': 'Episode $n',
      'date': '2026-06-30',
      'publishedAt': '2026-07-01T01:30:00Z',
      'durationMs': 7323000,
      'sizeBytes': 124876678,
      'mediaType': 'audio/mpeg',
      'hasArtwork': false,
      'summary': 'Notes about the harbour.',
      'pageUrl': 'https://example.invalid/episode/$n',
    };
ResponseBody episodes(List<int> ids,
        {bool more = false, bool partial = false}) =>
    jsonReply({
      'enabled': true,
      'hasMore': more,
      'partial': partial,
      'period': 'June 2026',
      'results': ids.map(episode).toList(),
    });
