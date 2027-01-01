import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'context_radio_test.dart' show owned, ranked, stream;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final action in [
    'next',
    'bulk',
    'late',
    'exit',
    'replace',
    'account',
    'audition',
    'prequeued'
  ]) {
    test('manual edits during returned Play: $action', () async {
      const deadline = Duration(seconds: 3);
      final loading = Completer<void>(), loaded = Completer<void>();
      final playing = Completer<void>(), played = Completer<void>();
      final signing = Completer<void>(), signed = Completer<void>();
      final f = CatalogPlaybackFixture(
          remote: true,
          override: (o) async {
            if (o.path == '/radio/recommendations') {
              return jsonReply(ranked([stream(), owned(11)]));
            }
            if (o.path == '/playback/urls' && o.data['trackIds'].contains(10)) {
              signing.complete();
              if (action != 'bulk') await signed.future;
            }
            return null;
          })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.contextRadio);
      await p.playQueue([local(7)]);
      f.advance(60001);
      await pumpEventQueue();
      expect(p.currentItem?.id, 'catalog:$songId');
      final before = f.plays.length;
      Uri url(int id) => Uri.parse('https://fixture.invalid/$id.mp3');
      f.sourceLoadGate = (source) async {
        if (source != url(11) || loading.isCompleted) return;
        loading.complete();
        await loaded.future;
      };
      f.sourcePlayGate = (source) async {
        if (source != url(9) || playing.isCompleted) return;
        playing.complete();
        await played.future;
      };
      final prequeued = action == 'prequeued';
      if (prequeued) await p.playNext(local(9));
      final skip = p.skipToNext();
      try {
        if (!prequeued) {
          await loading.future.timeout(deadline);
          final first = p.playNext(local(9));
          loaded.complete();
          await first.timeout(deadline);
        }
        await playing.future.timeout(deadline);
        expect(f.plays.skip(before), [url(9)]);
        if (action == 'next') {
          final second = p.playNext(local(10));
          signed.complete();
          await pumpEventQueue();
          played.complete();
          await second.timeout(deadline);
        } else {
          final second = p.enqueueAll([local(9), local(10), local(10)]);
          final third =
              action == 'bulk' ? p.enqueueAll([local(10), local(12)]) : null;
          final priority = action == 'bulk' ? p.playNext(local(14)) : null;
          await signing.future.timeout(deadline);
          await pumpEventQueue();
          final cancel = switch (action) {
            'exit' => p.leaveCatalog(),
            'prequeued' => p.leaveCatalog(),
            'audition' =>
              p.playCatalogSong(await f.seed(), current: () => true),
            'replace' => p.playQueue([local(13)]),
            'account' => p.retireAccount(),
            _ => null,
          };
          played.complete();
          await cancel?.timeout(deadline);
          await pumpEventQueue();
          signed.complete();
          expect(await second.timeout(deadline), cancel == null ? 1 : 0);
          if (third != null) expect(await third.timeout(deadline), 1);
          await priority?.timeout(deadline);
          if (cancel != null) {
            await skip.timeout(deadline);
            expect(p.queue.map((i) => i.id), isNot(contains('10')));
            expect(f.plays.skip(before), isNot(contains(url(10))));
            if (action == 'replace') expect(p.currentItem?.id, '13');
            if (action == 'audition') {
              expect(p.currentItem?.id, 'catalog:$songId');
              expect(p.isQueueRadioLoan, isFalse);
              await p.leaveCatalog();
              expect(p.queue.map((i) => i.id), ['7', '9']);
            }
            if (action == 'account') expect(p.queue, isEmpty);
            return;
          }
        }
        await skip.timeout(deadline);
        final manual = [
          9,
          if (action == 'bulk') 14,
          10,
          if (action == 'bulk') 12
        ];
        expect(p.queue.map((i) => i.id), ['7', ...manual.map((i) => '$i')]);
        for (final id in manual) {
          expect(p.currentItem?.id, '$id');
          f.advance(60001);
          await pumpEventQueue();
        }
        expect(f.plays.skip(before), [...manual.map(url), url(11)]);
      } finally {
        for (final gate in [loaded, played, signed]) {
          if (!gate.isCompleted) gate.complete();
        }
      }
    });
  }
}
