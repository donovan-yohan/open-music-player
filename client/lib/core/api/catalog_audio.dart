part of 'catalog_api.dart';

/// A bounded session buffer. Neither the URL issued to the timeline nor any
/// MediaItem extras contain bytes or a reusable backend address.
final class CatalogAudio {
  CatalogAudio._(this.song, this._data, this.rate, this.frames)
      : _revision = song.catalog._revision(song);
  final Object? _revision;
  final CatalogEntry song;
  bool _kept = false;
  bool get kept => _kept;
  void acceptDisposition() {
    final updated = song.catalog.changes.value?.entry;
    if (updated?.mbid == song.mbid && updated?.trackId != null) _kept = true;
  }

  final int rate, frames;
  Uint8List? _data;
  bool get available =>
      _data != null &&
      song.catalog.allows(song) &&
      identical(_revision, song.catalog._revision(song));
  Duration get duration =>
      Duration(milliseconds: (frames * 1000 + rate - 1) ~/ rate);
  int get length => available ? _data!.length : 0;
  Stream<List<int>> range(int start, int end) async* {
    if (start < 0 || end <= start || end > length) {
      throw StateError('Invalid catalog range');
    }
    while (start < end) {
      if (!available) throw StateError('Catalog audio retired');
      final next = (start + 65536).clamp(start, end);
      yield _data!.sublist(start, next);
      start = next;
    }
  }

  ({Uri uri, void Function() retire})? _objectUrl;
  // Allocate a decoder address only for the selected copy, never prefetch.
  Uri? get decoderObjectUrl {
    if (!available) throw StateError('Catalog audio retired');
    return (_objectUrl ??= temporaryCatalogUrl(_data!))?.uri;
  }

  void release() {
    _objectUrl?.retire();
    _objectUrl = null;
    _data = null;
  }

  static Future<CatalogAudio> _read(
      CatalogEntry song, Response<ResponseBody> response) async {
    String? value(String key) => response.headers.value(key);
    int number(String key) {
      final raw = value(key);
      if (raw == null || !RegExp(r'^[1-9][0-9]{0,8}$').hasMatch(raw)) {
        _invalid();
      }
      return int.parse(raw);
    }

    final rate = number('x-soundq-preview-sample-rate');
    final frames = number('x-soundq-preview-frames');
    final size = number('content-length');
    if (value('x-soundq-preview-length') != 'full' ||
        value('x-soundq-recording-id') != song.mbid ||
        value('x-soundq-source-id') != song.sourceId ||
        value('content-type')?.toLowerCase() != 'audio/mpeg' ||
        value('cache-control')
                ?.toLowerCase()
                .split(',')
                .map((v) => v.trim())
                .contains('no-store') !=
            true ||
        (value('content-encoding') ?? 'identity') != 'identity' ||
        value('content-range') != null ||
        size > 10000000 ||
        (rate != 44100 && rate != 48000) ||
        frames > 600 * rate) {
      _invalid();
    }
    final bytes = Uint8List(size);
    var offset = 0;
    await for (final chunk in response.data!.stream) {
      if (chunk.length > size - offset) _invalid();
      bytes.setRange(offset, offset + chunk.length, chunk);
      offset += chunk.length;
    }
    if (offset != size) _invalid();
    _validateMp3(bytes, rate, frames);
    return CatalogAudio._(song, bytes, rate, frames);
  }

  // Validate complete MPEG-1 Layer III stereo packets before lending them to
  // the player. An Info/Xing packet is metadata, not 1152 samples of music.
  static void _validateMp3(Uint8List bytes, int rate, int frames) {
    const rates = [44100, 48000];
    const kbps = [
      0,
      32,
      40,
      48,
      56,
      64,
      80,
      96,
      112,
      128,
      160,
      192,
      224,
      256,
      320
    ];
    final data = ByteData.sublistView(bytes);
    int word(int at) => data.getUint32(at);
    var start = 0, end = bytes.length;
    if (end >= 10 && word(0) >> 8 == 0x494433) {
      if (bytes[3] < 2 || bytes[3] > 4) _invalid();
      var length = 0;
      for (var i = 6; i < 10; i++) {
        if (bytes[i] >= 128) _invalid();
        length = (length << 7) + bytes[i];
      }
      start = 10 + length + (bytes[3] == 4 && bytes[5] & 16 != 0 ? 10 : 0);
    }
    if (end >= 128 && word(end - 128) >> 8 == 0x544147) end -= 128;
    int? declared;
    var trim = 0, packets = 0;
    for (var at = start; at < end;) {
      if (end - at < 4 ||
          bytes[at] != 255 ||
          bytes[at + 1] & 0xfe != 0xfa ||
          bytes[at + 3] >> 6 == 3) {
        _invalid();
      }
      final bitrate = bytes[at + 2] >> 4;
      final sample = (bytes[at + 2] >> 2) & 3;
      if (bitrate == 0 ||
          bitrate >= kbps.length ||
          sample >= rates.length ||
          rates[sample] != rate) {
        _invalid();
      }
      final next =
          at + (144000 * kbps[bitrate] ~/ rate) + ((bytes[at + 2] >> 1) & 1);
      if (next > end) _invalid();
      final xing = at + 36;
      if (at == start &&
          (word(xing) == 0x58696e67 || word(xing) == 0x496e666f)) {
        final flags = word(xing + 4);
        var cursor = xing + 8;
        if (flags & 1 != 0) {
          declared = word(cursor);
          cursor += 4;
        }
        if (flags & 2 != 0) cursor += 4;
        if (flags & 4 != 0) cursor += 100;
        if (flags & 8 != 0) cursor += 4;
        if (cursor > next) _invalid();
        if (cursor + 24 <= next &&
            [0x4c414d45, 0x4c617663, 0x4c617666].contains(word(cursor))) {
          final gapless = word(cursor + 20) & 0xffffff;
          trim = (gapless >> 12) + (gapless & 0xfff);
        }
      } else {
        packets++;
      }
      at = next;
    }
    if (packets == 0 ||
        (declared != null && declared != packets) ||
        packets * 1152 - trim != frames) {
      _invalid();
    }
  }
}
