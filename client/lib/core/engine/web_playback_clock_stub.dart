import 'package:just_audio/just_audio.dart';

Future<int? Function()?> loadWithWebClock(
    AudioPlayer player, Future<Duration?> Function() load) async {
  await load();
  return null;
}
