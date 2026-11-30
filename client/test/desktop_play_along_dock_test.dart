import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/features/desktop/desktop_listening_shell.dart';

void main() {
  testWidgets('Play Along dock keeps the route mounted and dock centered',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const route = ValueKey('test-route');
    const dock = ValueKey('test-play-along');
    const transport = ValueKey('test-transport');
    final routeInput = find.byKey(route);
    final dockView = find.byKey(dock);
    final transportView = find.byKey(transport);

    Future<void> mount(Size size, {bool open = true}) async {
      tester.view.physicalSize = size;
      await tester.pumpWidget(MaterialApp(
        home: DesktopListeningShell(
          miniPlayer: const SizedBox(
            key: transport,
            height: 100,
            width: double.infinity,
          ),
          playAlong: open ? const SizedBox.expand(key: dock) : null,
          compact: size.width < 1200,
          selectedIndex: 2,
          onDestinationSelected: (_) {},
          child: const Align(
            alignment: Alignment.topCenter,
            child: TextField(key: route),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.getRect(transportView),
          Rect.fromLTWH(0, size.height - 100, size.width, 100));
    }

    await mount(const Size(1440, 900), open: false);
    final routeState = tester.state(routeInput);
    await tester.enterText(routeInput, 'retained Library query');
    await mount(const Size(1440, 900));
    expect(tester.getRect(dockView), const Rect.fromLTWH(1008, 0, 432, 800));
    expect(tester.state(routeInput), same(routeState));
    expect(find.text('retained Library query'), findsOneWidget);

    await mount(const Size(1024, 650));
    expect(tester.getRect(dockView), const Rect.fromLTWH(688, 0, 336, 550));
    expect(tester.state(routeInput), same(routeState));

    await mount(const Size(960, 600));
    expect(dockView, findsNothing);
    expect(tester.state(routeInput), same(routeState));
    await mount(const Size(1440, 510));
    expect(dockView, findsNothing);
    expect(find.text('retained Library query'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
