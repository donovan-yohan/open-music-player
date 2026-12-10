import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/services/stems_service.dart';
import 'package:open_music_player/core/stems/prepared_stem_assets.dart';
import 'package:open_music_player/core/stems/prepared_stem_manifest.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire, client, reply;
import 'prepared_stem_manifest_test.dart'
    show
        preparedBytes,
        preparedNow,
        preparedRoles,
        preparedSet,
        preparedSource,
        preparedStatus;

final _revision = 'c' * 64;
final _replacement = 'd' * 64;

class _Fixture {
  _Fixture() {
    wire = Wire((options) async {
      expect(options.method, 'GET');
      expect(options.uri.path, endsWith('/tracks/42/stems'));
      expect(options.headers['Authorization'], 'Bearer fixture-account');
      return onRead(options);
    });
    service = StemsService(client(storage, wire));
  }

  final storage = SecureStorage(tokenStorage: MemoryTokens());
  late final Wire wire;
  late final StemsService service;
  Future<ResponseBody> Function(RequestOptions) onRead = (options) async =>
      reply(preparedStatus()..['publicationSourceRevision'] = _revision);

  Future<void> login() => storage.saveTokens(
      accessToken: 'fixture-account', refreshToken: 'fixture-refresh');

  Future<PreparedStemManifest> read(CancelToken intent,
          {String? revision, int generation = 7, AuthSessionScope? scope}) =>
      service.getPreparedManifestForPlayback(42,
          sourceRevision: revision ?? _revision,
          expectedSourceFileHash: preparedSource,
          expectedGeneration: generation,
          originatingSession: scope ?? storage.captureSession(),
          slotIntent: intent,
          now: preparedNow);
}

