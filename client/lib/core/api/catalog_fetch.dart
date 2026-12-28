import 'dart:typed_data';
import 'package:dio/dio.dart';

Future<ResponseBody> fetchCatalog(
        HttpClientAdapter inner,
        RequestOptions options,
        Stream<Uint8List>? request,
        Future<void>? cancel,
        void Function() verify) =>
    inner.fetch(options, request, cancel);

({Uri uri, void Function() retire})? temporaryCatalogUrl(Uint8List data) =>
    null;
