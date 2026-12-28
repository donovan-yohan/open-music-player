import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/app/app.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/auth/auth_service.dart';
import 'package:open_music_player/core/auth/auth_state.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:open_music_player/core/network/connectivity_service.dart';
import 'package:open_music_player/core/providers/settings_provider.dart';
import 'package:open_music_player/features/jam/jam_host_screen.dart';
import 'package:provider/provider.dart' as providers;
import 'package:shared_preferences/shared_preferences.dart';

import 'connect_app_composition_test.dart' show NoSharedIntent;
import 'connect_auth_scope_test.dart' show NoBiometrics;
import 'connect_service_test.dart' show deviceJson;
import 'device_presence_service_test.dart' show flush;
import 'jam_host_service_test.dart' show jamJson;
import 'support/catalog_fixture.dart';
import 'support/catalog_playback_fixture.dart';

class _Network extends ChangeNotifier implements ConnectivityService {
  @override
  bool isOnline = true;
  @override
  bool get isOffline => !isOnline;
  @override
  bool get isWifi => isOnline;
  @override
  Future<bool> checkConnectivity() async => isOnline;
  void setOnline(bool online) {
    isOnline = online;
    notifyListeners();
  }
}

void main() {
  testWidgets(
      'the app admits Discovery radio only online and outside DJ and Jam',
      (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    SharedPreferences.setMockInitialValues(
        {'app_settings': '{"endOfQueueMode":"discoveryRadio"}'});
    final preferences = await SharedPreferences.getInstance();
    final network = _Network();
    String? jam;
    final held = <int, Completer<void>>{};
    final f = CatalogPlaybackFixture(override: (o) async {
      if (o.path == '/catalog/recommendations') {
        await held[o.data['seedTrackIds'].single]?.future;
      }
      if (o.path == '/auth/login') {
        return jsonReply(
            {'accessToken': 'fixture-account', 'refreshToken': 'r'});
      }
      if (o.path.startsWith('/me/devices')) {
        return jsonReply({
          'device': {
            ...deviceJson(),
            if (o.method == 'POST') 'deviceId': o.data['deviceId'],
            'leaseExpiresAt': '2099-10-21T10:00:00Z',
          }
        }, o.method == 'POST' ? 201 : 200);
      }
      if (o.path == '/jams') jam = o.data['jamId'] as String;
      if (o.path.startsWith('/jams')) {
        return jsonReply({...jamJson(host: o.method == 'GET'), 'jamId': jam},
            o.method == 'POST' ? 201 : 200);
      }
      return null;
    })
      ..accountId = 'A';
    final auth = AuthState(
        authService: AuthService(
            api: f.wire.api,
            storage: f.wire.storage,
            biometricUnlockService: NoBiometrics()));
    final login =
        auth.login(email: 'fixture@example.test', password: 'fixture');
    await flush(tester);
    expect(await login, isTrue);
    final p = f.player;
    final app = OpenMusicPlayerApp(
        apiClient: f.wire.api,
        authState: auth,
        playbackState: p,
        sharedIntentReceiver: NoSharedIntent());
    app.router.go('/share');
    await tester.pumpWidget(ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(preferences)],
        child: providers.ChangeNotifierProvider<ConnectivityService>.value(
            value: network, child: app)));
    await flush(tester);
    final settings = ProviderScope.containerOf(
            tester.element(find.byType(OpenMusicPlayerApp)),
            listen: false)
        .read(settingsProvider.notifier);
    Future<void> play(int id) async {
      final start = p.playTrack(local(id));
      await flush(tester);
      await start;
      expect(p.isPlaying, isTrue);
    }

    final requests =
        f.wire.requests.where((o) => o.path == '/catalog/recommendations');
    try {
      expect(p.endOfQueueMode, EndOfQueueMode.discoveryRadio);
      await play(1);
      f.advance(60001);
      await flush(tester);
      expect(requests, hasLength(1));
      expect(requests.single.data['seedTrackIds'], [1]);
      expect(p.currentItem?.id, 'catalog:$nextId');
      final exit = p.leaveCatalog();
      await flush(tester);
      await exit;
      settings.setEndOfQueueMode(EndOfQueueMode.off);
      await play(2);
      f.advance(60001);
      await flush(tester);
      expect(requests, hasLength(1));
      settings.setEndOfQueueMode(EndOfQueueMode.discoveryRadio);
      network.setOnline(false);
      await play(3);
      f.advance(60001);
      await flush(tester);
      expect(requests, hasLength(1));
      network.setOnline(true);
      for (final route in ['/dj', '/dj-session']) {
        await play(4);
        app.router.push(route);
        await tester
            .idle(); // Admit the route without creating hardware voices.
        expect(
            app.router.routerDelegate.currentConfiguration.last.matchedLocation,
            route);
        f.advance(60001);
        await tester.idle();
        expect(p.isPlaying, isFalse);
        app.router.go('/share');
        await tester.idle();
        await flush(tester);
        expect(requests, hasLength(1));
      }
      await play(5);
      f.advance(60001);
      await flush(tester);
      expect(requests.last.data['seedTrackIds'], [5]);
      expect(requests, hasLength(2));
      for (final id in [8, 9]) {
        final release = held[id] = Completer<void>();
        await play(id);
        f.advance(60001);
        await flush(tester);
        try {
          expect(requests.last.data['seedTrackIds'], [id]);
          expect(p.snapshot.continuationDisposition,
              ContinuationDisposition.waiting);
          if (id == 8) {
            network.setOnline(false);
            network.setOnline(true);
          } else {
            await flush(tester, const Duration(seconds: 16));
            expect(p.snapshot.continuationDisposition,
                ContinuationDisposition.completed);
          }
        } finally {
          release.complete();
          await flush(tester);
        }
        expect(p.currentItem?.id, '$id');
        expect(p.isPlaying, isFalse);
      }
      expect(requests, hasLength(4));
      await play(6);
      app.router.push('/jam');
      await flush(tester, const Duration(milliseconds: 400));
      final host =
          tester.widget<JamHostScreen>(find.byType(JamHostScreen)).controller;
      final startJam = host.start([7]);
      await flush(tester);
      await startJam;
      expect(host.isHosting, isTrue);
      expect(host.snapshot?.state, 'open');
      app.router.pop();
      await flush(tester, const Duration(milliseconds: 400));
      expect(find.byType(JamHostScreen), findsNothing);
      f.advance(60001);
      await flush(tester);
      expect(requests, hasLength(4));
      expect(p.currentItem?.id, '6');
      expect(p.isPlaying, isFalse);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await flush(tester);
      app.router.dispose();
      auth.dispose();
      network.dispose();
      var disposed = false;
      final done = f.dispose().then((_) => disposed = true);
      for (var i = 0; i < 200 && !disposed; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(disposed, isTrue);
      await done;
    }
  });
}