void main() {
  test('generic reads keep the outer account across an asynchronous switch',
      () async {
    final storage = SecureStorage(tokenStorage: MemoryTokens());
    final wire = Wire((_) => reply(preparedStatus()));
    final api = client(storage, wire);
    final service = StemsService(api);
    final old = api.captureAuthSession();
    final switched = Completer<void>();
    final action = api.inAuthSession(old, () async {
      await switched.future;
      Future<PreparedStemManifest> read([AuthSessionScope? scope]) =>
          service.getPreparedManifest(42,
              expectedSourceFileHash: preparedSource,
              originatingSession: scope,
              now: preparedNow);
      await expectLater(read(), throwsStateError);
      expect(wire.requests, isEmpty);
      final fresh = api.captureAuthSession();
      expect((await read(fresh)).readSession, fresh);
      expect(wire.requests.single.headers['Authorization'], 'Bearer fresh');
    });
    await storage.saveTokens(accessToken: 'fresh', refreshToken: 'test');
    switched.complete();
    await action;
  });

  test('retired and foreign account scopes cannot enter the scoped wire',
      () async {
    final f = _Fixture();
    final foreign = _Fixture();
    await f.login();
    await foreign.login();
    final retired = f.storage.captureSession();
    await f.login(); // Same fixture credentials, a distinct account lifetime.
    final current = f.storage.captureSession();
    for (final scope in [retired, foreign.storage.captureSession()]) {
      await expectLater(f.read(CancelToken(), scope: scope), throwsStateError);
    }
    final revoked = CancelToken()..cancel('fixture slot already retired');
    await expectLater(
        f.read(revoked, scope: current), throwsA(isA<DioException>()));
    expect(f.wire.requests, isEmpty);
    final fresh = await f.read(CancelToken(), scope: current);
    expect(fresh.publicationSourceRevision, _revision);
    expect(f.wire.requests, hasLength(1));
  });

  test(
      'scoped read rejects absent or replaced revision without legacy fallback',
      () async {
    final f = _Fixture();
    await f.login();
    for (final echo in [null, _replacement]) {
      f.onRead = (_) async => reply(preparedStatus()
        ..addAll({if (echo != null) 'publicationSourceRevision': echo}));
      await expectLater(f.read(CancelToken()), throwsFormatException);
    }
    f.onRead = (_) async =>
        reply(preparedStatus()..['publicationSourceRevision'] = _revision);
    await expectLater(
        f.read(CancelToken(), generation: 8), throwsFormatException);
    await expectLater(
        f.read(CancelToken(), revision: '$_revision\n'), throwsFormatException);
    expect(
        f.wire.requests.map((request) => request.queryParameters),
        List.filled(3, {
          'channelSet': preparedSet,
          'includeUrls': '1',
          'sourceRevision': _revision
        }));
  });

  test('superseded in-flight scoped read cannot publish over successor',
      () async {
    final f = _Fixture();
    await f.login();
    final scope = f.storage.captureSession();
    final entered = Completer<void>();
    final release = Completer<void>();
    f.onRead = (request) async {
      if (request.queryParameters['sourceRevision'] == _revision) {
        entered.complete();
        await release.future;
      }
      return reply(preparedStatus()
        ..['publicationSourceRevision'] =
            request.queryParameters['sourceRevision']);
    };
    final previous = CancelToken();
    var settled = false;
    final pending =
        f.read(previous, scope: scope).whenComplete(() => settled = true);
    final refused = expectLater(pending, throwsA(isA<ApiException>()));
    try {
      await entered.future.timeout(const Duration(seconds: 3));
      previous.cancel('fixture slot replaced');
      final next =
          await f.read(CancelToken(), revision: _replacement, scope: scope);
      expect(next.publicationSourceRevision, _replacement);
      expect(f.wire.requests, hasLength(2));
      expect(f.wire.requests.first.cancelToken?.isCancelled, isTrue);
      expect(scope.isCurrent, isTrue);
      expect(settled, isFalse);
    } finally {
      release.complete();
      await refused;
    }
  });

  test('slot replacement during member copy cannot publish a stale lease',
      () async {
    final f = _Fixture();
    await f.login();
    final intent = CancelToken();
    final manifest = await f.read(intent);
    final root =
        await Directory.systemTemp.createTemp('prepared-playback-stems-');
    addTearDown(() => root.delete(recursive: true));
    final entered = Completer<CancelToken>();
    final release = Completer<void>();
    final calls = <String>[];
    final assets = PreparedStemAssets(
        rootDirectory: root,
        now: () => preparedNow,
        maxConcurrentAcquisitions: 1,
        maxBytes: manifest.totalBytes,
        downloader: (url, path, {cancelToken, onProgress}) async {
          final role =
              File(path).uri.pathSegments.last.replaceFirst('.opus', '');
          calls.add(role);
          if (!entered.isCompleted) {
            entered.complete(cancelToken!);
            await release.future;
          }
          await File(path).writeAsBytes(preparedBytes(role));
        });
    var settled = false;
    final pending = assets.acquire(manifest).whenComplete(() => settled = true);
    final refused = expectLater(pending, throwsStateError);
    try {
      final transfer = await entered.future.timeout(const Duration(seconds: 3));
      intent.cancel('fixture output epoch retired');
      await transfer.whenCancel.timeout(const Duration(seconds: 3));
      expect(settled, isFalse);
      // Even a legitimate fresh revision cannot steal the old writer's slot.
      f.onRead = (_) async =>
          reply(preparedStatus()..['publicationSourceRevision'] = _replacement);
      final successorIntent = CancelToken();
      final successor = await f.read(successorIntent, revision: _replacement);
      expect(successor.sourceFileHash, manifest.sourceFileHash);
      expect(successor.generation, manifest.generation);
      expect(successor.identity, isNot(manifest.identity));
      await expectLater(assets.acquire(successor), throwsStateError);
      expect(calls, ['vocals']);
      release.complete();
      await refused;
      expect(root.listSync(), isEmpty);
      await expectLater(assets.acquire(manifest), throwsStateError);
      final lease = await assets.acquire(successor);
      final retained = lease.retain();
      try {
        expect(lease.manifest.publicationSourceRevision, _replacement);
        expect(lease.files.keys, preparedRoles);
        for (final member in lease.files.entries) {
          expect(File.fromUri(member.value).readAsBytesSync(),
              preparedBytes(member.key));
        }
        expect(calls, ['vocals', ...preparedRoles]);
        successorIntent.cancel('fixture slot retired after acquisition');
        // Refusal is synchronous, before any cancellation listener runs.
        expect(() => lease.files, throwsStateError);
        expect(retained.retain, throwsStateError);
        await lease.release();
        expect(retained.directory.existsSync(), isTrue);
      } finally {
        await lease.release();
        await retained.release();
      }
      expect(root.listSync(), isEmpty);
    } finally {
      if (!release.isCompleted) release.complete();
      await refused;
    }
  });
}
