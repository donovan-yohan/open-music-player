import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:open_music_player/app/desktop_theme.dart';
import 'package:open_music_player/app/theme.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/auth/auth_state.dart';
import 'package:open_music_player/core/cache/playback_cache_manager.dart';
import 'package:open_music_player/core/download/download_state.dart';
import 'package:open_music_player/core/providers/settings_provider.dart';
import 'package:open_music_player/features/settings/settings_screen.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart' as provider;
import 'package:shared_preferences/shared_preferences.dart';

import 'catalog_journey_test.dart' show tap;
import 'support/catalog_fixture.dart';
import 'taste_api_test.dart' show sample, status;

void main() {
  testWidgets(
      'Mac Settings can review the last song of a full import and open Discover',
      (tester) async {
    tester.view.physicalSize = const Size(960, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
        appName: 'SoundQ',
        packageName: 'com.example.test',
        version: '1.0',
        buildNumber: '1',
        buildSignature: '');
    final preferences = await SharedPreferences.getInstance();
    final wire = CatalogWire((o) => jsonReply(
        o.method == 'GET' ? status() : status(revision: songId, saved: true)));
    const channel = MethodChannel('soundq/takeout');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        channel,
        (call) async => {
              'songs': [
                for (var i = 0; i < 2047; i++)
                  {'artist': 'Test', 'title': 'Song $i', 'weight': 90},
                sample
              ],
              'skipped': 1300,
              'omitted': 4,
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final router = GoRouter(initialLocation: '/settings', routes: [
      GoRoute(
          path: '/settings',
          builder: (context, state) => const SettingsScreen()),
      GoRoute(
          path: '/search',
          builder: (context, state) => const Text('Discover destination')),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [sharedPreferencesProvider.overrideWithValue(preferences)],
      child: provider.MultiProvider(
          providers: [
            provider.Provider<ApiClient>.value(value: wire.api),
            provider.ListenableProvider<AuthState>.value(value: _Account()),
            provider.Provider<PlaybackCacheManager?>.value(value: null),
            provider.ListenableProvider<DownloadState>.value(
                value: _Downloads()),
          ],
          child: MaterialApp.router(
              theme: AppTheme.darkTheme,
              routerConfig: router,
              builder: (_, child) => SoundQDesktopTheme(child: child!))),
    ));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Listening imports'));
    await tap(tester, find.text('Listening imports'));
    await tap(tester, find.text('Import YouTube Music'));
    expect(find.textContaining('2048 for review'), findsOneWidget);
    expect(find.text('Rain'), findsNothing);
    await tester.drag(find.text('Song 1'), const Offset(0, -750));
    await tester.pumpAndSettle();
    expect(find.text('Song 1'), findsNothing);
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
    expect(find.text('Deselect all').hitTestable(), findsOneWidget);
    await tap(tester, find.text('Deselect all'));
    expect(
        tester
            .widget<FilledButton>(find.widgetWithText(
                FilledButton, 'Save preferences for 0 songs'))
            .onPressed,
        isNull);
    await tester.enterText(find.byType(TextField), 'circuit');
    await tester.pumpAndSettle();
    expect(find.text('Rain'), findsOneWidget);
    await tap(tester, find.text('Select matches'));
    await tap(tester, find.text('Save preferences for 1 song'));
    final write = wire.requests.where((o) => o.method == 'POST').single;
    expect(write.path, '/me/discovery/taste/imports');
    expect(write.data, {
      'revision': 'none',
      'source': 'youtube',
      'songs': [sample]
    });
    await tap(tester, find.text('Open Discover'));
    expect(find.text('Discover destination'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}

class _Account extends ChangeNotifier implements AuthState {
  @override
  bool get hasLocalSession => true;
  @override
  bool get isAuthenticated => true;
  @override
  bool get biometricUnlockEnabled => false;
  @override
  bool get biometricUnlockAvailable => false;
  @override
  bool get isLoading => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Downloads extends ChangeNotifier implements DownloadState {
  @override
  String get formattedTotalSize => '0 B';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
