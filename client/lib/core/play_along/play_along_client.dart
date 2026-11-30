import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpException, SocketException;
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../api/api_client.dart';
import '../audio/playback_state.dart';
import 'play_along_document.dart';

export 'play_along_document.dart';

/// A document can only be attached while the exact captured source survives.
final class PlayAlongRead {
  const PlayAlongRead._(this.source, this.document);
  final ActivePlayAlongSource source;
  final PlayAlongDocument document;

  PlayAlongRead retainLyricsFrom(PlayAlongRead previous) => source.isCurrent &&
          source.sameLifetime(previous.source)
      ? PlayAlongRead._(source, document.retainLyricsFrom(previous.document))
      : this;

  /// Seek a shown cue explicitly, never on position updates.
  Future<bool> seek(Duration position, {bool Function()? stillCurrent}) =>
      position < Duration(milliseconds: document.durationMs)
          ? source.seek(position, stillCurrent: stillCurrent)
          : Future.value(false);
}

/// Bounded authenticated I/O. The panel owns when to read, resolve, poll, or
/// explicitly submit; this API never subscribes to the position stream.
final class PlayAlongClient {
  const PlayAlongClient(this._api);

  final ApiClient _api;
  static const _deadline = Duration(seconds: 12);
  static const _successLimit = 2000000;
  static const _errorLimit = 1024;

  Future<PlayAlongRead> read(ActivePlayAlongSource source,
          {bool Function()? stillCurrent}) =>
      _read(source, false, stillCurrent);

  Future<PlayAlongRead> resolveLyrics(ActivePlayAlongSource source,
          {bool Function()? stillCurrent}) =>
      _read(source, true, stillCurrent);

  Future<PlayAlongRead> _read(ActivePlayAlongSource source, bool resolve,
      bool Function()? stillCurrent) async {
    final valid = _admission(source, stillCurrent);
    final reply = await _request(source, valid, resolve: resolve);
    _requireCurrent(valid);
    if (reply.status != 200) _throwWireFailure(reply);
    final document = PlayAlongDocument.fromJson(reply.body,
        trackId: source.trackId, expectedSourceRevision: source.sourceRevision);
    return PlayAlongRead._(source, document);
  }

  /// The POST returns an admission receipt only, never displayable segments.
  Future<ChordRequestReceipt> requestChords(ActivePlayAlongSource source,
      {bool Function()? stillCurrent}) async {
    final valid = _admission(source, stillCurrent);
    final reply = await _request(source, valid, write: true);
    _requireCurrent(valid);
    if (reply.status == 503 && reply.body['code'] == 'CHORD_WORKER_BUSY') {
      final seconds = int.tryParse(reply.retryAfter ?? '');
      if (seconds != null &&
          seconds >= 1 &&
          seconds <= 120 &&
          reply.retryAfter == seconds.toString()) {
        return ChordRequestReceipt.busy(Duration(seconds: seconds));
      }
    }
    if (reply.status != 200 && reply.status != 202) _throwWireFailure(reply);
    return ChordRequestReceipt.fromJson(reply.status, reply.body);
  }

  bool Function() _admission(
          ActivePlayAlongSource source, bool Function()? visit) =>
      () =>
          _api.acceptsAuthSession(source.authScope) &&
          source.isCurrent &&
          (visit?.call() ?? true);

  void _requireCurrent(bool Function() valid) {
    if (!valid()) throw const PlayAlongException(PlayAlongFailure.retired);
  }

