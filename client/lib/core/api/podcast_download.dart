import 'package:dio/dio.dart';
import 'catalog_api.dart';

const canDownloadPodcasts = false;
Future<String> downloadPodcast(PodcastEpisode episode, CancelToken cancel) =>
    throw UnsupportedError('Desktop only');
