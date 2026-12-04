import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../core/audio/playback_state.dart';
import '../../core/audio/signed_audio_url_service.dart';
import 'app_snack_bar.dart';

/// Observe this surface's ordinary Resume, not the last playback error.
Future<void> withPlaybackResumeFeedback(
  BuildContext context,
  PlaybackState playback,
  Future<void> Function() action, {
  GoRouter? router,
}) async {
  final origin = ModalRoute.of(context);
  final navigation = router ?? GoRouter.maybeOf(context);
  final configuration = navigation?.routerDelegate.currentConfiguration;
  final requested = navigation?.routeInformationProvider.value.uri;
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await action();
  } on SignedAudioUrlException catch (error) {
    final stillOwnsRefusal = playback.ordinaryResumeRefusalGuard(error);
    if (stillOwnsRefusal == null) rethrow;
    // The dock may survive route changes (including away and back), and a
    // request to leave can precede Flutter's next committed configuration.
    if (!context.mounted ||
        messenger == null ||
        !messenger.mounted ||
        (origin != null && !origin.isCurrent) ||
        !identical(
            configuration, navigation?.routerDelegate.currentConfiguration) ||
        requested != navigation?.routeInformationProvider.value.uri ||
        !stillOwnsRefusal()) {
      return;
    }
    messenger.showSnackBar(const AppSnackBar.error(
      content: Text('Could not resume this track.'),
    ));
  }
}
