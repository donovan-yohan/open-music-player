import 'dart:io';
import 'dart:typed_data';

import '../cache/playback_cache_manager.dart';

typedef SignedQueueExtent = ({int rateHz, int frames});

/// The exact cache row selects the bytes; catalog time never qualifies them.
/// Runner separately checks the decoder extent after opening these bytes.
Future<SignedQueueExtent?> readSignedQueueWaveExtent(
    PlaybackCacheLease pin) async {
  final file = File(pin.localPath);
  RandomAccessFile? input;
  try {
    if (await file.resolveSymbolicLinks() != pin.localPath ||
        await file.length() != pin.sizeBytes) {
      return null;
    }
    input = await file.open();
    final riff = await input.read(12);
    if (riff.length != 12 ||
        _fourCc(riff, 0) != 'RIFF' ||
        _fourCc(riff, 8) != 'WAVE' ||
        ByteData.sublistView(riff).getUint32(4, Endian.little) !=
            pin.sizeBytes - 8) {
      return null;
    }
    int? rate, align, byteCount;
    var offset = 12;
    // A bounded header walk; no PCM is copied and giant metadata is skipped.
    for (var chunks = 0; offset < pin.sizeBytes && chunks < 256; chunks++) {
      await input.setPosition(offset);
      final header = await input.read(8);
      if (header.length != 8) return null;
      final length = ByteData.sublistView(header).getUint32(4, Endian.little);
      offset += 8 + length + (length.isOdd ? 1 : 0);
      if (offset > pin.sizeBytes) return null;
      switch (_fourCc(header, 0)) {
        case 'fmt ':
          if (rate != null || (length != 16 && length != 18)) return null;
          final raw = await input.read(length);
          if (raw.length != length) return null;
          final fields = ByteData.sublistView(raw);
          final encoding = fields.getUint16(0, Endian.little);
          final channels = fields.getUint16(2, Endian.little);
          final hz = fields.getUint32(4, Endian.little);
          final bytesPerSecond = fields.getUint32(8, Endian.little);
          final block = fields.getUint16(12, Endian.little);
          final bits = fields.getUint16(14, Endian.little);
          if (!(encoding == 1 && const {8, 16, 24, 32}.contains(bits) ||
                  encoding == 3 && bits == 32) ||
              (length == 18 && fields.getUint16(16, Endian.little) != 0) ||
              (channels != 1 && channels != 2) ||
              hz < 8000 ||
              hz > 192000 ||
              block != channels * (bits ~/ 8) ||
              bytesPerSecond != hz * block) {
            return null;
          }
          rate = hz;
          align = block;
        case 'data':
          if (byteCount != null || rate == null || length == 0) return null;
          byteCount = length;
      }
    }
    if (offset != pin.sizeBytes ||
        rate == null ||
        align == null ||
        byteCount == null ||
        byteCount % align != 0) {
      return null;
    }
    return (rateHz: rate, frames: byteCount ~/ align);
  } on FileSystemException {
    return null;
  } finally {
    await input?.close();
  }
}

String _fourCc(Uint8List bytes, int offset) =>
    String.fromCharCodes(bytes, offset, offset + 4);
