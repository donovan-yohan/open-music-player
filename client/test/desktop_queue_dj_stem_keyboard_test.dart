import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/app/desktop_theme.dart';
import 'package:open_music_player/app/theme.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/auth/auth_service.dart';
import 'package:open_music_player/core/auth/auth_state.dart';
import 'package:open_music_player/core/commands/app_command.dart';
import 'package:open_music_player/core/commands/command_shortcuts.dart';
import 'package:open_music_player/core/engine/macos_signed_queue_transport.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_view.dart';
import 'package:open_music_player/features/desktop/desktop_queue_dj_visit.dart';
import 'package:provider/provider.dart';

import 'flight_theme_typography_test.dart' show loadFlightFonts;
import 'support/playback_fixtures.dart';

class _UnusedAuthService extends Fake implements AuthService {}

// Mount the product mixer and substitute only the stem visit's offer/readback.
class _StemVisit extends DesktopQueueDjVisit {
  _StemVisit(PlaybackState playback, AuthState auth)
      : super(playback, () => true, auth, () => () => true);

  bool wet = true, pending = false;
  final writes = <(DesktopDjSlot, int, double)>[];
  final gains = <(DesktopDjSlot, int), double>{};

  @override
  bool get hasStemAttempt => wet;
  @override
  bool hasStemSlot(DesktopDjSlot slot) => wet;
  @override
  double stemGain(DesktopDjSlot slot, int role) => gains[(slot, role)] ?? 1;
  @override
  ({Object generation, ValueChanged<double>? commit})? stemGainTarget(
          DesktopDjSlot slot, int role) =>
      (
        generation: (slot, role),
        commit: pending
            ? null
            : (level) {
                writes.add((slot, role, level));
                pending = true;
                notifyListeners();
              }
      );

  void acknowledge() {
    final (slot, role, level) = writes.last;
    gains[(slot, role)] = level;
    pending = false;
    notifyListeners();
  }

  @override
  VoidCallback? toggleStems(observations) => () {
        wet = !wet;
        notifyListeners();
      };
}

typedef _Journey = Future<void> Function(
    _StemVisit visit, List<CommandId> global);

Future<void> _withMixer(WidgetTester tester, _Journey journey) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1440, 900);
  addTearDown(tester.view.reset);
  await loadFlightFonts(tester);
  final playback = testPlaybackState();
  final auth = AuthState(authService: _UnusedAuthService());
  final visit = _StemVisit(playback, auth);
  final global = <CommandId>[];
  try {
    await tester.pumpWidget(ChangeNotifierProvider<PlaybackState>.value(
      value: playback,
      child: MaterialApp(
          theme: SoundQDesktopTheme.apply(AppTheme.darkTheme),
          home: Scaffold(
              body: Shortcuts(
                  shortcuts: commandShortcutMap(TargetPlatform.macOS),
                  child: Actions(
                    actions: {
                      CommandIntent:
                          CallbackAction<CommandIntent>(onInvoke: (intent) {
                        global.add(intent.id);
                        return null;
                      })
                    },
                    child: ListenableBuilder(
                        listenable: visit,
                        builder: (_, __) => DesktopQueueDjView(
                            visit: visit, onRail: null, onList: () {})),
                  )))),
    ));
    await journey(visit, global);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    visit.dispose();
    auth.dispose();
    await disposeTestPlaybackState(playback, tester: tester);
  }
}

Finder _knob(String name) => find.byKey(ValueKey('queue_dj_stem_$name'));
bool _focused(WidgetTester tester, Finder knob) =>
    tester.getSemantics(knob).flagsCollection.isFocused == ui.Tristate.isTrue;