  Future<_PlayAlongReply> _request(
      ActivePlayAlongSource source, bool Function() valid,
      {bool resolve = false, bool write = false}) async {
    _requireCurrent(valid);
    final token = CancelToken();
    final timer = Timer(_deadline, () => token.cancel());
    try {
      Response<ResponseBody> response;
      try {
        response = await _api.sessionRequest<ResponseBody>(source.authScope,
            '/tracks/${source.trackId}/play-along${write ? '/chords' : ''}',
            method: write ? 'POST' : 'GET',
            data: write ? {'source_revision': source.sourceRevision} : null,
            queryParameters: resolve
                ? {
                    'lyrics': 'resolve',
                    'source_revision': source.sourceRevision,
                  }
                : null,
            stillCurrent: valid,
            responseType: ResponseType.stream,
            followRedirects: false,
            retryAuthentication: !write,
            cancelToken: token);
      } on DioException catch (error) {
        _requireCurrent(valid);
        final reply = error.response;
        if (reply == null || reply.data is! ResponseBody) {
          throw const PlayAlongException(PlayAlongFailure.service);
        }
        // Fallible response body remains bounded even on server errors.
        final status = reply.statusCode ?? 0;
        final data =
            await _errorBody(reply.data as ResponseBody, reply.headers, valid);
        _requireCurrent(valid);
        return _PlayAlongReply(
            status, data, _singleHeader(reply.headers, 'retry-after'));
      }
      _requireCurrent(valid);
      final status = response.statusCode ?? 0;
      if ((status != 200 && (!write || status != 202)) ||
          !_jsonType(response.headers) ||
          !_privateNoStore(response.headers) ||
          response.data == null) {
        throw const PlayAlongException(PlayAlongFailure.invalidResponse);
      }
      final body = await _readJson(response.data!, _successLimit, valid);
      _requireCurrent(valid);
      return _PlayAlongReply(status, body, null);
    } on FormatException {
      _requireCurrent(valid);
      throw const PlayAlongException(PlayAlongFailure.invalidResponse);
    } on DioException {
      _requireCurrent(valid);
      throw const PlayAlongException(PlayAlongFailure.service);
    } on TimeoutException {
      _requireCurrent(valid);
      throw const PlayAlongException(PlayAlongFailure.service);
    } finally {
      timer.cancel();
      if (!token.isCancelled) token.cancel();
    }
  }

  Future<Map<String, dynamic>> _errorBody(
      ResponseBody body, Headers headers, bool Function() valid) async {
    if (!_jsonType(headers)) return const {};
    try {
      return await _readJson(body, _errorLimit, valid);
    } on FormatException {
      return const {};
    }
  }

  Future<Map<String, dynamic>> _readJson(
      ResponseBody response, int limit, bool Function() valid) async {
    final bytes = BytesBuilder(copy: false);
    // Dio can forward native transport errors unchanged after stream headers.
    // Classify only those body errors; JSON and programmer errors stay distinct.
    final stream = response.stream.handleError((Object error) {
      _requireCurrent(valid);
      throw const PlayAlongException(PlayAlongFailure.service);
    }, test: (error) => error is HttpException || error is SocketException);
    await for (final chunk in stream.timeout(_deadline)) {
      _requireCurrent(valid);
      if (chunk.length > limit - bytes.length) throw const FormatException();
      bytes.add(chunk);
    }
    final text = utf8.decode(bytes.takeBytes());
    _checkDepth(text);
    final value = jsonDecode(text);
    if (value is! Map<String, dynamic>) throw const FormatException();
    return value;
  }

  Never _throwWireFailure(_PlayAlongReply reply) {
    final failure = switch ((reply.status, reply.body['code'])) {
      (409, 'SOURCE_CHANGED') => PlayAlongFailure.sourceChanged,
      (404, 'PLAY_ALONG_DISABLED') => PlayAlongFailure.disabled,
      (404, _) => PlayAlongFailure.unavailable,
      _ => PlayAlongFailure.service,
    };
    throw PlayAlongException(failure);
  }
}

final class _PlayAlongReply {
  const _PlayAlongReply(this.status, this.body, this.retryAfter);
  final int status;
  final Map<String, dynamic> body;
  final String? retryAfter;
}

String? _singleHeader(Headers headers, String name) {
  final values = headers[name];
  return values != null && values.length == 1 ? values.single : null;
}

bool _jsonType(Headers headers) =>
    _singleHeader(headers, Headers.contentTypeHeader)
        ?.split(';')
        .first
        .trim()
        .toLowerCase() ==
    'application/json';

bool _privateNoStore(Headers headers) {
  final directives = (headers['cache-control'] ?? const <String>[])
      .expand((value) => value.toLowerCase().split(','))
      .map((value) => value.trim())
      .toSet();
  return directives.containsAll({'private', 'no-store'}) &&
      !directives.contains('public');
}

// Bound nesting before decoding even unexpected fields. JSON syntax is still
// validated by the decoder (including matching bracket types).
void _checkDepth(String text) {
  var depth = 0;
  var quoted = false;
  var escaped = false;
  for (final c in text.codeUnits) {
    if (quoted) {
      if (escaped) {
        escaped = false;
      } else if (c == 92) {
        escaped = true;
      } else if (c == 34) {
        quoted = false;
      }
    } else if (c == 34) {
      quoted = true;
    } else if (c == 123 || c == 91) {
      if (++depth > 12) throw const FormatException();
    } else if (c == 125 || c == 93) {
      if (--depth < 0) throw const FormatException();
    }
  }
  if (quoted || depth != 0) throw const FormatException();
}
