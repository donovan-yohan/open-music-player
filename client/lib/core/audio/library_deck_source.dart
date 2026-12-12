import 'package:dio/dio.dart';

import '../api/api_client.dart';
import '../engine/tempo_automation.dart';
import '../storage/secure_storage.dart';
import 'signed_audio_url_service.dart';

/// Browse provenance in the opened playlist snapshot, not a server membership
/// revision or a resumable Queue occurrence.
typedef SavedPlaylistLocation = ({int playlistId, String name, int position});

/// One Library browser selection, not a Queue occurrence or a playback grant.
/// The server rechecks membership and rendition in one snapshot on each load.
final class LibraryDeckSource {
  const LibraryDeckSource({
    required this.trackId,
    required this.title,
    required this.artist,
    required this.tempo,
    this.playlistLocation,
    required this.durationMs,
    required this.sizeBytes,
    required this.libraryRevision,
    required this.api,
    required this.scope,
    required this.ownerCurrent,
    required this.selectionCurrent,
  });

  final int trackId, durationMs, sizeBytes;
  final String title, libraryRevision;
  final String? artist;
  final ClipTempoMetadata tempo;
  final SavedPlaylistLocation? playlistLocation;
  final ApiClient api;
  final AuthSessionScope scope;
  final bool Function() ownerCurrent, selectionCurrent;

  static final _digestFormat = RegExp(r'^sha256:[a-f0-9]{64}$');

  Future<SignedAudioDescriptor?> resolve(
      bool Function() current, CancelToken cancel) async {
    if (!current() ||
        !selectionCurrent() ||
        !api.acceptsAuthSession(scope) ||
        parsePlaybackRevision(libraryRevision) == null) {
      return null;
    }
    final reply = await api.sessionRequest<Map<String, dynamic>>(
      scope,
      '/playback/urls',
      method: 'POST',
      cancelToken: cancel,
      stillCurrent: current,
      data: {
        'trackIds': [trackId],
        'librarySourceRevision': libraryRevision
      },
    );
    if (!current() || reply.data == null) return null;
    final body = SignedAudioUrlResponse.fromJson(reply.data!);
    final descriptor = body.urls.singleOrNull;
    final uri = Uri.tryParse(descriptor?.url ?? '');
    if (descriptor == null ||
        body.unavailable.isNotEmpty ||
        descriptor.trackId != trackId ||
        descriptor.isExpired() ||
        descriptor.librarySourceRevision != libraryRevision ||
        descriptor.sizeBytes != sizeBytes ||
        descriptor.sourceRevision == null ||
        !_digestFormat.hasMatch(descriptor.sourceSha256 ?? '') ||
        uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        (uri.scheme != 'https' && uri.scheme != 'http')) {
      return null;
    }
    return descriptor;
  }
}
