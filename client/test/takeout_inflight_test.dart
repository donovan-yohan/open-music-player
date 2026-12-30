import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'catalog_journey_test.dart' show capture, finish, mount, tap;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';
import 'taste_api_test.dart' show status;

const _picks = '/me/discovery/picks';
const _taste = '/me/discovery/taste/imports';
const _empty = {
  'revision': songId,
  'status': 'no_catalog',
  'source': 'none',
  'songs': [],
  'releases': [],
};
final _mac = TargetPlatformVariant.only(TargetPlatform.macOS);

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('typing and clearing a search preserves the daily lookup',
      (tester) async {
    final release = Completer<void>();
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path == '/catalog/releases' || o.path == '/catalog/search') {
        return oldCatalogRoute();
      }
      if (o.path == '/discovery/search') return jsonReply({'results': []});
      if (o.path != _picks) return null;
      await release.future;
      return jsonReply({
        ..._empty,
        'status': 'ready',
        'source': 'musicbrainz',
        'songs': [song(source: null, title: 'Daily result')],
      });
    });
    await mount(tester, f, width: 960);
    try {
      final reads = f.wire.requests.where((o) => o.path == _picks);
      final pending = reads.single;
      await tester.enterText(find.byType(TextField), 'circuit');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(find.text('Checking recommendations…'), findsNothing);
      expect(pending.cancelToken!.isCancelled, isFalse);
      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();
      expect(reads, hasLength(1));
      release.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('Daily result'), findsOneWidget);
      await tap(tester, find.byTooltip('Refresh recommendations'));
      expect(reads, hasLength(2));
    } finally {
      if (!release.isCompleted) release.complete();
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets('a reopened lookup reads back before offering another write',
      (tester) async {
    final release = Completer<void>();
    var lostRead = false;
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path == _picks) return jsonReply(_empty);
      if (o.path == _taste) {
        if (release.isCompleted && !lostRead) {
          lostRead = true;
          return jsonReply({}, 503);
        }
        return jsonReply(release.isCompleted
            ? status(revision: nextId, saved: true, linked: 1)
            : status(revision: songId, saved: true, canMatch: true));
      }
      if (o.path != '$_taste/match') return null;
      await release.future;
      return jsonReply(status(revision: nextId, saved: true, linked: 1));
    });
    await mount(tester, f, width: 960);
    try {
      await startMatch(tester, f, reopen: true);
      release.complete();
      await tester.pumpAndSettle();
      expect(lostRead, isTrue);
      expect(find.text('Review artist matching'), findsNothing);
      await tap(tester, find.text('Check status'));
      expect(find.text('Turn off matching'), findsOneWidget);
      expect(f.wire.requests.where((o) => o.method == 'POST'), hasLength(1));
    } finally {
      if (!release.isCompleted) release.complete();
      await finish(tester, f);
    }
  }, variant: _mac);

  testWidgets('a match that commits before withdrawal needs a fresh decision',
      (tester) async {
    final release = Completer<void>();
    final linked = status(revision: nextId, saved: true, linked: 1);
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path == _picks) return jsonReply(_empty);
      if (o.path == _taste) {
        return jsonReply(release.isCompleted
            ? linked
            : status(revision: songId, saved: true, canMatch: true));
      }
      if (o.path != '$_taste/match') return null;
      if (o.data['enabled'] == true) {
        await release.future;
        return jsonReply(linked);
      }
      release.complete();
      return jsonReply({'code': 'TASTE_CHANGED'}, 409);
    });
    await mount(tester, f, width: 960);
    try {
      await startMatch(tester, f, reopen: false);
      await tap(tester, find.text('Turn off matching'));
      expect(find.text('Artist matching is off.'), findsNothing);
      expect(find.textContaining('Could not confirm'), findsOneWidget);
      await tap(tester, find.text('Check status'));
      expect(find.text('Turn off matching'), findsOneWidget);
      expect(f.wire.requests.where((o) => o.method == 'POST'), hasLength(2));
    } finally {
      if (!release.isCompleted) release.complete();
      await finish(tester, f);
    }
  }, variant: _mac);

  for (final reopen in [false, true]) {
    testWidgets('withdraw during artist lookup (reopen: $reopen)',
        (tester) async {
      final enable = Completer<void>(), disable = Completer<void>();
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path == _picks) return jsonReply(_empty);
        if (o.path == _taste) {
          return jsonReply(
              status(revision: songId, saved: true, canMatch: true));
        }
        if (o.path != '$_taste/match') return null;
        if (o.data['enabled'] == true) {
          await enable.future;
          return jsonReply({'code': 'SELECTION_CHANGED'}, 409);
        }
        await disable.future;
        return jsonReply(status(revision: nextId, saved: true, canMatch: true));
      });
      await mount(tester, f, width: 960);
      try {
        final writes = f.wire.requests.where((o) => o.method == 'POST');
        await startMatch(tester, f, reopen: reopen);
        if (!reopen) await capture(tester, 'mac-withdraw');
        await dispatch(tester, f, 'Turn off matching', 2);
        expect(writes.last.path, '$_taste/match');
        expect(writes.last.data, {'revision': songId, 'enabled': false});
        if (reopen) {
          disable.complete();
          await tester.pumpAndSettle();
          enable.complete();
        } else {
          enable.complete();
          await tester.pump();
          expect(find.text('Check status'), findsNothing);
          expect(find.text('Artist matching is off.'), findsNothing);
          expect(find.text('Review artist matching'), findsNothing);
          disable.complete();
        }
        await tester.pumpAndSettle();
        expect(find.text('Artist matching is off.'), findsOneWidget);
        expect(find.text('Review artist matching'), findsOneWidget);
        expect(find.text('Check status'), findsNothing);
        expect(writes, hasLength(2));
      } finally {
        if (!enable.isCompleted) enable.complete();
        if (!disable.isCompleted) disable.complete();
        await finish(tester, f);
      }
    }, variant: _mac);
  }
}

Future<void> dispatch(WidgetTester tester, CatalogPlaybackFixture f,
    String label, int count) async {
  final writes = f.wire.requests.where((o) => o.method == 'POST');
  await tester.tap(find.text(label));
  for (var i = 0; i < 10 && writes.length < count; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(writes, hasLength(count));
}

Future<void> startMatch(WidgetTester tester, CatalogPlaybackFixture f,
    {required bool reopen}) async {
  await tap(tester, find.text('Manage preferences'));
  await tap(tester, find.text('Review artist matching'));
  await dispatch(tester, f, 'Match artists', 1);
  final write = f.wire.requests.singleWhere((o) => o.method == 'POST');
  expect(write.path, '$_taste/match');
  expect(write.data, {'revision': songId, 'enabled': true});
  if (reopen) {
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Manage preferences'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
  }
  expect(find.text('Review artist matching'), findsNothing);
  expect(find.text('Turn off matching').hitTestable(), findsOneWidget);
}
