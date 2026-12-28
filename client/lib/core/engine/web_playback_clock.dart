import 'dart:async';

import 'package:just_audio/just_audio.dart';
// The platform registry used by the pinned just_audio and just_audio_web.
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart'
    show JustAudioPlatform;
import 'package:just_audio_web/just_audio_web.dart';

/// Bind the loaded AudioPlayer to its own HTML media clock. just_audio does
/// not expose a player ID, but forwards the in-process event's updateTime
/// object unchanged. Match by identity, never timestamp value or load order.
Future<int? Function()?> loadWithWebClock(
    AudioPlayer player, Future<Duration?> Function() load) async {
  final plugin = JustAudioPlatform.instance;
  if (plugin is! JustAudioPlugin) {
    await load();
    return null;
  }
  final senders = Expando<JustAudioPlayer>();
  final subscriptions = <JustAudioPlayer, StreamSubscription>{};
  void watchPlayers() {
    for (final endpoint in plugin.players.values) {
      subscriptions.putIfAbsent(
          endpoint,
          () => endpoint.playbackEventMessageStream.listen((event) {
                senders[event.updateTime] = endpoint;
              }, onError: (Object _) {}));
    }
  }

  // A first Load activates a new platform player before reporting loading.
  // Subsequent Loads may reuse an already active player.
  watchPlayers();
  final activation = player.playerEventStream.listen((event) {
    if (event.playbackEvent.processingState == ProcessingState.loading) {
      watchPlayers();
    }
  }, onError: (Object _) {});
  try {
    await load();
    final endpoint = senders[player.playbackEvent.updateTime];
    if (endpoint == null) return null;
    return () => identical(plugin.players[endpoint.id], endpoint)
        ? endpoint.getCurrentPosition().inMicroseconds
        : null;
  } finally {
    await activation.cancel();
    for (final sub in subscriptions.values) {
      await sub.cancel();
    }
  }
}
