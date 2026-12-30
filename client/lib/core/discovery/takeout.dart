import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../api/catalog_api.dart';

bool get supportsTakeout =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

typedef TakeoutDraft = ({
  TasteSource source,
  List<TasteSong> songs,
  int skipped,
  int omitted
});

/// The open panel and its background reader share an operation ID. Leaving a
/// review cannot cancel the next visit's panel, even across a session change.
final class TakeoutRead {
  static const _channel = MethodChannel('soundq/takeout');
  static int _serial = 0;
  final _id = ++_serial;

  Future<TakeoutDraft?> choose(TasteSource source) async {
    final method = switch (source) {
      TasteSource.youtube => 'choose',
      TasteSource.spotify => 'chooseSpotify',
    };
    final data = await _channel.invokeMethod<Object?>(method, _id);
    if (data == null) return null;
    if (data
        case {
          'songs': final List rows,
          'skipped': final int skipped,
          'omitted': final int omitted
        } when rows.length <= 2048 && skipped >= 0 && omitted >= 0) {
      return (
        source: source,
        songs: List<TasteSong>.unmodifiable(rows.map(TasteSong.parse)),
        skipped: skipped,
        omitted: omitted
      );
    }
    throw const FormatException();
  }

  Future<void> cancel() async {
    try {
      await _channel.invokeMethod<void>('cancel', _id);
    } on PlatformException {
      // The window may already have closed. The caller also retires the ID.
    } on MissingPluginException {
      // No native reader was active.
    }
  }
}
