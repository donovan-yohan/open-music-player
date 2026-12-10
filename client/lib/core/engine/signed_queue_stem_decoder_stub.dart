import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;

import '../stems/prepared_stem_assets.dart' show PreparedStemLease;

/// Only the decoder surface consumed by signed Queue DJ. Unsupported targets
/// cannot acquire a decoder, retain a lease, or return a silent PCM window.
abstract interface class NativeStemDecoder {
  factory NativeStemDecoder({
    required PreparedStemLease lease,
    required String libraryPath,
    required int maxWindowFrames,
    CancelToken? cancelToken,
  }) =>
      throw UnsupportedError('Native prepared stems are not supported on web.');

  Future<void> get ready;
  Future<DecodedStemWindow> readWindow({
    required int sourceStartFrame,
    required int frameCount,
    CancelToken? cancelToken,
  });
  Future<void> close();
}

abstract interface class DecodedStemWindow {
  int get sourceStartFrame;
  int get frameCount;
  Map<String, Float32List> get channels;
  void release();
}
