import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import '../../core/audio/playback_state.dart';
import '../../core/auth/auth_state.dart';
import '../../core/services/liked_tracks_state.dart';
import 'discover_adds.dart';

/// Follows what is being added on every page, so that the player moves on to a
/// new copy at the same time as the Library does.
class SavedCopiesHost extends StatefulWidget {
  const SavedCopiesHost(
      {super.key,
      required this.client,
      this.auth,
      required this.playback,
      required this.child});
  final ApiClient client;
  final AuthState? auth;
  final PlaybackState playback;
  final Widget child;
  @override
  State<SavedCopiesHost> createState() => _SavedCopiesHostState();
}

class _SavedCopiesHostState extends State<SavedCopiesHost> {
  CatalogApi? _api;

  @override
  void initState() {
    super.initState();
    widget.client.authSessionChanges.addListener(_bind);
    widget.auth?.addListener(_bind);
    _bind();
  }

  /// Nobody's downloads are asked for before somebody is signed in.
  void _bind() {
    final auth = widget.auth;
    final api = auth == null || auth.isAuthenticated && !auth.isLoading
        ? CatalogApi(widget.client)
        : null;
    if (identical(api, _api)) return;
    _release();
    if (api == null || !api.isCurrent) return;
    _api = api..savedCopies.addListener(_saved);
    DiscoverAdds.of(api).addListener(_followed);
  }

  void _release() {
    final api = _api;
    _api = null;
    if (api == null) return;
    api.savedCopies.removeListener(_saved);
    DiscoverAdds.of(api).removeListener(_followed);
  }

  /// Downloads are followed for as long as somebody listens.
  void _followed() {}

  Future<void> _saved() async {
    final api = _api, copy = api?.savedCopies.value;
    final old = copy?.replaced;
    if (api == null || copy == null || old == null || !api.isCurrent) return;
    final adds = DiscoverAdds.of(api);
    final song = adds[copy.mbid]?.song;
    if (song == null) return;
    final likes = context.read<LikedTracksState?>();
    if (likes?.isLiked(old) case final liked?) {
      likes!.seedValue(copy.trackId, liked);
    }
    final playback = widget.playback;
    await adds.measure([copy.trackId]);
    if (!api.isCurrent) return;
    await playback.replaceTrack(
        old,
        song.payload(copy.trackId,
            lengthMs: adds.lengthOf(copy.trackId, song.durationMs)));
  }

  @override
  void dispose() {
    widget.client.authSessionChanges.removeListener(_bind);
    widget.auth?.removeListener(_bind);
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
