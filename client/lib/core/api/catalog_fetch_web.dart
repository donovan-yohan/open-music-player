import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:dio/browser.dart';
import 'package:dio/dio.dart';
import 'package:web/web.dart' as web;

/// just_audio keeps a registry of its sources until the player is disposed.
/// Never register an embedded data URI there: revoke this object on handback.
({Uri uri, void Function() retire})? temporaryCatalogUrl(Uint8List data) {
  final blob =
      web.Blob([data.toJS].toJS, web.BlobPropertyBag(type: 'audio/mpeg'));
  final url = web.URL.createObjectURL(blob);
  return (uri: Uri.parse(url), retire: () => web.URL.revokeObjectURL(url));
}

/// Dio's browser XHR adapter follows redirects before callers can inspect them
/// and buffers the entire body. Keep Dio's auth/refresh/dispatch checks but use
/// Fetch at that adapter seam for the single-origin catalog contract.
Future<ResponseBody> fetchCatalog(
    HttpClientAdapter inner,
    RequestOptions options,
    Stream<Uint8List>? request,
    Future<void>? cancel,
    void Function() verify) async {
  if (inner is! BrowserHttpClientAdapter) {
    return inner.fetch(options, request, cancel);
  }
  final abort = web.AbortController();
  unawaited(cancel?.then((_) => abort.abort()));
  final headers = web.Headers();
  options.headers.forEach((name, value) {
    if (name.toLowerCase() != 'content-length' && value != null) {
      headers.set(name, value.toString());
    }
  });
  final payload = BytesBuilder(copy: false);
  if (request != null) {
    await for (final chunk in request) {
      payload.add(chunk);
    }
  }
  final init = web.RequestInit(
      method: options.method,
      headers: headers,
      redirect: 'error',
      cache: 'no-store',
      referrerPolicy: 'no-referrer',
      credentials: 'omit',
      signal: abort.signal,
      body: request == null ? null : payload.takeBytes().toJS);
  verify();
  if (abort.signal.aborted) {
    throw DioException(requestOptions: options, type: DioExceptionType.cancel);
  }
  // Fetch resolves at response headers, not at socket connection. A recording
  // can still be preparing after the connection has already succeeded.
  // So can a page of music, while MusicBrainz is busy.
  final headerTimeout = (const [
        '/catalog/recordings/',
        '/discover/',
        '/albums/',
        '/release-groups/'
      ].any(options.path.startsWith)
          ? options.receiveTimeout
          : options.connectTimeout) ??
      const Duration(seconds: 10);
  final response = await web.window
      .fetch(options.uri.toString().toJS, init)
      .toDart
      .timeout(headerTimeout, onTimeout: () {
    abort.abort();
    throw DioException.receiveTimeout(
        timeout: headerTimeout, requestOptions: options);
  });
  final body = response.body;
  Stream<Uint8List> chunks() async* {
    if (body == null) return;
    final reader = web.ReadableStreamDefaultReader(body);
    try {
      while (true) {
        final packet = await reader.read().toDart;
        if (packet.done) return;
        yield (packet.value as JSUint8Array).toDart;
      }
    } finally {
      reader.releaseLock();
    }
  }

  return ResponseBody(chunks(), response.status,
      isRedirect: response.redirected,
      onClose: () => abort.abort(),
      headers: {
        for (final name in const [
          'content-type',
          'content-length',
          'content-range',
          'content-encoding',
          'cache-control',
          'x-soundq-preview-sample-rate',
          'x-soundq-preview-frames',
          'x-soundq-preview-length',
          'x-soundq-recording-id',
          'x-request-id',
          'x-soundq-sources',
          'x-soundq-source-id'
        ])
          if (response.headers.get(name) case final String value) name: [value],
      });
}
