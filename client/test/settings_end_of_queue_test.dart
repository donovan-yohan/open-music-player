import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/core/models/settings_model.dart';
import 'package:open_music_player/core/providers/settings_provider.dart';
import 'package:open_music_player/features/settings/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<SharedPreferences> pumpPlaybackSettings(
    WidgetTester tester, {
    Map<String, Object> initialValues = const {},
  }) async {
    SharedPreferences.setMockInitialValues(initialValues);
    final preferences = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(preferences)],
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: SettingsPlaybackSection()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return preferences;
  }

  EndOfQueueMode? storedMode(SharedPreferences preferences) {
    final raw = preferences.getString('app_settings');
    if (raw == null) return null;
    return SettingsModel.fromJson(
      jsonDecode(raw) as Map<String, dynamic>,
    ).endOfQueueMode;
  }

  testWidgets('end-of-queue defaults to shuffle without writing preferences',
      (tester) async {
    final preferences = await pumpPlaybackSettings(tester);

    expect(find.text('End of queue'), findsOneWidget);
    expect(
      find.textContaining(
          'Shuffle library · Keep playing shuffled tracks from your library'),
      findsOneWidget,
    );
    // Nothing has been chosen, so nothing has been written.
    expect(storedMode(preferences), isNull);
  });

  testWidgets('choosing shuffle library persists the choice', (tester) async {
    final preferences = await pumpPlaybackSettings(tester, initialValues: {
      'app_settings': jsonEncode(
          const SettingsModel(endOfQueueMode: EndOfQueueMode.off).toJson()),
    });

    await tester.tap(find.byKey(const ValueKey('settings_end_of_queue')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('settings_end_of_queue_shuffleLibrary')),
    );
    await tester.pumpAndSettle();

    expect(storedMode(preferences), EndOfQueueMode.shuffleLibrary);
    expect(
      find.textContaining(
        'Shuffle library · Keep playing shuffled tracks from your library',
      ),
      findsOneWidget,
    );
  });

  testWidgets('a persisted choice is restored into the control',
      (tester) async {
    final preferences = await pumpPlaybackSettings(
      tester,
      initialValues: {
        'app_settings': jsonEncode(
          const SettingsModel(endOfQueueMode: EndOfQueueMode.shuffleLibrary)
              .toJson(),
        ),
      },
    );

    expect(
      find.textContaining('Shuffle library ·'),
      findsOneWidget,
    );
    expect(storedMode(preferences), EndOfQueueMode.shuffleLibrary);

    // And it can be turned back off, restoring the pre-#352 behavior.
    await tester.tap(find.byKey(const ValueKey('settings_end_of_queue')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('settings_end_of_queue_off')),
    );
    await tester.pumpAndSettle();

    expect(storedMode(preferences), EndOfQueueMode.off);
  });

  testWidgets('Discovery radio is a separate opt-in and survives relaunch',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final preferences = await pumpPlaybackSettings(tester);
    final picker = find.byKey(const ValueKey('settings_end_of_queue'));
    await tester.ensureVisible(picker);
    await tester.tap(picker);
    await tester.pumpAndSettle();
    expect(find.text('Similar tracks radio'), findsOneWidget);
    expect(find.text('Discovery radio'), findsOneWidget);
    expect(find.text('Play similar songs beyond your Library'), findsOneWidget);
    final choice =
        find.byKey(const ValueKey('settings_end_of_queue_discoveryRadio'));
    await tester.ensureVisible(choice);
    await tester.tap(choice);
    await tester.pumpAndSettle();
    final saved = preferences.getString('app_settings')!;
    expect(jsonDecode(saved)['endOfQueueMode'], 'discoveryRadio');
    await tester.pumpWidget(const SizedBox.shrink());
    final restored = await pumpPlaybackSettings(tester,
        initialValues: {'app_settings': saved});
    expect(
        find.text('Discovery radio · Play similar songs beyond your Library'),
        findsOneWidget);
    await tester.ensureVisible(picker);
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings_end_of_queue_off')));
    await tester.pumpAndSettle();
    expect(storedMode(restored), EndOfQueueMode.off);
  });

  testWidgets('choosing Similar tracks radio persists and restores the choice',
      (tester) async {
    final preferences = await pumpPlaybackSettings(tester);
    await tester.tap(find.byKey(const ValueKey('settings_end_of_queue')));
    await tester.pumpAndSettle();

    final radio =
        find.byKey(const ValueKey('settings_end_of_queue_similarRadio'));
    expect(radio, findsOneWidget);
    expect(find.byType(RadioListTile<EndOfQueueMode>), findsNWidgets(4));
    await tester.tap(radio);
    await tester.pumpAndSettle();
    expect(storedMode(preferences)?.name, 'similarRadio');
    expect(find.textContaining('Similar tracks radio ·'), findsOneWidget);

    final saved = preferences.getString('app_settings')!;
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpPlaybackSettings(tester, initialValues: {'app_settings': saved});
    expect(find.textContaining('Similar tracks radio ·'), findsOneWidget);
  });
}