void main() {
  final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
  testWidgets('Tab reaches a role and gain ACK keeps its keyboard focus',
      (tester) async {
    await _withMixer(tester, (visit, global) async {
      final vocals = _knob('a_vocals');
      Focus.of(tester.element(find.text('Original Mix'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(_focused(tester, vocals), isTrue);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(visit.writes, [(DesktopDjSlot.a, 0, .9)]);
      expect(tester.getSemantics(vocals).value, '100%');
      final busy = tester.getSemantics(vocals).getSemanticsData();
      for (final action in [
        ui.SemanticsAction.increase,
        ui.SemanticsAction.decrease,
        ui.SemanticsAction.tap
      ]) {
        expect(busy.hasAction(action), isFalse);
      }
      for (final key in [
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.home,
        LogicalKeyboardKey.end,
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.numpadEnter
      ]) {
        await tester.sendKeyEvent(key);
      }
      await tester.tap(vocals);
      expect(visit.writes, hasLength(1));
      visit.acknowledge();
      await tester.pump();
      expect(_focused(tester, vocals), isTrue);
      expect(tester.getSemantics(vocals).value, '90%');
      // While a write is outstanding the whole bank is skipped, but the
      // Original Mix exit must remain reachable by ordinary keyboard input.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(
          Focus.of(tester.element(find.text('Original Mix'))).hasPrimaryFocus,
          isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(vocals, findsNothing);
      expect(find.byKey(const ValueKey('queue_dj_eq_A_High')), findsOneWidget);
      expect(
          visit.writes, [(DesktopDjSlot.a, 0, .9), (DesktopDjSlot.a, 0, 1.0)]);
    });
  }, variant: macOS);

  testWidgets(
      'Both decks are traversable; bounded role keys leave transport shortcuts alone',
      (tester) async {
    await _withMixer(tester, (visit, global) async {
      Focus.of(tester.element(find.text('Original Mix'))).requestFocus();
      await tester.pump();
      for (final role in signedQueueStemRoles) {
        for (final side in ['a', 'b']) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          expect(_focused(tester, _knob('${side}_$role')), isTrue,
              reason: '$side $role');
        }
      }
      final last = _knob('b_perc');
      for (final (key, expected) in [
        (LogicalKeyboardKey.arrowUp, 1.0),
        (LogicalKeyboardKey.home, 0.0),
        (LogicalKeyboardKey.arrowDown, 0.0),
        (LogicalKeyboardKey.arrowRight, .1),
        (LogicalKeyboardKey.enter, 1.0),
        (LogicalKeyboardKey.arrowLeft, .9),
        (LogicalKeyboardKey.numpadEnter, 1.0),
        (LogicalKeyboardKey.home, 0.0),
        (LogicalKeyboardKey.end, 1.0),
      ]) {
        final before = visit.writes.length;
        await tester.sendKeyEvent(key);
        expect(visit.writes.skip(before), [(DesktopDjSlot.b, 4, expected)]);
        visit.acknowledge();
        await tester.pump();
        expect(tester.getSemantics(last).value, '${(expected * 100).round()}%');
      }
      // A displayed 0% must be an actual cut: the next tap restores unity.
      for (var i = 0; i < 10; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        visit.acknowledge();
        await tester.pump();
      }
      expect(visit.writes.last, (DesktopDjSlot.b, 4, 0.0));
      await tester.tap(last);
      expect(visit.writes.last, (DesktopDjSlot.b, 4, 1.0));
      visit.acknowledge();
      await tester.pump();
      final before = visit.writes.length;
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(global, [
        CommandId.playPauseToggle,
        CommandId.previous,
        CommandId.seekForward,
        CommandId.back
      ]);
      expect(visit.writes, hasLength(before));
    });
  }, variant: macOS);

  testWidgets(
      'Pointer focus, semantic adjustments and Original Mix keep their own actions',
      (tester) async {
    await _withMixer(tester, (visit, global) async {
      final bass = _knob('b_bass');
      final point = tester.getCenter(bass);
      Future<void> ack(double value) async {
        expect(visit.writes.last, (DesktopDjSlot.b, 2, value));
        visit.acknowledge();
        await tester.pump();
        expect(tester.getSemantics(bass).value, '${(100 * value).round()}%');
      }

      final drag = await tester.startGesture(point);
      await drag.moveBy(const Offset(-40, 0));
      await tester.pump();
      expect(_focused(tester, bass), isTrue);
      expect(visit.writes, isEmpty);
      await drag.up();
      await ack(.5);
      final held = await tester.startGesture(point);
      await held.moveBy(const Offset(35, 0));
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await ack(0);
      await held.up();
      expect(visit.writes, hasLength(2));
      final cancel = await tester.startGesture(point);
      await cancel.moveBy(const Offset(20, 0));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await cancel.up();
      expect(global, isEmpty);
      expect(visit.writes, hasLength(2));
      await tester.tap(bass);
      await ack(1);
      for (final (action, value) in [
        (ui.SemanticsAction.decrease, .9),
        (ui.SemanticsAction.increase, 1.0),
        (ui.SemanticsAction.tap, 0.0)
      ]) {
        final node = tester.getSemantics(bass);
        expect(node.getSemanticsData().hasAction(action), isTrue);
        node.owner!.performAction(node.id, action);
        await ack(value);
      }
      await tester.tap(find.text('Original Mix'));
      await tester.pump();
      expect(bass, findsNothing);
      expect(find.text('Estimated stems'), findsOneWidget);
      expect(find.byKey(const ValueKey('queue_dj_eq_B_High')), findsOneWidget);
      expect(visit.writes, hasLength(6));
    });
  }, variant: macOS);
}
