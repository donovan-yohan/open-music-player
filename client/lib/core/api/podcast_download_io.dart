import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'catalog_api.dart';

bool get canDownloadPodcasts =>
    Platform.isMacOS || Platform.isLinux || Platform.isWindows;

Future<String> downloadPodcast(PodcastEpisode episode, CancelToken cancel,
    {Directory? downloads}) async {
  void check() {
    if (!episode.current || cancel.isCancelled) {
      throw StateError('Download cancelled');
    }
  }

  check();
  final dir = downloads ?? await getDownloadsDirectory();
  if (!canDownloadPodcasts || dir == null || !await dir.exists()) {
    throw const FileSystemException('Downloads unavailable');
  }
  check();
  final stage = await dir.createTemp('.soundq-');
  try {
    final file = File(p.join(stage.path, 'episode.part'));
    final sink = await file.open(mode: FileMode.writeOnly);
    try {
      check();
      await episode.writeAudio(cancel, (bytes) async {
        await sink.writeFrom(bytes);
      });
      await sink.flush();
    } finally {
      await sink.close();
    }
    check();
    final ext = switch (episode.mediaType) {
      'audio/mpeg' => 'mp3',
      'audio/mp4' => 'm4a',
      'audio/ogg' => 'ogg',
      _ => throw const FormatException()
    };
    final safe = '${episode.show} - ${episode.title}'
        .replaceAll(RegExp(r'[^\p{L}\p{N}()_-]+', unicode: true), ' ')
        .trim();
    final base =
        'Podcast ${String.fromCharCodes(safe.runes.take(48))} ${episode.id.substring(0, 8)}';
    for (var i = 1; i <= 100; i++) {
      final name = i == 1 ? '$base.$ext' : '$base ($i).$ext';
      final target = p.join(dir.path, name);
      if (_publish(file.path, target)) return name;
      if (FileSystemEntity.typeSync(target, followLinks: false) ==
          FileSystemEntityType.notFound) {
        break;
      }
    }
    throw const FileSystemException('Could not save episode');
  } finally {
    await stage.delete(recursive: true);
  }
}

// File.rename can overwrite a concurrent writer. Link the closed, complete
// file into Downloads in one no-replace operation, or fail closed.
bool _publish(String source, String target) {
  final windows = Platform.isWindows;
  final system =
      windows ? DynamicLibrary.open('ucrtbase.dll') : DynamicLibrary.process();
  final alloc = system.lookupFunction<Pointer<Uint8> Function(Size),
      Pointer<Uint8> Function(int)>('malloc');
  final free = system.lookupFunction<Void Function(Pointer<Uint8>),
      void Function(Pointer<Uint8>)>('free');
  Uint8List encode(String path) => windows
      ? Uint16List.fromList([...path.codeUnits, 0]).buffer.asUint8List()
      : utf8.encode('$path\x00');
  final from = encode(source), to = encode(target);
  final a = alloc(from.length + to.length);
  if (a == nullptr) throw StateError('Allocation failed');
  try {
    final b = a + from.length;
    a.asTypedList(from.length).setAll(0, from);
    b.asTypedList(to.length).setAll(0, to);
    if (windows) {
      final link = DynamicLibrary.open('kernel32.dll').lookupFunction<
          Int32 Function(Pointer<Uint8>, Pointer<Uint8>, Pointer<Void>),
          int Function(Pointer<Uint8>, Pointer<Uint8>,
              Pointer<Void>)>('CreateHardLinkW');
      return link(b, a, nullptr) != 0;
    }
    final link = system.lookupFunction<
        Int32 Function(Pointer<Uint8>, Pointer<Uint8>),
        int Function(Pointer<Uint8>, Pointer<Uint8>)>('link');
    return link(a, b) == 0;
  } finally {
    free(a);
  }
}
