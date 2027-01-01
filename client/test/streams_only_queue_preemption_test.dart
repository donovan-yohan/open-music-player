import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'context_radio_test.dart' show ranked, stream;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final stage in [
    'sources',
    'load',
    'paused',
    'off',
    'deferred EOF',
    'natural EOF',
    'natural EOF Load',
    'paused and off',
    'retire',
  ]) {
    test('streams-only manual priority: $stage', () async {
      const deadline = Duration(seconds: 2);
      final entered = Completer<void>(), release = Completer<void>();
      final loading =
          const {'load', 'retire', 'natural EOF Load'}.contains(stage);
      final pausedOff = stage == 'paused and off';
      final f = CatalogPlaybackFixture(override: (o) async {
        if (o.path == '/radio/recommendations') {
          return jsonReply(ranked([
            if (o.data['excludeMbids'] == null) ...[
              stream(),
              {
                'reason': 'new_release',
                'recording': song(id: nextId, source: nextCopy)
              },
            ],
          ]));
        }
        if (!loading &&
            o.path.endsWith('$nextId/sources') &&
            !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
        return null;
      })
        ..accountId = 'A';
      addTearDown(f.dispose);
      final p = f.player
        ..setDiscoveryRadioSource(f.catalog)
        ..setEndOfQueueMode(EndOfQueueMode.discoveryRadio);
      await p.playQueue([local(7)]);
      f.advance(60001);
      await pumpEventQueue();
      f.advance(500);
      await pumpEventQueue();
      final current = p.currentItem;
      expect(current?.id, 'catalog:$songId');
      expect(f.streamed, [copyId, nextCopy]);
      final incumbent = f.plays.last;
      final before = f.plays.length;
      if (loading) {
        f.loadGate = () {
          if (!entered.isCompleted) entered.complete();
          return release.future;
        };
      }
      if (stage == 'paused') await p.pause();
      final natural = stage.startsWith('natural EOF');
      final skip = natural ? null : p.skipToNext();
      if (natural) f.advance(2401);
      Future<void>? retire;
      try {
        await entered.future.timeout(deadline);
        if (pausedOff) {
          await p.pause();
          p.setEndOfQueueMode(EndOfQueueMode.off);
          await p.enqueue(local(10));
        }
        if (stage == 'deferred EOF') {
          f.advance(2401);
          await pumpEventQueue();
          expect(p.isPlaying, isFalse);
        }
        final edit = loading ? p.enqueue(local(9)) : p.playNext(local(9));
        if (stage == 'off') p.setEndOfQueueMode(EndOfQueueMode.off);
        await edit.timeout(deadline);
        if (stage == 'retire') retire = p.retireAccount();
      } finally {
        f.loadGate = null;
        release.complete();
      }
      await skip?.timeout(deadline);
      await retire?.timeout(deadline);
      await pumpEventQueue();
      if (stage == 'retire') {
        expect(p.currentItem, isNull);
        expect(f.plays.skip(before), isEmpty);
        return;
      }
      if (!natural && stage != 'deferred EOF') {
        expect(p.currentItem, same(current));
        expect(p.radioLoan!.requests.map((row) => row.item.id),
            ['9', if (pausedOff) '10']);
        expect(p.isPlaying, stage != 'paused' && !pausedOff);
        expect(p.position, const Duration(milliseconds: 500));
        if (stage == 'paused' || pausedOff) await p.play();
        f.advance(2401);
        await pumpEventQueue();
      }
      expect(p.currentItem?.id, '9');
      expect(p.isPlaying, isTrue);
      expect(f.plays.skip(before), [
        if (stage == 'load' || stage == 'paused' || pausedOff) incumbent,
        Uri.file('/fixture/9.mp3')
      ]);
      f.advance(60001);
      await pumpEventQueue();
      if (pausedOff) {
        expect(p.currentItem?.id, '10');
        expect(p.isPlaying, isTrue);
        f.advance(60001);
        await pumpEventQueue();
      }
      final off = stage == 'off' || pausedOff;
      expect(p.currentItem?.id,
          off ? (pausedOff ? '10' : '9') : 'catalog:$nextId');
      expect(p.isPlaying, !off);
      expect(f.streamed, [copyId, nextCopy, if (!off) nextCopy]);
    });
  }
}
